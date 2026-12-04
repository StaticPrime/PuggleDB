import Foundation
import Testing
@testable import PuggleDBKit

/// Signing in to the live MariaDB servers on MariaDB connections.
@Suite("Live: MariaDB sign-in", .enabled(if: MariaDBClientLive.hasServers), .serialized, .timeLimit(.minutes(5)))
struct LiveMariaDBSignInTests {
    typealias Live = MariaDBClientLive

    /// Signs in, checks the server and TLS, runs a statement and disconnects.
    static func signsIn(_ profile: MySQLProfile, tls: Bool, _ comment: String) async throws {
        let session = try await Live.connector.connect(profile, secrets: Live.secrets)
        #expect(session.server.flavor == .mariaDB && session.server.version >= MySQLVersion(major: 10, minor: 11), "\(comment)")
        #expect((session.server.tlsVersion != nil) == tls, "\(comment)")
        #expect(try await session.query("SELECT 1 + 1", in: "").rows.first?.first == "2", "\(comment)")
        await session.disconnect()
    }

    @Test("A MariaDB connection signs in with mysql_native_password, with TLS and without, reads the server as MariaDB 10.11 or later, and Test Connection words its steps for MariaDB: catches MariaDB refused on its own kind of connection")
    func nativePassword() async throws {
        for server in Live.servers {
            for tlsMode in [MySQLTLSMode.preferred, .disabled] {
                try await Self.signsIn(Live.profile(server, tlsMode: tlsMode), tls: tlsMode == .preferred, "\(server) \(tlsMode)")
            }
            let steps = LockedValue<[ConnectionTestStep]>([])
            _ = try await Live.connector.test(Live.profile(server), secrets: Live.secrets) { step in steps.withLock { $0.append(step) } }
            let discovering = steps.value.last { $0.kind == .discovering }
            #expect(discovering?.detail == "Not needed: a MariaDB connection works with one server.", "\(server)")
            #expect(!steps.value.contains { $0.detail.contains("MySQL") }, "\(server): \(steps.value.map(\.detail))")
        }
    }

    @Test("An ed25519 account signs in on both servers, with TLS and without: catches a signature the server refuses")
    func ed25519() async throws {
        for server in Live.servers {
            for tlsMode in [MySQLTLSMode.preferred, .disabled] {
                try await Self.signsIn(Live.profile(server, user: Live.ed25519User, tlsMode: tlsMode), tls: tlsMode == .preferred, "\(server) \(tlsMode)")
            }
        }
        let refusal = await Live.refusal(Live.profile(Live.servers[0], user: Live.ed25519User), password: Live.password + "x")
        #expect(refusal?.contains("the password is wrong") == true, "\(refusal ?? "signed in")")
    }

    @Test("A parsec account signs in on MariaDB 12.3, with TLS and without: catches a key derived or signed otherwise than the server checks")
    func parsec() async throws {
        for server in Live.servers where server.hasParsec {
            for tlsMode in [MySQLTLSMode.preferred, .disabled] {
                try await Self.signsIn(Live.profile(server, user: Live.parsecUser, tlsMode: tlsMode), tls: tlsMode == .preferred, "\(server) \(tlsMode)")
            }
            let refusal = await Live.refusal(Live.profile(server, user: Live.parsecUser), password: "wrong")
            #expect(refusal?.contains("the password is wrong") == true, "\(refusal ?? "signed in")")
        }
    }

    @Test("MariaDB 12.3’s own self-signed certificate passes Verify CA and Verify Identity against the Mac’s authorities once the password proves it, for native, ed25519 and parsec accounts; with a chosen CA it’s refused as before: catches zero-configuration TLS refused, or a certificate let through without the proof")
    func zeroConfigurationTLS() async throws {
        for server in Live.servers where !server.hasTestCertificate {
            for user in [Live.user, Live.ed25519User, Live.parsecUser] {
                for tlsMode in [MySQLTLSMode.verifyCA, .verifyIdentity] {
                    try await Self.signsIn(Live.profile(server, user: user, tlsMode: tlsMode), tls: true, "\(server) \(user) \(tlsMode)")
                }
            }
            if let testCA = Live.testCA {
                let refusal = await Live.refusal(Live.profile(server, tlsMode: .verifyCA, authorities: .custom(testCA)))
                #expect(refusal?.localizedCaseInsensitiveContains("certificate") == true, "\(refusal ?? "signed in")")
            }
            let wrong = await Live.refusal(Live.profile(server, tlsMode: .verifyIdentity), password: "wrong")
            #expect(wrong?.contains("the password is wrong") == true, "\(wrong ?? "signed in")")
        }
    }

    @Test("MariaDB 10.11’s certificate from the test CA passes Verify Identity with that CA, and a CA-signed certificate the Mac doesn’t trust is refused with no proof asked: catches the proof standing in for a missing authority")
    func testCertificate() async throws {
        for server in Live.servers where server.hasTestCertificate {
            let testCA = try #require(Live.testCA)
            try await Self.signsIn(Live.profile(server, tlsMode: .verifyIdentity, authorities: .custom(testCA)), tls: true, "\(server) test CA")
            let refusal = await Live.refusal(Live.profile(server, tlsMode: .verifyCA))
            #expect(refusal?.localizedCaseInsensitiveContains("certificate") == true, "\(refusal ?? "signed in")")
        }
    }

    @Test("A MySQL or Amazon Aurora MySQL connection to MariaDB is refused in one sentence that says to choose MariaDB: catches MariaDB opened as MySQL")
    func otherKindsRefused() async throws {
        for server in Live.servers {
            for (kind, name) in [(DatabaseKind.mySQL, "a MySQL connection"), (.auroraMySQL, "an Amazon Aurora MySQL connection")] {
                let refusal = await Live.refusal(Live.profile(server, kind: kind))
                #expect(refusal?.hasPrefix("This server is MariaDB 1") == true, "\(server) \(kind): \(refusal ?? "signed in")")
                #expect(refusal?.hasSuffix(", which \(name) doesn’t work with: choose MariaDB in New Connection to connect to it.") == true,
                        "\(server) \(kind): \(refusal ?? "signed in")")
            }
        }
    }
}
