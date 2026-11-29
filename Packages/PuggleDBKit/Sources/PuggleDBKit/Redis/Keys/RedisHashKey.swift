import Foundation

/// A hash’s field and value, with the field’s own time to live when it was read or is to be set.
public struct RedisHashField: Hashable, Sendable, Identifiable {
    /// The field’s name.
    public var field: Data
    /// Its value.
    public var value: Data
    /// The field’s own time to live (Redis 7.4 and later): `.persistent` when it never expires, nil when it wasn’t read.
    /// Fields being added are given it when it’s `.expires`.
    public var ttl: RedisTTL?

    public init(field: Data, value: Data, ttl: RedisTTL? = nil) {
        self.field = field
        self.value = value
        self.ttl = ttl
    }

    /// The field’s name, which is unique in its hash.
    public var id: Data { field }
}

/// One page of a hash’s fields.
public struct RedisHashPage: Hashable, Sendable {
    /// The page’s fields, each once.
    public var fields: [RedisHashField]
    /// Where “Load more” continues from; nil when the hash has been read to its end.
    public var nextCursor: String?
    /// The hash’s fields when the page was read (`HLEN`).
    public var length: Int

    public init(fields: [RedisHashField], nextCursor: String?, length: Int) {
        self.fields = fields
        self.nextCursor = nextCursor
        self.length = length
    }

    /// Whether the hash has been read to its end.
    public var isComplete: Bool { nextCursor == nil }
}

/// What setting or removing fields’ times to live did, field by field.
public struct RedisHashTTLUpdate: Hashable, Sendable {
    /// Fields whose time to live was set or removed.
    public var updated: [Data] = []
    /// Fields deleted because their time to live was 0.
    public var deleted: [Data] = []
    /// Fields that weren’t there.
    public var missing: [Data] = []
    /// Fields left as they were: removing a time to live from a field without one.
    public var unchanged: [Data] = []
    /// Whether the hash is gone, its last fields deleted.
    public var keyDeleted = false

    public init(updated: [Data] = [], deleted: [Data] = [], missing: [Data] = [], unchanged: [Data] = [], keyDeleted: Bool = false) {
        self.updated = updated
        self.deleted = deleted
        self.missing = missing
        self.unchanged = unchanged
        self.keyDeleted = keyDeleted
    }
}

/// Reads and changes a hash key: its fields a page at a time with `HSCAN`, and on Redis 7.4 and later each field’s own
/// time to live.
public struct RedisHashKey: Sendable {
    /// Fields a page holds, and each `HSCAN` call’s COUNT.
    public static let pageSize = 500
    /// Fields a page looks at before it stops without filling up (“Load more” goes on).
    public static let scanBudget = 10_000

    /// The hash’s name.
    public let key: RedisKey
    let access: RedisKeyAccess

    public init(session: any RedisSession, database: Int, key: RedisKey) {
        self.key = key
        access = RedisKeyAccess(session: session, database: database, key: key, type: .hash)
    }

    /// Whether the server keeps a time to live for each field (Redis 7.4 and later).
    public var supportsFieldTTL: Bool { access.capabilities.hashFieldExpiration }

    /// The hash’s fields (`HLEN`).
    public func length() async throws -> Int {
        try await access.expectLength(try await access.pipeline([access.command("HLEN")]).first ?? .null)
    }

    /// A page of fields whose names match `pattern`, from `cursor` (nil for the start): `HSCAN … MATCH … COUNT 500`,
    /// called until the page has `pageSize` fields, the hash ends, or `budget` fields have been looked at, so a rare
    /// pattern on a huge hash doesn’t scan it all at once. A pattern without glob characters names one field, read with
    /// `HGET`. With `includeTTL` on a server that has them, the fields’ times to live come too (`HPTTL`). `HSCAN` can
    /// return a field twice across pages; a page has each once.
    public func fields(matching pattern: RedisPattern = .all, after cursor: String? = nil, pageSize: Int = RedisHashKey.pageSize,
                       budget: Int = RedisHashKey.scanBudget, includeTTL: Bool = true) async throws -> RedisHashPage {
        let wantsTTL = includeTTL && supportsFieldTTL
        if let field = pattern.exactName?.bytes {
            var commands = [access.command("HLEN"), access.command("HGET", RedisArgument(field))]
            if wantsTTL { commands.append(access.command("HPTTL", "FIELDS", 1, RedisArgument(field))) }
            let replies = try await access.pipeline(commands)
            guard replies.count == commands.count else { throw DatabaseError.invalidReply(InvalidReplyError(field: "HGET")) }
            let length = try await access.expectLength(replies[0])
            guard let value = try await access.checked(replies[1]).data else { return RedisHashPage(fields: [], nextCursor: nil, length: length) }
            let ttl = wantsTTL ? Self.ttls(from: replies[2], count: 1)[0] : nil
            return RedisHashPage(fields: [RedisHashField(field: field, value: value, ttl: ttl)], nextCursor: nil, length: length)
        }
        let count = max(pageSize, 1)
        var position = cursor ?? "0"
        var fields: [RedisHashField] = []
        var seen = Set<Data>()
        var examined = 0
        var length = 0
        var isFirst = true
        repeat {
            try Task.checkCancellation()
            let scan = access.command("HSCAN", arguments: RedisKeyReplies.scanArguments(cursor: position, pattern: pattern, count: count))
            let replies = try await access.pipeline(isFirst ? [access.command("HLEN"), scan] : [scan])
            guard let last = replies.last else { throw DatabaseError.invalidReply(InvalidReplyError(field: "HSCAN")) }
            if isFirst { length = try await access.expectLength(replies[0]) }
            let (next, items) = try RedisKeyReplies.scan(try await access.checked(last))
            for (name, value) in RedisKeyReplies.pairs(.array(items)) {
                guard let field = name.data, seen.insert(field).inserted else { continue }
                fields.append(RedisHashField(field: field, value: RedisKeyReplies.bytes(value)))
            }
            position = next
            examined += count
            isFirst = false
        } while position != "0" && fields.count < count && examined < max(budget, count)
        if wantsTTL, !fields.isEmpty {
            let ttls = try await ttls(of: fields.map(\.field))
            for index in fields.indices { fields[index].ttl = ttls[index] }
        }
        return RedisHashPage(fields: fields, nextCursor: position == "0" ? nil : position, length: length)
    }

    /// Fields’ times to live (`HPTTL`, Redis 7.4 and later), in the order given: nil for each when the server has none
    /// or won’t say, `.missing` for a field that isn’t there.
    public func ttls(of fields: [Data]) async throws -> [RedisTTL?] {
        guard supportsFieldTTL, !fields.isEmpty else { return Array(repeating: nil, count: fields.count) }
        let command = access.command("HPTTL", arguments: ["FIELDS", RedisArgument(fields.count)] + RedisKeyReplies.arguments(fields))
        let reply = try await access.pipeline([command]).first ?? .null
        return Self.ttls(from: reply, count: fields.count)
    }

    // MARK: Changing

    /// Sets fields’ values (`HSET`), adding the new ones and replacing the others, and gives each field whose `ttl` is
    /// `.expires` that time to live (`HPEXPIRE`, Redis 7.4 and later). Returns how many fields were new. Refuses with
    /// `RedisKeyError.keyNotFound` rather than bring back a hash deleted meanwhile.
    @discardableResult
    public func set(_ fields: [RedisHashField]) async throws -> Int {
        try access.requireWritable()
        guard !fields.isEmpty else { throw RedisKeyError.invalidInput("Add at least one field.") }
        let expiring = try Self.expiringFields(fields, supported: supportsFieldTTL)
        try await access.expectType(try await access.send(access.command("TYPE")))
        var commands = Self.setCommands(fields, access: access)
        let setCount = commands.count
        for (field, milliseconds) in expiring {
            commands.append(access.command("HPEXPIRE", RedisArgument(milliseconds), "FIELDS", 1, RedisArgument(field)))
        }
        let replies = try await access.pipeline(commands)
        var added = 0
        for (index, reply) in replies.enumerated() {
            let value = try await access.checked(reply)
            if index < setCount { added += Int(value.int ?? 0) }
        }
        return added
    }

    /// Changes one field’s value, keeping its time to live. Redis forgets a field’s time to live when its value is set,
    /// so on Redis 8 this is `HSETEX … KEEPTTL`; on Redis 7.4 (and on a server that reports 8 without knowing `HSETEX`)
    /// the expiry is read first (`HPEXPIRETIME`) and given back (`HPEXPIREAT`) in the pipeline that sets the value; older
    /// servers have no times to live on fields.
    public func setValue(_ value: Data, of field: Data) async throws {
        try access.requireWritable()
        if supportsFieldTTL, access.server.version >= RedisVersion(8) {
            try await access.expectType(try await access.send(access.command("TYPE")))
            do {
                _ = try await access.send(access.command("HSETEX", "KEEPTTL", "FIELDS", 1, RedisArgument(field), RedisArgument(value)))
                return
            } catch let error as RedisError where error.message.lowercased().contains("unknown command") {
                // Keeps the time to live the 7.4 way, below.
            }
        }
        if supportsFieldTTL {
            let before = try await access.pipeline([access.command("TYPE"), access.command("HPEXPIRETIME", "FIELDS", 1, RedisArgument(field))])
            guard before.count == 2 else { throw DatabaseError.invalidReply(InvalidReplyError(field: "HPEXPIRETIME")) }
            try await access.expectType(before[0])
            let expiresAt = before[1].elements?.first?.int ?? -1
            var commands = [access.command("HSET", RedisArgument(field), RedisArgument(value))]
            if expiresAt > 0 { commands.append(access.command("HPEXPIREAT", RedisArgument(expiresAt), "FIELDS", 1, RedisArgument(field))) }
            for reply in try await access.pipeline(commands) { _ = try await access.checked(reply) }
            return
        }
        try await access.expectType(try await access.send(access.command("TYPE")))
        _ = try await access.send(access.command("HSET", RedisArgument(field), RedisArgument(value)))
    }

    /// Deletes fields (`HDEL`). Deleting the last ones deletes the hash, which the result says.
    public func delete(_ fields: [Data]) async throws -> RedisKeyElementRemoval {
        try access.requireWritable()
        guard !fields.isEmpty else { return RedisKeyElementRemoval(removed: 0, keyDeleted: false) }
        return try await access.removal(access.command("HDEL", arguments: RedisKeyReplies.arguments(fields)))
    }

    /// Makes fields expire `seconds` from now (`HEXPIRE`, Redis 7.4 and later); 0 deletes them at once.
    public func setTTL(seconds: Int64, of fields: [Data]) async throws -> RedisHashTTLUpdate {
        guard (0...RedisKeyOperations.maximumTTLSeconds).contains(seconds) else {
            throw RedisKeyError.invalidInput("A time to live is a number of seconds from 0 to 2,147,483,647.")
        }
        return try await changeTTL("HEXPIRE", RedisArgument(seconds), of: fields)
    }

    /// Makes fields expire `milliseconds` from now (`HPEXPIRE`, Redis 7.4 and later); 0 deletes them at once.
    public func setTTL(milliseconds: Int64, of fields: [Data]) async throws -> RedisHashTTLUpdate {
        guard (0...(RedisKeyOperations.maximumTTLSeconds * 1000)).contains(milliseconds) else {
            throw RedisKeyError.invalidInput("A time to live is a number of milliseconds from 0 to 2,147,483,647,000.")
        }
        return try await changeTTL("HPEXPIRE", RedisArgument(milliseconds), of: fields)
    }

    /// Makes fields never expire (`HPERSIST`, Redis 7.4 and later).
    public func removeTTL(of fields: [Data]) async throws -> RedisHashTTLUpdate {
        try await changeTTL("HPERSIST", nil, of: fields)
    }

    private func changeTTL(_ name: String, _ time: RedisArgument?, of fields: [Data]) async throws -> RedisHashTTLUpdate {
        try access.requireWritable()
        guard supportsFieldTTL else { throw RedisKeyError.needsVersion(feature: "A time to live for hash fields", version: RedisVersion(7, 4)) }
        guard !fields.isEmpty else { return RedisHashTTLUpdate() }
        var arguments: [RedisArgument] = time.map { [$0] } ?? []
        arguments += ["FIELDS", RedisArgument(fields.count)] + RedisKeyReplies.arguments(fields)
        let replies = try await access.pipeline([access.command(name, arguments: arguments), access.command("EXISTS")])
        guard replies.count == 2 else { throw DatabaseError.invalidReply(InvalidReplyError(field: name)) }
        let codes = try await access.checked(replies[0]).elements ?? []
        var update = RedisHashTTLUpdate(keyDeleted: replies[1].int == 0)
        for (index, field) in fields.enumerated() {
            switch index < codes.count ? codes[index].int ?? -2 : -2 {
            case 1: update.updated.append(field)
            case 2: update.deleted.append(field)
            case -2: update.missing.append(field)
            default: update.unchanged.append(field)
            }
        }
        if update.keyDeleted, update.deleted.isEmpty { throw RedisKeyError.keyNotFound(key) }
        return update
    }

    // MARK: Helpers

    /// Times to live from an `HPTTL` reply, one per field.
    static func ttls(from reply: RedisValue, count: Int) -> [RedisTTL?] {
        guard let codes = reply.elements, codes.count == count else { return Array(repeating: nil, count: count) }
        return codes.map { $0.int.map { RedisTTL(pttlReply: $0) } }
    }

    /// The fields to give a time to live, in milliseconds; throws when the server can’t keep one or a time is out of
    /// range.
    static func expiringFields(_ fields: [RedisHashField], supported: Bool) throws -> [(Data, Int64)] {
        let expiring = fields.compactMap { field -> (Data, Int64)? in
            if case .expires(let milliseconds) = field.ttl { return (field.field, milliseconds) }
            return nil
        }
        guard !expiring.isEmpty else { return [] }
        guard supported else { throw RedisKeyError.needsVersion(feature: "A time to live for hash fields", version: RedisVersion(7, 4)) }
        guard expiring.allSatisfy({ $0.1 > 0 && $0.1 <= RedisKeyOperations.maximumTTLSeconds * 1000 }) else {
            throw RedisKeyError.invalidInput("A field’s time to live is a number of seconds from 1 to 2,147,483,647.")
        }
        return expiring
    }

    /// `HSET key field value…` (Redis 4.0 and later), or before 4.0, which takes one field at a time, an `HSET` for each.
    static func setCommands(_ fields: [RedisHashField], access: RedisKeyAccess) -> [RedisCommand] {
        if access.server.version >= RedisVersion(4) {
            return [access.command("HSET", arguments: fields.flatMap { [RedisArgument($0.field), RedisArgument($0.value)] })]
        }
        return fields.map { access.command("HSET", RedisArgument($0.field), RedisArgument($0.value)) }
    }
}
