import Foundation

/// T-SQL split into tokens, for reading the filter bar’s WHERE and ORDER BY text back into builder rows: names bare, in
/// brackets or in double quotes, strings with an `N` or without, numbers (binary `0x…` and money `$…` among them),
/// variables, operators, punctuation, and comments (block comments nest). Ranges are UTF-16 offsets in the text.
struct SQLServerBuilderTokens {
    /// What a token is.
    enum Kind: Hashable {
        /// A name or a keyword, bare.
        case word
        /// A name in brackets or double quotes.
        case quotedName
        /// `'…'` or `N'…'`.
        case string
        /// A number: `42`, `1.5e3`, `0x0A`, `$12.50`.
        case number
        /// `@name` or `@@NAME`.
        case variable
        case `operator`
        /// `(`, `)`, `,`, `.`, `;` and anything else.
        case punctuation
        case comment
    }

    /// One token, with its UTF-16 range in the text.
    struct Token: Hashable {
        var kind: Kind
        var range: NSRange
        /// A string, quoted name or block comment that the text ends inside.
        var isUnterminated = false

        /// The offset just past the token.
        var end: Int { range.location + range.length }
    }

    /// The text the tokens are in.
    let text: NSString
    /// Every token in order, comments included.
    let tokens: [Token]

    /// The tokens of `source`.
    init(_ source: String) {
        let text = source as NSString
        self.text = text
        tokens = Self.lex(text)
    }

    /// A token’s text as written.
    func text(of token: Token) -> String {
        text.substring(with: token.range)
    }

    /// The text of a range.
    func text(_ range: NSRange) -> String {
        text.substring(with: range)
    }

    /// The name a word or quoted name stands for: a bracketed or double-quoted one without its quotes (`]]` and `""`
    /// made single), a bare one as written; nil for an unclosed quote or another kind of token.
    func name(_ token: Token) -> String? {
        let written = text(of: token)
        switch token.kind {
        case .word:
            return written
        case .quotedName:
            guard !token.isUnterminated, written.count >= 2 else { return nil }
            let body = String(written.dropFirst().dropLast())
            return written.hasPrefix("[") ? body.replacingOccurrences(of: "]]", with: "]") : body.replacingOccurrences(of: "\"\"", with: "\"")
        default:
            return nil
        }
    }

    // MARK: Lexing

    private static func lex(_ text: NSString) -> [Token] {
        let count = text.length
        var tokens: [Token] = []
        var index = 0
        func unit(_ at: Int) -> UInt16 { at < count ? text.character(at: at) : 0 }
        func isDigit(_ unit: UInt16) -> Bool { (48...57).contains(unit) }
        func isSpace(_ unit: UInt16) -> Bool {
            unit == 32 || unit == 9 || unit == 10 || unit == 13 || unit == 11 || unit == 12 || unit == 0xA0 || unit == 0x2028 || unit == 0x2029
                || unit == 0xFEFF || (0x2000...0x200A).contains(unit) || unit == 0x3000
        }
        func isNameStart(_ unit: UInt16) -> Bool {
            if unit == 95 || unit == 35 { return true }
            if (65...90).contains(unit) || (97...122).contains(unit) { return true }
            guard unit >= 0x80, !isSpace(unit), let scalar = Unicode.Scalar(unit) else { return false }
            return scalar.properties.isAlphabetic
        }
        func isNamePart(_ unit: UInt16) -> Bool {
            isNameStart(unit) || isDigit(unit) || unit == 64 || unit == 36 || (unit >= 0xD800 && unit <= 0xDFFF)
        }
        while index < count {
            let current = unit(index)
            let next = unit(index + 1)
            let start = index
            if isSpace(current) {
                index += 1
                continue
            }
            // Comments: `--` to the end of the line, `/* … */` nested.
            if current == 45, next == 45 {
                while index < count, unit(index) != 10, unit(index) != 13 { index += 1 }
                tokens.append(Token(kind: .comment, range: NSRange(location: start, length: index - start)))
                continue
            }
            if current == 47, next == 42 {
                var depth = 0
                var closed = false
                while index < count {
                    if unit(index) == 47, unit(index + 1) == 42 {
                        depth += 1
                        index += 2
                    } else if unit(index) == 42, unit(index + 1) == 47 {
                        depth -= 1
                        index += 2
                        if depth == 0 {
                            closed = true
                            break
                        }
                    } else {
                        index += 1
                    }
                }
                tokens.append(Token(kind: .comment, range: NSRange(location: start, length: index - start), isUnterminated: !closed))
                continue
            }
            // Strings: '…' and N'…', with '' inside.
            if current == 39 || ((current == 78 || current == 110) && next == 39) {
                index += current == 39 ? 1 : 2
                var closed = false
                while index < count {
                    if unit(index) == 39 {
                        if unit(index + 1) == 39 {
                            index += 2
                            continue
                        }
                        index += 1
                        closed = true
                        break
                    }
                    index += 1
                }
                tokens.append(Token(kind: .string, range: NSRange(location: start, length: index - start), isUnterminated: !closed))
                continue
            }
            // Quoted names: […] with ]] inside, "…" with "" inside.
            if current == 91 || current == 34 {
                let close: UInt16 = current == 91 ? 93 : 34
                index += 1
                var closed = false
                while index < count {
                    if unit(index) == close {
                        if unit(index + 1) == close {
                            index += 2
                            continue
                        }
                        index += 1
                        closed = true
                        break
                    }
                    index += 1
                }
                tokens.append(Token(kind: .quotedName, range: NSRange(location: start, length: index - start), isUnterminated: !closed))
                continue
            }
            // Binary literals: 0x and hex digits.
            if current == 48, next == 120 || next == 88 {
                index += 2
                while index < count, unit(index) < 128, SQLServerQueryText.isHexDigit(UInt8(unit(index))) { index += 1 }
                tokens.append(Token(kind: .number, range: NSRange(location: start, length: index - start)))
                continue
            }
            // Numbers: digits, a fraction, an exponent; money with a $ in front.
            if isDigit(current) || (current == 46 && isDigit(next)) || (current == 36 && (isDigit(next) || next == 46)) {
                if current == 36 { index += 1 }
                while isDigit(unit(index)) { index += 1 }
                if unit(index) == 46 {
                    index += 1
                    while isDigit(unit(index)) { index += 1 }
                }
                if unit(index) == 101 || unit(index) == 69 {
                    var exponent = index + 1
                    if unit(exponent) == 43 || unit(exponent) == 45 { exponent += 1 }
                    if isDigit(unit(exponent)) {
                        index = exponent
                        while isDigit(unit(index)) { index += 1 }
                    }
                }
                tokens.append(Token(kind: .number, range: NSRange(location: start, length: index - start)))
                continue
            }
            // Variables: @name and @@NAME.
            if current == 64 {
                index += 1
                if unit(index) == 64 { index += 1 }
                while index < count, isNamePart(unit(index)) { index += 1 }
                tokens.append(Token(kind: .variable, range: NSRange(location: start, length: index - start)))
                continue
            }
            if isNameStart(current) || (current >= 0xD800 && current <= 0xDBFF) {
                index += 1
                while index < count, isNamePart(unit(index)) { index += 1 }
                tokens.append(Token(kind: .word, range: NSRange(location: start, length: index - start)))
                continue
            }
            // Operators, longest first.
            let pair = String(utf16CodeUnits: [current, next], count: 2)
            if ["<>", "!=", "<=", ">=", "!<", "!>", "::", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^="].contains(pair) {
                index += 2
                tokens.append(Token(kind: .operator, range: NSRange(location: start, length: 2)))
                continue
            }
            if [61, 60, 62, 43, 45, 42, 47, 37, 38, 124, 94, 126].contains(current) {
                index += 1
                tokens.append(Token(kind: .operator, range: NSRange(location: start, length: 1)))
                continue
            }
            // Anything else stands alone; a surrogate pair stays together.
            index += (current >= 0xD800 && current <= 0xDBFF && index + 1 < count) ? 2 : 1
            tokens.append(Token(kind: .punctuation, range: NSRange(location: start, length: index - start)))
        }
        return tokens
    }
}

// MARK: Reading tokens

extension SQLServerBuilderTokens {
    /// The tokens without comments, with the questions a reader asks of them.
    struct List {
        let source: SQLServerBuilderTokens
        let tokens: [Token]

        /// The tokens of `source` without its comments.
        init(_ source: SQLServerBuilderTokens) {
            self.source = source
            tokens = source.tokens.filter { $0.kind != .comment }
        }

        /// The tokens of `text` without its comments.
        init(_ text: String) {
            self.init(SQLServerBuilderTokens(text))
        }

        /// How many tokens there are.
        var count: Int { tokens.count }

        /// The token at `position`; nil past either end.
        func token(_ position: Int) -> Token? {
            tokens.indices.contains(position) ? tokens[position] : nil
        }

        /// A bare word in lower case, or nil.
        func word(_ position: Int) -> String? {
            guard let token = token(position), token.kind == .word else { return nil }
            return source.text(of: token).lowercased()
        }

        /// Whether the token at `position` is this bare word, in any case (`word` in lower case).
        func isWord(_ position: Int, _ word: String) -> Bool {
            self.word(position) == word
        }

        /// Whether the token is this punctuation or operator.
        func isMark(_ position: Int, _ mark: String) -> Bool {
            guard let token = token(position), token.kind == .punctuation || token.kind == .operator else { return false }
            return source.text(of: token) == mark
        }

        /// The position of the parenthesis that closes the one at `position`, before `limit`; nil when it isn’t closed.
        func closing(_ position: Int, limit: Int) -> Int? {
            guard isMark(position, "(") else { return nil }
            var depth = 0
            for index in position..<min(limit, count) {
                if isMark(index, "(") { depth += 1 }
                if isMark(index, ")") {
                    depth -= 1
                    if depth == 0 { return index }
                }
            }
            return nil
        }

        /// The text written from the range’s first token to its last, comments between them included.
        func text(_ range: Range<Int>) -> String {
            guard let first = token(range.lowerBound), let last = token(range.upperBound - 1) else { return "" }
            return source.text(NSRange(location: first.range.location, length: last.end - first.range.location))
        }

        /// The range split at commas outside parentheses.
        func elements(_ range: Range<Int>) -> [Range<Int>] {
            var elements: [Range<Int>] = []
            var start = range.lowerBound
            var depth = 0
            for position in range {
                if isMark(position, "(") { depth += 1 }
                if isMark(position, ")") { depth -= 1 }
                if depth == 0, isMark(position, ",") {
                    elements.append(start..<position)
                    start = position + 1
                }
            }
            elements.append(start..<range.upperBound)
            return elements
        }

        /// How deep in parentheses `position` is, counting from `start`.
        func depth(from start: Int, to position: Int) -> Int {
            var depth = 0
            for index in start..<position {
                if isMark(index, "(") { depth += 1 }
                if isMark(index, ")") { depth -= 1 }
            }
            return depth
        }
    }
}
