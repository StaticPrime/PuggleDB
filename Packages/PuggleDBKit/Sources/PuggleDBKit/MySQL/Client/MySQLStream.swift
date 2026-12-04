import Foundation
import Network
import Security
import os

// MARK: Streams

/// The bytes one MySQL connection runs over, after the greeting (and TLS, when it’s on). Throws `DatabaseError` naming
/// the server, or `CancellationError`.
protocol MySQLByteStream: AnyObject, Sendable {
    /// Sends `bytes`, returning once the network has taken them.
    func send(_ bytes: [UInt8]) async throws
    /// The next bytes received, at least one. Throws when the stream failed or the server closed it.
    func receive() async throws -> [UInt8]
    /// Closes at once; sends and receives in flight fail. Safe to call more than once, from any thread.
    func close()
    /// The server’s greeting, read before anything else.
    var greeting: MySQLGreeting { get }
    /// The capabilities both sides have, as the SSLRequest sent them (or as the handshake response will).
    var capabilities: MySQLCapabilities { get }
    /// "TLS 1.3", or nil without TLS.
    var tlsVersion: String? { get }
    /// The negotiated cipher suite ("TLS_AES_256_GCM_SHA384"), or nil without TLS.
    var tlsCipher: String? { get }
    /// The sequence ID the handshake response goes out with: 2 after an SSLRequest, else 1.
    var nextSequenceID: UInt8 { get }
    /// The address it reached, when it goes straight to the server; nil through a tunnel or a proxy, which find the server
    /// by its name themselves.
    var remote: NWEndpoint? { get }
    /// A MariaDB connection’s self-signed certificate that the check refused, waiting for the password’s proof once signed
    /// in; nil for every other connection.
    var pendingCertificate: MariaDBPendingCertificate? { get }
}

extension MySQLByteStream {
    var pendingCertificate: MariaDBPendingCertificate? { nil }
}

/// How to open one stream.
struct MySQLStreamOptions: Sendable {
    /// How long TCP may take to connect, and TLS once the greeting is in; nil for no limit.
    var connectTimeout: Duration?
    /// How long to wait for the greeting once TCP is connected: a paused serverless instance holds it while it wakes.
    var greetingLimit: Duration
    /// Reports `.waitingForServer` while the greeting is slow (Aurora connections).
    var reportsWaking: Bool
    var tls: MySQLTLSPlan
    /// The capabilities PuggleDB wants, before they’re narrowed to the server’s.
    var wanted: MySQLCapabilities
    var proxy: ProxyOptions?
    /// Set for connections through an SSH tunnel.
    var localForward: LocalForward?
    /// The address to connect to in place of the host’s (TLS still names the host): a side connection goes where the
    /// connection it’s for went.
    var remote: NWEndpoint?
    var progress: (@Sendable (MySQLConnectProgress) -> Void)?
    /// The profile’s kind: a MariaDB connection’s greeting is checked as MariaDB’s.
    var kind: DatabaseKind = .mySQL
}

/// TCP to a MySQL server through Network.framework (honoring the Mac’s VPN and DNS settings), directly, through a proxy,
/// or to an SSH tunnel’s local port.
///
/// A framer below everything else reads the server’s greeting first. When TLS is wanted and the server offers it, the
/// framer sends the SSLRequest and adds TLS above itself (`prependApplicationProtocol`, Network.framework’s way to
/// start TLS after a plain exchange), then passes bytes through; the connection is ready once TLS is. When the server
/// offers no TLS, the framer goes on without it, or fails the connection when the TLS mode requires it.
///
/// TLS sends and checks the name the profile gave (`tlsHost`), even when `NetworkHostOverrides` or a tunnel sends the
/// connection elsewhere.
///
/// The first read is asked for before the connection is ready. Network.framework tells nothing else that a server closed
/// the connection before its greeting (neither the framer nor the connection’s state hears of it); when the greeting
/// came, that read has the first bytes after it.
final class MySQLNetworkStream: MySQLByteStream {
    static let receiveChunk = 256 * 1024
    /// How long a slow greeting waits before `.waitingForServer` is reported.
    static let wakingAfter = Duration.seconds(3)

    let greeting: MySQLGreeting
    let capabilities: MySQLCapabilities
    let tlsVersion: String?
    let tlsCipher: String?
    let pendingCertificate: MariaDBPendingCertificate?
    let nextSequenceID: UInt8
    let remote: NWEndpoint?
    /// "db.example.com:3306", for errors.
    let place: String
    /// TLS presents the client certificate from the TLS settings, so a TLS alert about it is worded as such.
    let presentsClientCertificate: Bool
    private let connection: NWConnection
    private let sends: ConnectionSends
    /// The read asked for before the connection was ready, until it’s taken.
    private let firstRead: OSAllocatedUnfairLock<FirstRead?>

    private init(connection: NWConnection, firstRead: FirstRead, place: String, greeting: MySQLGreeting, capabilities: MySQLCapabilities,
                 tlsVersion: String?, tlsCipher: String?, nextSequenceID: UInt8, remote: NWEndpoint?, presentsClientCertificate: Bool = false,
                 pendingCertificate: MariaDBPendingCertificate? = nil) {
        self.connection = connection
        self.pendingCertificate = pendingCertificate
        self.remote = remote
        self.firstRead = OSAllocatedUnfairLock(initialState: firstRead)
        self.place = place
        self.presentsClientCertificate = presentsClientCertificate
        self.greeting = greeting
        self.capabilities = capabilities
        self.tlsVersion = tlsVersion
        self.tlsCipher = tlsCipher
        self.nextSequenceID = nextSequenceID
        let sends = ConnectionSends { Self.transferFailure($0, place: place, presentsClientCertificate: presentsClientCertificate) }
        self.sends = sends
        connection.stateUpdateHandler = { sends.connectionChanged($0) }
        sends.connectionChanged(connection.state)
    }

    deinit {
        connection.forceCancel()
    }

    /// Connects to `address:port` (TCP, the greeting, the SSLRequest and TLS), naming and checking `tlsHost` in TLS.
    /// Throws `MySQLGreetingRefusal` when the server refused the connection in its greeting, `MySQLUnsupportedServer`
    /// when the greeting is MariaDB’s or a MySQL older than 8.0 (before anything is sent), `LocalPortInUse` when a
    /// tunnel’s source port was taken, and `DatabaseError` otherwise.
    static func open(address: String, port: Int, tlsHost: String, place: String, options: MySQLStreamOptions) async throws -> MySQLNetworkStream {
        try Task.checkCancellation()
        guard (1...65_535).contains(port), let endpointPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw DatabaseError.configuration(message: "\(port) isn’t a valid port for \(tlsHost). Use a number from 1 to 65535.")
        }
        let queue = DispatchQueue(label: "PuggleDB.mysql")
        let trustFailure = TrustFailure()
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = NetworkTransport.keepaliveIdleSeconds
        tcp.keepaliveInterval = 10
        tcp.keepaliveCount = 6
        if let timeout = options.connectTimeout {
            tcp.connectionTimeout = max(1, Int(timeout.inSeconds.rounded(.up)))
        }
        let parameters = NWParameters(tls: nil, tcp: tcp)
        let certificateChecked = LockedValue(false)
        let pendingCertificate = LockedValue<MariaDBPendingCertificate?>(nil)
        let tlsOptions = options.tls.networkOptions(host: tlsHost, queue: queue, trustFailure: trustFailure, checked: certificateChecked,
                                                    pending: options.tls.provesWithPassword ? pendingCertificate : nil)
        let negotiation = MySQLNegotiation(mode: options.tls.mode, tlsOptions: tlsOptions, wanted: options.wanted, kind: options.kind)
        let framer = NWProtocolFramer.Options(definition: MySQLGreetingFramer.definition)
        framer[MySQLGreetingFramer.negotiationKey] = negotiation
        parameters.defaultProtocolStack.applicationProtocols.insert(framer, at: 0)
        let connection: NWConnection
        var socks: SOCKS5Handshake?
        if let forward = options.localForward, let listenerPort = NWEndpoint.Port(rawValue: forward.listenerPort),
           let sourcePort = NWEndpoint.Port(rawValue: forward.sourcePort) {
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: sourcePort)
            connection = NWConnection(host: .ipv4(.loopback), port: listenerPort, using: parameters)
        } else if let proxy = options.proxy, proxy.kind == .socks5 {
            // PuggleDB’s own SOCKS5 handshake, made by the greeting framer before the greeting: Network.framework’s can
            // drop the greeting that follows the proxy’s reply.
            let handshake = SOCKS5Handshake(target: HostAddress(host: address, port: port), proxy: proxy)
            framer[SOCKS5Handshake.optionsKey] = handshake
            socks = handshake
            connection = NWConnection(to: handshake.endpoint, using: parameters)
        } else {
            options.proxy?.apply(to: parameters)
            connection = NWConnection(to: options.remote ?? .hostPort(host: NWEndpoint.Host(address), port: endpointPort), using: parameters)
        }
        let watcher = Task {
            await watch(negotiation, connection: connection, options: options)
        }
        // Asked for before the connection starts, so no close comes before it.
        let firstRead = FirstRead()
        connection.receive(minimumIncompleteLength: 1, maximumLength: receiveChunk) { data, _, isComplete, error in
            let read = Read(data: data, isComplete: isComplete, error: error)
            if negotiation.greeting == nil, read.isEnd {
                negotiation.record(problem: .closedEarly)
                connection.forceCancel()
            }
            firstRead.finish(read)
        }
        let socksWatcher = socks?.watch(connection, limit: options.connectTimeout)
        defer {
            watcher.cancel()
            socksWatcher?.cancel()
        }
        do {
            try await NetworkTransport.start(connection, queue: queue, timeout: nil)
        } catch {
            if let refusal = socks?.error(place: place) { throw refusal }
            if let socks, !socks.isConnected, case .closedEarly? = negotiation.problem, let proxy = options.proxy {
                throw DatabaseError.connection(message: "Couldn’t reach \(place) through \(proxy.displayName): the proxy closed the connection.")
            }
            // An HTTP proxy that wants a user name and password the profile doesn’t have: macOS waits rather than saying so.
            if case .proxy? = negotiation.timeout, trustFailure.message == nil, let proxy = options.proxy,
               await NetworkTransport.httpProxyWantsCredentials(proxy, target: HostAddress(host: address, port: port)) {
                throw DatabaseError.configuration(message: proxy.credentialsNeededSentence(place: place))
            }
            throw describe(error, negotiation: negotiation, trustFailure: trustFailure, place: place, host: tlsHost, options: options)
        }
        guard let greeting = negotiation.greeting else {
            connection.forceCancel()
            throw DatabaseError.connection(message: "\(place) didn’t send its greeting.")
        }
        // A MariaDB connection’s certificate may instead wait for the password’s proof.
        let pending = options.tls.provesWithPassword && negotiation.usedTLS ? pendingCertificate.value : nil
        if let refusal = uncheckedCertificateRefusal(mode: options.tls.mode, usedTLS: negotiation.usedTLS,
                                                     wasChecked: certificateChecked.value || pending != nil, place: place) {
            connection.forceCancel()
            throw refusal
        }
        var version: String?
        var cipher: String?
        if negotiation.usedTLS, let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata {
            let security = metadata.securityProtocolMetadata
            switch sec_protocol_metadata_get_negotiated_tls_protocol_version(security) {
            case .TLSv13: version = "TLS 1.3"
            case .TLSv12: version = "TLS 1.2"
            default: version = "TLS"
            }
            cipher = MySQLTLSPlan.cipherName(sec_protocol_metadata_get_negotiated_tls_ciphersuite(security))
        }
        return MySQLNetworkStream(connection: connection, firstRead: firstRead, place: place, greeting: greeting, capabilities: negotiation.capabilities, tlsVersion: version,
                                  tlsCipher: cipher, nextSequenceID: negotiation.usedTLS ? 2 : 1,
                                  remote: options.proxy == nil && options.localForward == nil ? connection.currentPath?.remoteEndpoint : nil,
                                  presentsClientCertificate: negotiation.usedTLS && options.tls.options?.clientIdentity != nil, pendingCertificate: pending)
    }

    /// Why a TLS connection isn’t used although it’s up: its mode checks the server’s certificate, and the check never ran
    /// (no session is resumed, so it always should). Nil when the check ran, and for connections that don’t check.
    static func uncheckedCertificateRefusal(mode: MySQLTLSMode, usedTLS: Bool, wasChecked: Bool, place: String) -> DatabaseError? {
        guard usedTLS, mode.verifiesCertificate, !wasChecked else { return nil }
        return .configuration(message: "The secure connection to \(place) was made without checking the server’s certificate, which the TLS mode \(mode.displayName) asks for, so PuggleDB closed it.")
    }

    /// Watches the connect: reports a slow greeting as a server waking up, and ends the attempt when an HTTP proxy, the
    /// greeting, or TLS after it takes longer than allowed. (TCP has the connect timeout itself, and a SOCKS5 handshake.)
    private static func watch(_ negotiation: MySQLNegotiation, connection: NWConnection, options: MySQLStreamOptions) async {
        let started = ContinuousClock.now
        var lastReported = -1
        var reportedSecuring = false
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let now = ContinuousClock.now
            guard let connected = negotiation.tcpConnectedAt else {
                if options.proxy?.kind == .httpConnect, let limit = options.connectTimeout, started.duration(to: now) > limit {
                    negotiation.record(timeout: .proxy(limit))
                    connection.forceCancel()
                    return
                }
                continue
            }
            if let greeted = negotiation.greetedAt {
                if !reportedSecuring, negotiation.usedTLS {
                    reportedSecuring = true
                    options.progress?(.securing)
                }
                if let limit = options.connectTimeout, greeted.duration(to: now) > limit {
                    negotiation.record(timeout: .handshake(limit))
                    connection.forceCancel()
                    return
                }
                continue
            }
            let elapsed = connected.duration(to: now)
            if elapsed > options.greetingLimit {
                negotiation.record(timeout: .greeting(options.greetingLimit))
                connection.forceCancel()
                return
            }
            let seconds = Int(elapsed.inSeconds)
            if options.reportsWaking, elapsed >= wakingAfter, seconds != lastReported {
                lastReported = seconds
                options.progress?(.waitingForServer(elapsed: .seconds(seconds)))
            }
        }
    }

    /// A failed connect, as a sentence (or the greeting’s refusal, for the caller to word with the account).
    private static func describe(_ failure: OpenFailure, negotiation: MySQLNegotiation, trustFailure: TrustFailure, place: String, host: String,
                                 options: MySQLStreamOptions) -> any Error {
        // What the server should be: a MariaDB connection’s sentences say MariaDB.
        let server = options.kind == .mariaDB ? "MariaDB" : "MySQL"
        if let timeout = negotiation.timeout {
            switch timeout {
            case .greeting(let limit):
                let waking = options.reportsWaking
                    ? " A paused Aurora serverless instance usually wakes within 30 seconds, and up to a minute after a day asleep; try again shortly."
                    : " Check that it’s a \(server) server and that the port is right."
                return DatabaseError.connection(message: "\(place) took the connection but didn’t greet PuggleDB within \(limit.wholeSecondsText).\(waking)")
            case .handshake(let limit):
                return DatabaseError.connection(message: "The secure connection to \(place) didn’t finish within \(limit.wholeSecondsText).")
            case .proxy(let limit):
                return NetworkTransport.describeOpenFailure(timeout: limit, place: place, trustFailure: trustFailure, proxy: options.proxy)
            }
        }
        if let problem = negotiation.problem {
            switch problem {
            case .refused(let error):
                return MySQLGreetingRefusal(error: error)
            case .unsupported(let versionText):
                return MySQLUnsupportedServer(versionText: versionText)
            case .closedEarly:
                return DatabaseError.connection(message: "\(place) closed the connection before greeting PuggleDB. " + (options.reportsWaking
                    ? "The instance may be restarting, failing over or just waking up: try again shortly."
                    : "Check that a \(server) server is running there: a forwarded port or a load balancer may have nothing behind it."))
            case .unreadable(let reason):
                return DatabaseError.connection(message: "\(place) didn’t answer like a \(server) server (\(reason)). Check the host and port.")
            case .noTLS:
                return DatabaseError.configuration(
                    message: "\(place) doesn’t offer TLS, and the connection’s TLS mode needs it. Turn TLS on in the server’s settings, or choose the TLS mode Preferred or Disabled."
                )
            }
        }
        switch failure {
        case .cancelled:
            return CancellationError()
        case .timedOut(let limit):
            return NetworkTransport.describeOpenFailure(timeout: limit, place: place, trustFailure: trustFailure, proxy: options.proxy)
        case .network(.posix(.EADDRINUSE)) where options.localForward != nil:
            return LocalPortInUse()
        case .network(.posix(.EAUTH)) where options.proxy?.username.isEmpty == true && trustFailure.message == nil:
            return DatabaseError.configuration(message: options.proxy?.credentialsNeededSentence(place: place) ?? "")
        case .network(let error):
            if options.tls.options?.clientIdentity != nil, let refusal = clientCertificateRefusal(error, place: place) { return refusal }
            let described = NetworkTransport.describeOpenFailure(error, place: place, host: host, trustFailure: trustFailure, proxy: options.proxy)
            if case .configuration(let message) = described, options.tls.authorities == .amazonRDS, message.contains("the CA certificate in the TLS settings") {
                return DatabaseError.configuration(
                    message: "The server’s certificate isn’t trusted: it isn’t signed by an Amazon RDS certificate authority. Check that the host is one of an Aurora cluster’s endpoints, or choose other certificate authorities in the TLS settings."
                )
            }
            return described
        }
    }

    /// A TLS alert refusing the client certificate the connection presented, as a sentence; nil for any other failure.
    /// Under TLS 1.3 the server checks the certificate after the client’s handshake is done, so the alert comes with the
    /// first read or write rather than when connecting.
    static func clientCertificateRefusal(_ error: NWError, place: String) -> DatabaseError? {
        guard case .tls(let status) = error else { return nil }
        let reason: String
        switch status {
        case errSSLPeerUnknownCA:
            reason = "the server doesn’t trust the client certificate in the TLS settings, since no certificate authority it trusts signed it"
        case errSSLPeerCertExpired:
            reason = "the server refused the client certificate in the TLS settings: it has expired"
        case errSSLPeerCertRevoked:
            reason = "the server refused the client certificate in the TLS settings: it has been revoked"
        case errSSLPeerBadCert, errSSLPeerCertUnknown, errSSLPeerUnsupportedCert, errSSLPeerAccessDenied:
            reason = "the server refused the client certificate in the TLS settings"
        default:
            return nil
        }
        return .configuration(message: "The secure connection to \(place) failed: \(reason).")
    }

    /// A failed send or receive, as a sentence.
    private static func transferFailure(_ error: NWError, place: String, presentsClientCertificate: Bool) -> DatabaseError {
        if presentsClientCertificate, let refusal = clientCertificateRefusal(error, place: place) { return refusal }
        return NetworkTransport.describeTransferFailure(error, place: place, subject: place)
    }

    /// Under TLS 1.3 a server that refuses the client certificate fails the connection after the handshake, often without
    /// Network.framework reporting the sign-in’s send done: the send ends with the connection’s failure then.
    func send(_ bytes: [UInt8]) async throws {
        try await sends.send(Data(bytes), on: connection)
    }

    func receive() async throws -> [UInt8] {
        while true {
            let first = firstRead.withLock { first in
                defer { first = nil }
                return first
            }
            let read = if let first { await first.value() } else { await Self.read(connection) }
            if let data = read.data, !data.isEmpty { return [UInt8](data) }
            if let error = read.error { throw Self.transferFailure(error, place: place, presentsClientCertificate: presentsClientCertificate) }
            if read.isComplete { throw DatabaseError.connection(message: "\(place) closed the connection.") }
        }
    }

    /// What one read of the connection gave.
    private struct Read: Sendable {
        var data: Data?
        var isComplete: Bool
        var error: NWError?

        /// The server closed the connection, and sent nothing more.
        var isEnd: Bool { isComplete && error == nil && data?.isEmpty ?? true }
    }

    /// What the read asked for before the connection was ready gave, once it has.
    private final class FirstRead: Sendable {
        private let state = OSAllocatedUnfairLock<(read: Read?, waiter: CheckedContinuation<Read, Never>?)>(initialState: (nil, nil))

        func finish(_ read: Read) {
            let waiter = state.withLock { state -> CheckedContinuation<Read, Never>? in
                state.read = read
                defer { state.waiter = nil }
                return state.waiter
            }
            waiter?.resume(returning: read)
        }

        func value() async -> Read {
            await withCheckedContinuation { continuation in
                let read = state.withLock { state -> Read? in
                    if state.read == nil { state.waiter = continuation }
                    return state.read
                }
                if let read { continuation.resume(returning: read) }
            }
        }
    }

    private static func read(_ connection: NWConnection) async -> Read {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: receiveChunk) { data, _, isComplete, error in
                continuation.resume(returning: Read(data: data, isComplete: isComplete, error: error))
            }
        }
    }

    /// Cancels without a TLS close_notify.
    func close() {
        connection.forceCancel()
    }
}

// MARK: The greeting framer

/// What the framer found, shared with the code that opened the connection.
///
/// `@unchecked Sendable`: the TLS options are only read by the framer, on the connection’s queue; everything else is
/// behind a lock.
final class MySQLNegotiation: @unchecked Sendable {
    enum Problem: Sendable {
        /// The greeting was an error: the server refused the connection.
        case refused(MySQLErrorPacket)
        /// Bytes that aren’t a MySQL greeting.
        case unreadable(String)
        /// The server offers no TLS, and the mode needs it.
        case noTLS
        /// The greeting is MariaDB’s or a MySQL older than 8.0, which PuggleDB doesn’t work with: its version text.
        case unsupported(String)
        /// The connection was closed before the greeting.
        case closedEarly
    }

    enum Timeout: Sendable {
        case greeting(Duration)
        case handshake(Duration)
        /// An HTTP proxy took the connection and didn’t answer CONNECT.
        case proxy(Duration)
    }

    private struct State: Sendable {
        var tcpConnectedAt: ContinuousClock.Instant?
        var greetedAt: ContinuousClock.Instant?
        var greeting: MySQLGreeting?
        var capabilities: MySQLCapabilities = []
        var usedTLS = false
        var problem: Problem?
        var timeout: Timeout?
    }

    /// The profile’s TLS mode, which decides what happens once the greeting says whether the server offers TLS.
    let mode: MySQLTLSMode
    /// TLS to add above the framer; nil when TLS is off.
    let tlsOptions: NWProtocolTLS.Options?
    let wanted: MySQLCapabilities
    /// The profile’s kind: a MariaDB connection’s greeting is checked as MariaDB’s.
    let kind: DatabaseKind
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(mode: MySQLTLSMode, tlsOptions: NWProtocolTLS.Options?, wanted: MySQLCapabilities, kind: DatabaseKind = .mySQL) {
        self.mode = tlsOptions == nil ? .disabled : mode
        self.tlsOptions = tlsOptions
        self.wanted = wanted
        self.kind = kind
    }

    var tcpConnectedAt: ContinuousClock.Instant? { state.withLock { $0.tcpConnectedAt } }
    var greetedAt: ContinuousClock.Instant? { state.withLock { $0.greetedAt } }
    var greeting: MySQLGreeting? { state.withLock { $0.greeting } }
    var capabilities: MySQLCapabilities { state.withLock { $0.capabilities } }
    var usedTLS: Bool { state.withLock { $0.usedTLS } }
    var problem: Problem? { state.withLock { $0.problem } }
    var timeout: Timeout? { state.withLock { $0.timeout } }

    func recordConnected() {
        state.withLock { $0.tcpConnectedAt = $0.tcpConnectedAt ?? .now }
    }

    func record(greeting: MySQLGreeting, capabilities: MySQLCapabilities, usedTLS: Bool) {
        state.withLock { state in
            state.greeting = greeting
            state.greetedAt = .now
            state.capabilities = capabilities
            state.usedTLS = usedTLS
        }
    }

    func record(problem: Problem) {
        state.withLock { $0.problem = $0.problem ?? problem }
    }

    func record(timeout: Timeout) {
        state.withLock { $0.timeout = $0.timeout ?? timeout }
    }
}

/// Reads the server’s greeting below every other protocol, then sends the SSLRequest and starts TLS above itself when
/// that’s wanted and offered; afterwards it passes bytes through untouched. Through a SOCKS5 proxy it makes the proxy’s
/// handshake first (`SOCKS5Handshake`), so the greeting that may come with the proxy’s reply is read here too.
final class MySQLGreetingFramer: NWProtocolFramerImplementation {
    static let label = "MySQL greeting"
    static let definition = NWProtocolFramer.Definition(implementation: MySQLGreetingFramer.self)
    static let negotiationKey = "PuggleDB.mysqlNegotiation"

    private var negotiation: MySQLNegotiation?
    private var socks: SOCKS5Handshake?
    private var isSettled = false

    required init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        negotiation = framer.options[Self.negotiationKey] as? MySQLNegotiation
        socks = framer.options[SOCKS5Handshake.optionsKey] as? SOCKS5Handshake
        if let socks {
            socks.begin(framer)
        } else {
            negotiation?.recordConnected()
        }
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        guard !isSettled, let negotiation else { return 0 }
        if let socks, !socks.isConnected {
            switch socks.advance(framer) {
            case .needs(let count):
                return count
            case .failed:
                isSettled = true
                framer.markFailed(error: .posix(.EPROTO))
                return 0
            case .connected:
                // The greeting wait starts now that the proxy has reached the server.
                negotiation.recordConnected()
            }
        }
        var header: [UInt8] = []
        _ = framer.parseInput(minimumIncompleteLength: 4, maximumLength: 4) { buffer, _ in
            if let buffer, buffer.count >= 4 { header = Array(buffer.prefix(4)) }
            return 0
        }
        guard header.count == 4 else { return 4 }
        let length = Int(header[0]) | Int(header[1]) << 8 | Int(header[2]) << 16
        guard length > 0, length < 1 << 16 else { return fail(framer, .unreadable("its first packet is \(length) bytes long")) }
        var payload: [UInt8] = []
        let complete = framer.parseInput(minimumIncompleteLength: 4 + length, maximumLength: 4 + length) { buffer, _ in
            guard let buffer, buffer.count >= 4 + length else { return 0 }
            payload = Array(buffer[4..<4 + length])
            return 4 + length
        }
        guard complete, payload.count == length else { return 4 + length }
        let greeting: MySQLGreeting
        do {
            greeting = try MySQLGreeting(payload)
        } catch let refusal as MySQLGreetingRefusal {
            return fail(framer, .refused(refusal.error))
        } catch let error as MySQLProtocolError {
            return fail(framer, .unreadable(error.reason))
        } catch {
            return fail(framer, .unreadable("its greeting couldn’t be read"))
        }
        // Every exchange is numbered from the greeting’s 0, as MySQL’s own client checks.
        guard header[3] == 0 else { return fail(framer, .unreadable("its greeting was numbered \(header[3]) where 0 was due")) }
        // MariaDB and MySQL before 8.0 are refused here, before the SSLRequest: nothing is sent to them. A MariaDB
        // connection refuses MariaDB before 10.11 here.
        if MySQLServerSupport.refusal(greetingVersion: greeting.serverVersion, kind: negotiation.kind == .mariaDB ? .mariaDB : .mySQL) != nil {
            return fail(framer, .unsupported(greeting.serverVersion))
        }
        var capabilities = negotiation.wanted.intersection(greeting.capabilities)
        let decision = MySQLTLSPlan.decision(mode: negotiation.mode, serverOffersTLS: greeting.capabilities.contains(.ssl))
        if decision == .refuse { return fail(framer, .noTLS) }
        guard decision == .startTLS, let tlsOptions = negotiation.tlsOptions else {
            negotiation.record(greeting: greeting, capabilities: capabilities, usedTLS: false)
            settle(framer, handingOn: true)
            return 0
        }
        capabilities.insert(.ssl)
        negotiation.record(greeting: greeting, capabilities: capabilities, usedTLS: true)
        let request = MySQLHandshakeResponse.sslRequest(capabilities: capabilities, collation: greeting.handshakeCollation)
        framer.writeOutput(data: Data(MySQLPackets.frame(request, sequenceID: header[3] &+ 1).bytes))
        do {
            try framer.prependApplicationProtocol(options: tlsOptions)
        } catch {
            return fail(framer, .unreadable("TLS couldn’t start"))
        }
        settle(framer, handingOn: false)
        return 0
    }

    /// Passes bytes through from now on; `handingOn` hands bytes the framer already holds up the stack first.
    private func settle(_ framer: NWProtocolFramer.Instance, handingOn: Bool) {
        isSettled = true
        if handingOn {
            var pending = Data()
            _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 1 << 16) { buffer, _ in
                guard let buffer else { return 0 }
                pending = Data(buffer)
                return buffer.count
            }
            if !pending.isEmpty {
                framer.deliverInput(data: pending, message: NWProtocolFramer.Message(instance: framer), isComplete: false)
            }
        }
        framer.passThroughInput()
        framer.passThroughOutput()
        framer.markReady()
    }

    private func fail(_ framer: NWProtocolFramer.Instance, _ problem: MySQLNegotiation.Problem) -> Int {
        isSettled = true
        negotiation?.record(problem: problem)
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

// MARK: Tunnels and opening

/// A stream through the session’s SSH tunnel: once the tunnel has ended, its failures say so.
final class MySQLTunneledStream: MySQLByteStream {
    private let inner: any MySQLByteStream
    private let tunnel: SSHTunnel

    init(_ inner: any MySQLByteStream, tunnel: SSHTunnel) {
        self.inner = inner
        self.tunnel = tunnel
    }

    var greeting: MySQLGreeting { inner.greeting }
    var capabilities: MySQLCapabilities { inner.capabilities }
    var tlsVersion: String? { inner.tlsVersion }
    var tlsCipher: String? { inner.tlsCipher }
    var nextSequenceID: UInt8 { inner.nextSequenceID }
    var remote: NWEndpoint? { nil }
    var pendingCertificate: MariaDBPendingCertificate? { inner.pendingCertificate }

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

/// Opens a session’s streams: directly, through its proxy, or through its SSH tunnel (the proxy then carries the SSH
/// connection instead). While `NetworkHostOverrides` has a map, a mapped name’s connection goes to its local address
/// (keeping the name for TLS), and an unmapped AWS name is refused.
struct MySQLStreamOpener: Sendable {
    var proxy: ProxyOptions?
    var tunnel: SSHTunnel?

    /// A stream to `host:port`. Throws as `MySQLNetworkStream.open` does.
    func open(host: String, port: Int, options: MySQLStreamOptions) async throws -> any MySQLByteStream {
        if let refusal = NetworkHostOverrides.refusal(for: host) {
            throw DatabaseError.configuration(message: refusal)
        }
        let place = HostAddress(host: host, port: port).displayString
        let target = NetworkHostOverrides.lookup(host, port: port) ?? (host, port)
        guard let tunnel else {
            var direct = options
            if target.host != host || target.port != port { direct.proxy = nil }
            return try await MySQLNetworkStream.open(address: target.host, port: target.port, tlsHost: host, place: place, options: direct)
        }
        let address = HostAddress(host: target.host, port: target.port)
        let stream = try await tunnel.forward(to: address, within: options.connectTimeout) { forward in
            var forwarded = options
            forwarded.proxy = nil
            forwarded.localForward = forward
            return try await MySQLNetworkStream.open(address: target.host, port: target.port, tlsHost: host, place: place, options: forwarded)
        }
        return MySQLTunneledStream(stream, tunnel: tunnel)
    }
}
