import Foundation

/// Tokens for highlighting JavaScript in the shell editor, and what `MongoShell.statements(in:)` and
/// `MongoShell.completions(in:cursor:context:)` read scripts with.
///
/// It never fails: text that isn't valid JavaScript still gets tokens (an unclosed string runs to the end of its line, an
/// unclosed comment or template to the end of the text). Whitespace isn't a token. A `/` starts a regex literal where an
/// expression can start, and is division after a value, as JavaScript reads it. Lines that are shell commands (`use shop`,
/// `show dbs`, `it`, `help`, `exit`) at the top level of a script are one `shellCommand` token each.
public enum JavaScriptTokenizer {
    public enum Kind: Sendable, Hashable {
        case keyword
        case identifier
        case number
        case string
        /// A template literal's text, `` `total: ${ `` or `` } items` ``; what's inside `${ }` gets tokens of its own.
        case template
        case regex
        case comment
        /// `{ } ( ) [ ] ; , . ?. ... :`
        case punctuation
        case `operator`
        /// The shell's value constructors: `ObjectId`, `ISODate`, `NumberLong`, `UUID`…
        case constructor
        /// A `$`-prefixed name, bare (`$gt`, `$match`) or as a string (`"$gt"`, `"$price"`).
        case queryOperator
        /// A whole shell command line: `use shop`, `show collections`, `it`, `help`, `exit`.
        case shellCommand
    }

    public struct Token: Sendable, Hashable {
        public var kind: Kind
        /// UTF-16 range in the text.
        public var range: NSRange

        public init(kind: Kind, range: NSRange) {
            self.kind = kind
            self.range = range
        }
    }

    public static func tokens(in text: String) -> [Token] {
        var lexer = JavaScriptLexer(Array(text.utf16))
        return lexer.run()
    }

    /// JavaScript's reserved words and the literals and contextual words the editor colors like them.
    static let keywords: Set<String> = [
        "await", "break", "case", "catch", "class", "const", "continue", "debugger", "default", "delete", "do", "else",
        "export", "extends", "false", "finally", "for", "function", "if", "import", "in", "instanceof", "let", "new",
        "null", "of", "return", "static", "super", "switch", "this", "throw", "true", "try", "typeof", "undefined",
        "var", "void", "while", "with", "yield", "async", "get", "set",
    ]

    /// The value constructors the shell defines, which shell syntax also reads.
    static let constructors: Set<String> = [
        "ObjectId", "ObjectID", "ISODate", "Date", "NumberLong", "Long", "NumberInt", "Int32", "NumberDecimal", "Decimal128",
        "Double", "UUID", "BinData", "HexData", "Timestamp", "MinKey", "MaxKey", "Code", "RegExp", "BSONRegExp", "DBRef",
        "DBPointer", "BSONSymbol", "Binary",
    ]

    /// Words after which an expression starts, so a `/` there begins a regex literal rather than a division.
    static let expressionKeywords: Set<String> = [
        "return", "typeof", "instanceof", "in", "of", "new", "delete", "void", "throw", "case", "do", "else", "yield",
        "await", "extends",
    ]
}

/// The lexer behind `JavaScriptTokenizer`, over UTF-16 code units so ranges are `NSRange`s directly.
struct JavaScriptLexer {
    private let units: [UInt16]
    private var index = 0
    private var tokens: [JavaScriptTokenizer.Token] = []
    /// `(`, `[` and `{` open around the current position, template substitutions included.
    private var depth = 0
    /// The depth at which each open template substitution's `${` was, innermost last, so its `}` resumes the template.
    private var substitutions: [Int] = []
    /// Only whitespace since the start of the line (or the text).
    private var atLineStart = true
    private var previous: (kind: JavaScriptTokenizer.Kind, text: String)?

    init(_ units: [UInt16]) {
        self.units = units
    }

    mutating func run() -> [JavaScriptTokenizer.Token] {
        while index < units.count {
            let unit = units[index]
            if Self.isLineTerminator(unit) {
                index += 1
                atLineStart = true
                continue
            }
            if Self.isWhitespace(unit) {
                index += 1
                continue
            }
            if atLineStart, depth == 0, substitutions.isEmpty, startsStatement, let end = shellCommandEnd() {
                emit(.shellCommand, from: index, to: end)
                index = end
                atLineStart = false
                continue
            }
            atLineStart = false
            lexToken()
        }
        return tokens
    }

    // MARK: Tokens

    private mutating func lexToken() {
        let start = index
        let unit = units[index]
        switch unit {
        case ascii("/"):
            if peek(1) == ascii("/") {
                index = lineEnd(from: index)
                emit(.comment, from: start, to: index)
            } else if peek(1) == ascii("*") {
                index = blockCommentEnd(from: index + 2)
                emit(.comment, from: start, to: index)
            } else if regexAllowed, let end = regexEnd(from: index + 1) {
                index = end
                emit(.regex, from: start, to: index)
            } else {
                lexOperator()
            }
        case ascii("\""), ascii("'"):
            index = stringEnd(from: index + 1, quote: unit)
            let isOperator = index - start > 1 && units[start + 1] == ascii("$")
            emit(isOperator ? .queryOperator : .string, from: start, to: index)
        case ascii("`"):
            lexTemplate(from: index + 1, start: start)
        case ascii("0")...ascii("9"):
            lexNumber()
        case ascii(".") where peek(1).map(Self.isDigit) == true:
            lexNumber()
        case ascii("}") where substitutions.last == depth - 1:
            substitutions.removeLast()
            depth -= 1
            lexTemplate(from: index + 1, start: start)
        case ascii("{"), ascii("("), ascii("["):
            depth += 1
            index += 1
            emit(.punctuation, from: start, to: index)
        case ascii("}"), ascii(")"), ascii("]"):
            depth = max(depth - 1, 0)
            index += 1
            emit(.punctuation, from: start, to: index)
        case ascii(";"), ascii(","), ascii(":"):
            index += 1
            emit(.punctuation, from: start, to: index)
        case ascii("."):
            index += peek(1) == ascii(".") && peek(2) == ascii(".") ? 3 : 1
            emit(.punctuation, from: start, to: index)
        case ascii("#"):
            // A private name, `#count`.
            index += 1
            while index < units.count, Self.isIdentifierPart(units[index]) { index += 1 }
            emit(.identifier, from: start, to: index)
        default:
            if Self.isIdentifierStart(unit) {
                lexWord()
            } else if Self.isOperatorCharacter(unit) {
                lexOperator()
            } else {
                // Anything else (a stray `\`, a control character) stands alone.
                index += Self.isHighSurrogate(unit) && peek(1).map(Self.isLowSurrogate) == true ? 2 : 1
                emit(.punctuation, from: start, to: index)
            }
        }
    }

    private mutating func lexWord() {
        let start = index
        while index < units.count, Self.isIdentifierPart(units[index]) { index += 1 }
        let word = String(decoding: units[start..<index], as: UTF16.self)
        let kind: JavaScriptTokenizer.Kind
        if word.hasPrefix("$"), word.count > 1 {
            kind = .queryOperator
        } else if JavaScriptTokenizer.keywords.contains(word) {
            // `x.default`, `{ get: 1 }`: after a dot, a keyword is a property name.
            kind = previous?.text == "." || previous?.text == "?." ? .identifier : .keyword
        } else if JavaScriptTokenizer.constructors.contains(word) {
            kind = .constructor
        } else {
            kind = .identifier
        }
        emit(kind, from: start, to: index)
    }

    private mutating func lexNumber() {
        let start = index
        if units[index] == ascii("0"), let marker = peek(1), [ascii("x"), ascii("X"), ascii("o"), ascii("O"), ascii("b"), ascii("B")].contains(marker) {
            index += 2
            while index < units.count, Self.isHexDigit(units[index]) || units[index] == ascii("_") { index += 1 }
        } else {
            while index < units.count, Self.isDigit(units[index]) || units[index] == ascii("_") { index += 1 }
            if index < units.count, units[index] == ascii("."), peek(1) != ascii(".") {
                index += 1
                while index < units.count, Self.isDigit(units[index]) || units[index] == ascii("_") { index += 1 }
            }
            if index < units.count, units[index] == ascii("e") || units[index] == ascii("E") {
                let mark = index
                index += 1
                if index < units.count, units[index] == ascii("+") || units[index] == ascii("-") { index += 1 }
                if index < units.count, Self.isDigit(units[index]) {
                    while index < units.count, Self.isDigit(units[index]) || units[index] == ascii("_") { index += 1 }
                } else {
                    index = mark
                }
            }
        }
        if index < units.count, units[index] == ascii("n") { index += 1 }
        emit(.number, from: start, to: index)
    }

    /// Longest-match operators; `?.` (not before a digit) is punctuation, like `.`.
    private mutating func lexOperator() {
        let start = index
        if units[index] == ascii("?"), peek(1) == ascii("."), peek(2).map(Self.isDigit) != true {
            index += 2
            emit(.punctuation, from: start, to: index)
            return
        }
        for candidate in Self.operators where matches(candidate) {
            index += candidate.count
            emit(.operator, from: start, to: index)
            return
        }
        index += 1
        emit(.operator, from: start, to: index)
    }

    private static let operators: [[UInt16]] = [
        ">>>=", "===", "!==", "**=", "<<=", ">>=", ">>>", "&&=", "||=", "??=", "=>", "==", "!=", "<=", ">=", "&&", "||",
        "??", "++", "--", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "**", "<<", ">>",
    ].map { Array($0.utf16) }

    private func matches(_ candidate: [UInt16]) -> Bool {
        guard index + candidate.count <= units.count else { return false }
        for (offset, unit) in candidate.enumerated() where units[index + offset] != unit { return false }
        return true
    }

    /// A template's text from `from` (just after `` ` `` or a substitution's `}`) to its closing `` ` `` or the next
    /// `${`, which opens a substitution whose tokens follow.
    private mutating func lexTemplate(from position: Int, start: Int) {
        index = position
        while index < units.count {
            let unit = units[index]
            if unit == ascii("\\") {
                index += 2
                continue
            }
            if unit == ascii("`") {
                index += 1
                emit(.template, from: start, to: index)
                return
            }
            if unit == ascii("$"), peek(1) == ascii("{") {
                index += 2
                emit(.template, from: start, to: index)
                substitutions.append(depth)
                depth += 1
                return
            }
            index += 1
        }
        index = units.count
        emit(.template, from: start, to: index)
    }

    // MARK: Ends of things

    private func lineEnd(from position: Int) -> Int {
        var end = position
        while end < units.count, !Self.isLineTerminator(units[end]) { end += 1 }
        return end
    }

    private func blockCommentEnd(from position: Int) -> Int {
        var end = position
        while end + 1 < units.count {
            if units[end] == ascii("*"), units[end + 1] == ascii("/") { return end + 2 }
            end += 1
        }
        return units.count
    }

    /// Past the closing quote; an unclosed string stops at the end of its line. A backslash escapes the next unit, a
    /// line break included.
    private func stringEnd(from position: Int, quote: UInt16) -> Int {
        var end = position
        while end < units.count {
            let unit = units[end]
            if unit == ascii("\\") {
                end += 2
                if end <= units.count, units[end - 1] == ascii("\r"), end < units.count, units[end] == ascii("\n") { end += 1 }
                continue
            }
            if unit == quote { return end + 1 }
            if Self.isLineTerminator(unit) { return end }
            end += 1
        }
        return units.count
    }

    /// Past a regex literal's flags, or nil when there's no closing `/` on the line, so the `/` is an operator.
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

    /// Whether a `/` here starts a regex: anywhere an expression can start, which is everywhere but after a value.
    private var regexAllowed: Bool {
        guard let previous else { return true }
        switch previous.kind {
        case .number, .string, .template, .regex, .constructor, .queryOperator:
            return false
        case .identifier:
            return false
        case .keyword:
            return JavaScriptTokenizer.expressionKeywords.contains(previous.text)
                || !["this", "super", "null", "true", "false", "undefined"].contains(previous.text)
        case .punctuation:
            return ![")", "]"].contains(previous.text)
        case .operator:
            return !["++", "--"].contains(previous.text)
        case .comment, .shellCommand:
            return true
        }
    }

    // MARK: Shell commands

    /// Whether a statement can start here: nothing before it leaves an expression open.
    private var startsStatement: Bool {
        guard let previous else { return true }
        switch previous.kind {
        case .operator:
            return previous.text == "++" || previous.text == "--"
        case .punctuation:
            return [";", "}", ")", "]"].contains(previous.text)
        case .keyword:
            return !JavaScriptTokenizer.expressionKeywords.contains(previous.text) && !["var", "let", "const"].contains(previous.text)
        default:
            return true
        }
    }

    /// The end of a shell command that fills the rest of this line (before a trailing `;` or `//` comment), if the line
    /// is one.
    private func shellCommandEnd() -> Int? {
        var end = lineEnd(from: index)
        // A trailing `// comment` isn't part of the command; command words never hold `//`.
        var scan = index
        while scan + 1 < end {
            if units[scan] == ascii("/"), units[scan + 1] == ascii("/") {
                end = scan
                break
            }
            scan += 1
        }
        while end > index, Self.isWhitespace(units[end - 1]) || units[end - 1] == ascii(";") { end -= 1 }
        guard end > index else { return nil }
        let line = String(decoding: units[index..<end], as: UTF16.self)
        return ShellCommand.parse(line) != nil ? end : nil
    }

    // MARK: Emitting

    private mutating func emit(_ kind: JavaScriptTokenizer.Kind, from start: Int, to end: Int) {
        let end = min(end, units.count)
        tokens.append(JavaScriptTokenizer.Token(kind: kind, range: NSRange(location: start, length: end - start)))
        if kind != .comment {
            previous = (kind, String(decoding: units[start..<end], as: UTF16.self))
        }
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

    static func isHexDigit(_ unit: UInt16) -> Bool {
        isDigit(unit) || (unit >= 0x41 && unit <= 0x46) || (unit >= 0x61 && unit <= 0x66)
    }

    static func isIdentifierStart(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x41...0x5A, 0x61...0x7A, 0x24, 0x5F, 0x5C: true
        // Letters beyond ASCII (and the surrogates that spell them); the punctuation spaces are whitespace.
        case 0x80...: !isWhitespace(unit) && !isLineTerminator(unit)
        default: false
        }
    }

    static func isIdentifierPart(_ unit: UInt16) -> Bool {
        isIdentifierStart(unit) || isDigit(unit)
    }

    static func isOperatorCharacter(_ unit: UInt16) -> Bool {
        switch unit {
        case ascii("="), ascii("+"), ascii("-"), ascii("*"), ascii("/"), ascii("%"), ascii("<"), ascii(">"), ascii("&"),
             ascii("|"), ascii("^"), ascii("!"), ascii("~"), ascii("?"), ascii("@"):
            true
        default:
            false
        }
    }

    static func isHighSurrogate(_ unit: UInt16) -> Bool { unit >= 0xD800 && unit <= 0xDBFF }
    static func isLowSurrogate(_ unit: UInt16) -> Bool { unit >= 0xDC00 && unit <= 0xDFFF }
}

/// One UTF-16 unit of an ASCII character.
private func ascii(_ character: Unicode.Scalar) -> UInt16 {
    UInt16(character.value)
}
