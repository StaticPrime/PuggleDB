import Foundation

// MARK: Folders and entries

/// The server’s default folders: where new databases’ data and log files go, and backups.
public struct SQLServerServerFolders: Hashable, Sendable {
    /// How the server writes paths.
    public var style: SQLServerPathStyle
    /// The default folder for data files.
    public var data: String
    /// The default folder for log files.
    public var log: String
    /// The default folder for backups.
    public var backup: String
    /// The backup folder isn’t the server’s own setting but the usual default (before SQL Server 2019, when the server
    /// couldn’t say).
    public var backupIsAssumed: Bool
    /// The folder of the server’s error log, where its own event files go too.
    public var errorLog: String?

    public init(style: SQLServerPathStyle, data: String, log: String, backup: String, backupIsAssumed: Bool = false, errorLog: String? = nil) {
        self.style = style
        self.data = data
        self.log = log
        self.backup = backup
        self.backupIsAssumed = backupIsAssumed
        self.errorLog = errorLog
    }

    /// The folder to start browsing in for `purpose`.
    public func folder(for purpose: SQLServerRememberedFolders.Purpose) -> String {
        switch purpose {
        case .backup, .restore: backup
        case .data, .attach: data
        case .log: log
        case .events: errorLog ?? log
        }
    }
}

/// A file or folder on the server.
public struct SQLServerServerFileEntry: Hashable, Sendable, Identifiable {
    /// The file’s or folder’s name.
    public var name: String
    /// Its full path on the server.
    public var path: String
    /// A folder.
    public var isDirectory: Bool
    /// Bytes; nil for a folder, or when the server didn’t say.
    public var size: Int64?
    /// When it was last written, in the server’s time; nil when the server didn’t say.
    public var modified: Date?
    /// Read-only.
    public var isReadOnly: Bool
    /// Hidden.
    public var isHidden: Bool

    /// Its path.
    public var id: String { path }

    public init(name: String, path: String, isDirectory: Bool, size: Int64? = nil, modified: Date? = nil, isReadOnly: Bool = false, isHidden: Bool = false) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.size = size
        self.modified = modified
        self.isReadOnly = isReadOnly
        self.isHidden = isHidden
    }
}

/// What the server found at a path.
public struct SQLServerPathCheck: Hashable, Sendable {
    /// A file is there.
    public var isFile: Bool
    /// A folder is there.
    public var isDirectory: Bool
    /// The folder it’s in is there (so a new file can be made there).
    public var parentExists: Bool

    public init(isFile: Bool, isDirectory: Bool, parentExists: Bool) {
        self.isFile = isFile
        self.isDirectory = isDirectory
        self.parentExists = parentExists
    }

    /// Something (a file or a folder) is there.
    public var exists: Bool { isFile || isDirectory }
}

/// A fixed drive (Windows) or the root file system (Linux), with its free space.
public struct SQLServerServerDrive: Hashable, Sendable, Identifiable {
    /// "C:\" or "/".
    public var path: String
    /// Free space in bytes, when the server says.
    public var freeBytes: Int64?

    /// Its path.
    public var id: String { path }

    public init(path: String, freeBytes: Int64? = nil) {
        self.path = path
        self.freeBytes = freeBytes
    }
}

/// A folder listing, with whether its details (sizes and dates) could be read.
public struct SQLServerServerFolderListing: Hashable, Sendable {
    /// The folder listed.
    public var folder: String
    /// Folders first, then files, each in name order.
    public var entries: [SQLServerServerFileEntry]
    /// Sizes and dates were left out: the folder holds too much below it to read them quickly.
    public var detailsLeftOut: Bool

    public init(folder: String, entries: [SQLServerServerFileEntry], detailsLeftOut: Bool = false) {
        self.folder = folder
        self.entries = entries
        self.detailsLeftOut = detailsLeftOut
    }
}

// MARK: Remembered folders

/// Folders the person chose on each connection’s server, newest first, so the next sheet starts there. The app keeps it
/// in `SQLServerFolders.json` (`LibraryFileStore.sqlServerFolders()`).
public struct SQLServerRememberedFolders: Hashable, Sendable, Codable {
    /// What a folder was chosen for.
    public enum Purpose: String, Hashable, Sendable, Codable, CaseIterable {
        /// Where backups go.
        case backup
        /// Where backups to restore come from.
        case restore
        /// Where restored data files go.
        case data
        /// Where restored log files go.
        case log
        /// Where the files of a database to attach are.
        case attach
        /// Where Extended Events files go.
        case events
    }

    /// The most folders kept for each connection and purpose.
    public static let kept = 8

    /// Folders by connection (its UUID’s text), then by purpose, newest first.
    public var folders: [String: [String: [String]]]

    public init(folders: [String: [String: [String]]] = [:]) {
        self.folders = folders
    }

    /// Puts `folder` first among `purpose`’s folders on `connection`, without repeats (folders that differ only in
    /// trailing separators are the same), keeping the newest `kept`.
    public mutating func remember(_ folder: String, for purpose: Purpose, connection: ConnectionProfile.ID) {
        let folder = SQLServerServerPath.trimmingTrailingSeparators(folder)
        guard !folder.isEmpty else { return }
        let key = connection.rawValue.uuidString
        var list = folders[key]?[purpose.rawValue] ?? []
        list.removeAll { SQLServerServerPath.trimmingTrailingSeparators($0) == folder }
        list.insert(folder, at: 0)
        folders[key, default: [:]][purpose.rawValue] = Array(list.prefix(Self.kept))
    }

    /// `purpose`’s folders on `connection`, newest first.
    public func folders(for purpose: Purpose, connection: ConnectionProfile.ID) -> [String] {
        folders[connection.rawValue.uuidString]?[purpose.rawValue] ?? []
    }

    /// Where a sheet for `purpose` starts: the newest folder chosen for it, else the server’s default for it.
    public func startingFolder(for purpose: Purpose, connection: ConnectionProfile.ID, defaults: SQLServerServerFolders) -> String {
        folders(for: purpose, connection: connection).first ?? defaults.folder(for: purpose)
    }

    /// Forgets a deleted connection’s folders.
    public mutating func forget(_ connection: ConnectionProfile.ID) {
        folders[connection.rawValue.uuidString] = nil
    }
}

extension LibraryFileStore where Contents == SQLServerRememberedFolders {
    /// `SQLServerFolders.json` in PuggleDB’s folder: Application Support/PuggleDB/SQLServerFolders.json.
    public static func sqlServerFolders(at url: URL = defaultFileURL(named: "SQLServerFolders.json")) -> LibraryFileStore<SQLServerRememberedFolders> {
        LibraryFileStore(fileURL: url, description: "SQL Server folders")
    }
}

// MARK: Browsing

/// The server’s own files, which backups, restores, attaching and event files name: its default folders, folder
/// listings, whether a path is there, and its drives. Listing uses SQL Server’s file system views and procedures, which
/// usually need sysadmin; without them, the sheets fall back to a typed path checked with `check`.
public enum SQLServerServerFiles {
    /// Why the server’s files can’t be browsed here, as a sentence; nil when they can.
    public static func unavailableReason(server: SQLServerServerInfo) -> String? {
        if server.isAzureSQLDatabase {
            return "Azure SQL Database keeps no files you can reach: its backups are automatic, and its event files go to Azure Blob Storage."
        }
        if server.isManagedInstance {
            return "Managed Instance’s own folders can’t be browsed: its backups and event files go to Azure Blob Storage, named by URL."
        }
        return nil
    }

    /// The server’s default data, log and backup folders and its error log’s folder. Before SQL Server 2019 the backup
    /// folder is read from the server’s registry on Windows (when the login may), else it’s the usual default
    /// (`/var/opt/mssql/data` on Linux) and `backupIsAssumed`.
    public static func folders(session: any SQLServerSession) async throws -> SQLServerServerFolders {
        if let reason = unavailableReason(server: session.server) { throw SQLServerToolsError(.unavailable, reason) }
        let style = SQLServerPathStyle(server: session.server)
        let result = try await AdminDataFailure.explaining("read the server’s default folders") {
            try await session.query("""
                SELECT CONVERT(nvarchar(260), SERVERPROPERTY('InstanceDefaultDataPath')) AS data_path,
                       CONVERT(nvarchar(260), SERVERPROPERTY('InstanceDefaultLogPath')) AS log_path,
                       CONVERT(nvarchar(260), SERVERPROPERTY('InstanceDefaultBackupPath')) AS backup_path,
                       CONVERT(nvarchar(260), SERVERPROPERTY('ErrorLogFileName')) AS error_log
                """, in: "master")
        }
        let row = AdminDataRows(result).all.first
        let fallback = style == .posix ? "/var/opt/mssql/data" : "C:\\Program Files\\Microsoft SQL Server\\MSSQL\\Backup"
        let data = row?.nonEmpty("data_path").map(SQLServerServerPath.trimmingTrailingSeparators) ?? (style == .posix ? "/var/opt/mssql/data" : "")
        let log = row?.nonEmpty("log_path").map(SQLServerServerPath.trimmingTrailingSeparators) ?? data
        var backup = row?.nonEmpty("backup_path").map(SQLServerServerPath.trimmingTrailingSeparators)
        if backup == nil, style == .windows {
            let registry = try? await session.query("""
                DECLARE @folder nvarchar(4000);
                EXEC master.dbo.xp_instance_regread N'HKEY_LOCAL_MACHINE', N'Software\\Microsoft\\MSSQLServer\\MSSQLServer', N'BackupDirectory', @folder OUTPUT;
                SELECT @folder AS backup_path;
                """, in: "master")
            backup = registry.flatMap { AdminDataRows($0).all.first?.nonEmpty("backup_path") }.map(SQLServerServerPath.trimmingTrailingSeparators)
        }
        let errorLog = row?.nonEmpty("error_log").map(SQLServerServerPath.folder(of:))
        return SQLServerServerFolders(style: style, data: data, log: log, backup: backup ?? (style == .posix ? data : fallback), backupIsAssumed: backup == nil,
                                      errorLog: errorLog)
    }

    /// The files and folders in `folder`, folders first, then files, each in name order. Sizes and dates come from
    /// `sys.dm_os_enumerate_filesystem`, which reads everything below a folder; when that’s too much to read in a few
    /// seconds, only names are listed (`xp_dirtree`) and `detailsLeftOut` says so. A login that may do neither gets a
    /// sentence that says to type the path.
    public static func list(_ folder: String, session: any SQLServerSession) async throws -> SQLServerServerFolderListing {
        if let reason = unavailableReason(server: session.server) { throw SQLServerToolsError(.unavailable, reason) }
        let style = SQLServerPathStyle(server: session.server)
        if let problem = SQLServerServerPath.problem(folder, style: style) { throw SQLServerToolsError(.invalid, problem) }
        let folder = SQLServerServerPath.trimmingTrailingSeparators(folder)
        let clock = SQLServerServerClock(now: Date(), utcOffsetSeconds: 0)
        do {
            let options = RelationalExecuteOptions(timeout: .seconds(5))
            let result = try await session.execute(detailedListSQL(folder), parameters: [], in: "master", options: options).last ?? RelationalResult()
            let rows = AdminDataRows(result).all
            let level0 = rows.filter { ($0.int("level") ?? 0) == 0 }
            if !(rows.count >= detailLimit && level0.count == rows.count) {
                let serverClock = try? await SQLServerServerClock.read(session: session)
                let entries = level0.map { row in
                    SQLServerServerFileEntry(name: row.string("file_or_directory_name"), path: row.string("full_filesystem_path"),
                                             isDirectory: row.flag("is_directory"), size: row.flag("is_directory") ? nil : row.int64("size_in_bytes"),
                                             modified: row.text("last_write_time").flatMap((serverClock ?? clock).date(fromServerTime:)),
                                             isReadOnly: row.flag("is_read_only"), isHidden: row.flag("is_hidden"))
                }
                if entries.isEmpty { try await requireFolder(folder, session: session) }
                return SQLServerServerFolderListing(folder: folder, entries: sorted(entries))
            }
        } catch let error as any RelationalServerError where error.isTimeout {
            // Too much below the folder: names only, below.
        } catch let error as any RelationalServerError where AdminDataFailure.missingNumbers.contains(error.serverMessage.number ?? 0)
                    || AdminDataFailure.permissionNumbers.contains(error.serverMessage.number ?? 0) {
            // The view isn’t there, or the login may not use it: try the procedure.
        } catch let error as any RelationalServerError {
            throw SQLServerToolsError(.failed, "The server couldn’t list “\(folder)”: \(error.serverMessage.message)", serverMessage: error.serverMessage)
        }
        let result: RelationalResult
        do {
            // A procedure’s argument takes no expression, so a folder one literal can’t hold goes in a variable.
            var variables = TSQLVariables()
            let target = variables.text(folder)
            result = try await session.query(variables.statement("EXEC master.sys.xp_dirtree \(target), 1, 1;"), in: "master")
        } catch let error as any RelationalServerError where !error.isTimeout {
            throw SQLServerToolsError(.notPermitted, "Your login can’t browse the server’s folders (that usually takes a sysadmin), so type the path "
                                      + "on the server instead.", serverMessage: error.serverMessage)
        }
        let entries = AdminDataRows(result).all.map { row in
            let name = row.string("subdirectory")
            return SQLServerServerFileEntry(name: name, path: SQLServerServerPath.join(folder, name, style: style), isDirectory: !row.flag("file"))
        }
        if entries.isEmpty { try await requireFolder(folder, session: session) }
        return SQLServerServerFolderListing(folder: folder, entries: sorted(entries), detailsLeftOut: true)
    }

    /// Throws a sentence when `folder` isn’t a folder on the server (an empty listing can mean either).
    static func requireFolder(_ folder: String, session: any SQLServerSession) async throws {
        guard let found = try? await check(folder, session: session), !found.isDirectory else { return }
        throw SQLServerToolsError(.notFound, found.isFile ? "“\(folder)” is a file, not a folder." : "There’s no folder “\(folder)” on the server.")
    }

    /// Whether a file or folder is at `path` on the server, and whether its folder is (`sys.dm_os_file_exists`, else
    /// `xp_fileexist`).
    public static func check(_ path: String, session: any SQLServerSession) async throws -> SQLServerPathCheck {
        if let reason = unavailableReason(server: session.server) { throw SQLServerToolsError(.unavailable, reason) }
        if let problem = SQLServerServerPath.problem(path, style: SQLServerPathStyle(server: session.server)) { throw SQLServerToolsError(.invalid, problem) }
        // The path is a procedure’s argument below, which takes no expression, so a path one literal can’t hold goes in a
        // variable, which the function takes too.
        var variables = TSQLVariables()
        let target = variables.text(path.trimmingCharacters(in: .whitespaces))
        let fileExists = variables.statement("EXEC master.dbo.xp_fileexist \(target);")
        do {
            let result = try await session.query(variables.statement("""
                SELECT \(AdminDataSQL.flag("file_exists")) AS file_exists, \(AdminDataSQL.flag("file_is_a_directory")) AS is_directory,
                       \(AdminDataSQL.flag("parent_directory_exists")) AS parent_exists
                FROM sys.dm_os_file_exists(\(target))
                """), in: "master")
            if let row = AdminDataRows(result).all.first { return check(row, fileColumn: "file_exists", directoryColumn: "is_directory", parentColumn: "parent_exists") }
        } catch let error as any RelationalServerError where !error.isTimeout {
            // Fall back to the procedure below.
        }
        let result = try await AdminDataFailure.explaining("check paths on the server", permission: "a sysadmin") {
            try await session.query(fileExists, in: "master")
        }
        guard let row = AdminDataRows(result).all.first else { throw SQLServerToolsError(.failed, "The server didn’t say whether “\(path)” is there.") }
        return check(row, fileColumn: "File Exists", directoryColumn: "File is a Directory", parentColumn: "Parent Directory Exists")
    }

    /// The server’s fixed drives (Windows) or root file system (Linux) with their free space
    /// (`sys.dm_os_enumerate_fixed_drives`).
    public static func drives(session: any SQLServerSession) async throws -> [SQLServerServerDrive] {
        if let reason = unavailableReason(server: session.server) { throw SQLServerToolsError(.unavailable, reason) }
        let result = try await AdminDataFailure.explaining("read the server’s drives", permission: "allowed VIEW SERVER STATE") {
            try await session.query("SELECT fixed_drive_path, CONVERT(varchar(30), free_space_in_bytes) AS free_space_in_bytes FROM sys.dm_os_enumerate_fixed_drives",
                                    in: "master")
        }
        return AdminDataRows(result).all.map { SQLServerServerDrive(path: $0.string("fixed_drive_path"), freeBytes: $0.int64("free_space_in_bytes")) }
            .sorted { $0.path < $1.path }
    }

    // MARK: Pieces

    /// How many rows a detailed listing reads at most: the folder’s own entries come first, so a listing that reaches
    /// this many rows of them alone may be cut.
    static let detailLimit = 2000

    static func detailedListSQL(_ folder: String) -> String {
        """
        SELECT TOP (\(detailLimit)) file_or_directory_name, full_filesystem_path, level, \(AdminDataSQL.flag("is_directory")) AS is_directory,
               \(AdminDataSQL.flag("is_read_only")) AS is_read_only, \(AdminDataSQL.flag("is_hidden")) AS is_hidden,
               CONVERT(varchar(30), size_in_bytes) AS size_in_bytes, \(AdminDataSQL.localTime("last_write_time")) AS last_write_time
        FROM sys.dm_os_enumerate_filesystem(\(AdminDataSQL.literal(folder)), N'*')
        """
    }

    static func sorted(_ entries: [SQLServerServerFileEntry]) -> [SQLServerServerFileEntry] {
        entries.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    static func check(_ row: AdminDataRow, fileColumn: String, directoryColumn: String, parentColumn: String) -> SQLServerPathCheck {
        let isDirectory = row.flag(directoryColumn)
        return SQLServerPathCheck(isFile: row.flag(fileColumn) && !isDirectory, isDirectory: isDirectory, parentExists: row.flag(parentColumn))
    }
}
