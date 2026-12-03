import AuroraStandIn
import Foundation
import Testing
@testable import AuroraStandIn
@testable import PuggleDBKit

/// The Amazon Aurora workflow end to end: the Kit’s MySQL client and AWS layer against the stand-in in front of the live
/// MySQL servers, reaching the fake endpoint names through the host map. They need the MySQL 8.0 server set up like
/// Aurora (`PUGGLEDB_LIVE_MYSQL80`, see `MySQLLive`), and the 8.4 one for the 8.4 cluster.
@Suite("Live: MySQL Aurora stand-in end to end", .enabled(if: MySQLLive.isStandInAvailable), .inTurns, .timeLimit(.minutes(5)))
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

    @Test("Each connection knows the instance it reached, the writer’s and the reader’s telling apart though one server stands behind both, and a statement through the reader endpoint is stopped there: catches a stop sent to another instance of the cluster, or none sent")
    func stopsOnTheInstanceReached() async throws {
        try await Self.withStandIn { harness in
            let writer = try await Self.connect(harness, host: harness.configuration.writerEndpoint(of: Self.test), authentication: .password(user: MySQLLive.user))
            let reader = try await Self.connect(harness, host: harness.configuration.readerEndpoint(of: Self.test), authentication: .password(user: MySQLLive.user))
            do {
                let onWriter = try await writer.openConnection(database: "") as! MySQLClientConnection
                let onReader = try await reader.openConnection(database: "") as! MySQLClientConnection
                #expect(onWriter.server.value?.hasSuffix(" puggledb-test-instance-1") == true, "\(onWriter.server.value ?? "unknown")")
                #expect(onReader.server.value?.hasSuffix(" puggledb-test-instance-2") == true, "\(onReader.server.value ?? "unknown")")
                let started = ContinuousClock.now
                let run = Task { try await onReader.execute("SELECT SLEEP(30)") }
                try await Task.sleep(for: .milliseconds(500))
                await onReader.cancel()
                await #expect(throws: CancellationError.self) { _ = try await run.value }
                #expect(started.duration(to: .now) < .seconds(10))
                #expect(try await onReader.query("SELECT 40 + 2").rows == [["42"]])
            } catch {
                await writer.disconnect()
                await reader.disconnect()
                throw error
            }
            await writer.disconnect()
            await reader.disconnect()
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

    @Test("The managed secret, read from the fake Secrets Manager, signs in through the reader endpoint, which reads as a reader and refuses writes: catches a secret or a role misread")
    func secretThroughReader() async throws {
        try await MySQLLive.withScratchDatabase("standin_e2e_reader") { direct, database in
            _ = try await direct.execute("CREATE TABLE pugs (id INT PRIMARY KEY)", in: database)
            try await Self.withStandIn { harness in
                let arn = try #require(Self.test.managedSecretARN)
                let session = try await Self.connect(harness, host: harness.configuration.readerEndpoint(of: Self.test),
                                                     authentication: .secretsManager(secretID: arn))
                do {
                    let aurora = try #require(await session.aurora)
                    #expect(!aurora.isWriter && aurora.serverID == "puggledb-test-instance-2" && aurora.writer?.serverID == "puggledb-test-instance-1")
                    await #expect { try await session.execute("INSERT INTO pugs VALUES (1)", in: database) } throws: { error in
                        Self.isReadOnly(error)
                    }
                } catch {
                    await session.disconnect()
                    throw error
                }
                await session.disconnect()
                #expect(harness.standIn.recordedEvents.contains(.awsRequest(service: "secretsmanager", action: "GetSecretValue", status: 200)))
            }
        }
    }

    /// Whether an error is the read-only refusal Aurora’s readers give (1290), as the client reports it.
    static func isReadOnly(_ error: any Error) -> Bool {
        if let statement = error as? RelationalStatementError { return statement.serverMessage.number == 1290 }
        if let server = error as? MySQLServerError { return server.code == 1290 }
        return AuroraFailover.isReadOnlyAfterFailover(error)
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

    @Test("After a failover the client’s connection is lost, connections reach the old writer as a reader for a while, then the new writer: catches failover handling")
    func failoverAndReconnect() async throws {
        try await MySQLLive.withScratchDatabase("standin_e2e_failover") { direct, database in
            _ = try await direct.execute("CREATE TABLE pugs (id INT PRIMARY KEY)", in: database)
            try await Self.withStandIn({ $0.staleWriterSeconds = 3 }) { harness in
                let writer = harness.configuration.writerEndpoint(of: Self.test)
                let session = try await Self.connect(harness, host: writer, authentication: .password(user: MySQLLive.user))
                let connection = try await session.openConnection(database: database)
                _ = try await connection.execute("INSERT INTO pugs VALUES (1)", parameters: [], options: RelationalExecuteOptions())
                let failedOver = Date()
                _ = try await AuroraClusterDirectory().failover(cluster: Self.test.identifier, to: nil, region: harness.configuration.region,
                                                                credentials: harness.endpoints.credentials)
                do {
                    _ = try await connection.execute("INSERT INTO pugs VALUES (2)", parameters: [], options: RelationalExecuteOptions())
                    Issue.record("The connection outlived the failover.")
                } catch {
                    #expect(AuroraFailover.isLostConnection(error), "\(error)")
                    #expect(AuroraFailover.shouldReconnect(after: error, expectingWriter: true))
                }
                await connection.close()
                await session.disconnect()
                try await Task.sleep(for: .seconds(1.2))
                // Within the stale writer’s seconds, every connection to the writer endpoint reaches the old writer.
                let stale = try await Self.connect(harness, host: writer, authentication: .password(user: MySQLLive.user))
                #expect(await stale.aurora?.serverID == "puggledb-test-instance-1" && stale.server.innoDBReadOnly)
                await #expect { try await stale.execute("INSERT INTO pugs VALUES (3)", in: database) } throws: { error in
                    Self.isReadOnly(error) && AuroraFailover.shouldReconnect(after: error, expectingWriter: true)
                }
                await stale.disconnect()
                try await Task.sleep(for: .seconds(max(0, 4.2 - Date().timeIntervalSince(failedOver))))
                let fresh = try await Self.connect(harness, host: writer, authentication: .password(user: MySQLLive.user))
                #expect(await fresh.aurora?.serverID == "puggledb-test-instance-2" && !fresh.server.innoDBReadOnly)
                _ = try await fresh.execute("INSERT INTO pugs VALUES (4)", in: database)
                #expect(try await fresh.query("SELECT COUNT(*) FROM pugs", in: database).rows == [["2"]])
                await fresh.disconnect()
            }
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
                if MySQLLive.isAvailable(.mysql84) { #expect(session.server.version.minor == 4) }
                await session.disconnect()
            }
            let iam = try await Self.connect(harness, host: writer, authentication: .awsIAM(user: "jane_iam"))
            #expect(try await iam.query("SELECT CURRENT_USER()", in: "").rows == [["\(MySQLLive.iamUser ?? "")@%"]])
            await iam.disconnect()
        }
    }
}
