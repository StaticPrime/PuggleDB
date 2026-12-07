import Foundation

/// Snowflake's SQL read into tokens over its UTF-16 code units (the ranges the editor's protocols use), the way Snowflake
/// reads it:
/// - names bare (letters, digits, `_` and `$`, not starting with a digit) or in `"…"` with `""` for a quote;
/// - strings in `'…'`, where a backslash escapes the character after it and `''` is a quote, in `$$…$$` (no escapes at
///   all), and hex binary strings `X'…'`;
/// - numbers; `--`, `//` and `/* … */` comments;
/// - binds `?`, `:1` and `:name` (a Scripting block's variable is written `:name` too; `SnowflakeScript` tells them
///   apart); a colon right after a name, a quoted name, `)` or `]` reads a semi-structured path (`v:customer.name`),
///   and `::` and `:=` are operators;
/// - session variables `$name`, staged files' columns `$1`, and stages `@name`, `@~`, `@%table` with a path after them;
/// - operators, among them `::`, `->`, `->>`, `=>` and `||`.
///
/// White space isn't kept. A quote or comment that isn't closed runs to the end, marked unterminated.
struct SnowflakeSource: Sendable {
    enum Kind: Hashable, Sendable {
        /// A name or a keyword, bare.
        case word
        /// A name in `"…"`.
        case quoted
        /// `'…'`, `$$…$$` or `X'…'`.
        case string
        case number
        /// `?`, `:1` or `:name`.
        case bind
        /// `$name`: a session variable.
        case variable
        /// `$1`: a column of a staged file.
        case stageColumn
        /// `@stage/path`, `@~`, `@%table`.
        case stage
        case `operator`
        /// `(`, `)`, `[`, `]`, `{`, `}`, `,`, `;` and `.`.
        case punctuation
        case comment
    }

    struct Token: Hashable, Sendable {
        var kind: Kind
        var range: NSRange
        /// A quote or comment that runs to the end of the text.
        var isUnterminated = false

        var location: Int { range.location }
        var end: Int { range.location + range.length }
    }

    let units: [UInt16]
    let tokens: [Token]

    init(_ text: String) {
        units = Array(text.utf16)
        tokens = Self.scan(units)
    }

    // MARK: Reading tokens

    /// The text of a range.
    func text(_ range: NSRange) -> String {
        let lower = max(0, min(range.location, units.count))
        let upper = max(lower, min(range.location + range.length, units.count))
        return String(decoding: units[lower..<upper], as: UTF16.self)
    }

    func text(of token: Token) -> String { text(token.range) }

    /// A word's text in lower case (ASCII letters only, as Snowflake folds keywords); nil for other tokens.
    func word(_ token: Token) -> String? {
        guard token.kind == .word else { return nil }
        return String(decoding: units[token.location..<token.end].map { $0 >= 65 && $0 <= 90 ? $0 + 32 : $0 }, as: UTF16.self)
    }

    /// Whether a token is the word `word` (lower case), in any case.
    func isWord(_ token: Token?, _ word: String) -> Bool {
        guard let token, token.kind == .word, token.range.length == word.utf16.count else { return false }
        return self.word(token) == word
    }

    /// Whether a token is the punctuation or operator `mark`.
    func isMark(_ token: Token?, _ mark: String) -> Bool {
        guard let token, token.kind == .punctuation || token.kind == .operator else { return false }
        return text(of: token) == mark
    }

    /// The name a token stands for as Snowflake resolves it: a bare word in capitals (Snowflake folds them), a quoted
    /// name without its quotes, as written; nil for other tokens.
    func name(_ token: Token) -> String? {
        switch token.kind {
        case .word: return SnowflakeNames.folded(text(of: token))
        case .quoted: return SnowflakeNames.unquoted(text(of: token))
        default: return nil
        }
    }

    /// A string token's text: escapes read and doubled quotes undoubled for `'…'`, as written inside `$$…$$`; nil for
    /// other tokens.
    func stringValue(_ token: Token) -> String? {
        guard token.kind == .string else { return nil }
        return SnowflakeNames.unquotedString(text(of: token))
    }

    // MARK: Scanning

    private static func isDigit(_ unit: UInt16) -> Bool { unit >= 48 && unit <= 57 }

    /// A character Snowflake takes in a bare name: letters, digits, `_`, `$`, and everything past ASCII.
    static func isNameUnit(_ unit: UInt16) -> Bool {
        unit >= 0x80 || isDigit(unit) || (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122) || unit == 95 || unit == 36
    }

    /// A character a bare name can start with.
    static func isNameStart(_ unit: UInt16) -> Bool {
        unit >= 0x80 || (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122) || unit == 95
    }

    private static func isSpace(_ unit: UInt16) -> Bool { unit == 32 || unit == 9 || unit == 10 || unit == 12 || unit == 13 }

    private static func scan(_ units: [UInt16]) -> [Token] {
        var tokens: [Token] = []
        let count = units.count
        var index = 0
        func at(_ position: Int) -> UInt16 { position < count ? units[position] : 0 }
        func add(_ kind: Kind, from start: Int, unterminated: Bool = false) {
            tokens.append(Token(kind: kind, range: NSRange(location: start, length: index - start), isUnterminated: unterminated))
        }
        /// Moves past a quoted run that ends with `close`: a doubled `close` stands for one, and with `escapes` a backslash
        /// takes the character after it. False when the text ends first.
        func skipQuoted(close: UInt16, escapes: Bool) -> Bool {
            index += 1
            while index < count {
                let unit = units[index]
                if escapes, unit == 92 {
                    index += 2
                    continue
                }
                if unit == close {
                    if at(index + 1) == close {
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
        func skipDigits() {
            while index < count, isDigit(units[index]) { index += 1 }
        }
        /// Whether the last code token ends a value, so a colon after it reads a path into it (`v:name`, `$1:id`,
        /// `t."v":a`, `f(x):b`, `a[0]:c`) rather than a bind.
        func endsValue() -> Bool {
            guard let last = tokens.last(where: { $0.kind != .comment }) else { return false }
            switch last.kind {
            case .quoted, .stageColumn, .variable: return true
            case .punctuation:
                let unit = units[last.location]
                return unit == 41 || unit == 93 // ) ]
            case .word:
                let word = String(decoding: units[last.location..<last.end].map { $0 >= 65 && $0 <= 90 ? $0 + 32 : $0 }, as: UTF16.self)
                return !SnowflakeVocabulary.bindPreceders.contains(word)
            default: return false
            }
        }
        while index < count {
            let unit = units[index]
            let start = index
            if isSpace(unit) {
                index += 1
                continue
            }
            switch unit {
            case 45: // -
                if at(index + 1) == 45 {
                    while index < count, units[index] != 10 { index += 1 }
                    add(.comment, from: start)
                } else {
                    index += 1
                    if at(index) == 62 { index += at(index + 1) == 62 ? 2 : 1 } // -> and ->>
                    add(.operator, from: start)
                }
            case 47: // /
                if at(index + 1) == 47 {
                    while index < count, units[index] != 10 { index += 1 }
                    add(.comment, from: start)
                } else if at(index + 1) == 42 {
                    index += 2
                    var closed = false
                    while index < count {
                        if units[index] == 42, at(index + 1) == 47 {
                            index += 2
                            closed = true
                            break
                        }
                        index += 1
                    }
                    add(.comment, from: start, unterminated: !closed)
                } else {
                    index += 1
                    add(.operator, from: start)
                }
            case 40, 41, 44, 59, 91, 93, 123, 125: // ( ) , ; [ ] { }
                index += 1
                add(.punctuation, from: start)
            case 46: // .
                if isDigit(at(index + 1)), !(tokens.last.map { $0.end == start && ($0.kind == .word || $0.kind == .quoted) } ?? false) {
                    index += 1
                    skipDigits()
                    scanExponent(&index, units)
                    add(.number, from: start)
                } else {
                    index += 1
                    add(.punctuation, from: start)
                }
            case 39: // '
                let closed = skipQuoted(close: 39, escapes: true)
                add(.string, from: start, unterminated: !closed)
            case 34: // "
                let closed = skipQuoted(close: 34, escapes: false)
                add(.quoted, from: start, unterminated: !closed)
            case 48...57:
                skipDigits()
                if at(index) == 46, !isNameStart(at(index + 1)) || at(index + 1) == 101 || at(index + 1) == 69 {
                    index += 1
                    skipDigits()
                }
                scanExponent(&index, units)
                add(.number, from: start)
            case 63: // ?
                index += 1
                add(.bind, from: start)
            case 58: // :
                if at(index + 1) == 58 || at(index + 1) == 61 { // :: and :=
                    index += 2
                    add(.operator, from: start)
                } else if !endsValue(), isNameStart(at(index + 1)) || isDigit(at(index + 1)) {
                    index += 1
                    if isDigit(at(index)) {
                        skipDigits()
                    } else {
                        while index < count, isNameUnit(units[index]) { index += 1 }
                    }
                    add(.bind, from: start)
                } else {
                    index += 1
                    add(.operator, from: start)
                }
            case 36: // $
                if at(index + 1) == 36 {
                    // $$…$$: everything up to the next $$, as written.
                    index += 2
                    var closed = false
                    while index < count {
                        if units[index] == 36, at(index + 1) == 36 {
                            index += 2
                            closed = true
                            break
                        }
                        index += 1
                    }
                    if !closed { index = count }
                    add(.string, from: start, unterminated: !closed)
                } else if isDigit(at(index + 1)) {
                    index += 1
                    skipDigits()
                    add(.stageColumn, from: start)
                } else if isNameStart(at(index + 1)) {
                    index += 1
                    while index < count, isNameUnit(units[index]) { index += 1 }
                    add(.variable, from: start)
                } else {
                    index += 1
                    add(.operator, from: start)
                }
            case 64: // @
                index += 1
                scanStage(&index, units)
                add(index > start + 1 ? .stage : .operator, from: start)
            case 120 where at(index + 1) == 39, 88 where at(index + 1) == 39: // X'…'
                index += 1
                let closed = skipQuoted(close: 39, escapes: false)
                add(.string, from: start, unterminated: !closed)
            default:
                if isNameStart(unit) {
                    while index < count, isNameUnit(units[index]) { index += 1 }
                    add(.word, from: start)
                } else {
                    index += 1
                    let next = at(index)
                    switch (unit, next) {
                    case (60, 61), (60, 62), (62, 61), (33, 61), (124, 124), (61, 62): index += 1 // <= <> >= != || =>
                    default: break
                    }
                    add(.operator, from: start)
                }
            }
        }
        return tokens
    }

    private static func scanExponent(_ index: inout Int, _ units: [UInt16]) {
        let count = units.count
        func at(_ position: Int) -> UInt16 { position < count ? units[position] : 0 }
        guard at(index) == 101 || at(index) == 69 else { return }
        if isDigit(at(index + 1)) {
            index += 1
        } else if at(index + 1) == 43 || at(index + 1) == 45, isDigit(at(index + 2)) {
            index += 2
        } else {
            return
        }
        while index < count, isDigit(units[index]) { index += 1 }
    }

    /// Moves past a stage's name after `@`: `~` (the user's stage), `%table` (a table's), or a name of up to three
    /// parts (each bare or quoted), then a path after `/` up to white space, a semicolon, a comma, a parenthesis or a
    /// quote.
    private static func scanStage(_ index: inout Int, _ units: [UInt16]) {
        let count = units.count
        func at(_ position: Int) -> UInt16 { position < count ? units[position] : 0 }
        if at(index) == 126 { // ~
            index += 1
        } else {
            if at(index) == 37 { index += 1 } // %
            var expectsPart = true
            while index < count, expectsPart {
                expectsPart = false
                if units[index] == 34 {
                    index += 1
                    while index < count {
                        if units[index] == 34 {
                            if at(index + 1) == 34 {
                                index += 2
                                continue
                            }
                            index += 1
                            break
                        }
                        index += 1
                    }
                } else if isNameStart(units[index]) {
                    while index < count, isNameUnit(units[index]) { index += 1 }
                } else {
                    break
                }
                if at(index) == 46, isNameStart(at(index + 1)) || at(index + 1) == 34 {
                    index += 1
                    expectsPart = true
                }
            }
        }
        guard at(index) == 47 else { return }
        while index < count {
            let unit = units[index]
            if isSpace(unit) || unit == 59 || unit == 44 || unit == 40 || unit == 41 || unit == 39 { break }
            index += 1
        }
    }
}

extension SnowflakeSource {
    /// The tokens that aren't comments.
    var codeTokens: [Token] { tokens.filter { $0.kind != .comment } }

    /// The index of the first token at or after `location`; `tokens.count` when there's none.
    func firstToken(atOrAfter location: Int) -> Int {
        var low = 0
        var high = tokens.count
        while low < high {
            let middle = (low + high) / 2
            if tokens[middle].end <= location { low = middle + 1 } else { high = middle }
        }
        return low
    }
}
