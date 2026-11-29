import Foundation
import Testing
@testable import PuggleDBKit

/// Clusters against scripted nodes: discovery, routing by slot, multi-key commands across slots, redirects, slot
/// migrations, nodes that go away, per-node calls, announced addresses and SSH.
@Suite("Redis client clusters", .timeLimit(.minutes(1)))
struct RedisClientClusterTests {
    /// A key whose slot the primary at `owner` serves.
    private func key(on owner: Int, _ cluster: ScriptedRedisCluster, _ prefix: String = "key", skipping used: Set<String> = []) -> String {
        var index = 0
        while true {
            let candidate = "\(prefix):\(index)"
            if cluster.owner(of: candidate) == owner, !used.contains(candidate) { return candidate }
            index += 1
        }
    }

    private func connect(_ cluster: ScriptedRedisCluster, connector: RedisClientConnector = .scripted(),
                         _ configure: (inout RedisProfile) -> Void = { _ in }) async throws -> RedisClientSession {
        let session = try await connector.connect(RedisConnectionRequest(profile: cluster.profile(configure), secrets: ConnectionSecrets()))
        return try #require(session as? RedisClientSession)
    }

    // MARK: Discovery

    @Test("Automatic finds the cluster: topology lists primaries and replicas with IDs, roles, primaries and slots: catches a cluster taken for one server")
    func discovery() async throws {
        let cluster = try await ScriptedRedisCluster.start()
        defer { cluster.stop() }
        let session = try await connect(cluster)
        #expect(session.server.mode == .cluster)
        #expect(session.server.databaseCount == 1)
        guard case .cluster(let nodes) = await session.topology else {
            Issue.record("Not a cluster: \(await session.topology)")
            return
        }
        #expect(nodes.count == 6)
        let primaries = await session.primaries
        #expect(primaries.map(\.port) == cluster.servers.prefix(3).map { Int($0.port) })
        #expect(primaries.map(\.slots) == [[0...5460], [5461...10922], [10923...16383]])
        #expect(primaries.allSatisfy { $0.nodeID != nil && $0.role == .primary })
        let replicas = nodes.filter { $0.role == .replica }
        #expect(replicas.count == 3)
        for replica in replicas {
            let index = try #require(cluster.servers.firstIndex { Int($0.port) == replica.port })
            #expect(replica.primaryID == cluster.nodes[cluster.nodes[index].primary ?? 0].id)
            #expect(replica.slots.isEmpty)
        }
        // Primaries come first, each followed by its replica.
        #expect(nodes.map(\.role) == [.primary, .replica, .primary, .replica, .primary, .replica])
        await session.disconnect()
    }

    @Test("Test Connection counts the primaries and replicas and the slots they serve, or names the slots none serves: catches a half-set-up cluster passing")
    func discoveringStep() async throws {
        let cluster = try await ScriptedRedisCluster.start()
        defer { cluster.stop() }
        let steps = StepLog()
        let result = try await RedisClientConnector.scripted().test(RedisConnectionRequest(profile: cluster.profile(), secrets: ConnectionSecrets())) { steps.append($0) }
        #expect(steps.entries.contains(ConnectionTestStep(kind: .discovering, outcome: .running, detail: "Reading the cluster’s slots…")))
        #expect(steps.entries.contains(ConnectionTestStep(kind: .discovering, outcome: .succeeded, detail: "Found 3 primaries and 3 replicas serving all 16,384 slots.")))
        #expect(result.topology.isCluster)
        // Each primary was connected to.
        for server in cluster.servers.prefix(3) { #expect(server.lines.contains("PING")) }
        cluster.unassign(100...200)
        cluster.unassign(16383...16383)
        let partial = StepLog()
        _ = try await RedisClientConnector.scripted().test(RedisConnectionRequest(profile: cluster.profile(), secrets: ConnectionSecrets())) { partial.append($0) }
        #expect(partial.entries.contains(ConnectionTestStep(
            kind: .discovering, outcome: .succeeded, detail: "Found 3 primaries and 3 replicas, but no primary serves slots 100–200 and 16383."
        )))
    }

    @Test("Servers before Redis 7 are read with CLUSTER SLOTS, to the same topology: catches clusters of older servers not found")
    func clusterSlots() async throws {
        let cluster = try await ScriptedRedisCluster.start(knowsShards: false)
        defer { cluster.stop() }
        let session = try await connect(cluster)
        guard case .cluster(let nodes) = await session.topology else {
            Issue.record("Not a cluster")
            return
        }
        #expect(nodes.count == 6)
        #expect(await session.primaries.map(\.slots) == [[0...5460], [5461...10922], [10923...16383]])
        #expect(cluster.servers[0].lines.contains("CLUSTER SLOTS"))
        await session.disconnect()
    }

    @Test("A cluster deployment on a server that isn't in one says so; a database other than 0 is refused: catches cluster settings silently ignored")
    func clusterSettings() async throws {
        let server = try await ScriptedRedisServer.start()
        defer { server.stop() }
        await #expect(throws: DatabaseError.configuration(
            message: "127.0.0.1:\(server.port) isn’t part of a cluster: its cluster mode is off. Choose Automatic or Standalone in the connection’s settings."
        )) {
            _ = try await server.connect { $0.deployment = .cluster }
        }
        let cluster = try await ScriptedRedisCluster.start(primaries: 1, replicas: 0)
        defer { cluster.stop() }
        await #expect(throws: DatabaseError.configuration(message: "A cluster has only database 0. Choose database 0 in the connection’s settings.")) {
            _ = try await connect(cluster) { profile in
                profile.deployment = .cluster
                profile.database = 3
            }
        }
        let session = try await connect(cluster)
        await #expect(throws: DatabaseError.configuration(message: "A cluster has only database 0, so commands can’t run in database 1.")) {
            _ = try await session.send(RedisCommand("GET", "k"), database: 1)
        }
        await #expect(throws: DatabaseError.configuration(message: "A cluster has only database 0, so commands can’t run in database 2.")) {
            _ = try await session.openConnection(database: 2, on: nil, name: "cli")
        }
        await session.disconnect()
    }

    // MARK: Routing

    @Test("Keyed commands go to the node that serves their slot, and keyless ones to a primary: catches commands sent to the wrong node")
    func routing() async throws {
        let cluster = try await ScriptedRedisCluster.start()
        defer { cluster.stop() }
        let session = try await connect(cluster)
        var keys: [String] = []
        for owner in 0..<3 {
            let key = key(on: owner, cluster)
            keys.append(key)
            #expect(try await session.send(RedisCommand("SET", RedisArgument(key), RedisArgument("value \(owner)")), database: 0) == .ok)
        }
        for (owner, key) in keys.enumerated() {
            #expect(cluster.servers[owner].value(Data(key.utf8), database: 0) == Data("value \(owner)".utf8))
            #expect(try await session.send(RedisCommand("GET", RedisArgument(key)), database: 0) == .bulk("value \(owner)"))
        }
        // Each SET went straight to its node: no other node saw it.
        for (owner, key) in keys.enumerated() {
            for (index, server) in cluster.servers.enumerated() where index != owner {
                #expect(!server.lines.contains { $0.hasPrefix("SET \(key) ") })
            }
        }
        #expect(try await session.send(RedisCommand("PING"), database: 0) == .simple("PONG"))
        #expect(cluster.servers.prefix(3).contains { $0.lines.contains("PING") })
        #expect(!cluster.servers.suffix(3).contains { $0.lines.contains { $0.hasPrefix("SET") || $0.hasPrefix("GET") } })
        await session.disconnect()
    }

    @Test("DEL, UNLINK, EXISTS, TOUCH and MGET across slots are split per slot, MGET's values in order and counts added up: catches CROSSSLOT for commands that can be split")
    func multiKey() async throws {
        let cluster = try await ScriptedRedisCluster.start()
        defer { cluster.stop() }
        let session = try await connect(cluster)
        let first = key(on: 0, cluster, "a")
        let second = key(on: 1, cluster, "b")
        let third = key(on: 2, cluster, "c")
        let alsoFirst = key(on: 0, cluster, "a", skipping: [first])
        for (key, value) in [(first, "1"), (second, "2"), (third, "3"), (alsoFirst, "4")] { cluster.set(key, value) }
        let mget = try await session.send(RedisCommand("MGET", RedisArgument(third), RedisArgument(first), "missing-key", RedisArgument(second), RedisArgument(alsoFirst)), database: 0)
        #expect(mget == .array([.bulk("3"), .bulk("1"), .null, .bulk("2"), .bulk("4")]))
        #expect(try await session.send(RedisCommand("EXISTS", RedisArgument(first), RedisArgument(second), RedisArgument(third), "nope"), database: 0) == .integer(3))
        #expect(try await session.send(RedisCommand("TOUCH", RedisArgument(first), RedisArgument(third)), database: 0).int != nil)
        #expect(try await session.send(RedisCommand("DEL", RedisArgument(first), RedisArgument(second), RedisArgument(third), RedisArgument(alsoFirst)), database: 0) == .integer(4))
        #expect(cluster.servers[0].value(Data(first.utf8), database: 0) == nil)
        // Keys of one slot stayed together.
        let pieces = cluster.servers.flatMap(\.received).filter { $0.command.name == "MGET" }
        #expect(pieces.allSatisfy { Set($0.command.arguments.dropFirst().map { RedisSlots.slot(for: $0) }).count == 1 })
        await session.disconnect()
    }

    @Test("Other commands and transactions with keys in several slots are refused before sending, with a sentence about hash tags: catches a bare CROSSSLOT error")
    func crossSlot() async throws {
        let cluster = try await ScriptedRedisCluster.start()
        defer { cluster.stop() }
        let session = try await connect(cluster)
        let first = key(on: 0, cluster)
        let second = key(on: 1, cluster)
        let refused = await #expect(throws: DatabaseError.self) {
            _ = try await session.send(RedisCommand("MSET", RedisArgument(first), "1", RedisArgument(second), "2"), database: 0)
        }
        #expect(refused?.errorDescription == "MSET’s keys are in different hash slots, and a cluster runs a command only when all its keys are in one slot (CROSSSLOT). Give keys that belong together a hash tag, the same text in braces, like {user:1}:cart and {user:1}:orders, or send one command per key.")
        let transaction = await #expect(throws: DatabaseError.self) {
            _ = try await session.pipeline([RedisCommand("MULTI"), RedisCommand("SET", RedisArgument(first), "1"), RedisCommand("SET", RedisArgument(second), "2"), RedisCommand("EXEC")], database: 0)
        }
        #expect(transaction?.errorDescription?.hasPrefix("The transaction’s keys are in different hash slots") == true)
        await #expect(throws: DatabaseError.self) {
            _ = try await session.send(RedisCommand("EVAL", "return 1", "2", RedisArgument(first), RedisArgument(second)), database: 0)
        }
        #expect(!cluster.servers.contains { $0.lines.contains { $0.hasPrefix("MSET") || $0 == "MULTI" } })
        // Hash tags keep keys together.
        #expect(try await session.send(RedisCommand("MSET", "{user:1}:cart", "a", "{user:1}:orders", "b"), database: 0) == .ok)
        let tagged = try await session.pipeline([RedisCommand("MULTI"), RedisCommand("SET", "{user:1}:x", "1"), RedisCommand("GET", "{user:1}:cart"), RedisCommand("EXEC")], database: 0)
        #expect(tagged == [.ok, .simple("QUEUED"), .simple("QUEUED"), .array([.ok, .bulk("a")])])
        await session.disconnect()
    }

    @Test("A pipeline is split by node, each node's share sent as one pipeline, and the replies come back in order: catches replies mixed up across nodes")
    func pipelines() async throws {
        let cluster = try await ScriptedRedisCluster.start()
        defer { cluster.stop() }
        let session = try await connect(cluster)
        var commands: [RedisCommand] = []
        var expected: [RedisValue] = []
        for index in 0..<30 {
            let key = "pipeline:\(index)"
            cluster.set(key, "value \(index)")
            commands.append(RedisCommand("GET", RedisArgument(key)))
            expected.append(.bulk("value \(index)"))
            if index % 7 == 0 {
                commands.append(RedisCommand("ECHO", RedisArgument("echo \(index)")))
                expected.append(.bulk("echo \(index)"))
            }
        }
        #expect(try await session.pipeline(commands, database: 0) == expected)
        for (owner, server) in cluster.servers.prefix(3).enumerated() {
            let gets = server.received.filter { $0.command.name == "GET" }
            #expect(gets.allSatisfy { cluster.owner(of: String(decoding: $0.command.arguments[1], as: UTF8.self)) == owner })
        }
        await session.disconnect()
    }

    // MARK: Redirects and changes

    @Test("MOVED updates the map, follows to the new node and reads the map again; ASK goes to the node it names once, after ASKING: catches redirects not followed")
    func redirects() async throws {
        let cluster = try await ScriptedRedisCluster.start()
        defer { cluster.stop() }
        let session = try await connect(cluster)
        let moving = key(on: 0, cluster, "moving")
        let slot = RedisSlots.slot(for: moving)
        cluster.move(slot: slot, to: 2)
        cluster.servers[2].set(Data(moving.utf8), Data("moved here".utf8), database: 0)
        #expect(try await session.send(RedisCommand("GET", RedisArgument(moving)), database: 0) == .bulk("moved here"))
        #expect(cluster.servers[0].lines.contains("GET \(moving)"))
        #expect(try await Live.eventually(within: .seconds(5)) {
            await session.topology.nodes.first { $0.port == Int(cluster.servers[2].port) }?.slots.contains { $0.contains(slot) } == true
        })
        // The second time goes straight to the new node.
        let before = cluster.servers[0].lines.filter { $0 == "GET \(moving)" }.count
        _ = try await session.send(RedisCommand("GET", RedisArgument(moving)), database: 0)
        #expect(cluster.servers[0].lines.filter { $0 == "GET \(moving)" }.count == before)

        let asked = key(on: 1, cluster, "asked")
        let askedSlot = RedisSlots.slot(for: asked)
        cluster.migrate(slot: askedSlot, to: 0)
        cluster.servers[0].set(Data(asked.utf8), Data("over here".utf8), database: 0)
        #expect(try await session.send(RedisCommand("GET", RedisArgument(asked)), database: 0) == .bulk("over here"))
        let lines = cluster.servers[0].lines
        let index = try #require(lines.lastIndex(of: "GET \(asked)"))
        #expect(lines[index - 1] == "ASKING")
        // ASK doesn't change the map: the slot's owner is still asked first.
        #expect(await session.topology.nodes.first { $0.port == Int(cluster.servers[1].port) }?.slots.contains { $0.contains(askedSlot) } == true)
        // In a pipeline too, each redirected command lands where it belongs, in order.
        let replies = try await session.pipeline([RedisCommand("GET", RedisArgument(moving)), RedisCommand("GET", RedisArgument(asked)), RedisCommand("PING")], database: 0)
        #expect(replies == [.bulk("moved here"), .bulk("over here"), .simple("PONG")])
        await session.disconnect()
    }

    @Test("When a node goes away, the map is read again and its commands go to the node that took over: catches a session stuck on a dead node")
    func nodeGoesAway() async throws {
        let cluster = try await ScriptedRedisCluster.start()
        defer { cluster.stop() }
        let session = try await connect(cluster)
        let key = key(on: 0, cluster)
        cluster.set(key, "survives")
        #expect(try await session.send(RedisCommand("GET", RedisArgument(key)), database: 0) == .bulk("survives"))
        let heir = try #require(cluster.nodes.firstIndex { $0.primary == 0 })
        cluster.remove(0, heir: heir)
        #expect(try await session.send(RedisCommand("GET", RedisArgument(key)), database: 0) == .bulk("survives"))
        #expect(try await session.send(RedisCommand("SET", RedisArgument(key), "written after"), database: 0) == .ok)
        #expect(cluster.servers[heir].value(Data(key.utf8), database: 0) == Data("written after".utf8))
        let primaries = await session.primaries
        #expect(primaries.contains { $0.port == Int(cluster.servers[heir].port) })
        #expect(!primaries.contains { $0.port == Int(cluster.servers[0].port) })
        await session.disconnect()
    }

    // MARK: Per-node calls

    @Test("Calls on a node run there only, redirects as errors; replicas take reads; a node that left gets a sentence: catches per-node work sent elsewhere")
    func perNode() async throws {
        let cluster = try await ScriptedRedisCluster.start()
        defer { cluster.stop() }
        let session = try await connect(cluster)
        let key = key(on: 0, cluster)
        cluster.set(key, "here")
        let nodes = await session.topology.nodes
        let owner = try #require(nodes.first { $0.port == Int(cluster.servers[0].port) })
        let other = try #require(nodes.first { $0.port == Int(cluster.servers[1].port) })
        let replica = try #require(nodes.first { $0.role == .replica && $0.primaryID == owner.nodeID })
        #expect(try await session.send(RedisCommand("GET", RedisArgument(key)), database: 0, on: owner) == .bulk("here"))
        let moved = await #expect(throws: RedisError.self) { _ = try await session.send(RedisCommand("GET", RedisArgument(key)), database: 0, on: other) }
        #expect(moved?.code == "MOVED")
        // A replica's connections say READONLY, so it takes reads.
        #expect(try await session.send(RedisCommand("GET", RedisArgument(key)), database: 0, on: replica) == .bulk("here"))
        let connection = try await session.openConnection(database: 0, on: replica, name: "replica-cli")
        #expect(try await connection.send(RedisCommand("GET", RedisArgument(key))) == .bulk("here"))
        var sizes: [Int64] = []
        for primary in await session.primaries { sizes.append(try await session.send(RedisCommand("DBSIZE"), database: 0, on: primary).int ?? -1) }
        #expect(sizes == [1, 0, 0])
        // A node from an earlier topology that has left.
        cluster.remove(1, heir: try #require(cluster.nodes.firstIndex { $0.primary == 1 }))
        try await session.refreshTopology()
        await #expect(throws: DatabaseError.configuration(message: "\(other.address) isn’t part of the cluster any more. Refresh the cluster’s nodes, then choose one of them.")) {
            _ = try await session.send(RedisCommand("DBSIZE"), database: 0, on: other)
        }
        await #expect(throws: DatabaseError.self) { _ = try await session.openConnection(database: 0, on: other, name: "gone") }
        await session.disconnect()
    }

    // MARK: Addresses

    @Test("Announced hosts that don't resolve fall back to the seed's host with the announced port: catches clusters behind NAT unreachable")
    func announcedFallback() async throws {
        let cluster = try await ScriptedRedisCluster.start { index in "node\(index).puggledb.invalid" }
        defer { cluster.stop() }
        let session = try await connect(cluster)
        #expect(await session.primaries.allSatisfy { $0.host.hasSuffix(".puggledb.invalid") })
        for owner in 0..<3 {
            let key = key(on: owner, cluster)
            #expect(try await session.send(RedisCommand("SET", RedisArgument(key), "fallback"), database: 0) == .ok)
            #expect(cluster.servers[owner].value(Data(key.utf8), database: 0) == Data("fallback".utf8))
        }
        await session.disconnect()
    }

    @Test("Through SSH, every node is reached by the name it announces, through the tunnel: catches nodes behind a bastion unreachable")
    func tunnel() async throws {
        let cluster = try await ScriptedRedisCluster.start { index in "node\(index).internal" }
        defer { cluster.stop() }
        var targets: [String: UInt16] = [:]
        for (index, server) in cluster.servers.enumerated() { targets["node\(index).internal:\(server.port)"] = server.port }
        let harness = RedisTunnelHarness(targets: targets)
        var profile = cluster.profile()
        profile.hosts = [RedisHost(host: "node0.internal", port: Int(cluster.servers[0].port))]
        profile.transport = .ssh
        profile.ssh = SSHSettings(host: "bastion.example.com", username: "deploy")
        let session = try await harness.connector.connect(RedisConnectionRequest(profile: profile, secrets: ConnectionSecrets(sshPassword: SSHHarness.password)))
        for owner in 0..<3 {
            let key = key(on: owner, cluster)
            #expect(try await session.send(RedisCommand("SET", RedisArgument(key), "tunneled"), database: 0) == .ok)
            #expect(cluster.servers[owner].value(Data(key.utf8), database: 0) == Data("tunneled".utf8))
        }
        let replica = try #require(await session.topology.nodes.first { $0.role == .replica })
        #expect(try await session.send(RedisCommand("PING"), database: 0, on: replica) == .simple("PONG"))
        await session.disconnect()
    }

    // MARK: Reading the cluster's replies

    @Test("CLUSTER SHARDS reads into nodes: unknown endpoints take the answering host, TLS ports when asked, failed nodes left out: catches unreachable addresses in the topology")
    func shardsReply() {
        func node(_ id: String, _ endpoint: String, _ port: Int, role: String, health: String = "online", tlsPort: Int? = nil) -> RedisValue {
            var fields = [RedisPair(key: .bulk("id"), value: .bulk(id)), RedisPair(key: .bulk("port"), value: .integer(Int64(port))),
                          RedisPair(key: .bulk("ip"), value: .bulk(endpoint == "?" ? "" : endpoint)), RedisPair(key: .bulk("endpoint"), value: .bulk(endpoint)),
                          RedisPair(key: .bulk("role"), value: .bulk(role)), RedisPair(key: .bulk("health"), value: .bulk(health))]
            if let tlsPort { fields.append(RedisPair(key: .bulk("tls-port"), value: .integer(Int64(tlsPort)))) }
            return .map(fields)
        }
        let reply = RedisValue.array([
            .map([RedisPair(key: .bulk("slots"), value: .array([.integer(0), .integer(99), .integer(200), .integer(300)])),
                  RedisPair(key: .bulk("nodes"), value: .array([node("a", "10.0.0.1", 7000, role: "master", tlsPort: 17000), node("b", "?", 7001, role: "replica"),
                                                               node("c", "10.0.0.3", 7002, role: "replica", health: "failed")]))]),
        ])
        let nodes = RedisClusterSlotMap.nodes(fromShards: reply, defaultHost: "seed.example.com", prefersTLSPort: false)
        #expect(nodes == [
            RedisNode(host: "10.0.0.1", port: 7000, role: .primary, nodeID: "a", slots: [0...99, 200...300]),
            RedisNode(host: "seed.example.com", port: 7001, role: .replica, nodeID: "b", primaryID: "a"),
        ])
        #expect(RedisClusterSlotMap.nodes(fromShards: reply, defaultHost: "seed", prefersTLSPort: true).first?.port == 17000)
        let map = RedisClusterSlotMap(nodes: nodes)
        #expect(map.primary(forSlot: 250)?.nodeID == "a")
        #expect(map.primary(forSlot: 150) == nil)
        #expect(map.missingSlots == [100...199, 301...16383])
    }

    @Test("CLUSTER SLOTS reads into nodes, a primary with several ranges listed once: catches nodes doubled or slots lost")
    func slotsReply() {
        let reply = RedisValue.array([
            .array([.integer(0), .integer(10), .array([.bulk("10.0.0.1"), .integer(7000), .bulk("a")]), .array([.bulk("10.0.0.2"), .integer(7001), .bulk("b")])]),
            .array([.integer(20), .integer(30), .array([.bulk("10.0.0.1"), .integer(7000), .bulk("a")]), .array([.bulk("10.0.0.2"), .integer(7001), .bulk("b")])]),
            .array([.integer(11), .integer(19), .array([.null, .integer(7002), .bulk("c")])]),
        ])
        let nodes = RedisClusterSlotMap.nodes(fromSlots: reply, defaultHost: "seed")
        #expect(nodes == [
            RedisNode(host: "10.0.0.1", port: 7000, role: .primary, nodeID: "a", slots: [0...10, 20...30]),
            RedisNode(host: "10.0.0.2", port: 7001, role: .replica, nodeID: "b", primaryID: "a"),
            RedisNode(host: "seed", port: 7002, role: .primary, nodeID: "c", slots: [11...19]),
        ])
        var map = RedisClusterSlotMap(nodes: nodes)
        map.assign(slot: 5, host: "10.0.0.9", port: 7009)
        #expect(map.primary(forSlot: 5)?.address == "10.0.0.9:7009")
        #expect(map.node(at: "10.0.0.1:7000")?.slots == [0...4, 6...10, 20...30])
        #expect(map.node(at: "10.0.0.9:7009")?.slots == [5...5])
    }

    @Test("Redirects name their slot and node; an empty host means the node that answered: catches MOVED to nowhere")
    func redirectTargets() {
        let node = RedisNode(host: "10.0.0.1", port: 7000)
        func target(_ message: String) -> String? {
            RedisClientRedirects.target(of: RedisError(message: message), from: node).map { "\($0.slot) \($0.host) \($0.port)" }
        }
        #expect(target("MOVED 3999 10.0.0.2:6381") == "3999 10.0.0.2 6381")
        #expect(target("ASK 12 :6382") == "12 10.0.0.1 6382")
        #expect(target("MOVED 1 ?:6383") == "1 10.0.0.1 6383")
        #expect(target("MOVED 7 [::1]:6384") == "7 ::1 6384")
        #expect(target("MOVED 7 ::1:6384") == "7 ::1 6384")
        #expect(target("MOVED nonsense") == nil)
    }

    // MARK: Keys

    /// A `COMMAND INFO` key spec, as Redis 7 writes it.
    private func spec(begin: [String: RedisValue], find: [String: RedisValue]) -> RedisValue {
        func map(_ fields: [String: RedisValue]) -> RedisValue { .map(fields.sorted { $0.key < $1.key }.map { RedisPair(key: .bulk($0.key), value: $0.value) }) }
        return map(["begin_search": map(["type": begin["type"] ?? .null, "spec": map(begin.filter { $0.key != "type" })]),
                    "find_keys": map(["type": find["type"] ?? .null, "spec": map(find.filter { $0.key != "type" })])])
    }

    @Test("Key specs find keys by position, keyword and count, as the server describes them: catches commands routed by the wrong argument", arguments: [
        ("GET k", 1),
        ("EVAL script 2 a b x", 2),
        ("XREAD COUNT 1 STREAMS s1 s2 0 0", 3),
        ("ZUNIONSTORE dest 2 a b WEIGHTS 1 2", 4),
    ])
    func keySpecs(_ line: String, _ shape: Int) throws {
        let command = RedisCommand(arguments: try RedisCommandLine.split(line))
        let specs: [RedisValue]
        let expected: [String]
        switch shape {
        case 1:
            specs = [spec(begin: ["type": .bulk("index"), "index": .integer(1)], find: ["type": .bulk("range"), "lastkey": .integer(0), "keystep": .integer(1), "limit": .integer(0)])]
            expected = ["k"]
        case 2:
            specs = [spec(begin: ["type": .bulk("index"), "index": .integer(2)], find: ["type": .bulk("keynum"), "keynumidx": .integer(0), "firstkey": .integer(1), "keystep": .integer(1)])]
            expected = ["a", "b"]
        case 3:
            specs = [spec(begin: ["type": .bulk("keyword"), "keyword": .bulk("STREAMS"), "startfrom": .integer(1)],
                          find: ["type": .bulk("range"), "lastkey": .integer(-1), "keystep": .integer(1), "limit": .integer(2)])]
            expected = ["s1", "s2"]
        default:
            specs = [spec(begin: ["type": .bulk("index"), "index": .integer(1)], find: ["type": .bulk("range"), "lastkey": .integer(0), "keystep": .integer(1), "limit": .integer(0)]),
                     spec(begin: ["type": .bulk("index"), "index": .integer(2)], find: ["type": .bulk("keynum"), "keynumidx": .integer(0), "firstkey": .integer(1), "keystep": .integer(1)])]
            expected = ["dest", "a", "b"]
        }
        let entry = RedisValue.array([.bulk("x"), .integer(-2), .set([.simple("movablekeys")]), .integer(0), .integer(0), .integer(0), .array([]), .array([]), .array(specs)])
        let info = try #require(RedisClientCommandInfo(entry: entry))
        #expect(RedisClientKeys.keys(command, info: info) == expected.map { Data($0.utf8) })
        // PuggleDB's own rules agree, for servers without key specs.
        #expect(RedisClientKeys.keys(command, info: nil) == expected.map { Data($0.utf8) })
    }

    @Test("Without key specs, legacy positions and PuggleDB's own rules find keys: catches older servers' multi-key commands routed by one key", arguments: [
        ("MSET a 1 b 2", ["a", "b"]), ("DEL a b c", ["a", "b", "c"]), ("BLPOP a b 0", ["a", "b"]), ("OBJECT ENCODING k", ["k"]),
        ("SORT l STORE out", ["l", "out"]), ("MIGRATE h 6379 \"\" 0 5000 KEYS a b", ["a", "b"]), ("PING", []), ("ZINTERCARD 2 a b", ["a", "b"]),
    ])
    func fallbackKeys(_ line: String, _ keys: [String]) throws {
        let command = RedisCommand(arguments: try RedisCommandLine.split(line))
        #expect(RedisClientKeys.keys(command, info: nil) == keys.map { Data($0.utf8) })
    }
}
