import CryptoKit
import Foundation
import Testing
@testable import PuggleDBKit

/// NTLM for SQL Server’s Windows sign-in: MD4 against RFC 1320, NTLMv2 against MS-NLMP 4.2.4, and the messages’
/// layout, the server’s timestamp, the MIC, service and channel bindings.
@Suite("SQL Server NTLM", .timeLimit(.minutes(1)))
struct TDSNTLMTests {
    @Test("MD4 matches RFC 1320’s test suite: catches a wrong round, shift or word order")
    func md4() {
        let vectors: [(String, String)] = [
            ("", "31d6cfe0d16ae931b73c59d7e0c089c0"),
            ("a", "bde52cb31de33e46245e05fbdbd6fb24"),
            ("abc", "a448017aaf21d8525fc10ae87aa6729d"),
            ("message digest", "d9130a8164549fe818874806e1c7014b"),
            ("abcdefghijklmnopqrstuvwxyz", "d79e1c308aa5bbcdeea8ed63df412da9"),
            ("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789", "043f8582f241db351ce627e153e7f0e4"),
            (String(repeating: "1234567890", count: 8), "e33b4ddc9c38f2199c3e7b164fcc0536"),
        ]
        for (input, expected) in vectors {
            #expect(Self.hex(MD4.hash(Array(input.utf8))) == expected, "MD4(\(input))")
        }
    }

    @Test("The NT hash and NTOWFv2 match MS-NLMP 4.2.2 and 4.2.4: catches the domain upper-cased with the user, or UTF-8 instead of UTF-16")
    func passwordHashes() {
        #expect(Self.hex(MD4.hash(NTLM.utf16("Password"))) == "a4f49c406510bdcab6824ee7c30fd852")
        #expect(Self.hex(NTLM.ntowfv2(password: "Password", user: "User", domain: "Domain")) == "0c868a403bfd7a93a3001ef22ef02e3f")
    }

    @Test("NTLMv2’s proof, session base key and LMv2 response match MS-NLMP 4.2.4: catches a wrong temp layout or key")
    func ntlmv2Vectors() throws {
        let key = NTLM.ntowfv2(password: "Password", user: "User", domain: "Domain")
        let serverChallenge: [UInt8] = [0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF]
        let clientChallenge = [UInt8](repeating: 0xAA, count: 8)
        let info = NTLM.encode([
            NTLM.AVPair(id: NTLM.AVPair.domainName, value: NTLM.utf16("Domain")),
            NTLM.AVPair(id: NTLM.AVPair.computerName, value: NTLM.utf16("Server")),
        ])
        let response = NTLM.ntlmv2Response(responseKey: key, serverChallenge: serverChallenge, clientChallenge: clientChallenge,
                                           time: [UInt8](repeating: 0, count: 8), targetInfo: info)
        #expect(Self.hex(response.proof) == "68cd0ab851e51c96aabc927bebef6a1c")
        #expect(Self.hex(response.sessionBaseKey) == "8de40ccadbc14a82f15cb0ad0de95ca3")
        #expect(Array(response.ntResponse.prefix(16)) == response.proof && response.ntResponse.count == 16 + 28 + info.count + 4)
        #expect(Self.hex(NTLM.lmv2Response(responseKey: key, serverChallenge: serverChallenge, clientChallenge: clientChallenge))
            == "86c35097ac9cec102554764a57cccc19aaaaaaaaaaaaaaaa")
    }

    @Test("NEGOTIATE carries PuggleDB’s flags and version and no domain or workstation: catches flags that ask for RC4 key exchange")
    func negotiate() {
        let message = NTLM.negotiate()
        #expect(Self.hex(message) == "4e544c4d5353500001000000058208a2000000002800000000000000280000000a0000000000000f")
        #expect(NTLM.clientFlags & NTLM.Flag.keyExchange == 0)
    }

    @Test("AUTHENTICATE answers a challenge with the server’s timestamp: zero LM response, MsvAvFlags with the MIC bit, the service’s name, the MIC over all three messages: catches a MIC computed over other bytes or the time taken from the Mac’s clock")
    func authenticateWithTimestamp() throws {
        let timestamp: [UInt8] = [0x00, 0x80, 0x3E, 0xD5, 0xDE, 0xB1, 0x9D, 0x01]
        let challengeBytes = Self.challenge(flags: 0xE289_8215, timestamp: timestamp)
        let challenge = try NTLM.challenge(challengeBytes)
        #expect(challenge.timestamp == timestamp && challenge.serverChallenge == Self.serverChallenge)
        let negotiate = NTLM.negotiate()
        let clientChallenge: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
        let credentials = NTLM.Credentials(user: "alice", domain: "PUGS", password: "Pug-Win-1")
        let message = try NTLM.authenticate(negotiate: negotiate, challenge: challenge, credentials: credentials, workstation: "MAC",
                                            servicePrincipal: "MSSQLSvc/sql.pugs.test:1433", channelBinding: nil, clientChallenge: clientChallenge,
                                            now: Date(timeIntervalSince1970: 1_800_000_000))
        let fields = Self.fields(message)
        #expect(Array(message[0..<8]) == NTLM.signature && NTLM.uint32(message, at: 8) == 3)
        let flags = NTLM.uint32(message, at: 60)
        #expect(flags & NTLM.Flag.unicode != 0 && flags & NTLM.Flag.keyExchange == 0 && flags & NTLM.Flag.oem == 0)
        #expect(fields.lm == [UInt8](repeating: 0, count: 24))
        #expect(TDSWireText.utf16(fields.domain) == "PUGS" && TDSWireText.utf16(fields.user) == "alice" && TDSWireText.utf16(fields.workstation) == "MAC")
        // The proof checks out with the account’s key, over the server’s challenge and the response’s own blob.
        let key = NTLM.ntowfv2(password: "Pug-Win-1", user: "alice", domain: "PUGS")
        let proof = Array(fields.nt.prefix(16))
        let blob = Array(fields.nt.dropFirst(16))
        #expect(NTLM.hmacMD5(key: key, data: Self.serverChallenge + blob) == proof)
        #expect(Array(blob[8..<16]) == timestamp && Array(blob[16..<24]) == clientChallenge)
        let pairs = try NTLM.avPairs(Array(blob[28...]))
        #expect(pairs.first { $0.id == NTLM.AVPair.flags }?.value == [2, 0, 0, 0])
        #expect(pairs.first { $0.id == NTLM.AVPair.targetName }.map { TDSWireText.utf16($0.value) } == "MSSQLSvc/sql.pugs.test:1433")
        #expect(!pairs.contains { $0.id == NTLM.AVPair.channelBindings })
        #expect(pairs.first { $0.id == NTLM.AVPair.timestamp }?.value == timestamp)
        // The MIC: HMAC-MD5 with the session key over NEGOTIATE, CHALLENGE and this message with its MIC zeroed.
        var zeroed = message
        zeroed.replaceSubrange(72..<88, with: [UInt8](repeating: 0, count: 16))
        let sessionKey = NTLM.hmacMD5(key: key, data: proof)
        #expect(Array(message[72..<88]) == NTLM.hmacMD5(key: sessionKey, data: negotiate + challengeBytes + zeroed))
    }

    @Test("Without the server’s timestamp, AUTHENTICATE sends an LMv2 response, the Mac’s time and no MIC: catches a MIC claimed without a timestamp")
    func authenticateWithoutTimestamp() throws {
        let challenge = try NTLM.challenge(Self.challenge(flags: 0xE289_8215, timestamp: nil))
        let now = Date(timeIntervalSince1970: 0)
        let clientChallenge = [UInt8](repeating: 0xAA, count: 8)
        let message = try NTLM.authenticate(negotiate: NTLM.negotiate(), challenge: challenge,
                                            credentials: NTLM.Credentials(user: "alice@pugs.test", domain: "", password: "Pug-Win-1"),
                                            workstation: "MAC", servicePrincipal: nil, channelBinding: nil, clientChallenge: clientChallenge, now: now)
        let fields = Self.fields(message)
        let key = NTLM.ntowfv2(password: "Pug-Win-1", user: "alice@pugs.test", domain: "")
        #expect(fields.lm == NTLM.lmv2Response(responseKey: key, serverChallenge: Self.serverChallenge, clientChallenge: clientChallenge))
        #expect(Array(message[72..<88]) == [UInt8](repeating: 0, count: 16))
        let blob = Array(fields.nt.dropFirst(16))
        #expect(Array(blob[8..<16]) == NTLM.fileTime(now) && NTLM.fileTime(now) == [0x00, 0x80, 0x3E, 0xD5, 0xDE, 0xB1, 0x9D, 0x01])
        let pairs = try NTLM.avPairs(Array(blob[28...]))
        #expect(!pairs.contains { $0.id == NTLM.AVPair.flags } && !pairs.contains { $0.id == NTLM.AVPair.targetName })
        #expect(TDSWireText.utf16(fields.domain).isEmpty && TDSWireText.utf16(fields.user) == "alice@pugs.test")
    }

    @Test("Channel bindings go in MsvAvChannelBindings as the MD5 of the bindings structure, and tls-server-end-point hashes the certificate with its signature’s algorithm: catches bindings left out or hashed raw")
    func channelBindings() throws {
        let data = Array("tls-server-end-point:".utf8) + [UInt8](repeating: 7, count: 32)
        var structure = [UInt8](repeating: 0, count: 16)
        structure += [UInt8(data.count), 0, 0, 0] + data
        let hash = NTLM.channelBindingHash(applicationData: data)
        #expect(hash == Array(Insecure.MD5.hash(data: structure)))
        let challenge = try NTLM.challenge(Self.challenge(flags: 0xE289_8215, timestamp: [1, 2, 3, 4, 5, 6, 7, 8]))
        let message = try NTLM.authenticate(negotiate: NTLM.negotiate(), challenge: challenge,
                                            credentials: NTLM.Credentials(user: "alice", domain: "PUGS", password: "x"), workstation: "MAC",
                                            servicePrincipal: nil, channelBinding: hash, clientChallenge: [UInt8](repeating: 1, count: 8), now: Date())
        let pairs = try NTLM.avPairs(Array(Self.fields(message).nt.dropFirst(16 + 28)))
        #expect(pairs.first { $0.id == NTLM.AVPair.channelBindings }?.value == hash)

        let certificate = try Self.fixtureCertificate()
        #expect(NTLM.signatureHash(ofCertificate: certificate) == .sha256)
        #expect(NTLM.tlsServerEndPoint(certificate: certificate) == Array("tls-server-end-point:".utf8) + Array(SHA256.hash(data: certificate)))
        // A made-up certificate signed with sha384WithRSAEncryption, then with ecdsa-with-SHA512.
        let tbs: [UInt8] = [0x30, 0x03, 0x02, 0x01, 0x01]
        let rsa384: [UInt8] = [0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0C, 0x05, 0x00]
        let ecdsa512: [UInt8] = [0x30, 0x0A, 0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x04]
        #expect(NTLM.signatureHash(ofCertificate: [0x30, UInt8(tbs.count + rsa384.count + 3)] + tbs + rsa384 + [0x03, 0x01, 0x00]) == .sha384)
        #expect(NTLM.signatureHash(ofCertificate: [0x30, UInt8(tbs.count + ecdsa512.count + 3)] + tbs + ecdsa512 + [0x03, 0x01, 0x00]) == .sha512)
        #expect(NTLM.signatureHash(ofCertificate: [0x01, 0x02]) == .sha256)
    }

    @Test("A malformed challenge is refused with a reason: catches reading past the message or answering another message type")
    func malformedChallenges() {
        var wrongType = Self.challenge(flags: 0xE289_8215, timestamp: nil)
        wrongType[8] = 1
        #expect(throws: NTLM.Failure.self) { try NTLM.challenge(wrongType) }
        #expect(throws: NTLM.Failure.self) { try NTLM.challenge(Array("NTLMSSQ".utf8) + [UInt8](repeating: 0, count: 48)) }
        var outside = Self.challenge(flags: 0xE289_8215, timestamp: nil)
        outside[44] = 0xF0
        #expect(throws: NTLM.Failure.self) { try NTLM.challenge(outside) }
        #expect(throws: NTLM.Failure.self) { try NTLM.avPairs([0x01, 0x00, 0x10, 0x00, 0x41]) }
        let noUnicode = try? NTLM.challenge(Self.challenge(flags: 0x0000_0202, timestamp: nil))
        #expect(throws: NTLM.Failure.self) {
            try NTLM.authenticate(negotiate: [], challenge: noUnicode!, credentials: NTLM.Credentials(user: "a", domain: "", password: ""), workstation: "",
                                  servicePrincipal: nil, channelBinding: nil, clientChallenge: [UInt8](repeating: 0, count: 8), now: Date())
        }
    }

    // MARK: Helpers

    /// Lowercase hex, as the specs print their vectors.
    static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static let serverChallenge: [UInt8] = [0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF]

    /// A CHALLENGE message as a Windows server writes one: target name PUGS, and target information naming the domain
    /// and server, with a timestamp when given.
    static func challenge(flags: UInt32, timestamp: [UInt8]?) -> [UInt8] {
        var pairs = [
            NTLM.AVPair(id: NTLM.AVPair.domainName, value: NTLM.utf16("PUGS")),
            NTLM.AVPair(id: NTLM.AVPair.computerName, value: NTLM.utf16("SQL1")),
            NTLM.AVPair(id: NTLM.AVPair.dnsDomainName, value: NTLM.utf16("pugs.test")),
        ]
        if let timestamp { pairs.append(NTLM.AVPair(id: NTLM.AVPair.timestamp, value: timestamp)) }
        let info = NTLM.encode(pairs)
        let name = NTLM.utf16("PUGS")
        var message = NTLM.signature
        func uint16(_ value: Int) { message += [UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF)] }
        func uint32(_ value: UInt32) { message += (0..<4).map { UInt8(truncatingIfNeeded: value >> UInt32(8 * $0)) } }
        uint32(2)
        uint16(name.count)
        uint16(name.count)
        uint32(56)
        uint32(flags)
        message += serverChallenge
        message += [UInt8](repeating: 0, count: 8)
        uint16(info.count)
        uint16(info.count)
        uint32(UInt32(56 + name.count))
        message += NTLM.version
        return message + name + info
    }

    /// The payload fields of an AUTHENTICATE message.
    static func fields(_ message: [UInt8]) -> (lm: [UInt8], nt: [UInt8], domain: [UInt8], user: [UInt8], workstation: [UInt8]) {
        func field(at offset: Int) -> [UInt8] {
            let length = Int(NTLM.uint16(message, at: offset))
            let start = Int(NTLM.uint32(message, at: offset + 4))
            return Array(message[start..<start + length])
        }
        return (field(at: 12), field(at: 20), field(at: 28), field(at: 36), field(at: 44))
    }

    /// The test TLS fixture’s server certificate (DER).
    static func fixtureCertificate() throws -> [UInt8] {
        let identity = try PGTestTLS.identity("server")
        var certificate: SecCertificate?
        SecIdentityCopyCertificate(identity, &certificate)
        return try #require(certificate.map { [UInt8](SecCertificateCopyData($0) as Data) })
    }
}
