import Foundation

// MARK: Values

/// A field and its value, or any two byte strings that go together.
struct RedisTransferPair: Hashable, Sendable {
    var name: Data
    var value: Data
}

/// A sorted set’s member and its score, as the exact text Redis gave (“1.5”, “inf”).
struct RedisTransferScored: Hashable, Sendable {
    var member: Data
    var score: String
}

/// A hash field that expires on its own, and the milliseconds it has left.
struct RedisTransferFieldTTL: Hashable, Sendable {
    var field: Data
    var milliseconds: Int64
}

/// A stream entry: its ID (“1700000000000-0”) and its fields, in order (a field may come twice).
struct RedisTransferStreamEntry: Hashable, Sendable {
    var id: String
    var fields: [RedisTransferPair]
}

/// A message a consumer group delivered and nobody acknowledged yet.
struct RedisTransferPendingEntry: Hashable, Sendable {
    var id: String
    var consumer: Data
    /// Milliseconds since it was last delivered.
    var idle: Int64
    var deliveries: Int64
}

/// A stream’s consumer group.
struct RedisTransferStreamGroup: Hashable, Sendable {
    var name: Data
    var lastDeliveredID: String
    /// Entries the group has read, when the server keeps count (Redis 7.0 and later).
    var entriesRead: Int64?
    var consumers: [Data]
    var pending: [RedisTransferPendingEntry]
}

/// What a stream holds besides its entries: the last ID it gave, its counters, and its consumer groups.
struct RedisTransferStreamState: Hashable, Sendable {
    var lastID: String
    var entriesAdded: Int64?
    var maxDeletedID: String?
    var groups: [RedisTransferStreamGroup]
}

/// A piece of a key’s value, as it’s read from a server or a file and written to a server or a file. A small key is
/// one or two pieces; a large one is many, in order (a string’s bytes, then more of them).
enum RedisTransferPart: Hashable, Sendable {
    case string(Data)
    case hash([RedisTransferPair])
    case fieldTTLs([RedisTransferFieldTTL])
    case list([Data])
    case set([Data])
    case sortedSet([RedisTransferScored])
    case stream([RedisTransferStreamEntry])
    case streamState(RedisTransferStreamState)
    /// A JSON document’s text, compact.
    case json([UInt8])
    /// A whole key as `DUMP` made it, and the version of the server that made it, when known.
    case dump(payload: Data, version: String?)
}

/// How reading a key ended.
enum RedisTransferRead: Sendable {
    /// The whole value, for a key read in one go.
    case parts([RedisTransferPart])
    /// Every part was handed out, for a key read a part at a time.
    case finished
    /// The key was gone (deleted or expired since it was listed).
    case gone
    /// The server refused a read: the key changed type since it was listed, say. The message says why.
    case failed(String)
    /// The reader of the parts asked to stop.
    case abandoned
}

// MARK: Reading

/// Reads keys’ values from a server: small keys whole, many in one pipeline; a large key a part at a time (`GETRANGE`
/// for a string, `HSCAN`, `SSCAN`, `LRANGE`, `ZRANGE` and `XRANGE` for collections), so it’s never held whole. Other
/// types are read with `DUMP`.
struct RedisTransferReader {
    /// A string longer than this is read in parts of this size.
    static let stringPart = 1 << 20
    /// A collection with more elements than this is read in parts of this many.
    static let elementPart = 1000

    let session: any RedisSession
    let database: Int
    let includesStreamGroups: Bool

    private var runner: any RedisCommandRunner { session.runner(database: database) }
    private var server: RedisServerInfo { session.server }

    /// Whether a key is read whole, in a pipeline with others: a string up to 1 MB, a collection of up to 1,000 elements,
    /// a JSON document, and anything read with `DUMP`. Streams are always read on their own.
    static func readsWhole(_ facts: RedisTransferFacts) -> Bool {
        switch facts.type {
        case .string: (facts.length ?? 0) <= stringPart
        case .hash, .list, .set, .sortedSet: (facts.length ?? Int.max) <= elementPart
        case .stream: false
        default: true
        }
    }

    // MARK: Whole

    /// Reads keys whole: each key’s parts (a hash’s fields’ times to live too, on servers that have them), `.gone` or
    /// `.failed`, in the keys’ order.
    func readWhole(_ facts: [RedisTransferFacts]) async throws -> [RedisTransferRead] {
        guard !facts.isEmpty else { return [] }
        let commands = facts.map(wholeCommand)
        let replies = try await RedisTransferPipelines.send(commands, on: runner)
        var reads = zip(facts, replies).map { parseWhole($1, type: $0.type) }
        guard server.capabilities.hashFieldExpiration else { return reads }
        var ttlCommands: [RedisCommand] = []
        var owners: [(read: Int, fields: [Data])] = []
        for (index, fact) in facts.enumerated() where fact.type == .hash {
            guard case .parts(let parts) = reads[index], case .hash(let pairs)? = parts.first, !pairs.isEmpty else { continue }
            let fields = pairs.map(\.name)
            ttlCommands.append(Self.fieldTTLCommand(fact.key.bytes, fields: fields))
            owners.append((index, fields))
        }
        let ttlReplies = try await RedisTransferPipelines.send(ttlCommands, on: runner)
        for (owner, reply) in zip(owners, ttlReplies) {
            guard case .parts(var parts) = reads[owner.read] else { continue }
            let ttls = Self.fieldTTLs(reply, fields: owner.fields)
            if !ttls.isEmpty { parts.append(.fieldTTLs(ttls)) }
            reads[owner.read] = .parts(parts)
        }
        return reads
    }

    private func wholeCommand(_ fact: RedisTransferFacts) -> RedisCommand {
        let key = RedisArgument(fact.key.bytes)
        switch fact.type {
        case .string: return RedisCommand("GET", key)
        case .hash: return RedisCommand("HGETALL", key)
        case .list: return RedisCommand("LRANGE", key, 0, -1)
        case .set: return RedisCommand("SMEMBERS", key)
        case .sortedSet: return RedisCommand("ZRANGE", key, 0, -1, "WITHSCORES")
        case .json: return RedisCommand("JSON.GET", key, ".")
        default: return RedisCommand("DUMP", key)
        }
    }

    private func parseWhole(_ reply: RedisValue, type: RedisKeyType) -> RedisTransferRead {
        if let error = reply.error { return .failed(error.text) }
        switch type {
        case .string:
            guard let data = reply.data else { return .gone }
            return .parts([.string(data)])
        case .hash:
            let pairs = Self.pairs(reply)
            return pairs.isEmpty ? .gone : .parts([.hash(pairs)])
        case .list:
            let items = reply.elements?.compactMap(\.data) ?? []
            return items.isEmpty ? .gone : .parts([.list(items)])
        case .set:
            let items = reply.elements?.compactMap(\.data) ?? []
            return items.isEmpty ? .gone : .parts([.set(items)])
        case .sortedSet:
            let items = Self.scored(reply)
            return items.isEmpty ? .gone : .parts([.sortedSet(items)])
        case .json:
            guard let data = reply.data else { return .gone }
            return .parts([.json(Array(data))])
        default:
            guard let data = reply.data else { return .gone }
            return .parts([.dump(payload: data, version: server.version.description)])
        }
    }

    // MARK: In parts

    /// Reads a key a part at a time, handing each to `body`, which says whether to go on. Returns `.finished`, `.gone`
    /// (nothing was there), `.failed` (the server refused a read) or `.abandoned`.
    func readInParts(_ fact: RedisTransferFacts, body: ([RedisTransferPart]) async throws -> Bool) async throws -> RedisTransferRead {
        do {
            switch fact.type {
            case .string: return try await readString(fact.key.bytes, body: body)
            case .hash: return try await readHash(fact.key.bytes, body: body)
            case .list: return try await readRange(fact.key.bytes, withScores: false, body: body)
            case .sortedSet: return try await readRange(fact.key.bytes, withScores: true, body: body)
            case .set: return try await readSet(fact.key.bytes, body: body)
            case .stream: return try await readStream(fact.key.bytes, body: body)
            default:
                let read = try await readWhole([fact]).first ?? .gone
                guard case .parts(let parts) = read else { return read }
                return try await body(parts) ? .finished : .abandoned
            }
        } catch let error as RedisError {
            return .failed(error.text)
        }
    }

    private func readString(_ key: Data, body: ([RedisTransferPart]) async throws -> Bool) async throws -> RedisTransferRead {
        var offset = 0
        while true {
            let reply = try await runner.send(RedisCommand("GETRANGE", RedisArgument(key), RedisArgument(offset), RedisArgument(offset + Self.stringPart - 1)))
            let data = reply.data ?? Data()
            if data.isEmpty { return offset == 0 ? .gone : .finished }
            guard try await body([.string(data)]) else { return .abandoned }
            if data.count < Self.stringPart { return .finished }
            offset += data.count
        }
    }

    private func readHash(_ key: Data, body: ([RedisTransferPart]) async throws -> Bool) async throws -> RedisTransferRead {
        var cursor = Data("0".utf8)
        var any = false
        repeat {
            let reply = try await runner.send(RedisCommand("HSCAN", RedisArgument(key), RedisArgument(cursor), "COUNT", RedisArgument(Self.elementPart)))
            guard let parts = reply.elements, parts.count == 2, let next = parts[0].data else { throw TransferError("The server’s answer to HSCAN couldn’t be read.") }
            cursor = next
            let pairs = Self.pairs(parts[1])
            guard !pairs.isEmpty else { continue }
            any = true
            var read: [RedisTransferPart] = [.hash(pairs)]
            if server.capabilities.hashFieldExpiration {
                let fields = pairs.map(\.name)
                let ttls = Self.fieldTTLs(try await runner.send(Self.fieldTTLCommand(key, fields: fields)), fields: fields)
                if !ttls.isEmpty { read.append(.fieldTTLs(ttls)) }
            }
            guard try await body(read) else { return .abandoned }
        } while cursor != Data("0".utf8)
        return any ? .finished : .gone
    }

    private func readSet(_ key: Data, body: ([RedisTransferPart]) async throws -> Bool) async throws -> RedisTransferRead {
        var cursor = Data("0".utf8)
        var any = false
        repeat {
            let reply = try await runner.send(RedisCommand("SSCAN", RedisArgument(key), RedisArgument(cursor), "COUNT", RedisArgument(Self.elementPart)))
            guard let parts = reply.elements, parts.count == 2, let next = parts[0].data else { throw TransferError("The server’s answer to SSCAN couldn’t be read.") }
            cursor = next
            let members = parts[1].elements?.compactMap(\.data) ?? []
            guard !members.isEmpty else { continue }
            any = true
            guard try await body([.set(members)]) else { return .abandoned }
        } while cursor != Data("0".utf8)
        return any ? .finished : .gone
    }

    /// A list’s elements (`LRANGE`) or a sorted set’s members by rank (`ZRANGE … WITHSCORES`), a part at a time.
    private func readRange(_ key: Data, withScores: Bool, body: ([RedisTransferPart]) async throws -> Bool) async throws -> RedisTransferRead {
        var start = 0
        while true {
            let end = start + Self.elementPart - 1
            let command = withScores
                ? RedisCommand("ZRANGE", RedisArgument(key), RedisArgument(start), RedisArgument(end), "WITHSCORES")
                : RedisCommand("LRANGE", RedisArgument(key), RedisArgument(start), RedisArgument(end))
            let reply = try await runner.send(command)
            let count: Int
            let part: RedisTransferPart
            if withScores {
                let members = Self.scored(reply)
                count = members.count
                part = .sortedSet(members)
            } else {
                let items = reply.elements?.compactMap(\.data) ?? []
                count = items.count
                part = .list(items)
            }
            if count == 0 { return start == 0 ? .gone : .finished }
            guard try await body([part]) else { return .abandoned }
            if count < Self.elementPart { return .finished }
            start += count
        }
    }

    private func readStream(_ key: Data, body: ([RedisTransferPart]) async throws -> Bool) async throws -> RedisTransferRead {
        var start = "-"
        var any = false
        while true {
            let reply = try await runner.send(RedisCommand("XRANGE", RedisArgument(key), RedisArgument(start), "+", "COUNT", RedisArgument(Self.elementPart)))
            let entries = Self.streamEntries(reply)
            if entries.count < Self.elementPart {
                // The last entries go with the stream’s state, so a small stream is one part.
                guard let state = try await streamState(key) else { return any ? .finished : .gone }
                var parts: [RedisTransferPart] = []
                if !entries.isEmpty { parts.append(.stream(entries)) }
                parts.append(.streamState(state))
                return try await body(parts) ? .finished : .abandoned
            }
            any = true
            guard try await body([.stream(entries)]) else { return .abandoned }
            start = RedisTransferStreamIDs.after(entries[entries.count - 1].id, server: server)
        }
    }

    /// The stream’s last ID, counters and, when they’re included, its groups; nil when the stream is gone.
    private func streamState(_ key: Data) async throws -> RedisTransferStreamState? {
        let info: RedisValue
        do {
            info = try await runner.send(RedisCommand("XINFO", "STREAM", RedisArgument(key)))
        } catch let error as RedisError where error.message.lowercased().contains("no such key") {
            return nil
        }
        var state = RedisTransferStreamState(lastID: info.field("last-generated-id")?.string ?? "0-0", entriesAdded: info.field("entries-added")?.int,
                                             maxDeletedID: info.field("max-deleted-entry-id")?.string, groups: [])
        guard includesStreamGroups, (info.field("groups")?.int ?? 0) > 0 else { return state }
        let groups = try await runner.send(RedisCommand("XINFO", "GROUPS", RedisArgument(key))).elements ?? []
        for group in groups {
            guard let name = group.field("name")?.data else { continue }
            let consumers = try await runner.send(RedisCommand("XINFO", "CONSUMERS", RedisArgument(key), RedisArgument(name))).elements ?? []
            state.groups.append(RedisTransferStreamGroup(
                name: name, lastDeliveredID: group.field("last-delivered-id")?.string ?? "0-0", entriesRead: group.field("entries-read")?.int,
                consumers: consumers.compactMap { $0.field("name")?.data }, pending: try await pending(key, group: name)
            ))
        }
        return state
    }

    /// Every pending entry of a group, a page at a time.
    private func pending(_ key: Data, group: Data) async throws -> [RedisTransferPendingEntry] {
        var entries: [RedisTransferPendingEntry] = []
        var start = "-"
        while true {
            let reply = try await runner.send(RedisCommand("XPENDING", RedisArgument(key), RedisArgument(group), RedisArgument(start), "+",
                                                           RedisArgument(Self.elementPart)))
            let page: [RedisTransferPendingEntry] = (reply.elements ?? []).compactMap { item in
                guard let fields = item.elements, fields.count >= 4, let id = fields[0].string, let consumer = fields[1].data else { return nil }
                return RedisTransferPendingEntry(id: id, consumer: consumer, idle: fields[2].int ?? 0, deliveries: fields[3].int ?? 1)
            }
            entries += page
            guard page.count == Self.elementPart, let last = page.last else { return entries }
            start = RedisTransferStreamIDs.after(last.id, server: server)
        }
    }

    // MARK: Replies

    /// A hash’s fields and values: a RESP3 map, or RESP2’s flat list.
    static func pairs(_ reply: RedisValue) -> [RedisTransferPair] {
        (reply.pairs ?? []).compactMap { pair in
            guard let name = pair.key.data, let value = pair.value.data else { return nil }
            return RedisTransferPair(name: name, value: value)
        }
    }

    /// A sorted set’s members and scores: RESP2’s flat list (scores as text), or RESP3’s pairs (scores as doubles,
    /// written back in the shortest form that reads as the same number).
    static func scored(_ reply: RedisValue) -> [RedisTransferScored] {
        guard let items = reply.elements, !items.isEmpty else { return [] }
        let pairs: [(RedisValue, RedisValue)]
        if items[0].elements != nil {
            pairs = items.compactMap { item in
                guard let pair = item.elements, pair.count == 2 else { return nil }
                return (pair[0], pair[1])
            }
        } else {
            pairs = stride(from: 0, to: items.count - 1, by: 2).map { (items[$0], items[$0 + 1]) }
        }
        return pairs.compactMap { member, score in
            guard let member = member.data, let text = scoreText(score) else { return nil }
            return RedisTransferScored(member: member, score: text)
        }
    }

    static func scoreText(_ value: RedisValue) -> String? {
        switch value {
        case .double(let number): RedisArgument.text(number)
        default: value.string
        }
    }

    /// A stream’s entries from `XRANGE`’s answer.
    static func streamEntries(_ reply: RedisValue) -> [RedisTransferStreamEntry] {
        (reply.elements ?? []).compactMap { item in
            guard let parts = item.elements, parts.count == 2, let id = parts[0].string else { return nil }
            return RedisTransferStreamEntry(id: id, fields: pairs(parts[1]))
        }
    }

    static func fieldTTLCommand(_ key: Data, fields: [Data]) -> RedisCommand {
        RedisCommand(arguments: [Data("HPTTL".utf8), key, Data("FIELDS".utf8), Data(String(fields.count).utf8)] + fields)
    }

    /// The fields that expire, from `HPTTL`’s answer (-1 for a field that doesn’t, -2 for one that’s gone).
    static func fieldTTLs(_ reply: RedisValue, fields: [Data]) -> [RedisTransferFieldTTL] {
        guard let values = reply.elements, values.count == fields.count else { return [] }
        return zip(fields, values).compactMap { field, value in
            guard let milliseconds = value.int, milliseconds >= 0 else { return nil }
            return RedisTransferFieldTTL(field: field, milliseconds: milliseconds)
        }
    }
}

/// Stream IDs as ranges need them.
enum RedisTransferStreamIDs {
    /// The start of the range after `id`: `(id` on Redis 6.2 and later, else the next ID there can be.
    static func after(_ id: String, server: RedisServerInfo) -> String {
        if server.version >= RedisVersion(6, 2) { return "(" + id }
        let parts = id.split(separator: "-", maxSplits: 1)
        guard parts.count == 2, let milliseconds = UInt64(parts[0]), let sequence = UInt64(parts[1]) else { return id }
        return sequence == .max ? "\(milliseconds + 1)-0" : "\(milliseconds)-\(sequence + 1)"
    }
}

// MARK: Writing

/// Turns a key’s parts into the commands that write them: `SET` then `APPEND`, `HSET`, `RPUSH`, `SADD`, `ZADD`, `XADD`
/// then `XSETID` and the groups, `JSON.SET`, and `RESTORE` for a whole key. A part with many elements is split into
/// commands of at most 1,000 elements or about 1 MB. What the target server can’t take (fields’ own times to live before
/// Redis 7.4, say) is left out and noted.
struct RedisTransferWriter {
    static let maxElements = 1000
    static let maxBytes = 1 << 20
    /// The consumer group made and dropped at once to make an empty stream, which `XADD` can’t.
    static let emptyStreamGroup = "puggledb-empty-stream"

    let key: Data
    /// The target server, whose version decides which commands and options are used.
    let server: RedisServerInfo
    private var wroteString = false
    private var wroteEntries = false
    /// What was left out, each said once.
    private(set) var leftOut: [String] = []

    init(key: Data, server: RedisServerInfo) {
        self.key = key
        self.server = server
    }

    private var keyArgument: RedisArgument { RedisArgument(key) }

    func delete() -> RedisCommand {
        RedisCommand("DEL", keyArgument)
    }

    /// Expires the key in `milliseconds`.
    func expire(milliseconds: Int64) -> RedisCommand {
        RedisCommand("PEXPIRE", keyArgument, RedisArgument(max(milliseconds, 1)))
    }

    /// Expires the key at a moment, in milliseconds since 1970.
    func expire(at moment: Int64) -> RedisCommand {
        RedisCommand("PEXPIREAT", keyArgument, RedisArgument(moment))
    }

    /// Restores a `DUMP` payload. `expiresAt` (milliseconds since 1970) is sent with `ABSTTL` on Redis 5.0 and later, and
    /// as the time left from `now` before that; `ttl` is milliseconds left. Neither: the key doesn’t expire.
    func restore(payload: Data, ttl: Int64? = nil, expiresAt: Int64? = nil, now: Int64 = 0, replacing: Bool) -> RedisCommand {
        var arguments: [RedisArgument] = [keyArgument]
        var absolute = false
        if let expiresAt {
            if server.version >= RedisVersion(5) {
                arguments.append(RedisArgument(expiresAt))
                absolute = true
            } else {
                arguments.append(RedisArgument(max(expiresAt - now, 1)))
            }
        } else if let ttl {
            arguments.append(RedisArgument(max(ttl, 1)))
        } else {
            arguments.append(0)
        }
        arguments.append(RedisArgument(payload))
        if replacing { arguments.append("REPLACE") }
        if absolute { arguments.append("ABSTTL") }
        return RedisCommand("RESTORE", arguments: arguments)
    }

    /// The commands that write the parts, in order.
    mutating func commands(for parts: [RedisTransferPart]) -> [RedisCommand] {
        var commands: [RedisCommand] = []
        for part in parts {
            switch part {
            case .string(let data):
                commands.append(RedisCommand(wroteString ? "APPEND" : "SET", keyArgument, RedisArgument(data)))
                wroteString = true
            case .hash(let pairs):
                let name = server.version >= RedisVersion(4) ? "HSET" : "HMSET"
                for group in Self.groups(pairs, size: { $0.name.count + $0.value.count }) {
                    commands.append(RedisCommand(arguments: [Data(name.utf8), key] + group.flatMap { [$0.name, $0.value] }))
                }
            case .fieldTTLs(let ttls):
                guard server.capabilities.hashFieldExpiration else {
                    note("its fields’ own times to live (they need Redis 7.4 or later)")
                    continue
                }
                var order: [Int64] = []
                var fields: [Int64: [Data]] = [:]
                for ttl in ttls {
                    if fields[ttl.milliseconds] == nil { order.append(ttl.milliseconds) }
                    fields[ttl.milliseconds, default: []].append(ttl.field)
                }
                for milliseconds in order {
                    for group in Self.groups(fields[milliseconds] ?? [], size: \.count) {
                        commands.append(RedisCommand(arguments: [Data("HPEXPIRE".utf8), key, Data(String(max(milliseconds, 1)).utf8), Data("FIELDS".utf8),
                                                                 Data(String(group.count).utf8)] + group))
                    }
                }
            case .list(let items):
                for group in Self.groups(items, size: \.count) { commands.append(RedisCommand(arguments: [Data("RPUSH".utf8), key] + group)) }
            case .set(let items):
                for group in Self.groups(items, size: \.count) { commands.append(RedisCommand(arguments: [Data("SADD".utf8), key] + group)) }
            case .sortedSet(let members):
                for group in Self.groups(members, size: { $0.member.count + $0.score.utf8.count }) {
                    commands.append(RedisCommand(arguments: [Data("ZADD".utf8), key] + group.flatMap { [Data($0.score.utf8), $0.member] }))
                }
            case .stream(let entries):
                for entry in entries where !entry.fields.isEmpty {
                    commands.append(RedisCommand(arguments: [Data("XADD".utf8), key, Data(entry.id.utf8)] + entry.fields.flatMap { [$0.name, $0.value] }))
                    wroteEntries = true
                }
            case .streamState(let state):
                commands += streamCommands(state)
            case .json(let text):
                commands.append(RedisCommand("JSON.SET", keyArgument, ".", RedisArgument(Data(text))))
            case .dump(let payload, _):
                commands.append(restore(payload: payload, replacing: false))
            }
        }
        return commands
    }

    private mutating func streamCommands(_ state: RedisTransferStreamState) -> [RedisCommand] {
        var commands: [RedisCommand] = []
        if !wroteEntries {
            commands.append(RedisCommand("XGROUP", "CREATE", keyArgument, RedisArgument(Self.emptyStreamGroup), "0", "MKSTREAM"))
            commands.append(RedisCommand("XGROUP", "DESTROY", keyArgument, RedisArgument(Self.emptyStreamGroup)))
            wroteEntries = true
        }
        let modern = server.version >= RedisVersion(7)
        if state.lastID != "0-0" {
            var arguments: [RedisArgument] = [keyArgument, RedisArgument(state.lastID)]
            if modern, let added = state.entriesAdded {
                arguments += ["ENTRIESADDED", RedisArgument(added)]
                if let maxDeleted = state.maxDeletedID { arguments += ["MAXDELETEDID", RedisArgument(maxDeleted)] }
            }
            commands.append(RedisCommand("XSETID", arguments: arguments))
        }
        for group in state.groups {
            var create: [RedisArgument] = ["CREATE", keyArgument, RedisArgument(group.name), RedisArgument(group.lastDeliveredID)]
            if modern, let read = group.entriesRead { create += ["ENTRIESREAD", RedisArgument(read)] }
            commands.append(RedisCommand("XGROUP", arguments: create))
            if server.version >= RedisVersion(6, 2) {
                for consumer in group.consumers {
                    commands.append(RedisCommand("XGROUP", "CREATECONSUMER", keyArgument, RedisArgument(group.name), RedisArgument(consumer)))
                }
            } else if group.consumers.contains(where: { consumer in !group.pending.contains { $0.consumer == consumer } }) {
                note("its consumers that have no pending entries (making them needs Redis 6.2 or later)")
            }
            for entry in group.pending {
                commands.append(RedisCommand("XCLAIM", keyArgument, RedisArgument(group.name), RedisArgument(entry.consumer), "0", RedisArgument(entry.id),
                                             "IDLE", RedisArgument(entry.idle), "RETRYCOUNT", RedisArgument(entry.deliveries), "FORCE", "JUSTID"))
            }
        }
        return commands
    }

    private mutating func note(_ text: String) {
        if !leftOut.contains(text) { leftOut.append(text) }
    }

    /// Splits items into runs of at most `maxElements` items and about `maxBytes` bytes (a run always has one item).
    static func groups<Item>(_ items: [Item], size: (Item) -> Int) -> [ArraySlice<Item>] {
        var groups: [ArraySlice<Item>] = []
        var start = 0
        var bytes = 0
        for (index, item) in items.enumerated() {
            let itemSize = size(item)
            if index > start, index - start >= maxElements || bytes + itemSize > maxBytes {
                groups.append(items[start..<index])
                start = index
                bytes = 0
            }
            bytes += itemSize
        }
        if start < items.count { groups.append(items[start...]) }
        return groups
    }
}
