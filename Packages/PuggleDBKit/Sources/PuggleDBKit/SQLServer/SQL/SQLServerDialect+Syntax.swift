import Foundation

/// T-SQL’s syntax: `[names]`, `N'…'` literals, `@variables`, `GO` batches, statements whose semicolons are optional,
/// read-only checks, formatting and completions.
extension SQLServerDialect {
    public func quoteIdentifier(_ name: String) -> String {
        fatalError("SQLServerDialect.quoteIdentifier isn't built yet")
    }

    public func qualifiedName(_ object: RelationalObjectRef) -> String {
        fatalError("SQLServerDialect.qualifiedName isn't built yet")
    }

    public func stringLiteral(_ text: String) -> String {
        fatalError("SQLServerDialect.stringLiteral isn't built yet")
    }

    public func typedLiteral(_ text: String?, type: RelationalColumnType) -> String {
        fatalError("SQLServerDialect.typedLiteral isn't built yet")
    }

    public func tokens(in text: String) -> [RelationalToken] {
        fatalError("SQLServerDialect.tokens isn't built yet")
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
        fatalError("SQLServerDialect.parameterNames isn't built yet")
    }

    public func prepare(_ sql: String, values: [String: String?]) -> (sql: String, parameters: [RelationalParameter]) {
        fatalError("SQLServerDialect.prepare isn't built yet")
    }

    public func changesData(_ sql: String) -> Bool {
        fatalError("SQLServerDialect.changesData isn't built yet")
    }

    public func readOnlyRefusal(_ sql: String) -> String? {
        fatalError("SQLServerDialect.readOnlyRefusal isn't built yet")
    }

    public func format(_ sql: String) -> String {
        fatalError("SQLServerDialect.format isn't built yet")
    }

    public func clauseProblem(in text: String) -> (message: String, range: NSRange)? {
        fatalError("SQLServerDialect.clauseProblem isn't built yet")
    }

    public func completions(in text: String, cursor: Int, catalog: RelationalCompletionCatalog) -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        fatalError("SQLServerDialect.completions isn't built yet")
    }
}
