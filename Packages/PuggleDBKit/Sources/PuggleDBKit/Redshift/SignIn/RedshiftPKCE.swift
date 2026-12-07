import CryptoKit
import Foundation

/// PKCE for a sign-in with an authorization code (RFC 7636, method S256): a random verifier PuggleDB keeps, and its
/// challenge, which goes with the authorization request. Only whoever holds the verifier can exchange the code the
/// browser brings back, so a code another app catches is no use to it.
struct RedshiftPKCE: Hashable, Sendable {
    /// The challenge method PuggleDB uses: SHA-256.
    static let method = "S256"

    /// 60 random bytes as base64url without padding: 80 characters, inside the 43 to 128 that RFC 7636 allows.
    let verifier: String

    /// A fresh verifier.
    init() {
        verifier = Self.randomText(bytes: 60)
    }

    /// A given verifier, for tests.
    init(verifier: String) {
        self.verifier = verifier
    }

    /// base64url(SHA-256(verifier)) without padding.
    var challenge: String { Self.challenge(for: verifier) }

    /// The S256 challenge for a verifier.
    static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    /// Random bytes from the system's secure generator as URL-safe text: a state, a nonce, a verifier.
    static func randomText(bytes count: Int = 32) -> String {
        var generator = SystemRandomNumberGenerator()
        return base64URL(Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    }

    /// Base64url without padding (RFC 4648 §5).
    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// The bytes of base64url text, with or without padding; nil when it isn't base64url.
    static func decodeBase64URL(_ text: some StringProtocol) -> Data? {
        var standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let remainder = standard.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 { standard += String(repeating: "=", count: 4 - remainder) }
        return Data(base64Encoded: standard)
    }
}
