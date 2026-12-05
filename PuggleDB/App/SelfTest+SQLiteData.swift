#if DEBUG
import AppKit
import PuggleDBKit

/// SQLite's rows and the work done with them, on the sample database "Pug Shop (SQLite)": table tabs (rows found by
/// rowid, changes submitted together, a view changed through its INSTEAD OF trigger, read-only virtual tables), a
/// console's transaction, the explorer's changes, Query Code, and tasks (a dump, a restore, an export, maintenance and a
/// backup, with the Tasks window's editor). Part of the SQLite self-test; check names start "sqlite data: ".
extension SelfTest {
    static func checkSQLiteData(app: AppModel, from mongoWindow: MainWindowController) async {
        guard let mongoNSWindow = mongoWindow.window,
              let saved = app.library.connections.first(where: { $0.kind == .sqlite && $0.displayName == SampleSQLite.name }) else { return }
        defer {
            MenuBuilder.follow(.mongoDB)
            mongoWindow.bringForward()
        }
        guard let controller = app.connect(saved, from: mongoNSWindow, inNewWindow: false) as? SQLiteWindowController, let nsWindow = controller.window,
              let open = controller.workspace.connection(saved.id) else { return }
        defer {
            controller.workspace.disconnect(saved.id)
            nsWindow.close()
        }
        guard await waitFor(15, { open.sqliteSession != nil }), let session = open.sqliteSession, let dialect = open.dialect as? SQLiteDialect else {
            check("sqlite data: the sample opens in a SQLite window", false, "\(open.state)")
            return
        }
        func value(_ sql: String) async -> String? { (try? await session.query(sql, in: "main"))?.rows.first?.first ?? nil }
        func execute(_ sql: String) async -> Bool { (try? await session.execute(sql, in: "main")) != nil }
        let workspace = controller.workspace

        await checkSQLiteTableTabs(workspace: workspace, open: open, value: value, execute: execute)
        await checkSQLiteConsoleTransaction(workspace: workspace, open: open, value: value)
        await checkSQLiteExplorerChanges(open: open, dialect: dialect, value: value, execute: execute)

        let code = SQLiteConsoleScripts.queryCode(sql: "SELECT name FROM customers WHERE id = ?", parameters: [RelationalParameter(name: "?1", value: "1")],
                                                  connection: saved, language: "python") ?? ""
        check("sqlite data: Query Code writes a statement as a program in nine languages, opening the connection’s file",
              SQLiteConsoleScripts.queryCodeLanguages.count == 9 && code.contains("sqlite3") && code.contains("Pug Shop.sqlite"), String(code.prefix(120)))

        await checkSQLiteTasks(app: app, saved: saved, value: value)
        workspace.closeTabs { _ in true }
    }

    // MARK: Table tabs

    private static func checkSQLiteTableTabs(workspace: RelationalWorkspaceModel, open: RelationalOpenConnection, value: (String) async -> String?,
                                             execute: (String) async -> Bool) async {
        let made = await execute("CREATE TABLE pug_notes (body TEXT, stars INTEGER); INSERT INTO pug_notes VALUES ('Good walk', 4), ('Muddy paws', 2);")
        let notes = workspace.openTable(RelationalObjectRef(database: "main", schema: "", name: "pug_notes"), in: open)
        let ready = await waitFor(20) { notes.details != nil && !notes.isRunning && notes.grid.rows.count == 2 }
        guard made, ready, let stars = notes.grid.columnIndex(named: "stars"), let body = notes.grid.columnIndex(named: "body") else {
            check("sqlite data: a table tab shows a table’s rows", false, "\(notes.grid.rows.count) \(notes.runError ?? "")")
            return
        }
        let first = notes.grid.columns.first
        var isFull = false
        if case .full = notes.editing { isFull = true }
        check("sqlite data: a table without a key shows its rowid first, as its key, never written, and its rows can be changed",
              first?.column.name == "rowid" && first?.isPrimaryKey == true && !notes.grid.canEdit(row: 0, column: 0) && isFull
                  && notes.grid.canEdit(row: 0, column: stars), "\(first?.column.name ?? "none") \(notes.editing)")
        let changed = notes.grid.setValue("5", row: 0, column: stars) == nil
        let added = notes.grid.addRow(values: [body: "Squeaky toy", stars: "3"])
        notes.grid.delete(rows: IndexSet(integer: 1))
        let submitted = await notes.submit()
        let rows = await value("SELECT group_concat(body || ':' || stars, ',') FROM (SELECT body, stars FROM pug_notes ORDER BY rowid)")
        check("sqlite data: a table tab’s changed, added and deleted rows go in together", changed && added >= 0 && submitted
              && rows == "Good walk:5,Squeaky toy:3", rows ?? "nil")

        // A view changes only through its INSTEAD OF triggers.
        let viewRef = RelationalObjectRef(database: "main", schema: "", name: "open_orders")
        let plain = workspace.openTable(viewRef, in: open)
        _ = await waitFor(20) { plain.details != nil && !plain.isRunning }
        var plainIsReadOnly = false
        if case .none = plain.editing { plainIsReadOnly = true }
        workspace.closeTabs { $0.table === plain }
        let trigger = await execute("""
            CREATE TRIGGER open_orders_close INSTEAD OF DELETE ON open_orders
            BEGIN UPDATE orders SET status = 'closed' WHERE id = OLD.id; END;
            """)
        let openBefore = await value("SELECT count(*) FROM open_orders")
        let view = workspace.openTable(viewRef, in: open)
        _ = await waitFor(20) { view.details != nil && !view.isRunning && view.grid.rows.count == Int(openBefore ?? "") }
        var viewChanges = false
        if case .optimistic = view.editing { viewChanges = true }
        var closed = false
        if viewChanges, let id = view.grid.columnIndex(named: "id"), let row = (0..<view.grid.rows.count).first(where: { view.grid.value(row: $0, column: id) == "3" }) {
            view.grid.delete(rows: IndexSet(integer: row))
            closed = await view.submit()
        }
        let status = await value("SELECT status FROM orders WHERE id = 3")
        check("sqlite data: a view is read-only until an INSTEAD OF trigger changes its rows, then a deleted row goes through it",
              plainIsReadOnly && trigger && viewChanges && closed && status == "closed", "\(view.editing) \(status ?? "nil")")
        _ = await execute("DROP TRIGGER open_orders_close")

        let search = workspace.openTable(RelationalObjectRef(database: "main", schema: "", name: "product_search"), in: open)
        _ = await waitFor(20) { search.details != nil && !search.isRunning }
        var searchIsReadOnly = false
        if case .none = search.editing { searchIsReadOnly = true }
        check("sqlite data: a virtual table’s rows show read-only", searchIsReadOnly && search.grid.rows.count == 3, "\(search.grid.rows.count)")
        workspace.closeTabs { $0.table != nil }
    }

    // MARK: A console's transaction

    private static func checkSQLiteConsoleTransaction(workspace: RelationalWorkspaceModel, open: RelationalOpenConnection,
                                                      value: (String) async -> String?) async {
        let console = workspace.openConsole(in: open, database: "main")
        defer { workspace.closeTabs { $0.console === console } }
        let before = await value("SELECT count(*) FROM pug_notes")
        console.setAutoCommit(false)
        console.script = "INSERT INTO pug_notes (body, stars) VALUES ('Taken back', 1);"
        console.runAll()
        try? await Task.sleep(for: .milliseconds(30))
        let ran = await waitFor(20) { !console.isBusy && console.lastRun != nil }
        let opened = console.hasOpenTransaction
        console.rollBack()
        try? await Task.sleep(for: .milliseconds(30))
        let ended = await waitFor(20) { !console.isBusy && !console.hasOpenTransaction }
        let after = await value("SELECT count(*) FROM pug_notes")
        check("sqlite data: with auto-commit off a console’s statements wait in a transaction, and Roll Back takes them back",
              ran && opened && ended && before == after, "\(opened) \(ended) \(before ?? "nil") \(after ?? "nil")")
    }

    // MARK: The explorer's changes

    private static func checkSQLiteExplorerChanges(open: RelationalOpenConnection, dialect: SQLiteDialect, value: (String) async -> String?,
                                                   execute: (String) async -> Bool) async {
        guard let runner = RelationalExplorerChangeRunner(open) else {
            check("sqlite data: the explorer’s changes run", false)
            return
        }
        let notes = RelationalObjectRef(database: "main", schema: "", name: "pug_notes")
        let renamed = RelationalObjectRef(database: "main", schema: "", name: "pug_diary")
        func run(_ statements: [String]) async -> Bool {
            let change = RelationalChange(dialectStatements: statements, mode: .together, database: "main", dialect: dialect)
            return (try? await runner.runChange(change)) != nil
        }
        let didRename = await run(dialect.rename(notes, kind: .table, to: renamed.name))
        let didTruncate = await run(dialect.truncate([renamed], options: []))
        let count = await value("SELECT count(*) FROM pug_diary")
        let didDrop = await run(dialect.drop(.object(renamed, .table), cascade: false))
        let left = await value("SELECT count(*) FROM sqlite_schema WHERE name IN ('pug_notes', 'pug_diary')")
        check("sqlite data: the explorer renames, empties and drops a table, each in a transaction", didRename && didTruncate && count == "0" && didDrop
              && left == "0", "\(didRename) \(didTruncate) \(count ?? "nil") \(didDrop) \(left ?? "nil")")
    }

    // MARK: Tasks

    private static func checkSQLiteTasks(app: AppModel, saved: SavedConnection, value: (String) async -> String?) async {
        let folder = SampleSQLite.folder
        var tasks: [UUID] = []
        defer { app.tasks.edit { $0.remove(Set(tasks)) } }
        func run(_ name: String, _ job: TaskDefinition.Job) async -> TaskRun? {
            let task = TaskDefinition(name: name, job: job)
            tasks.append(task.id)
            app.tasks.save(task)
            app.tasks.run(task)
            _ = await waitFor(60) { app.tasks.library.lastRun(of: task.id) != nil }
            return app.tasks.library.lastRun(of: task.id)
        }

        // A dump, restored into a new database.
        let dumpFile = folder.appendingPathComponent("Pug Shop dump.sql")
        guard let dumpLocation = try? TaskLocation(url: dumpFile, isFolder: false, bookmarksFolder: true) else { return }
        let dumped = await run("Self-test SQLite dump", .relationalDump(RelationalDumpTask(connectionID: saved.id, scope: .database("main"),
                                                                                            destination: dumpLocation)))
        let script = (try? String(contentsOf: dumpFile, encoding: .utf8)) ?? ""
        check("sqlite data: a dump saved as a task writes the database’s tables and rows to a file", dumped?.outcome == .succeeded
              && script.contains("CREATE TABLE") && script.contains("INSERT INTO"), "\(String(describing: dumped?.outcome)) \(dumped?.issues ?? [])")
        let restoredFile = folder.appendingPathComponent("Pug Shop restored.sqlite")
        if var restoredProfile = try? await SQLiteConnector().createDatabase(at: restoredFile), let fileLocation = try? TaskLocation(url: dumpFile, isFolder: false) {
            restoredProfile.name = "Pug Shop restored (SQLite)"
            let restoredSaved = SavedConnection(sqlite: restoredProfile)
            try? await app.library.save(restoredSaved, secrets: nil)
            let restored = await run("Self-test SQLite restore", .relationalScript(RelationalScriptTask(connectionID: restoredSaved.id, database: "main",
                                                                                                    script: .file(fileLocation))))
            var counts: [String?] = []
            if let copy = try? await SQLiteConnector().open(restoredProfile) {
                for table in ["customers", "orders", "products"] {
                    counts.append((try? await copy.query("SELECT count(*) FROM \(table)", in: "main"))?.rows.first?.first ?? nil)
                }
                await copy.disconnect()
            }
            let expected = [await value("SELECT count(*) FROM customers"), await value("SELECT count(*) FROM orders"), await value("SELECT count(*) FROM products")]
            check("sqlite data: Run SQL File… as a task restores the dump into another database, on a connection of its own",
                  restored?.outcome == .succeeded && counts == expected, "\(String(describing: restored?.outcome)) \(restored?.issues ?? []) \(counts)")
        }

        // An export of a table's rows.
        if let exportLocation = try? TaskLocation(url: folder.appendingPathComponent("customers.jsonl"), isFolder: false, bookmarksFolder: true) {
            let customers = RelationalObjectRef(database: "main", schema: "", name: "customers")
            let exported = await run("Self-test SQLite export", .relationalExport(RelationalExportTask(connectionID: saved.id, source: .object(customers, nil),
                                                                                                    format: .json(lines: true, pretty: false), destination: exportLocation)))
            let count = Int(await value("SELECT count(*) FROM customers") ?? "") ?? -1
            check("sqlite data: an export saved as a task writes a table’s rows", exported?.outcome == .succeeded && exported?.documents == count,
                  "\(String(describing: exported?.outcome)) \(exported?.documents ?? -1)")
        }

        // Maintenance and a backup, each edited in the Tasks window's editor first.
        let maintenance = TaskDefinition(name: "Self-test SQLite maintenance", job: .sqliteMaintenance(SQLiteMaintenanceTask(connectionID: saved.id,
                                                                                                                         schemas: ["main"], checkpoint: .passive)))
        let editor = SQLiteTaskEditorState(task: maintenance, model: app.tasks)
        editor?.vacuums = true
        check("sqlite data: the Tasks window’s editor edits a maintenance task", editor?.problems.isEmpty == true
              && editor?.summary == "Maintain main: integrity check, foreign key check, optimize, VACUUM and checkpoint", editor?.summary ?? "no editor")
        let maintained = await run(maintenance.name, maintenance.job)
        check("sqlite data: a maintenance task checks, optimizes and checkpoints the database", maintained?.outcome == .succeeded,
              "\(String(describing: maintained?.outcome)) \(maintained?.issues ?? [])")
        if let backupLocation = try? TaskLocation(url: folder.appendingPathComponent("Pug Shop backup.sqlite"), isFolder: false, bookmarksFolder: true) {
            let job = TaskDefinition.Job.sqliteBackup(SQLiteBackupTask(connectionID: saved.id, destination: backupLocation))
            let backupEditor = SQLiteTaskEditorState(task: TaskDefinition(name: "Backup", job: job), model: app.tasks)
            backupEditor?.database = "temp"
            let refusesTemp = backupEditor?.problems.contains { $0.contains("temp") } == true
            let backedUp = await run("Self-test SQLite backup", job)
            let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            check("sqlite data: a backup task writes a dated copy, checked once it’s written, and its editor turns temp away",
                  refusesTemp && backedUp?.outcome == .succeeded && files.contains { $0.hasPrefix("Pug Shop backup ") && $0.hasSuffix(".sqlite") },
                  "\(String(describing: backedUp?.outcome)) \(backedUp?.issues ?? []) \(files)")
        }
    }
}
#endif
