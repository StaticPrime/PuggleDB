import Foundation

/// Graph keys (the graph module, which is no longer developed): only how many nodes one has, for the key details.
public struct RedisGraphKeys: Sendable {
    /// The read-only query that counts a graph’s nodes.
    static let nodeCountQuery = "MATCH (n) RETURN count(n)"

    /// The session commands go through.
    public let session: any RedisSession
    /// The logical database the keys are in.
    public let database: Int

    /// Works with graph keys in `database`, through `session`.
    public init(session: any RedisSession, database: Int) {
        self.session = session
        self.database = database
    }

    /// How many nodes the graph has (`GRAPH.RO_QUERY key "MATCH (n) RETURN count(n)"`, which only reads, so it works on
    /// replicas and read-only connections too).
    public func nodeCount(of key: RedisKey) async throws -> Int64 {
        let reply: RedisValue
        do {
            reply = try await session.send(RedisCommand("GRAPH.RO_QUERY", RedisArgument(key.bytes), RedisArgument(Self.nodeCountQuery)), database: database)
        } catch where RedisModuleKeyReply.isUnknownCommand(error) {
            throw RedisGraphKeyError.unavailable
        }
        return try Self.count(from: reply)
    }

    /// The count in a query reply, `[header, rows, statistics]`: the first cell of the first row, a number in the
    /// plain form, or `[type, number]` in the compact one.
    static func count(from reply: RedisValue) throws -> Int64 {
        guard let parts = reply.elements, parts.count >= 2, let row = parts[1].elements?.first, let cell = row.elements?.first else {
            throw RedisModuleKeyReply.invalid("node count")
        }
        if let number = cell.int { return number }
        if let pair = cell.elements, pair.count == 2, let number = pair[1].int { return number }
        throw RedisModuleKeyReply.invalid("node count")
    }
}

/// Why a graph call couldn’t go ahead.
public enum RedisGraphKeyError: Error, Hashable, Sendable, LocalizedError {
    /// The server has no graph module.
    case unavailable

    /// The reason as a sentence, with advice where there is some.
    public var errorDescription: String? {
        switch self {
        case .unavailable: "This server doesn’t have the graph module, so its graph keys can’t be read."
        }
    }
}
