import Foundation
@testable import PuggleDBKit

/// A cluster of scripted servers, one listener per node: each primary serves its slots from its own keys and answers
/// `MOVED` for the others, `ASK` for keys of a slot it's handing to another node, and `CROSSSLOT` for commands whose
/// keys are in several slots. Replicas answer `MOVED` unless the connection said `READONLY`. `CLUSTER SHARDS` (or
/// `CLUSTER SLOTS` alone, as before Redis 7) describes the nodes as they're laid out now, so tests can move slots,
/// migrate them, and take nodes away.
final class ScriptedRedisCluster: Sendable {
    struct Node: Sendable {
        var id: String
        /// The host the node announces.
        var host: String
        var port: Int
        var isPrimary: Bool
        /// A replica's primary, by index.
        var primary: Int?
        var isGone = false
    }

    struct Layout: Sendable {
        var nodes: [Node] = []
        /// Each slot's primary, by index (-1 for none).
        var owners = [Int](repeating: -1, count: RedisSlots.count)
        /// Slots being handed from their owner to another node.
        var migrating: [Int: Int] = [:]
        var knowsShards = true
    }

    let servers: [ScriptedRedisServer]
    private let layout: LockedValue<Layout>

    private init(servers: [ScriptedRedisServer], layout: LockedValue<Layout>) {
        self.servers = servers
        self.layout = layout
    }

    /// `primaries` primaries splitting the slots evenly, each with `replicas` replicas, announcing `host(index)` (the
    /// real port either way).
    static func start(primaries: Int = 3, replicas: Int = 1, knowsShards: Bool = true, host: @escaping @Sendable (Int) -> String = { _ in "127.0.0.1" },
                      _ configure: @escaping @Sendable (inout ScriptedRedisServer.Settings) -> Void = { _ in }) async throws -> ScriptedRedisCluster {
        let layout = LockedValue(Layout())
        let count = primaries * (1 + replicas)
        var servers: [ScriptedRedisServer] = []
        for index in 0..<count {
            let server = try await ScriptedRedisServer.start { settings in
                settings.mode = "cluster"
                configure(&settings)
                let scripted = settings.respond
                settings.respond = { command, client in
                    if let answer = Self.answer(command, client: client, node: index, layout: layout) { return answer }
                    return await scripted(command, client)
                }
            }
            servers.append(server)
        }
        let ports = servers.map { Int($0.port) }
        layout.withLock { layout in
            layout.knowsShards = knowsShards
            for index in 0..<count {
                let isPrimary = index < primaries
                layout.nodes.append(Node(id: String(format: "%040d", index + 1), host: host(index), port: ports[index], isPrimary: isPrimary,
                                         primary: isPrimary ? nil : (index - primaries) % primaries))
            }
            // Split as Redis's own tools do: 0–5460, 5461–10922 and 10923–16383 for three.
            let share = Double(RedisSlots.count) / Double(primaries)
            for primary in 0..<primaries {
                let first = Int((Double(primary) * share).rounded())
                let last = Int((Double(primary + 1) * share).rounded()) - 1
                for slot in first...min(last, RedisSlots.count - 1) { layout.owners[slot] = primary }
            }
        }
        return ScriptedRedisCluster(servers: servers, layout: layout)
    }

    func stop() {
        for server in servers { server.stop() }
    }

    var nodes: [Node] { layout.value.nodes }

    /// The index of the primary that serves `key`'s slot.
    func owner(of key: String) -> Int {
        layout.value.owners[RedisSlots.slot(for: key)]
    }

    /// The server that serves `key` now.
    func server(for key: String) -> ScriptedRedisServer {
        servers[owner(of: key)]
    }

    /// Stores a key on the node that serves it (and its replicas), as if written through the cluster.
    func set(_ key: String, _ value: String) {
        let owner = owner(of: key)
        for (index, node) in nodes.enumerated() where index == owner || node.primary == owner {
            servers[index].set(Data(key.utf8), Data(value.utf8), database: 0)
        }
    }

    /// A seed host for profiles: the first node.
    var seed: RedisHost { RedisHost(host: "127.0.0.1", port: Int(servers[0].port)) }

    /// A profile for the cluster, seeded with the first node.
    func profile(_ configure: (inout RedisProfile) -> Void = { _ in }) -> RedisProfile {
        var profile = RedisProfile(name: "Scripted cluster", hosts: [seed])
        profile.connectTimeoutSeconds = 30
        configure(&profile)
        return profile
    }

    /// Moves `slot` to the node at `index` at once (later commands for it get `MOVED` from its old owner).
    func move(slot: Int, to index: Int) {
        layout.withLock { layout in
            layout.owners[slot] = index
            layout.migrating[slot] = nil
        }
    }

    /// Starts handing `slot` to the node at `index`: its owner answers `ASK` for keys it doesn't have.
    func migrate(slot: Int, to index: Int) {
        layout.withLock { $0.migrating[slot] = index }
    }

    /// Leaves slots without a primary, as a cluster still being set up.
    func unassign(_ slots: ClosedRange<Int>) {
        layout.withLock { layout in
            for slot in slots { layout.owners[slot] = -1 }
        }
    }

    /// Stops the node at `index`, and gives its slots to `heir` (promoted, when it was a replica).
    func remove(_ index: Int, heir: Int) {
        servers[index].stop()
        layout.withLock { layout in
            layout.nodes[index].isGone = true
            layout.nodes[heir].isPrimary = true
            layout.nodes[heir].primary = nil
            for slot in 0..<RedisSlots.count where layout.owners[slot] == index { layout.owners[slot] = heir }
        }
    }

    // MARK: Answering

    private static func answer(_ command: RedisCommand, client: ScriptedRedisClient, node index: Int, layout: LockedValue<Layout>) -> ScriptedRedisServer.Reply? {
        let current = layout.value
        func error(_ message: String) -> ScriptedRedisServer.Reply { .value(.error(RedisError(message: message))) }
        func address(_ node: Int) -> String { "\(current.nodes[node].host):\(current.nodes[node].port)" }
        switch command.name {
        case "CLUSTER":
            switch RedisClientRules.subcommand(command) {
            case "SHARDS":
                guard current.knowsShards else { return error("ERR unknown subcommand 'SHARDS'. Try CLUSTER HELP.") }
                return .value(shards(current))
            case "SLOTS":
                return .value(slots(current))
            case "MYID":
                return .value(.bulk(current.nodes[index].id))
            case "INFO":
                return .value(.bulk("cluster_state:ok\r\ncluster_enabled:1\r\ncluster_known_nodes:\(current.nodes.filter { !$0.isGone }.count)\r\n"))
            default:
                return nil
            }
        case "READONLY":
            client.mark("readonly")
            return .value(.ok)
        case "READWRITE":
            _ = client.takeMark("readonly")
            return .value(.ok)
        case "ASKING":
            client.mark("asking")
            return .value(.ok)
        default:
            break
        }
        let keys = keyPositions(command).map { command.arguments[$0] }
        guard let first = keys.first else { return nil }
        let slots = Set(keys.map { RedisSlots.slot(for: $0) })
        guard slots.count == 1, let slot = slots.first else {
            return error("CROSSSLOT Keys in request don't hash to the same slot")
        }
        let owner = current.owners[slot]
        guard owner >= 0 else { return error("CLUSTERDOWN Hash slot not served") }
        let node = current.nodes[index]
        let asking = client.takeMark("asking")
        if owner == index {
            if let target = current.migrating[slot], client.server(has: first) == false {
                return error("ASK \(slot) \(address(target))")
            }
            return nil
        }
        if asking, current.migrating[slot] == index { return nil }
        if !node.isPrimary, node.primary == owner, client.hasMark("readonly"), isRead(command) { return nil }
        return error("MOVED \(slot) \(address(owner))")
    }

    /// Where the keys are in the commands tests send.
    static func keyPositions(_ command: RedisCommand) -> [Int] {
        let count = command.arguments.count
        switch command.name {
        case "DEL", "UNLINK", "EXISTS", "TOUCH", "MGET", "WATCH":
            return count > 1 ? Array(1..<count) : []
        case "MSET", "MSETNX":
            return count > 1 ? Array(stride(from: 1, to: count, by: 2)) : []
        case "EVAL", "EVALSHA":
            guard count > 2, let keys = Int(String(decoding: command.arguments[2], as: UTF8.self)), keys > 0 else { return [] }
            return Array(3..<min(3 + keys, count))
        case "GET", "SET", "INCR", "HSET", "HGET", "TYPE", "TTL", "EXPIRE", "LPUSH", "SPUBLISH", "GETSET", "APPEND", "STRLEN":
            return count > 1 ? [1] : []
        default:
            return []
        }
    }

    private static func isRead(_ command: RedisCommand) -> Bool {
        ["GET", "MGET", "EXISTS", "HGET", "TYPE", "TTL", "STRLEN"].contains(command.name)
    }

    /// `CLUSTER SHARDS` for the layout.
    private static func shards(_ layout: Layout) -> RedisValue {
        var result: [RedisValue] = []
        for (index, node) in layout.nodes.enumerated() where node.isPrimary && !node.isGone {
            let ranges = RedisClusterSlotMap.ranges((0..<RedisSlots.count).filter { layout.owners[$0] == index })
            let members = [index] + layout.nodes.indices.filter { layout.nodes[$0].primary == index && !layout.nodes[$0].isGone && !layout.nodes[$0].isPrimary }
            result.append(.map([
                RedisPair(key: .bulk("slots"), value: .array(ranges.flatMap { [RedisValue.integer(Int64($0.lowerBound)), .integer(Int64($0.upperBound))] })),
                RedisPair(key: .bulk("nodes"), value: .array(members.map { member in
                    let described = layout.nodes[member]
                    return .map([
                        RedisPair(key: .bulk("id"), value: .bulk(described.id)), RedisPair(key: .bulk("port"), value: .integer(Int64(described.port))),
                        RedisPair(key: .bulk("ip"), value: .bulk(described.host)), RedisPair(key: .bulk("endpoint"), value: .bulk(described.host)),
                        RedisPair(key: .bulk("role"), value: .bulk(described.isPrimary ? "master" : "replica")),
                        RedisPair(key: .bulk("replication-offset"), value: .integer(0)), RedisPair(key: .bulk("health"), value: .bulk("online")),
                    ])
                })),
            ]))
        }
        return .array(result)
    }

    /// `CLUSTER SLOTS` for the layout.
    private static func slots(_ layout: Layout) -> RedisValue {
        var result: [RedisValue] = []
        for (index, node) in layout.nodes.enumerated() where node.isPrimary && !node.isGone {
            let replicas = layout.nodes.indices.filter { layout.nodes[$0].primary == index && !layout.nodes[$0].isGone && !layout.nodes[$0].isPrimary }
            for range in RedisClusterSlotMap.ranges((0..<RedisSlots.count).filter { layout.owners[$0] == index }) {
                let members = ([index] + replicas).map { member -> RedisValue in
                    let described = layout.nodes[member]
                    return .array([.bulk(described.host), .integer(Int64(described.port)), .bulk(described.id)])
                }
                result.append(.array([.integer(Int64(range.lowerBound)), .integer(Int64(range.upperBound))] + members))
            }
        }
        return .array(result)
    }
}

extension ScriptedRedisClient {
    /// Whether the client's server holds `key` (in database 0).
    func server(has key: Data) -> Bool {
        serverValue(key) != nil
    }
}

/// Scripted sentinels watching a scripted primary and its replicas: `SENTINEL GET-MASTER-ADDR-BY-NAME`, `REPLICAS`,
/// `SENTINELS` and `MASTERS` describe the group as laid out now; data servers answer `ROLE`, and a replica refuses
/// writes with `READONLY`. `failover` promotes a replica and, when asked, announces it with `+switch-master`.
final class ScriptedRedisSentinels: Sendable {
    struct Layout: Sendable {
        var primary = 0
        /// Data servers that answer `ROLE` as replicas even when primary (a failover still settling), for how many more
        /// times.
        var claimsReplica: [Int: Int] = [:]
        var stoppedSentinels: Set<Int> = []
    }

    let group: String
    let data: [ScriptedRedisServer]
    let sentinels: [ScriptedRedisServer]
    private let layout: LockedValue<Layout>

    private init(group: String, data: [ScriptedRedisServer], sentinels: [ScriptedRedisServer], layout: LockedValue<Layout>) {
        self.group = group
        self.data = data
        self.sentinels = sentinels
        self.layout = layout
    }

    static func start(group: String = "mymaster", replicas: Int = 1, sentinels sentinelCount: Int = 2, dataPassword: String? = nil,
                      sentinelPassword: String? = nil) async throws -> ScriptedRedisSentinels {
        let layout = LockedValue(Layout())
        let ports = LockedValue<[Int]>([])
        let sentinelPorts = LockedValue<[Int]>([])
        var data: [ScriptedRedisServer] = []
        for index in 0...replicas {
            data.append(try await ScriptedRedisServer.start { settings in
                settings.password = dataPassword
                settings.respond = { command, _ in
                    let current = layout.value
                    let isPrimary = current.primary == index
                    switch command.name {
                    case "ROLE":
                        let claims = layout.withLock { layout -> Bool in
                            guard let remaining = layout.claimsReplica[index], remaining > 0 else { return false }
                            layout.claimsReplica[index] = remaining - 1
                            return true
                        }
                        if isPrimary, !claims { return .value(.array([.bulk("master"), .integer(0), .array([])])) }
                        let primaryPort = ports.value.indices.contains(current.primary) ? ports.value[current.primary] : 0
                        return .value(.array([.bulk("slave"), .bulk("127.0.0.1"), .integer(Int64(primaryPort)), .bulk("connected"), .integer(0)]))
                    case "SET", "DEL", "INCR":
                        return isPrimary ? nil : .value(.error(RedisError(message: "READONLY You can't write against a read only replica.")))
                    default:
                        return nil
                    }
                }
            })
        }
        ports.set(data.map { Int($0.port) })
        var sentinels: [ScriptedRedisServer] = []
        for index in 0..<sentinelCount {
            sentinels.append(try await ScriptedRedisServer.start { settings in
                settings.mode = "sentinel"
                settings.password = sentinelPassword
                settings.respond = { command, _ in
                    guard command.name == "SENTINEL" else { return nil }
                    let current = layout.value
                    let named = RedisClientRules.argument(command, 2)
                    let dataPorts = ports.value
                    func entry(_ fields: [(String, String)]) -> RedisValue {
                        .map(fields.map { RedisPair(key: .bulk($0.0), value: .bulk($0.1)) })
                    }
                    switch RedisClientRules.subcommand(command) {
                    case "GET-MASTER-ADDR-BY-NAME":
                        guard named == group else { return .value(.null) }
                        return .value(.array([.bulk("127.0.0.1"), .bulk(String(dataPorts[current.primary]))]))
                    case "REPLICAS", "SLAVES":
                        guard named == group else { return .value(.error(RedisError(message: "ERR No such master with that name"))) }
                        return .value(.array(dataPorts.indices.filter { $0 != current.primary }.map {
                            entry([("name", "127.0.0.1:\(dataPorts[$0])"), ("ip", "127.0.0.1"), ("port", String(dataPorts[$0])), ("flags", "slave")])
                        }))
                    case "SENTINELS":
                        let others = sentinelPorts.value.enumerated().filter { $0.offset != index }
                        return .value(.array(others.map { entry([("ip", "127.0.0.1"), ("port", String($0.element))]) }))
                    case "MASTERS":
                        return .value(.array([entry([("name", group), ("ip", "127.0.0.1"), ("port", String(dataPorts[current.primary])), ("flags", "master"),
                                                    ("num-slaves", String(dataPorts.count - 1)), ("num-other-sentinels", String(sentinelPorts.value.count - 1))])]))
                    default:
                        return nil
                    }
                }
            })
        }
        sentinelPorts.set(sentinels.map { Int($0.port) })
        return ScriptedRedisSentinels(group: group, data: data, sentinels: sentinels, layout: layout)
    }

    func stop() {
        for server in data + sentinels { server.stop() }
    }

    /// The data server that's primary now.
    var primary: ScriptedRedisServer { data[layout.value.primary] }
    var primaryNode: RedisNode { RedisNode(host: "127.0.0.1", port: Int(primary.port)) }

    /// A profile for the sentinels, watching the group.
    func profile(_ configure: (inout RedisProfile) -> Void = { _ in }) -> RedisProfile {
        var profile = RedisProfile(name: "Scripted sentinels", deployment: .sentinel, hosts: sentinels.map { RedisHost(host: "127.0.0.1", port: Int($0.port)) },
                                   sentinel: RedisSentinelSettings(group: group))
        profile.connectTimeoutSeconds = 30
        configure(&profile)
        return profile
    }

    /// Promotes the data server at `index`, announcing it to subscribers of `+switch-master` when `announce`.
    func failover(to index: Int, announce: Bool) {
        let old = layout.withLock { layout -> Int in
            defer { layout.primary = index }
            return layout.primary
        }
        guard announce else { return }
        let message = "\(group) 127.0.0.1 \(data[old].port) 127.0.0.1 \(data[index].port)"
        for sentinel in sentinels {
            _ = sentinel.publish(channel: Data("+switch-master".utf8), message: Data(message.utf8), shard: false)
        }
    }

    /// Makes the data server at `index` answer `ROLE` as a replica the next `times` times, as during a failover.
    func claimsReplica(_ index: Int, times: Int) {
        layout.withLock { $0.claimsReplica[index] = times }
    }
}
