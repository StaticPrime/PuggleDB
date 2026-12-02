#if DEBUG
import AppKit
import PuggleDBKit

/// The Transfer area's launch options in a MySQL window (`-DBWindowKind mysql -DBConnect 1`), for screenshots of the
/// transfer sheets, on the table `-DBMySQLObject` names (`customers` unless given) in the database selected:
/// - `-DBMySQLTransfer export`: the Export sheet on the table's rows (`export-sql` in INSERT statements);
/// - `import`: the Import sheet with a made-up CSV file going into the table (`import-new` into a new table);
///   `import-report`: the report an import that refused a row shows, with MySQL's notes (nothing is imported);
/// - `paste`: Paste Tables with the table and `orders`, into the database (named as copies);
/// - `dump`: MySQL's Dump to SQL File on the database (`dump-tables` on the table and `orders`);
/// - `run`: Run SQL File with a made-up script that only reads (`run-results` once it has run, one statement failing);
/// - `scripts`: Generate Scripts with the table ticked;
/// - `task-dump`, `task-import`, `task-copy`: a made-up task's editor, over the window (not saved).
extension DebugLaunchOptions {
    /// Sets up what the Transfer area's launch options ask for, once the sample connection has connected (or failed) and
    /// the shared options are done; `database` is the one selected.
    static func applyMySQLTransferOptions(in controller: MySQLWindowController, connection: RelationalOpenConnection, database: String) async {
        guard let screen = defaults.string(forKey: "DBMySQLTransfer")?.lowercased(), connection.session != nil, !database.isEmpty else { return }
        let object = sampleMySQLObject(in: database)
        let orders = RelationalObjectRef(database: database, schema: "", name: "orders")
        let window = controller.window
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB MySQL transfer screens", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        switch screen {
        case "export", "export-sql":
            let state = RelationalExportSheet.show(source: .object(object, nil), connection: connection, over: window)
            if screen == "export-sql" { state?.format = .sql }
        case "import", "import-new":
            let file = folder.appendingPathComponent(screen == "import" ? "Customers Spring.csv" : "Pet Toys.csv")
            let text = screen == "import"
                ? "name,email,city\nAda Park,ada@pugshop.example,Lyon\nBo Lund,bo@pugshop.example,Oslo\nCy Diaz,,Lima\nDee Moss,dee@pugshop.example,Perth\n"
                : "toy,price,in_stock,added\nChew Rope,4.50,true,2026-11-02\nSqueaky Duck,6.25,false,2026-11-14\nTennis Ball,2.00,true,2026-11-20\n"
            try? Data(text.utf8).write(to: file)
            RelationalImportSheet.show(connection: connection, database: database, schema: "", table: screen == "import" ? object.name : nil, file: file,
                                       over: window)
        case "import-report":
            let report = TransferReport(documents: 3, failed: 1, issues: [TransferIssue(location: "row 3", message: "Duplicate entry '2' for key 'pet_toys.PRIMARY'")],
                                        duration: .milliseconds(240))
            let notes = MySQLImportSupport.outcome(method: .bulkLoad, results: [MySQLBulkLoader.Result(rows: 3, method: .loadData, notes: [
                RelationalMessage(severity: .notice, number: 1265, message: "Data truncated for column 'price'"),
            ])], report: report)
            TransferReportSheet.show(report, title: "Import Pet Toys.csv", unit: .rows, notes: notes)
        case "paste":
            RelationalPasteTablesSheet.show(RelationalTableClipboard(connection: connection, tables: [object, orders]), into: connection, database: database,
                                            schema: nil, over: window)
        case "dump":
            MySQLDatabaseDumpSheet.show(scope: .database(database), connection: connection, over: window)
        case "dump-tables":
            MySQLDatabaseDumpSheet.show(scope: .objects([object, orders]), connection: connection, over: window)
        case "run", "run-results":
            let file = folder.appendingPathComponent("nightly-checks.sql")
            try? Data("SELECT COUNT(*) FROM \(object.name);\nDELIMITER //\nSELECT 1 //\nDELIMITER ;\nSELECT * FROM puggledb_t_missing;\nSELECT 2;\n".utf8)
                .write(to: file)
            let state = RelationalRunScriptSheet.show(connection: connection, database: database, file: file, over: window)
            if screen == "run-results", let state {
                state.stopsOnError = false
                state.run()
                for _ in 0..<150 where state.phase == .running { try? await Task.sleep(for: .milliseconds(40)) }
            }
        case "scripts":
            guard let state = RelationalGenerateScriptsSheet.show(connection: connection, database: database, chosen: [.object(object, .table)],
                                                                  over: window) else { return }
            for _ in 0..<100 where state.isLoading || state.items.isEmpty { try? await Task.sleep(for: .milliseconds(40)) }
        case "task-dump", "task-import", "task-copy":
            showMySQLTaskEditor(screen, controller: controller, connection: connection, object: object, folder: folder)
        default:
            break
        }
    }

    /// A made-up MySQL task's editor, shown over the window (the Tasks window's sheet isn't in a window's screenshot). The
    /// task isn't saved.
    private static func showMySQLTaskEditor(_ screen: String, controller: MySQLWindowController, connection: RelationalOpenConnection,
                                            object: RelationalObjectRef, folder: URL) {
        guard let app = controller.workspace.app else { return }
        let file = folder.appendingPathComponent("customers.csv")
        try? Data("name,email\n".utf8).write(to: file)
        guard let source = try? TaskLocation(url: file, isFolder: false),
              let output = try? TaskLocation(url: folder.appendingPathComponent("\(object.database).sql"), isFolder: false, bookmarksFolder: true) else { return }
        let id = connection.id
        let job: TaskDefinition.Job = switch screen {
        case "task-import": .relationalImport(RelationalImportTask(connectionID: id, source: source, format: .csv(delimiter: "", hasHeader: true, nullText: ""),
                                                                   target: object, method: .bulkLoad))
        case "task-copy": .relationalCopy(RelationalCopyTask(sourceConnectionID: id, targetConnectionID: id, sources: [object],
                                                             targetDatabase: "analytics", targetSchema: ""))
        default: .relationalDump(RelationalDumpTask(connectionID: id, scope: .schemas(database: object.database, [object.database, "analytics"]),
                                                    options: MySQLDatabaseDumpState.taskOptions(MySQLDatabaseDumpOptions(dropsExisting: true)), destination: output,
                                                    datesFileNames: true))
        }
        guard let state = RelationalTaskEditorState(task: TaskDefinition(name: "Nightly \(object.name)", job: job), model: app.tasks) else { return }
        let closer = SheetCloser()
        RelationalTransferSheet.present("Edit Task", size: nil, over: controller.window, closer: closer,
                                        content: RelationalTaskEditor(state: state) { closer.close() })
    }
}
#endif
