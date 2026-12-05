import Foundation

/// SQLite's SQL for table tabs, the query builder and row editing: LIMIT/OFFSET pages ordered by the rowid or the
/// primary key, the builder's clauses written and read back, and row changes found by the rowid (or a WITHOUT ROWID
/// table's primary key), with the rows read back as stored.
extension SQLiteDialect {
    /// What SQLite can compare, in menu order: the comparisons, LIKE (which ignores the case of ASCII letters) and its
    /// contains, starts with and ends with, IN and BETWEEN, IS NULL, IS TRUE and IS FALSE, has key for JSON
    /// (`json_type`), and custom SQL. SQLite has no ILIKE, no regular expressions without an added REGEXP function, and no
    /// JSON containment operator.
    public var conditionOperators: [RelationalConditionOperator] {
        [.equals, .notEquals, .less, .lessOrEqual, .greater, .greaterOrEqual, .like, .notLike, .contains, .startsWith, .endsWith,
         .isIn, .notIn, .between, .notBetween, .isNull, .isNotNull, .isTrue, .isFalse, .hasKey, .custom]
    }

    /// A page of rows: `SELECT rowid, * FROM main.t WHERE … ORDER BY … LIMIT n OFFSET m`, ordered by the filter bar's
    /// ORDER BY, then the identity columns it doesn't name (with neither, in SQLite's order). The identity is selected
    /// too: the rowid, which `*` leaves out, first, and key columns `columns` leaves out after them.
    public func pageSQL(_ query: RelationalTableQuery, offset: Int, limit: Int, identity: [String]) -> String {
        SQLiteTableQuerySQL.page(query, offset: offset, limit: limit, identity: identity)
    }

    /// `SELECT count(*) FROM … WHERE …`.
    public func countSQL(_ query: RelationalTableQuery) -> String {
        SQLiteTableQuerySQL.count(query)
    }

    /// The whole SELECT without paging, with the filter bar's WHERE and ORDER BY.
    public func selectSQL(_ query: RelationalTableQuery) -> String {
        SQLiteTableQuerySQL.select(query)
    }

    /// The builder's WHERE condition in SQLite: see `SQLiteConditionWriter` for how each operator and value is written.
    public func whereClause(_ root: RelationalConditionGroup, types: [String: RelationalColumnType]) -> String {
        whereClause(root, types: RelationalColumnTypes(types))
    }

    /// The same, with the columns' types told apart scalar by scalar.
    public func whereClause(_ root: RelationalConditionGroup, types: RelationalColumnTypes) -> String {
        SQLiteConditionWriter(types: types).whereClause(root)
    }

    /// The ORDER BY list: names quoted as needed, DESC, NULLS FIRST and NULLS LAST.
    public func orderByClause(_ sort: [RelationalSortColumn]) -> String {
        SQLiteConditionWriter.orderBy(sort)
    }

    /// The columns to show, each once, quoted as needed.
    public func selectList(_ columns: [RelationalSelectColumn]) -> [String] {
        SQLiteConditionWriter.selectList(columns)
    }

    /// The builder rows a WHERE clause reads as; what it can't read becomes custom rows, as written.
    public func readConditions(_ whereClause: String) -> RelationalConditionGroup {
        SQLiteConditionReader.conditions(whereClause)
    }

    /// The sort columns an ORDER BY list reads as; what it can't read becomes expressions, as written.
    public func readSort(_ orderBy: String) -> [RelationalSortColumn] {
        SQLiteConditionReader.sort(orderBy)
    }

    /// The statements that make a tab's changes, in order (deletes, updates, inserts), each with its `?` parameters (or
    /// literals in their place, for a preview): see `SQLiteRowChangeStatements`. Run them inside one transaction
    /// (`transactionVerbs`) and roll it back when one fails or an UPDATE or DELETE didn't touch exactly one row. Throws
    /// when a changed row can't be found, a generated or hidden column is set, or a view has no INSTEAD OF trigger for
    /// the change.
    public func rowChangeStatements(_ changes: RelationalRowChanges, table: RelationalTableDetails, literals: Bool) throws
        -> [(sql: String, parameters: [RelationalParameter])] {
        try SQLiteRowChangeStatements(changes: changes, table: table, literals: literals).statements()
    }

    /// INSERTs of at most `rowsPerStatement` rows each, with literals of the columns' types.
    public func insertStatements(into table: RelationalObjectRef, columns: [RelationalColumn], rows: [RelationalRow], rowsPerStatement: Int) -> [String] {
        SQLiteInsertStatements.statements(into: table, columns: columns, rows: rows, rowsPerStatement: rowsPerStatement)
    }

    /// `BEGIN`, `COMMIT` and `ROLLBACK`. BEGIN waits to lock the file until the transaction first reads or writes, so a
    /// transaction left open in the query editor doesn't keep others from writing until it writes itself.
    public var transactionVerbs: (begin: String, commit: String, rollback: String) {
        ("BEGIN", "COMMIT", "ROLLBACK")
    }
}
