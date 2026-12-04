import Foundation

/// MySQL split into tokens, for reading the filter bar’s WHERE and ORDER BY text back into builder rows: names bare or
/// in backticks (and in double quotes under `ANSI_QUOTES`), strings in single or double quotes with their `N`, `_charset`
/// or no prefix, hex and bit literals (`X'0A'`, `0x0A`, `b'01'`, `0b01`), numbers, variables, operators, punctuation, and
/// comments (`#` and `-- ` to the end of the line, `/* … */`). Ranges are UTF-16 offsets in the text.
struct MySQLBuilderTokens {
    /// How the session reads quotes and backslashes, from its `sql_mode`.
    struct Mode: Hashable, Sendable {
        /// `ANSI_QUOTES`: double quotes hold a name, not a string.
        var ansiQuotes = false
        /// Backslashes escape characters in strings (unless `NO_BACKSLASH_ESCAPES`).
        var backslashEscapes = true
        /// The server is MariaDB, whose functions for vectors, JSON and patterns differ from MySQL’s.
        var isMariaDB = false

        /// The mode a `sql_mode` value sets: `ANSI_QUOTES` (which `ANSI` includes) and `NO_BACKSLASH_ESCAPES`.
        init(sqlMode: String?) {
            let parts = Set((sqlMode ?? "").uppercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            ansiQuotes = parts.contains("ANSI_QUOTES") || parts.contains("ANSI")
            backslashEscapes = !parts.contains("NO_BACKSLASH_ESCAPES")
        }

        init(ansiQuotes: Bool = false, backslashEscapes: Bool = true) {
            self.ansiQuotes = ansiQuotes
            self.backslashEscapes = backslashEscapes
        }
    }

    /// What a token is.
    enum Kind: Hashable {
        /// A name or a keyword, bare.
        case word
        /// A name in backticks (or double quotes under `ANSI_QUOTES`).
        case quotedName
        /// A string: `'…'`, `"…"`, `N'…'`, `_utf8mb4'…'`.
        case string
        /// A hex or bit literal: `X'0A0B'`, `0x0A0B`, `b'0101'`, `0b0101`.
        case bytes
        /// A number: `42`, `1.5e3`, `.5`.
        case number
        /// `@name`, `@'name'`, `@@session.name`.
        case variable
        case `operator`
        /// `(`, `)`, `,`, `.`, `;`, `?` and anything else.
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
    /// How quotes and backslashes were read.
    let mode: Mode
    /// Every token in order, comments included.
    let tokens: [Token]

    /// The tokens of `source`, read in `mode`.
    init(_ source: String, mode: Mode = Mode()) {
        let text = source as NSString
        self.text = text
        self.mode = mode
        tokens = Self.lex(text, mode: mode)
    }

    /// A token’s text as written.
    func text(of token: Token) -> String {
        text.substring(with: token.range)
    }

    /// The text of a range.
    func text(_ range: NSRange) -> String {
        text.substring(with: range)
    }

    /// The name a word or quoted name stands for: a quoted one without its quotes (doubled quotes made single), a bare
    /// one as written; nil for an unclosed quote or another kind of token. Quotes are told by their own character code, as
    /// MySQL tells them: one followed by a combining mark is still a quote.
    func name(_ token: Token) -> String? {
        switch token.kind {
        case .word:
            return text(of: token)
        case .quotedName:
            guard !token.isUnterminated, token.range.length >= 2 else { return nil }
            return MySQLQuoting.unquoted(text(of: token))
        default:
            return nil
        }
    }

    /// The text a string token holds: its quotes and prefix taken off, doubled quotes made single, and backslash escapes
    /// read when the mode has them, each by its own character code. Nil for an unclosed string or another kind of token.
    func stringValue(_ token: Token) -> String? {
        guard token.kind == .string, !token.isUnterminated else { return nil }
        let units = (token.range.location..<token.end).map { text.character(at: $0) }
        guard let open = units.firstIndex(where: { $0 == 39 || $0 == 34 }), open < units.count - 1 else { return nil }
        return String(decoding: undoubled(units[(open + 1)..<(units.count - 1)], quote: units[open]), as: UTF16.self)
    }

    /// What stands between a string’s quotes, as it means: a doubled quote is one, and where the mode has backslash escapes
    /// a backslash makes the character after it mean what MySQL says.
    private func undoubled(_ body: ArraySlice<UInt16>, quote: UInt16) -> [UInt16] {
        var result: [UInt16] = []
        result.reserveCapacity(body.count)
        var index = body.startIndex
        while index < body.endIndex {
            let unit = body[index]
            let next = index + 1 < body.endIndex ? body[index + 1] : nil
            if unit == quote, next == quote {
                result.append(quote)
                index += 2
            } else if unit == 92, mode.backslashEscapes, let next {
                switch next {
                case 48: result.append(0)
                case 98: result.append(8)
                case 110: result.append(10)
                case 114: result.append(13)
                case 116: result.append(9)
                case 90: result.append(26)
                // `\%` and `\_` keep their backslash, so LIKE reads them as the characters.
                case 37, 95: result += [92, next]
                default: result.append(next)
                }
                index += 2
            } else {
                result.append(unit)
                index += 1
            }
        }
        return result
    }

    // MARK: Lexing

    private static func lex(_ text: NSString, mode: Mode) -> [Token] {
        let count = text.length
        var tokens: [Token] = []
        var index = 0
        func unit(_ at: Int) -> UInt16 { at < count ? text.character(at: at) : 0 }
        func isDigit(_ unit: UInt16) -> Bool { (48...57).contains(unit) }
        func isSpace(_ unit: UInt16) -> Bool {
            unit == 32 || unit == 9 || unit == 10 || unit == 13 || unit == 11 || unit == 12 || unit == 0xA0 || unit == 0x2028 || unit == 0x2029
                || unit == 0xFEFF || (0x2000...0x200A).contains(unit) || unit == 0x3000
        }
        func isNamePart(_ unit: UInt16) -> Bool {
            if unit == 95 || unit == 36 || isDigit(unit) { return true }
            if (65...90).contains(unit) || (97...122).contains(unit) { return true }
            return unit >= 0x80 && !isSpace(unit)
        }
        /// Reads a quoted run from `index` (at its opening quote) to its closing one, with doubled quotes and, for strings
        /// in a mode with them, backslash escapes inside; returns whether it closed.
        func quoted(_ quote: UInt16, escapes: Bool) -> Bool {
            index += 1
            while index < count {
                let current = unit(index)
                if escapes, current == 92 {
                    index += 2
                    continue
                }
                if current == quote {
                    if unit(index + 1) == quote {
                        index += 2
                        continue
                    }
                    index += 1
                    return true
                }
                index += 1
            }
            index = count
            return false
        }
        while index < count {
            let current = unit(index)
            let next = unit(index + 1)
            let start = index
            if isSpace(current) {
                index += 1
                continue
            }
            // Comments: `#` and `-- ` to the end of the line, `/* … */`.
            if current == 35 || (current == 45 && next == 45 && (index + 2 >= count || isSpace(unit(index + 2)) || unit(index + 2) < 32)) {
                while index < count, unit(index) != 10, unit(index) != 13 { index += 1 }
                tokens.append(Token(kind: .comment, range: NSRange(location: start, length: index - start)))
                continue
            }
            if current == 47, next == 42 {
                index += 2
                var closed = false
                while index < count {
                    if unit(index) == 42, unit(index + 1) == 47 {
                        index += 2
                        closed = true
                        break
                    }
                    index += 1
                }
                tokens.append(Token(kind: .comment, range: NSRange(location: start, length: index - start), isUnterminated: !closed))
                continue
            }
            // Hex and bit literals in quotes: X'…', B'…'.
            if (current == 88 || current == 120 || current == 66 || current == 98), next == 39 {
                index += 1
                let closed = quoted(39, escapes: false)
                tokens.append(Token(kind: .bytes, range: NSRange(location: start, length: index - start), isUnterminated: !closed))
                continue
            }
            // Strings: '…', "…" (unless ANSI_QUOTES), with N or a character set’s introducer before them.
            if (current == 78 || current == 110), next == 39 {
                index += 1
                let closed = quoted(39, escapes: mode.backslashEscapes)
                tokens.append(Token(kind: .string, range: NSRange(location: start, length: index - start), isUnterminated: !closed))
                continue
            }
            if current == 95 {
                var end = index + 1
                while end < count, isNamePart(unit(end)) { end += 1 }
                if end > index + 1, unit(end) == 39 || (unit(end) == 34 && !mode.ansiQuotes) {
                    index = end
                    let closed = quoted(unit(end), escapes: mode.backslashEscapes)
                    tokens.append(Token(kind: .string, range: NSRange(location: start, length: index - start), isUnterminated: !closed))
                    continue
                }
            }
            if current == 39 || (current == 34 && !mode.ansiQuotes) {
                let closed = quoted(current, escapes: mode.backslashEscapes)
                tokens.append(Token(kind: .string, range: NSRange(location: start, length: index - start), isUnterminated: !closed))
                continue
            }
            // Quoted names: `…`, and "…" under ANSI_QUOTES.
            if current == 96 || (current == 34 && mode.ansiQuotes) {
                let closed = quoted(current, escapes: false)
                tokens.append(Token(kind: .quotedName, range: NSRange(location: start, length: index - start), isUnterminated: !closed))
                continue
            }
            // Hex and bit numbers: 0x0A, 0b01 (a name when other letters follow).
            if current == 48, next == 120 || next == 98 {
                var end = index + 2
                let isHex = next == 120
                while end < count, (isHex ? (unit(end) < 128 && MySQLQueryText.isHexDigit(UInt8(unit(end)))) : (unit(end) == 48 || unit(end) == 49)) {
                    end += 1
                }
                if end > index + 2, !(end < count && isNamePart(unit(end))) {
                    index = end
                    tokens.append(Token(kind: .bytes, range: NSRange(location: start, length: index - start)))
                    continue
                }
            }
            // Numbers: digits, a fraction, an exponent. Digits that run into letters are a name (MySQL allows `1st`).
            if isDigit(current) || (current == 46 && isDigit(next)) {
                var end = index
                while isDigit(unit(end)) { end += 1 }
                var isNumber = true
                if unit(end) == 46 {
                    end += 1
                    while isDigit(unit(end)) { end += 1 }
                }
                if unit(end) == 101 || unit(end) == 69 {
                    var exponent = end + 1
                    if unit(exponent) == 43 || unit(exponent) == 45 { exponent += 1 }
                    if isDigit(unit(exponent)) {
                        end = exponent
                        while isDigit(unit(end)) { end += 1 }
                    }
                }
                if end < count, isNamePart(unit(end)), current != 46, !text.substring(with: NSRange(location: index, length: end - index)).contains(".") {
                    isNumber = false
                }
                if isNumber {
                    index = end
                    tokens.append(Token(kind: .number, range: NSRange(location: start, length: index - start)))
                    continue
                }
                while index < count, isNamePart(unit(index)) { index += 1 }
                tokens.append(Token(kind: .word, range: NSRange(location: start, length: index - start)))
                continue
            }
            // Variables: @name, @'name', @"name", @`name`, @@name, @@session.name.
            if current == 64 {
                index += 1
                if unit(index) == 64 {
                    index += 1
                    while index < count, isNamePart(unit(index)) || unit(index) == 46 { index += 1 }
                } else if unit(index) == 39 || unit(index) == 34 || unit(index) == 96 {
                    _ = quoted(unit(index), escapes: unit(index) != 96 && mode.backslashEscapes)
                } else {
                    while index < count, isNamePart(unit(index)) || unit(index) == 46 { index += 1 }
                }
                tokens.append(Token(kind: .variable, range: NSRange(location: start, length: index - start)))
                continue
            }
            if isNamePart(current) {
                if current >= 0xD800, current <= 0xDBFF { index += 1 }
                index += 1
                while index < count, isNamePart(unit(index)) { index += 1 }
                tokens.append(Token(kind: .word, range: NSRange(location: start, length: index - start)))
                continue
            }
            // Operators, longest first.
            let triple = String(utf16CodeUnits: [current, next, unit(index + 2)], count: 3)
            if ["<=>", "->>"].contains(triple) {
                index += 3
                tokens.append(Token(kind: .operator, range: NSRange(location: start, length: 3)))
                continue
            }
            let pair = String(utf16CodeUnits: [current, next], count: 2)
            if ["<>", "!=", "<=", ">=", ":=", "||", "&&", "<<", ">>", "->"].contains(pair) {
                index += 2
                tokens.append(Token(kind: .operator, range: NSRange(location: start, length: 2)))
                continue
            }
            if [61, 60, 62, 43, 45, 42, 47, 37, 38, 124, 94, 126, 33].contains(current) {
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

extension MySQLBuilderTokens {
    /// The tokens without comments, with the questions a reader asks of them.
    struct List {
        let source: MySQLBuilderTokens
        let tokens: [Token]

        /// The tokens of `source` without its comments.
        init(_ source: MySQLBuilderTokens) {
            self.source = source
            tokens = source.tokens.filter { $0.kind != .comment }
        }

        /// The tokens of `text` without its comments, read in `mode`.
        init(_ text: String, mode: Mode = Mode()) {
            self.init(MySQLBuilderTokens(text, mode: mode))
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
