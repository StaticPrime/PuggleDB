import Foundation

/// One token of PostgreSQL text: what it is and where it is.
struct PGToken: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        /// A bare word: a keyword, a function's or a type's name, or a name (`SELECT`, `orders`, `prénom`).
        case word
        /// "Quoted Name", and U&"…" with Unicode escapes.
        case quotedIdentifier
        /// 'text', E'escaped', U&'unicode', B'1010', X'1F', N'national'.
        case string
        /// $$dollar quoted$$ and $tag$…$tag$.
        case dollarString
        case number
        /// A run of operator characters as PostgreSQL reads it, and `::`, `:=` and `..`.
        case `operator`
        /// ( ) [ ] , ; . and a lone colon.
        case punctuation
        /// `--` to the end of the line, and `/* … */`, which nests.
        case comment
        /// `$1`.
        case positionalParameter
        /// `:name`, `:'name'` and `:"name"`.
        case namedParameter
        /// The data lines after a `COPY … FROM STDIN` statement, through the `\.` line that ends them.
        case copyData
        /// A character PostgreSQL has no use for here: a lone `$`, a backslash, a brace.
        case unknown
    }

    var kind: Kind
    /// UTF-16 range in the text.
    var range: NSRange
    /// A string, quoted name, dollar-quoted string or block comment whose closing mark is missing: it runs to the end.
    var isUnterminated = false
    /// A semicolon that ends a statement: not one inside parentheses or inside a `BEGIN ATOMIC … END` body.
    var endsStatement = false

    var end: Int { NSMaxRange(range) }
}

/// A text and its tokens, with the helpers everything that reads PostgreSQL shares.
struct PGSource: Sendable {
    let units: [UInt16]
    /// Every token, comments included; whitespace isn't one.
    let tokens: [PGToken]

    init(_ text: String) {
        units = Array(text.utf16)
        var lexer = PGLexer(units)
        tokens = lexer.run()
    }

    /// The text of a UTF-16 range, as written.
    func text(_ range: NSRange) -> String {
        let lower = min(max(range.location, 0), units.count)
        let upper = min(max(NSMaxRange(range), lower), units.count)
        return String(decoding: units[lower..<upper], as: UTF16.self)
    }

    func text(of token: PGToken) -> String { text(token.range) }

    /// A bare word as PostgreSQL folds it (ASCII letters in lower case); nil for any other token.
    func word(_ token: PGToken) -> String? {
        token.kind == .word ? PGSource.folded(units[token.range.location..<token.end]) : nil
    }

    /// Whether the token is the bare word `word` (given in lower case).
    func isWord(_ token: PGToken?, _ word: String) -> Bool {
        guard let token, token.kind == .word, token.range.length == word.utf16.count else { return false }
        var index = token.range.location
        for unit in word.utf16 {
            if PGSource.lowered(units[index]) != unit { return false }
            index += 1
        }
        return true
    }

    /// Whether the token is punctuation or an operator written exactly `mark`.
    func isMark(_ token: PGToken?, _ mark: String) -> Bool {
        guard let token, token.kind == .punctuation || token.kind == .operator, token.range.length == mark.utf16.count else { return false }
        return zip(units[token.range.location..<token.end], mark.utf16).allSatisfy { $0 == $1 }
    }

    /// Whether the token is a `--` comment, which ends with its line.
    func isLineComment(_ token: PGToken) -> Bool {
        token.kind == .comment && units[token.range.location] == 0x2D
    }

    /// The name a word or quoted name stands for: a word folded to lower case, a quoted name with its quotes taken
    /// off and doubled quotes made one (Unicode escapes in U&"…" are left as written).
    func name(_ token: PGToken) -> String? {
        switch token.kind {
        case .word: return word(token)
        case .quotedIdentifier:
            let start = token.range.location + (units[token.range.location] == 0x22 ? 1 : 3)
            let end = token.isUnterminated ? token.end : token.end - 1
            return ScalarText.undoubling("\"", in: text(NSRange(location: start, length: end - start)))
        default: return nil
        }
    }

    /// Whether the token is a quoted name that may hold Unicode escapes (U&"…"), so it may be another than `name` says.
    func mayHoldEscapes(_ token: PGToken) -> Bool {
        token.kind == .quotedIdentifier && units[token.range.location] != 0x22
    }

    /// ASCII letters in lower case, as PostgreSQL folds names that aren't quoted.
    static func folded(_ units: ArraySlice<UInt16>) -> String {
        String(decoding: units.map(lowered), as: UTF16.self)
    }

    static func lowered(_ unit: UInt16) -> UInt16 {
        (0x41...0x5A).contains(unit) ? unit + 0x20 : unit
    }
}

/// PostgreSQL's lexer, over UTF-16 code units so ranges are `NSRange`s directly. It follows the server's rules: names
/// fold to lower case unless quoted, operators are runs of `+ - * / < > = ~ ! @ # % ^ & | \` ?` cut before a comment
/// and not ending in `+` or `-` unless they hold a character SQL's own operators don't, numbers take PostgreSQL 16's
/// `0x`, `0o`, `0b` and `_` separators, and a `$tag$` quote ends only at the same tag. It never fails: text that isn't
/// SQL still gets tokens, and an unfinished string or comment runs to the end.
///
/// It also finds the semicolons that end statements, the way PostgreSQL's own tools split scripts: not inside
/// parentheses (a rule's actions), nor inside the `BEGIN … END` body of a `CREATE FUNCTION` or `CREATE PROCEDURE`.
/// After a `COPY … FROM STDIN` statement, the lines up to one holding only `\.` are its data, one token.
struct PGLexer {
    private let units: [UInt16]
    private var index = 0
    private var tokens: [PGToken] = []
    /// `[` open, where `:name` is a slice's bound, not a parameter.
    private var bracketDepth = 0

    // The statement being read.
    private var parenDepth = 0
    /// Open `BEGIN`s (and `CASE`s inside them) of a function's body.
    private var beginDepth = 0
    private var wordCount = 0
    /// The first four words, when they're the ones that make `CREATE [OR REPLACE] FUNCTION|PROCEDURE`.
    private var leadingWords: [String] = []
    private var isCopy = false
    private var afterFrom = false
    private var isCopyFromStdin = false
    /// A `COPY … FROM STDIN;` ended on this line: its data starts on the next one.
    private var pendingCopyData = false

    init(_ units: [UInt16]) {
        self.units = units
    }

    mutating func run() -> [PGToken] {
        while index < units.count {
            let unit = units[index]
            if unit == 0x0A || unit == 0x0D {
                index += 1
                if unit == 0x0D, index < units.count, units[index] == 0x0A { index += 1 }
                if pendingCopyData {
                    pendingCopyData = false
                    lexCopyData()
                }
                continue
            }
            if unit == 0x20 || unit == 0x09 || unit == 0x0C || unit == 0x0B {
                index += 1
                continue
            }
            lexToken()
        }
        return tokens
    }

    // MARK: Tokens

    private mutating func lexToken() {
        let start = index
        let unit = units[index]
        switch unit {
        case ascii("-") where peek(1) == ascii("-"):
            while index < units.count, units[index] != 0x0A, units[index] != 0x0D { index += 1 }
            emit(.comment, from: start)
        case ascii("/") where peek(1) == ascii("*"):
            lexBlockComment()
        case ascii("'"):
            lexString(from: start, backslashEscapes: false)
        case ascii("\""):
            lexQuotedIdentifier(from: start)
        case ascii("$"):
            lexDollar()
        case ascii("0")...ascii("9"):
            lexNumber()
        case ascii("."):
            if let next = peek(1), Self.isDigit(next) {
                lexNumber()
            } else if peek(1) == ascii(".") {
                index += 2
                emit(.operator, from: start)
            } else {
                index += 1
                emit(.punctuation, from: start)
            }
        case ascii("("), ascii(")"), ascii(","), ascii(";"), ascii("["), ascii("]"):
            index += 1
            punctuation(unit, from: start)
        case ascii(":"):
            lexColon()
        default:
            if Self.isIdentifierStart(unit) {
                lexWord()
            } else if Self.isOperatorCharacter(unit) {
                lexOperator()
            } else {
                index += 1
                emit(.unknown, from: start)
            }
        }
    }

    private mutating func punctuation(_ unit: UInt16, from start: Int) {
        var token = PGToken(kind: .punctuation, range: NSRange(location: start, length: index - start))
        switch unit {
        case ascii("("): parenDepth += 1
        case ascii(")"): if parenDepth > 0 { parenDepth -= 1 }
        case ascii("["): bracketDepth += 1
        case ascii("]"): if bracketDepth > 0 { bracketDepth -= 1 }
        case ascii(";"):
            if parenDepth == 0, beginDepth == 0 {
                token.endsStatement = true
                if isCopyFromStdin { pendingCopyData = true }
                resetStatement()
            }
        default: break
        }
        tokens.append(token)
    }

    private mutating func resetStatement() {
        parenDepth = 0
        beginDepth = 0
        bracketDepth = 0
        wordCount = 0
        leadingWords = []
        isCopy = false
        afterFrom = false
        isCopyFromStdin = false
    }

    private mutating func lexBlockComment() {
        let start = index
        index += 2
        var depth = 1
        while index < units.count {
            if units[index] == ascii("*"), peek(1) == ascii("/") {
                index += 2
                depth -= 1
                if depth == 0 {
                    emit(.comment, from: start)
                    return
                }
            } else if units[index] == ascii("/"), peek(1) == ascii("*") {
                index += 2
                depth += 1
            } else {
                index += 1
            }
        }
        emit(.comment, from: start, unterminated: true)
    }

    /// A string from its opening quote at `index` (after any prefix, which starts at `start`). `''` is a quote; in
    /// an E'…' string a backslash escapes the character after it.
    private mutating func lexString(from start: Int, backslashEscapes: Bool) {
        index += 1
        while index < units.count {
            let unit = units[index]
            if backslashEscapes, unit == ascii("\\") {
                index = min(index + 2, units.count)
                continue
            }
            if unit == ascii("'") {
                if peek(1) == ascii("'") {
                    index += 2
                    continue
                }
                index += 1
                emit(.string, from: start)
                return
            }
            index += 1
        }
        emit(.string, from: start, unterminated: true)
    }

    private mutating func lexQuotedIdentifier(from start: Int) {
        index += 1
        while index < units.count {
            if units[index] == ascii("\"") {
                if peek(1) == ascii("\"") {
                    index += 2
                    continue
                }
                index += 1
                emit(.quotedIdentifier, from: start)
                return
            }
            index += 1
        }
        emit(.quotedIdentifier, from: start, unterminated: true)
    }

    /// `$1`, or a dollar quote `$tag$…$tag$`; a `$` that's neither is unknown.
    private mutating func lexDollar() {
        let start = index
        if let next = peek(1), Self.isDigit(next) {
            index += 1
            while index < units.count, Self.isDigit(units[index]) { index += 1 }
            emit(.positionalParameter, from: start)
            return
        }
        var tagEnd = index + 1
        if tagEnd < units.count, Self.isIdentifierStart(units[tagEnd]) {
            tagEnd += 1
            while tagEnd < units.count, Self.isIdentifierStart(units[tagEnd]) || Self.isDigit(units[tagEnd]) { tagEnd += 1 }
        }
        guard tagEnd < units.count, units[tagEnd] == ascii("$") else {
            index += 1
            emit(.unknown, from: start)
            return
        }
        let delimiter = units[start...tagEnd]
        index = tagEnd + 1
        while index < units.count {
            if units[index] == ascii("$"), index + delimiter.count <= units.count,
               units[index..<(index + delimiter.count)].elementsEqual(delimiter) {
                index += delimiter.count
                emit(.dollarString, from: start)
                return
            }
            index += 1
        }
        emit(.dollarString, from: start, unterminated: true)
    }

    /// Numbers as PostgreSQL 16 reads them: `42`, `3.5`, `4.`, `.001`, `5e2`, `1.925e-3`, `0x1F`, `0o17`, `0b101`,
    /// `1_000_000`. `1..10` is `1` then `..`.
    private mutating func lexNumber() {
        let start = index
        if units[index] == ascii("0"), let prefix = peek(1) {
            let digit: ((UInt16) -> Bool)? = switch prefix {
            case ascii("x"), ascii("X"): Self.isHexDigit
            case ascii("o"), ascii("O"): { (ascii("0")...ascii("7")).contains($0) }
            case ascii("b"), ascii("B"): { $0 == ascii("0") || $0 == ascii("1") }
            default: nil
            }
            if let digit {
                var end = index + 2
                var any = false
                while end < units.count {
                    if digit(units[end]) {
                        end += 1
                        any = true
                    } else if units[end] == ascii("_"), end + 1 < units.count, digit(units[end + 1]) {
                        end += 2
                        any = true
                    } else {
                        break
                    }
                }
                if any {
                    index = end
                    emit(.number, from: start)
                    return
                }
            }
        }
        if units[index] == ascii(".") {
            index += 1
            decimalDigits()
        } else {
            decimalDigits()
            if index < units.count, units[index] == ascii("."), peek(1) != ascii(".") {
                index += 1
                decimalDigits()
            }
        }
        if index < units.count, units[index] == ascii("e") || units[index] == ascii("E") {
            var exponent = index + 1
            if exponent < units.count, units[exponent] == ascii("+") || units[exponent] == ascii("-") { exponent += 1 }
            if exponent < units.count, Self.isDigit(units[exponent]) {
                index = exponent
                decimalDigits()
            }
        }
        emit(.number, from: start)
    }

    /// Digits with single underscores between them.
    private mutating func decimalDigits() {
        while index < units.count {
            if Self.isDigit(units[index]) {
                index += 1
            } else if units[index] == ascii("_"), index > 0, Self.isDigit(units[index - 1]), let next = peek(1), Self.isDigit(next) {
                index += 1
            } else {
                return
            }
        }
    }

    /// `::`, `:=`, a named parameter (`:name`, `:'name'`, `:"name"`, outside brackets, where `:` is a slice's), or a
    /// lone colon.
    private mutating func lexColon() {
        let start = index
        if peek(1) == ascii(":") || peek(1) == ascii("=") {
            index += 2
            emit(.operator, from: start)
            return
        }
        if bracketDepth == 0, let next = peek(1) {
            if Self.isIdentifierStart(next) {
                index += 2
                while index < units.count, Self.isVariableCharacter(units[index]) { index += 1 }
                emit(.namedParameter, from: start)
                return
            }
            if next == ascii("'") || next == ascii("\"") {
                var end = index + 2
                while end < units.count, Self.isVariableCharacter(units[end]) { end += 1 }
                if end > index + 2, end < units.count, units[end] == next {
                    index = end + 1
                    emit(.namedParameter, from: start)
                    return
                }
            }
        }
        index += 1
        emit(.punctuation, from: start)
    }

    /// A word, or a string or quoted name it prefixes: E'…', B'…', X'…', N'…', U&'…', U&"…".
    private mutating func lexWord() {
        let start = index
        let unit = units[index]
        if peek(1) == ascii("'") {
            switch unit {
            case ascii("e"), ascii("E"):
                index += 1
                lexString(from: start, backslashEscapes: true)
                return
            case ascii("b"), ascii("B"), ascii("x"), ascii("X"), ascii("n"), ascii("N"):
                index += 1
                lexString(from: start, backslashEscapes: false)
                return
            default:
                break
            }
        }
        if unit == ascii("u") || unit == ascii("U"), peek(1) == ascii("&") {
            if peek(2) == ascii("'") {
                index += 2
                lexString(from: start, backslashEscapes: false)
                return
            }
            if peek(2) == ascii("\"") {
                index += 2
                lexQuotedIdentifier(from: start)
                return
            }
        }
        index += 1
        while index < units.count, Self.isIdentifierStart(units[index]) || Self.isDigit(units[index]) || units[index] == ascii("$") {
            index += 1
        }
        emit(.word, from: start)
        noteWord(PGSource.folded(units[start..<index]))
    }

    /// Follows the statement's words: `CREATE [OR REPLACE] FUNCTION|PROCEDURE`, whose `BEGIN … END` body holds
    /// semicolons that don't end it, and `COPY … FROM STDIN`, whose data follows it.
    private mutating func noteWord(_ word: String) {
        if wordCount == 0 { isCopy = word == "copy" }
        if wordCount < 4 {
            leadingWords.append(["create", "or", "replace", "function", "procedure"].contains(word) ? word : "")
        }
        wordCount += 1
        if isCopy, parenDepth == 0 {
            if afterFrom, word == "stdin" { isCopyFromStdin = true }
            afterFrom = word == "from"
        }
        guard parenDepth == 0, isRoutineDefinition else { return }
        switch word {
        case "begin": beginDepth += 1
        case "case": if beginDepth >= 1 { beginDepth += 1 }
        case "end": if beginDepth > 0 { beginDepth -= 1 }
        default: break
        }
    }

    private var isRoutineDefinition: Bool {
        let words = leadingWords + Array(repeating: "", count: max(0, 4 - leadingWords.count))
        guard words[0] == "create" else { return false }
        if words[1] == "function" || words[1] == "procedure" { return true }
        return words[1] == "or" && words[2] == "replace" && (words[3] == "function" || words[3] == "procedure")
    }

    /// An operator: the longest run of operator characters, cut before `--` or `/*`, and without trailing `+` or `-`
    /// unless it holds one of `~ ! @ # % ^ & | \` ?` (so `=-1` is `=` then `-1`, while `?-` stays whole).
    private mutating func lexOperator() {
        let start = index
        var end = index
        while end < units.count, Self.isOperatorCharacter(units[end]) { end += 1 }
        var length = end - start
        var position = start
        while position + 1 < end {
            let pair = (units[position], units[position + 1])
            if (pair.0 == ascii("-") && pair.1 == ascii("-")) || (pair.0 == ascii("/") && pair.1 == ascii("*")) {
                length = position - start
                break
            }
            position += 1
        }
        length = max(length, 1)
        if length > 1, units[start + length - 1] == ascii("+") || units[start + length - 1] == ascii("-") {
            let special: Set<UInt16> = Set("~!@#^&|`?%".utf16)
            if !units[start..<(start + length - 1)].contains(where: special.contains) {
                repeat {
                    length -= 1
                } while length > 1 && (units[start + length - 1] == ascii("+") || units[start + length - 1] == ascii("-"))
            }
        }
        index = start + length
        emit(.operator, from: start)
    }

    /// The data lines after `COPY … FROM STDIN;`, through the line that holds only `\.` (or to the end).
    private mutating func lexCopyData() {
        let start = index
        var lineStart = index
        while lineStart < units.count {
            var lineEnd = lineStart
            while lineEnd < units.count, units[lineEnd] != 0x0A, units[lineEnd] != 0x0D { lineEnd += 1 }
            if lineEnd - lineStart == 2, units[lineStart] == ascii("\\"), units[lineStart + 1] == ascii(".") {
                index = lineEnd
                emit(.copyData, from: start)
                return
            }
            guard lineEnd < units.count else { break }
            lineStart = lineEnd + 1
            if units[lineEnd] == 0x0D, lineStart < units.count, units[lineStart] == 0x0A { lineStart += 1 }
        }
        index = units.count
        if index > start { emit(.copyData, from: start) }
    }

    // MARK: Characters

    private func peek(_ offset: Int) -> UInt16? {
        let position = index + offset
        return position < units.count ? units[position] : nil
    }

    private mutating func emit(_ kind: PGToken.Kind, from start: Int, unterminated: Bool = false) {
        tokens.append(PGToken(kind: kind, range: NSRange(location: start, length: index - start), isUnterminated: unterminated))
    }

    /// A letter, `_`, or anything outside ASCII, as PostgreSQL takes every non-ASCII character for a letter.
    static func isIdentifierStart(_ unit: UInt16) -> Bool {
        (0x61...0x7A).contains(unit) || (0x41...0x5A).contains(unit) || unit == 0x5F || unit >= 0x80
    }

    static func isDigit(_ unit: UInt16) -> Bool { (0x30...0x39).contains(unit) }

    static func isHexDigit(_ unit: UInt16) -> Bool {
        isDigit(unit) || (0x61...0x66).contains(unit) || (0x41...0x46).contains(unit)
    }

    /// What a named parameter's name is made of.
    static func isVariableCharacter(_ unit: UInt16) -> Bool { isIdentifierStart(unit) || isDigit(unit) }

    static func isOperatorCharacter(_ unit: UInt16) -> Bool {
        switch unit {
        case ascii("~"), ascii("!"), ascii("@"), ascii("#"), ascii("^"), ascii("&"), ascii("|"), ascii("`"), ascii("?"), ascii("+"),
             ascii("-"), ascii("*"), ascii("/"), ascii("%"), ascii("<"), ascii(">"), ascii("="):
            true
        default:
            false
        }
    }
}

/// The UTF-16 code unit of an ASCII character.
private func ascii(_ character: Unicode.Scalar) -> UInt16 {
    UInt16(character.value)
}
