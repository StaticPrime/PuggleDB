import Foundation
import Testing
@testable import PuggleDBKit

/// Backups: the BACKUP statement for every option, what stands in a backup’s way on each platform, verification, file
/// names from templates, and taking a backup with progress.
@Suite("SQL Server backups", .timeLimit(.minutes(1)))
struct SQLServerBackupTests {
    private static let disk = SQLServerBackupDevice(kind: .disk, path: "/var/opt/mssql/backup/shop.bak")

    // MARK: Statements

    @Test("A full backup writes only the options chosen, with progress every 5 percent: catches defaults the person never chose sent to the server")
    func fullBackup() {
        let options = SQLServerBackupOptions(database: "shop", destinations: [Self.disk], checksum: true)
        #expect(SQLServerBackup.backupSQL(options) == """
            BACKUP DATABASE [shop] TO DISK = N'/var/opt/mssql/backup/shop.bak'
                WITH NOINIT, CHECKSUM, STATS = 5;
            """)
    }

    @Test("Differential, log, copy-only, compression with its algorithm and level, media, name, expiry and encryption each write their clause: catches an option dropped on the way to the server")
    func everyOption() {
        var options = SQLServerBackupOptions(database: "sh]op", kind: .differential, destinations: [Self.disk, SQLServerBackupDevice(kind: .disk, path: "/b/shop_2.bak")],
                                             compression: .compressed, compressionAlgorithm: .zstd, compressionLevel: .high, checksum: false,
                                             continuesAfterError: true, media: .newMediaSet(name: "Nightly", description: "Shop's set"), name: "shop diff",
                                             description: "Before the upgrade", expiration: .afterDays(7),
                                             encryption: .init(algorithm: .aes256, encryptor: "BackupCert"), statsPercent: 10)
        #expect(SQLServerBackup.backupSQL(options) == """
            BACKUP DATABASE [sh]]op] TO DISK = N'/var/opt/mssql/backup/shop.bak', DISK = N'/b/shop_2.bak'
                WITH DIFFERENTIAL, FORMAT, INIT, MEDIANAME = N'Nightly', MEDIADESCRIPTION = N'Shop''s set', NAME = N'shop diff', DESCRIPTION = N'Before the upgrade', RETAINDAYS = 7, COMPRESSION (ALGORITHM = ZSTD, LEVEL = HIGH), ENCRYPTION (ALGORITHM = AES_256, SERVER CERTIFICATE = [BackupCert]), CONTINUE_AFTER_ERROR, STATS = 10;
            """)
        options = SQLServerBackupOptions(database: "shop", kind: .log, destinations: [Self.disk], copyOnly: true, compression: .uncompressed, checksum: false,
                                         media: .overwrite, expiration: .on(AdminDataTest.local("2026-12-31T00:00:00")), leavesRestoring: true, noTruncate: true)
        #expect(SQLServerBackup.backupSQL(options, clock: AdminDataTest.newYorkClock) == """
            BACKUP LOG [shop] TO DISK = N'/var/opt/mssql/backup/shop.bak'
                WITH COPY_ONLY, INIT, EXPIREDATE = N'2026-12-31T00:00:00', NO_COMPRESSION, NO_TRUNCATE, NORECOVERY, STATS = 5;
            """)
    }

    @Test("Backups to a URL take FORMAT to overwrite and no INIT or NOINIT, with a credential when one is named: catches a URL backup the server refuses for INIT")
    func urlBackup() {
        let url = SQLServerBackupDevice("https://acct.blob.core.windows.net/backups/shop.bak")
        #expect(url.kind == .url)
        let append = SQLServerBackupOptions(database: "shop", destinations: [url], copyOnly: true, checksum: false, credential: "storage")
        #expect(SQLServerBackup.backupSQL(append) == """
            BACKUP DATABASE [shop] TO URL = N'https://acct.blob.core.windows.net/backups/shop.bak'
                WITH COPY_ONLY, CREDENTIAL = N'storage', STATS = 5;
            """)
        let overwrite = SQLServerBackupOptions(database: "shop", destinations: [url], checksum: false, media: .overwrite)
        #expect(SQLServerBackup.backupSQL(overwrite).contains("WITH FORMAT, STATS = 5;"))
    }

    @Test("Verification finds the backup’s position from msdb and checks it, with checksums when it has them: catches the first backup in a file verified instead of the new one")
    func verification() {
        let options = SQLServerBackupOptions(database: "shop", destinations: [Self.disk], checksum: true, verify: true)
        let verify = SQLServerBackup.verifySQL(options)!
        #expect(verify.contains("bs.database_name = N'shop' AND bmf.physical_device_name = N'/var/opt/mssql/backup/shop.bak'"))
        #expect(verify.contains("ORDER BY bs.backup_set_id DESC") && verify.contains("RESTORE VERIFYONLY FROM DISK = N'/var/opt/mssql/backup/shop.bak' WITH FILE = @position, CHECKSUM;"))
        #expect(SQLServerBackup.statements(options).count == 2)
        #expect(SQLServerBackup.verifySQL(SQLServerBackupOptions(database: "shop", destinations: [Self.disk], verify: false)) == nil)
    }

    // MARK: Problems

    @Test("What stands in a backup’s way is said before anything is sent, on each platform: catches a log backup of a simple database sent to fail")
    func problems() {
        let server = AdminDataTest.sql2022
        func problems(_ options: SQLServerBackupOptions, _ facts: SQLServerDatabaseBackupFacts? = nil, on server: SQLServerServerInfo = server) -> [String] {
            SQLServerBackup.problems(options, facts: facts, server: server)
        }
        #expect(problems(SQLServerBackupOptions(database: "shop", destinations: [Self.disk])).isEmpty)
        #expect(problems(SQLServerBackupOptions(database: "shop", kind: .log, destinations: [Self.disk]), SQLServerDatabaseBackupFacts(database: "shop", recoveryModel: "SIMPLE"))
            .first?.contains("simple recovery model") == true)
        #expect(problems(SQLServerBackupOptions(database: "shop", kind: .log, destinations: [Self.disk]), SQLServerDatabaseBackupFacts(database: "shop", hasLogChain: false))
            .first?.contains("no full backup to start its log chain") == true)
        #expect(problems(SQLServerBackupOptions(database: "master", kind: .differential, destinations: [Self.disk])) == ["master can only be backed up in full."])
        #expect(problems(SQLServerBackupOptions(database: "tempdb", destinations: [Self.disk])).first?.hasPrefix("tempdb can’t be backed up") == true)
        #expect(problems(SQLServerBackupOptions(database: "shop", destinations: [])) == ["Choose where the backup goes."])
        #expect(problems(SQLServerBackupOptions(database: "shop", kind: .differential, destinations: [Self.disk], copyOnly: true)).first?.contains("copy-only") == true)
        #expect(problems(SQLServerBackupOptions(database: "shop", destinations: [SQLServerBackupDevice(kind: .disk, path: "C:\\b\\shop.bak")])).first?.contains("Windows path") == true)
        #expect(problems(SQLServerBackupOptions(database: "shop", destinations: [Self.disk], encryption: .init(encryptor: "Cert"))).first?.contains("new media set") == true)
        #expect(problems(SQLServerBackupOptions(database: "shop", destinations: [Self.disk]), SQLServerDatabaseBackupFacts(database: "shop", isInStandby: true))
            .first?.contains("standby") == true)
        #expect(problems(SQLServerBackupOptions(database: "shop", destinations: [Self.disk]), SQLServerDatabaseBackupFacts(database: "shop", state: "OFFLINE"))
            == ["shop is offline, so it can’t be backed up."])
    }

    @Test("Each edition and version refuses what it can’t do in a sentence: catches ZSTD sent to SQL Server 2022 and compression sent to Express")
    func platformProblems() {
        let compressed = SQLServerBackupOptions(database: "shop", destinations: [Self.disk], compression: .compressed)
        #expect(SQLServerBackup.problems(compressed, facts: nil, server: AdminDataTest.express) == ["Express edition can’t compress backups."])
        var zstd = compressed
        zstd.compressionAlgorithm = .zstd
        #expect(SQLServerBackup.problems(zstd, facts: nil, server: AdminDataTest.sql2022) == ["ZSTD compression needs SQL Server 2025 or later."])
        #expect(SQLServerBackup.problems(zstd, facts: nil, server: AdminDataTest.sql2025).isEmpty)
        var level = compressed
        level.compressionLevel = .low
        #expect(SQLServerBackup.problems(level, facts: nil, server: AdminDataTest.server(major: 15)) == ["Compression levels need SQL Server 2022 or later."])
        let full = SQLServerBackupOptions(database: "shop", destinations: [Self.disk])
        let managed = SQLServerBackup.problems(full, facts: nil, server: AdminDataTest.managedInstance)
        #expect(managed.count == 2 && managed[0].contains("copy-only") && managed[1].contains("URLs"))
        let url = SQLServerBackupOptions(database: "shop", destinations: [SQLServerBackupDevice("https://a.blob.core.windows.net/c/shop.bak")], copyOnly: true)
        #expect(SQLServerBackup.problems(url, facts: nil, server: AdminDataTest.managedInstance).isEmpty)
        #expect(SQLServerBackup.problems(full, facts: nil, server: AdminDataTest.azure).first?.hasPrefix("Azure SQL Database backs itself up") == true)
    }

    // MARK: Running

    @Test("A backup runs on a connection of its own in master, reports the server’s percentages, reads what it processed and verifies: catches a backup on a pooled connection a timeout cuts off")
    func running() async throws {
        let session = AdminDataTest.session([
            ("BACKUP DATABASE", [AdminDataTest.info("51 percent processed.", number: 3211), AdminDataTest.info("100 percent processed.", number: 3211),
                                 AdminDataTest.info("Processed 352 pages for database 'shop', file 'shop' on file 1.", number: 4035),
                                 AdminDataTest.info("BACKUP DATABASE successfully processed 354 pages in 0.060 seconds (46.028 MB/sec).", number: 3014)]),
            ("RESTORE VERIFYONLY", [AdminDataTest.info("The backup set on file 1 is valid.", number: 3262)]),
        ])
        let seen = LockedValue<[SQLServerBackupProgress]>([])
        let options = SQLServerBackupOptions(database: "shop", destinations: [Self.disk])
        let result = try await SQLServerBackup.run(options, session: session) { step in seen.withLock { $0.append(step) } }
        #expect(result.pages == 354 && result.seconds == 0.06 && result.megabytesPerSecond == 46.028 && result.isVerified == true)
        #expect(result.summary == "Backed up shop to /var/opt/mssql/backup/shop.bak: 354 pages in 0.06 seconds (46 MB/s). The backup is valid.")
        #expect(seen.value.map(\.percent) == [0, 51, 100, 0, 100] && seen.value[3].phase == .verifying)
        #expect(session.calls.allSatisfy { $0.isDedicated && $0.database == "master" && $0.connection == 1 && $0.options.timeout == .seconds(604_800) })
        #expect(session.connections[0].isClosed)
    }

    @Test("A failed backup says why in the server’s first telling words, and the connection closes: catches “terminating abnormally” as the only reason")
    func failing() async throws {
        let session = AdminDataTest.session([("BACKUP DATABASE", [
            AdminDataTest.error("Cannot open backup device '/nope/shop.bak'. Operating system error 2(The system cannot find the file specified.).", number: 3201),
            AdminDataTest.error("BACKUP DATABASE is terminating abnormally.", number: 3013),
        ])])
        let options = SQLServerBackupOptions(database: "shop", destinations: [SQLServerBackupDevice(kind: .disk, path: "/nope/shop.bak")])
        do {
            _ = try await SQLServerBackup.run(options, session: session)
            Issue.record("The backup should fail.")
        } catch let error as SQLServerToolsError {
            #expect(error.message == "SQL Server didn’t back up shop: Cannot open backup device '/nope/shop.bak'. Operating system error 2(The system cannot find the file specified.).")
            #expect(error.serverMessage?.number == 3201)
        }
        #expect(session.connections[0].isClosed && session.sentSQL.count == 1)
    }

    @Test("A backup whose task is cancelled between the server’s messages isn’t reported as taken or verified: catches a backup cut short called valid")
    func cancelled() async {
        let session = AdminDataSession { sql, _ in
            // Cancelled just as the answer arrives.
            if sql.contains("BACKUP DATABASE") { withUnsafeCurrentTask { $0?.cancel() } }
            return [AdminDataTest.info("51 percent processed.", number: 3211)]
        }
        let backup = Task {
            try await SQLServerBackup.run(SQLServerBackupOptions(database: "shop", destinations: [Self.disk], verify: true), session: session)
        }
        await #expect(throws: CancellationError.self) { _ = try await backup.value }
        #expect(session.sentSQL.count == 1 && session.connections[0].isClosed)
    }

    @Test("A backup that can’t be taken is refused before connecting: catches Azure SQL Database sent a BACKUP statement")
    func refusedEarly() async {
        let session = AdminDataTest.session(server: AdminDataTest.azure)
        await #expect(throws: SQLServerToolsError.self) {
            try await SQLServerBackup.run(SQLServerBackupOptions(database: "shop", destinations: [Self.disk]), session: session)
        }
        #expect(session.sentSQL.isEmpty && session.connections.isEmpty)
    }

    @Test("A database’s backup facts come from its recovery model and its log chain: catches a log backup offered before the first full backup")
    func facts() async throws {
        let session = AdminDataTest.session([("sys.database_recovery_status", AdminDataTest.rows(
            ["name", "recovery_model_desc", "state_desc", "is_read_only", "is_in_standby", "has_log_chain"], [["shop", "FULL", "ONLINE", "0", "0", "0"]]))])
        let facts = try await SQLServerBackup.facts(for: "shop", session: session)
        #expect(facts == SQLServerDatabaseBackupFacts(database: "shop", recoveryModel: "FULL", state: "ONLINE", hasLogChain: false))
        let missing = AdminDataTest.session([("sys.database_recovery_status", AdminDataTest.rows(["name"], []))])
        await #expect(throws: SQLServerToolsError.self) { try await SQLServerBackup.facts(for: "gone", session: missing) }
    }

    // MARK: File names

    @Test("File-name templates fill every token in the server’s time, making names safe for any file system: catches names dated in the Mac’s time zone")
    func fileNames() {
        let at = AdminDataTest.utc("2026-11-29T04:05:06Z")
        let clock = AdminDataTest.newYorkClock
        #expect(SQLServerBackupFileName.render("{database}_{kind}_{date}_{time}.bak", database: "shop", kind: .full, at: at, clock: clock)
            == "shop_full_2026-11-28_23-05-06.bak")
        #expect(SQLServerBackupFileName.render("{SERVER}-{year}{month}{day}{hour}{minute}{second}.{extension}", database: "shop", kind: .log,
                                               serverName: "BOX\\SQL", at: at, clock: clock) == "BOX_SQL-20261128230506.trn")
        #expect(SQLServerBackupFileName.render("{database}.bak", database: "a/b:c", kind: .differential, at: at, clock: clock) == "a_b_c.bak")
        #expect(SQLServerBackupFileName.render("", database: "shop", kind: .full, at: at, clock: AdminDataTest.utcClock) == "shop_full_2026-11-29_04-05-06.bak")
        #expect(SQLServerBackupFileName.problem("backups/{database}.bak")?.contains("folder") == true && SQLServerBackupFileName.problem("{database}.bak") == nil)
    }

    @Test("A backup task becomes options with its file in its folder, the server’s backup folder or a URL, and its choices: catches a task’s file written to the wrong folder")
    func taskOptions() {
        let task = SQLServerBackupTask(connectionID: TaskTest.id("shop"), database: "shop", kind: .log, folder: "", copyOnly: true, compression: .compressed,
                                       checksum: false, verify: false, overwrites: true, retainDays: 14)
        let folders = SQLServerServerFolders(style: .posix, data: "/d", log: "/l", backup: "/var/opt/mssql/backup")
        let at = AdminDataTest.utc("2026-11-29T08:00:00Z")
        let options = SQLServerBackup.options(for: task, folders: folders, at: at, clock: AdminDataTest.utcClock)
        #expect(options.destinations == [SQLServerBackupDevice(kind: .disk, path: "/var/opt/mssql/backup/shop_log_2026-11-29_08-00-00.bak")])
        #expect(options.kind == .log && options.copyOnly && options.compression == .compressed && !options.checksum && !options.verify)
        #expect(options.media == .overwrite && options.expiration == .afterDays(14) && options.name == "shop log backup")
        var windows = task
        windows.folder = "E:\\Backups\\"
        #expect(SQLServerBackup.options(for: windows, folders: nil, at: at, clock: AdminDataTest.utcClock).destinations[0].path
            == "E:\\Backups\\shop_log_2026-11-29_08-00-00.bak")
        var url = task
        url.folder = "https://acct.blob.core.windows.net/backups"
        #expect(SQLServerBackup.options(for: url, folders: nil, at: at, clock: AdminDataTest.utcClock).destinations
            == [SQLServerBackupDevice(kind: .url, path: "https://acct.blob.core.windows.net/backups/shop_log_2026-11-29_08-00-00.bak")])
    }
}
