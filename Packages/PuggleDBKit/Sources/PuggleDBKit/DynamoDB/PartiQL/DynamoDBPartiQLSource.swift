import Foundation

/// DynamoDB's PartiQL read into tokens over its UTF-16 code units (the ranges the editor's protocols use), the way
/// DynamoDB reads it:
/// - names bare (letters, digits and `_`, not starting with a digit) or in `"…"` with `""` for a quote, which keeps
///   their case;
/// - strings in `'…'` with `''` for a quote (a backslash is only a backslash);
/// - numbers (`1`, `1.5`, `.5`, `1e3`); `--` and `/* … */` comments;
/// - `?` parameters;
/// - the brackets of a set (`<<` and `>>`), a list (`[` and `]`) and a map (`{` and `}`), and the operators.
///
/// White space isn't kept. A quote or comment that isn't closed runs to the end, marked unterminated.
/// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ql-reference.data-types.html)
struct DynamoDBPartiQLSource: Sendable {
    enum Kind: Hashable, Sendable {
        /// A name or a keyword, bare.
        case word
        /// A name in `"…"`.
        case quoted
        /// `'…'`.
        case string
        case number
        /// `?`.
        case parameter
        case `operator`
        /// `(`, `)`, `[`, `]`, `{`, `}`, `<<`, `>>`, `,`, `;`, `:` and `.`.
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

    /// A word's text in lower case (ASCII letters only); nil for other tokens.
    func word(_ token: Token?) -> String? {
        guard let token, token.kind == .word else { return nil }
        return String(decoding: units[token.location..<token.end].map { $0 >= 65 && $0 <= 90 ? $0 + 32 : $0 }, as: UTF16.self)
    }

    /// Whether a token is the word `word` (lower case), in any case.
    func isWord(_ token: Token?, _ word: String) -> Bool {
        guard let token, token.kind == .word, token.range.length == word.utf16.count else { return false }
        return self.word(token) == word
    }

    /// Whether a token is the punctuation or operator `mark`.
    func isMark(_ token: Token?, _ mark: String) -> Bool {
        guard let token, token.kind == .punctuation || token.kind == .operator, token.range.length == mark.utf16.count else { return false }
        return text(of: token) == mark
    }

    /// The name a token stands for: a bare word as written, or a quoted name without its quotes (`""` read as one);
    /// nil for other tokens.
    func name(_ token: Token?) -> String? {
        guard let token else { return nil }
        switch token.kind {
        case .word:
            return text(of: token)
        case .quoted:
            var inner = text(of: token)
            inner.removeFirst()
            if !token.isUnterminated, inner.hasSuffix("\"") { inner.removeLast() }
            return ScalarText.undoubling("\"", in: inner)
        default:
            return nil
        }
    }

    /// A string literal's text without its quotes, `''` read as one quote; nil for other tokens.
    func string(_ token: Token?) -> String? {
        guard let token, token.kind == .string else { return nil }
        var inner = text(of: token)
        inner.removeFirst()
        if !token.isUnterminated, inner.hasSuffix("'") { inner.removeLast() }
        return ScalarText.undoubling("'", in: inner)
    }

    /// The tokens that aren't comments.
    var code: [Token] { tokens.filter { $0.kind != .comment } }

    // MARK: Scanning

    static func isNameStart(_ unit: UInt16) -> Bool {
        (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122) || unit == 95 || unit >= 0x80 && !isSpace(unit)
    }

    static func isNameUnit(_ unit: UInt16) -> Bool {
        isNameStart(unit) || isDigit(unit)
    }

    static func isDigit(_ unit: UInt16) -> Bool { unit >= 48 && unit <= 57 }

    static func isSpace(_ unit: UInt16) -> Bool {
        unit == 32 || unit == 9 || unit == 10 || unit == 13 || unit == 12 || unit == 11 || unit == 0xA0 || unit == 0xFEFF
            || (unit >= 0x2000 && unit <= 0x200B) || unit == 0x2028 || unit == 0x2029 || unit == 0x3000
    }

    private static func scan(_ units: [UInt16]) -> [Token] {
        var tokens: [Token] = []
        var index = 0
        let count = units.count
        func at(_ offset: Int) -> UInt16? { index + offset < count ? units[index + offset] : nil }
        while index < count {
            let unit = units[index]
            let start = index
            if isSpace(unit) {
                index += 1
                continue
            }
            // `--` to the end of the line.
            if unit == 45, at(1) == 45 {
                while index < count, units[index] != 10, units[index] != 13 { index += 1 }
                tokens.append(Token(kind: .comment, range: NSRange(location: start, length: index - start)))
                continue
            }
            // `/* … */`.
            if unit == 47, at(1) == 42 {
                index += 2
                var closed = false
                while index < count {
                    if units[index] == 42, index + 1 < count, units[index + 1] == 47 {
                        index += 2
                        closed = true
                        break
                    }
                    index += 1
                }
                tokens.append(Token(kind: .comment, range: NSRange(location: start, length: index - start), isUnterminated: !closed))
                continue
            }
            // `'…'` and `"…"`, each with its quote doubled inside.
            if unit == 39 || unit == 34 {
                index += 1
                var closed = false
                while index < count {
                    if units[index] == unit {
                        if index + 1 < count, units[index + 1] == unit {
                            index += 2
                            continue
                        }
                        index += 1
                        closed = true
                        break
                    }
                    index += 1
                }
                tokens.append(Token(kind: unit == 39 ? .string : .quoted, range: NSRange(location: start, length: index - start), isUnterminated: !closed))
                continue
            }
            if isDigit(unit) || (unit == 46 && at(1).map(isDigit) == true) {
                while index < count, isDigit(units[index]) { index += 1 }
                if index < count, units[index] == 46 {
                    index += 1
                    while index < count, isDigit(units[index]) { index += 1 }
                }
                if index < count, units[index] == 101 || units[index] == 69 {
                    var next = index + 1
                    if next < count, units[next] == 43 || units[next] == 45 { next += 1 }
                    if next < count, isDigit(units[next]) {
                        index = next
                        while index < count, isDigit(units[index]) { index += 1 }
                    }
                }
                tokens.append(Token(kind: .number, range: NSRange(location: start, length: index - start)))
                continue
            }
            if isNameStart(unit) {
                while index < count, isNameUnit(units[index]) { index += 1 }
                tokens.append(Token(kind: .word, range: NSRange(location: start, length: index - start)))
                continue
            }
            if unit == 63 {
                index += 1
                tokens.append(Token(kind: .parameter, range: NSRange(location: start, length: 1)))
                continue
            }
            // Two-character marks first: a set's brackets, then the operators.
            if let next = at(1) {
                let pair = (unit, next)
                if pair == (60, 60) || pair == (62, 62) {
                    index += 2
                    tokens.append(Token(kind: .punctuation, range: NSRange(location: start, length: 2)))
                    continue
                }
                if pair == (60, 62) || pair == (33, 61) || pair == (60, 61) || pair == (62, 61) || pair == (124, 124) {
                    index += 2
                    tokens.append(Token(kind: .operator, range: NSRange(location: start, length: 2)))
                    continue
                }
            }
            index += 1
            // A character outside the BMP is two units: keep them together.
            if (0xD800...0xDBFF).contains(unit), index < count, (0xDC00...0xDFFF).contains(units[index]) { index += 1 }
            let punctuation: Set<UInt16> = [40, 41, 91, 93, 123, 125, 44, 59, 58, 46]
            tokens.append(Token(kind: punctuation.contains(unit) ? .punctuation : .operator, range: NSRange(location: start, length: index - start)))
        }
        return tokens
    }
}

/// Where each line of a text starts, to give a location its line.
struct DynamoDBPartiQLLines: Sendable {
    private let starts: [Int]

    init(_ units: [UInt16]) {
        var starts = [0]
        for index in units.indices where units[index] == 10 || (units[index] == 13 && (index + 1 == units.count || units[index + 1] != 10)) {
            starts.append(index + 1)
        }
        self.starts = starts
    }

    /// The 1-based line of a location.
    func line(at location: Int) -> Int {
        var low = 0
        var high = starts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= location { low = middle } else { high = middle - 1 }
        }
        return low + 1
    }
}
