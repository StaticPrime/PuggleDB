import Foundation
import Network
import os
import Security

// Redshift's TLS starts as PostgreSQL's does: the client opens in plain text with an 8-byte SSLRequest, the server
// answers one byte, `S` to go on with TLS or `N` to go on without, and the TLS handshake follows on the same TCP
// connection. Network's TLS can join a connection only while it's being set up, so a framer reads those first bytes
// itself, answers them, adds TLS above itself when the client asked for it, and only then says the connection is ready.
// Above it, the startup message reads the same with or without TLS.

/// What one listener's start framers share with its sessions: the TLS to start when a client asks (nil to answer `N`),
/// and which connections started it.
final class RedshiftStandInTLSContext: @unchecked Sendable {
    /// The server's TLS with the stand-in's identity; nil to refuse TLS. Set up once and only read afterwards, which
    /// makes the class safe to share.
    let tls: NWProtocolTLS.Options?
    private let secured = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    init(tls: NWProtocolTLS.Options?) {
        self.tls = tls
    }

    /// The connection from `endpoint` started TLS.
    func markSecured(_ endpoint: NWEndpoint?) {
        _ = secured.withLock { $0.insert(RedshiftStandInNetwork.key(of: endpoint)) }
    }

    /// Whether the connection from `endpoint` started TLS, forgotten as it's asked.
    func takeSecured(_ endpoint: NWEndpoint?) -> Bool {
        secured.withLock { $0.remove(RedshiftStandInNetwork.key(of: endpoint)) != nil }
    }
}

/// The server side of the start of a connection: answers SSLRequest (`S` and TLS above, or `N`) and GSSENCRequest
/// (always `N`), as many as come, and closes a connection that starts TLS without asking (direct TLS, which Redshift
/// isn't known to take). The first other message (a startup message, a CancelRequest) is handed on as it came.
final class RedshiftStandInStartFramer: NWProtocolFramerImplementation {
    static let label = "Redshift stand-in start"
    static let definition = NWProtocolFramer.Definition(implementation: RedshiftStandInStartFramer.self)
    static let contextKey = "context"
    private var isSettled = false

    required init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult { .willMarkReady }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        while !isSettled {
            var head: [UInt8] = []
            _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 8) { buffer, _ in
                if let buffer { head = Array(buffer) }
                return 0
            }
            if head.first == 0x16 {
                // A TLS record where a length belongs: direct TLS.
                framer.markFailed(error: .posix(.ECONNABORTED))
                return 0
            }
            guard head.count >= 8 else { return 8 - head.count }
            let length = Int32(bitPattern: UInt32(head[0]) << 24 | UInt32(head[1]) << 16 | UInt32(head[2]) << 8 | UInt32(head[3]))
            let code = Int32(bitPattern: UInt32(head[4]) << 24 | UInt32(head[5]) << 16 | UInt32(head[6]) << 8 | UInt32(head[7]))
            guard length == 8, code == RedshiftStandInRequestCode.sslRequest || code == RedshiftStandInRequestCode.gssEncryptionRequest else {
                settle(framer)
                return 0
            }
            _ = framer.parseInput(minimumIncompleteLength: 8, maximumLength: 8) { _, _ in 8 }
            let context = framer.options[Self.contextKey] as? RedshiftStandInTLSContext
            if code == RedshiftStandInRequestCode.sslRequest, let tls = context?.tls {
                framer.writeOutput(data: Data([UInt8(ascii: "S")]))
                context?.markSecured(framer.remote)
                do {
                    try framer.prependApplicationProtocol(options: tls)
                } catch {
                    framer.markFailed(error: .posix(.EPROTO))
                    return 0
                }
                settle(framer)
                return 0
            }
            framer.writeOutput(data: Data([UInt8(ascii: "N")]))
        }
        return 0
    }

    /// Passes bytes through from now on. Bytes the framer holds but didn't take don't pass through by themselves (a
    /// client's TLS ClientHello often comes with its SSLRequest), so they're handed on first.
    private func settle(_ framer: NWProtocolFramer.Instance) {
        isSettled = true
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

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        try? framer.writeOutputNoCopy(length: messageLength)
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}

    /// TCP with the start framer on top, listening on a free port of 127.0.0.1.
    static func listenerParameters(context: RedshiftStandInTLSContext) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.allowLocalEndpointReuse = true
        let framer = NWProtocolFramer.Options(definition: definition)
        framer[contextKey] = context
        parameters.defaultProtocolStack.applicationProtocols.insert(framer, at: 0)
        return parameters
    }

    /// The server's TLS: TLS 1.2 or later, showing `identity`.
    static func serverTLS(identity: SecIdentity) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let security = options.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        if let secIdentity = sec_identity_create(identity) {
            sec_protocol_options_set_local_identity(security, secIdentity)
        }
        return options
    }
}

/// The fronts' TLS identity, read from its PKCS #12 file into memory only (never into a keychain), and the PEM of the
/// CA certificate that issued it, for clients to trust.
///
/// `@unchecked Sendable`: it holds a `SecIdentity` and `SecCertificate`s, immutable Core Foundation objects that the
/// Security framework allows using from any thread, in `let`s.
final class RedshiftStandInIdentity: @unchecked Sendable {
    let identity: SecIdentity
    /// The PEM of the file's self-signed CA certificate; empty when it holds none.
    let caPEM: String

    /// Reads the file at `path`. Throws a sentence when it can't be opened.
    static func load(pkcs12Path path: String, password: String) throws -> RedshiftStandInIdentity {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw RedshiftStandInSetupError("The stand-in’s identity file \(url.path) couldn’t be read: \(error.localizedDescription)")
        }
        return try RedshiftStandInIdentity(pkcs12: data, password: password, name: url.lastPathComponent)
    }

    init(pkcs12 data: Data, password: String, name: String = "The identity") throws {
        guard #available(macOS 15, *) else {
            throw RedshiftStandInSetupError("The stand-in needs macOS 15 or later, which reads TLS identities into memory without a keychain.")
        }
        let options: [String: Any] = [kSecImportExportPassphrase as String: password, kSecImportToMemoryOnly as String: true]
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess else {
            let reason = (SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)"
            throw RedshiftStandInSetupError("\(name) couldn’t be opened as a PKCS #12 file (\(reason)).")
        }
        guard let entries = items as? [[String: Any]],
              let entry = entries.first(where: { $0[kSecImportItemIdentity as String] != nil }),
              let value = entry[kSecImportItemIdentity as String] as CFTypeRef?,
              CFGetTypeID(value) == SecIdentityGetTypeID() else {
            throw RedshiftStandInSetupError("\(name) holds no certificate with its private key.")
        }
        // Checked just above: the value's Core Foundation type is SecIdentity.
        identity = unsafeDowncast(value, to: SecIdentity.self)
        let chain = (entry[kSecImportItemCertChain as String] as? [SecCertificate]) ?? []
        caPEM = chain.first(where: Self.isSelfSigned).map(Self.pem) ?? ""
    }

    private static func isSelfSigned(_ certificate: SecCertificate) -> Bool {
        guard let subject = SecCertificateCopyNormalizedSubjectSequence(certificate),
              let issuer = SecCertificateCopyNormalizedIssuerSequence(certificate) else { return false }
        return (subject as Data) == (issuer as Data)
    }

    /// The certificate as PEM, 64 characters a line.
    static func pem(_ certificate: SecCertificate) -> String {
        let base64 = (SecCertificateCopyData(certificate) as Data).base64EncodedString()
        var lines: [Substring] = []
        var rest = base64[...]
        while !rest.isEmpty {
            lines.append(rest.prefix(64))
            rest = rest.dropFirst(64)
        }
        return "-----BEGIN CERTIFICATE-----\n" + lines.joined(separator: "\n") + "\n-----END CERTIFICATE-----\n"
    }
}

/// Why the stand-in couldn't start or set its server up, in a sentence.
public struct RedshiftStandInSetupError: Error, LocalizedError, CustomStringConvertible, Sendable {
    public var message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
    public var description: String { message }
}
