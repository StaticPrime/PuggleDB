import Foundation

// MARK: Routing

/// Sends commands about keys, each with the key it’s about, so a cluster gets them where the keys live: grouped by
/// the primary that serves each key’s hash slot, one pipeline per primary, all at once. Outside a cluster everything
/// goes in one pipeline. Commands whose slot has moved since the slots were read (`MOVED`, `ASK`) are sent again the
/// session’s way, which follows the redirection.
struct RedisKeyRouter: Sendable {
    /// One command and the key it’s about.
    struct Item: Sendable {
        var key: Data
        var command: RedisCommand
    }

    let session: any RedisSession
    let database: Int

    /// Each item’s reply, in order. Error replies come back as values.
    func pipeline(_ items: [Item]) async throws -> [RedisValue] {
        guard !items.isEmpty else { return [] }
        let topology = await session.topology
        guard topology.isCluster else { return try await session.pipeline(items.map(\.command), database: database) }
        let primaries = topology.primaries
        let owners = Self.slotOwners(primaries)
        var groups: [Int: [Int]] = [:]
        var unrouted: [Int] = []
        for (index, item) in items.enumerated() {
            let owner = owners[RedisSlots.slot(for: item.key)]
            if owner >= 0 { groups[owner, default: []].append(index) } else { unrouted.append(index) }
        }
        var replies = [RedisValue](repeating: .null, count: items.count)
        let session = session
        let database = database
        try await withThrowingTaskGroup(of: [(Int, RedisValue)].self) { group in
            for (owner, indexes) in groups {
                let node = primaries[owner]
                let commands = indexes.map { items[$0].command }
                group.addTask {
                    let answers = try await session.pipeline(commands, database: database, on: node)
                    return Array(zip(indexes, answers))
                }
            }
            for try await answers in group {
                for (index, reply) in answers { replies[index] = reply }
            }
        }
        let moved = replies.indices.filter { Self.isRedirection(replies[$0]) }
        let again = unrouted + moved
        if !again.isEmpty {
            let answers = try await session.pipeline(again.map { items[$0].command }, database: database)
            for (index, reply) in zip(again, answers) { replies[index] = reply }
        }
        return replies
    }

    /// Commands that are all about one key, in one pipeline on the server that holds it. Only the commands redirected
    /// elsewhere go again, so a write the server ran isn’t run twice while the slot moves.
    func pipeline(_ commands: [RedisCommand], about key: Data) async throws -> [RedisValue] {
        try await pipeline(commands.map { Item(key: key, command: $0) })
    }

    /// One command about a key, on the server that holds it. An error reply is thrown.
    func send(_ command: RedisCommand, about key: Data) async throws -> RedisValue {
        guard let node = await node(for: key) else { return try await session.send(command, database: database) }
        do {
            return try await session.send(command, database: database, on: node)
        } catch let error as RedisError where error.code == "MOVED" || error.code == "ASK" {
            return try await session.send(command, database: database)
        }
    }

    /// Commands about one key as a transaction (`MULTI` … `EXEC`) in a single pipeline on the server that holds the
    /// key, so no other client sees some of their changes without the others. Returns the replies `EXEC` gave, one per
    /// command (error replies as values). A command refused as it was queued means none ran: when its slot had moved,
    /// the slots are read again and the transaction goes once more to the server that has it now; any other refusal is
    /// thrown.
    func transaction(_ commands: [RedisCommand], about key: Data) async throws -> [RedisValue] {
        let all = [RedisCommand("MULTI")] + commands + [RedisCommand("EXEC")]
        var replies = try await pipelineOnKeyNode(all, key: key)
        if replies.dropLast().contains(where: Self.isRedirection) {
            try await session.refreshTopology()
            replies = try await pipelineOnKeyNode(all, key: key)
        }
        guard replies.count == all.count else { throw DatabaseError.invalidReply(InvalidReplyError(field: "EXEC")) }
        if let refusal = replies.dropLast().lazy.compactMap(\.error).first { throw refusal }
        let exec = replies[replies.count - 1]
        if let error = exec.error { throw error }
        guard let results = exec.elements, results.count == commands.count else {
            throw DatabaseError.invalidReply(InvalidReplyError(field: "EXEC"))
        }
        return results
    }

    /// A pipeline that must stay on one connection, on the server that holds a key.
    private func pipelineOnKeyNode(_ commands: [RedisCommand], key: Data) async throws -> [RedisValue] {
        if let node = await node(for: key) { return try await session.pipeline(commands, database: database, on: node) }
        return try await session.pipeline(commands, database: database)
    }

    /// The primary that serves a key’s hash slot in a cluster; nil outside one, or when no primary claims the slot.
    func node(for key: Data) async -> RedisNode? {
        let topology = await session.topology
        guard topology.isCluster else { return nil }
        let slot = RedisSlots.slot(for: key)
        return topology.primaries.first { node in node.slots.contains { $0.contains(slot) } }
    }

    /// For each of the 16,384 slots, the index of the primary that serves it, or -1.
    static func slotOwners(_ primaries: [RedisNode]) -> [Int] {
        var owners = [Int](repeating: -1, count: RedisSlots.count)
        for (index, node) in primaries.enumerated() {
            for range in node.slots {
                let lower = max(range.lowerBound, 0)
                let upper = min(range.upperBound, RedisSlots.count - 1)
                guard lower <= upper else { continue }
                for slot in lower...upper { owners[slot] = index }
            }
        }
        return owners
    }

    /// Whether a reply says the key’s slot lives on another server now.
    static func isRedirection(_ reply: RedisValue) -> Bool {
        guard let error = reply.error else { return false }
        return error.code == "MOVED" || error.code == "ASK"
    }
}

// MARK: One key

/// What every reader and writer of one key shares: where to send its commands, and how to turn the server’s replies
/// about it into clear errors (`WRONGTYPE` as `RedisKeyError.typeChanged`, “no such key” as `.keyNotFound`).
struct RedisKeyAccess: Sendable {
    let session: any RedisSession
    let database: Int
    let key: RedisKey
    /// The type the key is expected to hold.
    let type: RedisKeyType

    var router: RedisKeyRouter { RedisKeyRouter(session: session, database: database) }
    var server: RedisServerInfo { session.server }
    var capabilities: RedisCapabilities { session.server.capabilities }
    var argument: RedisArgument { RedisArgument(key.bytes) }

    /// A command whose first argument is the key: `command("HLEN")`, `command("LRANGE", 0, 499)`.
    func command(_ name: String, _ arguments: RedisArgument...) -> RedisCommand {
        RedisCommand(name, arguments: [argument] + arguments)
    }

    /// A command whose first argument is the key, then `arguments`.
    func command(_ name: String, arguments: [RedisArgument]) -> RedisCommand {
        RedisCommand(name, arguments: [argument] + arguments)
    }

    /// Sends one command about the key; error replies are thrown as `checked` reads them.
    func send(_ command: RedisCommand) async throws -> RedisValue {
        do {
            return try await router.send(command, about: key.bytes)
        } catch let error as RedisError {
            throw await meaning(of: error)
        }
    }

    /// Sends commands about the key in one pipeline; replies come back as they are, for `checked`.
    func pipeline(_ commands: [RedisCommand]) async throws -> [RedisValue] {
        try await router.pipeline(commands, about: key.bytes)
    }

    /// Runs commands about the key as one transaction; see `RedisKeyRouter.transaction`.
    func transaction(_ commands: [RedisCommand]) async throws -> [RedisValue] {
        do {
            return try await router.transaction(commands, about: key.bytes)
        } catch let error as RedisError {
            throw await meaning(of: error)
        }
    }

    /// The reply, or the error it means about the key thrown.
    func checked(_ reply: RedisValue) async throws -> RedisValue {
        guard let error = reply.error else { return reply }
        throw await meaning(of: error)
    }

    /// What an error reply about the key means: a type that changed (with the type it holds now, looked up), a key
    /// that’s gone, or else the server’s error as it came (an ACL refusal keeps its text).
    func meaning(of error: RedisError) async -> any Error {
        if error.code == "WRONGTYPE" {
            return RedisKeyError.typeChanged(key, expected: type, actual: await currentType())
        }
        if error.message.lowercased().contains("no such key") { return RedisKeyError.keyNotFound(key) }
        return error
    }

    /// The type the key holds now, or nil when it can’t be read.
    func currentType() async -> RedisKeyType? {
        guard let reply = try? await router.send(RedisCommand("TYPE", argument), about: key.bytes), let name = reply.string else { return nil }
        return RedisKeyType(rawValue: name)
    }

    /// Checks a `TYPE` reply: the key must exist and hold the expected type.
    func expectType(_ reply: RedisValue) async throws {
        let value = try await checked(reply)
        let actual = RedisKeyType(rawValue: value.string ?? "none")
        if actual == RedisKeyType.none { throw RedisKeyError.keyNotFound(key) }
        if !RedisKeyReplies.sameType(actual, type) { throw RedisKeyError.typeChanged(key, expected: type, actual: actual) }
    }

    /// A length reply (`HLEN`, `LLEN`, `SCARD`, `ZCARD`): Redis deletes a collection with its last element, so 0 means
    /// the key is gone.
    func expectLength(_ reply: RedisValue) async throws -> Int {
        let value = try await checked(reply)
        let length = Int(value.int ?? 0)
        if length <= 0 { throw RedisKeyError.keyNotFound(key) }
        return length
    }

    /// Runs a command that removes elements, with `EXISTS` after it in the same pipeline: how many went, and whether
    /// the key went with them. A key that was gone already throws `RedisKeyError.keyNotFound`.
    func removal(_ command: RedisCommand) async throws -> RedisKeyElementRemoval {
        let replies = try await pipeline([command, self.command("EXISTS")])
        guard replies.count == 2 else { throw DatabaseError.invalidReply(InvalidReplyError(field: "EXISTS")) }
        let removed = Int(try await checked(replies[0]).int ?? 0)
        let exists = replies[1].int != 0
        if removed == 0, !exists { throw RedisKeyError.keyNotFound(key) }
        return RedisKeyElementRemoval(removed: removed, keyDeleted: !exists)
    }

    /// Refuses before anything is sent when the connection is read-only.
    func requireWritable() throws {
        try RedisKeyReplies.requireWritable(session)
    }
}

/// Small readers for replies, kept on a type of this layer’s own.
enum RedisKeyReplies {
    /// Throws `DatabaseError.readOnly` when the connection is read-only, so a write is refused before any of the
    /// reads that prepare it are sent.
    static func requireWritable(_ session: any RedisSession) throws {
        if session.profile.isReadOnly { throw DatabaseError.readOnly }
    }

    /// Whether two type names are the same type, ignoring case as `SCAN … TYPE` does.
    static func sameType(_ type: RedisKeyType, _ other: RedisKeyType) -> Bool {
        type.rawValue.caseInsensitiveCompare(other.rawValue) == .orderedSame
    }

    /// A SCAN-family reply (`SCAN`, `HSCAN`, `SSCAN`, `ZSCAN`): the next cursor and the elements.
    static func scan(_ reply: RedisValue) throws -> (cursor: String, elements: [RedisValue]) {
        guard let parts = reply.elements, parts.count == 2, let cursor = parts[0].string, let found = parts[1].elements else {
            throw DatabaseError.invalidReply(InvalidReplyError(field: "cursor"))
        }
        return (cursor, found)
    }

    /// Pairs from a reply that has them flat (RESP2: member, score, member, score…) or nested (RESP3: [member, score]…).
    static func pairs(_ reply: RedisValue) -> [(RedisValue, RedisValue)] {
        guard let items = reply.elements else {
            return (reply.pairs ?? []).map { ($0.key, $0.value) }
        }
        if !items.isEmpty, items.allSatisfy({ ($0.elements?.count ?? 0) == 2 }) {
            return items.compactMap { item in item.elements.map { ($0[0], $0[1]) } }
        }
        return stride(from: 0, to: items.count - items.count % 2, by: 2).map { (items[$0], items[$0 + 1]) }
    }

    /// A SCAN-family call’s arguments after the key: the cursor, `MATCH pattern` unless it matches everything, and
    /// `COUNT`.
    static func scanArguments(cursor: String, pattern: RedisPattern, count: Int) -> [RedisArgument] {
        var arguments: [RedisArgument] = [RedisArgument(cursor)]
        if !pattern.matchesEverything { arguments += ["MATCH", RedisArgument(pattern.bytes)] }
        arguments += ["COUNT", RedisArgument(count)]
        return arguments
    }

    /// Arguments for a list of byte strings.
    static func arguments(_ values: [Data]) -> [RedisArgument] { values.map { RedisArgument($0) } }

    /// The bytes of a reply that should be a string; empty for anything else.
    static func bytes(_ reply: RedisValue) -> Data { reply.data ?? Data() }
}
