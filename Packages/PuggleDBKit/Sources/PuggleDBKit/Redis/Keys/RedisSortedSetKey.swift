import Foundation

/// A sorted set’s member and its score. The score is kept as the server wrote it as well as a number, so it shows
/// exactly (`0.1` stays `0.1`, a long fraction keeps every digit), and as text it’s what’s sent.
public struct RedisSortedSetMember: Hashable, Sendable, Identifiable {
    /// The member’s value.
    public var member: Data
    /// Its score as a number, for sorting and arithmetic.
    public var score: Double
    /// The score as the server wrote it (RESP2), or as Redis writes a number (RESP3 sends a double): `3`, `1.5`, `inf`.
    public var scoreText: String

    /// A member with a score given as a number.
    public init(member: Data, score: Double) {
        self.member = member
        self.score = score
        scoreText = RedisArgument.text(score)
    }

    /// A member with a score given as text, as it was typed; nil when the text isn’t a score (see `score(from:)`).
    public init?(member: Data, scoreText: String) {
        let trimmed = scoreText.trimmingCharacters(in: .whitespaces)
        guard let score = Self.score(from: trimmed) else { return nil }
        self.member = member
        self.score = score
        self.scoreText = trimmed
    }

    init(member: Data, score: Double, scoreText: String) {
        self.member = member
        self.score = score
        self.scoreText = scoreText
    }

    /// The member’s value, which is unique in its set.
    public var id: Data { member }

    /// A score from text as Redis reads one: a decimal number, perhaps signed, with a fraction or an exponent (`3`,
    /// `-1.5`, `.5`, `2e10`), or `inf`, `+inf` or `-inf`. Nil for anything else, including `nan` and numbers too big
    /// for a double, which Redis refuses.
    public static func score(from text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        switch trimmed.lowercased() {
        case "inf", "+inf", "infinity", "+infinity": return .infinity
        case "-inf", "-infinity": return -.infinity
        default: break
        }
        guard isDecimal(trimmed), let value = Double(trimmed), value.isFinite else { return nil }
        return value
    }

    /// Whether text is a decimal number: an optional sign, digits with an optional point (at least one digit), and an
    /// optional exponent.
    static func isDecimal(_ text: String) -> Bool {
        var bytes = Array(text.utf8)[...]
        if let first = bytes.first, first == 0x2B || first == 0x2D { bytes = bytes.dropFirst() }
        var digits = 0
        var sawPoint = false
        while let byte = bytes.first {
            if byte >= 0x30, byte <= 0x39 {
                digits += 1
            } else if byte == 0x2E, !sawPoint {
                sawPoint = true
            } else {
                break
            }
            bytes = bytes.dropFirst()
        }
        guard digits > 0 else { return false }
        if let byte = bytes.first, byte == 0x65 || byte == 0x45 {
            bytes = bytes.dropFirst()
            if let sign = bytes.first, sign == 0x2B || sign == 0x2D { bytes = bytes.dropFirst() }
            guard !bytes.isEmpty, bytes.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return false }
            return true
        }
        return bytes.isEmpty
    }

    /// A member from a reply’s member and score, keeping the score’s text.
    static func from(_ member: RedisValue, _ score: RedisValue) -> RedisSortedSetMember? {
        guard let bytes = member.data, let value = score.double else { return nil }
        let text: String = if case .double(let double) = score { RedisArgument.text(double) } else { score.string ?? RedisArgument.text(value) }
        return RedisSortedSetMember(member: bytes, score: value, scoreText: text)
    }
}

/// One page of a sorted set’s members by rank.
public struct RedisSortedSetPage: Hashable, Sendable {
    /// The page’s members, in rank order.
    public var members: [RedisSortedSetMember]
    /// The rank of the page’s first member, counting from the lowest score (or the highest, when descending).
    public var offset: Int
    /// The sorted set’s members when the page was read (`ZCARD`).
    public var length: Int
    /// Whether the page goes from the highest score down.
    public var descending: Bool

    public init(members: [RedisSortedSetMember], offset: Int, length: Int, descending: Bool) {
        self.members = members
        self.offset = offset
        self.length = length
        self.descending = descending
    }

    /// Whether members come after the page.
    public var hasMore: Bool { offset + members.count < length }
}

/// One page of a search of a sorted set’s members by pattern, in the order `ZSCAN` finds them.
public struct RedisSortedSetSearchPage: Hashable, Sendable {
    /// The page’s members, each once.
    public var members: [RedisSortedSetMember]
    /// Where “Load more” continues from; nil when the search has reached the end.
    public var nextCursor: String?
    /// The sorted set’s members when the page was read (`ZCARD`).
    public var length: Int

    public init(members: [RedisSortedSetMember], nextCursor: String?, length: Int) {
        self.members = members
        self.nextCursor = nextCursor
        self.length = length
    }

    /// Whether the search has reached the end.
    public var isComplete: Bool { nextCursor == nil }
}

/// What adding members did, member by member.
public struct RedisSortedSetAddition: Hashable, Sendable {
    /// Members that were new.
    public var added: [Data]
    /// Members that were there already: left as they were, or given the new score when replacing.
    public var existing: [Data]

    public init(added: [Data], existing: [Data]) {
        self.added = added
        self.existing = existing
    }
}

/// Reads and changes a sorted set key: its members by rank a page at a time, or by pattern with `ZSCAN`; adding,
/// scoring and removing them.
public struct RedisSortedSetKey: Sendable {
    /// Members a page holds, and each `ZSCAN` call’s COUNT.
    public static let pageSize = 500
    /// Members a search page looks at before it stops without filling up (“Load more” goes on).
    public static let scanBudget = 10_000

    /// The sorted set’s name.
    public let key: RedisKey
    let access: RedisKeyAccess

    public init(session: any RedisSession, database: Int, key: RedisKey) {
        self.key = key
        access = RedisKeyAccess(session: session, database: database, key: key, type: .sortedSet)
    }

    /// The sorted set’s members (`ZCARD`).
    public func length() async throws -> Int {
        try await access.expectLength(try await access.pipeline([access.command("ZCARD")]).first ?? .null)
    }

    /// `count` members from rank `offset`, with their scores: lowest score first (`ZRANGE … WITHSCORES`), or highest
    /// first when `descending` (`ZRANGE … REV` on Redis 6.2 and later, else `ZREVRANGE`).
    public func members(from offset: Int = 0, count: Int = RedisSortedSetKey.pageSize, descending: Bool = false) async throws -> RedisSortedSetPage {
        guard offset >= 0, count > 0 else { throw RedisKeyError.invalidInput("A page starts at rank 0 or later and holds at least one member.") }
        let start = RedisArgument(offset)
        let stop = RedisArgument(offset + count - 1)
        let range: RedisCommand = if !descending {
            access.command("ZRANGE", start, stop, "WITHSCORES")
        } else if access.server.version >= RedisVersion(6, 2) {
            access.command("ZRANGE", start, stop, "REV", "WITHSCORES")
        } else {
            access.command("ZREVRANGE", start, stop, "WITHSCORES")
        }
        let replies = try await access.pipeline([access.command("ZCARD"), range])
        guard replies.count == 2 else { throw DatabaseError.invalidReply(InvalidReplyError(field: "ZRANGE")) }
        let length = try await access.expectLength(replies[0])
        let members = RedisKeyReplies.pairs(try await access.checked(replies[1])).compactMap { RedisSortedSetMember.from($0.0, $0.1) }
        return RedisSortedSetPage(members: members, offset: offset, length: length, descending: descending)
    }

    /// A page of members that match `pattern`, from `cursor` (nil for the start): `ZSCAN … MATCH … COUNT 500`, called
    /// until the page has `pageSize` members, the set ends, or `budget` members have been looked at. A pattern without
    /// glob characters names one member, read with `ZSCORE`.
    public func search(matching pattern: RedisPattern, after cursor: String? = nil, pageSize: Int = RedisSortedSetKey.pageSize,
                       budget: Int = RedisSortedSetKey.scanBudget) async throws -> RedisSortedSetSearchPage {
        if let member = pattern.exactName?.bytes {
            let replies = try await access.pipeline([access.command("ZCARD"), access.command("ZSCORE", RedisArgument(member))])
            guard replies.count == 2 else { throw DatabaseError.invalidReply(InvalidReplyError(field: "ZSCORE")) }
            let length = try await access.expectLength(replies[0])
            let score = try await access.checked(replies[1])
            let found = RedisSortedSetMember.from(.bulk(member), score)
            return RedisSortedSetSearchPage(members: found.map { [$0] } ?? [], nextCursor: nil, length: length)
        }
        let count = max(pageSize, 1)
        var position = cursor ?? "0"
        var members: [RedisSortedSetMember] = []
        var seen = Set<Data>()
        var examined = 0
        var length = 0
        var isFirst = true
        repeat {
            try Task.checkCancellation()
            let scan = access.command("ZSCAN", arguments: RedisKeyReplies.scanArguments(cursor: position, pattern: pattern, count: count))
            let replies = try await access.pipeline(isFirst ? [access.command("ZCARD"), scan] : [scan])
            guard let last = replies.last else { throw DatabaseError.invalidReply(InvalidReplyError(field: "ZSCAN")) }
            if isFirst { length = try await access.expectLength(replies[0]) }
            let (next, items) = try RedisKeyReplies.scan(try await access.checked(last))
            for (member, score) in RedisKeyReplies.pairs(.array(items)) {
                guard let found = RedisSortedSetMember.from(member, score), seen.insert(found.member).inserted else { continue }
                members.append(found)
            }
            position = next
            examined += count
            isFirst = false
        } while position != "0" && members.count < count && examined < max(budget, count)
        return RedisSortedSetSearchPage(members: members, nextCursor: position == "0" ? nil : position, length: length)
    }

    // MARK: Changing

    /// Adds members with their scores, sent as their `scoreText`: `ZADD … NX`, which leaves members that are there
    /// already as they were, unless `replacingScores` gives them the new score. Refuses with
    /// `RedisKeyError.keyNotFound` rather than bring back a sorted set deleted meanwhile.
    public func add(_ members: [RedisSortedSetMember], replacingScores: Bool = false) async throws -> RedisSortedSetAddition {
        try access.requireWritable()
        guard !members.isEmpty else { throw RedisKeyError.invalidInput("Add at least one member.") }
        try Self.checkScores(members)
        try await access.expectType(try await access.send(access.command("TYPE")))
        let commands = members.map { member in
            access.command("ZADD", arguments: (replacingScores ? [] : ["NX"]) + [RedisArgument(member.scoreText), RedisArgument(member.member)])
        }
        var addition = RedisSortedSetAddition(added: [], existing: [])
        for (member, reply) in zip(members, try await access.pipeline(commands)) {
            if try await access.checked(reply).int == 1 { addition.added.append(member.member) } else { addition.existing.append(member.member) }
        }
        return addition
    }

    /// Gives a member a new score, typed as text (`ZADD … XX`, so a member removed meanwhile isn’t brought back:
    /// `RedisKeyError.memberNotFound`). Returns the member with its score as the server has it now.
    public func setScore(_ score: String, of member: Data) async throws -> RedisSortedSetMember {
        guard let entry = RedisSortedSetMember(member: member, scoreText: score) else {
            throw RedisKeyError.invalidInput("“\(score)” isn’t a score. A score is a number, like 3, -1.5 or 2e10, or inf or -inf.")
        }
        return try await update(access.command("ZADD", "XX", RedisArgument(entry.scoreText), RedisArgument(member)), member: member)
    }

    /// Gives a member a new score.
    public func setScore(_ score: Double, of member: Data) async throws -> RedisSortedSetMember {
        guard !score.isNaN else { throw RedisKeyError.invalidInput("A score must be a number.") }
        return try await setScore(RedisArgument.text(score), of: member)
    }

    /// Adds `delta` to a member’s score (`ZADD … XX INCR`, so a member removed meanwhile isn’t brought back). Returns
    /// the member with its new score.
    public func increment(_ member: Data, by delta: Double) async throws -> RedisSortedSetMember {
        guard delta.isFinite else { throw RedisKeyError.invalidInput("An increment must be a finite number.") }
        return try await update(access.command("ZADD", "XX", "INCR", RedisArgument(delta), RedisArgument(member)), member: member)
    }

    /// Removes members (`ZREM`). Removing the last ones deletes the sorted set, which the result says.
    public func remove(_ members: [Data]) async throws -> RedisKeyElementRemoval {
        try access.requireWritable()
        guard !members.isEmpty else { return RedisKeyElementRemoval(removed: 0, keyDeleted: false) }
        return try await access.removal(access.command("ZREM", arguments: RedisKeyReplies.arguments(members)))
    }

    /// Runs a `ZADD … XX` with `ZSCORE` and `EXISTS` after it, and reads the member’s score as it is now.
    private func update(_ command: RedisCommand, member: Data) async throws -> RedisSortedSetMember {
        try access.requireWritable()
        let replies = try await access.pipeline([command, access.command("ZSCORE", RedisArgument(member)), access.command("EXISTS")])
        guard replies.count == 3 else { throw DatabaseError.invalidReply(InvalidReplyError(field: "ZSCORE")) }
        _ = try await access.checked(replies[0])
        let score = try await access.checked(replies[1])
        guard let updated = RedisSortedSetMember.from(.bulk(member), score) else {
            if replies[2].int == 0 { throw RedisKeyError.keyNotFound(key) }
            throw RedisKeyError.memberNotFound(key, member: member)
        }
        return updated
    }

    static func checkScores(_ members: [RedisSortedSetMember]) throws {
        if let bad = members.first(where: { $0.score.isNaN || score(fromText: $0.scoreText) == nil }) {
            throw RedisKeyError.invalidInput("“\(bad.scoreText)” isn’t a score. A score is a number, like 3, -1.5 or 2e10, or inf or -inf.")
        }
    }

    private static func score(fromText text: String) -> Double? { RedisSortedSetMember.score(from: text) }
}
