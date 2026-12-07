import Foundation
import Network
import Security
import os

/// The bytes one PostgreSQL connection runs over. Throws `DatabaseError` naming the server, or `CancellationError`.
protocol PGByteStream: AnyObject, Sendable {
    /// Sends `bytes`, returning once the network has taken them.
    func send(_ bytes: [UInt8]) async throws
    /// The next bytes received, at least one. Throws when the stream failed or the server closed it.
    func receive() async throws -> [UInt8]
    /// Closes at once; sends and receives in flight fail. Safe to call more than once, from any thread.
    func close()
    /// "TLS 1.3", or nil without TLS.
    var tlsVersion: String? { get }
    /// The server's certificate (DER) when the stream uses TLS, for channel binding.
    var serverCertificate: [UInt8]? { get }
}

/// How to open one stream.
struct PGStreamOptions: Sendable {
    var connectTimeout: Duration?
    /// Nil for a plain connection that never asks for TLS.
    var tls: PGTLSRequest?
    var proxy: ProxyOptions?
    /// Set for connections through an SSH tunnel, as for MongoDB's (`TransportOptions.localForward`).
    var localForward: LocalForward?
    /// The name TLS sends and checks when the connection goes somewhere else than the name says (a test's host map);
    /// nil for the host connected to.
    var tlsHost: String?
    /// "db.example.com:5432" for errors, when the connection goes somewhere else than the name says; nil for the host
    /// and port connected to.
    var place: String?
    /// Seconds a connection is idle before TCP keepalives start, 0 for none; nil for `NetworkTransport`'s.
    var keepaliveIdleSeconds: Int?
    /// What errors call the server.
    var serverName = "a PostgreSQL server"
}

/// Asking a server for TLS on a new connection.
struct PGTLSRequest: Sendable {
    /// Fails when the server answers that it doesn't do TLS, instead of going on without it.
    var isRequired: Bool
    var options: TLSOptions
    /// TLS from the first byte, with ALPN `postgresql`, instead of an SSLRequest (`sslnegotiation=direct`, PostgreSQL 17
    /// and later). Always required.
    var isDirect = false
    /// The sign-in needs TLS (an AWS IAM token, a client certificate), so a server without it isn't answered with an
    /// SSL mode that goes on without.
    var signInNeedsTLS = false
    /// The protocols TLS offers (ALPN); none for servers whose own clients offer none.
    var applicationProtocols = ["postgresql"]
}

/// The server's TLS handshake failed after it agreed to TLS: what `prefer` retries without TLS.
struct PGTLSHandshakeFailure: Error {
    var error: DatabaseError
}

/// The server answered the SSLRequest with an error instead of `S` or `N`.
struct PGNegotiationError: Error {
    var notice: PGNotice
}

/// TCP to a PostgreSQL server through Network.framework (honoring the Mac's VPN and DNS settings), directly, through a
/// proxy, or to an SSH tunnel's local port. TLS goes on top in one of two ways:
///
/// - After an SSLRequest, which the server answers with one byte. A framer below everything else sends it and reads
///   the answer; for `S` it adds TLS above itself (`prependApplicationProtocol`, Network.framework's way to start TLS
///   after a plain exchange), then passes bytes through. For `N` it passes bytes through unencrypted, or fails the
///   connection when TLS is required.
/// - Directly, with ALPN `postgresql` (PostgreSQL 17's `sslnegotiation=direct`).
///
/// TLS sends and checks the server's own host name, through a tunnel too.
final class PGNetworkStream: PGByteStream {
    static let receiveChunk = 256 * 1024

    let tlsVersion: String?
    let serverCertificate: [UInt8]?
    /// "db.example.com:5432", for errors.
    let place: String
    private let connection: NWConnection
    private let sends: ConnectionSends

    private init(connection: NWConnection, place: String, tlsVersion: String?, serverCertificate: [UInt8]?) {
        self.connection = connection
        self.place = place
        self.tlsVersion = tlsVersion
        self.serverCertificate = serverCertificate
        let sends = ConnectionSends { NetworkTransport.describeTransferFailure($0, place: place, subject: place) }
        self.sends = sends
        connection.stateUpdateHandler = { sends.connectionChanged($0) }
        sends.connectionChanged(connection.state)
    }

    deinit {
        connection.forceCancel()
    }

    /// Connects (TCP, the SSLRequest, then TLS) within the options' timeout. Throws `PGTLSHandshakeFailure` when the
    /// server agreed to TLS but the handshake failed, `PGNegotiationError` when it answered the SSLRequest with an
    /// error, `LocalPortInUse` when a tunnel's source port was taken, and `DatabaseError` otherwise.
    static func open(host: String, port: Int, options: PGStreamOptions) async throws -> PGNetworkStream {
        try Task.checkCancellation()
        let address = HostAddress(host: host, port: port)
        let place = options.place ?? address.displayString
        guard (1...65_535).contains(port), let endpointPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw DatabaseError.configuration(message: "\(port) isn’t a valid port for \(host). Use a number from 1 to 65535.")
        }
        let queue = DispatchQueue(label: "PuggleDB.postgres")
        let trustFailure = TrustFailure()
        let certificateChecked = LockedValue(false)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = options.keepaliveIdleSeconds != 0
        tcp.keepaliveIdle = options.keepaliveIdleSeconds.map { max($0, 1) } ?? NetworkTransport.keepaliveIdleSeconds
        tcp.keepaliveInterval = 10
        tcp.keepaliveCount = 6
        if let timeout = options.connectTimeout {
            tcp.connectionTimeout = max(1, Int(timeout.inSeconds.rounded(.up)))
        }
        var negotiation: PGTLSNegotiation?
        let parameters: NWParameters
        if let tls = options.tls {
            let tlsOptions = NetworkTransport.makeTLSOptions(
                tls.options, host: options.tlsHost ?? host, queue: queue, trustFailure: trustFailure, checked: certificateChecked,
                applicationProtocols: tls.applicationProtocols, wording: .postgreSQL
            )
            if tls.isDirect {
                parameters = NWParameters(tls: tlsOptions, tcp: tcp)
            } else {
                parameters = NWParameters(tls: nil, tcp: tcp)
                let state = PGTLSNegotiation(tlsOptions: tlsOptions, isRequired: tls.isRequired)
                let framer = NWProtocolFramer.Options(definition: PGSSLRequestFramer.definition)
                framer[PGSSLRequestFramer.negotiationKey] = state
                parameters.defaultProtocolStack.applicationProtocols.insert(framer, at: 0)
                negotiation = state
            }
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
            if let negotiation, let answer = negotiation.answer {
                if let failure = Self.failure(after: answer, isRequired: negotiation.isRequired, signInNeedsTLS: options.tls?.signInNeedsTLS == true,
                                              place: place, server: options.serverName) {
                    throw failure
                }
                if case .accepted = answer, case .network(let failure) = error, trustFailure.message == nil, case .tls = failure {
                    throw PGTLSHandshakeFailure(error: NetworkTransport.describeOpenFailure(
                        failure, place: place, host: host, trustFailure: trustFailure, proxy: options.proxy
                    ))
                }
            }
            switch error {
            case .cancelled:
                throw CancellationError()
            case .timedOut(let limit):
                throw await NetworkTransport.describeOpenFailure(timeout: limit, place: place, target: HostAddress(host: host, port: port), trustFailure: trustFailure,
                                                                proxy: options.proxy)
            case .network(.posix(.EADDRINUSE)) where options.localForward != nil:
                throw LocalPortInUse()
            case .network(let failure):
                let described = NetworkTransport.describeOpenFailure(failure, place: place, host: host, trustFailure: trustFailure, proxy: options.proxy)
                if case .tls = failure, options.tls?.isDirect == true, trustFailure.message == nil {
                    throw PGTLSHandshakeFailure(error: described)
                }
                throw described
            }
        }
        if let refusal = NetworkTransport.uncheckedCertificateRefusal(options.tls?.options, wasChecked: certificateChecked.value, place: place) {
            connection.forceCancel()
            throw refusal
        }
        var version: String?
        var certificate: [UInt8]?
        if let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata {
            let security = metadata.securityProtocolMetadata
            switch sec_protocol_metadata_get_negotiated_tls_protocol_version(security) {
            case .TLSv13: version = "TLS 1.3"
            case .TLSv12: version = "TLS 1.2"
            default: version = "TLS"
            }
            _ = sec_protocol_metadata_access_peer_certificate_chain(security) { peer in
                guard certificate == nil else { return }
                let reference = sec_certificate_copy_ref(peer).takeRetainedValue()
                certificate = [UInt8](SecCertificateCopyData(reference) as Data)
            }
        }
        return PGNetworkStream(connection: connection, place: place, tlsVersion: version, serverCertificate: certificate)
    }

    /// What a connect that failed once the server had answered the SSLRequest is told by that answer, or nil when the
    /// failure’s own sentence says what happened: the server went on to TLS, or said it has none to a connection that
    /// may go on without it (which then timed out or was dropped, not refused). A sign-in that needs TLS isn't sent to
    /// an SSL mode that goes on without it.
    static func failure(after answer: PGTLSNegotiation.Answer, isRequired: Bool, signInNeedsTLS: Bool = false, place: String,
                        server: String = "a PostgreSQL server") -> (any Error)? {
        switch answer {
        case .refused:
            guard isRequired else { return nil }
            if signInNeedsTLS {
                return DatabaseError.configuration(
                    message: "\(place) doesn’t take TLS connections, and the sign-in method needs one. Turn TLS on in the server’s settings (ssl = on)."
                )
            }
            return DatabaseError.configuration(
                message: "\(place) doesn’t take TLS connections, and the SSL mode needs one. Turn TLS on in the server’s settings (ssl = on), or choose the SSL mode prefer or disable."
            )
        case .error(let notice):
            return PGNegotiationError(notice: notice)
        case .unexpected:
            return DatabaseError.connection(message: "\(place) didn’t answer like \(server). Check the host and port.")
        case .dataBeforeHandshake:
            return DatabaseError.connection(
                message: "\(place) sent data before the TLS handshake, which \(server) never does, so PuggleDB closed the connection."
            )
        case .accepted:
            return nil
        }
    }

    func send(_ bytes: [UInt8]) async throws {
        try await sends.send(Data(bytes), on: connection)
    }

    func receive() async throws -> [UInt8] {
        let place = place
        while true {
            let chunk: [UInt8] = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: Self.receiveChunk) { data, _, isComplete, error in
                    if let data, !data.isEmpty {
                        continuation.resume(returning: [UInt8](data))
                    } else if let error {
                        continuation.resume(throwing: NetworkTransport.describeTransferFailure(error, place: place, subject: place))
                    } else if isComplete {
                        continuation.resume(throwing: DatabaseError.connection(message: "\(place) closed the connection."))
                    } else {
                        continuation.resume(returning: [])
                    }
                }
            }
            if !chunk.isEmpty { return chunk }
        }
    }

    /// Cancels without a TLS close_notify, as MongoDB's connections do.
    func close() {
        connection.forceCancel()
    }
}

/// What the server answered to an SSLRequest, shared by the framer and the code that opened the connection.
///
/// `@unchecked Sendable`: the TLS options are only read by the framer, on the connection's queue; the answer is behind a
/// lock.
final class PGTLSNegotiation: @unchecked Sendable {
    enum Answer: Sendable {
        /// `S`: TLS follows.
        case accepted
        /// `N`: the server doesn't do TLS.
        case refused
        /// An ErrorResponse instead of an answer.
        case error(PGNotice)
        /// Something other than a PostgreSQL server's answer.
        case unexpected(UInt8)
        /// More bytes right after `S`, before the TLS handshake: never sent by a real server, and a sign that someone
        /// in between is trying to slip unencrypted data in.
        case dataBeforeHandshake
    }

    let tlsOptions: NWProtocolTLS.Options
    let isRequired: Bool
    private let recorded = OSAllocatedUnfairLock<Answer?>(initialState: nil)

    init(tlsOptions: NWProtocolTLS.Options, isRequired: Bool) {
        self.tlsOptions = tlsOptions
        self.isRequired = isRequired
    }

    var answer: Answer? { recorded.withLock { $0 } }

    func record(_ answer: Answer) {
        recorded.withLock { $0 = $0 ?? answer }
    }
}

/// Sends the SSLRequest when the connection starts and reads the server's one-byte answer, below every other
/// protocol; afterwards it passes bytes through untouched.
final class PGSSLRequestFramer: NWProtocolFramerImplementation {
    static let label = "PostgreSQL SSLRequest"
    static let definition = NWProtocolFramer.Definition(implementation: PGSSLRequestFramer.self)
    static let negotiationKey = "PuggleDB.negotiation"

    private var negotiation: PGTLSNegotiation?
    private var isSettled = false

    required init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        negotiation = framer.options[Self.negotiationKey] as? PGTLSNegotiation
        framer.writeOutput(data: Data(PGFrontend.sslRequest))
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        guard !isSettled, let negotiation else { return 0 }
        var peeked: [UInt8] = []
        _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 5) { buffer, _ in
            if let buffer { peeked = Array(buffer) }
            return 0
        }
        guard let answer = peeked.first else { return 1 }
        switch answer {
        case UInt8(ascii: "S"):
            guard peeked.count == 1 else {
                return fail(framer, .dataBeforeHandshake)
            }
            _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 1) { _, _ in 1 }
            negotiation.record(.accepted)
            do {
                try framer.prependApplicationProtocol(options: negotiation.tlsOptions)
            } catch {
                return fail(framer, .unexpected(answer))
            }
            settle(framer)
        case UInt8(ascii: "N"):
            _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 1) { _, _ in 1 }
            negotiation.record(.refused)
            if negotiation.isRequired {
                isSettled = true
                framer.markFailed(error: .posix(.EPROTONOSUPPORT))
                return 0
            }
            // Bytes the framer holds don't pass through by themselves: anything after the answer is handed on.
            var pending = Data()
            _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 1 << 16) { buffer, _ in
                guard let buffer else { return 0 }
                pending = Data(buffer)
                return buffer.count
            }
            if !pending.isEmpty {
                framer.deliverInput(data: pending, message: NWProtocolFramer.Message(instance: framer), isComplete: false)
            }
            settle(framer)
        case UInt8(ascii: "E"):
            // An ErrorResponse: its length, then the whole message.
            guard peeked.count == 5 else { return 5 }
            let length = Int(UInt32(peeked[1]) << 24 | UInt32(peeked[2]) << 16 | UInt32(peeked[3]) << 8 | UInt32(peeked[4]))
            guard (4...65_536).contains(length) else { return fail(framer, .unexpected(answer)) }
            var message: [UInt8] = []
            let complete = framer.parseInput(minimumIncompleteLength: 1 + length, maximumLength: 1 + length) { buffer, _ in
                guard let buffer, buffer.count == 1 + length else { return 0 }
                message = Array(buffer)
                return 1 + length
            }
            guard complete, message.count == 1 + length else { return 1 + length }
            let notice = message.withUnsafeBufferPointer { pointer in
                var reader = PGReader(UnsafeBufferPointer(rebasing: pointer[5...]))
                return try? PGMessageDecoder.notice(&reader)
            }
            guard let notice else { return fail(framer, .unexpected(answer)) }
            return fail(framer, .error(notice))
        default:
            return fail(framer, .unexpected(answer))
        }
        return 0
    }

    private func settle(_ framer: NWProtocolFramer.Instance) {
        isSettled = true
        framer.passThroughInput()
        framer.passThroughOutput()
        framer.markReady()
    }

    private func fail(_ framer: NWProtocolFramer.Instance, _ answer: PGTLSNegotiation.Answer) -> Int {
        isSettled = true
        negotiation?.record(answer)
        framer.markFailed(error: .posix(.EPROTO))
        return 0
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        try? framer.writeOutputNoCopy(length: messageLength)
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}

    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }

    func cleanup(framer: NWProtocolFramer.Instance) {}
}

/// A stream through the session's SSH tunnel: once the tunnel has ended, its failures say so.
final class PGTunneledStream: PGByteStream {
    private let inner: any PGByteStream
    private let tunnel: SSHTunnel

    init(_ inner: any PGByteStream, tunnel: SSHTunnel) {
        self.inner = inner
        self.tunnel = tunnel
    }

    var tlsVersion: String? { inner.tlsVersion }
    var serverCertificate: [UInt8]? { inner.serverCertificate }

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
/// connection instead).
struct PGStreamOpener: Sendable {
    var proxy: ProxyOptions?
    var tunnel: SSHTunnel?

    func open(_ host: PostgresHost, tls: PGTLSRequest?, timeout: Duration?) async throws -> any PGByteStream {
        guard let tunnel else {
            return try await PGNetworkStream.open(host: host.host, port: host.port, options: PGStreamOptions(connectTimeout: timeout, tls: tls, proxy: proxy))
        }
        let options = PGStreamOptions(connectTimeout: timeout, tls: tls, proxy: nil)
        let address = HostAddress(host: host.host, port: host.port)
        let stream = try await tunnel.forward(to: address, within: timeout) { forward in
            var forwarded = options
            forwarded.localForward = forward
            return try await PGNetworkStream.open(host: host.host, port: host.port, options: forwarded)
        }
        return PGTunneledStream(stream, tunnel: tunnel)
    }
}
