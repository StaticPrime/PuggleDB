import CryptoKit
import Foundation
import Testing
@testable import PuggleDBKit

/// Hex text to bytes, for test vectors. Spaces and colons are ignored.
func hexBytes(_ text: String) -> [UInt8] {
    let digits = Array(text.utf8.filter { $0 != UInt8(ascii: " ") && $0 != UInt8(ascii: ":") && $0 != UInt8(ascii: "\n") })
    return stride(from: 0, to: digits.count, by: 2).map { UInt8(String(decoding: digits[$0..<$0 + 2], as: UTF8.self), radix: 16)! }
}

/// ChaCha20 and Poly1305 against RFC 8439's vectors, and SSH's chacha20-poly1305@openssh.com built on them.
@Suite("SSH: ChaCha20 and Poly1305")
struct ChaChaPolyTests {
    static let key = hexBytes("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")

    @Test("The block function matches RFC 8439 section 2.3.2: catches a wrong round order or state layout")
    func block() {
        let block = ChaCha20.block(key: Self.key, nonce: hexBytes("000000090000004a00000000"), counter: 1)
        #expect(block == hexBytes("""
            10f1e7e4d13b5915500fdd1fa32071c4c7d1f4c733c068030422aa9ac3d46c4e\
            d2826446079faa0914c2d705d98b02a2b5129cd1de164eb9cbd083e8a2503c4e
            """))
    }

    @Test("Encryption matches RFC 8439 section 2.4.2, across block boundaries: catches a counter that doesn't advance")
    func encryption() {
        var data = Array("Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.".utf8)
        ChaCha20.xor(&data, key: Self.key, nonce: hexBytes("000000000000004a00000000"), counter: 1)
        #expect(data == hexBytes("""
            6e2e359a2568f98041ba0728dd0d6981e97e7aec1d4360c20a27afccfd9fae0b\
            f91b65c5524733ab8f593dabcd62b3571639d624e65152ab8f530c359f0861d8\
            07ca0dbf500d6a6156a38e088a22b65e52bc514d16ccf806818ce91ab7793736\
            5af90bbf74a35be6b40b8eedf2785e42874d
            """))
    }

    @Test("Poly1305 matches RFC 8439 section 2.5.2: catches a wrong clamp or a missed final carry")
    func poly1305() {
        let key = hexBytes("85d6be7857556d337f4452fe42d506a80103808afb0db2fd4abff6af4149f51b")
        #expect(Poly1305.tag(for: Array("Cryptographic Forum Research Group".utf8), key: key) == hexBytes("a8061dc1305136c6c22b8baf0c0127a9"))
    }

    @Test("Poly1305 handles the edge values where h wraps past p, and empty messages: catches an unreduced tag")
    func poly1305Edges() {
        // In the style of RFC 8439 appendix A.3, with tags confirmed by an independent implementation.
        #expect(Poly1305.tag(for: [UInt8](repeating: 0, count: 64), key: [UInt8](repeating: 0, count: 32)) == [UInt8](repeating: 0, count: 16))
        let allOnes = hexBytes("ffffffffffffffffffffffffffffffff")
        // (2^129 - 1) · 2 mod (2^130 - 5) is 3; with s = 2^128 - 1 the tag wraps to 2.
        #expect(Poly1305.tag(for: allOnes, key: hexBytes("0200000000000000000000000000000000000000000000000000000000000000")) == hexBytes("03000000000000000000000000000000"))
        #expect(Poly1305.tag(for: allOnes, key: hexBytes("02000000000000000000000000000000ffffffffffffffffffffffffffffffff")) == hexBytes("02000000000000000000000000000000"))
        // h lands exactly on p, which must reduce to zero.
        let reachesP = allOnes + hexBytes("fbfefefefefefefefefefefefefefefe") + [UInt8](repeating: 1, count: 16)
        #expect(Poly1305.tag(for: reachesP, key: hexBytes("0100000000000000000000000000000000000000000000000000000000000000")) == [UInt8](repeating: 0, count: 16))
        #expect(Poly1305.tag(for: [], key: hexBytes("0200000000000000000000000000000000000000000000000000000000000000")) == [UInt8](repeating: 0, count: 16))
    }

    @Test("The Poly1305 key comes from block 0 of ChaCha20, as RFC 8439 section 2.6.2 shows")
    func polyKeyGeneration() {
        let key = hexBytes("808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f")
        let block = ChaCha20.block(key: key, nonce: hexBytes("000000000001020304050607"), counter: 0)
        #expect(Array(block[0..<32]) == hexBytes("8ad5a08b905f81cc815040274ab29471a833b637e3fd0da508dbb8e2fdd1a646"))
    }

    @Test("SSH's nonce is four zero bytes, then the sequence number big-endian: catches a little-endian sequence number")
    func sshNonce() {
        #expect(ChaCha20.sshNonce(sequenceNumber: 0x0102_0304) == [0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4])
    }
}

/// AES in counter mode through CommonCrypto, as RFC 4344 uses it.
@Suite("SSH: AES-CTR")
struct AESCounterModeTests {
    static let key = hexBytes("2b7e151628aed2a6abf7158809cf4f3c")

    @Test("CTR matches SP 800-38A F.5.1, continued across calls: catches a stream restarted for each packet")
    func standardVector() throws {
        let cipher = try AESCounterMode(key: Self.key, counter: hexBytes("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff"))
        var first = hexBytes("6bc1bee22e409f96e93d7e117393172a")
        var second = hexBytes("ae2d8a571e03ac9c9eb76fac45af8e51")
        cipher.apply(&first, range: 0..<16)
        cipher.apply(&second, range: 0..<16)
        #expect(first == hexBytes("874d6191b620e3261bef6864990db6ce"))
        #expect(second == hexBytes("9806f66b7970fdff8617187bb9fffdff"))
    }

    @Test("The counter carries through all 128 bits and wraps to zero: catches a 64-bit counter")
    func counterWraps() throws {
        var carried = [UInt8](repeating: 0, count: 48)
        try AESCounterMode(key: Self.key, counter: hexBytes("0000000000000000ffffffffffffffff")).apply(&carried, range: 0..<48)
        #expect(carried == hexBytes("ef8737b783c4fa88e687ee9467073f6edc0a3bc38609c26f6f2a63a39cf7ee93c5eb9614bd235873ff3771254315047c"))
        var wrapped = [UInt8](repeating: 0, count: 48)
        try AESCounterMode(key: Self.key, counter: hexBytes("ffffffffffffffffffffffffffffffff")).apply(&wrapped, range: 0..<48)
        #expect(wrapped == hexBytes("8af2860142f786f409307c1a3f7eaaac7df76b0c1ab899b33e42f047b91b546f57127d4034b1bebfaef466b9c7726fc6"))
    }

    @Test("GCM's invocation counter is the nonce's last 8 bytes and leaves the first 4 alone: catches a carry into the fixed field")
    func gcmNonce() {
        #expect(SSHPacketProtection.nextGCMNonce(hexBytes("000000010000000000000005")) == hexBytes("000000010000000000000006"))
        #expect(SSHPacketProtection.nextGCMNonce(hexBytes("0000000100000000ffffffff")) == hexBytes("000000010000000100000000"))
        #expect(SSHPacketProtection.nextGCMNonce(hexBytes("12345678ffffffffffffffff")) == hexBytes("123456780000000000000000"))
    }
}

/// Blowfish and bcrypt_pbkdf, which protect `openssh-key-v1` key files.
@Suite("SSH: Blowfish and bcrypt_pbkdf")
struct BcryptTests {
    @Test("Blowfish matches the classic known-answer vectors: catches a wrong table or round")
    func blowfish() {
        let cases: [(key: String, plain: String, cipher: String)] = [
            ("0000000000000000", "0000000000000000", "4ef997456198dd78"),
            ("ffffffffffffffff", "ffffffffffffffff", "51866fd5b85ecb8a"),
            ("fedcba9876543210", "0123456789abcdef", "0aceab0fc6a0a28d"),
        ]
        for testCase in cases {
            let cipher = Blowfish(key: hexBytes(testCase.key))
            let plain = hexBytes(testCase.plain)
            let left = UInt32(plain[0]) << 24 | UInt32(plain[1]) << 16 | UInt32(plain[2]) << 8 | UInt32(plain[3])
            let right = UInt32(plain[4]) << 24 | UInt32(plain[5]) << 16 | UInt32(plain[6]) << 8 | UInt32(plain[7])
            let (l, r) = cipher.encrypt(left, right)
            #expect(String(format: "%08x%08x", l, r) == testCase.cipher)
        }
    }

    @Test("bcrypt_pbkdf refuses what the reference implementation refuses")
    func refusals() {
        #expect(BcryptPBKDF.deriveKey(password: [], salt: [1], rounds: 1, keyLength: 32) == nil)
        #expect(BcryptPBKDF.deriveKey(password: [1], salt: [], rounds: 1, keyLength: 32) == nil)
        #expect(BcryptPBKDF.deriveKey(password: [1], salt: [1], rounds: 0, keyLength: 32) == nil)
        #expect(BcryptPBKDF.deriveKey(password: [1], salt: [1], rounds: 1, keyLength: 1025) == nil)
        #expect(BcryptPBKDF.deriveKey(password: [1], salt: [1], rounds: 1, keyLength: 0) == nil)
    }

    @Test("Key material is spread with a stride across 32-byte blocks: catches laying the blocks end to end")
    func stride() throws {
        // A 64-byte key takes its even bytes from the first block, which is all of a 32-byte key.
        let password = Array("password".utf8), salt = Array("salt".utf8)
        let long = try #require(BcryptPBKDF.deriveKey(password: password, salt: salt, rounds: 1, keyLength: 64))
        let short = try #require(BcryptPBKDF.deriveKey(password: password, salt: salt, rounds: 1, keyLength: 32))
        #expect(Swift.stride(from: 0, to: 64, by: 2).map { long[$0] } == short)
    }
}

/// The big-number arithmetic behind Diffie-Hellman and RSA keys.
@Suite("SSH: big integers")
struct BigUIntTests {
    @Test("Modular exponentiation matches an independent computation for a group 14 exponent: catches a Montgomery reduction error")
    func power() {
        let prime = SSHDiffieHellmanGroup.group14.prime
        let exponent = BigUInt(bigEndian: hexBytes("1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdef"))
        let expected = BigUInt(bigEndian: hexBytes("""
            6C61C52017C94761C018909A61E0C9BC507583ED462E1EA32E800A13FAF8CAFA6B6FDEFFF2B21BDAC48AE3989E13A583FDBBF3CD566ECCCC911F34BC353C5845\
            7720C40226E8815E1CB96DFFAD7B38C619CD562F8EBC9795B6E131663E8C3BFD33C0B0E925AE36DB811166AD93DE9572A39B27FD3DA16DA13586B7FA02153793\
            243796B50FC220B347C900442ECF93AC0345975777D9A998CBF4FF153DA14F98E5BA49447BEB49ABCD4682C21A049BFD400691CD66626D851525173DF2450B2C\
            6782E73E66A0B997DDF219F71A3078476A0B2A6A9572B2AC595E8466FF2BC4A3CDDEFBA5A126B172F466001A7245EF422EAC20609829D5FE9887D0C3ED7790D1
            """))
        #expect(BigUInt(2).power(exponent, modulus: prime) == expected)
        let mersenne = BigUInt(bigEndian: hexBytes("7fffffffffffffffffffffffffffffff"))
        #expect(BigUInt(0xDEAD_BEEF).power(BigUInt(65537), modulus: mersenne) == BigUInt(bigEndian: hexBytes("0CC9053FC6955F325C166170F2767819")))
        #expect(BigUInt(5).power(BigUInt(), modulus: BigUInt(7)) == BigUInt(1))
    }

    @Test("Remainders, products and byte conversions round-trip")
    func arithmetic() {
        let a = BigUInt(bigEndian: hexBytes("0123456789abcdef0123456789abcdef0123"))
        let b = BigUInt(bigEndian: hexBytes("fedcba9876543210"))
        let product = a * b
        #expect(product % b == BigUInt())
        #expect((product + BigUInt(7)) % b == BigUInt(7))
        #expect(BigUInt(bigEndian: a.bigEndianBytes) == a)
        #expect(a.bigEndianBytes.first == 0x01)
        #expect(BigUInt(bigEndian: [0, 0, 5]).bigEndianBytes == [5])
        #expect(BigUInt(bigEndian: [0, 0, 5]).bigEndianBytes(count: 4) == [0, 0, 0, 5])
        #expect(a - a == BigUInt())
    }
}

/// Key derivation and key agreement.
@Suite("SSH: key exchange math")
struct SSHKeyExchangeMathTests {
    @Test("Key derivation matches RFC 4253 section 7.2, extended past one hash: checked against an independent implementation")
    func keyDerivation() {
        let result = SSHExchangeResult(
            sharedSecret: hexBytes("000000210089d18ae1c9a8d8aa9f4af1b0d73b1c42c8d6e6b47a9a8d2a7bfa5e3e2b9c6f1d"),
            exchangeHash: hexBytes("7cd88a2d0b1c2e3f405162738495a6b7c8d9eaf0123456789abcdef0123456789a"),
            hash: .sha256
        )
        let key = result.deriveKey("C", sessionID: hexBytes("0011223344556677889900aabbccddeeff00112233445566778899aabbccddeeff"), length: 48)
        #expect(key == hexBytes("1C9E2A26AAAAB3FCE59FC14A86D617FA29925D24371C80D68DC63F7141E92BE51A9B5C323CB2BF615824CABC1233A7A9"))
    }

    @Test("X25519 matches RFC 7748 section 6.1 and rejects an all-zero result: catches reversing the secret's bytes")
    func x25519() throws {
        let alice = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hexBytes("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a"))
        let agreement = SSHKeyAgreement.x25519(alice)
        #expect(agreement.publicValue == hexBytes("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a"))
        let secret = try agreement.sharedSecret(with: hexBytes("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f"))
        #expect(secret == hexBytes("4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742"))
        // A low-order point gives an all-zero secret.
        #expect(throws: SSHKeyExchangeError.self) { _ = try agreement.sharedSecret(with: [UInt8](repeating: 0, count: 32)) }
        #expect(throws: SSHKeyExchangeError.invalidServerValue) { _ = try agreement.sharedSecret(with: [UInt8](repeating: 9, count: 31)) }
    }

    @Test("ECDH on P-256, P-384 and P-521 agrees with the other side, and refuses points off the curve or compressed")
    func ecdh() throws {
        for method in [SSHKeyExchangeMethod.ecdhP256, .ecdhP384, .ecdhP521] {
            let client = method.makeAgreement()
            let server = method.makeAgreement()
            #expect(try client.sharedSecret(with: server.publicValue) == server.sharedSecret(with: client.publicValue))
            var offCurve = server.publicValue
            offCurve[offCurve.count - 1] ^= 1
            #expect(throws: SSHKeyExchangeError.self) { _ = try client.sharedSecret(with: offCurve) }
            #expect(throws: SSHKeyExchangeError.self) { _ = try client.sharedSecret(with: Array(server.publicValue.prefix(1 + (server.publicValue.count - 1) / 2))) }
        }
    }

    @Test("Diffie-Hellman agrees in both groups and refuses f outside [2, p-2]: catches accepting 1 or p-1")
    func diffieHellman() throws {
        for method in [SSHKeyExchangeMethod.dhGroup14SHA256, .dhGroup16SHA512] {
            let client = method.makeAgreement()
            let server = method.makeAgreement()
            #expect(try client.sharedSecret(with: server.publicValue) == server.sharedSecret(with: client.publicValue))
            guard case .diffieHellman(let group, _) = client else { Issue.record("Not a Diffie-Hellman agreement"); continue }
            let pMinusOne = (group.prime - BigUInt(1)).bigEndianBytes
            let outOfRange: [[UInt8]] = [[], [1], pMinusOne, group.prime.bigEndianBytes]
            for bad in outOfRange {
                #expect(throws: SSHKeyExchangeError.invalidServerValue) { _ = try client.sharedSecret(with: bad) }
            }
        }
    }
}
