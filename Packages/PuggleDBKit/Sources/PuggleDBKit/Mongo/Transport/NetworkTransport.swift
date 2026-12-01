import Foundation
import Network
import Security
import os

/// Opens TCP connections (with TLS when the options say so) through Network.framework, which
/// honors the Mac's VPN, proxy and per-domain DNS settings.
public struct NetworkTransportFactory: MongoTransportFactory {
    public init() {}

    public func connect(to address: HostAddress, options: TransportOptions) async throws -> any MongoTransport {
        try await NetworkTransport.open(address, options: options)
    }
}

/// One `NWConnection` to a server. TCP_NODELAY is on, because every request waits for its reply,
/// and TCP keepalive starts probing after 120 s idle, so a NAT or load balancer doesn't silently
/// drop an idle pooled connection.
final class NetworkTransport: MongoTransport {
    /// Seconds a connection sits idle before TCP sends its first keepalive probe.
    static let keepaliveIdleSeconds = 120

    let tlsVersion: String?
    private let connection: NWConnection
    private let address: HostAddress

    private init(connection: NWConnection, address: HostAddress, tlsVersion: String?) {
        self.connection = connection
        self.address = address
        self.tlsVersion = tlsVersion
    }

    deinit {
        connection.forceCancel()
    }

    // MARK: Opening

    /// Connects (TCP, then TLS when it's on) within the options' connect timeout, through the options' proxy when
    /// there is one. Cancelling the task stops the attempt at once.
    static func open(_ address: HostAddress, options: TransportOptions) async throws -> NetworkTransport {
        try Task.checkCancellation()
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: address.effectivePort)), address.effectivePort > 0 else {
            throw DatabaseError.configuration(message: "\(address.effectivePort) isn’t a valid port for \(address.host).")
        }
        let queue = DispatchQueue(label: "PuggleDB.connection")
        let trustFailure = TrustFailure()
        let parameters = makeParameters(for: address, options: options, queue: queue, trustFailure: trustFailure)
        let connection: NWConnection
        if let forward = options.localForward, let listenerPort = NWEndpoint.Port(rawValue: forward.listenerPort),
           let sourcePort = NWEndpoint.Port(rawValue: forward.sourcePort) {
            // Through an SSH tunnel: TCP goes to the tunnel's port on this Mac, from the port it expects. TLS above
            // still names and checks `address`, set up by makeParameters.
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: sourcePort)
            connection = NWConnection(host: .ipv4(.loopback), port: listenerPort, using: parameters)
        } else {
            options.proxy?.apply(to: parameters)
            connection = NWConnection(host: NWEndpoint.Host(address.host), port: port, using: parameters)
        }
        do {
            try await start(connection, queue: queue, timeout: options.connectTimeout)
        } catch {
            switch error {
            case .cancelled:
                throw CancellationError()
            case .timedOut(let limit):
                throw describeOpenFailure(timeout: limit, place: address.displayString, trustFailure: trustFailure, proxy: options.proxy)
            case .network(.posix(.EADDRINUSE)) where options.localForward != nil:
                throw LocalPortInUse()
            case .network(let failure):
                throw describeOpenFailure(failure, place: address.displayString, host: address.host, trustFailure: trustFailure, proxy: options.proxy)
            }
        }
        let version = options.tls == nil ? nil : negotiatedTLSVersion(connection)
        return NetworkTransport(connection: connection, address: address, tlsVersion: version)
    }

    /// Starts `connection` and waits until it's ready, within `timeout`. Cancelling the task stops the attempt at
    /// once. On failure the connection is cancelled.
    static func start(_ connection: NWConnection, queue: DispatchQueue, timeout: Duration?) async throws(OpenFailure) {
        let opening = Opening()
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    opening.wait(continuation)
                    connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready: opening.finish(.success(()))
                        // `waiting` means the attempt failed and Network.framework would retry when the
                        // network changes; the person should hear why now instead.
                        case .waiting(let error), .failed(let error): opening.finish(.failure(.network(error)))
                        case .cancelled: opening.finish(.failure(.cancelled))
                        default: break
                        }
                    }
                    if let timeout {
                        queue.asyncAfter(deadline: .now() + timeout.inSeconds) {
                            opening.finish(.failure(.timedOut(timeout)))
                        }
                    }
                    connection.start(queue: queue)
                }
            } onCancel: {
                opening.finish(.failure(.cancelled))
                connection.forceCancel()
            }
        } catch {
            connection.forceCancel()
            if Task.isCancelled { throw .cancelled }
            throw (error as? OpenFailure) ?? .cancelled
        }
    }

    private static func makeParameters(for address: HostAddress, options: TransportOptions, queue: DispatchQueue, trustFailure: TrustFailure) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = keepaliveIdleSeconds
        tcp.keepaliveInterval = 10
        tcp.keepaliveCount = 6
        if let timeout = options.connectTimeout {
            tcp.connectionTimeout = max(1, Int(timeout.inSeconds.rounded(.up)))
        }
        guard let tlsOptions = options.tls else { return NWParameters(tls: nil, tcp: tcp) }
        return NWParameters(tls: makeTLSOptions(tlsOptions, host: address.host, queue: queue, trustFailure: trustFailure), tcp: tcp)
    }

    /// TLS 1.2 or later, SNI for host names (never for IP addresses), the profile's client
    /// certificate, and a certificate check that follows the profile: its CA certificate as the only
    /// trusted authority, the host name check unless invalid host names are allowed, or no check at
    /// all when invalid certificates are allowed. `applicationProtocols` are offered with ALPN, and
    /// `wording` picks the advice a refused certificate's sentence gives.
    static func makeTLSOptions(
        _ tls: TLSOptions,
        host: String,
        queue: DispatchQueue,
        trustFailure: TrustFailure,
        applicationProtocols: [String] = [],
        wording: TrustFailure.Wording = .mongoDB
    ) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let security = options.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        if !isIPAddress(host) {
            sec_protocol_options_set_tls_server_name(security, host)
        }
        for name in applicationProtocols {
            sec_protocol_options_add_tls_application_protocol(security, name)
        }
        if let identity = tls.clientIdentity, let secIdentity = sec_identity_create(identity.identity) {
            sec_protocol_options_set_local_identity(security, secIdentity)
        }
        let anchors = tls.trustedCertificates
        let allowsInvalidCertificates = tls.allowsInvalidCertificates
        let allowsInvalidHostnames = tls.allowsInvalidHostnames
        sec_protocol_options_set_verify_block(security, { _, trustReference, complete in
            guard !allowsInvalidCertificates else {
                complete(true)
                return
            }
            let trust = sec_trust_copy_ref(trustReference).takeRetainedValue()
            SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, allowsInvalidHostnames ? nil : host as CFString))
            if let anchors {
                SecTrustSetAnchorCertificates(trust, anchors.certificates as CFArray)
                SecTrustSetAnchorCertificatesOnly(trust, true)
            }
            let status = SecTrustEvaluateAsyncWithError(trust, queue) { _, trusted, error in
                if !trusted {
                    trustFailure.record(TrustFailure.message(for: error, host: host, hasCustomCA: anchors != nil, wording: wording))
                }
                complete(trusted)
            }
            if status != errSecSuccess {
                trustFailure.record("The server’s certificate couldn’t be checked (\(status)).")
                complete(false)
            }
        }, queue)
        return options
    }

    static func isIPAddress(_ host: String) -> Bool {
        IPv4Address(host) != nil || IPv6Address(host) != nil
    }

    static func negotiatedTLSVersion(_ connection: NWConnection) -> String? {
        guard let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return nil }
        switch sec_protocol_metadata_get_negotiated_tls_protocol_version(metadata.securityProtocolMetadata) {
        case .TLSv13: return "TLS 1.3"
        case .TLSv12: return "TLS 1.2"
        default: return "TLS"
        }
    }

    // MARK: Messages

    func send(_ message: [UInt8]) async throws {
        let address = address
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: Data(message), completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: Self.describeTransferFailure(error, address: address))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    func receive(maxSize: Int) async throws -> [UInt8] {
        var message: [UInt8] = []
        try await read(exactly: 4, into: &message)
        let length = Int(Int32(bitPattern: UInt32(message[0]) | UInt32(message[1]) << 8 | UInt32(message[2]) << 16 | UInt32(message[3]) << 24))
        guard length >= OpMsg.headerSize, length <= maxSize else {
            close()
            throw DatabaseError.connection(
                message: "\(address.displayString) sent a message of \(length) bytes, which isn’t a valid MongoDB reply, so the connection was closed."
            )
        }
        message.reserveCapacity(length)
        try await read(exactly: length - 4, into: &message)
        return message
    }

    private func read(exactly count: Int, into buffer: inout [UInt8]) async throws {
        var remaining = count
        let address = address
        while remaining > 0 {
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { data, _, isComplete, error in
                    if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else if let error {
                        continuation.resume(throwing: Self.describeTransferFailure(error, address: address))
                    } else if isComplete {
                        continuation.resume(throwing: DatabaseError.connection(message: "\(address.displayString) closed the connection."))
                    } else {
                        continuation.resume(returning: Data())
                    }
                }
            }
            buffer.append(contentsOf: chunk)
            remaining -= chunk.count
        }
    }

    /// Cancels without a TLS close_notify: a server that sees unread close_notify bytes treats the
    /// client as still there and keeps running its operation.
    func close() {
        connection.forceCancel()
    }

    // MARK: Errors

    /// A connect that ran out of time, as a sentence naming the server (`place`).
    static func describeOpenFailure(timeout: Duration, place: String, trustFailure: TrustFailure, proxy: ProxyOptions?) -> DatabaseError {
        if let trustMessage = trustFailure.message { return .configuration(message: trustMessage) }
        let through = proxy.map { " through \($0.displayName)" } ?? ""
        return .connection(message: "Couldn’t reach \(place)\(through) within \(timeout.wholeSecondsText): the server didn’t answer.")
    }

    /// A failed connect, as a sentence naming the server (`place`, with `host` for DNS failures) and the proxy.
    static func describeOpenFailure(_ error: NWError, place: String, host: String, trustFailure: TrustFailure, proxy: ProxyOptions?) -> DatabaseError {
        if let trustMessage = trustFailure.message {
            return .configuration(message: trustMessage)
        }
        if let proxy, let message = describeProxyFailure(error, place: place, proxy: proxy) {
            return .connection(message: message)
        }
        switch error {
        case .posix(let code):
            return .connection(message: "Couldn’t reach \(place): \(posixReason(code)).")
        case .dns(let code):
            if code == -65554 || code == -65538 { // kDNSServiceErr_NoSuchRecord, kDNSServiceErr_NoSuchName
                return .connection(message: "Couldn’t find \(host): DNS has no address for it.")
            }
            return .connection(message: "Couldn’t look up \(host) (DNS error \(code)).")
        case .tls(let status):
            return .connection(message: "The secure connection to \(place) failed: \(tlsReason(status)).")
        default:
            return .connection(message: "Couldn’t reach \(place): \(error.localizedDescription)")
        }
    }

    /// What Network.framework's proxy support reports: the proxy refusing the credentials, being out of reach, or
    /// failing to connect onward (which it reports the same way as a refused request).
    private static func describeProxyFailure(_ error: NWError, place: String, proxy: ProxyOptions) -> String? {
        switch error {
        case .posix(.EAUTH):
            return "Couldn’t reach \(place): \(proxy.displayName) refused the user name or password."
        case .posix(let code) where [.ECONNREFUSED, .EHOSTUNREACH, .ENETUNREACH, .EHOSTDOWN, .ETIMEDOUT].contains(code):
            return "Couldn’t reach \(proxy.displayName): \(posixReason(code))."
        case .posix(.EINVAL), .posix(.ENOTCONN), .posix(.ECONNRESET):
            let credentials = proxy.username.isEmpty ? " It may need a user name and password." : " Check the proxy’s user name and password too."
            return "Couldn’t reach \(place) through \(proxy.displayName): the proxy couldn’t connect to it or turned the request down.\(credentials)"
        case .dns(let code):
            if code == -65554 || code == -65538 { return "Couldn’t find the proxy \(proxy.host): DNS has no address for it." }
            return "Couldn’t look up the proxy \(proxy.host) (DNS error \(code))."
        default:
            return nil
        }
    }

    /// A failed send or receive on an open connection.
    static func describeTransferFailure(_ error: NWError, address: HostAddress) -> DatabaseError {
        describeTransferFailure(error, place: address.displayString, subject: address.displayString)
    }

    /// A failed send or receive on an open connection to `place` ("the SSH server bastion.example.com:22"), with
    /// `subject` as the place starts a sentence ("The SSH server …").
    static func describeTransferFailure(_ error: NWError, place: String, subject: String) -> DatabaseError {
        switch error {
        case .posix(.ECANCELED):
            return .connection(message: "The connection to \(place) was closed.")
        case .posix(.ECONNRESET), .posix(.EPIPE):
            return .connection(message: "\(subject) closed the connection.")
        case .posix(let code):
            return .connection(message: "The connection to \(place) failed: \(posixReason(code)).")
        case .tls(let status):
            return .connection(message: "The secure connection to \(place) failed: \(tlsReason(status)).")
        default:
            return .connection(message: "The connection to \(place) failed: \(error.localizedDescription)")
        }
    }

    private static func posixReason(_ code: POSIXErrorCode) -> String {
        switch code {
        case .ECONNREFUSED: "connection refused"
        case .ETIMEDOUT: "the connection timed out"
        case .EHOSTUNREACH: "no route to the host"
        case .ENETUNREACH: "the network is unreachable"
        case .ENETDOWN: "the network is down"
        case .ECONNRESET: "the server reset the connection"
        case .EHOSTDOWN: "the host is down"
        default: String(cString: strerror(code.rawValue)).lowercased()
        }
    }

    private static func tlsReason(_ status: OSStatus) -> String {
        switch status {
        case errSSLPeerHandshakeFail, errSSLPeerBadCert, errSSLPeerCertUnknown, errSSLPeerAccessDenied, errSSLPeerUnsupportedCert:
            "the server refused the TLS handshake. It may require a client certificate, or one it trusts"
        case errSSLProtocol, errSSLRecordOverflow:
            "the server doesn’t seem to speak TLS. Check whether TLS should be off"
        case errSSLClosedAbort, errSSLClosedNoNotify:
            "the server closed the connection during the TLS handshake"
        case errSSLPeerProtocolVersion, errSSLBadConfiguration:
            "the server and the Mac share no TLS version (PuggleDB needs TLS 1.2 or later)"
        default:
            (SecCopyErrorMessageString(status, nil) as String?).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) } ?? "error \(status)"
        }
    }
}

/// Why a connect didn't become ready.
enum OpenFailure: Error, Sendable {
    case network(NWError)
    case timedOut(Duration)
    case cancelled
}

/// The source port an SSH tunnel chose for a connection was taken by another program before the connection could
/// use it; the tunnel tries again with another.
struct LocalPortInUse: Error {}

/// Resumes the connect's continuation once, with the first outcome: ready, a failure, the
/// timeout, or a cancel that may arrive before the continuation exists.
private final class Opening: Sendable {
    private struct State: Sendable {
        var continuation: CheckedContinuation<Void, any Error>?
        var outcome: Result<Void, OpenFailure>?
        var isFinished = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func wait(_ continuation: CheckedContinuation<Void, any Error>) {
        let outcome: Result<Void, OpenFailure>? = state.withLock { state in
            if let outcome = state.outcome {
                state.outcome = nil
                return outcome
            }
            state.continuation = continuation
            return nil
        }
        if let outcome { continuation.resume(with: outcome.mapError { $0 as any Error }) }
    }

    func finish(_ outcome: Result<Void, OpenFailure>) {
        let continuation: CheckedContinuation<Void, any Error>? = state.withLock { state in
            guard !state.isFinished else { return nil }
            state.isFinished = true
            guard let continuation = state.continuation else {
                state.outcome = outcome
                return nil
            }
            state.continuation = nil
            return continuation
        }
        continuation?.resume(with: outcome.mapError { $0 as any Error })
    }
}

/// Why the certificate check refused the server, recorded by the verify block so the failed
/// connect can say it.
final class TrustFailure: Sendable {
    private let recorded = OSAllocatedUnfairLock<String?>(initialState: nil)

    func record(_ message: String) {
        recorded.withLock { $0 = $0 ?? message }
    }

    var message: String? { recorded.withLock { $0 } }

    /// Whose settings a refused certificate's advice refers to.
    enum Wording: Sendable {
        /// The TLS settings' "allow invalid host names".
        case mongoDB
        /// PostgreSQL's SSL modes, where verify-ca leaves out the host name check.
        case postgreSQL
        /// Redis's TLS settings, where the TLS server name (SNI) is the name checked when it's set.
        case redis
        /// SQL Server’s settings, where the host name in the certificate is the name checked when it’s set.
        case sqlServer
        /// MySQL’s TLS modes, where Verify CA leaves out the host name check, and Aurora’s endpoints are the names its
        /// certificates carry.
        case mySQL
    }

    static func message(for error: CFError?, host: String, hasCustomCA: Bool, wording: Wording = .mongoDB) -> String {
        let code = error.map { Int(CFErrorGetCode($0)) } ?? 0
        switch OSStatus(truncatingIfNeeded: code) {
        case errSecHostNameMismatch:
            switch wording {
            case .mongoDB:
                return "The server’s certificate isn’t valid for \(host). Connect with a host name the certificate lists, or allow invalid host names in the TLS settings."
            case .postgreSQL:
                return "The server’s certificate isn’t valid for \(host). Connect with a host name the certificate lists, or use the SSL mode verify-ca, which doesn’t check the name."
            case .redis:
                return "The server’s certificate isn’t valid for \(host). Connect with a host name the certificate lists, set the TLS server name (SNI) to one it lists, or allow invalid host names in the TLS settings."
            case .sqlServer:
                return "The server’s certificate isn’t valid for \(host). Connect with a host name the certificate lists, or set the host name in the certificate to one it lists in the connection’s settings."
            case .mySQL:
                return "The server’s certificate isn’t valid for \(host). Connect with a host name the certificate lists (for Aurora, one of the cluster’s endpoints, not an IP address or a name of your own), or use the TLS mode Verify CA, which doesn’t check the name."
            }
        case errSecCertificateExpired:
            return "The server’s certificate isn’t trusted: it has expired."
        case errSecCertificateNotValidYet:
            return "The server’s certificate isn’t trusted: it isn’t valid yet. Check the Mac’s date and time."
        case errSecNotTrusted, errSecCreateChainFailed, errSecInvalidRoot:
            return hasCustomCA
                ? "The server’s certificate isn’t trusted: it isn’t signed by the CA certificate in the TLS settings."
                : "The server’s certificate isn’t trusted: it isn’t signed by a certificate authority this Mac trusts. Add the server’s CA certificate in the TLS settings."
        default:
            let reason = error.map { CFErrorCopyDescription($0) as String } ?? "the check failed"
            return "The server’s certificate isn’t trusted: \(reason)"
        }
    }
}

extension Duration {
    /// The duration in seconds, with its fraction.
    var inSeconds: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    /// "10 seconds", "1 second", "0.3 seconds".
    var wholeSecondsText: String {
        let value = inSeconds
        if value == 1 { return "1 second" }
        if value.rounded() == value { return "\(Int(value)) seconds" }
        return "\(value.formatted(.number.precision(.fractionLength(0...1)))) seconds"
    }
}
