import Foundation

/// T-digest keys in one logical database: their summary, adding values, and estimating quantiles, cumulative
/// fractions, ranks, the smallest and largest values and trimmed means; and making one. A server without the type
/// throws `RedisProbabilisticError.unavailable`.
public struct RedisTDigests: Sendable {
    /// The session commands go through.
    public let session: any RedisSession
    /// The logical database the keys are in.
    public let database: Int

    /// Works with t-digest keys in `database`, through `session`.
    public init(session: any RedisSession, database: Int) {
        self.session = session
        self.database = database
    }

    /// The digest’s compression, capacity, nodes, weights, observations and memory (`TDIGEST.INFO`).
    public func info(of key: RedisKey) async throws -> RedisTDigestInfo {
        let fields = try RedisProbabilisticCommands.fields(try await send("TDIGEST.INFO", key), "t-digest info")
        func field(_ name: String) -> RedisValue? { RedisProbabilisticCommands.field(name, in: fields) }
        return RedisTDigestInfo(compression: field("Compression")?.int ?? 0, capacity: field("Capacity")?.int ?? 0,
                                mergedNodes: field("Merged nodes")?.int ?? 0, unmergedNodes: field("Unmerged nodes")?.int ?? 0,
                                mergedWeight: field("Merged weight")?.double ?? 0, unmergedWeight: field("Unmerged weight")?.double ?? 0,
                                observations: field("Observations")?.int, totalCompressions: field("Total compressions")?.int ?? 0,
                                memoryUsage: field("Memory usage")?.int, fields: fields)
    }

    /// Adds values (`TDIGEST.ADD`).
    public func add(_ values: [Double], to key: RedisKey) async throws {
        guard !values.isEmpty else { return }
        _ = try await send("TDIGEST.ADD", key, values.map { RedisArgument($0) })
    }

    /// The estimated value at each quantile, a fraction from 0 to 1 (`TDIGEST.QUANTILE`); NaN for an empty digest.
    public func quantiles(_ fractions: [Double], in key: RedisKey) async throws -> [Double] {
        guard !fractions.isEmpty else { return [] }
        return try RedisProbabilisticCommands.doubles(try await send("TDIGEST.QUANTILE", key, fractions.map { RedisArgument($0) }), count: fractions.count)
    }

    /// The estimated fraction of values at or below each value (`TDIGEST.CDF`); NaN for an empty digest.
    public func cumulativeFractions(of values: [Double], in key: RedisKey) async throws -> [Double] {
        guard !values.isEmpty else { return [] }
        return try RedisProbabilisticCommands.doubles(try await send("TDIGEST.CDF", key, values.map { RedisArgument($0) }), count: values.count)
    }

    /// The smallest value added (`TDIGEST.MIN`); nil for an empty digest.
    public func minimum(of key: RedisKey) async throws -> Double? {
        let value = try await send("TDIGEST.MIN", key).double
        return value?.isNaN == true ? nil : value
    }

    /// The largest value added (`TDIGEST.MAX`); nil for an empty digest.
    public func maximum(of key: RedisKey) async throws -> Double? {
        let value = try await send("TDIGEST.MAX", key).double
        return value?.isNaN == true ? nil : value
    }

    /// Each value’s estimated rank, counted from the smallest (`TDIGEST.RANK`): -1 below the smallest value, the number
    /// of values above the largest, -2 for an empty digest.
    public func ranks(of values: [Double], in key: RedisKey) async throws -> [Int64] {
        guard !values.isEmpty else { return [] }
        return try RedisProbabilisticCommands.counts(try await send("TDIGEST.RANK", key, values.map { RedisArgument($0) }), count: values.count)
    }

    /// Each value’s estimated rank, counted from the largest (`TDIGEST.REVRANK`).
    public func reverseRanks(of values: [Double], in key: RedisKey) async throws -> [Int64] {
        guard !values.isEmpty else { return [] }
        return try RedisProbabilisticCommands.counts(try await send("TDIGEST.REVRANK", key, values.map { RedisArgument($0) }), count: values.count)
    }

    /// The estimated value at each rank, counted from the smallest (`TDIGEST.BYRANK`).
    public func values(atRanks ranks: [Int64], in key: RedisKey) async throws -> [Double] {
        guard !ranks.isEmpty else { return [] }
        return try RedisProbabilisticCommands.doubles(try await send("TDIGEST.BYRANK", key, ranks.map { RedisArgument($0) }), count: ranks.count)
    }

    /// The mean of the values between two quantiles (`TDIGEST.TRIMMED_MEAN`); nil for an empty digest.
    public func trimmedMean(of key: RedisKey, from low: Double, to high: Double) async throws -> Double? {
        guard low >= 0, high <= 1, low < high else {
            throw RedisProbabilisticError.invalidSetting("The quantiles must be from 0 to 1, the first smaller than the second.")
        }
        let value = try await send("TDIGEST.TRIMMED_MEAN", key, [RedisArgument(low), RedisArgument(high)]).double
        return value?.isNaN == true ? nil : value
    }

    /// Makes an empty digest (`TDIGEST.CREATE key [COMPRESSION n]`), refusing a name that’s taken; then sets the time
    /// to live.
    public func create(_ key: RedisKey, compression: Int64? = nil, ttl: Int? = nil) async throws -> RedisProbabilisticCreation {
        var arguments: [RedisArgument] = [RedisArgument(key.bytes)]
        if let compression {
            try RedisProbabilisticCommands.checkPositive(compression, "The compression")
            arguments += ["COMPRESSION", RedisArgument(compression)]
        }
        return try await RedisProbabilisticCommands.create(key, with: RedisCommand("TDIGEST.CREATE", arguments: arguments), ttl: ttl,
                                                           session: session, database: database)
    }

    private func send(_ name: String, _ key: RedisKey, _ more: [RedisArgument] = []) async throws -> RedisValue {
        try await RedisProbabilisticCommands.send(RedisCommand(name, arguments: [RedisArgument(key.bytes)] + more), session: session, database: database)
    }
}
