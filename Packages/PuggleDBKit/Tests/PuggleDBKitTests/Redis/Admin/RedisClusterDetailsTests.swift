import Foundation
import Testing
@testable import PuggleDBKit

/// Cluster Details: CLUSTER NODES and CLUSTER SHARDS read in full, CLUSTER INFO, each node’s numbers, replicas under
/// their primaries, and polling that backs off.
@Suite("Redis cluster details", .timeLimit(.minutes(1)))
struct RedisClusterDetailsTests {
    private static let id1 = "04c59b516db51a6d9f3cb33d0a25a25d708a0b00"
    private static let id2 = "d01618d86ccb328156ed2f9ec1cb793de1c2c8ba"
    private static let id3 = "d10aa59f0cd2b466a4965b8544bc4937f69bd53c"

    // MARK: CLUSTER NODES

    @Test("CLUSTER NODES reads in full: IDs, addresses with bus ports and host names, flags, primaries, ping times, epochs, links and slots")
    func nodes() throws {
        let nodes = RedisClusterDetails.parseNodes(RedisToolsFixtures.cluster8Nodes.string!)
        #expect(nodes.count == 6)
        let myself = try #require(nodes.first { $0.id == Self.id1 })
        #expect(myself.host == "172.18.0.6" && myself.port == 6379 && myself.busPort == 16379)
        #expect(myself.hostname == "c8-1")
        #expect(myself.flags == ["myself", "master"])
        #expect(myself.isMyself && myself.role == .primary && myself.primaryID == nil)
        #expect(myself.pingSent == nil && myself.pongReceived == nil)
        #expect(myself.configEpoch == 1)
        #expect(myself.isLinkConnected == true)
        #expect(myself.slots == [0...5460])
        #expect(myself.slotCount == 5461)
        #expect(myself.health == .online)
        #expect(myself.address == "172.18.0.6:6379")
        let replica = try #require(nodes.first { $0.hostname == "c8-5" })
        #expect(replica.role == .replica && replica.primaryID == Self.id1)
        #expect(replica.pongReceived == Date(timeIntervalSince1970: 1_795_886_098.125))
        #expect(replica.slots.isEmpty)
        #expect(nodes.filter { $0.role == .primary }.map(\.slots) == [[0...5460], [5461...10922], [10923...16383]])
    }

    @Test("Slots on the move read as migrating and importing: catches a resharding shown as a slot gap")
    func movingSlots() throws {
        let migrating = try #require(RedisClusterDetails.parseNodes(RedisToolsFixtures.cluster8NodesMigrating.string!).first { $0.isMyself })
        #expect(migrating.migrating == [RedisClusterDetails.SlotMove(slot: 100, nodeID: Self.id2)])
        #expect(migrating.slots == [0...5460])
        let importing = try #require(RedisClusterDetails.parseNodes(RedisToolsFixtures.cluster8NodesImporting.string!).first { $0.isMyself })
        #expect(importing.importing == [RedisClusterDetails.SlotMove(slot: 100, nodeID: Self.id1)])
        #expect(importing.migrating.isEmpty)
    }

    @Test("Redis 6.2’s CLUSTER NODES reads without host names, and a stopped replica reads as failed")
    func olderNodes() throws {
        let nodes = RedisClusterDetails.parseNodes(RedisToolsFixtures.cluster62Nodes.string!)
        #expect(nodes.count == 4)
        #expect(nodes.allSatisfy { $0.hostname == nil && $0.health == .online })
        let failed = try #require(RedisClusterDetails.parseNodes(RedisToolsFixtures.cluster62NodesFailed.string!).first { $0.role == .replica })
        #expect(failed.flags == ["slave", "fail"])
        #expect(failed.health == .failed)
        #expect(failed.pingSent != nil)
    }

    @Test("Addresses read with IPv6 hosts, TLS ports and missing addresses", arguments: [
        ("2001:db8::1:6379@16379", "2001:db8::1", 6379, 16379, nil as String?, nil as Int?),
        ("10.0.0.1:7000@17000,cache-1,tls-port=7100", "10.0.0.1", 7000, 17000, "cache-1", 7100),
        (":0@0", "", 0, 0, nil, nil),
        ("10.0.0.2:7001@17001,,shard-id=abc", "10.0.0.2", 7001, 17001, nil, nil),
    ])
    func addresses(_ text: String, _ host: String, _ port: Int, _ bus: Int, _ hostname: String?, _ tls: Int?) {
        var node = RedisClusterDetails.Node(id: "x", host: "", port: 0)
        RedisClusterDetails.parseAddress(text, into: &node)
        #expect(node.host == host && node.port == port && node.busPort == bus && node.hostname == hostname && node.tlsPort == tls)
    }

    @Test("Health comes from the flags: fail, fail?, handshake and noaddr")
    func health() {
        #expect(RedisClusterDetails.health(flags: ["master", "fail"]) == .failed)
        #expect(RedisClusterDetails.health(flags: ["slave", "fail?"]) == .possiblyFailing)
        #expect(RedisClusterDetails.health(flags: ["handshake"]) == .unknown)
        #expect(RedisClusterDetails.health(flags: ["master", "noaddr"]) == .unknown)
        #expect(RedisClusterDetails.health(flags: ["myself", "master"]) == .online)
    }

    // MARK: CLUSTER SHARDS and CLUSTER INFO

    @Test("CLUSTER SHARDS reads each shard’s nodes, endpoints, offsets and health, with the slots on the primary, in RESP2 and RESP3")
    func shards() throws {
        for reply in [RedisToolsFixtures.cluster8Shards, RedisToolsFixtures.cluster8ShardsRESP3] {
            let nodes = RedisClusterDetails.parseShards(reply)
            #expect(nodes.count == 6)
            let primary = try #require(nodes.first { $0.id == Self.id2 })
            #expect(primary.role == .primary && primary.slots == [5461...10922])
            #expect(primary.host == "172.18.0.7" && primary.hostname == "c8-2")
            #expect(primary.replicationOffset != nil && primary.health == .online)
            let replica = try #require(nodes.first { $0.hostname == "c8-6" })
            #expect(replica.role == .replica && replica.primaryID == Self.id2 && replica.slots.isEmpty)
        }
    }

    @Test("SHARDS’ nodes take the flags, epochs, links and moving slots only CLUSTER NODES has")
    func merge() throws {
        let merged = RedisClusterDetails.merge(shards: RedisClusterDetails.parseShards(RedisToolsFixtures.cluster8Shards),
                                               listing: RedisClusterDetails.parseNodes(RedisToolsFixtures.cluster8NodesMigrating.string!))
        #expect(merged.count == 6)
        let myself = try #require(merged.first { $0.isMyself })
        #expect(myself.busPort == 16379 && myself.configEpoch == 1)
        #expect(myself.migrating.count == 1)
        #expect(myself.replicationOffset != nil, "the offset SHARDS gave stays")
    }

    @Test("CLUSTER INFO reads its state, slots, nodes and epochs")
    func info() {
        let info = RedisClusterDetails.Info(parsing: RedisToolsFixtures.cluster8Info.string!)
        #expect(info.state == "ok" && info.isOK)
        #expect(info.slotsAssigned == 16384 && info.slotsOK == 16384 && info.slotsPossiblyFailing == 0 && info.slotsFailing == 0)
        #expect(info.slotsUnassigned == 0)
        #expect(info.knownNodes == 6 && info.size == 3)
        #expect(info.currentEpoch == 6 && info.myEpoch == 1)
        #expect(info.messagesSent == 554 && info.messagesReceived == 557)
        #expect(info.fields.contains { $0.name == "cluster_slot_migration_active_tasks" })
        let old = RedisClusterDetails.Info(parsing: RedisToolsFixtures.cluster62Info.string!)
        #expect(old.knownNodes == 4 && old.size == 3)
    }

    // MARK: Fetching

    private static func session(version: RedisVersion = RedisVersion(8, 12, 0), shards: RedisValue = RedisToolsFixtures.cluster8Shards,
                                infos: [String: RedisValue] = RedisToolsTesting.clusterInfo) -> ScriptedRedisSession {
        RedisToolsTesting.clusterSession(server: .scripted(version: version, mode: .cluster)) { command, _, node in
            switch command.description {
            case "CLUSTER INFO": return RedisToolsFixtures.cluster8Info
            case "CLUSTER SHARDS": return shards
            case "CLUSTER NODES": return RedisToolsFixtures.cluster8Nodes
            case "INFO": return node.flatMap { infos[$0.address] } ?? RedisToolsTesting.unscripted(command)
            default: return RedisToolsTesting.unscripted(command)
            }
        }
    }

    @Test("Details group replicas under their primaries in slot order, with each node’s numbers and a replica’s lag: catches replicas left out")
    func fetch() async throws {
        var infos = RedisToolsTesting.clusterInfo
        infos[RedisToolsTesting.replica4.address] = RedisToolsTesting.info(RedisToolsFixtures.cluster8InfoNode4, changing: ["slave_repl_offset": "300"])
        let session = Self.session(infos: infos)
        let details = try await RedisClusterDetails.fetch(session: session)
        #expect(details.shards.map(\.primary.id) == [Self.id1, Self.id2, Self.id3])
        #expect(details.shards.map { $0.replicas.map(\.hostname) } == [["c8-5"], ["c8-6"], ["c8-4"]])
        #expect(details.otherNodes.isEmpty)
        #expect(details.nodes.count == 6)
        #expect(details.shards[2].replicas[0].replicationLag == 80, "the primary is at 380, the replica at 300")
        #expect(details.shards[0].replicas[0].replicationLag == 0, "a replica read a moment later is never behind by less than nothing")
        let primary = details.shards[1].primary
        #expect(primary.stats?.keys == 2)
        #expect(primary.stats?.role == .primary)
        #expect(primary.flags == ["master"])
        #expect(details.shards[2].replicas[0].stats?.primaryLinkUp == true)
        #expect(details.version == RedisVersion(8, 12, 0))
        #expect(details.uptimeSeconds == 250)
        #expect(details.user == "default")
        #expect(details.info.isOK)
        #expect(session.sentLines.filter { $0 == "INFO" }.count == 6)
        #expect(session.sentLines.filter { $0.hasPrefix("CLUSTER") }.sorted() == ["CLUSTER INFO", "CLUSTER NODES", "CLUSTER SHARDS"])
    }

    @Test("Before Redis 7.0, and when CLUSTER SHARDS is refused, CLUSTER NODES alone gives the nodes")
    func withoutShards() async throws {
        let old = Self.session(version: RedisVersion(6, 2, 24))
        let details = try await RedisClusterDetails.fetch(session: old)
        #expect(details.nodes.count == 6)
        #expect(!old.sentLines.contains("CLUSTER SHARDS"))
        let refused = Self.session(shards: .error(RedisError(message: "ERR unknown subcommand 'SHARDS'")))
        let fallback = try await RedisClusterDetails.fetch(session: refused)
        #expect(fallback.shards.count == 3)
        #expect(fallback.shards.allSatisfy { $0.primary.replicationOffset == nil })
    }

    @Test("A node PuggleDB isn’t connected to is shown without numbers, saying why")
    func unmatchedNode() async throws {
        let session = RedisToolsTesting.clusterSession(nodes: RedisToolsTesting.primaries) { command, _, node in
            switch command.description {
            case "CLUSTER INFO": return RedisToolsFixtures.cluster8Info
            case "CLUSTER SHARDS": return RedisToolsFixtures.cluster8Shards
            case "CLUSTER NODES": return RedisToolsFixtures.cluster8Nodes
            default: return node.flatMap { RedisToolsTesting.clusterInfo[$0.address] } ?? RedisToolsTesting.unscripted(command)
            }
        }
        let details = try await RedisClusterDetails.fetch(session: session)
        let replicas = details.shards.flatMap(\.replicas)
        #expect(replicas.count == 3)
        #expect(replicas.allSatisfy { $0.stats == nil && $0.statsProblem != nil })
        #expect(details.shards.allSatisfy { $0.primary.stats != nil })
    }

    @Test("A connection to one server isn’t a cluster")
    func notACluster() async {
        let session = RedisToolsTesting.standalone { _, _, _ in .ok }
        await #expect(throws: RedisClusterDetailsError.notACluster) { _ = try await RedisClusterDetails.fetch(session: session) }
    }

    // MARK: Polling

    @Test("Polls wait the interval, then after two failures in a row twice as long each time, up to a minute", arguments: [
        (0, 5), (1, 5), (2, 10), (3, 20), (4, 40), (5, 60), (12, 60), (100, 60),
    ])
    func delays(_ failures: Int, _ seconds: Int) {
        #expect(RedisClusterDetailsPoller.delay(afterFailures: failures, interval: .seconds(5)) == .seconds(seconds))
        #expect(RedisClusterDetailsPoller.delay(afterFailures: failures, interval: .seconds(90)) == .seconds(90))
    }

    @Test("Failed polls keep the last details, say only the first failure is new, and wait longer; a poll that works goes back to the interval: catches an error for every poll")
    func polling() async throws {
        let details = RedisClusterDetails(info: RedisClusterDetails.Info(parsing: "cluster_state:ok"), shards: [])
        let outcomes = LockedValue([true, false, false, true])
        let poller = RedisClusterDetailsPoller(interval: .milliseconds(10)) {
            let works = outcomes.withLock { $0.isEmpty ? true : $0.removeFirst() }
            if works { return details }
            throw DatabaseError.connection(message: "The cluster can’t be reached.")
        }
        var updates: [RedisClusterDetailsUpdate] = []
        for await update in poller.updates() {
            updates.append(update)
            if updates.count == 4 { break }
        }
        #expect(updates.map(\.consecutiveFailures) == [0, 1, 2, 0])
        #expect(updates.map(\.isNewProblem) == [false, true, false, false])
        #expect(updates.map { $0.details != nil } == [true, true, true, true])
        #expect(updates[1].problem == "The cluster can’t be reached.")
        #expect(updates.map(\.nextPoll) == [.milliseconds(10), .milliseconds(10), .milliseconds(20), .milliseconds(10)])
    }
}
