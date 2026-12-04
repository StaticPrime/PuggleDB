import Foundation

/// A database’s tasks: taking it offline and online, detaching and attaching it, and shrinking it or its files, each as
/// previewable T-SQL first, with what stands in its way said in sentences.
public enum SQLServerDatabaseTasks {
    // MARK: Types

    /// What the tasks need to know about a database.
    public struct Status: Hashable, Sendable, Identifiable {
        /// The database’s name.
        public var name: String
        /// "ONLINE", "OFFLINE", "RESTORING", "RECOVERING", "RECOVERY_PENDING", "SUSPECT", "EMERGENCY".
        public var state: String
        /// "MULTI_USER", "SINGLE_USER" or "RESTRICTED_USER".
        public var userAccess: String
        /// The database is read-only.
        public var isReadOnly: Bool
        /// "FULL", "BULK_LOGGED" or "SIMPLE".
        public var recoveryModel: String
        /// The database is in standby between restores.
        public var isInStandby: Bool
        /// One of master, model, msdb and tempdb.
        public var isSystem: Bool
        /// Published, subscribed, merge-published or a distributor.
        public var isReplicated: Bool
        /// A database snapshot (of another database).
        public var isSnapshot: Bool
        /// Database snapshots made of it.
        public var snapshotCount: Int
        /// The database is mirrored.
        public var isMirrored: Bool
        /// The database is in an availability group.
        public var isInAvailabilityGroup: Bool
        /// Other connections to it now (all of them with VIEW SERVER STATE, else only this login’s).
        public var connections: Int

        /// The database’s name.
        public var id: String { name }

        public init(name: String, state: String = "ONLINE", userAccess: String = "MULTI_USER", isReadOnly: Bool = false, recoveryModel: String = "FULL",
                    isInStandby: Bool = false, isSystem: Bool = false, isReplicated: Bool = false, isSnapshot: Bool = false, snapshotCount: Int = 0,
                    isMirrored: Bool = false, isInAvailabilityGroup: Bool = false, connections: Int = 0) {
            self.name = name
            self.state = state
            self.userAccess = userAccess
            self.isReadOnly = isReadOnly
            self.recoveryModel = recoveryModel
            self.isInStandby = isInStandby
            self.isSystem = isSystem
            self.isReplicated = isReplicated
            self.isSnapshot = isSnapshot
            self.snapshotCount = snapshotCount
            self.isMirrored = isMirrored
            self.isInAvailabilityGroup = isInAvailabilityGroup
            self.connections = connections
        }
    }

    /// What happens to other connections when a database goes offline.
    public enum ConnectionHandling: String, Hashable, Sendable, CaseIterable {
        /// Ends them at once, rolling back their work (WITH ROLLBACK IMMEDIATE).
        case rollbackImmediate
        /// Fails at once while any is open (WITH NO_WAIT).
        case noWait
        /// Waits for them to finish.
        case wait
    }

    /// Whether a database can be detached, and what stands in the way.
    public struct DetachCheck: Hashable, Sendable {
        /// Nothing stands in the way (open connections are closed when the detach drops them).
        public var isReady: Bool
        /// Other connections to the database now.
        public var connections: Int
        /// Sentences, one for each thing that stands in the way.
        public var problems: [String]

        public init(isReady: Bool, connections: Int = 0, problems: [String] = []) {
            self.isReady = isReady
            self.connections = connections
            self.problems = problems
        }
    }

    /// A file a detached database had, as its primary data file lists it.
    public struct AttachFile: Hashable, Sendable, Identifiable {
        /// The file’s ID.
        public var fileID: Int
        /// The file’s logical name.
        public var logicalName: String
        /// Where the primary file says it was; the person may point it elsewhere.
        public var path: String
        /// The transaction log.
        public var isLog: Bool

        /// The file’s ID.
        public var id: Int { fileID }

        public init(fileID: Int, logicalName: String, path: String, isLog: Bool) {
            self.fileID = fileID
            self.logicalName = logicalName
            self.path = path
            self.isLog = isLog
        }
    }

    /// A detached database, as its primary data file (.mdf) describes it.
    public struct AttachCandidate: Hashable, Sendable {
        /// The database’s name when it was detached.
        public var database: String?
        /// Its files, the primary one first.
        public var files: [AttachFile]

        public init(database: String?, files: [AttachFile]) {
            self.database = database
            self.files = files
        }
    }

    /// One of a database’s files with its space.
    public struct FileSpace: Hashable, Sendable, Identifiable {
        /// "ROWS", "LOG", "FILESTREAM" or "FULLTEXT".
        public var kind: String
        /// The file’s ID.
        public var fileID: Int
        /// The file’s logical name.
        public var name: String
        /// Its filegroup; nil for the log.
        public var fileGroup: String?
        /// Its path on the server.
        public var path: String
        /// Its size in bytes.
        public var sizeBytes: Int64
        /// Bytes in use; nil when the server can’t say (FILESTREAM containers).
        public var usedBytes: Int64?

        /// The file’s ID.
        public var id: Int { fileID }

        public init(kind: String, fileID: Int, name: String, fileGroup: String? = nil, path: String, sizeBytes: Int64, usedBytes: Int64? = nil) {
            self.kind = kind
            self.fileID = fileID
            self.name = name
            self.fileGroup = fileGroup
            self.path = path
            self.sizeBytes = sizeBytes
            self.usedBytes = usedBytes
        }

        /// Bytes free in the file; nil when the use isn’t known.
        public var freeBytes: Int64? { usedBytes.map { max(sizeBytes - $0, 0) } }
        /// The transaction log.
        public var isLog: Bool { kind == "LOG" }
    }

    /// What shrinking a file does.
    public enum ShrinkAction: Hashable, Sendable {
        /// Gives the free space at the file’s end back to the system, moving nothing (TRUNCATEONLY).
        case releaseUnusedSpace
        /// Moves pages toward the file’s start, then shrinks it to this many megabytes (or as near as it can).
        case reorganize(targetMegabytes: Int)
        /// Moves everything to the filegroup’s other files (EMPTYFILE), so the file can then be removed.
        case emptyFile
    }

    /// How a shrink waits for the locks it needs (SQL Server 2022 and later): at low priority, then giving up itself or
    /// ending what blocks it.
    public enum LowPriorityWait: String, Hashable, Sendable, CaseIterable {
        /// Gives up when it can’t get its locks (ABORT_AFTER_WAIT = SELF).
        case giveUp = "SELF"
        /// Ends the sessions that block it (ABORT_AFTER_WAIT = BLOCKERS).
        case endBlockers = "BLOCKERS"
    }

    /// How far a long statement (a backup, restore, shrink, DBCC CHECKDB) has got, from `sys.dm_exec_requests`.
    public struct Progress: Hashable, Sendable {
        /// "BACKUP DATABASE", "DbccFilesCompact"…
        public var command: String
        /// 0 to 100.
        public var percent: Double
        /// What the server estimates is left, in seconds; nil when it doesn’t.
        public var remainingSeconds: Double?
        /// Seconds since the statement started.
        public var elapsedSeconds: Int

        public init(command: String, percent: Double, remainingSeconds: Double? = nil, elapsedSeconds: Int = 0) {
            self.command = command
            self.percent = percent
            self.remainingSeconds = remainingSeconds
            self.elapsedSeconds = elapsedSeconds
        }
    }

    /// The sheet’s warning before shrinking data files.
    public static let shrinkWarning = "Shrinking data files moves pages around and leaves indexes fragmented, and the files will likely grow again: "
        + "shrink only after deleting a lot of data for good, then rebuild the indexes."

    static let systemDatabases: Set<String> = ["master", "model", "msdb", "tempdb"]

    // MARK: Status

    /// What the tasks need to know about `database`: its state, access, recovery model, replication, snapshots,
    /// mirroring, availability group and other connections.
    public static func status(of database: String, session: any SQLServerSession) async throws -> Status {
        let azure = session.server.isAzureSQLDatabase
        let mirroring = azure ? "0" : "CASE WHEN EXISTS (SELECT 1 FROM sys.database_mirroring AS m WHERE m.database_id = d.database_id AND m.mirroring_guid IS NOT NULL) THEN 1 ELSE 0 END"
        let result = try await AdminDataFailure.explaining("read \(database)’s state") {
            try await session.query("""
                SELECT d.name, d.state_desc, d.user_access_desc, \(AdminDataSQL.flag("d.is_read_only")) AS is_read_only, d.recovery_model_desc,
                       \(AdminDataSQL.flag("d.is_in_standby")) AS is_in_standby,
                       CASE WHEN d.is_published = 1 OR d.is_subscribed = 1 OR d.is_merge_published = 1 OR d.is_distributor = 1 THEN 1 ELSE 0 END AS is_replicated,
                       CASE WHEN d.source_database_id IS NULL THEN 0 ELSE 1 END AS is_snapshot,
                       (SELECT COUNT(*) FROM sys.databases AS s WHERE s.source_database_id = d.database_id) AS snapshot_count,
                       \(mirroring) AS is_mirrored, CASE WHEN d.replica_id IS NULL THEN 0 ELSE 1 END AS in_availability_group,
                       (SELECT COUNT(*) FROM sys.dm_exec_sessions AS es WHERE es.database_id = d.database_id AND es.session_id <> @@SPID) AS connections
                FROM sys.databases AS d
                WHERE d.name = \(AdminDataSQL.literal(database))
                """, in: AdminDataSQL.serverDatabase(session))
        }
        guard let row = AdminDataRows(result).all.first else { throw SQLServerToolsError(.notFound, "\(database) isn’t on the server.") }
        let name = row.string("name")
        return Status(name: name, state: row.string("state_desc"), userAccess: row.string("user_access_desc"), isReadOnly: row.flag("is_read_only"),
                      recoveryModel: row.string("recovery_model_desc"), isInStandby: row.flag("is_in_standby"), isSystem: systemDatabases.contains(name.lowercased()),
                      isReplicated: row.flag("is_replicated"), isSnapshot: row.flag("is_snapshot"), snapshotCount: row.int("snapshot_count") ?? 0,
                      isMirrored: row.flag("is_mirrored"), isInAvailabilityGroup: row.flag("in_availability_group"), connections: row.int("connections") ?? 0)
    }

    // MARK: Offline and online

    /// Why `database` can’t be taken offline or brought online on this server, as a sentence; nil when it can.
    public static func offlineProblem(_ database: String, server: SQLServerServerInfo) -> String? {
        if server.isAzureSQLDatabase { return "Azure SQL Database can’t take a database offline: it can only be made read-only or opened to fewer users." }
        if server.isManagedInstance { return "Managed Instance can’t take a database offline." }
        if systemDatabases.contains(database.lowercased()) { return "\(database) is a system database, which can’t be taken offline." }
        return nil
    }

    /// `ALTER DATABASE [shop] SET OFFLINE …`, with how other connections are treated.
    public static func takeOfflineSQL(_ database: String, connections: ConnectionHandling) -> String {
        let name = AdminDataSQL.name(database)
        return switch connections {
        case .rollbackImmediate: "ALTER DATABASE \(name) SET OFFLINE WITH ROLLBACK IMMEDIATE;"
        case .noWait: "ALTER DATABASE \(name) SET OFFLINE WITH NO_WAIT;"
        case .wait: "ALTER DATABASE \(name) SET OFFLINE;"
        }
    }

    /// `ALTER DATABASE [shop] SET ONLINE;`
    public static func bringOnlineSQL(_ database: String) -> String {
        "ALTER DATABASE \(AdminDataSQL.name(database)) SET ONLINE;"
    }

    /// `ALTER DATABASE [shop] SET EMERGENCY;`: opens a damaged database read-only to sysadmins, to get data out of it.
    public static func emergencySQL(_ database: String) -> String {
        "ALTER DATABASE \(AdminDataSQL.name(database)) SET EMERGENCY;"
    }

    /// Takes `database` offline (`takeOfflineSQL`), from master. Refused before sending when `offlineProblem` says so.
    public static func takeOffline(_ database: String, connections: ConnectionHandling, session: any SQLServerSession) async throws {
        if let problem = offlineProblem(database, server: session.server) { throw SQLServerToolsError(.unavailable, problem) }
        try await runInMaster(takeOfflineSQL(database, connections: connections), action: "take \(database) offline", session: session)
    }

    /// Brings `database` online (`bringOnlineSQL`), from master.
    public static func bringOnline(_ database: String, session: any SQLServerSession) async throws {
        if let problem = offlineProblem(database, server: session.server) { throw SQLServerToolsError(.unavailable, problem) }
        try await runInMaster(bringOnlineSQL(database), action: "bring \(database) online", session: session)
    }

    // MARK: Detach and attach

    /// Why databases can’t be detached or attached on this server, as a sentence; nil when they can.
    public static func detachProblem(server: SQLServerServerInfo) -> String? {
        if server.isAzureSQLDatabase { return "Azure SQL Database has no files to detach or attach: copy the database or export it instead." }
        if server.isManagedInstance { return "Managed Instance can’t detach or attach databases: back them up to a URL and restore them instead." }
        return nil
    }

    /// Whether `status`’s database can be detached: system databases, snapshots and databases with snapshots,
    /// replicated, mirrored and availability-group databases can’t. Open connections are a problem only when the detach
    /// won’t drop them.
    public static func detachCheck(_ status: Status, dropsConnections: Bool) -> DetachCheck {
        var problems: [String] = []
        if status.isSystem { problems.append("\(status.name) is a system database, which can’t be detached.") }
        if status.isSnapshot { problems.append("\(status.name) is a database snapshot: drop it rather than detach it.") }
        if status.snapshotCount > 0 { problems.append("\(status.name) has \(AdminDataText.count(status.snapshotCount, "database snapshot")): drop them first.") }
        if status.isReplicated { problems.append("\(status.name) is replicated: remove its publications and subscriptions first.") }
        if status.isMirrored { problems.append("\(status.name) is mirrored: remove the mirroring first.") }
        if status.isInAvailabilityGroup { problems.append("\(status.name) is in an availability group: remove it from the group first.") }
        if status.connections > 0, !dropsConnections {
            problems.append("\(status.name) has \(AdminDataText.count(status.connections, "active connection")): close them, or drop them with the detach.")
        }
        return DetachCheck(isReady: problems.isEmpty, connections: status.connections, problems: problems)
    }

    /// The detach as one batch, so no one takes the database between closing its connections and detaching it:
    /// `ALTER DATABASE … SET SINGLE_USER WITH ROLLBACK IMMEDIATE` (when dropping connections), then
    /// `sp_detach_db`, which updates statistics first unless told to skip it.
    public static func detachSQL(_ database: String, dropsConnections: Bool, updatesStatistics: Bool, keepsFullTextCatalogs: Bool = true) -> String {
        var sql = ""
        if dropsConnections { sql += "ALTER DATABASE \(AdminDataSQL.name(database)) SET SINGLE_USER WITH ROLLBACK IMMEDIATE;\n" }
        sql += AdminDataSQL.exec("master.dbo.sp_detach_db", [("dbname", .text(database)), ("skipchecks", .text(updatesStatistics ? "false" : "true")),
                                                              ("keepfulltextindexfile", .text(keepsFullTextCatalogs ? "true" : "false"))])
        return sql
    }

    /// Detaches `database` (`detachSQL`) on a connection of its own to master, after checking it can be.
    public static func detach(_ database: String, dropsConnections: Bool, updatesStatistics: Bool, keepsFullTextCatalogs: Bool = true,
                              session: any SQLServerSession) async throws {
        if let problem = detachProblem(server: session.server) { throw SQLServerToolsError(.unavailable, problem) }
        let check = detachCheck(try await status(of: database, session: session), dropsConnections: dropsConnections)
        guard check.isReady else { throw SQLServerToolsError(.invalid, check.problems.joined(separator: " ")) }
        try await runInMaster(detachSQL(database, dropsConnections: dropsConnections, updatesStatistics: updatesStatistics,
                                        keepsFullTextCatalogs: keepsFullTextCatalogs), action: "detach \(database)", session: session)
    }

    /// What a detached database’s primary data file says about it: its name and its files (`DBCC CHECKPRIMARYFILE`).
    /// The file mustn’t be in use by an attached database.
    public static func primaryFile(_ path: String, session: any SQLServerSession) async throws -> AttachCandidate {
        if let problem = detachProblem(server: session.server) { throw SQLServerToolsError(.unavailable, problem) }
        let filesSQL = primaryFileSQL(path, part: 3)
        let files = try await AdminDataFailure.explaining("read “\(SQLServerServerPath.lastComponent(path))” as a database’s primary file", permission: "a sysadmin") {
            try await session.query(filesSQL, in: "master")
        }
        let properties = try? await session.query(primaryFileSQL(path, part: 2), in: "master")
        let name = properties.flatMap { result in
            AdminDataRows(result).all.first { $0.string("property").lowercased().hasPrefix("database name") }?.nonEmpty("value")
        }
        let list = AdminDataRows(files).all.compactMap { row -> AttachFile? in
            guard let path = row.nonEmpty("filename") else { return nil }
            let status = row.int("status") ?? 0
            let isLog = status & 0x40 != 0 || SQLServerServerPath.pathExtension(path).lowercased() == "ldf"
            return AttachFile(fileID: row.int("fileid") ?? 0, logicalName: row.string("name").trimmingCharacters(in: .whitespaces), path: path, isLog: isLog)
        }
        guard !list.isEmpty else { throw SQLServerToolsError(.invalid, "“\(SQLServerServerPath.lastComponent(path))” isn’t a database’s primary data file.") }
        return AttachCandidate(database: name, files: list.sorted { $0.fileID < $1.fileID })
    }

    /// `DBCC CHECKPRIMARYFILE (N'…', 3)`: a primary data file’s files (part 3) or its properties (2). DBCC takes only
    /// constants and variables, so a path one literal can’t hold is set in a variable first.
    static func primaryFileSQL(_ path: String, part: Int) -> String {
        var variables = TSQLVariables()
        let file = variables.text(path)
        return variables.statement("DBCC CHECKPRIMARYFILE (\(file), \(part)) WITH NO_INFOMSGS;")
    }

    /// Why files can’t be attached, as a sentence; nil when they can. CREATE DATABASE takes a file’s path only as quoted
    /// text.
    static func attachProblem(files: [String]) -> String? {
        files.lazy.compactMap { TSQLText.quotedOnlyProblem($0, "The path “\(SQLServerServerPath.lastComponent($0))”", takes: "a database file’s path") }.first
    }

    /// The attach: `CREATE DATABASE [shop] ON (FILENAME = …), … FOR ATTACH` (or `FOR ATTACH_REBUILD_LOG`, which makes a
    /// new log when the old one is gone, after a clean shutdown only), then `ALTER AUTHORIZATION` when an owner is
    /// named.
    public static func attachSQL(_ database: String, files: [String], owner: String? = nil, rebuildsLog: Bool = false) -> [String] {
        let list = files.map { "(FILENAME = \(AdminDataSQL.literal($0)))" }.joined(separator: ",\n    ")
        var statements = ["CREATE DATABASE \(AdminDataSQL.name(database)) ON\n    \(list)\n    FOR \(rebuildsLog ? "ATTACH_REBUILD_LOG" : "ATTACH");"]
        if let owner, !owner.isEmpty {
            statements.append("ALTER AUTHORIZATION ON DATABASE::\(AdminDataSQL.name(database)) TO \(AdminDataSQL.name(owner));")
        }
        return statements
    }

    /// Why an attach can’t run, as sentences: no name, a name already taken, no files, or files that aren’t there
    /// (`checks` by path, from `SQLServerServerFiles.check`).
    public static func attachProblems(_ database: String, files: [String], existingDatabases: [String], checks: [String: SQLServerPathCheck]) -> [String] {
        var problems: [String] = []
        let name = database.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { problems.append("Enter the name to attach the database as.") }
        if existingDatabases.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            problems.append("\(name) is already on the server: attach it under another name.")
        }
        if files.isEmpty { problems.append("Choose the database’s primary data file (.mdf).") }
        for file in files {
            if let check = checks[file], !check.isFile {
                problems.append("“\(file)” isn’t on the server" + (check.isDirectory ? ": it’s a folder." : "."))
            }
        }
        return problems
    }

    /// Attaches a database (`attachSQL`) from master, statement by statement.
    public static func attach(_ database: String, files: [String], owner: String? = nil, rebuildsLog: Bool = false, session: any SQLServerSession) async throws {
        if let problem = detachProblem(server: session.server) { throw SQLServerToolsError(.unavailable, problem) }
        if let problem = attachProblem(files: files) { throw SQLServerToolsError(.invalid, problem) }
        for statement in attachSQL(database, files: files, owner: owner, rebuildsLog: rebuildsLog) {
            try await runInMaster(statement, action: "attach \(database)", session: session)
        }
    }

    // MARK: Shrinking

    /// Every file of `database` with its size and the space it uses, in file order (`sys.database_files` with
    /// `FILEPROPERTY(…, 'SpaceUsed')`), read in the database.
    public static func fileSpace(in database: String, session: any SQLServerSession) async throws -> [FileSpace] {
        let result = try await AdminDataFailure.explaining("read \(database)’s files") {
            try await session.query("""
                SELECT f.file_id, f.name, f.type_desc, fg.name AS filegroup_name, f.physical_name,
                       CONVERT(varchar(30), CONVERT(bigint, f.size) * 8192) AS size_bytes,
                       CONVERT(varchar(30), CONVERT(bigint, FILEPROPERTY(f.name, 'SpaceUsed')) * 8192) AS used_bytes
                FROM sys.database_files AS f
                LEFT JOIN sys.filegroups AS fg ON fg.data_space_id = f.data_space_id
                ORDER BY f.file_id
                """, in: database)
        }
        return AdminDataRows(result).all.map { row in
            FileSpace(kind: row.string("type_desc"), fileID: row.int("file_id") ?? 0, name: row.string("name"), fileGroup: row.nonEmpty("filegroup_name"),
                      path: row.string("physical_name"), sizeBytes: row.int64("size_bytes") ?? 0, usedBytes: row.int64("used_bytes"))
        }
    }

    /// `DBCC SHRINKDATABASE (N'shop', 10)`: reorganizes and leaves `freePercent` free in each file, or (`truncateOnly`)
    /// gives back only the free space at the files’ ends; on SQL Server 2022 and later, waiting at low priority when
    /// asked.
    public static func shrinkDatabaseSQL(_ database: String, freePercent: Int? = nil, truncateOnly: Bool = false, waitAtLowPriority: LowPriorityWait? = nil) -> String {
        // DBCC takes only constants and variables: a name one literal can’t hold is set in a variable first.
        var variables = TSQLVariables()
        var arguments = [variables.text(database)]
        if truncateOnly { arguments.append("TRUNCATEONLY") } else if let freePercent { arguments.append(String(min(max(freePercent, 0), 99))) }
        return variables.statement("DBCC SHRINKDATABASE (" + arguments.joined(separator: ", ") + ")" + lowPriority(waitAtLowPriority) + ";")
    }

    /// `DBCC SHRINKFILE (N'shop_log', …)` for the action chosen.
    public static func shrinkFileSQL(_ file: String, action: ShrinkAction, waitAtLowPriority: LowPriorityWait? = nil) -> String {
        let argument = switch action {
        case .releaseUnusedSpace: "TRUNCATEONLY"
        case .reorganize(let megabytes): String(max(megabytes, 0))
        case .emptyFile: "EMPTYFILE"
        }
        var variables = TSQLVariables()
        let name = variables.text(file)
        return variables.statement("DBCC SHRINKFILE (\(name), \(argument))" + lowPriority(waitAtLowPriority) + ";")
    }

    /// `ALTER DATABASE [shop] REMOVE FILE [shop_data2];`: removes a file emptied with `.emptyFile`.
    public static func removeFileSQL(_ file: String, from database: String) -> String {
        "ALTER DATABASE \(AdminDataSQL.name(database)) REMOVE FILE \(AdminDataSQL.name(file));"
    }

    /// Why a shrink can’t run on this server as asked, as a sentence; nil when it can.
    public static func shrinkProblem(waitAtLowPriority: LowPriorityWait?, server: SQLServerServerInfo) -> String? {
        guard waitAtLowPriority != nil, !server.engineEdition.isCloud, server.majorVersion < 16 else { return nil }
        return "Waiting at low priority while shrinking needs SQL Server 2022 or later."
    }

    /// Runs a shrink statement (`shrinkDatabaseSQL` or `shrinkFileSQL`) in `database`, for as long as it takes, and
    /// returns the server’s messages.
    @discardableResult
    public static func shrink(_ sql: String, in database: String, session: any SQLServerSession) async throws -> [RelationalMessage] {
        let connection = try await session.openConnection(database: database)
        var messages: [RelationalMessage] = []
        let outcome: Result<[RelationalMessage], any Error>
        do {
            outcome = .success(try await AdminDataRunning.run(sql, on: connection) { messages.append($0) })
        } catch {
            outcome = .failure(error)
        }
        await connection.close()
        let errors = try outcome.get()
        guard errors.isEmpty else {
            throw SQLServerToolsError(.failed, "SQL Server didn’t finish shrinking: " + AdminDataFailure.reason(of: errors), serverMessage: errors.first)
        }
        return messages
    }

    // MARK: Progress

    /// How far the statement running on session `processID` has got (`sys.dm_exec_requests`); nil when nothing runs
    /// there. Backups, restores, shrinks, DBCC CHECKDB and rollbacks report a percentage.
    public static func progress(ofProcess processID: Int, session: any SQLServerSession) async throws -> Progress? {
        let result = try await AdminDataFailure.explaining("read the statement’s progress", permission: "allowed VIEW SERVER STATE") {
            try await session.query("""
                SELECT r.command, CONVERT(varchar(30), r.percent_complete) AS percent_complete,
                       CONVERT(varchar(30), r.estimated_completion_time) AS estimated_completion_time,
                       DATEDIFF(second, r.start_time, GETDATE()) AS elapsed_seconds
                FROM sys.dm_exec_requests AS r
                WHERE r.session_id = \(processID)
                """, in: AdminDataSQL.serverDatabase(session))
        }
        guard let row = AdminDataRows(result).all.first else { return nil }
        let remaining = row.double("estimated_completion_time").flatMap { $0 > 0 ? $0 / 1000 : nil }
        return Progress(command: row.string("command").trimmingCharacters(in: .whitespaces), percent: row.double("percent_complete") ?? 0,
                        remainingSeconds: remaining, elapsedSeconds: row.int("elapsed_seconds") ?? 0)
    }

    // MARK: Pieces

    static func lowPriority(_ wait: LowPriorityWait?) -> String {
        wait.map { " WITH WAIT_AT_LOW_PRIORITY (ABORT_AFTER_WAIT = \($0.rawValue))" } ?? ""
    }

    /// Runs one statement from master on a connection of its own, turning the server’s refusal into a sentence about
    /// `action`.
    static func runInMaster(_ sql: String, action: String, session: any SQLServerSession) async throws {
        let connection = try await session.openConnection(database: AdminDataSQL.serverDatabase(session))
        let outcome: Result<[RelationalMessage], any Error>
        do {
            outcome = .success(try await AdminDataRunning.run(sql, on: connection) { _ in })
        } catch {
            outcome = .failure(error)
        }
        await connection.close()
        let errors = try outcome.get()
        if let first = errors.first {
            var error = AdminDataFailure.sentence(for: first, action: action)
            if errors.count > 1, error.kind == .failed { error.message = "PuggleDB couldn’t \(action): " + AdminDataFailure.reason(of: errors) }
            throw error
        }
    }
}
