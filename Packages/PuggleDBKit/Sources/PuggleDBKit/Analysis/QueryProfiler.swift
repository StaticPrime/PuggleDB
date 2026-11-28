import Foundation

/// A database's profiler: whether it records operations, and which.
///
/// The level and the filter are the database's own; `slowMS` and `sampleRate` are the server's, shared by every
/// database on it, as MongoDB keeps them.
public struct ProfilerStatus: Hashable, Sendable {
    /// 0 off, 1 operations slower than `slowMS` (or matching `filter`), 2 every operation.
    public var level: Int
    /// At level 1, operations that take at least this many milliseconds are recorded.
    public var slowMS: Int
    /// The share of slow operations recorded (1 for all).
    public var sampleRate: Double
    /// A filter that decides what's recorded instead of `slowMS`, when one is set: a query on the entries the profiler
    /// writes, such as `{ millis: { $gte: 50 }, op: "query" }`.
    public var filter: BSONDocument?

    public init(level: Int, slowMS: Int = 100, sampleRate: Double = 1, filter: BSONDocument? = nil) {
        self.level = level
        self.slowMS = slowMS
        self.sampleRate = sampleRate
        self.filter = filter
    }
}

/// One operation the profiler recorded (a `system.profile` document).
public struct ProfiledOperation: Hashable, Sendable, Identifiable {
    /// Made from the entry itself (which has no `_id`), so the same entry read again has the same ID.
    public var id: String
    /// When it ran (`ts`).
    public var time: Date
    /// "query", "insert", "update", "remove", "getmore", "command".
    public var operation: String
    /// "shop.orders".
    public var namespace: String
    /// The command as the server received it. For an update or a delete, the one statement the entry is about
    /// (`{ q, u, multi, upsert }`, `{ q, limit }`), as MongoDB records each statement on its own.
    public var command: BSONDocument
    /// How long it took, in milliseconds.
    public var durationMS: Int
    public var keysExamined: Int?
    public var documentsExamined: Int?
    public var returned: Int?
    public var planSummary: String?
    /// The plan cache shape's hash (`planCacheShapeHash`, or `queryHash` before MongoDB 8.0) and, from MongoDB 8.0, the
    /// query shape's hash.
    public var planCacheShapeHash: String?
    public var queryShapeHash: String?
    /// The client's address, "127.0.0.1".
    public var client: String?
    public var appName: String?
    /// "name@database", for a signed-in user.
    public var user: String?
    /// The whole entry.
    public var document: BSONDocument

    /// Reads an entry as MongoDB writes it to `system.profile`. Nil for a document without an `op`, an `ns` or a `ts`
    /// date, which isn't one.
    public init?(document: BSONDocument) {
        guard let operation = document["op"]?.stringValue, let namespace = document["ns"]?.stringValue, case .date(let time)? = document["ts"] else {
            return nil
        }
        self.operation = operation
        self.namespace = namespace
        self.time = time.date
        command = document["command"]?.documentValue ?? [:]
        durationMS = StatusReading.int(document["millis"]) ?? 0
        keysExamined = StatusReading.int(document["keysExamined"])
        documentsExamined = StatusReading.int(document["docsExamined"])
        returned = StatusReading.int(document["nreturned"])
        planSummary = StatusReading.text(document["planSummary"])
        planCacheShapeHash = StatusReading.text(document["planCacheShapeHash"]) ?? StatusReading.text(document["queryHash"])
        queryShapeHash = StatusReading.text(document["queryShapeHash"])
        client = StatusReading.text(document["client"])
        appName = StatusReading.text(document["appName"])
        user = StatusReading.text(document["user"])
        self.document = document
        id = ProfiledEntries.identifier(of: document)
    }

    /// A getmore's: the find or aggregate that opened its cursor.
    public var originatingCommand: BSONDocument? {
        document["originatingCommand"]?.documentValue
    }

    /// What ran: "find", "aggregate", "count", "getMore", "insert", "update", "delete"…: the command's name, or for
    /// writes and getmores, which the profiler records as statements and continuations, the operation's.
    public var kind: String {
        switch operation {
        case "getmore": "getMore"
        case "insert": "insert"
        case "update": "update"
        case "remove": "delete"
        default: command.keys.first ?? operation
        }
    }

    /// The operation failed: the entry's `ok` is 0, with `errMsg`.
    public var errorMessage: String? {
        guard let ok = document["ok"], NumericValue(ok)?.doubleValue == 0 else { return nil }
        return StatusReading.text(document["errMsg"]) ?? "The operation failed."
    }

    /// A find or an aggregation this operation ran, to open in a collection tab or the aggregation editor: a find's
    /// filter, projection, sort, skip, limit, hint, collation and allowDiskUse, or an aggregation's pipeline with its
    /// allowDiskUse, collation and hint. A getmore gives the query that opened its cursor. Nil for anything else, and
    /// for an aggregation that isn't on a collection (`aggregate: 1`).
    public var query: QueryCodeInput? {
        let source = operation == "getmore" ? originatingCommand ?? command : command
        return ProfiledEntries.query(from: source, namespace: namespace)
    }
}

/// Profiled operations that ran the same query, or queries of the same shape (the same fields and operators with any
/// values).
public struct ProfiledQueryGroup: Hashable, Sendable, Identifiable {
    public enum Grouping: String, Hashable, Sendable, CaseIterable {
        /// The same command, values and all, leaving out what only says how it was sent: the session, `$db`, cluster
        /// time, read preference, read and write concerns, `maxTimeMS`, `comment`, batch sizes and the like.
        case exact
        /// The same shape: values don't matter.
        case shape
    }

    /// The same for the same query every time it's grouped, so a selection can be kept across refreshes.
    public var id: String
    /// "find", "aggregate", "update"…, as `ProfiledOperation.kind` names it.
    public var kind: String
    public var namespace: String
    /// The command (for `shape`, with each value replaced by its type, as `?` placeholders: `"?string"`, `"?int"`). For
    /// getMores, the command that opened their cursor.
    public var command: BSONDocument
    /// Newest first.
    public var operations: [ProfiledOperation]

    public init(id: String, kind: String, namespace: String, command: BSONDocument, operations: [ProfiledOperation]) {
        self.id = id
        self.kind = kind
        self.namespace = namespace
        self.command = command
        self.operations = operations
    }

    public var count: Int { operations.count }
    public var totalMS: Int { operations.reduce(0) { $0 + $1.durationMS } }
    public var averageMS: Double { count == 0 ? 0 : Double(totalMS) / Double(count) }
    public var maximumMS: Int { operations.map(\.durationMS).max() ?? 0 }
    public var minimumMS: Int { operations.map(\.durationMS).min() ?? 0 }
    public var lastSeen: Date? { operations.map(\.time).max() }

    /// Groups operations, most recent group first.
    ///
    /// Operations are the same query when they're the same kind of operation on the same namespace with the same
    /// command, once what only says how a command was sent is left out (`Grouping.exact`); with `shape`, also once each
    /// value is replaced by a placeholder of its type, keeping field names, operators, and field paths such as
    /// `"$price"` (`ProfiledQueryShapes`). GetMores group by the command that opened their cursor, apart from that
    /// command's own entries.
    public static func group(_ operations: [ProfiledOperation], by grouping: Grouping) -> [ProfiledQueryGroup] {
        ProfiledQueryShapes.group(operations, by: grouping)
    }
}

extension MongoSession {
    /// The database's profiler setting (`profile: -1`).
    public func profilerStatus(of database: String) async throws -> ProfilerStatus {
        let reply = try await runCommand(ProfiledEntries.profileCommand(["profile": .int32(-1)]), on: database)
        return ProfiledEntries.status(from: reply)
    }

    /// Sets the database's profiler (`profile: level`). Refused on a read-only connection.
    ///
    /// `slowms` and `sampleRate` are the server's own, so they change for every database. Without a filter, any filter
    /// the database had is removed (`filter: "unset"`); filters came with MongoDB 4.4.2, so on servers before 4.4 the
    /// command leaves them out, and asking for one there is refused.
    public func setProfiler(_ status: ProfilerStatus, of database: String) async throws {
        if profile.isReadOnly { throw DatabaseError.readOnly }
        var command: BSONDocument = ["profile": .integer(status.level), "slowms": .integer(status.slowMS), "sampleRate": .double(status.sampleRate)]
        if server.maxWireVersion >= 9 {
            command.append("filter", status.filter.map(BSONValue.document) ?? .string("unset"))
        } else if status.filter != nil {
            throw DatabaseError.invalidWrite(message: "This server can’t filter what the profiler records: filters came with MongoDB 4.4.2.")
        }
        _ = try await runCommand(ProfiledEntries.profileCommand(command), on: database)
    }

    /// The operations the profiler recorded in a database (on one collection, when given), since a time, newest
    /// first, at most `limit`.
    ///
    /// The entries come from the primary, where `profile` sets the profiler, in one batch: as much of `limit` as fits
    /// in a reply (16 MB). Without a collection, the profiler's own entries for reading `system.profile` are left out.
    public func profiledOperations(in database: String, collection: String? = nil, since: Date? = nil, limit: Int = 5000) async throws -> [ProfiledOperation] {
        guard limit > 0 else { return [] }
        let reply = try await runCommand(ProfiledEntries.readCommand(database: database, collection: collection, since: since, limit: limit), on: database)
        let documents = reply["cursor"]?.documentValue?["firstBatch"]?.arrayValue?.compactMap(\.documentValue) ?? []
        return ProfiledEntries.uniquelyIdentified(documents.compactMap(ProfiledOperation.init(document:)))
    }
}
