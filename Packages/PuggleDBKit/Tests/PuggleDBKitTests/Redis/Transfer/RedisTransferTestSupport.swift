import Foundation
import Testing
@testable import PuggleDBKit

// Shared by the Redis transfer suites.

/// A small Redis kept in memory: enough of the keyspace commands that exports read and imports, copies and uploads
/// write, answered as a Redis of `version` answers them in RESP2, so a job’s work can be checked by reading the keys
/// back. Behind a `ScriptedRedisSession` (`session()`), which records what was sent.
///
/// `DUMP` payloads are tokens for values kept in a table every fake shares, marked with the major version of the fake
/// that made them; a fake of an older major version refuses them as Redis does (“DUMP payload version or checksum are
/// wrong”), and one without a value’s module refuses it (“Bad data format”).
final class FakeRedis: @unchecked Sendable {
    // Unchecked: the keyspace is only touched under `lock`.

    struct StreamID: Hashable, Comparable, CustomStringConvertible {
        var milliseconds: UInt64
        var sequence: UInt64

        static let zero = StreamID(milliseconds: 0, sequence: 0)

        init(milliseconds: UInt64, sequence: UInt64) {
            self.milliseconds = milliseconds
            self.sequence = sequence
        }

        /// “1-2”, or “1” (sequence `missing`).
        init?(_ text: String, missing: UInt64 = 0) {
            let parts = text.split(separator: "-", maxSplits: 1)
            guard let milliseconds = parts.first.flatMap({ UInt64($0) }) else { return nil }
            self.milliseconds = milliseconds
            if parts.count == 2 {
                guard let sequence = UInt64(parts[1]) else { return nil }
                self.sequence = sequence
            } else {
                sequence = missing
            }
        }

        var description: String { "\(milliseconds)-\(sequence)" }

        static func < (lhs: StreamID, rhs: StreamID) -> Bool {
            (lhs.milliseconds, lhs.sequence) < (rhs.milliseconds, rhs.sequence)
        }
    }

    struct StreamEntry: Hashable {
        var id: StreamID
        var fields: [Data]
    }

    struct Pending: Hashable {
        var consumer: Data
        var idle: Int64
        var deliveries: Int64
    }

    struct Group: Hashable {
        var lastDelivered: StreamID
        var entriesRead: Int64?
        var consumers: [Data]
        var pending: [StreamID: Pending]
    }

    struct Stream: Hashable {
        var entries: [StreamEntry] = []
        var lastID = StreamID.zero
        var entriesAdded: Int64 = 0
        var maxDeletedID = StreamID.zero
        var groupOrder: [Data] = []
        var groups: [Data: Group] = [:]
    }

    enum Value: Hashable {
        case string(Data)
        /// Fields in order, their values, and the moments (ms) fields expire at.
        case hash(fields: [Data], values: [Data: Data], expiry: [Data: Int64])
        case list([Data])
        case set([Data])
        case zset([Data: Double])
        case stream(Stream)
        /// Compact JSON text.
        case json(String)
        /// A module’s value: its type name (`TSDB-TYPE`…) and opaque bytes.
        case module(type: String, payload: Data)

        var typeName: String {
            switch self {
            case .string: "string"
            case .hash: "hash"
            case .list: "list"
            case .set: "set"
            case .zset: "zset"
            case .stream: "stream"
            case .json: "ReJSON-RL"
            case .module(let type, _): type
            }
        }

        static func hash(_ pairs: [(String, String)]) -> Value {
            .hash(fields: pairs.map { Data($0.0.utf8) }, values: Dictionary(pairs.map { (Data($0.0.utf8), Data($0.1.utf8)) }, uniquingKeysWith: { $1 }), expiry: [:])
        }
    }

    struct Entry: Hashable {
        var value: Value
        var expiresAt: Int64?
    }

    let version: RedisVersion
    let supportsJSON: Bool
    let moduleTypes: Set<String>
    let nodes: [RedisNode]
    private let lock = NSLock()
    private var databases: [Int: [Data: Entry]] = [:]
    /// Commands refused with NOPERM, by name.
    private var forbidden: Set<String> = []
    /// Commands the server doesn’t have (renamed away), by name.
    private var disabled: Set<String> = []

    private static let dumps = LockedValue<[String: Value]>([:])

    init(version: RedisVersion = RedisVersion(8, 2, 0), json: Bool = true,
         moduleTypes: Set<String> = ["TSDB-TYPE", "MBbloom--", "MBbloomCF", "CMSk-TYPE", "TopK-TYPE", "TDIS-TYPE", "vectorset"],
         nodes: [RedisNode] = [RedisNode(host: "127.0.0.1", port: 6379)]) {
        self.version = version
        supportsJSON = json
        self.moduleTypes = moduleTypes
        self.nodes = nodes
    }

    /// Three primaries sharing the slots, as a small cluster has them.
    static let clusterNodes = [
        RedisNode(host: "10.0.0.1", port: 7000, nodeID: "a", slots: [0...5460]),
        RedisNode(host: "10.0.0.2", port: 7001, nodeID: "b", slots: [5461...10922]),
        RedisNode(host: "10.0.0.3", port: 7002, nodeID: "c", slots: [10923...16383]),
    ]

    var isCluster: Bool { nodes.count > 1 || !(nodes.first?.slots.isEmpty ?? true) }

    /// What a session says of this server.
    var server: RedisServerInfo {
        let modules = moduleTypes.contains("TSDB-TYPE")
        return .scripted(version: version, mode: isCluster ? .cluster : .standalone) { capabilities in
            capabilities.json = self.supportsJSON
            capabilities.jsonVersion = self.supportsJSON ? RedisVersion(2, 8) : nil
            capabilities.timeSeries = modules
            capabilities.probabilistic = self.moduleTypes.contains("MBbloom--")
        }
    }

    /// A session on this server, recording what it’s sent.
    func session(name: String = "Fake", readOnly: Bool = false) -> ScriptedRedisSession {
        ScriptedRedisSession(profile: RedisProfile(name: name, isReadOnly: readOnly), server: server, nodes: nodes) { [self] command, database, node in
            respond(command, database: database, node: node)
        }
    }

    /// Refuses a command with NOPERM from now on.
    func forbid(_ name: String) {
        lock.withLock { _ = forbidden.insert(name.uppercased()) }
    }

    /// Answers a command as one the server doesn’t have from now on, as a server that renamed it away does.
    func disable(_ name: String) {
        lock.withLock { _ = disabled.insert(name.uppercased()) }
    }

    // MARK: The keyspace, for tests

    var now: Int64 { RedisTransferClock.now() }

    func put(_ key: String, _ value: Value, database: Int = 0, ttl: Int64? = nil) {
        put(Data(key.utf8), value, database: database, ttl: ttl)
    }

    func put(_ key: Data, _ value: Value, database: Int = 0, ttl: Int64? = nil) {
        let now = now
        lock.withLock { databases[database, default: [:]][key] = Entry(value: value, expiresAt: ttl.map { now + $0 }) }
    }

    func entry(_ key: String, database: Int = 0) -> Entry? {
        entry(Data(key.utf8), database: database)
    }

    func entry(_ key: Data, database: Int = 0) -> Entry? {
        let now = now
        return lock.withLock { live(key, database: database, now: now) }
    }

    /// Every live key of a database and its entry.
    func keyspace(database: Int = 0) -> [Data: Entry] {
        let now = now
        return lock.withLock { (databases[database] ?? [:]).filter { $0.value.expiresAt.map { $0 > now } ?? true } }
    }

    /// The keys’ values without their expiry, for comparing two servers.
    func values(database: Int = 0) -> [Data: Value] {
        keyspace(database: database).mapValues(\.value)
    }

    private func live(_ key: Data, database: Int, now: Int64) -> Entry? {
        guard let entry = databases[database]?[key] else { return nil }
        if let expiresAt = entry.expiresAt, expiresAt <= now {
            databases[database]?[key] = nil
            return nil
        }
        return entry
    }

    // MARK: Answering

    func respond(_ command: RedisCommand, database: Int, node: RedisNode?) -> RedisValue {
        let now = now
        return lock.withLock { handle(command, database: database, node: node, now: now) }
    }

    private static let wrongType = RedisValue.error(RedisError(message: "WRONGTYPE Operation against a key holding the wrong kind of value"))
    private static let syntax = RedisValue.error(RedisError(message: "ERR syntax error"))

    private func unknown(_ name: String) -> RedisValue {
        .error(RedisError(message: "ERR unknown command '\(name)', with args beginning with: "))
    }

    private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }
    private func int(_ data: Data) -> Int64? { Int64(text(data)) }

    private func handle(_ command: RedisCommand, database: Int, node: RedisNode?, now: Int64) -> RedisValue {
        let name = command.name
        let args = Array(command.arguments.dropFirst())
        if forbidden.contains(name) {
            return .error(RedisError(message: "NOPERM User default has no permissions to run the '\(name.lowercased())' command"))
        }
        if disabled.contains(name) { return unknown(name) }
        func key(_ index: Int = 0) -> Data { index < args.count ? args[index] : Data() }
        func get(_ key: Data) -> Entry? { live(key, database: database, now: now) }
        func set(_ key: Data, _ entry: Entry?) { databases[database, default: [:]][key] = entry }
        switch name {
        case "PING": return .simple("PONG")
        case "SELECT": return .ok
        case "FLUSHDB":
            databases[database] = [:]
            return .ok
        case "DBSIZE":
            return .integer(Int64(liveKeys(database: database, node: node, now: now).count))
        case "SCAN":
            return scan(args, database: database, node: node, now: now)
        case "TYPE":
            return .simple(get(key())?.value.typeName ?? "none")
        case "PTTL":
            guard let entry = get(key()) else { return .integer(-2) }
            return .integer(entry.expiresAt.map { max($0 - now, 0) } ?? -1)
        case "PEXPIRETIME":
            guard version >= RedisVersion(7) else { return unknown(name) }
            guard let entry = get(key()) else { return .integer(-2) }
            return .integer(entry.expiresAt ?? -1)
        case "EXISTS":
            return .integer(Int64(args.filter { get($0) != nil }.count))
        case "DEL", "UNLINK":
            var count: Int64 = 0
            for item in args where get(item) != nil {
                set(item, nil)
                count += 1
            }
            return .integer(count)
        case "PEXPIRE", "PEXPIREAT":
            guard var entry = get(key()), let amount = int(key(1)) else { return .integer(0) }
            let moment = name == "PEXPIRE" ? now + amount : amount
            if moment <= now {
                set(key(), nil)
            } else {
                entry.expiresAt = moment
                set(key(), entry)
            }
            return .integer(1)
        case "PERSIST":
            guard var entry = get(key()), entry.expiresAt != nil else { return .integer(0) }
            entry.expiresAt = nil
            set(key(), entry)
            return .integer(1)
        case "COPY":
            guard version >= RedisVersion(6, 2) else { return unknown(name) }
            guard let entry = get(key()) else { return .integer(0) }
            var targetDatabase = database
            var replace = false
            var index = 2
            while index < args.count {
                switch text(args[index]).uppercased() {
                case "DB":
                    targetDatabase = Int(int(key(index + 1)) ?? 0)
                    index += 1
                case "REPLACE": replace = true
                default: return Self.syntax
                }
                index += 1
            }
            if isCluster, RedisSlots.slot(for: key()) != RedisSlots.slot(for: key(1)) {
                return .error(RedisError(message: "CROSSSLOT Keys in request don't hash to the same slot"))
            }
            if !replace, live(key(1), database: targetDatabase, now: now) != nil { return .integer(0) }
            databases[targetDatabase, default: [:]][key(1)] = entry
            return .integer(1)
        case "DUMP":
            guard let entry = get(key()) else { return .null }
            let token = UUID().uuidString
            Self.dumps.withLock { $0[token] = entry.value }
            return .bulk(Data("FAKEDUMP \(version.major) \(token)".utf8))
        case "RESTORE":
            return restore(args, database: database, now: now)
        case "MEMORY":
            guard text(key()).uppercased() == "USAGE", let entry = get(key(1)) else { return .null }
            return .integer(Int64(56 + key(1).count + "\(entry.value)".utf8.count / 4))
        // Strings
        case "GET":
            guard let entry = get(key()) else { return .null }
            guard case .string(let data) = entry.value else { return Self.wrongType }
            return .bulk(data)
        case "SET":
            var entry = Entry(value: .string(key(1)), expiresAt: nil)
            if args.count >= 4, text(args[2]).uppercased() == "PX", let milliseconds = int(args[3]) { entry.expiresAt = now + milliseconds }
            set(key(), entry)
            return .ok
        case "APPEND":
            return modify(key(), database: database, now: now, empty: .string(Data())) { value in
                guard case .string(var data) = value else { return Self.wrongType }
                value = .string(Data())
                data += key(1)
                value = .string(data)
                return .integer(Int64(data.count))
            }
        case "GETRANGE":
            guard let entry = get(key()) else { return .bulk(Data()) }
            guard case .string(let data) = entry.value, let start = int(key(1)), let end = int(key(2)) else { return Self.wrongType }
            guard !data.isEmpty, start < data.count else { return .bulk(Data()) }
            let last = min(Int(end), data.count - 1)
            return .bulk(last < Int(start) ? Data() : Data(data[(data.startIndex + Int(start))...(data.startIndex + last)]))
        case "STRLEN":
            guard let entry = get(key()) else { return .integer(0) }
            guard case .string(let data) = entry.value else { return Self.wrongType }
            return .integer(Int64(data.count))
        default:
            return handleCollections(name, args, database: database, now: now)
        }
    }

    private func liveKeys(database: Int, node: RedisNode?, now: Int64) -> [Data] {
        let keys = (databases[database] ?? [:]).filter { $0.value.expiresAt.map { $0 > now } ?? true }.keys
        return keys.filter { key in
            guard let node, !node.slots.isEmpty else { return true }
            let slot = RedisSlots.slot(for: key)
            return node.slots.contains { $0.contains(slot) }
        }.sorted { $0.lexicographicallyPrecedes($1) }
    }

    private func scan(_ args: [Data], database: Int, node: RedisNode?, now: Int64) -> RedisValue {
        let cursor = Int(text(args.first ?? Data("0".utf8))) ?? 0
        var pattern: Data?
        var count = 10
        var type: String?
        var index = 1
        while index + 1 < args.count {
            switch text(args[index]).uppercased() {
            case "MATCH": pattern = args[index + 1]
            case "COUNT": count = Int(text(args[index + 1])) ?? 10
            case "TYPE": type = text(args[index + 1])
            default: return Self.syntax
            }
            index += 2
        }
        let keys = liveKeys(database: database, node: node, now: now)
        let window = keys.dropFirst(cursor).prefix(count)
        let found = window.filter { key in
            (pattern.map { FakeRedisGlob.matches(Array($0), Array(key)) } ?? true)
                && (type.map { live(key, database: database, now: now)?.value.typeName == $0 } ?? true)
        }
        let next = cursor + count >= keys.count ? 0 : cursor + count
        return .array([.bulk(Data(String(next).utf8)), .array(found.map(RedisValue.bulk))])
    }

    private func restore(_ args: [Data], database: Int, now: Int64) -> RedisValue {
        guard args.count >= 3, let ttl = int(args[1]) else { return Self.syntax }
        let options = Set(args.dropFirst(3).map { text($0).uppercased() })
        let parts = text(args[2]).split(separator: " ")
        guard parts.count == 3, parts[0] == "FAKEDUMP", let major = Int(parts[1]), let value = Self.dumps.withLock({ $0[String(parts[2])] }) else {
            return .error(RedisError(message: "ERR DUMP payload version or checksum are wrong"))
        }
        guard major <= version.major else { return .error(RedisError(message: "ERR DUMP payload version or checksum are wrong")) }
        switch value {
        case .module(let type, _) where !moduleTypes.contains(type): return .error(RedisError(message: "ERR Bad data format"))
        case .json where !supportsJSON: return .error(RedisError(message: "ERR Bad data format"))
        default: break
        }
        if !options.contains("REPLACE"), live(args[0], database: database, now: now) != nil {
            return .error(RedisError(message: "BUSYKEY Target key name already exists."))
        }
        let expiresAt: Int64? = ttl == 0 ? nil : options.contains("ABSTTL") ? ttl : now + ttl
        if let expiresAt, expiresAt <= now { return .ok }
        databases[database, default: [:]][args[0]] = Entry(value: value, expiresAt: expiresAt)
        return .ok
    }

    // MARK: Collections

    /// Changes a key’s value in place: the entry leaves the keyspace while `change` runs, so its storage isn’t shared and
    /// an append doesn’t copy everything already there. A missing key starts as `empty`, and is only kept when `change`
    /// succeeds.
    private func modify(_ key: Data, database: Int, now: Int64, empty: Value, _ change: (inout Value) -> RedisValue) -> RedisValue {
        let existing = live(key, database: database, now: now)
        var entry = existing ?? Entry(value: empty)
        databases[database]?[key] = nil
        let reply = change(&entry.value)
        if existing != nil || reply.error == nil { databases[database, default: [:]][key] = entry }
        return reply
    }

    private func handleCollections(_ name: String, _ args: [Data], database: Int, now: Int64) -> RedisValue {
        func key(_ index: Int = 0) -> Data { index < args.count ? args[index] : Data() }
        func get() -> Entry? { live(key(), database: database, now: now) }
        func set(_ entry: Entry?) { databases[database, default: [:]][key()] = entry }
        switch name {
        // Hashes
        case "HSET", "HMSET":
            guard args.count >= 3, args.count % 2 == 1 else { return .error(RedisError(message: "ERR wrong number of arguments for '\(name.lowercased())' command")) }
            return modify(key(), database: database, now: now, empty: .hash(fields: [], values: [:], expiry: [:])) { value in
                guard case .hash(var fields, var values, var expiry) = value else { return Self.wrongType }
                value = .string(Data())
                var added: Int64 = 0
                for index in stride(from: 1, to: args.count, by: 2) {
                    if values[args[index]] == nil {
                        fields.append(args[index])
                        added += 1
                    }
                    values[args[index]] = args[index + 1]
                    expiry[args[index]] = nil
                }
                value = .hash(fields: fields, values: values, expiry: expiry)
                return name == "HMSET" ? .ok : .integer(added)
            }
        case "HGETALL", "HSCAN", "HLEN", "HGET", "HPTTL", "HPEXPIRE":
            if (name == "HPTTL" || name == "HPEXPIRE"), version < RedisVersion(7, 4) { return unknown(name) }
            guard let entry = get() else {
                switch name {
                case "HGETALL": return .array([])
                case "HSCAN": return .array([.bulk("0"), .array([])])
                case "HGET": return .null
                case "HPTTL", "HPEXPIRE": return .array(Array(repeating: .integer(-2), count: max(args.count - 3, 0)))
                default: return .integer(0)
                }
            }
            guard case .hash(var fields, var values, var expiry) = entry.value else { return Self.wrongType }
            // Fields past their moment are gone.
            for field in fields where expiry[field].map({ $0 <= now }) ?? false {
                values[field] = nil
                expiry[field] = nil
            }
            fields = fields.filter { values[$0] != nil }
            switch name {
            case "HGETALL":
                return .array(fields.flatMap { [RedisValue.bulk($0), .bulk(values[$0] ?? Data())] })
            case "HSCAN":
                let cursor = Int(text(key(1))) ?? 0
                let count = args.count >= 4 ? Int(text(args[3])) ?? 10 : 10
                let window = fields.dropFirst(cursor).prefix(count)
                let next = cursor + count >= fields.count ? 0 : cursor + count
                return .array([.bulk(Data(String(next).utf8)), .array(window.flatMap { [RedisValue.bulk($0), .bulk(values[$0] ?? Data())] })])
            case "HLEN":
                return .integer(Int64(fields.count))
            case "HGET":
                return values[key(1)].map(RedisValue.bulk) ?? .null
            case "HPTTL":
                return .array(args.dropFirst(3).map { field in
                    guard values[field] != nil else { return .integer(-2) }
                    return .integer(expiry[field].map { max($0 - now, 0) } ?? -1)
                })
            default:
                guard let milliseconds = int(key(1)) else { return Self.syntax }
                var replies: [RedisValue] = []
                for field in args.dropFirst(4) {
                    if values[field] == nil {
                        replies.append(.integer(-2))
                    } else {
                        expiry[field] = now + milliseconds
                        replies.append(.integer(1))
                    }
                }
                set(Entry(value: .hash(fields: fields, values: values, expiry: expiry), expiresAt: entry.expiresAt))
                return .array(replies)
            }
        // Lists
        case "RPUSH":
            return modify(key(), database: database, now: now, empty: .list([])) { value in
                guard case .list(var items) = value else { return Self.wrongType }
                value = .string(Data())
                items += args.dropFirst()
                value = .list(items)
                return .integer(Int64(items.count))
            }
        case "LRANGE", "LLEN":
            guard let entry = get() else { return name == "LLEN" ? .integer(0) : .array([]) }
            guard case .list(let items) = entry.value else { return Self.wrongType }
            if name == "LLEN" { return .integer(Int64(items.count)) }
            return .array(Self.range(items, int(key(1)) ?? 0, int(key(2)) ?? -1).map(RedisValue.bulk))
        // Sets
        case "SADD":
            return modify(key(), database: database, now: now, empty: .set([])) { value in
                guard case .set(var members) = value else { return Self.wrongType }
                value = .string(Data())
                var known = Set(members)
                var added: Int64 = 0
                for member in args.dropFirst() where known.insert(member).inserted {
                    members.append(member)
                    added += 1
                }
                value = .set(members)
                return .integer(added)
            }
        case "SMEMBERS", "SSCAN", "SCARD":
            guard let entry = get() else { return name == "SCARD" ? .integer(0) : name == "SSCAN" ? .array([.bulk("0"), .array([])]) : .array([]) }
            guard case .set(let members) = entry.value else { return Self.wrongType }
            switch name {
            case "SMEMBERS": return .array(members.map(RedisValue.bulk))
            case "SCARD": return .integer(Int64(members.count))
            default:
                let cursor = Int(text(key(1))) ?? 0
                let count = args.count >= 4 ? Int(text(args[3])) ?? 10 : 10
                let next = cursor + count >= members.count ? 0 : cursor + count
                return .array([.bulk(Data(String(next).utf8)), .array(members.dropFirst(cursor).prefix(count).map(RedisValue.bulk))])
            }
        // Sorted sets
        case "ZADD":
            guard args.count >= 3, args.count % 2 == 1 else { return .error(RedisError(message: "ERR syntax error")) }
            let pairs = stride(from: 1, to: args.count, by: 2).map { (RedisValue.bulk(args[$0]).double, args[$0 + 1]) }
            guard pairs.allSatisfy({ $0.0 != nil }) else { return .error(RedisError(message: "ERR value is not a valid float")) }
            return modify(key(), database: database, now: now, empty: .zset([:])) { value in
                guard case .zset(var scores) = value else { return Self.wrongType }
                value = .string(Data())
                var added: Int64 = 0
                for (score, member) in pairs {
                    if scores[member] == nil { added += 1 }
                    scores[member] = score
                }
                value = .zset(scores)
                return .integer(added)
            }
        case "ZRANGE", "ZCARD", "ZSCORE":
            guard let entry = get() else { return name == "ZCARD" ? .integer(0) : name == "ZSCORE" ? .null : .array([]) }
            guard case .zset(let scores) = entry.value else { return Self.wrongType }
            if name == "ZCARD" { return .integer(Int64(scores.count)) }
            if name == "ZSCORE" { return scores[key(1)].map { .bulk(RedisArgument.text($0)) } ?? .null }
            let sorted = scores.sorted { $0.value != $1.value ? $0.value < $1.value : $0.key.lexicographicallyPrecedes($1.key) }
            let window = Self.range(sorted, int(key(1)) ?? 0, int(key(2)) ?? -1)
            let withScores = args.count > 3 && text(args[3]).uppercased() == "WITHSCORES"
            return .array(window.flatMap { withScores ? [RedisValue.bulk($0.key), .bulk(RedisArgument.text($0.value))] : [RedisValue.bulk($0.key)] })
        case "JSON.SET", "JSON.GET", "JSON.TYPE", "JSON.OBJLEN", "JSON.ARRLEN", "JSON.STRLEN":
            return json(name, args, database: database, now: now)
        default:
            if name.hasPrefix("X") { return stream(name, args, database: database, now: now) }
            return unknown(name)
        }
    }

    private static func range<Item>(_ items: [Item], _ start: Int64, _ stop: Int64) -> ArraySlice<Item> {
        let count = Int64(items.count)
        var first = start < 0 ? max(count + start, 0) : start
        let last = min(stop < 0 ? count + stop : stop, count - 1)
        first = min(first, count)
        guard first <= last, count > 0 else { return [] }
        return items[Int(first)...Int(last)]
    }

    // MARK: JSON

    private func json(_ name: String, _ args: [Data], database: Int, now: Int64) -> RedisValue {
        guard supportsJSON else { return unknown(name) }
        let key = args.first ?? Data()
        let entry = live(key, database: database, now: now)
        if name == "JSON.SET" {
            guard args.count >= 3, [".", "$"].contains(text(args[1])), let parsed = try? PGJSONParser.parse(Array(args[2])) else {
                return .error(RedisError(message: "ERR expected value"))
            }
            if let entry, case .json = entry.value {} else if entry != nil { return Self.wrongType }
            databases[database, default: [:]][key] = Entry(value: .json(String(decoding: PGJSONWriter.bytes(parsed, pretty: false), as: UTF8.self)),
                                                          expiresAt: entry?.expiresAt)
            return .ok
        }
        guard let entry else { return .null }
        guard case .json(let text) = entry.value, let document = try? PGJSONParser.parse(text) else { return Self.wrongType }
        let isPath = args.count > 1 && self.text(args[1]) == "$"
        switch name {
        case "JSON.GET":
            return .bulk(isPath ? "[\(text)]" : text)
        case "JSON.TYPE":
            let kind = switch document {
            case .object: "object"
            case .array: "array"
            case .string: "string"
            case .number(let digits): digits.contains(where: { $0 == "." || $0 == "e" || $0 == "E" }) ? "number" : "integer"
            case .bool: "boolean"
            case .null: "null"
            }
            return .simple(kind)
        case "JSON.OBJLEN":
            guard case .object(let members) = document else { return .error(RedisError(message: "ERR WRONGTYPE wrong type of path value")) }
            return .integer(Int64(members.count))
        case "JSON.ARRLEN":
            guard case .array(let items) = document else { return .error(RedisError(message: "ERR WRONGTYPE wrong type of path value")) }
            return .integer(Int64(items.count))
        default:
            guard case .string(let string) = document else { return .error(RedisError(message: "ERR WRONGTYPE wrong type of path value")) }
            return .integer(Int64(string.utf8.count))
        }
    }

    // MARK: Streams

    /// XADD, changing the stream in place.
    private func addEntry(_ key: Data, _ args: [Data], database: Int, now: Int64) -> RedisValue {
        func arg(_ index: Int) -> String { index < args.count ? text(args[index]) : "" }
        var index = 1
        var maxLength: Int?
        if arg(index).uppercased() == "MAXLEN" {
            maxLength = Int(arg(index + 1))
            index += 2
        }
        let fields = Array(args.dropFirst(index + 1))
        guard !fields.isEmpty, fields.count % 2 == 0 else { return .error(RedisError(message: "ERR wrong number of arguments for 'xadd' command")) }
        let given = arg(index)
        return modify(key, database: database, now: now, empty: .stream(Stream())) { value in
            guard case .stream(var stream) = value else { return Self.wrongType }
            value = .string(Data())
            let id: StreamID
            if given == "*" {
                let milliseconds = UInt64(now)
                id = milliseconds > stream.lastID.milliseconds ? StreamID(milliseconds: milliseconds, sequence: 0)
                    : StreamID(milliseconds: stream.lastID.milliseconds, sequence: stream.lastID.sequence + 1)
            } else {
                guard let parsed = StreamID(given) else {
                    value = .stream(stream)
                    return .error(RedisError(message: "ERR Invalid stream ID specified as stream command argument"))
                }
                guard parsed > stream.lastID, parsed > .zero else {
                    value = .stream(stream)
                    return .error(RedisError(message: "ERR The ID specified in XADD is equal or smaller than the target stream top item"))
                }
                id = parsed
            }
            stream.entries.append(StreamEntry(id: id, fields: fields))
            stream.lastID = id
            stream.entriesAdded += 1
            if let maxLength, stream.entries.count > maxLength {
                let dropped = stream.entries.prefix(stream.entries.count - maxLength)
                stream.maxDeletedID = dropped.last?.id ?? stream.maxDeletedID
                stream.entries.removeFirst(dropped.count)
            }
            value = .stream(stream)
            return .bulk(Data(id.description.utf8))
        }
    }

    private func stream(_ name: String, _ args: [Data], database: Int, now: Int64) -> RedisValue {
        // XGROUP and XINFO name a subcommand first, then the key.
        let keyIndex = name == "XGROUP" || name == "XINFO" ? 1 : 0
        let key = keyIndex < args.count ? args[keyIndex] : Data()
        if name == "XADD" { return addEntry(key, args, database: database, now: now) }
        let entry = live(key, database: database, now: now)
        var stream: Stream?
        if let entry {
            guard case .stream(let found) = entry.value else { return Self.wrongType }
            stream = found
        }
        func save(_ stream: Stream) {
            databases[database, default: [:]][key] = Entry(value: .stream(stream), expiresAt: entry?.expiresAt)
        }
        func arg(_ index: Int) -> String { index < args.count ? text(args[index]) : "" }
        switch name {
        case "XLEN":
            return .integer(Int64(stream?.entries.count ?? 0))
        case "XRANGE":
            guard let stream else { return .array([]) }
            var count = Int.max
            if arg(3).uppercased() == "COUNT" { count = Int(arg(4)) ?? Int.max }
            let startText = arg(1)
            let exclusive = startText.hasPrefix("(")
            let start: StreamID = startText == "-" ? .zero : StreamID(String(startText.drop { $0 == "(" })) ?? .zero
            let end: StreamID = arg(2) == "+" ? StreamID(milliseconds: .max, sequence: .max) : StreamID(arg(2), missing: .max) ?? .zero
            let found = stream.entries.filter { (exclusive ? $0.id > start : $0.id >= start) && $0.id <= end }.prefix(count)
            return .array(found.map { .array([.bulk(Data($0.id.description.utf8)), .array($0.fields.map(RedisValue.bulk))]) })
        case "XSETID":
            guard var stream, let id = StreamID(arg(1)) else { return .error(RedisError(message: "ERR no such key")) }
            if let top = stream.entries.last?.id, id < top {
                return .error(RedisError(message: "ERR The ID specified in XSETID is smaller than the target stream top item"))
            }
            var index = 2
            while index + 1 < args.count {
                guard version >= RedisVersion(7) else { return Self.syntax }
                switch arg(index).uppercased() {
                case "ENTRIESADDED": stream.entriesAdded = Int64(arg(index + 1)) ?? stream.entriesAdded
                case "MAXDELETEDID": stream.maxDeletedID = StreamID(arg(index + 1)) ?? stream.maxDeletedID
                default: return Self.syntax
                }
                index += 2
            }
            stream.lastID = id
            save(stream)
            return .ok
        case "XGROUP":
            switch arg(0).uppercased() {
            case "CREATE":
                var current = stream
                if current == nil {
                    guard args.dropFirst(4).contains(where: { text($0).uppercased() == "MKSTREAM" }) else {
                        return .error(RedisError(message: "ERR The XGROUP subcommand requires the key to exist."))
                    }
                    current = Stream()
                }
                guard var stream = current, args.count >= 4 else { return Self.syntax }
                let group = args[2]
                guard stream.groups[group] == nil else { return .error(RedisError(message: "BUSYGROUP Consumer Group name already exists")) }
                let id = arg(3) == "$" ? stream.lastID : StreamID(arg(3)) ?? .zero
                var entriesRead: Int64?
                if let position = args.firstIndex(where: { text($0).uppercased() == "ENTRIESREAD" }), position + 1 < args.count {
                    guard version >= RedisVersion(7) else { return Self.syntax }
                    entriesRead = int(args[position + 1])
                }
                stream.groups[group] = Group(lastDelivered: id, entriesRead: entriesRead, consumers: [], pending: [:])
                stream.groupOrder.append(group)
                save(stream)
                return .ok
            case "DESTROY":
                guard var stream, args.count >= 3 else { return .integer(0) }
                let existed = stream.groups.removeValue(forKey: args[2]) != nil
                stream.groupOrder.removeAll { $0 == args[2] }
                save(stream)
                return .integer(existed ? 1 : 0)
            case "CREATECONSUMER":
                guard version >= RedisVersion(6, 2) else { return Self.syntax }
                guard var stream, args.count >= 4, var group = stream.groups[args[2]] else { return .error(RedisError(message: "NOGROUP No such consumer group")) }
                guard !group.consumers.contains(args[3]) else { return .integer(0) }
                group.consumers.append(args[3])
                stream.groups[args[2]] = group
                save(stream)
                return .integer(1)
            default:
                return Self.syntax
            }
        case "XINFO":
            guard let stream else { return .error(RedisError(message: "ERR no such key")) }
            switch arg(0).uppercased() {
            case "STREAM":
                var fields: [RedisValue] = [.bulk("length"), .integer(Int64(stream.entries.count)), .bulk("last-generated-id"), .bulk(stream.lastID.description)]
                if version >= RedisVersion(7) {
                    fields += [.bulk("max-deleted-entry-id"), .bulk(stream.maxDeletedID.description), .bulk("entries-added"), .integer(stream.entriesAdded)]
                }
                fields += [.bulk("groups"), .integer(Int64(stream.groups.count))]
                return .array(fields)
            case "GROUPS":
                return .array(stream.groupOrder.compactMap { name in
                    guard let group = stream.groups[name] else { return nil }
                    var fields: [RedisValue] = [.bulk("name"), .bulk(name), .bulk("consumers"), .integer(Int64(group.consumers.count)),
                                                .bulk("pending"), .integer(Int64(group.pending.count)), .bulk("last-delivered-id"), .bulk(group.lastDelivered.description)]
                    if version >= RedisVersion(7) { fields += [.bulk("entries-read"), group.entriesRead.map(RedisValue.integer) ?? .null] }
                    return .array(fields)
                })
            case "CONSUMERS":
                guard args.count > 2, let group = stream.groups[args[2]] else { return .error(RedisError(message: "NOGROUP No such consumer group")) }
                return .array(group.consumers.map { consumer in
                    .array([.bulk("name"), .bulk(consumer), .bulk("pending"), .integer(Int64(group.pending.values.filter { $0.consumer == consumer }.count)),
                            .bulk("idle"), .integer(0)])
                })
            default:
                return Self.syntax
            }
        case "XPENDING":
            guard let stream, args.count >= 5, let group = stream.groups[args[1]] else { return .error(RedisError(message: "NOGROUP No such consumer group")) }
            let startText = arg(2)
            let exclusive = startText.hasPrefix("(")
            let start: StreamID = startText == "-" ? .zero : StreamID(String(startText.drop { $0 == "(" })) ?? .zero
            let count = Int(arg(4)) ?? 10
            let found = group.pending.keys.sorted().filter { exclusive ? $0 > start : $0 >= start }.prefix(count)
            return .array(found.map { id in
                let pending = group.pending[id]!
                return .array([.bulk(id.description), .bulk(pending.consumer), .integer(pending.idle), .integer(pending.deliveries)])
            })
        case "XCLAIM":
            guard var stream, args.count >= 5, var group = stream.groups[args[1]] else { return .error(RedisError(message: "NOGROUP No such consumer group")) }
            let consumer = args[2]
            var ids: [StreamID] = []
            var index = 4
            while index < args.count, let id = StreamID(arg(index)) {
                ids.append(id)
                index += 1
            }
            var idle: Int64 = 0
            var retries: Int64?
            var force = false
            while index < args.count {
                switch arg(index).uppercased() {
                case "IDLE":
                    idle = Int64(arg(index + 1)) ?? 0
                    index += 1
                case "RETRYCOUNT":
                    retries = Int64(arg(index + 1))
                    index += 1
                case "FORCE": force = true
                default: break
                }
                index += 1
            }
            var claimed: [RedisValue] = []
            for id in ids where stream.entries.contains(where: { $0.id == id }) && (force || group.pending[id] != nil) {
                group.pending[id] = Pending(consumer: consumer, idle: idle, deliveries: retries ?? (group.pending[id]?.deliveries ?? 0))
                if !group.consumers.contains(consumer) { group.consumers.append(consumer) }
                claimed.append(.bulk(id.description))
            }
            stream.groups[args[1]] = group
            save(stream)
            return .array(claimed)
        default:
            return unknown(name)
        }
    }
}

/// Redis’s glob patterns on bytes: `*`, `?`, `[abc]`, `[a-z]`, `[^a]` and `\` before a character to match it as it is.
enum FakeRedisGlob {
    static func matches(_ pattern: [UInt8], _ text: [UInt8]) -> Bool {
        match(pattern[...], text[...])
    }

    private static func match(_ pattern: ArraySlice<UInt8>, _ text: ArraySlice<UInt8>) -> Bool {
        guard let first = pattern.first else { return text.isEmpty }
        switch first {
        case UInt8(ascii: "*"):
            let rest = pattern.dropFirst()
            var candidate = text
            while true {
                if match(rest, candidate) { return true }
                guard !candidate.isEmpty else { return false }
                candidate = candidate.dropFirst()
            }
        case UInt8(ascii: "?"):
            return !text.isEmpty && match(pattern.dropFirst(), text.dropFirst())
        case UInt8(ascii: "["):
            guard let byte = text.first, let close = pattern.dropFirst().firstIndex(of: UInt8(ascii: "]")) else { return false }
            var set = pattern[(pattern.startIndex + 1)..<close]
            let negated = set.first == UInt8(ascii: "^")
            if negated { set = set.dropFirst() }
            var found = false
            var index = set.startIndex
            while index < set.endIndex {
                if index + 2 < set.endIndex, set[index + 1] == UInt8(ascii: "-") {
                    if (set[index]...set[index + 2]).contains(byte) { found = true }
                    index += 3
                } else {
                    if set[index] == byte { found = true }
                    index += 1
                }
            }
            return found != negated && match(pattern[(close + 1)...], text.dropFirst())
        case UInt8(ascii: "\\") where pattern.count > 1:
            return text.first == pattern[pattern.startIndex + 1] && match(pattern.dropFirst(2), text.dropFirst())
        default:
            return text.first == first && match(pattern.dropFirst(), text.dropFirst())
        }
    }
}

/// Helpers for the transfer suites: files in a folder of their own, and keys of every type.
enum RedisTransferTest {
    /// A folder for one test’s files, removed by the caller.
    static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDBRedisTransfer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The file’s lines.
    static func lines(_ url: URL) throws -> [String] {
        try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false).map(String.init).filter { !$0.isEmpty }
    }

    /// Bytes that aren’t UTF-8.
    static let binary = Data([0x00, 0xFF, 0xFE, 0x0A, 0x22, 0x5C, 0x80])

    /// A key of every type the transfers read and write by type, binary names and values among them, some expiring.
    static func fill(_ redis: FakeRedis, database: Int = 0) {
        redis.put("user:1", .string(Data("Ada \"Lovelace\"\nline two".utf8)), database: database)
        redis.put(binary, .string(binary + Data("tail".utf8)), database: database, ttl: 600_000)
        redis.put("profile:1", .hash(fields: [Data("name".utf8), binary], values: [Data("name".utf8): Data("Ada".utf8), binary: binary], expiry: [:]),
                  database: database)
        redis.put("queue", .list([Data("a".utf8), binary, Data("".utf8), Data("c d".utf8)]), database: database, ttl: 120_000)
        redis.put("tags", .set([Data("x".utf8), Data("y".utf8), binary]), database: database)
        redis.put("scores", .zset([Data("low".utf8): -1.5, Data("high".utf8): 1e300, binary: 0.1, Data("inf".utf8): .infinity]), database: database)
        var stream = FakeRedis.Stream()
        stream.entries = [
            FakeRedis.StreamEntry(id: FakeRedis.StreamID(milliseconds: 1_700_000_000_000, sequence: 0), fields: [Data("f".utf8), Data("v".utf8)]),
            FakeRedis.StreamEntry(id: FakeRedis.StreamID(milliseconds: 1_700_000_000_000, sequence: 1),
                                  fields: [Data("f".utf8), binary, Data("f".utf8), Data("again".utf8)]),
        ]
        stream.lastID = FakeRedis.StreamID(milliseconds: 1_700_000_000_005, sequence: 0)
        stream.entriesAdded = 5
        stream.maxDeletedID = FakeRedis.StreamID(milliseconds: 1_700_000_000_004, sequence: 0)
        stream.groupOrder = [Data("workers".utf8)]
        stream.groups[Data("workers".utf8)] = FakeRedis.Group(
            lastDelivered: FakeRedis.StreamID(milliseconds: 1_700_000_000_000, sequence: 1), entriesRead: 2, consumers: [Data("w1".utf8), Data("idle".utf8)],
            pending: [FakeRedis.StreamID(milliseconds: 1_700_000_000_000, sequence: 1): FakeRedis.Pending(consumer: Data("w1".utf8), idle: 5000, deliveries: 3)]
        )
        redis.put("events", .stream(stream), database: database)
        redis.put("doc", .json(#"{"name":"Ada","big":12345678901234567890.50,"tags":["a","b"],"nested":{"x":null}}"#), database: database)
        redis.put("series", .module(type: "TSDB-TYPE", payload: Data("samples".utf8)), database: database, ttl: 300_000)
    }

    /// Whether two servers’ keys are the same: their values, and when they expire. A copy keeps each key’s moment, so
    /// without `since` the moments must match exactly. A file carries the time each key had left, so a key read back
    /// expires as much later as passed between reading its time and writing it: with `since` (a moment from
    /// `FakeRedis.now`, taken before the export), at most the time since then, however slowly the test ran.
    static func sameKeys(_ first: FakeRedis, _ second: FakeRedis, database: Int = 0, secondDatabase: Int? = nil, since: Int64? = nil) -> Bool {
        let left = first.keyspace(database: database)
        let right = second.keyspace(database: secondDatabase ?? database)
        let lateness = since.map { first.now - $0 + 1 } ?? 0
        guard Set(left.keys) == Set(right.keys) else { return false }
        for (key, entry) in left {
            guard let other = right[key], comparable(entry.value) == comparable(other.value) else { return false }
            switch (entry.expiresAt, other.expiresAt) {
            case (nil, nil): continue
            case (let a?, let b?) where b >= a && b - a <= lateness: continue
            default: return false
            }
        }
        return true
    }

    /// A value with what can’t come back the same left out: a module’s payload token.
    private static func comparable(_ value: FakeRedis.Value) -> FakeRedis.Value {
        value
    }
}

/// A session that passes everything to another, recording how many commands each pipeline held, on it or on the
/// connections it opens.
final class PipelineCountingSession: RedisSession, @unchecked Sendable {
    // Unchecked: the only state is the locked list of sizes and the inner session, which is Sendable.
    let inner: any RedisSession
    private let sizes = LockedValue<[Int]>([])

    init(_ inner: any RedisSession) {
        self.inner = inner
    }

    /// Each pipeline’s number of commands, in order.
    var pipelineSizes: [Int] { sizes.value }

    var profile: RedisProfile { inner.profile }
    var server: RedisServerInfo { inner.server }
    var topology: RedisTopology { get async { await inner.topology } }
    var primaries: [RedisNode] { get async { await inner.primaries } }

    func send(_ command: RedisCommand, database: Int) async throws -> RedisValue {
        try await inner.send(command, database: database)
    }

    func pipeline(_ commands: [RedisCommand], database: Int) async throws -> [RedisValue] {
        sizes.withLock { $0.append(commands.count) }
        return try await inner.pipeline(commands, database: database)
    }

    func send(_ command: RedisCommand, database: Int, on node: RedisNode) async throws -> RedisValue {
        try await inner.send(command, database: database, on: node)
    }

    func pipeline(_ commands: [RedisCommand], database: Int, on node: RedisNode) async throws -> [RedisValue] {
        sizes.withLock { $0.append(commands.count) }
        return try await inner.pipeline(commands, database: database, on: node)
    }

    func openConnection(database: Int, on node: RedisNode?, name: String) async throws -> any RedisConnection {
        CountingConnection(try await inner.openConnection(database: database, on: node, name: name), sizes: sizes)
    }

    func refreshTopology() async throws {}

    func disconnect() async {
        await inner.disconnect()
    }

    private final class CountingConnection: RedisConnection, @unchecked Sendable {
        let inner: any RedisConnection
        let sizes: LockedValue<[Int]>

        init(_ inner: any RedisConnection, sizes: LockedValue<[Int]>) {
            self.inner = inner
            self.sizes = sizes
        }

        var node: RedisNode { inner.node }
        var protocolVersion: RedisProtocolVersion { inner.protocolVersion }
        var clientID: Int64? { inner.clientID }
        var database: Int { get async { await inner.database } }
        var isClosed: Bool { inner.isClosed }

        func send(_ command: RedisCommand) async throws -> RedisValue {
            try await inner.send(command)
        }

        func pipeline(_ commands: [RedisCommand]) async throws -> [RedisValue] {
            sizes.withLock { $0.append(commands.count) }
            return try await inner.pipeline(commands)
        }

        func sendWithoutReply(_ command: RedisCommand) async throws {
            try await inner.sendWithoutReply(command)
        }

        func messages() -> AsyncThrowingStream<RedisValue, any Error> {
            inner.messages()
        }

        func close() async {
            await inner.close()
        }
    }
}
