import Foundation

/// A script split into statements as Snowflake runs them: a statement ends at a semicolon outside strings (`$$…$$`
/// bodies among them), quoted names, comments and Snowflake Scripting blocks.
///
/// A block is `BEGIN … END` or `DECLARE … BEGIN … END`, at a statement's start or after AS (a procedure, function or task
/// whose body is written bare). Inside one, semicolons end the block's own statements, and the block ends at the END
/// that closes its BEGIN: the statements that open with a word and close with END inside a block (IF … END IF, CASE …
/// END CASE, FOR, WHILE, REPEAT and LOOP … END LOOP, nested blocks, and CASE expressions) are counted, so their ENDs
/// don't close it early. `BEGIN;`, `BEGIN WORK`, `BEGIN TRANSACTION` and `BEGIN NAME t` start a transaction rather than a
/// block, as `START TRANSACTION` does.
struct SnowflakeScript {
    struct Statement: Hashable, Sendable {
        /// From its first token to its last, comments before it and its semicolon left out.
        var range: NSRange
        /// Its semicolon's location, when it has one.
        var semicolon: Int?
        /// The 1-based line it starts on.
        var line: Int
        /// The indexes of its tokens in the script's (`first...last`, comments between them included).
        var tokens: ClosedRange<Int>
        /// It's a Snowflake Scripting block itself: it starts with a block's BEGIN or with DECLARE.
        var isBlock: Bool

        /// Where it ends, with its semicolon.
        var end: Int { semicolon.map { $0 + 1 } ?? NSMaxRange(range) }
    }

    let source: SnowflakeSource
    let statements: [Statement]
    /// For each token, whether it's inside a Snowflake Scripting block (its `:name` is the block's variable, not a bind).
    let inBlock: [Bool]
    /// Where each line starts, from line 1.
    private let lineStarts: [Int]

    init(_ text: String) {
        self.init(source: SnowflakeSource(text))
    }

    init(source: SnowflakeSource) {
        self.source = source
        var starts = [0]
        let units = source.units
        for index in units.indices {
            if units[index] == 10 || (units[index] == 13 && (index + 1 == units.count || units[index + 1] != 10)) { starts.append(index + 1) }
        }
        lineStarts = starts
        let tokens = source.tokens
        let code = tokens.indices.filter { tokens[$0].kind != .comment }
        var inside = Array(repeating: false, count: tokens.count)
        var found: [Statement] = []
        var depth = 0
        var awaitingBegin = false
        var atStart = true
        var skipsEndWord = false
        var previousWord: String?
        var first: Int?
        var last: Int?
        var isBlock = false
        func close(semicolon: Int?) {
            guard let first, let last else { return }
            let start = tokens[first].location
            found.append(Statement(range: NSRange(location: start, length: tokens[last].end - start), semicolon: semicolon,
                                   line: Self.line(at: start, starts: starts), tokens: first...last, isBlock: isBlock))
        }
        /// Whether the BEGIN at code position `position` starts a transaction: nothing or a semicolon after it, WORK or
        /// TRANSACTION (then nothing, a semicolon or NAME), or NAME and a name before the end.
        func beginsTransaction(_ position: Int) -> Bool {
            func token(_ offset: Int) -> SnowflakeSource.Token? { position + offset < code.count ? tokens[code[position + offset]] : nil }
            func ends(_ token: SnowflakeSource.Token?) -> Bool { token == nil || source.isMark(token, ";") }
            var next = 1
            if ends(token(next)) { return true }
            if source.isWord(token(next), "work") || source.isWord(token(next), "transaction") {
                next += 1
                if ends(token(next)) { return true }
                guard source.isWord(token(next), "name") else { return false }
            }
            guard source.isWord(token(next), "name"), let name = token(next + 1), name.kind == .word || name.kind == .quoted else { return false }
            return ends(token(next + 2))
        }
        /// The words that follow END to say what it closes (END IF, END LOOP…).
        let closers: Set<String> = ["if", "case", "for", "while", "repeat", "loop"]
        for (position, index) in code.enumerated() {
            let token = tokens[index]
            let isInside = depth > 0 || awaitingBegin
            if source.isMark(token, ";") {
                if !isInside {
                    close(semicolon: token.location)
                    first = nil
                    last = nil
                    isBlock = false
                } else {
                    last = index
                    inside[index] = true
                }
                atStart = true
                previousWord = nil
                skipsEndWord = false
                continue
            }
            let startsStatement = first == nil
            if first == nil { first = index }
            last = index
            inside[index] = isInside
            let word = source.word(token)
            defer { previousWord = word }
            guard let word else {
                atStart = false
                skipsEndWord = false
                continue
            }
            if skipsEndWord {
                skipsEndWord = false
                if closers.contains(word) {
                    atStart = false
                    continue
                }
            }
            var nextAtStart = false
            // A block starts a statement, or a routine's or task's body after AS (outside any block).
            let opensHere = atStart || (previousWord == "as" && depth == 0 && !awaitingBegin)
            if word == "declare", opensHere {
                awaitingBegin = true
                nextAtStart = true
                if startsStatement { isBlock = true }
            } else if word == "begin", opensHere {
                if !beginsTransaction(position) {
                    depth += 1
                    awaitingBegin = false
                    nextAtStart = true
                    if startsStatement { isBlock = true }
                    inside[index] = true
                }
            } else if depth > 0 {
                if word == "end" {
                    depth -= 1
                    skipsEndWord = true
                } else if word == "case" {
                    depth += 1
                } else if atStart, ["if", "for", "while", "repeat", "loop"].contains(word) {
                    depth += 1
                    nextAtStart = word == "repeat" || word == "loop"
                } else if ["then", "else", "do", "loop"].contains(word) {
                    nextAtStart = true
                }
            }
            atStart = nextAtStart
        }
        close(semicolon: nil)
        statements = found
        inBlock = inside
    }

    /// The 1-based line of a location.
    func line(at location: Int) -> Int { Self.line(at: location, starts: lineStarts) }

    private static func line(at location: Int, starts: [Int]) -> Int {
        var low = 0
        var high = starts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= location { low = middle } else { high = middle - 1 }
        }
        return low + 1
    }

    var sqlStatements: [SQLStatement] {
        statements.map { SQLStatement(range: $0.range, text: source.text($0.range), line: $0.line) }
    }

    /// The code tokens of a statement.
    func codeTokens(of statement: Statement) -> [SnowflakeSource.Token] {
        source.tokens[statement.tokens].filter { $0.kind != .comment }
    }

    /// The statement the cursor is in (its semicolon included), or the one just before it on its line with only spaces
    /// and a comment between, or the one just after it with only spaces between; nil elsewhere.
    func statementIndex(at location: Int) -> Int? {
        if let index = statements.firstIndex(where: { location >= $0.range.location && location <= $0.end }) { return index }
        if let index = statements.lastIndex(where: { $0.end <= location }) {
            let end = statements[index].end
            let between = source.text(NSRange(location: end, length: location - end))
            let onlyComments = source.tokens.filter { $0.end > end && $0.location < location }.allSatisfy { $0.kind == .comment }
            if onlyComments, !between.contains(where: \.isNewline) { return index }
        }
        if let index = statements.firstIndex(where: { $0.range.location >= location }) {
            let between = source.text(NSRange(location: location, length: statements[index].range.location - location))
            if between.allSatisfy({ $0 == " " || $0 == "\t" }) { return index }
        }
        return nil
    }

    // MARK: Parameters

    /// The binds the script sends, in order, as token indexes: `?`, `:1` and `:name`, but not a Scripting block's
    /// `:variable`.
    var bindIndexes: [Int] {
        source.tokens.indices.filter { index in
            let token = source.tokens[index]
            guard token.kind == .bind else { return false }
            return !(inBlock[index] && isNamedBind(source.text(of: token)))
        }
    }

    /// Whether a bind's text is `:name` (not `?` or `:1`).
    private func isNamedBind(_ text: String) -> Bool {
        text.hasPrefix(":") && !text.dropFirst().allSatisfy(\.isNumber)
    }

    /// The parameters in order of first use: each `?` as `?1`, `?2`… (counted through the script), `:1` and `:name` as
    /// written, each once (names compared ignoring case).
    var parameterNames: [String] {
        var names: [String] = []
        var positional = 0
        for index in bindIndexes {
            let text = source.text(of: source.tokens[index])
            let name: String
            if text == "?" {
                positional += 1
                name = "?\(positional)"
            } else {
                name = text
            }
            if !names.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { names.append(name) }
        }
        return names
    }

    /// The SQL to send and its binds in the order Snowflake numbers them, from values by name: `?` binds as they are,
    /// with the values given for `?1`, `?2`…; `:1`, `:2`… as they are, with a value for each number up to the largest;
    /// and any other mix (a `:name` among them) rewritten to `?` in order, each with its value. A value is looked up by
    /// the name as written, then without its `?` or `:`, then ignoring case; nil when none was given. Every value goes as
    /// text, for Snowflake to convert where it's used.
    func prepared(values: [String: String?]) -> (sql: String, parameters: [RelationalParameter]) {
        let binds = bindIndexes
        let whole = source.text(NSRange(location: 0, length: source.units.count))
        guard !binds.isEmpty else { return (whole, []) }
        func value(_ name: String) -> String? {
            if let given = values[name] { return given }
            if let first = name.first, "?:".contains(first), let given = values[String(name.dropFirst())] { return given }
            if let match = values.first(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame }) { return match.value }
            return nil
        }
        func parameter(_ value: String?) -> RelationalParameter { RelationalParameter(value: value, type: SnowflakeColumnTypes.textBind) }
        let texts = binds.map { source.text(of: source.tokens[$0]) }
        if texts.allSatisfy({ $0 == "?" }) {
            return (whole, texts.indices.map { parameter(value("?\($0 + 1)")) })
        }
        let numbers = texts.map { $0.hasPrefix(":") ? Int($0.dropFirst()) : nil }
        if numbers.allSatisfy({ $0 != nil }), let largest = numbers.compactMap({ $0 }).max(), largest > 0 {
            return (whole, (1...largest).map { parameter(value(":\($0)")) })
        }
        var sql = ""
        var parameters: [RelationalParameter] = []
        var position = 0
        var positional = 0
        for (index, text) in zip(binds, texts) {
            let token = source.tokens[index]
            sql += source.text(NSRange(location: position, length: token.location - position)) + "?"
            position = token.end
            if text == "?" {
                positional += 1
                parameters.append(parameter(value("?\(positional)")))
            } else {
                parameters.append(parameter(value(text)))
            }
        }
        sql += source.text(NSRange(location: position, length: source.units.count - position))
        return (sql, parameters)
    }

    // MARK: Filter clauses

    /// Why a filter's WHERE or ORDER BY text can't go into a statement as it is; nil when it may.
    static func clauseProblem(in text: String) -> (message: String, range: NSRange)? {
        let source = SnowflakeSource(text)
        var open: [SnowflakeSource.Token] = []
        for token in source.tokens {
            if token.isUnterminated {
                let what = switch token.kind {
                case .comment: "comment"
                case .quoted: "quoted name"
                default: "string"
                }
                return ("This \(what) isn’t closed.", token.range)
            }
            if token.kind == .comment, !source.text(of: token).hasPrefix("/*") {
                return ("A comment that runs to the line’s end would hide the rest of the statement: write /* … */ instead.", token.range)
            }
            if source.isMark(token, ";") { return ("A semicolon would end the statement here.", token.range) }
            if source.isMark(token, "(") || source.isMark(token, "[") { open.append(token) }
            if source.isMark(token, ")") || source.isMark(token, "]") {
                let closer = source.text(of: token)
                guard let opener = open.popLast() else { return ("This \(closer == ")" ? "parenthesis" : "bracket") closes nothing.", token.range) }
                if (source.text(of: opener) == "(") != (closer == ")") { return ("This \(closer == ")" ? "parenthesis" : "bracket") doesn’t match.", token.range) }
            }
        }
        if let unclosed = open.last { return ("This \(source.text(of: unclosed) == "(" ? "parenthesis" : "bracket") isn’t closed.", unclosed.range) }
        return nil
    }
}
