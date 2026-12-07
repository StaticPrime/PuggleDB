import Foundation
import Testing
@testable import PuggleDBKit

/// The Redshift client against a local Redshift stand-in (`RedshiftScriptedServer`): each sign-in, refused sign-ins in
/// Redshift's words, Test Connection's steps, runs with their types, counts, notices and errors, cancelling and time
/// limits, the session's facts, pool, settings and databases, and connections to mapped test host names.
@Suite("Amazon Redshift client", .timeLimit(.minutes(1)))
struct RedshiftClientTests {
    static let password = "Puggle-Test-1"
    static let secrets = ConnectionSecrets(password: password)

    /// Waits until `condition` holds, for at most `limit`.
    static func until(_ condition: @Sendable () -> Bool, within limit: Duration = .seconds(10)) async throws {
        let deadline = ContinuousClock.now + limit
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting.")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Test Connection's steps by kind, as they ended.
    final class Steps: Sendable {
        private let recorded = LockedValue<[ConnectionTestStep]>([])

        func record(_ step: ConnectionTestStep) { recorded.withLock { $0.append(step) } }

        /// The kinds in the order they were first reported.
        var order: [ConnectionTestStep.Kind] {
            var seen: [ConnectionTestStep.Kind] = []
            for step in recorded.value where !seen.contains(step.kind) { seen.append(step.kind) }
            return seen
        }

        subscript(kind: ConnectionTestStep.Kind) -> ConnectionTestStep? { recorded.value.last { $0.kind == kind } }
    }

    static func session(_ server: RedshiftScriptedServer, _ profile: RedshiftProfile? = nil, secrets: ConnectionSecrets = secrets,
                        connector: RedshiftConnector = .scripted()) async throws -> RedshiftClientSession {
        try await connector.open(profile ?? server.profile(), secrets: secrets) as! RedshiftClientSession
    }

    /// The sentence an open fails with.
    static func failure(_ server: RedshiftScriptedServer, _ profile: RedshiftProfile, secrets: ConnectionSecrets = secrets,
                        connector: RedshiftConnector = .scripted()) async -> String {
        do {
            let session = try await connector.open(profile, secrets: secrets)
            await session.disconnect()
            return "connected"
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
    }

    // MARK: Signing in

    @Test("A password Redshift keeps as MD5 signs in, the startup names the user, database, PuggleDB, UTF-8, ISO dates and every float digit, and Test Connection reports each step in order")
    func md5() async throws {
        let server = try await RedshiftScriptedServer.start { $0.auth = .md5(password: Self.password) }
        defer { server.stop() }
        let steps = Steps()
        let result = try await RedshiftConnector.scripted().test(server.profile(), secrets: Self.secrets) { steps.record($0) }
        #expect(result.serverDescription == "Amazon Redshift 1.0.77467")
        #expect(result.tlsVersion == nil)
        #expect(result.databases == ["dev", "padb_harvest", "sales_share"])
        #expect(server.events.contains(.password("md5" + "29874d614265a76da57772b911eb8e16")))
        let startup = try #require(server.startups.first)
        #expect(startup == ["user": "puggle", "database": "dev", "application_name": "PuggleDB test", "client_encoding": "UTF8", "DateStyle": "ISO",
                            "extra_float_digits": "2"])
        #expect(steps.order == [.tunneling, .awsCredentials, .resolving, .awsSecret, .iamToken, .connecting, .authenticating, .discovering, .serverVersion,
                                .listingDatabases])
        #expect(steps[.connecting]?.detail == "Connected to 127.0.0.1:\(server.port) without TLS.")
        #expect(steps[.authenticating]?.detail == "Signed in as puggle with an MD5-hashed password.")
        #expect(steps[.serverVersion]?.detail == "Amazon Redshift 1.0.77467.")
        #expect(steps[.listingDatabases]?.detail == "Found 3 databases.")
        #expect(steps[.awsSecret]?.outcome == .skipped && steps[.iamToken]?.outcome == .skipped && steps[.discovering]?.outcome == .skipped)
        try await Self.until { server.openSessions == 0 }
    }

    @Test("A password kept as sha256|… signs in with the SHA-256 digest exchange: the digest and the client's nonce are what the server checks")
    func sha256() async throws {
        let server = try await RedshiftScriptedServer.start { $0.auth = .sha256(password: "Puggle-Sha-1") }
        defer { server.stop() }
        let steps = Steps()
        _ = try await RedshiftConnector.scripted().test(server.profile(user: "puggle_sha"), secrets: ConnectionSecrets(password: "Puggle-Sha-1")) {
            steps.record($0)
        }
        let digest = try #require(server.events.compactMap { event -> [UInt8]? in if case .digest(let digest, _) = event { digest } else { nil } }.first)
        #expect(digest.map { String(format: "%02x", $0) }.joined() == "b718d8fee7c144a31331138c98b119b72672e622cd69a8745f9324aaeb195431")
        #expect(server.events.contains(.digest(digest: digest, clientNonce: Array("1765100000000".utf8))))
        #expect(steps[.authenticating]?.detail == "Signed in as puggle_sha with a SHA-256 password digest.")
    }

    @Test("A digest request naming an algorithm other than SHA-256 is refused with a sentence, and nothing is sent for it")
    func otherDigestAlgorithm() async throws {
        let server = try await RedshiftScriptedServer.start { $0.auth = .sha256(password: "Puggle-Sha-1", algorithm: 2) }
        defer { server.stop() }
        let sentence = await Self.failure(server, server.profile())
        #expect(sentence == "127.0.0.1:\(server.port) asked for the password hashed with an algorithm PuggleDB doesn’t know (2). Only SHA-256 (0) is supported.")
        #expect(!server.events.contains { if case .digest = $0 { true } else { false } })
    }

    @Test("A cleartext request gets the password itself")
    func cleartext() async throws {
        let server = try await RedshiftScriptedServer.start { $0.auth = .cleartext(password: Self.password) }
        defer { server.stop() }
        let session = try await Self.session(server)
        #expect(server.events.contains(.password(Self.password)))
        #expect(session.user == "puggle")
        await session.disconnect()
    }

    @Test("A wrong password is refused in Redshift's words, after the provider was told and had nothing new to give")
    func wrongPassword() async throws {
        let server = try await RedshiftScriptedServer.start { $0.auth = .md5(password: Self.password) }
        defer { server.stop() }
        let credentials = RedshiftTestCredentials([RedshiftTestCredentials.password("nope")])
        let sentence = await Self.failure(server, server.profile(), connector: .scripted(credentials))
        #expect(sentence == "Amazon Redshift refused the password for puggle: it’s wrong, or puggle can’t sign in with a password.")
        #expect(await credentials.refusals == 1)
        #expect(server.startups.count == 1)
    }

    @Test("A credential Redshift refuses is reported to its provider, and the new one it gives signs in: what a stale IAM password needs")
    func refusedCredentialIsFetchedAgain() async throws {
        let server = try await RedshiftScriptedServer.start { $0.auth = .md5(password: "fresh") }
        defer { server.stop() }
        let credentials = RedshiftTestCredentials([RedshiftTestCredentials.password("stale", user: "IAM:puggle"),
                                                   RedshiftTestCredentials.password("fresh", user: "IAM:puggle")])
        let session = try await Self.session(server, connector: .scripted(credentials))
        #expect(await credentials.refusals == 1)
        #expect(server.startups.map { $0["user"] } == ["IAM:puggle", "IAM:puggle"])
        await session.disconnect()
    }

    @Test("An identity provider's token goes over TLS in request 14's answer; the startup names no user but what the token is, and the session's user is the one Redshift names")
    func token() async throws {
        let server = try await RedshiftScriptedServer.start { settings in
            settings.offersTLS = true
            settings.auth = .token("tok-123")
        }
        defer { server.stop() }
        let credentials = RedshiftTestCredentials([.identityProviderToken(RedshiftIdentityProviderToken(token: "tok-123", identityProviderType: "AzureAD",
                                                                                                         providerName: "puggle_entra"))])
        let profile = server.profile(user: "", sslMode: .require) { profile in
            profile.host = "localhost"
            profile.authentication = .identityProviderToken(RedshiftTokenSettings())
        }
        let steps = Steps()
        _ = try await RedshiftConnector.scripted(credentials).test(profile, secrets: ConnectionSecrets()) { steps.record($0) }
        let startup = try #require(server.startups.first)
        #expect(startup["user"] == nil)
        #expect(startup["idp_type"] == "AzureAD" && startup["provider_name"] == "puggle_entra")
        #expect(server.events.contains(.token("tok-123")))
        #expect(steps[.iamToken]?.detail == "Got a token from the identity provider (AzureAD).")
        #expect(steps[.authenticating]?.detail == "Signed in as the identity provider’s user with an identity provider’s token.")
        let session = try await Self.session(server, profile, secrets: ConnectionSecrets(), connector: .scripted(credentials))
        #expect(session.user == "AzureAD:puggle@example.com")
        #expect(session.tlsVersion != nil)
        await session.disconnect()
    }

    @Test("A token isn't sent without TLS: an SSL mode that may go without it is refused before anything is sent, and a token Redshift refuses is said so")
    func tokenRefusals() async throws {
        let server = try await RedshiftScriptedServer.start { settings in
            settings.offersTLS = true
            settings.auth = .token("tok-123")
        }
        defer { server.stop() }
        let wrong = RedshiftTestCredentials([.identityProviderToken(RedshiftIdentityProviderToken(token: "tok-999", identityProviderType: "AzureAD"))])
        var profile = server.profile(user: "", sslMode: .disable) { profile in
            profile.host = "localhost"
            profile.authentication = .identityProviderToken(RedshiftTokenSettings())
        }
        #expect(await Self.failure(server, profile, connector: .scripted(wrong))
            == "An identity provider’s token works like a password, so PuggleDB sends it only over TLS. Choose the SSL mode require, verify-ca or verify-full.")
        #expect(server.startups.isEmpty)
        profile.sslMode = .require
        #expect(await Self.failure(server, profile, connector: .scripted(wrong)) == "Amazon Redshift refused the identity provider’s token: Invalid token.")
    }

    @Test("SCRAM-SHA-256, which a server in front of the endpoint may ask for, signs in without channel binding")
    func scram() async throws {
        let server = try await ScriptedPostgresServer.start { settings in
            settings.auth = .scram(password: "Puggle-Scram-1", offersPlus: false)
            settings.respond = { sql, _ in
                switch sql {
                case "SELECT version(), current_user": .text(["version", "current_user"], [["PostgreSQL 8.0.2, Redshift 1.0.1", "puggle"]])
                case "SHOW enable_case_sensitive_identifier": .text(["enable_case_sensitive_identifier"], [["off"]])
                default: .command("SELECT 0")
                }
            }
        }
        defer { server.stop() }
        let profile = RedshiftProfile(host: "127.0.0.1", port: Int(server.port), database: "postgres", user: "puggle", sslMode: .disable)
        let steps = Steps()
        let result = try await RedshiftConnector.scripted().test(profile, secrets: ConnectionSecrets(password: "Puggle-Scram-1")) { steps.record($0) }
        #expect(steps[.authenticating]?.detail == "Signed in as puggle with SCRAM-SHA-256.")
        #expect(result.serverDescription == "Amazon Redshift 1.0.1")
    }

    @Test("A cluster that takes only encrypted connections: allow goes on with TLS, disable is told to choose an SSL mode that encrypts")
    func requiresTLS() async throws {
        let server = try await RedshiftScriptedServer.start { settings in
            settings.offersTLS = true
            settings.requiresTLS = true
            settings.auth = .md5(password: Self.password)
        }
        defer { server.stop() }
        let allow = try await Self.session(server, server.profile(sslMode: .allow) { $0.host = "localhost" })
        #expect(allow.tlsVersion != nil)
        await allow.disconnect()
        let sentence = await Self.failure(server, server.profile(sslMode: .disable) { $0.host = "localhost" })
        #expect(sentence.hasPrefix("Amazon Redshift takes only encrypted connections here (no pg_hba.conf entry"))
        #expect(sentence.hasSuffix("Choose the SSL mode require, verify-ca or verify-full."))
    }

    @Test("A missing database, a cluster that isn't taking connections and a workgroup that's starting are said in Redshift's words")
    func startupRefusals() async throws {
        let server = try await RedshiftScriptedServer.start { settings in
            settings.startupRefusal = { startup in
                switch startup["database"] {
                case "nope": PGNotice(severity: "FATAL", code: "3D000", message: "database \"nope\" does not exist")
                case "busy": PGNotice(severity: "FATAL", code: "57P03", message: "the database system is starting up")
                default: nil
                }
            }
        }
        defer { server.stop() }
        let place = "127.0.0.1:\(server.port)"
        #expect(await Self.failure(server, server.profile { $0.database = "nope" }) == "There’s no database nope on \(place). Check the database name.")
        #expect(await Self.failure(server, server.profile { $0.database = "busy" })
            == "\(place) isn’t taking connections right now (the database system is starting up): the cluster may be resuming, rebooting or resizing. Try again in a moment.")
        let serverless = await Self.failure(server, server.profile { profile in
            profile.database = "busy"
            profile.deployment = .serverless
        })
        #expect(serverless.contains("the workgroup may still be starting"))
    }

    @Test("A Serverless workgroup that takes longer than the login timeout to sign in gets advice about cold starts")
    func coldStart() async throws {
        let server = try await RedshiftScriptedServer.start { $0.signInDelay = .seconds(5) }
        defer { server.stop() }
        let sentence = await Self.failure(server, server.profile { profile in
            profile.deployment = .serverless
            profile.loginTimeoutSeconds = 2
        })
        #expect(sentence == "127.0.0.1:\(server.port) didn’t finish signing in within 2 seconds. A workgroup that hasn’t run anything for a while takes a "
            + "moment to start: try again, or allow more time in the connection’s settings.")
    }

    @Test("An endpoint that can't be reached is said with what may be wrong: a paused cluster, or one reached only from its VPC")
    func unreachable() async throws {
        // Nothing listens on port 1, and no test's listener is ever given it.
        let server = try await RedshiftScriptedServer.start()
        defer { server.stop() }
        let sentence = await Self.failure(server, RedshiftProfile(host: "127.0.0.1", port: 1, user: "puggle", sslMode: .disable, loginTimeoutSeconds: 5))
        #expect(sentence.hasSuffix(" A paused cluster takes no connections until it’s resumed, and one that takes connections only from its VPC needs an SSH tunnel or a VPN."))
    }

    @Test("Without a host, the endpoint is looked up in AWS, which needs the cluster's identifier and AWS settings: each missing one is said before anything is sent")
    func hostless() async throws {
        let server = try await RedshiftScriptedServer.start()
        defer { server.stop() }
        let steps = Steps()
        await #expect(throws: DatabaseError.configuration(message: "Enter the endpoint’s host: without AWS settings, PuggleDB can’t look it up.")) {
            _ = try await RedshiftConnector.scripted().test(server.profile { $0.host = "" }, secrets: Self.secrets) { steps.record($0) }
        }
        #expect(steps[.awsCredentials]?.outcome == .failed)
        await #expect(throws: DatabaseError.configuration(message: "Enter the endpoint’s host, or the cluster’s identifier so PuggleDB can look the endpoint up in AWS.")) {
            _ = try await RedshiftConnector.scripted().open(server.profile { profile in
                profile.host = ""
                profile.aws = RedshiftAWSSettings(credentials: .accessKey(accessKeyID: "AKIAPUGGLEDBRSTEST01"))
                profile.region = "us-west-2"
            }, secrets: ConnectionSecrets(awsSecretAccessKey: "PuggleDBRedshiftTestSecretAccessKey00001"))
        }
        #expect(server.startups.isEmpty)
    }

    @Test("Without a host, the connection goes where AWS says the cluster takes connections, and a paused cluster is said in AWS's words before anything is sent to it")
    func endpointFromAWS() async throws {
        let server = try await RedshiftScriptedServer.start { $0.auth = .md5(password: Self.password) }
        defer { server.stop() }
        let host = "examplecluster.c0ffee123abc.us-east-1.redshift.amazonaws.com"
        let paused = LockedValue(false)
        let aws = try await ScriptedAWSEndpoint.start { call in
            guard call.action == "DescribeClusters" else { return RedshiftAWSTestSupport.redshiftError("InvalidAction", "Not scripted: \(call.action)") }
            let isPaused = paused.value
            return RedshiftAWSTestSupport.clusters([RedshiftAWSTestSupport.cluster("examplecluster", status: isPaused ? "paused" : "available",
                                                                                   availability: isPaused ? "Unavailable" : "Available")])
        }
        defer { aws.stop() }
        let profile = server.profile { profile in
            profile.host = ""
            profile.clusterIdentifier = "examplecluster"
            profile.region = "us-east-1"
            profile.aws = RedshiftAWSSettings(credentials: .accessKey(accessKeyID: AuroraTestSupport.credentials.accessKeyID))
        }
        let secrets = ConnectionSecrets(password: Self.password, awsSecretAccessKey: AuroraTestSupport.credentials.secretAccessKey)
        try await AWSTestHooks.withOverrides(aws: aws.url, hosts: [host: ("127.0.0.1", Int(server.port))]) {
            let steps = Steps()
            _ = try await RedshiftConnector.scripted().test(profile, secrets: secrets) { steps.record($0) }
            let keys = try #require(steps[.awsCredentials])
            #expect(keys.outcome == .succeeded && keys.detail.hasPrefix("Using the access key AKIA") && keys.detail.hasSuffix(", in us-east-1."))
            #expect(steps[.resolving]?.detail == "AWS gave the endpoint \(host):5439.")
            #expect(steps[.connecting]?.detail == "Connected to \(host):5439 without TLS.")
            #expect(aws.calls.first?.form["ClusterIdentifier"] == "examplecluster")
            paused.withLock { $0 = true }
            let startups = server.startups.count
            let sentence = await Self.failure(server, profile, secrets: secrets)
            #expect(sentence.contains("“examplecluster” is paused"))
            #expect(server.startups.count == startups)
        }
    }

    @Test("Single sign-on through IAM without a host or AWS settings signs in first, then the sign-in looks the endpoint up with the role's credentials; one that can't says to enter the host, and a cluster nobody named is said before the person is asked to sign in")
    func endpointFromSignIn() async throws {
        // IAM's temporary password goes to an endpoint that isn't this Mac only over TLS.
        let server = try await RedshiftScriptedServer.start { settings in
            settings.auth = .md5(password: "temporary-1")
            settings.offersTLS = true
        }
        defer { server.stop() }
        let host = "examplecluster.c0ffee123abc.us-east-1.redshift.amazonaws.com"
        let credential = RedshiftTestCredentials.password("temporary-1", user: "IAMA:alice")
        let finding = RedshiftTestCredentials([credential], endpoint: (host, 5439))
        let profile = server.profile(user: "alice", sslMode: .require) { profile in
            profile.host = ""
            profile.clusterIdentifier = "examplecluster"
            profile.region = "us-east-1"
            profile.authentication = .browserSSO(RedshiftSSOSettings())
        }
        try await AWSTestHooks.withOverrides(hosts: [host: ("127.0.0.1", Int(server.port))]) {
            let steps = Steps()
            _ = try await RedshiftConnector.scripted(finding).test(profile, secrets: ConnectionSecrets()) { steps.record($0) }
            #expect(steps.order == [.tunneling, .awsCredentials, .awsSecret, .iamToken, .resolving, .connecting, .authenticating, .discovering, .serverVersion,
                                    .listingDatabases])
            #expect(steps[.awsCredentials]?.outcome == .skipped)
            #expect(steps[.iamToken]?.detail == "Signed in to the identity provider and got temporary credentials for IAMA:alice.")
            #expect(steps[.resolving]?.detail == "AWS gave the endpoint \(host):5439.")
            #expect(await finding.endpointAsks == [1])
            #expect(server.startups.first?["user"] == "IAMA:alice")
        }
        let unable = RedshiftTestCredentials([credential])
        #expect(await Self.failure(server, profile, secrets: ConnectionSecrets(), connector: .scripted(unable))
            == "Enter the endpoint’s host: this sign-in can’t look it up in AWS.")
        var unnamed = profile
        unnamed.clusterIdentifier = ""
        let untouched = RedshiftTestCredentials([credential])
        #expect(await Self.failure(server, unnamed, secrets: ConnectionSecrets(), connector: .scripted(untouched))
            == "Enter the endpoint’s host, or the cluster’s identifier so PuggleDB can look the endpoint up in AWS.")
        #expect(await untouched.asked == 0)
    }

    // MARK: Runs

    @Test("Result columns are named and sorted by Redshift's types: SUPER, GEOMETRY, GEOGRAPHY, VARBYTE, HLLSKETCH, TIMETZ, both intervals, and the common types with their lengths and precision")
    func types() async throws {
        let columns: [RedshiftScriptedServer.Column] = [
            .init(name: "s", type: 4000), .init(name: "g", type: 3000), .init(name: "gg", type: 3001), .init(name: "vb", type: 6551, modifier: 14),
            .init(name: "h", type: 2935), .init(name: "tz", type: 1266), .init(name: "ym", type: 1188), .init(name: "ds", type: 1190),
            .init(name: "n", type: 1700, modifier: (18 << 16 | 2) + 4), .init(name: "v", type: 1043, modifier: 260), .init(name: "c", type: 1042, modifier: 5),
            .init(name: "ts", type: 1184), .init(name: "b", type: 16), .init(name: "i", type: 20), .init(name: "f", type: 701), .init(name: "x", type: 99_999),
        ]
        let row: PGRow = ["{\"a\":1}", "0101000000000000000000F03F000000000000F03F", "0101000020E6100000000000000000F03F000000000000F03F", "616263", "{}",
                          "10:00:00+02", "1 year 2 mons", "3 days 04:05:06", "123.45", "text", "y", "2026-12-07 10:00:00+00", "t", "9007199254740993",
                          "0.1", "?"]
        let server = try await RedshiftScriptedServer.start { $0.respond = { _, _ in .rows(columns: columns, rows: [row]) } }
        defer { server.stop() }
        let session = try await Self.session(server)
        let result = try await session.query("SELECT everything", in: "dev")
        #expect(result.columns.map(\.type.name) == [
            "super", "geometry", "geography", "varbyte(10)", "hllsketch", "time with time zone", "interval year to month", "interval day to second",
            "numeric(18,2)", "character varying(256)", "character(1)", "timestamp with time zone", "boolean", "bigint", "double precision", "unknown",
        ])
        #expect(result.columns.map(\.type.category) == [
            .json, .spatial, .spatial, .binary, .other, .time, .interval, .interval, .decimal, .text, .text, .timestampWithTimeZone, .boolean, .integer,
            .floatingPoint, .other,
        ])
        #expect(result.columns.map(\.type.nativeID) == columns.map { String($0.type) })
        #expect(result.rows == [row])
        await session.disconnect()
    }

    @Test("A script's result sets and counts come in order with their summaries, and its first error ends it as a message that execute throws, with where it points")
    func scriptAndErrors() async throws {
        let server = try await RedshiftScriptedServer.start { settings in
            settings.respond = { sql, _ in
                switch sql {
                case "SELECT 1": .text(["?column?"], [["1"]])
                case "INSERT INTO t VALUES (1)": .command("INSERT 0 1")
                case "SELECT boom": .error(PGNotice(severity: "ERROR", code: "42703", message: "column \"boom\" does not exist", position: 8))
                default: .command("CREATE TABLE")
                }
            }
        }
        defer { server.stop() }
        let session = try await Self.session(server)
        let connection = try await session.openRedshiftConnection(to: "dev")
        var events: [RelationalEvent] = []
        for try await event in connection.run("SELECT 1; INSERT INTO t VALUES (1); CREATE TABLE u (a int); SELECT boom; SELECT 3") { events.append(event) }
        let error = RelationalMessage(severity: .error, code: "42703", message: "column \"boom\" does not exist", position: 8, line: 1, column: 8)
        #expect(events == [.columns([RelationalColumn(name: "?column?", type: RedshiftTypes.columnType(oid: PGTypeOID.varchar))]),
                           .rows(RelationalRowBatch(rows: [["1"]])), .resultEnded(rowCount: 1, summary: "1 row"), .rowsAffected(1, summary: "1 row inserted"),
                           .rowsAffected(0, summary: "CREATE TABLE"), .message(error)])
        await #expect(throws: RelationalStatementError(error)) { _ = try await connection.execute("SELECT boom") }
        #expect(!server.queries.contains("SELECT 3"))
        await connection.close()
        await session.disconnect()
    }

    @Test("A statement without a result set gives exactly one count: 0 with Redshift's tag as it came when the tag counts nothing (ANALYZE SKIP, VACUUM, SET), the rows when it does; a result set's tag ends it and adds nothing")
    func commandTags() async throws {
        let server = try await RedshiftScriptedServer.start { settings in
            settings.respond = { sql, _ in
                switch sql {
                case "ANALYZE t": .command("ANALYZE SKIP")
                case "VACUUM t": .command("VACUUM")
                case "INSERT INTO t VALUES (1), (2), (3)": .command("INSERT 0 3")
                case "SELECT v FROM t": .text(["v"], [["1"], ["2"], ["3"]])
                default: .command("SET")
                }
            }
        }
        defer { server.stop() }
        let session = try await Self.session(server)
        let connection = try await session.openRedshiftConnection(to: "dev")
        func events(_ sql: String) async throws -> [RelationalEvent] {
            var events: [RelationalEvent] = []
            for try await event in connection.run(sql) { events.append(event) }
            return events
        }
        #expect(try await events("ANALYZE t") == [.rowsAffected(0, summary: "ANALYZE SKIP")])
        #expect(try await events("VACUUM t") == [.rowsAffected(0, summary: "VACUUM")])
        #expect(try await events("SET query_group TO 'reports'") == [.rowsAffected(0, summary: "SET")])
        #expect(try await events("INSERT INTO t VALUES (1), (2), (3)") == [.rowsAffected(3, summary: "3 rows inserted")])
        let selected = try await events("SELECT v FROM t")
        #expect(selected.first == .columns([RelationalColumn(name: "v", type: RedshiftTypes.columnType(oid: PGTypeOID.varchar))]))
        #expect(selected.last == .resultEnded(rowCount: 3, summary: "3 rows"))
        #expect(!selected.contains { if case .rowsAffected = $0 { true } else { false } })
        let results = try await connection.execute("ANALYZE t")
        #expect(results.map(\.rowsAffected) == [0] && results.map(\.summary) == ["ANALYZE SKIP"] && results.first?.hasResultSet == false)
        await connection.close()
        await session.disconnect()
    }

    @Test("Notices come as messages, to the run and to the message handler, as they arrive")
    func notices() async throws {
        let info = PGNotice(severity: "INFO", code: "00000", message: "Load into table 't' completed, 3 record(s) loaded successfully.")
        let server = try await RedshiftScriptedServer.start { $0.respond = { _, _ in .notices([info], then: .command("COPY")) } }
        defer { server.stop() }
        let session = try await Self.session(server)
        let connection = try await session.openRedshiftConnection(to: "dev")
        let heard = LockedValue<[RelationalMessage]>([])
        await connection.setMessageHandler { message in heard.withLock { $0.append(message) } }
        var events: [RelationalEvent] = []
        for try await event in connection.run("COPY t FROM 's3://puggledb-test/t.csv'") { events.append(event) }
        let message = RelationalMessage(severity: .info, code: "00000", message: info.message)
        #expect(events == [.message(message), .rowsAffected(0, summary: "COPY")])
        #expect(heard.value == [message])
        await connection.close()
        await session.disconnect()
    }

    @Test("A notice's CONTEXT, where in a stored procedure it was raised, comes apart from its detail, every level of it as the server sent it")
    func noticeContext() async throws {
        let context = "PL/pgSQL function \"count_rows\" line 4 at RAISE\nSQL statement \"CALL count_rows()\"\nPL/pgSQL function \"nightly\" line 2 at CALL"
        let info = PGNotice(severity: "INFO", code: "00000", message: "Counted 3 rows", context: context)
        let server = try await RedshiftScriptedServer.start { $0.respond = { _, _ in .notices([info, info], then: .command("CALL")) } }
        defer { server.stop() }
        let session = try await Self.session(server)
        let connection = try await session.openRedshiftConnection(to: "dev")
        let heard = LockedValue<[RelationalMessage]>([])
        await connection.setMessageHandler { message in heard.withLock { $0.append(message) } }
        var events: [RelationalEvent] = []
        for try await event in connection.run("CALL nightly()") { events.append(event) }
        let message = RelationalMessage(severity: .info, code: "00000", message: "Counted 3 rows", context: context)
        #expect(events == [.message(message), .message(message), .rowsAffected(0, summary: "CALL")])
        #expect(heard.value == [message, message])
        #expect(heard.value.allSatisfy { $0.detail == nil })
        await connection.close()
        await session.disconnect()
    }

    @Test("An error's CONTEXT comes apart from its detail and hint, and its description leaves it out as a PostgreSQL error's does: the message, the detail, then the hint")
    func errorContext() async throws {
        let failure = PGNotice(severity: "ERROR", code: "P0001", message: "Nothing to count", detail: "The table t has no rows.", hint: "Load t first.",
                               context: "PL/pgSQL function \"count_rows\" line 6 at RAISE")
        let server = try await RedshiftScriptedServer.start { $0.respond = { _, _ in .error(failure) } }
        defer { server.stop() }
        let session = try await Self.session(server)
        let connection = try await session.openRedshiftConnection(to: "dev")
        var events: [RelationalEvent] = []
        for try await event in connection.run("CALL count_rows()") { events.append(event) }
        let message = RelationalMessage(severity: .error, code: "P0001", message: "Nothing to count", detail: "The table t has no rows.",
                                        hint: "Load t first.", context: "PL/pgSQL function \"count_rows\" line 6 at RAISE")
        #expect(events == [.message(message)])
        do {
            _ = try await connection.execute("CALL count_rows()")
            Issue.record("The call didn't fail.")
        } catch let error as RelationalStatementError {
            #expect(error.serverMessage == message)
            #expect(error.errorDescription == "Nothing to count\nThe table t has no rows.\nHint: Load t first.")
            #expect(error.errorDescription == PGError(failure).errorDescription)
        }
        await connection.close()
        await session.disconnect()
    }

    @Test("An error's position gives the line and column it falls on in the run's text, past the statements before it and every kind of line break, counting characters as the text shows them; a notice's too; one past the text's end gives neither")
    func errorPlace() async throws {
        // Line 4 holds "🐶" (two UTF-16 units) and a decomposed "é" (two scalars) before boom: each is one character.
        let sql = "SELECT 1;\r\nSELECT 'cafe\u{301}',\n\r  '🐶e\u{301}' || boom FROM t"
        let position = sql.components(separatedBy: "boom")[0].unicodeScalars.count + 1
        let warning = PGNotice(severity: "WARNING", code: "01000", message: "boom is near", position: position)
        let failure = PGNotice(severity: "ERROR", code: "42703", message: "column \"boom\" does not exist", position: position)
        let server = try await RedshiftScriptedServer.start { settings in
            settings.respond = { statement, _ in
                switch statement {
                case "SELECT 1": .text(["?column?"], [["1"]])
                case "SELECT 1 +": .error(PGNotice(severity: "ERROR", code: "42601", message: "syntax error at end of input", position: 11))
                case "SELECT far": .error(PGNotice(severity: "ERROR", code: "42703", message: "column \"far\" does not exist", position: 99))
                default: .notices([warning], then: .error(failure))
                }
            }
        }
        defer { server.stop() }
        let session = try await Self.session(server)
        let connection = try await session.openRedshiftConnection(to: "dev")
        let heard = LockedValue<[RelationalMessage]>([])
        await connection.setMessageHandler { message in heard.withLock { $0.append(message) } }
        var messages: [RelationalMessage] = []
        for try await event in connection.run(sql) {
            if case .message(let message) = event { messages.append(message) }
        }
        #expect(messages == [
            RelationalMessage(severity: .warning, code: "01000", message: "boom is near", position: position, line: 4, column: 11),
            RelationalMessage(severity: .error, code: "42703", message: "column \"boom\" does not exist", position: position, line: 4, column: 11),
        ])
        #expect(heard.value == messages)

        let atEnd = RelationalMessage(severity: .error, code: "42601", message: "syntax error at end of input", position: 11, line: 1, column: 11)
        await #expect(throws: RelationalStatementError(atEnd)) { _ = try await connection.execute("SELECT 1 +") }
        let outside = RelationalMessage(severity: .error, code: "42703", message: "column \"far\" does not exist", position: 99)
        await #expect(throws: RelationalStatementError(outside)) { _ = try await connection.execute("SELECT far") }
        #expect(RedshiftServerMessages.place(ofCharacter: 1, in: "").map { [$0.line, $0.column] } == [1, 1])
        #expect(RedshiftServerMessages.place(ofCharacter: 0, in: "SELECT") == nil)
        #expect(RedshiftServerMessages.place(ofCharacter: 3, in: "a\r\nb").map { [$0.line, $0.column] } == [2, 1])
        await connection.close()
        await session.disconnect()
    }

    @Test("maxRows keeps the first rows and counts them all; maxValueLength cuts text and VARBYTE but never numbers")
    func limits() async throws {
        let columns: [RedshiftScriptedServer.Column] = [.init(name: "v", type: PGTypeOID.varchar), .init(name: "b", type: RedshiftTypes.varbyteOID),
                                                        .init(name: "n", type: 1700)]
        let server = try await RedshiftScriptedServer.start { settings in
            settings.respond = { _, _ in .rows(columns: columns, rows: (1...5).map { _ in ["abcdefgh", "0011223344", "123456789.5"] }) }
        }
        defer { server.stop() }
        let session = try await Self.session(server)
        let results = try await session.execute("SELECT five", parameters: [], in: "dev", options: RelationalExecuteOptions(maxRows: 2, maxValueLength: 4))
        let result = try #require(results.first)
        #expect(result.rows == [["abcd", "00112233", "123456789.5"], ["abcd", "00112233", "123456789.5"]])
        #expect(result.rowsAffected == 5 && result.isCut && result.summary == "5 rows")
        #expect(result.truncatedCells == [RelationalCellIndex(row: 0, column: 0), RelationalCellIndex(row: 0, column: 1), RelationalCellIndex(row: 1, column: 0),
                                          RelationalCellIndex(row: 1, column: 1)])
        await session.disconnect()
    }

    @Test("Parameters go through the extended protocol as text, NULL included")
    func parameters() async throws {
        let server = try await RedshiftScriptedServer.start { $0.respond = { _, values in .text(["v"], [values]) } }
        defer { server.stop() }
        let session = try await Self.session(server)
        let result = try await session.query("SELECT $1, $2", parameters: [RelationalParameter(value: "x"), RelationalParameter(value: nil)], in: "dev")
        #expect(result.rows == [["x", nil]])
        #expect(server.events.contains(.parse("SELECT $1, $2")) && server.events.contains(.bind(["x", nil])))
        await session.disconnect()
    }

    @Test("cancel() stops the statement on the server: the run ends as cancelled, the server got a cancel request for the connection, and the connection goes on")
    func cancel() async throws {
        let server = try await RedshiftScriptedServer.start { settings in
            settings.respond = { sql, _ in sql == "SELECT slow" ? .delay(.seconds(30), then: .command("SELECT 1")) : .text(["v"], [["1"]]) }
        }
        defer { server.stop() }
        let session = try await Self.session(server)
        let connection = try await session.openRedshiftConnection(to: "dev")
        let run = Task { try await connection.execute("SELECT slow") }
        try await Self.until { server.queries.contains("SELECT slow") }
        await connection.cancel()
        await #expect(throws: CancellationError.self) { _ = try await run.value }
        #expect(server.events.contains(.cancel(processID: connection.processID)))
        #expect(try await connection.query("SELECT 1").rows == [["1"]])
        await connection.close()
        await session.disconnect()
    }

    @Test("Cancelling the task that reads a run cancels on the server too, and the connection goes on")
    func cancelTask() async throws {
        let server = try await RedshiftScriptedServer.start { settings in
            settings.respond = { sql, _ in sql == "SELECT slow" ? .delay(.seconds(30), then: .command("SELECT 1")) : .text(["v"], [["1"]]) }
        }
        defer { server.stop() }
        let session = try await Self.session(server)
        let connection = try await session.openRedshiftConnection(to: "dev")
        let reader = Task {
            var count = 0
            for try await _ in connection.run("SELECT slow") { count += 1 }
            try Task.checkCancellation()
            return count
        }
        try await Self.until { server.queries.contains("SELECT slow") }
        reader.cancel()
        await #expect(throws: CancellationError.self) { _ = try await reader.value }
        try await Self.until { server.events.contains(.cancel(processID: connection.processID)) }
        #expect(try await connection.query("SELECT 1").rows == [["1"]])
        await connection.close()
        await session.disconnect()
    }

    @Test("A run's time limit stops the statement on the server and ends the run with a timeout error naming the limit")
    func timeLimit() async throws {
        let server = try await RedshiftScriptedServer.start { $0.respond = { _, _ in .delay(.seconds(30), then: .command("SELECT 1")) } }
        defer { server.stop() }
        let session = try await Self.session(server)
        let connection = try await session.openRedshiftConnection(to: "dev")
        do {
            for try await _ in connection.run("SELECT slow", parameters: [], options: RelationalExecuteOptions(timeout: .seconds(1))) {}
            Issue.record("The run finished.")
        } catch let error as RelationalStatementError {
            #expect(error.isTimeout)
            #expect(error.serverMessage.message == "The statement ran longer than its time limit of 1 second, so it was stopped.")
            #expect(error.serverMessage.detail == "Query (\(connection.processID)) cancelled on user's request")
        }
        #expect(server.events.contains(.cancel(processID: connection.processID)))
        await connection.close()
        await session.disconnect()
    }

    @Test("A read-only connection refuses writes before they're sent; PuggleDB's own SQL still runs")
    func readOnly() async throws {
        let server = try await RedshiftScriptedServer.start()
        defer { server.stop() }
        let session = try await Self.session(server, server.profile { $0.isReadOnly = true })
        #expect(session.isReadOnly)
        await #expect(throws: DatabaseError.self) { _ = try await session.execute("DELETE FROM t", in: "dev") }
        #expect(!server.queries.contains("DELETE FROM t"))
        let connection = try await session.openClientConnection(to: "dev")
        _ = try await connection.runInternal("SET query_group TO 'puggledb'")
        #expect(server.queries.contains("SET query_group TO 'puggledb'"))
        await connection.close()
        await session.disconnect()
    }

    @Test("A transaction's start and end come as events, and a pooled connection given back in a transaction is closed rather than lent again")
    func transactions() async throws {
        let server = try await RedshiftScriptedServer.start()
        defer { server.stop() }
        let session = try await Self.session(server)
        let connection = try await session.openRedshiftConnection(to: "dev")
        var events: [RelationalEvent] = []
        for try await event in connection.run("BEGIN") { events.append(event) }
        #expect(events == [.rowsAffected(0, summary: "BEGIN"), .transactionStatus(.inTransaction)])
        #expect(await connection.transactionStatus == .inTransaction)
        events = []
        for try await event in connection.run("COMMIT") { events.append(event) }
        #expect(events == [.rowsAffected(0, summary: "COMMIT"), .transactionStatus(.idle)])
        await connection.close()
        _ = try await session.execute("BEGIN", in: "dev")
        let counts = await session.pools[ScalarName("dev")]?.counts
        #expect(counts?.lent == 0 && counts?.idle == 0)
        _ = try await session.execute("SELECT 1", in: "dev")
        #expect(server.startups.count == 3)
        await session.disconnect()
    }

    // MARK: The session

    @Test("The session reads Redshift's version, the user, and whether quoted names keep their case, in one request; a server that refuses the setting still connects")
    func facts() async throws {
        let server = try await RedshiftScriptedServer.start { settings in
            settings.version = "1.0.80000"
            settings.isCaseSensitiveIdentifier = true
        }
        defer { server.stop() }
        let session = try await Self.session(server, server.profile { $0.deployment = .serverless })
        #expect(session.serverVersion == "1.0.80000" && session.serverDescription == "Amazon Redshift Serverless 1.0.80000")
        #expect(session.isCaseSensitiveIdentifier && (session.dialect as? RedshiftDialect)?.isCaseSensitiveIdentifier == true)
        #expect((session.dialect as? RedshiftDialect)?.deployment == .serverless)
        #expect(server.queries == ["SELECT version(), current_user; SHOW enable_case_sensitive_identifier"])
        await session.disconnect()
        let refusing = try await RedshiftScriptedServer.start { $0.refusesCaseSetting = true }
        defer { refusing.stop() }
        let other = try await Self.session(refusing)
        #expect(!other.isCaseSensitiveIdentifier && other.serverVersion == "1.0.77467")
        await other.disconnect()
    }

    @Test("The databases come from SHOW DATABASES with their owners named, Redshift's own marked, and datashare databases listed without connections; pg_database when SHOW DATABASES is refused")
    func databases() async throws {
        let server = try await RedshiftScriptedServer.start()
        defer { server.stop() }
        let session = try await Self.session(server)
        #expect(try await session.databases() == [
            RelationalDatabase(name: "dev", owner: "puggle_admin"), RelationalDatabase(name: "padb_harvest", owner: "rdsdb", isSystem: true),
            RelationalDatabase(name: "sales_share", owner: "puggle_admin", allowsConnections: false, state: "shared"),
        ])
        await session.disconnect()
        let old = try await RedshiftScriptedServer.start { $0.refusesShowDatabases = true }
        defer { old.stop() }
        let oldSession = try await Self.session(old)
        #expect(try await oldSession.databases() == [
            RelationalDatabase(name: "dev", owner: "puggle_admin"), RelationalDatabase(name: "padb_harvest", owner: "rdsdb", isSystem: true),
            RelationalDatabase(name: "template0", owner: "rdsdb", isSystem: true, allowsConnections: false),
        ])
        await oldSession.disconnect()
    }

    @Test("A database named \"\" is the session's own: queries, runs and connections of their own reach it, a query on the connection it signed in with, and a database that doesn't exist is still said in Redshift's words")
    func unnamedDatabase() async throws {
        let server = try await RedshiftScriptedServer.start { settings in
            settings.startupRefusal = { startup in
                startup["database"] == "nope" ? PGNotice(severity: "FATAL", code: "3D000", message: "database \"nope\" does not exist") : nil
            }
            settings.respond = { _, _ in .text(["v"], [["1"]]) }
        }
        defer { server.stop() }
        let session = try await Self.session(server)
        #expect(session.defaultDatabase == "dev")
        #expect(try await session.query("SELECT 1", in: "").rows == [["1"]])
        var events: [RelationalEvent] = []
        for try await event in session.run("SELECT 1", parameters: [], in: "", options: RelationalExecuteOptions()) { events.append(event) }
        #expect(events.last == .resultEnded(rowCount: 1, summary: "1 row"))
        #expect(server.startups.map { $0["database"] } == ["dev"])
        #expect(Array(session.pools.keys) == [ScalarName("dev")])
        let own = try await session.openRedshiftConnection(to: "")
        #expect(server.startups.map { $0["database"] } == ["dev", "dev"])
        await own.close()
        do {
            _ = try await session.execute("SELECT 1", in: "nope")
            Issue.record("A query ran on a database that doesn't exist.")
        } catch {
            #expect((error as? LocalizedError)?.errorDescription == "There’s no database nope on 127.0.0.1:\(server.port). Check the database name.")
        }
        await session.disconnect()
    }

    @Test("Every connection runs the profile's query group and statement timeout once it signs in; a refused setting is said in Redshift's words")
    func sessionSettings() async throws {
        let setup = "SET query_group TO 'reports'; SET statement_timeout TO 60000"
        let server = try await RedshiftScriptedServer.start()
        defer { server.stop() }
        let profile = server.profile { profile in
            profile.queryGroup = "reports"
            profile.statementTimeoutSeconds = 60
        }
        let session = try await Self.session(server, profile)
        let connection = try await session.openRedshiftConnection(to: "dev")
        #expect(server.queries.filter { $0 == setup }.count == 2)
        await connection.close()
        await session.disconnect()
        let refusing = try await RedshiftScriptedServer.start { settings in
            settings.respond = { sql, _ in
                sql.hasPrefix("SET query_group") ? .error(PGNotice(severity: "ERROR", code: "42704", message: "query group \"reports\" isn't defined")) : .command("SET")
            }
        }
        defer { refusing.stop() }
        #expect(await Self.failure(refusing, refusing.profile { $0.queryGroup = "reports" })
            == "Amazon Redshift refused the connection’s session settings: query group \"reports\" isn't defined.")
    }

    @Test("A connection Redshift ends fails with its reason, and the pool replaces a pooled one that ended: the session reconnects by itself")
    func reconnects() async throws {
        let server = try await RedshiftScriptedServer.start { $0.respond = { _, _ in .text(["v"], [["1"]]) } }
        defer { server.stop() }
        let session = try await Self.session(server)
        let connection = try await session.openRedshiftConnection(to: "dev")
        server.terminate(processID: connection.processID)
        try await Self.until { server.openSessions == 1 }
        await #expect(throws: DatabaseError.self) { _ = try await connection.execute("SELECT 1") }
        let pooled = try await session.withClientConnection(to: "dev") { $0.wire }
        server.terminate(processID: pooled.processID)
        // Once the client has read the FATAL, it knows the pooled connection ended.
        try await Self.until { !pooled.isUsable }
        #expect(try await session.query("SELECT 1", in: "dev").rows == [["1"]])
        #expect(server.startups.count == 3)
        await session.disconnect()
    }

    // MARK: Test host names

    @Test("A Redshift endpoint mapped to the stand-in is reached there, TLS checks the name typed (verify-ca passes, verify-full refuses a certificate for another name before anything is sent, and passes for a name it carries), and an AWS name the map lacks is refused")
    func mappedHostNames() async throws {
        let server = try await RedshiftScriptedServer.start { settings in
            settings.offersTLS = true
            settings.auth = .md5(password: Self.password)
        }
        defer { server.stop() }
        let endpoint = "puggledb-test.cabc123xyz789.us-west-2.redshift.amazonaws.com"
        let ca = try RedisTestTLS.ca()
        try await AWSTestHooks.withOverrides(hosts: [endpoint: ("127.0.0.1", Int(server.port)), "redis.test": ("127.0.0.1", Int(server.port))]) {
            var profile = server.profile(sslMode: .verifyCA) { profile in
                profile.host = endpoint
                profile.port = RedshiftProfile.defaultPort
                profile.tls.caCertificate = ca
            }
            let checked = try await Self.session(server, profile)
            #expect(checked.tlsVersion != nil)
            await checked.disconnect()
            profile.sslMode = .verifyFull
            let startups = server.startups.count
            #expect(await Self.failure(server, profile) != "connected")
            #expect(server.startups.count == startups)
            profile.host = "redis.test"
            let named = try await Self.session(server, profile)
            #expect(named.tlsVersion != nil)
            await named.disconnect()
            profile.host = "other.cabc123xyz789.us-west-2.redshift.amazonaws.com"
            #expect(await Self.failure(server, profile)
                == "PuggleDB won’t connect to other.cabc123xyz789.us-west-2.redshift.amazonaws.com: while test host names are mapped, it connects only to the names in the map, never to AWS itself.")
        }
    }
}

extension RedshiftConnector {
    /// A connector for the scripted server: no AWS environment, a fixed nonce for the digest exchange, a short pool
    /// sweep, and `credentials` in place of the profile's sign-in when given.
    static func scripted(_ credentials: (any RedshiftCredentialProvider)? = nil) -> RedshiftConnector {
        var connector = RedshiftConnector(appVersion: "test")
        connector.environment = { [:] }
        connector.clientNonce = { Array("1765100000000".utf8) }
        if let credentials { connector.credentialProvider = { _ in credentials } }
        return connector
    }
}
