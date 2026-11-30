import Foundation

// SQL Server’s backup and restore as tasks. Backup files are on the server, so their paths are the server’s (a Linux
// or Windows path), never the Mac’s. Each payload decodes fields missing from what was saved as their defaults.

// MARK: Backup

/// A database backed up to a file on the server.
public struct SQLServerBackupTask: Hashable, Sendable {
    /// What a backup holds.
    public enum Kind: String, Hashable, Sendable, Codable, CaseIterable {
        /// The whole database.
        case full
        /// What changed since the last full backup.
        case differential
        /// The transaction log since the last log backup (full and bulk-logged recovery models only).
        case log

        /// "Full", "Differential", "Log".
        public var displayName: String {
            switch self {
            case .full: "Full"
            case .differential: "Differential"
            case .log: "Log"
            }
        }
    }

    /// Whether the backup is compressed.
    public enum Compression: String, Hashable, Sendable, Codable, CaseIterable {
        /// The server’s own default (`backup compression default`).
        case serverDefault
        case compressed
        case uncompressed
    }

    /// The connection whose server takes the backup.
    public var connectionID: ConnectionProfile.ID
    /// The database backed up.
    public var database: String
    /// What the backup holds.
    public var kind: Kind
    /// The folder on the server the file goes in ("/var/opt/mssql/backup"); empty means the server’s default backup
    /// folder.
    public var folder: String
    /// The file’s name, with tokens replaced each run: `{database}`, `{kind}`, `{date}` (2026-11-28) and `{time}`
    /// (03-00-00), in the server’s time, and the others `SQLServerBackupFileName` lists.
    public var fileNameTemplate: String
    /// A backup outside the usual sequence, which doesn’t change what later differential or log backups are based on.
    public var copyOnly: Bool
    /// Whether the backup is compressed.
    public var compression: Compression
    /// Checksums the pages as they’re written (CHECKSUM).
    public var checksum: Bool
    /// Checks the backup can be restored once it’s written (RESTORE VERIFYONLY).
    public var verify: Bool
    /// Replaces the backups the file already holds (INIT), rather than adding to them.
    public var overwrites: Bool
    /// Days before the backup may be overwritten (RETAINDAYS); nil for no limit.
    public var retainDays: Int?

    public init(connectionID: ConnectionProfile.ID, database: String, kind: Kind = .full, folder: String = "",
                fileNameTemplate: String = "{database}_{kind}_{date}_{time}.bak", copyOnly: Bool = false, compression: Compression = .serverDefault,
                checksum: Bool = true, verify: Bool = true, overwrites: Bool = false, retainDays: Int? = nil) {
        self.connectionID = connectionID
        self.database = database
        self.kind = kind
        self.folder = folder
        self.fileNameTemplate = fileNameTemplate
        self.copyOnly = copyOnly
        self.compression = compression
        self.checksum = checksum
        self.verify = verify
        self.overwrites = overwrites
        self.retainDays = retainDays
    }
}

// MARK: Restore

/// A database restored from backup files on the server.
public struct SQLServerRestoreTask: Hashable, Sendable {
    /// The state a restore leaves the database in.
    public enum Recovery: String, Hashable, Sendable, Codable, CaseIterable {
        /// Ready to use (WITH RECOVERY).
        case recovery
        /// Waiting for more backups to be restored (WITH NORECOVERY).
        case noRecovery
        /// Read-only between restores, with an undo file (WITH STANDBY).
        case standby
    }

    /// Where one of the backup’s files goes on this server (WITH MOVE).
    public struct FileMove: Hashable, Sendable, Codable {
        /// The file’s logical name in the backup.
        public var logicalName: String
        /// Its path on this server.
        public var path: String

        public init(logicalName: String, path: String) {
            self.logicalName = logicalName
            self.path = path
        }
    }

    /// The connection whose server restores.
    public var connectionID: ConnectionProfile.ID
    /// The backup files on the server, in the order they’re restored: a full backup, then a differential, then logs.
    public var backupFiles: [String]
    /// The database restored into: a new one, or an existing one to overwrite with `replaces`.
    public var targetDatabase: String
    /// Overwrites an existing database (WITH REPLACE).
    public var replaces: Bool
    /// The state the restore leaves the database in.
    public var recovery: Recovery
    /// The undo file on the server, for `.standby`.
    public var standbyFile: String?
    /// Where the backup’s files go on this server, by logical name. A file not listed keeps its original path, unless
    /// `relocatesFiles`.
    public var fileMoves: [FileMove]
    /// Closes other connections to the database first (SINGLE_USER WITH ROLLBACK IMMEDIATE), and opens it to everyone
    /// again after.
    public var closesConnections: Bool
    /// Restores to this moment of the log, in the server’s time (STOPAT); nil restores everything.
    public var stopAt: Date?
    /// Files `fileMoves` doesn’t list go where they must when they can’t keep their path (a Windows backup on Linux, or a
    /// copy under a new name beside the original): to the server’s default data and log folders, renamed after the
    /// target database.
    public var relocatesFiles: Bool
    /// Checks the restored database’s integrity afterwards (DBCC CHECKDB); a problem it finds fails the run.
    public var checksIntegrity: Bool
    /// Drops the restored database once it’s restored (and checked): a test restore that proves the backups can be
    /// restored. Only a database restored under a name other than the backup’s own is ever dropped.
    public var dropsAfterwards: Bool

    public init(connectionID: ConnectionProfile.ID, backupFiles: [String], targetDatabase: String, replaces: Bool = false, recovery: Recovery = .recovery,
                standbyFile: String? = nil, fileMoves: [FileMove] = [], closesConnections: Bool = true, stopAt: Date? = nil, relocatesFiles: Bool = true,
                checksIntegrity: Bool = false, dropsAfterwards: Bool = false) {
        self.connectionID = connectionID
        self.backupFiles = backupFiles
        self.targetDatabase = targetDatabase
        self.replaces = replaces
        self.recovery = recovery
        self.standbyFile = standbyFile
        self.fileMoves = fileMoves
        self.closesConnections = closesConnections
        self.stopAt = stopAt
        self.relocatesFiles = relocatesFiles
        self.checksIntegrity = checksIntegrity
        self.dropsAfterwards = dropsAfterwards
    }
}

// MARK: Summaries

extension SQLServerBackupTask {
    /// "Back up shop (full) to /var/opt/mssql/backup".
    func summary(connectionName: (ConnectionProfile.ID) -> String?) -> String {
        "Back up \(database) (\(kind.displayName.lowercased())) to " + (folder.isEmpty ? "the server’s backup folder" : folder)
    }
}

extension SQLServerRestoreTask {
    /// "Restore shop from shop_full.bak", "Restore shop from 3 backups".
    func summary(connectionName: (ConnectionProfile.ID) -> String?) -> String {
        let source = backupFiles.count == 1 ? URL(fileURLWithPath: backupFiles[0]).lastPathComponent : "\(backupFiles.count) backups"
        return "Restore \(targetDatabase) from \(source)"
    }
}

// MARK: Coding

extension SQLServerBackupTask: Codable {
    private enum CodingKeys: String, CodingKey {
        case connectionID, database, kind, folder, fileNameTemplate, copyOnly, compression, checksum, verify, overwrites, retainDays
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = SQLServerBackupTask(connectionID: try container.decode(ConnectionProfile.ID.self, forKey: .connectionID), database: "")
        self.init(connectionID: defaults.connectionID,
                  database: try container.decodeIfPresent(String.self, forKey: .database) ?? defaults.database,
                  kind: try container.decodeIfPresent(Kind.self, forKey: .kind) ?? defaults.kind,
                  folder: try container.decodeIfPresent(String.self, forKey: .folder) ?? defaults.folder,
                  fileNameTemplate: try container.decodeIfPresent(String.self, forKey: .fileNameTemplate) ?? defaults.fileNameTemplate,
                  copyOnly: try container.decodeIfPresent(Bool.self, forKey: .copyOnly) ?? defaults.copyOnly,
                  compression: try container.decodeIfPresent(Compression.self, forKey: .compression) ?? defaults.compression,
                  checksum: try container.decodeIfPresent(Bool.self, forKey: .checksum) ?? defaults.checksum,
                  verify: try container.decodeIfPresent(Bool.self, forKey: .verify) ?? defaults.verify,
                  overwrites: try container.decodeIfPresent(Bool.self, forKey: .overwrites) ?? defaults.overwrites,
                  retainDays: try container.decodeIfPresent(Int.self, forKey: .retainDays))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(connectionID, forKey: .connectionID)
        try container.encode(database, forKey: .database)
        try container.encode(kind, forKey: .kind)
        try container.encode(folder, forKey: .folder)
        try container.encode(fileNameTemplate, forKey: .fileNameTemplate)
        try container.encode(copyOnly, forKey: .copyOnly)
        try container.encode(compression, forKey: .compression)
        try container.encode(checksum, forKey: .checksum)
        try container.encode(verify, forKey: .verify)
        try container.encode(overwrites, forKey: .overwrites)
        try container.encodeIfPresent(retainDays, forKey: .retainDays)
    }
}

extension SQLServerRestoreTask: Codable {
    private enum CodingKeys: String, CodingKey {
        case connectionID, backupFiles, targetDatabase, replaces, recovery, standbyFile, fileMoves, closesConnections, stopAt, relocatesFiles, checksIntegrity
        case dropsAfterwards
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(connectionID: try container.decode(ConnectionProfile.ID.self, forKey: .connectionID),
                  backupFiles: try container.decodeIfPresent([String].self, forKey: .backupFiles) ?? [],
                  targetDatabase: try container.decodeIfPresent(String.self, forKey: .targetDatabase) ?? "",
                  replaces: try container.decodeIfPresent(Bool.self, forKey: .replaces) ?? false,
                  recovery: try container.decodeIfPresent(Recovery.self, forKey: .recovery) ?? .recovery,
                  standbyFile: try container.decodeIfPresent(String.self, forKey: .standbyFile),
                  fileMoves: try container.decodeIfPresent([FileMove].self, forKey: .fileMoves) ?? [],
                  closesConnections: try container.decodeIfPresent(Bool.self, forKey: .closesConnections) ?? true,
                  stopAt: try container.decodeIfPresent(Date.self, forKey: .stopAt),
                  relocatesFiles: try container.decodeIfPresent(Bool.self, forKey: .relocatesFiles) ?? true,
                  checksIntegrity: try container.decodeIfPresent(Bool.self, forKey: .checksIntegrity) ?? false,
                  dropsAfterwards: try container.decodeIfPresent(Bool.self, forKey: .dropsAfterwards) ?? false)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(connectionID, forKey: .connectionID)
        try container.encode(backupFiles, forKey: .backupFiles)
        try container.encode(targetDatabase, forKey: .targetDatabase)
        try container.encode(replaces, forKey: .replaces)
        try container.encode(recovery, forKey: .recovery)
        try container.encodeIfPresent(standbyFile, forKey: .standbyFile)
        try container.encode(fileMoves, forKey: .fileMoves)
        try container.encode(closesConnections, forKey: .closesConnections)
        try container.encodeIfPresent(stopAt, forKey: .stopAt)
        try container.encode(relocatesFiles, forKey: .relocatesFiles)
        try container.encode(checksIntegrity, forKey: .checksIntegrity)
        try container.encode(dropsAfterwards, forKey: .dropsAfterwards)
    }
}
