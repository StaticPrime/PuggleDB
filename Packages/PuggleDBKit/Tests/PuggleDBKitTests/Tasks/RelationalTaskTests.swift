import Foundation
import Testing
@testable import PuggleDBKit

/// The relational and SQL Server tasks: kept in the tasks' file, summed up in a line, and run through the relational
/// sessions the runner gets.
@Suite("Relational tasks", .timeLimit(.minutes(1)))
struct RelationalTaskTests {
    private static let local = TaskTest.id("local")
    private static let archive = TaskTest.id("archive")
    private static let orders = RelationalObjectRef(database: "shop", schema: "dbo", name: "orders")

    private static func jobs() throws -> [TaskDefinition.Job] {
        let file = try TaskTest.storedLocation("/Exports/orders.csv", isFolder: false)
        let folder = try TaskTest.storedLocation("/Exports", isFolder: true)
        return [
            .relationalScript(RelationalScriptTask(connectionID: local, database: "shop", script: .text("SELECT 1\nGO"), stopsOnError: false, singleTransaction: true)),
            .relationalScript(RelationalScriptTask(connectionID: local, database: "shop", script: .file(file))),
            .relationalExport(RelationalExportTask(connectionID: local, source: .object(orders, RelationalTableQuery(object: orders, whereClause: "total > 5")),
                                                   format: .csv(CSVExportOptions(delimiter: ";")), destination: file, datesFileNames: true)),
            .relationalExport(RelationalExportTask(connectionID: local, source: .query(sql: "SELECT 1", database: "shop"),
                                                   format: .sqlInserts(table: orders, rowsPerStatement: 100), destination: file)),
            .relationalExport(RelationalExportTask(connectionID: local, source: .objects([orders]), format: .json(lines: true, pretty: false), destination: folder)),
            .relationalImport(RelationalImportTask(connectionID: local, source: file, format: .csv(delimiter: ",", hasHeader: true, nullText: "NULL"), target: orders,
                                                   createsTable: true, createColumns: [.init(name: "id", type: "int")], mapping: ["id", nil], method: .bulkLoad,
                                                   truncatesFirst: true)),
            .relationalCopy(RelationalCopyTask(sourceConnectionID: local, targetConnectionID: archive, sources: [orders], targetDatabase: "archive",
                                               targetSchema: "dbo", renames: [orders: "orders_2026"], existing: .replace, copiesIndexes: false)),
            .relationalDump(RelationalDumpTask(connectionID: local, scope: .schemas(database: "shop", ["dbo", "sales"]),
                                               options: RelationalScriptOptions(checkExistence: true, data: .schemaAndData), destination: file, datesFileNames: true)),
            .sqlServerBackup(SQLServerBackupTask(connectionID: local, database: "shop", kind: .differential, folder: "/var/opt/mssql/backup", copyOnly: true,
                                                 compression: .compressed, verify: false, overwrites: true, retainDays: 7)),
            .sqlServerRestore(SQLServerRestoreTask(connectionID: local, backupFiles: ["/backups/shop_full.bak", "/backups/shop_log.trn"], targetDatabase: "shop_copy",
                                                   replaces: true, recovery: .standby, standbyFile: "/backups/undo.dat",
                                                   fileMoves: [.init(logicalName: "shop", path: "/var/opt/mssql/data/shop_copy.mdf")],
                                                   stopAt: TaskTest.utc("2026-11-28T08:00:00Z"))),
            .sqlServerMaintenance(SQLServerMaintenanceTask(connectionID: local, databases: ["shop"], physicalOnly: true, reorganizeAbove: 10, rebuildAbove: 40,
                                                           rebuildsOnline: true, statisticsFullScan: true)),
        ]
    }

    @Test("Every relational and SQL Server job reads back from the tasks' file as it was saved, under its own kind: catches a task hidden after saving")
    func coding() throws {
        let jobs = try Self.jobs()
        let library = TaskLibrary(tasks: jobs.map { TaskDefinition(name: "Task", job: $0) })
        let data = try JSONEncoder().encode(library)
        let decoded = try JSONDecoder().decode(TaskLibrary.self, from: data)
        #expect(decoded.tasks.map(\.job) == jobs && decoded.unreadTasks.isEmpty)
        let json = String(decoding: data, as: UTF8.self)
        for kind in ["relationalScript", "relationalExport", "relationalImport", "relationalCopy", "relationalDump", "sqlServerBackup", "sqlServerRestore",
                     "sqlServerMaintenance"] {
            #expect(json.contains("\"kind\":\"\(kind)\""))
        }
        #expect(json.contains(#""renames":[{"#) && json.contains(#""name":"orders_2026""#))
    }

    @Test("Fields missing from what was saved read as their defaults: catches a task lost when an agent adds a field")
    func decodingDefaults() throws {
        let id = Self.local.rawValue.uuidString
        func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T { try JSONDecoder().decode(type, from: Data(json.utf8)) }
        let backup = try decode(SQLServerBackupTask.self, #"{"connectionID": "\#(id)", "database": "shop"}"#)
        #expect(backup == SQLServerBackupTask(connectionID: Self.local, database: "shop"))
        #expect(backup.fileNameTemplate == "{database}_{kind}_{date}_{time}.bak" && backup.checksum && backup.verify && backup.kind == .full)
        #expect(try decode(SQLServerMaintenanceTask.self, #"{"connectionID": "\#(id)"}"#) == SQLServerMaintenanceTask(connectionID: Self.local))
        #expect(try decode(SQLServerRestoreTask.self, #"{"connectionID": "\#(id)", "backupFiles": ["/b.bak"], "targetDatabase": "shop"}"#)
            == SQLServerRestoreTask(connectionID: Self.local, backupFiles: ["/b.bak"], targetDatabase: "shop"))
        let copy = try decode(RelationalCopyTask.self, #"{"sourceConnectionID": "\#(id)", "targetConnectionID": "\#(id)"}"#)
        #expect(copy == RelationalCopyTask(sourceConnectionID: Self.local, targetConnectionID: Self.local, sources: [], targetDatabase: "", targetSchema: ""))
        #expect(try decode(RelationalScriptTask.self, #"{"connectionID": "\#(id)", "script": {"kind": "text", "text": "SELECT 1"}}"#)
            == RelationalScriptTask(connectionID: Self.local, database: "", script: .text("SELECT 1")))
    }

    @Test("Each job sums itself up in a line, naming connections where a copy goes between them: catches a task list of blank lines")
    func summaries() throws {
        let names: [ConnectionProfile.ID: String] = [Self.local: "Local", Self.archive: "Archive"]
        let lines = try Self.jobs().map { TaskDefinition(name: "Task", job: $0).summary(connectionName: { names[$0] }) }
        #expect(lines == [
            "Run a script on shop", "Run orders.csv on shop", "Export rows of shop.dbo.orders as CSV to orders.csv", "Export a query on shop as INSERT statements to orders.csv",
            "Export shop.dbo.orders as JSON Lines to Exports", "Import orders.csv into shop.dbo.orders", "Copy shop.dbo.orders from Local into Archive · archive.dbo",
            "Script 2 schemas of shop to orders.csv", "Back up shop (differential) to /var/opt/mssql/backup", "Restore shop_copy from 2 backups",
            "Check integrity, maintain indexes and update statistics of shop",
        ])
        #expect(TaskDefinition(name: "Copy", job: try Self.jobs()[6]).connectionIDs == [Self.local, Self.archive])
    }

    @Test("Until they’re built, the new jobs fail with a sentence instead of crashing, even without relational sessions: catches a scheduled run that ends the app")
    func stubsFailPolitely() async throws {
        let runner = TaskRunner(sessions: { throw TaskRunner.MissingConnection($0) }, calendar: TaskTest.newYork, now: { TaskTest.runTime })
        for job in try Self.jobs() {
            let run = await runner.run(TaskDefinition(name: "Task", job: job), scheduled: true)
            // Built jobs fail as any job without its connection does.
            if case .sqlServerMaintenance = job {
                #expect(run.failure == "Its connection was deleted.", "\(job)")
                continue
            }
            #expect(run.failure?.hasSuffix("isn’t built yet.") == true, "\(job)")
        }
    }
}
