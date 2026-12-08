import Foundation
import Network
import Testing
@testable import PuggleDBKit

private typealias Server = SnowflakeScriptedServer

@Suite("Snowflake SSH tunnel, scripted", .serialized, .timeLimit(.minutes(1)))
struct SnowflakeSSHTunnelTests {
    /// A connector whose SSH connections reach in-process SSH servers (started ones are noted in `servers`) that carry
    /// connections to `port` on 127.0.0.1, the scripted account, and refuse the rest.
    static func connector(forwardingTo port: UInt16, servers: LockedValue<[TestSSHServer]>,
                          _ configure: (inout TestSSHServer.Behavior) -> Void = { _ in }) -> SnowflakeConnector {
        var behavior = SSHHarness.behavior()
        behavior.targets = { _, target in target == Int(port) ? PGBridgeTarget(port: port) : nil }
        configure(&behavior)
        let configured = behavior
        var connector = SnowflakeConnector(sshHostKeys: RecordingHostKeyVerifier())
        connector.sshStreamOpener = { _, _, _, _ in
            let (server, stream) = TestSSHServer.start(configured)
            servers.withLock { $0.append(server) }
            return stream
        }
        return connector
    }

    static func tunneled(_ profile: SnowflakeProfile) -> SnowflakeProfile {
        var profile = profile
        profile.transport = .ssh
        profile.ssh = SSHSettings(host: "bastion.example.com", username: "deploy")
        return profile
    }

    static let secrets = ConnectionSecrets(password: "secret", sshPassword: SSHHarness.password)

    @Test("Test Connection signs in to the SSH server, then every request reaches the account through the tunnel, which closes with the session")
    func throughTheTunnel() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        server.on(Server.queryPath) { _ in
            Server.rows(["name", "kind", "origin", "owner"].map { Server.column($0, "text") }, [["SALES", "STANDARD", "", "SYSADMIN"]], type: 0x4000)
        }
        let servers = LockedValue<[TestSSHServer]>([])
        let steps = LockedValue<[ConnectionTestStep]>([])
        let result = try await Self.connector(forwardingTo: server.server.port, servers: servers)
            .test(Self.tunneled(server.profile()), secrets: Self.secrets) { step in steps.withLock { $0.append(step) } }
        #expect(result.databases == ["SALES"])
        let tunneling = try #require(steps.value.last { $0.kind == .tunneling })
        #expect(tunneling.outcome == .succeeded)
        #expect(tunneling.detail.hasPrefix("Signed in to bastion.example.com as deploy, host key SHA256:"))
        #expect(steps.value.last { $0.kind == .connecting }?.detail == "Reached 127.0.0.1:\(server.server.port) over plain HTTP through the SSH tunnel to bastion.example.com.")

        let ssh = try #require(servers.value.first)
        #expect(servers.value.count == 1)
        #expect(await ssh.signedInUser == "deploy")
        // The tunnel closes once the session's requests have finished.
        for _ in 0..<100 where await !ssh.disconnectReceived { try await Task.sleep(for: .milliseconds(20)) }
        #expect(await ssh.disconnectReceived)
        // The scripted server closes each connection after its reply, so each request came over a channel of its own.
        let requests = ["/", Server.loginPath, Server.queryPath, Server.sessionPath].map { server.requests(to: $0).count }.reduce(0, +)
        #expect(requests >= 4)
        #expect(await ssh.openedTargets == Array(repeating: "127.0.0.1:\(server.server.port)", count: requests))
    }

    @Test("When the SSH server won't connect to the account, the request's error says so")
    func refusedForwarding() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        let servers = LockedValue<[TestSSHServer]>([])
        let connector = Self.connector(forwardingTo: server.server.port, servers: servers) { $0.refusesChannels = (1, "administratively prohibited") }
        let steps = LockedValue<[ConnectionTestStep]>([])
        let error = await #expect(throws: SnowflakeError.self) {
            try await connector.test(Self.tunneled(server.profile()), secrets: Self.secrets) { step in steps.withLock { $0.append(step) } }
        }
        let sentence = "The SSH server bastion.example.com couldn’t connect to 127.0.0.1:\(server.server.port): the server doesn’t allow forwarding connections for this user."
        #expect(error?.reason == .unreachable)
        #expect(error?.serverMessage.message == sentence)
        #expect(steps.value.last { $0.kind == .tunneling }?.outcome == .succeeded)
        let connecting = try #require(steps.value.last)
        #expect(connecting.kind == .connecting)
        #expect(connecting.outcome == .failed)
        #expect(connecting.detail == sentence)
        #expect(server.requests(to: "/").isEmpty)
    }

    @Test("Settings that can't work fail before the tunnel opens, and a tunnel without a way to check host keys isn't opened")
    func settings() async throws {
        let servers = LockedValue<[TestSSHServer]>([])
        var profile = Self.tunneled(SnowflakeProfile(name: "Bad", account: "", user: "alice"))
        let noAccount = await #expect(throws: SnowflakeError.self) {
            try await Self.connector(forwardingTo: 1, servers: servers).open(profile, secrets: Self.secrets)
        }
        #expect(noAccount?.reason == .configuration)
        profile.account = "puggle"
        profile.ssh = nil
        let noServer = await #expect(throws: SnowflakeError.self) {
            try await Self.connector(forwardingTo: 1, servers: servers).open(profile, secrets: Self.secrets)
        }
        #expect(noServer?.serverMessage.message == "Enter the SSH server to connect through, or turn the SSH tunnel off.")
        #expect(servers.value.isEmpty)
        let unchecked = await #expect(throws: DatabaseError.self) {
            try await SnowflakeConnector().open(Self.tunneled(profile), secrets: Self.secrets)
        }
        #expect(unchecked?.errorDescription?.contains("bastion.example.com") == true)
    }

    // MARK: The front

    /// A front whose channels fail as `open` says, noting the targets asked for.
    static func front(limits: SnowflakeSSHFront.Limits = SnowflakeSSHFront.Limits(), asked: LockedValue<[String]>, closed: LockedValue<Bool>,
                      open: @escaping @Sendable (String, Int) async throws -> Void = { _, _ in throw SSHChannelOpenFailure(reason: 2, description: "Connection refused") })
        async throws -> SnowflakeSSHFront {
        try await SnowflakeSSHFront.start(serverName: "bastion.example.com", limits: limits, open: { host, port, _ in
            asked.withLock { $0.append(HostAddress(host: host, port: port).displayString) }
            try await open(host, port)
            throw CancellationError()
        }, ended: { nil }, close: { closed.set(true) })
    }

    /// The greeting and sign-in, as URLSession sends them with the front's user name and password.
    static func signIn(_ client: SnowflakeRawClient, _ front: SnowflakeSSHFront, password: String? = nil) async throws -> [UInt8] {
        try await client.send([0x05, 0x02, 0x00, 0x02])
        #expect(try await client.read(2) == [0x05, 0x02])
        let user = Array(front.username.utf8)
        let secret = Array((password ?? front.password).utf8)
        try await client.send([0x01, UInt8(user.count)] + user + [UInt8(secret.count)] + secret)
        return try await client.read(2)
    }

    static func connect(_ host: [UInt8], port: UInt16, command: UInt8 = 0x01) -> [UInt8] {
        [0x05, command, 0x00] + host + [UInt8(port >> 8), UInt8(port & 0xFF)]
    }

    @Test("Only the front's own user name and password get through; other methods and commands are turned away")
    func socksRules() async throws {
        let asked = LockedValue<[String]>([])
        let closed = LockedValue(false)
        let front = try await Self.front(asked: asked, closed: closed)
        #expect(front.route.kind == .socks5)
        #expect(front.route.host == "127.0.0.1")
        #expect(front.route.password == front.password)
        #expect(front.password.count >= 40)

        let anonymous = try await SnowflakeRawClient.connect(port: front.port)
        try await anonymous.send([0x05, 0x01, 0x00])
        #expect(try await anonymous.read(2) == [0x05, 0xFF])
        #expect(await anonymous.ends())

        let guessing = try await SnowflakeRawClient.connect(port: front.port)
        #expect(try await Self.signIn(guessing, front, password: "guess") == [0x01, 0x01])
        #expect(await guessing.ends())

        let binding = try await SnowflakeRawClient.connect(port: front.port)
        #expect(try await Self.signIn(binding, front) == [0x01, 0x00])
        try await binding.send(Self.connect([0x01, 10, 0, 0, 1], port: 443, command: 0x02))
        #expect(try await binding.read(10) == [0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
        #expect(await binding.ends())
        #expect(asked.value.isEmpty)

        let refused = try await SnowflakeRawClient.connect(port: front.port)
        #expect(try await Self.signIn(refused, front) == [0x01, 0x00])
        let name = Array("db.example.com".utf8)
        try await refused.send(Self.connect([0x03, UInt8(name.count)] + name, port: 443))
        #expect(try await refused.read(10) == [0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
        #expect(await refused.ends())
        #expect(await front.explanation(forHost: "DB.example.com") == "The SSH server bastion.example.com couldn’t connect to db.example.com:443: connection refused.")
        #expect(await front.explanation(forHost: "db.example.com") == nil)

        let sixes = try await SnowflakeRawClient.connect(port: front.port)
        #expect(try await Self.signIn(sixes, front) == [0x01, 0x00])
        try await sixes.send(Self.connect([0x04] + Array(repeating: 0, count: 15) + [1], port: 8443))
        #expect(try await sixes.read(2) == [0x05, 0x05])
        #expect(asked.value == ["db.example.com:443", "[::1]:8443"])
        #expect(await front.explanation(forHost: "[::1]")?.contains("[::1]:8443") == true)

        await front.stop()
        #expect(closed.value)
        await #expect(throws: (any Error).self) {
            let late = try await SnowflakeRawClient.connect(port: front.port)
            try await late.send([0x05, 0x01, 0x02])
            _ = try await late.read(2)
        }
    }

    @Test("Addresses on the SSH server itself go to the front by names only it knows, since URLSession reaches this Mac's own directly")
    func aliases() async throws {
        let front = try await Self.front(asked: LockedValue([]), closed: LockedValue(false))
        defer { Task { await front.stop() } }
        let routed = front.routed(try #require(URL(string: "http://127.0.0.1:8080/queries/v1/query-request?requestId=1")))
        #expect(routed.host == "3132372e302e302e31.ssh-server.invalid")
        #expect(routed.port == 8080)
        #expect(routed.path == "/queries/v1/query-request")
        #expect(routed.query == "requestId=1")
        #expect(SnowflakeSSHFront.unaliased(routed.host ?? "") == "127.0.0.1")
        let six = try #require(URL(string: "http://[::1]:8080/"))
        #expect(SnowflakeSSHFront.unaliased(front.routed(six).host ?? "") == "::1")
        let named = try #require(URL(string: "http://LocalHost:8080/"))
        #expect(SnowflakeSSHFront.unaliased(front.routed(named).host ?? "") == "LocalHost")
        let account = try #require(URL(string: "https://myorg-myaccount.snowflakecomputing.com/session/v1/login-request"))
        #expect(front.routed(account) == account)
        // Only a host on the SSH server comes back from a name: others stay as they're given.
        #expect(SnowflakeSSHFront.unaliased(SnowflakeSSHFront.alias(of: "example.com")) == SnowflakeSSHFront.alias(of: "example.com"))
        #expect(SnowflakeSSHFront.unaliased("zz.ssh-server.invalid") == "zz.ssh-server.invalid")
    }

    @Test("A connection that never says where it goes is dropped, and a channel the SSH server doesn't open in time is given up")
    func waits() async throws {
        // The handshake's limit counts from the connection's arrival, and a busy Mac can take longer than a short one to
        // go through the greeting, the sign-in and the request: the silent connection has a front with a short limit of
        // its own, and the slow one a front whose handshake has room and whose channel limit is short.
        let hurried = try await Self.front(limits: SnowflakeSSHFront.Limits(handshake: .milliseconds(300)), asked: LockedValue([]), closed: LockedValue(false))
        defer { Task { await hurried.stop() } }
        let silent = try await SnowflakeRawClient.connect(port: hurried.port)
        #expect(await silent.ends())
        // The dropped connection is forgotten.
        #expect(try await Live.eventually { hurried.connectionCount == 0 })

        let asked = LockedValue<[String]>([])
        let closed = LockedValue(false)
        let limits = SnowflakeSSHFront.Limits(handshake: .seconds(30), channel: .milliseconds(300))
        let front = try await Self.front(limits: limits, asked: asked, closed: closed) { _, _ in try await Task.sleep(for: .seconds(30)) }
        defer { Task { await front.stop() } }
        let slow = try await SnowflakeRawClient.connect(port: front.port)
        #expect(try await Self.signIn(slow, front) == [0x01, 0x00])
        let name = Array("slow.example.com".utf8)
        try await slow.send(Self.connect([0x03, UInt8(name.count)] + name, port: 443))
        #expect(try await slow.read(10) == [0x05, 0x04, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
        let explanation = await front.explanation(forHost: "slow.example.com")
        #expect(explanation?.hasPrefix("Couldn’t reach slow.example.com:443 through the SSH tunnel within 0.3 seconds") == true)
        #expect(front.connectionCount <= 1)
    }
}

/// A plain TCP connection to a port of 127.0.0.1, as any program on the Mac could make.
final class SnowflakeRawClient: Sendable {
    private let connection: NWConnection

    private init(connection: NWConnection) {
        self.connection = connection
    }

    /// A connection to `port` on 127.0.0.1 from a free local port of its own (`LoopbackConnection`), ready.
    static func connect(port: UInt16) async throws -> SnowflakeRawClient {
        SnowflakeRawClient(connection: try await LoopbackConnection.connect(to: port, queue: DispatchQueue(label: "SnowflakeRawClient")))
    }

    func send(_ bytes: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: Data(bytes), completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    /// Exactly `count` bytes; throws when the connection ends first.
    func read(_ count: Int) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let data, data.count == count {
                    continuation.resume(returning: [UInt8](data))
                } else {
                    continuation.resume(throwing: error ?? CancellationError())
                }
            }
        }
    }

    /// Whether the other side ends the connection (within the suite's time limit) without sending more. The time limit
    /// cancels the wait, so a connection that's never ended fails the test rather than holding the run.
    func ends() async -> Bool {
        let ended = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, isComplete, error in
                    continuation.resume(returning: (data ?? Data()).isEmpty && (isComplete || error != nil))
                }
            }
        } onCancel: { [connection] in
            connection.cancel()
        }
        connection.cancel()
        return ended && !Task.isCancelled
    }
}
