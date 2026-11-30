import Foundation
import Testing
@testable import PuggleDBKit

/// Database tasks: offline and online, detach and attach, shrinking, and a long statement’s progress, on each platform.
@Suite("SQL Server database tasks", .timeLimit(.minutes(1)))
struct SQLServerDatabaseTasksTests {
    private static let statusColumns = ["name", "state_desc", "user_access_desc", "is_read_only", "recovery_model_desc", "is_in_standby", "is_replicated", "is_snapshot",
                                        "snapshot_count", "is_mirrored", "in_availability_group", "connections"]

    @Test("A database’s status reads its state, replication, snapshots and connections: catches a replicated database offered for detaching")
    func status() async throws {
        let session = AdminDataTest.session([("FROM sys.databases AS d", AdminDataTest.rows(Self.statusColumns,
                                                                                            [["shop", "ONLINE", "MULTI_USER", "0", "FULL", "0", "1", "0", "2", "0", "0", "3"]]))])
        let status = try await SQLServerDatabaseTasks.status(of: "shop", session: session)
        #expect(status == SQLServerDatabaseTasks.Status(name: "shop", isReplicated: true, snapshotCount: 2, connections: 3))
        #expect(session.sentSQL[0].contains("sys.database_mirroring") && session.calls[0].database == "master")
        let azure = AdminDataTest.session(server: AdminDataTest.azure, [("FROM sys.databases AS d", AdminDataTest.rows(Self.statusColumns,
                                                                                                                       [["shop", "ONLINE", "MULTI_USER", "0", "FULL", "0", "0", "0", "0", "0", "0", "0"]]))])
        _ = try await SQLServerDatabaseTasks.status(of: "shop", session: azure)
        #expect(!azure.sentSQL[0].contains("sys.database_mirroring") && azure.calls[0].database == "shop")
        let missing = AdminDataTest.session([("FROM sys.databases AS d", AdminDataTest.rows(Self.statusColumns, []))])
        await #expect(throws: SQLServerToolsError.self) { try await SQLServerDatabaseTasks.status(of: "gone", session: missing) }
    }

    @Test("Taking a database offline writes how other connections are treated, and runs from master on a connection of its own: catches a database taken offline from inside itself")
    func offline() async throws {
        #expect(SQLServerDatabaseTasks.takeOfflineSQL("sh]op", connections: .rollbackImmediate) == "ALTER DATABASE [sh]]op] SET OFFLINE WITH ROLLBACK IMMEDIATE;")
        #expect(SQLServerDatabaseTasks.takeOfflineSQL("shop", connections: .noWait) == "ALTER DATABASE [shop] SET OFFLINE WITH NO_WAIT;")
        #expect(SQLServerDatabaseTasks.takeOfflineSQL("shop", connections: .wait) == "ALTER DATABASE [shop] SET OFFLINE;")
        #expect(SQLServerDatabaseTasks.bringOnlineSQL("shop") == "ALTER DATABASE [shop] SET ONLINE;" && SQLServerDatabaseTasks.emergencySQL("shop") == "ALTER DATABASE [shop] SET EMERGENCY;")
        let session = AdminDataTest.session([("SET OFFLINE", []), ("SET ONLINE", [])])
        try await SQLServerDatabaseTasks.takeOffline("shop", connections: .rollbackImmediate, session: session)
        try await SQLServerDatabaseTasks.bringOnline("shop", session: session)
        #expect(session.calls.allSatisfy { $0.database == "master" && $0.isDedicated } && session.connections.allSatisfy { $0.isClosed })
    }

    @Test("Offline is refused in a sentence where it can’t be done: catches Azure SQL Database and master sent SET OFFLINE")
    func offlineProblems() async {
        #expect(SQLServerDatabaseTasks.offlineProblem("shop", server: AdminDataTest.azure)?.contains("read-only") == true)
        #expect(SQLServerDatabaseTasks.offlineProblem("shop", server: AdminDataTest.managedInstance) == "Managed Instance can’t take a database offline.")
        #expect(SQLServerDatabaseTasks.offlineProblem("MSDB", server: AdminDataTest.sql2022) == "MSDB is a system database, which can’t be taken offline.")
        #expect(SQLServerDatabaseTasks.offlineProblem("shop", server: AdminDataTest.sql2022) == nil)
        let session = AdminDataTest.session(server: AdminDataTest.azure)
        await #expect(throws: SQLServerToolsError.self) { try await SQLServerDatabaseTasks.takeOffline("shop", connections: .noWait, session: session) }
        #expect(session.sentSQL.isEmpty)
    }

    @Test("A refusal from the server becomes a sentence about the task: catches a raw “permission denied” number")
    func refusal() async throws {
        let session = AdminDataTest.session([("SET OFFLINE", [AdminDataTest.error("User does not have permission to alter database 'shop'.", number: 5011)])])
        do {
            try await SQLServerDatabaseTasks.takeOffline("shop", connections: .noWait, session: session)
            Issue.record("Taking it offline should fail.")
        } catch let error as SQLServerToolsError {
            #expect(error.message == "PuggleDB couldn’t take shop offline: User does not have permission to alter database 'shop'." && error.kind == .failed)
        }
    }

    // MARK: Detach and attach

    @Test("Detaching is checked for what stands in its way, and closes connections in the same batch as sp_detach_db: catches a detach that another connection blocks")
    func detach() async throws {
        let blocked = SQLServerDatabaseTasks.detachCheck(.init(name: "shop", isReplicated: true, snapshotCount: 1, isMirrored: true, isInAvailabilityGroup: true,
                                                               connections: 2), dropsConnections: false)
        #expect(!blocked.isReady && blocked.problems.count == 5 && blocked.problems.last == "shop has 2 active connections: close them, or drop them with the detach.")
        #expect(SQLServerDatabaseTasks.detachCheck(.init(name: "shop", connections: 2), dropsConnections: true).isReady)
        #expect(SQLServerDatabaseTasks.detachCheck(.init(name: "master", isSystem: true), dropsConnections: true).problems == ["master is a system database, which can’t be detached."])
        #expect(SQLServerDatabaseTasks.detachSQL("shop", dropsConnections: true, updatesStatistics: true) == """
            ALTER DATABASE [shop] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
            EXEC master.dbo.sp_detach_db @dbname = N'shop', @skipchecks = N'false', @keepfulltextindexfile = N'true';
            """)
        #expect(SQLServerDatabaseTasks.detachSQL("shop", dropsConnections: false, updatesStatistics: false, keepsFullTextCatalogs: false)
            == "EXEC master.dbo.sp_detach_db @dbname = N'shop', @skipchecks = N'true', @keepfulltextindexfile = N'false';")
        let session = AdminDataTest.session([("FROM sys.databases AS d", AdminDataTest.rows(Self.statusColumns, [["shop", "ONLINE", "MULTI_USER", "0", "FULL", "0", "0", "0", "0", "0", "0", "1"]])),
                                             ("sp_detach_db", [])])
        try await SQLServerDatabaseTasks.detach("shop", dropsConnections: true, updatesStatistics: true, session: session)
        #expect(session.sentSQL.last?.contains("SET SINGLE_USER WITH ROLLBACK IMMEDIATE;\nEXEC master.dbo.sp_detach_db") == true)
        await #expect(throws: SQLServerToolsError.self) {
            try await SQLServerDatabaseTasks.detach("shop", dropsConnections: false, updatesStatistics: true, session: session)
        }
    }

    @Test("A detached database’s primary file names it and lists its files, and the attach writes every file with its owner: catches an attach that leaves the log file behind")
    func attach() async throws {
        let session = AdminDataTest.session([
            ("CHECKPRIMARYFILE (N'/d/shop.mdf', 3)", AdminDataTest.rows(["status", "fileid", "name", "filename"],
                                                                         [["2", "1", "shop          ", "/d/shop.mdf"], ["66", "2", "shop_log", "/d/shop_log.ldf"]])),
            ("CHECKPRIMARYFILE (N'/d/shop.mdf', 2)", AdminDataTest.rows(["property", "value"], [["Database name", "shop"], ["Database version", "957"]])),
            ("FOR ATTACH", []), ("ALTER AUTHORIZATION", []),
        ])
        let candidate = try await SQLServerDatabaseTasks.primaryFile("/d/shop.mdf", session: session)
        #expect(candidate.database == "shop" && candidate.files.map(\.logicalName) == ["shop", "shop_log"] && candidate.files.map(\.isLog) == [false, true])
        let sql = SQLServerDatabaseTasks.attachSQL("shop2", files: candidate.files.map(\.path), owner: "sa")
        #expect(sql == ["CREATE DATABASE [shop2] ON\n    (FILENAME = N'/d/shop.mdf'),\n    (FILENAME = N'/d/shop_log.ldf')\n    FOR ATTACH;",
                        "ALTER AUTHORIZATION ON DATABASE::[shop2] TO [sa];"])
        #expect(SQLServerDatabaseTasks.attachSQL("shop", files: ["/d/shop.mdf"], rebuildsLog: true) == ["CREATE DATABASE [shop] ON\n    (FILENAME = N'/d/shop.mdf')\n    FOR ATTACH_REBUILD_LOG;"])
        try await SQLServerDatabaseTasks.attach("shop2", files: candidate.files.map(\.path), owner: "sa", session: session)
        #expect(session.sentSQL.suffix(2).map { $0.prefix(15) } == ["CREATE DATABASE", "ALTER AUTHORIZA"])
        let problems = SQLServerDatabaseTasks.attachProblems("Shop", files: ["/d/shop.mdf", "/d/gone.ldf"], existingDatabases: ["shop"],
                                                             checks: ["/d/gone.ldf": SQLServerPathCheck(isFile: false, isDirectory: false, parentExists: true)])
        #expect(problems == ["Shop is already on the server: attach it under another name.", "“/d/gone.ldf” isn’t on the server."])
        let notPrimary = AdminDataTest.session([("CHECKPRIMARYFILE", AdminDataTest.rows(["status", "fileid", "name", "filename"], []))])
        await #expect(throws: SQLServerToolsError.self) { try await SQLServerDatabaseTasks.primaryFile("/d/x.ndf", session: notPrimary) }
        await #expect(throws: SQLServerToolsError.self) {
            try await SQLServerDatabaseTasks.primaryFile("/d/x.mdf", session: AdminDataTest.session(server: AdminDataTest.managedInstance))
        }
    }

    // MARK: Shrinking

    @Test("Shrink statements write the action chosen, with low-priority waiting where the server has it: catches TRUNCATEONLY sent when a size was asked for")
    func shrinkSQL() {
        #expect(SQLServerDatabaseTasks.shrinkDatabaseSQL("shop") == "DBCC SHRINKDATABASE (N'shop');")
        #expect(SQLServerDatabaseTasks.shrinkDatabaseSQL("shop", freePercent: 10) == "DBCC SHRINKDATABASE (N'shop', 10);")
        #expect(SQLServerDatabaseTasks.shrinkDatabaseSQL("shop", freePercent: 10, truncateOnly: true, waitAtLowPriority: .giveUp)
            == "DBCC SHRINKDATABASE (N'shop', TRUNCATEONLY) WITH WAIT_AT_LOW_PRIORITY (ABORT_AFTER_WAIT = SELF);")
        #expect(SQLServerDatabaseTasks.shrinkFileSQL("shop_log", action: .releaseUnusedSpace) == "DBCC SHRINKFILE (N'shop_log', TRUNCATEONLY);")
        #expect(SQLServerDatabaseTasks.shrinkFileSQL("shop", action: .reorganize(targetMegabytes: 1024), waitAtLowPriority: .endBlockers)
            == "DBCC SHRINKFILE (N'shop', 1024) WITH WAIT_AT_LOW_PRIORITY (ABORT_AFTER_WAIT = BLOCKERS);")
        #expect(SQLServerDatabaseTasks.shrinkFileSQL("data2", action: .emptyFile) == "DBCC SHRINKFILE (N'data2', EMPTYFILE);")
        #expect(SQLServerDatabaseTasks.removeFileSQL("data2", from: "shop") == "ALTER DATABASE [shop] REMOVE FILE [data2];")
        #expect(SQLServerDatabaseTasks.shrinkProblem(waitAtLowPriority: .giveUp, server: AdminDataTest.server(major: 15)) != nil)
        #expect(SQLServerDatabaseTasks.shrinkProblem(waitAtLowPriority: .giveUp, server: AdminDataTest.sql2022) == nil)
        #expect(SQLServerDatabaseTasks.shrinkProblem(waitAtLowPriority: .giveUp, server: AdminDataTest.azure) == nil)
    }

    @Test("Files read with their size and space used in bytes, in the database itself: catches sizes read as pages")
    func fileSpace() async throws {
        let session = AdminDataTest.session([("sys.database_files", AdminDataTest.rows(["file_id", "name", "type_desc", "filegroup_name", "physical_name", "size_bytes", "used_bytes"],
                                                                                       [["1", "shop", "ROWS", "PRIMARY", "/d/shop.mdf", "8388608", "2883584"],
                                                                                        ["2", "shop_log", "LOG", nil, "/d/shop_log.ldf", "8388608", nil]]))])
        let files = try await SQLServerDatabaseTasks.fileSpace(in: "shop", session: session)
        #expect(files[0].freeBytes == 8_388_608 - 2_883_584 && files[0].fileGroup == "PRIMARY" && !files[0].isLog)
        #expect(files[1].isLog && files[1].freeBytes == nil && session.calls[0].database == "shop")
    }

    @Test("A shrink runs in its database for as long as it takes, and a failure says why: catches a shrink cut off by the command timeout")
    func shrinking() async throws {
        let session = AdminDataTest.session([("SHRINKFILE (N'shop'", AdminDataTest.rows(["DbId", "FileId", "CurrentSize"], [["5", "1", "128"]])),
                                             ("SHRINKFILE (N'busy'", [AdminDataTest.error("A severe error occurred.", number: 0)])])
        try await SQLServerDatabaseTasks.shrink(SQLServerDatabaseTasks.shrinkFileSQL("shop", action: .releaseUnusedSpace), in: "shop", session: session)
        #expect(session.calls[0].database == "shop" && session.calls[0].options.timeout == .seconds(604_800))
        await #expect(throws: SQLServerToolsError.self) {
            try await SQLServerDatabaseTasks.shrink(SQLServerDatabaseTasks.shrinkFileSQL("busy", action: .releaseUnusedSpace), in: "shop", session: session)
        }
        #expect(session.connections.allSatisfy { $0.isClosed })
    }

    @Test("A long statement’s progress reads its percentage and the server’s estimate in seconds: catches milliseconds shown as seconds")
    func progress() async throws {
        let session = AdminDataTest.session([("sys.dm_exec_requests", AdminDataTest.rows(["command", "percent_complete", "estimated_completion_time", "elapsed_seconds"],
                                                                                         [["BACKUP DATABASE ", "42.5", "120000", "30"]]))])
        let progress = try await SQLServerDatabaseTasks.progress(ofProcess: 55, session: session)
        #expect(progress == SQLServerDatabaseTasks.Progress(command: "BACKUP DATABASE", percent: 42.5, remainingSeconds: 120, elapsedSeconds: 30))
        #expect(session.sentSQL[0].contains("r.session_id = 55"))
        let idle = AdminDataTest.session([("sys.dm_exec_requests", AdminDataTest.rows(["command"], []))])
        #expect(try await SQLServerDatabaseTasks.progress(ofProcess: 55, session: idle) == nil)
    }
}
