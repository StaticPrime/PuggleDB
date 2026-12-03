import Foundation
import Testing
@testable import PuggleDBKit

/// Accounts whose password has expired: the sign-in’s refusal, the change to a new password (its one statement, what it
/// never sends, and what each refusal says), and connecting with it.
@Suite("MySQL expired passwords", .timeLimit(.minutes(1)))
struct MySQLExpiredPasswordTests {
    private static let connector = MySQLConnector(appVersion: "9.9.9")
    private static let old = "Pug-Old-Pass-1"
    private static let new = "Pug-New-Pass-2"

    private var secrets: ConnectionSecrets { ConnectionSecrets(password: Self.old) }

    /// A scripted server whose account `jane` has an expired password.
    private func server(_ configure: (inout ScriptedMySQLServer.Settings) -> Void = { _ in }) async throws -> ScriptedMySQLServer {
        try await ScriptedMySQLServer.start { settings in
            settings.accounts = [.init(user: "jane", password: Self.old, isExpired: true)]
            configure(&settings)
        }
    }

    /// The sentence `body` fails with; nil when it doesn’t.
    private func failure(_ body: () async throws -> Void) async -> String? {
        do {
            try await body()
            return nil
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
    }

    // MARK: The refusal

    @Test("A sign-in with an expired password is refused as that, naming the account and the server, on Test Connection’s Authenticating step, with no other statement sent: catches an expired password reported as any other refusal")
    func refusal() async throws {
        let server = try await server()
        defer { server.stop() }
        let expected = MySQLPasswordExpired(user: "jane", server: "127.0.0.1:\(server.port)", usedTLS: false)
        await #expect(throws: expected) {
            _ = try await Self.connector.connect(server.profile(user: "jane", database: "pugshop"), secrets: secrets)
        }
        #expect(expected.canChange)
        #expect(expected.errorDescription == "The password for jane on 127.0.0.1:\(server.port) has expired. Choose a new one to sign in.")
        let steps = MySQLStepRecorder()
        await #expect(throws: expected) {
            _ = try await Self.connector.test(server.profile(user: "jane"), secrets: secrets, progress: steps.progress)
        }
        #expect(steps.last(.authenticating) == ConnectionTestStep(kind: .authenticating, outcome: .failed, detail: expected.errorDescription ?? ""))
        #expect(steps.last(.serverVersion) == nil)
        #expect(server.queries.isEmpty && server.events.contains(.refused(code: 1862)))
        // A wrong password is still refused as one: the server says a password has expired only once it’s right.
        let wrong = await failure { _ = try await Self.connector.connect(server.profile(user: "jane"), secrets: ConnectionSecrets(password: "wrong")) }
        #expect(wrong?.contains("refused the sign-in as jane: the password is wrong") == true, "\(wrong ?? "connected")")
    }

    @Test("Over TLS the refusal says so, so nothing warns about a password sent in clear: catches a needless or a missing warning")
    func refusalOverTLS() async throws {
        let server = try await server { $0.offersTLS = true }
        defer { server.stop() }
        await #expect(throws: MySQLPasswordExpired(user: "jane", server: "127.0.0.1:\(server.port)", usedTLS: true)) {
            _ = try await Self.connector.connect(server.profile(user: "jane", tlsMode: .required), secrets: secrets)
        }
    }

    @Test("On a server that lets any client in to an expired password (disconnect_on_expired_password is off), its first refused statement is the same refusal, session settings or not: catches 1820 shown as a failed setting or a raw error")
    func sandboxedSession() async throws {
        let server = try await server { $0.disconnectsOnExpiredPassword = false }
        defer { server.stop() }
        let expected = MySQLPasswordExpired(user: "jane", server: "127.0.0.1:\(server.port)", usedTLS: false)
        let steps = MySQLStepRecorder()
        await #expect(throws: expected) {
            _ = try await Self.connector.test(server.profile(user: "jane"), secrets: secrets, progress: steps.progress)
        }
        #expect(steps.last(.authenticating)?.outcome == .failed && steps.last(.authenticating)?.detail == expected.errorDescription)
        await #expect(throws: expected) {
            _ = try await Self.connector.connect(server.profile(user: "jane") { $0.sessionTimeZone = "+00:00" }, secrets: secrets)
        }
        #expect(await MySQLClientTestSupport.eventually { server.openSessions == 0 })
    }

    @Test("A password that expires while a session is open refuses its next connection with a sentence that says to connect again, as the console’s advice for 1820 does: catches a later connection’s raw refusal, or one nobody can act on")
    func expiresLater() async throws {
        let server = try await ScriptedMySQLServer.start { $0.respond = { _ in .text(["v"], [["1"]]) } }
        defer { server.stop() }
        let session = try await server.session()
        server.expirePassword(of: "admin")
        #expect(try await session.query("SELECT 1", in: "").rows == [["1"]], "the connection that’s open goes on")
        let sentence = DatabaseError.configuration(message: "The password for admin on 127.0.0.1:\(server.port) has expired. Disconnect, then connect again to choose a new one.")
        await #expect(throws: sentence) { _ = try await session.openConnection(database: nil) }
        session.setEventHandler { _ in }
        await #expect(throws: sentence) { _ = try await session.query("SELECT 1", in: "pugshop") }
        await session.disconnect()
        let packet = MySQLErrorPacket(code: 1820, message: "You must reset your password using ALTER USER statement before executing this statement.")
        #expect(MySQLRunOperation.explained(packet, allowsLocalFiles: true, isAurora: false).hint
            == "The account’s password has expired. Disconnect, then connect again to choose a new one.")
    }

    // MARK: Changing it

    @Test("The change signs in as a client the server lets in, to no database and with none of the session’s settings, and sends one statement, with quotes and backslashes written as literals; then the new password signs in and the old one doesn’t: catches a statement refused before the change, or a mangled password")
    func change() async throws {
        let server = try await server()
        defer { server.stop() }
        let profile = server.profile(user: "jane", database: "pugshop") { profile in
            profile.sessionTimeZone = "+00:00"
            profile.initStatements = "SET @a = 1"
            profile.isReadOnly = true
        }
        let chosen = "it's \\ a “pug” é 🐶"
        try await Self.connector.changeExpiredPassword(profile, secrets: secrets, to: chosen)
        #expect(server.queries == ["ALTER USER USER() IDENTIFIED BY 'it''s \\\\ a “pug” é 🐶'"])
        guard case .signIn(let user, let database, _, let attributes, _, _)? = server.signIns.first else {
            Issue.record("No sign-in reached the server")
            return
        }
        #expect(user == "jane" && database == nil && attributes["program_name"] == "PuggleDB" && server.signIns.count == 1)
        #expect(await MySQLClientTestSupport.eventually { server.openSessions == 0 })
        let session = try await Self.connector.connect(profile, secrets: ConnectionSecrets(password: chosen))
        #expect(session.defaultDatabase == "pugshop")
        await session.disconnect()
        let refused = await failure { _ = try await Self.connector.connect(profile, secrets: secrets) }
        #expect(refused?.contains("the password is wrong") == true, "\(refused ?? "connected")")
    }

    @Test("Under NO_BACKSLASH_ESCAPES a backslash is written once: catches a password with a backslash stored as two")
    func changeWithoutBackslashEscapes() async throws {
        let server = try await server { $0.variables["sql_mode"] = "NO_BACKSLASH_ESCAPES" }
        defer { server.stop() }
        try await Self.connector.changeExpiredPassword(server.profile(user: "jane"), secrets: secrets, to: "C:\\pug's")
        #expect(server.queries == ["ALTER USER USER() IDENTIFIED BY 'C:\\pug''s'"])
        let session = try await Self.connector.connect(server.profile(user: "jane"), secrets: ConnectionSecrets(password: "C:\\pug's"))
        await session.disconnect()
    }

    @Test("Connecting with a change tells the caller once the server has the new password, then connects with it, reporting both sign-ins: catches a new password never kept, or kept before it’s taken")
    func connectChanging() async throws {
        let server = try await server { $0.respond = { _ in .text(["v"], [["1"]]) } }
        defer { server.stop() }
        let toldAfter = LockedValue<[Int]>([])
        let progress = MySQLProgressRecorder()
        let session = try await Self.connector.connect(server.profile(user: "jane"), secrets: secrets, changingPasswordTo: Self.new, progress: progress.progress,
                                                       passwordChanged: { toldAfter.withLock { $0.append(server.queries.count) } })
        #expect(toldAfter.value == [1], "once, after the statement and before anything of the session")
        #expect(session.user == "jane")
        #expect(try await session.query("SELECT 1", in: "").rows == [["1"]])
        #expect(progress.all.filter { $0 == .signingIn(user: "jane") }.count == 2 && progress.all.last == .ready, "\(progress.all)")
        await session.disconnect()

        let refusing = try await self.server { $0.refuseNewPassword = { _ in ScriptedMySQLError(code: 1819, message: "Your password does not satisfy the current policy requirements") } }
        defer { refusing.stop() }
        let told = LockedValue(false)
        await #expect(throws: DatabaseError.self) {
            _ = try await Self.connector.connect(refusing.profile(user: "jane"), secrets: secrets, changingPasswordTo: Self.new,
                                                 passwordChanged: { told.set(true) })
        }
        #expect(!told.value, "a refused password isn’t kept")
    }

    @Test("When the account must give its current password to change it (3892), the statement runs again with REPLACE: catches PASSWORD REQUIRE CURRENT refused")
    func requiresCurrentPassword() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.accounts = [.init(user: "jane", password: "it's old", isExpired: true, requiresCurrentPassword: true)]
        }
        defer { server.stop() }
        try await Self.connector.changeExpiredPassword(server.profile(user: "jane"), secrets: ConnectionSecrets(password: "it's old"), to: Self.new)
        #expect(server.queries == ["ALTER USER USER() IDENTIFIED BY '\(Self.new)'", "ALTER USER USER() IDENTIFIED BY '\(Self.new)' REPLACE 'it''s old'"])
        let session = try await Self.connector.connect(server.profile(user: "jane"), secrets: ConnectionSecrets(password: Self.new))
        await session.disconnect()
    }

    @Test("Every sign-in plug-in with a password changes it: mysql_native_password, sha256_password and caching_sha2_password, over TLS too: catches a plug-in the change can’t sign in with")
    func everyPlugin() async throws {
        for plugin in [MySQLAuthPlugin.nativePassword, .sha256Password, .cachingSHA2Password] {
            for offersTLS in [false, true] {
                let server = try await ScriptedMySQLServer.start { settings in
                    settings.offersTLS = offersTLS
                    settings.accounts = [.init(user: "jane", password: Self.old, plugin: plugin, isExpired: true)]
                }
                defer { server.stop() }
                try await Self.connector.changeExpiredPassword(server.profile(user: "jane"), secrets: secrets, to: Self.new)
                let session = try await Self.connector.connect(server.profile(user: "jane"), secrets: ConnectionSecrets(password: Self.new))
                #expect((session.server.tlsVersion != nil) == offersTLS, "\(plugin.rawValue)")
                await session.disconnect()
            }
        }
    }

    // MARK: Refusals

    @Test("Each refusal of the change reads as a sentence that says what to do, never with a password in it: the policy (1819), the history (3638), a read-only server, an anonymous account, a missing privilege, and the server’s own words otherwise, unless they’d quote the password: catches raw or leaking refusals")
    func refusals() async throws {
        let cases: [(code: Int, message: String, kind: DatabaseKind, sentence: String)] = [
            (1819, "Your password does not satisfy the current policy requirements", .mySQL,
             "refused the new password: it doesn’t meet the server’s password policy. Choose a longer or more varied one."),
            (3638, "Cannot use these credentials for 'jane@%' because they contradict the password history policy", .mySQL,
             "refused the new password: jane has had it before, and the server’s password history doesn’t let it be used again yet. Choose another."),
            (4165, "The new password must have at least '6' characters that are different from the old password. It has only '1' character(s) different. For this comparison, uppercase letters and lowercase letters are considered to be equal.", .mySQL,
             "refused the new password: it’s too much like the old one, and the server’s password policy wants more of its characters changed. Choose another."),
            (1290, "The MySQL server is running with the --super-read-only option so it cannot execute this statement", .mySQL,
             "takes only reads, so it can’t change the password. Change it on the server this one replicates, which takes writes."),
            (1290, "The MySQL server is running with the --read-only option so it cannot execute this statement", .auroraMySQL,
             "takes only reads, so it can’t change the password. Connect through the cluster’s writer endpoint to change it there; the readers then have it too."),
            (1131, "You are using MySQL as an anonymous user and anonymous users are not allowed to change passwords", .mySQL,
             "signs jane in as an anonymous account, which can’t change its password. An administrator can make an account of its own for jane with CREATE USER."),
            (1227, "Access denied; you need (at least one of) the CREATE USER privilege(s) for this operation", .mySQL,
             "doesn’t let jane change its own password: Access denied; you need (at least one of) the CREATE USER privilege(s) for this operation. An administrator can set a new one with ALTER USER."),
            (1396, "Operation ALTER USER failed for 'jane'@'%'", .mySQL,
             "doesn’t let jane change its own password: Operation ALTER USER failed for 'jane'@'%'. An administrator can set a new one with ALTER USER."),
            (1290, "The MySQL server is running with the --skip-grant-tables option so it cannot execute this statement", .mySQL,
             "refused to change the password: The MySQL server is running with the --skip-grant-tables option so it cannot execute this statement (error 1290). An administrator can set a new one with ALTER USER."),
            (1064, "You have an error in your SQL syntax near '\(Self.new)' at line 1", .mySQL,
             "refused to change the password (error 1064). An administrator can set a new one with ALTER USER."),
            (3990, "The plug-in can't store '\(Self.new)'.", .mySQL,
             "refused to change the password (error 3990). An administrator can set a new one with ALTER USER."),
        ]
        for refusal in cases {
            let server = try await server { $0.refuseNewPassword = { _ in ScriptedMySQLError(code: refusal.code, message: refusal.message) } }
            defer { server.stop() }
            var profile = server.profile(user: "jane")
            profile.kind = refusal.kind
            let said = await failure { try await Self.connector.changeExpiredPassword(profile, secrets: secrets, to: Self.new) }
            #expect(said == "127.0.0.1:\(server.port) " + refusal.sentence, "\(refusal.code)")
            #expect(said?.contains(Self.new) == false && said?.contains(Self.old) == false, "\(refusal.code)")
        }
        let server = try await server { $0.refuseNewPassword = { _ in ScriptedMySQLError(code: 1396, message: "Operation ALTER USER failed for 'jane'@'%'") } }
        defer { server.stop() }
        let tooLong = await failure {
            try await Self.connector.changeExpiredPassword(server.profile(user: "jane"), secrets: secrets, to: String(repeating: "é", count: 129))
        }
        #expect(tooLong == "127.0.0.1:\(server.port) refused the new password: the account’s sign-in plug-in takes at most 256 bytes. Choose a shorter one.")
    }

    @Test("After a refused password another one is taken: catches a refusal that leaves the account or the client unable to try again")
    func tryAgain() async throws {
        let server = try await server { settings in
            settings.refuseNewPassword = { $0.count < 12 ? ScriptedMySQLError(code: 1819, message: "Your password does not satisfy the current policy requirements") : nil }
        }
        defer { server.stop() }
        #expect(await failure { try await Self.connector.changeExpiredPassword(server.profile(user: "jane"), secrets: secrets, to: "short") } != nil)
        try await Self.connector.changeExpiredPassword(server.profile(user: "jane"), secrets: secrets, to: Self.new)
        let session = try await Self.connector.connect(server.profile(user: "jane"), secrets: ConnectionSecrets(password: Self.new))
        await session.disconnect()
    }

    @Test("A server that can’t be told PuggleDB handles expired passwords still refuses the sign-in, and the sentence sends the person to an administrator: catches a change that loops on the same refusal")
    func notLetIn() async throws {
        let server = try await server { $0.handlesExpiredPasswords = false }
        defer { server.stop() }
        let said = await failure { try await Self.connector.changeExpiredPassword(server.profile(user: "jane"), secrets: secrets, to: Self.new) }
        #expect(said == "127.0.0.1:\(server.port) doesn’t let jane in to change an expired password. An administrator can set a new one with ALTER USER.")
        #expect(server.queries.isEmpty)
    }

    @Test("An empty password, one with a NUL, and accounts whose password isn’t the connection’s to change (AWS Secrets Manager’s, IAM’s, Aurora’s own) are refused before anything is sent, each with what to do: catches a password lost in AWS, or a needless sign-in")
    func refusedBeforeSending() async throws {
        let server = try await server { $0.accounts.append(.init(user: "rdsadmin", password: Self.old, isExpired: true)) }
        defer { server.stop() }
        let profile = server.profile(user: "jane")
        #expect(await failure { try await Self.connector.changeExpiredPassword(profile, secrets: secrets, to: "") } == "Type a new password.")
        #expect(await failure { try await Self.connector.changeExpiredPassword(profile, secrets: secrets, to: "a\0b") } == "A password can’t hold a NUL character.")
        let reserved = server.profile(user: "RDSAdmin") { $0.kind = .auroraMySQL }
        let reservedSentence = "RDSAdmin is an account Amazon Aurora keeps for itself, and its password can’t be changed here: sign in as another account."
        #expect(await failure { try await Self.connector.changeExpiredPassword(reserved, secrets: secrets, to: Self.new) } == reservedSentence)
        let secret = server.profile { $0.authentication = .secretsManager(secretID: "pugshop/jane") }
        let secretSentence = "It comes from AWS Secrets Manager, so set a new one there: rotating the secret gives the account a new password too."
        #expect(await failure { try await Self.connector.changeExpiredPassword(secret, secrets: secrets, to: Self.new) } == secretSentence)
        let iam = server.profile { $0.authentication = .awsIAM(user: "jane") }
        #expect(await failure { try await Self.connector.changeExpiredPassword(iam, secrets: secrets, to: Self.new) }?
            .hasPrefix("The connection signs in with IAM tokens") == true)
        #expect(server.acceptedConnections == 0)

        // Signing in says the same, and that the password can’t be changed here.
        await #expect(throws: MySQLPasswordExpired(user: "rdsadmin", server: "127.0.0.1:\(server.port)", usedTLS: false,
                                                   obstacle: reservedSentence.replacingOccurrences(of: "RDSAdmin", with: "rdsadmin"))) {
            _ = try await Self.connector.connect(server.profile(user: "rdsadmin") { $0.kind = .auroraMySQL }, secrets: secrets)
        }
        var connector = Self.connector
        connector.readSecret = { _, _, _ in RDSSecret(username: "jane", password: Self.old) }
        let aws = MySQLAWSSettings(region: "us-east-1", credentials: .accessKey(accessKeyID: MySQLClientTestSupport.keys.accessKeyID))
        let managed = server.profile { profile in
            profile.kind = .auroraMySQL
            profile.authentication = .secretsManager(secretID: "pugshop/jane")
            profile.aws = aws
        }
        let expired = MySQLPasswordExpired(user: "jane", server: "127.0.0.1:\(server.port)", usedTLS: false, obstacle: secretSentence)
        await #expect(throws: expired) {
            _ = try await connector.connect(managed, secrets: ConnectionSecrets(awsSecretAccessKey: MySQLClientTestSupport.keys.secretAccessKey))
        }
        #expect(!expired.canChange && expired.errorDescription?.hasSuffix("has expired. " + secretSentence) == true)
    }

    // MARK: Lost answers and cancels

    @Test("When the answer never comes, the sentence says the server may have the new password, and trying again finds out: with it taken there’s nothing left to do, without it it’s set: catches a person locked out between two passwords")
    func lostAnswer() async throws {
        for taken in [true, false] {
            let server = try await server { $0.dropsFirstPasswordChange = taken }
            defer { server.stop() }
            let profile = server.profile(user: "jane")
            let said = await failure { try await Self.connector.changeExpiredPassword(profile, secrets: secrets, to: Self.new) }
            #expect(said == "127.0.0.1:\(server.port) didn’t answer whether it took the new password, so jane may already have it. Try again: PuggleDB finds out.", "taken: \(taken)")
            try await Self.connector.changeExpiredPassword(profile, secrets: secrets, to: Self.new)
            #expect(server.queries.filter { $0.hasPrefix("ALTER USER") }.count == (taken ? 1 : 2))
            let session = try await Self.connector.connect(profile, secrets: ConnectionSecrets(password: Self.new))
            await session.disconnect()
        }
        // A password changed to something else meanwhile is the server’s refusal of the old one.
        let server = try await server()
        defer { server.stop() }
        server.changePassword(of: "jane", to: "Somebody-Elses-3")
        let said = await failure { try await Self.connector.changeExpiredPassword(server.profile(user: "jane"), secrets: secrets, to: Self.new) }
        #expect(said?.contains("refused the sign-in as jane: the password is wrong") == true, "\(said ?? "changed")")
    }

    @Test("A cancel once the statement is sent waits for the answer, which says the server has the new password; before it, nothing is sent: catches a changed password nobody keeps")
    func cancelled() async throws {
        let server = try await server { $0.passwordChangeDelay = .milliseconds(600) }
        defer { server.stop() }
        let profile = server.profile(user: "jane")
        let secrets = secrets
        let change = Task { try await Self.connector.changeExpiredPassword(profile, secrets: secrets, to: Self.new) }
        #expect(await MySQLClientTestSupport.eventually { server.queries.contains { $0.hasPrefix("ALTER USER") } || server.events.contains { if case .query = $0 { true } else { false } } })
        change.cancel()
        try await change.value

        let slow = try await self.server { $0.greetingDelay = .seconds(5) }
        defer { slow.stop() }
        let waiting = Task { try await Self.connector.changeExpiredPassword(slow.profile(user: "jane"), secrets: secrets, to: Self.new) }
        try await Task.sleep(for: .milliseconds(200))
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        #expect(slow.queries.isEmpty)
    }

    @Test("Through an SSH tunnel the change goes through it, and the tunnel closes after, refused or not: catches a change sent around the tunnel, or a tunnel left open")
    func throughATunnel() async throws {
        let server = try await server { settings in
            settings.refuseNewPassword = { $0.count < 12 ? ScriptedMySQLError(code: 1819, message: "Your password does not satisfy the current policy requirements") : nil }
        }
        defer { server.stop() }
        var behavior = SSHHarness.behavior()
        behavior.targets = { host, port in
            HostAddress(host: host, port: port).displayString == "db.internal:3306" ? MySQLBridgeTarget(port: server.port) : nil
        }
        let finalBehavior = behavior
        let started = LockedValue<[TestSSHServer]>([])
        var connector = MySQLConnector(appVersion: "9.9.9", sshHostKeys: RecordingHostKeyVerifier())
        connector.sshStreamOpener = { _, _, _, _ in
            let (sshServer, stream) = TestSSHServer.start(finalBehavior)
            started.withLock { $0.append(sshServer) }
            return stream
        }
        var profile = server.profile(user: "jane")
        profile.host = "db.internal"
        profile.port = nil
        profile.transport = .ssh
        profile.ssh = SSHSettings(host: "bastion.example.com", username: "deploy")
        let secrets = ConnectionSecrets(password: Self.old, sshPassword: SSHHarness.password)
        let said = await failure { try await connector.changeExpiredPassword(profile, secrets: secrets, to: "short") }
        #expect(said?.hasPrefix("db.internal:3306 refused the new password") == true, "\(said ?? "changed")")
        try await connector.changeExpiredPassword(profile, secrets: secrets, to: Self.new)
        #expect(started.value.count == 2 && server.queries.count == 2)
        for tunnel in started.value {
            #expect(await MySQLClientTestSupport.eventually { await tunnel.disconnectReceived })
        }
    }

    // MARK: The policy

    @Test("The server’s validate_password settings, the component’s or the plug-in’s, read as a sentence of what it asks for, and a server without them has no policy: catches advice for the wrong level or names")
    func policy() {
        let defaults = ["validate_password.policy": "MEDIUM", "validate_password.length": "8", "validate_password.mixed_case_count": "1",
                        "validate_password.number_count": "1", "validate_password.special_char_count": "1", "validate_password.check_user_name": "ON",
                        "validate_password.dictionary_file": "", "validate_password.changed_characters_percentage": "0"]
        #expect(MySQLPasswordPolicy(variables: defaults) == MySQLPasswordPolicy())
        #expect(MySQLPasswordPolicy().summary == "The server asks for at least 8 characters, with at least 1 upper and 1 lower case letter, 1 digit and 1 symbol. The account’s own name is refused.")
        var strong = defaults
        strong["validate_password.policy"] = "2"
        strong["validate_password.length"] = "12"
        strong["validate_password.number_count"] = "2"
        strong["validate_password.mixed_case_count"] = "2"
        strong["validate_password.special_char_count"] = "0"
        strong["validate_password.dictionary_file"] = "words.txt"
        strong["validate_password.changed_characters_percentage"] = "50"
        #expect(MySQLPasswordPolicy(variables: strong)?.summary == "The server asks for at least 12 characters, with at least 2 upper and 2 lower case letters and 2 digits. The account’s own name is refused. Words in the server’s dictionary are refused. 50% of its characters may have to differ from the old one’s.")
        let plugin = ["validate_password_policy": "LOW", "validate_password_length": "1", "validate_password_number_count": "1", "validate_password_check_user_name": "OFF"]
        #expect(MySQLPasswordPolicy(variables: plugin)?.summary == "The server asks for at least 1 character.")
        #expect(MySQLPasswordPolicy(variables: ["validate_password.policy": "LOW", "validate_password.length": "0"])?.summary == "The server asks for no particular length or characters.")
        #expect(MySQLPasswordPolicy(variables: [:]) == nil)
        #expect(MySQLPasswordPolicy.usualAdvice.contains("at least 8 characters"))
    }

    @Test("A connected session reads its server’s policy, or that it has none: catches settings never read")
    func readsPolicy() async throws {
        let rows = LockedValue<[[String?]]>([["validate_password.policy", "LOW"], ["validate_password.length", "10"]])
        let server = try await ScriptedMySQLServer.start { settings in
            settings.respond = { request in
                request.sql == MySQLAccountStatements.passwordValidationQuery ? .text(["Variable_name", "Value"], rows.value) : .ok()
            }
        }
        defer { server.stop() }
        let session = try await server.session()
        #expect(try await MySQLPasswordPolicy.read(session: session)?.summary == "The server asks for at least 10 characters.")
        rows.set([])
        #expect(try await MySQLPasswordPolicy.read(session: session) == nil)
        await session.disconnect()
    }
}
