import AuroraStandIn
import Foundation
import Testing
@testable import PuggleDBKit

/// The topology reader against the live MySQL servers, which aren’t Aurora: it must say so without an error and leave
/// the connection working. Run through `live-run.sh mysql80` (and `mysql84`).
@Suite("Live: MySQL Aurora topology", .enabled(if: MySQLLive.isAvailable), .timeLimit(.minutes(5)))
struct LiveAuroraTopologyTests {
    /// Reads the topology on a fresh connection to `server`, then checks the connection still answers.
    static func readsNothing(on server: MySQLLive.Server) async throws {
        let session = try await MySQLLive.session(for: server)
        do {
            let connection = try await session.openConnection(database: nil)
            let info = try await AuroraTopologyReader().info(on: connection)
            #expect(info == nil)
            let after = try await connection.query("SELECT 1")
            #expect(after.rows.first?.first == "1")
            #expect(await session.aurora == nil)
            await connection.close()
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }

    @Test("MySQL 8.0 isn’t Aurora: the reader gives nil without an error and the connection goes on: catches plain MySQL failing to connect")
    func mysql80() async throws {
        try await Self.readsNothing(on: .mysql80)
    }

    @Test("MySQL 8.4 isn’t Aurora either: catches 8.4’s error for an unknown variable read as a failure", .enabled(if: MySQLLive.is84Available))
    func mysql84() async throws {
        try await Self.readsNothing(on: .mysql84)
    }
}

/// The Aurora workflow against the Aurora stand-in in front of the MySQL 8.0 server: listing clusters through the fake
/// RDS API, reading the managed master secret through the fake Secrets Manager, and signing in with an IAM token and
/// with the secret, then reading the instance and topology the stand-in plays. Run through `live-run.sh mysql80`.
@Suite("Live: MySQL Aurora stand-in", .enabled(if: MySQLLive.isStandInAvailable), .timeLimit(.minutes(5)))
struct LiveAuroraStandInTests {
    /// Runs `body` with the stand-in started in this process, playing `clusters`, and the test hooks pointing at it;
    /// stops it afterwards.
    static func withStandIn(clusters: [AuroraStandInConfiguration.Cluster] = [.puggleDBTest],
                            _ body: (AuroraStandInConfiguration, AuroraStandInEndpoints) async throws -> Void) async throws {
        let configuration = try #require(MySQLLive.standInConfiguration(clusters: clusters))
        let standIn = AuroraStandIn(configuration: configuration)
        let endpoints = try await standIn.start()
        do {
            try await AWSTestHooks.withOverrides(aws: endpoints.awsEndpoint, hosts: endpoints.hostOverrides) {
                try await body(configuration, endpoints)
            }
        } catch {
            await standIn.stop()
            throw error
        }
        await standIn.stop()
    }

    @Test("Choose Cluster lists the stand-in’s clusters (the 8.4 one too, with MySQL 8.4 running) with their instances, custom endpoint, secret and serverless range: catches a real reply misread")
    func listsClusters() async throws {
        let clusters: [AuroraStandInConfiguration.Cluster] = MySQLLive.is84Available ? [.puggleDBTest, .puggleDBTest84] : [.puggleDBTest]
        try await Self.withStandIn(clusters: clusters) { configuration, endpoints in
            let clusters = try await AuroraClusterDirectory().clusters(region: configuration.region, credentials: endpoints.credentials)
            let cluster = try #require(clusters.first { $0.identifier == AuroraStandInConfiguration.Cluster.puggleDBTest.identifier })
            let expected = AuroraStandInConfiguration.Cluster.puggleDBTest
            #expect(cluster.endpoint == configuration.writerEndpoint(of: expected) && cluster.readerEndpoint == configuration.readerEndpoint(of: expected))
            #expect(cluster.engine == "aurora-mysql" && cluster.engineVersion == expected.engineVersion && cluster.resourceID == expected.resourceID)
            #expect(cluster.masterUserSecretARN == expected.managedSecretARN && cluster.iamAuthenticationEnabled && cluster.serverless == expected.serverless)
            #expect(cluster.writerInstanceID == "puggledb-test-instance-1" && cluster.members.map(\.promotionTier) == [0, 15])
            #expect(cluster.instances.map(\.id) == ["puggledb-test-instance-1", "puggledb-test-instance-2"])
            #expect(cluster.instances.allSatisfy { $0.endpoint.map(configuration.endpointNames.contains) == true })
            #expect(cluster.customEndpoints.map(\.name) == ["puggledb-analytics"] && cluster.customEndpoints.first?.isReaderOnly == true)
            let one = try await AuroraClusterDirectory().cluster(cluster.identifier, region: configuration.region, credentials: endpoints.credentials)
            #expect(one == cluster)
            guard MySQLLive.is84Available else { return }
            let expected84 = AuroraStandInConfiguration.Cluster.puggleDBTest84
            let cluster84 = try #require(clusters.first { $0.identifier == expected84.identifier })
            #expect(cluster84.endpoint == configuration.writerEndpoint(of: expected84) && cluster84.engineVersion == expected84.engineVersion)
            #expect(cluster84.writerInstanceID == "puggledb-test-84-instance-1" && cluster84.instances.map(\.id) == ["puggledb-test-84-instance-1", "puggledb-test-84-instance-2"])
            #expect(cluster84.serverless == nil && cluster84.iamAuthenticationEnabled)
        }
    }

    @Test("The managed master secret reads as the master user’s name and password: catches the fake Secrets Manager’s reply misread")
    func readsManagedSecret() async throws {
        try await Self.withStandIn { configuration, endpoints in
            let arn = try #require(AuroraStandInConfiguration.Cluster.puggleDBTest.managedSecretARN)
            let secret = try await AWSSecretsManager().secret(arn, region: configuration.region, credentials: endpoints.credentials)
            #expect(secret.username == configuration.backend.adminUser && secret.password == configuration.backend.adminPassword)
        }
    }

    @Test("An IAM token signs in to the writer endpoint, which reads as the writer with both instances: catches a token or topology the stand-in refuses")
    func signsInWithIAM() async throws {
        try await Self.withStandIn { configuration, endpoints in
            let writer = configuration.writerEndpoint(of: .puggleDBTest)
            let profile = MySQLLive.auroraProfile(host: writer, authentication: .awsIAM(user: "jane_iam"), caPEM: endpoints.caPEM, configuration: configuration)
            let session = try await MySQLConnector(appVersion: "test").connect(profile, secrets: MySQLLive.standInSecrets(configuration))
            do {
                let connection = try await session.openConnection(database: nil)
                let info = try #require(try await AuroraTopologyReader().info(on: connection))
                #expect(info.auroraVersion == "3.10.2" && info.majorLine == 3 && info.serverID == "puggledb-test-instance-1" && info.isWriter)
                #expect(info.topology.map(\.serverID) == ["puggledb-test-instance-1", "puggledb-test-instance-2"] && info.writer?.isWriter == true)
                #expect(await session.aurora?.serverID == "puggledb-test-instance-1")
                await connection.close()
            } catch {
                await session.disconnect()
                throw error
            }
            await session.disconnect()
        }
    }

    @Test("The managed secret signs in to the reader endpoint, which reads as a reader: catches a reader taken for the writer")
    func signsInWithSecret() async throws {
        try await Self.withStandIn { configuration, endpoints in
            let arn = try #require(AuroraStandInConfiguration.Cluster.puggleDBTest.managedSecretARN)
            let reader = configuration.readerEndpoint(of: .puggleDBTest)
            let profile = MySQLLive.auroraProfile(host: reader, authentication: .secretsManager(secretID: arn), caPEM: endpoints.caPEM,
                                                  configuration: configuration)
            let session = try await MySQLConnector(appVersion: "test").connect(profile, secrets: MySQLLive.standInSecrets(configuration))
            do {
                let connection = try await session.openConnection(database: nil)
                let info = try #require(try await AuroraTopologyReader().info(on: connection))
                #expect(!info.isWriter && info.serverID == "puggledb-test-instance-2" && info.writer?.serverID == "puggledb-test-instance-1")
                await connection.close()
            } catch {
                await session.disconnect()
                throw error
            }
            await session.disconnect()
        }
    }
}
