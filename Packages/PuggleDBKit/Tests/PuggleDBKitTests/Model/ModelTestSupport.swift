@testable import PuggleDBKit

/// Helpers shared by the T4 model tests in this folder.
enum ModelTestSupport {
    /// Where a connection string can be cut apart: its own delimiters, plus the whitespace,
    /// quotes, angle brackets and backticks that surround one in prose. A parser or redactor that
    /// splits a password at one of these can leak the pieces even when the whole password never appears.
    private static let uriDelimiters = Set(":/?#[]@!$&'()*+,;=%\"<>` \t\n")

    /// True when `text` shows `secret`, or any piece of it (between URI delimiters) at least four
    /// characters long. Test secrets use words like "zebra" that no message copy contains.
    static func text(_ text: String, leaks secret: String) -> Bool {
        if text.contains(secret) { return true }
        return secret.split(whereSeparator: uriDelimiters.contains).contains { piece in
            piece.count >= 4 && text.contains(piece)
        }
    }

    /// `host[:port]` for expected values.
    static func address(_ host: String, _ port: Int? = nil) -> HostAddress {
        HostAddress(host: host, port: port)
    }

    static func option(_ key: String, _ value: String) -> ConnectionOption {
        ConnectionOption(key: key, value: value)
    }
}

extension ConnectionStringError {
    /// The error without `invalidOptionValue`'s advice ("Use true or false"), which is copy
    /// rather than behavior, so tests compare only the key and value.
    var withoutAdvice: ConnectionStringError {
        if case let .invalidOptionValue(key, value, _) = self {
            return .invalidOptionValue(key: key, value: value, expected: "")
        }
        return self
    }
}
