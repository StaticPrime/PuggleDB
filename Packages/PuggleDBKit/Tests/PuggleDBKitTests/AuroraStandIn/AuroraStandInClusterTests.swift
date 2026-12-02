import Foundation
import Testing
@testable import AuroraStandIn
@testable import PuggleDBKit

/// A cluster’s roles, routing, failovers, reboots and pauses while the stand-in plays it.
@Suite("Aurora stand-in clusters", .timeLimit(.minutes(1)))
struct AuroraStandInClusterTests {
    let start = Date(timeIntervalSince1970: 2_000_000_000)

    /// Three instances: a writer, two readers (tiers 2 and 1), and a READER custom endpoint over the writer and one reader.
    static let three = AuroraStandInConfiguration.Cluster(
        identifier: "trio", resourceID: "cluster-TRIO", engineVersion: "8.0.mysql_aurora.3.10.2", auroraVersion: "3.10.2",
        instances: [.init(identifier: "w", promotionTier: 0, isWriter: true), .init(identifier: "r1", promotionTier: 2), .init(identifier: "r2", promotionTier: 1)],
        customEndpoints: [.init(name: "reports", type: "READER", members: ["w", "r2"]), .init(name: "anything", type: "ANY", members: ["w", "r1"])])

    @Test("Endpoints reach the writer, the readers in turn, a custom endpoint’s members and each instance as itself: catches a connection sent to the wrong role")
    func routing() {
        var state = StandInClusterState(cluster: Self.three, now: start)
        let toWriter = state.route(.writer, now: start)
        #expect(toWriter == .instance("w", isWriter: true))
        let firstReader = state.route(.reader, now: start)
        #expect(firstReader == .instance("r1", isWriter: false))
        let secondReader = state.route(.reader, now: start)
        #expect(secondReader == .instance("r2", isWriter: false))
        let thirdReader = state.route(.reader, now: start)
        #expect(thirdReader == .instance("r1", isWriter: false))
        let reports = state.route(.custom("reports"), now: start)
        #expect(reports == .instance("r2", isWriter: false))
        let reportsAgain = state.route(.custom("reports"), now: start)
        #expect(reportsAgain == .instance("r2", isWriter: false))
        let anything = state.route(.custom("anything"), now: start)
        #expect(anything == .instance("w", isWriter: true))
        let anythingAgain = state.route(.custom("anything"), now: start)
        #expect(anythingAgain == .instance("r1", isWriter: false))
        let toR2 = state.route(.instance("r2"), now: start)
        #expect(toR2 == .instance("r2", isWriter: false))
        let toW = state.route(.instance("w"), now: start)
        #expect(toW == .instance("w", isWriter: true))
        guard case .refused = state.route(.instance("gone"), now: start) else {
            Issue.record("An instance the cluster doesn’t have was reached.")
            return
        }
        var alone = AuroraStandInConfiguration.Cluster.puggleDBTest
        alone.instances = [alone.instances[0]]
        var single = StandInClusterState(cluster: alone, now: start)
        let lone = single.route(.reader, now: start)
        #expect(lone == .instance("puggledb-test-instance-1", isWriter: true))
    }

    @Test("A failover swaps roles, refuses connections for its window, then sends the writer endpoint’s connections to the old writer for a while: catches failovers clients never see")
    func failover() {
        var state = StandInClusterState(cluster: .puggleDBTest, now: start)
        let newWriter = state.failover(to: nil, now: start, refusalSeconds: 2, staleSeconds: 1)
        #expect(newWriter == "puggledb-test-instance-2" && state.writer == newWriter && state.isWriter(newWriter))
        #expect(state.status(at: start.addingTimeInterval(1)) == "failing-over" && state.status(at: start.addingTimeInterval(2)) == "available")
        for role in [StandInEndpointRole.writer, .reader, .instance("puggledb-test-instance-1")] {
            guard case .refused(let reason) = state.route(role, now: start.addingTimeInterval(1.9)) else {
                Issue.record("A connection during the failover went through.")
                return
            }
            #expect(reason.contains("failing over"))
        }
        let stale = state.route(.writer, now: start.addingTimeInterval(2.1))
        let staleAgain = state.route(.writer, now: start.addingTimeInterval(2.9))
        #expect(stale == .instance("puggledb-test-instance-1", isWriter: false) && staleAgain == stale)
        let fresh = state.route(.writer, now: start.addingTimeInterval(3))
        #expect(fresh == .instance("puggledb-test-instance-2", isWriter: true))
        let toOldWriter = state.route(.reader, now: start.addingTimeInterval(2.1))
        #expect(toOldWriter == .instance("puggledb-test-instance-1", isWriter: false))
        let after = start.addingTimeInterval(3)
        let back = state.failover(to: "puggledb-test-instance-1", now: after, refusalSeconds: 2, staleSeconds: 0)
        let afterBack = state.route(.writer, now: after.addingTimeInterval(2))
        #expect(back == "puggledb-test-instance-1" && afterBack == .instance(back, isWriter: true))
    }

    @Test("A failover promotes the reader with the best tier, the first listed among equals, and a lone writer recovers in place: catches the wrong reader promoted")
    func promotionTarget() {
        #expect(StandInClusterState(cluster: Self.three, now: start).failoverTarget == "r2")
        var tied = Self.three
        tied.instances[1].promotionTier = 1
        #expect(StandInClusterState(cluster: tied, now: start).failoverTarget == "r1")
        var alone = Self.three
        alone.instances = [alone.instances[0]]
        var single = StandInClusterState(cluster: alone, now: start)
        let recovered = single.failover(to: nil, now: start, refusalSeconds: 1, staleSeconds: 1)
        #expect(recovered == "w" && single.staleWriter == nil)
    }

    @Test("A reboot refuses its instance’s connections for a moment and the reader endpoint skips it: catches a rebooting instance still taking connections")
    func reboot() {
        var state = StandInClusterState(cluster: Self.three, now: start)
        state.reboot("r1", now: start, seconds: 2)
        #expect(state.status(of: "r1", at: start.addingTimeInterval(1)) == "rebooting" && state.status(of: "r2", at: start) == "available")
        guard case .refused = state.route(.instance("r1"), now: start.addingTimeInterval(1)) else {
            Issue.record("A rebooting instance took a connection.")
            return
        }
        let skipping = state.route(.reader, now: start.addingTimeInterval(1))
        #expect(skipping == .instance("r2", isWriter: false))
        let skippingAgain = state.route(.reader, now: start.addingTimeInterval(1))
        #expect(skippingAgain == .instance("r2", isWriter: false))
        let rebooted = state.route(.instance("r1"), now: start.addingTimeInterval(2))
        #expect(rebooted == .instance("r1", isWriter: false))
        state.reboot("w", now: start, seconds: 2)
        guard case .refused = state.route(.writer, now: start.addingTimeInterval(1)) else {
            Issue.record("The writer endpoint reached a rebooting writer.")
            return
        }
    }

    @Test("An idle serverless cluster pauses after secondsUntilAutoPause, and connections wait for one wake: catches pauses that never happen or wake twice")
    func pauses() {
        var cluster = AuroraStandInConfiguration.Cluster.puggleDBTest
        cluster.serverless = AuroraServerlessScaling(minCapacity: 0, maxCapacity: 2, secondsUntilAutoPause: 5)
        var state = StandInClusterState(cluster: cluster, now: start)
        let early = state.pauseIfIdle(now: start.addingTimeInterval(4.9))
        let onTime = state.pauseIfIdle(now: start.addingTimeInterval(5))
        let again = state.pauseIfIdle(now: start.addingTimeInterval(6))
        #expect(!early && onTime && !again && state.isPaused(at: start.addingTimeInterval(5)))
        let wake = start.addingTimeInterval(8)
        let first = state.connectionOpened(now: start.addingTimeInterval(6), wakeUpDelay: 2)
        let second = state.connectionOpened(now: start.addingTimeInterval(7), wakeUpDelay: 2)
        #expect(first == .wait(until: wake, startedWake: true) && second == .wait(until: wake, startedWake: false))
        state.wakeFinished(wake)
        #expect(!state.isPaused(at: wake) && state.connections == 2)
        let third = state.connectionOpened(now: wake, wakeUpDelay: 2)
        #expect(third == .none)
        for _ in 0..<3 { state.connectionClosed(now: start.addingTimeInterval(10)) }
        let notYet = state.pauseIfIdle(now: start.addingTimeInterval(14.9))
        let now = state.pauseIfIdle(now: start.addingTimeInterval(15))
        #expect(!notYet && now)
        // A failover wakes a paused cluster.
        state.failover(to: nil, now: start.addingTimeInterval(16), refusalSeconds: 1, staleSeconds: 0)
        #expect(!state.isPaused(at: start.addingTimeInterval(16)))
        let forced = state.forcePause()
        let forcedAgain = state.forcePause()
        #expect(forced && !forcedAgain)
    }

    @Test("A provisioned cluster never pauses, even when asked: catches a provisioned cluster made to wake up")
    func provisionedNeverPauses() {
        var state = StandInClusterState(cluster: .puggleDBTest84, now: start)
        let idle = state.pauseIfIdle(now: start.addingTimeInterval(100_000))
        let forced = state.forcePause()
        let opened = state.connectionOpened(now: start, wakeUpDelay: 2)
        #expect(!idle && !forced && opened == .none)
    }

    @Test("Configurations from before the newer fields still read, with their defaults: catches a stand-in JSON file that stops loading")
    func olderConfigurationsRead() throws {
        let json = #"{"backend": {"host": "127.0.0.1", "port": 13380, "adminUser": "admin", "adminPassword": "pw", "iamUser": "puggledb_iam", "iamPassword": "pw"}, "identity": {"pkcs12Path": "/tmp/standin.p12", "password": "puggledb"}}"#
        let configuration = try JSONDecoder().decode(AuroraStandInConfiguration.self, from: Data(json.utf8))
        #expect(configuration.clusters == [.puggleDBTest] && configuration.failoverRefusalSeconds == 2 && configuration.staleWriterSeconds == 2)
        #expect(configuration.rdsPageSize == 100 && configuration.listsOtherEngines && configuration.wakeUpDelaySeconds == 2)
        #expect(AuroraStandInConfiguration.Cluster.puggleDBTest84.needsSecureTransport && !AuroraStandInConfiguration.Cluster.puggleDBTest.needsSecureTransport)
        #expect(AuroraStandInConfiguration.Cluster.puggleDBTest84.masterUserPlugin == "caching_sha2_password")
    }

    @Test("Stand-in schemas carry when they were made, and nothing else passes for one: catches a sweep dropping another stand-in’s or a user’s database")
    func schemaNames() {
        let made = Date(timeIntervalSince1970: 1_700_000_000)
        let name = StandInBackendKeeper.schemaName(madeAt: made, token: "0c0ffe", clusterIndex: 1)
        #expect(name == "aurora_standin_6553f100_0c0ffe_1" && StandInBackendKeeper.creationDate(of: name) == made)
        for other in ["aurora_standin", "aurora_standin_6553f100", "aurora_standin_xyz_0c0ffe_1", "pugshop", "aurora_standin_6553f100_0c0ffe_x"] {
            #expect(StandInBackendKeeper.creationDate(of: other) == nil, "\(other)")
        }
        let statements = StandInBackendKeeper.setUpStatements(schema: name, cluster: .puggleDBTest, writer: "puggledb-test-instance-2")
        #expect(statements.first == "CREATE DATABASE `\(name)` CHARACTER SET utf8mb4")
        #expect(statements.contains { $0.contains("('puggledb-test-instance-2', 'MASTER_SESSION_ID'") })
        #expect(statements.contains { $0.contains("`rds_kill`") } && statements.contains { $0.contains("`replica_host_status` AS SELECT SERVER_ID, SESSION_ID") })
    }
}
