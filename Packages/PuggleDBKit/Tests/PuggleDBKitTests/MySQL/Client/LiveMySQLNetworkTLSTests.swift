import Foundation
import Security
import Testing
@testable import PuggleDBKit

/// Every TLS mode against live servers: ones whose certificate the test CA signed (for localhost and 127.0.0.1), and a
/// fresh MySQL 8.4 install with the certificates it made itself (ten years long, without names).
@Suite("Live: MySQL network TLS", .enabled(if: MySQLNetworkLive.hasServers), .inTurns, .timeLimit(.minutes(5)))
struct LiveMySQLNetworkTLSTests {
    private var connector: MySQLConnector { MySQLNetworkLive.connector }

    /// Connects, checks the session used TLS (or didn’t), and disconnects.
    private func connects(_ profile: MySQLProfile, overTLS: Bool = true, secrets: ConnectionSecrets = MySQLNetworkLive.secrets,
                          _ note: String) async {
        do {
            let session = try await connector.connect(profile, secrets: secrets)
            #expect((session.server.tlsVersion != nil) == overTLS, "\(note): TLS \(session.server.tlsVersion ?? "off")")
            await session.disconnect()
        } catch {
            Issue.record("\(note) should connect: \(MySQLNetworkLive.describe(error))")
        }
    }

    @Test("Against the test CA’s certificate, Preferred and Required take it unchecked, the verifying modes refuse it under the Mac’s authorities and take it under the test CA, Verify Identity only for a name it lists, and Disabled goes in the clear unless the server takes only TLS: catches a mode that checks too little or too much")
    func modesWithTestCertificate() async throws {
        let servers = MySQLNetworkLive.servers.filter(\.hasTestCertificate)
        guard !servers.isEmpty else { return }
        let testCA = try #require(MySQLNetworkLive.testCA, "PUGGLEDB_LIVE_MYSQL_TLS_CA names the test CA’s certificate")
        for server in servers {
            let admin = try await MySQLNetworkLive.admin(server)
            let requiresTLS = admin.server.requiresSecureTransport
            await admin.disconnect()
            for mode in [MySQLTLSMode.preferred, .required] {
                var profile = MySQLNetworkLive.profile(server, tlsMode: mode)
                profile.certificateAuthorities = .system
                await connects(profile, "\(server) \(mode.displayName) under the Mac’s authorities")
            }
            for mode in [MySQLTLSMode.verifyCA, .verifyIdentity] {
                var profile = MySQLNetworkLive.profile(server, tlsMode: mode)
                profile.certificateAuthorities = .system
                let message = await MySQLNetworkLive.refusal(profile, secrets: MySQLNetworkLive.secrets)
                #expect(message?.contains("isn’t signed by a certificate authority this Mac trusts. Add the server’s CA certificate in the TLS settings") == true,
                        "\(server) \(mode.displayName): \(message ?? "connected")")
            }
            for (mode, host) in [(MySQLTLSMode.verifyCA, "127.0.0.1"), (.verifyIdentity, "127.0.0.1"), (.verifyIdentity, "localhost")] {
                var profile = MySQLNetworkLive.profile(server, tlsMode: mode)
                profile.host = host
                profile.certificateAuthorities = .custom(testCA)
                await connects(profile, "\(server) \(mode.displayName) as \(host) under the test CA")
            }
            let (host, port) = try #require(MySQLNetworkLive.address(server))
            try await AWSTestHooks.withOverrides(hosts: ["db.puggledb.test": (host, port)]) {
                var profile = MySQLNetworkLive.profile(server, tlsMode: .verifyIdentity)
                profile.host = "db.puggledb.test"
                let message = await MySQLNetworkLive.refusal(profile, secrets: MySQLNetworkLive.secrets)
                #expect(message?.contains("The server’s certificate isn’t valid for db.puggledb.test.") == true, "\(server): \(message ?? "connected")")
                #expect(message?.contains("use the TLS mode Verify CA") == true, "\(server): \(message ?? "connected")")
                profile.tlsMode = .verifyCA
                await connects(profile, "\(server) Verify CA as db.puggledb.test")
            }
            let plain = MySQLNetworkLive.profile(server, tlsMode: .disabled)
            if requiresTLS {
                let message = await MySQLNetworkLive.refusal(plain, secrets: MySQLNetworkLive.secrets)
                #expect(message?.contains("takes only TLS connections (require_secure_transport is on). Choose a TLS mode other than Disabled.") == true,
                        "\(server) Disabled: \(message ?? "connected")")
            } else {
                await connects(plain, overTLS: false, "\(server) Disabled")
            }
        }
    }

    @Test("Against a fresh install’s own certificate, Preferred and Required connect, the Mac’s authorities and another CA refuse it, Verify CA takes it under the server’s own ca.pem, and Verify Identity then refuses the name and suggests Verify CA: catches macOS’s rules for web servers refusing MySQL’s own certificates",
          .enabled(if: MySQLNetworkLive.address(.autocert84) != nil && MySQLNetworkLive.autoGeneratedCA != nil))
    func modesWithAutoGeneratedCertificate() async throws {
        let server = MySQLNetworkLive.Server.autocert84
        let ownCA = try #require(MySQLNetworkLive.autoGeneratedCA)
        for mode in [MySQLTLSMode.preferred, .required] {
            await connects(MySQLNetworkLive.profile(server, tlsMode: mode), "\(mode.displayName)")
        }
        for mode in [MySQLTLSMode.verifyCA, .verifyIdentity] {
            var profile = MySQLNetworkLive.profile(server, tlsMode: mode)
            profile.certificateAuthorities = .system
            let message = await MySQLNetworkLive.refusal(profile, secrets: MySQLNetworkLive.secrets)
            #expect(message?.contains("isn’t signed by a certificate authority this Mac trusts") == true, "\(mode.displayName): \(message ?? "connected")")
            if let testCA = MySQLNetworkLive.testCA {
                profile.certificateAuthorities = .custom(testCA)
                let other = await MySQLNetworkLive.refusal(profile, secrets: MySQLNetworkLive.secrets)
                #expect(other?.contains("isn’t signed by the CA certificate in the TLS settings") == true, "\(mode.displayName) under another CA: \(other ?? "connected")")
            }
        }
        var profile = MySQLNetworkLive.profile(server, tlsMode: .verifyCA)
        profile.certificateAuthorities = .custom(ownCA)
        await connects(profile, "Verify CA under the server’s own ca.pem")
        for host in ["127.0.0.1", "localhost"] {
            profile.tlsMode = .verifyIdentity
            profile.host = host
            let message = await MySQLNetworkLive.refusal(profile, secrets: MySQLNetworkLive.secrets)
            #expect(message?.contains("The server’s certificate isn’t valid for \(host).") == true, "Verify Identity as \(host): \(message ?? "connected")")
            #expect(message?.contains("use the TLS mode Verify CA, which doesn’t check the name") == true, "Verify Identity as \(host): \(message ?? "connected")")
        }
        await connects(MySQLNetworkLive.profile(server, tlsMode: .disabled), overTLS: false, "Disabled")
    }

    @Test("TLS 1.2 and TLS 1.3 both connect to every server, and the version and cipher PuggleDB reports are the server’s own Ssl_version and Ssl_cipher: catches a TLS 1.2 handshake that fails or a cipher misnamed")
    func versions() async throws {
        for server in MySQLNetworkLive.servers {
            for (maximum, name) in [(tls_protocol_version_t.TLSv12, "TLSv1.2"), (.TLSv13, "TLSv1.3")] {
                var connector = MySQLNetworkLive.connector
                connector.tlsMaximumVersion = maximum
                let session = try await connector.connect(MySQLNetworkLive.profile(server), secrets: MySQLNetworkLive.secrets)
                #expect(session.server.tlsVersion == name, "\(server)")
                let version = try await MySQLNetworkLive.status("Ssl_version", on: session)
                let cipher = try await MySQLNetworkLive.status("Ssl_cipher", on: session)
                #expect(version == name, "\(server) at most \(name)")
                #expect(cipher == session.server.tlsCipher, "\(server) at most \(name): the server says \(cipher ?? "nothing")")
                await session.disconnect()
            }
        }
    }
}
