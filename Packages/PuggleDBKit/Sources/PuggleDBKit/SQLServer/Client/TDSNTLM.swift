import CryptoKit
import Foundation
import Security

// MARK: MD4

/// MD4 (RFC 1320), which NTLM’s password hash is still made with. CryptoKit has none, and the system’s is deprecated.
enum MD4 {
    /// The 16-byte digest of `message`.
    static func hash(_ message: [UInt8]) -> [UInt8] {
        var state: [UInt32] = [0x6745_2301, 0xEFCD_AB89, 0x98BA_DCFE, 0x1032_5476]
        var padded = message
        let bitLength = UInt64(message.count) &* 8
        padded.append(0x80)
        while padded.count % 64 != 56 { padded.append(0) }
        for index in 0..<8 { padded.append(UInt8(truncatingIfNeeded: bitLength >> UInt64(8 * index))) }
        var words = [UInt32](repeating: 0, count: 16)
        for block in stride(from: 0, to: padded.count, by: 64) {
            for index in 0..<16 {
                let offset = block + index * 4
                words[index] = UInt32(padded[offset]) | UInt32(padded[offset + 1]) << 8 | UInt32(padded[offset + 2]) << 16 | UInt32(padded[offset + 3]) << 24
            }
            var registers = state
            // Each round runs 16 steps over a, d, c, b in turn, with its own function, word order, shifts and constant.
            func round(_ function: (UInt32, UInt32, UInt32) -> UInt32, order: [Int], shifts: [UInt32], constant: UInt32) {
                for step in 0..<16 {
                    let target = (4 - step % 4) % 4
                    let mixed = registers[target] &+ function(registers[(target + 1) % 4], registers[(target + 2) % 4], registers[(target + 3) % 4])
                        &+ words[order[step]] &+ constant
                    let shift = shifts[step % 4]
                    registers[target] = mixed << shift | mixed >> (32 - shift)
                }
            }
            round({ ($0 & $1) | (~$0 & $2) }, order: Array(0..<16), shifts: [3, 7, 11, 19], constant: 0)
            round({ ($0 & $1) | ($0 & $2) | ($1 & $2) }, order: [0, 4, 8, 12, 1, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15], shifts: [3, 5, 9, 13],
                  constant: 0x5A82_7999)
            round({ $0 ^ $1 ^ $2 }, order: [0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15], shifts: [3, 9, 11, 15], constant: 0x6ED9_EBA1)
            for index in 0..<4 { state[index] = state[index] &+ registers[index] }
        }
        return state.flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> UInt32(8 * $0)) } }
    }
}

// MARK: NTLM

/// NTLM as MS-NLMP describes it, the parts a client signing in to SQL Server needs: the NEGOTIATE message, the server’s
/// CHALLENGE, and an AUTHENTICATE message with an NTLMv2 response. It never uses LM or NTLMv1, NTLM’s signing or
/// sealing (TLS protects the connection instead), or RC4 key exchange.
enum NTLM {
    /// The flags PuggleDB asks for: Unicode, the target’s name, NTLM, always-sign, extended session security, the
    /// version field, and 128- and 56-bit keys.
    static let clientFlags: UInt32 = 0xA208_8205
    /// The flags kept from the server’s when PuggleDB answers: its own, and what the server says about itself.
    static let answeredFlags: UInt32 = clientFlags | Flag.targetInfo | Flag.targetTypeDomain | Flag.targetTypeServer
    /// "NTLMSSP\0", which starts every message.
    static let signature: [UInt8] = Array("NTLMSSP".utf8) + [0]
    /// The version field: a client of version 10.0 speaking NTLM revision 15. Servers read it only for debugging.
    static let version: [UInt8] = [10, 0, 0, 0, 0, 0, 0, 0x0F]

    /// NegotiateFlags bits (MS-NLMP 2.2.2.5).
    enum Flag {
        static let unicode: UInt32 = 0x0000_0001
        static let oem: UInt32 = 0x0000_0002
        static let requestTarget: UInt32 = 0x0000_0004
        static let ntlm: UInt32 = 0x0000_0200
        static let alwaysSign: UInt32 = 0x0000_8000
        static let targetTypeDomain: UInt32 = 0x0001_0000
        static let targetTypeServer: UInt32 = 0x0002_0000
        static let extendedSessionSecurity: UInt32 = 0x0008_0000
        static let targetInfo: UInt32 = 0x0080_0000
        static let version: UInt32 = 0x0200_0000
        static let keyExchange: UInt32 = 0x4000_0000
    }

    /// One attribute-value pair of the target information (MS-NLMP 2.2.2.1).
    struct AVPair: Hashable, Sendable {
        var id: UInt16
        var value: [UInt8]

        static let endOfList: UInt16 = 0
        static let computerName: UInt16 = 1
        static let domainName: UInt16 = 2
        static let dnsComputerName: UInt16 = 3
        static let dnsDomainName: UInt16 = 4
        static let flags: UInt16 = 6
        static let timestamp: UInt16 = 7
        static let targetName: UInt16 = 9
        static let channelBindings: UInt16 = 10
    }

    /// MsvAvFlags’ bit saying the AUTHENTICATE message carries a MIC.
    static let micPresent: UInt32 = 0x0000_0002

    /// Why NTLM couldn’t go on.
    struct Failure: Error, Hashable, Sendable {
        var reason: String

        init(_ reason: String) {
            self.reason = reason
        }
    }

    /// What the server’s CHALLENGE message says, with its exact bytes for the MIC.
    struct Challenge: Hashable, Sendable {
        var flags: UInt32
        var serverChallenge: [UInt8]
        var targetInfo: [AVPair]
        var bytes: [UInt8]

        /// The server’s time (MsvAvTimestamp), when it sent one; servers since Windows Vista always do.
        var timestamp: [UInt8]? { targetInfo.first { $0.id == AVPair.timestamp && $0.value.count == 8 }?.value }
    }

    /// The account and password to sign in with. `domain` is empty for a user written `user@domain.example`.
    struct Credentials: Hashable, Sendable {
        var user: String
        var domain: String
        var password: String
    }

    // MARK: Messages

    /// The NEGOTIATE message: the client’s flags and version, with no domain or workstation (MS-NLMP 3.1.5.1.1).
    static func negotiate() -> [UInt8] {
        var message = signature
        append(UInt32(1), to: &message)
        append(clientFlags, to: &message)
        // DomainNameFields and WorkstationFields: empty, pointing at the end of the message.
        for _ in 0..<2 {
            append(UInt16(0), to: &message)
            append(UInt16(0), to: &message)
            append(UInt32(40), to: &message)
        }
        message += version
        return message
    }

    /// Reads a CHALLENGE message. Throws when it isn’t one, or its fields point outside it.
    static func challenge(_ bytes: [UInt8]) throws(Failure) -> Challenge {
        guard bytes.count >= 48, Array(bytes[0..<8]) == signature else { throw Failure("the server’s answer isn’t an NTLM message") }
        guard uint32(bytes, at: 8) == 2 else { throw Failure("the server sent NTLM message \(uint32(bytes, at: 8)) instead of a challenge") }
        let flags = uint32(bytes, at: 20)
        let serverChallenge = Array(bytes[24..<32])
        let infoLength = Int(uint16(bytes, at: 40))
        let infoOffset = Int(uint32(bytes, at: 44))
        var targetInfo: [AVPair] = []
        if infoLength > 0 {
            guard infoOffset >= 48, infoOffset + infoLength <= bytes.count else { throw Failure("the challenge’s target information lies outside it") }
            targetInfo = try avPairs(Array(bytes[infoOffset..<infoOffset + infoLength]))
        }
        return Challenge(flags: flags, serverChallenge: serverChallenge, targetInfo: targetInfo, bytes: bytes)
    }

    /// The pairs of a target information block, without its end marker.
    static func avPairs(_ bytes: [UInt8]) throws(Failure) -> [AVPair] {
        var pairs: [AVPair] = []
        var offset = 0
        while offset + 4 <= bytes.count {
            let id = uint16(bytes, at: offset)
            let length = Int(uint16(bytes, at: offset + 2))
            offset += 4
            if id == AVPair.endOfList { return pairs }
            guard offset + length <= bytes.count else { throw Failure("a target information pair runs past its end") }
            pairs.append(AVPair(id: id, value: Array(bytes[offset..<offset + length])))
            offset += length
        }
        throw Failure("the target information has no end")
    }

    /// Pairs as a target information block, ending with its end marker.
    static func encode(_ pairs: [AVPair]) -> [UInt8] {
        var bytes: [UInt8] = []
        for pair in pairs + [AVPair(id: AVPair.endOfList, value: [])] {
            append(pair.id, to: &bytes)
            append(UInt16(pair.value.count), to: &bytes)
            bytes += pair.value
        }
        return bytes
    }

    /// The AUTHENTICATE message answering `challenge` (MS-NLMP 3.1.5.1.2), with an NTLMv2 response.
    ///
    /// - The time is the server’s timestamp when it sent one (so the two clocks needn’t agree), else `now`.
    /// - With the server’s timestamp, the LM response is zeros and the message carries a MIC over all three messages,
    ///   flagged in MsvAvFlags.
    /// - `servicePrincipal` goes in MsvAvTargetName (service binding), and `channelBinding` (the MD5 of the TLS
    ///   channel’s bindings) in MsvAvChannelBindings; without one the pair is left out, as clients that can’t bind
    ///   leave it out.
    static func authenticate(negotiate: [UInt8], challenge: Challenge, credentials: Credentials, workstation: String, servicePrincipal: String?,
                             channelBinding: [UInt8]?, clientChallenge: [UInt8], now: Date) throws(Failure) -> [UInt8] {
        guard challenge.flags & Flag.unicode != 0 else { throw Failure("the server doesn’t take Unicode names") }
        let flags = challenge.flags & answeredFlags
        let serverTime = challenge.timestamp
        let withMIC = serverTime != nil
        var pairs = challenge.targetInfo.filter { ![AVPair.flags, AVPair.targetName, AVPair.channelBindings].contains($0.id) }
        var avFlags = challenge.targetInfo.first { $0.id == AVPair.flags && $0.value.count == 4 }.map { uint32($0.value, at: 0) } ?? 0
        if withMIC { avFlags |= micPresent }
        if avFlags != 0 {
            var value: [UInt8] = []
            append(avFlags, to: &value)
            pairs.append(AVPair(id: AVPair.flags, value: value))
        }
        if let servicePrincipal, !servicePrincipal.isEmpty { pairs.append(AVPair(id: AVPair.targetName, value: utf16(servicePrincipal))) }
        if let channelBinding, channelBinding.count == 16 { pairs.append(AVPair(id: AVPair.channelBindings, value: channelBinding)) }

        let responseKey = ntowfv2(password: credentials.password, user: credentials.user, domain: credentials.domain)
        let time = serverTime ?? fileTime(now)
        let response = ntlmv2Response(responseKey: responseKey, serverChallenge: challenge.serverChallenge, clientChallenge: clientChallenge, time: time,
                                      targetInfo: encode(pairs))
        let lmResponse = withMIC ? [UInt8](repeating: 0, count: 24)
            : lmv2Response(responseKey: responseKey, serverChallenge: challenge.serverChallenge, clientChallenge: clientChallenge)

        let domain = utf16(credentials.domain)
        let user = utf16(credentials.user)
        let host = utf16(workstation)
        let headerLength = 88
        var payload: [UInt8] = []
        var message = signature
        append(UInt32(3), to: &message)
        func field(_ bytes: [UInt8]) {
            append(UInt16(bytes.count), to: &message)
            append(UInt16(bytes.count), to: &message)
            append(UInt32(headerLength + payload.count), to: &message)
            payload += bytes
        }
        field(lmResponse)
        field(response.ntResponse)
        field(domain)
        field(user)
        field(host)
        // No encrypted random session key: without key exchange the exported key is the session base key.
        field([])
        append(flags, to: &message)
        message += version
        let micOffset = message.count
        message += [UInt8](repeating: 0, count: 16)
        message += payload
        if withMIC {
            let mic = hmacMD5(key: response.sessionBaseKey, data: negotiate + challenge.bytes + message)
            message.replaceSubrange(micOffset..<micOffset + 16, with: mic)
        }
        return message
    }

    // MARK: NTLMv2

    /// NTOWFv2: the HMAC-MD5, keyed with the password’s MD4, of the upper-cased user name and the domain as written.
    static func ntowfv2(password: String, user: String, domain: String) -> [UInt8] {
        hmacMD5(key: MD4.hash(utf16(password)), data: utf16(user.uppercased() + domain))
    }

    /// NTLMv2’s response and keys (MS-NLMP 3.3.2): NTProofStr, the response it starts, and the session base key.
    static func ntlmv2Response(responseKey: [UInt8], serverChallenge: [UInt8], clientChallenge: [UInt8], time: [UInt8], targetInfo: [UInt8])
        -> (proof: [UInt8], ntResponse: [UInt8], sessionBaseKey: [UInt8]) {
        let temp: [UInt8] = [0x01, 0x01] + [UInt8](repeating: 0, count: 6) + time + clientChallenge + [0, 0, 0, 0] + targetInfo + [0, 0, 0, 0]
        let proof = hmacMD5(key: responseKey, data: serverChallenge + temp)
        return (proof, proof + temp, hmacMD5(key: responseKey, data: proof))
    }

    /// LMv2’s response, for a server that sent no timestamp.
    static func lmv2Response(responseKey: [UInt8], serverChallenge: [UInt8], clientChallenge: [UInt8]) -> [UInt8] {
        hmacMD5(key: responseKey, data: serverChallenge + clientChallenge) + clientChallenge
    }

    static func hmacMD5(key: [UInt8], data: [UInt8]) -> [UInt8] {
        Array(HMAC<Insecure.MD5>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    /// A time as Windows writes it: 100-nanosecond ticks since 1601, little-endian.
    static func fileTime(_ date: Date) -> [UInt8] {
        let ticks = UInt64(max(0, (date.timeIntervalSince1970 * 10_000_000).rounded())) &+ 116_444_736_000_000_000
        return (0..<8).map { UInt8(truncatingIfNeeded: ticks >> UInt64(8 * $0)) }
    }

    /// 8 random bytes for the client challenge.
    static func randomChallenge() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 8)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            bytes = bytes.map { _ in UInt8.random(in: .min ... .max) }
        }
        return bytes
    }

    // MARK: Channel bindings

    /// MsvAvChannelBindings’ value: the MD5 of a `gss_channel_bindings_struct` with no addresses and `applicationData`.
    static func channelBindingHash(applicationData: [UInt8]) -> [UInt8] {
        var structure = [UInt8](repeating: 0, count: 16)
        append(UInt32(applicationData.count), to: &structure)
        structure += applicationData
        return Array(Insecure.MD5.hash(data: structure))
    }

    /// RFC 5929’s `tls-server-end-point` bindings for the server’s certificate (DER): its hash with the algorithm of
    /// its signature, SHA-256 when that’s MD5, SHA-1 or one PuggleDB can’t tell.
    static func tlsServerEndPoint(certificate: [UInt8]) -> [UInt8] {
        let prefix = Array("tls-server-end-point:".utf8)
        switch signatureHash(ofCertificate: certificate) {
        case .sha384: return prefix + Array(SHA384.hash(data: certificate))
        case .sha512: return prefix + Array(SHA512.hash(data: certificate))
        case .sha256: return prefix + Array(SHA256.hash(data: certificate))
        }
    }

    enum SignatureHash: Hashable, Sendable {
        case sha256
        case sha384
        case sha512
    }

    /// The hash in a certificate’s signature algorithm, read from its DER (Certificate ::= SEQUENCE { tbsCertificate,
    /// signatureAlgorithm, signature }).
    static func signatureHash(ofCertificate der: [UInt8]) -> SignatureHash {
        var offset = 0
        guard let outer = derHeader(der, at: &offset), outer.tag == 0x30 else { return .sha256 }
        guard let tbs = derHeader(der, at: &offset), tbs.tag == 0x30 else { return .sha256 }
        offset += tbs.length
        guard let algorithm = derHeader(der, at: &offset), algorithm.tag == 0x30, let oid = derHeader(der, at: &offset), oid.tag == 0x06,
              offset + oid.length <= der.count else { return .sha256 }
        let identifier = Array(der[offset..<offset + oid.length])
        let rsa: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01]
        let ecdsa: [UInt8] = [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03]
        switch identifier {
        case rsa + [0x0C], ecdsa + [0x03]: return .sha384
        case rsa + [0x0D], ecdsa + [0x04]: return .sha512
        default: return .sha256
        }
    }

    /// A DER element’s tag and length, moving `offset` to its contents.
    private static func derHeader(_ bytes: [UInt8], at offset: inout Int) -> (tag: UInt8, length: Int)? {
        guard offset + 2 <= bytes.count else { return nil }
        let tag = bytes[offset]
        var length = Int(bytes[offset + 1])
        offset += 2
        if length & 0x80 != 0 {
            let count = length & 0x7F
            guard count >= 1, count <= 4, offset + count <= bytes.count else { return nil }
            length = bytes[offset..<offset + count].reduce(0) { $0 << 8 | Int($1) }
            offset += count
        }
        return (tag, length)
    }

    // MARK: Bytes

    static func utf16(_ text: String) -> [UInt8] {
        text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
    }

    private static func append(_ value: UInt16, to bytes: inout [UInt8]) {
        bytes += [UInt8(value & 0xFF), UInt8(value >> 8)]
    }

    private static func append(_ value: UInt32, to bytes: inout [UInt8]) {
        bytes += (0..<4).map { UInt8(truncatingIfNeeded: value >> UInt32(8 * $0)) }
    }

    static func uint16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    static func uint32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[offset + $1]) << UInt32(8 * $1) }
    }
}

// MARK: The sign-in conversation

/// A Windows sign-in conversation (NTLM or Kerberos) as LOGIN7’s SSPI field and SSPI messages carry it: the first
/// token goes in LOGIN7, and each token the server sends back is answered until it accepts the sign-in.
protocol TDSSSPIContext: AnyObject, Sendable {
    /// What sentences call the sign-in: "NTLM", "Kerberos".
    var mechanism: String { get }
    /// The first token, for LOGIN7.
    func initialToken() async throws -> [UInt8]
    /// The answer to the server’s next token, or nil when there’s nothing to send.
    func respond(to token: [UInt8]) async throws -> [UInt8]?
}

/// NTLM for one connection: NEGOTIATE in LOGIN7, then AUTHENTICATE answering the server’s CHALLENGE.
///
/// `@unchecked Sendable`: one sign-in uses it, one step after another.
final class TDSNTLMContext: TDSSSPIContext, @unchecked Sendable {
    let mechanism = "NTLM"
    private let credentials: NTLM.Credentials
    private let workstation: String
    private let servicePrincipal: String?
    private let channelBinding: [UInt8]?
    private let place: String
    private var negotiateMessage: [UInt8]?
    private var answered = false

    /// - Parameters:
    ///   - servicePrincipal: `MSSQLSvc/host:port`, for service binding.
    ///   - channelBinding: the TLS channel’s bindings hashed for MsvAvChannelBindings, when the connection can give them.
    init(credentials: NTLM.Credentials, workstation: String, servicePrincipal: String?, channelBinding: [UInt8]?, place: String) {
        self.credentials = credentials
        self.workstation = workstation
        self.servicePrincipal = servicePrincipal
        self.channelBinding = channelBinding
        self.place = place
    }

    func initialToken() async throws -> [UInt8] {
        let message = NTLM.negotiate()
        negotiateMessage = message
        return message
    }

    func respond(to token: [UInt8]) async throws -> [UInt8]? {
        guard let negotiateMessage, !answered else {
            throw DatabaseError.connection(message: "\(place) sent NTLM more than one challenge, so PuggleDB stopped signing in.")
        }
        answered = true
        do throws(NTLM.Failure) {
            let challenge = try NTLM.challenge(token)
            return try NTLM.authenticate(negotiate: negotiateMessage, challenge: challenge, credentials: credentials, workstation: workstation,
                                         servicePrincipal: servicePrincipal, channelBinding: channelBinding, clientChallenge: NTLM.randomChallenge(),
                                         now: Date())
        } catch {
            throw DatabaseError.connection(message: "\(place) answered the NTLM sign-in in a way PuggleDB couldn’t follow (\(error.reason)).")
        }
    }

    /// The channel bindings NTLM can carry on this stream. SQL Server binds TDS 7.x connections (TLS 1.2 inside
    /// PRELOGIN) to `tls-unique`, which Network.framework doesn’t expose, so those carry none; a strict connection with
    /// TLS 1.3, where `tls-unique` doesn’t exist, carries `tls-server-end-point` from the server’s certificate.
    static func channelBinding(for stream: any TDSByteStream, strict: Bool) -> [UInt8]? {
        guard strict, stream.tlsVersion == "TLS 1.3", let certificate = stream.serverCertificate else { return nil }
        return NTLM.channelBindingHash(applicationData: NTLM.tlsServerEndPoint(certificate: certificate))
    }
}
