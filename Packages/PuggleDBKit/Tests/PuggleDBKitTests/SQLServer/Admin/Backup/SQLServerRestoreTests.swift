import Foundation
import Testing
@testable import PuggleDBKit

/// Restores: plans as T-SQL with connections closed safely and MULTI_USER always put back, file moves between servers,
/// what stands in a restore’s way, and running the script with progress and an “applied so far” failure.
@Suite("SQL Server restores", .timeLimit(.minutes(1)))
struct SQLServerRestoreTests {
    private static let sets: [SQLServerBackupSet] = [
        AdminDataTest.set(.full, "full", first: 100, last: 200, finished: "2026-11-28T02:00:00"),
        AdminDataTest.set(.log, "log1", first: 80, last: 250, finished: "2026-11-28T03:00:00"),
        AdminDataTest.set(.log, "log2", first: 250, last: 300, finished: "2026-11-28T04:00:00"),
    ]

    private static func plan(to point: SQLServerRestorePoint = .time(AdminDataTest.local("2026-11-28T03:30:00")),
                             tailLog: SQLServerTailLogBackup? = nil) -> SQLServerRestorePlan {
        SQLServerRestorePlanner.plan(sets, to: point, tailLog: tailLog, timeZone: AdminDataTest.newYork, locale: AdminDataTest.posix)
    }

    // MARK: Scripts

    @Test("Connections are closed in the same batch as the first restore, every step but the last is NORECOVERY, and MULTI_USER is put back after: catches another connection taking the database between them")
    func script() throws {
        let options = SQLServerRestoreOptions(targetDatabase: "shop", replaces: true, fileMoves: [.init(logicalName: "shop", path: "/var/opt/mssql/data/shop.mdf")],
                                              checksum: true)
        let script = try SQLServerRestore.script(Self.plan(), options: options, server: AdminDataTest.sql2022, clock: AdminDataTest.newYorkClock)
        #expect(script.batches.count == 3 && script.batches.map(\.stepIndex) == [0, 1, 2])
        #expect(script.batches[0].sql == """
            IF DATABASEPROPERTYEX(N'shop', 'Status') = N'ONLINE'
                ALTER DATABASE [shop] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
            RESTORE DATABASE [shop] FROM DISK = N'/backups/full.bak'
                WITH FILE = 1,
                     MOVE N'shop' TO N'/var/opt/mssql/data/shop.mdf',
                     REPLACE,
                     NORECOVERY,
                     CHECKSUM,
                     STATS = 5;
            """)
        #expect(script.batches[1].sql == "RESTORE LOG [shop] FROM DISK = N'/backups/log1.bak'\n    WITH FILE = 1,\n         NORECOVERY,\n         CHECKSUM,\n         STATS = 5;")
        #expect(script.batches[2].sql.contains("RECOVERY,\n         STOPAT = N'2026-11-28T03:30:00'") && !script.batches[2].sql.contains("NORECOVERY"))
        #expect(script.cleanup == """
            IF DATABASEPROPERTYEX(N'shop', 'Status') = N'ONLINE' AND DATABASEPROPERTYEX(N'shop', 'UserAccess') = N'SINGLE_USER'
                ALTER DATABASE [shop] SET MULTI_USER;
            """)
        #expect(AdminDataTest.plain(script.batches[0].description) == "Restore the full backup of Nov 28, 2026 at 2:00 AM")
        #expect(AdminDataTest.plain(script.batches[2].description) == "Restore the log backup of Nov 28, 2026 at 4:00 AM to Nov 28, 2026 at 3:30 AM")
        #expect(script.text.components(separatedBy: "\nGO\n").count == 5 && script.text.contains("-- Always, even when a step fails"))
    }

    @Test("A tail-log backup comes first, with the connections closed in its batch, and is restored last from position 1: catches the tail taken after others got in")
    func tailLogScript() throws {
        let tail = SQLServerTailLogBackup(destination: SQLServerBackupDevice(kind: .disk, path: "/b/shop_tail.trn"))
        let plan = Self.plan(to: .time(AdminDataTest.local("2026-11-28T05:00:00")), tailLog: tail)
        let script = try SQLServerRestore.script(plan, options: SQLServerRestoreOptions(targetDatabase: "shop"), server: AdminDataTest.sql2022,
                                                 clock: AdminDataTest.newYorkClock)
        #expect(script.batches.map(\.stepIndex) == [nil, 0, 1, 2, 3])
        #expect(script.batches[0].sql == """
            IF DATABASEPROPERTYEX(N'shop', 'Status') = N'ONLINE'
                ALTER DATABASE [shop] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
            BACKUP LOG [shop] TO DISK = N'/b/shop_tail.trn'
                WITH NORECOVERY, INIT, NAME = N'shop tail-log backup', STATS = 5;
            """)
        #expect(!script.batches[1].sql.contains("SINGLE_USER") && script.batches[4].sql.hasPrefix("RESTORE LOG [shop] FROM DISK = N'/b/shop_tail.trn'\n    WITH FILE = 1,"))
        #expect(script.batches[4].sql.contains("STOPAT = N'2026-11-28T05:00:00'") && script.batches[0].description == "Back up the tail of shop’s log")
    }

    @Test("The last step leaves the database as asked, with standby, replication and restricted access, and no clean-up when connections stay: catches KEEP_REPLICATION on a step that isn’t last")
    func lastStepOptions() throws {
        let standby = SQLServerRestoreOptions(targetDatabase: "shop_copy", recovery: .standby, standbyFile: "/b/undo.dat", closesConnections: false,
                                              restrictsAccess: true, continuesAfterError: true, statsPercent: 10)
        let script = try SQLServerRestore.script(Self.plan(to: .latest), options: standby, server: AdminDataTest.sql2022, clock: AdminDataTest.newYorkClock)
        #expect(script.cleanup == nil && !script.batches[0].sql.contains("SINGLE_USER") && script.batches[0].sql.hasPrefix("RESTORE DATABASE [shop_copy]"))
        #expect(script.batches[2].sql.contains("STANDBY = N'/b/undo.dat',\n         RESTRICTED_USER,\n         CONTINUE_AFTER_ERROR,\n         STATS = 10;"))
        let replication = SQLServerRestoreOptions(targetDatabase: "shop", keepsReplication: true)
        let kept = try SQLServerRestore.script(Self.plan(to: .latest), options: replication, server: AdminDataTest.sql2022, clock: AdminDataTest.newYorkClock)
        #expect(kept.batches[2].sql.contains("KEEP_REPLICATION") && !kept.batches[1].sql.contains("KEEP_REPLICATION"))
    }

    @Test("Managed Instance gets the bare RESTORE … FROM URL it takes, without single-user mode: catches WITH options it refuses")
    func managedInstance() throws {
        let url = SQLServerBackupSet(id: "u", database: "shop", type: .full, devices: [SQLServerBackupDevice("https://a.blob.core.windows.net/c/shop.bak")],
                                     firstLSN: SQLServerLSN("1"), lastLSN: SQLServerLSN("2"), finished: AdminDataTest.local("2026-11-28T02:00:00"))
        let plan = SQLServerRestorePlanner.plan([url], to: .latest, timeZone: AdminDataTest.newYork, locale: AdminDataTest.posix)
        let script = try SQLServerRestore.script(plan, options: SQLServerRestoreOptions(targetDatabase: "shop2"), server: AdminDataTest.managedInstance,
                                                 clock: AdminDataTest.utcClock)
        #expect(script.batches.map(\.sql) == ["RESTORE DATABASE [shop2] FROM URL = N'https://a.blob.core.windows.net/c/shop.bak';"] && script.cleanup == nil)
        let problems = SQLServerRestore.problems(Self.plan(), options: SQLServerRestoreOptions(targetDatabase: "shop2"), server: AdminDataTest.managedInstance,
                                                 targetExists: true)
        #expect(problems.contains { $0.contains("only a full backup from a URL") } && problems.contains { $0.contains("not from files") }
                && problems.contains { $0.contains("can’t restore over an existing database") })
    }

    @Test("What stands in a restore’s way is said in sentences: catches master restored, a standby without its file, and an existing database overwritten unasked")
    func problems() {
        let plan = Self.plan()
        func problems(_ options: SQLServerRestoreOptions, exists: Bool = false, server: SQLServerServerInfo = AdminDataTest.sql2022) -> [String] {
            SQLServerRestore.problems(plan, options: options, server: server, targetExists: exists)
        }
        #expect(problems(SQLServerRestoreOptions(targetDatabase: "shop")).isEmpty)
        #expect(problems(SQLServerRestoreOptions(targetDatabase: " ")) == ["Enter the name of the database to restore into."])
        #expect(problems(SQLServerRestoreOptions(targetDatabase: "master")).first?.contains("single-user mode") == true)
        #expect(problems(SQLServerRestoreOptions(targetDatabase: "shop_copy"), exists: true).first?.contains("already on the server") == true)
        #expect(problems(SQLServerRestoreOptions(targetDatabase: "shop_copy", replaces: true), exists: true).isEmpty)
        #expect(problems(SQLServerRestoreOptions(targetDatabase: "shop", recovery: .standby)).first?.contains("standby file") == true)
        #expect(problems(SQLServerRestoreOptions(targetDatabase: "shop", recovery: .noRecovery, keepsReplication: true)).first?.contains("Replication") == true)
        #expect(problems(SQLServerRestoreOptions(targetDatabase: "shop", fileMoves: [.init(logicalName: "shop", path: "D:\\x.mdf")])).first?.hasPrefix("shop: ") == true)
        #expect(problems(SQLServerRestoreOptions(targetDatabase: "shop", fileMoves: [.init(logicalName: "a", path: "/d/x.mdf"), .init(logicalName: "b", path: "/d/X.mdf")]))
            == ["Two of the backup’s files would go to the same path."])
        #expect(problems(SQLServerRestoreOptions(targetDatabase: "shop"), server: AdminDataTest.azure).first?.hasPrefix("Azure SQL Database backs itself up") == true)
        let broken = SQLServerRestorePlan(sourceDatabase: "shop", point: .latest, problem: "No backups.")
        #expect(SQLServerRestore.problems(broken, options: SQLServerRestoreOptions(targetDatabase: "shop"), server: AdminDataTest.sql2022, targetExists: false)
            == ["No backups."])
        #expect(throws: SQLServerToolsError.self) {
            try SQLServerRestore.script(broken, options: SQLServerRestoreOptions(targetDatabase: "shop"), server: AdminDataTest.sql2022, clock: AdminDataTest.utcClock)
        }
    }

    @Test("Under a binary collation a database whose name differs only in how an accent is written is another database: restoring over it needs WITH REPLACE, and the files are renamed after it; under the usual collations it, and a name in other capitals, is the backup’s own, as before: catches a restore over the other database refused by the server, onto files the original still uses")
    func binaryCollationTwins() {
        let twins = ["caf\u{E9}", "cafe\u{301}"]
        var binary = AdminDataTest.sql2022
        binary.collation = "Latin1_General_100_BIN2"
        let sets = [AdminDataTest.set(.full, "full", first: 100, last: 200, finished: "2026-11-28T02:00:00", database: twins[0])]
        let plan = SQLServerRestorePlanner.plan(sets, server: binary, to: .latest, timeZone: AdminDataTest.newYork, locale: AdminDataTest.posix)
        func problems(_ target: String, on server: SQLServerServerInfo) -> [String] {
            SQLServerRestore.problems(plan, options: SQLServerRestoreOptions(targetDatabase: target), server: server, targetExists: true)
        }
        #expect(problems(twins[1], on: binary).first?.contains("already on the server") == true && problems(twins[0], on: binary).isEmpty)
        #expect(problems(twins[1], on: AdminDataTest.sql2022).isEmpty && problems("CAF\u{C9}", on: AdminDataTest.sql2022).isEmpty)

        let files = [SQLServerBackupFile(logicalName: "cafe", physicalName: "/var/opt/mssql/data/" + twins[0] + ".mdf")]
        let folders = SQLServerServerFolders(style: .posix, data: "/var/opt/mssql/data", log: "/var/opt/mssql/data", backup: "/b")
        let moves = SQLServerRestore.fileMoves(for: files, sourceDatabase: twins[0], targetDatabase: twins[1], folders: folders, server: binary)
        #expect(moves.count == 1 && ScalarName.same(moves.first?.path ?? "", "/var/opt/mssql/data/" + twins[1] + ".mdf"), "\(moves)")
        #expect(SQLServerRestore.fileMoves(for: files, sourceDatabase: twins[0], targetDatabase: twins[0], folders: folders, server: binary).isEmpty)
        #expect(SQLServerRestore.fileMoves(for: files, sourceDatabase: twins[0], targetDatabase: twins[1], folders: folders, server: AdminDataTest.sql2022).isEmpty)
    }

    // MARK: Moving files

    @Test("A Windows backup restored on Linux moves every file to the default folders, keeping its name: catches C:\\ paths sent to a Linux server")
    func windowsToLinux() {
        let files = [SQLServerBackupFile(logicalName: "shop", physicalName: "C:\\Program Files\\Microsoft SQL Server\\MSSQL16.MSSQLSERVER\\MSSQL\\DATA\\shop.mdf"),
                     SQLServerBackupFile(logicalName: "shop_log", physicalName: "C:\\Program Files\\Microsoft SQL Server\\MSSQL16.MSSQLSERVER\\MSSQL\\DATA\\shop_log.ldf",
                                         kind: .log)]
        let folders = SQLServerServerFolders(style: .posix, data: "/var/opt/mssql/data", log: "/var/opt/mssql/log", backup: "/b")
        #expect(SQLServerRestore.fileMoves(for: files, sourceDatabase: "shop", targetDatabase: "shop", folders: folders) == [
            .init(logicalName: "shop", path: "/var/opt/mssql/data/shop.mdf"), .init(logicalName: "shop_log", path: "/var/opt/mssql/log/shop_log.ldf"),
        ])
    }

    @Test("A copy under a new name renames its files after it, and one restored as itself keeps its paths: catches a copy that overwrites the original’s files")
    func copies() {
        let files = [SQLServerBackupFile(logicalName: "shop", physicalName: "/var/opt/mssql/data/shop.mdf"),
                     SQLServerBackupFile(logicalName: "shop_log", physicalName: "/var/opt/mssql/data/shop_log.ldf", kind: .log),
                     SQLServerBackupFile(logicalName: "extra", physicalName: "/var/opt/mssql/data/data2.ndf"),
                     SQLServerBackupFile(logicalName: "absent", physicalName: "/x/absent.ndf", isPresent: false)]
        let folders = SQLServerServerFolders(style: .posix, data: "/var/opt/mssql/data", log: "/var/opt/mssql/data", backup: "/b")
        #expect(SQLServerRestore.fileMoves(for: files, sourceDatabase: "shop", targetDatabase: "shop", folders: folders).isEmpty)
        #expect(SQLServerRestore.fileMoves(for: files, sourceDatabase: "shop", targetDatabase: "Shop_Copy", folders: folders) == [
            .init(logicalName: "shop", path: "/var/opt/mssql/data/Shop_Copy.mdf"), .init(logicalName: "shop_log", path: "/var/opt/mssql/data/Shop_Copy_log.ldf"),
            .init(logicalName: "extra", path: "/var/opt/mssql/data/Shop_Copy_data2.ndf"),
        ])
        let relocated = SQLServerRestore.fileMoves(for: files, sourceDatabase: "shop", targetDatabase: "shop",
                                                   folders: SQLServerServerFolders(style: .posix, data: "/fast", log: "/logs", backup: "/b"), relocatesAll: true)
        #expect(relocated.map(\.path) == ["/fast/shop.mdf", "/logs/shop_log.ldf", "/fast/data2.ndf"])
    }

    @Test("Two files that would land on one path get numbered: catches two files of one name from different folders merged")
    func sameNames() {
        let files = [SQLServerBackupFile(logicalName: "a", physicalName: "E:\\one\\data.ndf"), SQLServerBackupFile(logicalName: "b", physicalName: "F:\\two\\data.ndf")]
        let folders = SQLServerServerFolders(style: .posix, data: "/d", log: "/l", backup: "/b")
        #expect(SQLServerRestore.fileMoves(for: files, sourceDatabase: "shop", targetDatabase: "shop", folders: folders).map(\.path) == ["/d/data.ndf", "/d/data_2.ndf"])
    }

    // MARK: Running

    @Test("A restore runs its batches on one connection to master with progress, then puts MULTI_USER back: catches a database left in single-user mode")
    func running() async throws {
        let session = AdminDataTest.session([
            ("RESTORE DATABASE", [AdminDataTest.info("50 percent processed.", number: 3211), AdminDataTest.info("100 percent processed.", number: 3211),
                                  AdminDataTest.info("RESTORE DATABASE successfully processed 354 pages in 0.050 seconds (55.3 MB/sec).", number: 3014)]),
            ("RESTORE LOG", [AdminDataTest.info("100 percent processed.", number: 3211)]),
            ("SET MULTI_USER", []),
        ])
        let script = try SQLServerRestore.script(Self.plan(), options: SQLServerRestoreOptions(targetDatabase: "shop"), server: AdminDataTest.sql2022,
                                                 clock: AdminDataTest.newYorkClock)
        let seen = LockedValue<[Double]>([])
        let result = try await SQLServerRestore.run(script, session: session) { step in seen.withLock { $0.append(step.fraction) } }
        #expect(result.summary == "Restored shop from 3 backups." && result.messages.count == 5)
        #expect(session.sentSQL.count == 4 && session.sentSQL[3].contains("SET MULTI_USER"))
        #expect(session.calls.allSatisfy { $0.database == "master" && $0.isDedicated && $0.connection == 1 } && session.connections[0].isClosed)
        let fractions = seen.value
        #expect(fractions.first == 0 && fractions.last == 1 && zip(fractions, fractions.dropFirst()).allSatisfy { $0 <= $1 })
    }

    @Test("A failing step stops the restore, names the step and what was done before it, and MULTI_USER is still put back: catches a failed restore that leaves the database locked")
    func failing() async throws {
        let session = AdminDataTest.session([
            ("RESTORE DATABASE", [AdminDataTest.info("100 percent processed.", number: 3211)]),
            ("RESTORE LOG [shop] FROM DISK = N'/backups/log1.bak'", [
                AdminDataTest.error("The log in this backup set begins at LSN 80, which is too recent to apply to the database.", number: 4305),
                AdminDataTest.error("RESTORE LOG is terminating abnormally.", number: 3013),
            ]),
            ("SET MULTI_USER", []),
        ])
        let script = try SQLServerRestore.script(Self.plan(), options: SQLServerRestoreOptions(targetDatabase: "shop"), server: AdminDataTest.sql2022,
                                                 clock: AdminDataTest.newYorkClock)
        do {
            _ = try await SQLServerRestore.run(script, session: session)
            Issue.record("The restore should fail.")
        } catch let error as SQLServerToolsError {
            let message = AdminDataTest.plain(error.message)
            #expect(message.hasPrefix("Restoring shop stopped at step 2 of 3 (restore the log backup of Nov 28, 2026 at 3:00 AM): The log in this backup set begins at LSN 80"))
            #expect(message.contains("Done before it: restore the full backup of Nov 28, 2026 at 2:00 AM.") && message.contains("RESTORE DATABASE [shop] WITH RECOVERY;"))
            #expect(error.serverMessage?.number == 4305)
        }
        #expect(session.sentSQL.count == 3 && session.sentSQL[2].contains("SET MULTI_USER"))
    }

    @Test("When the connection breaks mid-restore, MULTI_USER is put back on a new connection: catches the clean-up lost with the connection")
    func brokenConnection() async throws {
        let session = AdminDataSession(server: AdminDataTest.sql2022) { sql, _ in
            if sql.contains("RESTORE DATABASE") { throw DatabaseError.connection(message: "The connection was lost.") }
            return []
        }
        let script = try SQLServerRestore.script(Self.plan(), options: SQLServerRestoreOptions(targetDatabase: "shop"), server: AdminDataTest.sql2022,
                                                 clock: AdminDataTest.newYorkClock)
        await #expect(throws: SQLServerToolsError.self) { try await SQLServerRestore.run(script, session: session) }
        #expect(session.calls.last?.sql.contains("SET MULTI_USER") == true && session.calls.last?.connection == 2)
    }

    @Test("Recovering a database left restoring is one statement: catches a database stuck in RESTORING with no way out")
    func recover() {
        #expect(SQLServerRestore.recoverSQL("sh]op") == "RESTORE DATABASE [sh]]op] WITH RECOVERY;")
    }

    @Test("Every line of a step’s description is a comment in the script: catches a database whose name holds a line break and runs its rest when the script is run")
    func descriptionsWithLineBreaks() {
        for lineBreak in ["\n", "\r", "\r\n"] {
            let script = SQLServerRestoreScript(database: "shop", batches: [
                .init(sql: "RESTORE DATABASE [shop]", description: "Restore x" + lineBreak + "GO" + lineBreak + "DROP DATABASE y", stepIndex: 0),
            ])
            #expect(script.text == "-- Restore x\n-- GO\n-- DROP DATABASE y\nRESTORE DATABASE [shop]\nGO\n")
        }
    }
}
