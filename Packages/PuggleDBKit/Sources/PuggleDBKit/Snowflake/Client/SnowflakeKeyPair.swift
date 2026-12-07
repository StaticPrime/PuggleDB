import CryptoKit
import Foundation

/// A key-pair sign-in's token: a JWT signed with RS256 by the user's RSA private key, naming the account and the user
/// and, in `iss`, the SHA-256 fingerprint of the public key Snowflake has for the user (`RSA_PUBLIC_KEY_FP`).
///
/// The key file is PEM: PKCS #8 (`BEGIN PRIVATE KEY`), PKCS #8 encrypted with PBES2 (`BEGIN ENCRYPTED PRIVATE KEY`,
/// opened with the passphrase), or PKCS #1 (`BEGIN RSA PRIVATE KEY`).
struct SnowflakeKeyPair: Sendable {
    /// How long a token is good for: Snowflake takes up to an hour; a sign-in uses it at once.
    static let lifetime: TimeInterval = 60

    private let key: RSAPrivateKey
    /// "SHA256:…": the base64 SHA-256 of the public key's DER SubjectPublicKeyInfo.
    let fingerprint: String

    /// Reads the private key. Throws `SnowflakeError` (`.keyRefused`) with a sentence when it can't be read or isn't an
    /// RSA key.
    init(keyFile: Data, passphrase: String?) throws {
        let parsed: SSHPrivateKey
        do {
            parsed = try SSHKeyFile.privateKey(from: keyFile, passphrase: passphrase?.isEmpty == true ? nil : passphrase)
        } catch {
            throw Self.problem(error)
        }
        guard case .rsa(let rsa) = parsed.material else {
            throw SnowflakeError(.keyRefused, message: "The private key isn’t an RSA key. Snowflake’s key-pair sign-in takes an RSA key of 2048 bits or more.")
        }
        key = rsa
        fingerprint = "SHA256:" + Data(SHA256.hash(data: Self.subjectPublicKeyInfo(modulus: rsa.modulus, exponent: rsa.publicExponent))).base64EncodedString()
    }

    /// The JWT for `account` (the account's name, "MYORG-MYACCOUNT") and `user`, issued at `now`.
    func token(account: String, user: String, now: Date = Date()) throws -> String {
        let qualified = account.uppercased() + "." + user.uppercased()
        let issued = Int(now.timeIntervalSince1970)
        let header = #"{"alg":"RS256","typ":"JWT"}"#
        let claims: [String: Any] = ["iss": qualified + "." + fingerprint, "sub": qualified, "iat": issued, "exp": issued + Int(Self.lifetime)]
        let payload = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys, .withoutEscapingSlashes])
        let signingInput = Self.base64URL(Data(header.utf8)) + "." + Self.base64URL(payload)
        let signature: [UInt8]
        do {
            signature = try key.sign(Array(signingInput.utf8), sha512: false)
        } catch {
            throw SnowflakeError(.keyRefused, message: "PuggleDB couldn’t sign the key-pair sign-in’s token with the private key.")
        }
        return signingInput + "." + Self.base64URL(Data(signature))
    }

    /// The public key as X.509's SubjectPublicKeyInfo: rsaEncryption with the key's modulus and exponent.
    static func subjectPublicKeyInfo(modulus: [UInt8], exponent: [UInt8]) -> [UInt8] {
        let rsaEncryption: [UInt8] = [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00]
        let publicKey = DERWriter.sequence([DERWriter.integer(modulus), DERWriter.integer(exponent)])
        return DERWriter.sequence([DERWriter.element(0x30, rsaEncryption), DERWriter.element(0x03, [0x00] + publicKey)])
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Why a key file can't be used, in Snowflake's terms.
    private static func problem(_ error: SSHKeyFileError) -> SnowflakeError {
        let message: String
        switch error {
        case .unrecognizedFormat:
            message = "The private key couldn’t be read: choose the key file in PEM form (BEGIN PRIVATE KEY, BEGIN ENCRYPTED PRIVATE KEY or BEGIN RSA PRIVATE KEY)."
        case .publicKey:
            message = "The file chosen as the private key holds a public key. Choose the private key (often rsa_key.p8)."
        case .passphraseRequired:
            message = "The private key is encrypted. Enter its passphrase with the key."
        case .wrongPassphrase:
            message = "The private key’s passphrase is wrong."
        case .unsupportedKeyType(let type):
            message = "The private key is a \(type) key. Snowflake’s key-pair sign-in takes an RSA key of 2048 bits or more."
        case .unsupportedEncryption(let name):
            message = "The private key is protected with \(name), which PuggleDB can’t open. Save it again with PBES2 (AES-256), or without a passphrase."
        case .damaged(let detail):
            message = "The private key is damaged: \(detail)."
        case .weakKey(let bits):
            message = "The private key is a \(bits)-bit RSA key, which is too weak. Snowflake’s key-pair sign-in takes an RSA key of 2048 bits or more."
        case .tooManyKeys(let count):
            message = "The private key file holds \(count) keys; choose a file that holds one."
        }
        return SnowflakeError(.keyRefused, message: message)
    }
}
