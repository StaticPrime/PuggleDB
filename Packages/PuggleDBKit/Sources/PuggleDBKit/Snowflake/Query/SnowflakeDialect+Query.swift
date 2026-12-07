import Foundation

/// Snowflake's table queries for the shared code: filters, sorting, paging, row changes by primary key (each UPDATE and
/// DELETE must change exactly one row), INSERTs, and BEGIN/COMMIT/ROLLBACK.
extension SnowflakeDialect {
    /// Comparisons, LIKE and ILIKE, contains, starts and ends with, regular expressions (RLIKE, and REGEXP_LIKE ignoring
    /// case), IN, BETWEEN, NULL checks, true and false, an array holding a value, an object having a key, and custom SQL.
    public var conditionOperators: [RelationalConditionOperator] {
        [.equals, .notEquals, .less, .lessOrEqual, .greater, .greaterOrEqual, .like, .notLike, .iLike, .notILike, .contains, .startsWith, .endsWith,
         .matchesRegex, .matchesRegexIgnoringCase, .isIn, .notIn, .between, .notBetween, .isNull, .isNotNull, .isTrue, .isFalse, .containsValue,
         .hasKey, .custom]
    }

    /// A page of rows: `SELECT * FROM SHOP.PUBLIC.ORDERS WHERE … ORDER BY … LIMIT n OFFSET m`, ordered by the filter
    /// bar's ORDER BY, then the primary key's columns it doesn't name (with neither, in Snowflake's order).
    public func pageSQL(_ query: RelationalTableQuery, offset: Int, limit: Int, identity: [String]) -> String {
        SnowflakeTableQuerySQL.page(query, offset: offset, limit: limit, identity: identity)
    }

    public func countSQL(_ query: RelationalTableQuery) -> String { SnowflakeTableQuerySQL.count(query) }

    public func selectSQL(_ query: RelationalTableQuery) -> String { SnowflakeTableQuerySQL.select(query) }

    public func whereClause(_ root: RelationalConditionGroup, types: [String: RelationalColumnType]) -> String {
        SnowflakeConditionWriter(types: RelationalColumnTypes(types)).whereClause(root)
    }

    public func whereClause(_ root: RelationalConditionGroup, types: RelationalColumnTypes) -> String {
        SnowflakeConditionWriter(types: types).whereClause(root)
    }

    public func orderByClause(_ sort: [RelationalSortColumn]) -> String { SnowflakeConditionWriter.orderBy(sort) }

    public func selectList(_ columns: [RelationalSelectColumn]) -> [String] { SnowflakeConditionWriter.selectList(columns) }

    public func readConditions(_ whereClause: String) -> RelationalConditionGroup { SnowflakeConditionReader.conditions(whereClause) }

    public func readSort(_ orderBy: String) -> [RelationalSortColumn] { SnowflakeConditionReader.sort(orderBy) }

    /// Deletes, then updates each followed by a SELECT of the row as stored, then inserts (each followed by one when
    /// the row's key is known), finding rows by their primary key; a table without one takes new rows only.
    public func rowChangeStatements(_ changes: RelationalRowChanges, table: RelationalTableDetails, literals: Bool) throws
        -> [(sql: String, parameters: [RelationalParameter])] {
        try SnowflakeRowChangeStatements(changes: changes, table: table, literals: literals).statements()
    }

    public func insertStatements(into table: RelationalObjectRef, columns: [RelationalColumn], rows: [RelationalRow], rowsPerStatement: Int) -> [String] {
        SnowflakeInsertStatements.statements(into: table, columns: columns, rows: rows, rowsPerStatement: rowsPerStatement)
    }

    public var transactionVerbs: (begin: String, commit: String, rollback: String) { ("BEGIN", "COMMIT", "ROLLBACK") }
}
