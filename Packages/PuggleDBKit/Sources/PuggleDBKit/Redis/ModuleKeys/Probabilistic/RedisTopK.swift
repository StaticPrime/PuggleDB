import Foundation

/// Top-k list keys in one logical database: their summary, the items they keep (with estimated counts), adding items
/// and checking for them, and making one. Items are bytes. A server without the type throws
/// `RedisProbabilisticError.unavailable`.
public struct RedisTopK: Sendable {
    /// The session commands go through.
    public let session: any RedisSession
    /// The logical database the keys are in.
    public let database: Int

    /// Works with top-k list keys in `database`, through `session`.
    public init(session: any RedisSession, database: Int) {
        self.session = session
        self.database = database
    }

    /// The list’s k, width, depth and decay (`TOPK.INFO`).
    public func info(of key: RedisKey) async throws -> RedisTopKInfo {
        let fields = try RedisProbabilisticCommands.fields(try await send("TOPK.INFO", key), "top-k info")
        func field(_ name: String) -> RedisValue? { RedisProbabilisticCommands.field(name, in: fields) }
        return RedisTopKInfo(k: field("k")?.int ?? 0, width: field("width")?.int ?? 0, depth: field("depth")?.int ?? 0,
                             decay: field("decay")?.double ?? 0, fields: fields)
    }

    /// The items the list keeps, most frequent first, with their estimated counts when `withCounts` asks
    /// (`TOPK.LIST [WITHCOUNT]`).
    public func items(of key: RedisKey, withCounts: Bool = true) async throws -> [RedisTopKItem] {
        let reply = try await send("TOPK.LIST", key, withCounts ? ["WITHCOUNT"] : [])
        guard let values = reply.elements else { throw RedisModuleKeyReply.invalid("top-k items") }
        if withCounts {
            guard values.count.isMultiple(of: 2) else { throw RedisModuleKeyReply.invalid("top-k counts") }
            return try stride(from: 0, to: values.count, by: 2).map { index in
                RedisTopKItem(item: try RedisModuleKeyReply.required(values[index].data, "item"), count: values[index + 1].int)
            }
        }
        return try values.map { RedisTopKItem(item: try RedisModuleKeyReply.required($0.data, "item")) }
    }

    /// Adds items (`TOPK.ADD`) and returns, for each, the item it pushed out of the list, if any.
    @discardableResult
    public func add(_ items: [Data], to key: RedisKey) async throws -> [Data?] {
        guard !items.isEmpty else { return [] }
        return try expelled(try await send("TOPK.ADD", key, items.map { RedisArgument($0) }), count: items.count)
    }

    /// Adds to items’ counts (`TOPK.INCRBY key item amount …`) and returns, for each, the item it pushed out of the
    /// list, if any.
    @discardableResult
    public func increment(_ increments: [RedisTopKIncrement], in key: RedisKey) async throws -> [Data?] {
        guard !increments.isEmpty else { return [] }
        let arguments = increments.flatMap { [RedisArgument($0.item), RedisArgument($0.amount)] }
        return try expelled(try await send("TOPK.INCRBY", key, arguments), count: increments.count)
    }

    /// Whether each item is among the top k (`TOPK.QUERY`).
    public func contains(_ items: [Data], in key: RedisKey) async throws -> [Bool] {
        guard !items.isEmpty else { return [] }
        return try RedisProbabilisticCommands.flags(try await send("TOPK.QUERY", key, items.map { RedisArgument($0) }), count: items.count)
    }

    /// Makes an empty list keeping the `k` most frequent items (`TOPK.RESERVE key k [width depth decay]`), refusing a
    /// name that’s taken; then sets the time to live. Width, depth and decay go together: all three or none (the
    /// server’s defaults).
    public func create(_ key: RedisKey, k: Int64, width: Int64? = nil, depth: Int64? = nil, decay: Double? = nil,
                       ttl: Int? = nil) async throws -> RedisProbabilisticCreation {
        try RedisProbabilisticCommands.checkPositive(k, "k")
        var arguments: [RedisArgument] = [RedisArgument(key.bytes), RedisArgument(k)]
        switch (width, depth, decay) {
        case (nil, nil, nil): break
        case (let width?, let depth?, let decay?):
            try RedisProbabilisticCommands.checkPositive(width, "The width")
            try RedisProbabilisticCommands.checkPositive(depth, "The depth")
            guard decay > 0, decay <= 1 else { throw RedisProbabilisticError.invalidSetting("The decay must be more than 0 and at most 1.") }
            arguments += [RedisArgument(width), RedisArgument(depth), RedisArgument(decay)]
        default:
            throw RedisProbabilisticError.invalidSetting("Give the width, depth and decay together, or none of them.")
        }
        return try await RedisProbabilisticCommands.create(key, with: RedisCommand("TOPK.RESERVE", arguments: arguments), ttl: ttl,
                                                           session: session, database: database)
    }

    private func expelled(_ reply: RedisValue, count: Int) throws -> [Data?] {
        guard let items = reply.elements, items.count == count else { throw RedisModuleKeyReply.invalid("expelled items") }
        return try items.map { item in
            if let error = item.error { throw error }
            return item.isNull ? nil : item.data
        }
    }

    private func send(_ name: String, _ key: RedisKey, _ more: [RedisArgument] = []) async throws -> RedisValue {
        try await RedisProbabilisticCommands.send(RedisCommand(name, arguments: [RedisArgument(key.bytes)] + more), session: session, database: database)
    }
}
