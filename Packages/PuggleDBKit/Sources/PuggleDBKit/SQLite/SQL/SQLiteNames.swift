import Foundation

/// SQLite's names and literals as text: quoting, comparing names as SQLite does, and string and blob literals.
enum SQLiteNames {
    /// A name bare when SQLite reads it back unchanged (ASCII letters, digits and `_`, not starting with a digit, and not a
    /// keyword), otherwise in double quotes with any double quote doubled: `orders`, `"Order Lines"`, `"order"`.
    static func quoted(_ name: String) -> String {
        SQLiteVocabulary.needsQuotes(name) ? "\"" + ScalarText.doubling("\"", in: name) + "\"" : name
    }

    /// A name always in double quotes.
    static func alwaysQuoted(_ name: String) -> String {
        "\"" + ScalarText.doubling("\"", in: name) + "\""
    }

    /// `schema.name`, each quoted as needed; the name alone without a schema.
    static func qualified(_ schema: String, _ name: String) -> String {
        schema.isEmpty ? quoted(name) : quoted(schema) + "." + quoted(name)
    }

    /// Whether two names are one to SQLite: the same but for the case of ASCII letters.
    static func same(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.unicodeScalars)
        let right = Array(rhs.unicodeScalars)
        guard left.count == right.count else { return false }
        for (one, other) in zip(left, right) where one != other {
            guard one.isASCII, other.isASCII, Character(one).lowercased() == Character(other).lowercased() else { return false }
        }
        return true
    }

    /// A name as SQLite folds it to compare: ASCII letters in lower case.
    static func folded(_ name: String) -> String {
        String(String.UnicodeScalarView(name.unicodeScalars.map { $0.isASCII && $0.properties.isUppercase ? Unicode.Scalar($0.value + 32)! : $0 }))
    }

    /// A string literal SQLite reads back as the text: `'it''s'`. A NUL, which a literal can't hold, is joined in with
    /// `char(0)`.
    static func literal(_ text: String) -> String {
        guard text.unicodeScalars.contains("\u{0}") else { return "'" + ScalarText.doubling("'", in: text) + "'" }
        let parts = text.split(separator: "\u{0}", omittingEmptySubsequences: false).map { "'" + ScalarText.doubling("'", in: String($0)) + "'" }
        return "(" + parts.joined(separator: " || char(0) || ") + ")"
    }

    /// A blob literal for `0x…` text: `X'00FF'`; nil for text that isn't `0x` and an even number of hex digits.
    static func blobLiteral(_ text: String) -> String? {
        guard let digits = hexDigits(text) else { return nil }
        return "X'" + digits.uppercased() + "'"
    }

    /// The hex digits of `0x…` text (an even number of them, maybe none); nil for other text.
    static func hexDigits(_ text: String) -> String? {
        guard text.hasPrefix("0x") || text.hasPrefix("0X") else { return nil }
        let digits = text.dropFirst(2)
        guard digits.count.isMultiple(of: 2), digits.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        return String(digits)
    }
}
