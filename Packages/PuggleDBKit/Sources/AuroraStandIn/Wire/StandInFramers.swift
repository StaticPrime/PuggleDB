import Foundation
import Network
import os
import Security

// MySQL’s TLS starts in the middle of the connection: the server greets in plain text, the client answers with a short
// SSLRequest, and the TLS handshake follows on the same TCP connection. Network’s TLS can join a connection only while
// it’s still being set up, so these framers do the plain-text part themselves, add TLS above themselves, and only then
// say the connection is ready. Above them, the packets read the same with or without TLS.

// MARK: The server side

/// What the server-side framer needs for each connection: the greeting to send it, kept by the client’s address
/// (a listener’s connections share one framer configuration), and the TLS to start when a client asks.
final class StandInServerTLSContext: @unchecked Sendable {
    /// The server’s TLS, with the stand-in’s identity; nil to refuse TLS. Set up once and only read afterwards, which
    /// makes the class safe to share.
    let tls: NWProtocolTLS.Options?
    private let greetings = OSAllocatedUnfairLock<[String: [UInt8]]>(initialState: [:])

    init(tls: NWProtocolTLS.Options?) {
        self.tls = tls
    }

    /// Keeps the greeting packet (header included) for the connection from `endpoint`, until its framer starts.
    func register(_ greeting: [UInt8], for endpoint: NWEndpoint) {
        greetings.withLock { $0[StandInNetwork.key(of: endpoint)] = greeting }
    }

    /// The greeting kept for `endpoint`, forgotten as it’s handed out.
    func take(for endpoint: NWEndpoint?) -> [UInt8]? {
        greetings.withLock { $0.removeValue(forKey: StandInNetwork.key(of: endpoint)) }
    }

    /// Forgets a greeting that wasn’t handed out (the connection ended first), and the connection’s SSLRequest.
    func forget(_ endpoint: NWEndpoint) {
        greetings.withLock { _ = $0.removeValue(forKey: StandInNetwork.key(of: endpoint)) }
        sslRequests.withLock { _ = $0.removeValue(forKey: StandInNetwork.key(of: endpoint)) }
    }

    private let sslRequests = OSAllocatedUnfairLock<[String: [UInt8]]>(initialState: [:])

    /// Keeps the SSLRequest’s payload the client from `endpoint` sent before TLS: what MySQL takes the client’s
    /// capabilities, character set and largest packet from.
    func recordSSLRequest(_ payload: [UInt8], for endpoint: NWEndpoint?) {
        sslRequests.withLock { $0[StandInNetwork.key(of: endpoint)] = payload }
    }

    /// The SSLRequest the client from `endpoint` sent, forgotten as it’s handed out; nil without TLS.
    func takeSSLRequest(for endpoint: NWEndpoint) -> [UInt8]? {
        sslRequests.withLock { $0.removeValue(forKey: StandInNetwork.key(of: endpoint)) }
    }
}

/// The server side of MySQL’s start of TLS: sends the greeting kept for the connection, then reads the client’s first
/// packet. An SSLRequest is taken here and TLS is added above, so the next packet the connection reads is the client’s
/// real answer, over TLS, with sequence number 2; any other packet is handed on as it came (sequence number 1).
final class StandInServerFramer: NWProtocolFramerImplementation {
    static let label = "Aurora stand-in MySQL server"
    static let definition = NWProtocolFramer.Definition(implementation: StandInServerFramer.self)
    static let contextKey = "context"
    private var isSettled = false

    required init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        guard let context = framer.options[Self.contextKey] as? StandInServerTLSContext, let greeting = context.take(for: framer.remote) else {
            framer.markFailed(error: .posix(.ECONNABORTED))
            return .willMarkReady
        }
        framer.writeOutput(data: Data(greeting))
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        guard !isSettled else { return 0 }
        var first: [UInt8] = []
        _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 36) { buffer, _ in
            if let buffer { first = Array(buffer) }
            return 0
        }
        guard first.count >= 4 else { return 4 - first.count }
        let length = Int(first[0]) | Int(first[1]) << 8 | Int(first[2]) << 16
        guard length == 32 else {
            // A HandshakeResponse: no TLS.
            settle(framer)
            return 0
        }
        guard first.count == 36 else { return 36 - first.count }
        let flags = UInt32(first[4]) | UInt32(first[5]) << 8 | UInt32(first[6]) << 16 | UInt32(first[7]) << 24
        let context = framer.options[Self.contextKey] as? StandInServerTLSContext
        if flags & StandInCapabilities.ssl.rawValue != 0, let tls = context?.tls {
            _ = framer.parseInput(minimumIncompleteLength: 36, maximumLength: 36) { _, _ in 36 }
            context?.recordSSLRequest(Array(first[4...]), for: framer.remote)
            do {
                try framer.prependApplicationProtocol(options: tls)
            } catch {
                framer.markFailed(error: .posix(.EPROTO))
                return 0
            }
        }
        settle(framer)
        return 0
    }

    /// Passes bytes through from now on. Bytes the framer holds but didn’t take don’t pass through by themselves (the
    /// client’s TLS ClientHello often comes with its SSLRequest), so they’re handed on first.
    private func settle(_ framer: NWProtocolFramer.Instance) {
        isSettled = true
        StandInFraming.handOn(framer)
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        try? framer.writeOutputNoCopy(length: messageLength)
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}

// MARK: The client side

/// What the client-side framer and its connection share: the TLS to start when the server offers it, the greeting the
/// framer read, and the framer itself, which holds the connection after the greeting until the client knows what its
/// SSLRequest must say.
///
/// MySQL reads the client’s capabilities, character set and largest packet from the SSLRequest and doesn’t read them
/// again from the answer sent over TLS, so the SSLRequest must name exactly what the sign-in will use. The stand-in
/// learns that only from its own client’s answer, after its greeting went out, hence the wait.
final class StandInClientTLSMailbox: @unchecked Sendable {
    /// The client’s TLS; nil never to ask for it. Set up once and only read afterwards.
    let tls: NWProtocolTLS.Options?
    private let state = OSAllocatedUnfairLock(initialState: Held())
    /// The greeting, once the framer has read it (or the connection’s failure).
    let greeting = StandInLatch<StandInPacket>()

    /// What the framer left for the client.
    private struct Held: @unchecked Sendable {
        var framer: NWProtocolFramer.Instance?
        var packet: StandInPacket?
        var startedTLS = false
        var proceeded = false
    }

    init(tls: NWProtocolTLS.Options?) {
        self.tls = tls
    }

    /// The framer read the server’s first packet; the connection waits for `proceed`.
    func deliver(greeting packet: StandInPacket, framer: NWProtocolFramer.Instance) {
        state.withLock { held in
            held.framer = framer
            held.packet = packet
        }
        greeting.resolve(.success(packet))
    }

    /// Whether TLS was started after the greeting.
    var startedTLS: Bool { state.withLock { $0.startedTLS } }

    /// Lets the connection go on: with TLS, when the mailbox has it and the greeting offers it, after an SSLRequest
    /// naming `capabilities` (with `ssl`), `characterSet` and `maxPacketSize`; else in plain text. Returns whether TLS
    /// starts; the second call does nothing and returns the first’s answer.
    func proceed(capabilities: StandInCapabilities, characterSet: UInt8, maxPacketSize: UInt32) -> Bool {
        let (framer, packet, already, started) = state.withLock { held in (held.framer, held.packet, held.proceeded, held.startedTLS) }
        guard !already else { return started }
        guard let framer, let packet else { return false }
        let offersTLS = (try? StandInGreeting(payload: packet.payload))?.capabilities.contains(.ssl) ?? false
        let startsTLS = tls != nil && offersTLS
        state.withLock { held in
            held.proceeded = true
            held.startedTLS = startsTLS
        }
        let request = StandInPacket(sequence: packet.sequence &+ 1, payload: StandInSSLRequest(capabilities: capabilities, maxPacketSize: maxPacketSize,
                                                                                              characterSet: characterSet).payload)
        framer.async { [self] in
            if startsTLS, let tls {
                framer.writeOutput(data: Data(request.bytes))
                do {
                    try framer.prependApplicationProtocol(options: tls)
                } catch {
                    framer.markFailed(error: .posix(.EPROTO))
                    return
                }
            }
            StandInFraming.handOn(framer)
        }
        return startsTLS
    }
}

/// The client side of MySQL’s start of TLS: reads the server’s greeting into the mailbox and holds the connection until
/// the client calls `proceed`, which sends the SSLRequest and adds TLS above (or goes on in plain text). The connection
/// reads everything after the greeting, so its next packet to send has sequence number 2 with TLS and 1 without.
final class StandInClientFramer: NWProtocolFramerImplementation {
    static let label = "Aurora stand-in MySQL client"
    static let definition = NWProtocolFramer.Definition(implementation: StandInClientFramer.self)
    static let mailboxKey = "mailbox"
    private var hasGreeting = false

    required init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult { .willMarkReady }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        guard !hasGreeting else { return 0 }
        guard let mailbox = framer.options[Self.mailboxKey] as? StandInClientTLSMailbox else {
            framer.markFailed(error: .posix(.EINVAL))
            return 0
        }
        var header: [UInt8] = []
        _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 4) { buffer, _ in
            if let buffer { header = Array(buffer) }
            return 0
        }
        guard header.count == 4 else { return 4 - header.count }
        let total = 4 + (Int(header[0]) | Int(header[1]) << 8 | Int(header[2]) << 16)
        var whole: [UInt8] = []
        _ = framer.parseInput(minimumIncompleteLength: total, maximumLength: total) { buffer, _ in
            guard let buffer, buffer.count == total else { return 0 }
            whole = Array(buffer)
            return total
        }
        guard whole.count == total else { return 1 }
        hasGreeting = true
        mailbox.deliver(greeting: StandInPacket(sequence: whole[3], payload: Array(whole[4...])), framer: framer)
        return 0
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        try? framer.writeOutputNoCopy(length: messageLength)
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}

// MARK: Shared

enum StandInFraming {
    /// Hands on the bytes the framer holds, then passes everything through and marks the connection ready.
    static func handOn(_ framer: NWProtocolFramer.Instance) {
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

    /// TCP with the server framer on top, listening on a free port of 127.0.0.1.
    static func serverParameters(context: StandInServerTLSContext) -> NWParameters {
        let parameters = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.allowLocalEndpointReuse = true
        let framer = NWProtocolFramer.Options(definition: StandInServerFramer.definition)
        framer[StandInServerFramer.contextKey] = context
        parameters.defaultProtocolStack.applicationProtocols.insert(framer, at: 0)
        return parameters
    }

    /// TCP with the client framer on top, sharing `mailbox` with the connection.
    static func clientParameters(mailbox: StandInClientTLSMailbox) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        let framer = NWProtocolFramer.Options(definition: StandInClientFramer.definition)
        framer[StandInClientFramer.mailboxKey] = mailbox
        parameters.defaultProtocolStack.applicationProtocols.insert(framer, at: 0)
        return parameters
    }

    /// The server’s TLS: TLS 1.2 or later, showing `identity`.
    static func serverTLS(identity: SecIdentity) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let security = options.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        if let secIdentity = sec_identity_create(identity) {
            sec_protocol_options_set_local_identity(security, secIdentity)
        }
        return options
    }

    /// How a client side checks the server’s certificate.
    enum Verification: Sendable {
        /// Any certificate: the local MySQL servers behind the stand-in.
        case none
        /// A certificate for `serverName` (sent as SNI too) that chains to one of `anchors` only.
        case anchors([SecCertificate], serverName: String)
    }

    /// The client’s TLS: TLS 1.2 or later, checking the server as `verification` says.
    static func clientTLS(_ verification: Verification, queue: DispatchQueue) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let security = options.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        switch verification {
        case .none:
            sec_protocol_options_set_verify_block(security, { _, _, complete in complete(true) }, queue)
        case .anchors(let anchors, let serverName):
            sec_protocol_options_set_tls_server_name(security, serverName)
            let box = StandInCertificates(anchors)
            sec_protocol_options_set_verify_block(security, { _, trustReference, complete in
                let trust = sec_trust_copy_ref(trustReference).takeRetainedValue()
                SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, serverName as CFString))
                SecTrustSetAnchorCertificates(trust, box.certificates as CFArray)
                SecTrustSetAnchorCertificatesOnly(trust, true)
                var error: CFError?
                complete(SecTrustEvaluateWithError(trust, &error))
            }, queue)
        }
        return options
    }
}

/// Certificates to hand to a verify block.
///
/// `@unchecked Sendable`: `SecCertificate`s are immutable Core Foundation objects that may be used from any thread, kept
/// in a `let` array.
final class StandInCertificates: @unchecked Sendable {
    let certificates: [SecCertificate]

    init(_ certificates: [SecCertificate]) {
        self.certificates = certificates
    }

    /// Every certificate in PEM text.
    convenience init(pem: String) {
        var certificates: [SecCertificate] = []
        var rest = pem[...]
        while let begin = rest.range(of: "-----BEGIN CERTIFICATE-----"),
              let end = rest.range(of: "-----END CERTIFICATE-----", range: begin.upperBound..<rest.endIndex) {
            if let der = Data(base64Encoded: String(rest[begin.upperBound..<end.lowerBound]), options: .ignoreUnknownCharacters),
               let certificate = SecCertificateCreateWithData(nil, der as CFData) {
                certificates.append(certificate)
            }
            rest = rest[end.upperBound...]
        }
        self.init(certificates)
    }
}
