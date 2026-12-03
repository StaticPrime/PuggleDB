import Foundation
import Testing
@testable import PuggleDBKit

/// Client certificates against live servers that trust the test CA: accounts that `REQUIRE X509` or a particular
/// subject and issuer, signed in with the certificate from the profile’s TLS settings.
@Suite("Live: MySQL network client certificates",
       .enabled(if: !MySQLNetworkLive.testCertificateServers.isEmpty && MySQLNetworkLive.clientCertificate != nil), .inTurns, .timeLimit(.minutes(5)))
struct LiveMySQLNetworkCertificateTests {
    private let password = MySQLNetworkLive.accountPassword

    private func secrets(_ certificate: MySQLNetworkLive.ClientCertificate?) -> ConnectionSecrets {
        ConnectionSecrets(password: password, clientCertificate: certificate?.data, clientCertificatePassword: certificate?.password)
    }

    private func profile(_ server: MySQLNetworkLive.Server, user: String, certificate: Bool, tlsMode: MySQLTLSMode? = nil) -> MySQLProfile {
        var profile = MySQLNetworkLive.profile(server, user: user, tlsMode: tlsMode)
        profile.tls.usesClientCertificate = certificate
        return profile
    }

    @Test("An account that requires X509 signs in with the client certificate from the TLS settings, under every TLS mode that sends one, and is refused without it, or without TLS, with sentences: catches a certificate never sent")
    func requireX509() async throws {
        let certificate = try #require(MySQLNetworkLive.clientCertificate)
        for server in MySQLNetworkLive.testCertificateServers {
            try await MySQLNetworkLive.withAccount(on: server, "x509", "IDENTIFIED BY '\(password)' REQUIRE X509") { user in
                for mode in [MySQLTLSMode.required, .verifyCA, .verifyIdentity] {
                    let session = try await MySQLNetworkLive.connector.connect(profile(server, user: user, certificate: true, tlsMode: mode),
                                                                               secrets: secrets(certificate))
                    #expect(session.server.currentUser.hasPrefix(user + "@"), "\(server) \(mode.displayName)")
                    await session.disconnect()
                }
                let without = await MySQLNetworkLive.refusal(profile(server, user: user, certificate: false), secrets: secrets(nil))
                #expect(without?.contains("refused the sign-in as \(user): the password is wrong, or the account can’t sign in from this Mac.") == true,
                        "\(server) without a certificate: \(without ?? "connected")")
                let admin = try await MySQLNetworkLive.admin(server)
                let requiresTLS = admin.server.requiresSecureTransport
                await admin.disconnect()
                // A server that takes only TLS refuses it for that (3159), or, as 8.4 does, as a refused password (1045):
                // either way the sentence says to turn TLS on.
                let plain = await MySQLNetworkLive.refusal(profile(server, user: user, certificate: true, tlsMode: .disabled), secrets: secrets(certificate))
                #expect(plain?.hasSuffix("If the account requires TLS (REQUIRE SSL or X509), choose a TLS mode other than Disabled.") == true
                        || (requiresTLS && plain?.contains("takes only TLS connections") == true), "\(server) without TLS: \(plain ?? "connected")")
            }
        }
    }

    @Test("An account that requires a subject and an issuer takes the certificate with them and refuses another the same CA signed, with a sentence that points at the certificate: catches the wrong certificate sent")
    func requireSubject() async throws {
        let certificate = try #require(MySQLNetworkLive.clientCertificate)
        let other = try #require(MySQLNetworkLive.otherClientCertificate)
        let subject = try #require(certificate.subject)
        for server in MySQLNetworkLive.testCertificateServers {
            try await MySQLNetworkLive.withAccount(on: server, "subject",
                                                   "IDENTIFIED BY '\(password)' REQUIRE SUBJECT '\(subject)' AND ISSUER '/CN=PuggleDB Test CA'") { user in
                let session = try await MySQLNetworkLive.connector.connect(profile(server, user: user, certificate: true), secrets: secrets(certificate))
                #expect(session.server.currentUser.hasPrefix(user + "@"), "\(server)")
                await session.disconnect()
                let message = await MySQLNetworkLive.refusal(profile(server, user: user, certificate: true), secrets: secrets(other))
                #expect(message?.hasSuffix("If it requires a particular client certificate (REQUIRE SUBJECT or ISSUER), check that it’s the one in the TLS settings.") == true,
                        "\(server) with another certificate: \(message ?? "connected")")
            }
        }
    }

    @Test("A certificate a CA the server doesn’t trust signed is refused with a sentence: catches a refusal shown as a raw TLS error")
    func foreignCertificate() async throws {
        let foreign = try #require(MySQLNetworkLive.foreignClientCertificate)
        for server in MySQLNetworkLive.testCertificateServers {
            try await MySQLNetworkLive.withAccount(on: server, "foreign", "IDENTIFIED BY '\(password)' REQUIRE X509") { user in
                let message = await MySQLNetworkLive.refusal(profile(server, user: user, certificate: true), secrets: secrets(foreign))
                #expect(message?.hasSuffix("failed: the server doesn’t trust the client certificate in the TLS settings, since no certificate authority it trusts signed it.") == true,
                        "\(server): \(message ?? "connected")")
            }
        }
    }

    @Test("A client certificate that can’t be opened, or none chosen, fails Test Connection’s connecting step before anything is sent, with a sentence: catches a certificate problem shown as the server’s")
    func unreadableCertificate() async throws {
        let certificate = try #require(MySQLNetworkLive.clientCertificate)
        let server = try #require(MySQLNetworkLive.testCertificateServers.first)
        var wrong = secrets(certificate)
        wrong.clientCertificatePassword = "not-the-password"
        let cases: [(ConnectionSecrets, String)] = [
            (wrong, "The client certificate couldn’t be opened: its password is wrong."),
            (secrets(nil), "The connection uses a client certificate, but none was chosen. Choose its .p12 file in the TLS settings."),
            (ConnectionSecrets(password: password, clientCertificate: Data("not a p12".utf8)), "The client certificate couldn’t be read"),
        ]
        for (secrets, sentence) in cases {
            let steps = MySQLStepRecorder()
            do {
                _ = try await MySQLNetworkLive.connector.test(profile(server, user: MySQLNetworkLive.user, certificate: true), secrets: secrets,
                                                              progress: steps.progress)
                Issue.record("\(sentence): connected")
            } catch {
                #expect(MySQLNetworkLive.describe(error).hasPrefix(sentence), "\(MySQLNetworkLive.describe(error))")
                #expect(steps.last(.connecting)?.outcome == .failed, "\(sentence)")
                #expect(steps.last(.authenticating) == nil, "nothing was signed in")
            }
        }
    }
}

/// Every sign-in plug-in path against live servers, with accounts made for each test: caching_sha2_password’s full
/// authentication over TLS and with the server’s RSA key, sha256_password, mysql_native_password where the server has
/// it, and the server’s refusals.
@Suite("Live: MySQL network sign-in", .enabled(if: MySQLNetworkLive.hasServers), .inTurns, .timeLimit(.minutes(5)))
struct LiveMySQLNetworkSignInTests {
    private let password = MySQLNetworkLive.accountPassword
    private var secrets: ConnectionSecrets { ConnectionSecrets(password: password) }

    /// Signs in as `user` twice under `tlsMode`, checking who the server says signed in.
    private func signsInTwice(_ server: MySQLNetworkLive.Server, user: String, tlsMode: MySQLTLSMode, _ note: String) async {
        for attempt in ["first (full authentication)", "second (from the server’s cache)"] {
            do {
                let session = try await MySQLNetworkLive.connector.connect(MySQLNetworkLive.profile(server, user: user, tlsMode: tlsMode), secrets: secrets)
                #expect(session.server.currentUser.hasPrefix(user + "@"), "\(server) \(note), \(attempt)")
                #expect((session.server.tlsVersion != nil) == (tlsMode != .disabled), "\(server) \(note), \(attempt)")
                await session.disconnect()
            } catch {
                Issue.record("\(server) \(note), \(attempt): \(MySQLNetworkLive.describe(error))")
            }
        }
    }

    /// Whether the server requires TLS, and whether it has a plug-in active.
    private func facts(_ server: MySQLNetworkLive.Server, plugin: String) async throws -> (requiresTLS: Bool, hasPlugin: Bool) {
        let admin = try await MySQLNetworkLive.admin(server)
        defer { Task { await admin.disconnect() } }
        let result = try await admin.query("SELECT PLUGIN_STATUS FROM information_schema.PLUGINS WHERE PLUGIN_NAME = '\(plugin)'", in: "")
        return (admin.server.requiresSecureTransport, result.rows.first?.first == "ACTIVE")
    }

    @Test("caching_sha2_password signs a new account in by full authentication, over TLS with the password and without TLS with the server’s RSA key, then from the server’s cache: catches a broken full authentication or RSA exchange")
    func cachingSHA2() async throws {
        for server in MySQLNetworkLive.servers {
            let (requiresTLS, _) = try await facts(server, plugin: "caching_sha2_password")
            try await MySQLNetworkLive.withAccount(on: server, "sha2tls", "IDENTIFIED WITH caching_sha2_password BY '\(password)'") { user in
                await signsInTwice(server, user: user, tlsMode: .required, "over TLS")
            }
            guard !requiresTLS else { continue }
            try await MySQLNetworkLive.withAccount(on: server, "sha2rsa", "IDENTIFIED WITH caching_sha2_password BY '\(password)'") { user in
                await signsInTwice(server, user: user, tlsMode: .disabled, "without TLS")
            }
        }
    }

    @Test("sha256_password signs in over TLS with the password and without TLS with the server’s RSA key, where the server still has it: catches a broken sha256_password exchange")
    func sha256() async throws {
        var tried = 0
        for server in MySQLNetworkLive.servers {
            let (requiresTLS, hasPlugin) = try await facts(server, plugin: "sha256_password")
            guard hasPlugin else { continue }
            tried += 1
            try await MySQLNetworkLive.withAccount(on: server, "sha256", "IDENTIFIED WITH sha256_password BY '\(password)'") { user in
                await signsInTwice(server, user: user, tlsMode: .required, "sha256_password over TLS")
                if !requiresTLS { await signsInTwice(server, user: user, tlsMode: .disabled, "sha256_password without TLS") }
            }
        }
        #expect(tried > 0, "no server had sha256_password")
    }

    @Test("mysql_native_password signs in where the server has it, and where it hasn’t (8.4 by default, 9.0 and later), an account left on it is refused with a sentence that names it: catches a broken native scramble or a raw refusal")
    func nativePassword() async throws {
        for server in MySQLNetworkLive.servers {
            let (requiresTLS, hasPlugin) = try await facts(server, plugin: "mysql_native_password")
            if hasPlugin {
                try await MySQLNetworkLive.withAccount(on: server, "native", "IDENTIFIED WITH mysql_native_password BY '\(password)'") { user in
                    await signsInTwice(server, user: user, tlsMode: .required, "mysql_native_password over TLS")
                    if !requiresTLS { await signsInTwice(server, user: user, tlsMode: .disabled, "mysql_native_password without TLS") }
                }
                continue
            }
            do {
                try await MySQLNetworkLive.withAccount(on: server, "native", "IDENTIFIED WITH mysql_native_password BY '\(password)'") { _ in }
                Issue.record("\(server) made an account on mysql_native_password, which it doesn’t have")
            } catch let error as any RelationalServerError {
                #expect(error.serverMessage.number == 1524, "\(server): \(error.serverMessage.message)")
            }
            // An account a server upgraded from 8.0 keeps on the plug-in: its row says so, and the server can’t load it.
            try await MySQLNetworkLive.withAccount(on: server, "nativeold") { user in
                let admin = try await MySQLNetworkLive.admin(server)
                defer { Task { await admin.disconnect() } }
                _ = try await admin.execute("UPDATE mysql.user SET plugin = 'mysql_native_password' WHERE User = '\(user)' AND Host = '%'", in: "")
                do {
                    _ = try await admin.execute("FLUSH PRIVILEGES", in: "")
                } catch let error as any RelationalServerError {
                    Issue.record("\(server) refused FLUSH PRIVILEGES: \(error.serverMessage.message)")
                    return
                }
                let message = await MySQLNetworkLive.refusal(MySQLNetworkLive.profile(server, user: user), secrets: secrets)
                #expect(message?.contains("mysql_native_password") == true, "\(server): \(message ?? "connected")")
            }
        }
    }

    /// Test Connection’s failure: its sentence, and the step that failed.
    private func testFailure(_ profile: MySQLProfile, secrets: ConnectionSecrets) async -> (String, ConnectionTestStep.Kind?)? {
        let steps = MySQLStepRecorder()
        do {
            _ = try await MySQLNetworkLive.connector.test(profile, secrets: secrets, progress: steps.progress)
            return nil
        } catch {
            return (MySQLNetworkLive.describe(error), steps.all.last { $0.outcome == .failed }?.kind)
        }
    }

    @Test("A wrong password, an unknown account, a locked account and an expired password each get their own sentence, on Test Connection’s Authenticating step: catches the server’s refusals shown raw, mixed up or on the wrong step")
    func refusals() async throws {
        for server in MySQLNetworkLive.servers {
            let wrong = await MySQLNetworkLive.refusal(MySQLNetworkLive.profile(server), secrets: ConnectionSecrets(password: "not-the-password"))
            #expect(wrong?.contains("refused the sign-in as \(MySQLNetworkLive.user): the password is wrong") == true, "\(server): \(wrong ?? "connected")")
            let tested = await testFailure(MySQLNetworkLive.profile(server), secrets: ConnectionSecrets(password: "not-the-password"))
            #expect(tested?.1 == .authenticating, "\(server): \(tested.map { "\($0.1.map { "\($0)" } ?? "no step"): \($0.0)" } ?? "connected")")
            let unknown = await MySQLNetworkLive.refusal(MySQLNetworkLive.profile(server, user: "puggledb_t_nobody_00000000"), secrets: secrets)
            #expect(unknown?.contains("refused the sign-in as puggledb_t_nobody_00000000") == true, "\(server): \(unknown ?? "connected")")
            try await MySQLNetworkLive.withAccount(on: server, "locked", "IDENTIFIED BY '\(password)' ACCOUNT LOCK") { user in
                let failure = await testFailure(MySQLNetworkLive.profile(server, user: user), secrets: secrets)
                #expect(failure?.0.contains("The account \(user) is locked") == true && failure?.1 == .authenticating, "\(server): \(failure?.0 ?? "connected")")
            }
            // A connection that’s to work doesn’t say PuggleDB handles expired passwords (CLIENT_CAN_HANDLE_EXPIRED_PASSWORDS),
            // so the server refuses the sign-in itself (1862) rather than letting in a session that may only set a new one.
            try await MySQLNetworkLive.withAccount(on: server, "expired", "IDENTIFIED BY '\(password)' PASSWORD EXPIRE") { user in
                let failure = await testFailure(MySQLNetworkLive.profile(server, user: user), secrets: secrets)
                #expect(failure?.0.hasPrefix("The password for \(user) on ") == true && failure?.0.contains(" has expired. Choose a new one") == true
                        && failure?.1 == .authenticating, "\(server): \(failure?.0 ?? "connected")")
            }
        }
    }
}
