import Foundation
import Testing
@testable import PuggleDBKit

/// Accounts whose password has expired, on every server the run started: the refusal, the new password, and what the
/// server refuses. Each test makes its accounts (`puggledb_t_expired…_<8 hex>`) and drops them.
@Suite("Live: MySQL expired passwords", .enabled(if: MySQLNetworkLive.hasServers), .inTurns, .timeLimit(.minutes(5)))
struct LiveMySQLExpiredPasswordTests {
    private let old = MySQLNetworkLive.accountPassword
    private let new = "Pug-Next-Pass-2"

    private var secrets: ConnectionSecrets { ConnectionSecrets(password: old) }

    /// What the tests need to know of a server: whether it takes only TLS, and its active sign-in plug-ins.
    private func facts(_ server: MySQLNetworkLive.Server) async throws -> (requiresTLS: Bool, plugins: Set<String>) {
        let admin = try await MySQLNetworkLive.admin(server)
        defer { Task { await admin.disconnect() } }
        let rows = try await admin.query("SELECT PLUGIN_NAME FROM information_schema.PLUGINS WHERE PLUGIN_TYPE = 'AUTHENTICATION' AND PLUGIN_STATUS = 'ACTIVE'", in: "").rows
        return (admin.server.requiresSecureTransport, Set(rows.compactMap { $0.first ?? nil }))
    }

    /// An account’s plug-in and whether its password has expired, as the server keeps them.
    private func account(_ user: String, on server: MySQLNetworkLive.Server) async throws -> [String?] {
        let admin = try await MySQLNetworkLive.admin(server)
        defer { Task { await admin.disconnect() } }
        return try await admin.query("SELECT plugin, password_expired FROM mysql.user WHERE User = '\(user)' AND Host = '%'", in: "").rows.first ?? []
    }

    private func sentence(_ body: () async throws -> Void) async -> String? {
        do {
            try await body()
            return nil
        } catch {
            return MySQLNetworkLive.describe(error)
        }
    }

    /// The refusal a connect is expected to end with.
    private func expired(_ profile: MySQLProfile, user: String, usedTLS: Bool) -> MySQLPasswordExpired {
        MySQLPasswordExpired(user: user, server: HostAddress(host: profile.host, port: profile.effectivePort).displayString, usedTLS: usedTLS)
    }

    @Test("An expired account is refused as that, over TLS and without it, and a new password signs it in, whatever its plug-in, which it keeps; the old one no longer does: catches a change the server never made, or an account moved to another plug-in")
    func changes() async throws {
        for server in MySQLNetworkLive.servers {
            let facts = try await facts(server)
            for plugin in ["caching_sha2_password", "mysql_native_password", "sha256_password"] where facts.plugins.contains(plugin) {
                for tlsMode in [MySQLTLSMode.required, .disabled] where tlsMode == .required || !facts.requiresTLS {
                    let note = "\(server) \(plugin) \(tlsMode.displayName)"
                    try await MySQLNetworkLive.withAccount(on: server, "expired", "IDENTIFIED WITH \(plugin) BY '\(old)' PASSWORD EXPIRE") { user in
                        var profile = MySQLNetworkLive.profile(server, user: user, tlsMode: tlsMode)
                        // The Aurora-like servers as the Aurora connections they stand for.
                        if server == .mysql80 || server == .mysql84 { profile.kind = .auroraMySQL }
                        let refusal = expired(profile, user: user, usedTLS: tlsMode == .required)
                        await #expect(throws: refusal, "\(note)") { _ = try await MySQLNetworkLive.connector.connect(profile, secrets: secrets) }
                        let steps = MySQLStepRecorder()
                        await #expect(throws: refusal, "\(note)") { _ = try await MySQLNetworkLive.connector.test(profile, secrets: secrets, progress: steps.progress) }
                        #expect(steps.last(.authenticating)?.outcome == .failed && steps.last(.serverVersion) == nil, "\(note)")
                        let keeps = LockedValue(0)
                        do {
                            let session = try await MySQLNetworkLive.connector.connect(profile, secrets: secrets, changingPasswordTo: new,
                                                                                       passwordChanged: { keeps.withLock { $0 += 1 } })
                            #expect(session.server.currentUser.hasPrefix(user + "@"), "\(note)")
                            #expect((session.server.tlsVersion != nil) == (tlsMode == .required), "\(note)")
                            #expect(try await session.query("SELECT 1", in: "").rows == [["1"]], "\(note)")
                            await session.disconnect()
                        } catch {
                            Issue.record("\(note): \(MySQLNetworkLive.describe(error))")
                        }
                        #expect(keeps.value == 1, "\(note)")
                        let kept = try await account(user, on: server)
                        #expect(kept == [plugin, "N"], "\(note)")
                        let refused = await MySQLNetworkLive.refusal(profile, secrets: secrets)
                        #expect(refused?.contains("refused the sign-in as \(user): the password is wrong") == true, "\(note): \(refused ?? "connected")")
                    }
                }
            }
        }
    }

    @Test("An account that must give its current password to change it (PASSWORD REQUIRE CURRENT) is given it, in one session: catches 3892 shown to the person")
    func requiresCurrentPassword() async throws {
        for server in MySQLNetworkLive.servers {
            try await MySQLNetworkLive.withAccount(on: server, "expiredcur", "IDENTIFIED BY '\(old)' PASSWORD EXPIRE PASSWORD REQUIRE CURRENT") { user in
                let profile = MySQLNetworkLive.profile(server, user: user)
                try await MySQLNetworkLive.connector.changeExpiredPassword(profile, secrets: secrets, to: new)
                let refused = await MySQLNetworkLive.refusal(profile, secrets: ConnectionSecrets(password: new))
                #expect(refused == nil, "\(server): \(refused ?? "")")
            }
        }
    }

    @Test("An account made without a password, to choose its first one, is asked for it the same way: catches an empty password sent as none")
    func firstPassword() async throws {
        for server in MySQLNetworkLive.servers {
            try await MySQLNetworkLive.withAccount(on: server, "expirednew", "PASSWORD EXPIRE") { user in
                let profile = MySQLNetworkLive.profile(server, user: user)
                await #expect(throws: expired(profile, user: user, usedTLS: true), "\(server)") {
                    _ = try await MySQLNetworkLive.connector.connect(profile, secrets: ConnectionSecrets())
                }
                try await MySQLNetworkLive.connector.changeExpiredPassword(profile, secrets: ConnectionSecrets(), to: new)
                let refused = await MySQLNetworkLive.refusal(profile, secrets: ConnectionSecrets(password: new))
                #expect(refused == nil, "\(server): \(refused ?? "")")
            }
        }
    }

    @Test("A password the history refuses (3638) says so and leaves the account as it was, and another one is taken: catches a raw refusal, or an account left half changed")
    func history() async throws {
        for server in MySQLNetworkLive.servers {
            try await MySQLNetworkLive.withAccount(on: server, "expiredhist", "IDENTIFIED BY '\(old)' PASSWORD EXPIRE PASSWORD HISTORY 2") { user in
                let profile = MySQLNetworkLive.profile(server, user: user)
                let refusal = expired(profile, user: user, usedTLS: true)
                let said = await sentence { try await MySQLNetworkLive.connector.changeExpiredPassword(profile, secrets: secrets, to: old) }
                #expect(said == "\(refusal.server) refused the new password: \(user) has had it before, and the server’s password history doesn’t let it be used again yet. Choose another.",
                        "\(server): \(said ?? "changed")")
                await #expect(throws: refusal, "\(server)") { _ = try await MySQLNetworkLive.connector.connect(profile, secrets: secrets) }
                try await MySQLNetworkLive.connector.changeExpiredPassword(profile, secrets: secrets, to: new)
                let refused = await MySQLNetworkLive.refusal(profile, secrets: ConnectionSecrets(password: new))
                #expect(refused == nil, "\(server): \(refused ?? "")")
            }
        }
    }

    @Test("Passwords with quotes, backslashes, spaces and characters outside ASCII are set exactly as typed, and so is one as long as caching_sha2_password takes; a longer one is refused: catches a password the person can’t sign in with again")
    func oddPasswords() async throws {
        for server in MySQLNetworkLive.servers {
            try await MySQLNetworkLive.withAccount(on: server, "expiredodd", "IDENTIFIED WITH caching_sha2_password BY '\(old)' PASSWORD EXPIRE") { user in
                let profile = MySQLNetworkLive.profile(server, user: user)
                var current = old
                for chosen in ["it's \"a\" `pug` \\ %_ ;-- /*", " spaces at both ends ", "Möpse—mögen “Würste” 🐶", String(repeating: "x", count: 256)] {
                    try await MySQLNetworkLive.connector.changeExpiredPassword(profile, secrets: ConnectionSecrets(password: current), to: chosen)
                    let refused = await MySQLNetworkLive.refusal(profile, secrets: ConnectionSecrets(password: chosen))
                    #expect(refused == nil, "\(server) “\(chosen.prefix(30))”: \(refused ?? "")")
                    guard refused == nil else { return }
                    current = chosen
                }
                let tooLong = await sentence {
                    try await MySQLNetworkLive.connector.changeExpiredPassword(profile, secrets: ConnectionSecrets(password: current), to: String(repeating: "y", count: 257))
                }
                #expect(tooLong?.hasSuffix(" refused the new password: the account’s sign-in plug-in takes at most 256 bytes. Choose a shorter one.") == true,
                        "\(server): \(tooLong ?? "taken")")
                let refused = await MySQLNetworkLive.refusal(profile, secrets: ConnectionSecrets(password: current))
                #expect(refused == nil, "\(server): the password before it still signs in: \(refused ?? "")")
            }
        }
    }

    /// Installs the password validation component for `body`, set to refuse nothing but a password that’s the account’s
    /// own name, so no other suite’s accounts are affected, and takes it out again however `body` ends.
    private func withPasswordValidation(on server: MySQLNetworkLive.Server, _ body: (any MySQLSession) async throws -> Void) async throws {
        try await MySQLLive.changingServerSettings {
            let admin = try await MySQLNetworkLive.admin(server)
            let component = "'file://component_validate_password'"
            do {
                // One left by a run that crashed.
                if try await MySQLPasswordPolicy.read(session: admin) != nil { _ = try await admin.execute("UNINSTALL COMPONENT \(component)", in: "") }
                _ = try await admin.execute("""
                    INSTALL COMPONENT \(component) SET GLOBAL validate_password.policy = LOW, GLOBAL validate_password.number_count = 0, \
                    GLOBAL validate_password.special_char_count = 0, GLOBAL validate_password.mixed_case_count = 0, \
                    GLOBAL validate_password.length = 0, GLOBAL validate_password.check_user_name = ON
                    """, in: "")
                do {
                    try await body(admin)
                } catch {
                    _ = try? await admin.execute("UNINSTALL COMPONENT \(component)", in: "")
                    throw error
                }
                _ = try await admin.execute("UNINSTALL COMPONENT \(component)", in: "")
                let left = try await MySQLPasswordPolicy.read(session: admin)
                #expect(left == nil, "\(server)")
            } catch {
                await admin.disconnect()
                throw error
            }
            await admin.disconnect()
        }
    }

    @Test("A password the server’s policy refuses (1819) says so, and another one is taken; a connected account reads the policy, and an expired one may not: catches a raw refusal, or advice nobody can read")
    func policy() async throws {
        // Where admin may install the component: the servers set up as a fresh install has them.
        for server in MySQLNetworkLive.servers where [.community80, .community84, .community97, .community2610].contains(server) {
            try await withPasswordValidation(on: server) { admin in
                let policy = try await MySQLPasswordPolicy.read(session: admin)
                #expect(policy?.summary == "The server asks for no particular length or characters. The account’s own name is refused.", "\(server)")
                try await MySQLNetworkLive.withAccount(on: server, "expiredpol", "IDENTIFIED BY '\(old)' PASSWORD EXPIRE") { user in
                    let profile = MySQLNetworkLive.profile(server, user: user)
                    let place = expired(profile, user: user, usedTLS: true).server
                    let said = await sentence { try await MySQLNetworkLive.connector.changeExpiredPassword(profile, secrets: secrets, to: user) }
                    #expect(said == "\(place) refused the new password: it doesn’t meet the server’s password policy. Choose a longer or more varied one.",
                            "\(server): \(said ?? "changed")")
                    // Nothing but the change is let through, so the policy can’t be read first.
                    let (factory, _) = try await MySQLNetworkLive.connector.makeFactory(profile, secrets: secrets, steps: StepReporter(nil), progress: nil)
                    let connection = try await factory.open(database: nil, for: .passwordChange)
                    let refused = await sentence { _ = try await connection.runInternal(MySQLAccountStatements.passwordValidationQuery) }
                    #expect(refused?.contains("ALTER USER") == true, "\(server): \(refused ?? "read")")
                    await connection.close()
                    try await MySQLNetworkLive.connector.changeExpiredPassword(profile, secrets: secrets, to: new)
                    let refusedAfter = await MySQLNetworkLive.refusal(profile, secrets: ConnectionSecrets(password: new))
                    #expect(refusedAfter == nil, "\(server): \(refusedAfter ?? "")")
                }
            }
        }
    }
}
