import Foundation
import Testing
@testable import PuggleDBKit

/// The Network.framework transport's failures, against addresses on this Mac or that go nowhere:
/// no server is needed.
@Suite("Network transport", .timeLimit(.minutes(1)))
struct NetworkTransportTests {
    @Test("A closed port is \"connection refused\", naming the server")
    func refused() async throws {
        await #expect(throws: DatabaseError.connection(message: "Couldn’t reach 127.0.0.1:1: connection refused.")) {
            _ = try await NetworkTransportFactory().connect(to: HostAddress(host: "127.0.0.1", port: 1), options: TransportOptions(connectTimeout: .seconds(5)))
        }
    }

    @Test("An address that never answers fails within the connect timeout")
    func unreachable() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        let error = await #expect(throws: DatabaseError.self) {
            _ = try await NetworkTransportFactory().connect(to: HostAddress(host: "10.255.255.1", port: 27017), options: TransportOptions(connectTimeout: .milliseconds(300)))
        }
        // Well past the 300 ms limit, for a Mac busy running every suite at once, and far short of the minute and more
        // the system would wait without one.
        #expect(start.duration(to: clock.now) < .seconds(15))
        #expect(error?.errorDescription?.hasPrefix("Couldn’t reach 10.255.255.1:27017") == true)
        #expect(error?.isConnectionFailure == true)
    }

    @Test("A host name DNS can't find fails with a sentence naming it")
    func unknownHost() async throws {
        let error = await #expect(throws: DatabaseError.self) {
            _ = try await NetworkTransportFactory().connect(to: HostAddress(host: "no-such-host.invalid", port: 27017), options: TransportOptions(connectTimeout: .seconds(5)))
        }
        #expect(error?.errorDescription?.contains("no-such-host.invalid") == true)
        #expect(error?.isConnectionFailure == true)
    }

    @Test("Cancelling a connect stops it at once")
    func cancelled() async throws {
        let task = Task {
            try await NetworkTransportFactory().connect(to: HostAddress(host: "10.255.255.1", port: 27017), options: TransportOptions())
        }
        try await Task.sleep(for: .milliseconds(100))
        let clock = ContinuousClock()
        let start = clock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        // With no connect timeout, a connect that ignored the cancel would wait about 75 seconds for the network to
        // give up; 5 seconds leaves room for a Mac busy running every suite at once.
        #expect(start.duration(to: clock.now) < .seconds(5))
    }

    @Test("Test Connection reports a refused connection on the connecting step, after skipping the tunnel and the lookup")
    func testConnectionRefused() async throws {
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()), endpoint: .hosts([HostAddress(host: "127.0.0.1", port: 1)]))
        profile.connectTimeoutMS = 2_000
        let steps = StepLog()
        let connector = MongoClientConnector(appVersion: "1")
        await #expect(throws: DatabaseError.connection(message: "Couldn’t reach 127.0.0.1:1: connection refused.")) {
            _ = try await connector.test(ConnectionRequest(profile: profile, secrets: ConnectionSecrets())) { steps.append($0) }
        }
        #expect(steps.entries == [
            ConnectionTestStep(kind: .tunneling, outcome: .skipped, detail: "Not needed: the connection doesn’t use an SSH tunnel."),
            ConnectionTestStep(kind: .resolving, outcome: .skipped, detail: "Not needed: the connection lists its hosts."),
            ConnectionTestStep(kind: .connecting, outcome: .running, detail: "Connecting to 127.0.0.1:1…"),
            ConnectionTestStep(kind: .connecting, outcome: .failed, detail: "Couldn’t reach 127.0.0.1:1: connection refused."),
        ])
    }
}

/// TLS settings read before connecting: the CA certificate and the client certificate.
@Suite("TLS settings")
struct TLSMaterialTests {
    static let certificate = """
        -----BEGIN CERTIFICATE-----
        MIIDKTCCAhGgAwIBAgIUN2fOrlIZBoAPNG/RHWYlcbU25CowDQYJKoZIhvcNAQEL
        BQAwHDEaMBgGA1UEAwwRUHVnZ2xlREIgV3JvbmcgQ0EwHhcNMjYxMTI3MTcxMjE4
        WhcNMjYxMjI3MTcxMjE4WjAcMRowGAYDVQQDDBFQdWdnbGVEQiBXcm9uZyBDQTCC
        ASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBAKpId7kLj1J3O5mXKhTgcZb0
        znOaOaXjyz2ajdr+Li9aVSSmpwITO6HDQpIlifjn/A8cCnmZvEgdjG03CQdhfGxN
        l/6tn9cGa9Oi2ulpx8Xcy+jH4alPYW76egiEnO7LaSbYKXmUmPM57d0czDYXrX13
        PKirl2smA8tXz8qkzazRz9jd1BnHGuyfkcjNXgsSrA8HgfA+e3lHAlQP5qZWUqey
        YqpQ6NQVwMzFNTjAMH4ns/LHPMlubQ/O1pufQiQhYG1NTKm/dVDIEzjB63MBVoBD
        cty0LVeqdcWFe7TWmUzkl8mdWCDjrK915+C7Hjqk4Bp0c6lYwecitF3N3AY4ZQEC
        AwEAAaNjMGEwHQYDVR0OBBYEFFFz/0ogImK075CNGN+0fZABkxfVMB8GA1UdIwQY
        MBaAFFFz/0ogImK075CNGN+0fZABkxfVMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0P
        AQH/BAQDAgEGMA0GCSqGSIb3DQEBCwUAA4IBAQAk/+pdTAogaQ7VF6E5VsRvBXRS
        pFhoawSSkh0RDP+zcvDOT40lc/9hEjTPjkyZN3J9MHm1nD728pYzJjUquMZUF3LR
        dCoei/udlPA9WmUxC1yNz4b1Cbmoa113bwBFE38OkujJgL70Q17/9tikscRegsv7
        yw3UFZz3iM0dPYG0dx1UP/cz3kIFpoFjKfQdeLnLSvnyTu7Gf9hWdgGd7zhwCEXR
        7bdwB/viGSz6gNNFzIYZAG4679r91rSfHmtSgvh6gspxZVOB4veoDa+jWs1NPsIT
        8fqyd10wJFI5A+wmTASOWzGH2euwUXqOhpbXWWRTupNOJfDBqkLFispEBO2x
        -----END CERTIFICATE-----
        """

    @Test("Every certificate in a PEM file is read, in order; text around them is ignored")
    func pem() throws {
        let bundle = "Issuer notes\n" + Self.certificate + "\n" + Self.certificate + "\n"
        let options = try TLSOptions(settings: TLSSettings(isEnabled: true, caCertificate: CACertificate(fileName: "ca.pem", pem: bundle)), secrets: ConnectionSecrets())
        #expect(options.trustedCertificates?.certificates.count == 2)
        #expect(CertificateList.pemBlocks("no certificates").isEmpty)
    }

    @Test("A CA file without a certificate, or with a damaged one, is refused naming the file")
    func badPEM() {
        #expect(throws: DatabaseError.configuration(message: "The CA certificate “notes.txt” couldn’t be read: it holds no PEM certificate (-----BEGIN CERTIFICATE-----).")) {
            _ = try TLSOptions(settings: TLSSettings(caCertificate: CACertificate(fileName: "notes.txt", pem: "hello")), secrets: ConnectionSecrets())
        }
        let damaged = "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----"
        #expect(throws: DatabaseError.configuration(message: "The CA certificate “bad.pem” couldn’t be read: certificate 1 in it is damaged.")) {
            _ = try TLSOptions(settings: TLSSettings(caCertificate: CACertificate(fileName: "bad.pem", pem: damaged)), secrets: ConnectionSecrets())
        }
    }

    @Test("A client certificate that isn't PKCS #12, or that's missing, is refused before connecting")
    func badClientCertificate() {
        let settings = TLSSettings(isEnabled: true, usesClientCertificate: true)
        #expect(throws: DatabaseError.self) {
            _ = try TLSOptions(settings: settings, secrets: ConnectionSecrets(clientCertificate: Data("not a p12".utf8), clientCertificatePassword: "x"))
        }
        #expect(throws: DatabaseError.configuration(message: "The connection uses a client certificate, but none was chosen. Choose its .p12 file in the TLS settings.")) {
            _ = try TLSOptions(settings: settings, secrets: ConnectionSecrets())
        }
        // A certificate kept in the secrets is ignored while the profile doesn't use one.
        #expect(throws: Never.self) {
            _ = try TLSOptions(settings: TLSSettings(isEnabled: true), secrets: ConnectionSecrets(clientCertificate: Data("ignored".utf8)))
        }
    }

    @Test("Secrets print as ****, never their values")
    func secretsAreRedacted() {
        let secrets = ConnectionSecrets(password: "zebra-pass", clientCertificate: Data("cert".utf8), clientCertificatePassword: "quartz-pass")
        let printed = "\(secrets) \(String(reflecting: secrets))"
        #expect(!printed.contains("zebra"))
        #expect(!printed.contains("quartz"))
    }
}

/// The in-process transport: a real OP_MSG exchange with a handler.
@Suite("In-memory transport", .timeLimit(.minutes(1)))
struct InMemoryTransportTests {
    @Test("A request reaches the handler with its sequences folded in, and the reply answers its ID")
    func exchange() async throws {
        let server = ScriptedServer()
        let transport = InMemoryTransport(handler: server, address: HostAddress(host: "memory"))
        let body = try (["insert": .string("c"), "$db": .string("d")] as BSONDocument).bsonBytes()
        let document = try (["n": .int32(1)] as BSONDocument).bsonBytes()
        let request = OpMsg(requestID: 99, body: body, sequences: [OpMsg.DocumentSequence(identifier: "documents", documents: [ArraySlice(document)])])
        try await transport.send(request.encoded())
        let reply = try OpMsg(decoding: try await transport.receive(maxSize: 1_000_000))
        #expect(reply.responseTo == 99)
        #expect(try BSONDocument(bsonBytes: reply.body)["n"] == .int32(1))
        #expect(await server.state.collections["d.c"] == [["n": .int32(1)]])
    }

    @Test("Closing fails a waiting receive and later sends")
    func close() async throws {
        let transport = InMemoryTransport(handler: ScriptedServer(), address: HostAddress(host: "memory"))
        let waiting = Task { try await transport.receive(maxSize: 1_000) }
        try await Task.sleep(for: .milliseconds(50))
        transport.close()
        await #expect(throws: DatabaseError.connection(message: "The connection to memory was closed.")) { _ = try await waiting.value }
        await #expect(throws: DatabaseError.self) { try await transport.send([0, 0, 0, 0]) }
    }

    @Test("A reply the handler can't encode comes back as an error reply")
    func unencodableReply() throws {
        let reply = InMemoryTransport.encodeReply(["bad\u{0}key": .int32(1)], to: 5)
        let message = try OpMsg(decoding: reply)
        let document = try BSONDocument(bsonBytes: message.body)
        #expect(message.responseTo == 5)
        #expect(document["ok"] == .double(0))
        #expect(document["codeName"] == .string("InternalError"))
    }
}
