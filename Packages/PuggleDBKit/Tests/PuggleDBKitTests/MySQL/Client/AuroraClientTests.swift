import Foundation
import Testing
import os
@testable import PuggleDBKit

@Suite("Aurora client", .timeLimit(.minutes(1)))
struct AuroraClientTests {
    private static let host = MySQLClientTestSupport.clusterHost
    private static let keys = MySQLClientTestSupport.keys

    /// An Aurora profile for the fake cluster endpoint, which the test map sends to `server`.
    private static func profile(_ server: ScriptedMySQLServer, authentication: MySQLAuthentication, host: String = host) -> MySQLProfile {
        var profile = MySQLProfile(name: "Aurora", kind: .auroraMySQL, host: host, authentication: authentication, tlsMode: .required)
        profile.aws = MySQLAWSSettings(region: "us-east-1", credentials: .accessKey(accessKeyID: keys.accessKeyID), endpoint: .writer)
        profile.connectTimeoutSeconds = 30
        return profile
    }

    private static var awsSecrets: ConnectionSecrets { ConnectionSecrets(awsSecretAccessKey: keys.secretAccessKey) }

    @Test("An IAM sign-in sends a token signed for the endpoint’s name in lower case and port 3306, never the address it’s mapped to, with mysql_clear_password over TLS: catches a token AWS would refuse or one sent in clear")
    func iamSignIn() async throws {
        let tokens = OSAllocatedUnfairLock<[String]>(initialState: [])
        let server = try await ScriptedMySQLServer.start { settings in
            settings.offersTLS = true
            settings.auroraVersion = "3.10.2"
            settings.accounts = [.iam(user: "jane_iam", host: Self.host, port: 3306, credentials: Self.keys, tokens: tokens)]
        }
        defer { server.stop() }
        try await AWSTestHooks.withOverrides(hosts: [Self.host: ("127.0.0.1", Int(server.port))]) {
            let steps = MySQLStepRecorder()
            let result = try await MySQLConnector(appVersion: "9.9.9").test(
                Self.profile(server, authentication: .awsIAM(user: "jane_iam"), host: Self.host.uppercased()), secrets: Self.awsSecrets,
                progress: steps.progress)
            #expect(result.serverDescription == "Amazon Aurora MySQL 3.10.2 (MySQL 8.0.42)")
            #expect(steps.last(.awsCredentials)?.outcome == .succeeded)
            #expect(steps.last(.iamToken)?.outcome == .succeeded)
            #expect(steps.last(.awsSecret)?.outcome == .skipped)
            #expect(server.events.contains(.authSwitch(plugin: "mysql_clear_password")))
            let token = try #require(tokens.withLock { $0.first })
            #expect(token.hasPrefix(Self.host + ":3306/?Action=connect&DBUser=jane_iam&"))
            #expect(!token.contains("127.0.0.1"))
        }
    }

    @Test("A refused IAM token is made again once before the error shows: catches one passing refusal failing the connect")
    func iamRetriesWithFreshToken() async throws {
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let server = try await ScriptedMySQLServer.start { settings in
            settings.offersTLS = true
            settings.accounts = [ScriptedMySQLServer.Account(user: "jane_iam", password: "", plugin: .clearPassword, verify: { token in
                let attempt = attempts.withLock { value -> Int in
                    value += 1
                    return value
                }
                return attempt > 1 && ScriptedMySQLServer.checkIAMToken(token, host: Self.host, port: 3306, user: "jane_iam", region: "us-east-1",
                                                                        credentials: Self.keys)
            })]
        }
        defer { server.stop() }
        try await AWSTestHooks.withOverrides(hosts: [Self.host: ("127.0.0.1", Int(server.port))]) {
            let session = try await MySQLConnector(appVersion: "9.9.9").connect(Self.profile(server, authentication: .awsIAM(user: "jane_iam")),
                                                                                 secrets: Self.awsSecrets)
            #expect(attempts.withLock { $0 } == 2)
            await session.disconnect()
        }
    }

    @Test("A connection to an unmapped AWS name is refused while test names are mapped, before anything is sent: catches a test that could reach AWS")
    func unmappedAWSNamesAreRefused() async throws {
        try await AWSTestHooks.withOverrides(hosts: [:]) {
            var profile = MySQLProfile(kind: .auroraMySQL, host: "other.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com", authentication: .password(user: "admin"))
            profile.connectTimeoutSeconds = 5
            await #expect {
                _ = try await MySQLConnector(appVersion: "9.9.9").connect(profile, secrets: ConnectionSecrets(password: "x"))
            } throws: { error in
                guard case .configuration(let message) = error as? DatabaseError else { return false }
                return message.contains("never to AWS itself")
            }
        }
    }

    @Test("A secret’s user name and password sign in, read once per session, and Test Connection reports reading it: catches a secret ignored or read for every connection")
    func secretsManager() async throws {
        let server = try await ScriptedMySQLServer.start { $0.offersTLS = true }
        defer { server.stop() }
        let reads = OSAllocatedUnfairLock<[String]>(initialState: [])
        var connector = MySQLConnector(appVersion: "9.9.9")
        connector.readSecret = { id, region, _ in
            reads.withLock { $0.append(id + "@" + region) }
            return RDSSecret(username: "admin", password: ScriptedMySQLServer.password)
        }
        var profile = server.profile(tlsMode: .required)
        profile.authentication = .secretsManager(secretID: "rds!cluster-1234")
        profile.aws = MySQLAWSSettings(region: "us-east-1", credentials: .accessKey(accessKeyID: Self.keys.accessKeyID))
        let steps = MySQLStepRecorder()
        _ = try await connector.test(profile, secrets: Self.awsSecrets, progress: steps.progress)
        #expect(steps.last(.awsSecret)?.detail == "Read the account admin from the secret.")
        #expect(steps.last(.iamToken)?.outcome == .skipped)
        let session = try await connector.connect(profile, secrets: Self.awsSecrets)
        #expect(session.user == "admin")
        let readsBefore = reads.withLock { $0.count }
        _ = try await session.openConnection(database: nil)
        #expect(reads.withLock { $0.count } == readsBefore, "new connections reuse the secret read at connect")
        #expect(reads.withLock { $0.first } == "rds!cluster-1234@us-east-1")
        await session.disconnect()
    }

    @Test("A secret refused at sign-in is read again once, as a rotation leaves it: catches a rotated secret failing every connection")
    func secretRotation() async throws {
        let server = try await ScriptedMySQLServer.start { $0.offersTLS = true }
        defer { server.stop() }
        let reads = OSAllocatedUnfairLock(initialState: 0)
        var connector = MySQLConnector(appVersion: "9.9.9")
        connector.readSecret = { _, _, _ in
            let read = reads.withLock { value -> Int in
                value += 1
                return value
            }
            return RDSSecret(username: "admin", password: read == 1 ? "before-rotation" : ScriptedMySQLServer.password)
        }
        var profile = server.profile(tlsMode: .required)
        profile.authentication = .secretsManager(secretID: "arn:aws:secretsmanager:us-east-1:123456789012:secret:db")
        profile.aws = MySQLAWSSettings(region: "us-east-1", credentials: .accessKey(accessKeyID: Self.keys.accessKeyID))
        let session = try await connector.connect(profile, secrets: Self.awsSecrets)
        #expect(reads.withLock { $0 } == 2)
        await session.disconnect()
    }

    @Test("AWS settings that can’t sign anything fail the AWS step with a sentence before connecting: catches a missing key reaching the server")
    func missingAWSKeys() async throws {
        let server = try await ScriptedMySQLServer.start()
        defer { server.stop() }
        var profile = server.profile(tlsMode: .required)
        profile.authentication = .secretsManager(secretID: "db")
        profile.aws = MySQLAWSSettings(region: "us-east-1", credentials: .accessKey(accessKeyID: "AKIAEXAMPLE"))
        let steps = MySQLStepRecorder()
        await #expect(throws: DatabaseError.self) {
            _ = try await MySQLConnector(appVersion: "9.9.9").test(profile, secrets: ConnectionSecrets(), progress: steps.progress)
        }
        #expect(steps.last(.awsCredentials)?.outcome == .failed)
        #expect(steps.last(.awsCredentials)?.detail.contains("secret access key") == true)
        profile.aws = nil
        await #expect {
            _ = try await MySQLConnector(appVersion: "9.9.9").connect(profile, secrets: ConnectionSecrets())
        } throws: { error in
            guard case .configuration(let message) = error as? DatabaseError else { return false }
            return message.contains("no AWS settings")
        }
        #expect(server.acceptedConnections == 0)
    }

    @Test("A greeting held while a paused serverless instance wakes is waited for, and the wait is reported: catches a wake-up cut off as a failure")
    func wakeUp() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.greetingDelay = MySQLClientTestSupport.wakingGreetingDelay
            settings.auroraVersion = "3.10.2"
        }
        defer { server.stop() }
        let recorder = MySQLProgressRecorder()
        var profile = server.profile()
        profile.kind = .auroraMySQL
        profile.connectTimeoutSeconds = MySQLClientTestSupport.wakingConnectTimeoutSeconds
        let session = try await MySQLConnector(appVersion: "9.9.9").connect(profile, secrets: server.secrets, progress: recorder.progress)
        #expect((recorder.longestWait ?? .zero) >= .seconds(3))
        #expect(recorder.all.last == .ready)
        #expect(MySQLConnectProgress.waitingForServer(elapsed: .seconds(4)).sentence == "Waking the database up (4 seconds so far)…")
        await session.disconnect()
    }

    @Test("A greeting held past the wake-up limit ends the connect with a sentence about waking: catches a connect that waits forever")
    func wakeUpLimit() async throws {
        let server = try await ScriptedMySQLServer.start { $0.greetingDelay = .seconds(20) }
        defer { server.stop() }
        var connector = MySQLConnector(appVersion: "9.9.9")
        connector.wakeUpLimit = .seconds(2)
        var profile = server.profile()
        profile.kind = .auroraMySQL
        profile.connectTimeoutSeconds = 2
        let started = ContinuousClock.now
        await #expect {
            _ = try await connector.connect(profile, secrets: server.secrets)
        } throws: { error in
            guard case .connection(let message) = error as? DatabaseError else { return false }
            return message.contains("didn’t greet PuggleDB within 2 seconds") && message.contains("serverless")
        }
        #expect(started.duration(to: .now) < .seconds(10))
    }

    @Test("A MySQL connection to an Amazon RDS host name waits only the connect timeout for a greeting, and says nothing of waking: catches a busy Amazon RDS for MySQL instance waited on for 90 seconds as a serverless one")
    func noWakeUpForAmazonRDS() async throws {
        // Held well past the connect timeout, so a busy Mac's late check of the timeout still comes before the greeting.
        let server = try await ScriptedMySQLServer.start { $0.greetingDelay = .seconds(20) }
        defer { server.stop() }
        let host = "shop.c0ffee123abc.eu-west-1.rds.amazonaws.com"
        try await AWSTestHooks.withOverrides(hosts: [host: ("127.0.0.1", Int(server.port))]) {
            var profile = server.profile()
            profile.host = host
            profile.connectTimeoutSeconds = 3
            let recorder = MySQLProgressRecorder()
            await #expect {
                _ = try await MySQLConnector(appVersion: "9.9.9").connect(profile, secrets: server.secrets, progress: recorder.progress)
            } throws: { error in
                guard case .connection(let message) = error as? DatabaseError else { return false }
                return message.contains("didn’t greet PuggleDB within 3 seconds") && !message.contains("serverless")
            }
            #expect(recorder.longestWait == nil)
        }
    }

    @Test("Losing the connections, as a failover does, drops the pool so the next use connects again: catches a session stuck on dead connections")
    func failoverByLostConnections() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.auroraVersion = "3.10.2"
            settings.respond = { _ in .text(["v"], [["1"]]) }
        }
        defer { server.stop() }
        let session = try await server.session { $0.kind = .auroraMySQL } as! MySQLClientSession
        #expect(session.server.isAurora)
        #expect(await session.aurora?.serverID == "puggledb-test-instance-1")
        #expect(await session.aurora?.isWriter == true)
        _ = try await session.query("SELECT 1", in: "")
        server.dropConnections()
        #expect(await MySQLClientTestSupport.eventually { session.failoverCount >= 1 })
        #expect(try await session.query("SELECT 1", in: "").rows == [["1"]])
        await session.disconnect()
    }

    @Test("A console the server ends for being idle (4031) is no failover’s sign, and another connection’s transaction commits: catches one idle console failing every transaction in the window")
    func idleConsoleEnded() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.auroraVersion = "3.10.2"
            settings.respond = { _ in .ok(affectedRows: 1) }
        }
        defer { server.stop() }
        let session = try await server.session { $0.kind = .auroraMySQL } as! MySQLClientSession
        let console = try await session.openConnection(database: nil)
        let consoleID = console.connectionID
        try await session.withConnection(to: "") { connection in
            _ = try await connection.execute("START TRANSACTION")
            _ = try await connection.execute("UPDATE t SET a = 1")
            server.end(connectionID: consoleID, with: ScriptedMySQLError(code: 4031, message: "The client was disconnected by the server because of inactivity."))
            #expect(await MySQLClientTestSupport.eventually { !(console as! MySQLClientConnection).isUsable })
            try await Task.sleep(for: .milliseconds(300))
            _ = try await connection.execute("COMMIT")
        }
        #expect(server.queries.contains("COMMIT"))
        #expect(session.failoverCount == 0)
        await session.disconnect()
    }

    @Test("After a failover’s sign a lent connection goes on with its transaction, which the server answers for itself, and is closed rather than lent again once it’s given back: catches a COMMIT refused on this Mac, or a connection to the old writer lent on")
    func lentConnectionAfterFailover() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.auroraVersion = "3.10.2"
            settings.respond = { _ in .ok(affectedRows: 1) }
        }
        defer { server.stop() }
        var connector = MySQLConnector(appVersion: "9.9.9")
        connector.poolSize = 1
        let session = try await server.session(connector: connector) { $0.kind = .auroraMySQL } as! MySQLClientSession
        let console = try await session.openConnection(database: nil)
        let consoleID = console.connectionID
        let lent = try await session.withConnection(to: "") { connection -> UInt32 in
            _ = try await connection.execute("START TRANSACTION")
            server.end(connectionID: consoleID, with: ScriptedMySQLError(code: 1053, sqlState: "08S01", message: "Server shutdown in progress"))
            #expect(await MySQLClientTestSupport.eventually { session.failoverCount == 1 })
            try await Task.sleep(for: .milliseconds(300))
            _ = try await connection.execute("COMMIT")
            return (connection as! MySQLClientConnection).connectionID
        }
        #expect(server.queries.contains("COMMIT"))
        let next = try await session.withConnection(to: "") { connection in (connection as! MySQLClientConnection).connectionID }
        #expect(next != lent)
        await session.disconnect()
    }

    @Test("A write refused as read-only on the writer’s endpoint is a failover’s sign, and on the reader’s it isn’t: catches pools kept on an old writer, or dropped for every reader")
    func failoverByReadOnlyWriter() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.auroraVersion = "3.10.2"
            settings.respond = { request in
                request.sql.hasPrefix("UPDATE")
                    ? .error(1290, "The MySQL server is running with the --read-only option so it cannot execute this statement")
                    : .text(["v"], [["1"]])
            }
        }
        defer { server.stop() }
        let writer = try await server.session { profile in
            profile.kind = .auroraMySQL
            profile.aws = MySQLAWSSettings(endpoint: .writer)
        } as! MySQLClientSession
        await #expect(throws: (any Error).self) { _ = try await writer.execute("UPDATE t SET a = 1", in: "") }
        #expect(await MySQLClientTestSupport.eventually { writer.failoverCount == 1 })
        await writer.disconnect()
        let reader = try await server.session { profile in
            profile.kind = .auroraMySQL
            profile.aws = MySQLAWSSettings(endpoint: .reader)
        } as! MySQLClientSession
        await #expect(throws: (any Error).self) { _ = try await reader.execute("UPDATE t SET a = 1", in: "") }
        try await Task.sleep(for: .milliseconds(200))
        #expect(reader.failoverCount == 0)
        await reader.disconnect()
    }
}
