import Foundation

/// What can be done to keys whatever they hold: read their type, time to live, length and memory for the key list,
/// rename, expire, delete and copy them. In a cluster, commands about several keys go to each key’s primary, in a
/// pipeline per primary, all at once.
///
/// Writes on a read-only connection are refused with `DatabaseError.readOnly` before anything is sent. A refusal from the
/// server (an ACL’s `NOPERM`) comes as `RedisError`, in the server’s words.
public struct RedisKeyOperations: Sendable {
    /// Collections with this many elements or more aren’t measured with `MEMORY USAGE`, which looks at every element.
    public static let memoryUsageElementLimit = 50_000
    /// JSON documents with this many top-level values or more aren’t measured with `MEMORY USAGE`.
    public static let memoryUsageJSONLimit = 100
    /// The longest time to live a key can be given, in seconds.
    public static let maximumTTLSeconds: Int64 = 2_147_483_647

    /// The connected server or cluster.
    public let session: any RedisSession
    /// The logical database (0 in a cluster).
    public let database: Int

    public init(session: any RedisSession, database: Int) {
        self.session = session
        self.database = database
    }

    var router: RedisKeyRouter { RedisKeyRouter(session: session, database: database) }

    // MARK: Information

    /// What the key list shows for each key, in the order given, read in a few pipelines: `TYPE` and `PTTL` first
    /// (`TYPE` left out when every key’s type is known already, from the scan’s type filter), then each type’s length
    /// command (`STRLEN`, `HLEN`, `LLEN`, `SCARD`, `ZCARD`, `XLEN`, `VCARD`, `JSON.OBJLEN` and its kin, `TS.INFO`),
    /// then `MEMORY USAGE … SAMPLES 0` when `memoryUsage` asks for it.
    ///
    /// Memory is never measured on a connection marked Production, on servers without `MEMORY USAGE`, or for a
    /// collection of `memoryUsageElementLimit` elements or more (JSON: `memoryUsageJSONLimit` top-level values), since
    /// measuring looks at every element and holds up the server. A key that has gone comes back with type `.none`; a
    /// command the server refuses leaves its field nil.
    public func info(for keys: [RedisKey], type knownType: RedisKeyType? = nil, length: Bool = true, memoryUsage: Bool = false) async throws -> [RedisKeyInfo] {
        guard !keys.isEmpty else { return [] }
        let router = router

        // TYPE and PTTL.
        var items: [RedisKeyRouter.Item] = []
        for key in keys {
            if knownType == nil { items.append(.init(key: key.bytes, command: RedisCommand("TYPE", RedisArgument(key.bytes)))) }
            items.append(.init(key: key.bytes, command: RedisCommand("PTTL", RedisArgument(key.bytes))))
        }
        let first = try await router.pipeline(items)
        let isProduction = session.profile.environment == .production
        let memoryAllowed = memoryUsage && !isProduction && session.server.capabilities.memoryUsage
        let unmeasured: RedisKeyMemoryUsage = !memoryUsage ? .notRequested : isProduction ? .skippedForProduction : .unavailable
        let step = knownType == nil ? 2 : 1
        var infos = keys.enumerated().map { index, key -> RedisKeyInfo in
            let ttl = first[index * step + step - 1].int.map { RedisTTL(pttlReply: $0) }
            var type = knownType ?? first[index * step].string.map { RedisKeyType(rawValue: $0) }
            if ttl == .missing { type = RedisKeyType.none }
            return RedisKeyInfo(key: key, type: type, ttl: ttl, memoryUsage: unmeasured)
        }

        // Lengths, JSON types, and memory for the types whose size doesn’t depend on their length.
        var lengthItems: [RedisKeyRouter.Item] = []
        var lengthOf: [Int: Int] = [:]
        var jsonTypeOf: [Int: Int] = [:]
        var memoryItems: [RedisKeyRouter.Item] = []
        var memoryOf: [Int: Int] = [:]
        for (index, info) in infos.enumerated() {
            guard let type = info.type, type != RedisKeyType.none else { continue }
            let isMeasuredByLength = Self.memoryDependsOnLength(type)
            if length || (memoryAllowed && isMeasuredByLength) {
                if type == .json {
                    jsonTypeOf[index] = lengthItems.count
                    lengthItems.append(.init(key: info.key.bytes, command: RedisCommand("JSON.TYPE", RedisArgument(info.key.bytes))))
                } else if let command = Self.lengthCommand(for: type, key: info.key) {
                    lengthOf[index] = lengthItems.count
                    lengthItems.append(.init(key: info.key.bytes, command: command))
                }
            }
            if memoryAllowed, !isMeasuredByLength {
                memoryOf[index] = memoryItems.count
                memoryItems.append(Self.memoryItem(info.key))
            }
        }
        let second = try await router.pipeline(lengthItems + memoryItems)
        for (index, position) in lengthOf {
            infos[index].length = Self.length(from: second[position], type: infos[index].type)
            if second[position].error?.code == "WRONGTYPE" { infos[index].type = nil }
        }
        for (index, position) in memoryOf { infos[index].memoryUsage = Self.memory(from: second[lengthItems.count + position]) }

        // JSON lengths, and memory for collections small enough to measure.
        var thirdItems: [RedisKeyRouter.Item] = []
        var jsonLengthOf: [Int: Int] = [:]
        var collectionMemoryOf: [Int: Int] = [:]
        for (index, position) in jsonTypeOf {
            if let command = Self.jsonLengthCommand(for: second[position], key: infos[index].key) {
                jsonLengthOf[index] = thirdItems.count
                thirdItems.append(.init(key: infos[index].key.bytes, command: command))
            }
        }
        if memoryAllowed {
            for (index, info) in infos.enumerated() {
                guard let type = info.type, Self.memoryDependsOnLength(type), type != .json else { continue }
                guard let count = info.length else { continue }
                if count < Self.memoryUsageElementLimit {
                    collectionMemoryOf[index] = thirdItems.count
                    thirdItems.append(Self.memoryItem(info.key))
                } else {
                    infos[index].memoryUsage = .tooLarge
                }
            }
        }
        if !thirdItems.isEmpty {
            let third = try await router.pipeline(thirdItems)
            for (index, position) in jsonLengthOf { infos[index].length = third[position].int.map { Int($0) } }
            for (index, position) in collectionMemoryOf { infos[index].memoryUsage = Self.memory(from: third[position]) }
        }

        // Memory for JSON documents small enough to measure.
        if memoryAllowed {
            var jsonMemoryItems: [RedisKeyRouter.Item] = []
            var jsonMemoryOf: [Int: Int] = [:]
            for index in jsonTypeOf.keys {
                if let count = infos[index].length, count >= Self.memoryUsageJSONLimit {
                    infos[index].memoryUsage = .tooLarge
                } else {
                    jsonMemoryOf[index] = jsonMemoryItems.count
                    jsonMemoryItems.append(Self.memoryItem(infos[index].key))
                }
            }
            if !jsonMemoryItems.isEmpty {
                let fourth = try await router.pipeline(jsonMemoryItems)
                for (index, position) in jsonMemoryOf { infos[index].memoryUsage = Self.memory(from: fourth[position]) }
            }
        }
        if !length {
            for index in infos.indices { infos[index].length = nil }
        }
        return infos
    }

    /// What a key’s details show about it, as `info(for:)` reads it, length included. Throws
    /// `RedisKeyError.keyNotFound` when the key has gone.
    public func info(for key: RedisKey, memoryUsage: Bool = false) async throws -> RedisKeyInfo {
        guard let info = try await info(for: [key], memoryUsage: memoryUsage).first, info.exists else { throw RedisKeyError.keyNotFound(key) }
        return info
    }

    /// Whether a key exists.
    public func exists(_ key: RedisKey) async throws -> Bool {
        try await router.send(RedisCommand("EXISTS", RedisArgument(key.bytes)), about: key.bytes).int == 1
    }

    /// Which of the keys exist, asked with `EXISTS` for each.
    public func existing(_ keys: [RedisKey]) async throws -> Set<RedisKey> {
        let replies = try await router.pipeline(keys.map { .init(key: $0.bytes, command: RedisCommand("EXISTS", RedisArgument($0.bytes))) })
        return Set(zip(keys, replies).compactMap { key, reply in reply.int == 1 ? key : nil })
    }

    // MARK: Renaming

    /// Renames a key; its value and time to live go with it. Unless `replacing`, this is `RENAMENX`, which refuses with
    /// `RedisKeyError.nameInUse` when a key with the new name exists; replacing is `RENAME`, which deletes that key.
    /// In a cluster both names must be in one hash slot (`RedisKeyError.differentSlots` before anything is sent
    /// otherwise). Renaming to the same name does nothing.
    public func rename(_ key: RedisKey, to newName: RedisKey, replacing: Bool = false) async throws {
        try RedisKeyReplies.requireWritable(session)
        guard key != newName else { return }
        if await session.topology.isCluster, RedisSlots.slot(for: key.bytes) != RedisSlots.slot(for: newName.bytes) {
            throw RedisKeyError.differentSlots(key, newName)
        }
        let command = RedisCommand(replacing ? "RENAME" : "RENAMENX", RedisArgument(key.bytes), RedisArgument(newName.bytes))
        let reply: RedisValue
        do {
            reply = try await router.send(command, about: key.bytes)
        } catch let error as RedisError {
            if error.code == "CROSSSLOT" { throw RedisKeyError.differentSlots(key, newName) }
            throw Self.meaning(of: error, key: key)
        }
        if !replacing, reply.int == 0 { throw RedisKeyError.nameInUse(newName) }
    }

    // MARK: Time to live

    /// Makes a key expire `seconds` from now (`EXPIRE`), from 0 to `maximumTTLSeconds`, and returns its time to live
    /// as the server has it then. A time to live of 0 deletes the key at once, as Redis does; the result is then
    /// `.missing`.
    public func setTTL(_ key: RedisKey, seconds: Int64) async throws -> RedisTTL {
        try RedisKeyReplies.requireWritable(session)
        guard (0...Self.maximumTTLSeconds).contains(seconds) else {
            throw RedisKeyError.invalidInput("A time to live is a number of seconds from 0 to 2,147,483,647.")
        }
        return try await expire(key, with: RedisCommand("EXPIRE", RedisArgument(key.bytes), RedisArgument(seconds)))
    }

    /// Makes a key expire `milliseconds` from now (`PEXPIRE`), and returns its time to live as the server has it then.
    public func setTTL(_ key: RedisKey, milliseconds: Int64) async throws -> RedisTTL {
        try RedisKeyReplies.requireWritable(session)
        guard (0...(Self.maximumTTLSeconds * 1000)).contains(milliseconds) else {
            throw RedisKeyError.invalidInput("A time to live is a number of milliseconds from 0 to 2,147,483,647,000.")
        }
        return try await expire(key, with: RedisCommand("PEXPIRE", RedisArgument(key.bytes), RedisArgument(milliseconds)))
    }

    /// Makes a key never expire (`PERSIST`). A key that never expired already stays as it is.
    public func removeTTL(_ key: RedisKey) async throws {
        try RedisKeyReplies.requireWritable(session)
        let replies = try await router.pipeline([RedisCommand("PERSIST", RedisArgument(key.bytes)), RedisCommand("PTTL", RedisArgument(key.bytes))], about: key.bytes)
        if let error = replies.first?.error { throw Self.meaning(of: error, key: key) }
        if replies.last?.int == -2 { throw RedisKeyError.keyNotFound(key) }
    }

    func expire(_ key: RedisKey, with command: RedisCommand) async throws -> RedisTTL {
        let replies = try await router.pipeline([command, RedisCommand("PTTL", RedisArgument(key.bytes))], about: key.bytes)
        guard replies.count == 2 else { throw DatabaseError.invalidReply(InvalidReplyError(field: "PTTL")) }
        if let error = replies[0].error { throw Self.meaning(of: error, key: key) }
        if replies[0].int == 0 { throw RedisKeyError.keyNotFound(key) }
        return RedisTTL(pttlReply: replies[1].int ?? -2)
    }

    // MARK: Deleting

    /// Deletes keys, one `UNLINK` each (`DEL` before Redis 4.0, which has no `UNLINK`), pipelined: in a cluster, a
    /// pipeline to each primary for its keys, all at once. `UNLINK` frees big values in the background, so deleting
    /// one doesn’t hold up the server.
    public func delete(_ keys: [RedisKey]) async throws -> RedisKeyDeletion {
        try RedisKeyReplies.requireWritable(session)
        let name = session.server.capabilities.unlink ? "UNLINK" : "DEL"
        let replies = try await router.pipeline(keys.map { .init(key: $0.bytes, command: RedisCommand(name, RedisArgument($0.bytes))) })
        var result = RedisKeyDeletion()
        for (key, reply) in zip(keys, replies) {
            if let error = reply.error {
                result.failures.append(RedisKeyFailure(key: key, message: error.message))
            } else if (reply.int ?? 0) > 0 {
                result.deleted.append(key)
            } else {
                result.missing.append(key)
            }
        }
        return result
    }

    /// Deletes one key; false when it was gone already.
    @discardableResult
    public func delete(_ key: RedisKey) async throws -> Bool {
        let result = try await delete([key])
        if let failure = result.failures.first { throw RedisError(message: failure.message) }
        return !result.deleted.isEmpty
    }

    // MARK: Copying

    /// Copies a key to a new name with its value and time to live, for Duplicate. On Redis 6.2 and later this is
    /// `COPY`; on older servers, and in a cluster when the names are in different hash slots, the value travels through
    /// `DUMP` and `RESTORE` instead. Unless `replacing`, a key with the new name makes it refuse with
    /// `RedisKeyError.nameInUse`.
    public func copy(_ key: RedisKey, to newName: RedisKey, replacing: Bool = false) async throws {
        try RedisKeyReplies.requireWritable(session)
        guard key != newName else { throw RedisKeyError.nameInUse(newName) }
        let isCluster = await session.topology.isCluster
        let sameSlot = !isCluster || RedisSlots.slot(for: key.bytes) == RedisSlots.slot(for: newName.bytes)
        if session.server.version >= RedisVersion(6, 2), sameSlot {
            var arguments = [RedisArgument(key.bytes), RedisArgument(newName.bytes)]
            if replacing { arguments.append("REPLACE") }
            let replies = try await router.pipeline([RedisCommand("EXISTS", RedisArgument(key.bytes)), RedisCommand("COPY", arguments: arguments)],
                                                    about: key.bytes)
            guard replies.count == 2 else { throw DatabaseError.invalidReply(InvalidReplyError(field: "COPY")) }
            if let error = replies[1].error { throw Self.meaning(of: error, key: key) }
            if replies[1].int == 1 { return }
            if replies[0].int == 0 { throw RedisKeyError.keyNotFound(key) }
            throw RedisKeyError.nameInUse(newName)
        }
        let replies = try await router.pipeline([RedisCommand("DUMP", RedisArgument(key.bytes)), RedisCommand("PTTL", RedisArgument(key.bytes))], about: key.bytes)
        guard replies.count == 2 else { throw DatabaseError.invalidReply(InvalidReplyError(field: "DUMP")) }
        if let error = replies[0].error { throw Self.meaning(of: error, key: key) }
        guard let payload = replies[0].data else { throw RedisKeyError.keyNotFound(key) }
        let ttl = max(replies[1].int ?? 0, 0)
        var arguments = [RedisArgument(newName.bytes), RedisArgument(ttl), RedisArgument(payload)]
        if replacing { arguments.append("REPLACE") }
        do {
            _ = try await router.send(RedisCommand("RESTORE", arguments: arguments), about: newName.bytes)
        } catch let error as RedisError where error.code == "BUSYKEY" {
            throw RedisKeyError.nameInUse(newName)
        }
    }

    // MARK: Helpers

    /// What an error reply about a key means when no type is expected: “no such key” is `keyNotFound`, anything else
    /// comes as the server sent it.
    static func meaning(of error: RedisError, key: RedisKey) -> any Error {
        error.message.lowercased().contains("no such key") ? RedisKeyError.keyNotFound(key) : error
    }

    /// Whether measuring a type’s memory looks at each element, so it waits for the length.
    static func memoryDependsOnLength(_ type: RedisKeyType) -> Bool {
        [.hash, .list, .set, .sortedSet, .stream, .vectorSet, .json].contains(type)
    }

    /// The command that gives a type’s length, for types with one that a single command gives.
    static func lengthCommand(for type: RedisKeyType, key: RedisKey) -> RedisCommand? {
        let name: String? = switch type {
        case .string: "STRLEN"
        case .hash: "HLEN"
        case .list: "LLEN"
        case .set: "SCARD"
        case .sortedSet: "ZCARD"
        case .stream: "XLEN"
        case .vectorSet: "VCARD"
        case .timeSeries: "TS.INFO"
        default: nil
        }
        return name.map { RedisCommand($0, RedisArgument(key.bytes)) }
    }

    /// A length from its command’s reply: a count, or for a time series `TS.INFO`’s total samples.
    static func length(from reply: RedisValue, type: RedisKeyType?) -> Int? {
        if type == .timeSeries { return reply.field("totalSamples")?.int.map { Int($0) } }
        return reply.int.map { Int($0) }
    }

    /// The command for a JSON document’s length, from `JSON.TYPE`’s answer: `JSON.OBJLEN` for an object, `JSON.ARRLEN`
    /// for an array, `JSON.STRLEN` for a string; nil for a number, boolean or null.
    static func jsonLengthCommand(for reply: RedisValue, key: RedisKey) -> RedisCommand? {
        var value = reply
        while let first = value.elements?.first { value = first }
        let name: String? = switch value.string?.lowercased() {
        case "object": "JSON.OBJLEN"
        case "array": "JSON.ARRLEN"
        case "string": "JSON.STRLEN"
        default: nil
        }
        return name.map { RedisCommand($0, RedisArgument(key.bytes)) }
    }

    /// `MEMORY USAGE key SAMPLES 0`, which measures every element exactly.
    static func memoryItem(_ key: RedisKey) -> RedisKeyRouter.Item {
        .init(key: key.bytes, command: RedisCommand("MEMORY", "USAGE", RedisArgument(key.bytes), "SAMPLES", 0))
    }

    static func memory(from reply: RedisValue) -> RedisKeyMemoryUsage {
        reply.int.map { .bytes($0) } ?? .unavailable
    }
}
