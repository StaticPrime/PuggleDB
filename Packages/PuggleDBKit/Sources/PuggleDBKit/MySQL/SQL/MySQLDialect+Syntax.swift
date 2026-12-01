import Foundation

/// MySQL’s syntax: `` `names` `` with doubled backticks, string literals whose backslashes depend on `sql_mode`,
/// `@variables`, `?` parameters, `DELIMITER` lines, `#` and `-- ` comments, version comments (`/*!80023 … */`),
/// read-only checks, formatting and completions.
extension MySQLDialect {
    public func quoteIdentifier(_ name: String) -> String {
        fatalError("MySQLDialect.quoteIdentifier isn't built yet")
    }

    public func qualifiedName(_ object: RelationalObjectRef) -> String {
        fatalError("MySQLDialect.qualifiedName isn't built yet")
    }

    public func stringLiteral(_ text: String) -> String {
        fatalError("MySQLDialect.stringLiteral isn't built yet")
    }

    public func typedLiteral(_ text: String?, type: RelationalColumnType) -> String {
        fatalError("MySQLDialect.typedLiteral isn't built yet")
    }

    public func tokens(in text: String) -> [RelationalToken] {
        fatalError("MySQLDialect.tokens isn't built yet")
    }

    public func statements(in script: String) -> [SQLStatement] {
        fatalError("MySQLDialect.statements isn't built yet")
    }

    public func statement(at location: Int, in script: String) -> SQLStatement? {
        fatalError("MySQLDialect.statement isn't built yet")
    }

    public func batches(in script: String) throws -> [RelationalBatch] {
        fatalError("MySQLDialect.batches isn't built yet")
    }

    public func batch(at location: Int, in script: String) -> RelationalBatch? {
        fatalError("MySQLDialect.batch isn't built yet")
    }

    public func parameterNames(in sql: String) -> [String] {
        fatalError("MySQLDialect.parameterNames isn't built yet")
    }

    public func prepare(_ sql: String, values: [String: String?]) -> (sql: String, parameters: [RelationalParameter]) {
        fatalError("MySQLDialect.prepare isn't built yet")
    }

    public func changesData(_ sql: String) -> Bool {
        fatalError("MySQLDialect.changesData isn't built yet")
    }

    public func readOnlyRefusal(_ sql: String) -> String? {
        fatalError("MySQLDialect.readOnlyRefusal isn't built yet")
    }

    public func format(_ sql: String) -> String {
        fatalError("MySQLDialect.format isn't built yet")
    }

    public func clauseProblem(in text: String) -> (message: String, range: NSRange)? {
        fatalError("MySQLDialect.clauseProblem isn't built yet")
    }

    public func completions(in text: String, cursor: Int, catalog: RelationalCompletionCatalog) -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        fatalError("MySQLDialect.completions isn't built yet")
    }
}
