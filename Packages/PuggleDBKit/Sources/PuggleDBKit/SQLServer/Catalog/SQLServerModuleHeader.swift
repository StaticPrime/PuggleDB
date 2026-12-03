import Foundation

/// What the start of a module’s definition says: its kind, where its name is written, and its parameters’ defaults.
/// The catalog keeps defaults only for CLR modules (`sys.parameters.default_value`), so a T-SQL procedure’s or
/// function’s defaults are read from its text; and `sp_rename` leaves the old name in the text, so the name’s place is
/// found to put the current one there.
struct SQLServerModuleHeader: Hashable, Sendable {
    /// A parameter as the header declares it.
    struct Parameter: Hashable, Sendable {
        /// The name as written, with its `@`.
        var name: String
        /// The default as written (`NULL`, `N'%'`, `-1`); nil without one.
        var defaultValue: String?
    }

    /// The kind of module, upper case and in full: "PROCEDURE", "FUNCTION", "VIEW", "TRIGGER", "DEFAULT", "RULE".
    var kind: String
    /// Where the name is written, from its first part to its last (`[dbo].[usp_orders]`).
    var nameRange: Range<String.Index>
    /// The name’s parts as written, without their brackets or quotes: ["dbo", "usp_orders"].
    var nameParts: [String]
    /// The parameters, in order (procedures and functions).
    var parameters: [Parameter]

    /// Each parameter’s default by its name in lower case ("@since": "NULL").
    var defaults: [String: String] {
        var defaults: [String: String] = [:]
        for parameter in parameters {
            if let value = parameter.defaultValue { defaults[parameter.name.lowercased()] = value }
        }
        return defaults
    }

    /// Reads the header of a `CREATE` (or `CREATE OR ALTER`, or `ALTER`) statement; nil for text that doesn’t start
    /// with one (comments and blank lines before it are skipped).
    init?(_ text: String) {
        var scanner = Scanner(text)
        guard let verb = scanner.next(), verb.isWord("CREATE") || verb.isWord("ALTER") else { return nil }
        var token = scanner.next()
        if verb.isWord("CREATE"), token?.isWord("OR") == true {
            guard scanner.next()?.isWord("ALTER") == true else { return nil }
            token = scanner.next()
        }
        guard let kindToken = token, kindToken.kind == .word else { return nil }
        let kind = kindToken.text.uppercased() == "PROC" ? "PROCEDURE" : kindToken.text.uppercased()
        // The name: one to four parts, separated by dots.
        var parts: [Scanner.Token] = []
        guard let first = scanner.next(), first.isName else { return nil }
        parts.append(first)
        var lookahead = scanner.next()
        while let dot = lookahead, dot.isSymbol(".") {
            guard let part = scanner.next(), part.isName else { return nil }
            parts.append(part)
            lookahead = scanner.next()
        }
        self.kind = kind
        nameRange = parts[0].range.lowerBound..<parts[parts.count - 1].range.upperBound
        nameParts = parts.map(\.text)
        parameters = kind == "PROCEDURE" || kind == "FUNCTION" ? Self.parameters(after: lookahead, scanner: &scanner, text: text, kind: kind) : []
    }

    /// The parameter list that starts at `token`: in parentheses for a function (and optionally a procedure), up to
    /// AS, WITH or FOR for a procedure without them.
    private static func parameters(after token: Scanner.Token?, scanner: inout Scanner, text: String, kind: String) -> [Parameter] {
        var current = token
        // A numbered procedure (`usp;2`).
        if kind == "PROCEDURE", current?.isSymbol(";") == true {
            _ = scanner.next()
            current = scanner.next()
        }
        let parenthesized = current?.isSymbol("(") == true
        if parenthesized { current = scanner.next() }
        var parameters: [Parameter] = []
        while let name = current, name.kind == .word, name.text.hasPrefix("@") {
            var depth = 0
            var sawType = false
            var defaultStart: String.Index?
            var defaultEnd: String.Index?
            var ended = false
            current = scanner.next()
            loop: while let token = current {
                if depth == 0 {
                    if token.isSymbol(",") {
                        current = scanner.next()
                        break loop
                    }
                    if token.isSymbol(")") {
                        ended = true
                        break loop
                    }
                    if token.isWord("OUT") || token.isWord("OUTPUT") || token.isWord("READONLY") || token.isWord("VARYING") {
                        sawType = true
                        current = scanner.next()
                        continue
                    }
                    if !parenthesized, token.isWord("WITH") || token.isWord("FOR") || (token.isWord("AS") && sawType) {
                        ended = true
                        break loop
                    }
                    if token.isWord("AS"), !sawType {
                        current = scanner.next()
                        continue
                    }
                    if token.isSymbol("="), defaultStart == nil {
                        current = scanner.next()
                        guard let value = current else { break loop }
                        defaultStart = value.range.lowerBound
                        defaultEnd = value.range.upperBound
                        // A sign belongs to the number after it.
                        if value.isSymbol("-") || value.isSymbol("+"), let number = scanner.next() {
                            defaultEnd = number.range.upperBound
                        }
                        current = scanner.next()
                        continue
                    }
                }
                if token.isSymbol("(") { depth += 1 }
                if token.isSymbol(")") { depth -= 1 }
                sawType = true
                current = scanner.next()
            }
            var value: String?
            if let defaultStart, let defaultEnd, defaultStart < defaultEnd {
                value = String(text.unicodeScalars[defaultStart..<defaultEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            parameters.append(Parameter(name: name.text, defaultValue: value))
            if ended { break }
        }
        return parameters
    }

    // MARK: Tokens

    /// Reads T-SQL tokens one at a time, skipping white space and comments (`--` to the line’s end, and `/* */`, which
    /// nest). It reads scalar by scalar, as the server does: a mark joined to a bracket, a quote or a comment’s end is a
    /// character of its own.
    struct Scanner {
        struct Token {
            enum Kind { case word, quotedName, string, number, symbol }
            var kind: Kind
            /// A word as written, a quoted name without its quotes (doubled quotes made single), a string or number as
            /// written, or a symbol’s one character.
            var text: String
            var range: Range<String.Index>

            func isWord(_ word: String) -> Bool { kind == .word && text.caseInsensitiveCompare(word) == .orderedSame }
            func isSymbol(_ symbol: String) -> Bool { kind == .symbol && text == symbol }
            /// A name’s part: a word that isn’t a variable, or a quoted name.
            var isName: Bool { (kind == .word && !text.hasPrefix("@")) || kind == .quotedName }
        }

        private let text: String.UnicodeScalarView
        private var index: String.Index

        init(_ text: String) {
            self.text = text.unicodeScalars
            index = text.startIndex
        }

        /// The next token; nil at the end of the text (or inside an unclosed comment, quote or name).
        mutating func next() -> Token? {
            skipSpaceAndComments()
            guard index < text.endIndex else { return nil }
            let start = index
            let scalar = text[index]
            if scalar == "[" { return delimited(close: "]", from: start, kind: .quotedName) }
            if scalar == "\"" { return delimited(close: "\"", from: start, kind: .quotedName) }
            if scalar == "'" { return delimited(close: "'", from: start, kind: .string) }
            if scalar == "N" || scalar == "n", let after = text.index(index, offsetBy: 1, limitedBy: text.endIndex), after < text.endIndex,
               text[after] == "'" {
                index = after
                guard var token = delimited(close: "'", from: after, kind: .string) else { return nil }
                token.range = start..<token.range.upperBound
                token.text = String(text[token.range])
                return token
            }
            if Self.isNumber(scalar) || (scalar == "." && peekIsDigit(after: index)) {
                while index < text.endIndex, text[index].properties.isAlphabetic || Self.isNumber(text[index]) || text[index] == "."
                        || text[index] == "+" && isExponent(before: index) || text[index] == "-" && isExponent(before: index) {
                    index = text.index(after: index)
                }
                return Token(kind: .number, text: String(text[start..<index]), range: start..<index)
            }
            if Self.isWordPart(scalar), scalar != "$" {
                while index < text.endIndex, Self.isWordPart(text[index]) { index = text.index(after: index) }
                return Token(kind: .word, text: String(text[start..<index]), range: start..<index)
            }
            index = text.index(after: index)
            return Token(kind: .symbol, text: String(scalar), range: start..<index)
        }

        /// Whether a scalar can be part of a word: a letter, a digit, `_ @ # $`, and beyond ASCII anything that isn’t white
        /// space (an accent may be a scalar of its own).
        static func isWordPart(_ scalar: Unicode.Scalar) -> Bool {
            guard scalar.isASCII else { return !scalar.properties.isWhitespace }
            return scalar.properties.isAlphabetic || isNumber(scalar) || scalar == "_" || scalar == "@" || scalar == "#" || scalar == "$"
        }

        private static func isNumber(_ scalar: Unicode.Scalar) -> Bool {
            scalar.properties.numericType != nil
        }

        /// A quoted name or string from `start` (at its opening quote) to its closing one; a doubled closing quote is
        /// one character of the content.
        private mutating func delimited(close: Unicode.Scalar, from start: String.Index, kind: Token.Kind) -> Token? {
            index = text.index(after: start)
            var content = String.UnicodeScalarView()
            while index < text.endIndex {
                let scalar = text[index]
                index = text.index(after: index)
                if scalar == close {
                    if index < text.endIndex, text[index] == close {
                        content.append(close)
                        index = text.index(after: index)
                        continue
                    }
                    let range = start..<index
                    return Token(kind: kind, text: kind == .string ? String(text[range]) : String(content), range: range)
                }
                content.append(scalar)
            }
            return nil
        }

        private func peekIsDigit(after position: String.Index) -> Bool {
            let next = text.index(after: position)
            return next < text.endIndex && Self.isNumber(text[next])
        }

        /// Whether the sign at `position` follows a number’s exponent (`1.5e-3`).
        private func isExponent(before position: String.Index) -> Bool {
            guard position > text.startIndex else { return false }
            let previous = text[text.index(before: position)]
            return previous == "e" || previous == "E"
        }

        private mutating func skipSpaceAndComments() {
            while index < text.endIndex {
                if text[index].properties.isWhitespace {
                    index = text.index(after: index)
                } else if isAt("--") {
                    while index < text.endIndex, text[index] != "\n", text[index] != "\r" { index = text.index(after: index) }
                } else if isAt("/*") {
                    var depth = 0
                    while index < text.endIndex {
                        if isAt("/*") {
                            depth += 1
                            index = text.index(index, offsetBy: 2)
                        } else if isAt("*/") {
                            depth -= 1
                            index = text.index(index, offsetBy: 2)
                            if depth == 0 { break }
                        } else {
                            index = text.index(after: index)
                        }
                    }
                } else {
                    return
                }
            }
        }

        /// Whether the text goes on with `mark`.
        private func isAt(_ mark: String) -> Bool {
            text[index...].starts(with: mark.unicodeScalars)
        }
    }
}

extension SQLServerModuleHeader {
    /// The definition with its name written as `current` when the text names it otherwise, as it does after
    /// `sp_rename`. Names are compared without brackets and ignoring case, and a definition without a readable header
    /// is returned as it is.
    static func definition(_ text: String, renamedTo current: RelationalObjectRef) -> String {
        guard let header = SQLServerModuleHeader(text), let name = header.nameParts.last else { return text }
        let schema = header.nameParts.count >= 2 ? header.nameParts[header.nameParts.count - 2] : nil
        let sameName = name.caseInsensitiveCompare(current.name) == .orderedSame
        let sameSchema = schema.map { $0.caseInsensitiveCompare(current.schema) == .orderedSame } ?? true
        guard !(sameName && sameSchema) else { return text }
        var fixed = text
        fixed.replaceSubrange(header.nameRange, with: SQLServerCatalogText.qualified(current))
        return fixed
    }
}
