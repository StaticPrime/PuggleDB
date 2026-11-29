import Foundation

// MARK: Summaries

/// What `BF.INFO` says about a Bloom filter.
public struct RedisBloomInfo: Hashable, Sendable {
    /// How many items it was made for before it grows (or, when it can’t grow, before its error rate climbs).
    public var capacity: Int64
    /// Bytes.
    public var size: Int64
    /// Sub-filters: a filter adds one each time it grows.
    public var filterCount: Int64
    /// How many items were added.
    public var itemCount: Int64
    /// How much bigger each new sub-filter is; nil for a filter that doesn’t grow (`NONSCALING`).
    public var expansionRate: Int64?
    /// Every field the server sent, in its order.
    public var fields: [RedisPair]

    /// A summary from its parts.
    public init(capacity: Int64 = 0, size: Int64 = 0, filterCount: Int64 = 0, itemCount: Int64 = 0, expansionRate: Int64? = nil, fields: [RedisPair] = []) {
        self.capacity = capacity
        self.size = size
        self.filterCount = filterCount
        self.itemCount = itemCount
        self.expansionRate = expansionRate
        self.fields = fields
    }
}

/// What `CF.INFO` says about a cuckoo filter.
public struct RedisCuckooInfo: Hashable, Sendable {
    /// Bytes.
    public var size: Int64
    /// How many buckets it has.
    public var bucketCount: Int64
    /// Sub-filters: a filter adds one each time it grows.
    public var filterCount: Int64
    /// How many items were added.
    public var insertedCount: Int64
    /// How many items were deleted.
    public var deletedCount: Int64
    /// Items per bucket.
    public var bucketSize: Int64
    /// How much bigger each new sub-filter is.
    public var expansionRate: Int64?
    /// How many times an item is moved to make room before the filter grows.
    public var maxIterations: Int64?
    /// Every field the server sent, in its order.
    public var fields: [RedisPair]

    /// A summary from its parts.
    public init(size: Int64 = 0, bucketCount: Int64 = 0, filterCount: Int64 = 0, insertedCount: Int64 = 0, deletedCount: Int64 = 0, bucketSize: Int64 = 0,
                expansionRate: Int64? = nil, maxIterations: Int64? = nil, fields: [RedisPair] = []) {
        self.size = size
        self.bucketCount = bucketCount
        self.filterCount = filterCount
        self.insertedCount = insertedCount
        self.deletedCount = deletedCount
        self.bucketSize = bucketSize
        self.expansionRate = expansionRate
        self.maxIterations = maxIterations
        self.fields = fields
    }
}

/// What `CMS.INFO` says about a count-min sketch.
public struct RedisCountMinInfo: Hashable, Sendable {
    /// Counters per row.
    public var width: Int64
    /// Rows.
    public var depth: Int64
    /// The total of every increment.
    public var count: Int64
    /// Every field the server sent, in its order.
    public var fields: [RedisPair]

    /// A summary from its parts.
    public init(width: Int64 = 0, depth: Int64 = 0, count: Int64 = 0, fields: [RedisPair] = []) {
        self.width = width
        self.depth = depth
        self.count = count
        self.fields = fields
    }
}

/// What `TOPK.INFO` says about a top-k list.
public struct RedisTopKInfo: Hashable, Sendable {
    /// How many of the most frequent items it keeps.
    public var k: Int64
    /// Counters per row.
    public var width: Int64
    /// Rows of counters.
    public var depth: Int64
    /// The probability of decaying a counter when items collide.
    public var decay: Double
    /// Every field the server sent, in its order.
    public var fields: [RedisPair]

    /// A summary from its parts.
    public init(k: Int64 = 0, width: Int64 = 0, depth: Int64 = 0, decay: Double = 0, fields: [RedisPair] = []) {
        self.k = k
        self.width = width
        self.depth = depth
        self.decay = decay
        self.fields = fields
    }
}

/// An item of a top-k list, with its estimated count when asked for.
public struct RedisTopKItem: Hashable, Sendable {
    /// The item.
    public var item: Data
    /// Its estimated count; nil when counts weren’t asked for.
    public var count: Int64?

    /// An item from its parts.
    public init(item: Data, count: Int64? = nil) {
        self.item = item
        self.count = count
    }
}

/// What `TDIGEST.INFO` says about a t-digest.
public struct RedisTDigestInfo: Hashable, Sendable {
    /// The trade-off between accuracy and memory: more is more accurate.
    public var compression: Int64
    /// How many nodes it holds before compressing.
    public var capacity: Int64
    /// Nodes already merged.
    public var mergedNodes: Int64
    /// Nodes waiting to be merged.
    public var unmergedNodes: Int64
    /// The weight of the merged nodes.
    public var mergedWeight: Double
    /// The weight of the nodes waiting to be merged.
    public var unmergedWeight: Double
    /// How many values were added; nil on versions that don’t say.
    public var observations: Int64?
    /// How many times it has compressed.
    public var totalCompressions: Int64
    /// Bytes; nil on versions that don’t say.
    public var memoryUsage: Int64?
    /// Every field the server sent, in its order.
    public var fields: [RedisPair]

    /// A summary from its parts.
    public init(compression: Int64 = 0, capacity: Int64 = 0, mergedNodes: Int64 = 0, unmergedNodes: Int64 = 0, mergedWeight: Double = 0, unmergedWeight: Double = 0,
                observations: Int64? = nil, totalCompressions: Int64 = 0, memoryUsage: Int64? = nil, fields: [RedisPair] = []) {
        self.compression = compression
        self.capacity = capacity
        self.mergedNodes = mergedNodes
        self.unmergedNodes = unmergedNodes
        self.mergedWeight = mergedWeight
        self.unmergedWeight = unmergedWeight
        self.observations = observations
        self.totalCompressions = totalCompressions
        self.memoryUsage = memoryUsage
        self.fields = fields
    }
}

// MARK: Edits

/// An amount to add to an item’s count (`CMS.INCRBY`).
public struct RedisCountMinIncrement: Hashable, Sendable {
    /// The item.
    public var item: Data
    /// How much to add to its count.
    public var amount: Int64

    /// An increment from its parts.
    public init(item: Data, amount: Int64) {
        self.item = item
        self.amount = amount
    }
}

/// An amount to add to an item’s count in a top-k list (`TOPK.INCRBY`).
public struct RedisTopKIncrement: Hashable, Sendable {
    /// The item.
    public var item: Data
    /// How much to add to its count.
    public var amount: Int64

    /// An increment from its parts.
    public init(item: Data, amount: Int64) {
        self.item = item
        self.amount = amount
    }
}

/// What making a Bloom or cuckoo filter, count-min sketch, top-k list or t-digest did.
public struct RedisProbabilisticCreation: Hashable, Sendable {
    /// Why the time to live couldn’t be set, when it couldn’t: the key was made without one.
    public var expiryError: RedisError?

    /// What making the key did.
    public init(expiryError: RedisError? = nil) {
        self.expiryError = expiryError
    }
}

/// Why a call on a Bloom or cuckoo filter, count-min sketch, top-k list or t-digest couldn’t go ahead.
public enum RedisProbabilisticError: Error, Hashable, Sendable, LocalizedError {
    /// The server has none of these types.
    case unavailable
    /// The key exists already, so it can’t be made.
    case keyExists(RedisKey)
    /// A setting outside what the type takes.
    case invalidSetting(String)
    /// The time to live isn’t one Redis takes.
    case invalidTTL(String)

    /// The reason as a sentence, with advice where there is some.
    public var errorDescription: String? {
        switch self {
        case .unavailable:
            "This server doesn’t have Bloom and cuckoo filters, count-min sketches, top-k lists or t-digests. They need Redis 8, or the probabilistic module loaded on an older server."
        case .keyExists(let key): "The key “\(key.text)” exists already. Choose another name."
        case .invalidSetting(let reason): reason
        case .invalidTTL(let reason): reason
        }
    }
}

// MARK: Shared

/// Sending and reading what the five probabilistic types have in common.
enum RedisProbabilisticCommands {
    /// Sends a command, turning “unknown command” into `RedisProbabilisticError.unavailable`.
    static func send(_ command: RedisCommand, session: any RedisSession, database: Int) async throws -> RedisValue {
        do {
            return try await session.send(command, database: database)
        } catch where RedisModuleKeyReply.isUnknownCommand(error) {
            throw RedisProbabilisticError.unavailable
        }
    }

    /// Makes a key with `command`, refusing a name that’s taken (`EXISTS` first), then sets its time to live.
    static func create(_ key: RedisKey, with command: RedisCommand, ttl: Int?, session: any RedisSession,
                       database: Int) async throws -> RedisProbabilisticCreation {
        if let problem = RedisModuleKeyWrites.ttlProblem(ttl) { throw RedisProbabilisticError.invalidTTL(problem) }
        if try await RedisModuleKeyWrites.exists(key, session: session, database: database) { throw RedisProbabilisticError.keyExists(key) }
        _ = try await send(command, session: session, database: database)
        return RedisProbabilisticCreation(expiryError: await RedisModuleKeyWrites.applyTTL(ttl, to: key, session: session, database: database))
    }

    /// A `*.INFO` reply’s fields: a map in RESP3, a flat list in RESP2.
    static func fields(_ reply: RedisValue, _ what: String) throws -> [RedisPair] {
        try RedisModuleKeyReply.required(reply.pairs, what)
    }

    /// The value of a field, matched without regard to case.
    static func field(_ name: String, in fields: [RedisPair]) -> RedisValue? {
        fields.first { $0.key.string?.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// A list of yes-or-no replies (integers in RESP2, booleans in RESP3).
    static func flags(_ reply: RedisValue, count: Int) throws -> [Bool] {
        guard let items = reply.elements, items.count == count else { throw RedisModuleKeyReply.invalid("answers") }
        return try items.map { item in
            if let error = item.error { throw error }
            return item.bool ?? ((item.int ?? 0) > 0)
        }
    }

    /// A list of counts.
    static func counts(_ reply: RedisValue, count: Int) throws -> [Int64] {
        guard let items = reply.elements, items.count == count else { throw RedisModuleKeyReply.invalid("counts") }
        return try items.map { item in
            if let error = item.error { throw error }
            return try RedisModuleKeyReply.required(item.int, "count")
        }
    }

    /// A list of doubles (bulk strings in RESP2, doubles in RESP3; `nan` for an empty t-digest).
    static func doubles(_ reply: RedisValue, count: Int) throws -> [Double] {
        guard let items = reply.elements, items.count == count else { throw RedisModuleKeyReply.invalid("values") }
        return try items.map { try RedisModuleKeyReply.required($0.double, "value") }
    }

    /// Checks that a probability is between 0 and 1, both excluded.
    static func checkFraction(_ value: Double, _ name: String) throws {
        guard value > 0, value < 1 else { throw RedisProbabilisticError.invalidSetting("\(name) must be between 0 and 1.") }
    }

    /// Checks that a size is at least 1.
    static func checkPositive(_ value: Int64, _ name: String) throws {
        guard value > 0 else { throw RedisProbabilisticError.invalidSetting("\(name) must be at least 1.") }
    }
}
