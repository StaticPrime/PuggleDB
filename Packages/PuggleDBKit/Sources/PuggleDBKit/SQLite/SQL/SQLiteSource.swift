import Foundation

/// SQLite's SQL read into tokens over its UTF-16 code units (the ranges the editor's protocols use), the way SQLite's own
/// tokenizer reads it: names bare or quoted in `"…"`, `[…]` and `` `…` `` (a quote doubled inside); strings in `'…'`;
/// blobs `X'…'`; numbers with `_` between digits, and `0x…`; parameters `?`, `?7`, `:name`, `@name` and `$name` (with
/// `::` and a `(…)` suffix); `--` and `/* … */` comments. White space isn't kept. A quote or comment that isn't closed runs
/// to the end, marked unterminated.
struct SQLiteSource: Sendable {
    enum Kind: Hashable, Sendable {
        /// A name or a keyword, bare.
        case word
        /// A name in `"…"`, `[…]` or `` `…` ``.
        case quoted
        case string
        /// `X'0A1B'`.
        case blob
        case number
        case parameter
        case `operator`
        /// `(`, `)`, `,`, `;` and `.`.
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

    /// A word's text in lower case (ASCII letters only, as SQLite folds keywords); nil for other tokens.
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

    /// The name a token stands for: a word as written, a quoted name without its quotes (doubled ones undoubled), and a
    /// string (SQLite takes `'name'` for a name where one is expected); nil for other tokens.
    func name(_ token: Token) -> String? {
        switch token.kind {
        case .word: return text(of: token)
        case .quoted, .string: return Self.unquoted(text(of: token))
        default: return nil
        }
    }

    /// A quoted name or string without its quotes: `"a""b"` is `a"b`, `[a b]` is `a b`. Text that isn't quoted comes back as
    /// it is.
    static func unquoted(_ text: String) -> String {
        guard let first = text.unicodeScalars.first else { return text }
        let close: Unicode.Scalar
        switch first {
        case "\"": close = "\""
        case "'": close = "'"
        case "`": close = "`"
        case "[": close = "]"
        default: return text
        }
        var scalars = Array(text.unicodeScalars.dropFirst())
        if scalars.last == close { scalars.removeLast() }
        var result = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            result.append(scalars[index])
            if first != "[", scalars[index] == close, index + 1 < scalars.count, scalars[index + 1] == close { index += 1 }
            index += 1
        }
        return String(result)
    }

    // MARK: Scanning

    private static func isDigit(_ unit: UInt16) -> Bool { unit >= 48 && unit <= 57 }

    private static func isHexDigit(_ unit: UInt16) -> Bool { isDigit(unit) || (unit >= 65 && unit <= 70) || (unit >= 97 && unit <= 102) }

    /// A character SQLite takes in a bare name: letters, digits, `_`, `$`, and everything past ASCII.
    static func isNameUnit(_ unit: UInt16) -> Bool {
        unit >= 0x80 || isDigit(unit) || (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122) || unit == 95 || unit == 36
    }

    /// A character a bare name can start with.
    static func isNameStart(_ unit: UInt16) -> Bool {
        unit >= 0x80 || (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122) || unit == 95
    }

    private static func scan(_ units: [UInt16]) -> [Token] {
        var tokens: [Token] = []
        let count = units.count
        var index = 0
        func at(_ position: Int) -> UInt16 { position < count ? units[position] : 0 }
        func add(_ kind: Kind, from start: Int, unterminated: Bool = false) {
            tokens.append(Token(kind: kind, range: NSRange(location: start, length: index - start), isUnterminated: unterminated))
        }
        /// Moves past a quoted run that ends with `close`, a doubled `close` inside it standing for one; false when the
        /// text ends first.
        func skipQuoted(close: UInt16, doubling: Bool) -> Bool {
            index += 1
            while index < count {
                if units[index] == close {
                    if doubling, at(index + 1) == close {
                        index += 2
                        continue
                    }
                    index += 1
                    return true
                }
                index += 1
            }
            return false
        }
        func skipDigits(hex: Bool) {
            while index < count {
                let unit = units[index]
                if hex ? isHexDigit(unit) : isDigit(unit) {
                    index += 1
                } else if unit == 95, hex ? isHexDigit(at(index + 1)) : isDigit(at(index + 1)), index > 0, hex ? isHexDigit(units[index - 1]) : isDigit(units[index - 1]) {
                    index += 1
                } else {
                    break
                }
            }
        }
        func scanExponent() {
            guard at(index) == 101 || at(index) == 69 else { return }
            if isDigit(at(index + 1)) {
                index += 1
            } else if at(index + 1) == 43 || at(index + 1) == 45, isDigit(at(index + 2)) {
                index += 2
            } else {
                return
            }
            skipDigits(hex: false)
        }
        while index < count {
            let unit = units[index]
            let start = index
            switch unit {
            case 32, 9, 10, 12, 13:
                index += 1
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
                if at(index + 1) == 42 {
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
            case 40, 41, 44, 59: // ( ) , ;
                index += 1
                add(.punctuation, from: start)
            case 46: // .
                if isDigit(at(index + 1)) {
                    index += 1
                    skipDigits(hex: false)
                    scanExponent()
                    add(.number, from: start)
                } else {
                    index += 1
                    add(.punctuation, from: start)
                }
            case 39: // '
                let closed = skipQuoted(close: 39, doubling: true)
                add(.string, from: start, unterminated: !closed)
            case 34, 96: // " `
                let closed = skipQuoted(close: unit, doubling: true)
                add(.quoted, from: start, unterminated: !closed)
            case 91: // [
                let closed = skipQuoted(close: 93, doubling: false)
                add(.quoted, from: start, unterminated: !closed)
            case 48...57:
                if unit == 48, at(index + 1) == 120 || at(index + 1) == 88, isHexDigit(at(index + 2)) {
                    index += 2
                    skipDigits(hex: true)
                } else {
                    skipDigits(hex: false)
                    if at(index) == 46 {
                        index += 1
                        skipDigits(hex: false)
                    }
                    scanExponent()
                }
                add(.number, from: start)
            case 63: // ?
                index += 1
                while isDigit(at(index)) { index += 1 }
                add(.parameter, from: start)
            case 58, 64, 35: // : @ #
                index += 1
                while index < count, isNameUnit(units[index]) { index += 1 }
                add(index > start + 1 ? .parameter : .operator, from: start)
            case 36: // $
                index += 1
                while index < count {
                    if isNameUnit(units[index]) {
                        index += 1
                    } else if units[index] == 58, at(index + 1) == 58 {
                        index += 2
                    } else if units[index] == 40, index > start + 1 {
                        var end = index + 1
                        while end < count, units[end] != 41, units[end] != 10 { end += 1 }
                        guard end < count, units[end] == 41 else { break }
                        index = end + 1
                        break
                    } else {
                        break
                    }
                }
                add(index > start + 1 ? .parameter : .operator, from: start)
            case 120 where at(index + 1) == 39, 88 where at(index + 1) == 39: // X'…'
                index += 1
                let closed = skipQuoted(close: 39, doubling: false)
                add(.blob, from: start, unterminated: !closed)
            default:
                if isNameStart(unit) {
                    while index < count, isNameUnit(units[index]) { index += 1 }
                    add(.word, from: start)
                } else {
                    index += 1
                    let next = at(index)
                    switch (unit, next) {
                    case (60, 61), (60, 62), (60, 60), (62, 61), (62, 62), (61, 61), (33, 61), (124, 124): index += 1
                    default: break
                    }
                    add(.operator, from: start)
                }
            }
        }
        return tokens
    }
}

extension SQLiteSource {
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
