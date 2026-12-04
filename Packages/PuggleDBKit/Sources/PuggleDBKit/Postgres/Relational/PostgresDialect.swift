import Foundation

/// PostgreSQL’s SQL behind the shared relational protocols, for the shared views PostgreSQL’s windows use: coloring,
/// statements and completions (`RelationalSyntax`), the table tab’s and the builder’s SQL and row changes
/// (`RelationalQueryWriting`), and plans (`RelationalExplaining`). Every member hands over to PostgreSQL’s own code
/// (`PostgresSQL`, `PGTableQuery`, the builder’s `postgres…` writers, `PGRowChanges`, `PGExplainPlan`), so what a shared
/// view writes or reads for PostgreSQL is what PostgreSQL’s code always wrote and read.
///
/// It isn’t a whole `RelationalDialect`: PostgreSQL’s structure changes are still written by the app, and its catalog
/// and explorer are its own until PostgreSQL moves onto the shared models.
public struct PostgresDialect: RelationalSyntax, RelationalQueryWriting, RelationalExplaining {
    public init() {}

    /// How PostgreSQL’s values are shown, compared, checked and edited.
    public var values: any RelationalValueSemantics { Self.valueSemantics }

    /// The value semantics every PostgreSQL view shares.
    public static let valueSemantics: any RelationalValueSemantics = PostgresValueSemantics()

    // MARK: Names and literals

    /// `PostgresSQL.quoteIdentifier`: as it is when PostgreSQL reads it back unchanged, else in double quotes.
    public func quoteIdentifier(_ name: String) -> String {
        PostgresSQL.quoteIdentifier(name)
    }

    /// `schema.name`, each quoted when it needs it, as `PGRelationRef.qualifiedName` writes it; the name alone without a
    /// schema.
    public func qualifiedName(_ object: RelationalObjectRef) -> String {
        object.schema.isEmpty ? quoteIdentifier(object.name) : PGRelationRef(relational: object).qualifiedName
    }

    /// `'it''s'`.
    public func stringLiteral(_ text: String) -> String {
        PGValues.literal(text)
    }

    /// `'42'::integer`, or `NULL`.
    public func typedLiteral(_ text: String?, type: RelationalColumnType) -> String {
        PGValues.typedLiteral(text, typeName: type.name)
    }

    // MARK: Coloring and statements

    /// `PostgresSQL.tokens`, each kind as the shared one of the same name.
    public func tokens(in text: String) -> [RelationalToken] {
        PostgresSQL.tokens(in: text).map { RelationalToken(kind: Self.kind(of: $0.kind), range: $0.range) }
    }

    /// The shared token kind for PostgreSQL’s.
    static func kind(of kind: PostgresSQL.TokenKind) -> RelationalTokenKind {
        switch kind {
        case .keyword: .keyword
        case .identifier: .identifier
        case .quotedIdentifier: .quotedIdentifier
        case .string: .string
        case .number: .number
        case .operator: .operator
        case .punctuation: .punctuation
        case .comment: .comment
        case .function: .function
        case .type: .type
        case .parameter: .parameter
        }
    }

    public func statements(in script: String) -> [SQLStatement] {
        PostgresSQL.statements(in: script)
    }

    /// The statement holding `location`, or the one before it when the cursor is past its semicolon.
    public func statement(at location: Int, in script: String) -> SQLStatement? {
        PostgresSQL.statement(at: location, in: script)
    }

    /// A PostgreSQL script is one batch: the whole of it (none when it’s only white space).
    public func batches(in script: String) throws -> [RelationalBatch] {
        guard !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return [RelationalBatch(text: script, range: NSRange(location: 0, length: (script as NSString).length))]
    }

    public func batch(at location: Int, in script: String) -> RelationalBatch? {
        try? batches(in: script).first
    }

    // MARK: Parameters

    /// `$1` up to the highest position used, then `:name` values and `:"name"` names, in order of first use: the keys
    /// the console asks for them by.
    public func parameterNames(in sql: String) -> [String] {
        let found = PostgresSQL.parameters(in: sql)
        let values = PostgresSQL.numberingNamedParameters(sql).names
        var named: [String] = []
        var identifiers: [String] = []
        for name in found.named {
            if values.contains(name), !named.contains(name) { named.append(name) }
            if !identifiers.contains(name), PostgresSQL.substitutingIdentifierParameters(sql, values: [name: "name"]) != sql { identifiers.append(name) }
        }
        return (0..<found.positional).map { "$\($0 + 1)" } + named.map { ":" + $0 } + identifiers.map { ":\"" + $0 + "\"" }
    }

    /// The SQL as it’s sent: each `:"name"` written in as an identifier (an empty one stays as written), each `:name`
    /// numbered after the statement’s own `$n`, and the values in that order (positional ones without a name).
    public func prepare(_ sql: String, values: [String: String?]) -> (sql: String, parameters: [RelationalParameter]) {
        var identifiers: [String: String] = [:]
        for (key, value) in values {
            let scalars = key.unicodeScalars
            guard scalars.starts(with: ":\"".unicodeScalars), scalars.last == "\"", scalars.count > 3 else { continue }
            if let value, !value.isEmpty { identifiers[String(scalars.dropFirst(2).dropLast())] = value }
        }
        let named = PostgresSQL.substitutingIdentifierParameters(sql, values: identifiers)
        let numbered = PostgresSQL.numberingNamedParameters(named)
        let count = PostgresSQL.parameters(in: named).positional
        var parameters = (0..<count).map { RelationalParameter(value: values["$\($0 + 1)"] ?? nil) }
        parameters += numbered.names.map { RelationalParameter(name: ":" + $0, value: values[":" + $0] ?? nil) }
        return (numbered.sql, parameters)
    }

    // MARK: Checks and layout

    public func changesData(_ sql: String) -> Bool {
        PostgresSQL.changesData(sql)
    }

    public func readOnlyRefusal(_ sql: String) -> String? {
        changesData(sql) ? "The connection is read-only, so a statement that changes data isn’t run on it." : nil
    }

    public func format(_ sql: String) -> String {
        PostgresSQL.format(sql)
    }

    /// An unclosed quote or comment, an unbalanced parenthesis, a semicolon: what keeps a filter bar’s clause from
    /// being sent, as the table tab finds it.
    public func clauseProblem(in text: String) -> (message: String, range: NSRange)? {
        PGTableQuerySQL.problem(in: text).map { ($0.0, $0.1) }
    }

    /// `PostgresSQL.completions`, with the shared catalog read as PostgreSQL’s (its default schemas are the search
    /// path).
    public func completions(in text: String, cursor: Int, catalog: RelationalCompletionCatalog) -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        let found = PostgresSQL.completions(in: text, cursor: cursor, catalog: PostgresSQL.CompletionCatalog(relational: catalog))
        return (found.completions, found.missingColumns.map(\.relational))
    }

    // MARK: Table queries

    /// Every operator: PostgreSQL writes them all.
    public var conditionOperators: [RelationalConditionOperator] {
        RelationalConditionOperator.allCases
    }

    public func pageSQL(_ query: RelationalTableQuery, offset: Int, limit: Int, identity: [String]) -> String {
        Self.tableQuery(query).pageSQL(offset: offset, limit: limit, identity: identity)
    }

    public func countSQL(_ query: RelationalTableQuery) -> String {
        Self.tableQuery(query).countSQL
    }

    public func selectSQL(_ query: RelationalTableQuery) -> String {
        Self.tableQuery(query).selectSQL
    }

    /// The query as PostgreSQL’s table query.
    static func tableQuery(_ query: RelationalTableQuery) -> PGTableQuery {
        PGTableQuery(relation: PGRelationRef(relational: query.object), whereClause: query.whereClause, orderBy: query.orderBy, columns: query.columns)
    }

    /// The builder’s WHERE as PostgreSQL writes it, with each column’s type read back as PostgreSQL’s.
    public func whereClause(_ root: RelationalConditionGroup, types: [String: RelationalColumnType]) -> String {
        RelationalQueryBuilder(root: root).whereClause(types: types.mapValues(PGType.init(relational:)))
    }

    /// The same, with the columns’ types told apart scalar by scalar, as PostgreSQL tells column names apart: of two
    /// columns whose names differ only in how an accent is written, each is written by its own type.
    public func whereClause(_ root: RelationalConditionGroup, types: RelationalColumnTypes) -> String {
        RelationalQueryBuilder(root: root).whereClause(types: PGColumnTypes(relational: types))
    }

    public func orderByClause(_ sort: [RelationalSortColumn]) -> String {
        RelationalQueryBuilder(sort: sort).postgresOrderByClause()
    }

    public func selectList(_ columns: [RelationalSelectColumn]) -> [String] {
        RelationalQueryBuilder(columns: columns).postgresSelectColumns()
    }

    public func readConditions(_ whereClause: String) -> RelationalConditionGroup {
        RelationalQueryBuilder().postgresReading(whereClause: whereClause, orderBy: "").root
    }

    public func readSort(_ orderBy: String) -> [RelationalSortColumn] {
        RelationalQueryBuilder().postgresReading(whereClause: "", orderBy: orderBy).sort
    }

    // MARK: Row changes

    /// `PGRowChanges.statements(for:)`, with the table read back as PostgreSQL’s: deletes, updates and inserts, each
    /// with its values as positional parameters (or written in, with `literals`).
    public func rowChangeStatements(_ changes: RelationalRowChanges, table: RelationalTableDetails, literals: Bool) throws
        -> [(sql: String, parameters: [RelationalParameter])] {
        try PGRowChangeStatements(changes: changes, table: PGTableDetails(relational: table), literals: literals).statements().map { statement in
            (statement.sql, statement.parameters.map { RelationalParameter(value: $0) })
        }
    }

    /// INSERTs as PostgreSQL’s copies write them (`PGRowsText`’s SQL INSERT): numbers and booleans bare, the rest string
    /// literals, each column’s kind read from its type’s OID and name; `rowsPerStatement` rows to a statement.
    public func insertStatements(into table: RelationalObjectRef, columns: [RelationalColumn], rows: [RelationalRow], rowsPerStatement: Int) -> [String] {
        let pgColumns = columns.map(PGColumn.init(relational:))
        let kinds = pgColumns.map(PGRowsTextWriter.kind)
        let name = qualifiedName(table)
        let names = pgColumns.map { quoteIdentifier($0.name) }.joined(separator: ", ")
        let tuples = rows.map { row in
            "(" + kinds.indices.map { index in Self.sqlValue(row.indices.contains(index) ? row[index] : nil, kinds[index]) }.joined(separator: ", ") + ")"
        }
        let size = max(rowsPerStatement, 1)
        return stride(from: 0, to: tuples.count, by: size).map { start in
            "INSERT INTO \(name) (\(names)) VALUES " + tuples[start..<min(start + size, tuples.count)].joined(separator: ", ") + ";"
        }
    }

    /// A value as PostgreSQL’s copied INSERTs write it.
    static func sqlValue(_ value: String?, _ kind: RelationalRowsText.ValueKind) -> String {
        guard let value else { return "NULL" }
        switch kind {
        case .number where RelationalRowsText.isJSONNumber(value): return value
        case .boolean where ["t", "true"].contains(value): return "true"
        case .boolean where ["f", "false"].contains(value): return "false"
        default: return PGValues.literal(value)
        }
    }

    public var transactionVerbs: (begin: String, commit: String, rollback: String) {
        ("BEGIN", "COMMIT", "ROLLBACK")
    }

    // MARK: Plans

    /// `EXPLAIN (FORMAT JSON …)` of the statement, with ANALYZE and BUFFERS when `analyze` is set.
    public func explainScript(for sql: String, analyze: Bool) -> [String] {
        [PGExplainPlan.explainSQL(for: sql, analyze: analyze)]
    }

    /// The plan in EXPLAIN’s result (one row, one column of JSON), as the shared layer describes it.
    public func plan(from results: [RelationalResult], analyze: Bool) throws -> RelationalPlan {
        guard let json = results.last(where: \.hasResultSet)?.rows.first?.first ?? nil else {
            throw DatabaseError.invalidReply(InvalidReplyError(field: "QUERY PLAN"))
        }
        return try PGExplainPlan.parse(json: json).relational
    }
}
