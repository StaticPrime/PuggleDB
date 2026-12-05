import Foundation

// SQLite's SQL syntax for the shared relational code.

extension SQLiteDialect {
    /// A name bare when SQLite reads it back unchanged, otherwise in double quotes: `orders`, `"Order Lines"`, `"order"`.
    public func quoteIdentifier(_ name: String) -> String { SQLiteNames.quoted(name) }

    /// `database.name`, each quoted as needed (`main.orders`, `"my db"."Order Lines"`): an object's schema name always
    /// leads, since a name alone finds a `temp` object of that name first. The name alone without a database.
    public func qualifiedName(_ object: RelationalObjectRef) -> String { SQLiteNames.qualified(object.database, object.name) }

    /// `'it''s'`; a NUL joined in with `char(0)`.
    public func stringLiteral(_ text: String) -> String { SQLiteNames.literal(text) }

    /// A value written for SQL by its column's type: numbers bare in a numeric column (infinities as `9e999`), booleans as
    /// 1 and 0, `0x…` as a blob literal in a BLOB column (and a JSONB one, which takes other text through `jsonb()`),
    /// everything else a string literal SQLite's affinity converts. `NULL` for nil.
    public func typedLiteral(_ text: String?, type: RelationalColumnType) -> String { SQLiteLiterals.literal(text, type: type) }

    // MARK: Coloring, statements and batches

    /// The text's tokens for coloring, comments included: keywords, names, functions, types, strings and blobs,
    /// numbers, parameters, operators and punctuation.
    public func tokens(in text: String) -> [RelationalToken] {
        SQLiteTokenClassifier.tokens(in: SQLiteSource(text))
    }

    /// The statements of a script: split at semicolons outside strings, quoted names and comments, a CREATE TRIGGER's
    /// BEGIN … END kept whole. Ranges leave out comments before a statement and its semicolon.
    public func statements(in script: String) -> [SQLStatement] {
        SQLiteScript(script).sqlStatements
    }

    /// The statement ⌘↩ runs without a selection: the one the cursor is in, or the one just before it on its line (only
    /// spaces, its semicolon and a comment between), or just after it when only spaces come between; nil elsewhere.
    public func statement(at location: Int, in script: String) -> SQLStatement? {
        let split = SQLiteScript(script)
        guard let index = split.statementIndex(at: location) else { return nil }
        return split.sqlStatements[index]
    }

    /// The script's statements, each a batch of its own (they run one at a time, on one connection, so a transaction
    /// begun in one goes on into the next), with lines counted from the script's start.
    public func batches(in script: String) throws -> [RelationalBatch] {
        SQLiteScript(script).sqlStatements.map { RelationalBatch(text: $0.text, range: $0.range, startLine: $0.line) }
    }

    /// The batch Run Batch runs: the statement at the cursor, as `statement(at:in:)` finds it; nil where there's none.
    public func batch(at location: Int, in script: String) -> RelationalBatch? {
        guard let statement = statement(at: location, in: script) else { return nil }
        return RelationalBatch(text: statement.text, range: statement.range, startLine: statement.line)
    }

    // MARK: Parameters

    /// The parameters the SQL uses, in order of first use: `?` and `?NNN` as `?1`, `?2`… (SQLite's numbers, counted on
    /// from one statement to the next), and `:name`, `@name` and `$name` as written, each once.
    public func parameterNames(in sql: String) -> [String] {
        SQLiteScript(sql).parameterNames
    }

    /// The SQL as it is (SQLite takes every kind of parameter), with a value for each number up to the largest `?n`
    /// (the value given for "?n"), then each named parameter (the value given for ":name", else for "name"). Whole
    /// numbers go as INTEGERs, the rest as text for SQLite's affinity to convert.
    public func prepare(_ sql: String, values: [String: String?]) -> (sql: String, parameters: [RelationalParameter]) {
        (sql, SQLiteScript(sql).parameters(values: values))
    }

    // MARK: Changing data

    /// Whether the SQL may change a database file: what a read-only connection refuses. Transactions, ATTACH and
    /// DETACH, a connection's own PRAGMA settings and temporary objects don't count.
    public func changesData(_ sql: String) -> Bool {
        SQLiteScript(sql).readOnlyRefusal != nil
    }

    /// The sentence a read-only connection refuses the SQL with ("This connection is read-only, so it can’t run
    /// UPDATE."); nil when it only reads.
    public func readOnlyRefusal(_ sql: String) -> String? {
        SQLiteScript(sql).readOnlyRefusal
    }

    // MARK: Formatting, filters and completions

    /// The SQL laid out clause by clause, keywords in capitals; names, literals and comments as written.
    public func format(_ sql: String) -> String {
        SQLiteFormatter.format(sql)
    }

    /// Why a filter bar's WHERE or ORDER BY text can't be sent: an unclosed string, name or comment, a comment to the
    /// line's end, a semicolon, or a parenthesis that doesn't pair; nil when it may be sent.
    public func clauseProblem(in text: String) -> (message: String, range: NSRange)? {
        SQLiteScript.clauseProblem(in: text)
    }

    /// Completions at `cursor` from the catalog and the statement: statement words, tables and views, a database's
    /// objects, columns by table or alias, PRAGMAs, functions and clause words; and the tables whose columns the catalog
    /// still has to read.
    public func completions(in text: String, cursor: Int, catalog: RelationalCompletionCatalog)
        -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        SQLiteCompleter(script: text, cursor: cursor, catalog: catalog).completions()
    }
}
