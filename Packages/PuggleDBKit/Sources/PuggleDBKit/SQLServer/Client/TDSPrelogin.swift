import Foundation

/// PRELOGIN, the first exchange on every connection: the client says which encryption it wants and the server answers
/// with its version and what it decided. In TDS 8.0 it travels inside TLS; before that it decides whether TLS follows.
enum TDSPrelogin {
    /// The ENCRYPTION option’s values.
    enum Encryption: UInt8, Hashable, Sendable {
        /// Encryption is available but off: only the login would be encrypted.
        case off = 0x00
        case on = 0x01
        case notSupported = 0x02
        case required = 0x03
    }

    private enum Option: UInt8 {
        case version = 0x00
        case encryption = 0x01
        case instance = 0x02
        case threadID = 0x03
        case mars = 0x04
        case traceID = 0x05
        case fedAuthRequired = 0x06
        case terminator = 0xFF
    }

    /// What the server answered.
    struct Response: Hashable, Sendable {
        /// The engine’s version: 16.0.4135 is SQL Server 2022; Azure answers 12.
        var majorVersion: Int
        var minorVersion: Int
        var build: Int
        /// The server’s ENCRYPTION answer, raw (a value PuggleDB doesn’t know stays as it came).
        var encryption: UInt8
        /// False when the server said the instance asked for isn’t the one listening on this port.
        var instanceMatches: Bool
        /// The server asked for Microsoft Entra ID’s FEDAUTH to be echoed (Azure only).
        var fedAuthRequired: Bool?

        /// The answer as one of the known values.
        var encryptionValue: Encryption? { Encryption(rawValue: encryption & 0x0F) }

        /// "16.0.4135".
        var versionText: String { "\(majorVersion).\(minorVersion).\(build)" }
    }

    /// The PRELOGIN payload (without the packet header): the option table, then each option’s data. `instance` is
    /// checked by the server when it isn’t empty; `fedAuthRequired` asks the server whether Entra ID is required.
    static func request(encryption: Encryption, instance: String = "", fedAuthRequired: Bool = true, traceID: [UInt8]? = nil) -> [UInt8] {
        var options: [(Option, [UInt8])] = [
            (.version, [1, 0, 0, 0, 0, 0]),
            (.encryption, [encryption.rawValue]),
            (.instance, Array(instance.utf8.filter { $0 != 0 }.prefix(255)) + [0]),
            (.threadID, [0, 0, 0, 0]),
            (.mars, [0]),
            (.traceID, traceID ?? randomTraceID()),
        ]
        if fedAuthRequired { options.append((.fedAuthRequired, [1])) }
        let tableLength = options.count * 5 + 1
        var writer = TDSWriter(capacity: 96)
        var dataOffset = tableLength
        for (option, data) in options {
            writer.uint8(option.rawValue)
            writer.uint16BE(UInt16(dataOffset))
            writer.uint16BE(UInt16(data.count))
            dataOffset += data.count
        }
        writer.uint8(Option.terminator.rawValue)
        for (_, data) in options { writer.raw(data) }
        return writer.bytes
    }

    /// Two random GUIDs and a sequence number of 0, which the server shows in its traces.
    private static func randomTraceID() -> [UInt8] {
        (0..<32).map { _ in UInt8.random(in: 0...255) } + [0, 0, 0, 0]
    }

    /// Reads the server’s answer. Throws for a table whose offsets fall outside the payload, a missing VERSION, or an
    /// ERROR token where the answer should be (a server too old for TDS 7).
    static func parse(_ payload: [UInt8]) throws(TDSProtocolError) -> Response {
        if payload.first == 0xAA {
            throw TDSProtocolError("an error instead of a PRELOGIN answer, which only servers older than SQL Server 7 send")
        }
        var reader = TDSByteReader(payload)
        var response = Response(majorVersion: 0, minorVersion: 0, build: 0, encryption: Encryption.notSupported.rawValue, instanceMatches: true)
        var sawVersion = false
        var sawEncryption = false
        while true {
            let token = try reader.uint8()
            if token == Option.terminator.rawValue { break }
            let offset = Int(try reader.uint16BE())
            let length = Int(try reader.uint16BE())
            guard offset + length <= payload.count else { throw TDSProtocolError("a PRELOGIN option outside the answer") }
            let data = Array(payload[offset..<offset + length])
            switch Option(rawValue: token) {
            case .version where data.count >= 4:
                response.majorVersion = Int(data[0])
                response.minorVersion = Int(data[1])
                response.build = Int(data[2]) << 8 | Int(data[3])
                sawVersion = true
            case .encryption where data.count >= 1:
                response.encryption = data[0]
                sawEncryption = true
            case .instance where data.count >= 1:
                response.instanceMatches = data[0] == 0
            case .fedAuthRequired where data.count >= 1:
                response.fedAuthRequired = data[0] == 1
            default:
                continue
            }
        }
        guard sawVersion else { throw TDSProtocolError("a PRELOGIN answer without the server’s version") }
        if !sawEncryption { response.encryption = Encryption.notSupported.rawValue }
        return response
    }

    // MARK: Negotiation

    /// What a connection does after PRELOGIN.
    enum Outcome: Hashable, Sendable {
        /// No TLS: the server has none, and the settings allow going on without it.
        case unencrypted
        /// TLS for everything, checking the certificate when `validates`.
        case encrypted(validates: Bool)
        /// The server offered TLS for the login alone, which PuggleDB can’t do: connect again asking for full
        /// encryption, without checking the certificate (the check login-only encryption would have had).
        case reconnectEncrypted
        /// The server can’t encrypt, though a connection asked for it because an earlier one found encryption wasn’t
        /// forced: connect again, asking afresh.
        case reconnectUnencrypted
        /// The settings and the server don’t agree: a sentence says why.
        case refused(String)
    }

    /// What to send in ENCRYPTION for a connection’s setting. Optional asks first whether the server forces
    /// encryption (OFF), unless an earlier connection found it doesn’t (`knownUnforced`).
    static func request(for encryption: SQLServerEncryption, knownUnforced: Bool) -> Encryption {
        switch encryption {
        case .mandatory: .on
        case .optional: knownUnforced ? .on : .off
        case .strict: .notSupported
        }
    }

    /// The table in MS-TDS 2.2.6.5 for what was sent and answered, with Optional’s retry instead of login-only
    /// encryption. The certificate is checked unless the settings trust it, and for Optional only when the server
    /// forces encryption.
    static func outcome(sent: Encryption, answer: UInt8, setting: SQLServerEncryption, trustsCertificate: Bool, place: String) -> Outcome {
        let answer = Encryption(rawValue: answer & 0x0F)
        switch setting {
        case .strict:
            return .encrypted(validates: true)
        case .mandatory:
            switch answer {
            case .on, .required: return .encrypted(validates: !trustsCertificate)
            case .off, .notSupported, nil:
                return .refused(
                    "\(place) doesn’t encrypt connections, and the connection’s settings need encryption. Give the server a certificate, or choose Optional encryption."
                )
            }
        case .optional:
            switch (sent, answer) {
            case (.off, .off): return .reconnectEncrypted
            case (.off, .required), (.off, .on): return .encrypted(validates: !trustsCertificate)
            case (.off, .notSupported): return .unencrypted
            case (.on, .on), (.on, .required): return .encrypted(validates: false)
            case (.on, .notSupported), (.on, .off): return .reconnectUnencrypted
            default:
                return .refused("\(place) answered the encryption question in a way PuggleDB doesn’t understand (\(answer.map { "\($0.rawValue)" } ?? "?")).")
            }
        }
    }
}

/// Servers found not to force encryption, by address, so Optional connections to them ask for full encryption at once
/// instead of asking twice.
enum TDSEncryptionMemory {
    private static let unforced = LockedValue<Set<String>>([])

    static func isUnforced(_ address: String) -> Bool {
        unforced.value.contains(address)
    }

    static func remember(unforced address: String) {
        unforced.withLock { _ = $0.insert(address) }
    }

    static func forget(_ address: String) {
        unforced.withLock { _ = $0.remove(address) }
    }
}
