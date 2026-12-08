import Foundation
import Network
import os

/// A session's SSH tunnel: one SSH connection that carries every MongoDB or PostgreSQL connection the session opens, to
/// whichever hosts it needs, including members that discovery finds later.
///
/// Network.framework can't run TLS over another byte stream, so each connection is an ordinary Network.framework
/// connection (`NetworkTransport`, `PGNetworkStream`) to a listener on 127.0.0.1, which hands it to a `direct-tcpip`
/// channel. TLS still sends and checks the real host name. One listener serves every host: before each connection, the
/// tunnel opens its channel to the host and port it's for, picks the connection's source port, and tells the listener
/// to expect that port. The listener forwards only connections from a port it expects, so other programs on the Mac
/// can't use the tunnel, and a connection can never reach another host than the one it was opened for.
///
/// Host names are looked up on the SSH server's side (a `mongodb+srv` seed list is still looked up on this Mac, as
/// for direct connections). When the SSH connection drops, every connection through it fails with "The SSH tunnel to
/// bastion.example.com closed.": the tunnel doesn't reconnect by itself; connecting again opens a new one.
final class SSHTunnel: Sendable {
    /// The SSH server as the profile names it.
    let host: String
    let port: Int
    let username: String
    let hostKey: SSHHostKey
    let connection: SSHConnection
    private let listener: SSHTunnelListener

    private init(host: String, port: Int, username: String, hostKey: SSHHostKey, connection: SSHConnection, listener: SSHTunnelListener) {
        self.host = host
        self.port = port
        self.username = username
        self.hostKey = hostKey
        self.connection = connection
        self.listener = listener
    }

    /// Opens a byte stream to an SSH server: TCP through Network.framework (through the proxy when there is one), or
    /// an in-process server in tests.
    typealias StreamOpener = @Sendable (_ host: String, _ port: Int, _ proxy: ProxyOptions?, _ timeout: Duration?) async throws -> any SSHByteStream

    /// TCP through Network.framework, making a SOCKS5 proxy’s handshake itself (`SOCKS5Handshake`): Network.framework’s
    /// sometimes drops the SSH server’s version line when it comes right after the proxy’s reply.
    static let networkStreamsWithOwnSOCKS: StreamOpener = { host, port, proxy, timeout in
        try await SSHNetworkStream.open(host: host, port: port, proxy: proxy, timeout: timeout, ownSOCKS: true)
    }

    /// Connects to the SSH server, checks its host key with `hostKeys`, signs in, and starts listening on
    /// 127.0.0.1. Throws `DatabaseError` (a missing secret or an unreadable key is `.configuration`), or
    /// `CancellationError`.
    static func open(
        _ settings: SSHSettings,
        secrets: ConnectionSecrets,
        proxy: ProxyOptions?,
        hostKeys: (any SSHHostKeyVerifier)?,
        connectTimeout: Duration?,
        appVersion: String,
        algorithms: SSHAlgorithmPreferences = SSHAlgorithmPreferences(),
        openStream: StreamOpener = networkStreamsWithOwnSOCKS
    ) async throws -> SSHTunnel {
        let host = settings.host.trimmingCharacters(in: .whitespaces)
        let username = settings.username.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { throw DatabaseError.configuration(message: "Enter the SSH server’s host name.") }
        guard (1...65_535).contains(settings.port) else {
            throw DatabaseError.configuration(message: "\(settings.port) isn’t a valid port for the SSH server \(host). Use a number from 1 to 65535.")
        }
        guard !username.isEmpty else { throw DatabaseError.configuration(message: "Enter the user name to sign in to the SSH server \(host) with.") }
        let server = settings.port == SSHSettings.defaultPort ? host : HostAddress(host: host, port: settings.port).displayString
        guard let hostKeys else { throw SSHError.noHostKeyVerifier.databaseError(server: server) }
        let credential = try credential(for: settings, username: username, secrets: secrets, server: server)

        var configuration = SSHConnection.Configuration(
            host: host, port: settings.port, username: username, credential: credential, hostKeyVerifier: hostKeys,
            clientVersion: "SSH-2.0-PuggleDB_" + versionToken(appVersion)
        )
        configuration.algorithms = algorithms
        configuration.handshakeTimeout = connectTimeout
        let stream = try await openStream(host, settings.port, proxy, connectTimeout)
        let connection: SSHConnection
        do {
            connection = try await SSHConnection.connect(over: stream, configuration: configuration)
        } catch let error as SSHError {
            throw error.databaseError(server: server)
        }
        let listener: SSHTunnelListener
        do {
            listener = try await SSHTunnelListener.start()
        } catch {
            await connection.close()
            throw error
        }
        guard let hostKey = await connection.hostKey else {
            await connection.close()
            listener.stop()
            throw DatabaseError.connection(message: "The SSH connection to \(server) ended before it was ready.")
        }
        let tunnel = SSHTunnel(host: host, port: settings.port, username: username, hostKey: hostKey, connection: connection, listener: listener)
        Task { [connection, listener] in
            _ = await connection.waitUntilEnded()
            listener.stop()
        }
        return tunnel
    }

    /// The profile's password, or its private key opened with its passphrase.
    private static func credential(for settings: SSHSettings, username: String, secrets: ConnectionSecrets, server: String) throws -> SSHCredential {
        switch settings.authMethod {
        case .password:
            guard let password = secrets.sshPassword, !password.isEmpty else {
                throw DatabaseError.configuration(message: "Enter the password for \(username) on the SSH server \(server).")
            }
            return .password(password)
        case .privateKey:
            guard let keyFile = secrets.sshPrivateKey, !keyFile.isEmpty else {
                throw DatabaseError.configuration(message: "Choose the private key to sign in to the SSH server \(server) with.")
            }
            do {
                return .privateKey(try SSHKeyFile.privateKey(from: keyFile, passphrase: secrets.sshPrivateKeyPassphrase))
            } catch {
                throw DatabaseError.configuration(message: error.message)
            }
        }
    }

    /// The app version as SSH's identification line allows it: printable ASCII without spaces or hyphens.
    private static func versionToken(_ version: String) -> String {
        let token = String(version.unicodeScalars.filter { $0.isASCII && $0.value > 0x20 && $0.value < 0x7F && $0 != "-" }.map(Character.init))
        return token.isEmpty ? "0" : String(token.prefix(40))
    }

    /// "bastion.example.com", with the port when it isn't 22.
    var serverName: String {
        port == SSHSettings.defaultPort ? host : HostAddress(host: host, port: port).displayString
    }

    /// Why the tunnel can't be used any more, as people read it, or nil while it's open.
    func endedError() async -> DatabaseError? {
        guard let reason = await connection.endReason else { return nil }
        return Self.closedError(reason, server: serverName)
    }

    static func closedError(_ reason: SSHError, server: String) -> DatabaseError {
        let closed = "The SSH tunnel to \(server) closed."
        if reason == .closedByClient { return .connection(message: closed) }
        let detail = reason.databaseError(server: server).errorDescription ?? ""
        return .connection(message: detail.isEmpty ? closed : closed + " " + detail)
    }

    // MARK: Connections

    /// A MongoDB connection to `address`, through the tunnel: the channel opens first (so the SSH server's own
    /// failure to reach the host reads as such), then a TCP connection to the listener from the port it expects.
    func connect(to address: HostAddress, options: TransportOptions) async throws -> any MongoTransport {
        try await forward(to: address, within: options.connectTimeout) { forward in
            var forwarded = options
            forwarded.proxy = nil
            forwarded.localForward = forward
            return SSHTunneledTransport(try await NetworkTransport.open(address, options: forwarded), tunnel: self)
        }
    }

    /// A connection to `address` through the tunnel, made by `open`: the channel opens first (within `limit`), then
    /// `open` connects to the listener from the source port in the `LocalForward` it's given. When `open` throws
    /// `LocalPortInUse`, it's tried again with another port. MongoDB's and PostgreSQL's connections both come this way.
    func forward<Connection: Sendable>(
        to address: HostAddress,
        within limit: Duration?,
        open: @Sendable (LocalForward) async throws -> Connection
    ) async throws -> Connection {
        let target = address.displayString
        for _ in 0..<3 {
            if let ended = await endedError() { throw ended }
            let sourcePort = try SSHTunnelListener.freePort()
            let channel = try await openChannel(to: address, target: target, from: sourcePort, within: limit)
            listener.expect(sourcePort, channel: channel)
            do {
                return try await open(LocalForward(listenerPort: listener.port, sourcePort: sourcePort))
            } catch is LocalPortInUse {
                await listener.forget(sourcePort)?.close()
                continue
            } catch {
                await listener.forget(sourcePort)?.close()
                if let ended = await endedError() { throw ended }
                throw error
            }
        }
        throw DatabaseError.connection(message: "Couldn’t find a free port on this Mac for a connection through the SSH tunnel to \(serverName).")
    }

    /// Opens a `direct-tcpip` channel to `address`, within `limit`.
    private func openChannel(to address: HostAddress, target: String, from sourcePort: UInt16, within limit: Duration?) async throws -> SSHChannel {
        let connection = connection
        let open: @Sendable () async throws -> SSHChannel = {
            try await connection.openDirectTCPIP(host: address.host, port: address.effectivePort, originatorHost: "127.0.0.1", originatorPort: Int(sourcePort))
        }
        do {
            guard let limit else { return try await open() }
            return try await withThrowingTaskGroup(of: SSHChannel?.self) { group in
                group.addTask { try await open() }
                group.addTask {
                    try await Task.sleep(for: limit)
                    return nil
                }
                let first = try await group.next() ?? nil
                group.cancelAll()
                if let channel = first { return channel }
                // The time ran out. A channel the server confirmed at that same moment is closed again.
                while let late = try? await group.next() {
                    if let channel = late { await channel.close() }
                }
                throw DatabaseError.connection(
                    message: "Couldn’t reach \(target) through the SSH tunnel within \(limit.wholeSecondsText): the SSH server \(serverName) didn’t connect to it."
                )
            }
        } catch let failure as SSHChannelOpenFailure {
            throw SSHError.channelOpenFailed(target: target, reason: failure.sentence).databaseError(server: serverName)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as DatabaseError {
            throw error
        } catch {
            if let ended = await endedError() { throw ended }
            throw DatabaseError.connection(message: "Couldn’t open a channel to \(target) through the SSH tunnel to \(serverName).")
        }
    }

    /// The listener's port, and the connections it carries now, for tests.
    var listenerPort: UInt16 { listener.port }
    var bridgeCount: Int { listener.bridgeCount }

    /// Closes the listener, every connection through the tunnel, and the SSH connection.
    func close() async {
        listener.stop()
        await connection.close()
    }
}

/// Opens a session's MongoDB connections through its SSH tunnel.
struct SSHTunnelTransportFactory: MongoTransportFactory {
    let tunnel: SSHTunnel

    func connect(to address: HostAddress, options: TransportOptions) async throws -> any MongoTransport {
        try await tunnel.connect(to: address, options: options)
    }
}

/// A connection through the tunnel. Once the tunnel has ended, its failures say so, instead of only that the
/// server closed the connection.
final class SSHTunneledTransport: MongoTransport {
    private let inner: NetworkTransport
    private let tunnel: SSHTunnel

    init(_ inner: NetworkTransport, tunnel: SSHTunnel) {
        self.inner = inner
        self.tunnel = tunnel
    }

    var tlsVersion: String? { inner.tlsVersion }

    func send(_ message: [UInt8]) async throws {
        do {
            try await inner.send(message)
        } catch {
            throw await tunnel.endedError() ?? error
        }
    }

    func receive(maxSize: Int) async throws -> [UInt8] {
        do {
            return try await inner.receive(maxSize: maxSize)
        } catch {
            throw await tunnel.endedError() ?? error
        }
    }

    func close() {
        inner.close()
    }
}

/// The tunnel's listener on 127.0.0.1: it accepts a connection only from a source port it was told to expect, and
/// joins it to the channel opened for it.
final class SSHTunnelListener: Sendable {
    let port: UInt16
    private let listener: NWListener
    private let queue: DispatchQueue
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        var expected: [UInt16: SSHChannel] = [:]
        var bridges: [ObjectIdentifier: SSHTunnelBridge] = [:]
        var isStopped = false
    }

    private init(listener: NWListener, port: UInt16, queue: DispatchQueue) {
        self.listener = listener
        self.port = port
        self.queue = queue
    }

    /// Starts listening on an ephemeral port of 127.0.0.1.
    static func start() async throws -> SSHTunnelListener {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw DatabaseError.configuration(message: "PuggleDB couldn’t open a port on this Mac for the SSH tunnel: \(error.localizedDescription)")
        }
        let queue = DispatchQueue(label: "PuggleDB.ssh-tunnel")
        let ready = OSAllocatedUnfairLock<CheckedContinuation<UInt16, any Error>?>(initialState: nil)
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            ready.withLock { $0 = continuation }
            listener.stateUpdateHandler = { state in
                let waiting = ready.withLock { value -> CheckedContinuation<UInt16, any Error>? in
                    defer { value = nil }
                    return value
                }
                switch state {
                case .ready:
                    waiting?.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error), .waiting(let error):
                    listener.cancel()
                    waiting?.resume(throwing: DatabaseError.configuration(message: "PuggleDB couldn’t open a port on this Mac for the SSH tunnel: \(error.localizedDescription)"))
                case .cancelled:
                    waiting?.resume(throwing: CancellationError())
                default:
                    if let waiting { ready.withLock { $0 = waiting } }
                }
            }
            listener.newConnectionHandler = { _ in }
            listener.start(queue: queue)
        }
        let tunnelListener = SSHTunnelListener(listener: listener, port: port, queue: queue)
        listener.newConnectionHandler = { [weak tunnelListener] connection in
            guard let tunnelListener else {
                connection.forceCancel()
                return
            }
            tunnelListener.accept(connection)
        }
        return tunnelListener
    }

    /// A port of 127.0.0.1 that's free now, for a connection through the tunnel to bind to: picked at random below the
    /// range macOS hands out by itself (49152–65535 unless it's set otherwise), and checked by binding a socket to it
    /// that's closed again at once. A connection then binds to it; if another program took it meanwhile, that connect
    /// fails and is retried.
    ///
    /// A port the kernel picks for such a socket comes from that range, by one of two counters: BSD sockets have one
    /// and Network.framework's connections and listeners another, each handing out the port after the last it gave.
    /// When the two run side by side, as they do on a busy Mac, the port the socket was just given is the next one
    /// Network.framework gives a listener or a connection, often before this connection binds to it; the connection is
    /// then refused with EADDRINUSE, and so is each port it tries next. Below the range only a program that asks for
    /// the same port can take it.
    static func freePort() throws -> UInt16 {
        let first = Int(ephemeralPortRange.lowerBound)
        guard first > 2048 else { return try kernelPickedPort() }
        let candidates = UInt16(max(1024, first - 16_384))...UInt16(first - 1)
        for _ in 0..<64 {
            let port = UInt16.random(in: candidates)
            if (try? bindAndClose(port)) != nil { return port }
        }
        throw DatabaseError.connection(message: "PuggleDB couldn’t find a free port on this Mac for the SSH tunnel.")
    }

    /// The ports macOS hands out by itself: net.inet.ip.portrange.first through .last.
    static var ephemeralPortRange: ClosedRange<UInt16> {
        func value(_ name: String, default fallback: Int32) -> Int32 {
            var value: Int32 = 0
            var size = MemoryLayout<Int32>.size
            return sysctlbyname(name, &value, &size, nil, 0) == 0 ? value : fallback
        }
        let first = UInt16(clamping: value("net.inet.ip.portrange.first", default: 49_152))
        let last = UInt16(clamping: value("net.inet.ip.portrange.last", default: 65_535))
        return min(first, last)...max(first, last)
    }

    /// A port the kernel picks for a socket bound to 127.0.0.1 and closed again at once.
    private static func kernelPickedPort() throws -> UInt16 {
        try bindAndClose(0)
    }

    /// Binds a socket to `port` of 127.0.0.1 (0: one the kernel picks) and closes it, returning the port it had.
    private static func bindAndClose(_ port: UInt16) throws -> UInt16 {
        let socketDescriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard socketDescriptor >= 0 else { throw DatabaseError.connection(message: "PuggleDB couldn’t find a free port on this Mac for the SSH tunnel.") }
        defer { Darwin.close(socketDescriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = in_addr_t(UInt32(0x7F00_0001).bigEndian)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socketDescriptor, $0, length) }
        }
        let named = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socketDescriptor, $0, &length) }
        }
        guard bound == 0, named == 0, address.sin_port != 0 else {
            throw DatabaseError.connection(message: "PuggleDB couldn’t find a free port on this Mac for the SSH tunnel.")
        }
        return UInt16(bigEndian: address.sin_port)
    }

    /// The next connection from `sourcePort` is to be joined to `channel`.
    func expect(_ sourcePort: UInt16, channel: SSHChannel) {
        state.withLock { $0.expected[sourcePort] = channel }
    }

    /// Stops expecting a connection from `sourcePort`, and hands back its channel when none came.
    func forget(_ sourcePort: UInt16) -> SSHChannel? {
        state.withLock { $0.expected.removeValue(forKey: sourcePort) }
    }

    private func accept(_ connection: NWConnection) {
        let channel: SSHChannel? = state.withLock { state in
            guard !state.isStopped, case .hostPort(let host, let port) = connection.endpoint, case .ipv4(let address) = host, address == .loopback else {
                return nil
            }
            return state.expected.removeValue(forKey: port.rawValue)
        }
        guard let channel else {
            // Not a connection this tunnel opened: another program, or one that came too late.
            connection.forceCancel()
            return
        }
        let bridge = SSHTunnelBridge(connection: connection, channel: channel)
        let key = ObjectIdentifier(bridge)
        state.withLock { $0.bridges[key] = bridge }
        bridge.start(queue: queue) { [weak self] in
            self?.state.withLock { _ = $0.bridges.removeValue(forKey: key) }
        }
    }

    /// Stops accepting, and closes every connection through the tunnel.
    func stop() {
        let (bridges, waiting) = state.withLock { state -> ([SSHTunnelBridge], [SSHChannel]) in
            state.isStopped = true
            defer {
                state.bridges = [:]
                state.expected = [:]
            }
            return (Array(state.bridges.values), Array(state.expected.values))
        }
        listener.cancel()
        for bridge in bridges { bridge.stop() }
        for channel in waiting { Task { await channel.close() } }
    }

    /// Connections being carried, for tests.
    var bridgeCount: Int { state.withLock { $0.bridges.count } }
}

/// Carries one local connection over its channel, both ways: bytes from the MongoDB connection become channel data
/// (waiting for the server's window), and channel data is written to the connection before the window is opened
/// again, so a slow reader slows the server instead of filling memory.
final class SSHTunnelBridge: Sendable {
    private let connection: NWConnection
    private let channel: SSHChannel
    private let remaining = OSAllocatedUnfairLock(initialState: 2)

    init(connection: NWConnection, channel: SSHChannel) {
        self.connection = connection
        self.channel = channel
    }

    func start(queue: DispatchQueue, onEnd: @escaping @Sendable () -> Void) {
        connection.start(queue: queue)
        let finish: @Sendable () async -> Void = { [self] in
            let done = remaining.withLock { value -> Bool in
                value -= 1
                return value == 0
            }
            guard done else { return }
            connection.cancel()
            await channel.close()
            onEnd()
        }
        Task {
            await self.pumpToServer()
            await finish()
        }
        Task {
            await self.pumpToClient()
            await finish()
        }
    }

    /// Local bytes to the channel; the local side's end of data becomes the channel's EOF.
    private func pumpToServer() async {
        while true {
            let chunk: Data?
            do {
                chunk = try await receive()
            } catch {
                await channel.close()
                return
            }
            guard let chunk else {
                await channel.sendEOF()
                return
            }
            guard !chunk.isEmpty else { continue }
            do {
                try await channel.write(Array(chunk))
            } catch {
                connection.forceCancel()
                return
            }
        }
    }

    /// Channel data to the local connection; the server's EOF ends the local side's writing.
    private func pumpToClient() async {
        do {
            for try await data in channel.inbound {
                try await send(Data(data))
                await channel.consumed(data.count)
            }
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
        } catch {
            connection.forceCancel()
        }
    }

    func stop() {
        connection.forceCancel()
        Task { await channel.close() }
    }

    private func receive() async throws -> Data? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, any Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: SSHConnection.writeChunk) { data, _, isComplete, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if let error {
                    continuation.resume(throwing: error)
                } else if isComplete {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    private func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }
}
