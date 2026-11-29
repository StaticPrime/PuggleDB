import Foundation
import Testing
@testable import PuggleDBKit

/// A real six-node cluster of Redis 8 (`PUGGLEDB_LIVE_REDIS_CLUSTER_URI`, see `LiveRedisSupport.swift`): discovery,
/// routing, multi-key commands across slots, pipelines, per-node calls, replicas, sharded Pub/Sub and a slot that
/// moves while the session's map is stale.
@Suite("Live: Redis cluster", .enabled(if: RedisLiveServers.clusterURI != nil), .timeLimit(.minutes(3)), .serialized)
struct LiveRedisClusterTests {
    private func connect(_ configure: (inout RedisProfile) -> Void = { _ in }) async throws -> any RedisSession {
        try await RedisLiveCluster.formIfNeeded()
        return try await RedisLiveServers.connector.connect(try RedisLiveCluster.request(configure))
    }

    /// Keys of this run, so runs never see each other's.
    private let prefix = "puggledb-live-\(UUID().uuidString.prefix(8))"

    @Test("Automatic finds the cluster, three primaries serving every slot and three replicas: catches discovery failing on a real cluster")
    func discovery() async throws {
        let session = try await connect()
        #expect(session.server.mode == .cluster)
        #expect(session.server.databaseCount == 1)
        let topology = await session.topology
        #expect(topology.isCluster)
        let primaries = await session.primaries
        #expect(primaries.count == 3)
        #expect(topology.nodes.filter { $0.role == .replica }.count == 3)
        let served = primaries.flatMap(\.slots).reduce(0) { $0 + $1.count }
        #expect(served == RedisSlots.count)
        #expect(topology.nodes.allSatisfy { $0.host == "127.0.0.1" && $0.nodeID != nil })
        await session.disconnect()
        let steps = StepLog()
        _ = try await RedisLiveServers.connector.test(try RedisLiveCluster.request()) { steps.append($0) }
        #expect(steps.entries.contains(ConnectionTestStep(kind: .discovering, outcome: .succeeded, detail: "Found 3 primaries and 3 replicas serving all 16,384 slots.")))
    }

    @Test("Keys spread over the nodes; MGET, EXISTS and DEL across slots are split and put back together; other cross-slot commands are refused: catches CROSSSLOT on a real cluster")
    func keysAcrossSlots() async throws {
        let session = try await connect()
        let keys = (0..<40).map { "\(prefix):key:\($0)" }
        let writes = try await session.pipeline(keys.map { RedisCommand("SET", RedisArgument($0), RedisArgument("value \($0)"), "EX", "60") }, database: 0)
        #expect(writes.allSatisfy { $0 == .ok })
        let values = try await session.send(RedisCommand("MGET", arguments: (keys + ["\(prefix):missing"]).map { RedisArgument($0) }), database: 0)
        #expect(values == .array(keys.map { .bulk("value \($0)") } + [.null]))
        #expect(try await session.send(RedisCommand("EXISTS", arguments: keys.map { RedisArgument($0) }), database: 0) == .integer(40))
        // Every primary holds some of them.
        var perNode: [Int] = []
        for primary in await session.primaries {
            var cursor = "0"
            var found = 0
            repeat {
                let reply = try await session.send(RedisCommand("SCAN", RedisArgument(cursor), "MATCH", RedisArgument("\(prefix):key:*"), "COUNT", "1000"), database: 0, on: primary)
                cursor = reply.elements?.first?.string ?? "0"
                found += reply.elements?.last?.elements?.count ?? 0
            } while cursor != "0"
            perNode.append(found)
        }
        #expect(perNode.reduce(0, +) == 40)
        #expect(perNode.allSatisfy { $0 > 0 })
        let refused = await #expect(throws: DatabaseError.self) {
            _ = try await session.send(RedisCommand("MSET", RedisArgument(keys[0]), "1", RedisArgument(keys[1]), "2"), database: 0)
        }
        #expect(refused?.errorDescription?.contains("hash tag") == true)
        #expect(try await session.send(RedisCommand("MSET", RedisArgument("{\(prefix)}:a"), "1", RedisArgument("{\(prefix)}:b"), "2"), database: 0) == .ok)
        let transaction = try await session.pipeline([
            RedisCommand("MULTI"), RedisCommand("INCR", RedisArgument("{\(prefix)}:a")), RedisCommand("GET", RedisArgument("{\(prefix)}:b")), RedisCommand("EXEC"),
        ], database: 0)
        #expect(transaction.last == .array([.integer(2), .bulk("2")]))
        #expect(try await session.send(RedisCommand("DEL", arguments: (keys + ["{\(prefix)}:a", "{\(prefix)}:b"]).map { RedisArgument($0) }), database: 0) == .integer(42))
        await session.disconnect()
    }

    @Test("Per-node calls run there, redirects as errors; replicas take reads; only database 0 exists: catches per-node work or databases misdirected")
    func perNode() async throws {
        let session = try await connect()
        let key = "\(prefix):per-node"
        _ = try await session.send(RedisCommand("SET", RedisArgument(key), "here", "EX", "60"), database: 0)
        let slot = RedisSlots.slot(for: key)
        let primaries = await session.primaries
        let owner = try #require(primaries.first { $0.slots.contains { $0.contains(slot) } })
        let other = try #require(primaries.first { $0.address != owner.address })
        #expect(try await session.send(RedisCommand("GET", RedisArgument(key)), database: 0, on: owner) == .bulk("here"))
        let moved = await #expect(throws: RedisError.self) { _ = try await session.send(RedisCommand("GET", RedisArgument(key)), database: 0, on: other) }
        #expect(moved?.code == "MOVED")
        let replica = try #require(await session.topology.nodes.first { $0.role == .replica && $0.primaryID == owner.nodeID })
        #expect(try await Live.eventually(within: .seconds(10)) {
            (try? await session.send(RedisCommand("GET", RedisArgument(key)), database: 0, on: replica)) == .bulk("here")
        })
        let connection = try await session.openConnection(database: 0, on: replica, name: "PuggleDB-live-replica")
        #expect(try await connection.send(RedisCommand("GET", RedisArgument(key))) == .bulk("here"))
        await #expect(throws: DatabaseError.self) { _ = try await session.send(RedisCommand("GET", RedisArgument(key)), database: 1) }
        await session.disconnect()
        let standalone = try await connect { $0.deployment = .standalone }
        let error = await #expect(throws: RedisError.self) {
            for index in 0..<20 { _ = try await standalone.send(RedisCommand("GET", RedisArgument("\(prefix):\(index)")), database: 0) }
        }
        #expect(error?.code == "MOVED")
        await standalone.disconnect()
    }

    @Test("Sharded Pub/Sub: SSUBSCRIBE on the channel's node hears what SPUBLISH sends there: catches sharded channels routed to the wrong node")
    func shardedPubSub() async throws {
        let session = try await connect()
        let channel = "\(prefix):news"
        let slot = RedisSlots.slot(for: channel)
        let owner = try #require(await session.primaries.first { $0.slots.contains { $0.contains(slot) } })
        let subscriber = try await session.openConnection(database: 0, on: owner, name: "PuggleDB-live-sharded")
        var messages = subscriber.messages().makeAsyncIterator()
        try await subscriber.sendWithoutReply(RedisCommand("SSUBSCRIBE", RedisArgument(channel)))
        #expect(try await subscriber.nextMessage(from: &messages)?.elements?.first == .bulk("ssubscribe"))
        #expect(try await session.send(RedisCommand("SPUBLISH", RedisArgument(channel), "hello"), database: 0) == .integer(1))
        #expect(try await subscriber.nextMessage(from: &messages)?.elements == [.bulk("smessage"), .bulk(channel), .bulk("hello")])
        await session.disconnect()
    }

    @Test("A slot that moves while the map is stale is followed through MOVED, and the map catches up: catches a session lost after resharding")
    func movedSlot() async throws {
        let session = try await connect()
        let key = "\(prefix):moving"
        _ = try await session.send(RedisCommand("SET", RedisArgument(key), "moves with its slot"), database: 0)
        let slot = RedisSlots.slot(for: key)
        let primaries = await session.primaries
        let source = try #require(primaries.first { $0.slots.contains { $0.contains(slot) } })
        let target = try #require(primaries.first { $0.address != source.address })
        try await Self.move(slot: slot, from: source, to: target, primaries: primaries)
        do {
            // The session still thinks the slot is on the source.
            #expect(try await session.send(RedisCommand("GET", RedisArgument(key)), database: 0) == .bulk("moves with its slot"))
            #expect(try await Live.eventually(within: .seconds(10)) {
                await session.topology.nodes.first { $0.address == target.address }?.slots.contains { $0.contains(slot) } == true
            })
            #expect(try await session.send(RedisCommand("DEL", RedisArgument(key)), database: 0) == .integer(1))
        } catch {
            try? await Self.move(slot: slot, from: target, to: source, primaries: primaries)
            throw error
        }
        try await Self.move(slot: slot, from: target, to: source, primaries: primaries)
        await session.disconnect()
    }

    /// Moves `slot` and its keys from `source` to `target`, as a resharding does, with standalone sessions to each node.
    private static func move(slot: Int, from source: RedisNode, to target: RedisNode, primaries: [RedisNode]) async throws {
        func session(_ node: RedisNode) async throws -> any RedisSession {
            try await RedisLiveServers.connector.connect(try RedisLiveServers.request("redis://\(node.host):\(node.port)") { $0.deployment = .standalone })
        }
        let from = try await session(source)
        let to = try await session(target)
        let sourceID = try #require(source.nodeID)
        let targetID = try #require(target.nodeID)
        _ = try await to.send(RedisCommand("CLUSTER", "SETSLOT", RedisArgument(slot), "IMPORTING", RedisArgument(sourceID)), database: 0)
        _ = try await from.send(RedisCommand("CLUSTER", "SETSLOT", RedisArgument(slot), "MIGRATING", RedisArgument(targetID)), database: 0)
        while true {
            let keys = try await from.send(RedisCommand("CLUSTER", "GETKEYSINSLOT", RedisArgument(slot), "100"), database: 0).elements ?? []
            if keys.isEmpty { break }
            _ = try await from.send(RedisCommand("MIGRATE", arguments: [RedisArgument(target.host), RedisArgument(target.port), "", "0", "5000", "KEYS"]
                + keys.compactMap(\.data).map { RedisArgument($0) }), database: 0)
        }
        for node in primaries {
            let owner = try await session(node)
            _ = try await owner.send(RedisCommand("CLUSTER", "SETSLOT", RedisArgument(slot), "NODE", RedisArgument(targetID)), database: 0)
            await owner.disconnect()
        }
        await from.disconnect()
        await to.disconnect()
    }
}

/// A real primary, its replica and three sentinels (`PUGGLEDB_LIVE_REDIS_SENTINEL_URI`, see `LiveRedisSupport.swift`):
/// discovery, the sentinels' own password, Test Connection, and a failover.
@Suite("Live: Redis sentinels", .enabled(if: RedisLiveServers.sentinelURI != nil), .timeLimit(.minutes(3)), .serialized)
struct LiveRedisSentinelTests {
    private func request(_ configure: (inout RedisProfile) -> Void = { _ in }) throws -> RedisConnectionRequest {
        var request = try RedisLiveServers.request(RedisLiveServers.sentinelURI ?? "") { profile in
            profile.deployment = .sentinel
            profile.sentinel = RedisSentinelSettings(group: RedisLiveServers.sentinelGroup)
            configure(&profile)
        }
        request.secrets.sentinelPassword = RedisLiveServers.sentinelPassword
        return request
    }

    @Test("The sentinels list their group and name its primary; the session's topology lists the replica and the sentinels: catches Sentinel discovery failing on real servers")
    func discovery() async throws {
        let groups = try await RedisLiveServers.connector.sentinelGroups(try request())
        let group = try #require(groups.first { $0.name == RedisLiveServers.sentinelGroup })
        #expect(group.replicaCount == 1)
        #expect(group.sentinelCount == 3)
        let session = try await RedisLiveServers.connector.connect(try request())
        guard case .sentinel(let name, let primary, let replicas, let sentinels) = await session.topology else {
            Issue.record("Not a sentinel topology")
            return
        }
        #expect(name == RedisLiveServers.sentinelGroup)
        #expect(primary.address == group.primary.address)
        #expect(replicas.count == 1)
        #expect(sentinels.count == 3)
        let key = "puggledb-live-\(UUID().uuidString.prefix(8))"
        #expect(try await session.send(RedisCommand("SET", RedisArgument(key), "through the sentinels", "EX", "60"), database: 0) == .ok)
        #expect(try await session.send(RedisCommand("GET", RedisArgument(key)), database: 0) == .bulk("through the sentinels"))
        await session.disconnect()
        let steps = StepLog()
        _ = try await RedisLiveServers.connector.test(try request()) { steps.append($0) }
        #expect(steps.entries.contains(ConnectionTestStep(
            kind: .discovering, outcome: .succeeded, detail: "The sentinels’ primary for \(name) is \(primary.address), with 1 replica."
        )))
        #expect(!steps.entries.contains { $0.outcome == .failed })
    }

    @Test("A wrong sentinel password or group is refused with a sentence: catches the sentinels' sign-in confused with the primary's")
    func refusals() async throws {
        var wrongPassword = try request()
        wrongPassword.secrets.sentinelPassword = "wrong"
        let password = await #expect(throws: DatabaseError.self) { _ = try await RedisLiveServers.connector.connect(wrongPassword) }
        #expect(password?.errorDescription?.contains("Check the sentinels’ password") == true)
        let group = await #expect(throws: DatabaseError.self) {
            _ = try await RedisLiveServers.connector.connect(try request { $0.sentinel = RedisSentinelSettings(group: "nope") })
        }
        #expect(group?.errorDescription == "The sentinels don’t watch a group named “nope”. They watch “\(RedisLiveServers.sentinelGroup)”. Check the group’s name in the connection’s settings.")
    }

    @Test("After SENTINEL FAILOVER, the session follows the new primary and writes go there: catches a session left on the old primary")
    func failover() async throws {
        let session = try await RedisLiveServers.connector.connect(try request())
        let before = try #require(await session.primaries.first)
        // Ask a sentinel for the failover on a connection of its own.
        let sentinelHost = try #require(try RedisConnectionString.parse(RedisLiveServers.sentinelURI ?? "").profile.hosts.first)
        let factory = RedisClientConnectionFactory(
            streams: RedisClientStreamOpener(), username: "", password: RedisLiveServers.sentinelPassword, clientName: "PuggleDB-live-failover",
            connectTimeout: .seconds(10), commandTimeout: .seconds(10), preference: .automatic
        )
        let (sentinel, _) = try await factory.open(RedisNode(host: sentinelHost.host, port: sentinelHost.port), database: 0)
        // A replica must be in step before the sentinels will promote it.
        try await Task.sleep(for: .seconds(1))
        _ = try await sentinel.send(RedisCommand("SENTINEL", "FAILOVER", RedisArgument(RedisLiveServers.sentinelGroup)))
        await sentinel.close()
        #expect(try await Live.eventually(within: .seconds(30)) { await session.primaries.first?.address != before.address })
        let key = "puggledb-live-\(UUID().uuidString.prefix(8))"
        #expect(try await Live.eventually(within: .seconds(20)) {
            (try? await session.send(RedisCommand("SET", RedisArgument(key), "after the failover", "EX", "60"), database: 0)) == .ok
        })
        #expect(try await session.send(RedisCommand("GET", RedisArgument(key)), database: 0) == .bulk("after the failover"))
        let role = try await session.send(RedisCommand("ROLE"), database: 0)
        #expect(role.elements?.first?.string == "master")
        await session.disconnect()
    }
}
