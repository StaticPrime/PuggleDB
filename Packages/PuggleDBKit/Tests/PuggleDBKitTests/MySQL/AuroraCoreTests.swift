import Foundation
import Testing
@testable import PuggleDBKit

/// Aurora’s data types: the instance and topology, clusters from the RDS API, secrets, and what a failover looks like.
@Suite("Aurora core", .timeLimit(.minutes(1)))
struct AuroraCoreTests {
    static let suffix = "c0ffee123abc.us-east-1.rds.amazonaws.com"

    static var cluster: AuroraCluster {
        AuroraCluster(identifier: "puggledb-test", resourceID: "cluster-PUGGLEDBTEST0000000001", engineVersion: "8.0.mysql_aurora.3.10.2",
                      endpoint: "puggledb-test.cluster-" + suffix, readerEndpoint: "puggledb-test.cluster-ro-" + suffix, masterUsername: "admin",
                      masterUserSecretARN: "arn:aws:secretsmanager:us-east-1:123456789012:secret:rds!cluster-pug", iamAuthenticationEnabled: true,
                      serverless: AuroraServerlessScaling(minCapacity: 0, maxCapacity: 2, secondsUntilAutoPause: 300),
                      members: [AuroraClusterMember(instanceID: "puggledb-test-instance-1", isWriter: true, promotionTier: 0),
                                AuroraClusterMember(instanceID: "puggledb-test-instance-2", isWriter: false, promotionTier: 15)],
                      customEndpoints: [AuroraEndpoint(name: "puggledb-analytics", address: "puggledb-analytics.cluster-custom-" + suffix, type: "READER")],
                      instances: [AuroraInstance(id: "puggledb-test-instance-1", endpoint: "puggledb-test-instance-1." + suffix, port: 3306),
                                  AuroraInstance(id: "puggledb-test-instance-2", instanceClass: "db.r7g.large", endpoint: "puggledb-test-instance-2." + suffix)])
    }

    @Test("The instance info reads Aurora’s major line from three- or four-part versions, and finds the writer in the topology: catches 8.4.7.1 read as line 0")
    func instanceInfo() {
        let topology = [AuroraReplicaStatus(serverID: "puggledb-test-instance-2", sessionID: "6f1b-…", replicaLagMs: 12.5, cpuPercent: 3),
                        AuroraReplicaStatus(serverID: "puggledb-test-instance-1", sessionID: AuroraReplicaStatus.writerSessionID)]
        let info = AuroraInstanceInfo(auroraVersion: "8.4.7.1", serverID: "puggledb-test-instance-2", isWriter: false, topology: topology)
        #expect(info.majorLine == 8 && AuroraInstanceInfo(auroraVersion: "3.05.2", serverID: "x", isWriter: true).majorLine == 3)
        #expect(info.writer?.serverID == "puggledb-test-instance-1" && info.readers.map(\.id) == ["puggledb-test-instance-2"])
        #expect(topology[1].isWriter && !topology[0].isWriter && topology[0].replicaLagMs == 12.5)
    }

    @Test("A cluster gives each endpoint’s host and knows which endpoint a host is, in any case: catches a reconnect after failover going to the wrong endpoint")
    func clusterEndpoints() {
        let cluster = Self.cluster
        #expect(cluster.auroraVersion == "3.10.2" && cluster.writerInstanceID == "puggledb-test-instance-1")
        #expect(cluster.address(for: .writer) == "puggledb-test.cluster-" + Self.suffix && cluster.address(for: .reader) == "puggledb-test.cluster-ro-" + Self.suffix)
        #expect(cluster.address(for: .custom(name: "puggledb-analytics")) == "puggledb-analytics.cluster-custom-" + Self.suffix)
        #expect(cluster.address(for: .instance(id: "puggledb-test-instance-2")) == "puggledb-test-instance-2." + Self.suffix)
        #expect(cluster.address(for: .custom(name: "nope")) == nil && cluster.address(for: .manual) == nil)
        for choice in [AuroraEndpointChoice.writer, .reader, .custom(name: "puggledb-analytics"), .instance(id: "puggledb-test-instance-1")] {
            #expect(cluster.endpointChoice(forHost: cluster.address(for: choice)?.uppercased() ?? "") == choice)
        }
        #expect(cluster.endpointChoice(forHost: "db.example.com") == .manual)
        #expect(AuroraCluster(identifier: "x", engineVersion: "8.4.mysql_aurora.8.4.12").auroraVersion == "8.4.12" && AuroraCluster(identifier: "x").auroraVersion == nil)
    }

    @Test("Serverless scaling, endpoint types and instance classes say what they mean, and clusters survive coding: catches a paused-capable cluster shown as always on")
    func clusterFacts() throws {
        let cluster = Self.cluster
        #expect(cluster.serverless?.pausesWhenIdle == true && AuroraServerlessScaling(minCapacity: 0.5, maxCapacity: 4).pausesWhenIdle == false)
        #expect(cluster.customEndpoints[0].isReaderOnly && !AuroraEndpoint(name: "a", address: "b").isReaderOnly)
        #expect(cluster.instances[0].isServerless && !cluster.instances[1].isServerless)
        #expect(try JSONDecoder().decode(AuroraCluster.self, from: JSONEncoder().encode(cluster)) == cluster)
        let info = AuroraInstanceInfo(auroraVersion: "3.10.2", serverID: "i", isWriter: true, readAt: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(try JSONDecoder().decode(AuroraInstanceInfo.self, from: JSONEncoder().encode(info)) == info)
    }

    @Test("A secret never shows its password when printed, reflected or dumped: catches a master password in a log")
    func secretRedaction() {
        let secret = RDSSecret(username: "admin", password: "zebra-password", engine: "mysql")
        var dumped = ""
        dump(secret, to: &dumped)
        for text in [String(describing: secret), String(reflecting: secret), "\(secret)", dumped] {
            #expect(!text.contains("zebra") && text.contains("admin"))
        }
    }

    @Test("A failover is a lost connection or a read-only refusal on the writer, and a refused sign-in never is: catches reconnecting forever on a wrong password")
    func failoverClassification() {
        let lost = MySQLServerError(code: 2013, message: "Lost connection")
        let readOnly = MySQLServerError(code: 1290, message: "The MySQL server is running with the --read-only option")
        let gathered = RelationalStatementError(RelationalMessage(severity: .error, code: "HY000", number: 1290, message: "read-only"))
        #expect(AuroraFailover.isLostConnection(lost) && AuroraFailover.isLostConnection(DatabaseError.connection(message: "gone")))
        #expect(!AuroraFailover.isLostConnection(readOnly) && AuroraFailover.isReadOnlyAfterFailover(readOnly) && AuroraFailover.isReadOnlyAfterFailover(gathered))
        #expect(AuroraFailover.shouldReconnect(after: lost) && AuroraFailover.shouldReconnect(after: readOnly))
        #expect(!AuroraFailover.shouldReconnect(after: readOnly, expectingWriter: false))
        #expect(!AuroraFailover.shouldReconnect(after: MySQLServerError(code: 1045, message: "Access denied")))
        #expect(!AuroraFailover.shouldReconnect(after: MySQLServerError(code: 1146, message: "No table")) && !AuroraFailover.shouldReconnect(after: CancellationError()))
        #expect(AuroraFailover.reconnectLimit == .seconds(90) && AuroraFailover.retryInterval == .seconds(2))
    }
}
