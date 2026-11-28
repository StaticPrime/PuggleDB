import CryptoKit
import Foundation

/// The key exchange methods PuggleDB's SSH client speaks, most preferred first: X25519 (RFC 8731, under both its
/// names), ECDH on P-256, P-384 and P-521 (RFC 5656), and Diffie-Hellman over the 4096- and 2048-bit MODP groups
/// (RFC 8268).
enum SSHKeyExchangeMethod: String, Hashable, Sendable, CaseIterable {
    case curve25519SHA256 = "curve25519-sha256"
    /// The same method under the name it had before it was standardized.
    case curve25519SHA256Legacy = "curve25519-sha256@libssh.org"
    case ecdhP256 = "ecdh-sha2-nistp256"
    case ecdhP384 = "ecdh-sha2-nistp384"
    case ecdhP521 = "ecdh-sha2-nistp521"
    case dhGroup16SHA512 = "diffie-hellman-group16-sha512"
    case dhGroup14SHA256 = "diffie-hellman-group14-sha256"

    var hash: SSHHash {
        switch self {
        case .curve25519SHA256, .curve25519SHA256Legacy, .ecdhP256, .dhGroup14SHA256: .sha256
        case .ecdhP384: .sha384
        case .ecdhP521, .dhGroup16SHA512: .sha512
        }
    }

    /// Diffie-Hellman methods send their public values as `mpint`s; the elliptic-curve ones as `string`s.
    var usesMPInts: Bool { self == .dhGroup14SHA256 || self == .dhGroup16SHA512 }

    /// The client's ephemeral key for one exchange.
    func makeAgreement() -> SSHKeyAgreement {
        switch self {
        case .curve25519SHA256, .curve25519SHA256Legacy: .x25519(Curve25519.KeyAgreement.PrivateKey())
        case .ecdhP256: .p256(P256.KeyAgreement.PrivateKey())
        case .ecdhP384: .p384(P384.KeyAgreement.PrivateKey())
        case .ecdhP521: .p521(P521.KeyAgreement.PrivateKey())
        case .dhGroup14SHA256: .diffieHellman(.group14, exponent: SSHDiffieHellmanGroup.randomExponent())
        case .dhGroup16SHA512: .diffieHellman(.group16, exponent: SSHDiffieHellmanGroup.randomExponent())
        }
    }
}

/// The hash a key exchange method uses for its exchange hash and its key derivation.
enum SSHHash: Hashable, Sendable {
    case sha256
    case sha384
    case sha512

    func digest(_ data: [UInt8]) -> [UInt8] {
        switch self {
        case .sha256: Array(SHA256.hash(data: data))
        case .sha384: Array(SHA384.hash(data: data))
        case .sha512: Array(SHA512.hash(data: data))
        }
    }
}

/// Why a key exchange can't finish. All of them end the connection.
enum SSHKeyExchangeError: Error, Hashable, Sendable {
    /// The server's ephemeral public value is malformed, off the curve, or out of the group's range.
    case invalidServerValue
    /// The shared secret came out degenerate (all zeros, or 1), which only a hostile value can cause.
    case degenerateSecret
}

/// One side of an ephemeral key agreement: the client's private key, its public value, and the shared secret once
/// the server's value arrives.
enum SSHKeyAgreement: Sendable {
    case x25519(Curve25519.KeyAgreement.PrivateKey)
    case p256(P256.KeyAgreement.PrivateKey)
    case p384(P384.KeyAgreement.PrivateKey)
    case p521(P521.KeyAgreement.PrivateKey)
    case diffieHellman(SSHDiffieHellmanGroup, exponent: BigUInt)

    /// Q_C for the elliptic curves (32 bytes for X25519, an uncompressed point for the others), or e's magnitude.
    var publicValue: [UInt8] {
        switch self {
        case .x25519(let key): Array(key.publicKey.rawRepresentation)
        case .p256(let key): Array(key.publicKey.x963Representation)
        case .p384(let key): Array(key.publicKey.x963Representation)
        case .p521(let key): Array(key.publicKey.x963Representation)
        case .diffieHellman(let group, let exponent): BigUInt(2).power(exponent, modulus: group.prime).bigEndianBytes
        }
    }

    /// K as a big-endian magnitude, ready to be written as an `mpint`. `serverValue` is Q_S, or f's magnitude.
    func sharedSecret(with serverValue: [UInt8]) throws(SSHKeyExchangeError) -> [UInt8] {
        let secret: [UInt8]
        do {
            switch self {
            case .x25519(let key):
                guard serverValue.count == 32 else { throw SSHKeyExchangeError.invalidServerValue }
                let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: serverValue)
                // RFC 8731 reads X25519's 32 output bytes as a big-endian number, as they are.
                secret = try key.sharedSecretFromKeyAgreement(with: peer).withUnsafeBytes { Array($0) }
            case .p256(let key):
                secret = try key.sharedSecretFromKeyAgreement(with: try P256.KeyAgreement.PublicKey(x963Representation: Self.uncompressed(serverValue, .p256))).withUnsafeBytes { Array($0) }
            case .p384(let key):
                secret = try key.sharedSecretFromKeyAgreement(with: try P384.KeyAgreement.PublicKey(x963Representation: Self.uncompressed(serverValue, .p384))).withUnsafeBytes { Array($0) }
            case .p521(let key):
                secret = try key.sharedSecretFromKeyAgreement(with: try P521.KeyAgreement.PublicKey(x963Representation: Self.uncompressed(serverValue, .p521))).withUnsafeBytes { Array($0) }
            case .diffieHellman(let group, let exponent):
                // RFC 4253, section 8: f must be in [2, p-2]; 1 and p-1 would make the secret guessable.
                let f = BigUInt(bigEndian: serverValue)
                let one = BigUInt(1)
                guard f > one, f < group.prime - one else { throw SSHKeyExchangeError.invalidServerValue }
                let k = f.power(exponent, modulus: group.prime)
                guard k > one else { throw SSHKeyExchangeError.degenerateSecret }
                return k.bigEndianBytes
            }
        } catch let error as SSHKeyExchangeError {
            throw error
        } catch {
            throw .invalidServerValue
        }
        guard secret.contains(where: { $0 != 0 }) else { throw .degenerateSecret }
        return secret
    }

    private static func uncompressed(_ point: [UInt8], _ curve: NamedCurve) throws(SSHKeyExchangeError) -> [UInt8] {
        guard point.count == 1 + 2 * curve.fieldSize, point.first == 0x04 else { throw .invalidServerValue }
        return point
    }
}

/// The MODP groups of RFC 3526, with generator 2.
enum SSHDiffieHellmanGroup: Sendable {
    case group14
    case group16

    /// The private exponent's size: twice the strength of the strongest cipher, as RFC 8268 asks.
    static let exponentBits = 512

    var prime: BigUInt {
        switch self {
        case .group14: Self.group14Prime
        case .group16: Self.group16Prime
        }
    }

    static func randomExponent() -> BigUInt {
        var bytes = secureRandomBytes(exponentBits / 8)
        bytes[0] |= 0x80
        return BigUInt(bigEndian: bytes)
    }

    private static func prime(_ hex: [String]) -> BigUInt {
        let digits = Array(hex.joined().utf8)
        let bytes = stride(from: 0, to: digits.count, by: 2).map { UInt8(String(decoding: digits[$0..<$0 + 2], as: UTF8.self), radix: 16) ?? 0 }
        return BigUInt(bigEndian: bytes)
    }

    /// RFC 3526, section 3: 2^2048 - 2^1984 - 1 + 2^64 * ([2^1918 pi] + 124476).
    private static let group14Prime = prime([
            "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DD",
            "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED",
            "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F",
            "83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B",
            "E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA0510",
            "15728E5A8AACAA68FFFFFFFFFFFFFFFF",
    ])

    /// RFC 3526, section 5: 2^4096 - 2^4032 - 1 + 2^64 * ([2^3966 pi] + 240904).
    private static let group16Prime = prime([
            "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DD",
            "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED",
            "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F",
            "83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B",
            "E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA0510",
            "15728E5A8AAAC42DAD33170D04507A33A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7",
            "ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864D87602733EC86A64521F2B18177B200C",
            "BBE117577A615D6C770988C0BAD946E208E24FA074E5AB3143DB5BFCE0FD108E4B82D120A92108011A723C12A787E6D7",
            "88719A10BDBA5B2699C327186AF4E23C1A946834B6150BDA2583E9CA2AD44CE8DBBBC2DB04DE8EF92E8EFC141FBECAA6",
            "287C59474E6BC05D99B2964FA090C3A2233BA186515BE7ED1F612970CEE2D7AFB81BDD762170481CD0069127D5B05AA9",
            "93B4EA988D8FDDC186FFB7DC90A6C08F4DF435C934063199FFFFFFFFFFFFFFFF",
    ])
}

/// What one key exchange produced: the exchange hash and the shared secret that keys are derived from.
struct SSHExchangeResult: Sendable {
    /// K, written as an `mpint` (length included), as the key derivation hashes it.
    let sharedSecret: [UInt8]
    let exchangeHash: [UInt8]
    let hash: SSHHash

    /// RFC 4253, section 7.2: HASH(K || H || letter || session_id), extended by HASH(K || H || key so far) until long
    /// enough.
    func deriveKey(_ letter: Unicode.Scalar, sessionID: [UInt8], length: Int) -> [UInt8] {
        guard length > 0 else { return [] }
        var key = hash.digest(sharedSecret + exchangeHash + [UInt8(ascii: letter)] + sessionID)
        while key.count < length {
            key += hash.digest(sharedSecret + exchangeHash + key)
        }
        return Array(key[0..<length])
    }
}
