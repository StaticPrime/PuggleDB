#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI

/// The Transfer area's launch options for SQL Server windows, for screenshots. They run after `-DBConnect` has connected
/// the window's first sample connection (`connectSampleSQLServer`), with the database `-DBSQLServerDatabase` names (else
/// the connection's own), on the object `-DBSQLServerObject` names (`dbo.Customers` unless given):
/// - `-DBSQLServerTransfer export`: the Export sheet on the object's rows (`export-sql` in INSERT statements,
///   `export-tables` on several tables);
/// - `import`: the Import sheet with a made-up CSV file going into the object (`import-new` into a new table);
/// - `paste`: Paste Tables with the object and dbo.Orders, into the database;
/// - `dump`: Dump to SQL File on the database;
/// - `run`: Run SQL File with a made-up script (`run-results` once it has run);
/// - `scripts`: Generate Scripts with the object ticked (`scripts-options`, `scripts-destination` and `scripts-done`
///   for its later steps);
/// - `task-script`, `task-export`, `task-import`, `task-copy`, `task-dump`: a task's editor, over the window.
extension DebugLaunchOptions {
    static func applySQLServerTransferOptions(in controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) async {
        guard let screen = defaults.string(forKey: "DBSQLServerTransfer")?.lowercased(), connection.session != nil else { return }
        let object = sampleSQLServerObject(in: database, fallback: "Customers")
        let orders = RelationalObjectRef(database: database, schema: "dbo", name: "Orders")
        let window = controller.window
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB transfer screens", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        switch screen {
        case "export", "export-sql":
            let state = RelationalExportSheet.show(source: .object(object, nil), connection: connection, over: window)
            if screen == "export-sql" { state?.format = .sql }
        case "export-tables":
            RelationalExportSheet.show(source: .objects([object, orders, RelationalObjectRef(database: database, schema: "dbo", name: "Products")]),
                                       connection: connection, over: window, name: "dbo")
        case "import", "import-new":
            let file = folder.appendingPathComponent(screen == "import" ? "Customers Spring.csv" : "Pet Toys.csv")
            let text = screen == "import"
                ? "Name,Email,City\nAda Park,ada@pugshop.example,Lyon\nBo Lund,bo@pugshop.example,Oslo\nCy Diaz,,Lima\nDee Moss,dee@pugshop.example,Perth\n"
                : "Toy,Price,In Stock,Added\nChew Rope,4.50,true,2026-11-02\nSqueaky Duck,6.25,false,2026-11-14\nTennis Ball,2.00,true,2026-11-20\n"
            try? Data(text.utf8).write(to: file)
            RelationalImportSheet.show(connection: connection, database: database, schema: object.schema, table: screen == "import" ? object.name : nil, file: file,
                                       over: window)
        case "paste":
            RelationalPasteTablesSheet.show(RelationalTableClipboard(connection: connection, tables: [object, orders]), into: connection, database: "analytics",
                                            schema: "dbo", over: window)
        case "dump":
            RelationalDumpSheet.show(scope: .database(database), connection: connection, over: window)
        case "run", "run-results":
            let file = folder.appendingPathComponent("nightly-checks.sql")
            try? Data("SELECT 1\nGO\nPRINT 'Hello from the sample server'\nGO 2\nSELECT 1/0\nGO\nSELECT 1\nGO\n".utf8).write(to: file)
            let state = RelationalRunScriptSheet.show(connection: connection, database: database, file: file, over: window)
            if screen == "run-results", let state {
                state.stopsOnError = false
                state.run()
                for _ in 0..<100 where state.phase == .running { try? await Task.sleep(for: .milliseconds(40)) }
            }
        case "scripts", "scripts-options", "scripts-destination", "scripts-done":
            guard let state = RelationalGenerateScriptsSheet.show(connection: connection, database: database, chosen: [.object(object, .table)],
                                                                  over: window) else { return }
            for _ in 0..<100 where state.isLoading || state.items.isEmpty { try? await Task.sleep(for: .milliseconds(40)) }
            if screen == "scripts" { return }
            state.apply(.schemaAndData)
            state.next()
            if screen == "scripts-options" { return }
            state.next()
            if screen == "scripts-destination" { return }
            let operation = state.start(to: .file(folder.appendingPathComponent("\(database).sql")))
            for _ in 0..<100 where operation?.isRunning == true { try? await Task.sleep(for: .milliseconds(40)) }
        case "task-script", "task-export", "task-import", "task-copy", "task-dump":
            showSampleTaskEditor(screen, controller: controller, connection: connection, object: object, folder: folder)
        default:
            break
        }
    }

    /// The object `-DBSQLServerObject` names, else `fallback` in dbo.
    private static func sampleSQLServerObject(in database: String, fallback: String) -> RelationalObjectRef {
        guard defaults.string(forKey: "DBSQLServerObject") != nil else { return RelationalObjectRef(database: database, schema: "dbo", name: fallback) }
        return sampleSQLServerObject(in: database)
    }

    /// A made-up task's editor, shown over the window (the Tasks window's sheet isn't in a window's screenshot).
    private static func showSampleTaskEditor(_ screen: String, controller: SQLServerWindowController, connection: RelationalOpenConnection,
                                             object: RelationalObjectRef, folder: URL) {
        guard let app = controller.workspace.app else { return }
        let file = folder.appendingPathComponent("nightly.sql")
        try? Data("SELECT 1;\n".utf8).write(to: file)
        guard let fileLocation = try? TaskLocation(url: file, isFolder: false),
              let output = try? TaskLocation(url: folder.appendingPathComponent("\(object.name).csv"), isFolder: false, bookmarksFolder: true) else { return }
        let id = connection.id
        let job: TaskDefinition.Job = switch screen {
        case "task-script": .relationalScript(RelationalScriptTask(connectionID: id, database: object.database,
                                                                   script: .text("UPDATE dbo.Orders\nSET Status = N'late'\nWHERE Status = N'new'\n  AND OrderedAt < DATEADD(day, -7, SYSUTCDATETIME());\n")))
        case "task-export": .relationalExport(RelationalExportTask(connectionID: id, source: .object(object, RelationalTableQuery(object: object, whereClause: "City = N'Austin'")),
                                                                   format: .csv(CSVExportOptions()), destination: output, datesFileNames: true))
        case "task-import": .relationalImport(RelationalImportTask(connectionID: id, source: fileLocation, format: .csv(delimiter: "", hasHeader: true, nullText: ""),
                                                                   target: object, method: .bulkLoad))
        case "task-copy": .relationalCopy(RelationalCopyTask(sourceConnectionID: id, targetConnectionID: id, sources: [object],
                                                             targetDatabase: "analytics", targetSchema: "dbo"))
        default: .relationalDump(RelationalDumpTask(connectionID: id, scope: .database(object.database), destination: output))
        }
        let task = TaskDefinition(name: "Nightly \(object.name)", job: job)
        app.tasks.save(task)
        guard let state = RelationalTaskEditorState(task: task, model: app.tasks) else { return }
        let closer = SheetCloser()
        RelationalTransferSheet.present("Edit Task", size: nil, over: controller.window, closer: closer,
                                        content: RelationalTaskEditor(state: state) { closer.close() })
    }
}
#endif
