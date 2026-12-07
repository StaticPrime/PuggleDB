import Foundation

/// Snowflake's names and strings as text: quoting, folding bare names to capitals, qualified names, and string
/// literals with their backslash escapes.
enum SnowflakeNames {
    /// A name bare when Snowflake reads it back unchanged (`^[A-Z_][A-Z0-9_$]*$`, not a reserved word), otherwise in
    /// double quotes with any double quote doubled: `ORDERS`, `"orders"`, `"Order Lines"`, `"ORDER"`.
    static func quoted(_ name: String) -> String {
        isBare(name) ? name : alwaysQuoted(name)
    }

    /// A name always in double quotes.
    static func alwaysQuoted(_ name: String) -> String {
        "\"" + ScalarText.doubling("\"", in: name) + "\""
    }

    /// Whether a name may go bare: upper-case ASCII letters, digits, `_` and `$`, not starting with a digit or `$`, and
    /// not a reserved word.
    static func isBare(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, ("A"..."Z").contains(first) || first == "_" else { return false }
        guard name.unicodeScalars.allSatisfy({ ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "_" || $0 == "$" }) else { return false }
        return !SnowflakeVocabulary.reserved.contains(name)
    }

    /// `DATABASE.SCHEMA.NAME`, each part quoted as needed; empty parts are left out.
    static func qualified(_ object: RelationalObjectRef) -> String {
        qualified([object.database, object.schema, object.name])
    }

    /// The parts joined with dots, each quoted as needed; empty parts are left out.
    static func qualified(_ parts: [String]) -> String {
        parts.filter { !$0.isEmpty }.map(quoted).joined(separator: ".")
    }

    /// A bare name as Snowflake keeps it: ASCII letters in capitals.
    static func folded(_ name: String) -> String {
        String(String.UnicodeScalarView(name.unicodeScalars.map { $0.isASCII && $0.properties.isLowercase ? Unicode.Scalar($0.value - 32)! : $0 }))
    }

    /// A name as written in SQL (bare, or quoted) as Snowflake resolves it: a bare one in capitals, a quoted one as it is
    /// inside its quotes.
    static func resolved(_ written: String) -> String {
        let text = written.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasPrefix("\"") ? unquoted(text) : folded(text)
    }

    /// A quoted name without its quotes, doubled quotes undoubled: `"a""b"` is `a"b`. Text that isn't quoted comes back as
    /// it is.
    static func unquoted(_ text: String) -> String {
        guard text.hasPrefix("\"") else { return text }
        var inner = String(text.dropFirst())
        if inner.hasSuffix("\""), !inner.isEmpty { inner.removeLast() }
        return ScalarText.undoubling("\"", in: inner)
    }

    /// Whether two names as Snowflake keeps them are one: the same, scalar by scalar.
    static func same(_ lhs: String, _ rhs: String) -> Bool {
        ScalarName.same(lhs, rhs)
    }

    /// Whether two names are the same but for the case of ASCII letters: how completions match what's typed.
    static func sameIgnoringCase(_ lhs: String, _ rhs: String) -> Bool {
        folded(lhs) == folded(rhs)
    }

    // MARK: Strings

    /// A string literal Snowflake reads back as the text: `'it''s'`, a backslash doubled (Snowflake reads a backslash in
    /// a string as an escape), and NUL as `\x00`.
    static func literal(_ text: String) -> String {
        var result = "'"
        for scalar in text.unicodeScalars {
            switch scalar {
            case "'": result += "''"
            case "\\": result += "\\\\"
            case "\u{0}": result += "\\x00"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "'"
    }

    /// The text a string literal stands for: `'…'` with its escapes read (`\n`, `\t`, `\\`, `\'`, `\0`, octal `\101`, hex
    /// `\x41`, `é`; a backslash before anything else is dropped) and `''` undoubled; `$$…$$` as written between its
    /// dollars; `X'…'` as its hex digits. Text that isn't a string literal comes back as it is.
    static func unquotedString(_ text: String) -> String {
        if text.hasPrefix("$$") {
            var inner = text.dropFirst(2)
            if inner.hasSuffix("$$") { inner = inner.dropLast(2) }
            return String(inner)
        }
        if text.hasPrefix("X'") || text.hasPrefix("x'") {
            var inner = text.dropFirst(2)
            if inner.hasSuffix("'") { inner = inner.dropLast() }
            return String(inner)
        }
        guard text.hasPrefix("'") else { return text }
        var scalars = Array(text.unicodeScalars.dropFirst())
        if scalars.last == "'", !isEscaped(closing: scalars) { scalars.removeLast() }
        var result = String.UnicodeScalarView()
        var index = 0
        func hexValue(_ count: Int, from start: Int) -> (value: UInt32, length: Int)? {
            var value: UInt32 = 0
            var length = 0
            while length < count, start + length < scalars.count, let digit = Character(scalars[start + length]).hexDigitValue {
                value = value * 16 + UInt32(digit)
                length += 1
            }
            return length == count ? (value, length) : nil
        }
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "'", index + 1 < scalars.count, scalars[index + 1] == "'" {
                result.append("'")
                index += 2
                continue
            }
            guard scalar == "\\", index + 1 < scalars.count else {
                result.append(scalar)
                index += 1
                continue
            }
            let next = scalars[index + 1]
            index += 2
            switch next {
            case "n": result.append("\n")
            case "t": result.append("\t")
            case "r": result.append("\r")
            case "b": result.append("\u{8}")
            case "f": result.append("\u{C}")
            case "0"..."7":
                var value = next.value - 48
                var length = 1
                while length < 3, index < scalars.count, ("0"..."7").contains(scalars[index]) {
                    value = value * 8 + scalars[index].value - 48
                    index += 1
                    length += 1
                }
                result.append(Unicode.Scalar(value) ?? "\u{FFFD}")
            case "x":
                if let hex = hexValue(2, from: index) {
                    result.append(Unicode.Scalar(hex.value) ?? "\u{FFFD}")
                    index += hex.length
                } else {
                    result.append("x")
                }
            case "u":
                if let hex = hexValue(4, from: index) {
                    result.append(Unicode.Scalar(hex.value) ?? "\u{FFFD}")
                    index += hex.length
                } else {
                    result.append("u")
                }
            default: result.append(next)
            }
        }
        return String(result)
    }

    /// Whether a string's last quote is escaped by an odd run of backslashes before it (so it doesn't close the string).
    private static func isEscaped(closing scalars: [Unicode.Scalar]) -> Bool {
        var backslashes = 0
        var index = scalars.count - 2
        while index >= 0, scalars[index] == "\\" {
            backslashes += 1
            index -= 1
        }
        return !backslashes.isMultiple(of: 2)
    }
}
