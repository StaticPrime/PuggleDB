import Foundation

/// A Redis export to run again: which keys, the format, and where it writes.
public struct RedisExportTask: Hashable, Sendable, Codable {
    /// The connection whose keys it exports.
    public var connectionID: ConnectionProfile.ID
    /// Which keys, from which database.
    public var filter: RedisTransferFilter
    /// What it writes them as.
    public var format: RedisExportFormat
    /// A file, or a folder (which gets a file named for the connection and database).
    public var destination: TaskLocation
    /// Each run writes a file of its own, its name ending with the date and time (“keys 2026-11-28 03.00.jsonl”), rather
    /// than replacing the last run’s.
    public var datesFileNames: Bool

    /// A task that exports the filter’s keys in the format to the destination.
    public init(connectionID: ConnectionProfile.ID, filter: RedisTransferFilter, format: RedisExportFormat, destination: TaskLocation,
                datesFileNames: Bool = false) {
        self.connectionID = connectionID
        self.filter = filter
        self.format = format
        self.destination = destination
        self.datesFileNames = datesFileNames
    }
}

/// A key file read into a Redis database, or a file of commands run on it, as `RedisImportJob` does.
public struct RedisImportTask: Hashable, Sendable, Codable {
    /// The connection it imports into.
    public var connectionID: ConnectionProfile.ID
    /// The file it reads.
    public var source: TaskLocation
    /// What the file holds.
    public var format: RedisImportFormat
    /// The logical database the keys go into.
    public var database: Int
    /// For a key file: what happens to a key that’s already there.
    public var existing: RedisTransferExistingKeys
    /// For a key file: whether keys get their times to live again.
    public var keepsTTLs: Bool
    /// For a key file: how keys are renamed.
    public var rename: RedisTransferKeyRename

    /// A task that imports the file into the database.
    public init(connectionID: ConnectionProfile.ID, source: TaskLocation, format: RedisImportFormat, database: Int = 0,
                existing: RedisTransferExistingKeys = .replace, keepsTTLs: Bool = true, rename: RedisTransferKeyRename = .none) {
        self.connectionID = connectionID
        self.source = source
        self.format = format
        self.database = database
        self.existing = existing
        self.keepsTTLs = keepsTTLs
        self.rename = rename
    }
}

/// Copies Redis keys from one connection to another (or between one connection’s databases), as `RedisCopyJob` does.
public struct RedisCopyTask: Hashable, Sendable, Codable {
    /// The connection the keys come from.
    public var sourceConnectionID: ConnectionProfile.ID
    /// The connection they go to: the same one for a copy between its databases.
    public var targetConnectionID: ConnectionProfile.ID
    /// Which keys, from which of the source’s databases.
    public var filter: RedisTransferFilter
    /// The logical database they go into.
    public var targetDatabase: Int
    /// How they’re named in the target.
    public var rename: RedisTransferKeyRename
    /// What happens to a key that’s already in the target.
    public var existing: RedisTransferExistingKeys
    /// Whether keys that expire in the source expire at the same moment in the target.
    public var keepsTTLs: Bool

    /// A task that copies the filter’s keys into the target database.
    public init(sourceConnectionID: ConnectionProfile.ID, targetConnectionID: ConnectionProfile.ID, filter: RedisTransferFilter, targetDatabase: Int,
                rename: RedisTransferKeyRename = .none, existing: RedisTransferExistingKeys = .replace, keepsTTLs: Bool = true) {
        self.sourceConnectionID = sourceConnectionID
        self.targetConnectionID = targetConnectionID
        self.filter = filter
        self.targetDatabase = targetDatabase
        self.rename = rename
        self.existing = existing
        self.keepsTTLs = keepsTTLs
    }
}

/// A file of Redis commands run on a database, as `RedisBulkUpload` runs it.
public struct RedisUploadTask: Hashable, Sendable, Codable {
    /// The connection the commands run on.
    public var connectionID: ConnectionProfile.ID
    /// The file of commands.
    public var file: TaskLocation
    /// The logical database the commands start in.
    public var database: Int

    /// A task that runs the file’s commands, starting in the database.
    public init(connectionID: ConnectionProfile.ID, file: TaskLocation, database: Int = 0) {
        self.connectionID = connectionID
        self.file = file
        self.database = database
    }
}

// MARK: Coding

/// A byte string in the tasks’ file: text when it’s UTF-8, otherwise `{ "base64": "…" }`.
struct RedisTaskBytes: Codable, Hashable {
    var bytes: Data

    init(_ bytes: Data) {
        self.bytes = bytes
    }

    private enum CodingKeys: String, CodingKey {
        case base64
    }

    init(from decoder: any Decoder) throws {
        if let text = try? decoder.singleValueContainer().decode(String.self) {
            bytes = Data(text.utf8)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let encoded = try container.decode(String.self, forKey: .base64)
        guard let bytes = Data(base64Encoded: encoded) else {
            throw DecodingError.dataCorruptedError(forKey: .base64, in: container, debugDescription: "This isn’t base64.")
        }
        self.bytes = bytes
    }

    func encode(to encoder: any Encoder) throws {
        if let text = String(data: bytes, encoding: .utf8) {
            var container = encoder.singleValueContainer()
            try container.encode(text)
        } else {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(bytes.base64EncodedString(), forKey: .base64)
        }
    }
}

/// `{ "database": 0, "pattern": "user:*", "types": ["hash"], "keys": [] }`, the pattern and keys as text or base64.
extension RedisTransferFilter: Codable {
    private enum CodingKeys: String, CodingKey {
        case database, pattern, types, keys
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(database: try container.decode(Int.self, forKey: .database),
                  patternBytes: try container.decodeIfPresent(RedisTaskBytes.self, forKey: .pattern)?.bytes ?? Data("*".utf8),
                  types: try container.decodeIfPresent([RedisKeyType].self, forKey: .types) ?? [],
                  keys: (try container.decodeIfPresent([RedisTaskBytes].self, forKey: .keys) ?? []).map { RedisKey($0.bytes) })
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(database, forKey: .database)
        try container.encode(RedisTaskBytes(pattern), forKey: .pattern)
        try container.encode(types, forKey: .types)
        try container.encode(keys.map { RedisTaskBytes($0.bytes) }, forKey: .keys)
    }
}

/// `{ "removing": "user:", "adding": "customer:" }`, each as text or base64.
extension RedisTransferKeyRename: Codable {
    private enum CodingKeys: String, CodingKey {
        case removing, adding
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(removingBytes: try container.decodeIfPresent(RedisTaskBytes.self, forKey: .removing)?.bytes ?? Data(),
                  addingBytes: try container.decodeIfPresent(RedisTaskBytes.self, forKey: .adding)?.bytes ?? Data())
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(RedisTaskBytes(removing), forKey: .removing)
        try container.encode(RedisTaskBytes(adding), forKey: .adding)
    }
}
