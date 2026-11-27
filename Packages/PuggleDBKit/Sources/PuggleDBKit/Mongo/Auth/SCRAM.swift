import CommonCrypto
import CryptoKit
import Foundation
import Security

/// The client side of a SCRAM conversation (RFC 5802; RFC 7677 for SHA-256), as MongoDB uses it:
/// no channel binding, and for SCRAM-SHA-1 the password is first hashed with MD5 as
/// "user:mongo:password".
///
///     client-first:  n,,n=<user>,r=<client nonce>
///     server-first:  r=<client nonce + server nonce>,s=<salt>,i=<iterations>
///     client-final:  c=biws,r=<nonce>,p=<proof>
///     server-final:  v=<server signature>
struct SCRAMConversation {
    enum Variant: Hashable, Sendable {
        case sha1
        case sha256

        var mechanismName: String {
            switch self {
            case .sha1: "SCRAM-SHA-1"
            case .sha256: "SCRAM-SHA-256"
            }
        }
    }

    /// Why a SCRAM exchange can't go on. None of them quotes the password.
    enum Failure: Error, Hashable, Sendable {
        case malformedServerMessage(String)
        case nonceMismatch
        case tooFewIterations(Int)
        case serverError(String)
        case serverSignatureMismatch
    }

    /// The fewest PBKDF2 iterations a server may ask for; fewer would weaken the stored keys.
    static let minimumIterations = 4096

    let variant: Variant
    private let username: String
    /// The password as SCRAM hashes it: MD5 hex for SHA-1, SASLprepped for SHA-256.
    private let preparedPassword: String
    private let clientNonce: String
    private let saltedPasswords: SaltedPasswordCache?
    private var expectedServerSignature: [UInt8]?

    /// - Parameters:
    ///   - preparedPassword: from `preparedPassword(_:username:variant:)`.
    ///   - clientNonce: random by default; tests pass the spec's.
    init(variant: Variant, username: String, preparedPassword: String, clientNonce: String = SCRAMConversation.randomNonce(), cache: SaltedPasswordCache? = nil) {
        self.variant = variant
        self.username = username
        self.preparedPassword = preparedPassword
        self.clientNonce = clientNonce
        saltedPasswords = cache
    }

    /// The password SCRAM hashes. SCRAM-SHA-1 uses MongoDB's own digest, MD5 of
    /// "user:mongo:password" in lowercase hex. SCRAM-SHA-256 uses SASLprep, or the password as
    /// typed when SASLprep refuses it (the server stores such a password unprepared).
    static func preparedPassword(_ password: String, username: String, variant: Variant) -> String {
        switch variant {
        case .sha1:
            let digest = Insecure.MD5.hash(data: Data("\(username):mongo:\(password)".utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        case .sha256:
            return (try? SASLprep.prepare(password)) ?? password
        }
    }

    /// 24 random bytes in base64, which never holds a comma.
    static func randomNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            // SecRandomCopyBytes doesn't fail in practice; the system generator is the fallback.
            var generator = SystemRandomNumberGenerator()
            bytes = bytes.map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        }
        return Data(bytes).base64EncodedString()
    }

    /// The user name with `=` and `,` escaped, as SCRAM's attribute syntax needs.
    static func escapedUsername(_ username: String) -> String {
        username.replacingOccurrences(of: "=", with: "=3D").replacingOccurrences(of: ",", with: "=2C")
    }

    private var clientFirstBare: String {
        "n=\(Self.escapedUsername(username)),r=\(clientNonce)"
    }

    /// The first message, with the GS2 header "n,," (no channel binding, no authorization identity).
    var clientFirstMessage: String { "n,," + clientFirstBare }

    /// Answers the server's first message with the client's proof, and remembers the signature
    /// the server's last message must carry.
    mutating func clientFinalMessage(serverFirst: String) throws(Failure) -> String {
        let attributes = try Self.attributes(serverFirst)
        guard attributes["m"] == nil else { throw .malformedServerMessage("it requires an extension this client doesn't know") }
        guard let nonce = attributes["r"], let saltText = attributes["s"], let iterationText = attributes["i"] else {
            throw .malformedServerMessage("it lacks the nonce, salt or iteration count")
        }
        guard nonce.hasPrefix(clientNonce), nonce.count > clientNonce.count else { throw .nonceMismatch }
        guard let salt = Data(base64Encoded: saltText), !salt.isEmpty else { throw .malformedServerMessage("its salt isn't base64") }
        guard let iterations = Int(iterationText), iterations > 0 else { throw .malformedServerMessage("its iteration count isn't a number") }
        guard iterations >= Self.minimumIterations else { throw .tooFewIterations(iterations) }

        let saltedPassword = salted(salt: [UInt8](salt), iterations: iterations)
        let clientKey = hmac(key: saltedPassword, Array("Client Key".utf8))
        let storedKey = hash(clientKey)
        let withoutProof = "c=biws,r=\(nonce)"
        let authMessage = Array("\(clientFirstBare),\(serverFirst),\(withoutProof)".utf8)
        let clientSignature = hmac(key: storedKey, authMessage)
        let proof = zip(clientKey, clientSignature).map { $0 ^ $1 }
        let serverKey = hmac(key: saltedPassword, Array("Server Key".utf8))
        expectedServerSignature = hmac(key: serverKey, authMessage)
        return withoutProof + ",p=" + Data(proof).base64EncodedString()
    }

    /// Checks the server's proof that it knows the password too: without it, a server that only
    /// pretends to be the real one could have taken the client's proof.
    func verifyServerFinal(_ serverFinal: String) throws(Failure) {
        let attributes = try Self.attributes(serverFinal)
        if let error = attributes["e"] { throw .serverError(error) }
        guard let signatureText = attributes["v"], let signature = Data(base64Encoded: signatureText) else {
            throw .malformedServerMessage("it lacks the server's signature")
        }
        guard let expected = expectedServerSignature, [UInt8](signature) == expected else { throw .serverSignatureMismatch }
    }

    /// `key=value` pairs separated by commas; a value may itself hold `=` (base64 padding).
    private static func attributes(_ message: String) throws(Failure) -> [String: String] {
        var attributes: [String: String] = [:]
        for part in message.split(separator: ",", omittingEmptySubsequences: false) {
            guard part.count >= 2, part.dropFirst().first == "=" else { throw .malformedServerMessage("“\(part.prefix(16))” isn't an attribute") }
            let key = String(part.prefix(1))
            if attributes[key] == nil { attributes[key] = String(part.dropFirst(2)) }
        }
        return attributes
    }

    // MARK: Cryptography

    private func salted(salt: [UInt8], iterations: Int) -> [UInt8] {
        let key = SaltedPasswordCache.Key(variant: variant, password: preparedPassword, salt: salt, iterations: iterations)
        if let cached = saltedPasswords?.value(for: key) { return cached }
        let value = Self.pbkdf2(password: preparedPassword, salt: salt, iterations: iterations, variant: variant)
        saltedPasswords?.store(value, for: key)
        return value
    }

    static func pbkdf2(password: String, salt: [UInt8], iterations: Int, variant: Variant) -> [UInt8] {
        let passwordBytes = Array(password.utf8)
        let length = variant == .sha1 ? Int(CC_SHA1_DIGEST_LENGTH) : Int(CC_SHA256_DIGEST_LENGTH)
        let algorithm = variant == .sha1 ? CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1) : CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256)
        var derived = [UInt8](repeating: 0, count: length)
        let status = passwordBytes.withUnsafeBufferPointer { passwordBuffer in
            passwordBuffer.withMemoryRebound(to: CChar.self) { passwordChars in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    passwordChars.baseAddress, passwordBytes.count,
                    salt, salt.count,
                    algorithm, UInt32(clamping: iterations),
                    &derived, length
                )
            }
        }
        // CCKeyDerivationPBKDF fails only for invalid parameters, which these never are.
        precondition(status == kCCSuccess, "PBKDF2 failed with status \(status)")
        return derived
    }

    private func hmac(key: [UInt8], _ message: [UInt8]) -> [UInt8] {
        let symmetricKey = SymmetricKey(data: key)
        switch variant {
        case .sha1: return Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: symmetricKey))
        case .sha256: return Array(HMAC<SHA256>.authenticationCode(for: message, using: symmetricKey))
        }
    }

    private func hash(_ data: [UInt8]) -> [UInt8] {
        switch variant {
        case .sha1: Array(Insecure.SHA1.hash(data: data))
        case .sha256: Array(SHA256.hash(data: data))
        }
    }
}

/// Salted passwords already derived in this session, so each new pooled connection skips the
/// deliberately slow PBKDF2. Kept in memory only, for the session's lifetime.
final class SaltedPasswordCache: Sendable {
    struct Key: Hashable, Sendable {
        var variant: SCRAMConversation.Variant
        var password: String
        var salt: [UInt8]
        var iterations: Int
    }

    private let values = LockedValue<[Key: [UInt8]]>([:])

    func value(for key: Key) -> [UInt8]? {
        values.withLock { $0[key] }
    }

    func store(_ value: [UInt8], for key: Key) {
        values.withLock { $0[key] = value }
    }
}
