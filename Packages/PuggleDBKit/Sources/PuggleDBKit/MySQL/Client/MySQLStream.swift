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
    var progress: (@Sendable (MySQLConnectProgress) -> Void)?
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
final class MySQLNetworkStream: MySQLByteStream {
    static let receiveChunk = 256 * 1024
    /// How long a slow greeting waits before `.waitingForServer` is reported.
    static let wakingAfter = Duration.seconds(3)

    let greeting: MySQLGreeting
    let capabilities: MySQLCapabilities
    let tlsVersion: String?
    let tlsCipher: String?
    let nextSequenceID: UInt8
    /// "db.example.com:3306", for errors.
    let place: String
    private let connection: NWConnection

    private init(connection: NWConnection, place: String, greeting: MySQLGreeting, capabilities: MySQLCapabilities, tlsVersion: String?,
                 tlsCipher: String?, nextSequenceID: UInt8) {
        self.connection = connection
        self.place = place
        self.greeting = greeting
        self.capabilities = capabilities
        self.tlsVersion = tlsVersion
        self.tlsCipher = tlsCipher
        self.nextSequenceID = nextSequenceID
    }

    deinit {
        connection.forceCancel()
    }

    /// Connects to `address:port` (TCP, the greeting, the SSLRequest and TLS), naming and checking `tlsHost` in TLS.
    /// Throws `MySQLGreetingRefusal` when the server refused the connection in its greeting, `LocalPortInUse` when a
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
        let tlsOptions = options.tls.options.map {
            NetworkTransport.makeTLSOptions($0, host: tlsHost, queue: queue, trustFailure: trustFailure, wording: .mySQL)
        }
        let negotiation = MySQLNegotiation(mode: options.tls.mode, tlsOptions: tlsOptions, wanted: options.wanted)
        let framer = NWProtocolFramer.Options(definition: MySQLGreetingFramer.definition)
        framer[MySQLGreetingFramer.negotiationKey] = negotiation
        parameters.defaultProtocolStack.applicationProtocols.insert(framer, at: 0)
        let connection: NWConnection
        if let forward = options.localForward, let listenerPort = NWEndpoint.Port(rawValue: forward.listenerPort),
           let sourcePort = NWEndpoint.Port(rawValue: forward.sourcePort) {
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: sourcePort)
            connection = NWConnection(host: .ipv4(.loopback), port: listenerPort, using: parameters)
        } else {
            options.proxy?.apply(to: parameters)
            connection = NWConnection(host: NWEndpoint.Host(address), port: endpointPort, using: parameters)
        }
        let watcher = Task {
            await watch(negotiation, connection: connection, options: options)
        }
        defer { watcher.cancel() }
        do {
            try await NetworkTransport.start(connection, queue: queue, timeout: nil)
        } catch {
            throw describe(error, negotiation: negotiation, trustFailure: trustFailure, place: place, host: tlsHost, options: options)
        }
        guard let greeting = negotiation.greeting else {
            connection.forceCancel()
            throw DatabaseError.connection(message: "\(place) didn’t send its greeting.")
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
        return MySQLNetworkStream(connection: connection, place: place, greeting: greeting, capabilities: negotiation.capabilities, tlsVersion: version,
                                  tlsCipher: cipher, nextSequenceID: negotiation.usedTLS ? 2 : 1)
    }

    /// Watches the connect: reports a slow greeting as a server waking up, and ends the attempt when the greeting, or
    /// TLS after it, takes longer than allowed.
    private static func watch(_ negotiation: MySQLNegotiation, connection: NWConnection, options: MySQLStreamOptions) async {
        var lastReported = -1
        var reportedSecuring = false
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let connected = negotiation.tcpConnectedAt else { continue }
            let now = ContinuousClock.now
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
        if let timeout = negotiation.timeout {
            switch timeout {
            case .greeting(let limit):
                let waking = options.reportsWaking
                    ? " A paused Aurora serverless instance usually wakes within 30 seconds, and up to a minute after a day asleep; try again shortly."
                    : " Check that it’s a MySQL server and that the port is right."
                return DatabaseError.connection(message: "\(place) took the connection but didn’t greet PuggleDB within \(limit.wholeSecondsText).\(waking)")
            case .handshake(let limit):
                return DatabaseError.connection(message: "The secure connection to \(place) didn’t finish within \(limit.wholeSecondsText).")
            }
        }
        if let problem = negotiation.problem {
            switch problem {
            case .refused(let error):
                return MySQLGreetingRefusal(error: error)
            case .unreadable(let reason):
                return DatabaseError.connection(message: "\(place) didn’t answer like a MySQL server (\(reason)). Check the host and port.")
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
        case .network(let error):
            let described = NetworkTransport.describeOpenFailure(error, place: place, host: host, trustFailure: trustFailure, proxy: options.proxy)
            if case .configuration(let message) = described, options.tls.authorities == .amazonRDS, message.contains("the CA certificate in the TLS settings") {
                return DatabaseError.configuration(
                    message: "The server’s certificate isn’t trusted: it isn’t signed by an Amazon RDS certificate authority. Check that the host is one of an Aurora cluster’s endpoints, or choose other certificate authorities in the TLS settings."
                )
            }
            return described
        }
    }

    func send(_ bytes: [UInt8]) async throws {
        let place = place
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: Data(bytes), completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: NetworkTransport.describeTransferFailure(error, place: place, subject: place))
                } else {
                    continuation.resume()
                }
            })
        }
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
    }

    enum Timeout: Sendable {
        case greeting(Duration)
        case handshake(Duration)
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
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(mode: MySQLTLSMode, tlsOptions: NWProtocolTLS.Options?, wanted: MySQLCapabilities) {
        self.mode = tlsOptions == nil ? .disabled : mode
        self.tlsOptions = tlsOptions
        self.wanted = wanted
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
/// that’s wanted and offered; afterwards it passes bytes through untouched.
final class MySQLGreetingFramer: NWProtocolFramerImplementation {
    static let label = "MySQL greeting"
    static let definition = NWProtocolFramer.Definition(implementation: MySQLGreetingFramer.self)
    static let negotiationKey = "PuggleDB.mysqlNegotiation"

    private var negotiation: MySQLNegotiation?
    private var isSettled = false

    required init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        negotiation = framer.options[Self.negotiationKey] as? MySQLNegotiation
        negotiation?.recordConnected()
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        guard !isSettled, let negotiation else { return 0 }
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
