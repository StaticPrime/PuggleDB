import Foundation
import Testing
@testable import PuggleDBKit

@Suite("DynamoDB tasks", .timeLimit(.minutes(1)))
struct DynamoDBTaskTests {
    private static let shop = TaskTest.id("dynamo shop")
    private static let analytics = TaskTest.id("dynamo analytics")

    private func runner(_ sessions: [ConnectionProfile.ID: DynamoDBSession]) -> TaskRunner {
        TaskRunner(sessions: { throw TaskRunner.MissingConnection($0) }, dynamoDBSessions: { id in
            guard let session = sessions[id] else { throw TaskRunner.MissingConnection(id) }
            return session
        }, calendar: TaskTest.newYork, now: { TaskTest.runTime })
    }

    private func run(_ job: TaskDefinition.Job, _ sessions: [ConnectionProfile.ID: DynamoDBSession]) async -> TaskRun {
        await runner(sessions).run(TaskDefinition(name: "Task", job: job), scheduled: true)
    }

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dynamodb-tasks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("Saved tasks open with every field missing as its default, and keep what they hold through a save: catches a task saved by an older version failing to open")
    func coding() throws {
        let id = Self.shop.rawValue.uuidString
        let export = try JSONDecoder().decode(DynamoDBExportTask.self, from: Data(#"{"connectionID":"\#(id)"}"#.utf8))
        #expect(export.tableNames.isEmpty && export.options == DynamoDBFileOptions() && !export.datesFileNames && export.request == nil)
        let copy = try JSONDecoder().decode(DynamoDBCopyTask.self, from: Data(#"{"sourceConnectionID":"\#(id)","targetConnectionID":"\#(id)","capacityShare":"x"}"#.utf8))
        #expect(copy.createsMissingTables && copy.capacityShare == 0.5 && copy.copiesIntoTablesWithItems)
        let partiQL = try JSONDecoder().decode(DynamoDBPartiQLTask.self, from: Data(#"{"connectionID":"\#(id)","statements":"SELECT 1"}"#.utf8))
        #expect(!partiQL.allowsChanges && partiQL.stopsAtFirstError)
        let full = DynamoDBImportTask(connectionID: Self.shop, tableName: "orders", format: .csv,
                                      csv: DynamoDBCSVImportOptions(delimiter: ";", types: ["n": .number], emptyCells: .null), mode: .skipExisting)
        #expect(try JSONDecoder().decode(DynamoDBImportTask.self, from: JSONEncoder().encode(full)) == full)
        let backup = DynamoDBBackupTask(connectionID: Self.shop, tableNames: ["orders"], keepsLast: 3)
        #expect(try JSONDecoder().decode(DynamoDBBackupTask.self, from: JSONEncoder().encode(backup)) == backup)
        let names: (ConnectionProfile.ID) -> String? = { $0 == Self.shop ? "Pug Shop" : "Analytics" }
        #expect(backup.summary(connectionName: names) == "Back up orders on Pug Shop, keeping the last 3")
        #expect(DynamoDBCopyTask(sourceConnectionID: Self.shop, targetConnectionID: Self.analytics, tableNames: ["a", "b"], targetRegion: "eu-west-1")
            .summary(connectionName: names) == "Copy 2 tables from Pug Shop into Analytics in eu-west-1")
        #expect(DynamoDBPartiQLTask(connectionID: Self.shop, statements: "SELECT * FROM a; SELECT * FROM b;").summary(connectionName: names)
            == "Run 2 PartiQL statements on Pug Shop")
    }

    @Test("PartiQL text splits at semicolons outside strings, quoted names and comments")
    func statements() {
        #expect(DynamoDBTaskStatements.split("SELECT * FROM a; -- note; here\nUPDATE \"b;c\" SET x = 'it''s; fine' WHERE pk = 1 ;/* ; */ ; ;")
            == ["SELECT * FROM a", "-- note; here\nUPDATE \"b;c\" SET x = 'it''s; fine' WHERE pk = 1"])
        #expect(DynamoDBTaskStatements.split("-- only a comment\n").isEmpty)
    }

    @Test("An export task writes each table to a file in the folder, with the run's date in the names when asked: catches a second run replacing the first one's files")
    func export() async throws {
        let fake = DynamoDBDataFake([DynamoDBDataFake.orders(3), DynamoDBDataFake.orders(2, name: "customers")])
        let url = try folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let task = DynamoDBExportTask(connectionID: Self.shop, tableNames: ["orders", "customers"], destination: try TaskTest.location(url, isFolder: true),
                                      options: DynamoDBFileOptions(format: .csv), datesFileNames: true)
        let run = await self.run(.dynamoDBExport(task), [Self.shop: fake.session()])
        #expect(run.failure == nil && run.documents == 5)
        let names = try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
        #expect(names == ["customers 2026-11-28 03.00.csv", "orders 2026-11-28 03.00.csv"])
        #expect(try String(contentsOf: url.appendingPathComponent("orders 2026-11-28 03.00.csv"), encoding: .utf8) == "pk,n\np-1,1\np-2,2\np-3,3\n")

        let file = url.appendingPathComponent("one.json")
        try Data().write(to: file)
        let single = await self.run(.dynamoDBExport(DynamoDBExportTask(connectionID: Self.shop, statement: "SELECT * FROM orders",
                                                                  destination: try TaskTest.location(file))), [Self.shop: fake.session()])
        #expect(single.failure == nil && single.documents == 3 && single.outputPath?.hasSuffix("/one.json") == true)
        let deleted = await self.run(.dynamoDBExport(task), [:])
        #expect(deleted.failure == "Its connection was deleted.")
        let several = await self.run(.dynamoDBExport(DynamoDBExportTask(connectionID: Self.shop, tableNames: ["a", "b"], destination: try TaskTest.location(file))),
                                [Self.shop: fake.session()])
        #expect(several.failure == "An export of several tables goes to a folder.")
    }

    @Test("An import task reads its file into the table, and one that stops at the first bad item fails there: catches a failed item reported as a success")
    func importFile() async throws {
        let fake = DynamoDBDataFake([DynamoDBDataFake.orders(0)])
        let url = try folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let file = url.appendingPathComponent("orders.json")
        try Data(#"[{"pk":"a"},{"n":1},{"pk":"c"}]"#.utf8).write(to: file)
        let task = DynamoDBImportTask(connectionID: Self.shop, tableName: "orders", source: try TaskTest.location(file), format: .plainJSON)
        let run = await self.run(.dynamoDBImport(task), [Self.shop: fake.session()])
        #expect(run.documents == 2 && run.failed == 1 && run.failure == nil)
        var stopping = task
        stopping.stopsAtFirstError = true
        let stopped = await self.run(.dynamoDBImport(stopping), [Self.shop: fake.session()])
        #expect(stopped.failure?.hasPrefix("Item 2:") == true)
    }

    @Test("A copy task copies between connections, and fails naming the tables it couldn't copy")
    func copy() async throws {
        let source = DynamoDBDataFake([DynamoDBDataFake.orders(4)])
        let target = DynamoDBDataFake([DynamoDBDataFake.Table(name: "taken", keys: [("id", "N", "HASH")])])
        let task = DynamoDBCopyTask(sourceConnectionID: Self.shop, targetConnectionID: Self.analytics, tableNames: ["orders"], targetNames: ["orders": "taken"])
        let failed = await self.run(.dynamoDBCopy(task), [Self.shop: source.session(), Self.analytics: target.session()])
        #expect(failed.failure?.hasPrefix("orders → taken: “taken” has the key") == true)
        var renamed = task
        renamed.targetNames = [:]
        target.state.withLock { $0.tables["orders"] = DynamoDBDataFake.orders(0) }
        let copied = await self.run(.dynamoDBCopy(renamed), [Self.shop: source.session(), Self.analytics: target.session()])
        #expect(copied.failure == nil && copied.documents == 4 && target.items("orders").count == 4)
        let missing = await self.run(.dynamoDBCopy(renamed), [Self.shop: source.session()])
        #expect(missing.failure == "Its target connection was deleted.")
    }

    @Test("A backup task backs up every table, waits for each backup, and keeps only the last of its own, never one someone named: catches a task pruning backups it didn't make")
    func backups() async throws {
        let fake = DynamoDBDataFake([DynamoDBDataFake.orders(1), DynamoDBDataFake.orders(1, name: "customers")])
        fake.state.withLock { $0.backups.append((arn: "arn:keep", name: "orders-before-launch", table: "orders", status: "AVAILABLE", created: 1)) }
        let task = DynamoDBBackupTask(connectionID: Self.shop, keepsLast: 1)
        let first = await self.run(.dynamoDBBackup(task), [Self.shop: fake.session()])
        #expect(first.failure == nil && first.documents == 2)
        #expect(first.output?.contains("orders: backed up as orders-2026-11-28-0300.") == true)
        let second = await self.run(.dynamoDBBackup(task), [Self.shop: fake.session()])
        #expect(second.failure == nil && second.output?.contains("orders: deleted orders-2026-11-28-0300, keeping the last 1.") == true)
        let names = fake.state.value.backups.map(\.name)
        #expect(names.sorted() == ["customers-2026-11-28-0300", "orders-2026-11-28-0300", "orders-before-launch"])
        let missing = await self.run(.dynamoDBBackup(DynamoDBBackupTask(connectionID: Self.shop, tableNames: ["nowhere"])), [Self.shop: fake.session()])
        #expect(missing.failed == 1 && missing.failure?.hasPrefix("nowhere:") == true)
    }

    @Test("A PartiQL task runs its statements in order, refuses changes it isn't allowed to make before running any, and counts what SELECTs read")
    func partiQL() async throws {
        let fake = DynamoDBDataFake([DynamoDBDataFake.orders(3)])
        let readOnly = DynamoDBPartiQLTask(connectionID: Self.shop, statements: "SELECT * FROM orders; DELETE FROM orders WHERE pk = 'p-1'")
        let refused = await self.run(.dynamoDBPartiQL(readOnly), [Self.shop: fake.session()])
        #expect(refused.failure?.hasPrefix("The task runs only SELECT statements") == true)
        var allowed = readOnly
        allowed.allowsChanges = true
        let ran = await self.run(.dynamoDBPartiQL(allowed), [Self.shop: fake.session()])
        #expect(ran.failure == nil && ran.documents == 4 && ran.output == "Statement 1: 3 items read.\nStatement 2: done.")
        let failing = await self.run(.dynamoDBPartiQL(DynamoDBPartiQLTask(connectionID: Self.shop, statements: "SELECT * FROM nowhere; SELECT * FROM orders",
                                                                     stopsAtFirstError: false)), [Self.shop: fake.session()])
        #expect(failing.failure == "1 statement failed." && failing.documents == 3 && failing.issues.first?.hasPrefix("Statement 1:") == true)
    }

    @Test("A PartiQL task sends its statements without their comments, and reads whether one changes items from that same text")
    func partiQLComments() async throws {
        let fake = DynamoDBDataFake([DynamoDBDataFake.orders(3)])
        let script = "-- every order\nSELECT * FROM orders /* all of them */;\n/* tidy up */ DELETE FROM orders WHERE pk = 'p-1' -- the first\n-- done"
        let refused = await self.run(.dynamoDBPartiQL(DynamoDBPartiQLTask(connectionID: Self.shop, statements: script)), [Self.shop: fake.session()])
        #expect(refused.failure == "The task runs only SELECT statements, and “DELETE FROM orders WHERE pk = 'p-1'” changes items. Let it make "
            + "changes, or take the statement out.")
        #expect(fake.state.value.statements.isEmpty)
        let ran = await self.run(.dynamoDBPartiQL(DynamoDBPartiQLTask(connectionID: Self.shop, statements: script, allowsChanges: true)),
                                 [Self.shop: fake.session()])
        #expect(ran.failure == nil && ran.output == "Statement 1: 3 items read.\nStatement 2: done.")
        #expect(fake.state.value.statements == ["SELECT * FROM orders", "DELETE FROM orders WHERE pk = 'p-1'"])
    }
}
