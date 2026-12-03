import Foundation
import Network
import Security
import Testing
@testable import PuggleDBKit

/// TLS sessions never carry one Redis connection’s trust to another: no connection resumes one (see
/// `NetworkTransport.makeTLSOptions`). Tried against a scripted server that picks TLS 1.2 and hands out sessions, as Redis
/// does, and under TLS 1.3.
@Suite("Redis client TLS sessions", .timeLimit(.minutes(1)))
struct RedisClientTLSSessionTests {
    private static let anyCertificate = TLSSettings(isEnabled: true, allowsInvalidCertificates: true)

    private static func server(_ version: tls_protocol_version_t, requestsClientCertificate: Bool = false) async throws -> ScriptedRedisServer {
        try await ScriptedRedisServer.start { settings in
            settings.offersTLS = true
            settings.tlsMaximumVersion = version
            settings.requestsClientCertificate = requestsClientCertificate
        }
    }

    /// One connection, which the server answers: its TLS version.
    private static func connect(_ server: ScriptedRedisServer, secrets: ConnectionSecrets = ConnectionSecrets(), serverName: String? = nil, _ tls: TLSSettings) async throws
        -> String? {
        let options = RedisClientStreamOptions(connectTimeout: .seconds(30), tls: try TLSOptions(settings: tls, secrets: secrets), tlsServerName: serverName)
        let stream = try await RedisClientNetworkStream.open(host: "localhost", port: Int(server.port), options: options)
        defer { stream.close() }
        try await stream.send(Array("*1\r\n$4\r\nPING\r\n".utf8))
        _ = try await stream.receive()
        return stream.tlsVersion
    }

    /// The TLS version Test Connection gets, or the sentence it fails with.
    private static func outcome(_ server: ScriptedRedisServer, serverName: String? = nil, timeoutSeconds: Int = 30, _ tls: TLSSettings) async -> String {
        let profile = server.profile { profile in
            profile.hosts = [RedisHost(host: "localhost", port: Int(server.port))]
            profile.tls = tls
            profile.tlsServerName = serverName
            profile.connectTimeoutSeconds = timeoutSeconds
        }
        do {
            return try await RedisClientConnector.scripted().test(RedisConnectionRequest(profile: profile, secrets: ConnectionSecrets())) { _ in }.tlsVersion ?? "no TLS"
        } catch {
            return (error as? DatabaseError)?.errorDescription ?? "\(error)"
        }
    }

    @Test("After a connection that takes any certificate, one that checks still refuses a certificate the Mac doesn’t trust, and nothing reaches the server: catches a resumed TLS session that skips the certificate check",
          arguments: TLSSessionSupport.versions)
    func uncheckedThenChecked(_ version: tls_protocol_version_t) async throws {
        let server = try await Self.server(version)
        defer { server.stop() }
        for checked in [TLSSettings(isEnabled: true), TLSSettings(isEnabled: true, allowsInvalidHostnames: true)] {
            #expect(try await Self.connect(server, Self.anyCertificate) == TLSSessionSupport.name(version))
            let received = server.received.count
            #expect(await Self.outcome(server, checked) == TLSSessionSupport.untrusted, "invalid host names allowed: \(checked.allowsInvalidHostnames)")
            #expect(server.received.count == received, "nothing reached the server unchecked")
        }
    }

    @Test("After a connection that trusts the server’s own authority, one that trusts another, or the Mac’s, still refuses it, and one that trusts the server’s still connects: catches a TLS session that carries one profile’s authority to another",
          arguments: TLSSessionSupport.versions)
    func otherAuthorities(_ version: tls_protocol_version_t) async throws {
        let server = try await Self.server(version)
        defer { server.stop() }
        let trusting = TLSSettings(isEnabled: true, caCertificate: try RedisTestTLS.ca())
        let others = [(TLSSettings(isEnabled: true, caCertificate: try RedisTestTLS.ca("other-ca.pem")), TLSSessionSupport.otherAuthority),
                      (TLSSettings(isEnabled: true), TLSSessionSupport.untrusted)]
        for (other, sentence) in others {
            #expect(try await Self.connect(server, trusting) == TLSSessionSupport.name(version))
            let received = server.received.count
            #expect(await Self.outcome(server, other) == sentence)
            #expect(server.received.count == received, "nothing reached the server unchecked")
        }
        #expect(await Self.outcome(server, trusting) == TLSSessionSupport.name(version))
    }

    @Test("After a connection that allows invalid host names, one that doesn’t still refuses a name the certificate doesn’t list: catches a TLS session that skips the host name check",
          arguments: TLSSessionSupport.versions)
    func hostNames(_ version: tls_protocol_version_t) async throws {
        let server = try await Self.server(version)
        defer { server.stop() }
        let authority = try RedisTestTLS.ca()
        #expect(try await Self.connect(server, serverName: "wrong.example", TLSSettings(isEnabled: true, caCertificate: authority, allowsInvalidHostnames: true))
                == TLSSessionSupport.name(version))
        let received = server.received.count
        #expect(await Self.outcome(server, serverName: "wrong.example", TLSSettings(isEnabled: true, caCertificate: authority))
                == "The server’s certificate isn’t valid for wrong.example. Connect with a host name the certificate lists, set the TLS server name (SNI) to one it lists, or allow invalid host names in the TLS settings.")
        #expect(server.received.count == received, "nothing reached the server unchecked")
    }

    @Test("A connection without a client certificate never uses one another connection presented: catches a TLS session that carries a client certificate to another profile",
          arguments: TLSSessionSupport.versions)
    func clientCertificates(_ version: tls_protocol_version_t) async throws {
        let server = try await Self.server(version, requestsClientCertificate: true)
        defer { server.stop() }
        let secrets = ConnectionSecrets(clientCertificate: try RedisTestTLS.data("client.p12"), clientCertificatePassword: RedisTestTLS.password)
        let presenting = TLSSettings(isEnabled: true, allowsInvalidCertificates: true, usesClientCertificate: true)
        #expect(try await Self.connect(server, secrets: secrets, presenting) == TLSSessionSupport.name(version))
        let received = server.received.count
        // Under TLS 1.3 the server refuses once the client’s handshake is done, which the client may only time out on.
        let refused = await Self.outcome(server, timeoutSeconds: 10, Self.anyCertificate)
        #expect(!refused.hasPrefix("TLS"), "\(refused)")
        if version == .TLSv12 { #expect(refused.hasPrefix("The secure connection to localhost:\(server.port) failed"), "\(refused)") }
        #expect(server.received.count == received, "the server asks for a certificate, and got none")
    }

    @Test("A connection that checks is refused when it resumed a session made without the check elsewhere in the process, and one that doesn’t check connects: catches a connection that counts as checked without the check")
    func sessionMadeElsewhere() async throws {
        let server = try await Self.server(.TLSv12)
        defer { server.stop() }
        try await TLSSessionSupport.leaveSession(port: server.port)
        let refused = await Self.outcome(server, TLSSettings(isEnabled: true))
        #expect([TLSSessionSupport.unchecked(port: server.port), TLSSessionSupport.untrusted].contains(refused), "\(refused)")
        #expect(server.received.isEmpty, "nothing reached the server unchecked")
        try await TLSSessionSupport.leaveSession(port: server.port)
        #expect(await Self.outcome(server, Self.anyCertificate) == "TLS 1.2")
    }
}
