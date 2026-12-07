import Foundation

/// Redshift's table queries for the shared code: filters, sorting, paging, row changes found by the declared key or, for a
/// table without one, by every value a row had (each UPDATE and DELETE must change exactly one row), INSERTs, and
/// BEGIN/COMMIT/ROLLBACK. Every value is written by `RedshiftLiterals`.
extension RedshiftDialect {
    /// Comparisons, LIKE and ILIKE, contains, starts and ends with, regular expressions (`~`, and REGEXP_COUNT ignoring
    /// case), IN, BETWEEN, NULL checks, true and false, and custom SQL.
    public var conditionOperators: [RelationalConditionOperator] { RedshiftConditionWriter.operators }

    /// A page of rows: `SELECT * FROM public.orders WHERE … ORDER BY … LIMIT n OFFSET m`, ordered by the filter bar's
    /// ORDER BY, then the key's columns it doesn't name (with neither, in Redshift's order).
    public func pageSQL(_ query: RelationalTableQuery, offset: Int, limit: Int, identity: [String]) -> String {
        RedshiftTableQuerySQL(dialect: self).page(query, offset: offset, limit: limit, identity: identity)
    }

    public func countSQL(_ query: RelationalTableQuery) -> String { RedshiftTableQuerySQL(dialect: self).count(query) }

    public func selectSQL(_ query: RelationalTableQuery) -> String { RedshiftTableQuerySQL(dialect: self).select(query) }

    public func whereClause(_ root: RelationalConditionGroup, types: [String: RelationalColumnType]) -> String {
        RedshiftConditionWriter(dialect: self, types: RelationalColumnTypes(types)).whereClause(root)
    }

    public func whereClause(_ root: RelationalConditionGroup, types: RelationalColumnTypes) -> String {
        RedshiftConditionWriter(dialect: self, types: types).whereClause(root)
    }

    public func orderByClause(_ sort: [RelationalSortColumn]) -> String {
        RedshiftConditionWriter(dialect: self, types: RelationalColumnTypes()).orderBy(sort)
    }

    public func selectList(_ columns: [RelationalSelectColumn]) -> [String] {
        RedshiftConditionWriter(dialect: self, types: RelationalColumnTypes()).selectList(columns)
    }

    public func readConditions(_ whereClause: String) -> RelationalConditionGroup { RedshiftConditionReader(dialect: self).conditions(whereClause) }

    public func readSort(_ orderBy: String) -> [RelationalSortColumn] { RedshiftConditionReader(dialect: self).sort(orderBy) }

    /// Deletes, then updates (each followed by a SELECT of the row as stored when it's found by its key), then inserts
    /// (each followed by one when the row's key is known). A table without a key finds rows by every value they had when
    /// each of its columns compares exactly, and takes new rows only otherwise (`RedshiftRowFinding`).
    public func rowChangeStatements(_ changes: RelationalRowChanges, table: RelationalTableDetails, literals: Bool) throws
        -> [(sql: String, parameters: [RelationalParameter])] {
        try RedshiftRowChangeStatements(changes: changes, table: table, literals: literals, dialect: self).statements()
    }

    /// Multi-row INSERTs as `RedshiftInsertWriter` writes them, each value in Redshift's literals, at most `rowsPerStatement`
    /// rows and about 4 MB of SQL to a statement, each ending in a semicolon. A row that makes a statement of 16 MB or
    /// more by itself, which Redshift refuses, gets a statement of its own, for Redshift to refuse in its own words.
    public func insertStatements(into table: RelationalObjectRef, columns: [RelationalColumn], rows: [RelationalRow], rowsPerStatement: Int) -> [String] {
        guard !columns.isEmpty else { return [] }
        var writer = RedshiftInsertWriter(into: table, columns: columns, dialect: self, maxRows: rowsPerStatement)
        var statements: [String] = []
        for row in rows {
            do {
                if let statement = try writer.add(row) { statements.append(statement + ";") }
            } catch {
                if let statement = writer.finish() { statements.append(statement + ";") }
                statements.append("INSERT INTO " + qualifiedName(table) + " (" + columns.map { quoteIdentifier($0.name) }.joined(separator: ", ")
                    + ") VALUES " + writer.tuple(row) + ";")
            }
        }
        if let statement = writer.finish() { statements.append(statement + ";") }
        return statements
    }

    public var transactionVerbs: (begin: String, commit: String, rollback: String) { ("BEGIN", "COMMIT", "ROLLBACK") }
}
