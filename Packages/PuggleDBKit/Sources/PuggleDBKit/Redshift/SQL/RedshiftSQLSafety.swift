import Foundation

/// What a read-only Amazon Redshift connection refuses before it's sent, and which statements must run outside a
/// transaction block.
///
/// **Read-only.** Only these read, and run: SELECT, WITH … SELECT and VALUES (without INTO and without a call to a
/// function that acts: `PG_CANCEL_BACKEND`, `PG_TERMINATE_BACKEND`, `SET_CONFIG`, the `CHANGE_…_PRIORITY` functions and
/// `REBOOT_CLUSTER`), every SHOW, DESC DATASHARE and DESC IDENTITY PROVIDER, EXPLAIN (which runs nothing), and the
/// session's own statements: BEGIN, START TRANSACTION, COMMIT, END, ROLLBACK, ABORT, SET, RESET, USE, LOCK, DECLARE of a
/// query that reads, FETCH, CLOSE, PREPARE of one that reads, and DEALLOCATE.
///
/// Everything else is refused: INSERT, UPDATE, DELETE, MERGE, TRUNCATE, COPY, UNLOAD (it writes to S3), VACUUM, ANALYZE
/// (and ANALYZE COMPRESSION, which locks the table), CREATE (temporary tables too), ALTER, DROP, GRANT, REVOKE, COMMENT,
/// REFRESH MATERIALIZED VIEW, ATTACH and DETACH of policies, CANCEL, CALL and EXECUTE (whose work can't be seen
/// beforehand), and statements PuggleDB doesn't know. So is what would let a later statement past these checks: READ
/// WRITE transactions, turning `transaction_read_only` or `default_transaction_read_only` off, RESET ALL, and any change
/// to `standard_conforming_strings` but off (PuggleDB reads strings as Redshift does with it off).
///
/// The SQL is read as Redshift reads it and, when it holds a backslash or a `/*`, also with backslashes as plain text
/// and with comments that don't nest: a statement that any reading finds changing something is refused, so none can
/// hide in a string or comment that Redshift ends somewhere else.
enum RedshiftSQLSafety {
    /// The sentence a read-only connection refuses the SQL with, for its first statement that would change something;
    /// nil when every statement only reads or changes only the session.
    static func readOnlyRefusal(_ sql: String) -> String? {
        for reading in readings(of: sql) {
            let script = RedshiftSQLScript(sql, reading: reading)
            for statement in script.statements {
                if let verb = changingVerb(script.codeTokens(of: statement), source: script.source) {
                    return "This connection is read-only, so it can’t run \(verb)."
                }
            }
        }
        return nil
    }

    /// Whether a statement of the SQL must run outside a transaction block: one Redshift runs only on its own, or one
    /// that commits the transaction it's in, as the DDL area's runner sends them (`RedshiftDDLTransactions`), or one
    /// that begins, commits or ends a transaction itself (BEGIN, START TRANSACTION, COMMIT, END, ROLLBACK, ABORT).
    static func mustRunOutsideTransactionBlock(_ sql: String) -> Bool {
        let script = RedshiftSQLScript(sql)
        return script.statements.contains { statement in
            if transactionStatement(script.codeTokens(of: statement), source: script.source) != nil { return true }
            let text = script.source.text(statement.range)
            return RedshiftDDLTransactions.runsAlone(text) || RedshiftDDLTransactions.commitsOnItsOwn(text)
        }
    }

    /// The statement that begins, commits or ends a transaction the SQL starts with, as Redshift names it: BEGIN, START
    /// TRANSACTION, COMMIT, END, ROLLBACK or ABORT; nil when its first statement is any other.
    static func transactionStatement(_ sql: String) -> String? {
        let script = RedshiftSQLScript(sql)
        guard let statement = script.statements.first else { return nil }
        return transactionStatement(script.codeTokens(of: statement), source: script.source)
    }

    private static func transactionStatement(_ tokens: [RedshiftSQLSource.Token], source: RedshiftSQLSource) -> String? {
        guard let first = tokens.first.flatMap(source.word) else { return nil }
        if ["begin", "commit", "end", "rollback", "abort"].contains(first) { return first.uppercased() }
        if first == "start", tokens.count > 1, source.isWord(tokens[1], "transaction") { return "START TRANSACTION" }
        return nil
    }

    /// The readings to check the SQL in: Redshift's, and the others where they could split it differently.
    private static func readings(of sql: String) -> [RedshiftSQLSource.Reading] {
        let backslash = sql.utf16.contains(92)
        let comment = sql.contains("/*")
        var readings = [RedshiftSQLSource.Reading.redshift]
        if backslash { readings.append(.init(backslashEscapes: false, nestedComments: true)) }
        if comment { readings.append(.init(backslashEscapes: true, nestedComments: false)) }
        if backslash, comment { readings.append(.init(backslashEscapes: false, nestedComments: false)) }
        return readings
    }

    // MARK: Changing something

    /// The words after CREATE, ALTER, DROP, ATTACH, DETACH and REFRESH that say what they make or change.
    private static let objectWords: Set<String> = [
        "or", "replace", "local", "temporary", "temp", "external", "materialized", "view", "views", "table", "schema", "database", "function",
        "procedure", "user", "group", "role", "datashare", "library", "model", "masking", "rls", "policy", "identity", "provider", "default",
        "privileges", "template", "system", "tablespace",
    ]

    /// The functions a SELECT can call that act rather than read, in lower case.
    private static let actingFunctions: Set<String> = [
        "pg_cancel_backend", "pg_terminate_backend", "set_config", "change_query_priority", "change_session_priority", "change_user_priority",
        "reboot_cluster",
    ]

    /// What a statement that changes something does, in its words ("UPDATE", "CREATE TEMP TABLE", "SELECT … INTO",
    /// "PG_TERMINATE_BACKEND"); nil when it only reads or changes only the session.
    static func changingVerb(_ tokens: [RedshiftSQLSource.Token], source: RedshiftSQLSource) -> String? {
        var index = 0
        while index < tokens.count, source.isMark(tokens[index], "(") { index += 1 }
        guard index < tokens.count else { return nil }
        guard let first = source.word(tokens[index]) else { return source.text(of: tokens[index]) }
        let rest = Array(tokens[index...])
        func word(_ offset: Int) -> String? { offset < rest.count ? source.word(rest[offset]) : nil }
        switch first {
        case "select", "values":
            return queryChange(rest, source: source)
        case "with":
            return withChange(rest, source: source)
        case "show", "desc", "fetch", "close", "deallocate", "lock", "commit", "end", "rollback", "abort", "use":
            return nil
        case "explain":
            var position = 1
            while word(position) == "verbose" { position += 1 }
            guard word(position) == "analyze" || word(position) == "analyse" else { return nil }
            position += 1
            while word(position) == "verbose" { position += 1 }
            return position < rest.count ? changingVerb(Array(rest[position...]), source: source) : nil
        case "begin":
            return readsAndWrites(rest, source: source) ? "BEGIN READ WRITE" : nil
        case "start":
            guard word(1) == "transaction" else { return "START" }
            return readsAndWrites(rest, source: source) ? "START TRANSACTION READ WRITE" : nil
        case "set":
            return settingChange(rest, source: source)
        case "reset":
            guard let name = rest.count > 1 ? source.name(rest[1]) : nil else { return nil }
            if name == "all" { return "RESET ALL" }
            return ["transaction_read_only", "default_transaction_read_only", "standard_conforming_strings"].contains(name) ? "RESET \(name)" : nil
        case "prepare":
            if word(1) == "transaction" { return "PREPARE TRANSACTION" }
            guard let position = topLevelWord("as", in: rest, source: source), position + 1 < rest.count else { return nil }
            return changingVerb(Array(rest[(position + 1)...]), source: source)
        case "declare":
            guard let position = topLevelWord("for", in: rest, source: source), position + 1 < rest.count else { return nil }
            return changingVerb(Array(rest[(position + 1)...]), source: source)
        case "analyze", "analyse":
            return word(1) == "compression" ? "ANALYZE COMPRESSION" : "ANALYZE"
        case "create", "alter", "drop", "attach", "detach", "refresh":
            var words = [first.uppercased()]
            var position = 1
            while let next = word(position), objectWords.contains(next) {
                words.append(next.uppercased())
                position += 1
            }
            return words.joined(separator: " ")
        case "comment":
            return "COMMENT"
        default:
            return first.uppercased()
        }
    }

    /// The first thing a query does that changes something: an INTO (`SELECT … INTO new_table` makes a table) or a call
    /// to a function that acts; nil when it only reads.
    private static func queryChange(_ tokens: [RedshiftSQLSource.Token], source: RedshiftSQLSource) -> String? {
        for (index, token) in tokens.enumerated() {
            if source.isWord(token, "into") { return "SELECT … INTO" }
            guard index + 1 < tokens.count, source.isMark(tokens[index + 1], "("), let name = source.name(token) else { continue }
            if actingFunctions.contains(RedshiftSQLNames.folded(name)) { return name.uppercased() }
        }
        return nil
    }

    /// What a WITH statement changes: in one of its queries (`AS (DELETE …)`) or in the statement after them.
    private static func withChange(_ tokens: [RedshiftSQLSource.Token], source: RedshiftSQLSource) -> String? {
        var index = 1
        if source.isWord(index < tokens.count ? tokens[index] : nil, "recursive") { index += 1 }
        func closing(_ open: Int) -> Int {
            var depth = 0
            for position in open..<tokens.count {
                if source.isMark(tokens[position], "(") { depth += 1 } else if source.isMark(tokens[position], ")") { depth -= 1 }
                if depth == 0 { return position }
            }
            return tokens.count
        }
        while index < tokens.count, tokens[index].kind == .word || tokens[index].kind == .quoted {
            index += 1
            if index < tokens.count, source.isMark(tokens[index], "(") { index = closing(index) + 1 }
            guard index < tokens.count, source.isWord(tokens[index], "as") else { break }
            index += 1
            guard index < tokens.count, source.isMark(tokens[index], "(") else { break }
            let close = closing(index)
            if index + 1 < close, let verb = changingVerb(Array(tokens[(index + 1)..<close]), source: source) { return verb }
            index = close + 1
            guard index < tokens.count, source.isMark(tokens[index], ",") else { break }
            index += 1
        }
        guard index < tokens.count else { return nil }
        return changingVerb(Array(tokens[index...]), source: source)
    }

    /// Whether a transaction's modes, outside parentheses, ask for READ WRITE.
    private static func readsAndWrites(_ tokens: [RedshiftSQLSource.Token], source: RedshiftSQLSource) -> Bool {
        tokens.indices.dropLast().contains { source.isWord(tokens[$0], "read") && source.isWord(tokens[$0 + 1], "write") }
    }

    /// What a SET changes beyond the session's own settings: READ WRITE transactions, the read-only settings turned off,
    /// or strings read another way; nil otherwise.
    private static func settingChange(_ tokens: [RedshiftSQLSource.Token], source: RedshiftSQLSource) -> String? {
        if readsAndWrites(tokens, source: source) { return "SET … READ WRITE" }
        var index = 1
        if index < tokens.count, source.isWord(tokens[index], "session") || source.isWord(tokens[index], "local") { index += 1 }
        guard index < tokens.count, let name = source.name(tokens[index]) else { return nil }
        index += 1
        if index < tokens.count, source.isWord(tokens[index], "to") || source.isMark(tokens[index], "=") { index += 1 }
        let value = tokens[index...].map { token -> String in
            source.stringValue(token).map(RedshiftSQLNames.folded) ?? RedshiftSQLNames.folded(source.text(of: token))
        }
        switch name {
        case "transaction_read_only", "default_transaction_read_only":
            return value.count == 1 && ["on", "true", "yes", "1"].contains(value[0]) ? nil : "SET \(name)"
        case "standard_conforming_strings":
            return value.count == 1 && ["off", "false", "no", "0"].contains(value[0]) ? nil : "SET \(name)"
        default:
            return nil
        }
    }

    /// The position of `word` outside parentheses, after the statement's first word.
    private static func topLevelWord(_ word: String, in tokens: [RedshiftSQLSource.Token], source: RedshiftSQLSource) -> Int? {
        var depth = 0
        for (index, token) in tokens.enumerated().dropFirst() {
            if source.isMark(token, "(") { depth += 1 } else if source.isMark(token, ")") { depth -= 1 }
            if depth == 0, source.isWord(token, word) { return index }
        }
        return nil
    }
}
