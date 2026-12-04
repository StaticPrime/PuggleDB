#if DEBUG
import AppKit
import PuggleDBKit
import os

extension SelfTest {
    /// The PostgreSQL self-test's checks of the console (see SelfTest+Postgres.swift), on the sample database: running
    /// statements and pages of rows, Run All stopping at an error, notices, transactions, parameters, Stop, EXPLAIN,
    /// the history, completions, the choosers, a read-only connection's refusal, and Reconnect and Change Database as a
    /// role at its connection limit. It works in a table of its own, `selftest_console`, and as a role of its own,
    /// `puggledb_t_limited`, both dropped at the end.
    static func checkPostgresConsole(app: AppModel, controller: PostgresWindowController, connection: PostgresOpenConnection) async {
        guard let session = connection.session else { return }
        let workspace = controller.workspace
        func count() async -> String? {
            (try? await session.query("SELECT count(*) FROM selftest_console", in: "pugshop"))?.rows.first?.first ?? nil
        }
        _ = try? await session.execute("DROP TABLE IF EXISTS selftest_console; CREATE TABLE selftest_console (id integer PRIMARY KEY, note text)",
                                       in: "pugshop")

        // MARK: Opening
        let tab = workspace.openConsole(in: connection, database: "pugshop", script: "SELECT id, name FROM customers ORDER BY id;")
        guard let console = tab.console else {
            check("a console opens in a tab", false)
            return
        }
        check("a console opens in a tab of its own on its database", workspace.selectedTab === tab && tab.title == "Console" && console.database == "pugshop")
        let ready = await waitFor(10) { console.connectionState == .ready }
        check("the console opens a connection of its own", ready, "\(console.connectionState)")
        guard ready else { return }
        check("the console reads its search path, `$user` resolved", await waitFor { console.searchPath == ["public"] },
              console.searchPath.joined(separator: ", "))

        // MARK: A SELECT
        await run(console, "SELECT id, name FROM customers ORDER BY id;")
        let customers = console.results.first
        check("Run runs the statement at the cursor, its rows in a result tab that shows itself",
              console.results.count == 1 && customers?.rows.count == 40 && customers?.columns.map(\.name) == ["id", "name"]
                  && customers.map { console.pane == .result($0.id) } == true && customers?.title == "customers · line 1",
              "\(console.results.map(\.title)) \(customers?.rows.count ?? -1)")
        check("its rows are as the server sent them", customers?.rows.first == ["1", "Ava Thompson"], "\(customers?.rows.first ?? [])")
        if let customers {
            _ = await waitFor(5) { console.relation(of: customers) != nil }
            customers.grid.relation = console.relation(of: customers)
            customers.grid.select(rows: [0])
            let inserts = customers.text(.sqlInsert)
            check("rows copied as SQL INSERTs name the table they came from",
                  inserts == "INSERT INTO public.customers (id, name) VALUES (1, 'Ava Thompson');", inserts)
            customers.grid.select(rows: [])
            check("…and with none selected, every row fetched is copied", customers.text(.csv).split(separator: "\r\n").count == 41)
        }
        check("Output logs the statement with its command tag and time",
              console.log.last?.status == .succeeded("SELECT 40") && console.log.last?.duration != nil && console.log.last?.line == 1,
              "\(String(describing: console.log.last))")
        let page = console.pageSize
        await run(console, "SELECT n FROM generate_series(1, \(page * 2 + 20)) AS n;")
        let series = console.results.first
        check("a result brings the first page, Settings' page size, with more to load",
              series?.rows.count == page && series?.hasMore == true && console.log.last?.status == .succeeded("First \(page) rows"),
              "\(series?.rows.count ?? -1) \(String(describing: console.log.last?.status))")
        if let series {
            var titles = console.exportChoices(for: series).map(\.title)
            let rerun = console.exportChoices(for: series).first.map { choice in
                if case .query(let sql, let database) = choice.source { sql.contains("generate_series") && database == console.database } else { false }
            } ?? false
            check("Export offers every row of a statement with more rows to load, or the rows fetched",
                  titles == ["Every row of the statement", "The first \(page) rows, as fetched"] && rerun, "\(titles)")
            series.grid.select(rows: [0, 1])
            titles = console.exportChoices(for: series).map(\.title)
            check("…and the rows selected", titles == ["Every row of the statement", "The 2 selected rows", "The first \(page) rows, as fetched"], "\(titles)")
            series.grid.select(rows: [])
            console.loadMore(series)
            _ = await waitFor(10) { !console.isBusy }
            check("Load More runs the statement again for the next page",
                  series.rows.count == page * 2 && series.rows[page] == ["\(page + 1)"] && series.hasMore, "\(series.rows.count) \(series.loadError ?? "")")
            console.loadMore(series)
            _ = await waitFor(10) { !console.isBusy }
            check("…until every row is in", series.rows.count == page * 2 + 20 && !series.hasMore && series.commandTag == "SELECT \(page * 2 + 20)",
                  "\(series.rows.count) \(series.commandTag)")
            let choices = console.exportChoices(for: series)
            let all: Bool = if case .rows(_, let rows, _)? = choices.first?.source { rows.count == page * 2 + 20 } else { false }
            check("…when every row is in, Export offers the rows themselves", choices.map(\.title) == ["The \(page * 2 + 20) rows"] && all,
                  "\(choices.map(\.title))")
        }

        // MARK: Run All
        let script = """
            INSERT INTO selftest_console VALUES (1, 'one');
            INSERT INTO selftest_missing VALUES (2);
            INSERT INTO selftest_console VALUES (3, 'three');
            """
        let before = console.log.count
        await run(console, script, all: true)
        let entries = Array(console.log.dropFirst(before))
        var failedCode: String?
        if case .failed(let failure)? = entries.last?.status { failedCode = failure.code }
        check("Run All runs the statements in order and stops at the first error",
              entries.count == 2 && entries.first?.status == .succeeded("INSERT 0 1") && failedCode == "42P01" && entries.last?.line == 2,
              entries.map { "\($0.status)" }.joined(separator: " / "))
        check("…so the statement after it never ran", await count() == "1")
        let missing = (script as NSString).range(of: "selftest_missing")
        check("the error is underlined where it happened, its line and column said", console.problem?.range == missing
              && console.problem?.message.hasPrefix("Line 2, column 13: ") == true, "\(String(describing: console.problem))")

        // MARK: Notices
        await run(console, "DO $$ BEGIN RAISE NOTICE 'pugs: %', 42; RAISE WARNING 'careful'; END $$;")
        check("notices (RAISE NOTICE and friends) go with their statement in Output",
              console.log.last?.notices.map(\.message) == ["pugs: 42", "careful"] && console.log.last?.notices.map(\.severity) == ["NOTICE", "WARNING"]
                  && console.log.last?.status == .succeeded("DO"),
              "\(console.log.last?.notices.map(\.message) ?? [])")

        // MARK: Notifications
        await run(console, "LISTEN selftest_channel;")
        _ = try? await session.execute("NOTIFY selftest_channel, 'woof'", in: "pugshop")
        check("a LISTENing console logs the notifications it hears",
              await waitFor(5) { console.log.last?.text.contains("“selftest_channel”") == true && console.log.last?.text.contains("“woof”") == true },
              console.log.last?.text ?? "")
        await run(console, "UNLISTEN *;")

        // MARK: Transactions
        console.setAutoCommit(false)
        await run(console, "INSERT INTO selftest_console VALUES (10, 'kept');")
        let began = console.log.suffix(2).first?.text == "BEGIN" && console.log.suffix(2).first?.status == .succeeded("BEGIN")
        check("with auto-commit off, BEGIN goes before the first statement and the transaction stays open",
              began && console.transactionStatus == .inTransaction && console.hasOpenTransaction)
        check("…where other connections don't see its changes yet", await count() == "1")
        console.commit()
        _ = await waitFor(10) { !console.isBusy }
        let committed = await count()
        check("Commit ends the transaction, and other connections see its changes",
              console.transactionStatus == .idle && console.log.last?.status == .succeeded("COMMIT") && committed == "2", committed ?? "")
        await run(console, "DELETE FROM selftest_console;")
        check("the next statement starts another transaction", console.transactionStatus == .inTransaction && console.log.last?.status == .succeeded("DELETE 2"))
        console.rollBack()
        _ = await waitFor(10) { !console.isBusy }
        let rolledBack = await count()
        check("Roll Back undoes the transaction's changes", console.transactionStatus == .idle && rolledBack == "2", rolledBack ?? "")
        await run(console, "SELECT 1 / 0;")
        check("a statement that fails leaves the transaction failed, to be rolled back", console.transactionStatus == .failed)
        await run(console, "SELECT 1;")
        var aborted = false
        if case .failed(let failure)? = console.log.last?.status { aborted = failure.code == "25P02" }
        check("…and nothing more runs in it", aborted)
        console.rollBack()
        _ = await waitFor(10) { !console.isBusy }
        console.setAutoCommit(true)
        check("rolled back, auto-commit can come back on", console.transactionStatus == .idle && console.isAutoCommit)
        await run(console, "BEGIN;")
        _ = await waitFor(5) { console.transactionStatus == .inTransaction }
        workspace.closeTab(tab.id)
        let asks = await waitFor(5) { controller.window?.attachedSheet != nil }
        check("closing a console with a transaction open asks first", asks && workspace.tabs.contains { $0 === tab })
        if let sheet = controller.window?.attachedSheet {
            // Cancel: the console stays, its transaction open.
            controller.window?.endSheet(sheet, returnCode: NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + 2))
        }
        _ = await waitFor(5) { controller.window?.attachedSheet == nil }
        try? await Task.sleep(for: .milliseconds(100))
        check("…and Cancel keeps it open", workspace.tabs.contains { $0 === tab } && console.transactionStatus == .inTransaction)
        console.rollBack()
        _ = await waitFor(10) { !console.isBusy }

        // MARK: Parameters
        var asked: PostgresParameterRequest?
        console.parameterPrompt = { request, _ in
            asked = request
            return ["$1": "3", ":name": "Sofia Fischer", ":\"column\"": "email"]
        }
        await run(console, "SELECT :\"column\" FROM customers WHERE id = $1 AND name = :name;")
        check("parameters are asked for: $1, :name and :\"name\"",
              asked == PostgresParameterRequest(positional: 1, valueNames: ["name"], identifierNames: ["column"]), "\(String(describing: asked))")
        check("…values sent apart from the SQL, names written in", console.results.first?.columns.map(\.name) == ["email"]
              && console.results.first?.rows == [["sofia.fischer@pugmail.example"]], "\(console.results.first?.rows ?? [])")
        check("…and remembered for next time", console.parameterValues["$1"] == "3" && console.parameterValues[":name"] == "Sofia Fischer")
        let logged = console.log.count
        console.parameterPrompt = { _, _ in nil }
        await run(console, "SELECT $1::int;")
        check("cancelling the parameters runs nothing", console.log.count == logged)
        console.parameterPrompt = { _, _ in ["$1": nil] }
        await run(console, "SELECT $1::int IS NULL AS missing;")
        check("a parameter can be NULL", console.results.first?.rows == [["t"]], "\(console.results.first?.rows ?? [])")
        console.parameterPrompt = nil

        // MARK: Stop
        console.script = "SELECT pg_sleep(30);"
        console.editorSelection = NSRange(location: 0, length: 0)
        console.runAtCursor()
        _ = await waitFor(5) { console.log.last?.status == .running && console.log.last?.text == "SELECT pg_sleep(30);" }
        try? await Task.sleep(for: .milliseconds(300))
        let stopping = Date()
        console.stop()
        let stopped = await waitFor(8) { !console.isBusy }
        check("Stop cancels a long statement on the server", stopped && console.log.last?.status == .stopped && Date().timeIntervalSince(stopping) < 8,
              "\(String(describing: console.log.last?.status))")
        await run(console, "SELECT 'still here' AS answer;")
        check("…and the console's connection goes on", console.results.first?.rows == [["still here"]])

        // MARK: Reconnect
        await run(console, "CREATE TEMPORARY TABLE selftest_session (id integer);")
        let process = console.serverConnection?.processID
        console.reconnect()
        _ = await waitFor(10) { console.connectionState == .ready && console.serverConnection.map { $0.processID != process } == true }
        await run(console, "SELECT pg_catalog.to_regclass('pg_temp.selftest_session') IS NULL AS gone;")
        check("Reconnect starts the console's session over on a new connection",
              console.serverConnection?.processID != process && console.results.first?.rows == [["t"]], "\(console.results.first?.rows ?? [])")

        // MARK: EXPLAIN
        console.script = "SELECT * FROM customers WHERE vip ORDER BY name;"
        console.editorSelection = NSRange(location: 0, length: 0)
        console.explain(analyze: false)
        _ = await waitFor(10) { !console.isBusy }
        let plain = console.plan?.plan
        check("Explain reads the plan into a tree, shown in the Plan pane",
              plain != nil && console.pane == .plan && console.plan?.analyze == false && plain?.nodes.contains { $0.relation == "customers" } == true
                  && plain?.root.actualTotalTime == nil, console.plan?.error ?? "")
        console.script = "UPDATE selftest_console SET note = 'changed' WHERE id = 1;"
        console.explain(analyze: true)
        _ = await waitFor(10) { !console.isBusy }
        let analyzed = console.plan?.plan
        let note = (try? await session.query("SELECT note FROM selftest_console WHERE id = 1", in: "pugshop"))?.rows.first?.first ?? nil
        check("Explain Analyze of a change runs it in a transaction that's rolled back, and says so",
              analyzed?.executionTime != nil && analyzed?.root.nodeType == "Update" && console.plan?.rolledBack == true && note == "one"
                  && console.transactionStatus == .idle, console.plan?.error ?? "\(String(describing: note))")
        check("Explain Analyze times each step on its own", analyzed?.nodes.allSatisfy { $0.exclusiveTime != nil } == true)

        // In the console's open transaction, an explain that fails goes back to a savepoint: the transaction goes on,
        // with its change. In a failed one, explaining is refused, saying why.
        await run(console, "BEGIN;")
        await run(console, "UPDATE selftest_console SET note = 'kept' WHERE id = 1;")
        for analyze in [false, true] {
            console.script = "SELECT * FROM selftest_no_such_table;"
            console.explain(analyze: analyze)
            _ = await waitFor(10) { !console.isBusy }
            let failure = console.plan?.error
            await run(console, "SELECT note FROM selftest_console WHERE id = 1;")
            check("Explain\(analyze ? " Analyze" : "") that fails in the console's open transaction leaves the transaction going, with its change",
                  failure?.contains("selftest_no_such_table") == true && console.transactionStatus == .inTransaction && console.results.first?.rows == [["kept"]],
                  "\(failure ?? "made") · \(console.transactionStatus) · \(console.results.first?.rows ?? [])")
        }
        await run(console, "SELECT 1 / 0;")
        console.script = "SELECT * FROM customers;"
        console.explain(analyze: false)
        _ = await waitFor(10) { !console.isBusy }
        check("…and in a failed transaction, Explain says to roll it back first",
              console.plan?.error == "The console’s transaction failed, so nothing more runs in it. Roll it back, then explain again.", console.plan?.error ?? "made")
        console.rollBack()
        _ = await waitFor(10) { !console.isBusy }

        // MARK: History
        let history = app.queries.history.entries(kind: .postgreSQL, database: "pugshop")
        check("every run goes into the history, with its connection and database",
              history.contains { $0.body == .postgreSQL("SELECT pg_sleep(30);") && $0.target.connectionID == connection.id }
                  && history.contains { $0.body == .postgreSQL(script) })

        // MARK: Completions
        console.script = "SELECT  FROM customers c WHERE c."
        let cursor = (console.script as NSString).length
        _ = await waitFor(10) { !console.completions(cursor: 7).items.isEmpty && console.completionCatalog.columns.keys.contains { $0.name == "customers" } }
        let columns = console.completions(cursor: cursor).items.map(\.text)
        check("completions offer the tables, and the columns of those the statement uses, once loaded",
              columns.contains("email") && console.completions(cursor: 7).items.contains { $0.text == "email" }
                  && PostgresSQL.completions(in: "SELECT * FROM cus", cursor: 17, catalog: console.completionCatalog).completions.items.contains { $0.text == "customers" },
              columns.prefix(8).joined(separator: ", "))

        // MARK: Editing
        if await waitFor(5, { console.editor != nil }) {
            console.script = "select id,name from customers where vip"
            _ = await waitFor(2) { console.editor?.string == console.script }
            console.editor?.setSelectedRange(NSRange(location: 0, length: 0))
            console.formatSQL()
            check("Format lays the statement out", console.script == PostgresSQL.format("select id,name from customers where vip")
                  && console.script != "select id,name from customers where vip", console.script)
            // The change's undo group closes as the run loop turns.
            try? await Task.sleep(for: .milliseconds(100))
            console.editor?.undoManager?.undo()
            check("…and Undo takes it back", console.script == "select id,name from customers where vip", console.script)
            console.script = "SELECT 1;\nSELECT 2;"
            _ = await waitFor(2) { console.editor?.string == console.script }
            console.editor?.setSelectedRange(NSRange(location: 0, length: 12))
            console.toggleComment()
            check("Comment puts -- before the selected lines", console.script == "-- SELECT 1;\n-- SELECT 2;", console.script)
            console.editor?.setSelectedRange(NSRange(location: 0, length: (console.script as NSString).length))
            console.toggleComment()
            check("…and Uncomment takes it off", console.script == "SELECT 1;\nSELECT 2;", console.script)
        } else {
            check("the console's editor is on screen", false)
        }

        // MARK: The choosers
        _ = await waitFor(10) { console.schemas.contains("analytics") }
        console.setSchema("analytics")
        _ = await waitFor(10) { !console.isBusy }
        check("the schema chooser puts a schema first in the search path, public after it",
              console.searchPath == ["analytics", "public"] && console.currentSchema == "analytics", console.searchPath.joined(separator: ", "))
        console.setSchema(nil)
        _ = await waitFor(10) { !console.isBusy }
        check("…and goes back to the connection's own", console.searchPath == ["public"], console.searchPath.joined(separator: ", "))
        await checkConsoleSchemaWrittenTwoWays(console, session: session)
        console.switchDatabase(to: "postgres")
        _ = await waitFor(10) { console.database == "postgres" && console.connectionState == .ready }
        await run(console, "SELECT current_database();")
        check("the database chooser opens the console on another database", console.results.first?.rows == [["postgres"]] && tab.database == "postgres",
              "\(console.results.first?.rows ?? [])")

        // MARK: A read-only connection
        if let profile = connection.saved.postgreSQL {
            var readOnly = profile
            readOnly.id = PostgresProfile.ID(UUID())
            readOnly.name = "Self-Test Read-Only PostgreSQL"
            readOnly.isReadOnly = true
            let saved = SavedConnection(postgreSQL: readOnly)
            try? await app.library.save(saved, secrets: ConnectionSecrets())
            let open = workspace.connect(saved)
            if await waitFor(10, { open.session != nil }) {
                let readOnlyTab = workspace.openConsole(in: open, database: "pugshop")
                if let guarded = readOnlyTab.console, await waitFor(10, { guarded.connectionState == .ready }) {
                    await run(guarded, "DELETE FROM selftest_console;")
                    var refused = false
                    if case .refused? = guarded.log.last?.status { refused = true }
                    let kept = await count()
                    check("a read-only connection's console refuses a statement that changes data, with a sentence",
                          refused && guarded.problem?.message.contains("read-only") == true && kept == "2", kept ?? "")
                    await run(guarded, "SELECT count(*) FROM selftest_console;")
                    check("…and runs one that only reads", guarded.results.first?.rows == [["2"]])
                    guarded.script = "DELETE FROM selftest_console;"
                    guarded.explain(analyze: true)
                    check("…and won't Explain Analyze a change", guarded.plan?.error?.contains("read-only") == true)
                } else {
                    check("a read-only connection's console connects", false)
                }
            } else {
                check("a read-only PostgreSQL connection connects", false)
            }
            workspace.disconnect(saved.id)
            await app.library.delete([saved.id])
        }

        // MARK: Reconnect and Change Database at a role's connection limit
        let limited = "puggledb_t_limited"
        func backends() async -> [[String?]]? {
            (try? await session.query("SELECT count(*)::text FROM pg_catalog.pg_stat_activity WHERE usename = $1", parameters: [limited], in: "pugshop"))?.rows
        }
        if let profile = connection.saved.postgreSQL, (try? await session.execute("DROP ROLE IF EXISTS \(limited); CREATE ROLE \(limited) LOGIN", in: "pugshop")) != nil {
            var asRole = profile
            asRole.id = PostgresProfile.ID(UUID())
            asRole.name = "Self-Test Limited PostgreSQL"
            asRole.username = limited
            let saved = SavedConnection(postgreSQL: asRole)
            try? await app.library.save(saved, secrets: ConnectionSecrets())
            let open = workspace.connect(saved)
            /// The role at its limit with what it has open, the console's connection one of them, whose process drops 400
            /// temporary tables first when it ends.
            func atLimit(_ console: PostgresConsoleModel) async -> Int32? {
                await run(console, "DO $$ BEGIN FOR i IN 1..400 LOOP EXECUTE format('CREATE TEMPORARY TABLE selftest_t%s (a integer PRIMARY KEY)', i); END LOOP; END $$;")
                let count = await backends()?.first?.first ?? nil
                _ = try? await session.execute("ALTER ROLE \(limited) CONNECTION LIMIT \(count ?? "1")", in: "pugshop")
                return console.serverConnection?.processID
            }
            if await waitFor(10, { open.session != nil }), let limitedConsole = workspace.openConsole(in: open, database: "pugshop").console,
               await waitFor(10, { limitedConsole.connectionState == .ready }) {
                var process = await atLimit(limitedConsole)
                limitedConsole.reconnect()
                check("Reconnect as a role at its connection limit gets a connection, while the old one’s process drops its temporary tables",
                      await waitFor(10) { limitedConsole.connectionState == .ready && limitedConsole.serverConnection.map { $0.processID != process } == true },
                      "\(limitedConsole.connectionState)")
                process = await atLimit(limitedConsole)
                limitedConsole.switchDatabase(to: "postgres")
                check("…and so does Change Database",
                      await waitFor(10) {
                          limitedConsole.connectionState == .ready && limitedConsole.serverConnection.map { $0.processID != process && $0.database == "postgres" } == true
                      }, "\(limitedConsole.connectionState)")
            } else {
                check("a console as a role of its own connects", false)
            }
            _ = try? await session.execute("ALTER ROLE \(limited) CONNECTION LIMIT -1", in: "pugshop")
            workspace.disconnect(saved.id)
            await app.library.delete([saved.id])
            var waits = 0
            while await backends() != [["0"]], waits < 50 {
                waits += 1
                try? await Task.sleep(for: .milliseconds(200))
            }
            _ = try? await session.execute("DROP ROLE IF EXISTS \(limited)", in: "pugshop")
        }

        // MARK: COPY with its data
        console.switchDatabase(to: "pugshop")
        _ = await waitFor(10) { console.database == "pugshop" && console.connectionState == .ready }
        await run(console, "COPY selftest_console (id, note) FROM stdin;\n20\ttwenty\n21\ttwenty-one\n\\.\nSELECT count(*) FROM selftest_console;", all: true)
        check("a COPY … FROM stdin copies the data lines after it, as a dump has them",
              console.log.suffix(2).first?.status == .succeeded("COPY 2") && console.results.first?.rows == [["4"]],
              "\(console.log.suffix(2).map(\.status)) \(console.results.first?.rows ?? [])")
        await run(console, "COPY selftest_console (id, note) FROM stdin;\r\n22\ttwenty-two\r\n\\.\r\nCOPY selftest_console (id, note) FROM stdin;\r23\ttwenty-three\r\\.\r"
                  + "SELECT count(*) FROM selftest_console;", all: true)
        check("…with its lines ended by a carriage return and a line feed, or by a carriage return alone, as the server reads them",
              console.log.suffix(3).prefix(2).map(\.status) == [.succeeded("COPY 1"), .succeeded("COPY 1")] && console.results.first?.rows == [["6"]],
              "\(console.log.suffix(3).map(\.status)) \(console.results.first?.rows ?? [])")

        // MARK: Closing
        workspace.closeTab(tab.id)
        check("closing a console with no transaction open closes it straight away", !workspace.tabs.contains { $0 === tab })
        _ = try? await session.execute("DROP TABLE IF EXISTS selftest_console", in: "pugshop")
    }

    /// Two schemas whose names differ only in how an accent is written: putting the other first in the search path is
    /// a change the header sees, and it shows the one put first, as it's written. The schemas are dropped after.
    private static func checkConsoleSchemaWrittenTwoWays(_ console: PostgresConsoleModel, session: any PostgresSession) async {
        let schema = writtenTwoWays("puggledb_selftest_s")
        let (composed, decomposed) = (PostgresSQL.quoteIdentifier(schema.composed), PostgresSQL.quoteIdentifier(schema.decomposed))
        let dropped = "DROP SCHEMA IF EXISTS \(composed); DROP SCHEMA IF EXISTS \(decomposed)"
        _ = try? await session.execute(dropped, in: console.database)
        guard (try? await session.execute("CREATE SCHEMA \(composed); CREATE SCHEMA \(decomposed)", in: console.database)) != nil else {
            check("the console: two schemas whose names differ only in how an accent is written are made", false)
            return
        }
        func isFirst(_ name: String) -> Bool { console.currentSchema.map { Array($0.utf8) == Array(name.utf8) } == true }
        console.setSchema(schema.composed)
        let first = await waitFor(10) { !console.isBusy && isFirst(schema.composed) }
        let seen = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = console.currentSchema } onChange: { seen.withLock { $0 = true } }
        console.setSchema(schema.decomposed)
        let moved = await waitFor(10) { !console.isBusy && isFirst(schema.decomposed) }
        check("the console: putting first in the search path the schema whose name is written the other way is a change the header sees, and it shows that one",
              first && moved && seen.withLock { $0 }, console.searchPath.map { "\($0.unicodeScalars.count) scalars" }.joined(separator: ", "))
        console.setSchema(nil)
        _ = await waitFor(10) { !console.isBusy }
        _ = try? await session.execute(dropped, in: console.database)
    }

    /// Puts a script in the console and runs it (the statement at the start, or all of them), and waits until it's done.
    private static func run(_ console: PostgresConsoleModel, _ script: String, all: Bool = false) async {
        console.script = script
        console.editorSelection = NSRange(location: 0, length: 0)
        if all { console.runAll() } else { console.runAtCursor() }
        _ = await waitFor(15) { !console.isBusy }
    }
}
#endif
