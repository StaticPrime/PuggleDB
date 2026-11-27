import Foundation
import Testing
@testable import PuggleDBKit

/// TLS against a real server that requires it (`PUGGLEDB_LIVE_TLS_URI` and `PUGGLEDB_LIVE_TLS_CA`).
/// The server's certificate names `localhost` only, so `127.0.0.1` is a host name mismatch.
@Suite("Live: TLS", .enabled(if: Live.tlsURI != nil && Live.tlsCAPath != nil), .timeLimit(.minutes(2)))
struct LiveTLSTests {
    private var uri: String { Live.tlsURI ?? "" }

    private func caCertificate() throws -> CACertificate {
        try Live.pem(at: Live.tlsCAPath ?? "")
    }

    private var port: Int {
        get throws {
            guard case .hosts(let hosts) = try ConnectionString.parse(uri).endpoint, let first = hosts.first else { return 27017 }
            return first.effectivePort
        }
    }

    @Test("With the profile's CA certificate the server is trusted, and Test Connection names the TLS version")
    func trustedCA() async throws {
        let ca = try caCertificate()
        let steps = StepLog()
        let result = try await Live.connector.test(try Live.request(uri) { $0.tls.caCertificate = ca }) { steps.append($0) }
        let connected = try #require(steps.entries.first { $0.kind == .connecting && $0.outcome == .succeeded })
        #expect(connected.detail.contains("with TLS 1.3") || connected.detail.contains("with TLS 1.2"))
        #expect(result.server.version.hasPrefix("8."))
    }

    @Test("Another CA's certificate, or the system's trust alone, refuses the server, saying why")
    func untrusted() async throws {
        if let wrongPath = Live.tlsWrongCAPath {
            let wrong = try Live.pem(at: wrongPath)
            let steps = StepLog()
            let error = await #expect(throws: DatabaseError.self) {
                _ = try await Live.connector.test(try Live.request(uri) { $0.tls.caCertificate = wrong }) { steps.append($0) }
            }
            #expect(error == .configuration(message: "The server’s certificate isn’t trusted: it isn’t signed by the CA certificate in the TLS settings."))
            #expect(steps.entries.last?.kind == .connecting)
            #expect(steps.entries.last?.outcome == .failed)
        }
        let error = await #expect(throws: DatabaseError.self) { _ = try await Live.connect(uri) }
        #expect(error?.errorDescription?.hasPrefix("The server’s certificate isn’t trusted") == true)
    }

    @Test("Allowing invalid certificates connects without a CA")
    func allowInvalidCertificates() async throws {
        let session = try await Live.connect(uri) { $0.tls.allowsInvalidCertificates = true }
        #expect(try await session.databases().contains { $0.name == "admin" })
        await session.disconnect()
    }

    @Test("127.0.0.1 isn't a name the certificate lists: refused, unless invalid host names are allowed")
    func hostNameMismatch() async throws {
        let ca = try caCertificate()
        let address = "mongodb://127.0.0.1:\(try port)/?tls=true"
        let error = await #expect(throws: DatabaseError.self) { _ = try await Live.connect(address) { $0.tls.caCertificate = ca } }
        #expect(error?.errorDescription?.hasPrefix("The server’s certificate isn’t valid for 127.0.0.1.") == true)
        let session = try await Live.connect(address) {
            $0.tls.caCertificate = ca
            $0.tls.allowsInvalidHostnames = true
        }
        #expect(try await session.databases().contains { $0.name == "admin" })
        await session.disconnect()
    }

    @Test("Without TLS, a server that requires it closes the connection, and the error suggests turning TLS on")
    func tlsOff() async throws {
        let error = await #expect(throws: DatabaseError.self) {
            _ = try await Live.connect("mongodb://localhost:\(try port)/?tls=false")
        }
        #expect(error?.errorDescription?.contains("If the server requires TLS, turn TLS on") == true)
    }

    @Test("MONGODB-X509 signs in with the client certificate as its $external user")
    func x509() async throws {
        let p12Path = try #require(Live.tlsClientP12Path)
        let ca = try caCertificate()
        let certificate = try Data(contentsOf: URL(fileURLWithPath: p12Path))
        let secrets = ConnectionSecrets(clientCertificate: certificate, clientCertificatePassword: Live.tlsClientP12Password)
        let request = try Live.request(uri, secrets: secrets) {
            $0.tls.caCertificate = ca
            $0.tls.usesClientCertificate = true
            $0.auth = Authentication(mechanism: .x509)
        }
        let steps = StepLog()
        _ = try await Live.connector.test(request) { steps.append($0) }
        let signedIn = try #require(steps.entries.first { $0.kind == .authenticating && $0.outcome == .succeeded })
        #expect(signedIn.detail == "Signed in with the client certificate (puggledb-client), using MONGODB-X509.")

        let session = try await Live.connector.connect(request)
        let status = try await session.runCommand(["connectionStatus": .int32(1)], on: "admin")
        let users = status["authInfo"]?.documentValue?["authenticatedUsers"]?.arrayValue?.compactMap(\.documentValue) ?? []
        #expect(users.contains { $0["db"] == .string("$external") && $0["user"]?.stringValue?.contains("CN=puggledb-client") == true })
        await session.disconnect()

        var wrongPassword = secrets
        wrongPassword.clientCertificatePassword = "not-the-password"
        let error = await #expect(throws: DatabaseError.self) {
            _ = try await Live.connector.connect(try Live.request(uri, secrets: wrongPassword) {
                $0.tls.caCertificate = ca
                $0.tls.usesClientCertificate = true
            })
        }
        #expect(error == .configuration(message: "The client certificate couldn’t be opened: its password is wrong."))
    }

    @Test("Cancelling a long query over TLS stops it on the server at once")
    func cancelOverTLS() async throws {
        let ca = try caCertificate()
        let session = try await Live.connect(uri) { $0.tls.caCertificate = ca }
        try await LiveCancellation.cancelLongQuery(on: session)
        await session.disconnect()
    }
}

/// A long query cancelled from the client, and checked on the server.
enum LiveCancellation {
    static func cancelLongQuery(on session: any MongoSession) async throws {
        let namespace = CollectionNamespace(database: Live.uniqueDatabase(), collection: "slow")
        var batch = RawDocumentBatch()
        for index in 0..<200 { try batch.append(["n": .int32(Int32(index))]) }
        _ = try await session.insert(batch, into: namespace, options: WriteOptions())
        let comment = "cancel-" + String(UInt32.random(in: 0 ... .max), radix: 16)
        // Each document sleeps 50 ms on the server: 10 s in all, far longer than the test waits.
        let spec = QuerySpec(filter: ["$where": .javascript("sleep(50) || true")], comment: comment)
        let clock = ContinuousClock()
        let task = Task { try await session.page(of: namespace, spec: spec, window: PageWindow(skip: 0, limit: 50)) }
        let started = try await Live.eventually(within: .seconds(5)) {
            try await !Live.runningOperations(comment: comment, on: session).isEmpty
        }
        #expect(started, "The query never showed up in $currentOp")
        let cancelledAt = clock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(cancelledAt.duration(to: clock.now) < .seconds(2))
        let stopped = try await Live.eventually(within: .seconds(5)) {
            try await Live.runningOperations(comment: comment, on: session).isEmpty
        }
        #expect(stopped, "The server kept running the cancelled query")
        // The session goes on working.
        #expect(try await session.count(of: namespace, spec: QuerySpec()) == 200)
        try await session.dropDatabase(namespace.database)
    }
}
