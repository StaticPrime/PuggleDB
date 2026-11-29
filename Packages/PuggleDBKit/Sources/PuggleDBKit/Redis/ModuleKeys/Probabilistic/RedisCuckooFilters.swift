import Foundation

/// Cuckoo filter keys in one logical database: their summary, adding, checking, counting and deleting items, and
/// making one. Unlike a Bloom filter, a cuckoo filter can delete items; a filter left empty stays. Items are bytes. A
/// server without the type throws `RedisProbabilisticError.unavailable`.
public struct RedisCuckooFilters: Sendable {
    /// The session commands go through.
    public let session: any RedisSession
    /// The logical database the keys are in.
    public let database: Int

    /// Works with cuckoo filter keys in `database`, through `session`.
    public init(session: any RedisSession, database: Int) {
        self.session = session
        self.database = database
    }

    /// The filter’s size, buckets, sub-filters, items inserted and deleted, and settings (`CF.INFO`).
    public func info(of key: RedisKey) async throws -> RedisCuckooInfo {
        let fields = try RedisProbabilisticCommands.fields(try await send("CF.INFO", key), "cuckoo filter info")
        func number(_ name: String) -> Int64? { RedisProbabilisticCommands.field(name, in: fields)?.int }
        return RedisCuckooInfo(size: number("Size") ?? 0, bucketCount: number("Number of buckets") ?? 0, filterCount: number("Number of filters") ?? 0,
                               insertedCount: number("Number of items inserted") ?? 0, deletedCount: number("Number of items deleted") ?? 0,
                               bucketSize: number("Bucket size") ?? 0, expansionRate: number("Expansion rate"), maxIterations: number("Max iterations"),
                               fields: fields)
    }

    /// Adds an item (`CF.ADD`), even when it’s there already (a cuckoo filter counts copies).
    @discardableResult
    public func add(_ item: Data, to key: RedisKey) async throws -> Bool {
        flag(try await send("CF.ADD", key, [RedisArgument(item)]))
    }

    /// Adds an item only when it’s probably not there (`CF.ADDNX`); false when it probably was.
    @discardableResult
    public func addIfMissing(_ item: Data, to key: RedisKey) async throws -> Bool {
        flag(try await send("CF.ADDNX", key, [RedisArgument(item)]))
    }

    /// Whether an item was probably added (`CF.EXISTS`); false is certain.
    public func contains(_ item: Data, in key: RedisKey) async throws -> Bool {
        flag(try await send("CF.EXISTS", key, [RedisArgument(item)]))
    }

    /// Roughly how many copies of an item the filter holds (`CF.COUNT`).
    public func count(of item: Data, in key: RedisKey) async throws -> Int64 {
        try RedisModuleKeyReply.required(try await send("CF.COUNT", key, [RedisArgument(item)]).int, "count")
    }

    /// Deletes one copy of an item (`CF.DEL`); false when it wasn’t found. The filter stays, even when it’s left empty.
    @discardableResult
    public func delete(_ item: Data, from key: RedisKey) async throws -> Bool {
        flag(try await send("CF.DEL", key, [RedisArgument(item)]))
    }

    /// Makes an empty filter (`CF.RESERVE key capacity [BUCKETSIZE n] [MAXITERATIONS n] [EXPANSION n]`), refusing a
    /// name that’s taken; then sets the time to live.
    public func create(_ key: RedisKey, capacity: Int64, bucketSize: Int64? = nil, maxIterations: Int64? = nil, expansion: Int64? = nil,
                       ttl: Int? = nil) async throws -> RedisProbabilisticCreation {
        try RedisProbabilisticCommands.checkPositive(capacity, "The capacity")
        var arguments: [RedisArgument] = [RedisArgument(key.bytes), RedisArgument(capacity)]
        if let bucketSize {
            try RedisProbabilisticCommands.checkPositive(bucketSize, "The bucket size")
            arguments += ["BUCKETSIZE", RedisArgument(bucketSize)]
        }
        if let maxIterations {
            try RedisProbabilisticCommands.checkPositive(maxIterations, "The number of iterations")
            arguments += ["MAXITERATIONS", RedisArgument(maxIterations)]
        }
        if let expansion { arguments += ["EXPANSION", RedisArgument(expansion)] }
        return try await RedisProbabilisticCommands.create(key, with: RedisCommand("CF.RESERVE", arguments: arguments), ttl: ttl,
                                                           session: session, database: database)
    }

    private func flag(_ reply: RedisValue) -> Bool {
        reply.bool ?? ((reply.int ?? 0) > 0)
    }

    private func send(_ name: String, _ key: RedisKey, _ more: [RedisArgument] = []) async throws -> RedisValue {
        try await RedisProbabilisticCommands.send(RedisCommand(name, arguments: [RedisArgument(key.bytes)] + more), session: session, database: database)
    }
}
