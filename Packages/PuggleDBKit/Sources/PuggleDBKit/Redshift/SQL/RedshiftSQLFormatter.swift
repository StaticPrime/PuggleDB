import Foundation

/// Amazon Redshift's SQL laid out: keywords and type names in capitals; each clause (FROM, WHERE, GROUP BY, HAVING,
/// QUALIFY, ORDER BY, LIMIT, joins, set operations, an INSERT's VALUES, an UPDATE's SET) on a line of its own;
/// subqueries indented on lines of their own; a CREATE TABLE's columns and constraints one to a line, and its
/// DISTSTYLE, DISTKEY, SORTKEY, ENCODE and BACKUP each on a line after them; statements apart by a blank line, with the
/// comments above each kept with it. Names, literals, comments, dollar-quoted bodies and the words after a dot (a
/// SUPER path's among them) stay as written.
///
/// Only white space and the case of keywords change: text whose layout would read as other tokens, and text with an
/// unclosed quote, body or comment, comes back as it was.
enum RedshiftSQLFormatter {
    private static let clauses: Set<String> = ["from", "where", "group", "having", "qualify", "order", "limit", "union", "intersect", "except", "minus",
                                               "values", "set"]
    private static let joins: Set<String> = ["join", "left", "right", "full", "inner", "cross", "natural"]
    /// The words between CREATE and TABLE of a table with a column list.
    private static let tableWords: Set<String> = ["local", "temp", "temporary", "external"]
    /// A table's attributes after its column list, each on a line of its own.
    private static let tableAttributes: Set<String> = ["diststyle", "distkey", "sortkey", "compound", "interleaved", "encode", "backup"]

    static func format(_ sql: String) -> String {
        let source = RedshiftSQLSource(sql)
        guard !source.tokens.contains(where: \.isUnterminated) else { return sql }
        let script = RedshiftSQLScript(source: source)
        let output = layout(script, kinds: RedshiftSQLClassifier.kinds(in: script))
        return sameTokens(source, RedshiftSQLSource(output)) ? output : sql
    }

    /// Whether two texts read as the same tokens, words compared without their case.
    private static func sameTokens(_ lhs: RedshiftSQLSource, _ rhs: RedshiftSQLSource) -> Bool {
        guard lhs.tokens.count == rhs.tokens.count else { return false }
        return zip(lhs.tokens, rhs.tokens).allSatisfy { left, right in
            guard left.kind == right.kind else { return false }
            if left.kind == .word { return lhs.word(left) == rhs.word(right) }
            return lhs.text(of: left) == rhs.text(of: right)
        }
    }

    private static func layout(_ script: RedshiftSQLScript, kinds: [RelationalTokenKind]) -> String {
        let source = script.source
        var output = ""
        var indent = 0
        /// For each open parenthesis: whether its contents went on lines of their own, and the indent outside it.
        var open: [(isBlock: Bool, indent: Int)] = []
        var previous: RedshiftSQLSource.Token?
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
        var code: [RedshiftSQLSource.Token] = []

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

        for (index, token) in source.tokens.enumerated() {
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
            if atStatementStart, statementIndex < script.statements.count, index == script.statements[statementIndex].tokens.lowerBound {
                if !output.isEmpty {
                    trimEnd()
                    output += commentsAbove ? "\n" : "\n\n"
                }
                commentsAbove = false
                lineStart = true
            }
            let word = source.word(token)
            let afterDot = source.isMark(previous, ".")
            let capitalized = (kinds[index] == .keyword || kinds[index] == .type) && !afterDot
            let text = capitalized ? source.text(of: token).uppercased() : source.text(of: token)
            let depthIsTop = open.isEmpty || open.last?.isBlock == true
            if let word, depthIsTop, !atStatementStart, !afterDot, kinds[index] == .keyword {
                let startsJoin = joins.contains(word) && !(previousWord.map(joins.contains) ?? false) && previousWord != "outer"
                let isClause = clauses.contains(word)
                    && !(word == "values" && (previousWord == "default" || verb != "insert"))
                    && !(word == "from" && (previousWord == "delete" || previousWord == "distinct" || ["show", "vacuum", "revoke", "copy", "unload"].contains(verb ?? "")))
                    && !(word == "set" && verb != "update")
                    && !(word == "group" && previousWord == "within")
                let isAttribute = createsTable && open.isEmpty && !columnListPending && tableAttributes.contains(word)
                    && previousWord != "compound" && previousWord != "interleaved"
                if isClause || startsJoin || isAttribute || (word == "select" && previousWord != "(") {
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
            } else if source.isMark(token, ",") || source.isMark(token, ";") || source.isMark(token, ".") || source.isMark(token, "::")
                        || source.isMark(token, "]") || source.isMark(token, "}") {
                emit(text, spaced: false)
                if source.isMark(token, ",") && createsTable && open.count == 1 && open[0].isBlock { newline() }
            } else if source.isMark(token, "[") {
                // An element's index goes right after what it indexes (`items[0]`); an array written out takes a space.
                let indexes = previous.map { token in
                    token.kind == .quoted || source.isMark(token, ")") || source.isMark(token, "]")
                        || (token.kind == .word && !(source.word(token).map(RedshiftSQLVocabulary.keywords.contains) ?? false))
                } ?? false
                emit(text, spaced: !indexes && !source.isMark(previous, "(") && !source.isMark(previous, "["))
            } else {
                // A sign glues to what it signs, never to another operator (two minus signs would start a comment).
                let glued = afterDot || source.isMark(previous, "(") || source.isMark(previous, "::") || source.isMark(previous, "[")
                    || source.isMark(previous, "{") || (token.kind != .operator && isUnarySign(previous, before: code.dropLast(), source: source))
                emit(text, spaced: !glued)
            }
            if atStatementStart {
                verb = word
                if word == "create" {
                    createsTable = isCreateTable(after: index, source: source)
                    columnListPending = createsTable
                }
            } else if open.isEmpty, let word, word == "as" || tableAttributes.contains(word) {
                // CREATE TABLE … AS, with its attributes before AS: no column list.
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
                    statementIndex += 1
                    atStatementStart = true
                    open.removeAll()
                    indent = 0
                    verb = nil
                    createsTable = false
                    columnListPending = false
                }
            }
        }
        trimEnd()
        return output
    }

    /// Whether `sign` is a `+` or `-` before a number or name rather than between two values: at the start, or after an
    /// operator, an opening parenthesis, a comma or a keyword.
    private static func isUnarySign(_ sign: RedshiftSQLSource.Token?, before code: ArraySlice<RedshiftSQLSource.Token>, source: RedshiftSQLSource) -> Bool {
        guard let sign, source.isMark(sign, "-") || source.isMark(sign, "+") else { return false }
        guard let before = code.last else { return true }
        switch before.kind {
        case .operator: return true
        case .punctuation: return source.isMark(before, "(") || source.isMark(before, ",")
        case .word: return source.word(before).map(RedshiftSQLVocabulary.keywords.contains) ?? false
        default: return false
        }
    }

    /// Whether a parenthesis after these tokens calls something (a function, a cast, a type's arguments), so no space
    /// goes before it; one after a table's name (`INSERT INTO t (a)`, `REFERENCES t (id)`) or a keyword (IN, VALUES, AS,
    /// OVER) has one.
    private static func isCall(_ code: [RedshiftSQLSource.Token], source: RedshiftSQLSource) -> Bool {
        guard let last = code.last, last.kind == .word || last.kind == .quoted else { return false }
        if last.kind == .word, let word = source.word(last), RedshiftSQLVocabulary.keywords.contains(word) {
            return RedshiftSQLFunctions.isFunction(word) || RedshiftSQLVocabulary.typeNames.contains(word)
                || ["cast", "try_cast", "convert", "extract", "position", "trim", "substring", "coalesce", "nullif", "left", "right", "identity"]
                    .contains(word)
        }
        var before = code.count - 2
        while before >= 1, source.isMark(code[before], ".") { before -= 2 }
        guard before >= 0, let word = source.word(code[before]) else { return true }
        return !["into", "table", "exists", "on", "references", "view", "join", "update", "from", "as", "using", "key", "distkey", "sortkey"].contains(word)
    }

    /// Whether the statement starting at a CREATE makes a table with a column list: `CREATE [LOCAL] [TEMP | TEMPORARY]
    /// TABLE` or `CREATE EXTERNAL TABLE`.
    private static func isCreateTable(after index: Int, source: RedshiftSQLSource) -> Bool {
        for token in source.tokens[(index + 1)...] where token.kind != .comment {
            guard let word = source.word(token) else { return false }
            if word == "table" { return true }
            guard tableWords.contains(word) else { return false }
        }
        return false
    }
}
