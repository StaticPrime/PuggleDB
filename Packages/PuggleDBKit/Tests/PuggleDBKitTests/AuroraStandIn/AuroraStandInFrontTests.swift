import AuroraStandIn
import Foundation
import Testing
@testable import AuroraStandIn
@testable import PuggleDBKit

/// The stand-in’s endpoints in front of a scripted MySQL server: greetings, TLS, sign-in as Aurora does it, statements
/// rewritten on their way, readers, failovers and pauses. The scripted server answers a SELECT with the statement it
/// received, so each test sees what the stand-in passed on.
@Suite("Aurora stand-in front", .timeLimit(.minutes(1)))
struct AuroraStandInFrontTests {
    static let test = AuroraStandInConfiguration.Cluster.puggleDBTest
    static let test84 = AuroraStandInConfiguration.Cluster.puggleDBTest84

    @Test("The master user signs in to the writer endpoint over TLS and Aurora’s variables answer as the writer: catches a front that doesn’t play Aurora")
    func masterUserOnWriter() async throws {
        try await StandInHarness.with { harness in
            let writer = harness.configuration.writerEndpoint(of: Self.test)
            let client = try await harness.signedIn(writer)
            #expect(client.usesTLS && client.greeting.serverVersion == "8.0.42" && client.greeting.connectionID >= 1000)
            #expect(client.greeting.authPlugin == StandInAuthPlugin.nativePassword && !client.greeting.capabilities.contains(.compress))
            let answer = try await client.query("SELECT @@aurora_version, @@aurora_server_id, @@innodb_read_only").first?.scalar
            #expect(answer == "SELECT '3.10.2' AS `@@aurora_version`, 'puggledb-test-instance-1' AS `@@aurora_server_id`, 0 AS `@@innodb_read_only`")
            #expect(harness.backend?.signIns.last == StandInScriptedBackend.SignIn(user: "admin", database: nil, usedTLS: true))
            await client.quit()
            let events = harness.standIn.recordedEvents
            #expect(events.contains(.connected(endpoint: writer, instance: "puggledb-test-instance-1")))
            #expect(events.contains(.signedIn(endpoint: writer, user: "admin", usedIAM: false)))
        }
    }

    @Test("Every endpoint’s TLS shows a certificate for its own name, and each reaches its instance: catches an endpoint a verifying client can’t reach")
    func everyEndpoint() async throws {
        try await StandInHarness.with(clusters: [Self.test, Self.test84]) { harness in
            #expect(Set(harness.endpoints.hostMap.keys) == Set(harness.configuration.endpointNames))
            let expected: [String: String] = [
                harness.configuration.writerEndpoint(of: Self.test): "puggledb-test-instance-1",
                harness.configuration.readerEndpoint(of: Self.test): "puggledb-test-instance-2",
                "puggledb-analytics.cluster-custom-c0ffee123abc.us-east-1.rds.amazonaws.com": "puggledb-test-instance-2",
                "puggledb-test-instance-1.c0ffee123abc.us-east-1.rds.amazonaws.com": "puggledb-test-instance-1",
                "puggledb-test-instance-2.c0ffee123abc.us-east-1.rds.amazonaws.com": "puggledb-test-instance-2",
                harness.configuration.writerEndpoint(of: Self.test84): "puggledb-test-84-instance-1",
                harness.configuration.readerEndpoint(of: Self.test84): "puggledb-test-84-instance-2",
                "puggledb-test-84-instance-1.c0ffee123abc.us-east-1.rds.amazonaws.com": "puggledb-test-84-instance-1",
                "puggledb-test-84-instance-2.c0ffee123abc.us-east-1.rds.amazonaws.com": "puggledb-test-84-instance-2",
            ]
            #expect(expected.count == 9)
            for (endpoint, instance) in expected {
                let client = try await harness.signedIn(endpoint)
                let answer = try await client.query("SELECT @@aurora_server_id").first?.scalar
                #expect(answer == "SELECT '\(instance)' AS `@@aurora_server_id`", "\(endpoint)")
                await client.quit()
            }
        }
    }

    @Test("Version 3 takes a plain connection, and the 8.4 line refuses one with 3159 as require_secure_transport does: catches TLS rules Aurora enforces")
    func secureTransport() async throws {
        try await StandInHarness.with(clusters: [Self.test, Self.test84]) { harness in
            let plain = try await harness.signedIn(harness.configuration.writerEndpoint(of: Self.test), tls: false)
            #expect(!plain.usesTLS)
            await plain.quit()
            let writer84 = harness.configuration.writerEndpoint(of: Self.test84)
            let refused = try await harness.client(writer84, tls: false)
            let outcome = try await refused.signIn(.init(user: "admin", password: "admin-pw"))
            #expect(outcome.error?.code == 3159)
            refused.close()
            #expect(await harness.waitFor { if case .signInRefused(writer84, "admin", let reason) = $0 { reason.contains("TLS") } else { false } })
        }
    }

    @Test("A wrong password is refused with 1045 as Aurora refuses it: catches a stand-in that lets anyone in")
    func wrongPassword() async throws {
        try await StandInHarness.with { harness in
            let writer = harness.configuration.writerEndpoint(of: Self.test)
            // The stand-in’s own setup signed in when it started; the refused client mustn’t add a sign-in.
            let before = harness.backend?.signIns.count
            let client = try await harness.client(writer)
            let outcome = try await client.signIn(.init(user: "admin", password: "not-it"))
            #expect(outcome.error?.code == 1045 && outcome.error?.sqlState == "28000")
            client.close()
            #expect(harness.standIn.recordedEvents.contains(.signInRefused(endpoint: writer, user: "admin", reason: "the password is wrong")))
            #expect(harness.backend?.signIns.count == before)
        }
    }

    @Test("On the 8.4 line the master user signs in with caching_sha2_password, the full sign-in first and the fast one after: catches either path broken")
    func cachingSHA2() async throws {
        try await StandInHarness.with(clusters: [Self.test84]) { harness in
            let writer = harness.configuration.writerEndpoint(of: Self.test84)
            let first = try await harness.signedIn(writer, plugin: StandInAuthPlugin.cachingSHA2)
            #expect(first.signInTrace == [[0x01, 0x04]])
            await first.quit()
            let second = try await harness.signedIn(writer, plugin: StandInAuthPlugin.cachingSHA2)
            #expect(second.signInTrace == [[0x01, 0x03]])
            let answer = try await second.query("SELECT @@aurora_version").first?.scalar
            #expect(answer == "SELECT '8.4.12' AS `@@aurora_version`")
            await second.quit()
            // A client starting with the server’s default plug-in is switched to the master user’s.
            let switched = try await harness.signedIn(writer)
            #expect(switched.signInTrace.first.flatMap(StandInAuthSwitch.init(payload:))?.plugin == StandInAuthPlugin.cachingSHA2)
            await switched.quit()
            let wrong = try await harness.client(writer)
            #expect(try await wrong.signIn(.init(user: "admin", password: "nope", plugin: StandInAuthPlugin.cachingSHA2)).error?.code == 1045)
            wrong.close()
        }
    }

    @Test("An IAM user signs in with a token for the endpoint, by mysql_clear_password, and goes on as the backend’s IAM account: catches IAM sign-in Aurora takes being refused")
    func iamSignIn() async throws {
        try await StandInHarness.with { harness in
            let writer = harness.configuration.writerEndpoint(of: Self.test)
            let client = try await harness.client(writer)
            try await client.signInOrThrow(.init(user: "jane_iam", password: harness.token(for: writer)))
            #expect(client.signInTrace.first.flatMap(StandInAuthSwitch.init(payload:))?.plugin == StandInAuthPlugin.clearPassword)
            #expect(harness.backend?.signIns.last?.user == "puggledb_iam")
            #expect(harness.standIn.recordedEvents.contains(.signedIn(endpoint: writer, user: "jane_iam", usedIAM: true)))
            await client.quit()
            // A client that sends the token in clear text from the start isn’t asked again.
            let direct = try await harness.client(writer)
            try await direct.signInOrThrow(.init(user: "jane_iam", password: harness.token(for: writer), plugin: StandInAuthPlugin.clearPassword))
            #expect(direct.signInTrace.isEmpty)
            await direct.quit()
        }
    }

    @Test("IAM tokens for the local address, another endpoint, another user or old ones, and IAM without TLS, are refused with 1045: catches tokens the stand-in doesn’t check")
    func iamRefusals() async throws {
        try await StandInHarness.with { harness in
            let writer = harness.configuration.writerEndpoint(of: Self.test)
            let port = try #require(harness.endpoints.hostMap[writer])
            let reader = harness.configuration.readerEndpoint(of: Self.test)
            let cases: [(String, String)] = [
                (harness.token(for: "127.0.0.1", port: port), "127.0.0.1:\(port)"),
                (harness.token(for: reader), reader),
                (harness.token(for: writer, user: "someone_else"), "someone_else"),
                (harness.token(for: writer, date: Date().addingTimeInterval(-1000)), "expired"),
            ]
            for (token, words) in cases {
                let client = try await harness.client(writer)
                #expect(try await client.signIn(.init(user: "jane_iam", password: token)).error?.code == 1045)
                client.close()
                #expect(await harness.waitFor { if case .signInRefused(writer, "jane_iam", let reason) = $0 { reason.contains(words) } else { false } }, "\(words)")
            }
            let plain = try await harness.client(writer, tls: false)
            var request = StandInMySQLClient.SignIn(user: "jane_iam", password: harness.token(for: writer))
            request.allowsClearTextWithoutTLS = true
            #expect(try await plain.signIn(request).error?.code == 1045)
            plain.close()
            #expect(await harness.waitFor { if case .signInRefused(writer, "jane_iam", let reason) = $0 { reason.contains("needs TLS") } else { false } })
        }
    }

    @Test("Anyone else signs in to the backend as themselves, whatever plug-in their account has: catches test accounts that can’t use the stand-in")
    func othersSignInAsThemselves() async throws {
        try await StandInHarness.with(backend: { settings in
            settings.accounts["puggledb_t_native"] = .init(password: "native-pw", plugin: StandInAuthPlugin.nativePassword)
            settings.accounts["puggledb_t_sha2"] = .init(password: "sha2-pw", plugin: StandInAuthPlugin.cachingSHA2)
        }) { harness in
            let writer = harness.configuration.writerEndpoint(of: Self.test)
            let native = try await harness.signedIn(writer, user: "puggledb_t_native", password: "native-pw", database: "pugshop")
            #expect(harness.backend?.signIns.last == StandInScriptedBackend.SignIn(user: "puggledb_t_native", database: "pugshop", usedTLS: true))
            #expect(try await native.query("SELECT @@aurora_version").first?.scalar == "SELECT '3.10.2' AS `@@aurora_version`")
            await native.quit()
            let sha2 = try await harness.signedIn(writer, user: "puggledb_t_sha2", password: "sha2-pw")
            #expect(harness.backend?.signIns.last?.user == "puggledb_t_sha2")
            await sha2.quit()
            let wrong = try await harness.client(writer)
            #expect(try await wrong.signIn(.init(user: "puggledb_t_native", password: "nope")).error?.code == 1045)
            wrong.close()
        }
    }

    @Test("Readers are read-only, report writes with Aurora’s 1290 and stay read-only after a reset: catches a reader that takes writes")
    func readers() async throws {
        try await StandInHarness.with { harness in
            let reader = harness.configuration.readerEndpoint(of: Self.test)
            let client = try await harness.signedIn(reader)
            #expect(try await client.query("SELECT @@innodb_read_only").first?.scalar == "SELECT 1 AS `@@innodb_read_only`")
            await #expect { try await client.query("INSERT INTO t VALUES (1)") } throws: { error in
                (error as? StandInServerError) == StandInServerError.readOnly
            }
            try await client.resetConnection()
            await #expect { try await client.query("UPDATE t SET a = 2") } throws: { error in (error as? StandInServerError)?.code == 1290 }
            #expect(try await client.query("SET SESSION transaction_read_only = 0").first?.columns.isEmpty == true)
            #expect(harness.backend?.statements.last == "SET SESSION transaction_read_only = ON")
            #expect(harness.backend?.statements.filter { $0 == "SET SESSION transaction_read_only = ON" }.count == 3)
            await client.quit()
            let writer = try await harness.signedIn(harness.configuration.writerEndpoint(of: Self.test))
            #expect(try await writer.query("INSERT INTO t VALUES (1)").first?.columns.isEmpty == true)
            await writer.quit()
        }
    }

    @Test("Prepared statements are rewritten too, and COM_CHANGE_USER is refused with a sentence: catches prepared topology reads reaching MySQL as they are")
    func preparedStatementsAndChangeUser() async throws {
        try await StandInHarness.with { harness in
            let client = try await harness.signedIn(harness.configuration.writerEndpoint(of: Self.test))
            let prepared = try await client.prepare("SELECT @@aurora_server_id FROM information_schema.replica_host_status")
            #expect(prepared.columns.count == 1)
            let schema = try #require(harness.standIn.backendSchema(of: "puggledb-test"))
            #expect(harness.backend?.statements.last == "SELECT 'puggledb-test-instance-1' AS `@@aurora_server_id` FROM `\(schema)`.`replica_host_status`")
            await #expect { try await client.simpleCommand(StandInCommand.changeUser, Array("someone\0".utf8)) } throws: { error in
                (error as? StandInServerError)?.code == 1047
            }
            try await client.ping()
            await client.quit()
        }
    }

    @Test("A failover drops the cluster’s connections, refuses new ones for its window, then the writer endpoint reaches the old writer for a while: catches clients never tested against a failover")
    func failover() async throws {
        // The stand-in's time moves only when the test moves it, so each connection falls in the window it's meant for
        // however long a busy Mac takes to sign in.
        let clock = StandInTestClock()
        try await StandInHarness.with({ configuration in
            configuration.failoverRefusalSeconds = 3
            configuration.staleWriterSeconds = 2
        }, clock: clock) { harness in
            let writer = harness.configuration.writerEndpoint(of: Self.test)
            let before = try await harness.signedIn(writer)
            await harness.standIn.failover(cluster: "puggledb-test", to: nil)
            #expect(harness.standIn.writer(of: "puggledb-test") == "puggledb-test-instance-2")
            await #expect(throws: (any Error).self) { try await before.query("SELECT 1") }
            before.close()
            await #expect(throws: (any Error).self) { try await harness.signedIn(writer) }
            #expect(await harness.waitFor { $0 == .refused(endpoint: writer, reason: "the cluster is failing over") })
            // 3.1 seconds on: past the refusals, while the writer endpoint still reaches the old writer.
            clock.advance(by: 3.1)
            for _ in 0..<2 {
                let stale = try await harness.signedIn(writer)
                #expect(try await stale.query("SELECT @@aurora_server_id, @@innodb_read_only").first?.scalar
                    == "SELECT 'puggledb-test-instance-1' AS `@@aurora_server_id`, 1 AS `@@innodb_read_only`")
                await stale.quit()
            }
            // 5.1 seconds on: past the stale writer's two seconds.
            clock.advance(by: 2)
            let fresh = try await harness.signedIn(writer)
            #expect(try await fresh.query("SELECT @@aurora_server_id, @@innodb_read_only").first?.scalar
                == "SELECT 'puggledb-test-instance-2' AS `@@aurora_server_id`, 0 AS `@@innodb_read_only`")
            await fresh.quit()
            #expect(harness.standIn.recordedEvents.contains(.failedOver(cluster: "puggledb-test", newWriter: "puggledb-test-instance-2")))
        }
    }

    @Test("An idle serverless cluster pauses, the next connection waits for the wake before its greeting, and a pause can be forced: catches wake-ups clients never see")
    func pauseAndWake() async throws {
        var cluster = Self.test
        cluster.serverless = AuroraServerlessScaling(minCapacity: 0, maxCapacity: 2, secondsUntilAutoPause: 1)
        try await StandInHarness.with(clusters: [cluster, Self.test84]) { harness in
            #expect(await harness.waitFor(seconds: 4) { $0 == .paused(cluster: "puggledb-test") })
            #expect(harness.standIn.isPaused("puggledb-test"))
            let started = Date()
            let client = try await harness.signedIn(harness.configuration.writerEndpoint(of: cluster))
            #expect(Date().timeIntervalSince(started) >= 0.45)
            #expect(harness.standIn.recordedEvents.contains(.resumed(cluster: "puggledb-test")) && !harness.standIn.isPaused("puggledb-test"))
            await harness.standIn.pause(cluster: "puggledb-test")
            #expect(harness.standIn.isPaused("puggledb-test"))
            try await client.ping()
            await client.quit()
            await harness.standIn.pause(cluster: "puggledb-test-84")
            #expect(!harness.standIn.isPaused("puggledb-test-84") && !harness.standIn.recordedEvents.contains(.paused(cluster: "puggledb-test-84")))
        }
    }

    @Test("A MySQL server that can’t be reached gives clients an error in place of the greeting, with a sentence: catches a connection that hangs")
    func unreachableBackend() async throws {
        let gone = try await StandInScriptedBackend.start()
        let backend = gone.backend
        gone.stop()
        let configuration = AuroraStandInConfiguration(backend: backend, identity: .init(pkcs12Path: try AuroraStandInTestIdentity.file()))
        try await StandInHarness.run(configuration: configuration) { harness in
            await #expect { try await harness.client(harness.configuration.writerEndpoint(of: Self.test)) } throws: { error in
                guard let error = error as? StandInServerError else { return false }
                return error.code == 1105 && error.message.contains("couldn’t")
            }
        }
    }

    @Test("Query attributes ahead of a statement are skipped and kept when it’s rewritten: catches a COM_QUERY with attributes passed on broken")
    func queryAttributes() throws {
        var writer = StandInWriter()
        writer.byte(StandInCommand.query)
        writer.lengthEncodedInteger(2)
        writer.lengthEncodedInteger(1)
        writer.byte(0b0000_0010)
        writer.byte(1)
        writer.byte(253)
        writer.byte(0)
        writer.lengthEncodedString("trace_id")
        writer.byte(8)
        writer.byte(0)
        writer.lengthEncodedString("unused")
        writer.lengthEncodedString("abc-123")
        let head = writer.bytes
        let payload = head + Array("SELECT @@aurora_version".utf8)
        #expect(try StandInFrontSession.queryTextOffset(payload) == head.count)
        let rewriter = AuroraQueryRewriter(.init(auroraVersion: "3.10.2", serverID: "x", isReader: false, schema: "s"))
        #expect(StandInFrontSession.rewriteQuery(payload, rewriter: rewriter, attributes: true) == head + Array("SELECT '3.10.2' AS `@@aurora_version`".utf8))
        #expect(StandInFrontSession.rewriteQuery([StandInCommand.query] + Array("SELECT 1".utf8), rewriter: rewriter, attributes: false) == nil)
    }
}
