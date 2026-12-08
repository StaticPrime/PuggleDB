import Foundation
import Network

/// The bytes one DAX connection runs over. Throws `DatabaseError` naming the node, or `CancellationError`.
protocol DAXByteStream: AnyObject, Sendable {
    /// Sends `bytes`, returning once the network has taken them.
    func send(_ bytes: [UInt8]) async throws
    /// The next bytes received, at least one. Throws when the stream failed or the node closed it.
    func receive() async throws -> [UInt8]
    /// Closes at once; sends and receives in flight fail. Safe to call more than once, from any thread.
    func close()
    /// Whether the connection has ended, as soon as the network says so.
    var hasEnded: Bool { get }
}

/// How to open one stream to a node.
struct DAXStreamOptions: Sendable {
    var connectTimeout: Duration?
    /// Nil for a cluster without encryption in transit.
    var tls: TLSOptions?
    /// The name TLS sends (SNI) and checks the node's certificate against: the cluster endpoint's host name, since
    /// nodes are reached by their addresses.
    var tlsServerName: String?
    /// A proxy to connect through, or nil to connect directly.
    var proxy: ProxyOptions?
    /// Set for connections through an SSH tunnel.
    var localForward: LocalForward?
}

/// TCP to a DAX node through Network.framework (honoring the Mac's VPN and DNS settings), directly, through a proxy,
/// or to an SSH tunnel's local port, with TLS from the first byte for an encrypted cluster.
///
/// TCP_NODELAY is on, since every request waits for its reply, and keepalive probes start after two idle minutes so a
/// NAT doesn't silently drop a pooled connection. TLS sends the cluster endpoint's host name (SNI) and checks the
/// certificate against it, through a tunnel too.
final class DAXNetworkStream: DAXByteStream {
    /// The most bytes taken from the network at once.
    static let receiveChunk = 256 * 1024

    /// "10.0.1.15:8111", for errors.
    let place: String
    private let connection: NWConnection
    private let ended = LockedValue(false)
    private let sends: ConnectionSends

    private init(connection: NWConnection, place: String) {
        self.connection = connection
        self.place = place
        let ended = ended
        let sends = ConnectionSends { error in
            ended.set(true)
            return NetworkTransport.describeTransferFailure(error, place: place, subject: place)
        }
        self.sends = sends
        @Sendable func changed(_ state: NWConnection.State) {
            switch state {
            case .failed, .cancelled: ended.set(true)
            default: break
            }
            sends.connectionChanged(state)
        }
        connection.stateUpdateHandler = { changed($0) }
        changed(connection.state)
    }

    var hasEnded: Bool { ended.value }

    deinit {
        connection.forceCancel()
    }

    /// Connects (TCP, then TLS) within the options' timeout. Throws `LocalPortInUse` when a tunnel's source port was
    /// taken, `CancellationError` when the task is cancelled, and `DatabaseError` otherwise.
    static func open(host: String, port: Int, options: DAXStreamOptions) async throws -> DAXNetworkStream {
        try Task.checkCancellation()
        let place = HostAddress(host: host, port: port).displayString
        guard (1...65_535).contains(port), let endpointPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw DatabaseError.configuration(message: "\(port) isn’t a valid port for \(host). Use a number from 1 to 65535.")
        }
        let queue = DispatchQueue(label: "PuggleDB.dax")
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
            let tlsOptions = NetworkTransport.makeTLSOptions(tls, host: serverName, queue: queue, trustFailure: trustFailure, checked: certificateChecked)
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
                throw await NetworkTransport.describeOpenFailure(timeout: limit, place: place, target: HostAddress(host: host, port: port),
                                                                trustFailure: trustFailure, proxy: options.proxy)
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
        return DAXNetworkStream(connection: connection, place: place)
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

    func close() {
        ended.set(true)
        connection.forceCancel()
    }
}

/// A stream through the session's SSH tunnel: once the tunnel has ended, its failures say so.
final class DAXTunneledStream: DAXByteStream {
    private let inner: any DAXByteStream
    private let tunnel: SSHTunnel

    init(_ inner: any DAXByteStream, tunnel: SSHTunnel) {
        self.inner = inner
        self.tunnel = tunnel
    }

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

/// Opens streams to a cluster's nodes: directly, through the profile's proxy, or through its SSH tunnel with a
/// `direct-tcpip` channel of its own for each connection (the proxy then carries the SSH connection instead); with TLS
/// inside, naming the cluster endpoint's host.
struct DAXStreamOpener: Sendable {
    var proxy: ProxyOptions?
    var tunnel: SSHTunnel?
    var tls: TLSOptions?
    var tlsServerName: String?
    /// Opens every stream in place of the network, in tests.
    var replacement: (@Sendable (_ host: String, _ port: Int) async throws -> any DAXByteStream)?

    func open(host: String, port: Int, timeout: Duration?) async throws -> any DAXByteStream {
        if let replacement { return try await replacement(host, port) }
        let options = DAXStreamOptions(connectTimeout: timeout, tls: tls, tlsServerName: tlsServerName, proxy: tunnel == nil ? proxy : nil)
        guard let tunnel else {
            return try await DAXNetworkStream.open(host: host, port: port, options: options)
        }
        let stream = try await tunnel.forward(to: HostAddress(host: host, port: port), within: timeout) { forward in
            var forwarded = options
            forwarded.localForward = forward
            return try await DAXNetworkStream.open(host: host, port: port, options: forwarded)
        }
        return DAXTunneledStream(stream, tunnel: tunnel)
    }
}
