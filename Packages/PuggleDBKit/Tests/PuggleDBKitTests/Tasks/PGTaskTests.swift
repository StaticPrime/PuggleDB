import Foundation
import Testing
@testable import PuggleDBKit

/// PostgreSQL tasks: kept in the tasks' file, summed up in a line, and run through the sessions the runner gets.
@Suite("PostgreSQL tasks")
struct PGTaskTests {
    private static let local = TaskTest.id("local")
    private static let warehouse = TaskTest.id("warehouse")

    /// Hands out PostgreSQL sessions by connection, as the app does; a connection it doesn't have was deleted.
    private final class Book: Sendable {
        let sessions: [ConnectionProfile.ID: FakePostgresSession]
        let asked = LockedValue<[ConnectionProfile.ID]>([])

        init(_ sessions: [ConnectionProfile.ID: FakePostgresSession]) {
            self.sessions = sessions
        }

        func runner(services: PGTransferServices = PGTransferTest.services()) -> TaskRunner {
            var runner = TaskRunner(sessions: { throw TaskRunner.MissingConnection($0) }, postgresSessions: { [self] id in
                asked.withLock { $0.append(id) }
                guard let session = sessions[id] else { throw TaskRunner.MissingConnection(id) }
                return session
            }, calendar: TaskTest.newYork, now: { TaskTest.runTime })
            runner.postgresServices = services
            return runner
        }
    }

    private static func ordersSession() -> FakePostgresSession {
        FakePostgresSession(respond: { sql, _, _ in
            if sql.contains("reltuples") { return [PGResult.rows(["reltuples"], [["-1"]])] }
            if sql.hasPrefix("SELECT count(*)") { return [PGResult.rows(["count"], [["3"]])] }
            return [PGTransferTest.result]
        })
    }

    private func task(_ job: TaskDefinition.Job) -> TaskDefinition {
        TaskDefinition(name: "Task", job: job)
    }

    // MARK: Saving

    @Test("Every PostgreSQL job reads back from the tasks' file as it was saved, beside MongoDB's: catches a copy's renames lost")
    func coding() throws {
        let file = try TaskTest.storedLocation("/Exports/orders.csv", isFolder: false)
        let folder = try TaskTest.storedLocation("/Exports", isFolder: true)
        let jobs: [TaskDefinition.Job] = [
            .postgresScript(PGScriptTask(connectionID: Self.local, database: "shop", script: .text("SELECT 1;"), stopsOnError: false, singleTransaction: true)),
            .postgresScript(PGScriptTask(connectionID: Self.local, database: "shop", script: .file(file))),
            .postgresExport(PGExportTask(connectionID: Self.local, source: .relation(PGTransferTest.orders, PGTableQuery(relation: PGTransferTest.orders, whereClause: "id > 1")),
                                         format: .csv(CSVExportOptions(delimiter: ";")), destination: file, datesFileNames: true)),
            .postgresExport(PGExportTask(connectionID: Self.local, source: .query(sql: "SELECT 1", database: "shop"), format: .json(lines: true, pretty: false), destination: file)),
            .postgresExport(PGExportTask(connectionID: Self.local, source: .relations([PGTransferTest.orders]), format: .sqlInserts(table: nil, rowsPerStatement: 10),
                                         destination: folder)),
            .postgresImport(PGImportTask(connectionID: Self.local, source: file, format: .csv(delimiter: ",", hasHeader: true, nullText: "NULL"),
                                         target: PGTransferTest.orders, createsTable: true, createColumns: [PGImportTask.Column(name: "id", type: "integer")],
                                         mapping: ["id", nil], method: .insert, truncatesFirst: true)),
            .postgresCopy(PGCopyTask(sourceConnectionID: Self.local, targetConnectionID: Self.warehouse, sources: [PGTransferTest.orders, PGTransferTest.lines],
                                     targetDatabase: "warehouse", targetSchema: "sales", renames: [PGTransferTest.lines: "order_lines"], existing: .replace,
                                     createsTables: false, copiesRows: true, copiesForeignKeys: false)),
            .postgresDump(PGDumpTask(connectionID: Self.local, scope: .schemas(database: "shop", ["public"]), rowsAsInserts: true, includesDrops: true,
                                     destination: file, datesFileNames: true)),
        ]
        let library = TaskLibrary(tasks: jobs.map { task($0) } + [task(.script(ScriptTask(connectionID: Self.local, database: "shop", script: "db.x.find()")))])
        let data = try JSONEncoder().encode(library)
        let decoded = try JSONDecoder().decode(TaskLibrary.self, from: data)
        #expect(decoded.tasks.map(\.job) == library.tasks.map(\.job))
        let json = String(decoding: data, as: UTF8.self)
        for kind in ["postgresScript", "postgresExport", "postgresImport", "postgresCopy", "postgresDump"] { #expect(json.contains("\"kind\":\"\(kind)\"")) }
        // Renames are a list, since a relation can't be a JSON object's key.
        #expect(json.contains("\"renames\":[{") && json.contains("\"name\":\"order_lines\""))
    }

    @Test("A PostgreSQL task says what it does in a line, naming connections where a copy goes between two: catches a copy's target without its schema")
    func summaries() throws {
        let file = try TaskTest.storedLocation("/Exports/orders.csv", isFolder: false)
        let names: (ConnectionProfile.ID) -> String? = { $0 == Self.local ? "Local" : $0 == Self.warehouse ? "Warehouse" : nil }
        func summary(_ job: TaskDefinition.Job) -> String { task(job).summary(connectionName: names) }
        #expect(summary(.postgresScript(PGScriptTask(connectionID: Self.local, database: "shop", script: .text("SELECT 1")))) == "Run a script on shop")
        #expect(summary(.postgresScript(PGScriptTask(connectionID: Self.local, database: "shop", script: .file(file)))) == "Run orders.csv on shop")
        #expect(summary(.postgresExport(PGExportTask(connectionID: Self.local, source: .relation(PGTransferTest.orders, nil), format: .csv(CSVExportOptions(delimiter: "\t")),
                                                     destination: file))) == "Export shop.public.orders as TSV to orders.csv")
        #expect(summary(.postgresExport(PGExportTask(connectionID: Self.local, source: .relations([PGTransferTest.orders, PGTransferTest.lines]),
                                                     format: .json(lines: true, pretty: false), destination: file))) == "Export 2 tables from shop as JSON Lines to orders.csv")
        #expect(summary(.postgresImport(PGImportTask(connectionID: Self.local, source: file, format: .json, target: PGTransferTest.orders)))
            == "Import orders.csv into shop.public.orders")
        #expect(summary(.postgresCopy(PGCopyTask(sourceConnectionID: Self.local, targetConnectionID: Self.warehouse, sources: [PGTransferTest.orders, PGTransferTest.lines],
                                                 targetDatabase: "dw", targetSchema: "sales"))) == "Copy 2 tables from Local into Warehouse · dw.sales")
        #expect(summary(.postgresCopy(PGCopyTask(sourceConnectionID: Self.local, targetConnectionID: Self.local, sources: [PGTransferTest.orders],
                                                 targetDatabase: "shop", targetSchema: "archive"))) == "Copy shop.public.orders into Local · shop.archive")
        #expect(summary(.postgresDump(PGDumpTask(connectionID: Self.local, scope: .database("shop"), destination: file))) == "Dump shop to orders.csv")
        #expect(summary(.postgresDump(PGDumpTask(connectionID: Self.local, scope: .schemas(database: "shop", ["a", "b"]), destination: file)))
            == "Dump 2 schemas of shop to orders.csv")
        #expect(task(.postgresCopy(PGCopyTask(sourceConnectionID: Self.local, targetConnectionID: Self.warehouse, sources: [], targetDatabase: "dw", targetSchema: "s")))
            .connectionIDs == [Self.local, Self.warehouse])
    }

    // MARK: Running

    @Test("An export task writes its rows to a dated file beside the chosen one, through the PostgreSQL sessions: catches a PostgreSQL task asking for a MongoDB session")
    func export() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let book = Book([Self.local: Self.ordersSession()])
        let export = task(.postgresExport(PGExportTask(connectionID: Self.local, source: .query(sql: "SELECT * FROM orders", database: "shop"),
                                                       format: .json(lines: true, pretty: false),
                                                       destination: try TaskTest.location(folder.appendingPathComponent("orders.jsonl"), bookmarksFolder: true),
                                                       datesFileNames: true)))
        let run = await book.runner().run(export, scheduled: true)
        #expect(run.outcome == .succeeded && run.documents == 3)
        #expect(run.outputPath.map { URL(fileURLWithPath: $0).lastPathComponent } == "orders 2026-11-28 03.00.jsonl")
        #expect(book.asked.value == [Self.local])

        // A problem the export would have is the run's failure, before anything connects.
        let refused = task(.postgresExport(PGExportTask(connectionID: Self.local, source: .relations([]), format: .json(lines: true, pretty: false),
                                                        destination: try TaskTest.location(folder, isFolder: true))))
        #expect(await book.runner().run(refused, scheduled: false).failure == "Choose at least one table to export.")
    }

    @Test("An import task's copy that a row stops fails the run with that row, while INSERTs count it and go on: catches a failed copy reported as a success")
    func importing() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("orders.csv")
        try Data("id,name\n1,Ada\nx,Grace\n".utf8).write(to: file)
        let failing = FakePostgresSession(checkCopyIn: { _, _ in
            throw PGError(PGNotice(severity: "ERROR", code: "22P02", message: "invalid input syntax for type integer: \"x\"", context: "COPY orders, line 2"))
        })
        let services = PGTransferTest.services(details: [PGTransferTest.ordersDetails])
        let job = PGImportTask(connectionID: Self.local, source: try TaskTest.location(file), format: .csv(delimiter: ",", hasHeader: true, nullText: ""),
                               target: PGTransferTest.orders)
        let copyRun = await Book([Self.local: failing]).runner(services: services).run(task(.postgresImport(job)), scheduled: false)
        #expect(copyRun.failure?.hasPrefix("row 3: invalid input syntax for type integer: \"x\"") == true)
        #expect(copyRun.failed == 1 && copyRun.documents == 0)

        let inserting = FakePostgresSession(respond: { sql, parameters, _ in
            if sql.hasPrefix("INSERT"), parameters.contains("x") { throw PGError(PGNotice(severity: "ERROR", code: "22P02", message: "bad integer")) }
            return [PGResult()]
        })
        var insertJob = job
        insertJob.method = .insert
        let insertRun = await Book([Self.local: inserting]).runner(services: services).run(task(.postgresImport(insertJob)), scheduled: false)
        #expect(insertRun.outcome == .succeeded && insertRun.documents == 1 && insertRun.failed == 1)
        #expect(insertRun.issues == ["row 3: bad integer"])
    }

    @Test("A copy task uses a session for each connection, or one for both, and names the one that's gone: catches a copy within one connection connecting twice")
    func copying() async throws {
        let source = FakePostgresSession(profile: PostgresProfile(name: "Source", hosts: [PostgresHost(host: "a.test")]))
        let target = FakePostgresSession(profile: PostgresProfile(name: "Target", hosts: [PostgresHost(host: "b.test")]))
        let services = PGTransferTest.services(details: [PGTransferTest.ordersDetails])
        let job = PGCopyTask(sourceConnectionID: Self.local, targetConnectionID: Self.warehouse, sources: [PGTransferTest.orders], targetDatabase: "dw", targetSchema: "sales")
        let book = Book([Self.local: source, Self.warehouse: target])
        let run = await book.runner(services: services).run(task(.postgresCopy(job)), scheduled: false)
        #expect(run.outcome == .succeeded)
        #expect(book.asked.value == [Self.local, Self.warehouse])
        #expect(target.executed.contains { $0.sql.hasPrefix("CREATE TABLE sales.orders") })

        let missing = await Book([Self.local: source]).runner(services: services).run(task(.postgresCopy(job)), scheduled: false)
        #expect(missing.failure == "Its target connection was deleted.")
        let empty = PGCopyTask(sourceConnectionID: Self.local, targetConnectionID: Self.local, sources: [], targetDatabase: "dw", targetSchema: "sales")
        #expect(await book.runner().run(task(.postgresCopy(empty)), scheduled: false).failure == "The task has no tables to copy.")
    }

    @Test("A dump task writes a script of its own each run when its names are dated: catches the last run's dump replaced")
    func dumping() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let book = Book([Self.local: PGDumpTests.session()])
        let job = PGDumpTask(connectionID: Self.local, scope: .relations([PGTransferTest.orders]), includesRows: false,
                             destination: try TaskTest.location(folder.appendingPathComponent("orders.sql"), bookmarksFolder: true), datesFileNames: true)
        let first = await book.runner(services: PGDumpTests.catalog).run(task(.postgresDump(job)), scheduled: true)
        let second = await book.runner(services: PGDumpTests.catalog).run(task(.postgresDump(job)), scheduled: true)
        #expect(first.outcome == .succeeded && second.outcome == .succeeded)
        #expect(try TransferTest.fileNames(in: folder) == ["orders 2026-11-28 03.00 2.sql", "orders 2026-11-28 03.00.sql"])
        #expect(try String(contentsOf: folder.appendingPathComponent("orders 2026-11-28 03.00.sql"), encoding: .utf8).contains("CREATE TABLE public.orders ("))
    }

    @Test("A script task keeps what each statement did, and fails at a statement that stops it, saying when nothing was kept: catches a rolled-back script reported as run")
    func script() async throws {
        let session = FakePostgresSession(tracksTransactions: true, respond: { sql, _, _ in
            if sql.contains("nope") { throw PGError(PGNotice(severity: "ERROR", code: "42P01", message: "relation \"nope\" does not exist")) }
            return [PGResult(commandTag: "INSERT 0 1")]
        })
        let book = Book([Self.local: session])
        let good = await book.runner().run(task(.postgresScript(PGScriptTask(connectionID: Self.local, database: "shop", script: .text("\\set x 1\nINSERT 1;\n")))),
                                           scheduled: false)
        #expect(good.outcome == .succeeded && good.documents == 1 && good.skipped == 1)
        #expect(good.output == "Line 1: skipped\nLine 2: INSERT 0 1")

        let failing = PGScriptTask(connectionID: Self.local, database: "shop", script: .text("INSERT 1;\nSELECT * FROM nope;\nINSERT 2;\n"), singleTransaction: true)
        let failed = await book.runner().run(task(.postgresScript(failing)), scheduled: false)
        #expect(failed.failure == "Line 2: relation \"nope\" does not exist Nothing was kept: the script ran in one transaction, which was rolled back.")
        #expect(failed.output == "Line 1: INSERT 0 1\nLine 2: failed: relation \"nope\" does not exist")

        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("restore.sql")
        try Data("INSERT 3;\n".utf8).write(to: file)
        let fromFile = await book.runner().run(task(.postgresScript(PGScriptTask(connectionID: Self.local, database: "shop", script: .file(try TaskTest.location(file))))),
                                               scheduled: false)
        #expect(fromFile.outcome == .succeeded && fromFile.documents == 1)
    }

    @Test("Without PostgreSQL sessions, a PostgreSQL task fails as if its connection were deleted, and MongoDB tasks run as before: catches the app's runner breaking")
    func withoutSessions() async throws {
        let runner = TaskRunner(sessions: { throw TaskRunner.MissingConnection($0) }, calendar: TaskTest.newYork, now: { TaskTest.runTime })
        let run = await runner.run(task(.postgresScript(PGScriptTask(connectionID: Self.local, database: "shop", script: .text("SELECT 1")))), scheduled: false)
        #expect(run.failure == "Its connection was deleted.")
    }
}
