import Foundation
import Testing
@testable import PuggleDBKit

/// TLS from the first byte against the scripted server with the RedisTLS fixture's certificate: the CA, SNI and the
/// name checked, the checks the settings turn off, and client certificates.
@Suite("Redis client TLS", .timeLimit(.minutes(1)))
struct RedisClientTLSTests {
    private func request(_ server: ScriptedRedisServer, host: String = "localhost", ca: String? = "ca.pem", secrets: ConnectionSecrets = ConnectionSecrets(),
                         _ configure: (inout RedisProfile) -> Void = { _ in }) throws -> RedisConnectionRequest {
        let authority = try ca.map { try RedisTestTLS.ca($0) }
        return RedisConnectionRequest(profile: server.profile { profile in
            profile.hosts = [RedisHost(host: host, port: Int(server.port))]
            profile.tls = TLSSettings(isEnabled: true, caCertificate: authority)
            configure(&profile)
        }, secrets: secrets)
    }

    private func failure(_ request: RedisConnectionRequest) async -> DatabaseError? {
        await #expect(throws: DatabaseError.self) { _ = try await RedisClientConnector.scripted().connect(request) }
    }

    /// Fails with what to do when the fixture's server certificate has expired.
    private func requireCurrentFixture() throws {
        let expiry = try #require(try RedisTestTLS.serverCertificateExpiry())
        if expiry < Date() {
            Issue.record("The RedisTLS fixture’s server certificate expired on \(expiry.formatted()). Run Fixtures/RedisTLS/regenerate.sh and commit what it writes.")
        }
    }

    @Test("TLS with the profile's CA checks the certificate against the host and reports TLS 1.3: catches an unchecked or unencrypted connection")
    func verified() async throws {
        try requireCurrentFixture()
        let server = try await ScriptedRedisServer.start { $0.offersTLS = true }
        defer { server.stop() }
        let steps = StepLog()
        let result = try await RedisClientConnector.scripted().test(try request(server)) { steps.append($0) }
        #expect(result.tlsVersion == "TLS 1.3")
        #expect(steps.entries.contains(ConnectionTestStep(kind: .connecting, outcome: .succeeded, detail: "Connected to localhost:\(server.port) with TLS 1.3.")))
        let session = try await RedisClientConnector.scripted().connect(try request(server))
        #expect(try await session.send(RedisCommand("PING"), database: 0) == .simple("PONG"))
        let connection = try await session.openConnection(database: 0, on: nil, name: "tls")
        #expect(try await connection.send(RedisCommand("ECHO", "secure")) == .bulk("secure"))
        await session.disconnect()
    }

    @Test("The TLS server name is sent and checked instead of the host: catches SNI ignored, or the host checked when the name is set")
    func serverName() async throws {
        try requireCurrentFixture()
        let server = try await ScriptedRedisServer.start { $0.offersTLS = true }
        defer { server.stop() }
        // The certificate names localhost and redis.test, not 127.0.0.1.
        #expect(await failure(try request(server, host: "127.0.0.1")) == .configuration(
            message: "The server’s certificate isn’t valid for 127.0.0.1. Connect with a host name the certificate lists, set the TLS server name (SNI) to one it lists, or allow invalid host names in the TLS settings."
        ))
        let session = try await RedisClientConnector.scripted().connect(try request(server, host: "127.0.0.1") { $0.tlsServerName = "redis.test" })
        await session.disconnect()
        #expect(await failure(try request(server) { $0.tlsServerName = "wrong.example" }) == .configuration(
            message: "The server’s certificate isn’t valid for wrong.example. Connect with a host name the certificate lists, set the TLS server name (SNI) to one it lists, or allow invalid host names in the TLS settings."
        ))
        let lenient = try await RedisClientConnector.scripted().connect(try request(server, host: "127.0.0.1") { $0.tls.allowsInvalidHostnames = true })
        await lenient.disconnect()
    }

    @Test("A certificate another CA signed, or one the Mac doesn't trust, is refused unless invalid certificates are allowed: catches any certificate accepted")
    func untrusted() async throws {
        let server = try await ScriptedRedisServer.start { $0.offersTLS = true }
        defer { server.stop() }
        #expect(await failure(try request(server, ca: "other-ca.pem")) == .configuration(
            message: "The server’s certificate isn’t trusted: it isn’t signed by the CA certificate in the TLS settings."
        ))
        #expect(await failure(try request(server, ca: nil)) == .configuration(
            message: "The server’s certificate isn’t trusted: it isn’t signed by a certificate authority this Mac trusts. Add the server’s CA certificate in the TLS settings."
        ))
        let anyCertificate = try await RedisClientConnector.scripted().connect(try request(server, host: "127.0.0.1", ca: nil) { $0.tls.allowsInvalidCertificates = true })
        #expect((anyCertificate as? RedisClientSession)?.tlsVersion == "TLS 1.3")
        await anyCertificate.disconnect()
    }

    @Test("A client certificate is presented when the settings use one: catches servers that ask for one refusing PuggleDB")
    func clientCertificate() async throws {
        try requireCurrentFixture()
        let server = try await ScriptedRedisServer.start { settings in
            settings.offersTLS = true
            settings.requestsClientCertificate = true
        }
        defer { server.stop() }
        let secrets = ConnectionSecrets(clientCertificate: try RedisTestTLS.data("client.p12"), clientCertificatePassword: RedisTestTLS.password)
        let session = try await RedisClientConnector.scripted().connect(try request(server, secrets: secrets) { $0.tls.usesClientCertificate = true })
        #expect(try await session.send(RedisCommand("PING"), database: 0) == .simple("PONG"))
        await session.disconnect()
        #expect(await failure(try request(server, secrets: ConnectionSecrets(clientCertificate: try RedisTestTLS.data("client.p12"), clientCertificatePassword: "wrong")) {
            $0.tls.usesClientCertificate = true
        }) == .configuration(message: "The client certificate couldn’t be opened: its password is wrong."))
    }

    @Test("TLS to a server without it, and plain to one with it, fail with a sentence: catches a hang or garbled replies when TLS is set wrong")
    func mismatchedTLS() async throws {
        let plain = try await ScriptedRedisServer.start()
        defer { plain.stop() }
        let tlsToPlain = await failure(try request(plain) { $0.connectTimeoutSeconds = 5 })
        #expect(tlsToPlain?.isConnectionFailure == true)
        let secure = try await ScriptedRedisServer.start { $0.offersTLS = true }
        defer { secure.stop() }
        let plainToTLS = await #expect(throws: DatabaseError.self) {
            _ = try await RedisClientConnector.scripted().connect(secure.request { $0.connectTimeoutSeconds = 3 })
        }
        #expect(plainToTLS?.isConnectionFailure == true)
    }
}
