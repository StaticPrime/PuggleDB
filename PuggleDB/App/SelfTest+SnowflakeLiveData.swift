#if DEBUG
import AppKit
import PuggleDBKit

/// The Snowflake live self-test's areas that change the scratch database on the local Snowflake stand-in
/// (SelfTest+SnowflakeLive.swift): table tabs, structure changes, several tables selected in the sidebar, saved queries and
/// Save as Task.
extension SelfTest {
    // MARK: Table tabs

    /// A table tab's IDs, as its grid shows them.
    private static func snowflakeIDs(_ table: RelationalTableModel) -> [String] {
        guard let column = table.grid.columnIndex(named: "ID") else { return [] }
        return (0..<table.grid.rows.count).compactMap { table.grid.value(row: $0, column: column) }
    }

    /// Runs a table tab's query again and waits for its page.
    private static func runSnowflakeTable(_ table: RelationalTableModel, where clause: String, orderBy: String = "") async -> Bool {
        table.whereClause = clause
        table.orderBy = orderBy
        table.run()
        try? await Task.sleep(for: .milliseconds(30))
        return await waitFor(30) { !table.isRunning && table.ranQuery?.whereClause == clause && table.ranQuery?.orderBy == orderBy }
    }

    static func checkSnowflakeLiveTables(_ run: SnowflakeLiveRun) async {
        let workspace = run.workspace, open = run.open
        defer { workspace.closeTabs { $0.table != nil } }

        // Pages, filters and counts.
        let orders = workspace.openTable(run.ref("ORDERS"), in: open)
        let ready = await waitFor(30) { orders.details != nil && !orders.isRunning && orders.ranQuery != nil }
        let size = orders.pagination.pageSize
        let first = snowflakeIDs(orders)
        check("snowflake live table: a table tab reads a page of a table’s rows in key order, and changes them by its primary key",
              ready && orders.runError == nil && orders.editing == .full && first.count == min(size, 250) && first.first == "1"
                  && first.last == String(min(size, 250)), "\(first.count) rows, page size \(size) \(orders.runError ?? orders.detailsError ?? "")")
        orders.nextPage()
        try? await Task.sleep(for: .milliseconds(30))
        _ = await waitFor(30) { !orders.isRunning && orders.pagination.pageIndex == 1 }
        let second = snowflakeIDs(orders)
        check("snowflake live table: Next Page reads the rows after them", second.first == String(size + 1) && second.count == min(size, max(250 - size, 0)),
              "\(second.first ?? "none") \(second.count) \(orders.runError ?? "")")
        let filtered = await runSnowflakeTable(orders, where: "TOTAL > 150")
        let big = snowflakeIDs(orders)
        let sorted = await runSnowflakeTable(orders, where: "TOTAL > 150", orderBy: "TOTAL DESC")
        let biggest = snowflakeIDs(orders).first
        orders.countRows()
        let counted = await waitFor(30) { orders.exactTotal != nil && !orders.isCounting }
        check("snowflake live table: a filter and an order from the filter bar go into the page’s query, and the rows they find are counted",
              filtered && big.first == "101" && big.count == min(size, 150) && sorted && biggest == "250" && counted && orders.exactTotal == 150,
              "\(big.first ?? "none") \(biggest ?? "none") \(orders.exactTotal ?? -1) \(orders.runError ?? "")")
        _ = await runSnowflakeTable(orders, where: "NO_SUCH_COLUMN = 1")
        check("snowflake live table: a filter Snowflake refuses shows its error in the tab, in a sentence",
              orders.runError?.isEmpty == false && orders.runError?.contains("Error Domain") == false && orders.grid.rows.isEmpty,
              orders.runError ?? "no error")
        workspace.closeTabs { $0.table === orders }

        // Changes by key: one changed, one new, one deleted, in one transaction.
        let customers = workspace.openTable(run.ref("CUSTOMERS"), in: open)
        let shown = await waitFor(30) { customers.details != nil && !customers.isRunning && customers.grid.rows.count == 3 }
        guard shown, let name = customers.grid.columnIndex(named: "NAME"), let city = customers.grid.columnIndex(named: "CITY"),
              let id = customers.grid.columnIndex(named: "ID") else {
            check("snowflake live table: a table tab shows CUSTOMERS’ three rows", false, "\(customers.grid.rows.count) \(customers.runError ?? "")")
            return
        }
        func row(_ key: String) -> Int? { (0..<customers.grid.rows.count).first { customers.grid.value(row: $0, column: id) == key } }
        if let grace = row("2") { customers.grid.setValue("Grace Hopper", row: grace, column: name) }
        customers.grid.addRow(values: [id: "4", name: "Margaret", city: "Boston"])
        if let linus = row("3") { customers.grid.delete(rows: IndexSet(integer: linus)) }
        let submitted = await customers.submit()
        let renamed = await run.value("SELECT NAME FROM SHOP.CUSTOMERS WHERE ID = 2")
        let added = await run.value("SELECT CITY FROM SHOP.CUSTOMERS WHERE ID = 4")
        let gone = await run.value("SELECT COUNT(*) FROM SHOP.CUSTOMERS WHERE ID = 3")
        check("snowflake live table: a changed, a new and a deleted row are submitted together, each found by the primary key",
              submitted && renamed == "Grace Hopper" && added == "Boston" && gone == "0" && !customers.grid.hasChanges,
              "\(renamed ?? "nil") \(added ?? "nil") \(gone ?? "nil") \(customers.notice?.text ?? "")")

        // The exactly-one-row rule: a row deleted elsewhere since the page was read rolls the whole submit back.
        customers.refresh()
        try? await Task.sleep(for: .milliseconds(30))
        _ = await waitFor(30) { !customers.isRunning && customers.grid.rows.count == 3 }
        if let ada = row("1"), let grace = row("2") {
            customers.grid.setValue("Lisbon", row: ada, column: city)
            customers.grid.setValue("Oslo", row: grace, column: city)
        }
        let deletedElsewhere = await run.execute(["DELETE FROM SHOP.CUSTOMERS WHERE ID = 2"])
        let refused = await customers.submit()
        let kept = await run.value("SELECT CITY FROM SHOP.CUSTOMERS WHERE ID = 1")
        check("snowflake live table: when a row changed was deleted elsewhere, nothing is saved: the other row’s change is rolled back and the tab says which row",
              deletedElsewhere && !refused && kept == "Portland" && customers.notice?.isError == true
                  && customers.notice?.text.contains("wasn’t found") == true && customers.grid.hasChanges,
              "\(kept ?? "nil") \(customers.notice?.text ?? "no notice")")
        customers.revert()
        workspace.closeTabs { $0.table === customers }

        // A table without a primary key takes new rows only.
        let events = workspace.openTable(run.ref("EVENTS"), in: open)
        let eventsShown = await waitFor(30) { events.details != nil && !events.isRunning && events.grid.rows.count == 2 }
        let insertOnly = if case .insertOnly(let why) = events.editing { why.contains("no primary key") } else { false }
        var inserted = false
        if eventsShown, let kind = events.grid.columnIndex(named: "KIND"), let note = events.grid.columnIndex(named: "NOTE") {
            events.grid.delete(rows: IndexSet(integer: 0))
            let refusedDelete = !events.grid.rows[0].isDeleted && !events.grid.canEdit(row: 0, column: kind)
            events.grid.addRow(values: [kind: "walk", note: "third"])
            if refusedDelete, events.grid.hasChanges { inserted = await events.submit() }
        }
        let count = await run.value("SELECT COUNT(*) FROM SHOP.EVENTS")
        check("snowflake live table: a table without a primary key takes new rows, but no changes or deletes, and says why",
              eventsShown && insertOnly && inserted && count == "3", "\(events.editing) \(count ?? "nil") \(events.notice?.text ?? "")")
        workspace.closeTabs { $0.table === events }

        // A view's rows are read-only.
        let view = workspace.openTable(run.ref("BIG_ORDERS"), in: open)
        let viewShown = await waitFor(30) { view.details != nil && !view.isRunning && view.ranQuery != nil }
        let readOnly = if case .none = view.editing { true } else { false }
        check("snowflake live table: a view’s rows show read-only", viewShown && readOnly && view.runError == nil && !view.grid.rows.isEmpty,
              "\(view.editing) \(view.grid.rows.count) \(view.runError ?? "")")
    }

    // MARK: Structure

    static func checkSnowflakeLiveStructure(_ run: SnowflakeLiveRun) async {
        let workspace = run.workspace, open = run.open
        let ref = run.ref("CUSTOMERS")
        let structure = workspace.openStructure(ref, in: open)
        defer { workspace.closeTabs { $0.structure === structure } }
        _ = await waitFor(30) { structure.details != nil || structure.loadError != nil }
        guard let details = structure.details, let kind = structure.structureKind, let session = open.snowflakeSession, let dialect = open.dialect,
              let runner = RelationalConnectionChangeRunner(open) else {
            check("snowflake live structure: a table’s structure opens", false, structure.loadError ?? "")
            return
        }
        let settings = try? await kind.settings(of: details, session: session)
        check("snowflake live structure: a table’s structure reads its columns, primary key and kind without a warehouse, and can be changed",
              structure.sections == [.columns, .keys, .constraints, .storage] && structure.canChange && details.columns.map(\.name) == ["ID", "NAME", "CITY"]
                  && details.constraints.contains { $0.kind == .primaryKey && $0.columns == ["ID"] }
                  && settings?.storage.contains { $0.title == "Kind" && $0.value == "Permanent" } == true,
              "\(details.columns.map(\.name)) \((settings?.storage ?? []).map { "\($0.title)=\($0.value)" })")
        let rows = await run.value("SELECT COUNT(*) FROM SHOP.CUSTOMERS")

        /// Plans edits on the table as it is now, and runs them when they're made in place.
        func change(_ edits: [RelationalTableEdit]) async -> (plan: RelationalChangePlan?, ran: Bool, after: RelationalTableDetails?) {
            guard let now = try? await dialect.catalog.details(of: ref, session: session),
                  let plan = try? await kind.plan(edits, for: now, session: session) else { return (nil, false, nil) }
            var ran = false
            if !plan.requiresRebuild, !plan.statements.isEmpty {
                ran = (try? await runner.runChange(kind.change(for: plan, database: run.database))) != nil
            }
            return (plan, ran, try? await dialect.catalog.details(of: ref, session: session))
        }
        let add = await change([.addColumn(RelationalColumnDraft(name: "NICKNAME", type: "VARCHAR(40)"))])
        check("snowflake live structure: a new column is added in place with ALTER TABLE, the rows kept",
              add.ran && add.plan?.statements.first?.hasPrefix("ALTER TABLE") == true && add.after?.columns.map(\.name) == ["ID", "NAME", "CITY", "NICKNAME"]
                  && add.after?.columns.last?.type.name.hasPrefix("VARCHAR(40)") == true,
              (add.plan?.statements ?? []).joined(separator: " | ") + " \(add.after?.columns.map { "\($0.name) \($0.type.name)" } ?? [])")
        let rename = await change([.renameColumn(name: "NICKNAME", to: "PET_NAME")])
        check("snowflake live structure: a column is renamed in place", rename.ran && rename.plan?.requiresRebuild == false
              && rename.after?.columns.map(\.name) == ["ID", "NAME", "CITY", "PET_NAME"], (rename.plan?.statements ?? []).joined(separator: " | "))
        let drop = await change([.dropColumn(name: "PET_NAME")])
        let kept = await run.value("SELECT COUNT(*) FROM SHOP.CUSTOMERS")
        check("snowflake live structure: a column is dropped in place, and the table keeps its rows",
              drop.ran && drop.after?.columns.map(\.name) == ["ID", "NAME", "CITY"] && kept == rows && rows != nil,
              (drop.plan?.statements ?? []).joined(separator: " | ") + " \(rows ?? "nil") → \(kept ?? "nil")")

        // What ALTER TABLE can't do rebuilds the table, swapped in: the review shows it and says what it means.
        let move = await change([.moveColumn(name: "CITY", to: 1)])
        let statements = move.plan?.statements ?? []
        check("snowflake live structure: moving a column plans a rebuild that copies the rows into a new table and swaps it in, saying what that means",
              move.plan?.requiresRebuild == true && !move.ran && statements.contains { $0.contains(" SWAP WITH ") } && statements.contains { $0.hasPrefix("INSERT INTO") }
                  && move.plan?.notes.isEmpty == false, statements.joined(separator: " | "))
    }

    // MARK: Several tables

    static func checkSnowflakeLiveMultiSelect(_ run: SnowflakeLiveRun) async {
        typealias W = SnowflakeWindowController
        let controller = run.controller, open = run.open, window = run.window, workspace = run.workspace
        let explorer = controller.explorer, id = open.id
        workspace.closeTabs { _ in true }
        if open.explorerRoots == nil { await open.loadExplorerRoots() }
        let databases = await snowflakeChildren(snowflakeNode(.databases, in: open.explorerRoots ?? []), in: open)
        let schemas = await snowflakeChildren(snowflakeNode(.database, in: databases, titled: run.database), in: open)
        let folders = await snowflakeChildren(snowflakeNode(.schema, in: schemas, titled: "PILE"), in: open)
        let tables = await snowflakeChildren(snowflakeNode(.tables, in: folders), in: open)
        let views = await snowflakeChildren(snowflakeNode(.views, in: folders), in: open)
        let named = ["BALLS", "BONES", "TOYS"].compactMap { name in tables.first { $0.title == name } }
        guard named.count == 3, let view = views.first(where: { $0.title == "TOY_NAMES" }) else {
            check("snowflake live multiselect: the explorer lists PILE’s three tables and its view", false, (tables + views).map(\.title).joined(separator: ", "))
            return
        }
        let refs = named.compactMap(\.object)
        let rows = named.map { RelationalTreeSelection.node(id, $0) }
        func counts() async -> [String] {
            var found: [String] = []
            for table in ["BALLS", "BONES", "TOYS"] { found.append(await run.value("SELECT COUNT(*) FROM PILE.\(table)") ?? "?") }
            return found
        }
        defer {
            workspace.treeSelections = []
            workspace.treeSelection = .connection(id)
        }

        // Three tables selected, and their menu.
        let selected = await waitFor(5) {
            explorer.select(rows)
            return explorer.outline.selectedRowIndexes.count == 3
        }
        guard selected, let clicked = explorer.item(for: named[1].id, in: id) else {
            check("snowflake live multiselect: three tables are selected in the explorer", false, "\(explorer.outline.selectedRowIndexes.count) selected")
            return
        }
        explorer.prepareMenu(forRow: explorer.outline.row(forItem: clicked))
        let menu = NSMenu()
        explorer.build(menu, for: clicked)
        let titles = menu.items.map(\.title)
        var transferred: [RelationalObjectRef] = []
        if case .objects(let found)? = controller.selectedTransferItems?.items { transferred = found }
        check("snowflake live multiselect: three tables’ menu exports, copies, scripts, truncates and drops them, with Copy Names and Refresh for the three",
              ["Export…", "Copy Tables", "Generate Scripts…", "Truncate Tables…", "Drop…", "Copy Names", "Refresh"].allSatisfy(titles.contains)
                  && ["Rename Table…", "Duplicate Table…", "Show Dependencies"].allSatisfy { !titles.contains($0) }
                  && (menu.items.first { $0.title == "Refresh" }?.representedObject as? [RelationalExplorerItem])?.count == 3
                  && (menu.items.first { $0.title == "Copy Names" }?.representedObject as? [RelationalExplorerItem])?.count == 3,
              titles.joined(separator: " | "))
        check("snowflake live multiselect: …and the menu’s commands act on the three: Export, Copy, Generate Scripts, Truncate and Drop, not Rename",
              workspace.treeSelections == rows && controller.explorerHasKeyboard && transferred == refs
                  && isEnabled(#selector(W.exportDocuments(_:)), in: window) && isEnabled(#selector(W.copyTables(_:)), in: window)
                  && isEnabled(#selector(W.truncateTable(_:)), in: window) && isEnabled(#selector(W.dropTable(_:)), in: window)
                  && controller.generateScriptsPlace?.chosen.count == 3 && !isEnabled(#selector(W.renameTable(_:)), in: window),
              "\(workspace.treeSelections.count) selected, \(transferred.map(\.name))")
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("com.pugglesoft.puggledb.selftest.snowflake"))
        pasteboard.clearContents()
        if let place = controller.tablesToCopy { controller.copyTables(place.items, node: place.node, on: place.connection, to: pasteboard) }
        let copied = await waitFor(5) { RelationalTableClipboard.read(from: pasteboard)?.tables == refs }
        check("snowflake live multiselect: Copy Tables puts the three on the clipboard", copied)
        pasteboard.clearContents()

        // Truncate the three, in one review.
        explorer.select(rows)
        controller.truncateTable(nil)
        if let review = RelationalChangeState.shown, review.title == "Delete every row in 3 tables?" {
            _ = await waitFor(20) { review.warning?.hasPrefix("Reading") != true && !review.change.statements.isEmpty }
            let statements = review.change.statements
            review.typedName = review.confirmName ?? ""
            let ran = await review.run()
            let after = await counts()
            check("snowflake live multiselect: Truncate Tables… empties the three in one review, a TRUNCATE each",
                  statements == SnowflakeDialect().truncate(refs, options: []) && ran && after == ["0", "0", "0"],
                  (review.problem ?? "") + " \(after) " + statements.joined(separator: "; "))
            if RelationalChangeState.shown === review { review.close() }
            _ = await waitFor { window.attachedSheet == nil }
        } else {
            check("snowflake live multiselect: Truncate of three tables opens its review", false, RelationalChangeState.shown?.title ?? "none")
        }

        // Drop the three and the view, in one review.
        for kind in [SnowflakeExplorerKind.tables, .views] {
            if let folder = snowflakeNode(kind, in: folders) { _ = await snowflakeChildren(folder, in: open) }
        }
        let objects = named + [view]
        let objectsSelected = await waitFor(5) {
            explorer.select(objects.map { .node(id, $0) })
            return explorer.outline.selectedRowIndexes.count == 4
        }
        controller.dropTable(nil)
        if let review = RelationalChangeState.shown, review.title == "Drop 4 objects?" {
            _ = await waitFor(20) { review.warning?.hasPrefix("Reading") != true && !review.change.statements.isEmpty }
            let statements = review.change.statements
            review.typedName = review.confirmName ?? ""
            let ran = await review.run()
            let left = (try? await run.session.query("SHOW TABLES IN SCHEMA \(run.database).PILE", in: run.database))?.rows.count
            let viewsLeft = (try? await run.session.query("SHOW VIEWS IN SCHEMA \(run.database).PILE", in: run.database))?.rows.count
            let viewAt = statements.firstIndex { $0.hasPrefix("DROP VIEW") }, toysAt = statements.firstIndex { $0.hasPrefix("DROP TABLE") && $0.hasSuffix(".TOYS") }
            check("snowflake live multiselect: Drop… drops three tables and a view in one review, the view before the table it reads",
                  objectsSelected && ran && left == 0 && viewsLeft == 0 && statements.count == 4 && viewAt.map { view in toysAt.map { view < $0 } ?? false } == true,
                  (review.problem ?? "") + " \(left ?? -1) tables, \(viewsLeft ?? -1) views left: " + statements.joined(separator: "; "))
            if RelationalChangeState.shown === review { review.close() }
            _ = await waitFor { window.attachedSheet == nil }
        } else {
            check("snowflake live multiselect: Drop of four objects opens its review", false, RelationalChangeState.shown?.title ?? "none")
        }
    }

    // MARK: Saved queries

    static func checkSnowflakeLiveQueries(_ run: SnowflakeLiveRun) async {
        let app = run.app, workspace = run.workspace
        let script = "SELECT LABEL FROM OTHER.THINGS WHERE ID = 1;"
        let console = workspace.openConsole(in: run.open, database: run.database, script: script)
        _ = await waitFor(30) { console.serverConnection != nil }
        guard let support = console.support else {
            check("snowflake live queries: a Snowflake console saves its script", false)
            return
        }
        let state = SaveQueryState(body: support.queryBody(console.script), target: console.target, existing: nil, suggestedName: "\(console.database) query",
                                   queries: app.queries)
        var savedID: UUID?
        state.saved = { id in
            savedID = id
            console.markSaved(as: id)
        }
        state.save(asNew: false)
        let saved = savedID.flatMap { app.queries.library[$0] }
        check("snowflake live queries: Save Query keeps a console’s script as a Snowflake query, with its connection and database",
              saved?.body == .snowflake(script) && saved?.target?.connectionID == run.open.id && saved?.target?.database == run.database
                  && console.savedQueryID == savedID && savedID != nil, "\(String(describing: saved?.body)) \(saved?.target?.database ?? "nil")")
        workspace.closeTabs { $0.console === console }
        guard let saved else { return }

        let problem = workspace.load(saved)
        let opened = workspace.selectedTab?.console
        defer { workspace.closeTabs { $0.console === opened } }
        _ = await waitFor(30) { opened?.serverConnection != nil }
        var ran = false
        if let opened, opened !== console { ran = await runSnowflakeConsole(opened, opened.script) }
        check("snowflake live queries: opening a saved query puts it in a console on its database, where it runs",
              problem == nil && opened?.database == run.database && opened?.script == script && ran && opened?.results.first?.rows.first?.first == "kept",
              problem ?? opened.map(snowflakeMessages) ?? "no console")
        let history = app.queries.history.entries(kind: .snowflake, database: run.database)
        check("snowflake live queries: the history lists what ran on the database, newest first, as Snowflake queries",
              history.first?.body == .snowflake(script) && history.count >= 2, history.prefix(3).map(\.body.text).joined(separator: " | "))
    }

    // MARK: Save as Task

    static func checkSnowflakeLiveTasks(_ run: SnowflakeLiveRun) async {
        let app = run.app, workspace = run.workspace, window = run.window
        let script = "INSERT INTO OTHER.THINGS VALUES (2, 'from a task');"
        let console = workspace.openConsole(in: run.open, database: run.database, script: script)
        defer { workspace.closeTabs { $0.console === console } }
        _ = await waitFor(30) { console.serverConnection != nil }
        let before = Set(app.tasks.library.tasks.map(\.id))
        console.saveAsTask()
        let words = await answerSnowflakeAlert(on: window)
        _ = await waitFor(5) { app.tasks.library.tasks.contains { !before.contains($0.id) } }
        NSApp.windows.first { $0.identifier?.rawValue == "PuggleDBTasks" }?.close()
        guard let task = app.tasks.library.tasks.first(where: { !before.contains($0.id) }) else {
            check("snowflake live tasks: Save as Task… keeps the console’s script as a task", false, words ?? "no question asked")
            return
        }
        defer { app.tasks.edit { $0.remove([task.id]) } }
        var isScript = false
        if case .relationalScript(let job) = task.job, case .text(let text) = job.script {
            isScript = job.connectionID == run.open.id && job.database == run.database && text == script && job.stopsOnError
        }
        check("snowflake live tasks: Save as Task… asks for a name, then keeps the console’s script as a task on its connection and database, counted in statements",
              words?.contains("Save as Task") == true && task.name == "\(run.database) script" && isScript && app.tasks.unit(of: task.job) == .statements,
              "\(task.name) \(words ?? "")")
        app.tasks.run(task)
        _ = await waitFor(60) { app.tasks.library.lastRun(of: task.id) != nil }
        let last = app.tasks.library.lastRun(of: task.id)
        let label = await run.value("SELECT LABEL FROM OTHER.THINGS WHERE ID = 2")
        check("snowflake live tasks: the task runs the script on a session of its own, signing in with the saved password",
              last?.outcome == .succeeded && label == "from a task", "\(String(describing: last?.outcome)) \(last?.issues ?? []) \(label ?? "nil")")
    }

    /// Answers the alert in front of a window with its first button, once one is there, and returns its words.
    private static func answerSnowflakeAlert(on window: NSWindow) async -> String? {
        var alert: NSWindow?
        _ = await waitFor(5) {
            var front = window
            while let sheet = front.attachedSheet { front = sheet }
            if front !== window, front is NSPanel { alert = front }
            return alert != nil
        }
        guard let alert, let parent = alert.sheetParent else { return nil }
        func texts(in view: NSView?) -> [String] {
            guard let view else { return [] }
            return ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap { texts(in: $0) }
        }
        let words = texts(in: alert.contentView).joined(separator: "\n")
        parent.endSheet(alert, returnCode: .alertFirstButtonReturn)
        _ = await waitFor(2) { parent.attachedSheet !== alert }
        return words
    }
}
#endif
