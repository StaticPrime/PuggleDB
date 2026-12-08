import CryptoKit
import Foundation

/// The test user's virtual MFA device: a fixed TOTP secret (RFC 6238 with SHA-1, 30-second steps and six digits, as
/// AWS's virtual devices use), so tests work out the code AWS STS asks for. The secret is made up and only ever
/// local.
package enum DynamoDBStandInMFA {
    /// The device's secret in base32, as an authenticator app takes it.
    package static let secret = "PUGGLEDBDYNAMODBMFATESTKEY234567"
    /// How long each code lasts.
    package static let step: TimeInterval = 30

    /// The device's serial number in `account`: "arn:aws:iam::123456789012:mfa/puggledb-dynamodb-tester".
    package static func serialNumber(account: String) -> String {
        "arn:aws:iam::\(account):mfa/\(DynamoDBStandInConfiguration.testUserName)"
    }

    /// The step `date` falls in.
    package static func counter(at date: Date) -> UInt64 {
        UInt64(max(0, date.timeIntervalSince1970) / step)
    }

    /// The code for `date`.
    package static func code(at date: Date, secret: String = secret) -> String {
        code(counter: counter(at: date), secret: secret)
    }

    /// The code for step `counter` (RFC 4226's HOTP over the step).
    package static func code(counter: UInt64, secret: String = secret) -> String {
        let key = SymmetricKey(data: base32(secret) ?? [])
        let message = withUnsafeBytes(of: counter.bigEndian) { Data($0) }
        let digest = Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: key))
        let offset = Int(digest[digest.count - 1] & 0x0F)
        let value = (UInt32(digest[offset] & 0x7F) << 24) | (UInt32(digest[offset + 1]) << 16) | (UInt32(digest[offset + 2]) << 8)
            | UInt32(digest[offset + 3])
        let text = String(value % 1_000_000)
        return String(repeating: "0", count: 6 - text.count) + text
    }

    /// The step whose code `code` is, out of the step `date` falls in and the one either side; nil when it's none.
    package static func matchingCounter(_ code: String, at date: Date, secret: String = secret) -> UInt64? {
        let now = counter(at: date)
        return [now, now &- 1, now + 1].first { self.code(counter: $0, secret: secret) == code }
    }

    /// The bytes base32 text holds (RFC 4648, upper case, padding optional); nil when it isn't base32.
    package static func base32(_ text: String) -> [UInt8]? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var bits: UInt64 = 0
        var count = 0
        var bytes: [UInt8] = []
        for character in text.uppercased() where character != "=" {
            guard let index = alphabet.firstIndex(of: character) else { return nil }
            bits = (bits << 5) | UInt64(index)
            count += 5
            if count >= 8 {
                bytes.append(UInt8((bits >> UInt64(count - 8)) & 0xFF))
                count -= 8
            }
        }
        return bytes
    }
}
