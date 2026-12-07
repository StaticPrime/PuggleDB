import Foundation

/// One token of a statement's text, by its byte range in the UTF-8 text.
struct RedshiftStandInToken: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        /// Spaces, tabs and line breaks.
        case space
        /// `-- …` to the end of the line, or `/* … */` (nested ones too).
        case comment
        /// An unquoted name or keyword. A `#` before a name (`#sales`) belongs to it: Redshift's temporary-table names.
        case word
        /// `"…"`, a doubled `""` standing for one quote.
        case quotedName
        /// `'…'`: a backslash escapes the next character, as on Redshift, and a doubled `''` stands for one quote.
        case string
        /// `E'…'`, which Redshift isn't known to accept.
        case escapeString
        /// `$tag$…$tag$`.
        case dollarString
        /// `42`, `3.5`, `.5`, `1e-3`.
        case number
        /// `$1`.
        case parameter
        /// `(`, `)`, `,`, `;`, `[`, `]`, `.`, `::` and `:`.
        case punctuation
        /// A run of operator characters: `=`, `<>`, `||`, `~~*` …
        case operatorSymbol
    }

    var kind: Kind
    var range: Range<Int>

    /// Whether the token says something: not a space or a comment.
    var isSignificant: Bool { kind != .space && kind != .comment }
}

/// A text split into tokens the way the backend reads it, with `standard_conforming_strings` off: a backslash inside an
/// ordinary string is an escape. The stand-in's own tokenizer, independent of the client's, so neither can hide the
/// other's mistakes.
struct RedshiftStandInTokens: Sendable {
    let bytes: [UInt8]
    let tokens: [RedshiftStandInToken]

    init(_ text: String) {
        bytes = Array(text.utf8)
        tokens = Self.scan(bytes)
    }

    /// The token's text, as written.
    func text(_ token: RedshiftStandInToken) -> String {
        String(decoding: bytes[token.range], as: UTF8.self)
    }

    /// The text of a byte range, as written.
    func text(_ range: Range<Int>) -> String {
        String(decoding: bytes[range], as: UTF8.self)
    }

    /// A word's text in upper case (ASCII letters only), for keyword matching; empty for other tokens.
    func keyword(_ token: RedshiftStandInToken) -> String {
        guard token.kind == .word else { return "" }
        return String(decoding: bytes[token.range].map { $0 >= 0x61 && $0 <= 0x7A ? $0 - 0x20 : $0 }, as: UTF8.self)
    }

    /// The name a word or quoted name stands for: a word in lower case; a quoted name without its quotes, folded to
    /// lower case too unless `caseSensitive` (Redshift's `enable_case_sensitive_identifier`) or `keepCase` (user names
    /// keep the case they're quoted in). Nil for other tokens.
    func name(_ token: RedshiftStandInToken, caseSensitive: Bool = false, keepCase: Bool = false) -> String? {
        switch token.kind {
        case .word:
            return String(decoding: bytes[token.range].map(Self.lowercased), as: UTF8.self)
        case .quotedName:
            let inner = String(decoding: bytes[(token.range.lowerBound + 1)..<max(token.range.lowerBound + 1, token.range.upperBound - 1)], as: UTF8.self)
                .replacingOccurrences(of: "\"\"", with: "\"")
            return caseSensitive || keepCase ? inner : Self.foldASCII(inner)
        default:
            return nil
        }
    }

    /// What a string token stands for: the escapes of an ordinary or `E'…'` string resolved, a dollar-quoted string's
    /// body as it is. Nil for other tokens.
    func stringValue(_ token: RedshiftStandInToken) -> String? {
        switch token.kind {
        case .string, .escapeString:
            let start = token.kind == .string ? token.range.lowerBound + 1 : token.range.lowerBound + 2
            let end = max(start, bytes[token.range.upperBound - 1] == UInt8(ascii: "'") ? token.range.upperBound - 1 : token.range.upperBound)
            return Self.unescape(bytes[start..<end])
        case .dollarString:
            var tagEnd = token.range.lowerBound + 1
            while tagEnd < token.range.upperBound, bytes[tagEnd] != UInt8(ascii: "$") { tagEnd += 1 }
            let tagLength = tagEnd + 1 - token.range.lowerBound
            let start = token.range.lowerBound + tagLength
            let end = max(start, token.range.upperBound - tagLength)
            return String(decoding: bytes[start..<end], as: UTF8.self)
        default:
            return nil
        }
    }

    /// The 1-based character position of a byte offset, as PostgreSQL counts error positions.
    func characterPosition(ofByte offset: Int) -> Int {
        var count = 1
        for index in 0..<min(offset, bytes.count) where bytes[index] & 0xC0 != 0x80 { count += 1 }
        return count
    }

    /// The token-index ranges of the statements, split at each `;` that isn't inside a string, a quoted name, a
    /// comment or a dollar-quoted body. Each range includes its `;`; trailing space after the last `;` is a range of
    /// its own only when it holds something significant.
    func statementRanges() -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var start = 0
        for (index, token) in tokens.enumerated() where token.kind == .punctuation && bytes[token.range.lowerBound] == UInt8(ascii: ";") {
            ranges.append(start..<(index + 1))
            start = index + 1
        }
        if start < tokens.count {
            if tokens[start...].contains(where: \.isSignificant) || ranges.isEmpty {
                ranges.append(start..<tokens.count)
            } else if let last = ranges.indices.last {
                ranges[last] = ranges[last].lowerBound..<tokens.count
            }
        }
        return ranges
    }

    // MARK: Scanning

    static func lowercased(_ byte: UInt8) -> UInt8 { byte >= 0x41 && byte <= 0x5A ? byte + 0x20 : byte }

    /// ASCII letters folded to lower case, as Redshift folds names; other characters kept.
    static func foldASCII(_ text: String) -> String {
        String(decoding: Array(text.utf8).map(lowercased), as: UTF8.self)
    }

    static func isNameStart(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A) || byte == UInt8(ascii: "_") || byte >= 0x80
    }

    static func isNameByte(_ byte: UInt8) -> Bool {
        isNameStart(byte) || isDigit(byte) || byte == UInt8(ascii: "$")
    }

    static func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }

    static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (byte >= 0x09 && byte <= 0x0D) }

    static func isOperatorByte(_ byte: UInt8) -> Bool {
        "+-*/<>=~!@#%^&|`?".utf8.contains(byte)
    }

    private static func scan(_ bytes: [UInt8]) -> [RedshiftStandInToken] {
        var tokens: [RedshiftStandInToken] = []
        var index = 0
        let count = bytes.count
        func peek(_ offset: Int) -> UInt8? { index + offset < count ? bytes[index + offset] : nil }
        while index < count {
            let start = index
            let byte = bytes[index]
            let kind: RedshiftStandInToken.Kind
            if isSpace(byte) {
                while index < count, isSpace(bytes[index]) { index += 1 }
                kind = .space
            } else if byte == UInt8(ascii: "-"), peek(1) == UInt8(ascii: "-") {
                while index < count, bytes[index] != 0x0A { index += 1 }
                kind = .comment
            } else if byte == UInt8(ascii: "/"), peek(1) == UInt8(ascii: "*") {
                var depth = 0
                while index < count {
                    if bytes[index] == UInt8(ascii: "/"), index + 1 < count, bytes[index + 1] == UInt8(ascii: "*") {
                        depth += 1
                        index += 2
                    } else if bytes[index] == UInt8(ascii: "*"), index + 1 < count, bytes[index + 1] == UInt8(ascii: "/") {
                        depth -= 1
                        index += 2
                        if depth == 0 { break }
                    } else {
                        index += 1
                    }
                }
                kind = .comment
            } else if byte == UInt8(ascii: "'") {
                index = endOfString(bytes, from: index + 1)
                kind = .string
            } else if (byte == UInt8(ascii: "E") || byte == UInt8(ascii: "e")), peek(1) == UInt8(ascii: "'") {
                index = endOfString(bytes, from: index + 2)
                kind = .escapeString
            } else if byte == UInt8(ascii: "\"") {
                index += 1
                while index < count {
                    if bytes[index] == UInt8(ascii: "\"") {
                        if index + 1 < count, bytes[index + 1] == UInt8(ascii: "\"") { index += 2; continue }
                        index += 1
                        break
                    }
                    index += 1
                }
                kind = .quotedName
            } else if byte == UInt8(ascii: "$") {
                if let next = peek(1), isDigit(next) {
                    index += 1
                    while index < count, isDigit(bytes[index]) { index += 1 }
                    kind = .parameter
                } else if let tagEnd = dollarTagEnd(bytes, from: index) {
                    let tag = bytes[index..<tagEnd]
                    index = tagEnd
                    var closed = false
                    while index < count {
                        if bytes[index] == UInt8(ascii: "$"), index + tag.count <= count, bytes[index..<(index + tag.count)].elementsEqual(tag) {
                            index += tag.count
                            closed = true
                            break
                        }
                        index += 1
                    }
                    if !closed { index = count }
                    kind = .dollarString
                } else {
                    index += 1
                    kind = .punctuation
                }
            } else if byte == UInt8(ascii: "#"), let next = peek(1), isNameStart(next) {
                index += 1
                while index < count, isNameByte(bytes[index]) { index += 1 }
                kind = .word
            } else if isNameStart(byte) {
                while index < count, isNameByte(bytes[index]) { index += 1 }
                kind = .word
            } else if isDigit(byte) || (byte == UInt8(ascii: ".") && peek(1).map(isDigit) == true) {
                while index < count, isDigit(bytes[index]) { index += 1 }
                if index < count, bytes[index] == UInt8(ascii: "."), !(index + 1 < count && bytes[index + 1] == UInt8(ascii: ".")) {
                    index += 1
                    while index < count, isDigit(bytes[index]) { index += 1 }
                }
                if index < count, bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E") {
                    var probe = index + 1
                    if probe < count, bytes[probe] == UInt8(ascii: "+") || bytes[probe] == UInt8(ascii: "-") { probe += 1 }
                    if probe < count, isDigit(bytes[probe]) {
                        index = probe
                        while index < count, isDigit(bytes[index]) { index += 1 }
                    }
                }
                kind = .number
            } else if byte == UInt8(ascii: ":") {
                index += peek(1) == UInt8(ascii: ":") ? 2 : 1
                kind = .punctuation
            } else if "(),;[].".utf8.contains(byte) {
                index += 1
                kind = .punctuation
            } else if isOperatorByte(byte) {
                index = endOfOperator(bytes, from: index)
                kind = .operatorSymbol
            } else {
                index += 1
                kind = .punctuation
            }
            tokens.append(RedshiftStandInToken(kind: kind, range: start..<index))
        }
        return tokens
    }

    /// The end of a `'…'` string whose body starts at `from`: a backslash escapes the next byte, `''` is one quote.
    private static func endOfString(_ bytes: [UInt8], from: Int) -> Int {
        var index = from
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "\\"):
                index += 2
            case UInt8(ascii: "'"):
                if index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "'") {
                    index += 2
                } else {
                    return index + 1
                }
            default:
                index += 1
            }
        }
        return bytes.count
    }

    /// Where a `$tag$` opening at `from` ends, or nil when the `$` doesn't open one.
    private static func dollarTagEnd(_ bytes: [UInt8], from: Int) -> Int? {
        var index = from + 1
        if index < bytes.count, bytes[index] == UInt8(ascii: "$") { return index + 1 }
        guard index < bytes.count, isNameStart(bytes[index]) else { return nil }
        while index < bytes.count, isNameStart(bytes[index]) || isDigit(bytes[index]) { index += 1 }
        return index < bytes.count && bytes[index] == UInt8(ascii: "$") ? index + 1 : nil
    }

    /// The end of an operator starting at `from`, by PostgreSQL's rules: it stops before `--` or `/*`, and a name of
    /// several characters ends in `+` or `-` only when it also holds one of `~!@#%^&|`?`.
    private static func endOfOperator(_ bytes: [UInt8], from: Int) -> Int {
        var end = from
        while end < bytes.count, isOperatorByte(bytes[end]) {
            if end > from, bytes[end - 1] == UInt8(ascii: "-"), bytes[end] == UInt8(ascii: "-") { end -= 1; break }
            if end > from, bytes[end - 1] == UInt8(ascii: "/"), bytes[end] == UInt8(ascii: "*") { end -= 1; break }
            if bytes[end] == UInt8(ascii: "-"), end + 1 < bytes.count, bytes[end + 1] == UInt8(ascii: "-") { break }
            if bytes[end] == UInt8(ascii: "/"), end + 1 < bytes.count, bytes[end + 1] == UInt8(ascii: "*") { break }
            end += 1
        }
        if end == from { return from + 1 }
        if end - from > 1, !bytes[from..<end].contains(where: { "~!@#%^&|`?".utf8.contains($0) }) {
            while end - from > 1, bytes[end - 1] == UInt8(ascii: "+") || bytes[end - 1] == UInt8(ascii: "-") { end -= 1 }
        }
        return end
    }

    /// An ordinary string's body with its escapes resolved: `''` and `\'` are a quote, `\\` a backslash, `\n`, `\t`,
    /// `\r`, `\b` and `\f` control characters, `\ooo` and `\xhh` bytes, and any other `\c` the character itself.
    private static func unescape(_ body: ArraySlice<UInt8>) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(body.count)
        var index = body.startIndex
        while index < body.endIndex {
            let byte = body[index]
            if byte == UInt8(ascii: "'"), index + 1 < body.endIndex, body[index + 1] == UInt8(ascii: "'") {
                out.append(byte)
                index += 2
            } else if byte == UInt8(ascii: "\\"), index + 1 < body.endIndex {
                let next = body[index + 1]
                index += 2
                switch next {
                case UInt8(ascii: "n"): out.append(0x0A)
                case UInt8(ascii: "t"): out.append(0x09)
                case UInt8(ascii: "r"): out.append(0x0D)
                case UInt8(ascii: "b"): out.append(0x08)
                case UInt8(ascii: "f"): out.append(0x0C)
                case UInt8(ascii: "0")...UInt8(ascii: "7"):
                    var value = Int(next - 0x30)
                    var digits = 1
                    while digits < 3, index < body.endIndex, body[index] >= 0x30, body[index] <= 0x37 {
                        value = value * 8 + Int(body[index] - 0x30)
                        index += 1
                        digits += 1
                    }
                    out.append(UInt8(truncatingIfNeeded: value))
                case UInt8(ascii: "x"):
                    var value = 0
                    var digits = 0
                    while digits < 2, index < body.endIndex, let digit = hexValue(body[index]) {
                        value = value * 16 + digit
                        index += 1
                        digits += 1
                    }
                    if digits == 0 { out.append(next) } else { out.append(UInt8(value)) }
                default:
                    out.append(next)
                }
            } else {
                out.append(byte)
                index += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func hexValue(_ byte: UInt8) -> Int? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): Int(byte - 0x30)
        case UInt8(ascii: "a")...UInt8(ascii: "f"): Int(byte - 0x61 + 10)
        case UInt8(ascii: "A")...UInt8(ascii: "F"): Int(byte - 0x41 + 10)
        default: nil
        }
    }
}

/// Writing SQL text for the backend, which reads ordinary strings with backslash escapes. Values go in dollar quotes,
/// so nothing in them needs escaping.
enum RedshiftStandInSQLText {
    /// `text` in dollar quotes whose tag doesn't occur in it: `$s$…$s$`, or `$s1$…$s1$` and so on.
    static func dollarQuoted(_ text: String) -> String {
        var tag = "$s$"
        var counter = 0
        while text.contains(tag) || text.hasSuffix(String(tag.dropLast())) {
            counter += 1
            tag = "$s\(counter)$"
        }
        return tag + text + tag
    }

    /// A name quoted for the backend: `"name"`, an inner quote doubled.
    static func quotedName(_ name: String) -> String {
        "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// A text value for the backend, or NULL.
    static func value(_ text: String?) -> String {
        text.map(dollarQuoted) ?? "NULL"
    }

    /// A JSON object's text from its members, for the procedures that take attributes as JSON.
    static func json(_ object: [String: Any?]) -> String {
        func encode(_ value: Any?) -> String {
            switch value {
            case nil: return "null"
            case let text as String: return jsonString(text)
            case let flag as Bool: return flag ? "true" : "false"
            case let number as Int: return String(number)
            case let number as Int64: return String(number)
            case let list as [Any?]: return "[" + list.map(encode).joined(separator: ",") + "]"
            case let object as [String: Any?]:
                return "{" + object.keys.sorted().map { jsonString($0) + ":" + encode(object[$0] ?? nil) }.joined(separator: ",") + "}"
            default: return "null"
            }
        }
        return encode(object)
    }

    /// A JSON string literal.
    static func jsonString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}
