import Foundation

/// Snowflake's SQL syntax for the shared code: names fold to upper case unless quoted, `$$` bodies, Snowflake Scripting
/// blocks, `?` and `:name` parameters.
extension SnowflakeDialect {
    /// A name bare when Snowflake reads it back as written (capitals, digits, `_` and `$`, not a reserved word), quoted
    /// otherwise: `ORDERS`, `"orders"`, `"Order Lines"`.
    public func quoteIdentifier(_ name: String) -> String { SnowflakeNames.quoted(name) }

    /// The object's whole name, database and schema first: `SHOP.PUBLIC.ORDERS`.
    public func qualifiedName(_ object: RelationalObjectRef) -> String { SnowflakeNames.qualified(object) }

    public func stringLiteral(_ text: String) -> String { SnowflakeNames.literal(text) }

    public func typedLiteral(_ text: String?, type: RelationalColumnType) -> String { SnowflakeLiterals.typed(text, type: type) }

    // MARK: Coloring, statements and batches

    public func tokens(in text: String) -> [RelationalToken] {
        SnowflakeTokenClassifier.tokens(in: SnowflakeScript(text))
    }

    /// The statements as Snowflake runs them: split at semicolons outside strings, comments and Snowflake Scripting
    /// blocks, a block being one statement.
    public func statements(in script: String) -> [SQLStatement] {
        SnowflakeScript(script).sqlStatements
    }

    public func statement(at location: Int, in script: String) -> SQLStatement? {
        let split = SnowflakeScript(script)
        guard let index = split.statementIndex(at: location) else { return nil }
        return split.sqlStatements[index]
    }

    /// One batch per statement: Snowflake runs one statement a request.
    public func batches(in script: String) throws -> [RelationalBatch] {
        SnowflakeScript(script).sqlStatements.map { RelationalBatch(text: $0.text, range: $0.range, startLine: $0.line) }
    }

    public func batch(at location: Int, in script: String) -> RelationalBatch? {
        guard let statement = statement(at: location, in: script) else { return nil }
        return RelationalBatch(text: statement.text, range: statement.range, startLine: statement.line)
    }

    // MARK: Parameters

    /// `?1`, `?2`… for `?` placeholders, `:1` and `:name` as written (a Snowflake Scripting block's `:name` is its
    /// variable, not a parameter).
    public func parameterNames(in sql: String) -> [String] {
        SnowflakeScript(sql).parameterNames
    }

    /// The statement with its parameters in the order Snowflake binds them, each sent as text for Snowflake to convert
    /// where it's used: `?` and `:1` as written, `:name` written as `?`.
    public func prepare(_ sql: String, values: [String: String?]) -> (sql: String, parameters: [RelationalParameter]) {
        SnowflakeScript(sql).prepared(values: values)
    }

    // MARK: Changing data

    public func changesData(_ sql: String) -> Bool {
        SnowflakeStatementSafety.readOnlyRefusal(SnowflakeScript(sql)) != nil
    }

    /// Why a read-only connection won't run the script: anything but reading (SELECT, SHOW, DESCRIBE, EXPLAIN, LIST,
    /// GET) and the session's own settings (USE, SET, ALTER SESSION, transactions). CALL, EXECUTE IMMEDIATE, Snowflake
    /// Scripting blocks, PUT, REMOVE, COPY INTO, MERGE and every CREATE are refused.
    public func readOnlyRefusal(_ sql: String) -> String? {
        SnowflakeStatementSafety.readOnlyRefusal(SnowflakeScript(sql))
    }

    // MARK: Formatting, filters and completions

    public func format(_ sql: String) -> String {
        SnowflakeFormatter.format(sql)
    }

    public func clauseProblem(in text: String) -> (message: String, range: NSRange)? {
        SnowflakeScript.clauseProblem(in: text)
    }

    public func completions(in text: String, cursor: Int, catalog: RelationalCompletionCatalog)
        -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        SnowflakeCompleter(script: text, cursor: cursor, catalog: catalog).completions()
    }
}
