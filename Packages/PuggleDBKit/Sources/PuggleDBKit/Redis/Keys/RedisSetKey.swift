import Foundation

/// One page of a set’s members.
public struct RedisSetPage: Hashable, Sendable {
    /// The page’s members, each once.
    public var members: [Data]
    /// Where “Load more” continues from; nil when the set has been read to its end.
    public var nextCursor: String?
    /// The set’s members when the page was read (`SCARD`).
    public var length: Int

    public init(members: [Data], nextCursor: String?, length: Int) {
        self.members = members
        self.nextCursor = nextCursor
        self.length = length
    }

    /// Whether the set has been read to its end.
    public var isComplete: Bool { nextCursor == nil }
}

/// Reads and changes a set key: its members a page at a time with `SSCAN`, adding and removing them.
public struct RedisSetKey: Sendable {
    /// Members a page holds, and each `SSCAN` call’s COUNT.
    public static let pageSize = 500
    /// Members a page looks at before it stops without filling up (“Load more” goes on).
    public static let scanBudget = 10_000

    /// The set’s name.
    public let key: RedisKey
    let access: RedisKeyAccess

    public init(session: any RedisSession, database: Int, key: RedisKey) {
        self.key = key
        access = RedisKeyAccess(session: session, database: database, key: key, type: .set)
    }

    /// The set’s members (`SCARD`).
    public func length() async throws -> Int {
        try await access.expectLength(try await access.pipeline([access.command("SCARD")]).first ?? .null)
    }

    /// A page of members that match `pattern`, from `cursor` (nil for the start): `SSCAN … MATCH … COUNT 500`, called
    /// until the page has `pageSize` members, the set ends, or `budget` members have been looked at. A pattern without
    /// glob characters names one member, checked with `SISMEMBER`. A page has each member once.
    public func members(matching pattern: RedisPattern = .all, after cursor: String? = nil, pageSize: Int = RedisSetKey.pageSize,
                        budget: Int = RedisSetKey.scanBudget) async throws -> RedisSetPage {
        if let member = pattern.exactName?.bytes {
            let replies = try await access.pipeline([access.command("SCARD"), access.command("SISMEMBER", RedisArgument(member))])
            guard replies.count == 2 else { throw DatabaseError.invalidReply(InvalidReplyError(field: "SISMEMBER")) }
            let length = try await access.expectLength(replies[0])
            let isMember = try await access.checked(replies[1]).int == 1
            return RedisSetPage(members: isMember ? [member] : [], nextCursor: nil, length: length)
        }
        let count = max(pageSize, 1)
        var position = cursor ?? "0"
        var members: [Data] = []
        var seen = Set<Data>()
        var examined = 0
        var length = 0
        var isFirst = true
        repeat {
            try Task.checkCancellation()
            let scan = access.command("SSCAN", arguments: RedisKeyReplies.scanArguments(cursor: position, pattern: pattern, count: count))
            let replies = try await access.pipeline(isFirst ? [access.command("SCARD"), scan] : [scan])
            guard let last = replies.last else { throw DatabaseError.invalidReply(InvalidReplyError(field: "SSCAN")) }
            if isFirst { length = try await access.expectLength(replies[0]) }
            let (next, items) = try RedisKeyReplies.scan(try await access.checked(last))
            for item in items {
                if let member = item.data, seen.insert(member).inserted { members.append(member) }
            }
            position = next
            examined += count
            isFirst = false
        } while position != "0" && members.count < count && examined < max(budget, count)
        return RedisSetPage(members: members, nextCursor: position == "0" ? nil : position, length: length)
    }

    // MARK: Changing

    /// Adds members (`SADD`); ones already there stay as they are. Returns how many were new. Refuses with
    /// `RedisKeyError.keyNotFound` rather than bring back a set deleted meanwhile.
    @discardableResult
    public func add(_ members: [Data]) async throws -> Int {
        try access.requireWritable()
        guard !members.isEmpty else { throw RedisKeyError.invalidInput("Add at least one member.") }
        try await access.expectType(try await access.send(access.command("TYPE")))
        let reply = try await access.send(access.command("SADD", arguments: RedisKeyReplies.arguments(members)))
        return Int(reply.int ?? 0)
    }

    /// Removes members (`SREM`). Removing the last ones deletes the set, which the result says.
    public func remove(_ members: [Data]) async throws -> RedisKeyElementRemoval {
        try access.requireWritable()
        guard !members.isEmpty else { return RedisKeyElementRemoval(removed: 0, keyDeleted: false) }
        return try await access.removal(access.command("SREM", arguments: RedisKeyReplies.arguments(members)))
    }
}
