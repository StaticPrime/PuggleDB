import Foundation
import Testing
@testable import PuggleDBKit

/// The client against the scripted server: the startup, every sign-in, errors, notices and notifications, both query
/// protocols, portals and row limits, COPY and cancel requests.
@Suite("PostgreSQL protocol", .timeLimit(.minutes(1)))
struct PGProtocolTests {
    private func connect(_ server: ScriptedPostgresServer, password: String? = nil, auth: PostgresAuthMethod = .password,
                         connector: PostgresClientConnector = .scripted(), _ configure: (inout PostgresProfile) -> Void = { _ in }) async throws -> any PostgresSession {
        try await connector.connect(PostgresConnectionRequest(profile: server.profile(auth: auth, configure), secrets: ConnectionSecrets(password: password)))
    }

    private func connectError(_ server: ScriptedPostgresServer, password: String? = nil, auth: PostgresAuthMethod = .password,
                              connector: PostgresClientConnector = .scripted(), _ configure: (inout PostgresProfile) -> Void = { _ in }) async -> DatabaseError? {
        do {
            let session = try await connect(server, password: password, auth: auth, connector: connector, configure)
            await session.disconnect()
            return nil
        } catch {
            return error as? DatabaseError
        }
    }

    // MARK: Startup

    @Test("The startup names the user, database and app, asks for UTF-8, ISO dates and strings that keep backslashes, and passes the profile's settings in options")
    func startupParameters() async throws {
        let server = try await ScriptedPostgresServer.start()
        defer { server.stop() }
        let session = try await connect(server) { profile in
            profile.searchPath = "sales, public"
            profile.statementTimeoutSeconds = 30
            profile.isReadOnly = true
            profile.extraParameters["options"] = "-c geqo=off"
        }
        #expect(server.startups.first == [
            "user": "alice", "database": "postgres", "application_name": "PuggleDB 9.9.9", "client_encoding": "UTF8", "DateStyle": "ISO",
            "standard_conforming_strings": "on",
            "options": #"-c search_path=sales,\ public -c statement_timeout=30s -c geqo=off -c default_transaction_read_only=on"#,
        ])
        #expect(session.user == "alice")
        #expect(session.serverVersion == PGServerVersion(number: 170_002, text: "17.2"))
        let connection = try await session.openConnection(to: "shop")
        #expect(connection.processID > 5_000)
        #expect(connection.database == "shop")
        #expect(await connection.parameters["client_encoding"] == "UTF8")
        #expect(await connection.parameters["DateStyle"] == "ISO, MDY")
        #expect(await connection.transactionStatus == .idle)
        await connection.close()
        await session.disconnect()

        let named = try await connect(server) { $0.applicationName = "Nightly report" }
        #expect(server.startups.last?["application_name"] == "Nightly report")
        #expect(server.startups.last?["options"] == nil)
        await named.disconnect()
    }

    @Test("A profile without a user signs in as the Mac's user, as PostgreSQL's own client does")
    func defaultUser() async throws {
        let server = try await ScriptedPostgresServer.start()
        defer { server.stop() }
        let session = try await connect(server) { $0.username = "" }
        #expect(server.startups.first?["user"] == NSUserName())
        await session.disconnect()
    }

    // MARK: Sign-in

    @Test("A plain password is sent when the server asks for one, and a wrong one is refused with a sentence")
    func cleartext() async throws {
        let server = try await ScriptedPostgresServer.start { $0.auth = .cleartext(password: "pug") }
        defer { server.stop() }
        let steps = StepLog()
        _ = try await PostgresClientConnector.scripted().test(PostgresConnectionRequest(profile: server.profile(), secrets: ConnectionSecrets(password: "pug"))) {
            steps.append($0)
        }
        #expect(server.events.contains(.password("pug")))
        #expect(steps.entries.contains(ConnectionTestStep(kind: .authenticating, outcome: .succeeded, detail: "Signed in as alice with a password.")))
        #expect(await connectError(server, password: "nope") == .configuration(
            message: "The server refused the password for alice: it’s wrong, or alice can’t sign in with a password."
        ))
        #expect(await connectError(server) == .configuration(message: "The server asks for the password for alice. Enter it in the connection’s settings."))
    }

    @Test("MD5 sign-in sends the salted hash, never the password")
    func md5() async throws {
        let server = try await ScriptedPostgresServer.start { $0.auth = .md5(password: "pug") }
        defer { server.stop() }
        let session = try await connect(server, password: "pug")
        #expect(server.events.contains(.password(PGMD5.response(user: "alice", password: "pug", salt: [1, 2, 3, 4]))))
        #expect(!server.events.contains(.password("pug")))
        await session.disconnect()
        #expect(await connectError(server, password: "wrong")?.errorDescription?.hasPrefix("The server refused the password for alice") == true)
    }

    @Test("SCRAM-SHA-256 signs in, checks the server's proof, and refuses a wrong password")
    func scram() async throws {
        let server = try await ScriptedPostgresServer.start { $0.auth = .scram(password: "pug ﬁ") }
        defer { server.stop() }
        // SASLprep: the ligature is the same password as "fi".
        let session = try await connect(server, password: "pug fi")
        #expect(server.events.contains(.saslMechanism("SCRAM-SHA-256")))
        await session.disconnect()
        #expect(await connectError(server, password: "wrong") == .configuration(
            message: "The server refused the password for alice: it’s wrong, or alice can’t sign in with a password."
        ))

        let impostor = try await ScriptedPostgresServer.start {
            $0.auth = .scram(password: "pug")
            $0.tampersServerSignature = true
        }
        defer { impostor.stop() }
        #expect(await connectError(impostor, password: "pug") == .connection(
            message: "127.0.0.1:\(impostor.port) couldn’t prove it knows alice’s password, so PuggleDB stopped signing in. Someone may be posing as the server."
        ))
        let weak = try await ScriptedPostgresServer.start { $0.auth = .scram(password: "pug", iterations: 1_000) }
        defer { weak.stop() }
        #expect(await connectError(weak, password: "pug")?.errorDescription?.contains("only 1000 SCRAM iterations") == true)
    }

    @Test("A sign-in the profile can't give is refused before anything secret is sent")
    func mismatchedMethods() async throws {
        let password = try await ScriptedPostgresServer.start { $0.auth = .scram(password: "pug") }
        defer { password.stop() }
        #expect(await connectError(password, auth: .none) == .configuration(
            message: "The server asks for a SCRAM password for alice. Choose Password as the sign-in method and enter it."
        ))
        #expect(await connectError(password, auth: .kerberos, connector: .scripted(kerberos: ScriptedKerberos()))?.errorDescription?
            .hasPrefix("The server asks for a SCRAM password for alice instead of Kerberos.") == true)
        let gss = try await ScriptedPostgresServer.start { $0.auth = .gss }
        defer { gss.stop() }
        #expect(await connectError(gss, password: "pug") == .configuration(
            message: "The server asks for Kerberos (GSSAPI) sign-in for alice. Choose Kerberos as the sign-in method."
        ))
        let unknown = try await ScriptedPostgresServer.start { $0.auth = .sasl(["OAUTHBEARER"]) }
        defer { unknown.stop() }
        #expect(await connectError(unknown, password: "pug") == .configuration(message: "The server asks for sign-in with OAUTHBEARER, which PuggleDB doesn’t support."))
    }

    @Test("Kerberos signs in with the Mac's ticket for postgres@host, or the principal the user name gives")
    func kerberos() async throws {
        let server = try await ScriptedPostgresServer.start { $0.auth = .gss }
        defer { server.stop() }
        let kerberos = ScriptedKerberos()
        let steps = StepLog()
        _ = try await PostgresClientConnector.scripted(kerberos: kerberos).test(PostgresConnectionRequest(
            profile: server.profile(auth: .kerberos), secrets: ConnectionSecrets()
        )) { steps.append($0) }
        #expect(server.events.contains(.gssToken(Array("client-token".utf8))))
        #expect(kerberos.requests.first?.user == "")
        #expect(kerberos.requests.first?.service == KerberosServicePrincipal(service: "postgres", host: "127.0.0.1"))
        #expect(steps.entries.contains(ConnectionTestStep(kind: .authenticating, outcome: .succeeded, detail: "Signed in as alice with Kerberos.")))

        let named = ScriptedKerberos()
        let session = try await connect(server, auth: .kerberos, connector: .scripted(kerberos: named)) { profile in
            profile.username = "alice@EXAMPLE.COM"
            profile.kerberosServiceName = "pgsql"
        }
        #expect(named.requests.first?.user == "alice@EXAMPLE.COM")
        #expect(named.requests.first?.service == KerberosServicePrincipal(service: "pgsql", host: "127.0.0.1"))
        await session.disconnect()

        let expired = ScriptedKerberos(failure: KerberosError(operation: .credentials, major: KerberosError.credentialsExpired, minor: 0, detail: ""))
        #expect(await connectError(server, auth: .kerberos, connector: .scripted(kerberos: expired)) == .configuration(
            message: "The Kerberos ticket for alice has expired: sign in again with Ticket Viewer or kinit."
        ))
    }

    @Test("AWS IAM signs a token for the host and user as the password, over TLS, with the profile's key or the environment's")
    func awsIAM() async throws {
        let server = try await ScriptedPostgresServer.start {
            $0.offersTLS = true
            $0.auth = .cleartext(password: "never-matches")
        }
        defer { server.stop() }
        let date = try #require(ISO8601DateFormatter().date(from: "2026-11-28T12:00:00Z"))
        let connector = PostgresClientConnector.scripted(environment: ["AWS_ACCESS_KEY_ID": "AKIAENV", "AWS_SECRET_ACCESS_KEY": "secret"], now: date)
        _ = await connectError(server, password: "the-secret-key", auth: .awsIAM, connector: connector) { profile in
            profile.sslMode = .require
            profile.awsRegion = "eu-central-1"
            profile.awsAccessKeyID = "AKIAPROFILE"
        }
        let token = try #require(server.events.compactMap { if case .password(let text) = $0 { text } else { nil } }.first)
        let credentials = AWSCredentials(accessKeyID: "AKIAPROFILE", secretAccessKey: "the-secret-key")
        #expect(token == PGRDSAuthToken.make(host: "127.0.0.1", port: Int(server.port), user: "alice", region: "eu-central-1", credentials: credentials, date: date))
        #expect(token.contains("X-Amz-Credential=AKIAPROFILE%2F20261128%2Feu-central-1%2Frds-db%2Faws4_request"))

        _ = await connectError(server, auth: .awsIAM, connector: connector) { profile in
            profile.sslMode = .require
            profile.awsRegion = "eu-central-1"
        }
        #expect(server.events.compactMap { if case .password(let text) = $0 { text } else { nil } }.last?.contains("X-Amz-Credential=AKIAENV%2F") == true)

        #expect(await connectError(server, auth: .awsIAM, connector: connector) { $0.sslMode = .require } == .configuration(
            message: "Enter the AWS region for 127.0.0.1: its name doesn’t say which region it’s in."
        ))
        #expect(await connectError(server, auth: .awsIAM, connector: connector) { $0.sslMode = .disable }?.errorDescription?
            .hasPrefix("AWS IAM sign-in sends a token that works like a password, so it needs TLS.") == true)
        #expect(await connectError(server, auth: .awsIAM, connector: .scripted()) { profile in
            profile.sslMode = .require
            profile.awsRegion = "us-east-1"
        }?.errorDescription?.hasPrefix("Enter the AWS access key ID and secret access key") == true)
        #expect(await connectError(server, auth: .awsIAM, connector: .scripted()) { profile in
            profile.sslMode = .require
            profile.awsRegion = "us-east-1"
            profile.awsAccessKeyID = "AKIAPROFILE"
        } == .configuration(message: "Enter the secret access key that goes with the access key ID AKIA…."))
    }

    @Test("AWS IAM with the SSL mode prefer stops before the token when the server takes no TLS, whatever sign-in it asks for, and after a server that refuses the encrypted startup: catches the token sent in clear text when prefer goes on without TLS")
    func awsIAMWithoutTLS() async throws {
        let stopped = DatabaseError.configuration(
            message: "The server took no TLS, and PuggleDB sends an AWS IAM token only over TLS. Turn TLS on in the server’s settings (ssl = on), or choose the SSL mode require to see why it wasn’t used."
        )
        func prefer(_ profile: inout PostgresProfile) {
            profile.sslMode = .prefer
            profile.awsRegion = "eu-central-1"
            profile.awsAccessKeyID = "AKIAPROFILE"
        }
        // Answers the SSLRequest with N.
        for auth in [ScriptedPostgresServer.Auth.cleartext(password: "never-matches"), .md5(password: "never-matches"), .scram(password: "never-matches")] {
            let server = try await ScriptedPostgresServer.start { $0.auth = auth }
            defer { server.stop() }
            #expect(await connectError(server, password: "the-secret-key", auth: .awsIAM, prefer) == stopped, "\(auth)")
            #expect(server.events.first == .sslRequest && server.startups.count == 1, "\(auth)")
            #expect(!server.events.contains { if case .password = $0 { true } else if case .saslMechanism = $0 { true } else { false } }, "\(auth)")
        }
        // Takes TLS, refuses the encrypted startup (hostnossl), so prefer tries again without TLS.
        let hostnossl = try await ScriptedPostgresServer.start {
            $0.offersTLS = true
            $0.refusesTLS = true
            $0.auth = .cleartext(password: "never-matches")
        }
        defer { hostnossl.stop() }
        #expect(await connectError(hostnossl, password: "the-secret-key", auth: .awsIAM, prefer) == stopped)
        #expect(hostnossl.startups.count == 2)
        #expect(!hostnossl.events.contains { if case .password = $0 { true } else { false } })
    }

    @Test("A refused startup reads by its SQLSTATE", arguments: [
        ("3D000", "database \"shop\" does not exist", DatabaseError.configuration(message: "There’s no database postgres on 127.0.0.1:PORT. Check the database name.")),
        ("57P03", "the database system is starting up",
         DatabaseError.connection(message: "127.0.0.1:PORT isn’t taking connections right now (the database system is starting up). Try again in a moment.")),
        ("53300", "sorry, too many clients already",
         DatabaseError.connection(message: "127.0.0.1:PORT has no room for another connection (sorry, too many clients already). Close some connections, or raise max_connections on the server.")),
        ("42501", "permission denied for database \"postgres\"",
         DatabaseError.configuration(message: "alice isn’t allowed to connect to postgres: permission denied for database \"postgres\".")),
        ("28000", "role \"alice\" does not exist", DatabaseError.configuration(message: "The server refused to sign in alice: role \"alice\" does not exist.")),
        ("XX000", "something broke", DatabaseError.connection(message: "127.0.0.1:PORT refused the connection: something broke (SQLSTATE XX000).")),
    ])
    func startupErrors(_ code: String, _ message: String, _ expected: DatabaseError) async throws {
        let server = try await ScriptedPostgresServer.start { $0.startupError = PGNotice(severity: "FATAL", code: code, message: message) }
        defer { server.stop() }
        let error = await connectError(server)
        #expect(error?.errorDescription == expected.errorDescription?.replacingOccurrences(of: "PORT", with: String(server.port)))
        #expect(error?.isConnectionFailure == expected.isConnectionFailure)
    }

    @Test("A server that never answers the startup times out with a sentence")
    func startupTimeout() async throws {
        let silent = try await TestSilentServer.start()
        defer { silent.stop() }
        let profile = PostgresProfile(hosts: [PostgresHost(host: "127.0.0.1", port: Int(silent.port))], username: "alice", sslMode: .disable, connectTimeoutSeconds: 2)
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: DatabaseError.connection(message: "127.0.0.1:\(silent.port) didn’t finish signing in within 2 seconds.")) {
            _ = try await PostgresClientConnector.scripted().connect(PostgresConnectionRequest(profile: profile, secrets: ConnectionSecrets()))
        }
        // Long enough for a busy Mac.
        #expect(start.duration(to: clock.now) < .seconds(20))
    }

    // MARK: Statements

    @Test("A type's name comes from the database whose result holds it: three databases with one OID for three types, two of them named alike but for how an accent is written, each get their own, looked up once each: catches a name looked up in one database shown for another's column")
    func typeNamesPerDatabase() async throws {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        let server = try await ScriptedPostgresServer.start { settings in
            settings.typeNamesByDatabase = [ScalarName(composed): [16_390: "public.mood"], ScalarName(decomposed): [16_390: "public.color"],
                                            ScalarName("postgres"): [16_390: "public.size"]]
            settings.respond = { sql, _ in
                sql == "SELECT v" ? .rows(columns: [.init(name: "v", type: 16_390)], rows: [["x"]]) : .command("SELECT 0")
            }
        }
        defer { server.stop() }
        let session = try await connect(server)
        for (database, name) in [(composed, "public.mood"), (decomposed, "public.color"), ("postgres", "public.size"), (composed, "public.mood"),
                                 (decomposed, "public.color")] {
            #expect(try await session.query("SELECT v", in: database).columns.first?.typeName == name, "\(Array(database.utf8))")
            let streamed = LockedValue<[PGColumn]>([])
            _ = try await session.withConnection(to: database) { connection in
                try await connection.stream("SELECT v", parameters: [], batchSize: 10, columns: { streamed.set($0) }, rows: { _ in })
            }
            #expect(streamed.value.first?.typeName == name, "streamed, \(Array(database.utf8))")
        }
        #expect(server.queries.filter { $0.contains("format_type") }.count == 3)
        await session.disconnect()
    }

    @Test("A script returns each statement's result, with type names, looked up once per session for types the session doesn't know")
    func simpleQueries() async throws {
        let server = try await ScriptedPostgresServer.start { settings in
            settings.typeNames = [16_390: "public.mood"]
            settings.respond = { sql, _ in
                switch sql {
                case "SELECT 1": .rows(columns: [.init(name: "n", type: PGTypeOID.int4)], rows: [["1"]])
                case "SELECT mood": .rows(columns: [.init(name: "m", type: 16_390), .init(name: "v", type: PGTypeOID.varchar, modifier: 14)], rows: [["happy", nil]])
                case "INSERT x": .command("INSERT 0 3")
                default: .command("SELECT 0")
                }
            }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let results = try await session.execute("SELECT 1; SELECT mood; INSERT x", in: "postgres")
        #expect(results.map(\.commandTag) == ["SELECT 1", "SELECT 1", "INSERT 0 3"])
        #expect(results[0].columns.map(\.typeName) == ["integer"])
        #expect(results[1].columns.map(\.typeName) == ["public.mood", "???(10)"])
        #expect(results[1].rows == [["happy", nil]])
        #expect(results[1].value("m", in: results[1].rows[0]) == "happy")
        #expect(results[2].columns.isEmpty)
        #expect(results[2].rowCount == 3)
        let lookups = server.queries.filter { $0.contains("format_type") }.count
        _ = try await session.execute("SELECT mood", in: "postgres")
        #expect(server.queries.filter { $0.contains("format_type") }.count == lookups)
        #expect(try await session.execute("", in: "postgres").isEmpty)
        await session.disconnect()
    }

    @Test("In a transaction, the type lookup runs in a savepoint, so even a failed lookup leaves the transaction as it was")
    func lookupInTransaction() async throws {
        for fails in [false, true] {
            let server = try await ScriptedPostgresServer.start { settings in
                settings.typeNames = [16_390: "public.mood"]
                settings.failsTypeLookups = fails
                settings.respond = { _, _ in .rows(columns: [.init(name: "m", type: 16_390)], rows: [["happy"]]) }
            }
            defer { server.stop() }
            let session = try await connect(server)
            let connection = try await session.openConnection(to: "postgres")
            _ = try await connection.execute("BEGIN")
            let result = try await connection.query("SELECT mood")
            #expect(result.columns.first?.typeName == (fails ? "" : "public.mood"))
            #expect(await connection.transactionStatus == .inTransaction)
            #expect(server.queries.contains { $0.hasPrefix("SAVEPOINT puggledb_type_names; SELECT t.o, t.m, pg_catalog.format_type") })
            #expect(server.queries.contains("ROLLBACK TO SAVEPOINT puggledb_type_names; RELEASE SAVEPOINT puggledb_type_names") == fails)
            await connection.close()
            await session.disconnect()
        }
    }

    @Test("An error stops a script and throws every field; the connection goes on")
    func errors() async throws {
        let failure = PGNotice(severity: "ERROR", code: "42P01", message: "relation \"nope\" does not exist", position: 15, table: "nope")
        let server = try await ScriptedPostgresServer.start { settings in
            settings.respond = { sql, _ in sql == "SELECT nope" ? .error(failure) : .text(["n"], [["1"]]) }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let connection = try await session.openConnection(to: "postgres")
        await #expect(throws: PGError(PGNotice(severity: "ERROR", code: "42P01", message: "relation \"nope\" does not exist", position: 15, table: "nope",
                                               localizedSeverity: "ERROR"))) {
            _ = try await connection.execute("SELECT 1; SELECT nope; SELECT 2")
        }
        #expect(try await connection.query("SELECT 1").rows == [["1"]])
        await connection.close()
        await session.disconnect()
    }

    @Test("Transactions: BEGIN opens one, an error fails it, ROLLBACK ends it")
    func transactions() async throws {
        let server = try await ScriptedPostgresServer.start { settings in
            settings.respond = { sql, _ in sql == "SELECT oops" ? .error(PGNotice(severity: "ERROR", code: "22012", message: "division by zero")) : .text(["n"], [["1"]]) }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let connection = try await session.openConnection(to: "postgres")
        _ = try await connection.execute("BEGIN")
        #expect(await connection.transactionStatus == .inTransaction)
        await #expect(throws: PGError.self) { _ = try await connection.execute("SELECT oops") }
        #expect(await connection.transactionStatus == .failed)
        _ = try await connection.execute("ROLLBACK")
        #expect(await connection.transactionStatus == .idle)
        await connection.close()
        await session.disconnect()
    }

    @Test("Parameters go through the extended protocol as text, NULL as NULL")
    func parameters() async throws {
        let server = try await ScriptedPostgresServer.start { settings in
            settings.respond = { _, parameters in .text(["echo"], parameters.map { [$0] }) }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let result = try await session.query("SELECT $1, $2, $3", parameters: ["42", nil, "ünïcode"], in: "postgres")
        #expect(result.rows == [["42"], [nil], ["ünïcode"]])
        #expect(server.events.contains(.parse(name: "", sql: "SELECT $1, $2, $3")))
        #expect(server.events.contains(.bind(portal: "", parameters: ["42", nil, "ünïcode"])))
        #expect(server.events.contains(.execute(portal: "", maxRows: 0)))
        await #expect(throws: DatabaseError.self) { _ = try await session.execute("SELECT '\0'", in: "postgres") }
        await session.disconnect()
    }

    @Test("A row limit executes the portal for that many rows, then closes it; a script falls back to the simple protocol")
    func rowLimits() async throws {
        let server = try await ScriptedPostgresServer.start { settings in
            settings.respond = { _, _ in .text(["n"], (1...100).map { [String($0)] }) }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let limited = try await session.execute("SELECT n", parameters: [], in: "postgres", options: PGExecuteOptions(maxRows: 10))
        #expect(limited.count == 1)
        #expect(limited[0].rows.count == 10)
        #expect(limited[0].commandTag == "")
        #expect(limited[0].rowCount == nil)
        let events = server.events
        let execute = try #require(events.lastIndex(of: .execute(portal: "", maxRows: 10)))
        #expect(events[execute...].contains(.close("")))
        let all = try await session.execute("SELECT n", parameters: [], in: "postgres", options: PGExecuteOptions(maxRows: 500))
        #expect(all[0].rows.count == 100)
        #expect(all[0].commandTag == "SELECT 100")
        let script = try await session.execute("SELECT n; SELECT n", parameters: [], in: "postgres", options: PGExecuteOptions(maxRows: 5))
        #expect(script.map(\.rows.count) == [5, 5])
        #expect(script.map(\.commandTag) == ["SELECT 100", "SELECT 100"])
        await session.disconnect()
    }

    @Test("Streaming hands over the columns first, then each batch as it arrives, with the total in the tag")
    func streaming() async throws {
        let server = try await ScriptedPostgresServer.start { settings in
            settings.typeNames = [16_390: "public.mood"]
            settings.respond = { _, _ in
                .rows(columns: [.init(name: "n", type: PGTypeOID.int4), .init(name: "m", type: 16_390)], rows: (1...25).map { [String($0), "ok"] })
            }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let order = LockedValue<[String]>([])
        let tag = try await session.withConnection(to: "postgres") { connection in
            try await connection.stream("SELECT n, m FROM t", parameters: [], batchSize: 10, columns: { columns in
                order.withLock { $0.append("columns " + columns.map(\.typeName).joined(separator: ",")) }
            }, rows: { rows in
                order.withLock { $0.append("rows \(rows.count)") }
            })
        }
        #expect(tag == "SELECT 25")
        #expect(order.value == ["columns integer,public.mood", "rows 10", "rows 10", "rows 5"])
        let executes = server.events.filter { if case .execute(_, 10) = $0 { true } else { false } }
        #expect(executes.count == 3)
        await session.disconnect()
    }

    @Test("A batch handler that throws stops the stream, and the connection is ready again")
    func streamStops() async throws {
        struct Enough: Error {}
        let server = try await ScriptedPostgresServer.start { settings in
            settings.respond = { _, _ in .text(["n"], (1...50).map { [String($0)] }) }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let connection = try await session.openConnection(to: "postgres")
        await #expect(throws: Enough.self) {
            _ = try await connection.stream("SELECT n", parameters: [], batchSize: 10, columns: { _ in }, rows: { _ in throw Enough() })
        }
        #expect(try await connection.query("SELECT n").rows.count == 50)
        let failing = try await ScriptedPostgresServer.start { $0.respond = { _, _ in .error(PGNotice(severity: "ERROR", code: "42703", message: "column \"x\" does not exist")) } }
        defer { failing.stop() }
        let other = try await connect(failing)
        await #expect(throws: PGError.self) {
            _ = try await other.withConnection(to: "postgres") { try await $0.stream("SELECT x", parameters: [], batchSize: 5, columns: { _ in }, rows: { _ in }) }
        }
        await other.disconnect()
        await connection.close()
        await session.disconnect()
    }

    @Test("A statement timeout is set for the statement and put back after, and the server's timeout reads as its error")
    func statementTimeout() async throws {
        let server = try await ScriptedPostgresServer.start { settings in
            settings.respond = { sql, _ in sql == "SELECT slow" ? .delay(.seconds(10), then: .command("SELECT 0")) : .command("SELECT 1") }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let error = await #expect(throws: PGError.self) {
            _ = try await session.execute("SELECT slow", parameters: [], in: "postgres", options: PGExecuteOptions(timeout: .milliseconds(150)))
        }
        #expect(error?.code == "57014")
        #expect(error?.message == "canceling statement due to statement timeout")
        let queries = server.queries
        #expect(queries.contains("SELECT pg_catalog.current_setting('statement_timeout'), pg_catalog.set_config('statement_timeout', '150ms', false)"))
        #expect(queries.contains("SELECT pg_catalog.set_config('statement_timeout', '0', false)"))
        _ = try await session.execute("SELECT fast", parameters: [], in: "postgres", options: PGExecuteOptions(timeout: .seconds(2)))
        #expect(server.queries.last == "SELECT pg_catalog.set_config('statement_timeout', '0', false)")
        await session.disconnect()
    }

    @Test("A statement timeout whose restore the short timeout cancels is tried again, then put back before the connection's next statement: catches a console left with a statement's time limit",
          arguments: [1, 3])
    func statementTimeoutRestoreRetried(cancelledRestores: Int) async throws {
        let restore = "SELECT pg_catalog.set_config('statement_timeout', '0', false)"
        let server = try await ScriptedPostgresServer.start { settings in
            settings.cancelledTimeoutRestores = cancelledRestores
            settings.respond = { _, _ in .command("SELECT 1") }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let connection = try await session.openConnection(to: "postgres")
        _ = try await connection.execute("SELECT limited", parameters: [], options: PGExecuteOptions(timeout: .milliseconds(150)))
        // Three tries at most after the statement; with every try cancelled, the next statement puts it back first.
        #expect(server.queries.filter { $0 == restore }.count == min(cancelledRestores + 1, 3))
        _ = try await connection.execute("SELECT next", parameters: [], options: PGExecuteOptions())
        let queries = server.queries
        if cancelledRestores >= 3 {
            #expect(Array(queries.suffix(2)) == [restore, "SELECT next"])
        } else {
            #expect(queries.last == "SELECT next" && queries.filter { $0 == restore }.count == cancelledRestores + 1)
        }
        await connection.close()
        await session.disconnect()
    }

    // MARK: Notices and notifications

    @Test("Notices reach the handler as they come, and NOTIFYs reach a listening connection while it's idle")
    func noticesAndNotifications() async throws {
        let server = try await ScriptedPostgresServer.start { settings in
            settings.respond = { _, _ in
                .notices([PGNotice(severity: "NOTICE", code: "00000", message: "table \"t\" does not exist, skipping"),
                          PGNotice(severity: "WARNING", code: "01000", message: "careful", detail: "very")], then: .command("DROP TABLE"))
            }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let connection = try await session.openConnection(to: "postgres")
        let notices = LockedValue<[PGNotice]>([])
        await connection.setNoticeHandler { notice in notices.withLock { $0.append(notice) } }
        _ = try await connection.execute("DROP TABLE IF EXISTS t")
        #expect(notices.value.map(\.message) == ["table \"t\" does not exist, skipping", "careful"])
        #expect(notices.value.last?.severity == "WARNING")
        #expect(notices.value.last?.detail == "very")

        let notifications = LockedValue<[PGNotification]>([])
        await connection.setNotificationHandler { notification in notifications.withLock { $0.append(notification) } }
        _ = try await connection.execute("LISTEN orders")
        server.notify("orders", payload: "42")
        server.notify("other", payload: "nope")
        #expect(try await Live.eventually(within: .seconds(5)) { notifications.value.count == 1 })
        #expect(notifications.value == [PGNotification(channel: "orders", payload: "42", processID: 999)])
        await connection.setNotificationHandler(nil)
        server.notify("orders", payload: "43")
        try await Task.sleep(for: .milliseconds(100))
        #expect(notifications.value.count == 1)
        await connection.close()
        await session.disconnect()
    }

    // MARK: COPY

    @Test("COPY TO STDOUT hands over the data and returns the tag")
    func copyOut() async throws {
        let server = try await ScriptedPostgresServer.start { settings in
            settings.respond = { sql, _ in sql.hasPrefix("COPY") ? .copyOut(["1\tone", "2\ttwo", "3\tthree"]) : .text(["n"], [["1"]]) }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let received = LockedValue(Data())
        let tag = try await session.withConnection(to: "postgres") { connection in
            try await connection.copyOut("COPY t TO STDOUT") { chunk in received.withLock { $0.append(chunk) } }
        }
        #expect(tag == "COPY 3")
        #expect(String(decoding: received.value, as: UTF8.self) == "1\tone\n2\ttwo\n3\tthree\n")
        let asStatement = try await session.query("COPY t TO STDOUT", in: "postgres")
        #expect(asStatement.rows == [["1\tone"], ["2\ttwo"], ["3\tthree"]])
        await #expect(throws: DatabaseError.invalidWrite(message: "This statement isn’t a COPY … TO STDOUT, which this copy needs.")) {
            _ = try await session.withConnection(to: "postgres") { try await $0.copyOut("SELECT 1") { _ in } }
        }
        await session.disconnect()
    }

    @Test("COPY FROM STDIN sends what next() gives until nil; a throw sends CopyFail and nothing is kept")
    func copyIn() async throws {
        let server = try await ScriptedPostgresServer.start { settings in
            settings.respond = { sql, _ in
                if sql == "COPY bad FROM STDIN" { return .copyIn(failAfter: 4) }
                return sql.hasPrefix("COPY") ? .copyIn() : .text(["n"], [["1"]])
            }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let chunks = LockedValue([Data("1\tone\n".utf8), Data("2\ttwo\n3\tthree\n".utf8)])
        let tag = try await session.withConnection(to: "postgres") { connection in
            try await connection.copyIn("COPY t FROM STDIN") { chunks.withLock { $0.isEmpty ? nil : $0.removeFirst() } }
        }
        #expect(tag == "COPY 3")
        #expect(server.events.contains(.copyData(Array("2\ttwo\n3\tthree\n".utf8))))
        #expect(server.events.contains(.copyDone))

        struct ReadFailed: Error {}
        let connection = try await session.openConnection(to: "postgres")
        await #expect(throws: ReadFailed.self) {
            _ = try await connection.copyIn("COPY t FROM STDIN") { throw ReadFailed() }
        }
        #expect(server.events.contains { if case .copyFail(let reason) = $0 { reason.hasPrefix("PuggleDB stopped the copy") } else { false } })
        #expect(try await connection.query("SELECT 1").rows == [["1"]])

        // The server refuses the data part way: its error ends the copy, and the connection goes on.
        let rows = LockedValue((0..<50).map { Data("\($0)\tx\n".utf8) })
        let error = await #expect(throws: PGError.self) {
            _ = try await connection.copyIn("COPY bad FROM STDIN") {
                try await Task.sleep(for: .milliseconds(2))
                return rows.withLock { $0.isEmpty ? nil : $0.removeFirst() }
            }
        }
        #expect(error?.code == "22P02")
        #expect(rows.value.count > 0)
        #expect(try await connection.query("SELECT 1").rows == [["1"]])
        await connection.close()
        await session.disconnect()
    }

    // MARK: Cancelling

    @Test("Cancelling a statement's task sends a CancelRequest for its process, and the connection is usable after")
    func cancelTask() async throws {
        let server = try await ScriptedPostgresServer.start { settings in
            settings.respond = { sql, _ in sql == "SELECT pg_sleep(60)" ? .delay(.seconds(60), then: .command("SELECT 1")) : .text(["n"], [["1"]]) }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let connection = try await session.openConnection(to: "postgres")
        let clock = ContinuousClock()
        let start = clock.now
        let task = Task { try await connection.execute("SELECT pg_sleep(60)") }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(start.duration(to: clock.now) < .seconds(5))
        #expect(server.events.contains(.cancel(processID: connection.processID)))
        #expect(try await connection.query("SELECT 1").rows == [["1"]])

        // cancel() asks the server to stop the statement running now; the statement fails with the server's error.
        let running = Task { try await connection.execute("SELECT pg_sleep(60)") }
        try await Task.sleep(for: .milliseconds(200))
        await connection.cancel()
        let error = await #expect(throws: PGError.self) { _ = try await running.value }
        #expect(error?.code == "57014")
        await connection.close()
        await session.disconnect()
    }

    @Test("A cancel request that reaches the server late never stops the next statement")
    func lateCancel() async throws {
        let server = try await ScriptedPostgresServer.start { settings in
            settings.cancelDelay = .milliseconds(400)
            settings.respond = { sql, _ in
                switch sql {
                case "SELECT short": .delay(.milliseconds(150), then: .text(["n"], [["1"]]))
                case "SELECT next": .delay(.milliseconds(600), then: .text(["n"], [["2"]]))
                default: .text(["n"], [["0"]])
                }
            }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let connection = try await session.openConnection(to: "postgres")
        let first = Task { try await connection.execute("SELECT short") }
        try await Task.sleep(for: .milliseconds(50))
        first.cancel()
        _ = try? await first.value
        // The cancel request was held up past the end of the first statement; the next one must still run.
        #expect(try await connection.query("SELECT next").rows == [["2"]])
        #expect(server.events.contains(.cancel(processID: connection.processID)))
        await connection.close()
        await session.disconnect()
    }

    @Test("A statement waiting its turn leaves without sending anything when cancelled")
    func cancelWhileWaiting() async throws {
        let server = try await ScriptedPostgresServer.start { settings in
            settings.respond = { sql, _ in sql == "SELECT slow" ? .delay(.milliseconds(600), then: .command("SELECT 1")) : .text(["n"], [["1"]]) }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let connection = try await session.openConnection(to: "postgres")
        let first = Task { try await connection.execute("SELECT slow") }
        try await Task.sleep(for: .milliseconds(100))
        let second = Task { try await connection.execute("SELECT never") }
        try await Task.sleep(for: .milliseconds(50))
        second.cancel()
        await #expect(throws: CancellationError.self) { _ = try await second.value }
        _ = try await first.value
        #expect(!server.queries.contains("SELECT never"))
        #expect(!server.events.contains { if case .cancel = $0 { true } else { false } })
        await connection.close()
        await session.disconnect()
    }

    @Test("A connection the server ends with a FATAL error says why, and the pool replaces it")
    func terminated() async throws {
        let server = try await ScriptedPostgresServer.start()
        defer { server.stop() }
        let session = try await connect(server)
        let connection = try await session.openConnection(to: "postgres")
        server.terminate(processID: connection.processID)
        let message = "127.0.0.1:\(server.port) ended the connection: terminating connection due to administrator command."
        #expect(try await Live.eventually(within: .seconds(5)) {
            do {
                _ = try await connection.execute("SELECT 1")
                return false
            } catch let error as DatabaseError {
                return error == .connection(message: message)
            }
        })
        let pooled = try await session.withConnection(to: "postgres") { $0.processID }
        let pool = try #require((session as? PGClientSession)?.pools[ScalarName("postgres")])
        server.terminate(processID: pooled)
        // The pool knows of the end once the connection's reader has heard it, however long that takes on a busy Mac.
        #expect(try await Live.eventually { await !pool.hasOpenConnection(to: "127.0.0.1:\(server.port)") }, "The pool never heard the server end its connection.")
        #expect(try await session.withConnection(to: "postgres") { $0.processID } != pooled)
        await connection.close()
        await session.disconnect()
    }

    @Test("A connection a FATAL error ends is given up at the error, though the server’s close isn’t heard: catches a dead connection lent again while PuggleDB waits for the close")
    func terminatedWithoutClose() async throws {
        let server = try await ScriptedPostgresServer.start()
        defer { server.stop() }
        let session = try await connect(server)
        let pooled = try await session.withConnection(to: "postgres") { $0.processID }
        server.terminate(processID: pooled, closing: false)
        #expect(try await Live.eventually(within: .seconds(5)) {
            try await session.withConnection(to: "postgres") { $0.processID } != pooled
        })
        await session.disconnect()
    }

    @Test("A connection the server drops fails its statement with a connection error, and the pool replaces it")
    func droppedConnection() async throws {
        let server = try await ScriptedPostgresServer.start { settings in
            settings.respond = { sql, _ in sql == "SELECT slow" ? .delay(.seconds(30), then: .command("SELECT 1")) : .text(["n"], [["1"]]) }
        }
        defer { server.stop() }
        let session = try await connect(server)
        let running = Task { try await session.execute("SELECT slow", in: "postgres") }
        try await Task.sleep(for: .milliseconds(200))
        server.dropConnections()
        let error = await #expect(throws: DatabaseError.self) { _ = try await running.value }
        #expect(error?.isConnectionFailure == true)
        #expect(try await session.query("SELECT 1", in: "postgres").rows == [["1"]])
        await session.disconnect()
    }
}

/// Accepts connections and never says anything, for timeouts.
final class TestSilentServer: Sendable {
    private let listener: NWListenerBox
    let port: UInt16

    private init(listener: NWListenerBox, port: UInt16) {
        self.listener = listener
        self.port = port
    }

    static func start() async throws -> TestSilentServer {
        let server = try await TestHTTPServer.start { _ in
            try? await Task.sleep(for: .seconds(30))
            return .notFound
        }
        return TestSilentServer(listener: NWListenerBox(server), port: server.port)
    }

    func stop() { listener.server.stop() }
}

/// Holds a test HTTP server that's only used to accept and keep connections.
final class NWListenerBox: Sendable {
    let server: TestHTTPServer

    init(_ server: TestHTTPServer) {
        self.server = server
    }
}
