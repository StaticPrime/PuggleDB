import CryptoKit
import Foundation
import Testing
@testable import PuggleDBKit

/// The SCRAM-SHA-256 secrets CREATE ROLE and ALTER ROLE send in place of passwords.
@Suite("PostgreSQL password secrets")
struct PGPasswordVerifierTests {
    /// Secrets PostgreSQL 17 computed itself (CREATE ROLE … PASSWORD 'text' with `password_encryption` scram-sha-256,
    /// read back from `pg_authid`), with the passwords they came from: ASCII; text SASLprep changes (a soft hyphen
    /// dropped, Ⅸ made IX, a no-break space made a space, ä and ö kept); and text SASLprep refuses or leaves empty,
    /// which PostgreSQL hashes as typed (an ASCII control character, a private-use character, a soft hyphen alone,
    /// Arabic followed by a digit, an emoji newer than Unicode 3.2).
    static let fromPostgreSQL: [(password: String, secret: String)] = [
        ("pencil", "SCRAM-SHA-256$4096:v+YcBkkazN3gPx/2P1anTA==$L2XFZen8O1CBbVAjfS9/GhDtYKRXxfhZRB2J/b+4o40=:CJtqqVGQ38SKVe+nkfjcIgWnG1FjvKLXTiHlP+hjZYs="),
        ("correct horse battery staple", "SCRAM-SHA-256$4096:kziNXkJ63aI5rydYeRZkhQ==$XAES1WxTFGWnPDAEsLtWaacF3x3mvYiKnM8piZL5h6Q=:iueroLo/xZOI5MITpIEZMjPt31TV8LwpLCrLV0NqbPQ="),
        ("p\u{E4}ssw\u{F6}rd", "SCRAM-SHA-256$4096:3QsFF65TzI2RQnfrmqrM3Q==$rOW6RTVWePU00oFGmxtHlxkYBCVTmG+KFDfFWmUI1CE=:DdjsRPQoN7wXpcCqVzXpiaXb8pVQWLErxTtAx6+KHM4="),
        ("I\u{AD}X", "SCRAM-SHA-256$4096:pixpksJ/nb+FvO6gWvgJnQ==$IISfVqMvtgzXyLxIu9kMePq4wAUz+QziPP0YVW0Yl7Q=:aDm7ZKe+Yyq+totKZBWVRMPPbFjNuaIIn92fOaMGrzA="),
        ("\u{2168}", "SCRAM-SHA-256$4096:vZIwJ5HR5YS5+Mk2sBEHIw==$LQzZXjFmTro70FEHAHuJUKDeCo/U8phFZIUVwET/j4k=:CRNO9QDO0nZyjOj0wsVQdEl/n8/jAeBC6EJUILto4nw="),
        ("a\u{A0}b", "SCRAM-SHA-256$4096:TcIVzhyhZO93UiuTToobhQ==$pOS/pz+9CJUeM85y52R+ZXuX7OIJkDQG8TrdmhUEhOY=:SAe8Epfca1U0Wtg5Z6VT0LiDH4VgW8OC7D7fr94257I="),
        ("abc\u{7}", "SCRAM-SHA-256$4096:6jPnCPS00T5yQjqp5LVnww==$vehsxjzbnUzegTdfqT/9RMjO7D0gOLXXsshiFZh8CKU=:rUeTLlT0bf3Ii1QJkLz6oC1qhQm6rIWFoIIoucTBjFk="),
        ("\u{E000}x", "SCRAM-SHA-256$4096:jFbBak/YIDoqtxXrjWkNSg==$6hrzmxbK1r2l2XR4my8f6k4T8TFNt9VBoen/hMHWrfg=:6h+1WXu0ZgTsSjXwEJLVrRS8z/Ujr8WbJJFcbVokJuk="),
        ("\u{AD}", "SCRAM-SHA-256$4096:rzpmEw+yoOSA1dGzJp5OMw==$MkYC2clL5UTS0ayVYYvE1ntnSxyfJ5/rWrqsmao8c64=:XGIQlBhJa6BhQu1ZcBuVCX0gBD+ZPeYJ03VCNehMSzs="),
        ("\u{627}1", "SCRAM-SHA-256$4096:lbozLuKm4Cn25B4UTZrL7A==$CxpB/tX2SQMwjbHbtTXfL0OxlGE7S75IS24uCk8xREE=:XEixQuEhJdu8B0druHQXOsKJopDIcjP2t+YwqwRLY8Q="),
        ("\u{1F436} pug", "SCRAM-SHA-256$4096:hSY49eJ18Xo/MLU2FNfMiQ==$Pu4lKUcXcHIfIllTQDfCCayFcnwktUCG5/AouKfL+B0=:hozF3H7LeenGCNqM0aJLLkMQS5Enf4cPGxuX6jQif8E="),
    ]

    /// A secret's iteration count and salt.
    static func saltAndIterations(of secret: String) -> (iterations: Int, salt: [UInt8])? {
        let parts = secret.split(separator: "$")
        guard parts.count == 3, parts[0] == "SCRAM-SHA-256" else { return nil }
        let header = parts[1].split(separator: ":")
        guard header.count == 2, let iterations = Int(header[0]), let salt = Data(base64Encoded: String(header[1])) else { return nil }
        return (iterations, Array(salt))
    }

    /// A secret's StoredKey and ServerKey.
    static func keys(of secret: String) -> (storedKey: Data, serverKey: Data)? {
        let parts = secret.split(separator: "$")
        guard parts.count == 3 else { return nil }
        let keys = parts[2].split(separator: ":")
        guard keys.count == 2, let stored = Data(base64Encoded: String(keys[0])), let server = Data(base64Encoded: String(keys[1])) else { return nil }
        return (stored, server)
    }

    @Test("With PostgreSQL's salt, the secret is the one PostgreSQL computed, SASLprep included: catches a role that can't sign in")
    func matchesPostgreSQL() throws {
        for vector in Self.fromPostgreSQL {
            let (iterations, salt) = try #require(Self.saltAndIterations(of: vector.secret))
            let scalars = vector.password.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: " ")
            #expect(PGPasswordVerifier.scramSHA256(vector.password, salt: salt, iterations: iterations) == vector.secret, "password \(scalars)")
        }
    }

    @Test("The secret proves RFC 7677's exchange as a server checks one: the client's proof against StoredKey, the server's signature from ServerKey")
    func rfc7677() throws {
        let salt = try #require(Data(base64Encoded: "W22ZaJ0SNY7soEsUEjb6gQ=="))
        let secret = PGPasswordVerifier.scramSHA256("pencil", salt: Array(salt), iterations: 4096)
        #expect(secret.hasPrefix("SCRAM-SHA-256$4096:W22ZaJ0SNY7soEsUEjb6gQ==$"))
        let (storedKey, serverKey) = try #require(Self.keys(of: secret))
        let nonce = "rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0"
        let authMessage = Data("n=user,r=rOprNGfwEbeRWgbNEkqO,r=\(nonce),s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096,c=biws,r=\(nonce)".utf8)
        let proof = try #require(Data(base64Encoded: "dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ="))
        let clientSignature = Data(HMAC<SHA256>.authenticationCode(for: authMessage, using: SymmetricKey(data: storedKey)))
        let clientKey = Data(zip(proof, clientSignature).map { $0 ^ $1 })
        #expect(Data(SHA256.hash(data: clientKey)) == storedKey)
        let serverSignature = Data(HMAC<SHA256>.authenticationCode(for: authMessage, using: SymmetricKey(data: serverKey)))
        #expect(serverSignature.base64EncodedString() == "6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=")
    }

    @Test("A new secret has 4096 iterations, 16 random bytes of salt and 32-byte keys, and a new salt each time")
    func newSecrets() throws {
        let first = PGPasswordVerifier.scramSHA256("pencil")
        let second = PGPasswordVerifier.scramSHA256("pencil")
        #expect(first != second)
        let (iterations, salt) = try #require(Self.saltAndIterations(of: first))
        #expect(iterations == 4096)
        #expect(salt.count == 16)
        #expect(salt != (try #require(Self.saltAndIterations(of: second))).salt)
        let (storedKey, serverKey) = try #require(Self.keys(of: first))
        #expect(storedKey.count == 32 && serverKey.count == 32)
        #expect(PGPasswordVerifier.scramSHA256("pencil", salt: salt, iterations: 4096) == first)
    }

    @Test("Passwords are prepared as PostgreSQL prepares them: ASCII as typed, others through SASLprep unless it refuses them or leaves nothing")
    func preparing() {
        #expect(PGPasswordVerifier.prepared("tab\there") == "tab\there")
        #expect(PGPasswordVerifier.prepared("I\u{AD}X") == "IX")
        #expect(PGPasswordVerifier.prepared("\u{2168}") == "IX")
        #expect(PGPasswordVerifier.prepared("a\u{A0}b") == "a b")
        #expect(PGPasswordVerifier.prepared("\u{AD}") == "\u{AD}")
        #expect(PGPasswordVerifier.prepared("\u{E000}x") == "\u{E000}x")
    }
}
