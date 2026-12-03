import Foundation
import Network
import Security
import Testing
@testable import PuggleDBKit

/// TLS sessions never carry one PostgreSQL connection’s trust to another, after an SSLRequest or with direct TLS: no
/// connection resumes one (see `NetworkTransport.makeTLSOptions`). Tried against a scripted server that picks TLS 1.2 and
/// hands out sessions, as a load balancer in front of a server may, and under TLS 1.3.
@Suite("PostgreSQL TLS sessions", .timeLimit(.minutes(1)))
struct PGTLSSessionTests {
    /// A server with the RedisTLS fixture’s certificate, for localhost and signed by its `ca.pem`.
    private static func server(_ version: tls_protocol_version_t, requestsClientCertificate: Bool = false) async throws -> ScriptedPostgresServer {
        try await ScriptedPostgresServer.start { settings in
            settings.offersTLS = true
            settings.tlsMaximumVersion = version
            settings.tlsIdentity = (name: "server", folder: "Fixtures/RedisTLS")
            settings.requestsClientCertificate = requestsClientCertificate
        }
    }

    private static func profile(_ server: ScriptedPostgresServer, _ mode: PostgresSSLMode, direct: Bool, ca: CACertificate? = nil,
                                usesClientCertificate: Bool = false) -> PostgresProfile {
        server.profile(sslMode: mode) { profile in
            profile.hosts = [PostgresHost(host: "localhost", port: Int(server.port))]
            profile.tls.caCertificate = ca
            profile.tls.usesClientCertificate = usesClientCertificate
            if direct { profile.extraParameters["sslnegotiation"] = "direct" }
        }
    }

    /// One connection, which the server answers: its TLS version.
    private static func connect(_ server: ScriptedPostgresServer, _ profile: PostgresProfile, secrets: ConnectionSecrets = ConnectionSecrets()) async throws
        -> String? {
        let request = try PGTLSPlan(profile: profile, secrets: secrets).first
        let stream = try await PGNetworkStream.open(host: "localhost", port: Int(server.port), options: PGStreamOptions(connectTimeout: .seconds(30), tls: request))
        defer { stream.close() }
        try await stream.send(PGFrontend.startup([("user", "alice"), ("database", "postgres")]))
        _ = try await stream.receive()
        return stream.tlsVersion
    }

    /// The TLS version Test Connection gets, or the sentence it fails with.
    private static func outcome(_ profile: PostgresProfile) async -> String {
        do {
            return try await PostgresClientConnector.scripted().test(PostgresConnectionRequest(profile: profile, secrets: ConnectionSecrets())) { _ in }.tlsVersion ?? "no TLS"
        } catch {
            return (error as? DatabaseError)?.errorDescription ?? "\(error)"
        }
    }

    @Test("After a connection that doesn’t check the certificate, verify-ca and verify-full still refuse one the Mac doesn’t trust, and nothing signs in: catches a resumed TLS session that skips the certificate check",
          arguments: TLSSessionSupport.versions, [false, true])
    func uncheckedThenChecked(_ version: tls_protocol_version_t, direct: Bool) async throws {
        let server = try await Self.server(version)
        defer { server.stop() }
        for unchecked in direct ? [PostgresSSLMode.require] : [.prefer, .require] {
            for checked in [PostgresSSLMode.verifyCA, .verifyFull] {
                #expect(try await Self.connect(server, Self.profile(server, unchecked, direct: direct)) == TLSSessionSupport.name(version))
                let startups = server.startups.count
                #expect(await Self.outcome(Self.profile(server, checked, direct: direct)) == TLSSessionSupport.untrusted, "\(checked.rawValue) after \(unchecked.rawValue)")
                #expect(server.startups.count == startups, "nothing signed in unchecked: \(checked.rawValue) after \(unchecked.rawValue)")
            }
        }
    }

    @Test("After verify-full with the server’s own authority, verify-ca and verify-full with another authority, or the Mac’s, still refuse it, and both with the server’s still connect: catches a TLS session that carries one profile’s authority to another",
          arguments: TLSSessionSupport.versions, [false, true])
    func otherAuthorities(_ version: tls_protocol_version_t, direct: Bool) async throws {
        let server = try await Self.server(version)
        defer { server.stop() }
        let authority = try RedisTestTLS.ca(), other = try RedisTestTLS.ca("other-ca.pem")
        for checked in [PostgresSSLMode.verifyCA, .verifyFull] {
            for (ca, sentence) in [(other, TLSSessionSupport.otherAuthority), (nil, TLSSessionSupport.untrusted)] as [(CACertificate?, String)] {
                #expect(try await Self.connect(server, Self.profile(server, .verifyFull, direct: direct, ca: authority)) == TLSSessionSupport.name(version))
                let startups = server.startups.count
                #expect(await Self.outcome(Self.profile(server, checked, direct: direct, ca: ca)) == sentence, "\(checked.rawValue)")
                #expect(server.startups.count == startups, "nothing signed in unchecked: \(checked.rawValue)")
            }
            #expect(await Self.outcome(Self.profile(server, checked, direct: direct, ca: authority)) == TLSSessionSupport.name(version))
        }
    }

    @Test("A connection without a client certificate never uses one another connection presented: catches a TLS session that carries a client certificate to another profile",
          arguments: TLSSessionSupport.versions, [false, true])
    func clientCertificates(_ version: tls_protocol_version_t, direct: Bool) async throws {
        let server = try await Self.server(version, requestsClientCertificate: true)
        defer { server.stop() }
        let secrets = ConnectionSecrets(clientCertificate: try PGTestTLS.data("client.p12"), clientCertificatePassword: PGTestTLS.password)
        let presenting = Self.profile(server, .require, direct: direct, usesClientCertificate: true)
        #expect(try await Self.connect(server, presenting, secrets: secrets) == TLSSessionSupport.name(version))
        let startups = server.startups.count
        // Under TLS 1.3 the server refuses once the client’s handshake is done, which the client may only time out on.
        var bare = Self.profile(server, .require, direct: direct)
        bare.connectTimeoutSeconds = 10
        let refused = await Self.outcome(bare)
        #expect(!refused.hasPrefix("TLS"), "\(refused)")
        if version == .TLSv12 { #expect(refused.hasPrefix("The secure connection to localhost:\(server.port) failed"), "\(refused)") }
        #expect(server.startups.count == startups, "the server asks for a certificate, and got none")
    }

    @Test("verify-ca and verify-full are refused when the connection resumed a session made without the check elsewhere in the process, and require connects: catches a connection that counts as checked without the check",
          arguments: [false, true])
    func sessionMadeElsewhere(direct: Bool) async throws {
        let server = try await Self.server(.TLSv12)
        defer { server.stop() }
        for mode in [PostgresSSLMode.verifyCA, .verifyFull] {
            try await TLSSessionSupport.leaveSession(port: server.port)
            let refused = await Self.outcome(Self.profile(server, mode, direct: direct))
            #expect([TLSSessionSupport.unchecked(port: server.port), TLSSessionSupport.untrusted].contains(refused), "\(mode.rawValue): \(refused)")
            #expect(server.startups.isEmpty, "nothing signed in unchecked")
        }
        try await TLSSessionSupport.leaveSession(port: server.port)
        #expect(await Self.outcome(Self.profile(server, .require, direct: direct)) == "TLS 1.2")
    }
}
