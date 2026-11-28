import CryptoKit
import Foundation
import Security

/// A private key to sign in to an SSH server with: Ed25519, ECDSA on P-256, P-384 or P-521, or RSA (signing with
/// SHA-512 or SHA-256, never SHA-1). Printing or dumping it shows only its type.
struct SSHPrivateKey: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    enum Material: Sendable {
        case ed25519(Curve25519.Signing.PrivateKey)
        case p256(P256.Signing.PrivateKey)
        case p384(P384.Signing.PrivateKey)
        case p521(P521.Signing.PrivateKey)
        case rsa(RSAPrivateKey)
    }

    let material: Material
    let publicKey: SSHPublicKey

    init(_ material: Material) {
        self.material = material
        switch material {
        case .ed25519(let key): publicKey = .ed25519(key.publicKey)
        case .p256(let key): publicKey = .p256(key.publicKey)
        case .p384(let key): publicKey = .p384(key.publicKey)
        case .p521(let key): publicKey = .p521(key.publicKey)
        case .rsa(let key): publicKey = .rsa(modulus: key.modulus, exponent: key.publicExponent)
        }
    }

    var description: String { "SSHPrivateKey(\(publicKey.typeDescription))" }

    var debugDescription: String { description }

    var customMirror: Mirror { Mirror(self, children: ["description": description]) }

    /// Signs `data` with `algorithm` (one of the public key's), as a signature blob: `string` algorithm, `string`
    /// signature.
    func signatureBlob(for data: [UInt8], algorithm: String) throws(SSHKeyError) -> [UInt8] {
        guard publicKey.signatureAlgorithms.contains(algorithm) else { throw .unsupportedType(algorithm) }
        let signature: [UInt8]
        do {
            switch material {
            case .ed25519(let key):
                signature = Array(try key.signature(for: data))
            case .p256(let key):
                signature = Self.ecdsaSignature(Array(try key.signature(for: data).rawRepresentation))
            case .p384(let key):
                signature = Self.ecdsaSignature(Array(try key.signature(for: data).rawRepresentation))
            case .p521(let key):
                signature = Self.ecdsaSignature(Array(try key.signature(for: data).rawRepresentation))
            case .rsa(let key):
                signature = try key.sign(data, sha512: algorithm == "rsa-sha2-512")
            }
        } catch let error as SSHKeyError {
            throw error
        } catch {
            throw .malformed("signing failed")
        }
        var writer = SSHWriter()
        writer.writeText(algorithm)
        writer.writeString(signature)
        return writer.bytes
    }

    /// CryptoKit's fixed-width r‖s as SSH's `mpint r`, `mpint s`.
    private static func ecdsaSignature(_ raw: [UInt8]) -> [UInt8] {
        let half = raw.count / 2
        var writer = SSHWriter()
        writer.writePositiveMPInt(raw[0..<half])
        writer.writePositiveMPInt(raw[half...])
        return writer.bytes
    }
}

/// An RSA private key, kept as the PKCS #1 structure the Security framework reads. Printing or dumping it shows
/// only its size.
struct RSAPrivateKey: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let modulus: [UInt8]
    let publicExponent: [UInt8]
    private let pkcs1: [UInt8]

    /// A key from its numbers (big-endian magnitudes). The CRT exponents are computed when a format leaves them out.
    /// Throws when the numbers don't make a valid key: n isn't p·q, or the size is out of bounds.
    init(modulus n: [UInt8], publicExponent e: [UInt8], privateExponent d: [UInt8], p: [UInt8], q: [UInt8],
         exponent1: [UInt8]? = nil, exponent2: [UInt8]? = nil, coefficient: [UInt8]) throws(SSHKeyError) {
        let bits = BigUInt(bigEndian: n).bitWidth
        guard bits >= SSHPublicKey.minimumRSABits else { throw .weakRSA(bits: bits) }
        guard bits <= SSHPublicKey.maximumRSABits else { throw .oversizedRSA(bits: bits) }
        // Every other number is smaller than n; checking that first keeps a damaged file from asking for arithmetic
        // on huge numbers.
        let size = (bits + 7) / 8
        for number in [e, d, p, q, coefficient] + [exponent1, exponent2].compactMap({ $0 }) where number.drop(while: { $0 == 0 }).count > size {
            throw .malformed("its RSA numbers don’t fit together")
        }
        let bigP = BigUInt(bigEndian: p), bigQ = BigUInt(bigEndian: q), bigD = BigUInt(bigEndian: d)
        let one = BigUInt(1)
        guard bigP > one, bigQ > one, !bigD.isZero, bigP * bigQ == BigUInt(bigEndian: n) else {
            throw .malformed("its RSA numbers don’t fit together")
        }
        let dP = exponent1 ?? (bigD % (bigP - one)).bigEndianBytes
        let dQ = exponent2 ?? (bigD % (bigQ - one)).bigEndianBytes
        modulus = Array(n.drop { $0 == 0 })
        publicExponent = Array(e.drop { $0 == 0 })
        pkcs1 = DERWriter.sequence([
            DERWriter.integer([0]), DERWriter.integer(n), DERWriter.integer(e), DERWriter.integer(d),
            DERWriter.integer(p), DERWriter.integer(q), DERWriter.integer(dP), DERWriter.integer(dQ), DERWriter.integer(coefficient),
        ])
        // A key whose numbers are damaged signs wrongly; checking one signature finds that now rather than at the
        // server.
        let probe = Array("PuggleDB RSA key check".utf8)
        guard let publicKey = SSHPublicKey.rsaPublicSecKey(modulus: modulus, exponent: publicExponent),
              let signature = try? sign(probe, sha512: false),
              SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256, Data(probe) as CFData, Data(signature) as CFData, nil) else {
            throw .malformed("its RSA numbers don’t fit together")
        }
    }

    var description: String { "RSAPrivateKey(\(BigUInt(bigEndian: modulus).bitWidth) bits)" }

    var debugDescription: String { description }

    var customMirror: Mirror { Mirror(self, children: ["description": description]) }

    private func secKey() -> SecKey? {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
        ]
        var error: Unmanaged<CFError>?
        let key = SecKeyCreateWithData(Data(pkcs1) as CFData, attributes as CFDictionary, &error)
        error?.release()
        return key
    }

    /// RSASSA-PKCS1-v1_5 with SHA-512 or SHA-256.
    func sign(_ data: [UInt8], sha512: Bool) throws(SSHKeyError) -> [UInt8] {
        guard let key = secKey() else { throw .malformed("the Security framework doesn’t accept the RSA key") }
        var error: Unmanaged<CFError>?
        let algorithm: SecKeyAlgorithm = sha512 ? .rsaSignatureMessagePKCS1v15SHA512 : .rsaSignatureMessagePKCS1v15SHA256
        guard let signature = SecKeyCreateSignature(key, algorithm, Data(data) as CFData, &error) as Data? else {
            error?.release()
            throw .malformed("RSA signing failed")
        }
        return Array(signature)
    }
}
