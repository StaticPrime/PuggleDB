import Foundation
import Testing
@testable import PuggleDBKit

/// The relational tasks run through `TaskRunner`: scripts, exports, imports, copies and dumps, with their sessions from
/// `relationalSessions`, dated names, and what each run shows.
@Suite("Relational transfer tasks", .timeLimit(.minutes(1)))
struct RelationalTransferTaskTests {
    private static let local = TaskTest.id("local")
    private static let archive = TaskTest.id("archive")

    private static func runner(_ sessions: [ConnectionProfile.ID: any RelationalSession]) -> TaskRunner {
        TaskRunner(sessions: { throw TaskRunner.MissingConnection($0) }, relationalSessions: { id in
            guard let session = sessions[id] else { throw TaskRunner.MissingConnection(id) }
            return session
        }, calendar: TaskTest.newYork, now: { TaskTest.runTime })
    }

    /// A session that answers PRINT with a message, RAISERROR with an error, SELECTs of orders with a row, and
    /// anything else with a count.
    private static func session(_ dialect: TransferTestDialect = TransferTestDialect()) -> ScriptedRelationalSession {
        RelationalTransferTest.session(dialect: dialect) { sql, _ in
            if sql.hasPrefix("PRINT") { return [.message(Scripted.info("Hello"))] }
            if sql.contains("RAISERROR") { return [.message(Scripted.error("Boom.", line: 1))] }
            if sql.hasPrefix("SELECT") && sql.contains("[orders]") { return Scripted.resultSet(["id", "customer_id", "total"], [["10", "1", "12.50"]]) }
            return nil
        }
    }

    private static func run(_ job: TaskDefinition.Job, sessions: [ConnectionProfile.ID: any RelationalSession]) async -> TaskRun {
        await runner(sessions).run(TaskDefinition(name: "Task", job: job), scheduled: true)
    }

    @Test("A script task keeps each batch’s messages and outcome as its output, and fails at the first error with its line: catches a run that says it succeeded after a failure")
    func script() async throws {
        let text = "PRINT 'hi'\nGO\nUPDATE t SET a = 1\nGO\nRAISERROR('x', 16, 1)\nGO\nSELECT 1\n"
        let failed = await Self.run(.relationalScript(RelationalScriptTask(connectionID: Self.local, database: "shop", script: .text(text))), sessions: [Self.local: Self.session()])
        #expect(failed.output == "Line 1: Hello\nLine 1: done\nLine 3: (1 row affected)\nLine 5: failed: Boom.")
        #expect(failed.failure == "Line 5: Boom." && failed.documents == 2 && failed.failed == 1)
        let rolledBack = await Self.run(.relationalScript(RelationalScriptTask(connectionID: Self.local, database: "shop", script: .text(text), singleTransaction: true)),
                                        sessions: [Self.local: Self.session()])
        #expect(rolledBack.failure == "Line 5: Boom. Nothing was kept: the script ran in one transaction, which was rolled back.")
        let going = await Self.run(.relationalScript(RelationalScriptTask(connectionID: Self.local, database: "shop", script: .text(text), stopsOnError: false)),
                                   sessions: [Self.local: Self.session()])
        #expect(going.outcome == .succeeded && going.documents == 3 && going.failed == 1 && going.issues == ["line 5: Boom."])
    }

    @Test("A script task reads its file each run, and fails with a sentence when its connection is gone: catches a scheduled script that crashes or runs nowhere")
    func scriptFile() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let file = try RelationalTransferTest.file("nightly.sql", "UPDATE t SET a = 1\nGO 2\n", in: folder)
            let job = TaskDefinition.Job.relationalScript(RelationalScriptTask(connectionID: Self.local, database: "shop", script: .file(try TaskTest.location(file))))
            let session = Self.session()
            let run = await Self.run(job, sessions: [Self.local: session])
            #expect(run.outcome == .succeeded && run.documents == 2 && session.sentSQL == ["UPDATE t SET a = 1\n", "UPDATE t SET a = 1\n"])
            #expect(await Self.run(job, sessions: [:]).failure == "Its connection was deleted.")
        }
    }

    @Test("An export task writes a file of its own each run when it dates names, beside the file or in the folder: catches a nightly export replacing last night’s")
    func export() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let file = try TaskTest.location(folder.appendingPathComponent("orders.csv"), bookmarksFolder: true)
            let job = TaskDefinition.Job.relationalExport(RelationalExportTask(connectionID: Self.local, source: .object(RelationalTransferTest.orders, nil),
                                                                               format: .csv(CSVExportOptions()), destination: file, datesFileNames: true))
            let first = await Self.run(job, sessions: [Self.local: Self.session()])
            let second = await Self.run(job, sessions: [Self.local: Self.session()])
            #expect(first.outcome == .succeeded && first.documents == 1)
            #expect(URL(fileURLWithPath: first.outputPath ?? "").lastPathComponent == "orders 2026-11-28 03.00.csv")
            #expect(URL(fileURLWithPath: second.outputPath ?? "").lastPathComponent == "orders 2026-11-28 03.00 2.csv")
            let into = folder.appendingPathComponent("exports", isDirectory: true)
            try FileManager.default.createDirectory(at: into, withIntermediateDirectories: true)
            let folderJob = TaskDefinition.Job.relationalExport(RelationalExportTask(connectionID: Self.local, source: .objects([RelationalTransferTest.orders]),
                                                                                     format: .json(lines: true, pretty: false),
                                                                                     destination: try TaskTest.location(into, isFolder: true), datesFileNames: true))
            _ = await Self.run(folderJob, sessions: [Self.local: Self.session()])
            #expect(try FileManager.default.contentsOfDirectory(atPath: into.path) == ["dbo.orders 2026-11-28 03.00.jsonl"])
            let refused = TaskDefinition.Job.relationalExport(RelationalExportTask(connectionID: Self.local, source: .query(sql: "SELECT 1", database: "shop"),
                                                                                   format: .sqlInserts(table: nil, rowsPerStatement: 1), destination: file))
            #expect(await Self.run(refused, sessions: [:]).failure == "Name the table the INSERT statements write to: a query has no table of its own.")
        }
    }

    @Test("An import task reads its file into the table, counting what went in and what didn’t: catches an import task that reports nothing")
    func importTask() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let dialect = TransferTestDialect()
            dialect.tables.add(RelationalTransferTest.customersTable())
            let file = try RelationalTransferTest.file("customers.csv", "id,name\n1,Ann\nx,Bob\n", in: folder)
            let job = TaskDefinition.Job.relationalImport(RelationalImportTask(connectionID: Self.local, source: try TaskTest.location(file),
                                                                               format: .csv(delimiter: ",", hasHeader: true, nullText: ""), target: RelationalTransferTest.customers))
            let run = await Self.run(job, sessions: [Self.local: Self.session(dialect)])
            #expect(run.outcome == .succeeded && run.documents == 1 && run.failed == 1 && run.issues == ["row 3: “id”: “x” isn’t a whole number."])
        }
    }

    @Test("A copy task copies between its two connections, naming the one that’s gone when it can’t: catches a copy that fails without saying which side")
    func copy() async throws {
        let sourceDialect = TransferTestDialect()
        sourceDialect.tables.add(RelationalTransferTest.ordersTable(), rows: 1)
        let task = RelationalCopyTask(sourceConnectionID: Self.local, targetConnectionID: Self.archive, sources: [RelationalTransferTest.orders], targetDatabase: "archive",
                                      targetSchema: "dbo", usesBulkLoad: false)
        let target = Self.session()
        let run = await Self.run(.relationalCopy(task), sessions: [Self.local: Self.session(sourceDialect), Self.archive: target])
        #expect(run.outcome == .succeeded && run.documents == 1 && run.issues.isEmpty)
        #expect(target.sentSQL.contains("INSERT INTO [dbo].[orders] ([id], [customer_id], [total]) VALUES (10, 1, 12.50)"))
        #expect(await Self.run(.relationalCopy(task), sessions: [Self.local: Self.session(sourceDialect)]).failure == "Its target connection was deleted.")
        var empty = task
        empty.sources = []
        #expect(await Self.run(.relationalCopy(empty), sessions: [:]).failure == "The task has no tables to copy.")
    }

    @Test("A dump task writes its script to a dated file of its own: catches a nightly dump replacing last night’s")
    func dump() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let dialect = TransferTestDialect()
            dialect.tables.add(RelationalTransferTest.ordersTable())
            dialect.tables.setSchemas([RelationalSchema(name: "dbo")], in: "shop")
            let destination = try TaskTest.location(folder.appendingPathComponent("shop.sql"), bookmarksFolder: true)
            let job = TaskDefinition.Job.relationalDump(RelationalDumpTask(connectionID: Self.local, scope: .database("shop"), destination: destination, datesFileNames: true))
            let run = await Self.run(job, sessions: [Self.local: Self.session(dialect)])
            #expect(run.outcome == .succeeded && URL(fileURLWithPath: run.outputPath ?? "").lastPathComponent == "shop 2026-11-28 03.00.sql")
            #expect(try String(contentsOfFile: run.outputPath ?? "", encoding: .utf8) == dialect.scripting.output)
        }
    }
}
