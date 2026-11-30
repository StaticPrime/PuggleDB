import Foundation

/// T-SQL’s syntax: `[names]`, `N'…'` literals, `@variables`, `GO` batches, statements whose semicolons are optional,
/// read-only checks, formatting and completions.
extension SQLServerDialect {
    public func quoteIdentifier(_ name: String) -> String {
        TSQLText.quoteIdentifier(name)
    }

    public func qualifiedName(_ object: RelationalObjectRef) -> String {
        TSQLText.qualifiedName(object)
    }

    public func stringLiteral(_ text: String) -> String {
        TSQLText.stringLiteral(text)
    }

    public func typedLiteral(_ text: String?, type: RelationalColumnType) -> String {
        TSQLText.typedLiteral(text, type: type)
    }

    public func tokens(in text: String) -> [RelationalToken] {
        TSQLTokenClassifier.tokens(in: text)
    }

    public func statements(in script: String) -> [SQLStatement] {
        TSQLStatements.statements(in: script)
    }

    public func statement(at location: Int, in script: String) -> SQLStatement? {
        TSQLStatements.statement(at: location, in: script)
    }

    public func batches(in script: String) throws -> [RelationalBatch] {
        try SQLServerScript(script).batches.map(\.relational)
    }

    public func batch(at location: Int, in script: String) -> RelationalBatch? {
        (try? SQLServerScript(script))?.batch(at: location)?.relational
    }

    public func parameterNames(in sql: String) -> [String] {
        TSQLText.parameterNames(in: sql)
    }

    public func prepare(_ sql: String, values: [String: String?]) -> (sql: String, parameters: [RelationalParameter]) {
        TSQLText.prepare(sql, values: values)
    }

    public func changesData(_ sql: String) -> Bool {
        SQLServerStatementSafety.check(script: sql) != nil
    }

    public func readOnlyRefusal(_ sql: String) -> String? {
        SQLServerStatementSafety.check(script: sql)?.message
    }

    public func format(_ sql: String) -> String {
        TSQLFormatter.format(sql)
    }

    public func clauseProblem(in text: String) -> (message: String, range: NSRange)? {
        TSQLText.clauseProblem(in: text)
    }

    public func completions(in text: String, cursor: Int, catalog: RelationalCompletionCatalog) -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        let version = server.flatMap { $0.engineEdition.isCloud ? nil : $0.majorVersion }
        return TSQLCompleter(script: text, cursor: cursor, catalog: catalog, majorVersion: version).completions()
    }
}
