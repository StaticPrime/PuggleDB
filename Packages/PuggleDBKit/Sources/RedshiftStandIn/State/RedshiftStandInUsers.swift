import CryptoKit
import Foundation

/// How a database user's password is kept, which decides how a front asks for it. The stand-in never keeps a password
/// itself, only what Redshift keeps.
/// [CREATE USER](https://docs.aws.amazon.com/redshift/latest/dg/r_CREATE_USER.html) gives the forms.
public enum RedshiftStandInPasswordVerifier: Sendable, Hashable {
    /// "md5" followed by the 32 hex digits of MD5(password ‖ user name): the form a plain password is kept in. Asked for
    /// with code 5.
    case md5(String)
    /// SHA-256(password ‖ salt) and the salt, from `PASSWORD 'sha256|…'`. Asked for with the digest exchange, code 13,
    /// which sends the salt as it is.
    case sha256(digest: [UInt8], salt: [UInt8])
    /// PASSWORD DISABLE: the user signs in only with temporary credentials.
    case disabled

    /// The MD5 form of `password` for `user`: "md5" + hex(MD5(password ‖ user)).
    public static func md5(password: String, user: String) -> Self {
        .md5("md5" + RedshiftStandInDigest.md5Hex(Array(password.utf8) + Array(user.utf8)))
    }

    /// The SHA-256 form of `password` with `salt` (32 random bytes when nil).
    public static func sha256(password: String, salt: [UInt8]? = nil) -> Self {
        let salt = salt ?? RedshiftStandInDigest.randomBytes(32)
        return .sha256(digest: RedshiftStandInDigest.sha256(Array(password.utf8) + salt), salt: salt)
    }

    /// The verifier a password form describes, as the stand-in's SQL keeps it on the server for a user SQL made or whose
    /// password SQL changed (`storedForm`): "md5" and 32 hex digits, "sha256|" with the digest and the salt in hex
    /// joined by "|", or "disabled". Nil for anything else.
    public init?(storedForm text: String) {
        if text == "disabled" {
            self = .disabled
            return
        }
        if text.hasPrefix("md5") {
            guard text.utf8.count == 35, RedshiftStandInDigest.bytes(hex: String(text.dropFirst(3))) != nil else { return nil }
            self = .md5(text.lowercased())
            return
        }
        let parts = text.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "sha256", let digest = RedshiftStandInDigest.bytes(hex: String(parts[1])), digest.count == 32,
              let salt = RedshiftStandInDigest.bytes(hex: String(parts[2])), !salt.isEmpty else { return nil }
        self = .sha256(digest: digest, salt: salt)
    }

    /// The form the stand-in's SQL keeps the verifier in on the server, in the role setting `pg_standin.password`, which the
    /// fronts read at sign-in: "md5…", "sha256|<digest>|<salt>" (hex) or "disabled".
    public var storedForm: String {
        switch self {
        case .md5(let verifier): verifier
        case .sha256(let digest, let salt): "sha256|" + RedshiftStandInDigest.hex(digest) + "|" + RedshiftStandInDigest.hex(salt)
        case .disabled: "disabled"
        }
    }

    /// The verifier for a seeded user.
    static func seeded(_ user: RedshiftStandInConfiguration.User) -> Self {
        switch user.passwordForm {
        case .md5: .md5(password: user.password, user: user.name)
        case .sha256: .sha256(password: user.password)
        case .disabled: .disabled
        }
    }
}

/// A database user as the fronts know it: how they check its password, and how they reach the PostgreSQL server as it.
public struct RedshiftStandInUser: Sendable, Hashable {
    /// The user's name, as clients sign in with it ("puggle", "IAM:alice", "aad:bob@example.com").
    public var name: String
    public var verifier: RedshiftStandInPasswordVerifier
    /// The password of the PostgreSQL role the user's sessions run as; the client's password never reaches the server.
    public var backendPassword: String
    /// CREATEUSER: a superuser.
    public var isSuperuser: Bool

    public init(name: String, verifier: RedshiftStandInPasswordVerifier, backendPassword: String, isSuperuser: Bool = false) {
        self.name = name
        self.verifier = verifier
        self.backendPassword = backendPassword
        self.isSuperuser = isSuperuser
    }
}

/// The hashes and random bytes the stand-in signs in with.
enum RedshiftStandInDigest {
    static func md5Hex(_ bytes: [UInt8]) -> String {
        hex(Array(Insecure.MD5.hash(data: bytes)))
    }

    static func sha256(_ bytes: [UInt8]) -> [UInt8] {
        Array(SHA256.hash(data: bytes))
    }

    static func hmacSHA256(key: [UInt8], _ bytes: [UInt8]) -> [UInt8] {
        Array(HMAC<SHA256>.authenticationCode(for: bytes, using: SymmetricKey(data: key)))
    }

    static func hex(_ bytes: [UInt8]) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var text: [UInt8] = []
        text.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            text.append(digits[Int(byte >> 4)])
            text.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: text, as: UTF8.self)
    }

    /// The bytes `text` spells in hex digits of either case; nil when it isn't an even number of them.
    static func bytes(hex text: String) -> [UInt8]? {
        let digits = Array(text.utf8)
        guard digits.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(digits.count / 2)
        var index = 0
        while index < digits.count {
            guard let high = value(ofHexDigit: digits[index]), let low = value(ofHexDigit: digits[index + 1]) else { return nil }
            bytes.append(high << 4 | low)
            index += 2
        }
        return bytes
    }

    private static func value(ofHexDigit digit: UInt8) -> UInt8? {
        switch digit {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): digit - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): digit - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): digit - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    static func randomBytes(_ count: Int) -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
    }
}
