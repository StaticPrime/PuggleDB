import Foundation

/// What a new key holds at first.
public enum RedisNewKeyValue: Hashable, Sendable {
    /// A string; it may be empty.
    case string(Data)
    /// A hash’s fields; each field whose `ttl` is `.expires` gets that time to live (Redis 7.4 and later).
    case hash([RedisHashField])
    /// A list’s elements, in order.
    case list([Data])
    /// A set’s members.
    case set([Data])
    /// A sorted set’s members, each sent with its `scoreText`.
    case sortedSet([RedisSortedSetMember])

    /// The type the key will hold.
    public var type: RedisKeyType {
        switch self {
        case .string: .string
        case .hash: .hash
        case .list: .list
        case .set: .set
        case .sortedSet: .sortedSet
        }
    }
}

/// A key to create, with its first value and an optional time to live. Creating it refuses when a key with the name
/// exists, rather than change that key.
public struct RedisNewKey: Hashable, Sendable {
    /// The new key’s name; it can’t be empty.
    public var name: RedisKey
    /// What it holds at first.
    public var value: RedisNewKeyValue
    /// Seconds until it expires (1 to 2,147,483,647); nil for a key that never expires.
    public var ttlSeconds: Int64?

    public init(name: RedisKey, value: RedisNewKeyValue, ttlSeconds: Int64? = nil) {
        self.name = name
        self.value = value
        self.ttlSeconds = ttlSeconds
    }

    /// What keeps it from being created, as a sentence for the form, before anything is sent; nil when it can be.
    public var problem: String? {
        if name.bytes.isEmpty { return "Enter a name for the key." }
        if let ttlSeconds, !(1...RedisKeyOperations.maximumTTLSeconds).contains(ttlSeconds) {
            return "A time to live is a number of seconds from 1 to 2,147,483,647. Leave it empty for a key that never expires."
        }
        switch value {
        case .string:
            return nil
        case .hash(let fields):
            if fields.isEmpty { return "Add at least one field. Redis can’t keep an empty hash." }
            return (try? RedisHashKey.expiringFields(fields, supported: true)) == nil
                ? "A field’s time to live is a number of seconds from 1 to 2,147,483,647." : nil
        case .list(let elements):
            return elements.isEmpty ? "Add at least one element. Redis can’t keep an empty list." : nil
        case .set(let members):
            return members.isEmpty ? "Add at least one member. Redis can’t keep an empty set." : nil
        case .sortedSet(let members):
            if members.isEmpty { return "Add at least one member. Redis can’t keep an empty sorted set." }
            return (try? RedisSortedSetKey.checkScores(members)) == nil
                ? "Every member needs a score: a number, like 3, -1.5 or 2e10, or inf or -inf." : nil
        }
    }

    /// Creates the key. It checks first that no key has the name (`EXISTS`), then makes it in one pipeline: a string
    /// with `SET … NX [EX ttl]`, any other type as a transaction (`MULTI` … `EXEC`) of the command that fills it and
    /// the time to live, so no one sees it half made. A key made by someone else in between makes it refuse with
    /// `RedisKeyError.nameInUse`, as one there before does.
    public func create(session: any RedisSession, database: Int) async throws {
        if let problem { throw RedisKeyError.invalidInput(problem) }
        try RedisKeyReplies.requireWritable(session)
        let access = RedisKeyAccess(session: session, database: database, key: name, type: value.type)
        var expiring: [(Data, Int64)] = []
        if case .hash(let fields) = value {
            expiring = try RedisHashKey.expiringFields(fields, supported: session.server.capabilities.hashFieldExpiration)
        }
        if try await access.send(access.command("EXISTS")).int == 1 { throw RedisKeyError.nameInUse(name) }
        if case .string(let bytes) = value {
            var arguments: [RedisArgument] = [RedisArgument(bytes), "NX"]
            if let ttlSeconds { arguments += ["EX", RedisArgument(ttlSeconds)] }
            if try await access.send(access.command("SET", arguments: arguments)).isNull { throw RedisKeyError.nameInUse(name) }
            return
        }
        var commands: [RedisCommand]
        switch value {
        case .string:
            commands = []
        case .hash(let fields):
            commands = session.server.version >= RedisVersion(4)
                ? RedisHashKey.setCommands(fields, access: access)
                : [access.command("HMSET", arguments: fields.flatMap { [RedisArgument($0.field), RedisArgument($0.value)] })]
            for (field, milliseconds) in expiring {
                commands.append(access.command("HPEXPIRE", RedisArgument(milliseconds), "FIELDS", 1, RedisArgument(field)))
            }
        case .list(let elements):
            commands = [access.command("RPUSH", arguments: RedisKeyReplies.arguments(elements))]
        case .set(let members):
            commands = [access.command("SADD", arguments: RedisKeyReplies.arguments(members))]
        case .sortedSet(let members):
            commands = [access.command("ZADD", arguments: members.flatMap { [RedisArgument($0.scoreText), RedisArgument($0.member)] })]
        }
        if let ttlSeconds { commands.append(access.command("EXPIRE", RedisArgument(ttlSeconds))) }
        do {
            for result in try await access.transaction(commands) { _ = try await access.checked(result) }
        } catch RedisKeyError.typeChanged {
            throw RedisKeyError.nameInUse(name)
        }
    }
}
