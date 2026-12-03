import Foundation
import Network
import os
import Testing
@testable import PuggleDBKit

/// SSH tunnels through a SOCKS5 proxy, one for each kind of connection, as each connector opens them by itself: the proxy
/// sends the SSH server’s version line in the same write as its own reply, the order in which Network.framework’s SOCKS5
/// support loses it. And connections straight through a SOCKS5 proxy, to servers that wait for the client to speak.
/// (MySQL’s are `MySQLNetworkProxyTests`’.)
@Suite("SSH tunnels and connections through SOCKS5 proxies", .timeLimit(.minutes(1)))
struct SSHProxyTests {
    private static let ssh = SSHSettings(host: "bastion.socks.test", username: "deploy")
    private static let secrets = ConnectionSecrets(sshPassword: SSHHarness.password)

    /// An SSH server that reaches `host:port` as `target` says, behind a proxy; and the proxy’s settings.
    private static func tunnel(to host: String, port: Int, _ target: @escaping @Sendable () -> any SSHTestTarget) async throws
        -> (server: TestSSHListener, proxy: ScriptedSOCKSProxy, settings: ProxySettings) {
        let behavior = SSHHarness.behavior { behavior in
            behavior.targets = { $0 == host && $1 == port ? target() : nil }
        }
        let server = try await TestSSHListener.start(behavior)
        let proxy = try await ScriptedSOCKSProxy.start(targetPort: server.port)
        return (server, proxy, ProxySettings(kind: .socks5, host: "127.0.0.1", port: Int(proxy.port)))
    }

    /// A proxy in front of `port`, for servers that wait for the client to speak; and its settings.
    private static func proxy(to port: UInt16) async throws -> (proxy: ScriptedSOCKSProxy, settings: ProxySettings) {
        let proxy = try await ScriptedSOCKSProxy.start(targetPort: port, waitsForTarget: false)
        return (proxy, ProxySettings(kind: .socks5, host: "127.0.0.1", port: Int(proxy.port)))
    }

    // MARK: SSH tunnels

    @Test("A MongoDB connection’s SSH tunnel through a SOCKS5 proxy gets the SSH server’s version line and carries a session: catches a version line lost after the proxy’s reply")
    func mongoDBTunnel() async throws {
        let mongo = ScriptedServer()
        await mongo.state.setDocuments([["n": .int32(1)], ["n": .int32(2)]], in: "shop.orders")
        let (server, proxy, settings) = try await Self.tunnel(to: "db.internal", port: 27_017) {
            MongoWireTarget(handler: mongo, address: HostAddress(host: "db.internal", port: 27_017))
        }
        defer {
            proxy.stop()
            server.stop()
        }
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()), endpoint: .hosts([HostAddress(host: "db.internal", port: 27_017)]))
        profile.transport = .ssh
        profile.ssh = Self.ssh
        profile.proxy = settings
        profile.connectTimeoutMS = 25_000
        let connector = MongoClientConnector(appVersion: "9.9.9", sshHostKeys: RecordingHostKeyVerifier())
        let session = try await connector.connect(ConnectionRequest(profile: profile, secrets: Self.secrets))
        let page = try await session.page(of: CollectionNamespace(database: "shop", collection: "orders"), spec: QuerySpec(), window: PageWindow(skip: 0, limit: 10))
        #expect(page.documents.count == 2)
        await session.disconnect()
        #expect(proxy.requests == ["bastion.socks.test:22"])
    }

    @Test("A PostgreSQL connection’s SSH tunnel through a SOCKS5 proxy gets the SSH server’s version line and carries a session: catches a version line lost after the proxy’s reply")
    func postgreSQLTunnel() async throws {
        let database = try await ScriptedPostgresServer.start { $0.respond = { _, _ in .text(["one"], [["1"]]) } }
        defer { database.stop() }
        let port = database.port
        let (server, proxy, settings) = try await Self.tunnel(to: "db.internal", port: 5432) { PGBridgeTarget(port: port) }
        defer {
            proxy.stop()
            server.stop()
        }
        let profile = database.profile(sslMode: .disable) { profile in
            profile.hosts = [PostgresHost(host: "db.internal", port: 5432)]
            profile.transport = .ssh
            profile.ssh = Self.ssh
            profile.proxy = settings
            profile.connectTimeoutSeconds = 25
        }
        let connector = PostgresClientConnector(appVersion: "9.9.9", sshHostKeys: RecordingHostKeyVerifier())
        let session = try await connector.connect(PostgresConnectionRequest(profile: profile, secrets: Self.secrets))
        #expect(try await session.query("SELECT 1", in: "postgres").rows == [["1"]])
        await session.disconnect()
        #expect(proxy.requests == ["bastion.socks.test:22"])
    }

    @Test("A Redis connection’s SSH tunnel through a SOCKS5 proxy gets the SSH server’s version line and carries a session, large values both ways: catches a version line lost after the proxy’s reply, or bytes lost later")
    func redisTunnel() async throws {
        let database = try await ScriptedRedisServer.start()
        defer { database.stop() }
        let port = database.port
        let (server, proxy, settings) = try await Self.tunnel(to: "cache.internal", port: 6379) { PGBridgeTarget(port: port) }
        defer {
            proxy.stop()
            server.stop()
        }
        let profile = database.profile { profile in
            profile.hosts = [RedisHost(host: "cache.internal")]
            profile.transport = .ssh
            profile.ssh = Self.ssh
            profile.proxy = settings
            profile.connectTimeoutSeconds = 25
        }
        let connector = RedisClientConnector(appVersion: "9.9.9", sshHostKeys: RecordingHostKeyVerifier())
        let session = try await connector.connect(RedisConnectionRequest(profile: profile, secrets: Self.secrets))
        let value = String((0..<60_000).flatMap { String($0) + "," })
        #expect(try await session.send(RedisCommand("SET", "k", RedisArgument(value)), database: 0) == .ok)
        #expect(try await session.send(RedisCommand("GET", "k"), database: 0) == .bulk(value))
        await session.disconnect()
        #expect(proxy.requests == ["bastion.socks.test:22"])
    }

    @Test("A SQL Server connection’s SSH tunnel through a SOCKS5 proxy gets the SSH server’s version line and carries a session: catches a version line lost after the proxy’s reply")
    func sqlServerTunnel() async throws {
        let database = try await ScriptedTDSServer.start { $0.respond = { _ in [.rows([.init("a", "int")], [["1"]])] } }
        defer { database.stop() }
        let port = database.port
        let (server, proxy, settings) = try await Self.tunnel(to: "db.internal", port: 1433) { PGBridgeTarget(port: port) }
        defer {
            proxy.stop()
            server.stop()
        }
        let profile = database.profile { profile in
            profile.host = "db.internal"
            profile.port = 1433
            profile.transport = .ssh
            profile.ssh = Self.ssh
            profile.proxy = settings
            profile.connectTimeoutSeconds = 25
        }
        var secrets = database.secrets
        secrets.sshPassword = SSHHarness.password
        let connector = SQLServerConnector(appVersion: "9.9.9", sshHostKeys: RecordingHostKeyVerifier())
        let session = try await connector.connect(profile, secrets: secrets)
        #expect(try await session.query("SELECT a", in: session.defaultDatabase).rows == [["1"]])
        await session.disconnect()
        #expect(proxy.requests == ["bastion.socks.test:22"])
    }

    // MARK: Straight through the proxy

    @Test("A MongoDB connection goes straight through a SOCKS5 proxy, which looks up the server: catches a direct connection the tunnels’ handshake broke")
    func mongoDBDirect() async throws {
        let mongo = ScriptedServer()
        await mongo.state.setDocuments([["n": .int32(1)]], in: "shop.orders")
        let listener = try await ScriptedMongoListener.start(mongo)
        let (proxy, settings) = try await Self.proxy(to: listener.port)
        defer {
            proxy.stop()
            listener.stop()
        }
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()), endpoint: .hosts([HostAddress(host: "db.socks.test", port: 27_017)]))
        profile.proxy = settings
        profile.connectTimeoutMS = 25_000
        let session = try await MongoClientConnector(appVersion: "9.9.9").connect(ConnectionRequest(profile: profile, secrets: ConnectionSecrets()))
        let page = try await session.page(of: CollectionNamespace(database: "shop", collection: "orders"), spec: QuerySpec(), window: PageWindow(skip: 0, limit: 10))
        #expect(page.documents.count == 1)
        await session.disconnect()
        #expect(!proxy.requests.isEmpty && proxy.requests.allSatisfy { $0 == "db.socks.test:27017" }, "\(proxy.requests)")
    }

    @Test("A PostgreSQL connection goes straight through a SOCKS5 proxy, which looks up the server, with TLS above it: catches a direct connection the tunnels’ handshake broke")
    func postgreSQLDirect() async throws {
        let database = try await ScriptedPostgresServer.start { settings in
            settings.offersTLS = true
            settings.respond = { _, _ in .text(["one"], [["1"]]) }
        }
        let (proxy, settings) = try await Self.proxy(to: database.port)
        defer {
            proxy.stop()
            database.stop()
        }
        let profile = database.profile(sslMode: .require) { profile in
            profile.hosts = [PostgresHost(host: "db.socks.test", port: 5432)]
            profile.proxy = settings
        }
        let session = try await PostgresClientConnector.scripted().connect(PostgresConnectionRequest(profile: profile, secrets: ConnectionSecrets()))
        #expect(try await session.query("SELECT 1", in: "postgres").rows == [["1"]])
        await session.disconnect()
        #expect(!proxy.requests.isEmpty && proxy.requests.allSatisfy { $0 == "db.socks.test:5432" }, "\(proxy.requests)")
    }

    @Test("A Redis connection goes straight through a SOCKS5 proxy, which looks up the server, with TLS above it: catches a direct connection the tunnels’ handshake broke")
    func redisDirect() async throws {
        let database = try await ScriptedRedisServer.start { $0.offersTLS = true }
        let (proxy, settings) = try await Self.proxy(to: database.port)
        defer {
            proxy.stop()
            database.stop()
        }
        let profile = database.profile { profile in
            profile.hosts = [RedisHost(host: "cache.socks.test")]
            profile.tls = TLSSettings(isEnabled: true, allowsInvalidCertificates: true)
            profile.proxy = settings
        }
        let session = try await RedisClientConnector.scripted().connect(RedisConnectionRequest(profile: profile, secrets: ConnectionSecrets()))
        #expect(try await session.send(RedisCommand("PING"), database: 0) == .simple("PONG"))
        await session.disconnect()
        #expect(!proxy.requests.isEmpty && proxy.requests.allSatisfy { $0 == "cache.socks.test:6379" }, "\(proxy.requests)")
    }

    @Test("A SQL Server connection goes straight through a SOCKS5 proxy, which looks up the server: catches a direct connection the tunnels’ handshake broke")
    func sqlServerDirect() async throws {
        let database = try await ScriptedTDSServer.start { $0.respond = { _ in [.rows([.init("a", "int")], [["1"]])] } }
        let (proxy, settings) = try await Self.proxy(to: database.port)
        defer {
            proxy.stop()
            database.stop()
        }
        let profile = database.profile { profile in
            profile.host = "db.socks.test"
            profile.port = 1433
            profile.proxy = settings
        }
        let session = try await SQLServerConnector(appVersion: "9.9.9").connect(profile, secrets: database.secrets)
        #expect(try await session.query("SELECT a", in: session.defaultDatabase).rows == [["1"]])
        await session.disconnect()
        #expect(!proxy.requests.isEmpty && proxy.requests.allSatisfy { $0 == "db.socks.test:1433" }, "\(proxy.requests)")
    }
}

/// `TestSSHServer`s on a port of 127.0.0.1, for tests that go through the network: each connection has one of its own.
final class TestSSHListener: Sendable {
    let port: UInt16
    private let listener: NWListener
    private let connections: OSAllocatedUnfairLock<[NWConnection]>

    private init(listener: NWListener, port: UInt16, connections: OSAllocatedUnfairLock<[NWConnection]>) {
        self.listener = listener
        self.port = port
        self.connections = connections
    }

    static func start(_ behavior: TestSSHServer.Behavior) async throws -> TestSSHListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let connections = OSAllocatedUnfairLock<[NWConnection]>(initialState: [])
        listener.newConnectionHandler = { connection in
            connections.withLock { $0.append(connection) }
            connection.start(queue: DispatchQueue(label: "TestSSHListener.connection"))
            serve(connection, behavior)
        }
        let ready = OSAllocatedUnfairLock<CheckedContinuation<UInt16, any Error>?>(initialState: nil)
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            ready.withLock { $0 = continuation }
            listener.stateUpdateHandler = { state in
                let waiting = ready.withLock { value -> CheckedContinuation<UInt16, any Error>? in
                    defer { value = nil }
                    return value
                }
                switch state {
                case .ready: waiting?.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error): waiting?.resume(throwing: error)
                default: if let waiting { ready.withLock { $0 = waiting } }
                }
            }
            listener.start(queue: DispatchQueue(label: "TestSSHListener"))
        }
        return TestSSHListener(listener: listener, port: port, connections: connections)
    }

    func stop() {
        listener.cancel()
        for connection in connections.withLock({ $0 }) { connection.forceCancel() }
    }

    /// Joins a connection to an SSH server of its own, both ways.
    private static func serve(_ connection: NWConnection, _ behavior: TestSSHServer.Behavior) {
        let (_, stream) = TestSSHServer.start(behavior)
        receive(connection, into: stream)
        Task {
            while let bytes = try? await stream.receive() {
                connection.send(content: Data(bytes), completion: .contentProcessed { _ in })
            }
            connection.cancel()
        }
    }

    private static func receive(_ connection: NWConnection, into stream: MemoryStream) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            if let data, !data.isEmpty { stream.send([UInt8](data)) }
            guard !isComplete, error == nil else { return stream.close() }
            receive(connection, into: stream)
        }
    }
}
