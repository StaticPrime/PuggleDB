import AuroraStandIn
import Foundation
import Testing
@testable import AuroraStandIn
@testable import PuggleDBKit

/// The Amazon Aurora workflow end to end: the Kit’s MySQL client and AWS layer against the stand-in in front of the live
/// MySQL servers, reaching the fake endpoint names through the host map. Run through `live-run.sh mysql80` (and
/// `mysql80 mysql84` for the 8.4 cluster over the 8.4 server).
@Suite("Live: MySQL Aurora stand-in end to end", .enabled(if: MySQLLive.isStandInAvailable), .timeLimit(.minutes(5)))
struct LiveAuroraStandInEndToEndTests {
    static let test = AuroraStandInConfiguration.Cluster.puggleDBTest
    static let test84 = AuroraStandInConfiguration.Cluster.puggleDBTest84

    /// The stand-in for `clusters`, with the test hooks pointing at it while `body` runs.
    static func withStandIn(clusters: [AuroraStandInConfiguration.Cluster] = [test], _ configure: (inout AuroraStandInConfiguration) -> Void = { _ in },
                            _ body: (StandInHarness) async throws -> Void) async throws {
        var configuration = try #require(MySQLLive.standInConfiguration(clusters: clusters))
        configuration.failoverRefusalSeconds = 1
        configure(&configuration)
        try await StandInHarness.run(configuration: configuration) { harness in
            try await AWSTestHooks.withOverrides(aws: harness.endpoints.awsEndpoint, hosts: harness.endpoints.hostOverrides) {
                try await body(harness)
            }
        }
    }

    /// The Kit’s session to one of the stand-in’s endpoints, verifying its certificate against the stand-in’s CA.
    static func connect(_ harness: StandInHarness, host: String, authentication: MySQLAuthentication,
                        progress: (@Sendable (MySQLConnectProgress) -> Void)? = nil) async throws -> any MySQLSession {
        let profile = MySQLLive.auroraProfile(host: host, authentication: authentication, caPEM: harness.endpoints.caPEM, configuration: harness.configuration)
        return try await MySQLConnector(appVersion: "test").connect(profile, secrets: MySQLLive.standInSecrets(harness.configuration), progress: progress)
    }

    @Test("The master user’s session through the writer endpoint reads as Aurora MySQL 3.10.2, the writer, with both instances: catches the client missing Aurora")
    func passwordThroughWriter() async throws {
        try await Self.withStandIn { harness in
            let session = try await Self.connect(harness, host: harness.configuration.writerEndpoint(of: Self.test), authentication: .password(user: MySQLLive.user))
            do {
                #expect(session.server.isAurora && session.server.auroraVersion == "3.10.2" && session.server.version.major == 8)
                let aurora = try #require(await session.aurora)
                #expect(aurora.serverID == "puggledb-test-instance-1" && aurora.isWriter && aurora.majorLine == 3)
                #expect(aurora.topology.map(\.serverID) == ["puggledb-test-instance-1", "puggledb-test-instance-2"] && aurora.writer?.serverID == "puggledb-test-instance-1")
                #expect(try await session.query("SELECT 40 + 2", in: "").rows == [["42"]])
            } catch {
                await session.disconnect()
                throw error
            }
            await session.disconnect()
            #expect(harness.standIn.recordedEvents.contains(.signedIn(endpoint: harness.configuration.writerEndpoint(of: Self.test), user: MySQLLive.user,
                                                                      usedIAM: false)))
        }
    }

    @Test("An IAM token made by the client signs in through the writer endpoint as the backend’s IAM account: catches a token signed for the mapped address")
    func iamThroughWriter() async throws {
        try await Self.withStandIn { harness in
            let writer = harness.configuration.writerEndpoint(of: Self.test)
            let session = try await Self.connect(harness, host: writer, authentication: .awsIAM(user: "jane_iam"))
            do {
                #expect(try await session.query("SELECT CURRENT_USER()", in: "").rows == [["\(MySQLLive.iamUser ?? "")@%"]])
                #expect(await session.aurora?.isWriter == true)
            } catch {
                await session.disconnect()
                throw error
            }
            await session.disconnect()
            #expect(harness.standIn.recordedEvents.contains(.signedIn(endpoint: writer, user: "jane_iam", usedIAM: true)))
        }
    }

    @Test("The managed secret, read from the fake Secrets Manager, signs in through the reader endpoint, which reads as a reader: catches a secret or a role misread")
    func secretThroughReader() async throws {
        try await Self.withStandIn { harness in
            let arn = try #require(Self.test.managedSecretARN)
            let session = try await Self.connect(harness, host: harness.configuration.readerEndpoint(of: Self.test), authentication: .secretsManager(secretID: arn))
            do {
                let aurora = try #require(await session.aurora)
                #expect(!aurora.isWriter && aurora.serverID == "puggledb-test-instance-2" && aurora.writer?.serverID == "puggledb-test-instance-1")
                await #expect { try await session.execute("CREATE TABLE puggledb_t_never (id INT)", in: "") } throws: { error in
                    ((error as? RelationalStatementError)?.serverMessage.number ?? (error as? MySQLServerError).map { Int($0.code) }) == 1290
                        || (error as? MySQLServerError)?.isReadOnly == true
                }
            } catch {
                await session.disconnect()
                throw error
            }
            await session.disconnect()
            #expect(harness.standIn.recordedEvents.contains(.awsRequest(service: "secretsmanager", action: "GetSecretValue", status: 200)))
        }
    }

    @Test("Choose Cluster’s directory lists the cluster, and its reader endpoint connects through the host map: catches the workflow from listing to connecting broken")
    func listThenConnect() async throws {
        try await Self.withStandIn { harness in
            let clusters = try await AuroraClusterDirectory().clusters(region: harness.configuration.region, credentials: harness.endpoints.credentials)
            let cluster = try #require(clusters.first { $0.identifier == Self.test.identifier })
            let reader = try #require(cluster.address(for: .reader))
            #expect(cluster.endpointChoice(forHost: reader) == .reader)
            let session = try await Self.connect(harness, host: reader, authentication: .password(user: MySQLLive.user))
            #expect(await session.aurora?.isWriter == false)
            await session.disconnect()
        }
    }

    @Test("After a failover the client’s connection is lost, the next one may reach the old writer as a reader, and the one after reaches the new writer: catches failover handling")
    func failoverAndReconnect() async throws {
        try await Self.withStandIn { harness in
            let writer = harness.configuration.writerEndpoint(of: Self.test)
            let session = try await Self.connect(harness, host: writer, authentication: .password(user: MySQLLive.user))
            let connection = try await session.openConnection(database: "")
            #expect(try await connection.query("SELECT 1").rows == [["1"]])
            _ = try await AuroraClusterDirectory().failover(cluster: Self.test.identifier, to: nil, region: harness.configuration.region,
                                                            credentials: harness.endpoints.credentials)
            do {
                _ = try await connection.query("SELECT 1")
                Issue.record("The connection outlived the failover.")
            } catch {
                #expect(AuroraFailover.isLostConnection(error), "\(error)")
                #expect(AuroraFailover.shouldReconnect(after: error, expectingWriter: true))
            }
            await connection.close()
            await session.disconnect()
            try await Task.sleep(for: .seconds(1.2))
            let stale = try await Self.connect(harness, host: writer, authentication: .password(user: MySQLLive.user))
            #expect(await stale.aurora?.serverID == "puggledb-test-instance-1" && stale.server.innoDBReadOnly == true)
            await #expect { try await stale.execute("CREATE TABLE puggledb_t_never (id INT)", in: "") } throws: { error in
                AuroraFailover.isReadOnlyAfterFailover(error) || AuroraFailover.shouldReconnect(after: error, expectingWriter: true)
            }
            await stale.disconnect()
            let fresh = try await Self.connect(harness, host: writer, authentication: .password(user: MySQLLive.user))
            #expect(await fresh.aurora?.serverID == "puggledb-test-instance-2" && fresh.server.innoDBReadOnly == false)
            await fresh.disconnect()
        }
    }

    @Test("A paused cluster wakes for the client’s connection, which waits and says so: catches a wake-up taken for a dead server")
    func wakeUp() async throws {
        var cluster = Self.test
        cluster.serverless = AuroraServerlessScaling(minCapacity: 0, maxCapacity: 2, secondsUntilAutoPause: 1)
        try await Self.withStandIn(clusters: [cluster], { $0.wakeUpDelaySeconds = 4.5 }) { harness in
            await harness.standIn.pause(cluster: cluster.identifier)
            let reports = StandInRecorder<MySQLConnectProgress>()
            let started = Date()
            let session = try await Self.connect(harness, host: harness.configuration.writerEndpoint(of: cluster), authentication: .password(user: MySQLLive.user),
                                                 progress: { reports.append($0) })
            #expect(Date().timeIntervalSince(started) >= 4.4)
            #expect(reports.values.contains { if case .waitingForServer = $0 { true } else { false } }, "\(reports.values)")
            #expect(harness.standIn.recordedEvents.contains(.resumed(cluster: cluster.identifier)))
            await session.disconnect()
        }
    }

    @Test("The 8.4 cluster signs the master user in with caching_sha2_password over TLS and reads as Aurora MySQL 8.4.12: catches the 8.4 line failing end to end")
    func cluster84() async throws {
        try await Self.withStandIn(clusters: [Self.test84]) { harness in
            let writer = harness.configuration.writerEndpoint(of: Self.test84)
            for _ in 0..<2 {
                let session = try await Self.connect(harness, host: writer, authentication: .password(user: MySQLLive.user))
                #expect(session.server.isAurora && session.server.auroraVersion == "8.4.12" && session.server.auroraMajorVersion == 8)
                #expect(await session.aurora?.majorLine == 8)
                if MySQLLive.is84Available { #expect(session.server.version.minor == 4) }
                await session.disconnect()
            }
            let iam = try await Self.connect(harness, host: writer, authentication: .awsIAM(user: "jane_iam"))
            #expect(try await iam.query("SELECT CURRENT_USER()", in: "").rows == [["\(MySQLLive.iamUser ?? "")@%"]])
            await iam.disconnect()
        }
    }
}
