import Foundation

// MARK: Scripts

/// A MySQL script read into the statements PuggleDB sends, one at a time: PuggleDB never sends several statements
/// together, so each statement is a batch of its own.
///
/// **Statements.** A statement ends at the delimiter in effect, at `\G` or `\g`, or at the script’s end. The delimiter is
/// `;` until a `DELIMITER` command changes it. A `;` also ends a statement under another delimiter, except inside a
/// stored program’s definition, which ends only at the delimiter. Nothing inside a string, a quoted name or a comment
/// ends a statement; `/*! … */` comments are code, as the server reads them.
///
/// **Stored programs.** In `CREATE PROCEDURE`, `CREATE FUNCTION`, `CREATE TRIGGER` and `CREATE EVENT` (and `ALTER EVENT …
/// DO`), the body’s compound statements (BEGIN … END, IF … END IF, CASE … END CASE, LOOP, WHILE and REPEAT) are followed
/// so a `;` inside them never ends the definition, even without a `DELIMITER` command around it.
///
/// **Client commands.** These are PuggleDB’s rather than the server’s, and are never sent:
/// - `DELIMITER x` (or `\d x`) at the start of a statement sets the delimiter to `x` (a quoted text may hold spaces) for
///   the statements after it; what follows `x` on its line is ignored, except a comment. A missing delimiter, or one
///   that holds a backslash, is a mistake.
/// - `\G` and `\g` end the statement they follow.
/// - The other backslash commands (`\.`, `\!`, `\c`, `\q`…), and `source file`, `system command`, `connect`, `quit`
///   and `exit` first on their line at the start of a statement, are refused: PuggleDB doesn’t run them.
///
/// Statements that hold only white space and comments are left out. A statement’s text never holds its delimiter.
public struct MySQLScript: Hashable, Sendable {
    /// The statements to send, in order.
    public var statements: [MySQLScriptStatement]
    /// The delimiter in effect where the script ends: `;` unless a `DELIMITER` command changed it. Start the next piece of
    /// a long script with it.
    public var delimiter: String

    /// Reads `script`, or only the part of it in `range` (a selection, or the statement ⌘↩ runs): ranges and lines stay
    /// the script’s, and the `DELIMITER` commands before `range` count. Throws for a client command PuggleDB doesn’t run,
    /// or a `DELIMITER` without a delimiter.
    public init(_ script: String, range: NSRange? = nil, options: MySQLScriptOptions = MySQLScriptOptions()) throws(MySQLScriptError) {
        let units = Array(script.utf16)
        let mode = MySQLSyntaxMode(sqlMode: options.sqlMode)
        var delimiter = options.delimiter
        var offset = 0
        var text = units
        if let range {
            let lower = min(max(range.location, 0), units.count)
            let upper = min(max(NSMaxRange(range), lower), units.count)
            if lower > 0 { delimiter = MySQLSplit(units: Array(units[0..<lower]), mode: mode, delimiter: delimiter).finalDelimiter }
            offset = lower
            text = Array(units[lower..<upper])
        }
        let split = MySQLSplit(units: text, mode: mode, delimiter: delimiter)
        let lines = MySQLLineTable(units)
        if let problem = split.problems.first {
            let range = NSRange(location: problem.range.location + offset, length: problem.range.length)
            throw MySQLScriptError(message: problem.message, range: range, line: lines.line(of: range.location))
        }
        statements = split.statements.map { span in
            let range = NSRange(location: span.range.location + offset, length: span.range.length)
            let terminator = span.terminator.map { NSRange(location: split.source.tokens[$0].range.location + offset, length: split.source.tokens[$0].range.length) }
            return MySQLScriptStatement(text: split.source.text(span.range), range: range, startLine: lines.line(of: range.location), delimiter: span.delimiter,
                                        terminator: terminator, isStoredProgram: span.isProgram)
        }
        self.delimiter = split.finalDelimiter
    }

    /// Makes a script from what was read.
    public init(statements: [MySQLScriptStatement], delimiter: String = ";") {
        self.statements = statements
        self.delimiter = delimiter
    }

    /// The statement ⌘↩ runs without a selection: the one the cursor is in (or right after its last character), or the
    /// one just before it on its line (only spaces, its delimiter and a comment between), or the one just after it on
    /// its line (only spaces between); nil elsewhere.
    public func statement(at location: Int, in script: String) -> MySQLScriptStatement? {
        let units = Array(script.utf16)
        let location = min(max(location, 0), units.count)
        if let statement = statements.first(where: { NSLocationInRange(location, $0.range) || NSMaxRange($0.range) == location }) { return statement }
        if let before = statements.last(where: { NSMaxRange($0.range) <= location }), MySQLSplit.onlyEndAndComment(units, from: NSMaxRange(before.range),
                                                                                                                 to: location, terminator: before.terminator) {
            return before
        }
        if let after = statements.first(where: { $0.range.location >= location }), units[location..<after.range.location].allSatisfy({ $0 == 0x20 || $0 == 0x09 }) {
            return after
        }
        return nil
    }
}

/// What reading a script needs from outside it.
public struct MySQLScriptOptions: Hashable, Sendable {
    /// The delimiter the script starts with: `;`, or, for the next piece of a long script read in pieces, the delimiter in
    /// effect where it starts (`MySQLScriptStatement.delimiter`, or the previous piece’s `MySQLScript.delimiter`).
    public var delimiter: String
    /// The session’s `sql_mode` (`MySQLServerInfo.sqlMode`), for how strings and double quotes read:
    /// `NO_BACKSLASH_ESCAPES` makes a backslash in a string plain text, and `ANSI_QUOTES` makes `"…"` a name.
    public var sqlMode: String

    /// Options with this delimiter and SQL mode.
    public init(delimiter: String = ";", sqlMode: String = "") {
        self.delimiter = delimiter
        self.sqlMode = sqlMode
    }
}

/// One statement of a script, ready to send.
public struct MySQLScriptStatement: Hashable, Sendable {
    /// The text to send: the script’s text of `range`, without the delimiter, `\G` or `\g` that ends it.
    public var text: String
    /// UTF-16 range of `text` in the script, from its first character to its last (comments before and after it, and its
    /// delimiter, left out).
    public var range: NSRange
    /// The script’s line its text starts on, from 1. The server counts lines from the statement’s start, so a line the
    /// server names is the script’s line `startLine + line - 1`.
    public var startLine: Int
    /// The delimiter in effect where it starts. To read a long script in pieces, start the piece that begins at this
    /// statement’s `range` with it (`MySQLScriptOptions.delimiter`).
    public var delimiter: String
    /// UTF-16 range in the script of what ended it (its delimiter, `;`, `\G` or `\g`); nil when the script ended it.
    public var terminator: NSRange?
    /// It defines a stored program (`CREATE PROCEDURE`, `FUNCTION`, `TRIGGER` or `EVENT`, `ALTER EVENT`), whose body
    /// may hold semicolons of its own.
    public var isStoredProgram: Bool

    /// Makes a statement.
    public init(text: String, range: NSRange, startLine: Int, delimiter: String = ";", terminator: NSRange? = nil, isStoredProgram: Bool = false) {
        self.text = text
        self.range = range
        self.startLine = startLine
        self.delimiter = delimiter
        self.terminator = terminator
        self.isStoredProgram = isStoredProgram
    }

    /// The statement as the shared relational code takes it: one batch.
    public var relational: RelationalBatch {
        RelationalBatch(text: text, range: range, startLine: startLine)
    }

    /// The statement as the editor takes it.
    public var sqlStatement: SQLStatement {
        SQLStatement(range: range, text: text, line: startLine)
    }
}

/// Why a script can’t be run as it is, and where: a client command PuggleDB doesn’t run, or a `DELIMITER` without a
/// delimiter.
public struct MySQLScriptError: Error, LocalizedError, Hashable, Sendable {
    /// What’s wrong and what to do: “DELIMITER needs the delimiter to use after it, such as DELIMITER //.”
    public var message: String
    /// UTF-16 range in the script of what’s wrong.
    public var range: NSRange
    /// The script’s line, from 1.
    public var line: Int

    /// Makes an error.
    public init(message: String, range: NSRange, line: Int) {
        self.message = message
        self.range = range
        self.line = line
    }

    /// “Line 4: …”.
    public var errorDescription: String? { "Line \(line): \(message)" }
}

// MARK: Splitting

/// One statement as the splitter found it, in the text it split.
struct MySQLStatementSpan: Hashable, Sendable {
    /// Its tokens, by index into the source’s tokens: from its first token to its last, comments between included.
    var tokens: Range<Int>
    /// UTF-16 range of its text.
    var range: NSRange
    /// The token that ended it (its delimiter, `;`, `\G` or `\g`); nil when the text ended it.
    var terminator: Int?
    /// The delimiter in effect where it starts.
    var delimiter: String
    /// It defines a stored program.
    var isProgram: Bool
}

/// A text read into tokens and statements, with the delimiter followed through `DELIMITER` commands and stored
/// programs’ bodies followed so their semicolons don’t end them: what `MySQLScript`, the dialect’s statements and
/// coloring, the read-only checks, the formatter and completions all read MySQL text with.
struct MySQLSplit: Sendable {
    /// The text and its tokens.
    let source: MySQLSource
    /// The statements, in order.
    let statements: [MySQLStatementSpan]
    /// Client commands PuggleDB doesn’t run and `DELIMITER`s without a delimiter, in order, with their ranges in the text
    /// (their lines are the caller’s to work out).
    let problems: [MySQLScriptError]
    /// The delimiter in effect at the end.
    let finalDelimiter: String

    /// Splits `text`, which starts with `delimiter` in effect. Without `clientCommands` (for a fragment of a statement,
    /// such as a filter) `DELIMITER` and the client’s named commands are read as SQL; with `reading` the text is read as the
    /// server reads what it’s sent.
    init(_ text: String, mode: MySQLSyntaxMode = MySQLSyntaxMode(), delimiter: String = ";", clientCommands: Bool = true, reading: MySQLServerReading? = nil) {
        self.init(units: Array(text.utf16), mode: mode, delimiter: delimiter, clientCommands: clientCommands, reading: reading)
    }

    /// Splits UTF-16 text, which starts with `delimiter` in effect.
    init(units: [UInt16], mode: MySQLSyntaxMode = MySQLSyntaxMode(), delimiter: String = ";", clientCommands: Bool = true, reading: MySQLServerReading? = nil) {
        var splitter = MySQLSplitter(units: units, mode: mode, delimiter: delimiter, clientCommands: clientCommands, reading: reading)
        splitter.run()
        source = MySQLSource(units: units, tokens: splitter.tokens, mode: mode)
        statements = splitter.statements
        problems = splitter.problems
        finalDelimiter = splitter.delimiter
    }

    /// The statements as the editor takes them, with their lines.
    var sqlStatements: [SQLStatement] {
        let lines = MySQLLineTable(source.units)
        return statements.map { SQLStatement(range: $0.range, text: source.text($0.range), line: lines.line(of: $0.range.location)) }
    }

    /// The index of the statement ⌘↩ runs at `location`: see `MySQLScript.statement(at:in:)`.
    func statementIndex(at location: Int) -> Int? {
        let location = min(max(location, 0), source.units.count)
        if let index = statements.firstIndex(where: { NSLocationInRange(location, $0.range) || NSMaxRange($0.range) == location }) { return index }
        if let index = statements.lastIndex(where: { NSMaxRange($0.range) <= location }) {
            let terminator = statements[index].terminator.map { source.tokens[$0].range }
            if Self.onlyEndAndComment(source.units, from: NSMaxRange(statements[index].range), to: location, terminator: terminator) { return index }
        }
        if let index = statements.firstIndex(where: { $0.range.location >= location }),
           source.units[location..<statements[index].range.location].allSatisfy({ $0 == 0x20 || $0 == 0x09 }) {
            return index
        }
        return nil
    }

    /// Whether only spaces, a statement’s terminator and a comment that starts on the line lie between two offsets: the
    /// cursor is still on the statement’s line, after it.
    static func onlyEndAndComment(_ units: [UInt16], from start: Int, to end: Int, terminator: NSRange?) -> Bool {
        guard start <= end, end <= units.count else { return false }
        var index = start
        while index < end {
            let unit = units[index]
            if MySQLLexer.isLineBreak(unit) { return false }
            if unit == 0x20 || unit == 0x09 {
                index += 1
                continue
            }
            if let terminator, index == terminator.location {
                index = NSMaxRange(terminator)
                continue
            }
            // A comment to the line’s end, or a block comment, that holds the cursor or ends on this line.
            if unit == 0x23 || (unit == 0x2D && index + 1 < units.count && units[index + 1] == 0x2D) { return !units[index..<end].contains(where: MySQLLexer.isLineBreak) }
            if unit == 0x2F, index + 1 < units.count, units[index + 1] == 0x2A {
                var close = index + 2
                while close + 1 < units.count, !(units[close] == 0x2A && units[close + 1] == 0x2F) {
                    if close >= end { return true }
                    if MySQLLexer.isLineBreak(units[close]) { return false }
                    close += 1
                }
                index = close + 2
                continue
            }
            return false
        }
        return true
    }
}

/// The work behind `MySQLSplit`: lexes the text a token at a time, catching client commands where a statement may
/// start, and follows each statement (its stored program’s body, when it defines one) to find where it ends.
struct MySQLSplitter {
    private var lexer: MySQLLexer
    private(set) var tokens: [MySQLToken] = []
    private(set) var statements: [MySQLStatementSpan] = []
    private(set) var problems: [MySQLScriptError] = []

    /// The statement being read.
    private struct Pending {
        /// Its first token, by index.
        var first: Int
        /// Its last token that isn’t a comment, by index.
        var last: Int
        /// The delimiter in effect where it starts.
        var delimiter: String
        /// It holds a token the server reads (not only markers of comments).
        var hasCode = false
        /// Its stored program, when it defines one.
        var program = MySQLProgramTracker()
        /// Where the code of a routine or library that isn’t SQL may start.
        var code = MySQLForeignCodeTracker()
    }

    private var pending: Pending?

    init(units: [UInt16], mode: MySQLSyntaxMode, delimiter: String, clientCommands: Bool = true, reading: MySQLServerReading? = nil) {
        lexer = MySQLLexer(units, mode: mode, delimiter: delimiter, clientCommands: clientCommands, reading: reading)
        tokens.reserveCapacity(units.count / 4)
    }

    /// The delimiter in effect.
    var delimiter: String { lexer.delimiterText }

    /// Reads the whole text.
    mutating func run() {
        while true {
            lexer.skipSpace()
            if pending == nil, let command = lexer.clientCommandLine() {
                tokens.append(command.token)
                if command.name == "delimiter" {
                    setDelimiter(command.argument, range: command.token.range)
                } else {
                    let line = String(decoding: lexer.units[command.token.range.location..<command.token.end], as: UTF16.self)
                    problems.append(Self.unrunCommand(String(line.prefix { !$0.isWhitespace && $0 != ";" }), range: command.token.range))
                }
                continue
            }
            guard let token = (pending?.code.expectsCode == true ? lexer.dollarString() : nil) ?? lexer.next() else { break }
            let index = tokens.count
            tokens.append(token)
            switch token.kind {
            case .comment:
                continue
            case .delimiter:
                close(terminator: index)
            case .directive:
                directive(token, at: index)
            case .conditionalStart, .hintStart:
                if pending == nil { begin(at: index) }
                pending?.last = index
            case .commentEnd:
                // A comment’s end with nothing before it belongs to no statement.
                pending?.last = index
            default:
                if token.isInHint {
                    if pending == nil { begin(at: index) }
                    pending?.last = index
                } else {
                    code(at: index)
                }
            }
        }
        close(terminator: nil)
    }

    /// A token the server reads.
    private mutating func code(at index: Int) {
        let token = tokens[index]
        let isSemicolon = token.kind == .punctuation && token.range.length == 1 && lexer.units[token.range.location] == 0x3B
        if pending == nil {
            // A semicolon with nothing before it is an empty statement.
            if isSemicolon { return }
            begin(at: index)
        }
        if isSemicolon, endsAtSemicolon {
            close(terminator: index)
            return
        }
        pending?.last = index
        pending?.hasCode = true
        let input = MySQLProgramTracker.Input(token, units: lexer.units)
        pending?.program.feed(input)
        let isInBody = pending?.program.bodyStart != nil
        pending?.code.feed(input, isInBody: isInBody)
    }

    /// Whether a `;` ends the statement being read: always, except inside a stored program’s compound statement, and
    /// anywhere in a stored program’s definition while another delimiter is in effect.
    private var endsAtSemicolon: Bool {
        guard let pending else { return true }
        if lexer.delimiterText != ";" { return !pending.program.isProgram }
        return !pending.program.isInsideCompound
    }

    private mutating func begin(at index: Int) {
        pending = Pending(first: index, last: index, delimiter: lexer.delimiterText)
    }

    private mutating func close(terminator: Int?) {
        guard let pending else { return }
        self.pending = nil
        guard pending.hasCode else { return }
        let first = tokens[pending.first]
        let last = tokens[pending.last]
        let range = NSRange(location: first.range.location, length: last.end - first.range.location)
        statements.append(MySQLStatementSpan(tokens: pending.first..<(pending.last + 1), range: range, terminator: terminator, delimiter: pending.delimiter,
                                             isProgram: pending.program.isProgram))
    }

    // MARK: Client commands

    /// `\G` and `\g` end the statement; `\d x` sets the delimiter; the other backslash commands are refused.
    private mutating func directive(_ token: MySQLToken, at index: Int) {
        let letter = lexer.units[token.range.location + 1]
        switch letter {
        case 0x47, 0x67:
            close(terminator: index)
        case 0x64:
            setDelimiter(lexer.backslashDelimiterArgument(of: token), range: token.range)
        default:
            let name = String(decoding: lexer.units[token.range.location..<(token.range.location + 2)], as: UTF16.self)
            problems.append(Self.unrunCommand(name, range: token.range))
        }
    }

    /// A `DELIMITER` command: the new delimiter, or a mistake when it’s missing or holds a backslash.
    private mutating func setDelimiter(_ argument: String?, range: NSRange) {
        guard let argument, !argument.isEmpty else {
            problems.append(MySQLScriptError(message: "DELIMITER needs the delimiter to use after it, such as DELIMITER //.", range: range, line: 0))
            return
        }
        guard !MySQLQuoting.contains("\\", in: argument) else {
            problems.append(MySQLScriptError(message: "A delimiter can’t hold a backslash: choose another one, such as //.", range: range, line: 0))
            return
        }
        lexer.setDelimiter(argument)
    }

    /// Why PuggleDB doesn’t run a client command.
    private static func unrunCommand(_ name: String, range: NSRange) -> MySQLScriptError {
        let message: String
        switch name.lowercased() {
        case "source", "\\.":
            message = "\(name) runs another file, which PuggleDB doesn’t do from a script: open that file and run it, or paste its statements here."
        case "system", "\\!":
            message = "\(name) runs a shell command, which PuggleDB never does: remove it."
        case "connect", "\\r":
            message = "\(name) connects again, which a script in PuggleDB can’t do: choose the database with USE instead."
        case "quit", "exit", "\\q":
            message = "\(name) ends a client’s session, which PuggleDB doesn’t do in a script: remove it, or select the statements to run."
        case "\\c", "clear":
            message = "\(name) throws away the statement before it, which PuggleDB doesn’t do: remove it and the statement you don’t want."
        default:
            message = "\(name) is a client command PuggleDB doesn’t run: remove it."
        }
        return MySQLScriptError(message: message, range: range, line: 0)
    }
}

// MARK: Stored programs

/// Follows a statement to where the code of a routine or library that isn’t SQL starts: after the AS of `CREATE … {PROCEDURE
/// | FUNCTION | LIBRARY} … LANGUAGE JAVASCRIPT … AS $$ … $$` (MySQL 9). That code’s semicolons and quotes are its own.
struct MySQLForeignCodeTracker: Sendable {
    private enum Phase: Hashable, Sendable {
        case start
        /// After CREATE, before the kind of object.
        case header
        /// In a routine’s or library’s definition, before LANGUAGE.
        case definition
        case languageName
        /// After the name of a language that isn’t SQL, before AS.
        case foreign
        /// Right after that AS.
        case code
        case none
    }

    private var phase = Phase.start
    private var depth = 0

    /// The code may be what comes next.
    var expectsCode: Bool { phase == .code }

    /// Reads the statement’s next token. `isInBody` says it’s in a stored program’s body, as `MySQLProgramTracker` reads one.
    mutating func feed(_ input: MySQLProgramTracker.Input, isInBody: Bool) {
        if input == .mark("(") { depth += 1 }
        if input == .mark(")") { depth -= 1 }
        guard depth == 0 else { return }
        let word: String? = if case .word(let word) = input { word } else { nil }
        switch phase {
        case .start:
            phase = word == "create" ? .header : .none
        case .header:
            guard let word else { return }
            if ["procedure", "function", "library"].contains(word) {
                phase = .definition
            } else if MySQLProgramTracker.otherObjects.contains(word) || word == "trigger" || word == "event" {
                phase = .none
            }
        case .definition:
            phase = isInBody ? .none : word == "language" ? .languageName : .definition
        case .languageName:
            phase = word == "sql" ? .none : .foreign
        case .foreign:
            if word == "as" { phase = .code }
        case .code:
            phase = .none
        case .none:
            break
        }
    }
}

/// Follows a statement far enough to know whether it defines a stored program (`CREATE … PROCEDURE`, `FUNCTION`,
/// `TRIGGER` or `EVENT`, or `ALTER EVENT`), where the program’s body starts, and the body’s compound statements, so a
/// `;` inside them doesn’t end the statement.
///
/// The body starts after a procedure’s parameters and characteristics, a function’s return type and characteristics, a
/// trigger’s `FOR EACH ROW` (and `FOLLOWS` or `PRECEDES` its neighbor), or an event’s `DO`. In it, a statement starts at
/// the body’s start and after `;`, BEGIN, THEN, ELSE, DO, LOOP, REPEAT, a label’s colon and a handler’s conditions;
/// there, BEGIN, IF, CASE, LOOP, WHILE and REPEAT open compound statements (elsewhere IF and REPEAT are functions). Every
/// one ends with one END (END IF, END CASE…), as a CASE expression does; an END that does neither, after a comma say, is
/// a column’s name.
struct MySQLProgramTracker: Sendable {
    /// A token as the tracker sees it.
    enum Input: Hashable, Sendable {
        /// A bare word, in lower case.
        case word(String)
        /// A quoted name.
        case name
        /// Punctuation or an operator, as written.
        case mark(String)
        /// A literal, a variable or a parameter.
        case other

        /// The input a token is.
        init(_ token: MySQLToken, units: [UInt16]) {
            switch token.kind {
            case .word: self = .word(MySQLLexer.folded(units[token.range.location..<token.end]))
            case .quotedName: self = .name
            case .punctuation, .operator: self = .mark(String(decoding: units[token.range.location..<token.end], as: UTF16.self))
            default: self = .other
            }
        }

        /// A bare word or a quoted name: what a label may be.
        var isName: Bool {
            switch self {
            case .word, .name: true
            default: false
            }
        }
    }

    /// The kinds of stored program.
    enum Kind: Hashable, Sendable { case procedure, function, trigger, event }

    /// A compound statement of the body that’s still open.
    private enum Frame: Hashable, Sendable {
        case block
        case ifStatement
        case caseStatement
        /// A CASE expression, inside a statement.
        case caseExpression
        case loop
        case whileLoop(awaitingDo: Bool)
        case repeatLoop(inCondition: Bool)
    }

    /// Where a function’s return type is.
    private enum TypeStep: Hashable, Sendable {
        case name
        case rest
        case parentheses(depth: Int)
        case characterSet
        case charsetName
    }

    /// The word a characteristic still needs.
    private enum Expectation: Hashable, Sendable {
        case one
        case sqlThenData
        case securityThenValue
    }

    /// Where a `DECLARE … HANDLER FOR …` statement is.
    private enum HandlerStep: Hashable, Sendable {
        case declared
        case handlerWord
        case forWord
        case condition(expectsValue: Bool)
        case sqlstate
        case notFound
    }

    private enum Phase: Hashable, Sendable {
        case start
        /// After CREATE or ALTER, before the object’s kind, `count` tokens in.
        case header(count: Int)
        case notProgram
        /// A procedure’s or function’s name, before its parameters (or a loadable function’s RETURNS).
        case name
        case parameters(depth: Int)
        case afterParameters
        case returnType(TypeStep)
        case characteristics(Expectation?)
        /// Before `FOR EACH ROW`, with how many of its words were just read.
        case triggerHead(matched: Int)
        case triggerOrder(expectsName: Bool)
        case eventHead(depth: Int)
        case body
    }

    private var phase = Phase.start
    private var isAlter = false
    /// The kind of stored program the statement defines; nil when it defines none.
    private(set) var kind: Kind?
    private var frames: [Frame] = []
    private var atStatementStart = false
    private var labelCandidate = false
    /// Words after an END still to be read: the kind it ends (END IF), then its label.
    private var afterEnd = 0
    private var handler: HandlerStep?

    /// How many tokens it has read.
    private(set) var count = 0
    /// Which token (counting the tokens read from 0) is the body’s first, once the body has started.
    private(set) var bodyStart: Int?

    /// The statement defines a stored program.
    var isProgram: Bool { kind != nil }

    /// A compound statement of the body is open, so a `;` doesn’t end the definition.
    var isInsideCompound: Bool { !frames.isEmpty }

    /// The next token starts a statement of the body.
    var startsStatement: Bool { phase == .body && atStatementStart }

    /// How many compound statements of the body are open.
    var depth: Int { frames.count }

    /// The innermost open compound statement is a CASE statement (its WHEN starts a line of its own).
    var isInCaseStatement: Bool { frames.last == .caseStatement }

    /// Words between CREATE and the object’s kind that mean it isn’t a stored program.
    static let otherObjects: Set<String> = [
        "table", "view", "index", "unique", "fulltext", "spatial", "database", "schema", "user", "role", "server", "tablespace", "logfile", "undo",
        "resource", "temporary", "instance", "if",
    ]

    /// Words that go on a function’s return type.
    private static let typeWords: Set<String> = [
        "precision", "varying", "unsigned", "signed", "zerofill", "binary", "ascii", "unicode", "byte", "varchar", "varbinary", "national",
    ]

    /// Reads the statement’s next token.
    mutating func feed(_ input: Input) {
        process(input)
        count += 1
    }

    private mutating func process(_ input: Input) {
        switch phase {
        case .start:
            if case .word(let word) = input, word == "create" || word == "alter" {
                isAlter = word == "alter"
                phase = .header(count: 0)
            } else {
                phase = .notProgram
            }
        case .header(let count):
            guard case .word(let word) = input else {
                phase = count > 16 ? .notProgram : .header(count: count + 1)
                return
            }
            switch word {
            case "procedure" where !isAlter:
                kind = .procedure
                phase = .name
            case "function" where !isAlter:
                kind = .function
                phase = .name
            case "trigger" where !isAlter:
                kind = .trigger
                phase = .triggerHead(matched: 0)
            case "event":
                kind = .event
                phase = .eventHead(depth: 0)
            case "procedure", "function":
                // ALTER PROCEDURE and ALTER FUNCTION change characteristics only.
                phase = .notProgram
            default:
                phase = Self.otherObjects.contains(word) || count > 16 ? .notProgram : .header(count: count + 1)
            }
        case .notProgram:
            break
        case .name:
            if input == .mark("(") {
                phase = .parameters(depth: 1)
            } else if kind == .function, input == .word("returns") {
                phase = .returnType(.name)
            }
        case .parameters(let depth):
            if input == .mark("(") {
                phase = .parameters(depth: depth + 1)
            } else if input == .mark(")") {
                phase = depth > 1 ? .parameters(depth: depth - 1) : (kind == .function ? .afterParameters : .characteristics(nil))
            }
        case .afterParameters:
            if input == .word("returns") {
                phase = .returnType(.name)
            } else {
                phase = .characteristics(nil)
                process(input)
            }
        case .returnType(let step):
            returnType(step, input)
        case .characteristics(let expectation):
            characteristic(expectation, input)
        case .triggerHead(let matched):
            let words = ["for", "each", "row"]
            if input == .word(words[matched]) {
                phase = matched == 2 ? .triggerOrder(expectsName: false) : .triggerHead(matched: matched + 1)
            } else {
                phase = .triggerHead(matched: input == .word("for") ? 1 : 0)
            }
        case .triggerOrder(let expectsName):
            if expectsName {
                startBody(atThisToken: false)
            } else if input == .word("follows") || input == .word("precedes") {
                phase = .triggerOrder(expectsName: true)
            } else {
                startBody(atThisToken: true)
                body(input)
            }
        case .eventHead(let depth):
            if input == .mark("(") {
                phase = .eventHead(depth: depth + 1)
            } else if input == .mark(")") {
                phase = .eventHead(depth: max(depth - 1, 0))
            } else if input == .word("do"), depth == 0 {
                startBody(atThisToken: false)
            }
        case .body:
            body(input)
        }
    }

    // MARK: The header

    private mutating func returnType(_ step: TypeStep, _ input: Input) {
        switch step {
        case .name:
            phase = .returnType(.rest)
        case .parentheses(let depth):
            if input == .mark("(") {
                phase = .returnType(.parentheses(depth: depth + 1))
            } else if input == .mark(")") {
                phase = .returnType(depth > 1 ? .parentheses(depth: depth - 1) : .rest)
            }
        case .characterSet:
            if input == .word("set") {
                phase = .returnType(.charsetName)
            } else {
                phase = .returnType(.rest)
                process(input)
            }
        case .charsetName:
            phase = .returnType(.rest)
        case .rest:
            if input == .mark("(") {
                phase = .returnType(.parentheses(depth: 1))
            } else if case .word(let word) = input {
                if word == "charset" || word == "collate" {
                    phase = .returnType(.charsetName)
                } else if word == "character" || word == "char" {
                    phase = .returnType(.characterSet)
                } else if Self.typeWords.contains(word) {
                    phase = .returnType(.rest)
                } else {
                    phase = .characteristics(nil)
                    process(input)
                }
            } else {
                phase = .characteristics(nil)
                process(input)
            }
        }
    }

    /// A routine’s characteristics (COMMENT '…', LANGUAGE SQL, [NOT] DETERMINISTIC, CONTAINS SQL, NO SQL, READS SQL DATA,
    /// MODIFIES SQL DATA, SQL SECURITY …); the first token that isn’t one starts the body.
    private mutating func characteristic(_ expectation: Expectation?, _ input: Input) {
        switch expectation {
        case .one:
            phase = .characteristics(nil)
        case .sqlThenData:
            phase = .characteristics(.one)
        case .securityThenValue:
            phase = .characteristics(.one)
        case nil:
            switch input {
            case .word("comment"), .word("language"), .word("not"), .word("contains"), .word("no"):
                phase = .characteristics(.one)
            case .word("deterministic"):
                break
            case .word("reads"), .word("modifies"):
                phase = .characteristics(.sqlThenData)
            case .word("sql"):
                phase = .characteristics(.securityThenValue)
            default:
                startBody(atThisToken: true)
                body(input)
            }
        }
    }

    /// The body starts at the token being read, or at the next one (after an event’s DO, a trigger’s FOLLOWS name).
    private mutating func startBody(atThisToken: Bool) {
        phase = .body
        atStatementStart = true
        bodyStart = atThisToken ? count : count + 1
    }

    // MARK: The body

    private mutating func body(_ input: Input) {
        if afterEnd > 0 {
            if afterEnd == 2, case .word(let word) = input, ["if", "case", "loop", "while", "repeat"].contains(word) {
                afterEnd = 1
                return
            }
            afterEnd = 0
            // END’s label.
            if input.isName { return }
        }
        if let step = handler, handle(step, input) { return }
        if atStatementStart {
            statementStart(input)
            return
        }
        if labelCandidate {
            labelCandidate = false
            if input == .mark(":") {
                atStatementStart = true
                return
            }
        }
        switch input {
        case .mark(";"):
            if !frames.isEmpty { atStatementStart = true }
        case .word("then"):
            if frames.last == .ifStatement || frames.last == .caseStatement { atStatementStart = true }
        case .word("do"):
            if frames.last == .whileLoop(awaitingDo: true) {
                frames[frames.count - 1] = .whileLoop(awaitingDo: false)
                atStatementStart = true
            }
        case .word("until"):
            if case .repeatLoop? = frames.last { frames[frames.count - 1] = .repeatLoop(inCondition: true) }
        case .word("case"):
            frames.append(.caseExpression)
        case .word("end"):
            if frames.last == .caseExpression {
                frames.removeLast()
            } else if frames.last == .repeatLoop(inCondition: true) {
                closeFrame()
            }
        default:
            break
        }
    }

    /// The first token of a statement in the body.
    private mutating func statementStart(_ input: Input) {
        atStatementStart = false
        if case .word(let word) = input {
            switch (frames.last, word) {
            case (.ifStatement?, "elseif"), (.caseStatement?, "when"):
                return
            case (.ifStatement?, "else"), (.caseStatement?, "else"):
                atStatementStart = true
                return
            case (.repeatLoop?, "until"):
                frames[frames.count - 1] = .repeatLoop(inCondition: true)
                return
            default:
                break
            }
            switch word {
            case "end":
                closeFrame()
                return
            case "begin":
                frames.append(.block)
                atStatementStart = true
                return
            case "if":
                frames.append(.ifStatement)
                return
            case "case":
                frames.append(.caseStatement)
                return
            case "loop":
                frames.append(.loop)
                atStatementStart = true
                return
            case "while":
                frames.append(.whileLoop(awaitingDo: true))
                return
            case "repeat":
                frames.append(.repeatLoop(inCondition: false))
                atStatementStart = true
                return
            case "declare":
                handler = .declared
                return
            default:
                break
            }
        }
        labelCandidate = input.isName
    }

    private mutating func closeFrame() {
        guard !frames.isEmpty else { return }
        frames.removeLast()
        afterEnd = 2
    }

    /// Follows `DECLARE {CONTINUE | EXIT | UNDO} HANDLER FOR condition, … statement`, so the handler’s statement starts a
    /// statement (a BEGIN there opens a block). Returns whether it took the token.
    private mutating func handle(_ step: HandlerStep, _ input: Input) -> Bool {
        switch step {
        case .declared:
            if case .word(let word) = input, ["continue", "exit", "undo"].contains(word) {
                handler = .handlerWord
                return true
            }
        case .handlerWord:
            if input == .word("handler") {
                handler = .forWord
                return true
            }
        case .forWord:
            if input == .word("for") {
                handler = .condition(expectsValue: true)
                return true
            }
        case .condition(let expectsValue):
            if expectsValue {
                handler = input == .word("sqlstate") ? .sqlstate : input == .word("not") ? .notFound : .condition(expectsValue: false)
                return true
            }
            if input == .mark(",") {
                handler = .condition(expectsValue: true)
                return true
            }
            // The handler’s statement starts here.
            handler = nil
            atStatementStart = true
            return false
        case .sqlstate:
            if input != .word("value") { handler = .condition(expectsValue: false) }
            return true
        case .notFound:
            handler = .condition(expectsValue: false)
            return true
        }
        handler = nil
        return false
    }
}
