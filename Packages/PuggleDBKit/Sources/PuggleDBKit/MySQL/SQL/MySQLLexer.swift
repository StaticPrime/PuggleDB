import Foundation

// MARK: Modes

/// What the session’s `sql_mode` changes in how MySQL reads text: whether a backslash in a string escapes the character
/// after it (`NO_BACKSLASH_ESCAPES` turns that off), and whether `"…"` quotes a name (`ANSI_QUOTES`, also part of
/// `ANSI`) rather than a string.
struct MySQLSyntaxMode: Hashable, Sendable {
    /// A backslash in a string escapes the next character (`\'`, `\\`, `\n`): MySQL’s default.
    var backslashEscapes: Bool
    /// `"…"` quotes a name, as `` `…` `` does; otherwise it quotes a string.
    var ansiQuotes: Bool

    /// The mode with these settings; the default is MySQL’s own.
    init(backslashEscapes: Bool = true, ansiQuotes: Bool = false) {
        self.backslashEscapes = backslashEscapes
        self.ansiQuotes = ansiQuotes
    }

    /// The mode an `sql_mode` value describes ("ANSI_QUOTES,NO_BACKSLASH_ESCAPES"), its names in any case; empty text is
    /// MySQL’s default.
    init(sqlMode: String) {
        let modes = Set(sqlMode.uppercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        self.init(backslashEscapes: !modes.contains("NO_BACKSLASH_ESCAPES"), ansiQuotes: modes.contains("ANSI_QUOTES") || modes.contains("ANSI"))
    }
}

// MARK: Tokens

/// One token of MySQL text: what it is and where it is.
struct MySQLToken: Hashable, Sendable {
    /// What a token is, before words are told apart (that’s the classifier’s and the parsers’ job).
    enum Kind: Hashable, Sendable {
        /// A bare word: a keyword, a function’s or a type’s name, or a name (`SELECT`, `orders`, `$total`, `prénom`,
        /// `2024_sales`).
        case word
        /// `` `Order Lines` `` (a backtick doubled inside), or `"Order Lines"` under `ANSI_QUOTES`.
        case quotedName
        /// `'text'`, or `"text"` without `ANSI_QUOTES`: a quote doubled inside, and backslash escapes unless
        /// `NO_BACKSLASH_ESCAPES`.
        case string
        /// `N'text'`.
        case nationalString
        /// A character set’s introducer before a literal: `_utf8mb4` in `_utf8mb4'text'`, `_binary` in `_binary 0x00`.
        case introducer
        /// `X'1F'` and `0x1F`.
        case hexLiteral
        /// `b'101'` and `0b101`.
        case bitLiteral
        /// `42`, `3.5`, `.5`, `1e-3`.
        case number
        /// `@total`, `@'my var'`, `` @`my var` ``.
        case userVariable
        /// `@@sql_mode`, `@@global.max_connections`, `@@session.time_zone`.
        case systemVariable
        /// `?`, a parameter by position.
        case placeholder
        /// `:name`, a parameter by name.
        case namedParameter
        /// `= <=> <> != < <= > >= << >> + - * / % ^ & | ~ ! && || := -> ->>`.
        case `operator`
        /// `( ) , ; . { }`, and the `@` between an account’s user and host (`'jane'@'%'`).
        case punctuation
        /// `# …` and `-- …` to the end of the line, and `/* … */`.
        case comment
        /// `/*!` or `/*!80023`, which starts a comment whose text the server runs (when it’s at least that version).
        case conditionalStart
        /// `/*+`, which starts an optimizer hint after SELECT, INSERT, REPLACE, UPDATE or DELETE.
        case hintStart
        /// The `*/` that ends a conditional comment or a hint.
        case commentEnd
        /// The statement delimiter a `DELIMITER` command set, where it ends a statement: `//`, `$$`, `;;`.
        case delimiter
        /// A command for PuggleDB rather than the server: a `DELIMITER //` line, `\G` and `\g`, and the client commands
        /// PuggleDB doesn’t run (`source`, `\.`, `system`, `\!`…).
        case directive
        /// A character MySQL has no use for here: a lone `@`, a stray backslash, `[`.
        case unknown
    }

    var kind: Kind
    /// UTF-16 range in the text.
    var range: NSRange
    /// A string, name or comment whose closing mark is missing: it runs to the end.
    var isUnterminated = false
    /// Inside an optimizer hint: its words are the hint’s, not SQL’s.
    var isInHint = false

    /// Where the token ends: one past its last UTF-16 unit.
    var end: Int { NSMaxRange(range) }
}

// MARK: Source

/// A text and its tokens, with the helpers everything that reads MySQL shares.
struct MySQLSource: Sendable {
    /// The text as UTF-16, so ranges are `NSRange`s directly.
    let units: [UInt16]
    /// Every token, comments, markers and directives included; white space isn’t one.
    let tokens: [MySQLToken]
    /// How the text’s strings and double quotes read.
    let mode: MySQLSyntaxMode

    /// The text of a UTF-16 range, as written.
    func text(_ range: NSRange) -> String {
        let lower = min(max(range.location, 0), units.count)
        let upper = min(max(NSMaxRange(range), lower), units.count)
        return String(decoding: units[lower..<upper], as: UTF16.self)
    }

    /// The text of a token, as written.
    func text(of token: MySQLToken) -> String { text(token.range) }

    /// A bare word with its ASCII letters in lower case, as keywords are compared; nil for any other token.
    func word(_ token: MySQLToken) -> String? {
        token.kind == .word ? MySQLLexer.folded(units[token.range.location..<token.end]) : nil
    }

    /// Whether the token is the bare word `word` (given in lower case), in any case.
    func isWord(_ token: MySQLToken?, _ word: String) -> Bool {
        guard let token, token.kind == .word, token.range.length == word.utf16.count else { return false }
        var index = token.range.location
        for unit in word.utf16 {
            if MySQLLexer.lowered(units[index]) != unit { return false }
            index += 1
        }
        return true
    }

    /// Whether the token is punctuation or an operator written exactly `mark`.
    func isMark(_ token: MySQLToken?, _ mark: String) -> Bool {
        guard let token, token.kind == .punctuation || token.kind == .operator, token.range.length == mark.utf16.count else { return false }
        return zip(units[token.range.location..<token.end], mark.utf16).allSatisfy { $0 == $1 }
    }

    /// The name a word or a quoted name stands for: as written, without its quotes and with a doubled quote made one;
    /// nil for any other token.
    func name(_ token: MySQLToken) -> String? {
        switch token.kind {
        case .word:
            return text(of: token)
        case .quotedName:
            var text = self.text(of: token)
            guard let close = text.first else { return nil }
            text.removeFirst()
            if !token.isUnterminated, text.last == close { text.removeLast() }
            return text.replacingOccurrences(of: String([close, close]), with: String(close))
        default:
            return nil
        }
    }

    /// The value of a string token: without its quotes (and `N`), a doubled quote made one and, unless
    /// `NO_BACKSLASH_ESCAPES`, backslash escapes read; nil for any other token.
    func stringValue(_ token: MySQLToken) -> String? {
        guard token.kind == .string || token.kind == .nationalString else { return nil }
        var units = Array(self.units[token.range.location..<token.end])
        if token.kind == .nationalString { units.removeFirst() }
        guard let quote = units.first else { return nil }
        units.removeFirst()
        if !token.isUnterminated, units.last == quote { units.removeLast() }
        var value: [UInt16] = []
        value.reserveCapacity(units.count)
        var index = 0
        while index < units.count {
            let unit = units[index]
            if unit == quote, index + 1 < units.count, units[index + 1] == quote {
                value.append(quote)
                index += 2
            } else if unit == 0x5C, mode.backslashEscapes, index + 1 < units.count {
                value.append(Self.escaped(units[index + 1]))
                index += 2
            } else {
                value.append(unit)
                index += 1
            }
        }
        return String(decoding: value, as: UTF16.self)
    }

    /// The character a backslash escape stands for: `\n` a line feed, `\t` a tab, `\0` a NUL, `\Z` Control-Z, and any
    /// other character itself (`\'`, `\\`; `\%` and `\_` keep their backslash only inside LIKE, which is the server’s).
    private static func escaped(_ unit: UInt16) -> UInt16 {
        switch unit {
        case 0x30: 0x00
        case 0x62: 0x08
        case 0x6E: 0x0A
        case 0x72: 0x0D
        case 0x74: 0x09
        case 0x5A: 0x1A
        default: unit
        }
    }
}

// MARK: Lexer

/// MySQL’s lexer, over UTF-16 code units so ranges are `NSRange`s directly. It never fails: text that isn’t MySQL
/// still gets tokens, and an unfinished string, name or comment runs to the end.
///
/// It follows MySQL’s rules:
/// - `'…'` strings (and `"…"` ones unless `ANSI_QUOTES`), a quote doubled inside, and backslash escapes unless
///   `NO_BACKSLASH_ESCAPES`; `N'…'`, `X'…'` and `b'…'` literals, and character set introducers (`_utf8mb4'…'`);
/// - `` `…` `` names (and `"…"` under `ANSI_QUOTES`), the quote doubled inside;
/// - `#` and `-- ` comments (the dashes followed by white space or a control character), and `/* … */`, which doesn’t
///   nest; `/*!` and `/*!80023` comments, whose text is code; `/*+ … */` optimizer hints after SELECT, INSERT, REPLACE,
///   UPDATE and DELETE;
/// - numbers, `0x…` and `0b…` (lower case only: `0X1F` is a name), and names that start with digits (`2024_sales`);
/// - `@variables` (also `@'…'`, `@"…"` and `` @`…` ``), `@@system_variables` with their scope, `?` and `:name`
///   parameters, and the `@` of an account written `'jane'@'%'`.
///
/// It also finds what a client handles rather than the server: the delimiter a `DELIMITER` command set (which may end a
/// word: `END$$`), `\G`, `\g` and the other backslash commands, and, when the splitter asks at the start of a
/// statement, a `DELIMITER` line and the client commands PuggleDB doesn’t run.
struct MySQLLexer {
    /// The text.
    let units: [UInt16]
    /// How strings and double quotes read.
    let mode: MySQLSyntaxMode
    /// Where lexing goes on from.
    private(set) var index = 0
    /// The statement delimiter in effect, as UTF-16; empty while it’s `;`, which is punctuation like any other.
    private(set) var delimiter: [UInt16] = []
    /// Inside `/*! … */`, whose text is code.
    private(set) var inConditional = false
    /// Inside `/*+ … */`.
    private(set) var inHint = false
    /// The last token that wasn’t a comment, for what depends on it: a hint follows SELECT, `@` an account’s user, `.5`
    /// a name.
    private var previous: MySQLToken?
    /// The last such token’s word, in lower case.
    private var previousWord: String?
    /// Whether to look for `DELIMITER` and the client’s named commands where a statement starts (in a script), or not (in a
    /// fragment of a statement, such as a filter).
    let clientCommands: Bool

    /// A lexer for `units`, starting with `delimiter` in effect.
    init(_ units: [UInt16], mode: MySQLSyntaxMode, delimiter: String = ";", clientCommands: Bool = true) {
        self.units = units
        self.mode = mode
        self.clientCommands = clientCommands
        setDelimiter(delimiter)
    }

    /// The statement delimiter in effect, as written: `;` unless a `DELIMITER` command changed it.
    var delimiterText: String { delimiter.isEmpty ? ";" : String(decoding: delimiter, as: UTF16.self) }

    /// Makes `text` the statement delimiter (`;`, or anything else a `DELIMITER` command sets).
    mutating func setDelimiter(_ text: String) {
        delimiter = text == ";" ? [] : Array(text.utf16)
    }

    /// Whether lexing reached the end.
    var isAtEnd: Bool { index >= units.count }

    // MARK: White space and lines

    /// Moves past white space and line breaks.
    mutating func skipSpace() {
        while index < units.count, Self.isSpace(units[index]) || Self.isLineBreak(units[index]) { index += 1 }
    }

    /// Whether only spaces and tabs come before `index` on its line.
    var isFirstOnLine: Bool {
        var position = index - 1
        while position >= 0 {
            let unit = units[position]
            if Self.isLineBreak(unit) { return true }
            guard Self.isSpace(unit) else { return false }
            position -= 1
        }
        return true
    }

    /// Where the line holding `position` ends (at its line break, or the text’s end).
    func lineEnd(from position: Int) -> Int {
        var end = position
        while end < units.count, !Self.isLineBreak(units[end]) { end += 1 }
        return end
    }

    // MARK: Client commands

    /// The client command a line holds at `index`, the start of a statement: `DELIMITER x` (anywhere a statement may
    /// start), or, first on its line, one of the commands PuggleDB doesn’t run: `source file` and `system command` (with
    /// an argument that doesn’t read as SQL), `connect`, and `quit` or `exit` alone on their line. Returns its directive
    /// token, the command’s name in lower case and its argument (for DELIMITER, the new delimiter, or nil when it’s
    /// missing), and moves past it; nil (nothing read) when there’s no command here, or when the lexer doesn’t look for
    /// client commands. What follows a command on its line is the command’s, except a comment.
    ///
    /// A word that only looks like a command stays SQL: `delimiter = ','` and `source IS NULL` aren’t commands, since a
    /// delimiter never starts with `=`, `(`, `,` or `.` and no argument is a reserved word.
    mutating func clientCommandLine() -> (token: MySQLToken, name: String, argument: String?)? {
        guard clientCommands, index < units.count, Self.isASCIILetter(units[index]) else { return nil }
        let start = index
        var end = index
        while end < units.count, Self.isIdentifierCharacter(units[end]) { end += 1 }
        let name = Self.folded(units[start..<end])
        guard name == "delimiter" || Self.unrunCommands.contains(name) else { return nil }
        // A command’s name is followed by white space, the end of the line or the text, or (but DELIMITER) a semicolon.
        guard end == units.count || Self.isSpace(units[end]) || Self.isLineBreak(units[end]) || (name != "delimiter" && units[end] == 0x3B) else { return nil }
        var position = end
        while position < units.count, Self.isSpace(units[position]) { position += 1 }
        let argument = argumentWord(from: position)
        if name == "delimiter" {
            if let argument, let first = argument.text.unicodeScalars.first,
               "=(,.".unicodeScalars.contains(first) || MySQLVocabulary.reservedKeywords.contains(argument.text.lowercased()) {
                return nil
            }
            var commandEnd = argument?.end ?? end
            index = commandEnd
            // The rest of the line is the command’s, except a comment, which is lexed as one.
            var rest = commandEnd
            while rest < units.count, Self.isSpace(units[rest]) { rest += 1 }
            if rest < units.count, !Self.isLineBreak(units[rest]), !startsComment(at: rest) {
                commandEnd = lineEnd(from: rest)
                while commandEnd > rest, Self.isSpace(units[commandEnd - 1]) { commandEnd -= 1 }
                index = commandEnd
            }
            previous = nil
            previousWord = nil
            return (MySQLToken(kind: .directive, range: NSRange(location: start, length: commandEnd - start)), name, argument?.text)
        }
        guard isFirstOnLine else { return nil }
        switch name {
        case "quit", "exit":
            // Alone on its line, perhaps with a semicolon and a comment.
            var rest = end
            while rest < units.count, Self.isSpace(units[rest]) { rest += 1 }
            if rest < units.count, units[rest] == 0x3B { rest += 1 }
            while rest < units.count, Self.isSpace(units[rest]) { rest += 1 }
            guard rest == units.count || Self.isLineBreak(units[rest]) || startsComment(at: rest) else { return nil }
        case "connect":
            if let argument, !Self.isCommandArgument(argument.text) { return nil }
        default:
            guard let argument, Self.isCommandArgument(argument.text) else { return nil }
        }
        var commandEnd = lineEnd(from: end)
        while commandEnd > end, Self.isSpace(units[commandEnd - 1]) { commandEnd -= 1 }
        index = commandEnd
        previous = nil
        previousWord = nil
        return (MySQLToken(kind: .directive, range: NSRange(location: start, length: commandEnd - start)), name, nil)
    }

    /// The client commands PuggleDB recognizes by name, first on their line at the start of a statement, and doesn’t run.
    static let unrunCommands: Set<String> = ["source", "system", "connect", "quit", "exit"]

    /// Whether a word can be a client command’s argument (a file’s path, a command, a database): it doesn’t start with an
    /// operator or punctuation other than a path’s `/`, `.`, `~` or `-`, isn’t one of those alone, and isn’t a reserved
    /// word, as the rest of an expression would.
    private static func isCommandArgument(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first, !"=<>!(),;:+*%&|^@?".unicodeScalars.contains(first) else { return false }
        if text.unicodeScalars.count == 1, "/.~-".unicodeScalars.contains(first) { return false }
        return !MySQLVocabulary.reservedKeywords.contains(text.lowercased())
    }

    /// A client command’s argument from `position`: a quoted text up to its closing quote (without the quotes), or the
    /// characters up to white space or the line’s end; nil when there’s none there.
    private func argumentWord(from position: Int) -> (text: String, end: Int)? {
        guard position < units.count, !Self.isLineBreak(units[position]) else { return nil }
        let first = units[position]
        if first == 0x27 || first == 0x22 || first == 0x60 {
            var end = position + 1
            while end < units.count, units[end] != first, !Self.isLineBreak(units[end]) { end += 1 }
            let text = String(decoding: units[(position + 1)..<end], as: UTF16.self)
            if end < units.count, units[end] == first { end += 1 }
            return text.isEmpty ? nil : (text, end)
        }
        var end = position
        while end < units.count, !Self.isSpace(units[end]), !Self.isLineBreak(units[end]) { end += 1 }
        return (String(decoding: units[position..<end], as: UTF16.self), end)
    }

    /// Whether a comment starts at `position`.
    private func startsComment(at position: Int) -> Bool {
        let unit = units[position]
        if unit == 0x23 { return true }
        if unit == 0x2D, position + 1 < units.count, units[position + 1] == 0x2D {
            return position + 2 >= units.count || Self.isSpaceOrControl(units[position + 2])
        }
        return unit == 0x2F && position + 1 < units.count && units[position + 1] == 0x2A
    }

    // MARK: Tokens

    /// The next token, or nil at the end.
    mutating func next() -> MySQLToken? {
        skipSpace()
        guard index < units.count else { return nil }
        let token = lexToken()
        if token.kind != .comment {
            previous = token
            previousWord = token.kind == .word ? Self.folded(units[token.range.location..<token.end]) : nil
        }
        return token
    }

    private mutating func lexToken() -> MySQLToken {
        let start = index
        let unit = units[index]
        if let end = delimiterEnd(at: index) {
            index = end
            return emit(.delimiter, from: start)
        }
        if inConditional || inHint, unit == ascii("*"), peek(1) == ascii("/") {
            index += 2
            let token = emit(.commentEnd, from: start)
            inConditional = false
            inHint = false
            return token
        }
        switch unit {
        case ascii("#"):
            return lineComment()
        case ascii("-") where peek(1) == ascii("-") && (peek(2).map(Self.isSpaceOrControl) ?? true):
            return lineComment()
        case ascii("/") where peek(1) == ascii("*"):
            return blockComment()
        case ascii("'"):
            return quoted(from: start, close: ascii("'"), escapes: mode.backslashEscapes, kind: .string)
        case ascii("\""):
            return mode.ansiQuotes ? quoted(from: start, close: ascii("\""), escapes: false, kind: .quotedName)
                : quoted(from: start, close: ascii("\""), escapes: mode.backslashEscapes, kind: .string)
        case ascii("`"):
            return quoted(from: start, close: ascii("`"), escapes: false, kind: .quotedName)
        case ascii("@"):
            return at()
        case ascii("?"):
            index += 1
            return emit(.placeholder, from: start)
        case ascii(":"):
            return colon()
        case ascii("\\"):
            return backslash()
        case ascii("0")...ascii("9"):
            return number()
        case ascii("."):
            if let next = peek(1), Self.isDigit(next), !touchesName(at: start) { return number() }
            index += 1
            return emit(.punctuation, from: start)
        case ascii("("), ascii(")"), ascii(","), ascii(";"), ascii("{"), ascii("}"):
            index += 1
            return emit(.punctuation, from: start)
        case ascii("x") where peek(1) == ascii("'"), ascii("X") where peek(1) == ascii("'"):
            index += 1
            return quoted(from: start, close: ascii("'"), escapes: false, kind: .hexLiteral)
        case ascii("b") where peek(1) == ascii("'"), ascii("B") where peek(1) == ascii("'"):
            index += 1
            return quoted(from: start, close: ascii("'"), escapes: false, kind: .bitLiteral)
        case ascii("n") where peek(1) == ascii("'"), ascii("N") where peek(1) == ascii("'"):
            index += 1
            return quoted(from: start, close: ascii("'"), escapes: mode.backslashEscapes, kind: .nationalString)
        default:
            if Self.isIdentifierStart(unit) {
                identifierCharacters()
                return emit(isIntroducer(from: start) ? .introducer : .word, from: start)
            }
            if Self.isOperatorCharacter(unit) { return operatorToken() }
            index += 1
            return emit(.unknown, from: start)
        }
    }

    // MARK: Comments

    private mutating func lineComment() -> MySQLToken {
        let start = index
        while index < units.count, !Self.isLineBreak(units[index]) { index += 1 }
        return emit(.comment, from: start)
    }

    /// `/* … */` (which doesn’t nest), `/*!` with its version (a conditional comment, whose text follows as code), or
    /// `/*+` after SELECT, INSERT, REPLACE, UPDATE or DELETE (an optimizer hint, whose words follow).
    private mutating func blockComment() -> MySQLToken {
        let start = index
        if peek(2) == ascii("!"), !inConditional, !inHint {
            index += 3
            var digits = 0
            while index + digits < units.count, Self.isDigit(units[index + digits]) { digits += 1 }
            // A version has five digits, or six from MySQL 10 on.
            if digits >= 5 { index += digits == 6 ? 6 : 5 }
            inConditional = true
            return emit(.conditionalStart, from: start)
        }
        if peek(2) == ascii("+"), !inHint, let word = previousWord, ["select", "insert", "replace", "update", "delete"].contains(word) {
            index += 3
            inHint = true
            return emit(.hintStart, from: start)
        }
        index += 2
        while index < units.count {
            if units[index] == ascii("*"), peek(1) == ascii("/") {
                index += 2
                return emit(.comment, from: start)
            }
            index += 1
        }
        return emit(.comment, from: start, unterminated: true)
    }

    // MARK: Strings and names

    /// A string, name or literal from `start` (its `N`, `X` or `b` included) to the `close` that ends it, a doubled
    /// `close` standing for one and, with `escapes`, a backslash escaping the character after it.
    private mutating func quoted(from start: Int, close: UInt16, escapes: Bool, kind: MySQLToken.Kind) -> MySQLToken {
        index += 1
        while index < units.count {
            let unit = units[index]
            if escapes, unit == 0x5C {
                index = min(index + 2, units.count)
                continue
            }
            if unit == close {
                if peek(1) == close {
                    index += 2
                    continue
                }
                index += 1
                return emit(kind, from: start)
            }
            index += 1
        }
        return emit(kind, from: start, unterminated: true)
    }

    /// Whether the word just read (from `start`) is a character set’s introducer: `_` and a character set’s name,
    /// followed (perhaps after spaces) by a string, `X'…'`, `b'…'`, `0x…` or `0b…`.
    private func isIntroducer(from start: Int) -> Bool {
        guard units[start] == ascii("_"), index - start > 1 else { return false }
        guard MySQLVocabulary.characterSets.contains(Self.folded(units[(start + 1)..<index])) else { return false }
        var position = index
        while position < units.count, Self.isSpace(units[position]) || Self.isLineBreak(units[position]) { position += 1 }
        guard position < units.count else { return false }
        let unit = units[position]
        if unit == ascii("'") || (unit == ascii("\"") && !mode.ansiQuotes) { return true }
        let next = position + 1 < units.count ? units[position + 1] : 0
        if [ascii("x"), ascii("X"), ascii("b"), ascii("B")].contains(unit), next == ascii("'") { return true }
        return unit == ascii("0") && (next == ascii("x") || next == ascii("b"))
    }

    // MARK: Variables and parameters

    /// `@@name` (with its scope), `@name`, `@'name'`, the `@` of an account (right after its user), or a lone `@`.
    private mutating func at() -> MySQLToken {
        let start = index
        if peek(1) == ascii("@") {
            index += 2
            if index < units.count, units[index] == ascii("`") {
                _ = quoted(from: index, close: ascii("`"), escapes: false, kind: .quotedName)
            } else {
                dottedIdentifier()
            }
            return emit(index - start > 2 ? .systemVariable : .unknown, from: start)
        }
        // `'jane'@'%'`, `` `jane`@`localhost` ``, `jane@localhost`: the account’s separator.
        if let previous, previous.end == start, [.string, .quotedName, .word].contains(previous.kind) {
            index += 1
            return emit(.punctuation, from: start)
        }
        guard let next = peek(1) else {
            index += 1
            return emit(.unknown, from: start)
        }
        if next == ascii("'") || next == ascii("\"") || next == ascii("`") {
            index += 1
            let escapes = next != ascii("`") && mode.backslashEscapes
            let inner = quoted(from: index, close: next, escapes: escapes, kind: .userVariable)
            return MySQLToken(kind: .userVariable, range: NSRange(location: start, length: index - start), isUnterminated: inner.isUnterminated, isInHint: inHint)
        }
        if Self.isIdentifierCharacter(next) {
            index += 1
            dottedIdentifier()
            return emit(.userVariable, from: start)
        }
        index += 1
        return emit(.unknown, from: start)
    }

    /// `:name` (a parameter, where the colon doesn’t follow a name), `:=`, or a lone `:` (a label’s).
    private mutating func colon() -> MySQLToken {
        let start = index
        if peek(1) == ascii("=") {
            index += 2
            return emit(.operator, from: start)
        }
        let before = start > 0 ? units[start - 1] : 0x20
        let follows = Self.isIdentifierCharacter(before) || [ascii("'"), ascii("\""), ascii("`"), ascii(")")].contains(before)
        if !follows, let next = peek(1), Self.isASCIILetter(next) || next == ascii("_") || next >= 0x80 {
            index += 1
            identifierCharacters()
            return emit(.namedParameter, from: start)
        }
        index += 1
        return emit(.punctuation, from: start)
    }

    /// `\G`, `\g` and the client’s other backslash commands (`\d //` with its delimiter), or a stray backslash.
    private mutating func backslash() -> MySQLToken {
        let start = index
        guard let next = peek(1), Self.isASCIILetter(next) || [ascii("."), ascii("!"), ascii("#"), ascii("?")].contains(next) else {
            index += 1
            return emit(.unknown, from: start)
        }
        index += 2
        if next == ascii("d") {
            var position = index
            while position < units.count, Self.isSpace(units[position]) { position += 1 }
            if let argument = argumentWord(from: position) { index = argument.end }
        }
        return emit(.directive, from: start)
    }

    /// The argument of a `\d` directive token: its new delimiter; nil when it has none.
    func backslashDelimiterArgument(of token: MySQLToken) -> String? {
        var position = token.range.location + 2
        while position < token.end, Self.isSpace(units[position]) { position += 1 }
        guard position < token.end else { return nil }
        return argumentWord(from: position)?.text
    }

    // MARK: Numbers

    /// A number, `0x…`, `0b…`, or a name that starts with digits (`2024_sales`, `1e`).
    private mutating func number() -> MySQLToken {
        let start = index
        if units[index] == ascii("0"), let marker = peek(1), marker == ascii("x") || marker == ascii("b") {
            var end = index + 2
            while end < units.count, marker == ascii("x") ? Self.isHexDigit(units[end]) : (units[end] == ascii("0") || units[end] == ascii("1")) { end += 1 }
            if end > index + 2, end == units.count || !Self.isIdentifierCharacter(units[end]) || delimiterEnd(at: end) != nil {
                index = end
                return emit(marker == ascii("x") ? .hexLiteral : .bitLiteral, from: start)
            }
        }
        // A number has a point or an exponent, or is only digits; it can’t become a name.
        var isNumber = false
        if units[index] == ascii(".") {
            index += 1
            isNumber = true
        }
        while index < units.count, Self.isDigit(units[index]) { index += 1 }
        if !isNumber, index < units.count, units[index] == ascii(".") {
            // `3.5` and `5.`, and `1.e5`; not `1.abc`.
            let after = peek(1)
            if after.map({ Self.isDigit($0) || !Self.isIdentifierCharacter($0) }) ?? true || exponentLength(at: index + 1) > 0 {
                index += 1
                isNumber = true
                while index < units.count, Self.isDigit(units[index]) { index += 1 }
            }
        }
        let exponent = exponentLength(at: index)
        if exponent > 0 {
            index += exponent
            isNumber = true
        }
        // Digits that run on into a name’s characters make a name: `2024_sales`.
        if !isNumber, index < units.count, Self.isIdentifierCharacter(units[index]), delimiterEnd(at: index) == nil {
            identifierCharacters()
            return emit(.word, from: start)
        }
        return emit(.number, from: start)
    }

    /// How long the exponent starting at `position` is (`e5`, `E-3`); 0 when there’s none.
    private func exponentLength(at position: Int) -> Int {
        guard position < units.count, units[position] == ascii("e") || units[position] == ascii("E") else { return 0 }
        var end = position + 1
        if end < units.count, units[end] == ascii("+") || units[end] == ascii("-") { end += 1 }
        guard end < units.count, Self.isDigit(units[end]) else { return 0 }
        while end < units.count, Self.isDigit(units[end]) { end += 1 }
        return end - position
    }

    /// Whether a `.` at `position` comes right after a name, so `t.5` is a name’s part rather than a number.
    private func touchesName(at position: Int) -> Bool {
        guard let previous, previous.end == position else { return false }
        return previous.kind == .word || previous.kind == .quotedName || (previous.kind == .punctuation && units[previous.range.location] == ascii(")"))
    }

    // MARK: Words and operators

    /// Moves past a name’s characters, stopping where the delimiter starts (`END$$`).
    private mutating func identifierCharacters() {
        while index < units.count, Self.isIdentifierCharacter(units[index]) {
            if index > 0, !delimiter.isEmpty, delimiterEnd(at: index) != nil { break }
            index += 1
        }
    }

    /// A name’s characters and the dots between its parts (`@a.b`, `@@global.max_connections`).
    private mutating func dottedIdentifier() {
        identifierCharacters()
        while index + 1 < units.count, units[index] == ascii("."), Self.isIdentifierCharacter(units[index + 1]) {
            index += 1
            identifierCharacters()
        }
    }

    /// The longest operator MySQL has at `index`.
    private mutating func operatorToken() -> MySQLToken {
        let start = index
        for length in [3, 2] where index + length <= units.count {
            if Self.operators[length]?.contains(Array(units[index..<(index + length)])) == true {
                index += length
                return emit(.operator, from: start)
            }
        }
        index += 1
        return emit(.operator, from: start)
    }

    /// MySQL’s operators of two and three characters.
    private static let operators: [Int: Set<[UInt16]>] = [
        3: Set(["<=>", "->>"].map { Array($0.utf16) }),
        2: Set(["<=", ">=", "<>", "!=", "<<", ">>", "&&", "||", "->"].map { Array($0.utf16) }),
    ]

    // MARK: The delimiter

    /// Where the custom delimiter ends when it starts at `position`; nil when none is set or it isn’t there. A delimiter
    /// that starts or ends with a letter or digit must start or end a word there, so `DELIMITER GO` doesn’t end
    /// statements inside `GOOD`.
    func delimiterEnd(at position: Int) -> Int? {
        guard !delimiter.isEmpty, position + delimiter.count <= units.count else { return nil }
        for (offset, unit) in delimiter.enumerated() where units[position + offset] != unit { return nil }
        let end = position + delimiter.count
        if Self.isASCIIAlphanumeric(delimiter[0]), position > 0, Self.isIdentifierCharacter(units[position - 1]) { return nil }
        if Self.isASCIIAlphanumeric(delimiter[delimiter.count - 1]), end < units.count, Self.isIdentifierCharacter(units[end]) { return nil }
        return end
    }

    // MARK: Characters

    private func peek(_ offset: Int) -> UInt16? {
        let position = index + offset
        return position < units.count ? units[position] : nil
    }

    private func emit(_ kind: MySQLToken.Kind, from start: Int, unterminated: Bool = false) -> MySQLToken {
        MySQLToken(kind: kind, range: NSRange(location: start, length: index - start), isUnterminated: unterminated, isInHint: inHint && kind != .hintStart)
    }

    /// ASCII letters in lower case, as MySQL compares keywords.
    static func folded(_ units: ArraySlice<UInt16>) -> String {
        String(decoding: units.map(lowered), as: UTF16.self)
    }

    /// An ASCII capital in lower case; anything else as it is.
    static func lowered(_ unit: UInt16) -> UInt16 {
        (0x41...0x5A).contains(unit) ? unit + 0x20 : unit
    }

    /// White space within a line: space, tab, vertical tab, form feed, no-break space, the byte-order mark and the other
    /// Unicode spaces.
    static func isSpace(_ unit: UInt16) -> Bool {
        unit == 0x20 || unit == 0x09 || unit == 0x0B || unit == 0x0C || unit == 0xA0 || unit == 0xFEFF || unit == 0x2028 || unit == 0x2029 || unit == 0x85
            || unit == 0x3000 || (0x2000...0x200A).contains(unit)
    }

    static func isLineBreak(_ unit: UInt16) -> Bool { unit == 0x0A || unit == 0x0D }

    /// What may follow `--` for it to start a comment: white space or a control character.
    static func isSpaceOrControl(_ unit: UInt16) -> Bool { unit <= 0x20 || isSpace(unit) || unit == 0x7F }

    static func isDigit(_ unit: UInt16) -> Bool { (0x30...0x39).contains(unit) }

    static func isHexDigit(_ unit: UInt16) -> Bool {
        isDigit(unit) || (0x61...0x66).contains(unit) || (0x41...0x46).contains(unit)
    }

    static func isASCIILetter(_ unit: UInt16) -> Bool {
        (0x61...0x7A).contains(unit) || (0x41...0x5A).contains(unit)
    }

    static func isASCIIAlphanumeric(_ unit: UInt16) -> Bool { isASCIILetter(unit) || isDigit(unit) }

    /// What a word may start with: a letter, `_`, `$`, or anything outside ASCII that isn’t white space.
    static func isIdentifierStart(_ unit: UInt16) -> Bool {
        isASCIILetter(unit) || unit == 0x5F || unit == 0x24 || (unit >= 0x80 && !isSpace(unit))
    }

    /// What a word may go on with: those, and digits.
    static func isIdentifierCharacter(_ unit: UInt16) -> Bool {
        isIdentifierStart(unit) || isDigit(unit)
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

// MARK: Lines

/// Where each line of a text starts, as the server counts lines (a line feed, a carriage return, or both together, ends
/// one), for numbering lines without walking the text each time.
struct MySQLLineTable: Sendable {
    /// The UTF-16 offset each line starts at.
    private(set) var starts: [Int] = [0]

    /// The line starts of `units`.
    init(_ units: [UInt16]) {
        var offset = 0
        var previous: UInt16 = 0
        for unit in units {
            offset += 1
            if unit == 0x0A {
                if previous == 0x0D { starts[starts.count - 1] = offset } else { starts.append(offset) }
            } else if unit == 0x0D {
                starts.append(offset)
            }
            previous = unit
        }
    }

    /// The line of an offset, from 1.
    func line(of offset: Int) -> Int {
        var low = 0
        var high = starts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= offset { low = middle } else { high = middle - 1 }
        }
        return low + 1
    }
}

/// The UTF-16 code unit of an ASCII character.
private func ascii(_ character: Unicode.Scalar) -> UInt16 {
    UInt16(character.value)
}
