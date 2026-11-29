import Foundation
@testable import PuggleDBKit

// Shared by the key browser’s suites.

/// Three cluster primaries splitting the slots, and the replica of the first.
enum RedisTestCluster {
    static let first = RedisNode(host: "10.0.0.1", port: 7000, nodeID: "a", slots: [0...5460])
    static let second = RedisNode(host: "10.0.0.2", port: 7001, nodeID: "b", slots: [5461...10922])
    static let third = RedisNode(host: "10.0.0.3", port: 7002, nodeID: "c", slots: [10923...16383])
    static let replica = RedisNode(host: "10.0.0.4", port: 7003, role: .replica, nodeID: "d", primaryID: "a")
    static let primaries = [first, second, third]
    static let nodes = primaries + [replica]

    /// The primary that serves a key.
    static func primary(for key: String) -> RedisNode {
        let slot = RedisSlots.slot(for: key)
        return primaries.first { $0.slots.contains { $0.contains(slot) } } ?? first
    }
}

/// A keyspace held in memory, spread over servers as a cluster spreads it (or all on one server), answering the
/// commands the scanner, the key operations and bulk delete send: SCAN with MATCH, COUNT and TYPE (its cursor is the
/// position in a fixed order, moving COUNT at a time), DBSIZE, INFO keyspace, TYPE, EXISTS, UNLINK and DEL. Deleted keys
/// keep their place, so a scan that deletes as it goes still sees every other key.
final class FakeKeyspace: @unchecked Sendable {
    // Unchecked: `entries` and the counters are only touched under `lock`.
    struct Entry {
        var key: Data
        var type: String
        var isDeleted = false
    }

    let nodes: [RedisNode]
    private let lock = NSLock()
    private var entries: [String: [Entry]] = [:]
    /// Where each key is in its server’s entries.
    private var positions: [Data: Int] = [:]
    private var unlinkCount = 0
    private var scanCalls: [String: Int] = [:]

    /// Answers `SCAN … TYPE` with a syntax error, as a server without the option does.
    var refusesScanType = false
    /// Answers `DBSIZE` with an ACL refusal.
    var refusesDBSize = false
    /// Answers `INFO` with an ACL refusal.
    var refusesInfo = false
    /// Answers `DBSIZE` with 0 whatever it holds.
    var reportsZeroSize = false
    /// A refusal for deleting a key, or nil to delete it.
    var deleteRefusal: @Sendable (Data) -> String? = { _ in nil }
    /// Runs before each SCAN on a server: to stop a bulk delete in the middle, say.
    var beforeScan: @Sendable (String) -> Void = { _ in }

    /// Keys named by text, with their types, on `nodes` (one node: standalone).
    init(nodes: [RedisNode] = [RedisNode(host: "127.0.0.1", port: 6379)], keys: [(String, String)]) {
        self.nodes = nodes
        for (name, type) in keys { add(Data(name.utf8), type: type) }
    }

    /// Adds a key at the end of its server’s order.
    func add(_ key: Data, type: String) {
        let address = node(for: key).address
        lock.withLock {
            positions[key] = entries[address, default: []].count
            entries[address, default: []].append(Entry(key: key, type: type))
        }
    }

    /// The server that holds a key: the one whose slots have it, or the only one.
    func node(for key: Data) -> RedisNode {
        let primaries = nodes.filter { $0.role == .primary }
        guard primaries.count > 1 else { return primaries.first ?? nodes[0] }
        let slot = RedisSlots.slot(for: key)
        return primaries.first { $0.slots.contains { $0.contains(slot) } } ?? primaries[0]
    }

    /// The keys still there, as text, sorted.
    var remaining: [String] {
        lock.withLock { entries.values.flatMap { $0 }.filter { !$0.isDeleted }.map { String(decoding: $0.key, as: UTF8.self) }.sorted() }
    }

    /// The keys still there on one server.
    func remaining(on node: RedisNode) -> Int {
        lock.withLock { (entries[node.address] ?? []).filter { !$0.isDeleted }.count }
    }

    /// UNLINK and DEL commands answered.
    var deletions: Int { lock.withLock { unlinkCount } }

    /// SCAN calls answered by a server.
    func scans(on node: RedisNode) -> Int { lock.withLock { scanCalls[node.address] ?? 0 } }

    /// A session over this keyspace.
    func session(server: RedisServerInfo = .scripted(), profile: RedisProfile = RedisProfile()) -> ScriptedRedisSession {
        ScriptedRedisSession(profile: profile, server: server, nodes: nodes) { [self] command, database, node in
            respond(command, database: database, node: node)
        }
    }

    func respond(_ command: RedisCommand, database: Int, node: RedisNode?) -> RedisValue {
        let arguments = command.arguments.dropFirst().map { $0 }
        switch command.name {
        case "SCAN":
            return scan(arguments, on: node ?? nodes[0])
        case "DBSIZE":
            if refusesDBSize { return .error(RedisError(message: "NOPERM this user has no permissions to run the 'dbsize' command")) }
            if reportsZeroSize { return .integer(0) }
            return .integer(Int64(remaining(on: node ?? nodes[0])))
        case "INFO":
            if refusesInfo { return .error(RedisError(message: "NOPERM this user has no permissions to run the 'info' command")) }
            let count = remaining(on: node ?? nodes[0])
            return .bulk("# Keyspace\r\n" + (count > 0 ? "db\(database):keys=\(count),expires=0,avg_ttl=0\r\n" : ""))
        case "TYPE":
            return .simple(type(of: arguments[0]) ?? "none")
        case "EXISTS":
            return .integer(type(of: arguments[0]) == nil ? 0 : 1)
        case "UNLINK", "DEL":
            return delete(arguments[0])
        default:
            return .error(RedisError(message: "ERR not scripted: \(command.description)"))
        }
    }

    private func type(of key: Data) -> String? {
        let address = node(for: key).address
        return lock.withLock {
            guard let index = positions[key], let entry = entries[address]?[index], !entry.isDeleted else { return nil }
            return entry.type
        }
    }

    private func delete(_ key: Data) -> RedisValue {
        if let refusal = deleteRefusal(key) { return .error(RedisError(message: refusal)) }
        let address = node(for: key).address
        return lock.withLock {
            unlinkCount += 1
            guard let index = positions[key], entries[address]?[index].isDeleted == false else { return .integer(0) }
            entries[address]?[index].isDeleted = true
            return .integer(1)
        }
    }

    private func scan(_ arguments: [Data], on node: RedisNode) -> RedisValue {
        beforeScan(node.address)
        let cursor = Int(String(decoding: arguments[0], as: UTF8.self)) ?? 0
        var pattern = RedisPattern.all
        var count = 10
        var type: String?
        var index = 1
        while index + 1 < arguments.count {
            let option = String(decoding: arguments[index], as: UTF8.self).uppercased()
            switch option {
            case "MATCH": pattern = RedisPattern(arguments[index + 1])
            case "COUNT": count = Int(String(decoding: arguments[index + 1], as: UTF8.self)) ?? 10
            case "TYPE": type = String(decoding: arguments[index + 1], as: UTF8.self)
            default: break
            }
            index += 2
        }
        if type != nil, refusesScanType { return .error(RedisError(message: "ERR syntax error")) }
        return lock.withLock {
            scanCalls[node.address, default: 0] += 1
            let all = entries[node.address] ?? []
            let end = min(cursor + count, all.count)
            let found = cursor < end ? all[cursor..<end].filter { entry in
                !entry.isDeleted && pattern.matches(entry.key) && (type.map { $0.caseInsensitiveCompare(entry.type) == .orderedSame } ?? true)
            } : []
            let next = end >= all.count ? 0 : end
            return .array([.bulk(String(next)), .array(found.map { .bulk($0.key) })])
        }
    }
}

/// Records what a progress callback was given, from any task.
final class RedisKeysRecorder<Value: Sendable>: @unchecked Sendable {
    // Unchecked: `items` is only touched under `lock`.
    private let lock = NSLock()
    private var items: [Value] = []

    func append(_ value: Value) { lock.withLock { items.append(value) } }
    var values: [Value] { lock.withLock { items } }
}

/// Answers from a table of command lines, and transactions as Redis does: `QUEUED` for each command after `MULTI`, then
/// their replies from the table together for `EXEC`. A line missing from the table gets an error reply.
final class RedisKeysScript: @unchecked Sendable {
    // Unchecked: `queued` is only touched under `lock`.
    private let lock = NSLock()
    private var queued: [RedisCommand]?
    let replies: [String: RedisValue]

    init(_ replies: [String: RedisValue]) {
        self.replies = replies
    }

    func respond(_ command: RedisCommand) -> RedisValue {
        lock.withLock {
            switch command.name {
            case "MULTI":
                queued = []
                return .ok
            case "EXEC":
                let commands = queued ?? []
                queued = nil
                return .array(commands.map(reply))
            default:
                if queued != nil {
                    queued?.append(command)
                    return .simple("QUEUED")
                }
                return reply(command)
            }
        }
    }

    private func reply(_ command: RedisCommand) -> RedisValue {
        replies[command.description] ?? .error(RedisError(message: "ERR not scripted: \(command.description)"))
    }
}

/// Small helpers for the key browser’s suites.
enum RedisKeysFixtures {
    /// A session answering from a table of command lines (and transactions, as `RedisKeysScript` does).
    static func session(_ replies: [String: RedisValue], server: RedisServerInfo = .scripted(), profile: RedisProfile = RedisProfile(),
                        nodes: [RedisNode] = [RedisNode(host: "127.0.0.1", port: 6379)]) -> ScriptedRedisSession {
        let script = RedisKeysScript(replies)
        return ScriptedRedisSession(profile: profile, server: server, nodes: nodes) { command, _, _ in script.respond(command) }
    }

    /// `WRONGTYPE`, as Redis sends it.
    static let wrongType = RedisValue.error(RedisError(message: "WRONGTYPE Operation against a key holding the wrong kind of value"))

    /// An array of integers: `integers(1, -1)`.
    static func integers(_ values: Int64...) -> RedisValue { .array(values.map { .integer($0) }) }

    /// The lines a scripted session was sent, each with the server it went to (“10.0.0.1:7000 SCAN 0 COUNT 500”), or
    /// “routed” when the session chose the server.
    static func lines(_ session: ScriptedRedisSession) -> [String] {
        session.sent.map { ($0.node?.address ?? "routed") + " " + $0.command.description }
    }

    /// A read-only connection’s profile.
    static var readOnlyProfile: RedisProfile {
        var profile = RedisProfile()
        profile.isReadOnly = true
        return profile
    }
}
