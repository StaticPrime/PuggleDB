import Foundation
import os
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The stand-in's fronts end to end, in front of a scripted PostgreSQL server: every sign-in request, the greeting,
/// protocol levels, startup refusals, the simple and extended protocols relayed and reshaped, cancel requests, and
/// sessions ending.
@Suite("Redshift stand-in front: sessions over a scripted server", .timeLimit(.minutes(2)))
struct RedshiftStandInFrontSessionTests {
    typealias Harness = RedshiftStandInFrontHarness
    typealias Client = RedshiftStandInTestClient

    /// The statements the scripted server answers for these tests, and the stand-in's type lookup.
    static func respond(_ sql: String) -> ScriptedPostgresServer.Reply {
        if let types = RedshiftStandInScriptedTypes.reply(sql) { return types }
        switch sql {
        case "SELECT doc, bytes, span FROM t":
            return .rows(columns: [.init(name: "doc", type: RedshiftStandInScriptedTypes.superOID), .init(name: "bytes", type: RedshiftStandInScriptedTypes.varbyteOID),
                                   .init(name: "span", type: 1186, modifier: 6 << 16 | 0xFFFF)],
                         rows: [["{\"a\":1}", "\\x6869", "1 year 2 mons"]])
        case "SELECT boom":
            return .error(PGNotice(severity: "ERROR", code: "42703", message: "column \"boom\" does not exist", position: 8, schema: "public", table: "t",
                                   file: "parse_relation.c", line: 3722, routine: "errorMissingColumn"))
        case "INSERT INTO t VALUES (1)":
            return .command("INSERT 0 1")
        case "SELECT pg_sleep(30)":
            return .delay(.seconds(30), then: .text(["pg_sleep"], [[""]]))
        case "COPY t FROM STDIN":
            return .copyIn()
        case "SELECT 1 AS n":
            return .text(["n"], [["1"]])
        default:
            return .command("SELECT 0")
        }
    }

    static func scripted(_ settings: inout ScriptedPostgresServer.Settings) {
        settings.respond = { sql, _ in respond(sql) }
    }

    /// Temporary credentials as the fake AWS endpoint issues them.
    static func credential(user: String, password: String, target: String = "puggledb-test", deployment: RedshiftDeployment = .provisioned,
                           database: String? = "dev", sessionUser: String, createsUser: Bool = false, groups: [String] = []) -> RedshiftStandInDatabaseCredential {
        RedshiftStandInDatabaseCredential(source: deployment == .provisioned ? .clusterCredentials : .serverlessCredentials, signInUser: user,
                                          password: password, expiration: Date().addingTimeInterval(900), target: target, deployment: deployment,
                                          database: database, sessionUser: sessionUser, createsUser: createsUser, groups: groups,
                                          requestedBy: "arn:aws:iam::123456789012:user/puggledb-tests")
    }

    // MARK: Sign-in

    @Test("An MD5 user signs in with code 5 on a cluster or a workgroup and gets Redshift's greeting: its ParameterStatus values, the server session's process ID and ReadyForQuery")
    func md5SignIn() async throws {
        try await Harness.with { harness in
            for endpoint in [harness.cluster, harness.workgroup] {
                let (client, greeting) = try await harness.signedIn(endpoint: endpoint)
                client.close()
                #expect(greeting.requests == [5, 0])
                #expect(greeting.parameters.map(\.name) == ["client_encoding", "DateStyle", "integer_datetimes", "is_superuser", "server_encoding", "server_version",
                                                           "session_authorization", "TimeZone", "datashare_enabled", "external_database"])
                #expect(greeting.parameter("server_version") == "8.0.2")
                #expect(greeting.parameter("client_encoding") == "UNICODE" && greeting.parameter("server_encoding") == "UNICODE")
                #expect(greeting.parameter("session_authorization") == "puggle")
                #expect(greeting.parameter("DateStyle") == "ISO, MDY" && greeting.parameter("TimeZone") == "UTC")
                #expect(greeting.status == "I" && greeting.key.count == 4 && greeting.processID > 5000)
                #expect(await harness.waitFor { $0 == .signIn(endpoint: endpoint, user: "puggle", method: "md5", outcome: "ok") })
            }
            // The session runs on the server as the user's own role, in UTF-8, and the client's password never reaches it.
            let startup = try #require(harness.server.startups.first { $0["user"] == "puggle" })
            #expect(startup["database"] == "dev" && startup["client_encoding"] == "UTF8")
            #expect(!harness.server.events.contains(.password("Puggle-Test-1")))
        }
    }

    @Test("A wrong password, an unknown user and a user whose password is disabled are all asked with code 5 and refused alike")
    func md5Refusals() async throws {
        try await Harness.with { harness in
            for (user, password, outcome) in [("puggle", "wrong", "wrong password"), ("nobody", "Puggle-Test-1", "no such user"),
                                              ("puggle_iam", "anything", "the user's password is disabled")] {
                let client = try await harness.client()
                let signIn = try await client.signIn(.init(user: user, password: password))
                client.close()
                #expect(signIn.requests == [5])
                #expect(signIn.refusal?.value("S") == "FATAL" && signIn.refusal?.value("C") == "28000")
                #expect(signIn.refusal?.value("M") == "password authentication failed for user \"\(user)\"")
                #expect(await harness.waitFor { $0 == .signIn(endpoint: harness.cluster, user: user, method: "md5", outcome: outcome) })
            }
        }
    }

    @Test("A SHA-256 user signs in with code 13's digest exchange, and a wrong password is refused after it")
    func sha256SignIn() async throws {
        try await Harness.with { harness in
            let (client, greeting) = try await harness.signedIn(.init(user: "puggle_sha", password: "Puggle-Sha-1"))
            client.close()
            #expect(greeting.requests == [13, 0])
            #expect(greeting.parameter("session_authorization") == "puggle_sha")
            let wrong = try await harness.client()
            defer { wrong.close() }
            let refused = try await wrong.signIn(.init(user: "puggle_sha", password: "Puggle-Sha-2"))
            #expect(refused.requests == [13])
            #expect(refused.refusal?.value("C") == "28000")
            #expect(refused.refusal?.value("M") == "password authentication failed for user \"puggle_sha\"")
        }
    }

    @Test("Temporary credentials sign in with code 5, or code 3 when the stand-in asks in clear, as the database user they name, until they expire; not on another endpoint or database")
    func temporaryCredentials() async throws {
        for request in [RedshiftStandInConfiguration.TemporaryPasswordRequest.md5, .cleartext] {
            try await Harness.with({ $0.temporaryPasswordRequest = request }) { harness in
                let code: Int32 = request == .md5 ? 5 : 3
                let state = harness.standIn.state
                await state.issue(Self.credential(user: "IAM:puggle_iam", password: "temp-pw-1", sessionUser: "puggle_iam"))
                let (client, greeting) = try await harness.signedIn(.init(user: "IAM:puggle_iam", password: "temp-pw-1"))
                client.close()
                #expect(greeting.requests == [code, 0])
                #expect(greeting.parameter("session_authorization") == "puggle_iam")
                #expect(await harness.waitFor { $0 == .signIn(endpoint: harness.cluster, user: "IAM:puggle_iam", method: request == .md5 ? "md5" : "cleartext", outcome: "ok") })

                for (credentials, endpoint) in [(Client.Credentials(user: "IAM:puggle_iam", password: "temp-pw-2"), harness.cluster),
                                                (Client.Credentials(user: "IAM:puggle_iam", password: "temp-pw-1", database: "other"), harness.cluster),
                                                (Client.Credentials(user: "IAM:puggle_iam", password: "temp-pw-1"), harness.workgroup)] {
                    let refused = try await harness.client(endpoint)
                    let signIn = try await refused.signIn(credentials)
                    refused.close()
                    #expect(signIn.requests == [code])
                    #expect(signIn.refusal?.value("M") == "password authentication failed for user \"IAM:puggle_iam\"")
                }

                await state.expireCredentials()
                let expired = try await harness.client()
                let signIn = try await expired.signIn(.init(user: "IAM:puggle_iam", password: "temp-pw-1"))
                expired.close()
                #expect(signIn.refusal?.value("C") == "28000")
            }
        }
    }

    @Test("Credentials that create their user make the role on the server with its groups, marked as Redshift groups, and sign in as it; credentials for a user the server lacks are refused")
    func temporaryCredentialsCreatingUsers() async throws {
        try await Harness.with { harness in
            let state = harness.standIn.state
            await state.issue(Self.credential(user: "IAMA:newbie", password: "temp-pw-3", sessionUser: "newbie", createsUser: true, groups: ["puggle_readers"]))
            let (client, greeting) = try await harness.signedIn(.init(user: "IAMA:newbie", password: "temp-pw-3"))
            client.close()
            #expect(greeting.parameter("session_authorization") == "newbie")
            #expect(harness.server.queries.contains { $0.contains("newbie") && $0.contains("CREATE ROLE") })
            #expect(harness.server.queries.contains { $0.contains("GRANT") && $0.contains("puggle_readers") && $0.contains("newbie") })
            #expect(harness.server.queries.contains { $0.contains("CREATE ROLE \"puggle_readers\" NOLOGIN") && $0.contains("pg_standin.principal = 'group'") })
            // The user's own role signs in, unmarked: the stand-in's SQL takes it for a user.
            #expect(!harness.server.queries.contains { $0.contains("ALTER ROLE \"newbie\" SET pg_standin.principal") })
            #expect(await state.user(named: "newbie") != nil)

            await state.issue(Self.credential(user: "IAM:ghost", password: "temp-pw-4", sessionUser: "ghost"))
            let refused = try await harness.client()
            defer { refused.close() }
            let signIn = try await refused.signIn(.init(user: "IAM:ghost", password: "temp-pw-4"))
            #expect(signIn.refusal?.value("M") == "password authentication failed for user \"IAM:ghost\"")
        }
    }

    @Test("An identity provider's token signs in with code 14, with or without a trailing NUL, as namespace:user with its groups as roles, marked as such; anything else is refused in the providers' words")
    func tokenSignIn() async throws {
        try await Harness.with { harness in
            let token = harness.standIn.identityProviders.entraAccessToken(for: .alice)
            let parameters = [("idp_type", "AzureAD"), ("provider_name", "puggle_entra"), ("token_type", "ACCESS_TOKEN")]
            for endsWithNUL in [false, true] {
                var credentials = Client.Credentials(user: nil, token: token, parameters: parameters)
                credentials.tokenEndsWithNUL = endsWithNUL
                let (client, greeting) = try await harness.signedIn(credentials)
                client.close()
                #expect(greeting.requests == [14, 0])
                #expect(greeting.parameter("session_authorization") == "aad:alice@puggledb.test")
            }
            #expect(await harness.standIn.state.user(named: "aad:alice@puggledb.test") != nil)
            #expect(harness.server.queries.contains { $0.contains("GRANT") && $0.contains("aad:puggledb-analysts") })
            #expect(harness.server.queries.contains { $0.contains("CREATE ROLE \"aad:puggledb-analysts\" NOLOGIN") && $0.contains("pg_standin.principal = 'role'") })

            let refused = try await harness.client()
            defer { refused.close() }
            let signIn = try await refused.signIn(.init(user: nil, token: "not-a-token", parameters: parameters))
            #expect(signIn.requests == [14])
            #expect(signIn.refusal?.value("C") == "28000")
            #expect(signIn.refusal?.value("M") == "The identity provider token isn’t a JSON Web Token.")
        }
    }

    // MARK: Startup

    @Test("A startup is refused as Redshift refuses it: another protocol version, an unknown parameter, no user, an encoding other than UTF-8, too many sessions")
    func startupRefusals() async throws {
        try await Harness.with({ $0.maxConnections = 1 }) { harness in
            let versioned = try await harness.client()
            var writer = RedshiftStandInWireWriter()
            writer.int32(196_610)
            writer.string("user")
            writer.string("puggle")
            writer.int8(0)
            try await versioned.send(RedshiftStandInWireMessage(0, writer.bytes))
            let refusal = try await versioned.read()
            versioned.close()
            #expect(refusal.notice?.value("C") == "0A000")
            #expect(refusal.notice?.value("M") == "unsupported frontend protocol 3.2: server supports 3.0 to 3.0")

            for (credentials, code, message) in [
                (Client.Credentials(user: "puggle", password: "Puggle-Test-1", parameters: [("bogus_setting", "1")]), "42704",
                 "unrecognized configuration parameter \"bogus_setting\""),
                (Client.Credentials(user: nil, password: "Puggle-Test-1"), "28000", "no PostgreSQL user name specified in startup packet"),
                (Client.Credentials(user: "puggle", password: "Puggle-Test-1", parameters: [("client_encoding", "LATIN1")]), "22023",
                 "invalid value for parameter \"client_encoding\": \"LATIN1\""),
            ] {
                let client = try await harness.client()
                let signIn = try await client.signIn(credentials)
                client.close()
                #expect(signIn.requests.isEmpty)
                #expect(signIn.refusal?.value("C") == code && signIn.refusal?.value("M") == message)
            }

            let (first, _) = try await harness.signedIn()
            defer { first.close() }
            let second = try await harness.client()
            defer { second.close() }
            let crowded = try await second.signIn(.init(user: "puggle", password: "Puggle-Test-1"))
            #expect(crowded.refusal?.value("C") == "53300" && crowded.refusal?.value("M") == "sorry, too many clients already")
        }
    }

    @Test("Without its identity a front answers an SSLRequest with N, and a cluster that requires TLS refuses the plain sign-in in PostgreSQL's words")
    func tlsRequired() async throws {
        try await Harness.with({ $0.requiresTLS = true }) { harness in
            let client = try await harness.client()
            defer { client.close() }
            #expect(try await client.sslRequest() == "N")
            let signIn = try await client.signIn(.init(user: "puggle", password: "Puggle-Test-1"))
            #expect(signIn.requests.isEmpty)
            #expect(signIn.refusal?.value("C") == "28000")
            #expect(signIn.refusal?.value("M") == "no pg_hba.conf entry for host \"::ffff:127.0.0.1\", user \"puggle\", database \"dev\", SSL off")
        }
    }

    @Test("client_protocol_version is agreed up to the stand-in's highest level and reported as server_protocol_version; without it, or with the minimal profile, a session stays at level 0")
    func protocolLevels() async throws {
        try await Harness.with(server: Self.scripted, { $0.maxProtocolLevel = 2 }) { harness in
            for (requested, agreed) in [(0, 0), (1, 1), (2, 2), (3, 2)] {
                let (client, greeting) = try await harness.signedIn(protocolLevel: requested)
                defer { client.close() }
                #expect(greeting.parameter("server_protocol_version") == String(agreed))
                let messages = try await client.query("SELECT 1 AS n")
                let columns = try RedshiftStandInTestColumn.read(try #require(messages.first), level: agreed)
                #expect(columns.map(\.name) == ["n"])
                #expect(columns.first?.flags == (agreed >= 1 ? 0x1000 : nil))
            }
            let (client, greeting) = try await harness.signedIn()
            defer { client.close() }
            #expect(greeting.parameter("server_protocol_version") == nil)
            let description = try #require(try await client.query("SELECT 1 AS n").first)
            #expect(try RedshiftStandInTestColumn.read(description, level: 0).count == 1)
        }
        try await Harness.with(server: Self.scripted, { $0.parameterStatus = .minimal }) { harness in
            let (client, greeting) = try await harness.signedIn(protocolLevel: 3)
            defer { client.close() }
            #expect(greeting.parameters.map(\.description) == ["server_version=8.0.2", "client_encoding=UNICODE", "DateStyle=ISO, MDY"])
            let description = try #require(try await client.query("SELECT 1 AS n").first)
            #expect(try RedshiftStandInTestColumn.read(description, level: 0).count == 1)
        }
    }

    @Test("A paused cluster's endpoint turns a connection away before any sign-in, and says why in its events")
    func pausedCluster() async throws {
        try await Harness.with { harness in
            await #expect(throws: (any Error).self) {
                let client = try await harness.client(harness.pausedCluster)
                defer { client.close() }
                _ = try await client.signIn(.init(user: "puggle", password: "Puggle-Test-1"))
            }
            #expect(await harness.waitFor { $0 == .refused(endpoint: harness.pausedCluster, reason: "the cluster is paused") })
        }
    }

    // MARK: Relaying

    @Test("Simple queries relay to the server and back reshaped: Redshift's type OIDs, VARBYTE without \\x, SELECT without its count, errors with PostgreSQL 8.0's fields")
    func simpleQueries() async throws {
        try await Harness.with(server: Self.scripted) { harness in
            let (client, _) = try await harness.signedIn()
            defer { client.close() }
            let rows = try await client.query("SELECT doc, bytes, span FROM t")
            try #require(rows.map(\.kind) == ["T", "D", "C", "Z"])
            let columns = try RedshiftStandInTestColumn.read(rows[0], level: 0)
            #expect(columns.map(\.typeOID) == [4000, 6551, 1188])
            #expect(rows[1].values == ["{\"a\":1}", "6869", "1 year 2 mons"])
            #expect(rows[2].tag == "SELECT")
            #expect(try await client.query("INSERT INTO t VALUES (1)").compactMap(\.tag) == ["INSERT 0 1"])

            let failure = try await client.query("SELECT boom")
            #expect(failure.map(\.kind) == ["E", "Z"])
            let error = try #require(failure.first?.notice)
            #expect(error.value("C") == "42703" && error.value("M") == "column \"boom\" does not exist" && error.value("P") == "8")
            #expect(error.value("F") == "parse_relation.c" && error.value("L") == "3722" && error.value("R") == "errorMissingColumn")
            #expect(error.value("V") == nil && error.value("s") == nil && error.value("t") == nil)
        }
    }

    @Test("The extended protocol relays with Redshift's columns: the front's own Describe after Bind stays unseen, Execute's rows are reshaped, and an error skips to Sync")
    func extendedQueries() async throws {
        try await Harness.with(server: Self.scripted) { harness in
            let (client, _) = try await harness.signedIn(protocolLevel: 1)
            defer { client.close() }
            func run(_ sql: String, describing: Bool) async throws -> [RedshiftStandInWireMessage] {
                var messages = [RedshiftStandInWire.parse(name: "", sql: sql, parameterTypes: []), RedshiftStandInWire.bind(portal: "", statement: "")]
                if describing { messages.append(RedshiftStandInWire.describe("P", name: "")) }
                messages += [RedshiftStandInWire.execute(portal: ""), RedshiftStandInWire.sync]
                try await client.send(messages)
                return try await client.readUntilReady()
            }
            let described = try await run("SELECT doc, bytes, span FROM t", describing: true)
            try #require(described.map(\.kind) == ["1", "2", "T", "D", "C", "Z"])
            let columns = try RedshiftStandInTestColumn.read(described[2], level: 1)
            #expect(columns.map(\.typeOID) == [4000, 6551, 1188])
            #expect(columns.map(\.flags) == [0x1000, 0x1000, 0x1000])
            #expect(described[3].values == ["{\"a\":1}", "6869", "1 year 2 mons"])
            #expect(described[4].tag == "SELECT")

            let quiet = try await run("SELECT doc, bytes, span FROM t", describing: false)
            try #require(quiet.map(\.kind) == ["1", "2", "D", "C", "Z"])
            #expect(quiet[2].values == ["{\"a\":1}", "6869", "1 year 2 mons"])

            let failed = try await run("SELECT boom", describing: true)
            try #require(failed.map(\.kind) == ["1", "2", "n", "E", "Z"])
            #expect(failed[3].notice?.value("C") == "42703")

            let unparsed = try await run("SELECT 1; SELECT 2", describing: true)
            #expect(unparsed.map(\.kind) == ["E", "Z"])
            #expect(unparsed.first?.notice?.value("C") == "42601")

            try await client.send(RedshiftStandInWire.parse(name: "s1", sql: "SELECT doc FROM t", parameterTypes: []), RedshiftStandInWire.describe("S", name: "s1"),
                                  RedshiftStandInWire.close("S", name: "s1"), RedshiftStandInWire.sync)
            #expect(try await client.readUntilReady().map(\.kind) == ["1", "t", "n", "3", "Z"])

            // Still in step afterwards.
            #expect(try await client.query("SELECT 1 AS n").map(\.kind) == ["T", "D", "C", "Z"])
        }
    }

    @Test("A function call through the protocol, and COPY data the server asks the client for, are refused in a sentence while the session goes on; notifications never reach the client")
    func refusedMessages() async throws {
        // The statements reach the server as written, whatever the stand-in's SQL would do with them.
        let asWritten: @Sendable (String, RedshiftStandInSQLSession) -> RedshiftStandInRewrite = { text, _ in
            .forward(RedshiftStandInForward(sql: text, statements: [RedshiftStandInStatement(sql: text, logText: text)]))
        }
        try await Harness.with(server: Self.scripted, rewrite: asWritten) { harness in
            let (client, _) = try await harness.signedIn()
            defer { client.close() }
            var call = RedshiftStandInWireWriter()
            call.int32(1234)
            call.int16(0)
            call.int16(0)
            call.int16(0)
            try await client.send(call.message("F"))
            let refused = try await client.readUntilReady()
            #expect(refused.map(\.kind) == ["E", "Z"])
            #expect(refused.first?.notice?.value("C") == "0A000")

            let copy = try await client.query("COPY t FROM STDIN")
            #expect(copy.map(\.kind) == ["E", "Z"])
            #expect(copy.first?.notice?.value("M")?.contains(RedshiftStandInRelay.copyRefusal) == true)
            #expect(await harness.waitForServer { $0 == .copyFail(RedshiftStandInRelay.copyRefusal) })

            _ = try await client.query("LISTEN puggle_channel")
            harness.server.notify("puggle_channel", payload: "hello")
            let after = try await client.query("SELECT 1 AS n")
            #expect(!after.contains { $0.kind == "A" })
            #expect(after.map(\.kind) == ["T", "D", "C", "Z"])
        }
    }

    @Test("COPY from the client is refused in Redshift's words, alone or after other statements and inside a transaction block, never reported done, and the session goes on")
    func copyFromClient() async throws {
        try await Harness.with(server: Self.scripted) { harness in
            let (client, _) = try await harness.signedIn()
            defer { client.close() }
            // The rule's own words, which a live round against Redshift may change.
            let sentence = try #require(RedshiftStandInRules.copySource.message)
            let alone = try await client.query("COPY t FROM STDIN")
            #expect(alone.map(\.kind) == ["E", "Z"])
            #expect(alone.first?.notice?.value("C") == RedshiftStandInRules.copySource.code && alone.first?.notice?.message == sentence)
            let after = try await client.query("SELECT 1 AS n; COPY t FROM STDIN")
            #expect(after.map(\.kind) == ["T", "D", "C", "E", "Z"])
            #expect(after.first { $0.kind == "E" }?.notice?.message == sentence)
            #expect(try await client.query("BEGIN").last?.body == [UInt8(ascii: "T")])
            let inBlock = try await client.query("COPY t FROM STDIN")
            #expect(inBlock.map(\.kind) == ["E", "Z"] && inBlock.first?.notice?.message == sentence && inBlock.last?.body == [UInt8(ascii: "E")])
            _ = try await client.query("ROLLBACK")
            #expect(!harness.server.queries.contains("COPY t FROM STDIN"))
            #expect(try await client.query("SELECT 1 AS n").map(\.kind) == ["T", "D", "C", "Z"])
        }
    }

    // MARK: Cancel and ending

    @Test("A cancel request with the session's process ID and key reaches the server session running the query; one with the wrong key doesn't")
    func cancelRequests() async throws {
        try await Harness.with(server: Self.scripted) { harness in
            let (client, greeting) = try await harness.signedIn()
            defer { client.close() }
            try await client.send(RedshiftStandInWire.query("SELECT pg_sleep(30)"))
            #expect(await harness.waitForServer { $0 == .query("SELECT pg_sleep(30)") })

            let wrong = try await harness.client()
            try await wrong.send(RedshiftStandInWire.cancelRequest(processID: greeting.processID, key: greeting.key.map { $0 ^ 0xFF }))
            wrong.close()
            let canceller = try await harness.client()
            try await canceller.send(RedshiftStandInWire.cancelRequest(processID: greeting.processID, key: greeting.key))
            canceller.close()
            #expect(await harness.waitForServer { $0 == .cancel(processID: greeting.processID) })
            let messages = try await client.readUntilReady()
            #expect(messages.first?.notice?.value("C") == "57014")
            #expect(messages.last?.kind == "Z")
            #expect(harness.server.events.filter { if case .cancel = $0 { true } else { false } }.count == 1)
        }
    }

    @Test("Ending every session, as a reboot does, sends each client FATAL 57P01 and closes it; a server session that ends takes its client's with it")
    func endingSessions() async throws {
        try await Harness.with(server: Self.scripted) { harness in
            let (client, _) = try await harness.signedIn()
            defer { client.close() }
            await harness.standIn.endAllSessions()
            let ended = try await client.read()
            #expect(ended.notice?.value("S") == "FATAL" && ended.notice?.value("C") == "57P01")
            #expect(ended.notice?.value("M") == "terminating connection due to administrator command")
            await #expect(throws: (any Error).self) { _ = try await client.read(timeout: 5) }
            #expect(await harness.waitFor { if case .sessionEnded(_, "puggle", _) = $0 { true } else { false } })

            let (other, greeting) = try await harness.signedIn()
            defer { other.close() }
            harness.server.terminate(processID: greeting.processID)
            let terminated = try await other.read()
            #expect(terminated.notice?.value("C") == "57P01")
            await #expect(throws: (any Error).self) { _ = try await other.read(timeout: 5) }
        }
    }

    @Test("Setting the server up leaves alone a database that has this setup, skips one dropped after the list of databases was read, whether the server refuses to connect to it or ends the setup's connection there as a forced drop does, and still fails on one that's there")
    func setUpWithDatabasesGoing() async throws {
        // The databases the server lists. "current" has this setup; "gone" was dropped before the setup reached it; "going"
        // is dropped while the setup runs there, ending its connection, and the drop is done before the next connection;
        // "broken" fails the setup's SQL and "closed" takes no connections, though both are there.
        let listed = OSAllocatedUnfairLock<[String]>(initialState: ["current", "gone", "going", "kept"])
        let server = OSAllocatedUnfairLock<ScriptedPostgresServer?>(initialState: nil)
        // The database of the connection opening or running now, since the setup opens one at a time, and how many there were.
        let latest: @Sendable () -> (database: String?, count: Int) = {
            let startups = server.withLock { $0 }?.startups ?? []
            let database = startups.last?["database"]
            return (database, startups.filter { $0["database"] == database }.count)
        }
        let scripted = try await ScriptedPostgresServer.start { settings in
            settings.startupRefusal = {
                switch latest() {
                case ("gone"?, _), ("going"?, 2...): PGNotice(severity: "FATAL", code: "3D000", message: "database does not exist")
                case ("closed"?, _): PGNotice(severity: "FATAL", code: "55000", message: "database \"closed\" is not currently accepting connections")
                default: nil
                }
            }
            settings.respond = { sql, _ in
                if sql.hasPrefix("SELECT datname FROM pg_catalog.pg_database WHERE NOT datistemplate") {
                    return .text(["datname"], listed.withLock { $0 }.map { [$0] })
                }
                if sql.contains("obj_description"), latest().database == "current" {
                    return .text(["obj_description"], [[RedshiftStandInSetupSQL.fingerprint]])
                }
                switch latest().database {
                case "going"?: return .error(PGNotice(severity: "FATAL", code: "57P01", message: "terminating connection due to administrator command"))
                case "broken"?: return .error(PGNotice(severity: "ERROR", code: "XX000", message: "the setup's SQL failed"))
                default: return .command("SELECT 0")
                }
            }
        }
        server.withLock { $0 = scripted }
        defer { scripted.stop() }
        let configuration = RedshiftStandInConfiguration(backend: .init(host: "127.0.0.1", port: Int(scripted.port), user: "postgres", password: "scripted"),
                                                         identity: nil, requiresTLS: false)
        let backend = RedshiftStandInBackend(server: configuration.backend)
        try await backend.setUp(configuration)
        let opened = scripted.startups.compactMap { $0["database"] }
        // One look at "current"; one try at "gone"; one at "going" and another, refused, after its connection ended; a look
        // at "kept", then every part of the setup.
        #expect(opened.filter { $0 == "current" }.count == 1)
        #expect(opened.filter { $0 == "gone" }.count == 1)
        #expect(opened.filter { $0 == "going" }.count == 2)
        #expect(opened.filter { $0 == "kept" }.count == opened.filter { $0 == "template1" }.count - 2)

        for (database, code) in [("broken", "XX000"), ("closed", "55000")] {
            listed.withLock { $0 = [database] }
            do {
                try await backend.setUp(configuration)
                Issue.record("The setup went on past \(database), which is still there")
            } catch let refusal as RedshiftStandInBackendRefusal {
                #expect(refusal.notice.sqlState == code, "\(database)")
            }
        }
        await backend.close()
    }

    @Test("Before a client's DROP DATABASE, the front's own connections kept to that database are closed and its types forgotten, so they don't keep the server from dropping it")
    func letGoOfDatabase() async throws {
        let scripted = try await ScriptedPostgresServer.start { settings in
            settings.respond = { sql, _ in RedshiftStandInScriptedTypes.reply(sql) ?? .command("SELECT 0") }
        }
        defer { scripted.stop() }
        let backend = RedshiftStandInBackend(server: .init(host: "127.0.0.1", port: Int(scripted.port), user: "postgres", password: "scripted"))
        // The front reads a session's types on a connection it keeps, as it does when a session signs in to the database.
        _ = await backend.typeMap(for: "other")
        let typeQueries = scripted.queries.count
        #expect(scripted.startups.filter { $0["database"] == "other" }.count == 1 && !scripted.events.contains(.terminate))

        await backend.letGo(of: "other")
        let deadline = ContinuousClock.now + .seconds(5)
        while !scripted.events.contains(.terminate), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(scripted.events.contains(.terminate))
        // Read again from a new connection when the session's database is made again.
        _ = await backend.typeMap(for: "other")
        #expect(scripted.queries.count > typeQueries && scripted.startups.filter { $0["database"] == "other" }.count == 2)
        await backend.close()
    }
}
