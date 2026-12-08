import Foundation
import Network
import Testing
@testable import PuggleDBKit

/// A connector whose SSH connections reach in-process test servers. Behind each test server, every host the session
/// asks for is answered by the scripted MongoDB server `servers` names for it.
final class TunnelHarness: Sendable {
    let started = LockedValue<[TestSSHServer]>([])
    let proxies = LockedValue<[ProxyOptions?]>([])
    let connector: MongoClientConnector

    init(servers: [String: ScriptedServer], verifier: any SSHHostKeyVerifier = RecordingHostKeyVerifier(),
         configure: @escaping @Sendable (inout TestSSHServer.Behavior) -> Void = { _ in }) {
        var behavior = SSHHarness.behavior()
        behavior.targets = { host, port in
            let address = HostAddress(host: host, port: port)
            guard let server = servers[address.displayString] else { return nil }
            return MongoWireTarget(handler: server, address: address)
        }
        configure(&behavior)
        let finalBehavior = behavior
        var connector = MongoClientConnector(appVersion: "9.9.9", sshHostKeys: verifier)
        let started = started, proxies = proxies
        connector.sshStreamOpener = { _, _, proxy, _ in
            let (server, stream) = TestSSHServer.start(finalBehavior)
            started.withLock { $0.append(server) }
            proxies.withLock { $0.append(proxy) }
            return stream
        }
        self.connector = connector
    }

    var server: TestSSHServer? { started.value.first }

    static func request(_ uri: String = "mongodb://db.internal:27017", configure: (inout ConnectionProfile) -> Void = { _ in }) throws -> ConnectionRequest {
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()))
        profile.apply(try ConnectionString.parse(uri))
        profile.transport = .ssh
        profile.ssh = SSHSettings(host: "bastion.example.com", username: "deploy")
        // Room for the SSH handshake, whose Diffie-Hellman takes seconds in a debug build on a Mac busy running every
        // suite at once. No test here waits for this limit: each failure it checks comes from the SSH server's answer.
        profile.connectTimeoutMS = 20_000
        configure(&profile)
        return ConnectionRequest(profile: profile, secrets: ConnectionSecrets(sshPassword: SSHHarness.password))
    }
}

@Suite("SSH tunnels", .timeLimit(.minutes(1)))
struct SSHTunnelTests {
    static let fingerprint = SSHHostKey(algorithm: "ssh-ed25519", data: Data(TestSSHServer.fixtureKey().publicKey.blob)).fingerprint

    @Test("Test Connection opens the tunnel first, then runs every MongoDB step through it, and disconnecting closes it")
    func testConnection() async throws {
        let harness = TunnelHarness(servers: ["db.internal:27017": ScriptedServer()])
        let steps = StepLog()
        let result = try await harness.connector.test(try TunnelHarness.request()) { steps.append($0) }
        #expect(steps.entries.map(\.detail) == [
            "Connecting to bastion.example.com:22…",
            "Signed in to bastion.example.com as deploy, host key \(Self.fingerprint).",
            "Not needed: the connection lists its hosts.",
            "Connecting to db.internal:27017…", "Connected to db.internal:27017.",
            "Not needed: the connection doesn’t sign in.",
            "Checking the server…", "A standalone server.",
            "Asking for the server’s version…", "MongoDB 8.0.4.",
            "Listing the databases…", "Found 0 databases.",
        ])
        #expect(result.server.version == "8.0.4")
        let server = try #require(harness.server)
        #expect(await server.openedTargets.allSatisfy { $0 == "db.internal:27017" })
        #expect(try await Live.eventually(within: .seconds(5)) { await server.disconnectReceived })
    }

    @Test("A session's operations run through the tunnel, and its connections close with it")
    func session() async throws {
        let mongo = ScriptedServer()
        await mongo.state.setDocuments([["n": .int32(1)], ["n": .int32(2)]], in: "shop.orders")
        let harness = TunnelHarness(servers: ["db.internal:27017": mongo])
        let session = try await harness.connector.connect(try TunnelHarness.request())
        let namespace = CollectionNamespace(database: "shop", collection: "orders")
        #expect(try await session.page(of: namespace, spec: QuerySpec(), window: PageWindow(skip: 0, limit: 10)).documents.count == 2)
        let tunnel = try #require((session as? MongoClientSession)?.tunnel)
        #expect(tunnel.bridgeCount >= 1)
        await session.disconnect()
        #expect(await tunnel.connection.endReason == .closedByClient)
        #expect(try await Live.eventually(within: .seconds(5)) { tunnel.bridgeCount == 0 })
    }

    @Test("Members that discovery finds are reached through the tunnel under their own names")
    func discovery() async throws {
        let hosts = ["db1:27017", "db2:27017"]
        let primary = ScriptedServer {
            $0.setName = "rs0"
            $0.me = "db1:27017"
            $0.hosts = hosts
        }
        let secondary = ScriptedServer {
            $0.setName = "rs0"
            $0.me = "db2:27017"
            $0.hosts = hosts
            $0.isWritablePrimary = false
            $0.isSecondary = true
            $0.primary = "db1:27017"
        }
        await secondary.state.setDocuments([["n": .int32(1)]], in: "shop.orders")
        let harness = TunnelHarness(servers: ["db1:27017": primary, "db2:27017": secondary])
        let session = try await harness.connector.connect(try TunnelHarness.request("mongodb://db1:27017/?replicaSet=rs0&readPreference=secondary"))
        #expect(session.server.hosts == hosts)
        let namespace = CollectionNamespace(database: "shop", collection: "orders")
        #expect(try await session.page(of: namespace, spec: QuerySpec(), window: PageWindow(skip: 0, limit: 5)).documents.count == 1)
        let server = try #require(harness.server)
        #expect(Set(await server.openedTargets) == Set(hosts))
        await session.disconnect()
    }

    @Test("The listener forwards only connections from the ports the tunnel expects: catches other programs using the tunnel")
    func foreignConnections() async throws {
        let harness = TunnelHarness(servers: ["db.internal:27017": ScriptedServer()])
        let session = try await harness.connector.connect(try TunnelHarness.request())
        let tunnel = try #require((session as? MongoClientSession)?.tunnel)
        let before = tunnel.bridgeCount
        let channels = await tunnel.connection.channelCount
        let stranger = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: tunnel.listenerPort)!, using: .tcp)
        let ended = LockedValue(false)
        stranger.start(queue: .global())
        stranger.receive(minimumIncompleteLength: 1, maximumLength: 10) { _, _, isComplete, error in
            if isComplete || error != nil { ended.set(true) }
        }
        #expect(try await Live.eventually(within: .seconds(5)) { ended.value })
        stranger.cancel()
        #expect(tunnel.bridgeCount == before)
        #expect(await tunnel.connection.channelCount == channels)
        await session.disconnect()
    }

    @Test("When the SSH connection drops, operations fail saying the tunnel closed, and Retry is offered")
    func drop() async throws {
        let harness = TunnelHarness(servers: ["db.internal:27017": ScriptedServer()])
        let session = try await harness.connector.connect(try TunnelHarness.request())
        let server = try #require(harness.server)
        await server.drop()
        let error = await #expect(throws: DatabaseError.self) { _ = try await session.runCommand(["ping": .int32(1)], on: "admin") }
        #expect(error == .connection(message: "The SSH tunnel to bastion.example.com closed. The in-memory peer closed the connection."))
        #expect(error?.isConnectionFailure == true)
        await session.disconnect()
    }

    @Test("Missing SSH secrets and unusable keys fail the tunneling step before anything is sent")
    func configurationErrors() async throws {
        let cases: [(ConnectionSecrets, SSHSettings.AuthMethod, String)] = [
            (ConnectionSecrets(), .password, "Enter the password for deploy on the SSH server bastion.example.com."),
            (ConnectionSecrets(), .privateKey, "Choose the private key to sign in to the SSH server bastion.example.com with."),
            (ConnectionSecrets(sshPrivateKey: try SSHFixtures.data("ed25519-encrypted")), .privateKey, SSHKeyFileError.passphraseRequired.message),
            (ConnectionSecrets(sshPrivateKey: try SSHFixtures.data("ed25519-encrypted"), sshPrivateKeyPassphrase: "nope"), .privateKey, SSHKeyFileError.wrongPassphrase.message),
            (ConnectionSecrets(sshPrivateKey: try SSHFixtures.data("ed25519.pub")), .privateKey, SSHKeyFileError.publicKey.message),
        ]
        for (secrets, method, message) in cases {
            let harness = TunnelHarness(servers: [:])
            var request = try TunnelHarness.request { $0.ssh?.authMethod = method }
            request.secrets = secrets
            let steps = StepLog()
            await #expect(throws: DatabaseError.configuration(message: message)) {
                _ = try await harness.connector.test(request) { steps.append($0) }
            }
            #expect(steps.entries.last == ConnectionTestStep(kind: .tunneling, outcome: .failed, detail: message))
            #expect(harness.started.value.isEmpty)
        }
        let unnamed = TunnelHarness(servers: [:])
        await #expect(throws: DatabaseError.configuration(message: "Enter the SSH server’s host name.")) {
            _ = try await unnamed.connector.connect(try TunnelHarness.request { $0.ssh?.host = " " })
        }
        // The SSH transport without its settings never falls back to connecting directly.
        let steps = StepLog()
        await #expect(throws: DatabaseError.configuration(message: "Enter the SSH server to connect through, or turn the SSH tunnel off.")) {
            _ = try await unnamed.connector.test(try TunnelHarness.request { $0.ssh = nil }) { steps.append($0) }
        }
        #expect(steps.entries.last?.kind == .tunneling)
        #expect(steps.entries.last?.outcome == .failed)
        #expect(unnamed.started.value.isEmpty)
    }

    @Test("A distrusted host key fails the tunneling step, naming the key")
    func distrusted() async throws {
        let harness = TunnelHarness(servers: [:], verifier: RecordingHostKeyVerifier(answer: false))
        let steps = StepLog()
        let message = "The host key of bastion.example.com (Ed25519, \(Self.fingerprint)) isn’t trusted, so PuggleDB didn’t connect."
        await #expect(throws: DatabaseError.configuration(message: message)) {
            _ = try await harness.connector.test(try TunnelHarness.request()) { steps.append($0) }
        }
        #expect(steps.entries.last == ConnectionTestStep(kind: .tunneling, outcome: .failed, detail: message))
    }

    @Test("A host the SSH server can't reach fails the connecting step, naming the host and the SSH server's reason")
    func unreachableHost() async throws {
        let harness = TunnelHarness(servers: [:])
        let steps = StepLog()
        let message = "The SSH server bastion.example.com couldn’t connect to db.internal:27017: connection refused."
        await #expect(throws: DatabaseError.connection(message: message)) {
            _ = try await harness.connector.test(try TunnelHarness.request()) { steps.append($0) }
        }
        #expect(steps.entries.last == ConnectionTestStep(kind: .connecting, outcome: .failed, detail: message))
    }

    @Test("A channel the SSH server takes too long to open fails within the connect timeout, naming the host")
    func slowChannel() async throws {
        // The channel is confirmed long after the time limit, and the limit leaves the SSH handshake plenty of time
        // even on a Mac busy running every suite at once, so the limit is always reached while waiting for the channel.
        // The SSH handshake shares the limit, and a debug build's Diffie-Hellman takes seconds on a loaded Mac.
        let harness = TunnelHarness(servers: ["db.internal:27017": ScriptedServer()]) { $0.confirmsChannelsAfter = .seconds(90) }
        let clock = ContinuousClock()
        let start = clock.now
        let error = await #expect(throws: DatabaseError.self) {
            _ = try await harness.connector.connect(try TunnelHarness.request { $0.connectTimeoutMS = 20_000 })
        }
        #expect(error?.errorDescription?.hasPrefix("Couldn’t reach db.internal:27017 through the SSH tunnel within") == true)
        #expect(error?.errorDescription?.hasSuffix("the SSH server bastion.example.com didn’t connect to it.") == true)
        #expect(start.duration(to: clock.now) < .seconds(60))
    }

    @Test("With SSH, the proxy carries the connection to the SSH server, not the MongoDB connections")
    func proxyCarriesSSH() async throws {
        let harness = TunnelHarness(servers: ["db.internal:27017": ScriptedServer()])
        var request = try TunnelHarness.request { $0.proxy = ProxySettings(kind: .socks5, host: "proxy.example.com", port: 1080, username: "alice") }
        request.secrets.proxyPassword = "proxy-secret"
        let session = try await harness.connector.connect(request)
        let proxy = try #require(harness.proxies.value.first ?? nil)
        #expect(proxy.host == "proxy.example.com")
        #expect(proxy.username == "alice")
        await session.disconnect()
    }
}
