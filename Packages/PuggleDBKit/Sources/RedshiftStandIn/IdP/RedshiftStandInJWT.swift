import Foundation
import Security

/// The test identity providers' signing key: an RSA key pair made in memory when the stand-in starts (never kept in a
/// keychain), which signs their JSON Web Tokens with RS256 and is published in their JWKS.
struct RedshiftStandInSigningKey: @unchecked Sendable {
    // SecKey references are immutable once made, so sharing them between threads is safe.
    private let privateKey: SecKey
    private let publicKey: SecKey
    /// The key's ID in token headers and the JWKS (`kid`).
    let keyID: String
    /// The public key's modulus and exponent, big-endian without leading zeros, for the JWKS's `n` and `e`.
    let modulus: [UInt8]
    let exponent: [UInt8]

    /// A new 2,048-bit key pair. Throws when Security can't make one.
    init() throws {
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: 2048]
        var error: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &error), let publicKey = SecKeyCopyPublicKey(privateKey),
              let external = SecKeyCopyExternalRepresentation(publicKey, &error) as Data?,
              let (modulus, exponent) = Self.rsaPublicKey(Array(external)) else {
            throw RedshiftStandInIdentityProviderError("The test identity provider couldn’t make its signing key: "
                + (error.map { String(describing: $0.takeRetainedValue()) } ?? "no reason given") + ".")
        }
        self.privateKey = privateKey
        self.publicKey = publicKey
        self.modulus = modulus
        self.exponent = exponent
        keyID = RedshiftStandInJWT.base64URL(Array(RedshiftStandInDigest.sha256(Array(external)).prefix(12)))
    }

    /// The RS256 signature (RSASSA-PKCS1-v1_5 with SHA-256) of `bytes`.
    func sign(_ bytes: [UInt8]) -> [UInt8] {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(privateKey, .rsaSignatureMessagePKCS1v15SHA256, Data(bytes) as CFData, &error) as Data? else {
            return []
        }
        return Array(signature)
    }

    /// Whether `signature` is this key's RS256 signature of `bytes`.
    func verifies(_ signature: [UInt8], of bytes: [UInt8]) -> Bool {
        var error: Unmanaged<CFError>?
        return SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256, Data(bytes) as CFData, Data(signature) as CFData, &error)
    }

    /// The JWKS document listing the public key: `{"keys":[{"kty":"RSA","use":"sig","alg":"RS256","kid":…,"n":…,"e":…}]}`.
    var jwks: [String: Any] {
        ["keys": [["kty": "RSA", "use": "sig", "alg": "RS256", "kid": keyID, "n": RedshiftStandInJWT.base64URL(modulus),
                   "e": RedshiftStandInJWT.base64URL(exponent)]]]
    }

    /// The modulus and exponent in a PKCS #1 RSAPublicKey (`SEQUENCE { INTEGER n, INTEGER e }`), as Security exports a
    /// public key; nil when it isn't one.
    static func rsaPublicKey(_ der: [UInt8]) -> ([UInt8], [UInt8])? {
        var reader = DERReader(der)
        guard var sequence = reader.element(tag: 0x30).map(DERReader.init), let modulus = sequence.element(tag: 0x02),
              let exponent = sequence.element(tag: 0x02) else { return nil }
        return (Array(modulus.drop { $0 == 0 }), Array(exponent.drop { $0 == 0 }))
    }

    /// Reads DER elements one after another.
    private struct DERReader {
        var bytes: [UInt8]
        var offset = 0

        init(_ bytes: [UInt8]) {
            self.bytes = bytes
        }

        /// The contents of the next element when its tag is `tag`.
        mutating func element(tag: UInt8) -> [UInt8]? {
            guard offset + 2 <= bytes.count, bytes[offset] == tag else { return nil }
            var length = Int(bytes[offset + 1])
            var start = offset + 2
            if length & 0x80 != 0 {
                let count = length & 0x7F
                guard count > 0, count <= 4, start + count <= bytes.count else { return nil }
                length = bytes[start..<start + count].reduce(0) { $0 << 8 | Int($1) }
                start += count
            }
            guard start + length <= bytes.count else { return nil }
            offset = start + length
            return Array(bytes[start..<start + length])
        }
    }
}

/// JSON Web Tokens as the test identity providers make and check them: RS256, compact form.
enum RedshiftStandInJWT {
    /// A token with `claims`, signed with `key`.
    static func make(claims: [String: Any], key: RedshiftStandInSigningKey) -> String {
        let header: [String: Any] = ["alg": "RS256", "typ": "JWT", "kid": key.keyID]
        let input = encode(header) + "." + encode(claims)
        return input + "." + base64URL(key.sign(Array(input.utf8)))
    }

    /// A token's header and claims once its signature checks out with `key`; nil when it isn't a token, isn't RS256, or
    /// `key` didn't sign it.
    static func verified(_ token: String, key: RedshiftStandInSigningKey) -> (header: [String: Any], claims: [String: Any])? {
        let parts = token.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let header = object(parts[0]), let claims = object(parts[1]), header["alg"] as? String == "RS256",
              let signature = bytes(fromBase64URL: String(parts[2])) else { return nil }
        guard key.verifies(signature, of: Array((parts[0] + "." + parts[1]).utf8)) else { return nil }
        return (header, claims)
    }

    /// A token's claims without checking its signature, for saying what's wrong with one; nil when it isn't a token.
    static func unverifiedClaims(_ token: String) -> [String: Any]? {
        let parts = token.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        return object(parts[1])
    }

    /// Base64url without padding (RFC 7515).
    static func base64URL(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// The bytes of base64url text, padded or not; nil when it isn't base64url.
    static func bytes(fromBase64URL text: String) -> [UInt8]? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        return Data(base64Encoded: base64).map(Array.init)
    }

    private static func encode(_ object: [String: Any]) -> String {
        base64URL(Array((try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()))
    }

    private static func object(_ part: Substring) -> [String: Any]? {
        guard let bytes = bytes(fromBase64URL: String(part)) else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(bytes))) as? [String: Any]
    }
}

/// Something the test identity providers couldn't do.
struct RedshiftStandInIdentityProviderError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}
