import Foundation

/// Bloom filter keys in one logical database: their summary, adding items and checking for them (an answer of no is
/// certain, yes is probable), and making one. Items are bytes. A server without the type throws
/// `RedisProbabilisticError.unavailable`.
public struct RedisBloomFilters: Sendable {
    /// The session commands go through.
    public let session: any RedisSession
    /// The logical database the keys are in.
    public let database: Int

    /// Works with Bloom filter keys in `database`, through `session`.
    public init(session: any RedisSession, database: Int) {
        self.session = session
        self.database = database
    }

    /// The filter’s capacity, size, sub-filters, items and expansion rate (`BF.INFO`).
    public func info(of key: RedisKey) async throws -> RedisBloomInfo {
        let fields = try RedisProbabilisticCommands.fields(try await send("BF.INFO", key), "Bloom filter info")
        func number(_ name: String) -> Int64? { RedisProbabilisticCommands.field(name, in: fields)?.int }
        return RedisBloomInfo(capacity: number("Capacity") ?? 0, size: number("Size") ?? 0, filterCount: number("Number of filters") ?? 0,
                              itemCount: number("Number of items inserted") ?? 0, expansionRate: number("Expansion rate"), fields: fields)
    }

    /// Adds an item (`BF.ADD`); false when it was probably there already. Adding to a key that doesn’t exist makes a
    /// filter with the server’s defaults.
    @discardableResult
    public func add(_ item: Data, to key: RedisKey) async throws -> Bool {
        let reply = try await send("BF.ADD", key, [RedisArgument(item)])
        return reply.bool ?? ((reply.int ?? 0) > 0)
    }

    /// Adds items (`BF.MADD`); for each, false when it was probably there already.
    @discardableResult
    public func add(_ items: [Data], to key: RedisKey) async throws -> [Bool] {
        guard !items.isEmpty else { return [] }
        return try RedisProbabilisticCommands.flags(try await send("BF.MADD", key, items.map { RedisArgument($0) }), count: items.count)
    }

    /// Whether an item was probably added (`BF.EXISTS`); false is certain.
    public func contains(_ item: Data, in key: RedisKey) async throws -> Bool {
        let reply = try await send("BF.EXISTS", key, [RedisArgument(item)])
        return reply.bool ?? ((reply.int ?? 0) > 0)
    }

    /// Whether each item was probably added (`BF.MEXISTS`).
    public func contains(_ items: [Data], in key: RedisKey) async throws -> [Bool] {
        guard !items.isEmpty else { return [] }
        return try RedisProbabilisticCommands.flags(try await send("BF.MEXISTS", key, items.map { RedisArgument($0) }), count: items.count)
    }

    /// Makes an empty filter (`BF.RESERVE key errorRate capacity [EXPANSION n] [NONSCALING]`) for `capacity` items with
    /// a false-positive rate of `errorRate` (between 0 and 1), refusing a name that’s taken; then sets the time to live.
    /// `expansion` is how much bigger each sub-filter is when it grows; a filter that doesn’t scale can’t grow.
    public func create(_ key: RedisKey, errorRate: Double, capacity: Int64, expansion: Int64? = nil, nonScaling: Bool = false,
                       ttl: Int? = nil) async throws -> RedisProbabilisticCreation {
        try RedisProbabilisticCommands.checkFraction(errorRate, "The error rate")
        try RedisProbabilisticCommands.checkPositive(capacity, "The capacity")
        var arguments: [RedisArgument] = [RedisArgument(key.bytes), RedisArgument(errorRate), RedisArgument(capacity)]
        if nonScaling {
            arguments.append("NONSCALING")
        } else if let expansion {
            try RedisProbabilisticCommands.checkPositive(expansion, "The expansion rate")
            arguments += ["EXPANSION", RedisArgument(expansion)]
        }
        return try await RedisProbabilisticCommands.create(key, with: RedisCommand("BF.RESERVE", arguments: arguments), ttl: ttl,
                                                           session: session, database: database)
    }

    private func send(_ name: String, _ key: RedisKey, _ more: [RedisArgument] = []) async throws -> RedisValue {
        try await RedisProbabilisticCommands.send(RedisCommand(name, arguments: [RedisArgument(key.bytes)] + more), session: session, database: database)
    }
}
