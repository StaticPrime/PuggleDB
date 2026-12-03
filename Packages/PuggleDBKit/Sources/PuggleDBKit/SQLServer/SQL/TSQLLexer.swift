import Foundation

// MARK: Tokens

/// One token of T-SQL text: what it is and where it is.
struct TSQLToken: Hashable, Sendable {
    /// What a token is, before the words are told apart (that’s the classifier’s and the parser’s job).
    enum Kind: Hashable, Sendable {
        /// A bare word: a keyword, a function’s or a type’s name, or a name (`SELECT`, `orders`, `#recent`, `##shared`,
        /// `$action`, `prénom`).
        case word
        /// `[Order Lines]`, a `]` written `]]`.
        case bracketed
        /// `"Order Lines"`, a `"` written `""`.
        case quoted
        /// `'text'`, a quote written `''`.
        case string
        /// `N'text'`.
        case nationalString
        /// `42`, `3.5`, `.5`, `5.`, `1.2E-3`, and money: `$12.50`, `€3`.
        case number
        /// `0x1F2E`, and `0x` alone, which is no bytes.
        case binary
        /// `@total`.
        case variable
        /// `@@ROWCOUNT`.
        case globalVariable
        /// `= < > <= >= <> != !< !> + - * / % & | ^ ~ ! += -= *= /= %= &= |= ^= || ||= ::`.
        case `operator`
        /// `( ) , ; . :` and the braces of ODBC escapes.
        case punctuation
        /// `--` to the end of the line, and `/* … */`, which nests.
        case comment
        /// A script variable: `$(name)`.
        case scriptVariable
        /// A line for PuggleDB rather than the server: `GO [count]`, a script command (`:setvar …`, `:r …`), `!! …`.
        case directive
        /// A character T-SQL has no use for here: a lone `$` or `@`, a backslash.
        case unknown
    }

    /// What a directive line asks for.
    enum Directive: Hashable, Sendable {
        /// `GO`, with the range of its count (digits, or a `$(name)` that stands for them) when it has one.
        case go(count: NSRange?)
        /// A script command: its name in lower case (`setvar`, `r`, `on`, `connect`…) and the range of what follows it on
        /// the line, without a comment at its end.
        case command(name: String, arguments: NSRange)
        /// `!! …`, a shell command.
        case shell
    }

    var kind: Kind
    /// UTF-16 range in the text.
    var range: NSRange
    /// A string, quoted name, bracketed name or block comment whose closing mark is missing: it runs to the end.
    var isUnterminated = false
    /// For a `.directive`, what it asks for.
    var directive: Directive?

    /// Where the token ends: one past its last UTF-16 unit.
    var end: Int { NSMaxRange(range) }

    /// A `GO` line’s token.
    var isGo: Bool {
        if case .go? = directive { return true }
        return false
    }
}

// MARK: Source

/// A text and its tokens, with the helpers everything that reads T-SQL shares.
struct TSQLSource: Sendable {
    /// The text as UTF-16, so ranges are `NSRange`s directly.
    let units: [UInt16]
    /// Every token, comments and directives included; white space isn’t one.
    let tokens: [TSQLToken]

    /// Lexes `text`. With `clientCommands`, `GO` lines and script command lines are directives (a script); without, they’re
    /// T-SQL like everything else (a batch on its way to the server). `startsAtLineStart` says whether the text’s first
    /// character starts a line, which matters for a selection taken from the middle of one.
    init(_ text: String, clientCommands: Bool = true, startsAtLineStart: Bool = true) {
        self.init(units: Array(text.utf16), clientCommands: clientCommands, startsAtLineStart: startsAtLineStart)
    }

    /// Lexes UTF-16 text; see `init(_:clientCommands:startsAtLineStart:)`.
    init(units: [UInt16], clientCommands: Bool = true, startsAtLineStart: Bool = true) {
        self.units = units
        var lexer = TSQLLexer(units, clientCommands: clientCommands, startsAtLineStart: startsAtLineStart)
        tokens = lexer.run()
    }

    /// The text of a UTF-16 range, as written.
    func text(_ range: NSRange) -> String {
        let lower = min(max(range.location, 0), units.count)
        let upper = min(max(NSMaxRange(range), lower), units.count)
        return String(decoding: units[lower..<upper], as: UTF16.self)
    }

    /// The text of a token, as written.
    func text(of token: TSQLToken) -> String { text(token.range) }

    /// A bare word with its ASCII letters in lower case, as keywords are compared; nil for any other token.
    func word(_ token: TSQLToken) -> String? {
        token.kind == .word ? TSQLSource.folded(units[token.range.location..<token.end]) : nil
    }

    /// Whether the token is the bare word `word` (given in lower case), in any case.
    func isWord(_ token: TSQLToken?, _ word: String) -> Bool {
        guard let token, token.kind == .word, token.range.length == word.utf16.count else { return false }
        var index = token.range.location
        for unit in word.utf16 {
            if TSQLSource.lowered(units[index]) != unit { return false }
            index += 1
        }
        return true
    }

    /// Whether the token is punctuation or an operator written exactly `mark`.
    func isMark(_ token: TSQLToken?, _ mark: String) -> Bool {
        guard let token, token.kind == .punctuation || token.kind == .operator, token.range.length == mark.utf16.count else { return false }
        return zip(units[token.range.location..<token.end], mark.utf16).allSatisfy { $0 == $1 }
    }

    /// The name a word, bracketed name or quoted name stands for, as written but without its quotes (`]]` and `""` made
    /// one); nil for any other token.
    func name(_ token: TSQLToken) -> String? {
        switch token.kind {
        case .word:
            return text(of: token)
        case .bracketed, .quoted:
            return contents(of: token, opening: 1, close: token.kind == .bracketed ? "]" : "\"")
        default:
            return nil
        }
    }

    /// The value of a string token: without its quotes (and `N`), a doubled quote made one; nil for any other token.
    func stringValue(_ token: TSQLToken) -> String? {
        guard token.kind == .string || token.kind == .nationalString else { return nil }
        return contents(of: token, opening: token.kind == .nationalString ? 2 : 1, close: "'")
    }

    /// What a token’s text stands for: without its first `opening` scalars and, when it’s closed, its last one, each
    /// doubled `close` made one. Scalar by scalar, as the server reads it: a combining mark would join the first or the
    /// last scalar to the character beside it, and hide a doubled one.
    private func contents(of token: TSQLToken, opening: Int, close: Unicode.Scalar) -> String {
        let written = text(of: token).unicodeScalars.dropFirst(opening)
        return ScalarText.undoubling(close, in: String(token.isUnterminated ? written : written.dropLast()))
    }

    /// ASCII letters in lower case, as T-SQL compares keywords.
    static func folded(_ units: ArraySlice<UInt16>) -> String {
        String(decoding: units.map(lowered), as: UTF16.self)
    }

    /// An ASCII capital in lower case; anything else as it is.
    static func lowered(_ unit: UInt16) -> UInt16 {
        (0x41...0x5A).contains(unit) ? unit + 0x20 : unit
    }
}

// MARK: Lexer

/// T-SQL’s lexer, over UTF-16 code units so ranges are `NSRange`s directly. It never fails: text that isn’t T-SQL still
/// gets tokens, and an unfinished string, name or comment runs to the end.
///
/// It follows SQL Server’s rules: `'…'` and `N'…'` strings, `[…]` and `"…"` names, `--` comments and `/* … */` comments
/// that nest (quotes inside them mean nothing), `0x` binary, money (`$12.50`), `@variables` and `@@globals`, names that
/// may start with `#` (temporary tables) and hold `@ # $ _`.
///
/// In a script it also reads the lines meant for PuggleDB, which must start their line (after spaces and tabs only, never
/// after a comment): `GO` and its count, script commands (`:setvar`, `:r`, `:on error`…) and `!!` shell commands; and
/// `$(name)` script variables anywhere.
struct TSQLLexer {
    private let units: [UInt16]
    private let clientCommands: Bool
    private var index = 0
    private var atLineStart: Bool
    private var tokens: [TSQLToken] = []

    /// A lexer for `units`; see `TSQLSource.init(units:clientCommands:startsAtLineStart:)`.
    init(_ units: [UInt16], clientCommands: Bool, startsAtLineStart: Bool) {
        self.units = units
        self.clientCommands = clientCommands
        atLineStart = startsAtLineStart
        tokens.reserveCapacity(units.count / 4)
    }

    /// Every token, in order.
    mutating func run() -> [TSQLToken] {
        while index < units.count {
            let unit = units[index]
            if unit == 0x0A || unit == 0x0D {
                index += 1
                if unit == 0x0D, index < units.count, units[index] == 0x0A { index += 1 }
                atLineStart = true
                continue
            }
            if Self.isSpace(unit) {
                index += 1
                continue
            }
            if atLineStart, clientCommands, lexClientLine() {
                atLineStart = false
                continue
            }
            atLineStart = false
            lexToken()
        }
        return tokens
    }

    // MARK: Lines for PuggleDB

    /// A `GO` line, a script command or a `!!` line at `index`, the first thing on its line; false (nothing read) when
    /// it’s none of them.
    private mutating func lexClientLine() -> Bool {
        let start = index
        let unit = units[index]
        if unit == ascii("g") || unit == ascii("G"), let second = peek(1), second == ascii("o") || second == ascii("O"), Self.endsGoWord(peek(2)) {
            index += 2
            var count: NSRange?
            var position = index
            while position < units.count, units[position] == 0x20 || units[position] == 0x09 { position += 1 }
            if position < units.count, Self.isDigit(units[position]) {
                var end = position
                while end < units.count, Self.isDigit(units[end]) { end += 1 }
                count = NSRange(location: position, length: end - position)
                index = end
            } else if position + 1 < units.count, units[position] == ascii("$"), units[position + 1] == ascii("("),
                      let close = scriptVariableEnd(at: position) {
                count = NSRange(location: position, length: close - position)
                index = close
            }
            tokens.append(TSQLToken(kind: .directive, range: NSRange(location: start, length: index - start), directive: .go(count: count)))
            return true
        }
        if unit == ascii(":"), let next = peek(1), Self.isASCIILetter(next) {
            index += 1
            while index < units.count, Self.isASCIILetter(units[index]) { index += 1 }
            let name = TSQLSource.folded(units[(start + 1)..<index])
            // The arguments run to the end of the line, or to a `--` comment outside double quotes.
            var position = index
            var inQuotes = false
            var commentStart: Int?
            while position < units.count, units[position] != 0x0A, units[position] != 0x0D {
                if units[position] == ascii("\"") {
                    inQuotes.toggle()
                } else if !inQuotes, units[position] == ascii("-"), position + 1 < units.count, units[position + 1] == ascii("-") {
                    commentStart = position
                    break
                }
                position += 1
            }
            var argumentsEnd = commentStart ?? position
            while argumentsEnd > index, Self.isSpace(units[argumentsEnd - 1]) { argumentsEnd -= 1 }
            var argumentsStart = index
            while argumentsStart < argumentsEnd, Self.isSpace(units[argumentsStart]) { argumentsStart += 1 }
            let arguments = NSRange(location: argumentsStart, length: argumentsEnd - argumentsStart)
            tokens.append(TSQLToken(kind: .directive, range: NSRange(location: start, length: argumentsEnd - start),
                                    directive: .command(name: name, arguments: arguments)))
            index = argumentsEnd
            if let commentStart {
                index = commentStart
                lineComment()
            }
            return true
        }
        if unit == ascii("!"), peek(1) == ascii("!") {
            while index < units.count, units[index] != 0x0A, units[index] != 0x0D { index += 1 }
            var end = index
            while end > start + 2, Self.isSpace(units[end - 1]) { end -= 1 }
            tokens.append(TSQLToken(kind: .directive, range: NSRange(location: start, length: end - start), directive: .shell))
            return true
        }
        return false
    }

    /// Whether what follows `GO` lets it be the batch separator: the end, white space, or a character that can’t
    /// continue a word (`$ / - ' " ( [ ! ;`, which make the line wrong rather than a longer word).
    private static func endsGoWord(_ unit: UInt16?) -> Bool {
        guard let unit else { return true }
        if unit == 0x0A || unit == 0x0D || isSpace(unit) { return true }
        return [ascii("$"), ascii("/"), ascii("-"), ascii("'"), ascii("\""), ascii("("), ascii("["), ascii("!"), ascii(";")].contains(unit)
    }

    // MARK: Tokens

    private mutating func lexToken() {
        let start = index
        let unit = units[index]
        switch unit {
        case ascii("-") where peek(1) == ascii("-"):
            lineComment()
        case ascii("/") where peek(1) == ascii("*"):
            blockComment()
        case ascii("'"):
            quoted(from: start, close: ascii("'"), kind: .string)
        case ascii("n") where peek(1) == ascii("'"), ascii("N") where peek(1) == ascii("'"):
            index += 1
            quoted(from: start, close: ascii("'"), kind: .nationalString)
        case ascii("\""):
            quoted(from: start, close: ascii("\""), kind: .quoted)
        case ascii("["):
            quoted(from: start, close: ascii("]"), kind: .bracketed)
        case ascii("0") where peek(1) == ascii("x") || peek(1) == ascii("X"):
            index += 2
            while index < units.count, Self.isHexDigit(units[index]) { index += 1 }
            emit(.binary, from: start)
        case ascii("0")...ascii("9"):
            number(from: start)
        case ascii("."):
            if let next = peek(1), Self.isDigit(next) {
                number(from: start)
            } else {
                index += 1
                emit(.punctuation, from: start)
            }
        case ascii("$"):
            dollar()
        case ascii("@"):
            if peek(1) == ascii("@"), let third = peek(2), Self.isIdentifierCharacter(third) {
                index += 2
                identifierCharacters()
                emit(.globalVariable, from: start)
            } else if let next = peek(1), Self.isIdentifierCharacter(next) {
                index += 1
                identifierCharacters()
                emit(.variable, from: start)
            } else {
                index += 1
                emit(.unknown, from: start)
            }
        case ascii("#"):
            index += 1
            identifierCharacters()
            emit(.word, from: start)
        case ascii("("), ascii(")"), ascii(","), ascii(";"), ascii("{"), ascii("}"):
            index += 1
            emit(.punctuation, from: start)
        case ascii(":"):
            index += peek(1) == ascii(":") ? 2 : 1
            emit(index - start == 2 ? .operator : .punctuation, from: start)
        default:
            if Self.isCurrencySymbol(unit), let next = peek(1), Self.isDigit(next) {
                index += 1
                number(from: start)
            } else if Self.isIdentifierStart(unit) {
                index += 1
                identifierCharacters()
                emit(.word, from: start)
            } else if Self.isOperatorCharacter(unit) {
                operatorToken()
            } else {
                index += 1
                emit(.unknown, from: start)
            }
        }
    }

    private mutating func lineComment() {
        let start = index
        while index < units.count, units[index] != 0x0A, units[index] != 0x0D { index += 1 }
        emit(.comment, from: start)
    }

    /// `/* … */`, where each `/*` inside needs a `*/` of its own.
    private mutating func blockComment() {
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

    /// A string or a name from its opening mark at `index` (after an `N`, which starts at `start`) to the `close` that
    /// ends it, a doubled `close` standing for one.
    private mutating func quoted(from start: Int, close: UInt16, kind: TSQLToken.Kind) {
        index += 1
        while index < units.count {
            if units[index] == close {
                if peek(1) == close {
                    index += 2
                    continue
                }
                index += 1
                emit(kind, from: start)
                return
            }
            index += 1
        }
        emit(kind, from: start, unterminated: true)
    }

    /// Digits, an optional point and digits, and an optional exponent: `42`, `5.`, `.5`, `1.5E-3`. A currency symbol or
    /// a `$` before them, already read from `start`, makes money.
    private mutating func number(from start: Int) {
        while index < units.count, Self.isDigit(units[index]) { index += 1 }
        if index < units.count, units[index] == ascii("."), peek(1) != ascii(".") {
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
        emit(.number, from: start)
    }

    /// `$(name)`, money (`$12.50`), a pseudo-column (`$action`, `$identity`, `$node_id`), or a lone `$`.
    private mutating func dollar() {
        let start = index
        if peek(1) == ascii("("), let end = scriptVariableEnd(at: index) {
            index = end
            emit(.scriptVariable, from: start)
        } else if let next = peek(1), Self.isDigit(next) || (next == ascii(".") && peek(2).map(Self.isDigit) == true) {
            index += 1
            number(from: start)
        } else if let next = peek(1), Self.isIdentifierStart(next) {
            index += 1
            identifierCharacters()
            emit(.word, from: start)
        } else {
            index += 1
            emit(.unknown, from: start)
        }
    }

    /// Where a well-formed `$(name)` starting at `position` ends (one past its `)`), or nil when it isn’t one.
    private func scriptVariableEnd(at position: Int) -> Int? {
        var end = position + 2
        guard end < units.count, Self.isScriptVariableNameStart(units[end]) else { return nil }
        end += 1
        while end < units.count, Self.isScriptVariableNameCharacter(units[end]) { end += 1 }
        guard end < units.count, units[end] == ascii(")") else { return nil }
        return end + 1
    }

    private mutating func identifierCharacters() {
        while index < units.count, Self.isIdentifierCharacter(units[index]) { index += 1 }
    }

    /// The longest operator T-SQL has at `index`: two- and three-character ones first, then one character.
    private mutating func operatorToken() {
        let start = index
        let unit = units[index]
        let next = peek(1)
        if unit == ascii("|"), next == ascii("|") {
            index += peek(2) == ascii("=") ? 3 : 2
        } else if let next, Self.pairs.contains([unit, next]) {
            index += 2
        } else {
            index += 1
        }
        emit(.operator, from: start)
    }

    /// The two-character operators.
    private static let pairs: Set<[UInt16]> = Set(["<=", ">=", "<>", "!=", "!<", "!>", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^="].map { Array($0.utf16) })

    // MARK: Characters

    private func peek(_ offset: Int) -> UInt16? {
        let position = index + offset
        return position < units.count ? units[position] : nil
    }

    private mutating func emit(_ kind: TSQLToken.Kind, from start: Int, unterminated: Bool = false) {
        tokens.append(TSQLToken(kind: kind, range: NSRange(location: start, length: index - start), isUnterminated: unterminated))
    }

    /// White space within a line: space, tab, vertical tab, form feed, no-break space and the byte-order mark.
    static func isSpace(_ unit: UInt16) -> Bool {
        unit == 0x20 || unit == 0x09 || unit == 0x0B || unit == 0x0C || unit == 0xA0 || unit == 0xFEFF || unit == 0x2028 || unit == 0x2029 || unit == 0x85
            || unit == 0x3000 || (0x2000...0x200A).contains(unit)
    }

    static func isDigit(_ unit: UInt16) -> Bool { (0x30...0x39).contains(unit) }

    static func isHexDigit(_ unit: UInt16) -> Bool {
        isDigit(unit) || (0x61...0x66).contains(unit) || (0x41...0x46).contains(unit)
    }

    static func isASCIILetter(_ unit: UInt16) -> Bool {
        (0x61...0x7A).contains(unit) || (0x41...0x5A).contains(unit)
    }

    /// What a word may start with: a letter, `_`, or anything outside ASCII that isn’t white space (T-SQL takes Unicode
    /// letters for letters).
    static func isIdentifierStart(_ unit: UInt16) -> Bool {
        isASCIILetter(unit) || unit == 0x5F || (unit >= 0x80 && !isSpace(unit) && !isCurrencySymbol(unit))
    }

    /// What a word may go on with: those, digits, and `@ # $`.
    static func isIdentifierCharacter(_ unit: UInt16) -> Bool {
        isIdentifierStart(unit) || isDigit(unit) || unit == 0x40 || unit == 0x23 || unit == 0x24 || (unit >= 0x80 && isCurrencySymbol(unit))
    }

    /// What a script variable’s name may start with: a letter or `_`.
    static func isScriptVariableNameStart(_ unit: UInt16) -> Bool {
        isASCIILetter(unit) || unit == 0x5F || (unit >= 0x80 && !isSpace(unit))
    }

    /// What a script variable’s name may go on with: those, digits and `-`.
    static func isScriptVariableNameCharacter(_ unit: UInt16) -> Bool {
        isScriptVariableNameStart(unit) || isDigit(unit) || unit == 0x2D
    }

    /// The currency symbols money may start with, besides `$`: ¢ £ ¤ ¥ and the currency block (€, ₹…).
    static func isCurrencySymbol(_ unit: UInt16) -> Bool {
        (0xA2...0xA5).contains(unit) || (0x20A0...0x20CF).contains(unit)
    }

    static func isOperatorCharacter(_ unit: UInt16) -> Bool {
        switch unit {
        case ascii("="), ascii("<"), ascii(">"), ascii("!"), ascii("+"), ascii("-"), ascii("*"), ascii("/"), ascii("%"), ascii("&"), ascii("|"),
             ascii("^"), ascii("~"):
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
