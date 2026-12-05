import Foundation
import Testing
@testable import PuggleDBKit

@Suite("SQLite tasks")
struct SQLiteTaskTests {
    private static let local = TaskTest.id("local")

    private func execution(_ session: any SQLiteSession) -> TaskExecution {
        TaskExecution(sessions: { throw TaskRunner.MissingConnection($0) }, postgresSessions: { throw TaskRunner.MissingConnection($0) },
                      postgresServices: .standard, redisSessions: { throw TaskRunner.MissingConnection($0) }, relationalSessions: { _ in session },
                      calendar: TaskTest.newYork, started: TaskTest.runTime, stop: TransferStopSignal(), progress: { _ in })
    }

    /// A database whose `orders` has a row that refers to no customer, with `archive` attached.
    private func withDatabase(readOnly: Bool = false, _ body: (any SQLiteSession, SQLiteTestFolder) async throws -> Void) async throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        var profile = try await SQLiteConnector().createDatabase(at: folder.file("shop.sqlite"))
        _ = try await SQLiteConnector().createDatabase(at: folder.file("archive.sqlite"))
        profile.enforcesForeignKeys = false
        let setup = try await SQLiteConnector().open(profile)
        _ = try await setup.execute("""
            CREATE TABLE customers (id INTEGER PRIMARY KEY);
            CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers(id));
            INSERT INTO customers VALUES (1);
            INSERT INTO orders VALUES (10, 1), (11, 2);
            """, in: "main")
        await setup.disconnect()
        profile.isReadOnly = readOnly
        profile.attachments = [SQLiteAttachment(schemaName: "archive", path: folder.file("archive.sqlite").path)]
        let session = try await SQLiteConnector().open(profile)
        do {
            try await body(session, folder)
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }

    @Test("SQLite's jobs save and read back, with defaults for fields missing, and say what they do")
    func coding() throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        let location = try TaskLocation(url: folder.file("shop backup.sqlite"), isFolder: false, bookmarksFolder: true)
        let jobs: [TaskDefinition.Job] = [
            .sqliteMaintenance(SQLiteMaintenanceTask(connectionID: Self.local, schemas: ["main"], check: nil, statistics: .analyze, vacuums: true,
                                                     checkpoint: .truncate)),
            .sqliteBackup(SQLiteBackupTask(connectionID: Self.local, method: .vacuumInto, destination: location, datesFileNames: false, verifies: false)),
        ]
        for job in jobs {
            let decoded = try JSONDecoder().decode(TaskDefinition.Job.self, from: try JSONEncoder().encode(job))
            #expect(decoded == job)
        }
        let id = Self.local.rawValue.uuidString
        let maintenance = try JSONDecoder().decode(SQLiteMaintenanceTask.self, from: Data(#"{"connectionID": "\#(id)"}"#.utf8))
        #expect(maintenance == SQLiteMaintenanceTask(connectionID: Self.local))
        #expect(TaskDefinition(name: "", job: jobs[0]).summary == "Maintain main: foreign key check, ANALYZE, VACUUM and checkpoint")
        #expect(TaskDefinition(name: "", job: .sqliteMaintenance(maintenance)).summary == "Maintain every database: integrity check, foreign key check and optimize")
        #expect(TaskDefinition(name: "", job: jobs[1]).summary == "Back up main to shop backup.sqlite")
        #expect(TaskDefinition(name: "", job: jobs[1]).connectionIDs == [Self.local])
    }

    @Test("Maintenance checks, gathers statistics, compacts and checkpoints each database, and lists rows whose keys refer to nothing")
    func maintenance() async throws {
        try await withDatabase { session, _ in
            let task = SQLiteMaintenanceTask(connectionID: Self.local, schemas: ["main", "ARCHIVE", "missing"], vacuums: true, checkpoint: .passive)
            let result = try await execution(session).perform(.sqliteMaintenance(task))
            #expect(result.outcome == .succeeded)
            // Integrity check, foreign key check, optimize, VACUUM and checkpoint, in each of two databases.
            #expect(result.documents == 10)
            #expect(result.issues == ["missing: The connection has no database by this name. Attach it in the connection’s settings.",
                                      "main.orders: Row 11 refers to no row of customers."])
            #expect(result.output?.contains("archive: The integrity check found no problems.") == true)
            #expect(result.output?.contains("main: VACUUM done.") == true)

            let nothing = SQLiteMaintenanceTask(connectionID: Self.local, check: nil, checksForeignKeys: false, statistics: nil)
            await #expect(throws: TransferError("The task has nothing to do: choose a check, statistics, VACUUM or a checkpoint.")) {
                try await execution(session).perform(.sqliteMaintenance(nothing))
            }
        }
        try await withDatabase(readOnly: true) { session, _ in
            await #expect(throws: TransferError.self) {
                try await execution(session).perform(.sqliteMaintenance(SQLiteMaintenanceTask(connectionID: Self.local)))
            }
            let checks = SQLiteMaintenanceTask(connectionID: Self.local, check: .quick, statistics: nil)
            let checked = try await execution(session).perform(.sqliteMaintenance(checks))
            #expect(checked.documents == 4)
        }
    }

    @Test("A backup task writes a dated copy beside the file chosen and checks it")
    func backup() async throws {
        try await withDatabase { session, folder in
            let location = try TaskLocation(url: folder.file("backup.sqlite"), isFolder: false, bookmarksFolder: true)
            let result = try await execution(session).perform(.sqliteBackup(SQLiteBackupTask(connectionID: Self.local, destination: location)))
            #expect(result.outcome == .succeeded)
            let path = try #require(result.outputPath)
            #expect(URL(fileURLWithPath: path).lastPathComponent.hasPrefix("backup 2026-11-28"))
            #expect(FileManager.default.fileExists(atPath: path))
            #expect(result.output?.contains("The copy’s quick check found no problems.") == true)
            let again = try await execution(session).perform(.sqliteBackup(SQLiteBackupTask(connectionID: Self.local, method: .vacuumInto, destination: location,
                                                                                            datesFileNames: false)))
            #expect(again.outputPath.map { URL(fileURLWithPath: $0).lastPathComponent } == "backup.sqlite")
        }
    }
}
