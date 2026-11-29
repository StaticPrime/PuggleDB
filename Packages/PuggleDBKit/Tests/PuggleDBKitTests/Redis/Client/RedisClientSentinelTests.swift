import Foundation
import Testing
@testable import PuggleDBKit

/// Primaries found through scripted sentinels: discovery, the sentinels' own sign-in, Test Connection's steps,
/// failovers (by `READONLY`, by `+switch-master`, by a primary that goes away), per-node calls and SSH.
@Suite("Redis client sentinels", .timeLimit(.minutes(1)))
struct RedisClientSentinelTests {
    private func request(_ sentinels: ScriptedRedisSentinels, password: String? = nil, sentinelPassword: String? = nil,
                         _ configure: (inout RedisProfile) -> Void = { _ in }) -> RedisConnectionRequest {
        RedisConnectionRequest(profile: sentinels.profile(configure), secrets: ConnectionSecrets(password: password, sentinelPassword: sentinelPassword))
    }

    private func connect(_ sentinels: ScriptedRedisSentinels, password: String? = nil, sentinelPassword: String? = nil,
                         _ configure: (inout RedisProfile) -> Void = { _ in }) async throws -> RedisClientSession {
        let session = try await RedisClientConnector.scripted().connect(request(sentinels, password: password, sentinelPassword: sentinelPassword, configure))
        return try #require(session as? RedisClientSession)
    }

    private func node(_ server: ScriptedRedisServer, role: RedisNode.Role = .primary) -> RedisNode {
        RedisNode(host: "127.0.0.1", port: Int(server.port), role: role)
    }

    @Test("The sentinels name the primary, signing in with their own password, and the primary with the profile's; topology lists the group: catches the wrong credentials sent to either")
    func connects() async throws {
        let group = try await ScriptedRedisSentinels.start(replicas: 1, sentinels: 2, dataPassword: "pug", sentinelPassword: "sentinelpw")
        defer { group.stop() }
        let session = try await connect(group, password: "pug", sentinelPassword: "sentinelpw")
        #expect(group.sentinels[0].lines.first == "HELLO 3 AUTH default sentinelpw SETNAME PuggleDB")
        #expect(group.data[0].lines.first == "HELLO 3 AUTH default pug SETNAME PuggleDB")
        guard case .sentinel(let name, let primary, let replicas, let sentinels) = await session.topology else {
            Issue.record("Not a sentinel topology: \(await session.topology)")
            return
        }
        #expect(name == "mymaster")
        #expect(primary.address == node(group.data[0]).address)
        #expect(replicas.map(\.address) == [node(group.data[1]).address])
        #expect(replicas.first?.role == .replica)
        #expect(Set(sentinels.map(\.address)) == Set(group.sentinels.map { node($0).address }))
        #expect(await session.primaries.map(\.address) == [primary.address])
        #expect(try await session.send(RedisCommand("SET", "k", "v"), database: 0) == .ok)
        #expect(group.data[0].value(Data("k".utf8), database: 0) == Data("v".utf8))
        #expect(group.data[0].lines.contains("ROLE"))
        await session.disconnect()
    }

    @Test("Test Connection reports the sentinel's connection and sign-in, then the primary the sentinels name: catches sentinel steps missing")
    func steps() async throws {
        let group = try await ScriptedRedisSentinels.start(replicas: 1, sentinels: 1)
        defer { group.stop() }
        let steps = StepLog()
        let result = try await RedisClientConnector.scripted().test(request(group)) { steps.append($0) }
        let sentinel = node(group.sentinels[0]).address
        #expect(Array(steps.entries.prefix(9)) == [
            ConnectionTestStep(kind: .tunneling, outcome: .skipped, detail: "Not needed: the connection doesn’t use an SSH tunnel."),
            ConnectionTestStep(kind: .resolving, outcome: .skipped, detail: "Not needed: the connection lists its hosts."),
            ConnectionTestStep(kind: .connecting, outcome: .running, detail: "Connecting to the sentinel \(sentinel)…"),
            ConnectionTestStep(kind: .connecting, outcome: .succeeded, detail: "Connected to the sentinel \(sentinel)."),
            ConnectionTestStep(kind: .authenticating, outcome: .running, detail: "Opening a session with the sentinel…"),
            ConnectionTestStep(kind: .authenticating, outcome: .succeeded, detail: "The sentinel needs no password (RESP3)."),
            ConnectionTestStep(kind: .discovering, outcome: .running, detail: "Asking the sentinels for mymaster’s primary…"),
            ConnectionTestStep(kind: .discovering, outcome: .succeeded,
                               detail: "The sentinels’ primary for mymaster is \(node(group.data[0]).address), with 1 replica."),
            ConnectionTestStep(kind: .serverVersion, outcome: .running, detail: "Asking for the server’s version…"),
        ])
        #expect(steps.entries.last?.kind == .listingDatabases)
        #expect(steps.entries.last?.outcome == .succeeded)
        if case .sentinel(let name, _, _, _) = result.topology { #expect(name == "mymaster") } else { Issue.record("Not a sentinel topology") }
    }

    @Test("Sentinels are tried in order, an unreachable one moving on; a group they don't watch is named with the ones they do: catches the first sentinel's failure ending the attempt")
    func sentinelsInOrder() async throws {
        let group = try await ScriptedRedisSentinels.start(sentinels: 2)
        defer { group.stop() }
        let session = try await connect(group) { $0.hosts.insert(RedisHost(host: "127.0.0.1", port: 1), at: 0) }
        #expect(try await session.send(RedisCommand("PING"), database: 0) == .simple("PONG"))
        await session.disconnect()
        await #expect(throws: DatabaseError.configuration(
            message: "The sentinels don’t watch a group named “cache”. They watch “mymaster”. Check the group’s name in the connection’s settings."
        )) {
            _ = try await connect(group) { $0.sentinel = RedisSentinelSettings(group: "cache") }
        }
        await #expect(throws: DatabaseError.configuration(message: "Enter the name of the group the sentinels watch (its master name), or choose another kind of connection.")) {
            _ = try await connect(group) { $0.sentinel = nil }
        }
    }

    @Test("A refused sentinel sign-in names the sentinels' password, and the primary's refusal its own: catches the two passwords confused")
    func signIn() async throws {
        let group = try await ScriptedRedisSentinels.start(sentinels: 1, dataPassword: "pug", sentinelPassword: "sentinelpw")
        defer { group.stop() }
        await #expect(throws: DatabaseError.configuration(
            message: "The sentinel \(node(group.sentinels[0]).address) refused the password. Check the sentinels’ password in the connection’s settings (and their user, if they sign in with users)."
        )) {
            _ = try await connect(group, password: "pug", sentinelPassword: "wrong")
        }
        await #expect(throws: DatabaseError.configuration(
            message: "The sentinel \(node(group.sentinels[0]).address) needs a password to sign in. Enter the sentinels’ password in the connection’s settings."
        )) {
            _ = try await connect(group, password: "pug")
        }
        await #expect(throws: DatabaseError.configuration(
            message: "The server refused the password: it’s wrong, or the default user is turned off. If the server signs in with users, enter the user name too."
        )) {
            _ = try await connect(group, password: "wrong", sentinelPassword: "sentinelpw")
        }
        let groups = try await RedisClientConnector.scripted().sentinelGroups(request(group, sentinelPassword: "sentinelpw"))
        #expect(groups.map(\.name) == ["mymaster"])
    }

    @Test("A primary that still says it's a replica is asked about again until it says primary: catches connecting to a primary mid-failover")
    func primaryStillSettling() async throws {
        let group = try await ScriptedRedisSentinels.start()
        defer { group.stop() }
        group.claimsReplica(0, times: 2)
        let session = try await connect(group)
        #expect(group.data[0].lines.filter { $0 == "ROLE" }.count == 3)
        #expect(try await session.send(RedisCommand("SET", "k", "v"), database: 0) == .ok)
        await session.disconnect()
    }

    @Test("After a failover, a write the old primary refuses with READONLY goes to the new one: catches writes failing until reconnecting")
    func failoverByReadOnly() async throws {
        let group = try await ScriptedRedisSentinels.start()
        defer { group.stop() }
        let session = try await connect(group)
        #expect(try await session.send(RedisCommand("SET", "before", "1"), database: 0) == .ok)
        group.failover(to: 1, announce: false)
        #expect(try await session.send(RedisCommand("SET", "after", "2"), database: 0) == .ok)
        #expect(group.data[1].value(Data("after".utf8), database: 0) == Data("2".utf8))
        #expect(group.data[0].lines.contains("SET after 2"))
        #expect(await session.primaries.map(\.address) == [node(group.data[1]).address])
        await session.disconnect()
    }

    @Test("A sentinel's +switch-master announcement updates the topology before any command fails: catches failovers noticed only by errors")
    func failoverAnnounced() async throws {
        let group = try await ScriptedRedisSentinels.start(sentinels: 2)
        defer { group.stop() }
        let session = try await connect(group)
        #expect(try await Live.eventually(within: .seconds(10)) { group.sentinels.contains { $0.lines.contains("SUBSCRIBE +switch-master") } })
        group.failover(to: 1, announce: true)
        #expect(try await Live.eventually(within: .seconds(10)) { await session.primaries.map(\.address) == [node(group.data[1]).address] })
        #expect(try await session.send(RedisCommand("SET", "k", "v"), database: 0) == .ok)
        #expect(!group.data[0].lines.contains("SET k v"))
        await session.disconnect()
        #expect(try await Live.eventually(within: .seconds(5)) { group.sentinels.allSatisfy { $0.openClients == 0 } })
    }

    @Test("When the primary goes away, reads go to the primary the sentinels name next: catches a session stuck on a dead primary")
    func primaryGoesAway() async throws {
        let group = try await ScriptedRedisSentinels.start()
        defer { group.stop() }
        group.data[0].set(Data("k".utf8), Data("old".utf8), database: 0)
        group.data[1].set(Data("k".utf8), Data("replicated".utf8), database: 0)
        let session = try await connect(group)
        #expect(try await session.send(RedisCommand("GET", "k"), database: 0) == .bulk("old"))
        group.data[0].stop()
        group.failover(to: 1, announce: false)
        #expect(try await session.send(RedisCommand("GET", "k"), database: 0) == .bulk("replicated"))
        #expect(try await session.send(RedisCommand("SET", "k", "new"), database: 0) == .ok)
        #expect(group.data[1].value(Data("k".utf8), database: 0) == Data("new".utf8))
        await session.disconnect()
    }

    @Test("Calls on a replica run there; a node outside the group gets a sentence: catches per-node work sent to the primary")
    func perNode() async throws {
        let group = try await ScriptedRedisSentinels.start()
        defer { group.stop() }
        group.data[1].set(Data("k".utf8), Data("on the replica".utf8), database: 0)
        let session = try await connect(group)
        let replica = try #require(await session.topology.nodes.first { $0.role == .replica })
        #expect(try await session.send(RedisCommand("GET", "k"), database: 0, on: replica) == .bulk("on the replica"))
        let connection = try await session.openConnection(database: 0, on: replica, name: "replica")
        #expect(try await connection.send(RedisCommand("GET", "k")) == .bulk("on the replica"))
        await #expect(throws: DatabaseError.configuration(message: "10.9.9.9:6379 isn’t the primary or a replica of mymaster any more. Refresh the servers, then choose one of them.")) {
            _ = try await session.send(RedisCommand("PING"), database: 0, on: RedisNode(host: "10.9.9.9", port: 6379))
        }
        await session.disconnect()
    }

    @Test("Through SSH, the sentinels and the servers they name are reached through the tunnel: catches sentinels' addresses dialed directly")
    func tunnel() async throws {
        let group = try await ScriptedRedisSentinels.start(sentinels: 1)
        defer { group.stop() }
        var targets: [String: UInt16] = [:]
        for server in group.data + group.sentinels { targets["127.0.0.1:\(server.port)"] = server.port }
        let harness = RedisTunnelHarness(targets: targets)
        var profile = group.profile()
        profile.transport = .ssh
        profile.ssh = SSHSettings(host: "bastion.example.com", username: "deploy")
        let session = try await harness.connector.connect(RedisConnectionRequest(profile: profile, secrets: ConnectionSecrets(sshPassword: SSHHarness.password)))
        #expect(try await session.send(RedisCommand("SET", "k", "tunneled"), database: 0) == .ok)
        #expect(group.data[0].value(Data("k".utf8), database: 0) == Data("tunneled".utf8))
        let tunnel = try #require((session as? RedisClientSession)?.tunnel)
        await session.disconnect()
        #expect(await tunnel.connection.endReason == .closedByClient)
    }
}
