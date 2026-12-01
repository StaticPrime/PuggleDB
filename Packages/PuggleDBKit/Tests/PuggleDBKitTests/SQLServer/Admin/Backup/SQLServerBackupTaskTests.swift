import Foundation
import Testing
@testable import PuggleDBKit

/// Backup and restore tasks run through the task runner: file names in the server’s time, restores planned from the
/// task’s files with files moved for a copy, test restores checked and dropped, and failures in sentences.
@Suite("SQL Server backup tasks", .timeLimit(.minutes(1)))
struct SQLServerBackupTaskTests {
    private static let local = TaskTest.id("local")

    private static func runner(_ session: AdminDataSession) -> TaskRunner {
        TaskRunner(sessions: { throw TaskRunner.MissingConnection($0) }, relationalSessions: { id in
            guard id == local else { throw TaskRunner.MissingConnection(id) }
            return session
        }, calendar: TaskTest.newYork, now: { TaskTest.runTime })
    }

    private static let folders = ("InstanceDefaultDataPath", AdminDataTest.rows(["data_path", "log_path", "backup_path", "error_log"],
                                                                                  [["/var/opt/mssql/data/", "/var/opt/mssql/data/", "/var/opt/mssql/backup", nil]]))
    private static let serverClock = ("SYSDATETIMEOFFSET()", AdminDataTest.clock(local: "2026-11-28T03:00:00", offsetMinutes: -300))

    // MARK: Backups

    @Test("A backup task backs up to its template’s file in the server’s default backup folder, dated in the server’s time, and verifies it: catches a file named in the Mac’s time")
    func backup() async throws {
        let session = AdminDataTest.session([Self.serverClock, Self.folders,
            ("BACKUP DATABASE", [AdminDataTest.info("100 percent processed.", number: 3211),
                                 AdminDataTest.info("BACKUP DATABASE successfully processed 354 pages in 0.060 seconds (46.028 MB/sec).", number: 3014)]),
            ("RESTORE VERIFYONLY", [AdminDataTest.info("The backup set on file 1 is valid.", number: 3262)])])
        let task = SQLServerBackupTask(connectionID: Self.local, database: "shop")
        let progress = LockedValue<[TransferProgress]>([])
        let run = await Self.runner(session).run(TaskDefinition(name: "Nightly", job: .sqlServerBackup(task)), scheduled: true) { step in
            progress.withLock { $0.append(step) }
        }
        #expect(run.outcome == .succeeded && run.documents == 1)
        #expect(run.output == "Backed up shop to /var/opt/mssql/backup/shop_full_2026-11-28_03-00-00.bak: 354 pages in 0.06 seconds (46 MB/s). The backup is valid.")
        let backup = session.sentSQL.first { $0.hasPrefix("BACKUP DATABASE") } ?? ""
        #expect(backup == "BACKUP DATABASE [shop] TO DISK = N'/var/opt/mssql/backup/shop_full_2026-11-28_03-00-00.bak'\n    WITH NOINIT, NAME = N'shop full backup', CHECKSUM, STATS = 5;")
        #expect(progress.value.last?.documents == 100 && progress.value.allSatisfy { $0.expectedDocuments == 100 && $0.item == "shop" })
    }

    @Test("A backup task that fails says why, and one on Azure SQL Database says it backs itself up: catches a run that “succeeds” without a backup")
    func backupFailures() async throws {
        let failing = AdminDataTest.session([Self.serverClock, Self.folders, ("BACKUP DATABASE", [
            AdminDataTest.error("Cannot open backup device '/var/opt/mssql/backup/x.bak'. Operating system error 5(Access is denied.).", number: 3201),
            AdminDataTest.error("BACKUP DATABASE is terminating abnormally.", number: 3013)])])
        let task = SQLServerBackupTask(connectionID: Self.local, database: "shop")
        let run = await Self.runner(failing).run(TaskDefinition(name: "Nightly", job: .sqlServerBackup(task)), scheduled: true)
        #expect(run.failure?.hasPrefix("SQL Server didn’t back up shop: Cannot open backup device") == true)
        let azure = AdminDataTest.session(server: AdminDataTest.azure)
        let cloud = await Self.runner(azure).run(TaskDefinition(name: "Nightly", job: .sqlServerBackup(task)), scheduled: true)
        #expect(cloud.failure?.hasPrefix("Azure SQL Database backs itself up") == true && azure.sentSQL.isEmpty)
        let gone = await Self.runner(azure).run(TaskDefinition(name: "Nightly", job: .sqlServerBackup(SQLServerBackupTask(connectionID: TaskTest.id("x"), database: "a"))),
                                                scheduled: true)
        #expect(gone.failure == "Its connection was deleted.")
    }

    // MARK: Restores

    private static let labelColumns = ["MediaSetId", "FamilyCount", "FamilySequenceNumber"]
    private static let headerColumns = ["BackupType", "Position", "DatabaseName", "ServerName", "FirstLSN", "LastLSN", "BackupFinishDate", "BackupSetGUID", "FamilyGUID",
                                        "FirstRecoveryForkID", "RecoveryForkID", "DifferentialBaseGUID", "IsCopyOnly"]
    private static let fork = "6B74A3C6-9945-42B2-9F3A-F045CF081AB8"

    private static func restoreSession(checkdb: [RelationalEvent] = [], extra: [(String, [RelationalEvent])] = []) -> AdminDataSession {
        AdminDataTest.session(extra + [
            Self.serverClock, Self.folders,
            ("LABELONLY FROM DISK = N'/b/shop_full.bak'", AdminDataTest.rows(labelColumns, [["11111111-0000-0000-0000-000000000001", "1", "1"]])),
            ("LABELONLY FROM DISK = N'/b/shop_log.trn'", AdminDataTest.rows(labelColumns, [["11111111-0000-0000-0000-000000000002", "1", "1"]])),
            ("HEADERONLY FROM DISK = N'/b/shop_full.bak'", AdminDataTest.rows(headerColumns, [
                ["1", "1", "shop", "box", "100", "200", "2026-11-28 02:00:00.000", "0A8CB6E6-054F-4534-A1B7-41260B6D01CC", fork, fork, fork, nil, "0"]])),
            ("HEADERONLY FROM DISK = N'/b/shop_log.trn'", AdminDataTest.rows(headerColumns, [
                ["2", "1", "shop", "box", "80", "250", "2026-11-28 02:30:00.000", "0A8CB6E6-054F-4534-A1B7-41260B6D01CD", fork, fork, fork, nil, "0"]])),
            ("FILELISTONLY", AdminDataTest.rows(["LogicalName", "PhysicalName", "Type", "FileId", "IsPresent"],
                                                [["shop", "/var/opt/mssql/data/shop.mdf", "D", "1", "1"], ["shop_log", "/var/opt/mssql/data/shop_log.ldf", "L", "2", "1"]])),
            ("DBCC CHECKDB", checkdb),
            ("DROP DATABASE", []),
            ("RESTORE DATABASE", [AdminDataTest.info("100 percent processed.", number: 3211)]),
            ("RESTORE LOG", [AdminDataTest.info("100 percent processed.", number: 3211)]),
            ("SET MULTI_USER", []),
        ])
    }

    @Test("A restore task plans from its files, moves a copy’s files beside the original’s under its own name, and restores: catches a copy that collides with the original’s files")
    func restoreCopy() async throws {
        let session = Self.restoreSession()
        let task = SQLServerRestoreTask(connectionID: Self.local, backupFiles: ["/b/shop_full.bak", "/b/shop_log.trn"], targetDatabase: "shop_test")
        let run = await Self.runner(session).run(TaskDefinition(name: "Test restore", job: .sqlServerRestore(task)), scheduled: true)
        #expect(run.outcome == .succeeded && run.documents == 2 && run.output == "Restored shop_test from 2 backups.")
        let restore = session.sentSQL.first { $0.contains("RESTORE DATABASE") } ?? ""
        #expect(restore.contains("MOVE N'shop' TO N'/var/opt/mssql/data/shop_test.mdf'") && restore.contains("MOVE N'shop_log' TO N'/var/opt/mssql/data/shop_test_log.ldf'"))
        #expect(restore.contains("SET SINGLE_USER") && session.sentSQL.contains { $0.contains("RESTORE LOG [shop_test] FROM DISK = N'/b/shop_log.trn'") })
        #expect(!session.sentSQL.contains { $0.contains("DROP DATABASE") || $0.contains("CHECKDB") })
    }

    @Test("A test restore is checked with DBCC CHECKDB and dropped afterwards, and a problem found fails the run with its issues: catches a damaged backup reported as fine")
    func testRestore() async throws {
        let clean = Self.restoreSession()
        var task = SQLServerRestoreTask(connectionID: Self.local, backupFiles: ["/b/shop_full.bak", "/b/shop_log.trn"], targetDatabase: "shop_test", checksIntegrity: true,
                                        dropsAfterwards: true)
        let run = await Self.runner(clean).run(TaskDefinition(name: "Test restore", job: .sqlServerRestore(task)), scheduled: true)
        #expect(run.outcome == .succeeded && run.output?.contains("DBCC CHECKDB found no problems in shop_test.") == true)
        #expect(run.output?.contains("shop_test was dropped afterwards, as the task asks.") == true)
        #expect(clean.sentSQL.contains { $0.contains("DBCC CHECKDB (N'shop_test') WITH NO_INFOMSGS, ALL_ERRORMSGS;") } && clean.sentSQL.contains { $0.contains("DROP DATABASE [shop_test]") })
        let damaged = Self.restoreSession(checkdb: [AdminDataTest.error("Table error: Object ID 7, index ID 1. The page is torn.", number: 8928),
                                                   AdminDataTest.error("CHECKDB found 0 allocation errors and 1 consistency errors in database 'shop_test'.", number: 8989)])
        let failed = await Self.runner(damaged).run(TaskDefinition(name: "Test restore", job: .sqlServerRestore(task)), scheduled: true)
        #expect(failed.failure?.hasPrefix("DBCC CHECKDB found problems in shop_test: Table error") == true && failed.failed == 2 && failed.issues.count == 2)
        task.targetDatabase = "shop"
        let same = Self.restoreSession()
        let kept = await Self.runner(same).run(TaskDefinition(name: "Restore", job: .sqlServerRestore(task)), scheduled: true)
        #expect(kept.output?.contains("shop wasn’t dropped: it has the backup’s own name") == true && !same.sentSQL.contains { $0.contains("DROP DATABASE") })
    }

    @Test("A restore task without files, without a target, or whose files hold no full backup fails with a sentence: catches a task that restores nothing and succeeds")
    func restoreProblems() async throws {
        let session = Self.restoreSession()
        let runner = Self.runner(session)
        let empty = await runner.run(TaskDefinition(name: "R", job: .sqlServerRestore(SQLServerRestoreTask(connectionID: Self.local, backupFiles: [], targetDatabase: "x"))),
                                     scheduled: true)
        #expect(empty.failure == "The task has no backup files to restore.")
        let untargeted = await runner.run(TaskDefinition(name: "R", job: .sqlServerRestore(SQLServerRestoreTask(connectionID: Self.local, backupFiles: ["/b/shop_full.bak"],
                                                                                                                targetDatabase: " "))), scheduled: true)
        #expect(untargeted.failure == "The task doesn’t say which database to restore into.")
        let logsOnly = await runner.run(TaskDefinition(name: "R", job: .sqlServerRestore(SQLServerRestoreTask(connectionID: Self.local, backupFiles: ["/b/shop_log.trn"],
                                                                                                              targetDatabase: "shop"))), scheduled: true)
        #expect(logsOnly.failure == "There’s no full backup of shop, which every restore starts from.")
    }

    @Test("Restore tasks keep their new choices in the tasks’ file, and older ones read them as relocating without checking or dropping: catches a test restore that drops after an update")
    func restoreCoding() throws {
        let task = SQLServerRestoreTask(connectionID: Self.local, backupFiles: ["/b/a.bak"], targetDatabase: "t", relocatesFiles: false, checksIntegrity: true, dropsAfterwards: true)
        #expect(try JSONDecoder().decode(SQLServerRestoreTask.self, from: JSONEncoder().encode(task)) == task)
        let old = try JSONDecoder().decode(SQLServerRestoreTask.self, from: Data(#"{"connectionID": "\#(Self.local.rawValue.uuidString)", "targetDatabase": "t"}"#.utf8))
        #expect(old.relocatesFiles && !old.checksIntegrity && !old.dropsAfterwards)
    }
}
