import CommonCrypto
import CryptoKit
import Foundation
import Security

/// MariaDB’s own sign-in plug-ins, which only MariaDB connections answer: client_ed25519 and parsec sign the server’s
/// nonce with an Ed25519 key made from the password; gssapi (Kerberos) is refused with a sentence.
enum MariaDBAuthPlugin: String, Hashable, Sendable {
    /// The nonce signed with the key SHA-512 makes of the whole password.
    case ed25519 = "client_ed25519"
    /// The server’s and the client’s nonces signed with a key PBKDF2-SHA512 makes of the password and the server’s salt.
    case parsec
    case gssapi = "auth_gssapi_client"

    /// The length of the nonces both plug-ins sign.
    static let nonceLength = 32
    /// The most PBKDF2 rounds PuggleDB derives a parsec key with: 1024 times 2 to this power.
    static let parsecMaximumIterationFactor: UInt8 = 10

    static let gssapiRefusal = "The account signs in with GSSAPI (Kerberos), which PuggleDB doesn’t do: sign in with an account that uses a password."

    /// client_ed25519’s answer: the signature of the server’s 32-byte nonce.
    static func ed25519Answer(password: String, nonce: [UInt8]) throws(MySQLAuthError) -> [UInt8] {
        guard nonce.count == nonceLength else {
            throw MySQLAuthError("The server sent an ed25519 nonce of \(nonce.count) bytes where \(nonceLength) were due, so PuggleDB stopped the sign-in.")
        }
        return MariaDBEd25519.sign(nonce, password: password).signature
    }

    /// What parsec’s server sends once asked: its algorithm (“P”, PBKDF2-SHA512), the iteration factor and 18 bytes of salt.
    struct ParsecSalt: Hashable, Sendable {
        static let saltLength = 18

        var iterationFactor: UInt8
        var salt: [UInt8]

        /// Throws `MySQLAuthError` for a packet of another shape, another algorithm, or more rounds than PuggleDB derives.
        init(_ packet: [UInt8]) throws(MySQLAuthError) {
            guard packet.count == 2 + Self.saltLength, packet[0] == UInt8(ascii: "P") else {
                throw MySQLAuthError("The server sent parsec settings PuggleDB doesn’t know, so it stopped the sign-in.")
            }
            guard packet[1] <= MariaDBAuthPlugin.parsecMaximumIterationFactor else {
                throw MySQLAuthError("The server asks parsec for \(1024 << Int(packet[1])) rounds of key derivation, more than PuggleDB does, so it stopped the sign-in.")
            }
            iterationFactor = packet[1]
            salt = Array(packet[2...])
        }

        /// PBKDF2 rounds: 1024 times 2 to the iteration factor.
        var rounds: UInt32 { 1024 << UInt32(iterationFactor) }
    }

    /// parsec’s private key: PBKDF2-SHA512 of the password and salt, 32 bytes (an Ed25519 seed).
    static func parsecSeed(password: String, salt: ParsecSalt) throws(MySQLAuthError) -> [UInt8] {
        let password = Array(password.utf8)
        var seed = [UInt8](repeating: 0, count: 32)
        let status = password.withUnsafeBufferPointer { passwordBytes in
            passwordBytes.withMemoryRebound(to: CChar.self) { passwordCharacters in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), passwordCharacters.baseAddress, passwordCharacters.count, salt.salt, salt.salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512), salt.rounds, &seed, seed.count)
            }
        }
        guard status == kCCSuccess else { throw MySQLAuthError("PuggleDB couldn’t derive the parsec key (\(status)).") }
        return seed
    }

    /// parsec’s answer (the client’s nonce, then the signature of the server’s nonce followed by the client’s) and what
    /// the server keeps of the password, which the certificate check after signing in mixes in (“P”, the iteration
    /// factor, the salt and the public key).
    static func parsec(password: String, serverNonce: [UInt8], salt: ParsecSalt, clientNonce: [UInt8]) throws(MySQLAuthError)
        -> (answer: [UInt8], passwordHash: [UInt8]) {
        guard serverNonce.count == nonceLength, clientNonce.count == nonceLength else {
            throw MySQLAuthError("The server sent a parsec nonce of \(serverNonce.count) bytes where \(nonceLength) were due, so PuggleDB stopped the sign-in.")
        }
        let signed = MariaDBEd25519.sign(serverNonce + clientNonce, seed: try parsecSeed(password: password, salt: salt))
        return (clientNonce + signed.signature, [UInt8(ascii: "P"), salt.iterationFactor] + salt.salt + signed.publicKey)
    }

    /// 32 random bytes for parsec’s client nonce.
    static func randomNonce() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: nonceLength)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes
    }

    /// What the server keeps of the password for the plug-in that signed in, which MariaDB’s certificate check mixes in:
    /// mysql_native_password’s double SHA-1, ed25519’s public key, parsec’s settings and public key; nil for an empty
    /// password and for plug-ins that keep none.
    static func passwordHash(plugin: MySQLAuthPlugin, own: MariaDBAuthPlugin?, parsecHash: [UInt8]?, password: String) -> [UInt8]? {
        guard !password.isEmpty else { return nil }
        switch own {
        case .ed25519?: return MariaDBEd25519.publicKey(password: password)
        case .parsec?: return parsecHash
        case .gssapi?: return nil
        case nil: return plugin == .nativePassword ? nativePasswordHash(password) : nil
        }
    }

    /// mysql_native_password’s stored hash: SHA-1 of SHA-1 of the password.
    static func nativePasswordHash(_ password: String) -> [UInt8] {
        Array(Insecure.SHA1.hash(data: Array(Insecure.SHA1.hash(data: Array(password.utf8)))))
    }
}

/// The server asked for a plug-in that would send the password itself while its certificate still waits for the
/// password’s proof: the connection gives the certificate’s own refusal instead.
struct MariaDBUnprovenCertificate: Error, Sendable {}
