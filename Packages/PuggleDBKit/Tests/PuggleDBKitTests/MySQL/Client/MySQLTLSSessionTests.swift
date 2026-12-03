import Foundation
import Network
import Security
import Testing
@testable import PuggleDBKit

/// TLS sessions never carry one connection’s trust to another. Network.framework keeps TLS 1.2 sessions for the whole
/// process and doesn’t check the certificate of a connection that resumes one, so MySQL connections never resume any:
/// tried against a scripted server that picks TLS 1.2 and hands out sessions, as MySQL’s servers do.
@Suite("MySQL TLS sessions", .timeLimit(.minutes(1)))
struct MySQLTLSSessionTests {
    private static let connector = MySQLConnector(appVersion: "test")

    private static func server(requiresClientCertificate: Bool = false) async throws -> ScriptedMySQLServer {
        try await ScriptedMySQLServer.start { settings in
            settings.offersTLS = true
            settings.tlsMaximumVersion = .TLSv12
            settings.requiresClientCertificate = requiresClientCertificate
        }
    }

    /// The TLS version a connect gets, or the sentence it fails with.
    private static func outcome(_ profile: MySQLProfile, secrets: ConnectionSecrets) async -> String {
        do {
            let session = try await connector.connect(profile, secrets: secrets)
            let version = session.server.tlsVersion ?? "no TLS"
            await session.disconnect()
            return version
        } catch {
            return (error as? DatabaseError)?.errorDescription ?? "\(error)"
        }
    }

    @Test("After a Preferred connection, Verify Identity still refuses a certificate the Mac doesn’t trust, and nothing signs in: catches a resumed TLS session that skips the certificate check")
    func preferredThenVerifyIdentity() async throws {
        let server = try await Self.server()
        defer { server.stop() }
        let untrusted = "The server’s certificate isn’t trusted: it isn’t signed by a certificate authority this Mac trusts. Add the server’s CA certificate in the TLS settings."
        for lax in [MySQLTLSMode.preferred, .required] {
            #expect(await Self.outcome(server.profile(host: "localhost", tlsMode: lax), secrets: server.secrets) == "TLSv1.2")
            let signIns = server.signIns.count
            for strict in [MySQLTLSMode.verifyIdentity, .verifyCA] {
                #expect(await Self.outcome(server.profile(host: "localhost", tlsMode: strict), secrets: server.secrets) == untrusted,
                        "\(strict.displayName) after \(lax.displayName)")
            }
            #expect(server.signIns.count == signIns, "nothing signed in unchecked after \(lax.displayName)")
        }
    }

    @Test("After Verify CA with the server’s own authority, Verify CA and Verify Identity with another authority still refuse it: catches a TLS session that carries one profile’s authorities to another")
    func otherAuthorities() async throws {
        let server = try await Self.server()
        defer { server.stop() }
        let authority = try ScriptedMySQLServer.certificateAuthority()
        let other = CACertificate(fileName: "other.pem", pem: String(decoding: try PGTestTLS.data("ca.pem", subdirectory: "Fixtures/RedisTLS"), as: UTF8.self))
        func profile(_ mode: MySQLTLSMode, _ authorities: MySQLCertificateAuthorities) -> MySQLProfile {
            server.profile(host: "localhost", tlsMode: mode) { $0.certificateAuthorities = authorities }
        }
        #expect(await Self.outcome(profile(.verifyCA, .custom(authority)), secrets: server.secrets) == "TLSv1.2")
        let signIns = server.signIns.count
        for mode in [MySQLTLSMode.verifyCA, .verifyIdentity] {
            #expect(await Self.outcome(profile(mode, .custom(other)), secrets: server.secrets)
                    == "The server’s certificate isn’t trusted: it isn’t signed by the CA certificate in the TLS settings.", "\(mode.displayName), another authority")
            #expect(await Self.outcome(profile(mode, .system), secrets: server.secrets).contains("isn’t signed by a certificate authority this Mac trusts"),
                    "\(mode.displayName), the Mac’s authorities")
        }
        #expect(server.signIns.count == signIns, "nothing signed in unchecked")
    }

    @Test("A connection without a client certificate never uses one another connection presented, whatever its mode: catches a TLS session that carries a client certificate to another profile")
    func clientCertificates() async throws {
        let server = try await Self.server(requiresClientCertificate: true)
        defer { server.stop() }
        var secrets = server.secrets
        secrets.clientCertificate = try PGTestTLS.data("client.p12")
        secrets.clientCertificatePassword = PGTestTLS.password
        let presenting = server.profile(host: "localhost", tlsMode: .required) { $0.tls.usesClientCertificate = true }
        #expect(await Self.outcome(presenting, secrets: secrets) == "TLSv1.2")
        let signIns = server.signIns.count
        for mode in [MySQLTLSMode.preferred, .required] {
            let refused = await Self.outcome(server.profile(host: "localhost", tlsMode: mode), secrets: server.secrets)
            #expect(refused.contains("It may require a client certificate"), "\(mode.displayName): \(refused)")
        }
        #expect(server.signIns.count == signIns, "the server asks for a certificate, and got none")
    }

    @Test("A TLS connection whose mode checks the certificate is refused when the check never ran, and one whose mode doesn’t isn’t: catches a connection that counts as checked without the check")
    func uncheckedCertificates() {
        func refusal(_ mode: MySQLTLSMode, usedTLS: Bool = true, checked: Bool) -> DatabaseError? {
            MySQLNetworkStream.uncheckedCertificateRefusal(mode: mode, usedTLS: usedTLS, wasChecked: checked, place: "db:3306")
        }
        #expect(refusal(.verifyIdentity, checked: false) == .configuration(
            message: "The secure connection to db:3306 was made without checking the server’s certificate, which the TLS mode Verify Identity asks for, so PuggleDB closed it."))
        #expect(refusal(.verifyCA, checked: false)?.errorDescription?.contains("the TLS mode Verify CA asks for") == true)
        for mode in MySQLTLSMode.allCases { #expect(refusal(mode, checked: true) == nil, "\(mode.displayName)") }
        for mode in [MySQLTLSMode.disabled, .preferred, .required] { #expect(refusal(mode, checked: false) == nil, "\(mode.displayName)") }
    }
}
