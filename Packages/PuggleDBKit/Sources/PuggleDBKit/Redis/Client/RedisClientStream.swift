import Foundation
import Network
import Security

/// The bytes one Redis connection runs over. Throws `DatabaseError` naming the server, or `CancellationError`.
protocol RedisClientStream: AnyObject, Sendable {
    /// Sends `bytes`, returning once the network has taken them.
    func send(_ bytes: [UInt8]) async throws
    /// The next bytes received, at least one. Throws when the stream failed or the server closed it.
    func receive() async throws -> [UInt8]
    /// Closes at once; sends and receives in flight fail. Safe to call more than once, from any thread.
    func close()
    /// "TLS 1.3", or nil without TLS.
    var tlsVersion: String? { get }
    /// Whether the connection has ended (the server closed or reset it, the network dropped it, or it was closed),
    /// as soon as the network says so, whether or not anyone is reading.
    var hasEnded: Bool { get }
}

/// How to open one stream.
struct RedisClientStreamOptions: Sendable {
    /// Nil means no limit.
    var connectTimeout: Duration?
    /// Nil for a plain connection.
    var tls: TLSOptions?
    /// The name TLS sends (SNI) and checks the server's certificate against, when it isn't the host's.
    var tlsServerName: String?
    /// A proxy to connect through, or nil to connect directly.
    var proxy: ProxyOptions?
    /// Set for connections through an SSH tunnel, as for MongoDB's and PostgreSQL's.
    var localForward: LocalForward?
}

/// TCP to a Redis server through Network.framework (honoring the Mac's VPN and DNS settings), directly, through a
/// proxy, or to an SSH tunnel's local port, with TLS from the first byte when the profile uses it (`rediss://`).
///
/// TCP_NODELAY is on, because every command waits for its reply, and keepalive probes start after two idle minutes
/// so a NAT or load balancer doesn't silently drop an idle pooled connection. TLS sends the profile's TLS server name
/// (SNI), else the host's own name (never an IP address), and checks the certificate against that same name, through a
/// tunnel too.
final class RedisClientNetworkStream: RedisClientStream {
    /// The most bytes taken from the network at once.
    static let receiveChunk = 256 * 1024

    /// "TLS 1.3", or nil without TLS.
    let tlsVersion: String?
    /// "cache.example.com:6379", for errors.
    let place: String
    private let connection: NWConnection
    private let ended = LockedValue(false)
    private let sends: ConnectionSends

    private init(connection: NWConnection, place: String, tlsVersion: String?) {
        self.connection = connection
        self.place = place
        self.tlsVersion = tlsVersion
        let ended = ended
        let sends = ConnectionSends { error in
            ended.set(true)
            return NetworkTransport.describeTransferFailure(error, place: place, subject: place)
        }
        self.sends = sends
        // Network.framework reports a reset or a failure on its own queue, even with nothing being read, so a pooled
        // connection the server dropped is known to be dead without waiting for its reader to run.
        @Sendable func changed(_ state: NWConnection.State) {
            switch state {
            case .failed, .cancelled: ended.set(true)
            default: break
            }
            sends.connectionChanged(state)
        }
        connection.stateUpdateHandler = { changed($0) }
        // A change that came before the handler was set.
        changed(connection.state)
    }

    var hasEnded: Bool { ended.value }

    deinit {
        connection.forceCancel()
    }

    /// Connects (TCP, then TLS) within the options' timeout. Throws `LocalPortInUse` when a tunnel's source port was
    /// taken, `CancellationError` when the task is cancelled, and `DatabaseError` otherwise.
    static func open(host: String, port: Int, options: RedisClientStreamOptions) async throws -> RedisClientNetworkStream {
        try Task.checkCancellation()
        let place = RedisNode(host: host, port: port).address
        guard (1...65_535).contains(port), let endpointPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw DatabaseError.configuration(message: "\(port) isn’t a valid port for \(host). Use a number from 1 to 65535.")
        }
        let queue = DispatchQueue(label: "PuggleDB.redis")
        let trustFailure = TrustFailure()
        let certificateChecked = LockedValue(false)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = NetworkTransport.keepaliveIdleSeconds
        tcp.keepaliveInterval = 10
        tcp.keepaliveCount = 6
        if let timeout = options.connectTimeout {
            tcp.connectionTimeout = max(1, Int(timeout.inSeconds.rounded(.up)))
        }
        let parameters: NWParameters
        if let tls = options.tls {
            let serverName = options.tlsServerName.flatMap { $0.isEmpty ? nil : $0 } ?? host
            let tlsOptions = NetworkTransport.makeTLSOptions(tls, host: serverName, queue: queue, trustFailure: trustFailure, checked: certificateChecked,
                                                             wording: .redis)
            parameters = NWParameters(tls: tlsOptions, tcp: tcp)
        } else {
            parameters = NWParameters(tls: nil, tcp: tcp)
        }
        let connection: NWConnection
        if let forward = options.localForward, let listenerPort = NWEndpoint.Port(rawValue: forward.listenerPort),
           let sourcePort = NWEndpoint.Port(rawValue: forward.sourcePort) {
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: sourcePort)
            connection = NWConnection(host: .ipv4(.loopback), port: listenerPort, using: parameters)
        } else {
            options.proxy?.apply(to: parameters)
            connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: parameters)
        }
        do {
            try await NetworkTransport.start(connection, queue: queue, timeout: options.connectTimeout)
        } catch {
            switch error {
            case .cancelled:
                throw CancellationError()
            case .timedOut(let limit):
                throw await NetworkTransport.describeOpenFailure(timeout: limit, place: place, target: HostAddress(host: host, port: port), trustFailure: trustFailure,
                                                                proxy: options.proxy)
            case .network(.posix(.EADDRINUSE)) where options.localForward != nil:
                throw LocalPortInUse()
            case .network(let failure):
                throw NetworkTransport.describeOpenFailure(failure, place: place, host: host, trustFailure: trustFailure, proxy: options.proxy)
            }
        }
        if let refusal = NetworkTransport.uncheckedCertificateRefusal(options.tls, wasChecked: certificateChecked.value, place: place) {
            connection.forceCancel()
            throw refusal
        }
        let version = options.tls == nil ? nil : NetworkTransport.negotiatedTLSVersion(connection)
        return RedisClientNetworkStream(connection: connection, place: place, tlsVersion: version)
    }

    func send(_ bytes: [UInt8]) async throws {
        try await sends.send(Data(bytes), on: connection)
    }

    func receive() async throws -> [UInt8] {
        let place = place
        let ended = ended
        while true {
            let chunk: [UInt8] = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: Self.receiveChunk) { data, _, isComplete, error in
                    if let data, !data.isEmpty {
                        continuation.resume(returning: [UInt8](data))
                    } else if let error {
                        ended.set(true)
                        continuation.resume(throwing: NetworkTransport.describeTransferFailure(error, place: place, subject: place))
                    } else if isComplete {
                        ended.set(true)
                        continuation.resume(throwing: DatabaseError.connection(message: "\(place) closed the connection."))
                    } else {
                        continuation.resume(returning: [])
                    }
                }
            }
            if !chunk.isEmpty { return chunk }
        }
    }

    /// Cancels without a TLS close_notify, as the other clients' connections do.
    func close() {
        ended.set(true)
        connection.forceCancel()
    }
}

/// A stream through the session's SSH tunnel: once the tunnel has ended, its failures say so.
final class RedisClientTunneledStream: RedisClientStream {
    private let inner: any RedisClientStream
    private let tunnel: SSHTunnel

    /// Wraps a stream that goes through `tunnel`.
    init(_ inner: any RedisClientStream, tunnel: SSHTunnel) {
        self.inner = inner
        self.tunnel = tunnel
    }

    var tlsVersion: String? { inner.tlsVersion }

    var hasEnded: Bool { inner.hasEnded }

    func send(_ bytes: [UInt8]) async throws {
        do {
            try await inner.send(bytes)
        } catch {
            throw await tunnel.endedError() ?? error
        }
    }

    func receive() async throws -> [UInt8] {
        do {
            return try await inner.receive()
        } catch {
            throw await tunnel.endedError() ?? error
        }
    }

    func close() {
        inner.close()
    }
}

/// Opens a session's streams: directly, through its proxy, or through its SSH tunnel (the proxy then carries the SSH
/// connection instead), with a forward of its own for each server.
struct RedisClientStreamOpener: Sendable {
    /// The proxy connections go through, when there's no tunnel.
    var proxy: ProxyOptions?
    /// The session's SSH tunnel, if any.
    var tunnel: SSHTunnel?
    /// Nil for connections without TLS.
    var tls: TLSOptions?
    var tlsServerName: String?
    /// Wraps every stream opened, in tests: to watch what the network says, or to make it refuse a write.
    var wrap: (@Sendable (any RedisClientStream) -> any RedisClientStream)?

    /// A stream to `host` and `port`, connected within `timeout`.
    func open(host: String, port: Int, timeout: Duration?) async throws -> any RedisClientStream {
        let stream = try await openStream(host: host, port: port, timeout: timeout)
        return wrap?(stream) ?? stream
    }

    private func openStream(host: String, port: Int, timeout: Duration?) async throws -> any RedisClientStream {
        let options = RedisClientStreamOptions(connectTimeout: timeout, tls: tls, tlsServerName: tlsServerName, proxy: tunnel == nil ? proxy : nil)
        guard let tunnel else {
            return try await RedisClientNetworkStream.open(host: host, port: port, options: options)
        }
        // HostAddress's own default port is MongoDB's, so the port is always given.
        let stream = try await tunnel.forward(to: HostAddress(host: host, port: port), within: timeout) { forward in
            var forwarded = options
            forwarded.localForward = forward
            return try await RedisClientNetworkStream.open(host: host, port: port, options: forwarded)
        }
        return RedisClientTunneledStream(stream, tunnel: tunnel)
    }
}
