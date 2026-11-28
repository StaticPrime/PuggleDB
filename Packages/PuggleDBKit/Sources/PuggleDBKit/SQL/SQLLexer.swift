import Foundation

/// One token of SQL text: what it is, where it is, and what it says.
struct SQLToken: Sendable, Hashable {
    enum Kind: Sendable, Hashable {
        /// A bare word: a keyword, a function's name or a name (`SELECT`, `orders`, `prénom`).
        case word
        /// A name in backticks, double quotes or brackets.
        case quotedName
        /// Text in single quotes, or in either quote inside a constructor's parentheses.
        case string
        case number
        /// `=`, `<>`, `!=`, `<`, `<=`, `>`, `>=`, `+`, `-`, `*`, `/`, `%`, `||`, and `==`, which SQL doesn't have.
        case `operator`
        /// `(`, `)`, `,`, `.`, `;`, and inside a constructor's parentheses `[`, `]` and `:`.
        case punctuation
        /// `-- …` to the end of the line, or `/* … */`.
        case comment
        /// A MongoDB document in braces, `{ status: "A" }`, in shell syntax.
        case document
        /// A character SQL has no use for, such as `@`, `?` or `#`.
        case unknown
    }

    var kind: Kind
    /// UTF-16 range in the text.
    var range: NSRange
    /// What the token says: a word, number, operator or punctuation as written; a string's or quoted name's text with
    /// its quotes and escapes resolved; a document's or comment's whole text.
    var text: String
    /// A string, quoted name, block comment or document whose closing mark is missing.
    var isUnterminated = false
    /// A word naming a shell constructor that's followed by its parentheses: `ObjectId` in `ObjectId("…")`.
    var startsConstructor = false
    /// Inside a constructor's parentheses, which hold shell syntax rather than SQL.
    var isShellSyntax = false
    /// A number that's an array position in a path, the `0` of `items.0.sku`: whole digits only.
    var isPathIndex = false
}

/// The lexer behind SQL's tokens, over UTF-16 code units so ranges are `NSRange`s directly. It never fails: text that
/// isn't SQL still gets tokens, and whitespace isn't one.
///
/// Strings are in single quotes, with `''` or a backslash escaping a quote. Backslash escapes `\n`, `\r`, `\t`, `\0`,
/// `\b`, `\\`, `\'` and `\"` become their characters; any other backslash stays with the character after it, so a
/// LIKE pattern keeps `\%` and `\_`. Names are quoted in backticks, double quotes or brackets, the closing mark doubled
/// to include it. A shell constructor's parentheses (`ObjectId("…")`) and a document in braces hold shell syntax,
/// where both quotes make strings with backslash escapes.
struct SQLLexer {
    private let units: [UInt16]
    private var index = 0
    private var tokens: [SQLToken] = []
    /// The parentheses open in a constructor's call while its arguments are lexed as shell syntax; nil outside one.
    private var shellDepth: Int?
    /// Where the last `.` that went down a path (`items.`) ended, so digits right after it are an array position.
    private var pathDotEnd: Int?

    init(_ units: [UInt16]) {
        self.units = units
    }

    static func tokens(in text: String) -> [SQLToken] {
        var lexer = SQLLexer(Array(text.utf16))
        return lexer.run()
    }

    mutating func run() -> [SQLToken] {
        while index < units.count {
            let unit = units[index]
            if Self.isWhitespace(unit) || Self.isLineTerminator(unit) {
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
        let inShell = shellDepth != nil
        switch unit {
        case ascii("-") where peek(1) == ascii("-") && !inShell:
            index = lineEnd(from: index)
            emit(.comment, from: start)
        case ascii("/") where peek(1) == ascii("*"):
            let end = blockCommentEnd(from: index + 2)
            index = end ?? units.count
            emit(.comment, from: start, unterminated: end == nil)
        case ascii("/") where peek(1) == ascii("/") && inShell:
            index = lineEnd(from: index)
            emit(.comment, from: start)
        case ascii("'") where inShell, ascii("\"") where inShell:
            lexShellString()
        case ascii("'"):
            lexString()
        case ascii("\""), ascii("`"):
            lexQuotedName(closing: unit)
        case ascii("[") where !inShell:
            lexQuotedName(closing: ascii("]"))
        case ascii("{"):
            lexDocument()
        case ascii("0")...ascii("9"):
            lexNumber()
        case ascii(".") where peek(1).map(Self.isDigit) == true && !followsName:
            lexNumber()
        case ascii("("), ascii(")"), ascii(","), ascii("."), ascii(";"):
            if unit == ascii("."), followsName { pathDotEnd = index + 1 }
            index += 1
            emit(.punctuation, from: start)
            if let depth = shellDepth {
                let newDepth = depth + (unit == ascii("(") ? 1 : unit == ascii(")") ? -1 : 0)
                shellDepth = newDepth > 0 ? newDepth : nil
            }
        case ascii("["), ascii("]"), ascii(":"):
            index += 1
            emit(inShell ? .punctuation : .unknown, from: start)
        default:
            if Self.isIdentifierStart(unit) {
                lexWord()
            } else if let length = operatorLength() {
                index += length
                emit(.operator, from: start)
            } else {
                index += Self.isHighSurrogate(unit) && peek(1).map(Self.isLowSurrogate) == true ? 2 : 1
                emit(.unknown, from: start)
            }
        }
    }

    /// Whether the last token is a name that runs straight into this position, so a `.` here goes down a path
    /// (`items.0`) rather than starting a number (`.5`).
    private var followsName: Bool {
        guard let last = tokens.last, NSMaxRange(last.range) == index else { return false }
        switch last.kind {
        case .word, .quotedName: return true
        case .number: return last.isPathIndex
        default: return false
        }
    }

    private mutating func lexWord() {
        let start = index
        while index < units.count, Self.isIdentifierPart(units[index]) { index += 1 }
        let word = String(decoding: units[start..<index], as: UTF16.self)
        var token = SQLToken(kind: .word, range: NSRange(location: start, length: index - start), text: word)
        token.isShellSyntax = shellDepth != nil
        if shellDepth == nil, SQLVocabulary.constructor(named: word) != nil, nextSignificant(from: index) == ascii("(") {
            token.startsConstructor = true
            shellDepth = 0
        }
        tokens.append(token)
    }

    /// Digits, an optional fraction and exponent. After a path's dot, whole digits only: the `0` of `items.0.sku`.
    private mutating func lexNumber() {
        let start = index
        let isPathIndex = pathDotEnd == start
        while index < units.count, Self.isDigit(units[index]) { index += 1 }
        if !isPathIndex {
            // `1.5`, `1.` and `.5`, but not the `.` of `1.e5` or of a path after a number.
            if index < units.count, units[index] == ascii("."), peek(1).map({ Self.isDigit($0) || !Self.isIdentifierPart($0) }) ?? true {
                index += 1
                while index < units.count, Self.isDigit(units[index]) { index += 1 }
            }
            if index < units.count, units[index] == ascii("e") || units[index] == ascii("E") {
                var exponent = index + 1
                if exponent < units.count, units[exponent] == ascii("+") || units[exponent] == ascii("-") { exponent += 1 }
                if exponent < units.count, Self.isDigit(units[exponent]) {
                    index = exponent
                    while index < units.count, Self.isDigit(units[index]) { index += 1 }
                }
            }
        }
        var token = SQLToken(kind: .number, range: NSRange(location: start, length: index - start),
                             text: String(decoding: units[start..<index], as: UTF16.self))
        token.isPathIndex = isPathIndex
        token.isShellSyntax = shellDepth != nil
        tokens.append(token)
    }

    /// Longest-match operators.
    private func operatorLength() -> Int? {
        let two: [[UInt16]] = ["<>", "<=", ">=", "!=", "==", "||"].map { Array($0.utf16) }
        if index + 1 < units.count, two.contains([units[index], units[index + 1]]) { return 2 }
        switch units[index] {
        case ascii("="), ascii("<"), ascii(">"), ascii("+"), ascii("-"), ascii("*"), ascii("/"), ascii("%"): return 1
        default: return nil
        }
    }

    // MARK: Strings and names

    /// A SQL string: single quotes, `''` and backslash escapes, across lines if it must.
    private mutating func lexString() {
        let start = index
        index += 1
        var value: [UInt16] = []
        while index < units.count {
            let unit = units[index]
            if unit == ascii("'") {
                if peek(1) == ascii("'") {
                    value.append(unit)
                    index += 2
                    continue
                }
                index += 1
                emit(.string, from: start, text: String(decoding: value, as: UTF16.self))
                return
            }
            if unit == ascii("\\"), let next = peek(1) {
                switch next {
                case ascii("n"): value.append(0x0A)
                case ascii("r"): value.append(0x0D)
                case ascii("t"): value.append(0x09)
                case ascii("0"): value.append(0x00)
                case ascii("b"): value.append(0x08)
                case ascii("\\"), ascii("'"), ascii("\""): value.append(next)
                default: value.append(contentsOf: [unit, next])
                }
                index += 2
                continue
            }
            value.append(unit)
            index += 1
        }
        emit(.string, from: start, text: String(decoding: value, as: UTF16.self), unterminated: true)
    }

    /// A string inside a constructor's parentheses, as shell syntax writes one. Its text is left as written: the
    /// parser hands the whole call to `ShellSyntax`.
    private mutating func lexShellString() {
        let start = index
        let quote = units[index]
        index += 1
        while index < units.count {
            let unit = units[index]
            if unit == ascii("\\") {
                index += 2
                continue
            }
            if unit == quote {
                index += 1
                emit(.string, from: start)
                return
            }
            if Self.isLineTerminator(unit) { break }
            index += 1
        }
        index = min(index, units.count)
        emit(.string, from: start, unterminated: true)
    }

    /// A quoted name; the closing mark doubled stands for itself. An unclosed one stops at the end of its line.
    private mutating func lexQuotedName(closing: UInt16) {
        let start = index
        index += 1
        var value: [UInt16] = []
        while index < units.count {
            let unit = units[index]
            if unit == closing {
                if peek(1) == closing {
                    value.append(unit)
                    index += 2
                    continue
                }
                index += 1
                emit(.quotedName, from: start, text: String(decoding: value, as: UTF16.self))
                return
            }
            if Self.isLineTerminator(unit) { break }
            value.append(unit)
            index += 1
        }
        emit(.quotedName, from: start, text: String(decoding: value, as: UTF16.self), unterminated: true)
    }

    // MARK: Documents

    /// A document in braces, to its matching `}`, skipping what shell syntax puts inside: strings in either quote,
    /// comments and regular expressions. An unclosed one runs to the end of the text.
    private mutating func lexDocument() {
        let start = index
        var depth = 0
        while index < units.count {
            let unit = units[index]
            switch unit {
            case ascii("{"), ascii("["):
                depth += 1
                index += 1
            case ascii("}"), ascii("]"):
                depth -= 1
                index += 1
                if depth <= 0, unit == ascii("}") {
                    emit(.document, from: start)
                    return
                }
            case ascii("'"), ascii("\""):
                index = shellStringEnd(from: index + 1, quote: unit)
            case ascii("/") where peek(1) == ascii("/"):
                index = lineEnd(from: index)
            case ascii("/") where peek(1) == ascii("*"):
                index = blockCommentEnd(from: index + 2) ?? units.count
            case ascii("/"):
                index = regexEnd(from: index + 1) ?? index + 1
            default:
                index += 1
            }
        }
        emit(.document, from: start, unterminated: true)
    }

    private func shellStringEnd(from position: Int, quote: UInt16) -> Int {
        var end = position
        while end < units.count {
            let unit = units[end]
            if unit == ascii("\\") {
                end += 2
                continue
            }
            if unit == quote { return end + 1 }
            if Self.isLineTerminator(unit) { return end }
            end += 1
        }
        return units.count
    }

    /// Past a regular expression's closing `/` and flags, or nil when its line has no closing `/`.
    private func regexEnd(from position: Int) -> Int? {
        var end = position
        var inClass = false
        while end < units.count {
            let unit = units[end]
            if Self.isLineTerminator(unit) { return nil }
            if unit == ascii("\\") {
                end += 2
                continue
            }
            if unit == ascii("[") {
                inClass = true
            } else if unit == ascii("]") {
                inClass = false
            } else if unit == ascii("/"), !inClass {
                end += 1
                while end < units.count, Self.isIdentifierPart(units[end]) { end += 1 }
                return end
            }
            end += 1
        }
        return nil
    }

    // MARK: Ends of things

    private func lineEnd(from position: Int) -> Int {
        var end = position
        while end < units.count, !Self.isLineTerminator(units[end]) { end += 1 }
        return end
    }

    /// Past the `*/`, or nil when there's none.
    private func blockCommentEnd(from position: Int) -> Int? {
        var end = position
        while end + 1 < units.count {
            if units[end] == ascii("*"), units[end + 1] == ascii("/") { return end + 2 }
            end += 1
        }
        return nil
    }

    /// The first unit after `position` that isn't whitespace or a comment.
    private func nextSignificant(from position: Int) -> UInt16? {
        var cursor = position
        while cursor < units.count {
            let unit = units[cursor]
            if Self.isWhitespace(unit) || Self.isLineTerminator(unit) {
                cursor += 1
            } else if unit == ascii("-"), cursor + 1 < units.count, units[cursor + 1] == ascii("-") {
                cursor = lineEnd(from: cursor)
            } else if unit == ascii("/"), cursor + 1 < units.count, units[cursor + 1] == ascii("*") {
                cursor = blockCommentEnd(from: cursor + 2) ?? units.count
            } else {
                return unit
            }
        }
        return nil
    }

    // MARK: Emitting

    private mutating func emit(_ kind: SQLToken.Kind, from start: Int, text: String? = nil, unterminated: Bool = false) {
        let end = min(index, units.count)
        var token = SQLToken(kind: kind, range: NSRange(location: start, length: end - start),
                             text: text ?? String(decoding: units[start..<end], as: UTF16.self))
        token.isUnterminated = unterminated
        token.isShellSyntax = shellDepth != nil
        tokens.append(token)
    }

    private func peek(_ offset: Int) -> UInt16? {
        index + offset < units.count ? units[index + offset] : nil
    }

    // MARK: Characters

    static func isLineTerminator(_ unit: UInt16) -> Bool {
        unit == 0x0A || unit == 0x0D || unit == 0x2028 || unit == 0x2029
    }

    static func isWhitespace(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x09, 0x0B, 0x0C, 0x20, 0xA0, 0xFEFF, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000: true
        default: false
        }
    }

    static func isDigit(_ unit: UInt16) -> Bool {
        unit >= 0x30 && unit <= 0x39
    }

    /// ASCII letters, `_`, and anything beyond ASCII that isn't a space: names in any script, and emoji.
    static func isIdentifierStart(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x41...0x5A, 0x61...0x7A, 0x5F: true
        case 0x80...: !isWhitespace(unit) && !isLineTerminator(unit)
        default: false
        }
    }

    /// Letters, digits, `_` and `$`.
    static func isIdentifierPart(_ unit: UInt16) -> Bool {
        isIdentifierStart(unit) || isDigit(unit) || unit == 0x24
    }

    static func isHighSurrogate(_ unit: UInt16) -> Bool { unit >= 0xD800 && unit <= 0xDBFF }
    static func isLowSurrogate(_ unit: UInt16) -> Bool { unit >= 0xDC00 && unit <= 0xDFFF }
}

/// One UTF-16 unit of an ASCII character.
private func ascii(_ character: Unicode.Scalar) -> UInt16 {
    UInt16(character.value)
}
