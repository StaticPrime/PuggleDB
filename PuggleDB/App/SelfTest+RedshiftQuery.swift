#if DEBUG
import AppKit
import PuggleDBKit
import UniformTypeIdentifiers

/// The Query area's checks: a table tab's SQL (pages, filters, sorting and counts), the query builder, what can be
/// changed in a table and how its rows are found, Submit's transaction with its one-row check, table tabs in the window,
/// and estimated and actual plans, in a console and on a connection, with plan files and comparisons.
extension SelfTest {
    /// Checks the area in a Redshift window signed in to the made-up account (`SampleRedshift`), as part of
    /// `-DBSelfTestOnly redshift` (SelfTest+Redshift.swift). Check names start "redshift query".
    static func checkRedshiftQuery(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        guard let session = open.redshiftSession, let dialect = open.dialect as? RedshiftDialect else {
            check("redshift query: the window’s connection has Redshift’s session and dialect", false)
            return
        }
        await checkRedshiftQueryPages(dialect, session: session)
        checkRedshiftQueryBuilder(dialect)
        checkRedshiftQueryEditing()
        await checkRedshiftQueryChanges(controller, dialect: dialect, session: session)
        await checkRedshiftQueryTableTabs(controller, open: open)
        await checkRedshiftQueryPlans(dialect, session: session)
        await checkRedshiftQueryConsole(controller, open: open, dialect: dialect)
    }

    // MARK: Pages

    /// A table tab's SQL, answered by the made-up account: pages ordered by the key so they don't overlap, filtered and
    /// cut by LIMIT and OFFSET, sorted by the filter bar's ORDER BY with the key after it, and the count of what the filter
    /// keeps.
    private static func checkRedshiftQueryPages(_ dialect: RedshiftDialect, session: any RedshiftSession) async {
        let customers = RelationalObjectRef(database: "dev", schema: "public", name: "customers")
        let portland = RelationalTableQuery(object: customers, whereClause: "city = 'Portland'")
        let first = dialect.pageSQL(portland, offset: 0, limit: 1, identity: ["id"])
        var pages: [[String?]] = []
        for offset in 0..<3 {
            let rows = (try? await session.query(dialect.pageSQL(portland, offset: offset, limit: 1, identity: ["id"]), in: "dev"))?.rows ?? []
            pages.append(rows.map { $0.first ?? nil })
        }
        let count = (try? await session.query(dialect.countSQL(portland), in: "dev"))?.rows.first?.first ?? nil
        check("redshift query: a table tab’s pages are ordered by the key so they don’t overlap, filtered and cut by LIMIT and OFFSET, and Count Rows counts what the filter keeps",
              first == "SELECT * FROM public.customers WHERE city = 'Portland' ORDER BY id LIMIT 1 OFFSET 0" && pages == [["1"], ["3"], []] && count == "2",
              "\(first) \(pages) \(count ?? "nil")")

        let byName = RelationalTableQuery(object: customers, orderBy: "name DESC")
        let sorted = dialect.pageSQL(byName, offset: 0, limit: 2, identity: ["id"])
        let ids = ((try? await session.query(sorted, in: "dev"))?.rows ?? []).map { $0.first ?? nil }
        check("redshift query: …and sorted by the filter bar’s ORDER BY, the key after it",
              sorted == "SELECT * FROM public.customers ORDER BY name DESC, id LIMIT 2 OFFSET 0" && ids == ["2", "3"], "\(sorted) \(ids)")
    }

    // MARK: The query builder

    /// The builder reads the filter bar's Redshift SQL into conditions and writes them back the same.
    private static func checkRedshiftQueryBuilder(_ dialect: RedshiftDialect) {
        let types = RelationalColumnTypes([("city", RelationalColumnType(name: "character varying(40)", category: .text)),
                                           ("email", RelationalColumnType(name: "character varying(200)", category: .text))])
        let typed = "city = 'Portland' AND email IS NULL"
        let read = dialect.readConditions(typed)
        let written = dialect.whereClause(read, types: types)
        let sort = dialect.orderByClause(dialect.readSort("name DESC, id"))
        check("redshift query: the query builder reads a filter written in Redshift’s SQL into its conditions and writes it back the same, and its sort too",
              written == typed && read.items.count == 2 && sort == "name DESC, id", "\(written) | \(sort)")
    }

    // MARK: What can be changed

    /// Redshift's rules beside the shared ones: a table without a key whose values can't all be compared exactly takes
    /// new rows only, saying which columns keep its rows from being found; one whose columns all compare exactly, and one
    /// with a declared key, are left to the shared rules (every value, and the key).
    private static func checkRedshiftQueryEditing() {
        var reason = ""
        if let events = redshiftSampleDetails("events"), case .insertOnly(let text)? = RelationalTableModel.redshiftEditing(events) { reason = text }
        check("redshift query: a table without a key that has a SUPER column takes new rows only, and says which column keeps its rows from being found",
              reason.contains("“payload” (super)") && reason.contains("can’t be compared exactly"), reason)
        let plainLog = redshiftSampleDetails("plain_log")
        let duplicates = redshiftSampleDetails("duplicate_ids")
        check("redshift query: …while one without a key whose columns all compare exactly, and one with a declared key, follow the shared rules",
              plainLog.map { RelationalTableModel.redshiftEditing($0) == nil && $0.rowIdentity.isEmpty } == true
                  && duplicates.map { RelationalTableModel.redshiftEditing($0) == nil && $0.rowIdentity == ["id"] } == true)
    }

    // MARK: Submitting changes

    /// Submit as a table tab sends it to the made-up account: each change in one transaction, committed only when every
    /// UPDATE and DELETE changed one row. A key Redshift never checked, shared by two rows, rolls everything back. Each
    /// check counts exactly what was sent, so it waits for the window to fall quiet first.
    private static func checkRedshiftQueryChanges(_ controller: RedshiftWindowController, dialect: RedshiftDialect, session: any RedshiftSession) async {
        guard let duplicates = redshiftSampleDetails("duplicate_ids"), let orders = redshiftSampleDetails("orders"),
              let plainLog = redshiftSampleDetails("plain_log"), let events = redshiftSampleDetails("events") else {
            check("redshift query: the made-up account has the tables the checks change", false)
            return
        }
        func submit(_ changes: RelationalRowChanges, to table: RelationalTableDetails, kind: RelationalTableRowStatement.Kind, _ moment: String) async
            -> (sent: [String], result: Result<[[RelationalResult]], any Error>) {
            await waitForRedshiftQuiet(controller, "redshift query", moment)
            SampleRedshift.recorder.clear()
            let result = await submitRedshiftRows(changes, to: table, kind: kind, dialect: dialect, session: session, database: "dev")
            return (SampleRedshift.recorder.sentSQL, result)
        }

        let shared = await submit(RelationalRowChanges(updates: [redshiftRowKey(["id": "1"]): redshiftRowValues(["name": "uno"])]), to: duplicates, kind: .update,
                                  "before Submit changes a row whose key another row shares")
        let failure = redshiftSubmitFailure(shared.result)
        check("redshift query: Submit rolls everything back when a change reaches two rows sharing a declared key, which Redshift never checks, and says so",
              redshiftChangedRows(shared.result) == 2 && shared.sent.first == "BEGIN" && shared.sent.last == "ROLLBACK" && !shared.sent.contains("COMMIT")
                  && failure?.message(rowNumber: "Row 1") == "Nothing was saved. Row 1 would have changed 2 rows rather than one, so the changes were rolled back.",
              "\(shared.sent) \(failure.map { $0.message(rowNumber: "Row 1") } ?? "no failure")")

        let keyed = await submit(RelationalRowChanges(updates: [redshiftRowKey(["id": "102"]): redshiftRowValues(["status": "delivered"])]), to: orders, kind: .update,
                                 "before Submit changes a row found by its key")
        let readBack = (try? keyed.result.get())?.last?.first?.rows.first?.first ?? nil
        check("redshift query: a row found by its declared key changes with an UPDATE of $n parameters, is read back by the key, and is committed",
              keyed.sent == ["BEGIN", "UPDATE public.orders SET status = $1 WHERE id = $2", "SELECT * FROM public.orders WHERE id = $1", "COMMIT"]
                  && readBack == "102",
              "\(keyed.sent)")

        let found = redshiftRowKey(["logged": "2026-03-02", "message": "A delivery came late", "level": "2"])
        let byValue = await submit(RelationalRowChanges(updates: [found: redshiftRowValues(["level": "3"])]), to: plainLog, kind: .update,
                                   "before Submit changes a row found by every value")
        check("redshift query: a row of a table without a key is found by every value it had, and the change is committed once it reached that row alone",
              byValue.sent == ["BEGIN", "UPDATE public.plain_log SET level = $1 WHERE logged = $2 AND message = $3 AND level = $4", "COMMIT"],
              "\(byValue.sent)")

        let added = await submit(RelationalRowChanges(inserts: [redshiftRowValues(["at": "2026-03-02 09:00:00", "kind": "visit", "payload": #"{"page":"/toys"}"#])],
                                                      insertDefaults: [[]]), to: events, kind: .insert, "before Submit adds a row to a table that takes new rows only")
        check("redshift query: a new row of a table that takes new rows only is an INSERT whose SUPER value goes through JSON_PARSE",
              added.sent == ["BEGIN", "INSERT INTO public.events (at, kind, payload) VALUES ($1, $2, JSON_PARSE($3))", "COMMIT"], "\(added.sent)")

        let event = redshiftRowKey(["at": "2026-03-01 10:00:00", "kind": "visit", "payload": #"{"page":"/treats"}"#])
        var refusal = ""
        do {
            _ = try dialect.rowChangeStatements(RelationalRowChanges(updates: [event: redshiftRowValues(["kind": "view"])]), table: events, literals: false)
        } catch {
            refusal = error.localizedDescription
        }
        check("redshift query: …and a change to one of its rows is refused before anything is sent, saying why",
              refusal.contains("can’t be found by its values"), refusal)
    }

    // MARK: Table tabs

    /// Table tabs in the window, on the made-up account: a table opened from the explorer, its pages and Next Page, the
    /// filter bar's WHERE and ORDER BY, Count Rows, views read-only, and row changes reviewed in Preview SQL, then
    /// submitted. The tabs it opens are closed after.
    private static func checkRedshiftQueryTableTabs(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        let workspace = controller.workspace
        let tabsBefore = Set(workspace.tabs.map(\.id))
        defer {
            for tab in workspace.tabs where !tabsBefore.contains(tab.id) {
                tab.table?.revert()
                workspace.closeTab(tab.id)
            }
            workspace.treeSelection = .connection(open.id)
        }
        if let customers = await checkRedshiftTablePages(controller, open: open) { await checkRedshiftTableFilter(customers) }
        await checkRedshiftViewTabs(workspace, open: open)
        await checkRedshiftTableChanges(controller, open: open)
    }

    /// A table found in the explorer and opened from its row, as Return or a double-click does, two rows to a page: the
    /// first page in the key's order with Redshift's estimate of the rows, then Next Page. Returns the tab.
    private static func checkRedshiftTablePages(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async -> RelationalTableModel? {
        let workspace = controller.workspace
        let recorder = SampleRedshift.recorder
        let object = redshiftSampleRef("customers")
        recorder.clear()
        let revealed = await controller.revealObject(object, in: open)
        let selected: Bool = if case .node(_, let node)? = workspace.treeSelection { node.object == object } else { false }
        controller.explorer.openSelected()
        guard let customers = workspace.tabs.lazy.compactMap(\.table).first(where: { $0.object == object }) else {
            check("redshift query: a table selected in the explorer opens in a table tab", false, "revealed \(revealed), selected \(selected)")
            return nil
        }
        customers.setPageSize(2)
        customers.startIfNeeded()
        let opened = await redshiftTableLoaded(customers)
        let id = customers.grid.columnIndex(named: "id") ?? 0
        check("redshift query: a table selected in the explorer opens in a tab that reads its structure, then its first page in the key’s order with LIMIT and OFFSET, with Redshift’s estimate of its rows",
              revealed && selected && opened && redshiftValues(customers, column: id) == ["1", "2"] && customers.readout == "1–2 of ~3"
                  && customers.editing == .full && customers.grid.isEditable
                  && recorder.sentSQL.contains("SELECT * FROM public.customers ORDER BY id LIMIT 2 OFFSET 0"),
              "revealed \(revealed), selected \(selected), \(customers.runError ?? customers.readout)")
        guard opened else { return nil }

        recorder.clear()
        customers.nextPage()
        _ = await waitFor(30) { !customers.isRunning && customers.pagination.pageIndex == 1 }
        check("redshift query: Next Page reads the rows after the page, and a page that isn’t full is the last, which counts the rows",
              redshiftValues(customers, column: id) == ["3"] && customers.readout == "3–3 of 3" && !customers.canGoToNext
                  && recorder.sentSQL.contains("SELECT * FROM public.customers ORDER BY id LIMIT 2 OFFSET 2"),
              customers.runError ?? customers.readout)
        return customers
    }

    /// The filter bar's WHERE and ORDER BY, run from the first page with the key after the ORDER BY, then Count Rows.
    private static func checkRedshiftTableFilter(_ customers: RelationalTableModel) async {
        let recorder = SampleRedshift.recorder
        let id = customers.grid.columnIndex(named: "id") ?? 0
        recorder.clear()
        await runRedshiftTable(customers, where: "city = 'Portland'", orderBy: "name DESC")
        check("redshift query: the filter bar’s WHERE and ORDER BY run from the first page, the key after the ORDER BY so pages don’t overlap",
              customers.pagination.pageIndex == 0 && redshiftValues(customers, column: id) == ["3", "1"] && customers.readout == "1–2"
                  && recorder.sentSQL.contains("SELECT * FROM public.customers WHERE city = 'Portland' ORDER BY name DESC, id LIMIT 2 OFFSET 0"),
              customers.runError ?? customers.readout)

        recorder.clear()
        customers.countRows()
        _ = await waitFor(30) { !customers.isCounting }
        check("redshift query: Count Rows counts what the filter keeps, so the readout says how many there are and there’s no next page",
              customers.exactTotal == 2 && customers.readout == "1–2 of 2" && !customers.canGoToNext
                  && recorder.sentSQL.contains("SELECT COUNT(*) FROM public.customers WHERE city = 'Portland'"),
              customers.notice?.text ?? customers.readout)
    }

    /// A view's tab and a materialized view's: rows in Redshift's order, as they have no key to sort by, read-only, and
    /// saying why.
    private static func checkRedshiftViewTabs(_ workspace: RelationalWorkspaceModel, open: RelationalOpenConnection) async {
        let recorder = SampleRedshift.recorder
        recorder.clear()
        let view = workspace.openTable(redshiftSampleRef("open_orders"), in: open)
        view.startIfNeeded()
        let viewOpened = await redshiftTableLoaded(view)
        check("redshift query: a view’s tab reads its rows in Redshift’s order, as it has no key to sort by, and keeps them read-only, saying why",
              viewOpened && view.grid.rows.count == 2 && !view.grid.isEditable
                  && view.editing == .none("Views show other tables’ rows, so they’re read-only here: change the tables they read instead.")
                  && recorder.sentSQL.contains("SELECT * FROM public.open_orders LIMIT \(view.pagination.pageSize) OFFSET 0"),
              view.runError ?? view.editing.reason ?? "editable")

        let materialized = workspace.openTable(redshiftSampleRef("daily_totals"), in: open)
        materialized.startIfNeeded()
        let materializedOpened = await redshiftTableLoaded(materialized)
        check("redshift query: …and a materialized view’s, which is refreshed rather than changed",
              materializedOpened && materialized.grid.rows.count == 3 && !materialized.grid.isEditable
                  && materialized.editing == .none("A materialized view keeps its query’s rows, so they can’t be changed: refresh the view instead."),
              materialized.runError ?? materialized.editing.reason ?? "editable")
    }

    /// Row changes in a tab: a value changed, a row added and one deleted, reviewed in Preview SQL with their values
    /// written in, then submitted with `$n` parameters in one transaction; and a change to a row whose declared key
    /// another row shares, rolled back and left waiting.
    private static func checkRedshiftTableChanges(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        let workspace = controller.workspace
        let recorder = SampleRedshift.recorder
        let orders = workspace.openTable(redshiftSampleRef("orders"), in: open)
        orders.startIfNeeded()
        let grid = orders.grid
        guard await redshiftTableLoaded(orders), let id = grid.columnIndex(named: "id"), let customer = grid.columnIndex(named: "customer_id"),
              let total = grid.columnIndex(named: "total"), let status = grid.columnIndex(named: "status"),
              redshiftValues(orders, column: id) == ["101", "102", "103"] else {
            check("redshift query: the orders tab shows the rows to change", false, orders.runError ?? "\(grid.columns.map(\.name))")
            return
        }
        var refusals = [grid.setValue("delivered", row: 1, column: status)]
        let added = grid.addRow()
        refusals += [grid.setValue("104", row: added, column: id), grid.setValue("2", row: added, column: customer),
                     grid.setValue("12.00", row: added, column: total)]
        grid.select(rows: [2])
        orders.deleteSelectedRows()
        let preview = (try? orders.previewSQL()) ?? ""
        let previewed = [
            "BEGIN;", "DELETE FROM public.orders WHERE id = 103;", "UPDATE public.orders SET status = 'delivered' WHERE id = 102;",
            "SELECT * FROM public.orders WHERE id = 102;", "INSERT INTO public.orders (id, customer_id, total) VALUES (104, 2, 12.00);",
            "SELECT * FROM public.orders WHERE id = 104 AND (SELECT COUNT(*) FROM public.orders WHERE id = 104) = 1;", "COMMIT;",
        ]
        check("redshift query: Preview SQL shows the changes waiting as Submit sends them, values written in: the delete, the update and the new row, each changed row read back by its key, in one transaction",
              refusals.allSatisfy { $0 == nil } && orders.waitingSummary == "1 row changed, 1 new row, 1 row to delete"
                  && preview == previewed.joined(separator: "\n"),
              "\(refusals.compactMap { $0 }) \(orders.waitingSummary)\n\(preview)")

        recorder.clear()
        let submitted = await orders.submit()
        let sent = [
            "BEGIN", "DELETE FROM public.orders WHERE id = $1", "UPDATE public.orders SET status = $1 WHERE id = $2", "SELECT * FROM public.orders WHERE id = $1",
            "INSERT INTO public.orders (id, customer_id, total) VALUES ($1, $2, $3)",
            "SELECT * FROM public.orders WHERE id = $1 AND (SELECT COUNT(*) FROM public.orders WHERE id = $2) = 1", "COMMIT",
        ]
        check("redshift query: Submit sends them with $n parameters in one transaction, committed once each UPDATE and DELETE changed one row; the deleted row leaves the tab and the new one stays",
              submitted && !orders.hasChanges && orders.notice?.text == "1 row changed, 1 row added, 1 row deleted." && orders.notice?.isError == false
                  && recorder.sentSQL.filter(sent.contains) == sent && !redshiftValues(orders, column: id).contains("103")
                  && grid.rows.contains { $0.value(id) == "104" && !$0.isNew },
              "\(orders.notice?.text ?? "no notice") \(recorder.sentSQL)")

        let duplicates = workspace.openTable(redshiftSampleRef("duplicate_ids"), in: open)
        duplicates.startIfNeeded()
        guard await redshiftTableLoaded(duplicates), let name = duplicates.grid.columnIndex(named: "name") else {
            check("redshift query: the duplicate_ids tab shows the rows to change", false, duplicates.runError ?? "")
            return
        }
        duplicates.grid.setValue("uno", row: 0, column: name)
        // The check counts exactly what was sent, ROLLBACK last.
        await waitForRedshiftQuiet(controller, "redshift query", "before a table tab submits a change to rows sharing a key")
        recorder.clear()
        let saved = await duplicates.submit()
        check("redshift query: a change that would reach two rows sharing a declared key, which Redshift never checks, is rolled back, saying so, and stays waiting",
              !saved && duplicates.hasChanges && duplicates.notice?.isError == true
                  && duplicates.notice?.text == "Nothing was saved. Row 1 would have changed 2 rows rather than one, so the changes were rolled back."
                  && recorder.sentSQL.last == "ROLLBACK" && !recorder.sentSQL.contains("COMMIT"),
              duplicates.notice?.text ?? "no notice")
    }

    // MARK: Plans

    /// Plans on a connection to the made-up account: estimated ones from EXPLAIN, actual ones read from what Redshift
    /// recorded of a run, changes rolled back, the open transaction respected, statements the leader node runs alone,
    /// child queries, plan files and comparisons.
    private static func checkRedshiftQueryPlans(_ dialect: RedshiftDialect, session: any RedshiftSession) async {
        guard let connection = try? await session.openRedshiftConnection(to: "dev") else {
            check("redshift query plans: a connection to dev opens for plans", false)
            return
        }
        let read = "SELECT id, name FROM public.customers WHERE city = 'Portland' ORDER BY name LIMIT 10"
        let estimated = try? await dialect.explain(read, analyze: false, on: connection)
        let nodes = estimated?.plan.nodes ?? []
        let drawn = nodes.allSatisfy { node in
            dialect.iconName(of: node).map { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil } == true
                && dialect.operatorDescription(of: node) != nil
        } && RedshiftDialect.planIcons.values.allSatisfy { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil }
        check("redshift query plans: an estimated plan is EXPLAIN’s steps, each with an icon and a description: the filtered scan on the compute nodes, sorted on each slice, sent to the leader node, merged and cut by LIMIT",
              nodes.map(\.symbol) == ["limit", "merge", "network", "sort", "seqScan"] && estimated?.plan.isActual == false && drawn
                  && nodes.last?.object == "customers" && nodes.last?.summary.contains { $0.name == "Filter" } == true
                  && nodes.last?.properties.contains(RelationalPlanProperty(name: "Runs on", value: "Compute nodes")) == true,
              "\(nodes.map(\.symbol))")

        let join = try? await dialect.explain("SELECT c.name, o.total FROM public.orders o JOIN public.customers c ON o.customer_id = c.id", analyze: false,
                                              on: connection)
        let joined = join?.plan.root
        check("redshift query plans: a join says how Redshift moves its rows between the nodes: not at all, when both tables are distributed on the join’s columns",
              join?.plan.nodes.map(\.symbol) == ["hashJoin", "seqScan", "hash", "seqScan"]
                  && joined?.summary.contains { $0.name == "Distribution" && $0.value.hasPrefix("DS_DIST_NONE") } == true,
              "\(join?.plan.nodes.map(\.symbol) ?? []) \(joined?.summary.map(\.value) ?? [])")

        SampleRedshift.recorder.clear()
        let actual = try? await dialect.explain(read, analyze: true, on: connection)
        let sent = SampleRedshift.recorder.sentSQL
        let order = ["SET enable_result_cache_for_session TO off", read, "SET enable_result_cache_for_session TO on"].map { sent.firstIndex(of: $0) ?? -1 }
        let scan = actual?.plan.nodes.first { $0.symbol == "seqScan" }
        check("redshift query plans: an actual plan runs the statement with the result cache off, turns it back on, then reads what Redshift recorded of the run: each step’s rows and, on a provisioned cluster, its working memory",
              actual?.plan.isActual == true && scan?.actualRows == 2 && scan?.actualRowsRead == 3 && order[0] >= 0 && order[0] < order[1] && order[1] < order[2]
                  && sent.contains { $0.contains("sys_query_detail") } && sent.contains { $0.contains("stl_explain") }
                  && actual?.plan.nodes.contains { node in node.properties.contains { $0.name == "Working memory" } } == true
                  && actual?.plan.statements.first?.properties.contains { $0.name == "Query ID" } == true
                  && actual?.wasRolledBack == false && actual?.results.first?.rows.count == 2,
              "\(sent)")

        SampleRedshift.recorder.clear()
        let change = try? await dialect.explain("UPDATE public.orders SET status = 'shipped' WHERE id = 101", analyze: true, on: connection)
        let changeSent = SampleRedshift.recorder.sentSQL
        let afterChange = await connection.transactionStatus
        check("redshift query plans: an actual plan of an UPDATE runs it in a transaction that’s rolled back, and says so",
              change?.wasRolledBack == true && change?.plan.isActual == true && changeSent.contains("BEGIN") && changeSent.contains("ROLLBACK")
                  && !changeSent.contains("COMMIT") && afterChange == .idle && dialect.rolledBackNote.contains("rolled back"),
              "\(changeSent)")

        _ = try? await connection.execute("BEGIN")
        var refused = ""
        do {
            _ = try await dialect.explain("DELETE FROM public.orders WHERE id = 103", analyze: true, on: connection)
        } catch {
            refused = error.localizedDescription
        }
        let inside = try? await dialect.explain("SELECT * FROM public.orders WHERE id = 103", analyze: true, on: connection)
        let stillOpen = await connection.transactionStatus
        _ = try? await connection.execute("ROLLBACK")
        check("redshift query plans: in an open transaction, a query’s actual plan runs inside it, while one that would change data is refused, as Redshift has no savepoints",
              refused.hasPrefix("Commit or roll back the open transaction first") && inside?.plan.isActual == true && stillOpen == .inTransaction, refused)

        let leader = try? await dialect.explain("SELECT current_schema()", analyze: true, on: connection)
        check("redshift query plans: a statement the leader node runs alone keeps no figures, so its actual plan is the estimated one, saying why",
              leader?.plan.isActual == false && leader?.plan.statements.first?.warnings.contains { $0.message.contains("leader node alone") } == true
                  && leader?.plan.root?.properties.contains(RelationalPlanProperty(name: "Runs on", value: "Leader node")) == true,
              "\(leader?.plan.statements.first?.warnings.map(\.message) ?? [])")

        let with = try? await dialect.explain("WITH open_ones AS (SELECT id, total FROM public.orders WHERE status = 'open') SELECT * FROM open_ones ORDER BY id",
                                              analyze: true, on: connection)
        let children = with?.plan.statements ?? []
        check("redshift query plans: a statement Redshift ran as several child queries shows each one’s plan, with its text",
              children.count == 2 && children.first?.kind == "Child query 1" && children.first?.text.hasPrefix("CREATE TEMP TABLE volt_tt_") == true
                  && children.last?.text.contains("volt_tt_") == true && children.first?.properties.contains { $0.name == "Child queries" } == true,
              children.map(\.text).joined(separator: " | "))

        var unplannable = ""
        do {
            _ = try await dialect.explain("VACUUM public.orders", analyze: false, on: connection)
        } catch {
            unplannable = error.localizedDescription
        }
        check("redshift query plans: a statement Redshift shows no plan of is refused before anything is sent, saying which statements it plans",
              unplannable == "Redshift shows the plans of queries and of INSERT, UPDATE, DELETE, MERGE and CREATE TABLE AS statements, not of VACUUM.", unplannable)

        if let estimatedPlan = estimated?.plan, let actualPlan = actual?.plan {
            let lines = (try? await connection.query("EXPLAIN " + read))?.rows.compactMap { $0.first ?? nil } ?? []
            await checkRedshiftPlanFiles(dialect, estimated: estimatedPlan, actual: actualPlan, explained: lines)
        } else {
            check("redshift query plans: the estimated and actual plans are there to save and compare", false)
        }
        check("redshift query plans: Redshift keeps no plans by number, has no live statistics and sends no plan with a run, so those parts stay empty",
              dialect.storedPlansName == nil && !dialect.supportsLiveStatistics(session: session)
                  && !dialect.isPlanColumns([RelationalColumn(name: "QUERY PLAN", type: RelationalColumnType(name: "character varying", category: .text))]))
        await connection.close()
    }

    /// Plan files and comparisons: an actual plan saved as PuggleDB's JSON opens again whole, EXPLAIN's text opens as a
    /// plan (but not one of its lines alone, as a console's row holds), and an estimated plan compared with the actual
    /// one matches step for step, the run's figures marked as what differs.
    private static func checkRedshiftPlanFiles(_ dialect: RedshiftDialect, estimated: RelationalPlan, actual: RelationalPlan, explained lines: [String]) async {
        let reopened = try? dialect.plan(fromFile: dialect.fileData(of: actual))
        let text = lines.joined(separator: "\n")
        let fromText = try? dialect.plan(fromText: text)
        let types = RelationalWindowController.planFileTypes(dialect)
        check("redshift query plans: a plan saved as PuggleDB’s JSON opens again whole, and EXPLAIN’s text opens as a plan, though one of its lines alone doesn’t",
              reopened?.isActual == true && reopened?.nodes.map(\.actualRows) == actual.nodes.map(\.actualRows)
                  && fromText?.nodes.map(\.symbol) == estimated.nodes.map(\.symbol) && lines.count > 1 && dialect.isPlanText(text)
                  && lines.first.map { !dialect.isPlanText($0) } == true && types.first == .json && types.contains(.plainText),
              "\(lines.count) \(types.map(\.identifier))")

        guard let left = estimated.statements.first, let right = actual.statements.first, let leftScan = estimated.nodes.last,
              let rightScan = actual.nodes.first(where: { $0.symbol == "seqScan" }) else {
            check("redshift query plans: the plans have statements and scans to compare", false)
            return
        }
        let matches = dialect.compare(left, right, ignoringDatabase: true)
        let differences = dialect.differences(between: leftScan, and: rightScan)
        check("redshift query plans: Compare Plans matches an estimated plan with the actual one step for step, and marks the run’s figures as what differs",
              matches.count == 1 && matches.first?.left.count == estimated.nodes.count && differences.contains("Actual rows"),
              "\(matches.count) \(differences.sorted())")
    }

    // MARK: Plans in a console

    /// Show Actual Plan in a console, on the console's own connection, in its Plan pane; and EXPLAIN run in a console,
    /// whose plan stays in the results a line to a row.
    private static func checkRedshiftQueryConsole(_ controller: RedshiftWindowController, open: RelationalOpenConnection, dialect: RedshiftDialect) async {
        typealias Q = RelationalWindowController
        let unused = RedshiftWindowController.unusedSharedCommands
        check("redshift query: Redshift windows offer Show Estimated Plan and Show Actual Plan, but not Include Actual Plan or Live Query Statistics, as Redshift sends no plan with a run",
              dialect.capabilities.contains(.explainAnalyze) && !unused.contains(#selector(Q.explainQuery(_:))) && !unused.contains(#selector(Q.explainAnalyze(_:)))
                  && unused.contains(#selector(Q.toggleActualPlan(_:))) && unused.contains(#selector(Q.toggleLiveQueryStatistics(_:))))
        let workspace = controller.workspace
        let console = workspace.openConsole(in: open, database: "dev", script: "SELECT * FROM public.orders WHERE status = 'open' ORDER BY id;")
        console.editorSelection = NSRange(location: 0, length: 0)
        console.explain(analyze: true)
        try? await Task.sleep(for: .milliseconds(30))
        _ = await waitFor(20) { !console.isBusy }
        let document = console.plan
        let scan = document?.plan?.nodes.first { $0.symbol == "seqScan" }
        check("redshift query: Show Actual Plan in a console runs the statement on the console’s own connection and shows what Redshift recorded of it in the Plan pane",
              console.pane == .plan && document?.phase == .made && document?.isActual == true && scan?.actualRows == 2 && document?.rolledBack == false,
              "\(String(describing: document?.phase)) \(document?.plan?.nodes.map(\.symbol) ?? [])")

        console.script = "EXPLAIN SELECT * FROM public.orders WHERE status = 'open' ORDER BY id;"
        console.runAll()
        try? await Task.sleep(for: .milliseconds(30))
        let ran = await waitFor(20) { !console.isBusy && console.lastRun != nil }
        let result = console.results.first
        let lines = result?.rows.compactMap { $0.first ?? nil } ?? []
        check("redshift query: EXPLAIN run in a console keeps its plan in the results, a line to a row, which open as a plan together but not one by one",
              ran && result?.columns.first?.name == "QUERY PLAN" && lines.count > 1 && dialect.isPlanText(lines.joined(separator: "\n"))
                  && lines.first.map { !dialect.isPlanText($0) } == true,
              "\(console.results.map { $0.columns.first?.name ?? "" }) \(lines.count)")
        workspace.closeTabs { $0.console === console }
    }

    // MARK: Live

    /// Checks the area in a Redshift window signed in to the local Redshift stand-in, as part of `-DBSelfTestRedshift YES`
    /// when `-DBSelfTestRedshiftAreas` names "query" or isn't given (SelfTest+RedshiftLive.swift). Check names start
    /// "redshift live query".
    ///
    /// It makes a table with a declared key that two of its rows share, then checks a table tab's pages and count, the
    /// table's details, a change found by the key, and the shared key's refusal. Then it checks an estimated plan, an actual
    /// plan as far as the server recorded the run (with the result cache left as it was), and an actual plan's
    /// rolled-back change. Then it drops the table, whichever way the checks end.
    static func checkRedshiftLiveQuery(_ run: RedshiftLiveRun) async {
        guard let dialect = run.open.dialect as? RedshiftDialect, let database = run.saved.redshift?.effectiveDatabase else {
            check("redshift live query: the window’s connection has Redshift’s dialect", false)
            return
        }
        let session = run.session
        let ref = RelationalObjectRef(database: database, schema: "public", name: "puggledb_selftest_query")
        let table = dialect.qualifiedName(ref)
        func execute(_ sql: String) async throws {
            _ = try await session.withConnection(to: database) { connection in try await connection.execute(sql) }
        }
        do {
            try await execute("DROP TABLE IF EXISTS \(table)")
            try await execute("CREATE TABLE \(table) (id integer NOT NULL, name varchar(20), qty integer, PRIMARY KEY (id)) DISTKEY (id) SORTKEY (id)")
            try await execute("INSERT INTO \(table) (id, name, qty) VALUES (1, 'one', 1), (2, 'two', 2), (3, 'three', 3), (3, 'three again', 4)")
        } catch {
            check("redshift live query: a table with a declared key that two rows share is made to check against", false, error.localizedDescription)
            try? await execute("DROP TABLE IF EXISTS \(table)")
            return
        }
        await checkRedshiftLiveQueryTable(run, dialect: dialect, ref: ref)
        await checkRedshiftLiveQueryPlans(run, dialect: dialect, ref: ref)
        do {
            try await execute("DROP TABLE IF EXISTS \(table)")
        } catch {
            check("redshift live query: the table checked against is dropped", false, error.localizedDescription)
        }
    }

    /// A table tab's pages and count, the table's details, a change found by the declared key, and the refusal of one that
    /// reached the two rows sharing it.
    private static func checkRedshiftLiveQueryTable(_ run: RedshiftLiveRun, dialect: RedshiftDialect, ref: RelationalObjectRef) async {
        let session = run.session
        let database = ref.database
        let table = dialect.qualifiedName(ref)
        let filtered = RelationalTableQuery(object: ref, whereClause: "qty < 4")
        var pages: [[String?]] = []
        var problem = ""
        for offset in [0, 2] {
            do {
                pages.append(try await session.query(dialect.pageSQL(filtered, offset: offset, limit: 2, identity: ["id"]), in: database).rows.map { $0.first ?? nil })
            } catch {
                problem = error.localizedDescription
            }
        }
        let count = (try? await session.query(dialect.countSQL(filtered), in: database))?.rows.first?.first ?? nil
        check("redshift live query: pages come in the key’s order without overlapping, filtered and cut by LIMIT and OFFSET, and Count Rows counts the filter’s rows",
              pages == [["1", "2"], ["3"]] && count == "3", "\(pages) \(count ?? "nil") \(problem)")

        let details: RelationalTableDetails
        do {
            details = try await dialect.catalog.details(of: ref, session: session)
        } catch {
            check("redshift live query: the table’s details are read", false, error.localizedDescription)
            return
        }
        check("redshift live query: the table’s details name its declared key, which a table tab finds rows by, and Redshift’s rules leave it to the shared ones",
              details.rowIdentity == ["id"] && RelationalTableModel.redshiftEditing(details) == nil, "\(details.rowIdentity)")

        let renamed = await submitRedshiftRows(RelationalRowChanges(updates: [redshiftRowKey(["id": "1"]): redshiftRowValues(["name": "uno"])]),
                                               to: details, kind: .update, dialect: dialect, session: session, database: database)
        let name = (try? await session.query("SELECT name FROM \(table) WHERE id = 1", in: database))?.rows.first?.first ?? nil
        check("redshift live query: a row found by its declared key changes, is read back by the key, and is committed",
              (try? renamed.get())?.last?.first?.rows.count == 1 && name == "uno",
              "\(name ?? "nil") \(redshiftSubmitFailure(renamed).map { $0.message(rowNumber: "Row 1") } ?? "")")

        let shared = await submitRedshiftRows(RelationalRowChanges(updates: [redshiftRowKey(["id": "3"]): redshiftRowValues(["name": "tres"])]),
                                              to: details, kind: .update, dialect: dialect, session: session, database: database)
        let threes = ((try? await session.query("SELECT name FROM \(table) WHERE id = 3 ORDER BY qty", in: database))?.rows ?? []).map { $0.first ?? nil }
        check("redshift live query: a change that reached the two rows sharing the declared key is rolled back, leaving both as they were",
              redshiftChangedRows(shared) == 2 && threes == ["three", "three again"],
              "\(threes) \(redshiftSubmitFailure(shared).map { $0.message(rowNumber: "Row 1") } ?? "no failure")")
    }

    /// Estimated and actual plans on a connection of its own: the actual one is checked by what the server recorded of
    /// the run (`checkRedshiftLiveActualPlan`), with the result cache as it was after. Then an actual plan's change, rolled
    /// back.
    private static func checkRedshiftLiveQueryPlans(_ run: RedshiftLiveRun, dialect: RedshiftDialect, ref: RelationalObjectRef) async {
        let table = dialect.qualifiedName(ref)
        let connection: any RedshiftConnection
        do {
            connection = try await run.session.openRedshiftConnection(to: ref.database)
        } catch {
            check("redshift live query: a connection opens for plans", false, error.localizedDescription)
            return
        }
        let query = "SELECT * FROM \(table) WHERE qty < 4 ORDER BY id"
        do {
            let estimated = try await dialect.explain(query, analyze: false, on: connection)
            check("redshift live query: an estimated plan is EXPLAIN’s, read into its steps, the table’s scan among them",
                  !estimated.plan.isActual && estimated.plan.nodes.contains { $0.symbol == "seqScan" && $0.object == ref.name },
                  "\(estimated.plan.nodes.map(\.operation))")
        } catch {
            check("redshift live query: an estimated plan is made", false, error.localizedDescription)
        }

        func cacheSetting() async -> String? {
            (try? await connection.query("SHOW enable_result_cache_for_session"))?.rows.first?.first ?? nil
        }
        let cacheBefore = await cacheSetting()
        do {
            let started = ContinuousClock.now
            let actual = try await dialect.explain(query, analyze: true, on: connection)
            let waited = ContinuousClock.now - started
            let cacheAfter = await cacheSetting()
            await checkRedshiftLiveActualPlan(actual, of: ref, waited: waited, cache: (cacheBefore, cacheAfter), dialect: dialect, on: connection)
        } catch {
            check("redshift live query: an actual plan is made", false, error.localizedDescription)
        }

        do {
            let change = try await dialect.explain("UPDATE \(table) SET qty = 10 WHERE id = 2", analyze: true, on: connection)
            let qty = (try? await connection.query("SELECT qty FROM \(table) WHERE id = 2"))?.rows.first?.first ?? nil
            let status = await connection.transactionStatus
            check("redshift live query: an actual plan of an UPDATE runs it in a transaction that’s rolled back, leaving the row as it was",
                  change.wasRolledBack && qty == "2" && status == .idle, "\(qty ?? "nil") \(status)")
        } catch {
            check("redshift live query: an actual plan of an UPDATE is made", false, error.localizedDescription)
        }
        await connection.close()
    }

    /// An actual plan of a read, checked by what the server holds for the run. When SYS_QUERY_EXPLAIN has the run's rows
    /// (a real account), the plan is the one recorded, the scan's rows among it. When it has none (the stand-in keeps no
    /// plans), the plan is the estimated one, shown once the deployment's waits have run out, with Redshift's note in its
    /// words. Either way the result cache is as it was. The check's name says which it was.
    private static func checkRedshiftLiveActualPlan(_ actual: RelationalPlanExplanation, of ref: RelationalObjectRef, waited: Duration,
                                                    cache: (before: String?, after: String?), dialect: RedshiftDialect,
                                                    on connection: any RedshiftConnection) async {
        let statement = actual.plan.statements.first
        let notes = statement?.warnings.map(\.message) ?? []
        let scan = actual.plan.nodes.first { $0.symbol == "seqScan" && $0.object == ref.name }
        let cacheKept = cache.after != nil && cache.after == cache.before
        let detail = "\(actual.plan.nodes.map { "\($0.operation) \($0.actualRows.map { String($0) } ?? "-")" }) \(cache.before ?? "nil") \(cache.after ?? "nil") "
            + "\(waited) \(notes)"
        guard let queryID = statement?.properties.first(where: { $0.name == "Query ID" }).flatMap({ Int64($0.value) }) else {
            check("redshift live query: an actual plan names the run’s query ID, by which the server keeps what it recorded of the run", false, detail)
            return
        }
        let recorded: Int
        do {
            let count = try await connection.query("SELECT COUNT(*) FROM sys_query_explain WHERE query_id = \(queryID)").rows.first?.first ?? nil
            recorded = count.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? 0
        } catch {
            check("redshift live query: the plan the server recorded of the run is looked for", false, error.localizedDescription)
            return
        }
        if recorded > 0 {
            check("redshift live query: the server recorded the run’s plan, so the actual plan shows it, the scan’s rows among it, and leaves the result cache as it was",
                  actual.plan.isActual && scan?.actualRows == 3 && cacheKept, detail)
        } else {
            let waits = RedshiftPlanWaits.standard(for: dialect.deployment).delays.reduce(Duration.zero, +)
            let seconds = dialect.deployment == .serverless ? 3 : 11
            check("redshift live query: the server kept no plan of the run, so the actual plan waits its time, then shows the estimated plan with Redshift’s note, and leaves the result cache as it was",
                  !actual.plan.isActual && scan != nil && scan?.actualRows == nil && waited >= waits && actual.results.first?.rows.count == 3 && cacheKept
                      && notes == ["Redshift hadn’t recorded the run’s plan after \(seconds) seconds: this is its estimated plan, with the figures Redshift had recorded."],
                  detail)
        }
    }

    // MARK: Helpers

    /// One of the made-up account's objects in dev's public schema.
    private static func redshiftSampleRef(_ name: String) -> RelationalObjectRef {
        RelationalObjectRef(database: "dev", schema: "public", name: name)
    }

    /// Waits for a table tab's structure and first page; whether both came without an error.
    private static func redshiftTableLoaded(_ table: RelationalTableModel) async -> Bool {
        _ = await waitFor(30) { (table.details != nil && table.ranQuery != nil && !table.isRunning) || table.runError != nil }
        return table.details != nil && table.ranQuery != nil && table.runError == nil
    }

    /// Runs a table tab's filter bar with this WHERE and ORDER BY, and waits for the page.
    private static func runRedshiftTable(_ table: RelationalTableModel, where condition: String, orderBy: String) async {
        table.whereClause = condition
        table.orderBy = orderBy
        table.readBarIntoBuilder()
        table.run()
        _ = await waitFor(30) { !table.isRunning && table.ranQuery?.whereClause == condition && table.ranQuery?.orderBy == orderBy }
    }

    /// A column's values in a tab's rows, in order.
    private static func redshiftValues(_ table: RelationalTableModel, column: Int) -> [String?] {
        table.grid.rows.map { $0.value(column) }
    }

    /// A made-up table's details, as the catalog reads them from Redshift: its columns with their types, and its keys.
    private static func redshiftSampleDetails(_ name: String) -> RelationalTableDetails? {
        guard let table = SampleRedshiftData.tables.first(where: { $0.database == "dev" && $0.schema == "public" && $0.name == name }) else { return nil }
        let columns = table.columns.enumerated().map { index, column in
            RelationalColumnInfo(name: column.name, position: index + 1, type: RelationalColumnType(name: column.type, category: column.category),
                                 isNullable: column.nullable)
        }
        let keys = table.constraints.compactMap { constraint -> RelationalConstraint? in
            switch constraint.kind {
            case .primaryKey: return RelationalConstraint(name: constraint.name, kind: .primaryKey, columns: constraint.columns)
            case .unique: return RelationalConstraint(name: constraint.name, kind: .unique, columns: constraint.columns)
            case .foreignKey: return nil
            }
        }
        return RelationalTableDetails(object: RelationalObject(ref: table.ref, kind: .table), columns: columns, constraints: keys)
    }

    /// Submits row changes as a table tab does (`RelationalTableModel.plannedStatements` and `runInTransaction`): the
    /// dialect's statements in one transaction, each UPDATE and DELETE checked to change one row. Returns each
    /// statement's results, or why nothing was saved.
    private static func submitRedshiftRows(_ changes: RelationalRowChanges, to table: RelationalTableDetails, kind: RelationalTableRowStatement.Kind,
                                           dialect: RedshiftDialect, session: any RelationalSession, database: String) async
        -> Result<[[RelationalResult]], any Error> {
        do {
            let statements = try dialect.rowChangeStatements(changes, table: table, literals: false).map { statement in
                RelationalTableRowStatement(row: 0, kind: kind, sql: statement.sql, parameters: statement.parameters)
            }
            return .success(try await RelationalTableModel.runInTransaction(statements, verbs: dialect.transactionVerbs, database: database,
                                                                            session: session, options: RelationalExecuteOptions()))
        } catch {
            return .failure(error)
        }
    }

    /// Why a submit saved nothing, when it was a statement's refusal or row count.
    private static func redshiftSubmitFailure(_ result: Result<[[RelationalResult]], any Error>) -> RelationalTableSubmitFailure? {
        guard case .failure(let error) = result else { return nil }
        return error as? RelationalTableSubmitFailure
    }

    /// The rows a submit's UPDATE or DELETE would have changed when it wasn't one, which rolled it back.
    private static func redshiftChangedRows(_ result: Result<[[RelationalResult]], any Error>) -> Int? {
        guard case .rowCount(let count, _)? = redshiftSubmitFailure(result)?.reason else { return nil }
        return count
    }

    /// A row as a table tab found it: its columns' values by name.
    private static func redshiftRowKey(_ values: [String: String?]) -> RelationalRowChanges.RowKey {
        RelationalRowChanges.RowKey(values: redshiftRowValues(values))
    }

    /// Columns' values by name, as a table tab's changes hold them.
    private static func redshiftRowValues(_ values: [String: String?]) -> [ScalarName: String?] {
        Dictionary(uniqueKeysWithValues: values.map { (ScalarName($0.key), $0.value) })
    }
}
#endif
