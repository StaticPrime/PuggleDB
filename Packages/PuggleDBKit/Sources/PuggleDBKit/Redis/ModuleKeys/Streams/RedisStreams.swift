import Foundation

/// Reading and editing stream keys in one logical database: entries in pages, adding, deleting and trimming them,
/// consumer groups and their consumers, pending entries, claiming and acknowledging. Each call is one round trip
/// unless it says otherwise, and in a cluster goes to the node that holds the key. Options a server is too old for are
/// refused with `RedisStreamError.needsNewerServer` before anything is sent.
public struct RedisStreams: Sendable {
    /// Entries per page in the grid.
    public static let pageSize = 500
    /// Pending entries per page.
    public static let pendingPageSize = 500

    /// The session commands go through.
    public let session: any RedisSession
    /// The logical database the keys are in.
    public let database: Int

    /// Works with stream keys in `database`, through `session`.
    public init(session: any RedisSession, database: Int) {
        self.session = session
        self.database = database
    }

    // MARK: Entries

    /// How many entries the stream has (`XLEN`); 0 when the key doesn’t exist.
    public func length(of key: RedisKey) async throws -> Int {
        try RedisModuleKeyReply.required(RedisModuleKeyReply.int(try await send("XLEN", key)), "length")
    }

    /// One page of entries (`XREVRANGE key end start COUNT n`, or `XRANGE key start end COUNT n` oldest first). The
    /// page’s `nextRange` continues after its last entry: from the next ID up, or from the previous one down, so no
    /// entry is listed twice and no server before 6.2 is asked for an exclusive range.
    public func entries(of key: RedisKey, in range: RedisStreamRange = .all, count: Int = RedisStreams.pageSize) async throws -> RedisStreamPage {
        let command = Self.rangeCommand(key, range: range, count: count)
        let entries = try RedisStreamReplies.entries(try await session.send(command, database: database))
        return RedisStreamPage(entries: entries, columns: RedisStreamColumn.columns(for: entries),
                               nextRange: Self.nextRange(after: entries, in: range, count: count))
    }

    /// `XRANGE key start end COUNT n`, or `XREVRANGE key end start COUNT n` for newest first.
    static func rangeCommand(_ key: RedisKey, range: RedisStreamRange, count: Int) -> RedisCommand {
        let start = RedisArgument(range.start.description), end = RedisArgument(range.end.description)
        switch range.order {
        case .ascending: return RedisCommand("XRANGE", RedisArgument(key.bytes), start, end, "COUNT", RedisArgument(count))
        case .descending: return RedisCommand("XREVRANGE", RedisArgument(key.bytes), end, start, "COUNT", RedisArgument(count))
        }
    }

    /// The range after a page: nil when the page wasn’t full, or when its last entry was the first or last ID there is.
    static func nextRange(after entries: [RedisStreamEntry], in range: RedisStreamRange, count: Int) -> RedisStreamRange? {
        guard entries.count >= count, let last = entries.last else { return nil }
        var next = range
        switch range.order {
        case .ascending:
            guard let id = last.id.next else { return nil }
            next.start = .id(id)
        case .descending:
            guard let id = last.id.previous else { return nil }
            next.end = .id(id)
        }
        return next
    }

    /// Adds an entry (`XADD key [NOMKSTREAM] [trim] id field value …`) and returns its ID. The ID and fields are checked
    /// first (`RedisStreamNewID.problem(after:version:)` against `lastID`, when the caller knows it); with
    /// `createStream` false, nil comes back when the key doesn’t exist instead of making it (Redis 6.2 and later).
    @discardableResult
    public func add(to key: RedisKey, id: RedisStreamNewID = .automatic, fields: [RedisStreamField], lastID: RedisStreamID? = nil,
                    trim: RedisStreamTrim? = nil, createStream: Bool = true) async throws -> RedisStreamID? {
        let command = try addCommand(key, id: id, fields: fields, lastID: lastID, trim: trim, createStream: createStream)
        let reply = try await session.send(command, database: database)
        if reply.isNull { return nil }
        return try RedisStreamReplies.id(reply, "entry ID")
    }

    /// `XADD`, after checking what the server would refuse.
    func addCommand(_ key: RedisKey, id: RedisStreamNewID, fields: [RedisStreamField], lastID: RedisStreamID?, trim: RedisStreamTrim?,
                    createStream: Bool) throws -> RedisCommand {
        guard !fields.isEmpty else { throw RedisStreamError.noFields }
        if let problem = id.problem(after: lastID, version: session.server.version) { throw problem }
        var arguments: [RedisArgument] = [RedisArgument(key.bytes)]
        if !createStream {
            try requireVersion(RedisVersion(6, 2), for: "Adding only to an existing stream")
            arguments.append("NOMKSTREAM")
        }
        if let trim {
            if let version = trim.requiredVersion { try requireVersion(version, for: "Trimming by ID or with a limit") }
            arguments += trim.arguments
        }
        arguments.append(RedisArgument(id.description))
        for field in fields { arguments += [RedisArgument(field.name), RedisArgument(field.value)] }
        return RedisCommand("XADD", arguments: arguments)
    }

    /// Deletes entries (`XDEL`) and returns how many existed. The stream stays, even when it’s left empty.
    @discardableResult
    public func delete(_ ids: [RedisStreamID], from key: RedisKey) async throws -> Int {
        guard !ids.isEmpty else { return 0 }
        let reply = try await send("XDEL", key, ids.map { RedisArgument($0.description) })
        return try RedisModuleKeyReply.required(RedisModuleKeyReply.int(reply), "deleted")
    }

    /// Removes the oldest entries (`XTRIM`) and returns how many went. The stream stays, even when it’s left empty.
    @discardableResult
    public func trim(_ key: RedisKey, _ trim: RedisStreamTrim) async throws -> Int {
        if let version = trim.requiredVersion { try requireVersion(version, for: "Trimming by ID or with a limit") }
        let reply = try await send("XTRIM", key, trim.arguments)
        return try RedisModuleKeyReply.required(RedisModuleKeyReply.int(reply), "trimmed")
    }

    /// Makes a stream key with its first entries (`XADD` for each, then `EXPIRE` when there’s a time to live, in one
    /// round trip), refusing a name that’s taken (`EXISTS` first). Each ID given in full must be greater than the one
    /// before it. A failed `EXPIRE` is reported in the result, since the key was made either way.
    public func create(_ key: RedisKey, entries: [RedisStreamNewEntry], ttl: Int? = nil) async throws -> RedisStreamCreation {
        guard !entries.isEmpty else { throw RedisStreamError.noFields }
        if let problem = RedisModuleKeyWrites.ttlProblem(ttl) { throw RedisStreamError.invalidTTL(problem) }
        var commands: [RedisCommand] = []
        var lastID: RedisStreamID?
        for entry in entries {
            commands.append(try addCommand(key, id: entry.id, fields: entry.fields, lastID: lastID, trim: nil, createStream: true))
            switch entry.id {
            case .explicit(let id): lastID = id
            case .automaticSequence(let milliseconds): lastID = RedisStreamID(milliseconds: milliseconds)
            case .automatic: break
            }
        }
        if try await RedisModuleKeyWrites.exists(key, session: session, database: database) { throw RedisStreamError.keyExists(key) }
        if let ttl { commands.append(RedisModuleKeyWrites.expire(key, seconds: ttl)) }
        let replies = try await session.pipeline(commands, database: database)
        guard replies.count == commands.count else { throw RedisModuleKeyReply.invalid("replies") }
        var ids: [RedisStreamID] = []
        for reply in replies.prefix(entries.count) {
            if let error = reply.error { throw error }
            ids.append(try RedisStreamReplies.id(reply, "entry ID"))
        }
        var expiryError: RedisError?
        if ttl != nil, let reply = replies.last {
            expiryError = reply.error ?? (reply.int == 0 ? RedisError(message: "ERR The key was gone before its time to live could be set.") : nil)
        }
        return RedisStreamCreation(entryIDs: ids, expiryError: expiryError)
    }

    // MARK: Stream information

    /// What the server says about the stream (`XINFO STREAM`): length, first and last entries, the last generated ID,
    /// how many groups, the radix tree, and on 7.0 and later entries added and the largest deleted ID.
    public func info(of key: RedisKey) async throws -> RedisStreamInfo {
        try RedisStreamReplies.info(try await send("XINFO", "STREAM", key))
    }

    // MARK: Consumer groups

    /// The stream’s consumer groups (`XINFO GROUPS`), sorted by name; with `pendingSummaries`, each with its smallest and
    /// greatest pending IDs (`XPENDING key group` for each, pipelined in one more round trip, which can be slow on huge
    /// streams).
    public func groups(of key: RedisKey, pendingSummaries: Bool = false) async throws -> [RedisStreamGroup] {
        var groups = try RedisStreamReplies.groups(try await send("XINFO", "GROUPS", key))
        groups.sort { $0.name.lexicographicallyPrecedes($1.name) }
        guard pendingSummaries, !groups.isEmpty else { return groups }
        let commands = groups.map { RedisCommand("XPENDING", RedisArgument(key.bytes), RedisArgument($0.name)) }
        let replies = try await session.pipeline(commands, database: database)
        for (index, reply) in replies.enumerated() where index < groups.count && reply.error == nil {
            groups[index].pending = try? RedisStreamReplies.pendingSummary(reply)
        }
        return groups
    }

    /// Makes a consumer group (`XGROUP CREATE key group start [MKSTREAM] [ENTRIESREAD n]`). `makeStream` makes the key
    /// as an empty stream when it doesn’t exist; `entriesRead` (Redis 7.0 and later) tells the server how many entries
    /// the group has read, so its lag is right. A name that’s taken throws Redis’s `BUSYGROUP` error.
    public func createGroup(_ group: Data, on key: RedisKey, startingAfter start: RedisStreamGroupStart = .newEntries, makeStream: Bool = false,
                            entriesRead: Int? = nil) async throws {
        var arguments: [RedisArgument] = ["CREATE", RedisArgument(key.bytes), RedisArgument(group), RedisArgument(start.description)]
        if makeStream { arguments.append("MKSTREAM") }
        if let entriesRead {
            try requireVersion(RedisVersion(7), for: "Setting how many entries a group has read")
            arguments += ["ENTRIESREAD", RedisArgument(entriesRead)]
        }
        _ = try await session.send(RedisCommand("XGROUP", arguments: arguments), database: database)
    }

    /// Moves a group’s last delivered ID (`XGROUP SETID key group start [ENTRIESREAD n]`). A missing group throws Redis’s
    /// `NOGROUP` error.
    public func setLastDeliveredID(of group: Data, on key: RedisKey, to start: RedisStreamGroupStart, entriesRead: Int? = nil) async throws {
        var arguments: [RedisArgument] = ["SETID", RedisArgument(key.bytes), RedisArgument(group), RedisArgument(start.description)]
        if let entriesRead {
            try requireVersion(RedisVersion(7), for: "Setting how many entries a group has read")
            arguments += ["ENTRIESREAD", RedisArgument(entriesRead)]
        }
        _ = try await session.send(RedisCommand("XGROUP", arguments: arguments), database: database)
    }

    /// Deletes a group and its consumers (`XGROUP DESTROY`); false when there was no such group.
    @discardableResult
    public func deleteGroup(_ group: Data, on key: RedisKey) async throws -> Bool {
        let reply = try await session.send(RedisCommand("XGROUP", "DESTROY", RedisArgument(key.bytes), RedisArgument(group)), database: database)
        return (reply.int ?? 0) > 0
    }

    // MARK: Consumers

    /// A group’s consumers (`XINFO CONSUMERS`), sorted by name.
    public func consumers(of group: Data, on key: RedisKey) async throws -> [RedisStreamConsumer] {
        let reply = try await session.send(RedisCommand("XINFO", "CONSUMERS", RedisArgument(key.bytes), RedisArgument(group)), database: database)
        return try RedisStreamReplies.consumers(reply).sorted { $0.name.lexicographicallyPrecedes($1.name) }
    }

    /// Adds a consumer to a group (`XGROUP CREATECONSUMER`, Redis 6.2 and later); false when it was there already.
    @discardableResult
    public func createConsumer(_ consumer: Data, in group: Data, on key: RedisKey) async throws -> Bool {
        try requireVersion(RedisVersion(6, 2), for: "Adding a consumer")
        let command = RedisCommand("XGROUP", "CREATECONSUMER", RedisArgument(key.bytes), RedisArgument(group), RedisArgument(consumer))
        return (try await session.send(command, database: database).int ?? 0) > 0
    }

    /// Removes a consumer from a group (`XGROUP DELCONSUMER`) and returns how many pending entries it had, which are no
    /// longer pending for anyone.
    @discardableResult
    public func deleteConsumer(_ consumer: Data, in group: Data, on key: RedisKey) async throws -> Int {
        let command = RedisCommand("XGROUP", "DELCONSUMER", RedisArgument(key.bytes), RedisArgument(group), RedisArgument(consumer))
        return RedisModuleKeyReply.int(try await session.send(command, database: database)) ?? 0
    }

    // MARK: Pending entries

    /// A group’s pending entries in short (`XPENDING key group`).
    public func pendingSummary(of group: Data, on key: RedisKey) async throws -> RedisStreamPendingSummary {
        let reply = try await session.send(RedisCommand("XPENDING", RedisArgument(key.bytes), RedisArgument(group)), database: database)
        return try RedisStreamReplies.pendingSummary(reply)
    }

    /// One page of a group’s pending entries from `start` (`XPENDING key group [IDLE ms] start + count [consumer]`).
    /// The idle filter needs Redis 6.2 or later.
    public func pendingEntries(of group: Data, on key: RedisKey, from start: RedisStreamID? = nil, filter: RedisStreamPendingFilter = RedisStreamPendingFilter(),
                               count: Int = RedisStreams.pendingPageSize) async throws -> RedisStreamPendingPage {
        var arguments: [RedisArgument] = [RedisArgument(key.bytes), RedisArgument(group)]
        if let idle = filter.minimumIdleMilliseconds {
            try requireVersion(RedisVersion(6, 2), for: "Listing pending entries by idle time")
            arguments += ["IDLE", RedisArgument(idle)]
        }
        arguments += [RedisArgument(start.map(\.description) ?? "-"), "+", RedisArgument(count)]
        if let consumer = filter.consumer { arguments.append(RedisArgument(consumer)) }
        let entries = try RedisStreamReplies.pendingEntries(try await session.send(RedisCommand("XPENDING", arguments: arguments), database: database))
        let nextStart = entries.count >= count ? entries.last?.id.next : nil
        return RedisStreamPendingPage(entries: entries, nextStart: nextStart)
    }

    /// Acknowledges entries (`XACK`), taking them off the group’s pending list, and returns how many were pending.
    @discardableResult
    public func acknowledge(_ ids: [RedisStreamID], in group: Data, on key: RedisKey) async throws -> Int {
        guard !ids.isEmpty else { return 0 }
        let command = RedisCommand("XACK", arguments: [RedisArgument(key.bytes), RedisArgument(group)] + ids.map { RedisArgument($0.description) })
        return RedisModuleKeyReply.int(try await session.send(command, database: database)) ?? 0
    }

    /// Gives pending entries idle at least `minimumIdleMilliseconds` to `consumer` (`XCLAIM`) and returns the entries
    /// claimed. Entries deleted from the stream aren’t returned.
    public func claim(_ ids: [RedisStreamID], in group: Data, on key: RedisKey, for consumer: Data, minimumIdleMilliseconds: Int64 = 0,
                      options: RedisStreamClaimOptions = RedisStreamClaimOptions()) async throws -> [RedisStreamEntry] {
        guard !ids.isEmpty else { return [] }
        let command = Self.claimCommand(key, group: group, consumer: consumer, minimumIdle: minimumIdleMilliseconds, ids: ids, options: options, justIDs: false)
        return try RedisStreamReplies.entries(try await session.send(command, database: database))
    }

    /// Like `claim`, returning only the claimed IDs (`XCLAIM … JUSTID`), which doesn’t count as a delivery.
    public func claimIDs(_ ids: [RedisStreamID], in group: Data, on key: RedisKey, for consumer: Data, minimumIdleMilliseconds: Int64 = 0,
                         options: RedisStreamClaimOptions = RedisStreamClaimOptions()) async throws -> [RedisStreamID] {
        guard !ids.isEmpty else { return [] }
        let command = Self.claimCommand(key, group: group, consumer: consumer, minimumIdle: minimumIdleMilliseconds, ids: ids, options: options, justIDs: true)
        return try RedisStreamReplies.ids(try await session.send(command, database: database))
    }

    static func claimCommand(_ key: RedisKey, group: Data, consumer: Data, minimumIdle: Int64, ids: [RedisStreamID], options: RedisStreamClaimOptions,
                             justIDs: Bool) -> RedisCommand {
        var arguments: [RedisArgument] = [RedisArgument(key.bytes), RedisArgument(group), RedisArgument(consumer), RedisArgument(minimumIdle)]
        arguments += ids.map { RedisArgument($0.description) }
        arguments += options.arguments
        if justIDs { arguments.append("JUSTID") }
        return RedisCommand("XCLAIM", arguments: arguments)
    }

    /// Claims up to `count` pending entries idle at least `minimumIdleMilliseconds`, going through the pending list from
    /// `start` (`XAUTOCLAIM`, Redis 6.2 and later). Call again from `nextStart` until `isFinished`.
    public func autoClaim(in group: Data, on key: RedisKey, for consumer: Data, minimumIdleMilliseconds: Int64 = 0, from start: RedisStreamID = .zero,
                          count: Int = 100, justIDs: Bool = false) async throws -> RedisStreamAutoClaim {
        try requireVersion(RedisVersion(6, 2), for: "Claiming automatically")
        var arguments: [RedisArgument] = [RedisArgument(key.bytes), RedisArgument(group), RedisArgument(consumer), RedisArgument(minimumIdleMilliseconds),
                                          RedisArgument(start.description), "COUNT", RedisArgument(count)]
        if justIDs { arguments.append("JUSTID") }
        let reply = try await session.send(RedisCommand("XAUTOCLAIM", arguments: arguments), database: database)
        return try RedisStreamReplies.autoClaim(reply, justIDs: justIDs)
    }

    // MARK: Helpers

    private func send(_ name: String, _ key: RedisKey, _ more: [RedisArgument] = []) async throws -> RedisValue {
        try await session.send(RedisCommand(name, arguments: [RedisArgument(key.bytes)] + more), database: database)
    }

    private func send(_ name: String, _ subcommand: RedisArgument, _ key: RedisKey) async throws -> RedisValue {
        try await session.send(RedisCommand(name, subcommand, RedisArgument(key.bytes)), database: database)
    }

    /// Refuses an option the server is too old for.
    private func requireVersion(_ version: RedisVersion, for feature: String) throws {
        let serverVersion = session.server.version
        if serverVersion < version { throw RedisStreamError.needsNewerServer(feature: feature, version: version, serverVersion: serverVersion) }
    }
}
