import Foundation
import Testing
@testable import PuggleDBKit

@Suite("MySQL client sign-in", .timeLimit(.minutes(1)))
struct MySQLClientSignInTests {
    private static let connector = MySQLConnector(appVersion: "9.9.9")

    /// What every connection of a session starts with, whatever the server’s defaults are.
    static let setUp = "SET NAMES utf8mb4 COLLATE utf8mb4_0900_ai_ci, autocommit = 1, session_track_schema = ON"

    private func signedIn(_ server: ScriptedMySQLServer) -> Bool {
        server.events.contains { if case .signedIn = $0 { true } else { false } }
    }

    @Test("mysql_native_password signs in and sends PuggleDB’s connection attributes: catches a broken native answer or missing attributes")
    func nativePassword() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.authPlugin = .nativePassword
            settings.accounts = [.init(user: "admin", password: ScriptedMySQLServer.password, plugin: .nativePassword)]
        }
        defer { server.stop() }
        let session = try await server.session { $0.applicationName = "Puggle Console" }
        #expect(session.server.defaultAuthPlugin == "mysql_native_password")
        #expect(session.user == "admin")
        guard case .signIn(_, let database, let plugin, let attributes, _, _)? = server.signIns.first else {
            Issue.record("No sign-in reached the server")
            return
        }
        #expect(database == nil)
        #expect(plugin == "mysql_native_password")
        #expect(attributes["_client_name"] == "PuggleDB")
        #expect(attributes["_client_version"] == "9.9.9")
        #expect(attributes["program_name"] == "Puggle Console")
        await session.disconnect()
    }

    @Test("caching_sha2_password without TLS does full authentication with the server’s RSA key, then a fast one: catches a broken RSA exchange or a fast path that’s never taken")
    func cachingSHA2OverRSA() async throws {
        let server = try await ScriptedMySQLServer.start()
        defer { server.stop() }
        let first = try await server.session()
        #expect(server.events.contains(.fullAuthentication))
        #expect(server.events.contains(.publicKeyRequest))
        await first.disconnect()
        let fullAuths = server.events.filter { $0 == .fullAuthentication }.count
        let second = try await server.session()
        #expect(server.events.filter { $0 == .fullAuthentication }.count == fullAuths, "the account is cached now: a fast sign-in")
        await second.disconnect()
    }

    @Test("caching_sha2_password over TLS sends the password itself for full authentication, never asking for the RSA key: catches RSA used where TLS protects")
    func cachingSHA2OverTLS() async throws {
        let server = try await ScriptedMySQLServer.start { $0.offersTLS = true }
        defer { server.stop() }
        let session = try await server.session { $0.tlsMode = .required }
        #expect(session.server.tlsVersion != nil)
        #expect(server.events.contains(.sslRequest))
        #expect(server.events.contains(.fullAuthentication))
        #expect(!server.events.contains(.publicKeyRequest))
        await session.disconnect()
    }

    @Test("A server whose account uses another plug-in switches the sign-in to it: catches an ignored auth switch")
    func authSwitch() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.accounts = [.init(user: "legacy", password: "old-pass", plugin: .nativePassword)]
        }
        defer { server.stop() }
        let session = try await MySQLClientSignInTests.connector.connect(server.profile(user: "legacy"), secrets: ConnectionSecrets(password: "old-pass"))
        #expect(server.events.contains(.authSwitch(plugin: "mysql_native_password")))
        await session.disconnect()
    }

    @Test("sha256_password without TLS asks for the server’s RSA key and encrypts the password with it: catches a password sent in clear")
    func sha256Password() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.authPlugin = .sha256Password
            settings.accounts = [.init(user: "admin", password: ScriptedMySQLServer.password, plugin: .sha256Password)]
        }
        defer { server.stop() }
        let session = try await server.session()
        #expect(server.events.contains(.publicKeyRequest))
        await session.disconnect()
    }

    @Test("A switch to mysql_clear_password without TLS is refused before the password goes out: catches a password sent in clear text")
    func clearPasswordNeedsTLS() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.accounts = [.init(user: "ldap", password: "secret", plugin: .clearPassword)]
        }
        defer { server.stop() }
        do {
            _ = try await MySQLClientSignInTests.connector.connect(server.profile(user: "ldap"), secrets: ConnectionSecrets(password: "secret"))
            Issue.record("A clear-text password without TLS should be refused")
        } catch let error as DatabaseError {
            guard case .configuration(let message) = error else { throw error }
            #expect(message.contains("only over TLS"))
        }
        #expect(server.events.contains(.authSwitch(plugin: "mysql_clear_password")))
        #expect(!signedIn(server))
    }

    @Test("mysql_clear_password over TLS sends the password: catches a refusal where TLS protects it")
    func clearPasswordOverTLS() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.offersTLS = true
            settings.accounts = [.init(user: "ldap", password: "secret", plugin: .clearPassword)]
        }
        defer { server.stop() }
        let session = try await MySQLClientSignInTests.connector.connect(server.profile(user: "ldap", tlsMode: .required),
                                                                         secrets: ConnectionSecrets(password: "secret"))
        #expect(signedIn(server))
        await session.disconnect()
    }

    @Test("Refusals read as sentences: a wrong password, an unknown database, too many connections, TLS required: catches raw server errors")
    func refusals() async throws {
        let server = try await ScriptedMySQLServer.start()
        defer { server.stop() }
        await #expect {
            _ = try await MySQLClientSignInTests.connector.connect(server.profile(), secrets: ConnectionSecrets(password: "wrong"))
        } throws: { error in
            (error as? DatabaseError) == .configuration(message: "127.0.0.1:\(server.port) refused the sign-in as admin: the password is wrong, or the account can’t sign in from this Mac.")
        }
        await #expect {
            _ = try await MySQLClientSignInTests.connector.connect(server.profile(database: "nowhere"), secrets: server.secrets)
        } throws: { error in
            (error as? DatabaseError) == .configuration(message: "The database “nowhere” doesn’t exist on 127.0.0.1:\(server.port). Check the connection’s database.")
        }
        let session = try await server.session(database: "pugshop")
        #expect(session.defaultDatabase == "pugshop")
        await session.disconnect()

        let busy = try await ScriptedMySQLServer.start { $0.greetingError = ScriptedMySQLError(code: 1040, message: "Too many connections") }
        defer { busy.stop() }
        await #expect {
            _ = try await busy.session()
        } throws: { error in
            guard case .connection(let message) = error as? DatabaseError else { return false }
            return message.contains("too many connections open")
        }

        let strict = try await ScriptedMySQLServer.start { settings in
            settings.offersTLS = true
            settings.requiresTLS = true
        }
        defer { strict.stop() }
        await #expect {
            _ = try await strict.session { $0.tlsMode = .disabled }
        } throws: { error in
            guard case .configuration(let message) = error as? DatabaseError else { return false }
            return message.contains("takes only TLS connections")
        }
    }

    @Test("An account that signs in through the operating system’s socket plug-in (1698) is refused with a sentence that says so, what it means over a network and what to use instead, as a setting to change: catches a raw error shown as a lost connection")
    func socketAccount() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.accounts[0].user = "root"
            settings.accounts[0].signsInThroughSocket = true
        }
        defer { server.stop() }
        let error = await #expect(throws: DatabaseError.self) {
            _ = try await MySQLClientSignInTests.connector.connect(server.profile(user: "root"), secrets: ConnectionSecrets(password: "any"))
        }
        guard case .configuration(let message) = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(message.hasPrefix("127.0.0.1:\(server.port) refused the sign-in as root: the account signs in as the operating system’s user on the server itself (the auth_socket plug-in"))
        #expect(message.contains("can’t sign in over the network") && message.contains("IDENTIFIED WITH caching_sha2_password") && !message.contains("1698"))
        let steps = MySQLStepRecorder()
        await #expect(throws: DatabaseError.self) {
            _ = try await MySQLClientSignInTests.connector.test(server.profile(user: "root"), secrets: ConnectionSecrets(password: "any"), progress: steps.progress)
        }
        #expect(steps.last(.authenticating)?.outcome == .failed && steps.last(.authenticating)?.detail == message)
    }

    @Test("Verify Identity refuses a certificate that doesn’t name the host, the verifying modes refuse an authority the Mac doesn’t trust, Required takes it without checks, and Disabled never asks for TLS: catches TLS checks that are off")
    func tlsModes() async throws {
        // The fixture’s certificate is valid for a century and names only localhost: MySQLNetworkTLSTests checks that the
        // verifying modes accept it where they should; here only the refusals.
        let server = try await ScriptedMySQLServer.start { $0.offersTLS = true }
        defer { server.stop() }
        let authority = try ScriptedMySQLServer.certificateAuthority()
        func connect(host: String, mode: MySQLTLSMode, authorities: MySQLCertificateAuthorities) async throws -> any MySQLSession {
            try await MySQLClientSignInTests.connector.connect(server.profile(host: host, tlsMode: mode) { $0.certificateAuthorities = authorities },
                                                               secrets: server.secrets)
        }
        await #expect {
            _ = try await connect(host: "127.0.0.1", mode: .verifyIdentity, authorities: .custom(authority))
        } throws: { error in
            guard case .configuration(let message) = error as? DatabaseError else { return false }
            return message.hasPrefix("The server’s certificate isn’t")
        }
        for mode in [MySQLTLSMode.verifyCA, .verifyIdentity] {
            await #expect {
                _ = try await connect(host: "localhost", mode: mode, authorities: .system)
            } throws: { error in
                guard case .configuration(let message) = error as? DatabaseError else { return false }
                return message.contains("isn’t trusted")
            }
        }
        #expect(!signedIn(server), "nothing signs in over a refused certificate")
        let required = try await connect(host: "127.0.0.1", mode: .required, authorities: .system)
        #expect(required.server.tlsVersion != nil)
        await required.disconnect()
        let sslRequests = server.events.filter { $0 == .sslRequest }.count
        let plain = try await connect(host: "127.0.0.1", mode: .disabled, authorities: .system)
        #expect(plain.server.tlsVersion == nil)
        #expect(server.events.filter { $0 == .sslRequest }.count == sslRequests, "Disabled never sends an SSLRequest")
        await plain.disconnect()
    }

    @Test("Preferred goes on without TLS when the server offers none, and the modes that need TLS refuse: catches a downgrade or a needless failure")
    func serverWithoutTLS() async throws {
        let server = try await ScriptedMySQLServer.start()
        defer { server.stop() }
        let preferred = try await server.session()
        #expect(preferred.server.tlsVersion == nil)
        await preferred.disconnect()
        for mode in [MySQLTLSMode.required, .verifyCA, .verifyIdentity] {
            await #expect {
                _ = try await server.session { $0.tlsMode = mode }
            } throws: { error in
                guard case .configuration(let message) = error as? DatabaseError else { return false }
                return message.contains("doesn’t offer TLS")
            }
        }
        #expect(!server.signIns.contains { if case .signIn(_, _, _, _, true, _) = $0 { true } else { false } })
    }

    @Test("Test Connection reports each step, skipping the AWS steps and the tunnel for a password over a direct connection: catches steps out of order or missing")
    func testConnectionSteps() async throws {
        let server = try await ScriptedMySQLServer.start()
        defer { server.stop() }
        let steps = MySQLStepRecorder()
        let result = try await MySQLClientSignInTests.connector.test(server.profile(), secrets: server.secrets, progress: steps.progress)
        #expect(result.serverDescription == "MySQL 8.0.42")
        #expect(result.databases == ["information_schema", "mysql", "performance_schema", "pugshop", "sys"])
        let outcomes = steps.outcomes
        #expect(outcomes.map(\.0) == [.tunneling, .awsCredentials, .awsSecret, .iamToken, .resolving, .connecting, .authenticating, .discovering,
                                      .serverVersion, .listingDatabases])
        #expect(outcomes.map(\.1) == [.skipped, .skipped, .skipped, .skipped, .skipped, .succeeded, .succeeded, .skipped, .succeeded, .succeeded])
        #expect(steps.last(.resolving)?.detail == "Not needed: 127.0.0.1 is an IP address.")
        #expect(steps.last(.connecting)?.detail == "Connected to 127.0.0.1:\(server.port) without TLS.")

        let failing = MySQLStepRecorder()
        await #expect(throws: DatabaseError.self) {
            _ = try await MySQLClientSignInTests.connector.test(server.profile(), secrets: ConnectionSecrets(password: "wrong"), progress: failing.progress)
        }
        #expect(failing.last(.authenticating)?.outcome == .failed)
        #expect(failing.last(.authenticating)?.detail.contains("refused the sign-in as admin") == true)
        #expect(failing.last(.serverVersion) == nil)
        #expect(server.openSessions == 0)
    }

    @Test("Settings that can’t work fail before anything is sent: no host, no user, an IAM sign-in without TLS: catches a connection opened with them")
    func badSettings() async throws {
        let server = try await ScriptedMySQLServer.start()
        defer { server.stop() }
        await #expect(throws: DatabaseError.configuration(message: "Enter the server’s host name.")) {
            _ = try await server.session { $0.host = "  " }
        }
        await #expect(throws: DatabaseError.configuration(message: "Enter the account’s user name.")) {
            _ = try await server.session(user: "")
        }
        await #expect(throws: DatabaseError.configuration(message: "An IAM token goes only over TLS. Choose a TLS mode other than Disabled.")) {
            _ = try await server.session { profile in
                profile.authentication = .awsIAM(user: "jane")
                profile.tlsMode = .disabled
            }
        }
        #expect(server.acceptedConnections == 0)
    }

    @Test("The profile’s time zone, SQL mode and init statements run on every new connection, and a failing one says which: catches settings that never apply")
    func sessionSettings() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.respond = { request in
                request.sql == "SET @broken = (" ? .error(1064, "You have an error in your SQL syntax", sqlState: "42000") : .ok()
            }
        }
        defer { server.stop() }
        let session = try await server.session { profile in
            profile.sessionTimeZone = "+00:00"
            profile.sqlMode = "ANSI"
            profile.initStatements = "SET @a = 1; SET @b = 'x;y'"
        }
        #expect(server.queries.contains(Self.setUp + ", time_zone = '+00:00', sql_mode = 'ANSI'"))
        #expect(server.queries.contains("SET @a = 1"))
        #expect(server.queries.contains("SET @b = 'x;y'"))
        await session.disconnect()
        await #expect {
            _ = try await server.session { $0.initStatements = "SET @broken = (" }
        } throws: { error in
            guard case .configuration(let message) = error as? DatabaseError else { return false }
            return message.contains("session settings failed") && message.contains("SET @broken = (")
        }
    }

    @Test("Every connection of a session starts by saying which server it reached (the first asking whether it’s Aurora), then sets the character set, autocommit and schema tracking, before the profile’s statements, and does so again after a reset; a side connection doesn’t: catches text garbled, or a change rolled back, under a server’s defaults or init_connect, and settings that run before the connection could be stopped")
    func characterSetAndAutocommit() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.variables = ["character_set_connection": "latin1", "collation_connection": "latin1_swedish_ci"]
            settings.respond = { $0.sql == "slow" ? .delay(.seconds(30), then: .ok()) : .ok() }
        }
        defer { server.stop() }
        let session = try await server.session { $0.initStatements = "SET @a = 1" }
        let connection = try await session.openConnection(database: nil)
        _ = try await session.query("SELECT 1", in: "pugshop")
        func statements(of id: UInt32) -> [String] { server.requests.filter { $0.connectionID == id }.map(\.sql) }
        let ids = server.signIns.compactMap { if case .signIn(_, _, _, _, _, let id) = $0 { id } else { nil } }
        #expect(ids.count == 3)
        for (index, id) in ids.enumerated() {
            let identity = (index == 0 ? [MySQLConnectionFactory.auroraCheck] : []) + [MySQLConnectionFactory.identityQuery(aurora: false)]
            #expect(Array(statements(of: id).prefix(identity.count + 2)) == identity + [Self.setUp, "SET @a = 1"], "\(statements(of: id))")
        }
        try await connection.reset()
        #expect(Array(statements(of: connection.connectionID).suffix(2)) == [Self.setUp, "SET @a = 1"])
        let run = Task { try await connection.execute("slow") }
        _ = await MySQLClientTestSupport.eventually { server.queries.contains("slow") }
        await connection.cancel()
        _ = try? await run.value
        let side = try #require(server.requests.first { $0.sql.hasPrefix("KILL QUERY") })
        #expect(!statements(of: side.connectionID).contains { $0.hasPrefix("SET ") })
        await session.disconnect()
    }

    @Test("Without TLS the server’s RSA key is asked for only when the connection allows it, as a string’s allowPublicKeyRetrieval says, or the server is on this Mac: catches a password encrypted with whichever key answers, or a string’s refusal ignored",
          arguments: [MySQLAuthPlugin.cachingSHA2Password, .sha256Password])
    func publicKeyRetrieval(plugin: MySQLAuthPlugin) async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.authPlugin = plugin
            settings.accounts = [.init(user: "admin", password: ScriptedMySQLServer.password, plugin: plugin),
                                 .init(user: "native", password: "old-pass", plugin: .nativePassword)]
        }
        defer { server.stop() }
        func connect(_ host: String, _ option: String = "", user: String = "admin", password: String = ScriptedMySQLServer.password) async -> String? {
            do {
                var profile = try MySQLConnectionString.parse("mysql://\(user)@\(host):\(server.port)/?ssl-mode=disabled\(option)").profile
                profile.connectTimeoutSeconds = 30
                let session = try await Self.connector.connect(profile, secrets: ConnectionSecrets(password: password))
                await session.disconnect()
                return nil
            } catch {
                return (error as? DatabaseError)?.errorDescription ?? "\(error)"
            }
        }
        func keyRequests() -> Int { server.events.filter { $0 == .publicKeyRequest }.count }
        let refusal = "The server can’t check the password without TLS unless PuggleDB fetches its public key to encrypt it with, and the connection doesn’t allow that: someone able to change the traffic could send a key of their own and read the password. Use TLS, or allow fetching the server’s public key in the connection’s TLS settings."
        try await AWSTestHooks.withOverrides(hosts: ["db.plain.test": ("127.0.0.1", Int(server.port))]) {
            #expect(await connect("db.plain.test") == refusal)
            #expect(await connect("127.0.0.1", "&allowPublicKeyRetrieval=false") == refusal)
            #expect(await connect("db.plain.test", "&get-server-public-key=0") == refusal)
            #expect(keyRequests() == 0)
            #expect(await connect("db.plain.test", user: "native", password: "old-pass") == nil, "an account that needs no key signs in, whatever the server’s own plug-in is")
            #expect(await connect("db.plain.test", "&allowPublicKeyRetrieval=true") == nil)
            #expect(keyRequests() == 1)
        }
        #expect(await connect("127.0.0.1") == nil, "this Mac’s own traffic goes nowhere")
    }
}
