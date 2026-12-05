import Foundation

/// SQLite's SQL laid out: keywords in capitals; each clause (FROM, WHERE, GROUP BY, ORDER BY, LIMIT, joins, set
/// operations, VALUES, SET, RETURNING) on a line of its own; subqueries indented on lines of their own; a CREATE TABLE's
/// columns and constraints one to a line; a trigger's statements indented between BEGIN and END; statements apart
/// by a blank line. Names, literals and comments stay as written. Text with an unclosed quote or comment comes back as it
/// was.
enum SQLiteFormatter {
    private static let clauses: Set<String> = ["from", "where", "group", "having", "order", "limit", "union", "intersect", "except", "values", "set",
                                               "returning", "window"]
    private static let joins: Set<String> = ["join", "left", "right", "full", "inner", "cross", "natural"]

    static func format(_ sql: String) -> String {
        let source = SQLiteSource(sql)
        guard !source.tokens.contains(where: \.isUnterminated) else { return sql }
        let script = SQLiteScript(source: source)
        var output = ""
        var indent = 0
        /// For each open parenthesis: whether its contents went on lines of their own, and the indent outside it.
        var open: [(isBlock: Bool, indent: Int)] = []
        var previous: SQLiteSource.Token?
        var previousWord: String?
        var statementIndex = 0
        var atStatementStart = true
        var createsTable = false
        /// After a CREATE TABLE's column list, where STRICT and WITHOUT ROWID go.
        var afterColumnList = false
        var inTriggerBody = false
        var lineStart = true
        var lastEnd = 0

        /// The code tokens so far, for what a parenthesis follows.
        var code: [SQLiteSource.Token] = []

        func newline() {
            while output.last == " " { output.removeLast() }
            // Already at a line's start: only its indent changes.
            if lineStart, output.last == "\n" {
                output += String(repeating: "  ", count: indent)
                return
            }
            output += "\n" + String(repeating: "  ", count: indent)
            lineStart = true
        }
        func emit(_ text: String, spaced: Bool) {
            if spaced, !lineStart, !output.isEmpty { output += " " }
            output += text
            lineStart = false
        }

        for (index, token) in source.tokens.enumerated() {
            // A new statement: a blank line after the one before.
            if statementIndex < script.statements.count, index == script.statements[statementIndex].tokens.lowerBound, !output.isEmpty, atStatementStart {
                while output.last == " " || output.last == "\n" { output.removeLast() }
                output += "\n\n"
                indent = 0
                lineStart = true
            }
            if token.kind == .comment {
                let text = source.text(of: token)
                // A comment on a line of its own stays on one (after a blank line between statements).
                if !output.isEmpty, source.text(NSRange(location: lastEnd, length: token.location - lastEnd)).contains(where: \.isNewline) {
                    if atStatementStart {
                        while output.last == " " || output.last == "\n" { output.removeLast() }
                        output += "\n"
                    }
                    newline()
                }
                emit(text, spaced: true)
                if text.hasPrefix("--") { newline() }
                lastEnd = token.end
                continue
            }
            let word = source.word(token)
            let isOption = afterColumnList && (word == "strict" || word == "rowid")
            let text = word.map { SQLiteVocabulary.keywords.contains($0) || isOption ? $0.uppercased() : source.text(of: token) } ?? source.text(of: token)
            let depthIsTop = open.isEmpty || open.last?.isBlock == true
            if atStatementStart {
                createsTable = false
                afterColumnList = false
                inTriggerBody = false
            }
            if let word, depthIsTop, !atStatementStart {
                let startsJoin = joins.contains(word) && !(previousWord.map(joins.contains) ?? false) && previousWord != "outer"
                let isClause = clauses.contains(word) && !(word == "values" && previousWord == "default")
                    && !(word == "from" && (previousWord == "delete" || previousWord == "distinct"))
                if isClause || startsJoin || (word == "select" && previousWord != "(") || (inTriggerBody && word == "end" && source.isMark(previous, ";")) {
                    if word == "end" { indent = max(indent - 1, 0) }
                    newline()
                }
            }
            if source.isMark(token, ")") {
                let closing = open.popLast()
                if closing?.isBlock == true {
                    indent = closing?.indent ?? 0
                    newline()
                }
                if createsTable, open.isEmpty { afterColumnList = true }
                emit(text, spaced: false)
            } else if source.isMark(token, "(") {
                let next = source.tokens[(index + 1)...].first { $0.kind != .comment }
                let startsSubquery = next.map { source.isWord($0, "select") || source.isWord($0, "with") } ?? false
                let isColumnList = createsTable && open.isEmpty
                emit(text, spaced: !isCall(code, source: source) && !source.isMark(previous, "("))
                if startsSubquery || isColumnList {
                    open.append((true, indent))
                    indent += 1
                    newline()
                } else {
                    open.append((false, indent))
                }
            } else if source.isMark(token, ",") || source.isMark(token, ";") || source.isMark(token, ".") {
                emit(text, spaced: false)
                if source.isMark(token, ",") && createsTable && open.count == 1 { newline() }
                if source.isMark(token, ";") && inTriggerBody { newline() }
            } else {
                emit(text, spaced: !source.isMark(previous, ".") && !source.isMark(previous, "("))
                if word == "begin", createsTrigger(script, statementIndex, source) {
                    inTriggerBody = true
                    indent += 1
                    newline()
                }
            }
            if atStatementStart, word == "create" { createsTable = isCreateTable(after: index, source: source) }
            atStatementStart = false
            previous = token
            code.append(token)
            lastEnd = token.end
            previousWord = word ?? (source.isMark(token, "(") ? "(" : nil)
            // The statement's last token: the next one starts a statement.
            if statementIndex < script.statements.count {
                let statement = script.statements[statementIndex]
                let ends = statement.semicolon.map { token.location == $0 } ?? (index == statement.tokens.upperBound)
                if ends || index > statement.tokens.upperBound {
                    statementIndex += 1
                    atStatementStart = true
                    open.removeAll()
                    indent = 0
                }
            }
        }
        while output.last == " " || output.last == "\n" { output.removeLast() }
        return output
    }

    /// Whether a parenthesis after these tokens calls something (a function, CAST, RAISE, a virtual table's module), so
    /// no space goes before it; one after a table's name (INSERT INTO t (a), REFERENCES t (id), ON t (a)) or a keyword
    /// (IN, VALUES, AS, KEY) has one.
    private static func isCall(_ code: [SQLiteSource.Token], source: SQLiteSource) -> Bool {
        guard let last = code.last, last.kind == .word || last.kind == .quoted else { return false }
        if last.kind == .word, let word = source.word(last), SQLiteVocabulary.keywords.contains(word) {
            return SQLiteFunctions.isFunction(word) || word == "cast" || word == "raise"
        }
        var before = code.count - 2
        if before >= 1, source.isMark(code[before], ".") { before -= 2 }
        guard before >= 0, let word = source.word(code[before]) else { return true }
        return !["into", "table", "exists", "on", "references", "view", "index", "trigger", "join", "update", "from", "as"].contains(word)
    }

    /// Whether the statement starting at a CREATE makes a table with a column list (not one made AS SELECT).
    private static func isCreateTable(after index: Int, source: SQLiteSource) -> Bool {
        let rest = source.tokens[(index + 1)...].filter { $0.kind != .comment }.prefix(3)
        guard let first = rest.first else { return false }
        if source.isWord(first, "table") { return true }
        return (source.isWord(first, "temp") || source.isWord(first, "temporary")) && rest.dropFirst().first.map { source.isWord($0, "table") } == true
    }

    private static func createsTrigger(_ script: SQLiteScript, _ index: Int, _ source: SQLiteSource) -> Bool {
        guard index < script.statements.count else { return false }
        return script.codeTokens(of: script.statements[index]).prefix(3).contains { source.isWord($0, "trigger") }
    }
}
