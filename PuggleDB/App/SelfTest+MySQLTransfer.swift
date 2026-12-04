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
        let mySQLChoices = RelationalTransferChoices.choices(for: .mySQL)
        check("mysql transfer: MySQL and Amazon Aurora MySQL connections get MySQL's transfer choices: its types, no schemas, its scripting's groups and its own import, restore and copy words",
              mySQLChoices.columnTypes == choices.columnTypes && mySQLChoices.importSupport is MySQLTableImportSupport && choices.columnTypes.contains("datetime(6)") && choices.columnTypes.contains("json") && choices.defaultSchema.isEmpty && choices.serverDatabase.isEmpty
                  && choices.generateScriptsSource is MySQLGenerateScriptsSource && choices.importSupport is MySQLTableImportSupport
                  && choices.scriptFileRunner is MySQLScriptFileRunner && choices.identityName == "AUTO_INCREMENT"
                  && choices.copyNote?.contains("triggers aren’t copied") == true && choices.transactionNote?.contains("commits") == true,
              choices.columnTypes.joined(separator: ", "))

        let loads = MySQLTableImportSupport.methodNote(serverAllows: true, connectionAllows: true, isManagedByAWS: true)
        let serverOff = MySQLTableImportSupport.methodNote(serverAllows: false, connectionAllows: true, isManagedByAWS: true)
        let connectionOff = MySQLTableImportSupport.methodNote(serverAllows: true, connectionAllows: false, isManagedByAWS: true)
        let mySQLServerOff = MySQLTableImportSupport.methodNote(serverAllows: false, connectionAllows: true, isManagedByAWS: false)
        check("mysql transfer: Import says the bulk load uses LOAD DATA LOCAL INFILE when the server and the connection allow local files, else INSERTs and what to turn on",
              loads.contains("with LOAD DATA LOCAL INFILE") && serverOff.contains("multi-row INSERT") && serverOff.contains("instance’s DB parameter group")
                  && connectionOff.contains("“Let PuggleDB’s imports send local files”"), [loads, serverOff, connectionOff].joined(separator: " | "))
        check("mysql transfer: …on MySQL, turning local_infile on is SET PERSIST, with no parameter group",
              mySQLServerOff.contains("SET PERSIST local_infile = ON") && !mySQLServerOff.contains("parameter group") && !mySQLServerOff.contains("Aurora"),
              mySQLServerOff)

        var run = TaskRun(taskID: UUID(), started: Date(), finished: Date(), outcome: .succeeded, wasScheduled: false, documents: 4, issues: ["row 3: Duplicate entry"])
        run.notes = MySQLLoadNotes.sentences([MySQLBulkLoader.ImportedRows(loaded: 4, inserted: 0, notes: [
            RelationalMessage(severity: .notice, number: 1265, message: "Data truncated for column 'price'"),
        ])])
        let silent = TaskRun(taskID: UUID(), started: Date(), finished: Date(), outcome: .succeeded, wasScheduled: false, documents: 4)
        check("mysql transfer: a task's run shows in Details… how its import's rows went in, what the server noted, and the refused rows, and has no Details… with nothing to say",
              run.details == "4 rows went in with LOAD DATA LOCAL INFILE, which the server and the connection allow.\nThe server noted: Data truncated for column 'price'.\nrow 3: Duplicate entry"
                  && silent.details == nil, run.details ?? "none")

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
/// table (saying which load method ran and why), of a file with a row the server refuses, and of several files at once
/// into tables that refer to one another; an import saved as a task, its run saying how its rows went in; files dropped
/// on the explorer; MySQL's dump of a scratch database restored by Run SQL File into a new one, with its summary; a dump
/// of two databases whose names differ only in how an accent is written; a
/// failing script's summary; a paste of tables into another database, and tables dragged from one connection to another
/// of the same server and, with `-DBMySQLSecondPort <port>` (a second server, with the same account and password), of
/// another server; Generate Scripts' MySQL groups; and a dump saved as a task and run.
@MainActor
private struct MySQLTransferLiveChecks {
    let app: AppModel
    let controller: MySQLWindowController
    let connection: RelationalOpenConnection

    private let database = "puggledb_t_transfer"
    private let restored = "puggledb_t_transfer_restored"
    private let copied = "puggledb_t_transfer_copy"
    private let dragged = "puggledb_t_transfer_dragged"
    /// Two databases whose names differ only in how an accent is written (`é`, and `e` with U+0301): MySQL keeps both.
    private let twins = SelfTest.writtenTwoWays("puggledb_t_transfer_caf")

    private func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
        SelfTest.check("mysql transfer: " + name, condition, detail())
    }

    private func ref(_ name: String, in database: String? = nil) -> RelationalObjectRef {
        RelationalObjectRef(database: database ?? self.database, schema: "", name: name)
    }

    /// The first value a query gives, as text; nil when it fails.
    private func value(_ sql: String, in database: String? = nil, on other: RelationalOpenConnection? = nil) async -> String? {
        guard let session = (other ?? connection).session, let result = try? await session.query(sql, in: database ?? self.database) else { return nil }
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
        for name in [database, restored, copied, dragged, twins.composed, twins.decomposed] { await drop(name) }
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
        await checkImportTask(csv: csv, localInfile: localInfile)
        await checkSeveralFiles(window: window, folder: folder, localInfile: localInfile)
        await checkDroppedFiles(window: window, folder: folder)
        let dumpFile = await checkDump(window: window, folder: folder, pets: pets)
        await checkDumpOfNamesWrittenTwoWays(window: window, folder: folder)
        await checkRunScript(window: window, dumpFile: dumpFile, folder: folder)
        await checkPaste(window: window, pets: pets, owners: owners)
        await checkDraggedTables(window: window)

        if let scripts = RelationalGenerateScriptsSheet.show(connection: connection, database: database, chosen: [.object(pets, .table)], over: window) {
            _ = await SelfTest.waitFor(30) { !scripts.isLoading && !scripts.items.isEmpty }
            let groups = Set(scripts.items.map(\.group.title))
            check("Generate Scripts lists what MySQL's scripting can script, by MySQL's groups", groups.isSuperset(of: ["Tables", "Views", "Triggers"])
                  && scripts.targets == [.object(pets, .table)], scripts.loadProblem ?? groups.sorted().joined(separator: ", "))
            await checkGenerateScriptsTask(scripts, folder: folder)
            await SelfTest.endTransferSheets(on: window)
        } else {
            check("Generate Scripts opens on the scratch database", false)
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
        } else {
            check("the Export sheet opens on a real table again", false)
        }
        return csv
    }

    // MARK: Import

    /// How rows went in, as a report's note says it, for a bulk load (or for what Import offers where there's none).
    private func loadNote(_ rows: String, localInfile: Bool) -> String {
        localInfile ? "\(rows) went in with LOAD DATA LOCAL INFILE, which the server and the connection allow."
            : "\(rows) went in as INSERT statements: the server’s local_infile is OFF, so it takes no LOAD DATA LOCAL INFILE. "
                + (connection.isAurora ? "It’s turned on in the instance’s DB parameter group." : "An administrator can turn it on with SET PERSIST local_infile = ON.")
    }

    private func checkImport(window: NSWindow, csv: URL, folder: URL, localInfile: Bool) async {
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
            check("…and its report says which load method ran, and why", importing.outcomeNotes.first == loadNote("4 rows", localInfile: localInfile),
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
                      && failing.outcomeNotes.first == loadNote("2 rows", localInfile: localInfile) && report?.notes == failing.outcomeNotes,
                  "\(report?.documents ?? -1) in, \(issue.map { "\($0.location): \($0.message)" } ?? "no issue"); \(failing.outcomeNotes.joined(separator: " | "))")
            check("…in the report that opens over the window", await SelfTest.transferSheetTitle(on: window) == "Import bad pets.csv")
            await SelfTest.endTransferSheets(on: window)
        } else {
            check("the Import sheet opens on a file with a row the server refuses", false)
        }
        _ = try? await connection.session?.execute("DELETE FROM puggledb_t_pets WHERE id > 4", in: database)
    }

    /// Saves an import with the bulk load as a task and runs it: the run's details, and the report Operations keeps, say
    /// how its rows went in and why.
    private func checkImportTask(csv: URL, localInfile: Bool) async {
        let name = "an import saved as a task says in its run's details, and in its report, how its rows went in and why"
        guard let source = try? TaskLocation(url: csv, isFolder: false) else {
            check(name, false, "no file")
            return
        }
        let task = TaskDefinition(name: "Self-test MySQL import", job: .relationalImport(RelationalImportTask(
            connectionID: connection.id, source: source, format: .csv(delimiter: "", hasHeader: true, nullText: ""), target: ref("puggledb_t_pets_csv"),
            method: .bulkLoad, truncatesFirst: true)))
        app.tasks.save(task)
        app.tasks.run(task)
        _ = await SelfTest.waitFor(90) { app.tasks.library.lastRun(of: task.id) != nil }
        let run = app.tasks.library.lastRun(of: task.id)
        let note = loadNote("4 rows", localInfile: localInfile)
        let report = app.operations.operations.first { $0.title == task.name }?.report
        let count = await value("SELECT COUNT(*) FROM puggledb_t_pets_csv")
        check(name, run?.outcome == .succeeded && run?.notes == [note] && run?.details == note && report?.notes == [note] && count == "4",
              "\(String(describing: run?.outcome)): \(run?.details ?? "no details"); \(report?.notes.joined(separator: " | ") ?? "no report"); \(count ?? "?") rows")
        app.tasks.edit { $0.remove([task.id]) }
    }

    // MARK: Several files

    /// Imports three files at once, named for their tables: owners, and the largest of them pets of those owners, into
    /// tables that are there, and visits into a new one.
    private func checkSeveralFiles(window: NSWindow, folder: URL, localInfile: Bool) async {
        let files = folder.appendingPathComponent("several", isDirectory: true)
        try? FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        func write(_ name: String, _ lines: [String]) -> URL {
            let url = files.appendingPathComponent(name)
            try? Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
            return url
        }
        let pets = write("puggledb_t_pets.csv", ["id,owner_id,name"] + (1...3000).map { "\(1000 + $0),\(100 + $0 % 500),Pet \($0)" })
        let owners = write("puggledb_t_owners.csv", ["id,name"] + (0..<500).map { "\(100 + $0),Owner \($0)" })
        let visits = write("puggledb_t_visits.csv", ["pet,day"] + (1...50).map { "\(1000 + $0),2026-11-\(String(format: "%02d", 1 + $0 % 28))" })
        guard let several = RelationalImportSheet.show(connection: connection, database: database, schema: "", table: nil, files: [pets, owners, visits], over: window) else {
            check("the Import sheet opens with several files", false)
            return
        }
        check("several files open in the Import sheet as a list, each going into the table named for it",
              several.isMany && several.fileRows.map(\.target) == ["puggledb_t_pets", "puggledb_t_owners", "puggledb_t_visits"],
              several.fileRows.map(\.target).joined(separator: ", "))
        let planned = await SelfTest.waitFor(20) {
            !several.isReading && !several.columns.isEmpty && several.tableNames.contains("puggledb_t_owners") && !several.tableColumns.isEmpty && !several.precedents.isEmpty
        }
        check("…the plan holds the pets back for the owners they refer to, and says so", planned
              && several.planItems.map(\.after) == [[ScalarName("\(database).puggledb_t_owners")], [], []] && several.planExplanation.contains("wait for that table’s files")
              && several.canImport, several.planItems.map { $0.after.map(\.text).joined(separator: "+") }.joined(separator: " | ") + " " + (several.manyProblem ?? ""))
        several.truncatesFirst = true
        check("…and with the tables emptied first, has the owners’ file empty both that are there, and says so",
              several.planItems.map(\.preparedBy) == ["\(database).puggledb_t_owners", "\(database).puggledb_t_owners", nil]
                  && several.planExplanation.contains("emptied together"), several.planItems.map { $0.preparedBy ?? "its own" }.joined(separator: " | "))
        several.truncatesFirst = false
        let report = await SelfTest.finishTransfer(await several.start(), seconds: 120)
        let counts = await value("SELECT CONCAT((SELECT COUNT(*) FROM puggledb_t_pets WHERE id > 1000), '/', (SELECT COUNT(*) FROM puggledb_t_owners WHERE id >= 100), '/', "
                                 + "(SELECT COUNT(*) FROM puggledb_t_visits WHERE day >= '2026-11-01'))")
        check("files imported at once into tables that refer to one another all go in, whole, and the report says how",
              report?.documents == 3550 && report?.failed == 0 && report?.parts.map(\.documents) == [3000, 500, 50] && counts == "3000/500/50"
                  && report?.notes == [loadNote("3,550 rows", localInfile: localInfile)],
              "\(report?.documents ?? -1) in, \(report?.failed ?? -1) failed, \(counts ?? "?"): \(report?.issues.first.map { "\($0.location): \($0.message)" } ?? "") "
                  + (report?.notes.joined(separator: " | ") ?? ""))
        check("…in the report that opens over the window", await SelfTest.transferSheetTitle(on: window) == "Import 3 files")
        await SelfTest.endTransferSheets(on: window)
        for sql in ["DROP TABLE IF EXISTS puggledb_t_visits", "DELETE FROM puggledb_t_pets WHERE id > 1000", "DELETE FROM puggledb_t_owners WHERE id >= 100"] {
            _ = try? await connection.session?.execute(sql, in: database)
        }
    }

    // MARK: Drops on the explorer

    /// The explorer's row for a node, read and shown.
    private func row(_ node: RelationalExplorerNode, on other: RelationalOpenConnection) async -> RelationalExplorerItem? {
        guard await controller.explorer.reveal(node, in: other) else { return nil }
        return controller.explorer.item(for: node.id, in: other.id)
    }

    /// A database's node on a connection.
    private func databaseNode(_ name: String, on other: RelationalOpenConnection) async -> RelationalExplorerNode? {
        await other.refreshDatabases()
        await other.loadExplorerRoots()
        guard let databases = other.explorerRoots?.first(where: { $0.kind == "databases" }) else { return nil }
        other.forgetChildren(of: databases.id)
        await other.loadChildren(of: databases)
        return other.explorerChildren[databases.id]?.first { $0.title == name }
    }

    /// Drags what's on the pasteboard over a row of the explorer and drops it there, as the outline hears of it; false when
    /// the row doesn't take it.
    private func drop(_ pasteboard: NSPasteboard, on item: RelationalExplorerItem) -> Bool {
        let explorer = controller.explorer
        let drag = SelfTestExplorerDrag(pasteboard)
        guard explorer.outlineView(explorer.outline, validateDrop: drag, proposedItem: item, proposedChildIndex: NSOutlineViewDropOnItemIndex) == .copy else { return false }
        return explorer.outlineView(explorer.outline, acceptDrop: drag, item: item, childIndex: NSOutlineViewDropOnItemIndex)
    }

    /// Drops files on the scratch database in the explorer: one imported into a new table, two as an import of several,
    /// and a script run on it.
    private func checkDroppedFiles(window: NSWindow, folder: URL) async {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("PuggleDB self-test files \(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        func put(_ urls: [URL]) {
            pasteboard.clearContents()
            pasteboard.writeObjects(urls.map { $0 as NSURL })
        }
        let toys = folder.appendingPathComponent("puggledb_t_toys.csv")
        try? Data("toy,price\nRope,4.50\nDuck,6.25\n".utf8).write(to: toys)
        let treats = folder.appendingPathComponent("puggledb_t_treats.json")
        try? Data(#"[{"treat": "Bone", "price": 1.5}]"#.utf8).write(to: treats)
        guard let node = await databaseNode(database, on: connection), let item = await row(node, on: connection) else {
            check("the explorer shows the scratch database", false)
            return
        }
        put([toys])
        let dropped = drop(pasteboard, on: item)
        let opened = await SelfTest.transferSheetTitle(on: window) == "Import"
        guard dropped, opened, let importing = RelationalImportSheet.shown else {
            check("a file dropped on a MySQL database in the explorer opens Import there", false, "dropped \(dropped), \(window.attachedSheet?.title ?? "no sheet")")
            await SelfTest.endTransferSheets(on: window)
            return
        }
        _ = await SelfTest.waitFor(20) { !importing.isReading && importing.columns.count == 2 && importing.tableNames.contains("puggledb_t_pets") }
        check("a file dropped on a MySQL database in the explorer opens Import there, into a new table named for the file",
              importing.database == database && importing.table == "puggledb_t_toys" && importing.isNewTable && importing.canImport
                  && controller.workspace.treeSelection == .node(connection.id, node),
              "\(importing.database).\(importing.table), \(importing.setupProblem ?? "")")
        let report = await SelfTest.finishTransfer(await importing.start())
        let count = await value("SELECT COUNT(*) FROM puggledb_t_toys")
        check("…and imports it", report?.documents == 2 && count == "2", "\(report?.documents ?? -1) rows, \(count ?? "?")")
        await SelfTest.endTransferSheets(on: window)

        put([toys, treats])
        _ = drop(pasteboard, on: item)
        _ = await SelfTest.transferSheetTitle(on: window)
        let several = RelationalImportSheet.shown
        check("several files dropped on it open as an import of several", several?.isMany == true && several?.fileRows.map(\.target) == ["puggledb_t_toys", "puggledb_t_treats"],
              several?.fileRows.map(\.target).joined(separator: ", ") ?? "no sheet")
        await SelfTest.endTransferSheets(on: window)

        if let tables = await nodes(), let petsRow = await row(tables.pets, on: connection) {
            put([toys])
            _ = drop(pasteboard, on: petsRow)
            _ = await SelfTest.transferSheetTitle(on: window)
            check("a file dropped on a table opens Import into it", RelationalImportSheet.shown?.table == "puggledb_t_pets" && RelationalImportSheet.shown?.database == database,
                  RelationalImportSheet.shown?.table ?? "no sheet")
            await SelfTest.endTransferSheets(on: window)
        } else {
            check("a file dropped on a table opens Import into it", false, "no row")
        }

        let script = folder.appendingPathComponent("dropped.sql")
        try? Data("SELECT 1;\n".utf8).write(to: script)
        put([script])
        _ = drop(pasteboard, on: item)
        check("a script dropped on it opens Run SQL File there", await SelfTest.transferSheetTitle(on: window) == "Run SQL File")
        await SelfTest.endTransferSheets(on: window)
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
        dump.options.keepsDefiners = true
        check("the dump sheet says what keeping definers needs, naming Aurora only on Aurora", dump.definersNote.contains("SET_ANY_DEFINER")
              && dump.definersNote.contains("Aurora") == connection.isAurora, dump.definersNote)
        dump.options.keepsDefiners = false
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
                  // MariaDB keeps a trigger's statement as it was written.
                  && script.contains("VIEW `puggledb_t_pet_names`") && script.contains(SelfTest.runsMariaDB ? "TRIGGER puggledb_t_pets_trim" : "TRIGGER `puggledb_t_pets_trim`")
                  && script.contains("DROP TABLE IF EXISTS")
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
        } else {
            check("MySQL's dump sheet opens on a table", false)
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

    // MARK: Names written two ways

    /// A dump of several databases, two of whose names differ only in how an accent is written: its list gives each a
    /// checkbox of its own, checking the second keeps the first, and the script makes, uses and fills each.
    private func checkDumpOfNamesWrittenTwoWays(window: NSWindow, folder: URL) async {
        let both = [twins.composed, twins.decomposed], tables = ["puggledb_t_one", "puggledb_t_two"]
        guard let session = connection.session else { return }
        do {
            // Named in full, outside any database: the session keeps its connections to a database by the name as a
            // String, which takes the two for one.
            for (name, table) in zip(both, tables) {
                _ = try await session.execute("CREATE DATABASE `\(name)`", in: "")
                _ = try await session.execute("CREATE TABLE `\(name)`.\(table) (id INT PRIMARY KEY)", in: "")
                _ = try await session.execute("INSERT INTO `\(name)`.\(table) VALUES (1)", in: "")
            }
        } catch {
            check("two databases whose names differ only in how an accent is written are made, as MySQL keeps both", false, OpenConnection.message(error))
            return
        }
        await connection.refreshDatabases()
        guard let dump = MySQLDatabaseDumpSheet.show(scope: .database(twins.composed), connection: connection, over: window) else {
            check("MySQL's dump sheet opens on a database whose name has an accent", false)
            return
        }
        let start = Date()
        dump.scopeKind = .databases
        // What checking the second one's checkbox does.
        dump.chosenDatabases.insert(ScalarName(twins.decomposed))
        try? await Task.sleep(for: .milliseconds(500))
        let listed = dump.databaseNames.filter { $0.hasPrefix("puggledb_t_transfer_caf") }
        let complaints = SelfTest.swiftUIComplaints(since: start, naming: twins)
        check("a dump of several databases lists two whose names differ only in how an accent is written, a checkbox each, and holds both once both are checked",
              listed.count == 2 && complaints.isEmpty && Set(dump.databasesChosen.map { Array($0.utf8) }) == Set(both.map { Array($0.utf8) }),
              "\(listed.count) listed, \(dump.databasesChosen.count) chosen. " + (complaints.first ?? ""))
        let file = folder.appendingPathComponent("names written two ways.sql")
        let report = await SelfTest.finishTransfer(dump.start(to: file), seconds: 60)
        let script = (try? Data(contentsOf: file)) ?? Data()
        func at(_ text: String) -> Int? { script.range(of: Data(text.utf8))?.lowerBound }
        let uses = both.map { at("USE `" + $0 + "`;") }, made = tables.map { at("CREATE TABLE `" + $0 + "`") }, filled = tables.map { at("INSERT INTO `" + $0 + "`") }
        // Each table, and its rows, after its own database's USE, and before the other's when that comes later.
        let placed = (0..<2).allSatisfy { index in
            guard let use = uses[index], let table = made[index], let rows = filled[index], table > use, rows > table else { return false }
            guard let other = uses[1 - index], other > use else { return true }
            return rows < other
        }
        check("…and its script makes and uses each, each one's table and rows under its own USE", report != nil && placed,
              "USE at \(uses.map { $0.map(String.init) ?? "none" }), tables at \(made.map { $0.map(String.init) ?? "none" })")
        await SelfTest.endTransferSheets(on: window)
        for name in both { await drop(name) }
        await connection.refreshDatabases()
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
        } else {
            check("Run SQL File opens on the dump", false)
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
        } else {
            check("Run SQL File opens on a script that fails", false)
        }
    }

    // MARK: Paste Tables

    private func checkPaste(window: NSWindow, pets: RelationalObjectRef, owners: RelationalObjectRef) async {
        _ = try? await connection.session?.execute("CREATE DATABASE `\(copied)`", in: "")
        await connection.refreshDatabases()
        await checkEmptyFolder(window: window)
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

    /// Dump to SQL File… on the Tables folder of a database that has no tables yet.
    private func checkEmptyFolder(window: NSWindow) async {
        let name = "Dump to SQL File on an empty folder says there's nothing to dump, instead of dumping the whole database"
        guard let node = await databaseNode(copied, on: connection) else {
            check(name, false, "no database")
            return
        }
        await connection.loadChildren(of: node)
        guard let tables = connection.explorerChildren[node.id]?.first(where: { $0.kind == "tables" }) else {
            check(name, false, "no Tables folder")
            return
        }
        controller.workspace.treeSelection = .node(connection.id, tables)
        controller.dumpToSQLFile(nil)
        _ = await SelfTest.waitFor(10) { window.attachedSheet != nil }
        func texts(in view: NSView?) -> [String] {
            guard let view else { return [] }
            return ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap { texts(in: $0) }
        }
        let words = texts(in: window.attachedSheet?.contentView)
        check(name, words.contains("There’s nothing to dump.") && words.contains { $0.contains("The Tables folder of \(copied)") },
              words.isEmpty ? window.attachedSheet?.title ?? "no sheet" : words.joined(separator: " | "))
        await SelfTest.endTransferSheets(on: window)
        controller.workspace.treeSelection = .connection(connection.id)
    }

    // MARK: Tables dragged between connections

    /// Drags the scratch tables from this connection onto a database of a second connection to the same server, and (with
    /// `-DBMySQLSecondPort`) of a connection to another server, and pastes them there.
    private func checkDraggedTables(window: NSWindow) async {
        guard var profile = connection.mySQLProfile, let password = DebugLaunchOptions.rawArgument("DBMySQLPassword") else {
            check("the sample connection's settings are there to copy", false)
            return
        }
        let workspace = controller.workspace
        profile.database = ""
        await checkDraggedTables(to: profile, named: "the same server", password: password, window: window)
        let second = UserDefaults.standard.integer(forKey: "DBMySQLSecondPort")
        if second > 0 {
            profile.port = second
            await checkDraggedTables(to: profile, named: "another server", password: password, window: window)
        }
        workspace.treeSelection = .connection(connection.id)
    }

    private func checkDraggedTables(to settings: MySQLProfile, named place: String, password: String, window: NSWindow) async {
        var profile = settings
        profile.id = MySQLProfile.ID(UUID())
        profile.name = "Pug Shop (\(place))"
        let saved = SavedConnection(mySQL: profile)
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: password))
        let workspace = controller.workspace
        let other = workspace.connect(saved)
        let connected = await SelfTest.waitFor(60) { other.session != nil && other.databases != nil }
        if connected, let session = other.session {
            _ = try? await session.execute("DROP DATABASE IF EXISTS `\(dragged)`", in: "")
            _ = try? await session.execute("CREATE DATABASE `\(dragged)`", in: "")
            await checkDrag(to: other, place: place, window: window)
            _ = try? await session.execute("DROP DATABASE IF EXISTS `\(dragged)`", in: "")
        } else {
            check("a second connection, to \(place), connects beside the first", false, other.databasesError ?? "\(other.state)")
        }
        workspace.disconnect(other.id)
        await app.library.delete([saved.id])
    }

    private func checkDrag(to other: RelationalOpenConnection, place: String, window: NSWindow) async {
        let explorer = controller.explorer
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("PuggleDB self-test tables \(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        guard let found = await nodes(), let ownersNode = connection.explorerChildren[found.tables.id]?.first(where: { $0.object == ref("puggledb_t_owners") }),
              let petsRow = await row(found.pets, on: connection), let ownersRow = explorer.item(for: ownersNode.id, in: connection.id) else {
            check("the explorer shows the tables to drag to \(place)", false)
            return
        }
        explorer.select([.node(connection.id, found.pets), .node(connection.id, ownersNode)])
        let writers = [ownersRow, petsRow].compactMap { explorer.outlineView(explorer.outline, pasteboardWriterForItem: $0) }
        pasteboard.clearContents()
        pasteboard.writeObjects(writers)
        let clipboard = RelationalTableClipboard.read(from: pasteboard)
        check("two tables selected drag out of the explorer as one drag (to \(place))", writers.count == 1 && Set(clipboard?.tables.map(\.name) ?? []) == ["puggledb_t_pets", "puggledb_t_owners"]
              && clipboard?.connectionID == connection.id, "\(writers.count): \(clipboard?.tables.map(\.name).joined(separator: ", ") ?? "no tables")")
        guard let target = await databaseNode(dragged, on: other), let targetRow = await row(target, on: other) else {
            check("the explorer shows the database to drop on (\(place))", false)
            return
        }
        let dropped = drop(pasteboard, on: targetRow)
        let opened = await SelfTest.transferSheetTitle(on: window) == "Paste Tables"
        guard dropped, opened, let paste = RelationalPasteTablesSheet.shown else {
            check("tables dropped on a database of another MySQL connection (\(place)) open Paste Tables there", false, "dropped \(dropped), \(window.attachedSheet?.title ?? "no sheet")")
            await SelfTest.endTransferSheets(on: window)
            return
        }
        check("tables dropped on a database of another MySQL connection (\(place)) open Paste Tables there, under their own names",
              paste.source.id == connection.id && paste.target.id == other.id && paste.database == dragged && paste.setupProblem == nil
                  && Set(paste.rows.map(\.name)) == ["puggledb_t_pets", "puggledb_t_owners"], "\(paste.target.name) \(paste.database): \(paste.setupProblem ?? "")")
        let report = await SelfTest.finishTransfer(paste.run(), seconds: 90)
        let sums = "SELECT CONCAT((SELECT COUNT(*) FROM puggledb_t_pets), '/', (SELECT COUNT(*) FROM puggledb_t_owners), '/', (SELECT SUM(CRC32(CONCAT_WS('|', id, owner_id, name, born, "
            + "weight, seen, name_length))) FROM puggledb_t_pets), '/', (SELECT COUNT(*) FROM information_schema.REFERENTIAL_CONSTRAINTS WHERE CONSTRAINT_SCHEMA = DATABASE()))"
        let here = await value(sums)
        let there = await value(sums, in: dragged, on: other)
        check("…and copy there with every value and the foreign key between them", report?.documents == 7 && report?.failed == 0 && there != nil && there == here,
              "\(report?.documents ?? -1) rows, \(there ?? "?") there, \(here ?? "?") here, \(report?.issues.first?.message ?? "")")
        await SelfTest.endTransferSheets(on: window)
        guard place == "the same server" else { return }
        // Dropped on their own database, through the other connection, they'd be pasted onto themselves.
        if let own = await databaseNode(database, on: other), let ownRow = await row(own, on: other), drop(pasteboard, on: ownRow) {
            _ = await SelfTest.transferSheetTitle(on: window)
            let onto = RelationalPasteTablesSheet.shown
            onto?.existing = .truncate
            let operation = onto?.run()
            _ = await SelfTest.waitFor(60) { operation?.isRunning != true }
            var message = ""
            if case .failed(let words)? = operation?.state { message = words }
            let rows = await value("SELECT COUNT(*) FROM puggledb_t_pets")
            check("tables dropped on their own database through another connection aren't pasted onto themselves", message.contains("reached another way") && rows == "4",
                  "\(message), \(rows ?? "?") rows")
        } else {
            check("tables dropped on their own database through another connection aren't pasted onto themselves", false, "not dropped")
        }
        await SelfTest.endTransferSheets(on: window)
    }

    private func cleanUp() async {
        for name in [restored, copied, dragged, database, twins.composed, twins.decomposed] { await drop(name) }
        await connection.refreshDatabases()
        check("the scratch databases are dropped afterwards",
              await value("SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME LIKE 'puggledb\\_t\\_transfer%'", in: "") == "0")
        controller.workspace.treeSelection = .connection(connection.id)
    }
}

/// A drag over the explorer's outline, as AppKit tells its data source of one, holding what's on a pasteboard.
private final class SelfTestExplorerDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard

    init(_ pasteboard: NSPasteboard) {
        draggingPasteboard = pasteboard
    }

    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation = NSDraggingFormation.default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}

    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}
#endif
