import CryptoKit
import Foundation
import Testing
@testable import PuggleDBKit

/// The binary packet protocol: framing, padding, sequence numbers, and each cipher and MAC.
@Suite("SSH: packets")
struct SSHPacketTests {
    struct Suite: Sendable, CustomTestStringConvertible {
        var cipher: SSHCipher?
        var mac: SSHMAC?
        var testDescription: String { [cipher?.rawValue ?? "none", mac?.rawValue].compactMap { $0 }.joined(separator: " + ") }
    }

    static let suites: [Suite] = [
        Suite(cipher: nil, mac: nil),
        Suite(cipher: .aes256GCM), Suite(cipher: .aes128GCM), Suite(cipher: .chaCha20Poly1305),
        Suite(cipher: .aes256CTR, mac: .hmacSHA256ETM), Suite(cipher: .aes256CTR, mac: .hmacSHA512ETM),
        Suite(cipher: .aes128CTR, mac: .hmacSHA256), Suite(cipher: .aes128CTR, mac: .hmacSHA512),
    ]

    /// A sealer and an opener sharing fresh keys for `suite`.
    static func pair(_ suite: Suite) throws -> (SSHPacketSealer, SSHPacketOpener) {
        var sealer = SSHPacketSealer()
        var opener = SSHPacketOpener()
        guard let cipher = suite.cipher else { return (sealer, opener) }
        let key = secureRandomBytes(cipher.keySize), iv = secureRandomBytes(cipher.ivSize), macKey = secureRandomBytes(suite.mac?.keySize ?? 0)
        sealer.switchProtection(to: try SSHPacketProtection(cipher: cipher, mac: suite.mac, key: key, iv: iv, macKey: macKey), resettingSequenceNumber: false)
        opener.switchProtection(to: try SSHPacketProtection(cipher: cipher, mac: suite.mac, key: key, iv: iv, macKey: macKey), resettingSequenceNumber: false)
        return (sealer, opener)
    }

    @Test("Payloads of every size come back whole, with valid padding, whether bytes arrive at once or one at a time", arguments: suites)
    func roundTrip(_ suite: Suite) throws {
        var (sealer, opener) = try Self.pair(suite)
        var (wireSealer, wireOpener) = try Self.pair(suite)
        let sizes = [1, 2, 3, 4, 5, 15, 16, 17, 31, 32, 33, 100, 1000, 32_768, 100_000]
        var wire: [UInt8] = []
        for size in sizes {
            let payload = [UInt8(size % 251)] + secureRandomBytes(size - 1)
            let packet = sealer.seal(payload)
            let blockSize = suite.cipher?.blockSize ?? 8
            let lengthExcluded = suite.cipher.map { $0.isAuthenticated || suite.mac?.isEncryptThenMAC == true } ?? false
            let trailer = suite.cipher == nil ? 0 : (suite.mac?.tagSize ?? 16)
            #expect((packet.count - trailer - (lengthExcluded ? 4 : 0)) % blockSize == 0)
            opener.append(packet)
            #expect(try opener.next() == payload)
            wire += wireSealer.seal(payload)
        }
        #expect(opener.sequenceNumber == sealer.sequenceNumber)
        // The same payloads again, on a second pair of keys, delivered one byte at a time.
        var delivered: [[UInt8]] = []
        for byte in wire {
            wireOpener.append([byte])
            while let payload = try wireOpener.next() { delivered.append(payload) }
        }
        #expect(delivered.map(\.count) == sizes)
        #expect(wireOpener.bufferedCount == 0)
    }

    @Test("A changed byte anywhere in a packet, or a packet out of sequence, is never delivered: catches unauthenticated bytes reaching a channel",
          arguments: suites.filter { $0.cipher != nil })
    func tampering(_ suite: Suite) throws {
        let message = Array("a message the server sent".utf8)
        var probe = try Self.pair(suite).0
        let length = probe.seal(message).count
        for index in 0..<length {
            var (sealer, opener) = try Self.pair(suite)
            var packet = sealer.seal(message)
            packet[index] ^= 0x20
            opener.append(packet)
            // Refused, or (for a changed length) still waiting for bytes that never come: either way, not delivered.
            #expect((try? opener.next()) == nil)
        }
        var (sealer, opener) = try Self.pair(suite)
        _ = sealer.seal([1])
        opener.append(sealer.seal([2]))
        #expect((try? opener.next()) == nil)
    }

    @Test("Lengths over 256 KiB, under the minimum or off the block size are refused before anything is allocated for them")
    func hostileLengths() throws {
        func plain(_ length: UInt32, padding: UInt8 = 4) -> [UInt8] {
            var writer = SSHWriter()
            writer.writeUInt32(length)
            writer.writeByte(padding)
            return writer.bytes
        }
        for length: UInt32 in [0, 1, 4, 0x7FFF_FFFF, 0xFFFF_FFFF, 256 * 1024 + 4, 13] {
            var opener = SSHPacketOpener()
            opener.append(plain(length))
            #expect(throws: SSHPacketError.self) { _ = try opener.next() }
        }
        // Padding under 4 bytes, or covering the whole packet.
        for padding: UInt8 in [3, 12] {
            var opener = SSHPacketOpener()
            opener.append(plain(12, padding: padding) + [UInt8](repeating: 0, count: 11))
            #expect(throws: SSHPacketError.invalidPadding) { _ = try opener.next() }
        }
        // An empty payload.
        var opener = SSHPacketOpener()
        opener.append(plain(4, padding: 3) + [0, 0, 0])
        #expect(throws: SSHPacketError.self) { _ = try opener.next() }
    }

    @Test("Strict key exchange's reset starts sequence numbers again at zero, without changing the keys' traffic counts' meaning")
    func sequenceReset() throws {
        var sealer = SSHPacketSealer()
        for _ in 0..<5 { _ = sealer.seal([1]) }
        #expect(sealer.sequenceNumber == 5)
        sealer.switchProtection(to: .none, resettingSequenceNumber: true)
        #expect(sealer.sequenceNumber == 0)
        #expect(sealer.packetsWithKeys == 0)
        for _ in 0..<3 { _ = sealer.seal([1]) }
        sealer.switchProtection(to: .none, resettingSequenceNumber: false)
        #expect(sealer.sequenceNumber == 3)
    }

    @Test("Wire types: strings, name lists and mpints are read with every length checked")
    func wireTypes() throws {
        var writer = SSHWriter()
        writer.writeText("ssh-userauth")
        writer.writeNameList(["a", "b-c@example"])
        writer.writePositiveMPInt([0x80, 1])
        writer.writePositiveMPInt([0, 0, 5])
        writer.writePositiveMPInt([])
        var reader = SSHReader(writer.bytes)
        #expect(try reader.readText() == "ssh-userauth")
        #expect(try reader.readNameList() == ["a", "b-c@example"])
        #expect(try reader.readPositiveMPInt() == [0x80, 1])
        #expect(try reader.readPositiveMPInt() == [5])
        #expect(try reader.readPositiveMPInt() == [])
        #expect(reader.isAtEnd)
        // The mpint for 0x80 0x01 needs a leading zero.
        #expect(Array(writer.bytes[33..<40]) == [0, 0, 0, 3, 0, 0x80, 1])

        var tooLong = SSHReader([0, 0, 0, 9, 1, 2])
        #expect(throws: SSHWireError.self) { _ = try tooLong.readString() }
        var huge = SSHReader([0xFF, 0xFF, 0xFF, 0xFF])
        #expect(throws: SSHWireError.self) { _ = try huge.readString() }
        var negative = SSHReader([0, 0, 0, 1, 0x80])
        #expect(throws: SSHWireError.self) { _ = try negative.readPositiveMPInt() }
        var emptyName = SSHReader([0, 0, 0, 3, 0x61, 0x2C, 0x2C])
        #expect(throws: SSHWireError.self) { _ = try emptyName.readNameList() }
        var control = SSHReader([0, 0, 0, 2, 0x61, 0x0A])
        #expect(throws: SSHWireError.self) { _ = try control.readNameList() }
    }

    @Test("KEXINIT round-trips, and negotiation picks the client's first choice the server shares, never a pseudo-algorithm")
    func negotiation() throws {
        let client = SSHAlgorithmPreferences().keyExchangeInit(initial: true, strict: true)
        #expect(try SSHKeyExchangeInit(payload: client.payload) == client)
        var server = SSHKeyExchangeInit(cookie: [UInt8](repeating: 0, count: 16),
                                        keyExchange: ["ext-info-c", "kex-strict-c-v00@openssh.com", "ecdh-sha2-nistp384", "curve25519-sha256"],
                                        hostKey: ["rsa-sha2-256", "ssh-ed25519"],
                                        ciphers: ["aes128-ctr", "aes256-gcm@openssh.com"],
                                        macs: ["hmac-sha2-512"])
        let negotiated = try SSHNegotiatedAlgorithms(client: client, server: server)
        #expect(negotiated.keyExchange == .curve25519SHA256)
        #expect(negotiated.hostKey == "ssh-ed25519")
        #expect(negotiated.cipherClientToServer == .aes256GCM)
        #expect(negotiated.macClientToServer == nil)
        #expect(!negotiated.ignoresGuessedPacket)
        server.firstPacketFollows = true
        #expect(try SSHNegotiatedAlgorithms(client: client, server: server).ignoresGuessedPacket)
        server.keyExchange = ["ext-info-c", "kex-strict-c-v00@openssh.com"]
        #expect(throws: SSHError.self) { _ = try SSHNegotiatedAlgorithms(client: client, server: server) }
        server.keyExchange = ["curve25519-sha256"]
        server.compressionServerToClient = ["zlib@openssh.com"]
        #expect(throws: SSHError.noCommonAlgorithm(kind: "compression setting", serverOffers: ["zlib@openssh.com"])) {
            _ = try SSHNegotiatedAlgorithms(client: client, server: server)
        }
    }
}
