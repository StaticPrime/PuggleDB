import Foundation

/// MySQL’s syntax: `` `names` `` with doubled backticks, string literals whose backslashes depend on `sql_mode`,
/// `@variables`, `?` and `:name` parameters, `DELIMITER` lines, `#` and `-- ` comments, version comments (`/*!80023 … */`),
/// read-only checks, formatting and completions.
///
/// PuggleDB sends MySQL statements one at a time, so **a batch is one statement**: `batches(in:)` returns each statement
/// of a script as a batch of its own, `DELIMITER` lines left out and its delimiter taken off, and `batch(at:in:)` is the
/// statement at the cursor. How strings and double quotes read follows the server’s `sql_mode` when connected
/// (`NO_BACKSLASH_ESCAPES`, `ANSI_QUOTES`), and MySQL’s default before.
///
/// For more than the shared protocol offers, see `MySQLScript` (statements with the delimiter each starts with, for
/// reading a long script in pieces, and the client commands PuggleDB refuses) and `MySQLStatementSafety` (refusals with
/// the refused statement’s range).
extension MySQLDialect {
    /// How the server’s `sql_mode` reads strings and double quotes; MySQL’s default before connecting.
    var syntaxMode: MySQLSyntaxMode {
        var mode = MySQLSyntaxMode(sqlMode: server?.sqlMode ?? "")
        mode.isMariaDB = isMariaDBServer(server)
        return mode
    }

    /// The script options the server’s `sql_mode` calls for.
    public var scriptOptions: MySQLScriptOptions { MySQLScriptOptions(sqlMode: server?.sqlMode ?? "") }

    // MARK: Names and literals

    /// `name` bare when it’s a plain name that isn’t a reserved word, otherwise in backticks with any backtick doubled:
    /// `orders`, `` `Order Lines` ``, `` `order` ``.
    public func quoteIdentifier(_ name: String) -> String {
        MySQLSyntaxText.quoteIdentifier(name)
    }

    /// `database.name`, each part quoted as needed: `shop.orders`, `` `my shop`.`Order Lines` ``; the name alone without
    /// a database. MySQL has no schemas inside a database, so a reference’s database is its qualifier.
    public func qualifiedName(_ object: RelationalObjectRef) -> String {
        MySQLSyntaxText.qualifiedName(object)
    }

    /// A string literal that’s always safe in a statement on this server: `'it''s'`, with backslashes written `\\` unless
    /// the session’s `sql_mode` has `NO_BACKSLASH_ESCAPES`.
    public func stringLiteral(_ text: String) -> String {
        MySQLSyntaxText.stringLiteral(text, backslashEscapes: syntaxMode.backslashEscapes)
    }

    /// A value written with its type: numbers bare, booleans as `1` or `0`, binary as `0x…`, bit strings as `b'…'`, JSON
    /// as `CAST('…' AS JSON)`, spatial values through `ST_GeomFromText`, `NULL`, and everything else as a string literal
    /// MySQL converts to the column’s type.
    public func typedLiteral(_ text: String?, type: RelationalColumnType) -> String {
        MySQLSyntaxText.typedLiteral(text, type: type, backslashEscapes: syntaxMode.backslashEscapes, castsToFloat: comparesExactly,
                                    isMariaDB: isMariaDBServer(server))
    }

    // MARK: Coloring, statements and batches

    /// The text’s tokens for coloring, comments, `DELIMITER` lines and delimiters included: keywords (those that aren’t
    /// reserved only where they’re used as keywords), names, functions, types, variables (a stored program’s parameters
    /// and declared variables too) and parameters.
    public func tokens(in text: String) -> [RelationalToken] {
        MySQLTokenClassifier.tokens(in: MySQLSplit(text, mode: syntaxMode))
    }

    /// The statements of a script, for ⌘↩: split at the delimiter in effect (following `DELIMITER` commands), never
    /// inside strings, comments or a stored program’s compound statements. Ranges leave out the delimiter; `DELIMITER`
    /// lines belong to none.
    public func statements(in script: String) -> [SQLStatement] {
        MySQLSplit(script, mode: syntaxMode).sqlStatements
    }

    /// The statement ⌘↩ runs without a selection: the one the cursor is in, or the one just before it on its line (only
    /// spaces, its delimiter and a comment between), or just after it when only spaces come between; nil elsewhere.
    public func statement(at location: Int, in script: String) -> SQLStatement? {
        let split = MySQLSplit(script, mode: syntaxMode)
        guard let index = split.statementIndex(at: location) else { return nil }
        return split.sqlStatements[index]
    }

    /// The script’s statements, each a batch of its own (PuggleDB sends MySQL statements one at a time), for ⇧⌘↩:
    /// `DELIMITER` lines left out, delimiters taken off, lines counted from the script’s start. Throws a sentence
    /// (`MySQLScriptError`) for a client command PuggleDB doesn’t run (`source`, `\!`…) or a `DELIMITER` without a
    /// delimiter.
    public func batches(in script: String) throws -> [RelationalBatch] {
        try MySQLScript(script, options: scriptOptions).statements.map(\.relational)
    }

    /// The batch Run Batch runs: the statement at the cursor, as `statement(at:in:)` finds it; nil where there’s none.
    public func batch(at location: Int, in script: String) -> RelationalBatch? {
        guard let statement = statement(at: location, in: script) else { return nil }
        return RelationalBatch(text: statement.text, range: statement.range, startLine: statement.line)
    }

    // MARK: Parameters

    /// The parameters the SQL uses, in order of first use: `?1`, `?2`… for its `?`s (by position) and `:name` for each
    /// name, once.
    public func parameterNames(in sql: String) -> [String] {
        MySQLSyntaxText.parameterNames(in: sql, mode: syntaxMode)
    }

    /// The SQL with each `:name` written as `?` (MySQL’s prepared statements take parameters by position), and a value
    /// for each `?` in order: `?n` takes the value given for `"?n"`, `:name` for `":name"` (or `"name"`, in any case).
    /// Whole numbers go as BIGINT, other exact numbers as DECIMAL, the rest as text.
    public func prepare(_ sql: String, values: [String: String?]) -> (sql: String, parameters: [RelationalParameter]) {
        MySQLSyntaxText.prepare(sql, values: values, mode: syntaxMode)
    }

    // MARK: Changing data

    /// Whether the SQL may change data, structure, permissions or the server: whatever a read-only connection refuses.
    /// Session settings, transactions and temporary tables don’t count.
    public func changesData(_ sql: String) -> Bool {
        MySQLStatementSafety.check(sql, sqlMode: server?.sqlMode ?? "", isMariaDB: isMariaDBServer(server)) != nil
    }

    /// The sentence a read-only connection refuses the SQL with (“This connection is read-only, so it can’t run
    /// UPDATE.”); nil when it only reads. See `MySQLStatementSafety` for what passes.
    public func readOnlyRefusal(_ sql: String) -> String? {
        MySQLStatementSafety.check(sql, sqlMode: server?.sqlMode ?? "", isMariaDB: isMariaDBServer(server))?.message
    }

    // MARK: Formatting, filters and completions

    /// The SQL laid out clause by clause, subqueries and stored programs’ blocks indented, a table’s columns one to a
    /// line, keywords in capitals; names, literals, comments, `DELIMITER` lines and delimiters as written. Text that
    /// can’t be laid out safely comes back as it was.
    public func format(_ sql: String) -> String {
        MySQLFormatter.format(sql, mode: syntaxMode)
    }

    /// Why a filter bar’s WHERE or ORDER BY text can’t be sent: an unclosed string, name or comment, an unbalanced
    /// parenthesis, a semicolon or a delimiter, a comment to the line’s end, or a word that would start a statement of its
    /// own; nil when it may be sent.
    public func clauseProblem(in text: String) -> (message: String, range: NSRange)? {
        MySQLSyntaxText.clauseProblem(in: text, mode: syntaxMode)
    }

    /// Completions at `cursor` from the catalog and the script: databases, tables and views (of the database a `USE`
    /// before the cursor chose), columns by table or alias, procedures after CALL, variables, functions, types and
    /// keywords, names in backticks where they need them; and the tables whose columns the catalog still has to read.
    public func completions(in text: String, cursor: Int, catalog: RelationalCompletionCatalog) -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        MySQLCompleter(script: text, cursor: cursor, catalog: catalog, mode: syntaxMode, isAurora: server?.isAurora == true).completions()
    }
}

// MARK: Long scripts

/// A long script read a piece at a time (Run SQL File, a restore) splits as it does whole: each piece starts with the
/// delimiter in effect where it starts, so a `DELIMITER //` region cut between two reads keeps its delimiter.
extension MySQLDialect: RelationalResumableBatches {
    /// The statements of `script`, which starts with `state` as its delimiter (nil for `;`), each with the delimiter in
    /// effect where it starts.
    func batches(in script: String, startingIn state: String?) throws -> [(batch: RelationalBatch, state: String?)] {
        var options = scriptOptions
        if let state { options.delimiter = state }
        return try MySQLScript(script, options: options).statements.map { ($0.relational, $0.delimiter) }
    }
}
