import Foundation

// MARK: Files and filegroups

/// How a database file grows when it fills.
public enum SQLServerFileGrowth: Hashable, Sendable, Codable {
    /// It doesn’t grow.
    case none
    case megabytes(Double)
    case percent(Int)

    /// T-SQL’s value: `64MB`, `10%`, `0`.
    var sql: String {
        switch self {
        case .none: "0"
        case .megabytes(let megabytes): SQLServerServerAdmin.decimal(megabytes) + "MB"
        case .percent(let percent): "\(percent)%"
        }
    }
}

/// How large a database file may grow.
public enum SQLServerFileMaxSize: Hashable, Sendable, Codable {
    case unlimited
    case megabytes(Double)

    var sql: String {
        switch self {
        case .unlimited: "UNLIMITED"
        case .megabytes(let megabytes): SQLServerServerAdmin.decimal(megabytes) + "MB"
        }
    }
}

/// A database file as the Files page shows it.
public struct SQLServerFileProperties: Hashable, Sendable, Identifiable {
    public var fileID: Int
    public var logicalName: String
    /// “ROWS”, “LOG”, “FILESTREAM”, “FULLTEXT”.
    public var kind: String
    /// Its filegroup; nil for log files.
    public var filegroup: String?
    /// Its path on the server.
    public var path: String
    public var sizeMB: Double
    /// Megabytes in use; nil when the server can’t say (FILESTREAM containers).
    public var usedMB: Double?
    public var growth: SQLServerFileGrowth
    public var maxSize: SQLServerFileMaxSize
    /// “ONLINE”, “OFFLINE”…
    public var state: String
    public var isReadOnly: Bool

    public var id: Int { fileID }

    /// A log file.
    public var isLog: Bool { kind == "LOG" }

    public init(fileID: Int, logicalName: String, kind: String = "ROWS", filegroup: String? = "PRIMARY", path: String = "", sizeMB: Double = 8,
                usedMB: Double? = nil, growth: SQLServerFileGrowth = .megabytes(64), maxSize: SQLServerFileMaxSize = .unlimited, state: String = "ONLINE",
                isReadOnly: Bool = false) {
        self.fileID = fileID
        self.logicalName = logicalName
        self.kind = kind
        self.filegroup = filegroup
        self.path = path
        self.sizeMB = sizeMB
        self.usedMB = usedMB
        self.growth = growth
        self.maxSize = maxSize
        self.state = state
        self.isReadOnly = isReadOnly
    }
}

/// A filegroup as the Filegroups page shows it.
public struct SQLServerFilegroupProperties: Hashable, Sendable, Identifiable {
    /// What a filegroup holds.
    public enum Kind: String, Hashable, Sendable, Codable, CaseIterable {
        case rows = "ROWS_FILEGROUP"
        case fileStream = "FILESTREAM_DATA_FILEGROUP"
        case memoryOptimized = "MEMORY_OPTIMIZED_DATA_FILEGROUP"
    }

    public var filegroupID: Int
    public var name: String
    public var kind: Kind
    /// New tables and indexes go here unless they name another.
    public var isDefault: Bool
    public var isReadOnly: Bool
    /// When one file fills, every file in the filegroup grows together.
    public var autogrowsAllFiles: Bool
    public var fileCount: Int

    public var id: Int { filegroupID }

    public init(filegroupID: Int, name: String, kind: Kind = .rows, isDefault: Bool = false, isReadOnly: Bool = false, autogrowsAllFiles: Bool = false,
                fileCount: Int = 1) {
        self.filegroupID = filegroupID
        self.name = name
        self.kind = kind
        self.isDefault = isDefault
        self.isReadOnly = isReadOnly
        self.autogrowsAllFiles = autogrowsAllFiles
        self.fileCount = fileCount
    }
}

/// A database’s files and filegroups.
public struct SQLServerDatabaseStorage: Hashable, Sendable {
    public var files: [SQLServerFileProperties]
    public var filegroups: [SQLServerFilegroupProperties]

    public init(files: [SQLServerFileProperties] = [], filegroups: [SQLServerFilegroupProperties] = []) {
        self.files = files
        self.filegroups = filegroups
    }
}

/// A new database file.
public struct SQLServerFileDraft: Hashable, Sendable {
    public var logicalName: String
    /// Its path on the server; nil on Managed Instance, which places files itself.
    public var path: String?
    public var sizeMB: Double
    public var growth: SQLServerFileGrowth
    public var maxSize: SQLServerFileMaxSize
    /// Its filegroup (nil for PRIMARY); ignored for a log file.
    public var filegroup: String?
    public var isLog: Bool

    public init(logicalName: String, path: String? = nil, sizeMB: Double = 8, growth: SQLServerFileGrowth = .megabytes(64),
                maxSize: SQLServerFileMaxSize = .unlimited, filegroup: String? = nil, isLog: Bool = false) {
        self.logicalName = logicalName
        self.path = path
        self.sizeMB = sizeMB
        self.growth = growth
        self.maxSize = maxSize
        self.filegroup = filegroup
        self.isLog = isLog
    }
}

/// A change to a filegroup.
public enum SQLServerFilegroupChange: Hashable, Sendable {
    case makeDefault
    case readOnly
    case readWrite
    case autogrowAllFiles
    case autogrowSingleFile
    case rename(String)
}

// MARK: Reading and writing

/// Files and filegroups: read in the database itself, changed with ALTER DATABASE in `master`.
enum SQLServerFileStatements {
    typealias Admin = SQLServerServerAdmin

    static let storageQuery = """
        SELECT f.file_id, f.name, f.type_desc, fg.name AS filegroup_name, f.physical_name, CONVERT(bigint, f.size) AS size_pages,
               CONVERT(bigint, FILEPROPERTY(f.name, 'SpaceUsed')) AS used_pages, CONVERT(bigint, f.growth) AS growth, CONVERT(int, f.is_percent_growth) AS is_percent_growth,
               CONVERT(bigint, f.max_size) AS max_size, f.state_desc, CONVERT(int, f.is_read_only) AS is_read_only
        FROM sys.database_files AS f
        LEFT JOIN sys.filegroups AS fg ON fg.data_space_id = f.data_space_id
        ORDER BY f.type, f.file_id;
        SELECT fg.data_space_id, fg.name, fg.type_desc, CONVERT(int, fg.is_default) AS is_default, CONVERT(int, fg.is_read_only) AS is_read_only,
               CONVERT(int, fg.is_autogrow_all_files) AS is_autogrow_all_files,
               (SELECT COUNT(*) FROM sys.database_files AS f WHERE f.data_space_id = fg.data_space_id) AS file_count
        FROM sys.filegroups AS fg
        ORDER BY fg.data_space_id;
        """

    /// The largest log file `max_size` means “unlimited” too: 2 TB, in 8-KB pages.
    static let logLimitPages: Int64 = 268_435_456

    static func file(from row: Admin.Row) throws -> SQLServerFileProperties {
        let pages = row.int64("size_pages") ?? 0
        let growthValue = row.int64("growth") ?? 0
        let growth: SQLServerFileGrowth
        if growthValue == 0 {
            growth = .none
        } else if row.flag("is_percent_growth") {
            growth = .percent(Int(growthValue))
        } else {
            growth = .megabytes(Double(growthValue) / 128)
        }
        let maxPages = row.int64("max_size") ?? -1
        let maxSize: SQLServerFileMaxSize = maxPages < 0 || maxPages >= logLimitPages ? .unlimited : .megabytes(Double(maxPages) / 128)
        return SQLServerFileProperties(
            fileID: row.int("file_id") ?? 0, logicalName: try row.required("name"), kind: row.trimmed("type_desc") ?? "ROWS", filegroup: row.text("filegroup_name"),
            path: row.string("physical_name"), sizeMB: Double(pages) / 128, usedMB: row.int64("used_pages").map { Double($0) / 128 }, growth: growth,
            maxSize: maxSize, state: row.trimmed("state_desc") ?? "ONLINE", isReadOnly: row.flag("is_read_only"))
    }

    static func filegroup(from row: Admin.Row) throws -> SQLServerFilegroupProperties {
        SQLServerFilegroupProperties(
            filegroupID: row.int("data_space_id") ?? 0, name: try row.required("name"),
            kind: SQLServerFilegroupProperties.Kind(rawValue: row.trimmed("type_desc") ?? "") ?? .rows, isDefault: row.flag("is_default"),
            isReadOnly: row.flag("is_read_only"), autogrowsAllFiles: row.flag("is_autogrow_all_files"), fileCount: row.int("file_count") ?? 0)
    }

    static func unavailableReason(server: SQLServerServerInfo) -> String? {
        server.isAzureSQLDatabase ? "Azure SQL Database manages its databases’ files itself; a database’s size is set by its service objective." : nil
    }

    /// `ALTER DATABASE … MODIFY FILE` with what changed: a file can grow here but not shrink (shrinking is a database
    /// task), and Managed Instance can’t rename files.
    static func modifyProblems(_ file: SQLServerFileProperties, sizeMB: Double?, newName: String?, server: SQLServerServerInfo) -> [String] {
        var problems: [String] = []
        if let reason = unavailableReason(server: server) { return [reason] }
        if let sizeMB, sizeMB < file.sizeMB { problems.append("A file can’t be made smaller here; shrinking it is a database task.") }
        if let newName, newName != file.logicalName {
            if newName.trimmingCharacters(in: .whitespaces).isEmpty { problems.append("Enter the file’s new logical name.") }
            if server.isManagedInstance { problems.append("Azure SQL Managed Instance can’t rename database files.") }
            problems += quotedOnlyProblems(logicalName: nil, newName: newName, path: nil)
        }
        return quotedOnlyProblems(logicalName: file.logicalName, newName: nil, path: nil) + problems
    }

    /// What a file’s spec takes only as quoted text (its logical name, new name and path) that a literal can’t hold in
    /// one piece, each in a sentence.
    static func quotedOnlyProblems(logicalName: String?, newName: String?, path: String?) -> [String] {
        [logicalName.flatMap { TSQLText.quotedOnlyProblem($0, "The logical name “\($0)”", takes: "a file’s logical name") },
         newName.flatMap { TSQLText.quotedOnlyProblem($0, "The new logical name", takes: "a file’s logical name") },
         path.flatMap { TSQLText.quotedOnlyProblem($0, "The path", takes: "a database file’s path") }].compactMap { $0 }
    }

    static func modify(database: String, file: SQLServerFileProperties, sizeMB: Double?, growth: SQLServerFileGrowth?, maxSize: SQLServerFileMaxSize?,
                       newName: String?) -> SQLServerAdminChange {
        var options = ["NAME = " + Admin.literal(file.logicalName)]
        if let sizeMB, sizeMB != file.sizeMB { options.append("SIZE = " + Admin.decimal(sizeMB) + "MB") }
        if let growth, growth != file.growth { options.append("FILEGROWTH = " + growth.sql) }
        if let maxSize, maxSize != file.maxSize { options.append("MAXSIZE = " + maxSize.sql) }
        if let newName, newName != file.logicalName { options.append("NEWNAME = " + Admin.literal(newName)) }
        guard options.count > 1 else { return SQLServerAdminChange(database: "master") }
        return SQLServerAdminChange(batches: ["ALTER DATABASE \(Admin.quote(database)) MODIFY FILE (" + options.joined(separator: ", ") + ")"], database: "master")
    }

    static func add(database: String, draft: SQLServerFileDraft, server: SQLServerServerInfo) -> SQLServerAdminChange {
        var options = ["NAME = " + Admin.literal(draft.logicalName)]
        if let path = draft.path, !path.isEmpty, !server.isManagedInstance { options.append("FILENAME = " + Admin.literal(path)) }
        options.append("SIZE = " + Admin.decimal(max(draft.sizeMB, 1)) + "MB")
        options.append("FILEGROWTH = " + draft.growth.sql)
        options.append("MAXSIZE = " + draft.maxSize.sql)
        let spec = "(" + options.joined(separator: ", ") + ")"
        let statement: String
        if draft.isLog {
            statement = "ALTER DATABASE \(Admin.quote(database)) ADD LOG FILE \(spec)"
        } else {
            statement = "ALTER DATABASE \(Admin.quote(database)) ADD FILE \(spec)" + (draft.filegroup.flatMap { $0.isEmpty ? nil : " TO FILEGROUP " + Admin.quote($0) } ?? "")
        }
        return SQLServerAdminChange(batches: [statement], database: "master")
    }

    static func remove(database: String, file: SQLServerFileProperties) -> SQLServerAdminChange {
        SQLServerAdminChange(batches: ["ALTER DATABASE \(Admin.quote(database)) REMOVE FILE \(Admin.quote(file.logicalName))"], database: "master",
                             notes: ["A file can only be removed when it’s empty: shrinking it with EMPTYFILE moves its data to the filegroup’s other files first."])
    }

    static func addFilegroup(database: String, name: String, kind: SQLServerFilegroupProperties.Kind) -> SQLServerAdminChange {
        let contains: String
        switch kind {
        case .rows: contains = ""
        case .fileStream: contains = " CONTAINS FILESTREAM"
        case .memoryOptimized: contains = " CONTAINS MEMORY_OPTIMIZED_DATA"
        }
        return SQLServerAdminChange(batches: ["ALTER DATABASE \(Admin.quote(database)) ADD FILEGROUP \(Admin.quote(name))\(contains)"], database: "master",
                                    notes: ["A new filegroup holds nothing until a file is added to it."])
    }

    static func modifyFilegroup(database: String, name: String, change: SQLServerFilegroupChange) -> SQLServerAdminChange {
        let action: String
        var notes: [String] = []
        switch change {
        case .makeDefault: action = "DEFAULT"
        case .readOnly:
            action = "READ_ONLY"
            notes.append("Making a filegroup read-only needs the database to itself.")
        case .readWrite:
            action = "READ_WRITE"
            notes.append("Making a filegroup writable needs the database to itself.")
        case .autogrowAllFiles: action = "AUTOGROW_ALL_FILES"
        case .autogrowSingleFile: action = "AUTOGROW_SINGLE_FILE"
        case .rename(let newName): action = "NAME = " + Admin.quote(newName)
        }
        return SQLServerAdminChange(batches: ["ALTER DATABASE \(Admin.quote(database)) MODIFY FILEGROUP \(Admin.quote(name)) \(action)"], database: "master",
                                    notes: notes)
    }

    static func removeFilegroup(database: String, name: String) -> SQLServerAdminChange {
        SQLServerAdminChange(batches: ["ALTER DATABASE \(Admin.quote(database)) REMOVE FILEGROUP \(Admin.quote(name))"], database: "master",
                             notes: ["A filegroup can only be removed when it has no files."])
    }
}

/// A database’s settings: its properties and options, scoped configurations, change tracking, owner, and its files and
/// filegroups. Reads run in the database (or where `sys.databases` lives); changes come back as `SQLServerAdminChange`s
/// that run in `master` (in the database itself on Azure SQL Database).
public enum SQLServerDatabaseSettings {
    typealias Admin = SQLServerServerAdmin

    // MARK: Properties and options

    /// The database’s General page and every option, with the values each takes on this server and why one can’t
    /// change. Size, free space and users are read in the database itself and are nil when it can’t be opened (offline,
    /// or no access).
    public static func properties(of database: String, session: any SQLServerSession) async throws -> SQLServerDatabaseProperties {
        let rows = try await Admin.rows(SQLServerDatabasePropertyStatements.propertiesQuery(database: database, server: session.server),
                                        in: Admin.serverDatabase(session), session: session)
        guard let row = rows.first else { throw DatabaseError.configuration(message: "The server has no database named \(database), or this login can’t see it.") }
        var properties = SQLServerDatabasePropertyStatements.properties(from: row, server: session.server)
        if properties.state == "ONLINE", let space = try? await Admin.rows(SQLServerDatabasePropertyStatements.spaceQuery, in: database, session: session).first {
            properties.sizeMB = space.double("size_mb")
            properties.spaceAvailableMB = space.double("free_mb")
            properties.userCount = space.int("user_count")
        }
        return properties
    }

    /// The compatibility levels this server takes, oldest first.
    public static func compatibilityLevels(server: SQLServerServerInfo) -> [Int] {
        SQLServerDatabasePropertyStatements.compatibilityLevels(server: server)
    }

    /// What’s wrong with option changes, each in a sentence: an option this server or database doesn’t have, a value
    /// it doesn’t take. `containment` is the database’s now (a change to it counts).
    public static func optionProblems(_ changes: [SQLServerDatabaseOption: String], containment: String, server: SQLServerServerInfo) -> [String] {
        SQLServerDatabasePropertyStatements.problems(changes, server: server, containment: containment)
    }

    /// One ALTER DATABASE per option that changes from `current` (all of them without it), each a batch of its own,
    /// containment first. Options that need the database to themselves (read committed snapshot, Service Broker,
    /// read-only, restricted access, collation) take `termination`; without one they wait until everyone else leaves,
    /// and the notes say which happens.
    public static func alterOptions(of database: String, from current: SQLServerDatabaseProperties? = nil, changes: [SQLServerDatabaseOption: String],
                                    termination: SQLServerTermination? = nil, server: SQLServerServerInfo) -> SQLServerAdminChange {
        SQLServerDatabasePropertyStatements.change(database: database, from: current, to: changes, termination: termination, server: server)
    }

    /// ALTER AUTHORIZATION that gives the database to another login.
    public static func setOwner(of database: String, to login: String, server: SQLServerServerInfo) -> SQLServerAdminChange {
        SQLServerDatabasePropertyStatements.setOwner(database: database, login: login, server: server)
    }

    // MARK: Scoped configurations

    /// The database’s scoped configurations, read in the database.
    public static func scopedConfigurations(in database: String, session: any SQLServerSession) async throws -> [SQLServerScopedConfiguration] {
        let rows = try await Admin.rows(SQLServerDatabasePropertyStatements.scopedConfigurationsQuery, in: database, session: session)
        return try rows.map(SQLServerDatabasePropertyStatements.scopedConfiguration(from:))
    }

    /// What’s wrong with a scoped configuration’s name or value (T-SQL takes words and numbers there), or nil.
    public static func scopedConfigurationProblem(name: String, value: String) -> String? {
        guard SQLServerDatabasePropertyStatements.isKeyword(name) else { return "A scoped configuration’s name is one word, such as MAXDOP." }
        guard SQLServerDatabasePropertyStatements.isKeyword(value) else { return "A scoped configuration’s value is a number or one word, such as ON, OFF or PRIMARY." }
        return nil
    }

    /// `ALTER DATABASE SCOPED CONFIGURATION [FOR SECONDARY] SET <name> = <value>`, in the database.
    public static func setScopedConfiguration(named name: String, to value: String, forSecondary: Bool = false, in database: String) -> SQLServerAdminChange {
        SQLServerDatabasePropertyStatements.setScopedConfiguration(name, value: value, forSecondary: forSecondary, in: database)
    }

    // MARK: Change tracking

    /// Whether change tracking is on, and its retention and cleanup.
    public static func changeTracking(of database: String, session: any SQLServerSession) async throws -> SQLServerChangeTracking {
        let rows = try await Admin.rows(SQLServerDatabasePropertyStatements.changeTrackingQuery(database: database),
                                        in: session.server.isAzureSQLDatabase ? database : session.defaultDatabase, session: session)
        return SQLServerDatabasePropertyStatements.changeTracking(from: rows.first)
    }

    /// Turns change tracking on (with retention and cleanup), changes them, or turns it off (which needs every table’s
    /// tracking off first; the note says so).
    public static func changeTrackingChange(of database: String, from old: SQLServerChangeTracking, to new: SQLServerChangeTracking,
                                            server: SQLServerServerInfo) -> SQLServerAdminChange {
        SQLServerDatabasePropertyStatements.changeTrackingChange(database: database, from: old, to: new, server: server)
    }

    // MARK: Files and filegroups

    /// Why files and filegroups can’t be managed here (Azure SQL Database manages them), or nil.
    public static func fileManagementUnavailableReason(server: SQLServerServerInfo) -> String? {
        SQLServerFileStatements.unavailableReason(server: server)
    }

    /// The database’s files (with their space used and autogrowth) and filegroups, read in the database.
    public static func storage(of database: String, session: any SQLServerSession) async throws -> SQLServerDatabaseStorage {
        let sets = try await Admin.resultSets(SQLServerFileStatements.storageQuery, in: database, session: session)
        return SQLServerDatabaseStorage(files: try (sets.first ?? []).map(SQLServerFileStatements.file(from:)),
                                        filegroups: try (sets.dropFirst().first ?? []).map(SQLServerFileStatements.filegroup(from:)))
    }

    /// What’s wrong with changing a file, each in a sentence: making it smaller, renaming it where that’s not allowed,
    /// or a name SQL Server can’t take (it takes them only as quoted text, which drops a backslash at the end of a line
    /// along with the line break and can’t hold a NUL).
    public static func fileProblems(_ file: SQLServerFileProperties, sizeMB: Double? = nil, newName: String? = nil, server: SQLServerServerInfo) -> [String] {
        SQLServerFileStatements.modifyProblems(file, sizeMB: sizeMB, newName: newName, server: server)
    }

    /// What’s wrong with a new file’s logical name and path, each in a sentence: SQL Server takes them only as quoted
    /// text, which drops a backslash at the end of a line along with the line break and can’t hold a NUL.
    public static func newFileProblems(logicalName: String, path: String?) -> [String] {
        SQLServerFileStatements.quotedOnlyProblems(logicalName: logicalName, newName: nil, path: path)
    }

    /// `ALTER DATABASE … MODIFY FILE` with only what changes: size, autogrowth, maximum size, logical name.
    public static func modifyFile(_ file: SQLServerFileProperties, in database: String, sizeMB: Double? = nil, growth: SQLServerFileGrowth? = nil,
                                  maxSize: SQLServerFileMaxSize? = nil, newName: String? = nil) -> SQLServerAdminChange {
        SQLServerFileStatements.modify(database: database, file: file, sizeMB: sizeMB, growth: growth, maxSize: maxSize, newName: newName)
    }

    /// `ALTER DATABASE … ADD FILE` (to a filegroup) or `ADD LOG FILE`. Managed Instance places files itself, so the
    /// path is left out there.
    public static func addFile(_ draft: SQLServerFileDraft, to database: String, server: SQLServerServerInfo) -> SQLServerAdminChange {
        SQLServerFileStatements.add(database: database, draft: draft, server: server)
    }

    /// `ALTER DATABASE … REMOVE FILE`, which needs the file empty; the note says how.
    public static func removeFile(_ file: SQLServerFileProperties, from database: String) -> SQLServerAdminChange {
        SQLServerFileStatements.remove(database: database, file: file)
    }

    public static func addFilegroup(named name: String, kind: SQLServerFilegroupProperties.Kind = .rows, to database: String) -> SQLServerAdminChange {
        SQLServerFileStatements.addFilegroup(database: database, name: name, kind: kind)
    }

    /// `ALTER DATABASE … MODIFY FILEGROUP`: the default, read-only or writable, how its files grow, its name.
    public static func modifyFilegroup(named name: String, in database: String, change: SQLServerFilegroupChange) -> SQLServerAdminChange {
        SQLServerFileStatements.modifyFilegroup(database: database, name: name, change: change)
    }

    public static func removeFilegroup(named name: String, from database: String) -> SQLServerAdminChange {
        SQLServerFileStatements.removeFilegroup(database: database, name: name)
    }
}
