import Foundation

/// Snowflake's SQL laid out: keywords and type names in capitals; each clause (FROM, WHERE, GROUP BY, HAVING, QUALIFY, ORDER BY, LIMIT,
/// joins, set operations, an INSERT's VALUES, an UPDATE's SET) on a line of its own; subqueries indented on lines of
/// their own; a CREATE TABLE's columns and constraints one to a line; statements apart by a blank line, with the
/// comments above each kept with it. Names, literals, comments, `$$` bodies and the words of a path into a VARIANT
/// (`v:Name.First`, which Snowflake matches case by case) stay as written, and so do Snowflake Scripting blocks and the
/// statements that hold one. Text with an unclosed quote or comment comes back as it was.
enum SnowflakeFormatter {
    private static let clauses: Set<String> = ["from", "where", "group", "having", "qualify", "order", "limit", "union", "intersect", "except", "minus",
                                               "values", "set", "window"]
    private static let joins: Set<String> = ["join", "left", "right", "full", "inner", "cross", "natural", "asof"]
    /// The words between CREATE and TABLE of a table with a column list.
    private static let tableWords: Set<String> = ["or", "replace", "local", "global", "temp", "temporary", "volatile", "transient", "hybrid", "iceberg",
                                                  "event", "external"]

    static func format(_ sql: String) -> String {
        let source = SnowflakeSource(sql)
        guard !source.tokens.contains(where: \.isUnterminated) else { return sql }
        let script = SnowflakeScript(source: source)
        var output = ""
        var indent = 0
        /// For each open parenthesis: whether its contents went on lines of their own, and the indent outside it.
        var open: [(isBlock: Bool, indent: Int)] = []
        var previous: SnowflakeSource.Token?
        var previousWord: String?
        var statementIndex = 0
        var atStatementStart = true
        /// The statement's first word.
        var verb: String?
        var createsTable = false
        /// A CREATE TABLE's column list may still come: no parenthesis or AS yet.
        var columnListPending = false
        var lineStart = true
        var lastEnd = 0
        /// Comments on lines of their own before the statement to come, which stay with it.
        var commentsAbove = false
        /// Tokens up to this index went out as written, with the block they're in.
        var writtenThrough = -1
        var code: [SnowflakeSource.Token] = []

        func newline() {
            while output.last == " " { output.removeLast() }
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
        func trimEnd() {
            while output.last == " " || output.last == "\n" { output.removeLast() }
        }
        func endStatement() {
            statementIndex += 1
            atStatementStart = true
            open.removeAll()
            indent = 0
            verb = nil
            createsTable = false
            columnListPending = false
        }

        for (index, token) in source.tokens.enumerated() where index > writtenThrough {
            if token.kind == .comment {
                let text = source.text(of: token)
                let ownLine = output.isEmpty || source.text(NSRange(location: lastEnd, length: token.location - lastEnd)).contains(where: \.isNewline)
                if atStatementStart, ownLine {
                    // Above the statement to come: a blank line before the first, then each on its own line.
                    if !output.isEmpty {
                        trimEnd()
                        output += commentsAbove ? "\n" : "\n\n"
                    }
                    commentsAbove = true
                    lineStart = true
                } else if ownLine {
                    newline()
                }
                emit(text, spaced: true)
                if !text.hasPrefix("/*") { newline() }
                lastEnd = token.end
                continue
            }
            if statementIndex < script.statements.count, index == script.statements[statementIndex].tokens.lowerBound, atStatementStart {
                if !output.isEmpty {
                    trimEnd()
                    output += commentsAbove ? "\n" : "\n\n"
                }
                commentsAbove = false
                lineStart = true
                let statement = script.statements[statementIndex]
                if statement.isBlock || statement.tokens.contains(where: { script.inBlock[$0] }) {
                    // A block, or a statement that holds one, as written.
                    output += source.text(NSRange(location: statement.range.location, length: statement.end - statement.range.location))
                    lineStart = false
                    writtenThrough = statement.semicolon.map { semicolon in source.tokens.lastIndex { $0.location == semicolon } ?? statement.tokens.upperBound }
                        ?? statement.tokens.upperBound
                    lastEnd = statement.end
                    previous = nil
                    previousWord = nil
                    code.removeAll()
                    endStatement()
                    continue
                }
            }
            let word = source.word(token)
            // A VARIANT path's words (after `:` or `.`) and names stay as written; keywords go in capitals.
            let isPath = source.isMark(previous, ":") || source.isMark(previous, ".")
            let isKeyword = word.map { SnowflakeVocabulary.keywords.contains($0) || SnowflakeVocabulary.typeNames.contains($0) } ?? false
            let text = isKeyword && !isPath ? source.text(of: token).uppercased() : source.text(of: token)
            let depthIsTop = open.isEmpty || open.last?.isBlock == true
            if let word, depthIsTop, !atStatementStart, !isPath {
                let startsJoin = joins.contains(word) && !(previousWord.map(joins.contains) ?? false) && previousWord != "outer"
                let isClause = clauses.contains(word)
                    && !(word == "values" && (previousWord == "default" || previousWord == "from" || verb != "insert"))
                    && !(word == "from" && (previousWord == "delete" || previousWord == "distinct"))
                    && !(word == "set" && verb != "update")
                    && !(word == "group" && previousWord == "within")
                if isClause || startsJoin || (word == "select" && previousWord != "(") {
                    newline()
                }
            }
            if source.isMark(token, ")") {
                let closing = open.popLast()
                if closing?.isBlock == true {
                    indent = closing?.indent ?? 0
                    newline()
                }
                emit(text, spaced: false)
            } else if source.isMark(token, "(") {
                let next = source.tokens[(index + 1)...].first { $0.kind != .comment }
                let startsSubquery = next.map { source.isWord($0, "select") || source.isWord($0, "with") } ?? false
                let isColumnList = columnListPending && open.isEmpty
                if open.isEmpty { columnListPending = false }
                emit(text, spaced: !isCall(code, source: source) && !source.isMark(previous, "(") && !source.isMark(previous, "::"))
                if startsSubquery || isColumnList {
                    open.append((true, indent))
                    indent += 1
                    newline()
                } else {
                    open.append((false, indent))
                }
            } else if source.isMark(token, ",") || source.isMark(token, ";") || source.isMark(token, ".") || source.isMark(token, ":")
                        || source.isMark(token, "::") || source.isMark(token, "]") || source.isMark(token, "}") {
                emit(text, spaced: false)
                if source.isMark(token, ",") && createsTable && open.count == 1 && open[0].isBlock { newline() }
            } else if source.isMark(token, "[") {
                // An element's index goes right after what it indexes (`v[0]`); an array written out takes a space.
                let indexes = previous.map { token in
                    token.kind == .quoted || token.kind == .variable || token.kind == .bind || source.isMark(token, ")") || source.isMark(token, "]")
                        || (token.kind == .word && !(source.word(token).map(SnowflakeVocabulary.keywords.contains) ?? false))
                } ?? false
                emit(text, spaced: !indexes && !source.isMark(previous, "(") && !source.isMark(previous, "["))
            } else {
                let glued = source.isMark(previous, ".") || source.isMark(previous, "(") || source.isMark(previous, ":") || source.isMark(previous, "::")
                    || source.isMark(previous, "[") || source.isMark(previous, "{")
                emit(text, spaced: !glued)
            }
            if atStatementStart {
                verb = word
                if word == "create" {
                    createsTable = isCreateTable(after: index, source: source)
                    columnListPending = createsTable
                }
            } else if word == "as", open.isEmpty {
                columnListPending = false
            }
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
                    endStatement()
                }
            }
        }
        trimEnd()
        return output
    }

    /// Whether a parenthesis after these tokens calls something (a function, a cast, a type's arguments, a procedure),
    /// so no space goes before it; one after a table's name (`INSERT INTO t (a)`, `REFERENCES t (id)`) or a keyword (IN,
    /// VALUES, AS, OVER) has one.
    private static func isCall(_ code: [SnowflakeSource.Token], source: SnowflakeSource) -> Bool {
        guard let last = code.last, last.kind == .word || last.kind == .quoted else { return false }
        if last.kind == .word, let word = source.word(last), SnowflakeVocabulary.keywords.contains(word) {
            return SnowflakeFunctions.isFunction(word) || SnowflakeVocabulary.typeNames.contains(word)
                || ["cast", "try_cast", "identifier", "table", "flatten"].contains(word)
        }
        var before = code.count - 2
        while before >= 1, source.isMark(code[before], ".") { before -= 2 }
        guard before >= 0, let word = source.word(code[before]) else { return true }
        return !["into", "table", "exists", "on", "references", "view", "join", "update", "from", "as", "using"].contains(word)
    }

    /// Whether the statement starting at a CREATE makes a table that may have a column list: `CREATE [OR REPLACE]
    /// [TRANSIENT | TEMPORARY | HYBRID…] TABLE`.
    private static func isCreateTable(after index: Int, source: SnowflakeSource) -> Bool {
        for token in source.tokens[(index + 1)...] where token.kind != .comment {
            guard let word = source.word(token) else { return false }
            if word == "table" { return true }
            guard tableWords.contains(word) else { return false }
        }
        return false
    }
}
