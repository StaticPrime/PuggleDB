import CryptoKit
import Foundation
import Security

/// Why a key can't be used: it's malformed, of a type PuggleDB doesn't sign or verify with, or an RSA key whose size
/// is out of bounds.
enum SSHKeyError: Error, Hashable, Sendable {
    case malformed(String)
    case unsupportedType(String)
    /// An RSA key under `SSHPublicKey.minimumRSABits`.
    case weakRSA(bits: Int)
    /// An RSA key over `SSHPublicKey.maximumRSABits`, which would take too long to check.
    case oversizedRSA(bits: Int)
}

/// A public key as SSH encodes it (RFC 4253, section 6.6; RFC 5656 for ECDSA; RFC 8709 for Ed25519), able to check
/// the signatures SSH makes with it: Ed25519, ECDSA on P-256, P-384 and P-521, and RSA with SHA-256 or SHA-512 (RFC
/// 8332). RSA signatures with SHA-1 (`ssh-rsa`) are never accepted.
enum SSHPublicKey: Sendable {
    case ed25519(Curve25519.Signing.PublicKey)
    case p256(P256.Signing.PublicKey)
    case p384(P384.Signing.PublicKey)
    case p521(P521.Signing.PublicKey)
    /// Big-endian magnitudes without leading zeros.
    case rsa(modulus: [UInt8], exponent: [UInt8])

    /// RSA keys shorter than this are refused: they can be factored with enough effort.
    static let minimumRSABits = 2048
    /// RSA keys longer than this are refused, as other SSH implementations do.
    static let maximumRSABits = 16384

    /// The key types PuggleDB reads, by their wire names.
    static let ed25519Type = "ssh-ed25519"
    static let rsaType = "ssh-rsa"

    /// The key type a signature algorithm needs: RSA's SHA-2 algorithms use `ssh-rsa` keys.
    static func keyType(forSignatureAlgorithm algorithm: String) -> String {
        algorithm == "rsa-sha2-512" || algorithm == "rsa-sha2-256" ? rsaType : algorithm
    }

    /// Reads a key blob: `string` key type, then the type's fields, with nothing after them.
    init(blob: [UInt8]) throws(SSHKeyError) {
        var reader = SSHReader(blob)
        do {
            let type = try reader.readText()
            switch type {
            case Self.ed25519Type:
                let raw = try reader.readString()
                try reader.expectEnd()
                guard raw.count == 32, let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else {
                    throw SSHKeyError.malformed("its Ed25519 key isn’t 32 bytes")
                }
                self = .ed25519(key)
            case _ where type.hasPrefix("ecdsa-sha2-"):
                let curveName = try reader.readText()
                let point = try reader.readString()
                try reader.expectEnd()
                guard let curve = NamedCurve(rawValue: curveName), type == "ecdsa-sha2-" + curveName else {
                    throw SSHKeyError.unsupportedType(type)
                }
                self = try Self.checkedECDSA(curve, point: point)
            case Self.rsaType:
                let exponent = try reader.readPositiveMPInt()
                let modulus = try reader.readPositiveMPInt()
                try reader.expectEnd()
                self = try Self.checkedRSA(modulus: modulus, exponent: exponent)
            default:
                throw SSHKeyError.unsupportedType(type)
            }
        } catch let error as SSHKeyError {
            throw error
        } catch {
            throw .malformed((error as? SSHWireError)?.description ?? "it can’t be read")
        }
    }

    /// An ECDSA key from its uncompressed point, which CryptoKit checks is on the curve.
    static func checkedECDSA(_ curve: NamedCurve, point: [UInt8]) throws(SSHKeyError) -> SSHPublicKey {
        guard point.count == 1 + 2 * curve.fieldSize, point.first == 0x04 else { throw .malformed("its ECDSA point isn’t an uncompressed point") }
        do {
            switch curve {
            case .p256: return .p256(try P256.Signing.PublicKey(x963Representation: point))
            case .p384: return .p384(try P384.Signing.PublicKey(x963Representation: point))
            case .p521: return .p521(try P521.Signing.PublicKey(x963Representation: point))
            }
        } catch {
            throw .malformed("its ECDSA point isn’t on the curve")
        }
    }

    /// An RSA key, with its size and exponent checked.
    static func checkedRSA(modulus: [UInt8], exponent: [UInt8]) throws(SSHKeyError) -> SSHPublicKey {
        let bits = BigUInt(bigEndian: modulus).bitWidth
        guard bits >= minimumRSABits else { throw .weakRSA(bits: bits) }
        guard bits <= maximumRSABits else { throw .oversizedRSA(bits: bits) }
        guard let last = exponent.last, last & 1 == 1, exponent.count <= modulus.count, exponent != [1] else {
            throw .malformed("its RSA exponent isn’t valid")
        }
        return .rsa(modulus: modulus, exponent: exponent)
    }

    /// "ssh-ed25519", "ecdsa-sha2-nistp256", "ssh-rsa".
    var keyType: String {
        switch self {
        case .ed25519: Self.ed25519Type
        case .p256: "ecdsa-sha2-nistp256"
        case .p384: "ecdsa-sha2-nistp384"
        case .p521: "ecdsa-sha2-nistp521"
        case .rsa: Self.rsaType
        }
    }

    /// The key's type for people: "Ed25519", "ECDSA P-256", "RSA 3072-bit".
    var typeDescription: String {
        switch self {
        case .ed25519: "Ed25519"
        case .p256: "ECDSA P-256"
        case .p384: "ECDSA P-384"
        case .p521: "ECDSA P-521"
        case .rsa(let modulus, _): "RSA \(BigUInt(bigEndian: modulus).bitWidth)-bit"
        }
    }

    /// The signature algorithms the key can make or check, most preferred first.
    var signatureAlgorithms: [String] {
        switch self {
        case .rsa: ["rsa-sha2-512", "rsa-sha2-256"]
        default: [keyType]
        }
    }

    /// The key's wire encoding.
    var blob: [UInt8] {
        var writer = SSHWriter()
        writer.writeText(keyType)
        switch self {
        case .ed25519(let key):
            writer.writeString(Array(key.rawRepresentation))
        case .p256(let key):
            writer.writeText("nistp256")
            writer.writeString(Array(key.x963Representation))
        case .p384(let key):
            writer.writeText("nistp384")
            writer.writeString(Array(key.x963Representation))
        case .p521(let key):
            writer.writeText("nistp521")
            writer.writeString(Array(key.x963Representation))
        case .rsa(let modulus, let exponent):
            writer.writePositiveMPInt(exponent)
            writer.writePositiveMPInt(modulus)
        }
        return writer.bytes
    }

    // MARK: Signatures

    /// Whether `signatureBlob` (`string` algorithm, `string` signature, nothing after) is a valid signature of
    /// `data` by this key with `algorithm`. The blob must name `algorithm`, and the algorithm must be one of the key's.
    func isValidSignature(_ signatureBlob: [UInt8], for data: [UInt8], algorithm: String) -> Bool {
        guard signatureAlgorithms.contains(algorithm) else { return false }
        var reader = SSHReader(signatureBlob)
        guard let name = try? reader.readText(), name == algorithm, let signature = try? reader.readString(), reader.isAtEnd else {
            return false
        }
        switch self {
        case .ed25519(let key):
            return signature.count == 64 && key.isValidSignature(signature, for: data)
        case .p256(let key):
            guard let raw = Self.ecdsaRawSignature(signature, curve: .p256), let parsed = try? P256.Signing.ECDSASignature(rawRepresentation: raw) else { return false }
            return key.isValidSignature(parsed, for: data)
        case .p384(let key):
            guard let raw = Self.ecdsaRawSignature(signature, curve: .p384), let parsed = try? P384.Signing.ECDSASignature(rawRepresentation: raw) else { return false }
            return key.isValidSignature(parsed, for: data)
        case .p521(let key):
            guard let raw = Self.ecdsaRawSignature(signature, curve: .p521), let parsed = try? P521.Signing.ECDSASignature(rawRepresentation: raw) else { return false }
            return key.isValidSignature(parsed, for: data)
        case .rsa(let modulus, let exponent):
            return Self.verifyRSA(signature, data: data, modulus: modulus, exponent: exponent, sha512: algorithm == "rsa-sha2-512")
        }
    }

    /// SSH's ECDSA signature (`mpint r`, `mpint s`) as the fixed-width r‖s CryptoKit reads, or nil when either is
    /// zero, too long, or followed by anything.
    static func ecdsaRawSignature(_ signature: [UInt8], curve: NamedCurve) -> [UInt8]? {
        var reader = SSHReader(signature)
        guard let r = try? reader.readPositiveMPInt(), let s = try? reader.readPositiveMPInt(), reader.isAtEnd else { return nil }
        let size = curve.fieldSize
        guard !r.isEmpty, !s.isEmpty, r.count <= size, s.count <= size else { return nil }
        return [UInt8](repeating: 0, count: size - r.count) + r + [UInt8](repeating: 0, count: size - s.count) + s
    }

    /// RSASSA-PKCS1-v1_5 with SHA-256 or SHA-512, through the Security framework. A signature shorter than the
    /// modulus (its leading zeros dropped) is padded back, as other implementations accept.
    private static func verifyRSA(_ signature: [UInt8], data: [UInt8], modulus: [UInt8], exponent: [UInt8], sha512: Bool) -> Bool {
        guard !signature.isEmpty, signature.count <= modulus.count else { return false }
        let padded = [UInt8](repeating: 0, count: modulus.count - signature.count) + signature
        guard let key = rsaPublicSecKey(modulus: modulus, exponent: exponent) else { return false }
        let algorithm: SecKeyAlgorithm = sha512 ? .rsaSignatureMessagePKCS1v15SHA512 : .rsaSignatureMessagePKCS1v15SHA256
        var error: Unmanaged<CFError>?
        let valid = SecKeyVerifySignature(key, algorithm, Data(data) as CFData, Data(padded) as CFData, &error)
        error?.release()
        return valid
    }

    /// A Security framework key from an RSA modulus and exponent (PKCS #1 RSAPublicKey).
    static func rsaPublicSecKey(modulus: [UInt8], exponent: [UInt8]) -> SecKey? {
        let der = DERWriter.sequence([DERWriter.integer(modulus), DERWriter.integer(exponent)])
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        ]
        var error: Unmanaged<CFError>?
        let key = SecKeyCreateWithData(Data(der) as CFData, attributes as CFDictionary, &error)
        error?.release()
        return key
    }
}

extension SSHHostKey {
    /// The key's type as SSH names it ("ssh-ed25519", "ecdsa-sha2-nistp256", "ssh-rsa"), whichever signature
    /// algorithm the server used with it.
    public var keyType: String {
        var reader = SSHReader(data)
        return (try? reader.readText()) ?? algorithm
    }

    /// The key's type for people, as the "trust this host key?" prompt shows it: "Ed25519", "ECDSA P-256",
    /// "RSA 3072-bit".
    public var typeDescription: String {
        (try? SSHPublicKey(blob: Array(data)))?.typeDescription ?? keyType
    }
}
