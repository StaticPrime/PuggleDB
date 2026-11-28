import CryptoKit
import Foundation
import Testing
@testable import PuggleDBKit

/// Sessions through a real SSH server to a MongoDB server only it can reach (see LiveSupport for the variables).
@Suite("Live: SSH tunnels", .enabled(if: Live.hasSSH), .timeLimit(.minutes(5)))
struct LiveSSHTests {
    private var uri: String { Live.sshMongoURI ?? "" }
    private var server: String {
        Live.sshPort == SSHSettings.defaultPort ? Live.sshHost ?? "" : HostAddress(host: Live.sshHost ?? "", port: Live.sshPort).displayString
    }

    @Test("Test Connection opens the tunnel first, names the server, the user and the host key, then reaches MongoDB behind it")
    func testConnection() async throws {
        let verifier = RecordingHostKeyVerifier()
        let steps = StepLog()
        let result = try await Live.sshConnector(verifier: verifier).test(try Live.sshRequest(uri)) { steps.append($0) }
        let key = try #require(verifier.questions.first?.key)
        #expect(steps.entries.prefix(2) == [
            ConnectionTestStep(kind: .tunneling, outcome: .running, detail: "Connecting to \(HostAddress(host: Live.sshHost ?? "", port: Live.sshPort).displayString)…"),
            ConnectionTestStep(kind: .tunneling, outcome: .succeeded, detail: "Signed in to \(Live.sshHost ?? "") as \(Live.sshUser ?? ""), host key \(key.fingerprint)."),
        ])
        #expect(steps.entries.map(\.kind).dropFirst(2).first == .resolving)
        #expect(verifier.questions.count == 1)
        #expect(verifier.questions.first?.host == Live.sshHost)
        #expect(verifier.questions.first?.port == Live.sshPort)
        #expect(key.algorithm == "ssh-ed25519")
        #expect(key.typeDescription == "Ed25519")
        #expect(result.server.version.hasPrefix("8."))
        #expect(result.databases?.contains("admin") == true)
    }

    @Test("A session browses, writes and counts through the tunnel, and disconnecting closes the SSH connection")
    func session() async throws {
        let session = try await Live.sshConnector().connect(try Live.sshRequest(uri))
        let database = Live.uniqueDatabase()
        let namespace = CollectionNamespace(database: database, collection: "orders")
        var batch = RawDocumentBatch()
        for index in 0..<500 { try batch.append(["_id": .int32(Int32(index)), "even": .bool(index % 2 == 0)]) }
        #expect(try await session.insert(batch, into: namespace, options: WriteOptions()).inserted == 500)
        #expect(try await session.count(of: namespace, spec: QuerySpec(filter: ["even": .bool(true)])) == 250)
        #expect(try await session.collections(in: database).map(\.name) == ["orders"])
        try await session.dropDatabase(database)
        let tunnel = try #require((session as? MongoClientSession)?.tunnel)
        await session.disconnect()
        #expect(await tunnel.connection.endReason == .closedByClient)
    }

    @Test("Every key type and key file format signs in", .enabled(if: Live.sshAcceptsFixtureKeys), arguments: SSHKeyFileTests.keys)
    func keys(_ testCase: SSHKeyFileTests.KeyCase) async throws {
        let request = try Live.sshRequest(uri, keyFile: try SSHFixtures.data(testCase.file), passphrase: testCase.encrypted ? SSHFixtures.passphrase : nil)
        let result = try await Live.sshConnector().test(request) { _ in }
        #expect(result.databases?.contains("admin") == true)
    }

    @Test("The key in PUGGLEDB_LIVE_SSH_KEY signs in", .enabled(if: Live.sshKeyPath != nil))
    func configuredKey() async throws {
        let key = try Data(contentsOf: URL(fileURLWithPath: Live.sshKeyPath ?? ""))
        let result = try await Live.sshConnector().test(try Live.sshRequest(uri, keyFile: key, passphrase: Live.sshKeyPassphrase)) { _ in }
        #expect(result.server.version.isEmpty == false)
    }

    struct AlgorithmCase: Sendable, CustomTestStringConvertible {
        var name: String
        var preferences: SSHAlgorithmPreferences
        var testDescription: String { name }
    }

    static let algorithms: [AlgorithmCase] = {
        var cases: [AlgorithmCase] = []
        for method in SSHKeyExchangeMethod.allCases {
            var preferences = SSHAlgorithmPreferences()
            preferences.keyExchange = [method]
            cases.append(AlgorithmCase(name: method.rawValue, preferences: preferences))
        }
        for cipher in SSHCipher.allCases {
            var preferences = SSHAlgorithmPreferences()
            preferences.ciphers = [cipher]
            cases.append(AlgorithmCase(name: cipher.rawValue, preferences: preferences))
        }
        for mac in SSHMAC.allCases {
            var preferences = SSHAlgorithmPreferences()
            preferences.ciphers = [.aes128CTR]
            preferences.macs = [mac]
            cases.append(AlgorithmCase(name: "aes128-ctr with " + mac.rawValue, preferences: preferences))
        }
        for hostKey in SSHAlgorithmPreferences.hostKeyAlgorithms {
            var preferences = SSHAlgorithmPreferences()
            preferences.hostKey = [hostKey]
            cases.append(AlgorithmCase(name: hostKey, preferences: preferences))
        }
        return cases
    }()

    @Test("Each key exchange method, cipher, MAC and host key type works with the server", arguments: algorithms)
    func algorithm(_ testCase: AlgorithmCase) async throws {
        let verifier = RecordingHostKeyVerifier()
        let session = try await Live.sshConnector(verifier: verifier, algorithms: testCase.preferences).connect(try Live.sshRequest(uri))
        #expect(try await session.databases().contains { $0.name == "admin" })
        if testCase.preferences.hostKey.count == 1 {
            #expect(verifier.questions.first?.key.algorithm == testCase.preferences.hostKey[0])
        }
        await session.disconnect()
    }

    @Test("Forty operations at once share the pool's connections through one tunnel")
    func concurrency() async throws {
        let session = try await Live.sshConnector().connect(try Live.sshRequest(uri) { $0.maxConnections = 10 })
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<40 {
                group.addTask { try await session.runCommand(["ping": .int32(1)], on: "admin").isOK }
            }
            for try await ok in group { #expect(ok) }
        }
        let tunnel = try #require((session as? MongoClientSession)?.tunnel)
        #expect(await tunnel.connection.channelCount <= 11)
        await session.disconnect()
    }

    @Test("A 10 MB result comes back whole, in one reply larger than the channel's window")
    func largeResult() async throws {
        let session = try await Live.sshConnector().connect(try Live.sshRequest(uri))
        let database = Live.uniqueDatabase()
        let namespace = CollectionNamespace(database: database, collection: "blobs")
        let payload = String(repeating: "puggle-", count: 15_000)
        for chunk in 0..<10 {
            var batch = RawDocumentBatch()
            for index in 0..<10 { try batch.append(["_id": .int32(Int32(chunk * 10 + index)), "payload": .string(payload)]) }
            _ = try await session.insert(batch, into: namespace, options: WriteOptions())
        }
        let cursor = try await session.openCursor(["find": .string("blobs"), "sort": .document(["_id": .int32(1)])], on: database)
        var documents = cursor.firstBatch
        while !cursor.isExhausted { documents += try await cursor.nextBatch() }
        #expect(documents.count == 100)
        #expect(documents.allSatisfy { $0["payload"]?.stringValue == payload })
        #expect(documents.count * payload.utf8.count >= 10_000_000)
        try await session.dropDatabase(database)
        await session.disconnect()
    }

    @Test("Members that discovery finds under other names are reached through the tunnel too", .enabled(if: Live.sshReplicaSetURI != nil))
    func discovery() async throws {
        let steps = StepLog()
        let request = try Live.sshRequest(Live.sshReplicaSetURI ?? "")
        let result = try await Live.sshConnector().test(request) { steps.append($0) }
        #expect(result.server.topology == .replicaSet)
        let seeds = request.profile.endpoint
        guard case .hosts(let seedHosts) = seeds else { return }
        // The member's own name isn't the seed's: it was only reachable through the tunnel's new channel.
        #expect(!result.server.hosts.contains(seedHosts[0].displayString))
        let session = try await Live.sshConnector().connect(request)
        #expect(try await session.runCommand(["ping": .int32(1)], on: "admin").isOK)
        await session.disconnect()
    }

    @Test("TLS through the tunnel sends and checks the server's real host name", .enabled(if: Live.sshTLSURI != nil && Live.sshTLSCAPath != nil))
    func tls() async throws {
        let ca = try Live.pem(at: Live.sshTLSCAPath ?? "")
        let steps = StepLog()
        _ = try await Live.sshConnector().test(try Live.sshRequest(Live.sshTLSURI ?? "") { $0.tls.caCertificate = ca }) { steps.append($0) }
        let connected = try #require(steps.entries.first { $0.kind == .connecting && $0.outcome == .succeeded })
        #expect(connected.detail.contains("with TLS 1."))
        // A name the certificate doesn't list is refused, so the check uses the name, not 127.0.0.1.
        let components = try ConnectionString.parse(Live.sshTLSURI ?? "")
        guard case .hosts(let hosts) = components.endpoint, let host = hosts.first else { return }
        let unlisted = "mongodb://mongo-tls-unlisted:\(host.effectivePort)/?tls=true"
        let error = await #expect(throws: DatabaseError.self) {
            _ = try await Live.sshConnector().test(try Live.sshRequest(unlisted) { $0.tls.caCertificate = ca }) { _ in }
        }
        #expect(error?.errorDescription?.hasPrefix("The server’s certificate isn’t valid for mongo-tls-unlisted.") == true)
    }

    @Test("A distrusted host key, a wrong password and an unknown key each stop at the tunnel with their own sentence")
    func refusals() async throws {
        let steps = StepLog()
        let distrusted = await #expect(throws: DatabaseError.self) {
            _ = try await Live.sshConnector(verifier: RecordingHostKeyVerifier(answer: false)).test(try Live.sshRequest(uri)) { steps.append($0) }
        }
        #expect(distrusted?.errorDescription?.hasPrefix("The host key of \(server) (Ed25519, SHA256:") == true)
        #expect(distrusted?.errorDescription?.hasSuffix("isn’t trusted, so PuggleDB didn’t connect.") == true)
        #expect(steps.entries.last == ConnectionTestStep(kind: .tunneling, outcome: .failed, detail: distrusted?.errorDescription ?? ""))

        var request = try Live.sshRequest(uri)
        request.secrets.sshPassword = "not-the-password"
        await #expect(throws: DatabaseError.configuration(message: "The SSH server \(server) refused the password for \(Live.sshUser ?? "").")) {
            _ = try await Live.sshConnector().connect(request)
        }

        let stranger = Curve25519SigningKeyFile.fresh()
        let refused = await #expect(throws: DatabaseError.self) {
            _ = try await Live.sshConnector().connect(try Live.sshRequest(uri, keyFile: stranger))
        }
        #expect(refused?.errorDescription?.hasPrefix("The SSH server \(server) refused the key Ed25519 SHA256:") == true)

        let noVerifier = MongoClientConnector(appVersion: "0.0.0-tests")
        await #expect(throws: DatabaseError.configuration(message: "PuggleDB can’t check the host key of \(server) here, so it didn’t connect.")) {
            _ = try await noVerifier.connect(try Live.sshRequest(uri))
        }
    }

    @Test("Keyboard-interactive sign-in answers the password prompt", .enabled(if: Live.sshKeyboardUser != nil))
    func keyboardInteractive() async throws {
        let result = try await Live.sshConnector().test(try Live.sshRequest(uri, user: Live.sshKeyboardUser)) { _ in }
        #expect(result.server.version.hasPrefix("8."))
        var wrong = try Live.sshRequest(uri, user: Live.sshKeyboardUser)
        wrong.secrets.sshPassword = "not-the-password"
        await #expect(throws: DatabaseError.configuration(message: "The SSH server \(server) refused the password for \(Live.sshKeyboardUser ?? "").")) {
            _ = try await Live.sshConnector().connect(wrong)
        }
    }

    @Test("A user the server doesn't let forward connections gets a sentence saying so", .enabled(if: Live.sshNoForwardingUser != nil))
    func noForwarding() async throws {
        let error = await #expect(throws: DatabaseError.self) {
            _ = try await Live.sshConnector().connect(try Live.sshRequest(uri, user: Live.sshNoForwardingUser))
        }
        #expect(error?.errorDescription?.contains("The SSH server \(server) couldn’t connect to") == true)
        #expect(error?.errorDescription?.contains("doesn’t allow forwarding connections") == true)
    }

    @Test("A host the SSH server can't reach fails naming it, not the tunnel's local port")
    func unreachableTarget() async throws {
        let steps = StepLog()
        let error = await #expect(throws: DatabaseError.self) {
            _ = try await Live.sshConnector().test(try Live.sshRequest("mongodb://no-such-host.invalid:27017/?directConnection=true")) { steps.append($0) }
        }
        #expect(error?.errorDescription?.hasPrefix("The SSH server \(server) couldn’t connect to no-such-host.invalid:27017:") == true)
        #expect(steps.entries.last?.kind == .connecting)
    }

    @Test("Keys are renewed under traffic in both directions, and the connection keeps working")
    func rekeying() async throws {
        var configuration = SSHConnection.Configuration(
            host: Live.sshHost ?? "", port: Live.sshPort, username: Live.sshUser ?? "", credential: .password(Live.sshPassword ?? ""),
            hostKeyVerifier: RecordingHostKeyVerifier(), clientVersion: "SSH-2.0-PuggleDB_tests"
        )
        configuration.rekeyBytes = 16 * 1024
        let stream = try await SSHNetworkStream.open(host: Live.sshHost ?? "", port: Live.sshPort, proxy: nil, timeout: .seconds(10))
        let connection = try await SSHConnection.connect(over: stream, configuration: configuration)
        let components = try ConnectionString.parse(uri)
        guard case .hosts(let hosts) = components.endpoint, let host = hosts.first else { return }
        let channel = try await connection.openDirectTCPIP(host: host.host, port: host.effectivePort, originatorHost: "127.0.0.1", originatorPort: 40000)
        var iterator = channel.inbound.makeAsyncIterator()
        var buffered: [UInt8] = []
        for requestID in 1...60 {
            let command: BSONDocument = ["ping": .int32(1), "comment": .string(String(repeating: "x", count: 2_000)), "$db": .string("admin")]
            let body = try command.bsonBytes()
            try await channel.write(OpMsg(requestID: Int32(requestID), body: body).encoded())
            while buffered.count < 4 || buffered.count < Int(UInt32(buffered[0]) | UInt32(buffered[1]) << 8 | UInt32(buffered[2]) << 16 | UInt32(buffered[3]) << 24) {
                let chunk = try #require(try await iterator.next())
                await channel.consumed(chunk.count)
                buffered += chunk
            }
            let length = Int(UInt32(buffered[0]) | UInt32(buffered[1]) << 8 | UInt32(buffered[2]) << 16 | UInt32(buffered[3]) << 24)
            let reply = try OpMsg(decoding: Array(buffered[0..<length]))
            buffered.removeFirst(length)
            #expect(reply.responseTo == Int32(requestID))
        }
        #expect(await connection.completedKeyExchanges > 3)
        await channel.close()
        await connection.close()
    }

    @Test("When the SSH connection drops, the session's operations fail saying the tunnel closed")
    func tunnelDrops() async throws {
        let session = try await Live.sshConnector().connect(try Live.sshRequest(uri))
        let tunnel = try #require((session as? MongoClientSession)?.tunnel)
        let dropped = DatabaseError.connection(message: "The SSH server \(server) closed the connection.")
        await tunnel.connection.fail(.transport(dropped))
        let error = await #expect(throws: DatabaseError.self) {
            _ = try await session.runCommand(["ping": .int32(1)], on: "admin")
        }
        #expect(error?.errorDescription?.hasPrefix("The SSH tunnel to \(server) closed.") == true)
        #expect(error?.isConnectionFailure == true)
        await session.disconnect()
    }

    @Test("Through a SOCKS5 proxy and an HTTP proxy, the proxy carries the connection to the SSH server",
          .enabled(if: Live.proxySSHServer != nil && (Live.socks != nil || Live.httpProxy != nil)))
    func throughProxies() async throws {
        let sshServer = try #require(HostAddress(hostPort: Live.proxySSHServer ?? ""))
        for (kind, address) in [(ProxySettings.Kind.socks5, Live.socks), (.httpConnect, Live.httpProxy)] {
            guard let address, let proxy = HostAddress(hostPort: address) else { continue }
            let result = try await Live.sshConnector().test(try Live.sshRequest(uri) { profile in
                // A name only the proxy's network knows: it can only be reached through the proxy.
                profile.ssh?.host = sshServer.host
                profile.ssh?.port = sshServer.effectivePort
                profile.proxy = ProxySettings(kind: kind, host: proxy.host, port: proxy.effectivePort)
            }) { _ in }
            #expect(result.server.version.hasPrefix("8."))
        }
    }
}

/// Key files made on the spot, for keys no server knows.
enum Curve25519SigningKeyFile {
    /// A fresh Ed25519 key as an unencrypted `openssh-key-v1` private key file.
    static func fresh() -> Data {
        let key = Curve25519.Signing.PrivateKey()
        let publicKey = Array(key.publicKey.rawRepresentation)
        var publicBlob = SSHWriter()
        publicBlob.writeText("ssh-ed25519")
        publicBlob.writeString(publicKey)
        var section = SSHWriter()
        section.writeUInt32(7)
        section.writeUInt32(7)
        section.writeText("ssh-ed25519")
        section.writeString(publicKey)
        section.writeString(Array(key.rawRepresentation) + publicKey)
        section.writeText("stranger")
        var padding: UInt8 = 1
        while section.bytes.count % 8 != 0 {
            section.writeByte(padding)
            padding += 1
        }
        var file = SSHWriter()
        file.writeRaw(Array("openssh-key-v1\0".utf8))
        file.writeText("none")
        file.writeText("none")
        file.writeText("")
        file.writeUInt32(1)
        file.writeString(publicBlob.bytes)
        file.writeString(section.bytes)
        let base64 = Data(file.bytes).base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return Data("-----BEGIN OPENSSH PRIVATE KEY-----\n\(base64)\n-----END OPENSSH PRIVATE KEY-----\n".utf8)
    }
}
