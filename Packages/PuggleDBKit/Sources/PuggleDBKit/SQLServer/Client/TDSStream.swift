import Foundation
import Network
import Security
import os

/// The bytes one SQL Server connection runs over. Throws `DatabaseError` naming the server, or `CancellationError`.
protocol TDSByteStream: AnyObject, Sendable {
    /// Sends `bytes`, returning once the network has taken them.
    func send(_ bytes: [UInt8]) async throws
    /// The next bytes received, at least one. Throws when the stream failed or the server closed it.
    func receive() async throws -> [UInt8]
    /// Closes at once; sends and receives in flight fail. Safe to call more than once, from any thread.
    func close()
    /// "TLS 1.2", or nil without TLS.
    var tlsVersion: String? { get }
    /// The server’s certificate (DER) when the stream uses TLS.
    var serverCertificate: [UInt8]? { get }
}

/// How to open one stream.
struct TDSStreamOptions: Sendable {
    var connectTimeout: Duration?
    var mode: Mode
    var proxy: ProxyOptions?
    /// Set for connections through an SSH tunnel.
    var localForward: LocalForward?
    /// The address to connect to instead of the host (one of its addresses, with MultiSubnetFailover); TLS still
    /// checks the host’s name.
    var address: String?

    enum Mode: Sendable {
        /// TDS 7.x: PRELOGIN first, in a framer below everything, which adds TLS above itself when the server agrees and
        /// carries the handshake in PRELOGIN packets. `instance`, when it isn’t empty, asks the server to confirm it’s
        /// that named instance.
        case prelogin(encryption: TDSPrelogin.Encryption, plan: TDSTLSPlan, instance: String)
        /// TDS 8.0: TLS from the first byte, with ALPN `tds/8.0`; PRELOGIN follows inside it.
        case strict(plan: TDSTLSPlan)

        /// Whether a connection that’s up must have had its certificate checked: every strict one, and a TDS 7.x one whose
        /// PRELOGIN ended in TLS (`outcome`) when its plan checks it.
        func checksCertificate(_ outcome: TDSPrelogin.Outcome?) -> Bool {
            switch self {
            case .strict:
                return true
            case .prelogin(_, let plan, _):
                guard case .encrypted(let validates)? = outcome else { return false }
                return plan.checksCertificate(validates: validates)
            }
        }
    }
}

/// A stream couldn’t go on as it was opened, and a new one is to be opened instead: Optional encryption asking again.
struct TDSReconnect: Error {
    var outcome: TDSPrelogin.Outcome
}

/// TCP to SQL Server through Network.framework (honoring the Mac’s VPN and DNS settings), directly, through a proxy, or
/// to an SSH tunnel’s local port, with TLS as the profile’s encryption says:
///
/// - TDS 7.x sends PRELOGIN from a framer below everything else. When the server agrees to encrypt, the framer adds TLS
///   above itself (`prependApplicationProtocol`) and carries the handshake’s records in PRELOGIN packets, one message
///   per flight; once the handshake is done, TLS records travel bare, each TDS packet in a record of its own. TLS is
///   capped at 1.2 here, as TDS 7.x requires.
/// - TDS 8.0 (strict) starts TLS at once, with ALPN `tds/8.0`.
final class TDSNetworkStream: TDSByteStream {
    static let receiveChunk = 256 * 1024

    let tlsVersion: String?
    let serverCertificate: [UInt8]?
    /// "db.example.com:1433", for errors.
    let place: String
    /// The server’s PRELOGIN answer, when the framer read it (TDS 7.x).
    let prelogin: TDSPrelogin.Response?
    private let connection: NWConnection

    private init(connection: NWConnection, place: String, tlsVersion: String?, serverCertificate: [UInt8]?, prelogin: TDSPrelogin.Response?) {
        self.connection = connection
        self.place = place
        self.tlsVersion = tlsVersion
        self.serverCertificate = serverCertificate
        self.prelogin = prelogin
    }

    deinit {
        connection.forceCancel()
    }

    /// Connects (TCP, PRELOGIN and TLS for TDS 7.x, or TLS for TDS 8.0) within the options' timeout. Throws
    /// `TDSReconnect` when Optional encryption needs another connection, `LocalPortInUse` when a tunnel's source port
    /// was taken, and `DatabaseError` otherwise.
    static func open(host: String, port: Int, options: TDSStreamOptions) async throws -> TDSNetworkStream {
        try Task.checkCancellation()
        let place = HostAddress(host: host, port: port).displayString
        guard (1...65_535).contains(port), let endpointPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw DatabaseError.configuration(message: "\(port) isn’t a valid port for \(host). Use a number from 1 to 65535.")
        }
        let queue = DispatchQueue(label: "PuggleDB.sqlserver")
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
        var negotiation: TDSNegotiation?
        var isStrict = false
        switch options.mode {
        case .strict(let plan):
            isStrict = true
            let tls = plan.options(host: host, strict: true, queue: queue, trustFailure: trustFailure, checked: certificateChecked, validates: { true })
            parameters = NWParameters(tls: tls, tcp: tcp)
        case .prelogin(let encryption, let plan, let instance):
            parameters = NWParameters(tls: nil, tcp: tcp)
            let state = TDSNegotiation(sent: encryption, setting: plan.encryption, trustsCertificate: plan.trustsServerCertificate, place: place,
                                       instance: instance)
            state.tlsOptions = plan.options(host: host, strict: false, queue: queue, trustFailure: trustFailure, checked: certificateChecked,
                                            validates: { [weak state] in state?.validates ?? true })
            let framer = NWProtocolFramer.Options(definition: TDSPreloginFramer.definition)
            framer[TDSPreloginFramer.negotiationKey] = state
            parameters.defaultProtocolStack.applicationProtocols.insert(framer, at: 0)
            negotiation = state
        }
        let connection: NWConnection
        if let forward = options.localForward, let listenerPort = NWEndpoint.Port(rawValue: forward.listenerPort),
           let sourcePort = NWEndpoint.Port(rawValue: forward.sourcePort) {
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: sourcePort)
            connection = NWConnection(host: .ipv4(.loopback), port: listenerPort, using: parameters)
        } else {
            options.proxy?.apply(to: parameters)
            connection = NWConnection(host: NWEndpoint.Host(options.address ?? host), port: endpointPort, using: parameters)
        }
        do {
            try await NetworkTransport.start(connection, queue: queue, timeout: options.connectTimeout)
        } catch {
            if let negotiation {
                if let failure = negotiation.failure {
                    switch failure {
                    case .notTDS:
                        throw DatabaseError.connection(message: "\(place) didn’t answer like a SQL Server. Check the host and port.")
                    case .unreadable(let reason):
                        throw DatabaseError.connection(message: "\(place) sent a PRELOGIN answer PuggleDB couldn’t read (\(reason)).")
                    case .instanceMismatch:
                        throw DatabaseError.configuration(message: "The SQL Server listening on \(place) isn’t the named instance in the connection’s settings. Check the port.")
                    }
                }
                switch negotiation.outcome {
                case .refused(let sentence)?:
                    throw DatabaseError.configuration(message: sentence)
                case .reconnectEncrypted?, .reconnectUnencrypted?:
                    throw TDSReconnect(outcome: negotiation.outcome ?? .reconnectEncrypted)
                default:
                    break
                }
            }
            switch error {
            case .cancelled:
                throw CancellationError()
            case .timedOut(let limit):
                if let negotiation, negotiation.wasSent, negotiation.response == nil, trustFailure.message == nil {
                    // TCP connected, but PRELOGIN went unanswered: what a server that takes only TDS 8.0 does.
                    throw DatabaseError.connection(
                        message: "\(place) took the connection but didn’t answer within \(limit.wholeSecondsText). It may take only strict encryption (TDS 8.0): choose Strict encryption, or check that it’s a SQL Server."
                    )
                }
                throw await NetworkTransport.describeOpenFailure(timeout: limit, place: place, target: HostAddress(host: host, port: port), trustFailure: trustFailure,
                                                                proxy: options.proxy)
            case .network(.posix(.EADDRINUSE)) where options.localForward != nil:
                throw LocalPortInUse()
            case .network(let failure):
                let described = NetworkTransport.describeOpenFailure(failure, place: place, host: host, trustFailure: trustFailure, proxy: options.proxy)
                guard trustFailure.message == nil else { throw described }
                throw Self.withAdvice(described, failure: failure, strict: isStrict, answered: negotiation?.response != nil)
            }
        }
        if options.mode.checksCertificate(negotiation?.outcome), !certificateChecked.value {
            connection.forceCancel()
            throw NetworkTransport.uncheckedCertificate(place: place)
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
        return TDSNetworkStream(connection: connection, place: place, tlsVersion: version, serverCertificate: certificate, prelogin: negotiation?.response)
    }

    /// A failed connect with what SQL Server’s encryption modes suggest: a server that closes a strict connection
    /// during the handshake predates TDS 8.0, and one that closes a TDS 7.x connection before answering PRELOGIN may
    /// take only strict ones.
    private static func withAdvice(_ error: DatabaseError, failure: NWError, strict: Bool, answered: Bool) -> DatabaseError {
        guard case .connection(let message) = error else { return error }
        let closedEarly: Bool = switch failure {
        case .tls(let status): [errSSLClosedAbort, errSSLClosedNoNotify, errSSLClosedGraceful, errSSLProtocol].contains(status)
        case .posix(let code): [.ECONNRESET, .ENOTCONN, .EPIPE, .ENODATA].contains(code)
        default: false
        }
        guard closedEarly else { return error }
        if strict {
            return .connection(message: message + " Strict encryption needs SQL Server 2022 or later, or Azure SQL; choose Mandatory encryption for older servers.")
        }
        if !answered {
            return .connection(message: message + " The server may take only strict encryption (TDS 8.0): choose Strict encryption.")
        }
        return error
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

// MARK: PRELOGIN and the TDS 7.x handshake

/// What the server answered to PRELOGIN, shared by the framer and the code that opened the connection.
///
/// `@unchecked Sendable`: `tlsOptions` is set before the connection starts and then only read by the framer, on the
/// connection’s queue; everything else is behind a lock.
final class TDSNegotiation: @unchecked Sendable {
    enum Failure: Sendable {
        /// The answer wasn’t TDS at all.
        case notTDS
        case unreadable(String)
        /// The server said the named instance asked for isn’t the one on this port.
        case instanceMismatch
    }

    private struct State: Sendable {
        var response: TDSPrelogin.Response?
        var outcome: TDSPrelogin.Outcome?
        var failure: Failure?
        var validates = true
        var wasSent = false
    }

    /// The ENCRYPTION value sent, the profile’s setting, and whether it trusts any certificate.
    let sent: TDSPrelogin.Encryption
    let setting: SQLServerEncryption
    let trustsCertificate: Bool
    let place: String
    /// The PRELOGIN packet the framer sends first.
    let preloginPacket: [UInt8]
    /// TLS to add above the framer when the server agrees.
    var tlsOptions = NWProtocolTLS.Options()
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(sent: TDSPrelogin.Encryption, setting: SQLServerEncryption, trustsCertificate: Bool, place: String, instance: String = "") {
        self.sent = sent
        self.setting = setting
        self.trustsCertificate = trustsCertificate
        self.place = place
        preloginPacket = TDSPackets.split(TDSPrelogin.request(encryption: sent, instance: instance), type: .prelogin, size: TDSPackets.initialSize)[0]
    }

    var response: TDSPrelogin.Response? { state.withLock { $0.response } }
    var outcome: TDSPrelogin.Outcome? { state.withLock { $0.outcome } }
    var failure: Failure? { state.withLock { $0.failure } }
    /// Whether the TLS that follows checks the certificate.
    var validates: Bool { state.withLock { $0.validates } }
    /// PRELOGIN went out: TCP connected.
    var wasSent: Bool { state.withLock { $0.wasSent } }

    func markSent() {
        state.withLock { $0.wasSent = true }
    }

    func record(response: TDSPrelogin.Response, outcome: TDSPrelogin.Outcome) {
        state.withLock { state in
            state.response = response
            state.outcome = outcome
            if case .encrypted(let validates) = outcome { state.validates = validates }
        }
    }

    func record(failure: Failure) {
        state.withLock { $0.failure = $0.failure ?? failure }
    }
}

/// Sends PRELOGIN when the connection starts and reads the answer, below every other protocol. When the server agrees
/// to encrypt, it adds TLS above itself and carries the handshake in PRELOGIN packets: the client’s flights go out as
/// one PRELOGIN message each (EOM on the last packet), the server’s come in the same way. When TLS sends its first
/// application data (LOGIN7), the handshake is over, and the framer passes bytes through in both directions.
final class TDSPreloginFramer: NWProtocolFramerImplementation {
    static let label = "TDS PRELOGIN"
    static let definition = NWProtocolFramer.Definition(implementation: TDSPreloginFramer.self)
    static let negotiationKey = "PuggleDB.tdsNegotiation"
    /// The largest PRELOGIN packet the handshake goes out in.
    static let handshakePacketSize = 4_096

    private enum Phase {
        case answering
        case handshaking
        case settled
    }

    private var phase = Phase.answering
    private var negotiation: TDSNegotiation?
    private var answer: [UInt8] = []
    private var pendingOutput: [UInt8] = []
    private var flight: [UInt8] = []
    private var afterChangeCipherSpec = false
    private var packetID: UInt8 = 1

    required init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        negotiation = framer.options[Self.negotiationKey] as? TDSNegotiation
        guard let negotiation else { return .ready }
        framer.writeOutput(data: Data(negotiation.preloginPacket))
        negotiation.markSent()
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        switch phase {
        case .answering: readAnswer(framer)
        case .handshaking: unwrap(framer)
        case .settled: 0
        }
    }

    /// The next whole TDS packet the framer holds, or nil (with how many bytes it needs) until it has arrived.
    private func nextPacket(_ framer: NWProtocolFramer.Instance) -> (packet: [UInt8]?, need: Int) {
        var header: [UInt8] = []
        _ = framer.parseInput(minimumIncompleteLength: TDSPackets.headerSize, maximumLength: TDSPackets.headerSize) { buffer, _ in
            if let buffer, buffer.count >= TDSPackets.headerSize { header = Array(buffer.prefix(TDSPackets.headerSize)) }
            return 0
        }
        guard header.count == TDSPackets.headerSize else { return (nil, TDSPackets.headerSize) }
        let length = Int(header[2]) << 8 | Int(header[3])
        guard length >= TDSPackets.headerSize else { return ([], 0) }
        var packet: [UInt8] = []
        let complete = framer.parseInput(minimumIncompleteLength: length, maximumLength: length) { buffer, _ in
            guard let buffer, buffer.count >= length else { return 0 }
            packet = Array(buffer.prefix(length))
            return length
        }
        guard complete, packet.count == length else { return (nil, length) }
        return (packet, 0)
    }

    private func readAnswer(_ framer: NWProtocolFramer.Instance) -> Int {
        guard let negotiation else { return 0 }
        while true {
            let (packet, need) = nextPacket(framer)
            guard let packet else { return need }
            guard packet.count >= TDSPackets.headerSize, packet[0] == TDSPacketType.tabularResult.rawValue || packet[0] == TDSPacketType.prelogin.rawValue else {
                return fail(framer, .notTDS)
            }
            answer += packet[TDSPackets.headerSize...]
            guard packet[1] & TDSPacketStatus.endOfMessage.rawValue != 0 else { continue }
            let response: TDSPrelogin.Response
            do {
                response = try TDSPrelogin.parse(answer)
            } catch {
                return fail(framer, .unreadable(error.reason))
            }
            guard response.instanceMatches else { return fail(framer, .instanceMismatch) }
            let outcome = TDSPrelogin.outcome(sent: negotiation.sent, answer: response.encryption, setting: negotiation.setting,
                                              trustsCertificate: negotiation.trustsCertificate, place: negotiation.place)
            negotiation.record(response: response, outcome: outcome)
            switch outcome {
            case .unencrypted:
                settle(framer)
            case .encrypted:
                do {
                    try framer.prependApplicationProtocol(options: negotiation.tlsOptions)
                } catch {
                    return fail(framer, .unreadable("TLS couldn’t start"))
                }
                phase = .handshaking
                framer.markReady()
            case .reconnectEncrypted, .reconnectUnencrypted, .refused:
                phase = .settled
                framer.markFailed(error: .posix(.ECONNABORTED))
            }
            return 0
        }
    }

    /// Hands the TLS records in the server’s PRELOGIN packets up to TLS.
    private func unwrap(_ framer: NWProtocolFramer.Instance) -> Int {
        while phase == .handshaking {
            let (packet, need) = nextPacket(framer)
            guard let packet else { return need }
            guard packet.count >= TDSPackets.headerSize, packet[0] == TDSPacketType.prelogin.rawValue || packet[0] == TDSPacketType.tabularResult.rawValue else {
                return fail(framer, .unreadable("a packet of type \(packet.first ?? 0) during the TLS handshake"))
            }
            let payload = packet[TDSPackets.headerSize...]
            if !payload.isEmpty {
                framer.deliverInput(data: Data(payload), message: NWProtocolFramer.Message(instance: framer), isComplete: false)
            }
        }
        return 0
    }

    /// Passes bytes through from now on, handing on any the framer already holds.
    private func settle(_ framer: NWProtocolFramer.Instance) {
        phase = .settled
        var pending = Data()
        _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 1 << 16) { buffer, _ in
            guard let buffer else { return 0 }
            pending = Data(buffer)
            return buffer.count
        }
        if !pending.isEmpty {
            framer.deliverInput(data: pending, message: NWProtocolFramer.Message(instance: framer), isComplete: false)
        }
        framer.passThroughInput()
        framer.passThroughOutput()
        framer.markReady()
    }

    private func fail(_ framer: NWProtocolFramer.Instance, _ failure: TDSNegotiation.Failure) -> Int {
        phase = .settled
        negotiation?.record(failure: failure)
        framer.markFailed(error: .posix(.EPROTO))
        return 0
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        guard phase == .handshaking else {
            try? framer.writeOutputNoCopy(length: messageLength)
            return
        }
        var bytes: [UInt8] = []
        _ = framer.parseOutput(minimumIncompleteLength: messageLength, maximumLength: messageLength) { buffer, _ in
            if let buffer { bytes = Array(buffer) }
            return buffer?.count ?? 0
        }
        pendingOutput += bytes
        while pendingOutput.count >= 5 {
            let type = pendingOutput[0]
            if type == 0x17 {
                // Application data: the handshake is over, so TLS records travel bare from here on, both ways.
                flush(framer)
                phase = .settled
                framer.passThroughInput()
                framer.passThroughOutput()
                framer.writeOutput(data: Data(pendingOutput))
                pendingOutput = []
                return
            }
            let length = Int(pendingOutput[3]) << 8 | Int(pendingOutput[4])
            guard pendingOutput.count >= 5 + length else { break }
            let record = Array(pendingOutput[0..<5 + length])
            pendingOutput.removeFirst(5 + length)
            flight += record
            switch type {
            case 0x14:
                afterChangeCipherSpec = true
            case 0x16 where afterChangeCipherSpec:
                // Finished, the record after ChangeCipherSpec, ends the flight.
                afterChangeCipherSpec = false
                flush(framer)
            case 0x16 where record.count > 5 && record[5] == 0x01:
                // ClientHello is a flight of its own.
                flush(framer)
            case 0x15:
                flush(framer)
            default:
                break
            }
        }
    }

    /// Sends the flight’s records as one PRELOGIN message.
    private func flush(_ framer: NWProtocolFramer.Instance) {
        guard !flight.isEmpty else { return }
        let room = Self.handshakePacketSize - TDSPackets.headerSize
        var offset = 0
        while offset < flight.count {
            let end = min(offset + room, flight.count)
            let status: TDSPacketStatus = end == flight.count ? .endOfMessage : []
            var packet = TDSPackets.header(type: TDSPacketType.prelogin.rawValue, status: status, length: TDSPackets.headerSize + end - offset, packetID: packetID)
            packet += flight[offset..<end]
            packetID = packetID &+ 1
            framer.writeOutput(data: Data(packet))
            offset = end
        }
        flight = []
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}

    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }

    func cleanup(framer: NWProtocolFramer.Instance) {}
}

// MARK: Tunnels

/// A stream through the session’s SSH tunnel: once the tunnel has ended, its failures say so.
final class TDSTunneledStream: TDSByteStream {
    private let inner: any TDSByteStream
    private let tunnel: SSHTunnel

    init(_ inner: any TDSByteStream, tunnel: SSHTunnel) {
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

/// Opens a session’s streams: directly, through its proxy, or through its SSH tunnel (the proxy then carries the SSH
/// connection instead).
struct TDSStreamOpener: Sendable {
    var proxy: ProxyOptions?
    var tunnel: SSHTunnel?

    /// A stream to `host` and `port` (at `address`, one of the host’s, when given), with the server’s PRELOGIN answer
    /// when the framer read it.
    func open(host: String, address: String? = nil, port: Int, mode: TDSStreamOptions.Mode,
              timeout: Duration?) async throws -> (stream: any TDSByteStream, prelogin: TDSPrelogin.Response?) {
        guard let tunnel else {
            let options = TDSStreamOptions(connectTimeout: timeout, mode: mode, proxy: proxy, address: address)
            let stream = try await TDSNetworkStream.open(host: host, port: port, options: options)
            return (stream, stream.prelogin)
        }
        let address = HostAddress(host: host, port: port)
        let stream = try await tunnel.forward(to: address, within: timeout) { forward in
            try await TDSNetworkStream.open(host: host, port: port, options: TDSStreamOptions(connectTimeout: timeout, mode: mode, proxy: nil, localForward: forward))
        }
        return (TDSTunneledStream(stream, tunnel: tunnel), stream.prelogin)
    }
}
