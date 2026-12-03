import Foundation

/// T-SQL’s syntax: `[names]`, `N'…'` literals, `@variables`, `GO` batches, statements whose semicolons are optional,
/// read-only checks, formatting and completions.
///
/// For more than the shared protocol offers, see `SQLServerScript` (batches with script variables, included files and
/// lines traced to their files), `SQLServerStatementSafety` (refusals with the refused statement’s range, and procedure
/// calls by name), `SQLServerSignatures` (Parameter Info), `SQLServerTemplates` and `SQLServerSnippets`.
extension SQLServerDialect {
    // MARK: Names and literals

    /// `name` bare when it’s a regular identifier that isn’t a reserved keyword, otherwise bracketed with `]` doubled:
    /// `orders`, `#recent`, `[Order Lines]`, `[order]`.
    public func quoteIdentifier(_ name: String) -> String {
        TSQLText.quoteIdentifier(name)
    }

    /// `name` in brackets whatever it is, `]` doubled, for SQL that writes every name that way: `[orders]`, `[a]]b]`.
    public static func bracketed(_ name: String) -> String {
        SQLServerScriptText.quote(name)
    }

    /// `schema.name`, each part quoted as needed: `dbo.orders`, `[Sales Data].[Order Lines]`; the name alone without a
    /// schema.
    public func qualifiedName(_ object: RelationalObjectRef) -> String {
        TSQLText.qualifiedName(object)
    }

    /// `database.schema.name`, each part quoted as needed, for naming an object in another database: `shop.dbo.orders`.
    /// (Azure SQL Database doesn’t take names in other databases.)
    public func qualifiedName(_ object: RelationalObjectRef, includingDatabase: Bool) -> String {
        TSQLText.qualifiedName(object, includingDatabase: includingDatabase)
    }

    /// A Unicode literal that’s always safe in a statement: `N'it''s'`; a NUL, or a line break right after a backslash,
    /// is joined on as `NCHAR(…)` so the server reads the text back exactly.
    public func stringLiteral(_ text: String) -> String {
        TSQLText.stringLiteral(text)
    }

    /// A value written with its type: numbers bare, bit as `1` or `0`, text as `N'…'`, binary as `0x…`, `NULL`, and other
    /// types cast from text, datetime in a form no date format misreads: `CAST(N'…' AS datetime2(7))`,
    /// `CONVERT(datetime, N'2024-03-01T10:00:00', 126)`.
    public func typedLiteral(_ text: String?, type: RelationalColumnType) -> String {
        TSQLText.typedLiteral(text, type: type)
    }

    // MARK: Coloring, statements and batches

    /// The text’s tokens for coloring, comments, `GO` lines and script commands included: keywords (those that aren’t
    /// reserved only where they’re used as keywords), names, functions, types, declared variables and undeclared
    /// parameters.
    public func tokens(in text: String) -> [RelationalToken] {
        TSQLTokenClassifier.tokens(in: text)
    }

    /// The top-level statements of every batch, for ⌘↩: split where semicolons are optional, compound statements (IF …
    /// ELSE, WHILE, BEGIN … END, TRY … CATCH) whole, a procedure’s, function’s, trigger’s or view’s definition to the
    /// end of its batch. `GO` and script command lines belong to none.
    public func statements(in script: String) -> [SQLStatement] {
        TSQLStatements.statements(in: script)
    }

    /// The statement ⌘↩ runs without a selection: the one the cursor is in, or the one just before it on its line, or
    /// just after it when only spaces come between; nil in the lines between statements.
    public func statement(at location: Int, in script: String) -> SQLStatement? {
        TSQLStatements.statement(at: location, in: script)
    }

    /// The script’s batches for ⇧⌘↩, split at `GO` lines with script variables applied (`SQLServerScript` does the work).
    /// Throws a sentence for a `GO` line that’s wrong, a command PuggleDB doesn’t run, an undefined variable, or `:r`
    /// (which needs `SQLServerScript` with a file reader). Text that starts where a batch starts splits the same way,
    /// its lines counted from its start, so a long file can be read a piece at a time.
    public func batches(in script: String) throws -> [RelationalBatch] {
        try SQLServerScript(script).batches.map(\.relational)
    }

    /// The batch Run Batch runs: the one whose lines hold the cursor, its `GO` line included; nil where there’s none, or
    /// when the script can’t be split (`SQLServerScript` says why).
    public func batch(at location: Int, in script: String) -> RelationalBatch? {
        (try? SQLServerScript(script))?.batch(at: location)?.relational
    }

    // MARK: Parameters

    /// The `@names` the SQL uses without declaring them, in order of first use: not `@@globals`, declared variables, a
    /// module’s parameters or an EXEC’s parameter names.
    public func parameterNames(in sql: String) -> [String] {
        TSQLText.parameterNames(in: sql)
    }

    /// The SQL unchanged (sp_executesql takes `@names` as they are) and its undeclared parameters in order, with their
    /// values by name (with or without `@`, in any case) and the types they’re sent as: int or bigint for whole numbers,
    /// decimal(38, scale) for other exact numbers, nvarchar(max) for the rest.
    public func prepare(_ sql: String, values: [String: String?]) -> (sql: String, parameters: [RelationalParameter]) {
        TSQLText.prepare(sql, values: values)
    }

    // MARK: Changing data

    /// Whether the SQL may change data, structure, permissions or the server: whatever a read-only connection refuses.
    /// Temporary tables and table variables don’t count.
    public func changesData(_ sql: String) -> Bool {
        SQLServerStatementSafety.check(script: sql) != nil
    }

    /// The sentence a read-only connection refuses the SQL with (“This connection is read-only, so it can’t run
    /// UPDATE.”); nil when it only reads. See `SQLServerStatementSafety` for what passes.
    public func readOnlyRefusal(_ sql: String) -> String? {
        SQLServerStatementSafety.check(script: sql)?.message
    }

    // MARK: Formatting, filters and completions

    /// The SQL laid out clause by clause, blocks and subqueries indented, keywords in capitals; anything else, comments
    /// and `GO` lines included, as written. Text that can’t be laid out safely comes back as it was.
    public func format(_ sql: String) -> String {
        TSQLFormatter.format(sql)
    }

    /// Why a filter bar’s WHERE or ORDER BY text can’t be sent: an unclosed string, name or comment, an unbalanced
    /// parenthesis, a semicolon, or a word that would start a statement of its own; nil when it may be sent.
    public func clauseProblem(in text: String) -> (message: String, range: NSRange)? {
        TSQLText.clauseProblem(in: text)
    }

    /// Completions at `cursor` from the catalog and the script: tables, columns by alias, common table expressions,
    /// derived and temporary tables, table variables, three-part names, synonyms, procedures, variables, functions the
    /// server has, types and keywords; and the objects whose columns the catalog still has to read.
    public func completions(in text: String, cursor: Int, catalog: RelationalCompletionCatalog) -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        let version = server.flatMap { $0.engineEdition.isCloud ? nil : $0.majorVersion }
        return TSQLCompleter(script: text, cursor: cursor, catalog: catalog, majorVersion: version).completions()
    }

    /// Parameter Info at `cursor`: the function call or EXEC being typed, and the parameter the cursor is on.
    public func signatureHelp(in text: String, cursor: Int, catalog: RelationalCompletionCatalog = RelationalCompletionCatalog()) -> SQLServerSignatureHelp? {
        SQLServerSignatures.signatureHelp(in: text, cursor: cursor, catalog: catalog)
    }
}
