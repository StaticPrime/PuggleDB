import Foundation
import Testing
@testable import PuggleDBKit

/// The relational tasks on Amazon Aurora MySQL connections: a dump task writes MySQL’s own dump, a copy task makes
/// MySQL’s copy, and an import task bulk-loads through MySQL’s LOAD DATA.
@Suite("MySQL transfer tasks", .timeLimit(.minutes(1)))
struct MySQLTransferTaskTests {
    private static let local = TaskTest.id("aurora")
    private static let archive = TaskTest.id("archive")

    private static func run(_ job: TaskDefinition.Job, sessions: [ConnectionProfile.ID: any RelationalSession]) async -> TaskRun {
        let runner = TaskRunner(sessions: { throw TaskRunner.MissingConnection($0) }, relationalSessions: { id in
            guard let session = sessions[id] else { throw TaskRunner.MissingConnection(id) }
            return session
        }, calendar: TaskTest.newYork, now: { TaskTest.runTime })
        return await runner.run(TaskDefinition(name: "Task", job: job), scheduled: true)
    }

    @Test("A dump task on an Aurora MySQL connection writes MySQL’s dump, from its snapshot, to a dated file of its own: catches a MySQL dump task refused, or written as Generate Scripts")
    func dumpTask() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let dialect = MySQLTransferTestDialect()
            dialect.scripts.set("CREATE TABLE `orders` (`id` int);", for: "orders")
            var server = MySQLDatabaseDumpTests.Server()
            server.tables = [("orders", "BASE TABLE")]
            server.columns = [("orders", "id", "int", "")]
            server.rows = ["orders": [["1"], ["2"]]]
            server.triggers = []
            server.routines = []
            server.events = []
            let answering = server
            let session = ScriptedMySQLTransferSession(dialect: dialect) { sql, loaded, database in try answering.respond(sql, loaded, database) }
            let destination = try TaskTest.location(folder.appendingPathComponent("shop.sql"), bookmarksFolder: true)
            let run = await Self.run(.relationalDump(RelationalDumpTask(connectionID: Self.local, scope: .database("shop"), destination: destination, datesFileNames: true)),
                                     sessions: [Self.local: session])
            #expect(run.outcome == .succeeded && run.documents == 1)
            let written = URL(fileURLWithPath: run.outputPath ?? "")
            #expect(written.lastPathComponent == "shop 2026-11-28 03.00.sql")
            let text = try String(contentsOf: written, encoding: .utf8)
            #expect(text.contains("START TRANSACTION") == false && text.contains("INSERT INTO `orders` (`id`) VALUES (1),(2);"))
            #expect(session.dedicatedSQL.contains("START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY"))
        }
    }

    @Test("A Generate Scripts task on an Aurora MySQL connection writes what Generate Scripts writes, not MySQL’s dump: catches a saved Generate Scripts task that runs the dump instead")
    func generateScriptsTask() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let dialect = MySQLTransferTestDialect()
            dialect.scripts.set("CREATE TABLE `orders` (`id` int);", for: "orders")
            var server = MySQLDatabaseDumpTests.Server()
            server.tables = [("orders", "BASE TABLE")]
            server.columns = [("orders", "id", "int", "")]
            server.rows = ["orders": [["1"], ["2"]]]
            server.triggers = []
            server.routines = []
            server.events = []
            let answering = server
            let session = ScriptedMySQLTransferSession(dialect: dialect) { sql, loaded, database in try answering.respond(sql, loaded, database) }
            let orders = RelationalObjectRef(database: "shop", schema: "", name: "orders")
            var task = RelationalDumpTask(connectionID: Self.local, scope: .objects([orders]),
                                          destination: try TaskTest.location(folder.appendingPathComponent("orders.sql"), bookmarksFolder: true))
            task.usesGenerateScripts = true
            let run = await Self.run(.relationalDump(task), sessions: [Self.local: session])
            #expect(run.outcome == .succeeded && run.documents == 1)
            let text = try String(contentsOf: URL(fileURLWithPath: run.outputPath ?? ""), encoding: .utf8)
            #expect(text == "CREATE TABLE `orders` (`id` int);\n")
            #expect(dialect.scripts.targets == [.object(orders, .table)])
            #expect(!session.sentSQL.contains { $0.contains("CONSISTENT SNAPSHOT") })
        }
    }

    @Test("A Generate Scripts task reads back as one, and a dump task saves as it always did: catches a saved Generate Scripts task that turns into a dump")
    func generateScriptsTaskCoding() throws {
        let file = try TaskTest.storedLocation("/Users/pug/Exports/shop.sql", isFolder: false)
        let dump = RelationalDumpTask(connectionID: Self.local, scope: .database("shop"), destination: file)
        var scripts = dump
        scripts.usesGenerateScripts = true
        let encodedDump = try JSONEncoder().encode(dump)
        let encodedScripts = try JSONEncoder().encode(scripts)
        #expect(try JSONDecoder().decode(RelationalDumpTask.self, from: encodedScripts).usesGenerateScripts)
        #expect(try JSONDecoder().decode(RelationalDumpTask.self, from: encodedDump) == dump)
        #expect(String(decoding: encodedDump, as: UTF8.self).contains("usesGenerateScripts") == false)
    }

    @Test("A copy task between two Aurora MySQL connections makes each table from its own definition and loads its rows: catches a MySQL copy refused as another kind, or made from the catalog’s drafts")
    func copyTask() async throws {
        var target = MySQLTableCopyTests.Server()
        target.database = "archive"
        let task = RelationalCopyTask(sourceConnectionID: Self.local, targetConnectionID: Self.archive, sources: [MySQLTableCopyTests.ref("customers")],
                                      targetDatabase: "archive", targetSchema: "")
        let targetSession = MySQLTableCopyTests.session(target)
        let run = await Self.run(.relationalCopy(task), sessions: [Self.local: MySQLTableCopyTests.session(MySQLTableCopyTests.Server()), Self.archive: targetSession])
        #expect(run.outcome == .succeeded && run.documents == 2 && run.issues.isEmpty)
        #expect(MySQLTableCopyTests.changes(targetSession).first?.hasPrefix("CREATE TABLE `archive`.`customers` (\n  `id` int NOT NULL AUTO_INCREMENT,") == true)
    }

    @Test("An import task with the bulk load sends its file’s rows through LOAD DATA LOCAL INFILE: catches a MySQL import that ignores the bulk load it was asked for")
    func importTask() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let dialect = MySQLTransferTestDialect()
            let customers = RelationalObjectRef(database: "shop", schema: "", name: "customers")
            dialect.tables.add(RelationalTableDetails(object: RelationalObject(ref: customers, kind: .table),
                                                      columns: [RelationalTransferTest.column("id", RelationalColumnType(name: "int", category: .integer), position: 1),
                                                                RelationalTransferTest.column("name", RelationalColumnType(name: "varchar(40)", category: .text), position: 2)]))
            let session = ScriptedMySQLTransferSession(dialect: dialect) { sql, loaded, _ in
                if sql.hasPrefix("SELECT @@GLOBAL.local_infile") { return MySQLTransferTest.facts() }
                if let loaded { return MySQLTransferTest.loaded(MySQLTransferTest.rows(ofLoadFile: loaded).count) }
                return [Scripted.affected(0)]
            }
            let file = try RelationalTransferTest.file("customers.csv", "id,name\n1,Ann\n2,Bob\n", in: folder)
            let task = RelationalImportTask(connectionID: Self.local, source: try TaskTest.location(file), format: .csv(delimiter: ",", hasHeader: true, nullText: ""),
                                            target: customers, method: .bulkLoad)
            let run = await Self.run(.relationalImport(task), sessions: [Self.local: session])
            #expect(run.outcome == .succeeded && run.documents == 2)
            let loads = session.connections.flatMap(\.connection.sentLoads)
            #expect(loads.count == 1 && MySQLTransferTest.rows(ofLoadFile: loads[0].bytes) == [["1", "Ann"], ["2", "Bob"]])
        }
    }
}
