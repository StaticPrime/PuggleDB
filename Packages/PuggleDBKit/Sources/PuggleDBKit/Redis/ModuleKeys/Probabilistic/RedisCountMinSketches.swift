import Foundation

/// Count-min sketch keys in one logical database: their summary, adding to items’ counts and estimating them (an
/// estimate is never below the true count), and making one by dimensions or by error bounds. Items are bytes. A
/// server without the type throws `RedisProbabilisticError.unavailable`.
public struct RedisCountMinSketches: Sendable {
    /// The session commands go through.
    public let session: any RedisSession
    /// The logical database the keys are in.
    public let database: Int

    /// Works with count-min sketch keys in `database`, through `session`.
    public init(session: any RedisSession, database: Int) {
        self.session = session
        self.database = database
    }

    /// The sketch’s width, depth and total count (`CMS.INFO`).
    public func info(of key: RedisKey) async throws -> RedisCountMinInfo {
        let fields = try RedisProbabilisticCommands.fields(try await send("CMS.INFO", key), "count-min sketch info")
        func number(_ name: String) -> Int64? { RedisProbabilisticCommands.field(name, in: fields)?.int }
        return RedisCountMinInfo(width: number("width") ?? 0, depth: number("depth") ?? 0, count: number("count") ?? 0, fields: fields)
    }

    /// Adds to items’ counts (`CMS.INCRBY key item amount …`) and returns each new estimate.
    @discardableResult
    public func increment(_ increments: [RedisCountMinIncrement], in key: RedisKey) async throws -> [Int64] {
        guard !increments.isEmpty else { return [] }
        let arguments = increments.flatMap { [RedisArgument($0.item), RedisArgument($0.amount)] }
        return try RedisProbabilisticCommands.counts(try await send("CMS.INCRBY", key, arguments), count: increments.count)
    }

    /// Each item’s estimated count (`CMS.QUERY`).
    public func counts(of items: [Data], in key: RedisKey) async throws -> [Int64] {
        guard !items.isEmpty else { return [] }
        return try RedisProbabilisticCommands.counts(try await send("CMS.QUERY", key, items.map { RedisArgument($0) }), count: items.count)
    }

    /// Makes an empty sketch of `width` counters by `depth` rows (`CMS.INITBYDIM`), refusing a name that’s taken; then
    /// sets the time to live.
    public func create(_ key: RedisKey, width: Int64, depth: Int64, ttl: Int? = nil) async throws -> RedisProbabilisticCreation {
        try RedisProbabilisticCommands.checkPositive(width, "The width")
        try RedisProbabilisticCommands.checkPositive(depth, "The depth")
        return try await RedisProbabilisticCommands.create(key, with: RedisCommand("CMS.INITBYDIM", RedisArgument(key.bytes), RedisArgument(width), RedisArgument(depth)),
                                                           ttl: ttl, session: session, database: database)
    }

    /// Makes an empty sketch sized so estimates overshoot by at most `errorRate` of the total count (a fraction of 1)
    /// with probability 1 − `probability` (`CMS.INITBYPROB`), refusing a name that’s taken; then sets the time to live.
    public func create(_ key: RedisKey, errorRate: Double, probability: Double, ttl: Int? = nil) async throws -> RedisProbabilisticCreation {
        try RedisProbabilisticCommands.checkFraction(errorRate, "The error rate")
        try RedisProbabilisticCommands.checkFraction(probability, "The probability")
        return try await RedisProbabilisticCommands.create(key, with: RedisCommand("CMS.INITBYPROB", RedisArgument(key.bytes), RedisArgument(errorRate),
                                                                                    RedisArgument(probability)),
                                                           ttl: ttl, session: session, database: database)
    }

    private func send(_ name: String, _ key: RedisKey, _ more: [RedisArgument] = []) async throws -> RedisValue {
        try await RedisProbabilisticCommands.send(RedisCommand(name, arguments: [RedisArgument(key.bytes)] + more), session: session, database: database)
    }
}
