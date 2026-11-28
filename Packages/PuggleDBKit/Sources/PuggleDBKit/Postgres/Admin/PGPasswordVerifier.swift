import CryptoKit
import Foundation

/// The secret PostgreSQL keeps for a password under SCRAM-SHA-256 (RFC 7677), computed on this side the way
/// PostgreSQL's own client library computes it, so CREATE ROLE and ALTER ROLE carry the secret and the password itself
/// never reaches the server or its logs:
///
///     SCRAM-SHA-256$<iterations>:<salt>$<StoredKey>:<ServerKey>
///
/// with the salt and keys in base64. The server stores a secret it's given as it is, whatever `password_encryption`
/// says, and signs the role in with SCRAM even where pg_hba.conf asks for `md5`.
enum PGPasswordVerifier {
    /// What PostgreSQL's client library uses.
    static let iterations = 4096
    static let saltLength = 16

    /// The secret for `password`, with a new random salt.
    static func scramSHA256(_ password: String) -> String {
        scramSHA256(password, salt: randomSalt(), iterations: iterations)
    }

    /// The secret for `password` with this salt: SaltedPassword is PBKDF2 with HMAC-SHA-256 over the prepared
    /// password; StoredKey is SHA-256 of HMAC(SaltedPassword, "Client Key"); ServerKey is HMAC(SaltedPassword,
    /// "Server Key").
    static func scramSHA256(_ password: String, salt: [UInt8], iterations: Int) -> String {
        let salted = SCRAMConversation.pbkdf2(password: prepared(password), salt: salt, iterations: iterations, variant: .sha256)
        let key = SymmetricKey(data: salted)
        let clientKey = Data(HMAC<SHA256>.authenticationCode(for: Data("Client Key".utf8), using: key))
        let storedKey = Data(SHA256.hash(data: clientKey))
        let serverKey = Data(HMAC<SHA256>.authenticationCode(for: Data("Server Key".utf8), using: key))
        return "SCRAM-SHA-256$\(iterations):\(Data(salt).base64EncodedString())$"
            + "\(storedKey.base64EncodedString()):\(serverKey.base64EncodedString())"
    }

    /// The password as PostgreSQL hashes it: ASCII as it is; anything else through SASLprep, or as typed when SASLprep
    /// refuses it (a prohibited or unassigned character, mixed directions) or leaves nothing of it.
    static func prepared(_ password: String) -> String {
        if password.unicodeScalars.allSatisfy(\.isASCII) { return password }
        guard let prepared = try? SASLprep.prepare(password), !prepared.isEmpty else { return password }
        return prepared
    }

    /// 16 random bytes, from CryptoKit's generator.
    static func randomSalt() -> [UInt8] {
        SymmetricKey(size: SymmetricKeySize(bitCount: saltLength * 8)).withUnsafeBytes { Array($0) }
    }
}
