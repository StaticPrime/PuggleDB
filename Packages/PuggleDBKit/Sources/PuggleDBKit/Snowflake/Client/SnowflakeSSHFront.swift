import Foundation
import Network
import os

/// Snowflake through an SSH tunnel. URLSession can't send a connection over an SSH channel, but it can go through a
/// SOCKS5 proxy, so the front is one: on 127.0.0.1, on a port the system picks, for one session's URLSession only (it
/// asks for a user name and password made up when it starts, which only that URLSession is given). Each connection
/// URLSession makes names a host and port (the account's host, or cloud storage for a result's parts); the front opens
/// a `direct-tcpip` channel of the tunnel to it, answers, and carries the bytes both ways. TLS runs inside, from
/// URLSession to the host, so certificates and host names are checked as without SSH. Host names go to the SSH server
/// as URLSession gives them, and are looked up there.
///
/// URLSession never sends a request for this Mac's own addresses (127.0.0.1, localhost, ::1) to a proxy, but through
/// SSH those mean the SSH server itself (a Snowflake stand-in running there): such a request goes by a name only the
/// front knows (`routed(_:)`), which it turns back into the address for the channel.
///
/// When the SSH server can't connect to a host, or the tunnel closed, URLSession only sees the connection fail; the
/// front keeps why, for the request's error (`explanation(forHost:)`).
final class SnowflakeSSHFront: Sendable {
    /// Opens a channel of the tunnel to `host:port`, for a connection from `originatorPort` of 127.0.0.1.
    typealias ChannelOpener = @Sendable (_ host: String, _ port: Int, _ originatorPort: Int) async throws -> SSHChannel

    /// How long the front waits.
    struct Limits: Sendable {
        /// For a connection to say where it goes, from its first byte to its request.
        var handshake: Duration = .seconds(10)
        /// For the SSH server to connect to the host.
        var channel: Duration = .seconds(30)
        /// How long a failure is kept to explain a request's error.
        var explanation: Duration = .seconds(120)
    }

    let port: UInt16
    let username: String
    let password: String
    /// The SSH server, for sentences: "bastion.example.com".
    let serverName: String
    private let listener: NWListener
    private let queue: DispatchQueue
    private let open: ChannelOpener
    private let endedReason: @Sendable () async -> String?
    private let closeTunnel: @Sendable () async -> Void
    private let limits: Limits
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        var connections: [ObjectIdentifier: SnowflakeSSHFrontConnection] = [:]
        var isStopped = false
        var failure: (host: String, sentence: String, at: ContinuousClock.Instant)?
        var channelsOpened = 0
    }

    private init(port: UInt16, serverName: String, listener: NWListener, queue: DispatchQueue, limits: Limits, open: @escaping ChannelOpener,
                 ended: @escaping @Sendable () async -> String?, close: @escaping @Sendable () async -> Void) {
        self.port = port
        self.serverName = serverName
        self.listener = listener
        self.queue = queue
        self.limits = limits
        self.open = open
        endedReason = ended
        closeTunnel = close
        username = "puggledb"
        password = SnowflakeSignIn.randomText()
    }

    /// A front for `tunnel`, which it closes when it stops.
    static func start(tunnel: SSHTunnel, limits: Limits = Limits()) async throws -> SnowflakeSSHFront {
        let connection = tunnel.connection
        return try await start(serverName: tunnel.serverName, limits: limits, open: { host, port, originatorPort in
            try await connection.openDirectTCPIP(host: host, port: port, originatorHost: "127.0.0.1", originatorPort: originatorPort)
        }, ended: {
            await tunnel.endedError()?.errorDescription
        }, close: {
            await tunnel.close()
        })
    }

    /// Starts listening on an ephemeral port of 127.0.0.1. `open` opens channels, `ended` says why the tunnel can't be
    /// used any more (nil while it can), and `close` closes it when the front stops.
    static func start(serverName: String, limits: Limits = Limits(), open: @escaping ChannelOpener, ended: @escaping @Sendable () async -> String?,
                      close: @escaping @Sendable () async -> Void) async throws -> SnowflakeSSHFront {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw SnowflakeError(.unreachable, message: "PuggleDB couldn’t open a port on this Mac for the SSH tunnel: \(error.localizedDescription)")
        }
        let queue = DispatchQueue(label: "PuggleDB.snowflake-ssh-front")
        let waiting = LockedValue<CheckedContinuation<UInt16, any Error>?>(nil)
        let take: @Sendable () -> CheckedContinuation<UInt16, any Error>? = {
            waiting.withLock { value in
                defer { value = nil }
                return value
            }
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            waiting.set(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    take()?.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error), .waiting(let error):
                    listener.cancel()
                    take()?.resume(throwing: SnowflakeError(.unreachable,
                                                            message: "PuggleDB couldn’t open a port on this Mac for the SSH tunnel: \(error.localizedDescription)"))
                case .cancelled:
                    take()?.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            listener.newConnectionHandler = { $0.forceCancel() }
            listener.start(queue: queue)
        }
        let front = SnowflakeSSHFront(port: port, serverName: serverName, listener: listener, queue: queue, limits: limits, open: open, ended: ended,
                                      close: close)
        listener.newConnectionHandler = { [weak front] connection in
            guard let front else {
                connection.forceCancel()
                return
            }
            front.accept(connection)
        }
        return front
    }

    /// The way URLSession reaches the front.
    var route: SnowflakeProxyRoute {
        SnowflakeProxyRoute(kind: .socks5, host: "127.0.0.1", port: Int(port), username: username, password: password)
    }

    /// The address URLSession is given for `url`: the same, unless its host is one URLSession would reach on this Mac
    /// without the proxy (127.0.0.1, localhost, ::1), which goes by its stand-in name instead.
    func routed(_ url: URL) -> URL {
        guard let host = url.host, SnowflakeProfile.isLoopback(host), var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        components.host = Self.alias(of: Self.bare(host))
        return components.url ?? url
    }

    /// The name a host on the SSH server itself goes by between URLSession and the front: its bytes in hexadecimal, under
    /// a domain that never resolves (`.invalid`), so it can only ever reach the front.
    static func alias(of host: String) -> String {
        host.utf8.map { String(format: "%02x", $0) }.joined() + aliasDomain
    }

    /// The host an alias stands for; other hosts as they are.
    static func unaliased(_ host: String) -> String {
        guard host.lowercased().hasSuffix(aliasDomain) else { return host }
        let hex = Array(host.dropLast(aliasDomain.count).utf8)
        guard !hex.isEmpty, hex.count.isMultiple(of: 2) else { return host }
        var bytes: [UInt8] = []
        for index in stride(from: 0, to: hex.count, by: 2) {
            guard let byte = UInt8(String(decoding: hex[index..<index + 2], as: UTF8.self), radix: 16) else { return host }
            bytes.append(byte)
        }
        let original = String(decoding: bytes, as: UTF8.self)
        return SnowflakeProfile.isLoopback(original) ? original : host
    }

    private static let aliasDomain = ".ssh-server.invalid"

    /// Why a request to `host` through the tunnel failed, when the front knows: the tunnel closed, or the SSH server
    /// couldn't connect to the host lately.
    func explanation(forHost host: String) async -> String? {
        if let ended = await endedReason() { return ended }
        let now = ContinuousClock.now
        let limit = limits.explanation
        return state.withLock { state -> String? in
            guard let failure = state.failure, now - failure.at < limit, failure.host.caseInsensitiveCompare(Self.bare(host)) == .orderedSame else {
                return nil
            }
            state.failure = nil
            return failure.sentence
        }
    }

    /// Stops accepting, ends every connection through the front, and closes the tunnel.
    func stop() async {
        let connections = state.withLock { state -> [SnowflakeSSHFrontConnection] in
            state.isStopped = true
            defer { state.connections = [:] }
            return Array(state.connections.values)
        }
        listener.cancel()
        for connection in connections { connection.stop() }
        await closeTunnel()
    }

    /// Connections carried now, and channels opened so far, for tests.
    var connectionCount: Int { state.withLock { $0.connections.count } }
    var channelsOpened: Int { state.withLock { $0.channelsOpened } }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        let carried = SnowflakeSSHFrontConnection(connection: connection)
        let key = ObjectIdentifier(carried)
        let accepted = state.withLock { state -> Bool in
            guard !state.isStopped else { return false }
            state.connections[key] = carried
            return true
        }
        guard accepted else {
            connection.forceCancel()
            return
        }
        connection.start(queue: queue)
        Task {
            await self.serve(carried)
            self.state.withLock { _ = $0.connections.removeValue(forKey: key) }
        }
    }

    /// One connection: SOCKS5's greeting, the user name and password, the request, then its bytes both ways.
    private func serve(_ connection: SnowflakeSSHFrontConnection) async {
        let deadline = Task { [limits] in
            try await Task.sleep(for: limits.handshake)
            connection.stop()
        }
        let target: (host: String, port: Int)
        do {
            guard let request = try await handshake(connection) else {
                deadline.cancel()
                connection.stop()
                return
            }
            target = request
        } catch {
            deadline.cancel()
            connection.stop()
            return
        }
        deadline.cancel()
        let channel: SSHChannel
        do {
            channel = try await openChannel(to: target, originatorPort: connection.originatorPort)
        } catch let refusal as SnowflakeSSHFrontRefusal {
            state.withLock { $0.failure = (Self.bare(target.host), refusal.sentence, ContinuousClock.now) }
            try? await connection.write(Self.reply(refusal.code))
            connection.stop()
            return
        } catch {
            try? await connection.write(Self.reply(0x01))
            connection.stop()
            return
        }
        state.withLock { $0.channelsOpened += 1 }
        do {
            try await connection.write(Self.reply(0x00))
        } catch {
            await channel.close()
            connection.stop()
            return
        }
        await connection.carry(over: channel)
    }

    /// Reads the greeting, the sign-in and the request, answering each; the host and port asked for, or nil when the
    /// connection was turned away (answered, to be closed).
    private func handshake(_ connection: SnowflakeSSHFrontConnection) async throws -> (host: String, port: Int)? {
        let greeting = try await connection.read(2)
        guard greeting[0] == 0x05 else { return nil }
        let methods = try await connection.read(Int(greeting[1]))
        // Only the user name and password (RFC 1929): anything else on the Mac is turned away.
        guard methods.contains(0x02) else {
            try await connection.write([0x05, 0xFF])
            return nil
        }
        try await connection.write([0x05, 0x02])
        let signIn = try await connection.read(2)
        guard signIn[0] == 0x01 else { return nil }
        let user = try await connection.read(Int(signIn[1]))
        let secretLength = try await connection.read(1)
        let secret = try await connection.read(Int(secretLength[0]))
        guard Self.same(user, Array(username.utf8)) && Self.same(secret, Array(password.utf8)) else {
            try await connection.write([0x01, 0x01])
            return nil
        }
        try await connection.write([0x01, 0x00])
        let request = try await connection.read(4)
        guard request[0] == 0x05 else { return nil }
        let host: String
        switch request[3] {
        case 0x01:
            host = try await connection.read(4).map(String.init).joined(separator: ".")
        case 0x03:
            let length = try await connection.read(1)
            host = String(decoding: try await connection.read(Int(length[0])), as: UTF8.self)
        case 0x04:
            let bytes = try await connection.read(16)
            host = IPv6Address(Data(bytes)).map { "\($0)" } ?? ""
        default:
            try await connection.write(Self.reply(0x08))
            return nil
        }
        let portBytes = try await connection.read(2)
        let port = Int(portBytes[0]) << 8 | Int(portBytes[1])
        // Only CONNECT: URLSession never binds or relays datagrams.
        guard request[1] == 0x01 else {
            try await connection.write(Self.reply(0x07))
            return nil
        }
        guard !host.isEmpty, port > 0 else {
            try await connection.write(Self.reply(0x04))
            return nil
        }
        return (Self.unaliased(host), port)
    }

    /// The channel to the target, within the limit; a refusal says why in a sentence, with SOCKS5's reply code.
    private func openChannel(to target: (host: String, port: Int), originatorPort: Int) async throws -> SSHChannel {
        let open = open
        let limit = limits.channel
        let address = HostAddress(host: target.host, port: target.port).displayString
        do {
            return try await withThrowingTaskGroup(of: SSHChannel?.self) { group in
                group.addTask { try await open(target.host, target.port, originatorPort) }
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
                throw SnowflakeSSHFrontRefusal(
                    code: 0x04, sentence: "Couldn’t reach \(address) through the SSH tunnel within \(limit.wholeSecondsText): the SSH server \(serverName) didn’t connect to it.")
            }
        } catch let refusal as SnowflakeSSHFrontRefusal {
            throw refusal
        } catch let failure as SSHChannelOpenFailure {
            let sentence = SSHError.channelOpenFailed(target: address, reason: failure.sentence).databaseError(server: serverName).errorDescription ?? ""
            throw SnowflakeSSHFrontRefusal(code: failure.reason == 1 ? 0x02 : 0x05, sentence: sentence)
        } catch {
            if let ended = await endedReason() { throw SnowflakeSSHFrontRefusal(code: 0x01, sentence: ended) }
            let said = (error as? DatabaseError)?.errorDescription ?? (error as? SnowflakeError)?.serverMessage.message
            throw SnowflakeSSHFrontRefusal(code: 0x01, sentence: said ?? "Couldn’t open a channel to \(address) through the SSH tunnel to \(serverName).")
        }
    }

    /// SOCKS5's reply with `code`, and an empty bound address (URLSession doesn't use it).
    private static func reply(_ code: UInt8) -> [UInt8] {
        [0x05, code, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
    }

    /// Whether two byte strings are the same, in time that doesn't depend on where they differ.
    private static func same(_ given: [UInt8], _ expected: [UInt8]) -> Bool {
        guard given.count == expected.count else { return false }
        return zip(given, expected).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// A host without IPv6's brackets: URLs write them, SOCKS5 doesn't.
    private static func bare(_ host: String) -> String {
        host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
    }
}

/// The SSH server couldn't connect to a connection's target: SOCKS5's reply code, and why in a sentence.
private struct SnowflakeSSHFrontRefusal: Error {
    var code: UInt8
    var sentence: String
}

/// The connection ended before it said all it had to.
private struct SnowflakeSSHFrontEnded: Error {}

/// One connection to the front: reads and writes for the handshake, then carries bytes over its channel both ways.
/// Bytes from URLSession become channel data (waiting for the server's window), and channel data is written to the
/// connection before the window is opened again, so a slow reader slows the server instead of filling memory.
private final class SnowflakeSSHFrontConnection: Sendable {
    private let connection: NWConnection
    private let remaining = OSAllocatedUnfairLock(initialState: 2)

    init(connection: NWConnection) {
        self.connection = connection
    }

    /// The port the connection comes from, for the channel's originator.
    var originatorPort: Int {
        if case .hostPort(_, let port) = connection.endpoint { return Int(port.rawValue) }
        return 0
    }

    /// Exactly `count` bytes; throws when the connection ends first.
    func read(_ count: Int) async throws -> [UInt8] {
        guard count > 0 else { return [] }
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let data, data.count == count {
                    continuation.resume(returning: [UInt8](data))
                } else {
                    continuation.resume(throwing: error ?? SnowflakeSSHFrontEnded())
                }
            }
        }
    }

    func write(_ bytes: [UInt8]) async throws {
        try await send(Data(bytes))
    }

    /// Carries the connection's bytes over `channel` until both directions end, then closes both.
    func carry(over channel: SSHChannel) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await self.pumpToServer(channel)
                await self.finish(channel)
            }
            group.addTask {
                await self.pumpToClient(channel)
                await self.finish(channel)
            }
        }
    }

    func stop() {
        connection.forceCancel()
    }

    private func finish(_ channel: SSHChannel) async {
        let done = remaining.withLock { value -> Bool in
            value -= 1
            return value == 0
        }
        guard done else { return }
        connection.cancel()
        await channel.close()
    }

    /// URLSession's bytes to the channel; the end of its data becomes the channel's EOF.
    private func pumpToServer(_ channel: SSHChannel) async {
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

    /// Channel data to URLSession; the server's EOF ends the connection's writing.
    private func pumpToClient(_ channel: SSHChannel) async {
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
