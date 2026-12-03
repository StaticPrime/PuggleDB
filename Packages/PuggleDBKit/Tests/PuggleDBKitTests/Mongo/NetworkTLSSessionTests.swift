import Foundation
import Network
import Security
import Testing
@testable import PuggleDBKit

/// TLS sessions never carry one connection’s trust to another. Network.framework keeps TLS 1.2 sessions for the whole
/// process and doesn’t check the certificate of a connection that resumes one, so MongoDB connections never resume any:
/// tried against a server that picks TLS 1.2 and hands out sessions, and under TLS 1.3, where Network.framework resumes
/// none.
@Suite("Network transport TLS sessions", .timeLimit(.minutes(1)))
struct NetworkTransportTLSSessionTests {
    private static let anyCertificate = TLSSettings(isEnabled: true, allowsInvalidCertificates: true)

    private static func listener(_ version: tls_protocol_version_t, requiresClientCertificate: Bool = false) async throws -> ScriptedMongoListener {
        try await ScriptedMongoListener.start(tls: ScriptedMongoListener.TLS(maximumVersion: version, requiresClientCertificate: requiresClientCertificate))
    }

    /// One connection, which the server answers: its TLS version.
    private static func connect(_ listener: ScriptedMongoListener, secrets: ConnectionSecrets = ConnectionSecrets(), _ tls: TLSSettings) async throws -> String? {
        let options = TransportOptions(connectTimeout: .seconds(30), tls: try TLSOptions(settings: tls, secrets: secrets))
        let transport = try await NetworkTransport.open(HostAddress(host: "localhost", port: Int(listener.port)), options: options)
        defer { transport.close() }
        let hello = try (["hello": .int32(1), "$db": .string("admin")] as BSONDocument).bsonBytes()
        try await transport.send(OpMsg(requestID: 1, body: hello).encoded())
        _ = try await transport.receive(maxSize: 1_000_000)
        return transport.tlsVersion
    }

    /// What Test Connection says of connecting: "Connected to … with TLS 1.2.", or the sentence it failed with.
    private static func outcome(_ listener: ScriptedMongoListener, timeoutMS: Int = 30_000, _ tls: TLSSettings) async -> String {
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()), endpoint: .hosts([HostAddress(host: "localhost", port: Int(listener.port))]))
        profile.tls = tls
        profile.connectTimeoutMS = timeoutMS
        let steps = StepLog()
        do {
            _ = try await MongoClientConnector(appVersion: "9.9.9").test(ConnectionRequest(profile: profile, secrets: ConnectionSecrets())) { steps.append($0) }
            return steps.entries.first { $0.kind == .connecting && $0.outcome == .succeeded }?.detail ?? "no connecting step"
        } catch {
            return (error as? DatabaseError)?.errorDescription ?? "\(error)"
        }
    }

    private static func connected(_ listener: ScriptedMongoListener, _ version: tls_protocol_version_t) -> String {
        "Connected to localhost:\(listener.port) with \(TLSSessionSupport.name(version))."
    }

    /// How many connections got as far as their handshake with the server.
    private static func handshakes(_ listener: ScriptedMongoListener) async -> Int {
        await listener.server.state.receivedCommands(named: "hello").count
    }

    @Test("After a connection that takes any certificate, one that checks still refuses a certificate the Mac doesn’t trust, and nothing reaches the server: catches a resumed TLS session that skips the certificate check",
          arguments: TLSSessionSupport.versions)
    func uncheckedThenChecked(_ version: tls_protocol_version_t) async throws {
        let listener = try await Self.listener(version)
        defer { listener.stop() }
        for checked in [TLSSettings(isEnabled: true), TLSSettings(isEnabled: true, allowsInvalidHostnames: true)] {
            #expect(try await Self.connect(listener, Self.anyCertificate) == TLSSessionSupport.name(version))
            let handshakes = await Self.handshakes(listener)
            #expect(await Self.outcome(listener, checked) == TLSSessionSupport.untrusted, "invalid host names allowed: \(checked.allowsInvalidHostnames)")
            #expect(await Self.handshakes(listener) == handshakes, "nothing reached the server unchecked")
        }
    }

    @Test("After a connection that trusts the server’s own authority, one that trusts another, or the Mac’s, still refuses it, and one that trusts the server’s still connects: catches a TLS session that carries one profile’s authority to another",
          arguments: TLSSessionSupport.versions)
    func otherAuthorities(_ version: tls_protocol_version_t) async throws {
        let listener = try await Self.listener(version)
        defer { listener.stop() }
        let trusting = TLSSettings(isEnabled: true, caCertificate: try RedisTestTLS.ca())
        let others = [(TLSSettings(isEnabled: true, caCertificate: try RedisTestTLS.ca("other-ca.pem")), TLSSessionSupport.otherAuthority),
                      (TLSSettings(isEnabled: true), TLSSessionSupport.untrusted)]
        for (other, sentence) in others {
            #expect(try await Self.connect(listener, trusting) == TLSSessionSupport.name(version))
            let handshakes = await Self.handshakes(listener)
            #expect(await Self.outcome(listener, other) == sentence)
            #expect(await Self.handshakes(listener) == handshakes, "nothing reached the server unchecked")
        }
        #expect(await Self.outcome(listener, trusting) == Self.connected(listener, version))
    }

    @Test("A connection without a client certificate never uses one another connection presented: catches a TLS session that carries a client certificate to another profile",
          arguments: TLSSessionSupport.versions)
    func clientCertificates(_ version: tls_protocol_version_t) async throws {
        let listener = try await Self.listener(version, requiresClientCertificate: true)
        defer { listener.stop() }
        let secrets = ConnectionSecrets(clientCertificate: try RedisTestTLS.data("client.p12"), clientCertificatePassword: RedisTestTLS.password)
        let presenting = TLSSettings(isEnabled: true, allowsInvalidCertificates: true, usesClientCertificate: true)
        #expect(try await Self.connect(listener, secrets: secrets, presenting) == TLSSessionSupport.name(version))
        let handshakes = await Self.handshakes(listener)
        // Under TLS 1.3 the server refuses once the client’s handshake is done, which the client may only time out on.
        let refused = await Self.outcome(listener, timeoutMS: 10_000, Self.anyCertificate)
        #expect(!refused.hasPrefix("Connected"), "\(refused)")
        if version == .TLSv12 { #expect(refused.hasPrefix("The secure connection to localhost:\(listener.port) failed"), "\(refused)") }
        #expect(await Self.handshakes(listener) == handshakes, "the server asks for a certificate, and got none")
    }

    @Test("A connection that checks is refused when it resumed a session made without the check elsewhere in the process, and one that doesn’t check connects: catches a connection that counts as checked without the check")
    func sessionMadeElsewhere() async throws {
        let listener = try await Self.listener(.TLSv12)
        defer { listener.stop() }
        try await TLSSessionSupport.leaveSession(port: listener.port)
        let refused = await Self.outcome(listener, TLSSettings(isEnabled: true))
        #expect([TLSSessionSupport.unchecked(port: listener.port), TLSSessionSupport.untrusted].contains(refused), "\(refused)")
        #expect(await Self.handshakes(listener) == 0, "nothing reached the server unchecked")
        try await TLSSessionSupport.leaveSession(port: listener.port)
        #expect(await Self.outcome(listener, Self.anyCertificate) == Self.connected(listener, .TLSv12))
    }
}
