#if DEBUG
import AppKit
import PuggleDBKit

/// The Transfer area's self-test checks in a MySQL window: imports, exports, dumps, scripts, copies and tasks against a
/// real server. Check names start "mysql transfer: ". They make only objects named `puggledb_t_…` (scratch databases of
/// that name), and remove them; they leave the window as they found it (tabs closed, the explorer's selection back on
/// the connection).
extension SelfTest {
    /// The main self-test's checks (`-DBSelfTest YES`, or `-DBSelfTestOnly mysql`), with no server: MySQL's transfer
    /// choices, Import's words about the bulk load and its report, what a dump task keeps, the task editor's MySQL dump,
    /// and the commands waiting for a connection, in a MySQL window whose connections never connect.
    static func checkMySQLTransferOffline(app: AppModel, controller: MySQLWindowController) async {
        let choices = RelationalTransferChoices.choices(for: .auroraMySQL)
        check("mysql transfer: Amazon Aurora MySQL connections get MySQL's transfer choices: its types, no schemas, its scripting's groups and its own import, restore and copy words",
              choices.columnTypes.contains("datetime(6)") && choices.columnTypes.contains("json") && choices.defaultSchema.isEmpty && choices.serverDatabase.isEmpty
                  && choices.generateScriptsSource is MySQLGenerateScriptsSource && choices.importSupport is MySQLImportSupport
                  && choices.scriptFileRunner is MySQLScriptFileRunner && choices.identityName == "AUTO_INCREMENT"
                  && choices.copyNote?.contains("triggers aren’t copied") == true && choices.transactionNote?.contains("commits") == true,
              choices.columnTypes.joined(separator: ", "))

        let loads = MySQLImportSupport.methodNote(serverAllows: true, connectionAllows: true, isAurora: true)
        let serverOff = MySQLImportSupport.methodNote(serverAllows: false, connectionAllows: true, isAurora: true)
        let connectionOff = MySQLImportSupport.methodNote(serverAllows: true, connectionAllows: false, isAurora: true)
        check("mysql transfer: Import says the bulk load uses LOAD DATA LOCAL INFILE when the server and the connection allow local files, else INSERTs and what to turn on",
              loads.contains("with LOAD DATA LOCAL INFILE") && serverOff.contains("multi-row INSERT") && serverOff.contains("instance’s DB parameter group")
                  && connectionOff.contains("“Let PuggleDB’s imports send local files”"), [loads, serverOff, connectionOff].joined(separator: " | "))

        let report = TransferReport(documents: 4)
        let loaded = MySQLImportSupport.outcome(method: .bulkLoad, results: [MySQLBulkLoader.Result(rows: 3, method: .loadData), MySQLBulkLoader.Result(
            rows: 1, method: .loadData, notes: [RelationalMessage(severity: .notice, number: 1265, message: "Data truncated for column 'price'")])], report: report)
        let inserted = MySQLImportSupport.outcome(method: .bulkLoad, results: [MySQLBulkLoader.Result(rows: 4, method: .inserts)], report: report)
        let unwritable = MySQLImportSupport.outcome(method: .bulkLoad, results: [], report: report)
        check("mysql transfer: an import's report names the load method that ran and the server's notes",
              loaded == ["4 rows went in with LOAD DATA LOCAL INFILE.", "The server noted: Data truncated for column 'price'."]
                  && inserted.first?.hasPrefix("4 rows went in as multi-row INSERT statements") == true
                  && unwritable.first?.contains("can’t write one of the table’s columns") == true
                  && MySQLImportSupport.outcome(method: .bulkLoad, results: [], report: TransferReport()).isEmpty,
              (loaded + inserted + unwritable).joined(separator: " | "))

        var dumpOptions = MySQLDatabaseDumpOptions(data: .none, dropsExisting: true, createsDatabase: true, includesTriggers: false, keepsDefiners: true,
                                                   rowsPerInsert: 500)
        let kept = MySQLDatabaseDumpOptions(MySQLDatabaseDumpState.taskOptions(dumpOptions))
        dumpOptions.maxStatementBytes = kept.maxStatementBytes
        check("mysql transfer: a MySQL dump saved as a task keeps its rows and definitions, drops, CREATE DATABASE and USE, triggers, definers and rows per INSERT",
              kept == dumpOptions, "\(kept)")

        check("mysql transfer: several MySQL tables export to a file named after their database, not an empty schema",
              RelationalExportSheet.defaultName(for: .objects([RelationalObjectRef(database: "pugshop", schema: "", name: "orders"),
                                                               RelationalObjectRef(database: "pugshop", schema: "", name: "customers")])) == "pugshop"
                  && RelationalTransferItems.objects([RelationalObjectRef(database: "pugshop", schema: "", name: "orders")]).schema == nil)

        if let saved = app.library.connections.first(where: { $0.kind.windowKind == .mySQL }), let output = try? TaskLocation(
            url: FileManager.default.temporaryDirectory.appendingPathComponent("puggledb_t_dump.sql"), isFolder: false) {
            let task = TaskDefinition(name: "Self-test MySQL dump", job: .relationalDump(RelationalDumpTask(
                connectionID: saved.id, scope: .schemas(database: "pugshop", ["pugshop", "analytics"]), destination: output)))
            let editor = RelationalTaskEditorState(task: task, model: app.tasks)
            editor?.database = ""
            check("mysql transfer: the task editor dumps several MySQL databases by name, with MySQL's dump options and no schemas",
                  editor?.usesSchemas(of: saved.id) == false && editor?.dumpScope == .schemas(database: "pugshop", ["pugshop", "analytics"])
                      && editor?.choices(of: saved.id).dumpTaskOptions != nil, "\(String(describing: editor?.dumpScope))")
        } else {
            check("mysql transfer: the task editor dumps several MySQL databases by name, with MySQL's dump options and no schemas", false, "no MySQL connection")
        }

        let commands = [#selector(RelationalWindowController.importDocuments(_:)), #selector(RelationalWindowController.exportDocuments(_:)),
                        #selector(RelationalWindowController.dumpToSQLFile(_:)), #selector(RelationalWindowController.restoreSQLFile(_:)),
                        #selector(RelationalWindowController.copyTables(_:)), #selector(RelationalWindowController.generateScripts(_:))]
        check("mysql transfer: Import, Export, Dump, Run SQL File, Copy Table and Generate Scripts wait for a connected connection",
              commands.allSatisfy { !controller.canPerform($0) } && !MySQLWindowController.unusedSharedCommands.contains(#selector(RelationalWindowController.dumpToSQLFile(_:))))
    }

    /// The MySQL self-test's checks (`-DBSelfTestMySQL YES`), against a real server, on the window's connected
    /// connection (`-DBSelfTestMySQLAreas transfer` runs only this area's).
    static func checkMySQLTransfer(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection) async {
        await MySQLTransferLiveChecks(app: app, controller: controller, connection: connection).run()
    }
}

/// The live checks: commands on the explorer's rows; an export to INSERTs and CSV; an import of the CSV into a new
/// table (saying which load method ran) and of a file with a row the server refuses; MySQL's dump of a scratch database
/// restored by Run SQL File into a new one, with its summary; a failing script's summary; a paste of tables into
/// another database; Generate Scripts' MySQL groups; and a dump saved as a task and run.
@MainActor
private struct MySQLTransferLiveChecks {
    let app: AppModel
    let controller: MySQLWindowController
    let connection: RelationalOpenConnection

    private let database = "puggledb_t_transfer"
    private let restored = "puggledb_t_transfer_restored"
    private let copied = "puggledb_t_transfer_copy"

    private func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
        SelfTest.check("mysql transfer: " + name, condition, detail())
    }

    private func ref(_ name: String, in database: String? = nil) -> RelationalObjectRef {
        RelationalObjectRef(database: database ?? self.database, schema: "", name: name)
    }

    /// The first value a query gives, as text; nil when it fails.
    private func value(_ sql: String, in database: String? = nil) async -> String? {
        guard let session = connection.session, let result = try? await session.query(sql, in: database ?? self.database) else { return nil }
        return result.rows.first?.first ?? nil
    }

    private func drop(_ name: String) async {
        _ = try? await connection.session?.execute("DROP DATABASE IF EXISTS `\(name)`", in: "")
    }

    /// Makes the scratch database: owners, and pets with an AUTO_INCREMENT key, a foreign key, a generated column, a
    /// view and a trigger.
    private func makeScratch() async throws {
        guard let session = connection.session else { throw TransferError("The connection isn’t connected.") }
        for sql in [
            "CREATE DATABASE `\(database)`",
            "CREATE TABLE puggledb_t_owners (id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(100) NOT NULL)",
            """
            CREATE TABLE puggledb_t_pets (id INT AUTO_INCREMENT PRIMARY KEY, owner_id INT NOT NULL, name VARCHAR(100) NOT NULL, born DATE NULL,
                weight DECIMAL(5,2) NULL, seen DATETIME(3) NULL, name_length INT AS (CHAR_LENGTH(name)),
                CONSTRAINT puggledb_t_pets_owner FOREIGN KEY (owner_id) REFERENCES puggledb_t_owners (id))
            """,
            "INSERT INTO puggledb_t_owners (name) VALUES ('Ann'), ('Sam'), ('Mei')",
            """
            INSERT INTO puggledb_t_pets (owner_id, name, born, weight, seen) VALUES (1, 'Biscuit', '2019-04-01', 8.20, '2026-11-01 10:00:00.123'),
                (1, 'Noodle', NULL, 7.50, NULL), (2, 'Pépé “the pug”, again', '2021-01-15', 9.05, '2026-11-20 08:30:00'), (3, 'Mochi', '2020-07-07', NULL, NULL)
            """,
            "CREATE VIEW puggledb_t_pet_names AS SELECT id, name FROM puggledb_t_pets",
            "CREATE TRIGGER puggledb_t_pets_trim BEFORE INSERT ON puggledb_t_pets FOR EACH ROW SET NEW.name = TRIM(NEW.name)",
        ] {
            _ = try await session.execute(sql, in: sql.hasPrefix("CREATE DATABASE") ? "" : database)
        }
    }

    /// The scratch database's node, its Tables folder and the pets table's node in the explorer.
    private func nodes() async -> (database: RelationalExplorerNode, tables: RelationalExplorerNode, pets: RelationalExplorerNode)? {
        await connection.loadExplorerRoots()
        guard let databases = connection.explorerRoots?.first(where: { $0.kind == "databases" }) else { return nil }
        connection.forgetChildren(of: databases.id)
        await connection.loadChildren(of: databases)
        guard let scratch = connection.explorerChildren[databases.id]?.first(where: { $0.title == database }) else { return nil }
        await connection.loadChildren(of: scratch)
        guard let tables = connection.explorerChildren[scratch.id]?.first(where: { $0.kind == "tables" }) else { return nil }
        await connection.loadChildren(of: tables)
        guard let pets = connection.explorerChildren[tables.id]?.first(where: { $0.object == ref("puggledb_t_pets") }) else { return nil }
        return (scratch, tables, pets)
    }

    func run() async {
        guard connection.session != nil, let window = controller.window else { return }
        let workspace = controller.workspace
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB MySQL transfer \(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        workspace.closeTabs { _ in true }
        await SelfTest.endTransferSheets(on: window)
        for name in [database, restored, copied] { await drop(name) }
        do {
            try await makeScratch()
        } catch {
            check("a scratch database is made for the transfer checks", false, OpenConnection.message(error))
            await cleanUp()
            return
        }
        await connection.refreshDatabases()
        let pets = ref("puggledb_t_pets")
        let owners = ref("puggledb_t_owners")
        let localInfile = ["1", "on"].contains(await value("SELECT @@GLOBAL.local_infile")?.lowercased() ?? "")

        await checkCommands(window: window, pets: pets)
        let csv = await checkExport(window: window, folder: folder, pets: pets)
        await checkImport(window: window, csv: csv, folder: folder, localInfile: localInfile)
        let dumpFile = await checkDump(window: window, folder: folder, pets: pets)
        await checkRunScript(window: window, dumpFile: dumpFile, folder: folder)
        await checkPaste(window: window, pets: pets, owners: owners)

        if let scripts = RelationalGenerateScriptsSheet.show(connection: connection, database: database, chosen: [.object(pets, .table)], over: window) {
            _ = await SelfTest.waitFor(30) { !scripts.isLoading && !scripts.items.isEmpty }
            let groups = Set(scripts.items.map(\.group.title))
            check("Generate Scripts lists what MySQL's scripting can script, by MySQL's groups", groups.isSuperset(of: ["Tables", "Views", "Triggers"])
                  && scripts.targets == [.object(pets, .table)], scripts.loadProblem ?? groups.sorted().joined(separator: ", "))
            await checkGenerateScriptsTask(scripts, folder: folder)
            await SelfTest.endTransferSheets(on: window)
        }

        workspace.closeTabs { _ in true }
        await cleanUp()
    }

    // MARK: Generate Scripts

    /// Saves the whole scratch database's scripts as a task, runs it, and compares what it wrote with the sheet's own
    /// script for the same objects and options.
    private func checkGenerateScriptsTask(_ scripts: RelationalGenerateScriptsState, folder: URL) async {
        let name = "Generate Scripts saved as a task writes the same script as the sheet, not MySQL's dump"
        scripts.scope = .database
        let taskFolder = folder.appendingPathComponent("scripts task", isDirectory: true)
        try? FileManager.default.createDirectory(at: taskFolder, withIntermediateDirectories: true)
        guard case .relationalDump(let task)? = try? scripts.taskJob(in: taskFolder), task.usesGenerateScripts else {
            check(name, false, "no Generate Scripts task")
            return
        }
        let expected = try? await RelationalGenerateScriptsState.script(scripts.targets, scripting: scripts.scripting, options: scripts.options,
                                                                        session: scripts.session, stop: TransferStopSignal(), progress: { _ in })
        let definition = TaskDefinition(name: "Self-test MySQL scripts", job: .relationalDump(task))
        app.tasks.save(definition)
        app.tasks.run(definition)
        _ = await SelfTest.waitFor(90) { app.tasks.library.lastRun(of: definition.id) != nil }
        let run = app.tasks.library.lastRun(of: definition.id)
        let written = (try? String(contentsOf: taskFolder.appendingPathComponent("\(database).sql"), encoding: .utf8)) ?? ""
        let same = expected.map { written.trimmingCharacters(in: .newlines) == $0.trimmingCharacters(in: .newlines) } ?? false
        check(name, run?.outcome == .succeeded && same && written.contains("TRIGGER"),
              "\(String(describing: run?.outcome)): \(written.count) characters written, \(expected?.count ?? -1) expected")
        app.tasks.edit { $0.remove([definition.id]) }
    }

    // MARK: Commands

    private func checkCommands(window: NSWindow, pets: RelationalObjectRef) async {
        guard let found = await nodes() else {
            check("the explorer lists the scratch database's tables", false)
            return
        }
        let workspace = controller.workspace
        workspace.treeSelection = .node(connection.id, found.pets)
        check("with a table selected, Import goes into it and Dump, Export and Copy Table take it",
              controller.importPlace?.table == "puggledb_t_pets" && controller.dumpPlace?.items == .objects([pets])
                  && controller.canPerform(#selector(RelationalWindowController.exportDocuments(_:)))
                  && controller.canPerform(#selector(RelationalWindowController.copyTables(_:))),
              "\(String(describing: controller.importPlace)) \(String(describing: controller.dumpPlace?.items))")
        controller.dumpToSQLFile(nil)
        let opened = await SelfTest.transferSheetTitle(on: window) == "Dump to SQL File"
        let isMySQLs = window.attachedSheet?.contentViewController.map { String(describing: type(of: $0)) }?.contains("MySQLDatabaseDumpView") == true
        check("Dump to SQL File… opens MySQL's own dump sheet", opened && isMySQLs,
              window.attachedSheet?.contentViewController.map { String(describing: type(of: $0)) } ?? "no sheet")
        await SelfTest.endTransferSheets(on: window)
        workspace.treeSelection = .node(connection.id, found.database)
        check("with a database selected, Dump and Run SQL File work on it, and there's no table to copy",
              controller.dumpPlace?.items == .database(database) && controller.scriptPlace?.database == database
                  && !controller.canPerform(#selector(RelationalWindowController.copyTables(_:))))
        workspace.treeSelection = .node(connection.id, found.tables)
        check("a Tables folder holds its database's tables", controller.selectedTransferItems?.items == .folder(database: database, schema: nil,
                                                                                                                kinds: RelationalTransferItems.tableKinds))
        workspace.treeSelection = .connection(connection.id)
    }

    // MARK: Export

    /// Exports pets to INSERT statements and to CSV; returns the CSV.
    private func checkExport(window: NSWindow, folder: URL, pets: RelationalObjectRef) async -> URL {
        let csv = folder.appendingPathComponent("pets.csv")
        guard let export = RelationalExportSheet.show(source: .object(pets, nil), connection: connection, over: window) else {
            check("the Export sheet opens on a real table", false)
            return csv
        }
        check("the Export sheet previews a real table's rows", await SelfTest.waitFor(20) { !export.isLoadingPreview && export.previewRows.count == 4 }
              && export.preview.hasPrefix("id,owner_id,name,born,weight,seen,name_length\n1,1,Biscuit,2019-04-01,8.20,"), String(export.preview.prefix(120)))
        export.format = .sql
        let inserts = folder.appendingPathComponent("pets.sql")
        let insertReport = await SelfTest.finishTransfer(export.start(to: .file(inserts)))
        let insertText = (try? String(contentsOf: inserts, encoding: .utf8)) ?? ""
        check("INSERT statements keep AUTO_INCREMENT values under NO_AUTO_VALUE_ON_ZERO and leave out the generated column",
              insertReport?.documents == 4 && insertText.contains("NO_AUTO_VALUE_ON_ZERO") && insertText.contains("INSERT INTO `puggledb_t_transfer`.`puggledb_t_pets`")
                  && !insertText.contains("name_length"), String(insertText.prefix(240)))
        await SelfTest.endTransferSheets(on: window)
        if let csvExport = RelationalExportSheet.show(source: .object(pets, nil), connection: connection, over: window) {
            _ = await SelfTest.waitFor(20) { !csvExport.isLoadingPreview }
            let exported = await SelfTest.finishTransfer(csvExport.start(to: .file(csv)))
            check("a real table is exported to CSV", exported?.documents == 4 && FileManager.default.fileExists(atPath: csv.path))
            await SelfTest.endTransferSheets(on: window)
        }
        return csv
    }

    // MARK: Import

    private func checkImport(window: NSWindow, csv: URL, folder: URL, localInfile: Bool) async {
        // A server without local files offers no bulk load (the dialect's capabilities), so the rows go in as INSERTs.
        let method = localInfile ? "with LOAD DATA LOCAL INFILE" : "as INSERT statements"
        if let importing = RelationalImportSheet.show(connection: connection, database: database, schema: "", table: "puggledb_t_pets_csv", file: csv, over: window) {
            _ = await SelfTest.waitFor(20) { !importing.isReading && importing.columns.count == 7 && importing.tableNames.contains("puggledb_t_pets") }
            _ = await SelfTest.waitFor(10) { importing.bulkLoadNote != nil }
            let guessed = Dictionary(importing.columns.map { ($0.name, $0.guessedType) }, uniquingKeysWith: { first, _ in first })
            check("the file's types are guessed in MySQL's words, for a new table", importing.isNewTable && guessed["id"] == "int" && guessed["born"] == "date"
                  && guessed["seen"] == "datetime(3)" && guessed["weight"]?.hasPrefix("decimal") == true,
                  guessed.map { "\($0.key) \($0.value)" }.sorted().joined(separator: ", "))
            check("Import says beforehand how the rows go in on this server: LOAD DATA LOCAL INFILE, or INSERTs and what to turn on",
                  importing.method == (localInfile ? .bulkLoad : .insert) && importing.hasBulkLoad == localInfile
                      && importing.bulkLoadNote?.contains(localInfile ? "go in with LOAD DATA LOCAL INFILE" : "local_infile is OFF") == true,
                  "\(importing.method): \(importing.bulkLoadNote ?? "none")")
            let report = await SelfTest.finishTransfer(await importing.start())
            let count = await value("SELECT COUNT(*) FROM puggledb_t_pets_csv")
            let name = await value("SELECT name FROM puggledb_t_pets_csv WHERE id = 3")
            check("the CSV goes into a new table made from it, every value as it was", report?.documents == 4 && report?.failed == 0 && count == "4"
                  && name == "Pépé “the pug”, again", "\(report?.documents ?? -1) rows, \(count ?? "?") there, \(name ?? "?"), \(report?.issues.first?.message ?? "")")
            check("…and its report says which load method ran", importing.outcomeNotes.first == "4 rows went in \(method).",
                  importing.outcomeNotes.joined(separator: " | "))
            await SelfTest.endTransferSheets(on: window)
        } else {
            check("the Import sheet opens on a real server", false)
        }

        let bad = folder.appendingPathComponent("bad pets.csv")
        try? Data("owner_id,name\n1,Rex\n99,Ghost\n2,Pip\n".utf8).write(to: bad)
        if let failing = RelationalImportSheet.show(connection: connection, database: database, schema: "", table: "puggledb_t_pets", file: bad, over: window) {
            _ = await SelfTest.waitFor(20) { !failing.isReading && !failing.columns.isEmpty && !failing.tableColumns.isEmpty }
            let report = await SelfTest.finishTransfer(await failing.start())
            let issue = report?.issues.first
            check("a row the server refuses is reported by its row with the server's words, and the rest go in, their method said",
                  report?.documents == 2 && report?.failed == 1 && issue?.location == "row 3" && issue?.message.contains("foreign key constraint fails") == true
                      && failing.outcomeNotes.first == "2 rows went in \(method).",
                  "\(report?.documents ?? -1) in, \(issue.map { "\($0.location): \($0.message)" } ?? "no issue"); \(failing.outcomeNotes.joined(separator: " | "))")
            check("…in the report that opens over the window", await SelfTest.transferSheetTitle(on: window) == "Import bad pets.csv")
            await SelfTest.endTransferSheets(on: window)
        }
        _ = try? await connection.session?.execute("DELETE FROM puggledb_t_pets WHERE id > 4", in: database)
    }

    // MARK: Dump

    /// Dumps the scratch database with MySQL's sheet; returns the file.
    private func checkDump(window: NSWindow, folder: URL, pets: RelationalObjectRef) async -> URL {
        let file = folder.appendingPathComponent("dump.sql")
        guard let dump = MySQLDatabaseDumpSheet.show(scope: .database(database), connection: connection, over: window) else {
            check("MySQL's dump sheet opens", false)
            return file
        }
        dump.options.dropsExisting = true
        let job = try? dump.taskJob(in: folder)
        if case .relationalDump(let task)? = job {
            check("a dump saves as a task with its scope and MySQL's options", task.scope == .database(database) && task.options.checkExistence
                  && !task.options.includeOwner && task.options.data == .schemaAndData)
        } else {
            check("a dump saves as a task with its scope and MySQL's options", false)
        }
        dump.options.includesEvents = false
        check("…but not one without views, routines or events, which a task always holds", (try? dump.taskJob(in: folder)) == nil && !dump.canSaveAsTask
              && dump.problem?.contains("always holds views") == true, dump.problem ?? "")
        dump.options.includesEvents = true
        let report = await SelfTest.finishTransfer(dump.start(to: file), seconds: 120)
        let script = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check("a database is dumped with its tables, rows, view and trigger, dropping each first and leaving definers out",
              (report?.documents ?? 0) >= 4 && script.contains("CREATE TABLE `puggledb_t_pets`") && script.contains("INSERT INTO")
                  && script.contains("VIEW `puggledb_t_pet_names`") && script.contains("TRIGGER `puggledb_t_pets_trim`") && script.contains("DROP TABLE IF EXISTS")
                  && !script.contains("DEFINER="), "\(report?.documents ?? -1) objects: \(String(script.prefix(160)))")
        await SelfTest.endTransferSheets(on: window)

        if let tables = MySQLDatabaseDumpSheet.show(scope: .objects([pets]), connection: connection, over: window) {
            tables.includesRows = false
            let only = folder.appendingPathComponent("pets definitions.sql")
            let tableReport = await SelfTest.finishTransfer(tables.start(to: only), seconds: 60)
            let text = (try? String(contentsOf: only, encoding: .utf8)) ?? ""
            check("a table's dump can hold its definition alone, with its trigger", tableReport != nil && text.contains("CREATE TABLE `puggledb_t_pets`")
                  && !text.contains("INSERT INTO") && text.contains("puggledb_t_pets_trim") && tables.fileName == "puggledb_t_pets", String(text.prefix(160)))
            await SelfTest.endTransferSheets(on: window)
        }

        if case .relationalDump? = job, let job {
            let task = TaskDefinition(name: "Self-test MySQL dump", job: job)
            app.tasks.save(task)
            app.tasks.run(task)
            _ = await SelfTest.waitFor(90) { app.tasks.library.lastRun(of: task.id) != nil }
            let run = app.tasks.library.lastRun(of: task.id)
            let written = (try? String(contentsOf: folder.appendingPathComponent("\(database).sql"), encoding: .utf8)) ?? ""
            check("the dump saved as a task runs on the connection and writes its script", run?.outcome == .succeeded && written.contains("CREATE TABLE `puggledb_t_pets`"),
                  "\(String(describing: run?.outcome))")
            app.tasks.edit { $0.remove([task.id]) }
        }
        return file
    }

    // MARK: Run SQL File

    private func checkRunScript(window: NSWindow, dumpFile: URL, folder: URL) async {
        if let restore = RelationalRunScriptSheet.show(connection: connection, database: database, file: dumpFile, over: window) {
            restore.createsDatabase = true
            restore.newDatabase = restored
            restore.run()
            _ = await SelfTest.waitFor(120) { restore.phase != .running }
            let counts = await value("SELECT CONCAT((SELECT COUNT(*) FROM puggledb_t_pets), '/', (SELECT COUNT(*) FROM puggledb_t_owners), '/', "
                                     + "(SELECT COUNT(*) FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = DATABASE()), '/', "
                                     + "(SELECT COUNT(*) FROM puggledb_t_pet_names))", in: restored)
            check("Run SQL File restores the dump into a new database statement by statement, ending with MySQL's summary",
                  restore.phase == .finished && restore.failed == 0 && restore.summary?.hasPrefix("All ") == true
                      && restore.summary?.hasSuffix(" statements ran.") == true && counts == "4/3/1/4",
                  "\(restore.phase), \(restore.summary ?? "no summary"), \(counts ?? "?"): \(restore.entries.first { $0.error != nil }?.error ?? "")")
            await SelfTest.endTransferSheets(on: window)
        }
        let failing = folder.appendingPathComponent("failing.sql")
        try? Data("SELECT 1;\nSELECT * FROM puggledb_t_missing;\nSELECT 2;\n".utf8).write(to: failing)
        if let stopping = RelationalRunScriptSheet.show(connection: connection, database: database, file: failing, over: window) {
            stopping.run()
            _ = await SelfTest.waitFor(60) { stopping.phase != .running }
            check("a script that fails stops there, its summary saying where and what was applied before it",
                  stopping.summary?.hasPrefix("Stopped at line 2") == true && stopping.summary?.contains("puggledb_t_missing") == true
                      && stopping.ran == 1 && stopping.failed == 1, stopping.summary ?? "\(stopping.phase)")
            await SelfTest.endTransferSheets(on: window)
        }
    }

    // MARK: Paste Tables

    private func checkPaste(window: NSWindow, pets: RelationalObjectRef, owners: RelationalObjectRef) async {
        _ = try? await connection.session?.execute("CREATE DATABASE `\(copied)`", in: "")
        await connection.refreshDatabases()
        let clipboard = RelationalTableClipboard(connection: connection, tables: [pets, owners])
        guard let paste = RelationalPasteTablesSheet.show(clipboard, into: connection, database: copied, schema: nil, over: window) else {
            check("the Paste Tables sheet opens", false)
            return
        }
        _ = await SelfTest.waitFor(10) { paste.setupProblem == nil }
        let report = await SelfTest.finishTransfer(paste.run(), seconds: 90)
        let counts = await value("SELECT CONCAT((SELECT COUNT(*) FROM puggledb_t_pets), '/', (SELECT COUNT(*) FROM puggledb_t_owners), '/', "
                                 + "(SELECT COUNT(*) FROM information_schema.REFERENTIAL_CONSTRAINTS WHERE CONSTRAINT_SCHEMA = DATABASE()), '/', "
                                 + "(SELECT COUNT(*) FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = DATABASE()), '/', "
                                 + "(SELECT MAX(id) FROM puggledb_t_pets))", in: copied)
        check("tables paste into another database with their rows, AUTO_INCREMENT values and the foreign key between them, and without triggers",
              report?.documents == 7 && counts == "4/3/1/0/4", "\(report?.documents ?? -1) rows, \(counts ?? "?"), \(report?.issues.first?.message ?? "")")
        await SelfTest.endTransferSheets(on: window)
    }

    private func cleanUp() async {
        for name in [restored, copied, database] { await drop(name) }
        await connection.refreshDatabases()
        check("the scratch databases are dropped afterwards",
              await value("SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME LIKE 'puggledb\\_t\\_transfer%'", in: "") == "0")
        controller.workspace.treeSelection = .connection(connection.id)
    }
}
#endif
