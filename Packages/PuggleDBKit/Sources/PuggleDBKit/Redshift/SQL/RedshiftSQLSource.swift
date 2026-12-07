import Foundation

/// Amazon Redshift's SQL read into tokens over its UTF-16 code units (the ranges the editor's protocols use), the way
/// Redshift's parser reads it (PostgreSQL 8.0's, with `standard_conforming_strings` off, which PuggleDB never turns on):
/// - names bare (letters, digits, `_` and `$`, not starting with a digit or `$`; anything past ASCII counts as a letter),
///   `#name` for a temporary table, or in `"…"` with `""` for a quote and no escapes;
/// - strings in `'…'`, where `''` is a quote and **a backslash escapes the character after it**: `'it\'s'` is one
///   string, and `'C:\'` isn't closed. A one-letter prefix (`E'…'`, `N'…'`, `B'…'`, `X'…'`) is read the same way, as
///   Redshift's drivers read it;
/// - dollar-quoted bodies, `$$…$$` and `$tag$…$tag$`, where nothing is special up to the same tag (case and all): how
///   procedures and functions are written;
/// - numbers; `--` comments to the line's end, and `/* … */` comments, which nest;
/// - parameters `$1` and `:name` (`::` is a cast);
/// - operators: a run of operator characters, cut where `--` or `/*` starts a comment inside it, as Redshift cuts it;
/// - punctuation `( ) [ ] { } , ; .`.
///
/// White space isn't kept. A quote, body or comment that isn't closed runs to the end, marked unterminated.
///
/// `Reading` reads the text as a differently set session would (backslashes as plain text, comments that don't nest):
/// the read-only check reads it every way, so a statement can't hide from it in a string or a comment that Redshift
/// ends somewhere else.
struct RedshiftSQLSource: Sendable {
    enum Kind: Hashable, Sendable {
        /// A name or a keyword, bare (`#name` too).
        case word
        /// A name in `"…"`.
        case quoted
        /// `'…'` (with or without a one-letter prefix), `$$…$$` or `$tag$…$tag$`.
        case string
        case number
        /// `$1` or `:name`.
        case parameter
        case `operator`
        /// `(`, `)`, `[`, `]`, `{`, `}`, `,`, `;` and `.`.
        case punctuation
        case comment
    }

    struct Token: Hashable, Sendable {
        var kind: Kind
        var range: NSRange
        /// A quote, body or comment that runs to the end of the text.
        var isUnterminated = false

        var location: Int { range.location }
        var end: Int { range.location + range.length }
    }

    /// How strings and comments are read.
    struct Reading: Hashable, Sendable {
        /// A backslash in `'…'` escapes the character after it, as Redshift reads strings (`E'…'` always escapes).
        var backslashEscapes = true
        /// `/* … */` comments nest.
        var nestedComments = true

        /// As Redshift reads SQL.
        static let redshift = Reading()
    }

    let units: [UInt16]
    let tokens: [Token]
    let reading: Reading

    init(_ text: String, reading: Reading = .redshift) {
        units = Array(text.utf16)
        self.reading = reading
        tokens = Self.scan(units, reading: reading)
    }

    // MARK: Reading tokens

    /// The text of a range.
    func text(_ range: NSRange) -> String {
        let lower = max(0, min(range.location, units.count))
        let upper = max(lower, min(range.location + range.length, units.count))
        return String(decoding: units[lower..<upper], as: UTF16.self)
    }

    func text(of token: Token) -> String { text(token.range) }

    /// A word's text in lower case (ASCII letters only, as Redshift folds names); nil for other tokens.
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

    /// The name a token stands for as Redshift resolves it: a bare word in lower case, a quoted name without its quotes
    /// (in lower case too unless the session keeps quoted names' case); nil for other tokens.
    func name(_ token: Token, caseSensitive: Bool = false) -> String? {
        switch token.kind {
        case .word: return RedshiftSQLNames.folded(text(of: token))
        case .quoted:
            let name = RedshiftSQLNames.unquoted(text(of: token))
            return caseSensitive ? name : RedshiftSQLNames.folded(name)
        default: return nil
        }
    }

    /// Whether a string token is a dollar-quoted body.
    func isDollarQuoted(_ token: Token) -> Bool {
        token.kind == .string && units[token.location] == 36
    }

    /// A string token's text: `'…'` with its escapes read and doubled quotes undoubled (as this reading reads them), a
    /// dollar-quoted body as written between its tags; nil for other tokens.
    func stringValue(_ token: Token) -> String? {
        guard token.kind == .string else { return nil }
        var scalars = Array(text(of: token).unicodeScalars)
        if scalars.first == "$" {
            guard let tagEnd = scalars.dropFirst().firstIndex(of: "$") else { return "" }
            let tag = scalars[...tagEnd]
            var inner = scalars[(tagEnd + 1)...]
            if !token.isUnterminated, inner.count >= tag.count { inner = inner.dropLast(tag.count) }
            return String(String.UnicodeScalarView(inner))
        }
        var escapes = reading.backslashEscapes
        if scalars.first != "'" {
            if scalars.first == "E" || scalars.first == "e" { escapes = true }
            scalars.removeFirst()
        }
        scalars.removeFirst()
        if !token.isUnterminated, !scalars.isEmpty { scalars.removeLast() }
        var result = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "'", index + 1 < scalars.count, scalars[index + 1] == "'" {
                result.append("'")
                index += 2
                continue
            }
            guard escapes, scalar == "\\", index + 1 < scalars.count else {
                result.append(scalar)
                index += 1
                continue
            }
            let next = scalars[index + 1]
            index += 2
            switch next {
            case "b": result.append("\u{8}")
            case "f": result.append("\u{C}")
            case "n": result.append("\n")
            case "r": result.append("\r")
            case "t": result.append("\t")
            case "0"..."7":
                var value = next.value - 48
                var length = 1
                while length < 3, index < scalars.count, ("0"..."7").contains(scalars[index]) {
                    value = value * 8 + scalars[index].value - 48
                    index += 1
                    length += 1
                }
                result.append(Unicode.Scalar(value) ?? "\u{FFFD}")
            default: result.append(next)
            }
        }
        return String(result)
    }

    // MARK: Scanning

    private static func isDigit(_ unit: UInt16) -> Bool { unit >= 48 && unit <= 57 }

    private static func isLetter(_ unit: UInt16) -> Bool { (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122) }

    /// A character Redshift takes in a bare name: letters, digits, `_`, `$`, and everything past ASCII.
    static func isNameUnit(_ unit: UInt16) -> Bool {
        unit >= 0x80 || isDigit(unit) || isLetter(unit) || unit == 95 || unit == 36
    }

    /// A character a bare name can start with.
    static func isNameStart(_ unit: UInt16) -> Bool {
        unit >= 0x80 || isLetter(unit) || unit == 95
    }

    /// A character of a dollar quote's tag (a name's, without `$`).
    private static func isTagUnit(_ unit: UInt16) -> Bool {
        unit >= 0x80 || isDigit(unit) || isLetter(unit) || unit == 95
    }

    /// The characters operators are made of: `~ ! @ # ^ & | ` ? + - * / % < > =`.
    static func isOperatorUnit(_ unit: UInt16) -> Bool {
        switch unit {
        case 126, 33, 64, 35, 94, 38, 124, 96, 63, 43, 45, 42, 47, 37, 60, 62, 61: return true
        default: return false
        }
    }

    private static func isSpace(_ unit: UInt16) -> Bool { unit == 32 || unit == 9 || unit == 10 || unit == 12 || unit == 13 }

    private static func scan(_ units: [UInt16], reading: Reading) -> [Token] {
        var tokens: [Token] = []
        let count = units.count
        var index = 0
        func at(_ position: Int) -> UInt16 { position < count ? units[position] : 0 }
        func add(_ kind: Kind, from start: Int, unterminated: Bool = false) {
            tokens.append(Token(kind: kind, range: NSRange(location: start, length: index - start), isUnterminated: unterminated))
        }
        while index < count {
            let unit = units[index]
            let start = index
            if isSpace(unit) {
                index += 1
                continue
            }
            if unit == 45, at(index + 1) == 45 { // --
                while index < count, units[index] != 10, units[index] != 13 { index += 1 }
                add(.comment, from: start)
                continue
            }
            if unit == 47, at(index + 1) == 42 { // /*
                let closed = skipComment(&index, units, nested: reading.nestedComments)
                add(.comment, from: start, unterminated: !closed)
                continue
            }
            switch unit {
            case 39: // '
                let closed = skipString(&index, units, escapes: reading.backslashEscapes)
                add(.string, from: start, unterminated: !closed)
            case 34: // "
                index += 1
                var closed = false
                while index < count {
                    if units[index] == 34 {
                        if at(index + 1) == 34 {
                            index += 2
                            continue
                        }
                        index += 1
                        closed = true
                        break
                    }
                    index += 1
                }
                add(.quoted, from: start, unterminated: !closed)
            case 36: // $
                if isDigit(at(index + 1)) {
                    index += 1
                    while index < count, isDigit(units[index]) { index += 1 }
                    add(.parameter, from: start)
                } else if let tagEnd = dollarTagEnd(units, from: index) {
                    let tag = Array(units[index...tagEnd])
                    index = tagEnd + 1
                    var closed = false
                    while index < count {
                        if units[index] == 36, index + tag.count <= count, Array(units[index..<(index + tag.count)]) == tag {
                            index += tag.count
                            closed = true
                            break
                        }
                        index += 1
                    }
                    add(.string, from: start, unterminated: !closed)
                } else {
                    index += 1
                    add(.operator, from: start)
                }
            case 58: // :
                if at(index + 1) == 58 {
                    index += 2
                    add(.operator, from: start)
                } else if isNameStart(at(index + 1)) {
                    index += 1
                    while index < count, isNameUnit(units[index]) { index += 1 }
                    add(.parameter, from: start)
                } else {
                    index += 1
                    add(.operator, from: start)
                }
            case 40, 41, 44, 59, 91, 93, 123, 125: // ( ) , ; [ ] { }
                index += 1
                add(.punctuation, from: start)
            case 46: // .
                let followsName = tokens.last.map { $0.end == start && ($0.kind == .word || $0.kind == .quoted || units[$0.location] == 41 || units[$0.location] == 93) } ?? false
                if isDigit(at(index + 1)), !followsName {
                    index += 1
                    while index < count, isDigit(units[index]) { index += 1 }
                    scanExponent(&index, units)
                    add(.number, from: start)
                } else {
                    index += 1
                    add(.punctuation, from: start)
                }
            case 48...57:
                while index < count, isDigit(units[index]) { index += 1 }
                if at(index) == 46, at(index + 1) != 46 {
                    index += 1
                    while index < count, isDigit(units[index]) { index += 1 }
                }
                scanExponent(&index, units)
                add(.number, from: start)
            case 35 where isNameStart(at(index + 1)): // #name: a temporary table
                index += 1
                while index < count, isNameUnit(units[index]) { index += 1 }
                add(.word, from: start)
            default:
                if at(index + 1) == 39, [69, 101, 78, 110, 66, 98, 88, 120].contains(unit) { // E'…', N'…', B'…', X'…'
                    index += 1
                    let closed = skipString(&index, units, escapes: reading.backslashEscapes || unit == 69 || unit == 101)
                    add(.string, from: start, unterminated: !closed)
                } else if isNameStart(unit) {
                    while index < count, isNameUnit(units[index]) { index += 1 }
                    add(.word, from: start)
                } else if isOperatorUnit(unit) {
                    index += operatorLength(units, from: index)
                    add(.operator, from: start)
                } else {
                    // A character Redshift has no use for (a lone backslash): a mark of its own.
                    index += 1
                    add(.operator, from: start)
                }
            }
        }
        return tokens
    }

    /// Moves past `'…'` from its opening quote: `''` is a quote, and with `escapes` a backslash takes the character after
    /// it. False when the text ends first.
    private static func skipString(_ index: inout Int, _ units: [UInt16], escapes: Bool) -> Bool {
        let count = units.count
        index += 1
        while index < count {
            let unit = units[index]
            if escapes, unit == 92 {
                index += 2
                continue
            }
            if unit == 39 {
                if index + 1 < count, units[index + 1] == 39 {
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

    /// Moves past a `/* … */` comment from its `/*`; with `nested`, each `/*` inside needs a `*/` of its own. False when
    /// the text ends first.
    private static func skipComment(_ index: inout Int, _ units: [UInt16], nested: Bool) -> Bool {
        let count = units.count
        index += 2
        var depth = 1
        while index < count {
            if nested, units[index] == 47, index + 1 < count, units[index + 1] == 42 {
                depth += 1
                index += 2
                continue
            }
            if units[index] == 42, index + 1 < count, units[index + 1] == 47 {
                depth -= 1
                index += 2
                if depth == 0 { return true }
                continue
            }
            index += 1
        }
        return false
    }

    /// The index of the `$` that ends a dollar quote's opening tag starting at `start` (`$$` or `$tag$`); nil when the
    /// `$` there doesn't open one.
    private static func dollarTagEnd(_ units: [UInt16], from start: Int) -> Int? {
        var index = start + 1
        guard index < units.count else { return nil }
        if units[index] == 36 { return index }
        guard isNameStart(units[index]) else { return nil }
        while index < units.count, isTagUnit(units[index]) { index += 1 }
        return index < units.count && units[index] == 36 ? index : nil
    }

    /// How long the operator starting at `start` is: its run of operator characters, cut where `--` or `/*` starts a
    /// comment, and without a trailing `+` or `-` unless the run has a character SQL's own operators don't (so `=-1` is
    /// `=` and `-1`, as Redshift reads it).
    private static func operatorLength(_ units: [UInt16], from start: Int) -> Int {
        var end = start
        while end < units.count, isOperatorUnit(units[end]) { end += 1 }
        var length = end - start
        for position in (start + 1)..<max(start + 1, end - 1) {
            let pair = (units[position], units[position + 1])
            if pair == (45, 45) || pair == (47, 42) {
                length = position - start
                break
            }
        }
        let extended: Set<UInt16> = [126, 33, 64, 35, 94, 38, 124, 96, 63, 37] // ~ ! @ # ^ & | ` ? %
        while length > 1, units[start + length - 1] == 43 || units[start + length - 1] == 45 {
            if units[start..<(start + length - 1)].contains(where: extended.contains) { break }
            length -= 1
        }
        return length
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
}

extension RedshiftSQLSource {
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
