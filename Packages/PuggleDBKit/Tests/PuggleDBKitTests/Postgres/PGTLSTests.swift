import CryptoKit
import Foundation
import Testing
@testable import PuggleDBKit

/// TLS after an SSLRequest (and directly), the SSL modes' fallbacks, channel binding and client certificates, against
/// the scripted server with the PostgresTLS fixture's certificate.
@Suite("PostgreSQL TLS", .timeLimit(.minutes(1)))
struct PGTLSTests {
    private func request(_ server: ScriptedPostgresServer, password: String? = "pug", auth: PostgresAuthMethod = .password, sslMode: PostgresSSLMode,
                         user: String = "alice", secrets: ConnectionSecrets? = nil, _ configure: (inout PostgresProfile) -> Void = { _ in }) -> PostgresConnectionRequest {
        PostgresConnectionRequest(profile: server.profile(user: user, auth: auth, sslMode: sslMode, configure), secrets: secrets ?? ConnectionSecrets(password: password))
    }

    @Test("prefer asks for TLS, gets TLS 1.3, and signs in with SCRAM-SHA-256-PLUS bound to the server's certificate")
    func preferWithChannelBinding() async throws {
        let server = try await ScriptedPostgresServer.start {
            $0.offersTLS = true
            $0.auth = .scram(password: "pug")
        }
        defer { server.stop() }
        let steps = StepLog()
        let result = try await PostgresClientConnector.scripted().test(request(server, sslMode: .prefer)) { steps.append($0) }
        #expect(result.tlsVersion == "TLS 1.3")
        #expect(server.events.contains(.saslMechanism("SCRAM-SHA-256-PLUS")))
        #expect(steps.entries.contains(ConnectionTestStep(kind: .connecting, outcome: .succeeded, detail: "Connected to 127.0.0.1:\(server.port) with TLS 1.3.")))
        #expect(steps.entries.contains(ConnectionTestStep(kind: .authenticating, outcome: .succeeded, detail: "Signed in as alice with SCRAM-SHA-256 and channel binding.")))
    }

    @Test("Statements, streams and cancel requests all work over TLS")
    func workOverTLS() async throws {
        let server = try await ScriptedPostgresServer.start {
            $0.offersTLS = true
            $0.respond = { sql, _ in
                if sql == "SELECT slow" { return .delay(.seconds(20), then: .command("SELECT 0")) }
                return .text(["n"], (1...50).map { [String($0)] })
            }
        }
        defer { server.stop() }
        let session = try await PostgresClientConnector.scripted().connect(request(server, sslMode: .require))
        let connection = try await session.openConnection(to: "postgres")
        let rows = LockedValue(0)
        let tag = try await connection.stream("SELECT n", parameters: [], batchSize: 7, columns: { _ in }, rows: { batch in rows.withLock { $0 += batch.count } })
        #expect(tag == "SELECT 50")
        #expect(rows.value == 50)
        let task = Task { try await connection.execute("SELECT slow") }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(server.events.contains { if case .cancel = $0 { true } else { false } })
        #expect(try await connection.query("SELECT n").rows.count == 50)
        await connection.close()
        await session.disconnect()
    }

    @Test("Without channel binding requested off, or without TLS, SCRAM goes unbound with the right flag")
    func unboundSCRAM() async throws {
        let tls = try await ScriptedPostgresServer.start {
            $0.offersTLS = true
            $0.auth = .scram(password: "pug")
        }
        defer { tls.stop() }
        let off = try await PostgresClientConnector.scripted().connect(request(tls, sslMode: .require) { $0.extraParameters["channel_binding"] = "disable" })
        #expect(tls.events.contains(.saslMechanism("SCRAM-SHA-256")))
        await off.disconnect()

        let plain = try await ScriptedPostgresServer.start { $0.auth = .scram(password: "pug") }
        defer { plain.stop() }
        let steps = StepLog()
        let result = try await PostgresClientConnector.scripted().test(request(plain, sslMode: .prefer)) { steps.append($0) }
        #expect(result.tlsVersion == nil)
        #expect(plain.events.contains(.sslRequest))
        #expect(steps.entries.contains(ConnectionTestStep(kind: .connecting, outcome: .succeeded, detail: "Connected to 127.0.0.1:\(plain.port).")))
        #expect(steps.entries.contains(ConnectionTestStep(kind: .authenticating, outcome: .succeeded, detail: "Signed in as alice with SCRAM-SHA-256.")))
    }

    @Test("channel_binding=require refuses a connection that can't bind")
    func channelBindingRequired() async throws {
        let plain = try await ScriptedPostgresServer.start { $0.auth = .scram(password: "pug") }
        defer { plain.stop() }
        await #expect(throws: DatabaseError.configuration(message: "Channel binding needs TLS, which this connection doesn’t use. Choose an SSL mode that encrypts, or remove channel_binding=require.")) {
            _ = try await PostgresClientConnector.scripted().connect(request(plain, sslMode: .prefer) { $0.extraParameters["channel_binding"] = "require" })
        }
        let trusting = try await ScriptedPostgresServer.start { $0.offersTLS = true }
        defer { trusting.stop() }
        await #expect(throws: DatabaseError.configuration(message: "The server signed alice in without channel binding, which the connection requires (channel_binding=require).")) {
            _ = try await PostgresClientConnector.scripted().connect(request(trusting, sslMode: .require) { $0.extraParameters["channel_binding"] = "require" })
        }
        let binding = try await ScriptedPostgresServer.start {
            $0.offersTLS = true
            $0.auth = .scram(password: "pug")
        }
        defer { binding.stop() }
        let session = try await PostgresClientConnector.scripted().connect(request(binding, sslMode: .require) { $0.extraParameters["channel_binding"] = "require" })
        await session.disconnect()
    }

    @Test("require and stricter fail when the server answers no to TLS; disable never asks")
    func required() async throws {
        let plain = try await ScriptedPostgresServer.start()
        defer { plain.stop() }
        for mode in [PostgresSSLMode.require, .verifyCA, .verifyFull] {
            let error = await #expect(throws: DatabaseError.self) { _ = try await PostgresClientConnector.scripted().connect(request(plain, sslMode: mode)) }
            #expect(error?.errorDescription?.hasPrefix("127.0.0.1:\(plain.port) doesn’t take TLS connections, and the SSL mode needs one.") == true)
        }
        let before = plain.events.filter { $0 == .sslRequest }.count
        let session = try await PostgresClientConnector.scripted().connect(request(plain, sslMode: .disable))
        #expect(plain.events.filter { $0 == .sslRequest }.count == before)
        await session.disconnect()
    }

    @Test("Only a connection that needs TLS is told the server has none when it fails after the server said so; one that may go on without TLS is told what failed: catches a timeout or a dropped connection after a plain answer worded as the SSL mode needing TLS")
    func failureAfterPlainAnswer() {
        let place = "127.0.0.1:5432"
        #expect(PGNetworkStream.failure(after: .refused, isRequired: false, place: place) == nil)
        let required = PGNetworkStream.failure(after: .refused, isRequired: true, place: place) as? DatabaseError
        #expect(required?.errorDescription?.hasPrefix("127.0.0.1:5432 doesn’t take TLS connections, and the SSL mode needs one.") == true)
        #expect(PGNetworkStream.failure(after: .accepted, isRequired: true, place: place) == nil)
        let unexpected = PGNetworkStream.failure(after: .unexpected(UInt8(ascii: "X")), isRequired: false, place: place) as? DatabaseError
        #expect(unexpected?.errorDescription == "127.0.0.1:5432 didn’t answer like a PostgreSQL server. Check the host and port.")
    }

    @Test("A server without TLS tells a sign-in that needs TLS (an AWS IAM token, a client certificate) to turn TLS on, never to choose prefer or disable, which it can't sign in with: catches the password sign-in's sentence given to every sign-in")
    func refusalForSignInThatNeedsTLS() async throws {
        let plain = try await ScriptedPostgresServer.start { $0.auth = .cleartext(password: "pug") }
        defer { plain.stop() }
        let needsTLS = "127.0.0.1:\(plain.port) doesn’t take TLS connections, and the sign-in method needs one. Turn TLS on in the server’s settings (ssl = on)."
        let iam = await #expect(throws: DatabaseError.self) {
            _ = try await PostgresClientConnector.scripted().connect(request(plain, password: "the-secret-key", auth: .awsIAM, sslMode: .require) { profile in
                profile.awsRegion = "eu-central-1"
                profile.awsAccessKeyID = "AKIAPROFILE"
            })
        }
        #expect(iam?.errorDescription == needsTLS)
        let secrets = ConnectionSecrets(clientCertificate: try PGTestTLS.data("client.p12"), clientCertificatePassword: PGTestTLS.password)
        let certificate = await #expect(throws: DatabaseError.self) {
            _ = try await PostgresClientConnector.scripted().connect(request(plain, auth: .clientCertificate, sslMode: .verifyCA, user: "certuser", secrets: secrets))
        }
        #expect(certificate?.errorDescription == needsTLS)
        #expect(!plain.events.contains { if case .startup = $0 { true } else { false } })
    }

    @Test("allow starts plain and tries TLS after a hostssl server refuses; prefer tries plain after a hostnossl server refuses")
    func fallbacks() async throws {
        let hostssl = try await ScriptedPostgresServer.start {
            $0.offersTLS = true
            $0.requiresTLS = true
        }
        defer { hostssl.stop() }
        let allowed = try await PostgresClientConnector.scripted().test(request(hostssl, sslMode: .allow)) { _ in }
        #expect(allowed.tlsVersion == "TLS 1.3")
        #expect(hostssl.startups.count == 2) // plain, then TLS; the database list reuses the second
        let refused = await #expect(throws: DatabaseError.self) { _ = try await PostgresClientConnector.scripted().connect(request(hostssl, sslMode: .disable)) }
        #expect(refused?.errorDescription == "The server doesn’t let alice connect to postgres this way: no pg_hba.conf entry for host \"127.0.0.1\", user \"alice\", database \"postgres\", no encryption. Its pg_hba.conf needs a line that allows it.")

        let hostnossl = try await ScriptedPostgresServer.start {
            $0.offersTLS = true
            $0.refusesTLS = true
        }
        defer { hostnossl.stop() }
        let preferred = try await PostgresClientConnector.scripted().test(request(hostnossl, sslMode: .prefer)) { _ in }
        #expect(preferred.tlsVersion == nil)
        await #expect(throws: DatabaseError.self) { _ = try await PostgresClientConnector.scripted().connect(request(hostnossl, sslMode: .require)) }
    }

    @Test("verify-ca and verify-full check the certificate, which the scripted server's self-signed one fails")
    func verification() async throws {
        let server = try await ScriptedPostgresServer.start { $0.offersTLS = true }
        defer { server.stop() }
        for mode in [PostgresSSLMode.verifyCA, .verifyFull] {
            let error = await #expect(throws: DatabaseError.self) { _ = try await PostgresClientConnector.scripted().connect(request(server, sslMode: mode)) }
            #expect(error?.errorDescription?.hasPrefix("The server’s certificate isn’t trusted") == true, "\(error?.errorDescription ?? "")")
        }
        let session = try await PostgresClientConnector.scripted().connect(request(server, sslMode: .require))
        await session.disconnect()
    }

    @Test("A client certificate signs in as its common name when the server uses cert sign-in")
    func clientCertificate() async throws {
        let server = try await ScriptedPostgresServer.start {
            $0.offersTLS = true
            $0.requestsClientCertificate = true
            $0.auth = .certificate
        }
        defer { server.stop() }
        let secrets = ConnectionSecrets(clientCertificate: try PGTestTLS.data("client.p12"), clientCertificatePassword: PGTestTLS.password)
        let steps = StepLog()
        _ = try await PostgresClientConnector.scripted().test(request(server, auth: .clientCertificate, sslMode: .require, user: "certuser", secrets: secrets)) {
            steps.append($0)
        }
        #expect(steps.entries.contains(ConnectionTestStep(kind: .authenticating, outcome: .succeeded, detail: "Signed in as certuser with the client certificate.")))
        let wrongUser = await #expect(throws: DatabaseError.self) {
            _ = try await PostgresClientConnector.scripted().connect(request(server, auth: .clientCertificate, sslMode: .require, user: "mallory", secrets: secrets))
        }
        #expect(wrongUser?.errorDescription == "The server refused to sign in mallory: certificate authentication failed for user \"mallory\".")
        await #expect(throws: DatabaseError.configuration(message: "The connection uses a client certificate, but none was chosen. Choose its .p12 file in the TLS settings.")) {
            _ = try await PostgresClientConnector.scripted().connect(request(server, auth: .clientCertificate, sslMode: .require, user: "certuser"))
        }
        await #expect(throws: DatabaseError.configuration(message: "Signing in with a client certificate needs TLS. Choose an SSL mode other than disable.")) {
            _ = try await PostgresClientConnector.scripted().connect(request(server, auth: .clientCertificate, sslMode: .disable, user: "certuser", secrets: secrets))
        }
    }

    @Test("Direct TLS (sslnegotiation=direct) starts with the TLS handshake instead of an SSLRequest")
    func directTLS() async throws {
        let server = try await ScriptedPostgresServer.start { $0.offersTLS = true }
        defer { server.stop() }
        let result = try await PostgresClientConnector.scripted().test(request(server, sslMode: .require) { $0.extraParameters["sslnegotiation"] = "direct" }) { _ in }
        #expect(result.tlsVersion == "TLS 1.3")
        #expect(!server.events.contains(.sslRequest))
        await #expect(throws: DatabaseError.configuration(message: "Direct TLS (sslnegotiation=direct) needs the SSL mode require, verify-ca or verify-full.")) {
            _ = try await PostgresClientConnector.scripted().connect(request(server, sslMode: .prefer) { $0.extraParameters["sslnegotiation"] = "direct" })
        }
    }

    // MARK: Channel binding's hash

    @Test("The certificate's hash uses its signature's hash function, SHA-256 for MD5 and SHA-1, and none for Ed25519", arguments: [
        ("rsa-md5", 32), ("rsa-sha1", 32), ("rsa-sha224", 28), ("rsa-sha256", 32), ("rsa-sha384", 48), ("rsa-sha512", 64),
        ("ecdsa-sha256", 32), ("ecdsa-sha384", 48), ("ecdsa-sha512", 64), ("rsa-pss-sha384", 48), ("ed25519", 0),
    ])
    func endPointHash(_ name: String, _ length: Int) throws {
        let certificate = try PGTestTLS.signatureCertificate(name)
        let hash = PGChannelBinding.endPointHash(certificate: certificate)
        #expect((hash?.count ?? 0) == length)
        switch length {
        case 32: #expect(hash == Array(SHA256.hash(data: certificate)))
        case 48: #expect(hash == Array(SHA384.hash(data: certificate)))
        case 64: #expect(hash == Array(SHA512.hash(data: certificate)))
        default: break
        }
    }

    @Test("A certificate that can't be read gives no hash")
    func unreadableCertificate() {
        #expect(PGChannelBinding.endPointHash(certificate: []) == nil)
        #expect(PGChannelBinding.endPointHash(certificate: [0x30, 0x03, 0x02, 0x01, 0x00]) == nil)
    }
}
