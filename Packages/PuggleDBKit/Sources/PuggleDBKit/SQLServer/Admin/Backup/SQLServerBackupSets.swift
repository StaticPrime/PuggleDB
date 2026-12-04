import Foundation

// MARK: Log sequence numbers

/// A log sequence number, as SQL Server writes it: a decimal of up to 25 digits (numeric(25,0)), too big for a 64-bit
/// integer, compared by value.
public struct SQLServerLSN: Hashable, Sendable, Comparable, Codable, CustomStringConvertible {
    /// The digits, without leading zeros ("0" for zero).
    public let digits: String

    /// An LSN from its decimal text ("34000000012300001", "34000000012300001.0"); nil for anything else.
    public init?(_ text: String) {
        var text = text.trimmingCharacters(in: .whitespaces)
        if let dot = text.firstIndex(of: ".") {
            guard text[text.index(after: dot)...].allSatisfy({ $0 == "0" }) else { return nil }
            text = String(text[..<dot])
        }
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        let trimmed = text.drop { $0 == "0" }
        digits = trimmed.isEmpty ? "0" : String(trimmed)
    }

    public static func < (lhs: SQLServerLSN, rhs: SQLServerLSN) -> Bool {
        lhs.digits.count != rhs.digits.count ? lhs.digits.count < rhs.digits.count : lhs.digits < rhs.digits
    }

    /// The digits.
    public var description: String { digits }

    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let value = SQLServerLSN(text) else {
            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "“\(text)” isn’t an LSN."))
        }
        self = value
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(digits)
    }
}

// MARK: Backup sets

/// What a backup set holds, with msdb’s letters as raw values.
public enum SQLServerBackupSetType: String, Hashable, Sendable, Codable, CaseIterable {
    /// The whole database.
    case full = "D"
    /// The changes since the full backup it’s based on.
    case differential = "I"
    /// The transaction log since the last log backup.
    case log = "L"
    /// Some of the database’s files or filegroups.
    case file = "F"
    /// The changes to files or filegroups since their backup.
    case fileDifferential = "G"
    /// The read-write filegroups (a partial backup).
    case partial = "P"
    /// The changes to the read-write filegroups since their partial backup.
    case partialDifferential = "Q"

    /// The type from RESTORE HEADERONLY’s BackupType number (1 database, 2 log, 4 file, 5 differential database, 6
    /// differential file, 7 partial, 8 differential partial).
    public init?(headerType: Int) {
        switch headerType {
        case 1: self = .full
        case 2: self = .log
        case 4: self = .file
        case 5: self = .differential
        case 6: self = .fileDifferential
        case 7: self = .partial
        case 8: self = .partialDifferential
        default: return nil
        }
    }

    /// "Full", "Differential", "Log", "File", "File differential", "Partial", "Partial differential".
    public var displayName: String {
        switch self {
        case .full: "Full"
        case .differential: "Differential"
        case .log: "Log"
        case .file: "File"
        case .fileDifferential: "File differential"
        case .partial: "Partial"
        case .partialDifferential: "Partial differential"
        }
    }

    /// Whether it backs up the database’s data (everything but a log backup).
    public var holdsData: Bool { self != .log }
}

/// Where a backup was written: a file on the server, a URL (Azure Blob Storage, S3-compatible storage), or another kind
/// of device.
public struct SQLServerBackupDevice: Hashable, Sendable, Codable {
    /// The kind of device.
    public enum Kind: String, Hashable, Sendable, Codable, CaseIterable {
        /// A file on the server (DISK).
        case disk
        /// Azure Blob Storage or S3-compatible storage (URL).
        case url
        case tape
        /// A backup application’s virtual device, which PuggleDB can’t restore from.
        case virtualDevice
        /// A logical backup device the server names (sp_addumpdevice).
        case logical
        case other

        /// The kind from msdb’s or RESTORE HEADERONLY’s device type number.
        public init(deviceType: Int) {
            switch deviceType {
            case 2: self = .disk
            case 9: self = .url
            case 5: self = .tape
            case 7, 107: self = .virtualDevice
            case 102, 105: self = .logical
            default: self = .other
            }
        }
    }

    /// The kind of device.
    public var kind: Kind
    /// The file’s path on the server, or the URL.
    public var path: String
    /// Its place among the files a striped backup was written across, from 1.
    public var familySequence: Int

    public init(kind: Kind = .disk, path: String, familySequence: Int = 1) {
        self.kind = kind
        self.path = path
        self.familySequence = familySequence
    }

    /// A file path or a URL (https://…, s3://…), told apart by how it starts.
    public init(_ path: String) {
        let lower = path.lowercased()
        self.init(kind: lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("s3://") ? .url : .disk, path: path)
    }

    /// Whether PuggleDB can restore from it (a file or a URL).
    public var isRestorable: Bool { kind == .disk || kind == .url }

    /// `DISK = N'…'` or `URL = N'…'`; the path goes through a variable when one literal can’t hold it, as a device takes
    /// no expression.
    func sql(_ variables: inout TSQLVariables) -> String {
        (kind == .url ? "URL" : "DISK") + " = " + variables.text(path)
    }
}

/// One backup: a set in msdb’s history, or one RESTORE HEADERONLY found in backup files. Dates are the server’s local
/// times, read in its clock’s zone (see `SQLServerServerClock`).
public struct SQLServerBackupSet: Hashable, Sendable, Identifiable {
    /// "history:42" for a set in msdb’s history, or the first file’s path and the set’s position ("/b/shop.bak#2").
    public var id: String
    /// msdb’s backup_set_id; nil for a set read from files.
    public var historyID: Int?
    /// The database backed up.
    public var database: String
    /// The server that took it.
    public var serverName: String
    /// The machine the server ran on.
    public var machineName: String
    /// What it holds.
    public var type: SQLServerBackupSetType
    /// A copy-only backup, outside the usual sequence.
    public var isCopyOnly: Bool
    /// The backup set’s name.
    public var name: String?
    /// The backup set’s description.
    public var description: String?
    /// Its place in its files (FILE = n), from 1.
    public var position: Int
    /// Every file it was written across, in their order; all of them are needed to restore it.
    public var devices: [SQLServerBackupDevice]
    /// How many files its media set has: more than one is a striped backup.
    public var familyCount: Int
    /// The LSN of its first log record.
    public var firstLSN: SQLServerLSN?
    /// The LSN after the set’s last log record.
    public var lastLSN: SQLServerLSN?
    /// The LSN of the checkpoint it started from.
    public var checkpointLSN: SQLServerLSN?
    /// The LSN of the full backup the database had when this one was taken.
    public var databaseBackupLSN: SQLServerLSN?
    /// A differential backup’s base: the full backup’s checkpoint LSN.
    public var differentialBaseLSN: SQLServerLSN?
    /// A differential backup’s base: the full backup’s `backupSetGUID`.
    public var differentialBaseGUID: UUID?
    /// Its own GUID, which differential backups name as their base.
    public var backupSetGUID: UUID?
    /// The database’s family: the same for every backup of one database, different for a database of the same name
    /// that was made anew.
    public var familyGUID: UUID?
    /// The recovery fork at the set’s start: a restore that recovered to an earlier point starts a new fork.
    public var firstRecoveryForkGUID: UUID?
    /// The recovery fork at the set’s end.
    public var lastRecoveryForkGUID: UUID?
    /// Where its recovery fork began.
    public var forkPointLSN: SQLServerLSN?
    /// A log backup with bulk-logged changes, which can only be restored whole (no STOPAT inside it).
    public var hasBulkLoggedData: Bool
    /// The backup is marked damaged (it was taken with CONTINUE_AFTER_ERROR over errors).
    public var isDamaged: Bool
    /// Its pages were checksummed as they were written.
    public var hasChecksums: Bool
    /// A storage snapshot backup.
    public var isSnapshot: Bool
    /// "FULL", "BULK-LOGGED" or "SIMPLE": the database’s recovery model when it was backed up.
    public var recoveryModel: String?
    /// When it started, in the server’s time.
    public var started: Date?
    /// When it finished, in the server’s time.
    public var finished: Date?
    /// When it may be overwritten, in the server’s time; nil for any time.
    public var expires: Date?
    /// Bytes backed up, and bytes written when compressed.
    public var size: Int64?
    /// Bytes written, after compression.
    public var compressedSize: Int64?
    /// The login that took it.
    public var userName: String?
    /// Encrypted (restoring needs the certificate or key on this server).
    public var isEncrypted: Bool
    /// Azure SQL Database’s automatic backups: whether the backup is still kept for point-in-time restore. Nil in msdb’s
    /// history and in files.
    public var isInRetention: Bool?
    /// The database’s compatibility level when it was backed up.
    public var compatibilityLevel: Int?
    /// The SQL Server version that wrote it: "16.0.4325".
    public var softwareVersion: String?

    public init(id: String, historyID: Int? = nil, database: String, serverName: String = "", machineName: String = "", type: SQLServerBackupSetType,
                isCopyOnly: Bool = false, name: String? = nil, description: String? = nil, position: Int = 1, devices: [SQLServerBackupDevice] = [],
                familyCount: Int = 1, firstLSN: SQLServerLSN? = nil, lastLSN: SQLServerLSN? = nil, checkpointLSN: SQLServerLSN? = nil,
                databaseBackupLSN: SQLServerLSN? = nil, differentialBaseLSN: SQLServerLSN? = nil, differentialBaseGUID: UUID? = nil, backupSetGUID: UUID? = nil,
                familyGUID: UUID? = nil, firstRecoveryForkGUID: UUID? = nil, lastRecoveryForkGUID: UUID? = nil, forkPointLSN: SQLServerLSN? = nil,
                hasBulkLoggedData: Bool = false, isDamaged: Bool = false, hasChecksums: Bool = false, isSnapshot: Bool = false, recoveryModel: String? = nil,
                started: Date? = nil, finished: Date? = nil, expires: Date? = nil, size: Int64? = nil, compressedSize: Int64? = nil, userName: String? = nil,
                isEncrypted: Bool = false, isInRetention: Bool? = nil, compatibilityLevel: Int? = nil, softwareVersion: String? = nil) {
        self.id = id
        self.historyID = historyID
        self.database = database
        self.serverName = serverName
        self.machineName = machineName
        self.type = type
        self.isCopyOnly = isCopyOnly
        self.name = name
        self.description = description
        self.position = position
        self.devices = devices
        self.familyCount = familyCount
        self.firstLSN = firstLSN
        self.lastLSN = lastLSN
        self.checkpointLSN = checkpointLSN
        self.databaseBackupLSN = databaseBackupLSN
        self.differentialBaseLSN = differentialBaseLSN
        self.differentialBaseGUID = differentialBaseGUID
        self.backupSetGUID = backupSetGUID
        self.familyGUID = familyGUID
        self.firstRecoveryForkGUID = firstRecoveryForkGUID
        self.lastRecoveryForkGUID = lastRecoveryForkGUID
        self.forkPointLSN = forkPointLSN
        self.hasBulkLoggedData = hasBulkLoggedData
        self.isDamaged = isDamaged
        self.hasChecksums = hasChecksums
        self.isSnapshot = isSnapshot
        self.recoveryModel = recoveryModel
        self.started = started
        self.finished = finished
        self.expires = expires
        self.size = size
        self.compressedSize = compressedSize
        self.userName = userName
        self.isEncrypted = isEncrypted
        self.isInRetention = isInRetention
        self.compatibilityLevel = compatibilityLevel
        self.softwareVersion = softwareVersion
    }

    /// Whether every one of its files is known (a striped backup needs them all) and PuggleDB can restore from them.
    public var isRestorable: Bool {
        !devices.isEmpty && devices.count >= familyCount && devices.allSatisfy(\.isRestorable)
    }

    /// `FROM DISK = N'…', DISK = N'…'`, with the variables the paths need.
    func fromSQL(_ variables: inout TSQLVariables) -> String {
        "FROM " + devices.sorted { $0.familySequence < $1.familySequence }.map { $0.sql(&variables) }.joined(separator: ", ")
    }
}

/// A database file inside a backup, as RESTORE FILELISTONLY lists it: what a restore creates, and what WITH MOVE can put
/// elsewhere.
public struct SQLServerBackupFile: Hashable, Sendable, Identifiable {
    /// What a file holds.
    public enum Kind: String, Hashable, Sendable, Codable, CaseIterable {
        /// Data (D).
        case data = "D"
        /// The transaction log (L).
        case log = "L"
        /// A full-text catalog (F).
        case fullText = "F"
        /// A FILESTREAM or memory-optimized data container (S), a folder rather than a file.
        case container = "S"
    }

    /// The logical name, which WITH MOVE names.
    public var logicalName: String
    /// Where it was on the server that backed it up.
    public var physicalName: String
    /// What the file holds.
    public var kind: Kind
    /// Its filegroup; nil for the log.
    public var fileGroup: String?
    /// Bytes.
    public var size: Int64?
    /// Its file ID.
    public var fileID: Int?
    /// A read-only filegroup’s file.
    public var isReadOnly: Bool
    /// False for a file the backup doesn’t hold (a partial backup’s read-only filegroups).
    public var isPresent: Bool

    /// Its logical name.
    public var id: String { logicalName }

    public init(logicalName: String, physicalName: String, kind: Kind = .data, fileGroup: String? = nil, size: Int64? = nil, fileID: Int? = nil,
                isReadOnly: Bool = false, isPresent: Bool = true) {
        self.logicalName = logicalName
        self.physicalName = physicalName
        self.kind = kind
        self.fileGroup = fileGroup
        self.size = size
        self.fileID = fileID
        self.isReadOnly = isReadOnly
        self.isPresent = isPresent
    }
}

/// What reading backup files found: their backup sets, and a sentence for each file that couldn’t be used.
public struct SQLServerBackupFileReading: Hashable, Sendable {
    /// Every backup set in the files that could be read, oldest first.
    public var sets: [SQLServerBackupSet]
    /// "“shop_1.bak” is one of 3 files a backup was striped across: add the other 2 to restore from it."
    public var problems: [String]

    public init(sets: [SQLServerBackupSet] = [], problems: [String] = []) {
        self.sets = sets
        self.problems = problems
    }
}

/// A restore in msdb’s history.
public struct SQLServerRestoreHistoryEntry: Hashable, Sendable, Identifiable {
    /// What was restored, with msdb’s letters as raw values.
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        case database = "D"
        case file = "F"
        case fileGroup = "G"
        case differential = "I"
        case log = "L"
        /// RESTORE VERIFYONLY.
        case verifyOnly = "V"
    }

    /// msdb’s ID for the restore.
    public var id: Int
    /// When the restore ran, in the server’s time.
    public var date: Date?
    /// The database restored into.
    public var database: String
    /// The login that restored it.
    public var userName: String?
    /// What was restored.
    public var kind: Kind?
    /// It overwrote the database (WITH REPLACE).
    public var replaced: Bool
    /// It recovered the database (WITH RECOVERY).
    public var recovered: Bool
    /// The point it stopped at (STOPAT), when it did.
    public var stopAt: Date?
    /// The database the backup came from.
    public var sourceDatabase: String?
    /// The server the backup came from.
    public var sourceServer: String?
    /// What the backup held.
    public var backupType: SQLServerBackupSetType?
    /// When the backup finished, in the server’s time.
    public var backupFinished: Date?
    /// The files it read.
    public var devices: [String]

    public init(id: Int, date: Date? = nil, database: String, userName: String? = nil, kind: Kind? = nil, replaced: Bool = false, recovered: Bool = true,
                stopAt: Date? = nil, sourceDatabase: String? = nil, sourceServer: String? = nil, backupType: SQLServerBackupSetType? = nil,
                backupFinished: Date? = nil, devices: [String] = []) {
        self.id = id
        self.date = date
        self.database = database
        self.userName = userName
        self.kind = kind
        self.replaced = replaced
        self.recovered = recovered
        self.stopAt = stopAt
        self.sourceDatabase = sourceDatabase
        self.sourceServer = sourceServer
        self.backupType = backupType
        self.backupFinished = backupFinished
        self.devices = devices
    }
}

/// When each database was last backed up, for the database list’s badges.
public struct SQLServerLastBackups: Hashable, Sendable, Identifiable {
    /// The database.
    public var database: String
    /// When it was last backed up in full, in the server’s time.
    public var lastFull: Date?
    /// When it was last backed up differentially.
    public var lastDifferential: Date?
    /// When its log was last backed up.
    public var lastLog: Date?
    /// "FULL", "BULK_LOGGED" or "SIMPLE".
    public var recoveryModel: String?

    /// The database’s name.
    public var id: String { database }

    public init(database: String, lastFull: Date? = nil, lastDifferential: Date? = nil, lastLog: Date? = nil, recoveryModel: String? = nil) {
        self.database = database
        self.lastFull = lastFull
        self.lastDifferential = lastDifferential
        self.lastLog = lastLog
        self.recoveryModel = recoveryModel
    }
}

// MARK: Reading history and files

/// Backup and restore history (msdb, or on Azure SQL Database its automatic backups) and what backup files hold.
public enum SQLServerBackupHistory {
    /// The newest `limit` backups of `database`, newest first, each with every file it was written across. On Azure SQL
    /// Database these are its automatic backups (`sys.dm_database_backups`), which have no files to restore from here.
    public static func backups(of database: String, limit: Int = 500, clock: SQLServerServerClock? = nil,
                               session: any SQLServerSession) async throws -> [SQLServerBackupSet] {
        let clock = try await clockOrRead(clock, session: session)
        if session.server.isAzureSQLDatabase {
            let result = try await AdminDataFailure.explaining("read the database’s automatic backups", permission: "allowed VIEW DATABASE STATE") {
                try await session.query(azureBackupsSQL(database: database), in: session.defaultDatabase)
            }
            return azureBackups(AdminDataRows(result), database: database, clock: clock)
        }
        let result = try await AdminDataFailure.explaining("read the backup history in msdb", permission: "allowed to read msdb’s backup tables") {
            try await session.query(historySQL(database: database, limit: limit), in: "msdb")
        }
        return historySets(AdminDataRows(result), clock: clock)
    }

    /// The newest `limit` restores, newest first; of one database when it’s named.
    public static func restores(of database: String? = nil, limit: Int = 200, clock: SQLServerServerClock? = nil,
                                session: any SQLServerSession) async throws -> [SQLServerRestoreHistoryEntry] {
        if let reason = SQLServerBackup.unavailableReason(server: session.server) { throw SQLServerToolsError(.unavailable, reason) }
        let clock = try await clockOrRead(clock, session: session)
        let result = try await AdminDataFailure.explaining("read the restore history in msdb") {
            try await session.query(restoresSQL(database: database, limit: limit), in: "msdb")
        }
        var entries: [Int: SQLServerRestoreHistoryEntry] = [:]
        var order: [Int] = []
        for row in AdminDataRows(result).all {
            guard let id = row.int("restore_history_id") else { continue }
            if var entry = entries[id] {
                if let device = row.nonEmpty("physical_device_name") { entry.devices.append(device) }
                entries[id] = entry
                continue
            }
            order.append(id)
            entries[id] = SQLServerRestoreHistoryEntry(
                id: id, date: row.text("restore_date").flatMap(clock.date(fromServerTime:)), database: row.string("destination_database_name"),
                userName: row.nonEmpty("user_name"), kind: row.text("restore_type").flatMap { SQLServerRestoreHistoryEntry.Kind(rawValue: $0.uppercased()) },
                replaced: row.flag("replace"), recovered: row.flag("recovery", otherwise: true), stopAt: row.text("stop_at").flatMap(clock.date(fromServerTime:)),
                sourceDatabase: row.nonEmpty("source_database"), sourceServer: row.nonEmpty("source_server"),
                backupType: row.text("backup_type").flatMap { SQLServerBackupSetType(rawValue: $0.uppercased()) },
                backupFinished: row.text("backup_finish_date").flatMap(clock.date(fromServerTime:)),
                devices: row.nonEmpty("physical_device_name").map { [$0] } ?? [])
        }
        return order.compactMap { entries[$0] }
    }

    /// When every database was last backed up in full, differentially and its log, with its recovery model, in name
    /// order. On Azure SQL Database, from its automatic backups.
    public static func lastBackups(clock: SQLServerServerClock? = nil, session: any SQLServerSession) async throws -> [SQLServerLastBackups] {
        let clock = try await clockOrRead(clock, session: session)
        let azure = session.server.isAzureSQLDatabase
        let sql = azure ? """
            SELECT DB_NAME() AS name, CONVERT(nvarchar(60), DATABASEPROPERTYEX(DB_NAME(), 'Recovery')) AS recovery_model,
                   \(AdminDataSQL.localTime("MAX(CASE WHEN backup_type = 'D' THEN backup_finish_date END)")) AS last_full,
                   \(AdminDataSQL.localTime("MAX(CASE WHEN backup_type = 'I' THEN backup_finish_date END)")) AS last_diff,
                   \(AdminDataSQL.localTime("MAX(CASE WHEN backup_type = 'L' THEN backup_finish_date END)")) AS last_log
            FROM sys.dm_database_backups
            """ : """
            SELECT d.name, d.recovery_model_desc AS recovery_model,
                   \(AdminDataSQL.localTime("MAX(CASE WHEN bs.type = 'D' THEN bs.backup_finish_date END)")) AS last_full,
                   \(AdminDataSQL.localTime("MAX(CASE WHEN bs.type = 'I' THEN bs.backup_finish_date END)")) AS last_diff,
                   \(AdminDataSQL.localTime("MAX(CASE WHEN bs.type = 'L' THEN bs.backup_finish_date END)")) AS last_log
            FROM sys.databases AS d
            LEFT JOIN msdb.dbo.backupset AS bs ON bs.database_name = d.name AND bs.is_copy_only = 0
            WHERE d.name <> N'tempdb'
            GROUP BY d.name, d.recovery_model_desc
            ORDER BY d.name
            """
        let result = try await AdminDataFailure.explaining("read when the databases were last backed up") {
            try await session.query(sql, in: azure ? session.defaultDatabase : "master")
        }
        return AdminDataRows(result).all.map { row in
            SQLServerLastBackups(database: row.string("name"), lastFull: row.text("last_full").flatMap(clock.date(fromServerTime:)),
                                 lastDifferential: row.text("last_diff").flatMap(clock.date(fromServerTime:)),
                                 lastLog: row.text("last_log").flatMap(clock.date(fromServerTime:)), recoveryModel: row.nonEmpty("recovery_model"))
        }
    }

    /// `EXEC msdb.dbo.sp_delete_backuphistory`: forgets backups and restores older than `date` (in the server’s time) from
    /// msdb. The backup files stay where they are.
    public static func deleteHistorySQL(olderThan date: Date, clock: SQLServerServerClock) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_delete_backuphistory", [("oldest_date", .text(clock.serverTime(date)))])
    }

    /// `EXEC msdb.dbo.sp_delete_database_backuphistory`: forgets every backup and restore of one database from msdb.
    public static func deleteHistorySQL(of database: String) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_delete_database_backuphistory", [("database_name", .text(database))])
    }

    // MARK: Backup files

    /// What backup files on the server hold (RESTORE LABELONLY, then HEADERONLY over each media set’s files together).
    /// A file that can’t be read, and a striped backup with files missing, get a sentence in `problems` and are left
    /// out; the rest are read.
    public static func read(_ devices: [SQLServerBackupDevice], clock: SQLServerServerClock? = nil,
                            session: any SQLServerSession) async throws -> SQLServerBackupFileReading {
        if let reason = SQLServerBackup.unavailableReason(server: session.server) { throw SQLServerToolsError(.unavailable, reason) }
        let clock = try await clockOrRead(clock, session: session)
        let database = AdminDataSQL.serverDatabase(session)
        var reading = SQLServerBackupFileReading()
        // One media set’s files, in family order.
        var mediaSets: [(id: String, count: Int, devices: [SQLServerBackupDevice])] = []
        for device in devices {
            let name = SQLServerServerPath.lastComponent(device.path)
            let label: AdminDataRow?
            do {
                var variables = TSQLVariables()
                let sql = "RESTORE LABELONLY FROM " + device.sql(&variables)
                label = AdminDataRows(try await session.query(variables.statement(sql), in: database)).all.first
            } catch let error as any RelationalServerError where !error.isTimeout {
                reading.problems.append("“\(name)” can’t be read as a backup: \(error.serverMessage.message)")
                continue
            }
            guard let label else {
                reading.problems.append("“\(name)” can’t be read as a backup: the server didn’t describe it.")
                continue
            }
            let mediaID = label.text("MediaSetId")?.uppercased() ?? device.path
            let count = max(label.int("FamilyCount") ?? 1, 1)
            var placed = device
            placed.familySequence = label.int("FamilySequenceNumber") ?? 1
            if let index = mediaSets.firstIndex(where: { $0.id == mediaID }) {
                if !mediaSets[index].devices.contains(where: { $0.familySequence == placed.familySequence }) { mediaSets[index].devices.append(placed) }
            } else {
                mediaSets.append((mediaID, count, [placed]))
            }
        }
        for media in mediaSets {
            let files = media.devices.sorted { $0.familySequence < $1.familySequence }
            guard files.count >= media.count else {
                let missing = media.count - files.count
                let names = AdminDataText.list(files.map { "“" + SQLServerServerPath.lastComponent($0.path) + "”" })
                reading.problems.append("\(names) \(files.count == 1 ? "is one" : "are \(files.count)") of \(media.count) files a backup was striped across: "
                                        + "add the other \(missing == 1 ? "one" : String(missing)) to restore from it.")
                continue
            }
            var variables = TSQLVariables()
            let from = "FROM " + files.map { $0.sql(&variables) }.joined(separator: ", ")
            do {
                let result = try await session.query(variables.statement("RESTORE HEADERONLY \(from)"), in: database)
                reading.sets += headerSets(AdminDataRows(result), devices: files, familyCount: media.count, clock: clock)
            } catch let error as any RelationalServerError where !error.isTimeout {
                let names = AdminDataText.list(files.map { "“" + SQLServerServerPath.lastComponent($0.path) + "”" })
                reading.problems.append("\(names) can’t be read as a backup: \(error.serverMessage.message)")
            }
        }
        reading.sets.sort { ($0.finished ?? .distantPast, $0.position) < ($1.finished ?? .distantPast, $1.position) }
        return reading
    }

    /// The database files a backup set holds (RESTORE FILELISTONLY), in file ID order.
    public static func files(of set: SQLServerBackupSet, session: any SQLServerSession) async throws -> [SQLServerBackupFile] {
        if let reason = SQLServerBackup.unavailableReason(server: session.server) { throw SQLServerToolsError(.unavailable, reason) }
        guard set.isRestorable else { throw SQLServerToolsError(.invalid, "The backup’s files aren’t all known, so what it holds can’t be read.") }
        let withFile = session.server.isManagedInstance ? "" : " WITH FILE = \(set.position)"
        var variables = TSQLVariables()
        let from = set.fromSQL(&variables)
        let sql = variables.statement("RESTORE FILELISTONLY \(from)\(withFile)")
        let result = try await AdminDataFailure.explaining("read the files in the backup") {
            try await session.query(sql, in: AdminDataSQL.serverDatabase(session))
        }
        return fileList(AdminDataRows(result))
    }

    // MARK: SQL and rows

    static func historySQL(database: String, limit: Int) -> String {
        """
        SELECT bs.backup_set_id, bs.database_name, bs.server_name, bs.machine_name, bs.type, \(AdminDataSQL.flag("bs.is_copy_only")) AS is_copy_only,
               bs.name, bs.description, bs.position, bs.user_name, bs.recovery_model, bs.compatibility_level,
               CONVERT(varchar(40), bs.first_lsn) AS first_lsn, CONVERT(varchar(40), bs.last_lsn) AS last_lsn,
               CONVERT(varchar(40), bs.checkpoint_lsn) AS checkpoint_lsn, CONVERT(varchar(40), bs.database_backup_lsn) AS database_backup_lsn,
               CONVERT(varchar(40), bs.differential_base_lsn) AS differential_base_lsn, CONVERT(varchar(40), bs.fork_point_lsn) AS fork_point_lsn,
               \(AdminDataSQL.guid("bs.differential_base_guid")) AS differential_base_guid, \(AdminDataSQL.guid("bs.backup_set_uuid")) AS backup_set_uuid,
               \(AdminDataSQL.guid("bs.family_guid")) AS family_guid, \(AdminDataSQL.guid("bs.first_recovery_fork_guid")) AS first_recovery_fork_guid,
               \(AdminDataSQL.guid("bs.last_recovery_fork_guid")) AS last_recovery_fork_guid,
               \(AdminDataSQL.flag("bs.has_bulk_logged_data")) AS has_bulk_logged_data, \(AdminDataSQL.flag("bs.is_damaged")) AS is_damaged,
               \(AdminDataSQL.flag("bs.has_backup_checksums")) AS has_backup_checksums, \(AdminDataSQL.flag("bs.is_snapshot")) AS is_snapshot,
               \(AdminDataSQL.localTime("bs.backup_start_date")) AS backup_start_date, \(AdminDataSQL.localTime("bs.backup_finish_date")) AS backup_finish_date,
               \(AdminDataSQL.localTime("bs.expiration_date")) AS expiration_date,
               CONVERT(varchar(40), bs.backup_size) AS backup_size, CONVERT(varchar(40), bs.compressed_backup_size) AS compressed_backup_size,
               CONCAT(bs.software_major_version, '.', bs.software_minor_version, '.', bs.software_build_version) AS software_version,
               \(AdminDataSQL.flag("ISNULL(bms.is_encrypted, 0)")) AS is_encrypted, bms.media_family_count,
               bmf.family_sequence_number, bmf.physical_device_name, bmf.device_type
        FROM msdb.dbo.backupset AS bs
        JOIN msdb.dbo.backupmediaset AS bms ON bms.media_set_id = bs.media_set_id
        LEFT JOIN msdb.dbo.backupmediafamily AS bmf ON bmf.media_set_id = bs.media_set_id AND ISNULL(bmf.mirror, 0) = 0
        WHERE bs.backup_set_id IN (SELECT TOP (\(max(limit, 1))) backup_set_id FROM msdb.dbo.backupset
                                   WHERE database_name = \(AdminDataSQL.literal(database)) ORDER BY backup_set_id DESC)
        ORDER BY bs.backup_set_id DESC, bmf.family_sequence_number
        """
    }

    static func restoresSQL(database: String?, limit: Int) -> String {
        let filter = database.map { "WHERE destination_database_name = \(AdminDataSQL.literal($0))" } ?? ""
        return """
            SELECT rh.restore_history_id, \(AdminDataSQL.localTime("rh.restore_date")) AS restore_date, rh.destination_database_name, rh.user_name,
                   rh.restore_type, \(AdminDataSQL.flag("rh.[replace]")) AS [replace], \(AdminDataSQL.flag("rh.[recovery]")) AS [recovery],
                   \(AdminDataSQL.localTime("rh.stop_at")) AS stop_at, bs.database_name AS source_database, bs.server_name AS source_server,
                   bs.type AS backup_type, \(AdminDataSQL.localTime("bs.backup_finish_date")) AS backup_finish_date, bmf.physical_device_name
            FROM msdb.dbo.restorehistory AS rh
            LEFT JOIN msdb.dbo.backupset AS bs ON bs.backup_set_id = rh.backup_set_id
            LEFT JOIN msdb.dbo.backupmediafamily AS bmf ON bmf.media_set_id = bs.media_set_id AND ISNULL(bmf.mirror, 0) = 0
            WHERE rh.restore_history_id IN (SELECT TOP (\(max(limit, 1))) restore_history_id FROM msdb.dbo.restorehistory \(filter)
                                            ORDER BY restore_history_id DESC)
            ORDER BY rh.restore_history_id DESC, bmf.family_sequence_number
            """
    }

    static func azureBackupsSQL(database: String) -> String {
        """
        SELECT backup_file_id, logical_database_name, backup_type, \(AdminDataSQL.flag("in_retention")) AS in_retention,
               \(AdminDataSQL.localTime("backup_start_date")) AS backup_start_date, \(AdminDataSQL.localTime("backup_finish_date")) AS backup_finish_date
        FROM sys.dm_database_backups
        ORDER BY backup_finish_date DESC
        """
    }

    static func historySets(_ rows: AdminDataRows, clock: SQLServerServerClock) -> [SQLServerBackupSet] {
        var sets: [Int: SQLServerBackupSet] = [:]
        var order: [Int] = []
        for row in rows.all {
            guard let id = row.int("backup_set_id") else { continue }
            let device = row.nonEmpty("physical_device_name").map {
                SQLServerBackupDevice(kind: SQLServerBackupDevice.Kind(deviceType: row.int("device_type") ?? 2), path: $0,
                                      familySequence: row.int("family_sequence_number") ?? 1)
            }
            if var set = sets[id] {
                if let device, !set.devices.contains(device) { set.devices.append(device) }
                sets[id] = set
                continue
            }
            guard let type = row.text("type").flatMap({ SQLServerBackupSetType(rawValue: $0.uppercased()) }) else { continue }
            order.append(id)
            sets[id] = SQLServerBackupSet(
                id: "history:\(id)", historyID: id, database: row.string("database_name"), serverName: row.string("server_name"),
                machineName: row.string("machine_name"), type: type, isCopyOnly: row.flag("is_copy_only"), name: row.nonEmpty("name"),
                description: row.nonEmpty("description"), position: row.int("position") ?? 1, devices: device.map { [$0] } ?? [],
                familyCount: max(row.int("media_family_count") ?? 1, 1), firstLSN: row.text("first_lsn").flatMap(SQLServerLSN.init),
                lastLSN: row.text("last_lsn").flatMap(SQLServerLSN.init), checkpointLSN: row.text("checkpoint_lsn").flatMap(SQLServerLSN.init),
                databaseBackupLSN: row.text("database_backup_lsn").flatMap(SQLServerLSN.init),
                differentialBaseLSN: row.text("differential_base_lsn").flatMap(SQLServerLSN.init), differentialBaseGUID: row.uuid("differential_base_guid"),
                backupSetGUID: row.uuid("backup_set_uuid"), familyGUID: row.uuid("family_guid"), firstRecoveryForkGUID: row.uuid("first_recovery_fork_guid"),
                lastRecoveryForkGUID: row.uuid("last_recovery_fork_guid"), forkPointLSN: row.text("fork_point_lsn").flatMap(SQLServerLSN.init),
                hasBulkLoggedData: row.flag("has_bulk_logged_data"), isDamaged: row.flag("is_damaged"), hasChecksums: row.flag("has_backup_checksums"),
                isSnapshot: row.flag("is_snapshot"), recoveryModel: row.nonEmpty("recovery_model"),
                started: row.text("backup_start_date").flatMap(clock.date(fromServerTime:)),
                finished: row.text("backup_finish_date").flatMap(clock.date(fromServerTime:)),
                expires: row.text("expiration_date").flatMap(clock.date(fromServerTime:)), size: row.int64("backup_size"),
                compressedSize: row.int64("compressed_backup_size"), userName: row.nonEmpty("user_name"), isEncrypted: row.flag("is_encrypted"),
                compatibilityLevel: row.int("compatibility_level"), softwareVersion: row.nonEmpty("software_version"))
        }
        return order.compactMap { id in
            sets[id].map { set in
                var set = set
                set.devices.sort { $0.familySequence < $1.familySequence }
                return set
            }
        }
    }

    static func azureBackups(_ rows: AdminDataRows, database: String, clock: SQLServerServerClock) -> [SQLServerBackupSet] {
        rows.all.compactMap { row in
            guard let type = row.text("backup_type").flatMap({ SQLServerBackupSetType(rawValue: $0.uppercased()) }) else { return nil }
            return SQLServerBackupSet(id: "azure:" + row.string("backup_file_id"), database: row.nonEmpty("logical_database_name") ?? database, type: type,
                                      started: row.text("backup_start_date").flatMap(clock.date(fromServerTime:)),
                                      finished: row.text("backup_finish_date").flatMap(clock.date(fromServerTime:)), isInRetention: row.flag("in_retention"))
        }
    }

    static func headerSets(_ rows: AdminDataRows, devices: [SQLServerBackupDevice], familyCount: Int, clock: SQLServerServerClock) -> [SQLServerBackupSet] {
        rows.all.compactMap { row in
            guard let type = row.int("BackupType").flatMap(SQLServerBackupSetType.init(headerType:)) else { return nil }
            let position = row.int("Position") ?? 1
            let version = [row.int("SoftwareVersionMajor"), row.int("SoftwareVersionMinor"), row.int("SoftwareVersionBuild")]
            let encrypted = row.nonEmpty("KeyAlgorithm").map { $0.uppercased() != "NONE" } ?? false
            return SQLServerBackupSet(
                id: (devices.first?.path ?? "") + "#\(position)", database: row.string("DatabaseName"), serverName: row.string("ServerName"),
                machineName: row.string("MachineName"), type: type, isCopyOnly: row.flag("IsCopyOnly"), name: row.nonEmpty("BackupName"),
                description: row.nonEmpty("BackupDescription"), position: position, devices: devices, familyCount: familyCount,
                firstLSN: row.text("FirstLSN").flatMap(SQLServerLSN.init), lastLSN: row.text("LastLSN").flatMap(SQLServerLSN.init),
                checkpointLSN: row.text("CheckpointLSN").flatMap(SQLServerLSN.init), databaseBackupLSN: row.text("DatabaseBackupLSN").flatMap(SQLServerLSN.init),
                differentialBaseLSN: row.text("DifferentialBaseLSN").flatMap(SQLServerLSN.init), differentialBaseGUID: row.uuid("DifferentialBaseGUID"),
                backupSetGUID: row.uuid("BackupSetGUID"), familyGUID: row.uuid("FamilyGUID"), firstRecoveryForkGUID: row.uuid("FirstRecoveryForkID"),
                lastRecoveryForkGUID: row.uuid("RecoveryForkID"), forkPointLSN: row.text("ForkPointLSN").flatMap(SQLServerLSN.init),
                hasBulkLoggedData: row.flag("HasBulkLoggedData"), isDamaged: row.flag("IsDamaged"), hasChecksums: row.flag("HasBackupChecksums"),
                isSnapshot: row.flag("IsSnapshot"), recoveryModel: row.nonEmpty("RecoveryModel"),
                started: row.text("BackupStartDate").flatMap(clock.date(fromServerTime:)), finished: row.text("BackupFinishDate").flatMap(clock.date(fromServerTime:)),
                expires: row.text("ExpirationDate").flatMap(clock.date(fromServerTime:)), size: row.int64("BackupSize"),
                compressedSize: row.int64("CompressedBackupSize"), userName: row.nonEmpty("UserName"), isEncrypted: encrypted,
                compatibilityLevel: row.int("CompatibilityLevel"), softwareVersion: version.contains(nil) ? nil : version.map { String($0!) }.joined(separator: "."))
        }
    }

    static func fileList(_ rows: AdminDataRows) -> [SQLServerBackupFile] {
        rows.all.map { row in
            SQLServerBackupFile(logicalName: row.string("LogicalName"), physicalName: row.string("PhysicalName"),
                                kind: row.text("Type").flatMap { SQLServerBackupFile.Kind(rawValue: $0.uppercased()) } ?? .data,
                                fileGroup: row.nonEmpty("FileGroupName"), size: row.int64("Size"), fileID: row.int("FileID"), isReadOnly: row.flag("IsReadOnly"),
                                isPresent: row.flag("IsPresent", otherwise: true))
        }
        .sorted { ($0.fileID ?? Int.max) < ($1.fileID ?? Int.max) }
    }

    static func clockOrRead(_ clock: SQLServerServerClock?, session: any SQLServerSession) async throws -> SQLServerServerClock {
        if let clock { return clock }
        return try await SQLServerServerClock.read(session: session)
    }
}
