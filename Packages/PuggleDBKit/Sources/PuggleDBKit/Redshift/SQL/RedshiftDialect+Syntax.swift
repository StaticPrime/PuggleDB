import Foundation

/// Amazon Redshift's SQL syntax for the shared code: names folded to lower case (quoted ones too, unless the session
/// keeps their case), strings where a backslash escapes, `$$` bodies, `$1` and `:name` parameters, and one statement
/// to a batch.
extension RedshiftDialect {
    /// A name bare when Redshift reads it back as written (lower case letters, digits, `_` and `$`, not a reserved
    /// word), quoted otherwise: `orders`, `"Order Lines"`, `"user"`.
    public func quoteIdentifier(_ name: String) -> String { RedshiftSQLNames.quoted(name) }

    /// The object's name in its schema, each part quoted as needed: `public.orders`. Without a schema, the name alone.
    public func qualifiedName(_ object: RelationalObjectRef) -> String { RedshiftSQLNames.qualified(object, includingDatabase: false) }

    /// The object's name with its database too, for reading across databases (another database on the cluster, or a
    /// datashare's): `sales.public.orders`.
    public func qualifiedName(_ object: RelationalObjectRef, includingDatabase: Bool) -> String {
        RedshiftSQLNames.qualified(object, includingDatabase: includingDatabase)
    }

    /// `RedshiftLiterals.string`: each quote and each backslash doubled, so no value can end the string early.
    public func stringLiteral(_ text: String) -> String { RedshiftLiterals.string(text) }

    /// `RedshiftLiterals.typed`: a value written with its column's type.
    public func typedLiteral(_ text: String?, type: RelationalColumnType) -> String { RedshiftLiterals.typed(text, type: type) }

    // MARK: Coloring, statements and batches

    /// Keywords, names, functions, types, strings (dollar-quoted bodies among them), numbers, parameters, operators and
    /// comments, read as Redshift reads them: a backslash in a string escapes the character after it.
    public func tokens(in text: String) -> [RelationalToken] {
        RedshiftSQLClassifier.tokens(in: RedshiftSQLScript(text))
    }

    /// The statements as Redshift runs them: split at semicolons outside strings, quoted names and comments. A
    /// procedure's or function's `$$` body is a string, so it stays whole in its CREATE.
    public func statements(in script: String) -> [SQLStatement] {
        RedshiftSQLScript(script).sqlStatements
    }

    public func statement(at location: Int, in script: String) -> SQLStatement? {
        let split = RedshiftSQLScript(script)
        guard let index = split.statementIndex(at: location) else { return nil }
        return split.sqlStatements[index]
    }

    /// One batch per statement. Redshift runs the statements of one request as one transaction block, where CREATE
    /// DATABASE, VACUUM and external tables' DDL fail, and a request can't be longer than 16 MB, which a whole dump
    /// would be.
    public func batches(in script: String) throws -> [RelationalBatch] {
        RedshiftSQLScript(script).sqlStatements.map { RelationalBatch(text: $0.text, range: $0.range, startLine: $0.line) }
    }

    public func batch(at location: Int, in script: String) -> RelationalBatch? {
        guard let statement = statement(at: location, in: script) else { return nil }
        return RelationalBatch(text: statement.text, range: statement.range, startLine: statement.line)
    }

    // MARK: Parameters

    /// `$1` up to the highest position written, then each `:name` once (a PREPARE's own `$1` aren't asked for).
    public func parameterNames(in sql: String) -> [String] {
        RedshiftSQLScript(sql).parameterNames
    }

    /// The statement with its parameters in the order Redshift binds them, each sent as text for Redshift to convert
    /// where it's used: `$1`, `$2`… as written, and each `:name` written as the next number after them.
    public func prepare(_ sql: String, values: [String: String?]) -> (sql: String, parameters: [RelationalParameter]) {
        RedshiftSQLScript(sql).prepared(values: values)
    }

    // MARK: Changing data

    public func changesData(_ sql: String) -> Bool {
        RedshiftSQLSafety.readOnlyRefusal(sql) != nil
    }

    /// Why a read-only connection won't run the script: anything but reading (SELECT without INTO, WITH, VALUES, SHOW,
    /// DESC, EXPLAIN without ANALYZE, cursors' DECLARE, FETCH and CLOSE) and the session's own statements (SET and
    /// RESET of what doesn't make the session writable, transactions, USE, PREPARE of a reading statement). COPY,
    /// UNLOAD, VACUUM, ANALYZE, GRANT, CALL, EXECUTE, every CREATE, ALTER and DROP, and a SELECT of a function that
    /// cancels sessions or changes settings are refused. A script is checked as Redshift reads it, and again as it
    /// would read it with backslashes as plain text and comments that don't nest, so a statement can't hide where one
    /// reading sees a string or a comment.
    public func readOnlyRefusal(_ sql: String) -> String? {
        RedshiftSQLSafety.readOnlyRefusal(sql)
    }

    /// Whether a statement of the SQL can't run inside a transaction block (VACUUM, CREATE and DROP DATABASE, external
    /// tables' DDL, ALTER TABLE APPEND…), commits the one it's in (TRUNCATE…), or begins, commits or ends one itself
    /// (BEGIN, COMMIT…), so no transaction may be open around it. Redshift's own list is `RedshiftDDLTransactions`'.
    public func mustRunOutsideTransactionBlock(_ sql: String) -> Bool {
        RedshiftSQLSafety.mustRunOutsideTransactionBlock(sql)
    }

    // MARK: Formatting, filters and completions

    public func format(_ sql: String) -> String {
        RedshiftSQLFormatter.format(sql)
    }

    public func clauseProblem(in text: String) -> (message: String, range: NSRange)? {
        RedshiftSQLScript.clauseProblem(in: text)
    }

    public func completions(in text: String, cursor: Int, catalog: RelationalCompletionCatalog)
        -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        RedshiftSQLCompleter(script: text, cursor: cursor, catalog: catalog, caseSensitive: isCaseSensitiveIdentifier).completions()
    }

    /// Parameter Info for the call around `cursor`: a built-in function's, or one of the catalog's functions and
    /// procedures (`RedshiftSQLSignatures`), with this session's way of reading quoted names.
    public func parameterInfo(in text: String, cursor: Int, catalog: RelationalCompletionCatalog = RelationalCompletionCatalog()) -> RedshiftSQLSignatureHelp? {
        RedshiftSQLSignatures.signatureHelp(in: text, cursor: cursor, catalog: catalog, caseSensitive: isCaseSensitiveIdentifier)
    }
}
