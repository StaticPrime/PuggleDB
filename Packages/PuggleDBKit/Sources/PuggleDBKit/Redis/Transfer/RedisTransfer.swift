import Foundation

// MARK: Keys

/// The keys a Redis export or copy takes: those matching a pattern, and of the chosen types, in one logical database
/// (scanned on every primary of a cluster), or keys chosen one by one in the key list.
public struct RedisTransferFilter: Hashable, Sendable {
    /// The logical database the keys are in (always 0 in a cluster).
    public var database: Int
    /// A glob pattern as SCAN’s MATCH reads it (`user:*`, `cache:[ab]?`), as bytes. Empty or `*` matches every key.
    public var pattern: Data
    /// The types taken; empty takes every type.
    public var types: [RedisKeyType]
    /// Keys taken as they are, instead of scanning with the pattern (a selection in the key list). The types still
    /// apply, and a key that’s gone by the time it’s read is passed over.
    public var keys: [RedisKey]

    /// A filter whose pattern is text.
    public init(database: Int = 0, pattern: String = "*", types: [RedisKeyType] = [], keys: [RedisKey] = []) {
        self.init(database: database, patternBytes: Data(pattern.utf8), types: types, keys: keys)
    }

    /// A filter whose pattern is bytes that needn’t be UTF-8.
    public init(database: Int = 0, patternBytes: Data, types: [RedisKeyType] = [], keys: [RedisKey] = []) {
        self.database = database
        pattern = patternBytes
        self.types = types
        self.keys = keys
    }

    /// Whether the pattern matches every key: empty, or `*`.
    public var matchesEveryName: Bool {
        pattern.isEmpty || pattern == Data("*".utf8)
    }

    /// Whether it takes every key of the database: no keys listed, no type chosen, and a pattern that matches every
    /// name.
    public var takesEveryKey: Bool {
        keys.isEmpty && types.isEmpty && matchesEveryName
    }

    /// The pattern as text, bytes that aren’t UTF-8 written `\xHH`: “user:*”.
    public var patternText: String {
        matchesEveryName ? "*" : RedisKey(pattern).text
    }
}

/// How keys are renamed on the way into the target: a prefix taken off, then a prefix put on. `user:1` with
/// `removing: "user:"` and `adding: "customer:"` becomes `customer:1`; with only `adding: "archive:"` it becomes
/// `archive:user:1`. In a cluster a renamed key may belong to another node, which the session finds.
public struct RedisTransferKeyRename: Hashable, Sendable {
    /// Taken off the start of each key that begins with it; empty takes nothing off. A key that doesn’t begin with it
    /// keeps its name, and still gets `adding`.
    public var removing: Data
    /// Put on the start of each key, after `removing` is taken off; empty puts nothing on.
    public var adding: Data

    /// A rename whose prefixes are text.
    public init(removing: String = "", adding: String = "") {
        self.init(removingBytes: Data(removing.utf8), addingBytes: Data(adding.utf8))
    }

    /// A rename whose prefixes are bytes that needn’t be UTF-8.
    public init(removingBytes: Data, addingBytes: Data) {
        removing = removingBytes
        adding = addingBytes
    }

    /// Keys keep their names.
    public static let none = RedisTransferKeyRename()

    /// Whether every key keeps its name.
    public var keepsNames: Bool {
        removing.isEmpty && adding.isEmpty
    }

    /// The key’s name in the target.
    public func apply(_ key: RedisKey) -> RedisKey {
        guard !keepsNames else { return key }
        var name = key.bytes
        if !removing.isEmpty, name.starts(with: removing) { name = Data(name.dropFirst(removing.count)) }
        return RedisKey(adding + name)
    }
}

/// What an import or a copy does with a key that’s already in the target.
public enum RedisTransferExistingKeys: String, Hashable, Sendable, Codable, CaseIterable {
    /// Replaces it: the key is deleted before its value is written (or restored with `RESTORE … REPLACE`).
    case replace
    /// Leaves it as it is, and counts the key as skipped.
    case skip
    /// Ends the job at the first such key, which is named in the report’s last issue. What was done before it stays,
    /// and the report says it was stopped (`wasStopped`).
    case stop

    /// “Replace Existing Keys”, for a menu.
    public var displayName: String {
        switch self {
        case .replace: "Replace Existing Keys"
        case .skip: "Skip Existing Keys"
        case .stop: "Stop at the First Existing Key"
        }
    }
}

// MARK: Export

/// What a Redis export writes.
///
/// PuggleDB’s key file (`jsonLines`) holds one JSON object per line. A key is written on one line, or when its value is
/// large (more than 1,000 elements, or a string over 1 MB), on several: the first part, then lines with `"part": 2`,
/// `3`… that add to it. Every byte string (a key, a string’s value, a field, a member, an element) is a JSON string when
/// it’s UTF-8, and otherwise `{"base64": "…"}`. A line’s fields:
/// - `key`, and `type` as `TYPE` names it (`string`, `hash`, `list`, `set`, `zset`, `stream`, `ReJSON-RL`…);
/// - `ttl`: milliseconds left to live when it was exported, on the first part; left out for a key that doesn’t expire;
/// - `value`: a string’s bytes; a hash’s `[field, value]` pairs; a list’s or a set’s elements; a sorted set’s
///   `[member, score]` pairs, each score the exact text Redis gave (`"1.5"`, `"inf"`); a stream’s entries,
///   `{"id": "1700000000000-0", "fields": [[field, value]…]}`; a JSON document as JSON;
/// - `fieldTTLs`: a hash’s fields that expire on their own, as `[field, milliseconds]` pairs (Redis 7.4 and later);
/// - for a stream, on its last part: `lastID`, `entriesAdded` and `maxDeletedID` (Redis 7.0 and later) and, when they’re
///   included, `groups`: `{"name", "lastDeliveredID", "entriesRead", "consumers": [names], "pending": [{"id",
///   "consumer", "idle", "deliveries"}]}`;
/// - any other type (time series, probabilistic types, vector sets…) as `dump`, the base64 of its `DUMP` payload, and
///   `redisVersion`, the version of the server that made it, since only a server of that version or later restores it.
public enum RedisExportFormat: Hashable, Sendable {
    /// PuggleDB’s key file, which an import reads back exactly, in JSON Lines (`.jsonl`). Streams’ consumer groups, their
    /// consumers and pending entries are included when asked.
    case jsonLines(includesStreamGroups: Bool)
    /// A file of Redis commands, one per line (`.txt`), that recreates the keys when a bulk upload or any Redis command
    /// line runs it: `SET`, `APPEND` for a large string’s later parts, `HSET`, `RPUSH`, `SADD`, `ZADD`, `XADD` (then
    /// `XSETID` and, when included, `XGROUP CREATE`, `XGROUP CREATECONSUMER` and `XCLAIM` for pending entries),
    /// `JSON.SET`, and `RESTORE` for other types, each key followed by `PEXPIRE` when it expires. Arguments are written
    /// so any bytes read back as they were (`\xHH` in double quotes). With `replacesKeys`, each key starts with `DEL`
    /// (and `RESTORE` gets `REPLACE`), so the file restores over keys of the same names.
    case commands(replacesKeys: Bool, includesStreamGroups: Bool)
    /// A list of the keys, not their values, in CSV (`.csv`): columns `key` (on one line: control characters and bytes
    /// that aren’t UTF-8 written `\xHH`, a backslash `\\`),
    /// `type`, `ttl` (milliseconds left; empty for a key that doesn’t expire), `memory` (bytes, from `MEMORY USAGE`, when
    /// `includesMemory` and the server has it) and `length` (a string’s bytes, a collection’s elements, a stream’s
    /// entries, a JSON object’s members or array’s items). The options’ `fields` choose and order the columns by these
    /// names (empty: all of them).
    case keyList(CSVExportOptions, includesMemory: Bool)

    /// The extension of the file it writes: “jsonl”, “txt” or “csv”.
    public var fileExtension: String {
        switch self {
        case .jsonLines: "jsonl"
        case .commands: "txt"
        case .keyList: "csv"
        }
    }

    /// “JSON Lines”, “Redis commands”, “CSV”.
    public var displayName: String {
        switch self {
        case .jsonLines: "JSON Lines"
        case .commands: "Redis commands"
        case .keyList: "CSV"
        }
    }

    /// The columns a key list can have, in their usual order.
    public static let keyListColumns = ["key", "type", "ttl", "memory", "length"]
}

/// Writes keys to a file, a folder or text: their values (PuggleDB’s key file or Redis commands), or a list of them
/// (CSV). Keys are read a batch at a time (SCAN on each primary of a cluster), and a large value a part at a time, so
/// neither the database nor a large key is ever held whole.
public struct RedisExportJob: Sendable {
    /// Which keys it writes, and the database they’re in.
    public var filter: RedisTransferFilter
    /// What it writes them as.
    public var format: RedisExportFormat
    /// `.file`, `.folder` (one file named for the connection and database, “Pug Cache db0.jsonl”) or `.text` (returned
    /// in the report, for the pasteboard).
    public var destination: ExportDestination

    /// An export of the filter’s keys in the format, to the destination.
    public init(filter: RedisTransferFilter, format: RedisExportFormat, destination: ExportDestination) {
        self.filter = filter
        self.format = format
        self.destination = destination
    }

    /// Why it can’t run as set up, or nil.
    public var problem: String? {
        RedisExportPlanning.problem(self)
    }

    /// Runs the export. Progress counts keys written (`documents`) against the database’s key count when it takes every
    /// key, or the keys listed. Keys that vanish or change while they’re read are passed over or written as they were
    /// when read; a key that can’t be read is an issue and the rest go on. A stopped export leaves no partial file and
    /// returns its report with `wasStopped` set. Throws when it can’t go on: `problem` isn’t nil, the file can’t be
    /// written, the connection is lost.
    public func run(session: any RedisSession, stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        try await run(session: session, stop: stop, progress: progress, fileNameSuffix: "")
    }
}

// MARK: Import

/// What a Redis import reads.
public enum RedisImportFormat: String, Hashable, Sendable, Codable, CaseIterable {
    /// PuggleDB’s key file (`RedisExportFormat.jsonLines`).
    case jsonLines
    /// Redis commands, one per line, run as a bulk upload runs them (`RedisBulkUpload`).
    case commands

    /// The format’s name, for a menu.
    public var displayName: String {
        switch self {
        case .jsonLines: "PuggleDB Key File (JSON Lines)"
        case .commands: "Redis Commands"
        }
    }

    /// The format of a file, from its first line that isn’t blank: a JSON object is a key file, anything else
    /// commands. Nil for a file that’s empty or can’t be read.
    public static func detect(_ url: URL) -> RedisImportFormat? {
        RedisImportPlanning.detect(url)
    }
}

/// Reads a key file into a database, or runs a file of commands on it.
public struct RedisImportJob: Sendable {
    /// The file it reads, a line at a time.
    public var file: URL
    /// What the file holds.
    public var format: RedisImportFormat
    /// The logical database the keys go into (0 in a cluster). A commands file starts there, and may `SELECT` another.
    public var database: Int
    /// For a key file: what happens to a key that’s already there.
    public var existing: RedisTransferExistingKeys
    /// For a key file: keys that had a time to live get it again, counted from when they’re imported. Otherwise they
    /// don’t expire.
    public var keepsTTLs: Bool
    /// For a key file: how keys are renamed, such as a prefix put on each one.
    public var rename: RedisTransferKeyRename

    /// An import of the file into the database, with the options for a key file.
    public init(file: URL, format: RedisImportFormat, database: Int = 0, existing: RedisTransferExistingKeys = .replace, keepsTTLs: Bool = true,
                rename: RedisTransferKeyRename = .none) {
        self.file = file
        self.format = format
        self.database = database
        self.existing = existing
        self.keepsTTLs = keepsTTLs
        self.rename = rename
    }

    /// Runs the import. A key file’s keys are written a batch at a time, each key with the commands of its type (a
    /// `DUMP` payload with `RESTORE`). A key the target can’t hold (a JSON document on a server without JSON, a time
    /// series without its module), a line that doesn’t read, or a key the server refuses is an issue naming the line, and
    /// the rest go on. Progress counts the file’s bytes and the keys written (`documents`). Stop ends it between batches.
    /// A commands file runs as `RedisBulkUpload` runs it; the options above don’t apply to it. Throws when it can’t go
    /// on: the file can’t be read, the connection is read-only or lost.
    public func run(session: any RedisSession, stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        try await run(session: session, stop: stop, progress: progress, chunkSize: ChunkSize.standard)
    }
}

// MARK: Copying keys

/// Copies keys from one connection’s database to another’s, or between databases of one connection: drag and drop
/// between windows, Copy Keys To…
///
/// Each key is copied whole with `DUMP` and `RESTORE` (`REPLACE` when replacing, `ABSTTL` so it expires at the same
/// moment), which keeps everything about it. When the target refuses the payload (it was made by a newer Redis than the
/// target, or the target doesn’t allow `RESTORE`), the key is read by type and written with its type’s commands
/// instead, and so is a key too large to hold whole (more than 100,000 elements, or a string over 64 MB). Within one
/// connection on Redis 6.2 and later, a key is copied with `COPY` when it can be. The report’s parts count the keys
/// copied each way.
public struct RedisCopyJob: Sendable {
    /// Which keys it copies, and the database they come from.
    public var filter: RedisTransferFilter
    /// The logical database the keys go into (0 in a cluster).
    public var targetDatabase: Int
    /// How the keys are named in the target.
    public var rename: RedisTransferKeyRename
    /// What happens to a key that’s already in the target.
    public var existing: RedisTransferExistingKeys
    /// Keys that expire in the source expire at the same moment in the target; otherwise they don’t expire.
    public var keepsTTLs: Bool

    /// A copy of the filter’s keys into the target database.
    public init(filter: RedisTransferFilter, targetDatabase: Int, rename: RedisTransferKeyRename = .none, existing: RedisTransferExistingKeys = .replace,
                keepsTTLs: Bool = true) {
        self.filter = filter
        self.targetDatabase = targetDatabase
        self.rename = rename
        self.existing = existing
        self.keepsTTLs = keepsTTLs
    }

    /// Copies the keys, a batch at a time. Progress counts keys copied (`documents`) against the source’s key count when
    /// it takes every key, or the keys listed. A key that can’t be copied is an issue and the rest go on; a key copied by
    /// type that fails part-way is removed from the target, rather than left half-written. Stop ends it between
    /// batches. Throws before anything is copied when keys would be copied onto themselves, a cluster is asked for a
    /// database other than 0, or the target is read-only; and when the connection is lost.
    public func run(from source: any RedisSession, to target: any RedisSession, stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        try await run(from: source, to: target, stop: stop, progress: progress, wholeElements: RedisCopyRunner.wholeElements)
    }
}

// MARK: Bulk upload

/// Runs a file of Redis commands, one per line, as Redis’s own command line reads them: arguments separated by spaces,
/// double quotes with `\n`, `\r`, `\t`, `\b`, `\a`, `\\`, `\"` and `\xHH` escapes, single quotes with `\'`. Blank lines
/// and lines starting with `#` are passed over. The file is read as it runs, so it can be of any size.
///
/// Commands are sent in pipelines of up to 10,000 (fewer when their arguments are large). On a single server or behind
/// sentinels they run in order on a connection of their own, starting in `database`, so `SELECT`, `AUTH` and `MULTI` …
/// `EXEC` work as they would typed in one after another. In a cluster each command goes to the node that holds its key
/// on the session’s shared connections, so `SELECT`, `AUTH` and transactions are refused there. Commands that would
/// stop the connection answering in turn (`SUBSCRIBE`, `MONITOR`, `QUIT`, `HELLO`, `RESET`, `CLIENT REPLY OFF`,
/// `SCRIPT DEBUG`…) are refused everywhere. Each refused line is an issue, and the rest run. The app confirms before
/// running on a production connection; on a read-only connection the client refuses a pipeline that writes.
public struct RedisBulkUpload: Sendable {
    /// The most commands sent in one pipeline.
    public static let batchSize = 10_000
    /// A pipeline is sent early once its arguments reach this many bytes.
    public static let batchBytes = 8 << 20

    /// The commands: a file, read as it runs, or text.
    public var input: ImportInput
    /// The logical database the commands start in (0 in a cluster).
    public var database: Int

    /// An upload of the commands, starting in the database.
    public init(input: ImportInput, database: Int = 0) {
        self.input = input
        self.database = database
    }

    /// Runs the commands. Progress counts commands run (`documents`) and bytes of the file read; `item` names the line
    /// being run (“line 12,345”). The report’s `documents` are commands that succeeded and `failed` those that failed
    /// or couldn’t be read, with the first 100 as issues naming their lines. Stop ends it between pipelines. Throws when
    /// it can’t go on: the file can’t be read, the connection is lost, or a read-only connection refuses a write.
    public func run(session: any RedisSession, stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        try await run(session: session, stop: stop, progress: progress, chunkSize: ChunkSize.standard)
    }
}
