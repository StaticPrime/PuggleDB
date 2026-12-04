import Foundation

/// MySQL’s SQL for table tabs, the query builder, row editing and plans: LIMIT/OFFSET pages, the builder’s clauses
/// written and read back, row changes by key (or by the whole row with LIMIT 1), and `EXPLAIN FORMAT=JSON` and
/// `EXPLAIN ANALYZE` read into plans.
extension MySQLDialect {
    /// How the session reads quotes and backslashes in the filter bar’s text, from the server’s `sql_mode`
    /// (`ANSI_QUOTES`, `NO_BACKSLASH_ESCAPES`); MySQL’s defaults before connecting.
    var builderMode: MySQLBuilderTokens.Mode {
        var mode = MySQLBuilderTokens.Mode(sqlMode: server?.sqlMode)
        mode.isMariaDB = isMariaDBServer(server)
        return mode
    }

    /// Whether the server has what compares values exactly, `CAST(… AS FLOAT)`, `CAST(… AS DOUBLE)` and the
    /// `utf8mb4_0900_bin` collation, all of which MySQL 8.0.17 added; true before connecting.
    var comparesExactly: Bool { server.map { $0.version >= MySQLVersion(major: 8, minor: 0, patch: 17) } ?? true }

    /// The session’s time zone, which TIMESTAMP values are shown in: its name as the server gives it (`@@time_zone`, or
    /// `@@system_time_zone` for SYSTEM) and the zone of that name; nil for an offset (`+00:00`), which never shows a time
    /// twice, and a name PuggleDB doesn’t know. The system’s zone is named by its abbreviation when the server started
    /// (EST for New York in winter), so it’s the zone that abbreviation usually stands for.
    var sessionTimeZone: (name: String, zone: TimeZone)? {
        guard let server else { return nil }
        let isSystem = server.timeZone.uppercased() == "SYSTEM"
        let name = isSystem ? server.systemTimeZone : server.timeZone
        let usual = isSystem ? TimeZone.abbreviationDictionary[name].flatMap { TimeZone(identifier: $0) } : nil
        guard let zone = usual ?? TimeZone(identifier: name) else { return nil }
        return (name, zone)
    }

    // MARK: The builder

    /// What MySQL can compare, in menu order: the comparisons, LIKE and its contains, starts with and ends with, regular
    /// expressions (`REGEXP`, as the column’s collation compares, and `REGEXP_LIKE(…, 'i')`, ignoring case), IN and
    /// BETWEEN, IS NULL, IS TRUE and IS FALSE, contains for JSON (`JSON_CONTAINS`) and has key (`JSON_CONTAINS_PATH`), and
    /// custom SQL. MySQL has no ILIKE: a column’s collation decides about case.
    public var conditionOperators: [RelationalConditionOperator] {
        [.equals, .notEquals, .less, .lessOrEqual, .greater, .greaterOrEqual, .like, .notLike, .contains, .startsWith, .endsWith,
         .matchesRegex, .matchesRegexIgnoringCase, .isIn, .notIn, .between, .notBetween, .isNull, .isNotNull, .isTrue, .isFalse,
         .containsValue, .hasKey, .custom]
    }

    /// A page of rows: `SELECT … FROM `db`.`t` WHERE … ORDER BY … LIMIT n OFFSET m`, ordered by the filter bar’s ORDER BY,
    /// then the identity columns it doesn’t name, so pages don’t overlap (with neither, in the server’s order).
    /// `identity` is selected too when `columns` leaves it out.
    public func pageSQL(_ query: RelationalTableQuery, offset: Int, limit: Int, identity: [String]) -> String {
        MySQLTableQuerySQL.page(query, offset: offset, limit: limit, identity: identity, mode: builderMode)
    }

    /// `SELECT COUNT(*) AS `count` FROM … WHERE …`.
    public func countSQL(_ query: RelationalTableQuery) -> String {
        MySQLTableQuerySQL.count(query, mode: builderMode)
    }

    /// The whole SELECT without paging, with the filter bar’s WHERE and ORDER BY.
    public func selectSQL(_ query: RelationalTableQuery) -> String {
        MySQLTableQuerySQL.select(query, mode: builderMode)
    }

    /// The builder’s WHERE condition in MySQL: see `MySQLConditionWriter` for how each operator and value is written.
    public func whereClause(_ root: RelationalConditionGroup, types: [String: RelationalColumnType]) -> String {
        whereClause(root, types: RelationalColumnTypes(types))
    }

    /// The same, with the columns’ types told apart scalar by scalar, as MySQL keeps two columns whose names differ only
    /// in how an accent is written.
    public func whereClause(_ root: RelationalConditionGroup, types: RelationalColumnTypes) -> String {
        MySQLConditionWriter(types: types, mode: builderMode, castsToFloat: comparesExactly).whereClause(root)
    }

    /// The ORDER BY list: names quoted as needed, DESC, and NULLs placed with a `column IS NULL` key where MySQL wouldn’t
    /// put them.
    public func orderByClause(_ sort: [RelationalSortColumn]) -> String {
        MySQLConditionWriter(types: [:], mode: builderMode).orderBy(sort)
    }

    /// The columns to show, each once, quoted as needed.
    public func selectList(_ columns: [RelationalSelectColumn]) -> [String] {
        MySQLConditionWriter.selectList(columns)
    }

    /// The builder rows a WHERE clause reads as; what it can’t read becomes custom rows, as written.
    public func readConditions(_ whereClause: String) -> RelationalConditionGroup {
        readConditions(whereClause, types: [:])
    }

    /// The builder rows a WHERE clause reads as, knowing the columns’ types by name: `HEX(column) LIKE …` is a binary
    /// column’s row (LIKE, contains, starts with or ends with on the `0x…` PuggleDB shows) only on a column whose type is
    /// binary, and the SQL as written on any other, or one whose type isn’t known; and a value is the row’s only when
    /// it’s written as the builder writes that column’s values (`data = '0x0A'` stays the four characters it says).
    public func readConditions(_ whereClause: String, types: RelationalColumnTypes) -> RelationalConditionGroup {
        MySQLConditionReader.root(from: whereClause, mode: builderMode, types: types)
    }

    /// The sort columns an ORDER BY list reads as; what it can’t read becomes expressions, as written.
    public func readSort(_ orderBy: String) -> [RelationalSortColumn] {
        MySQLConditionReader.sort(from: orderBy, mode: builderMode)
    }

    /// The builder for WHERE and ORDER BY text typed in the filter bar, keeping `builder`’s rows where the text still
    /// says the same thing: their IDs, their own way of saying it, and the rows that write nothing (switched off,
    /// incomplete) among their neighbors. A section that’s switched off stays as it is. Writing, then reading, gives the
    /// same builder.
    public func reading(_ builder: RelationalQueryBuilder, whereClause: String, orderBy: String) -> RelationalQueryBuilder {
        reading(builder, whereClause: whereClause, orderBy: orderBy, types: [:])
    }

    /// The same, knowing the columns’ types by name, which conditions are read by as `readConditions(_:types:)` reads them.
    public func reading(_ builder: RelationalQueryBuilder, whereClause: String, orderBy: String,
                        types: RelationalColumnTypes) -> RelationalQueryBuilder {
        MySQLBuilderReading.reading(builder, whereClause: whereClause, orderBy: orderBy, mode: builderMode, types: types)
    }

    // MARK: Row changes

    /// The statements that make a tab’s changes, in order (deletes, updates, inserts), each with its `?` parameters (or
    /// literals in their place, for a preview). Rows are found by the row identity; a table without one is changed
    /// optimistically, finding each row by every comparable value its row key holds (give the row key every column’s value
    /// as read) and changing at most one row (`LIMIT 1`). INSERT and UPDATE are each followed by a SELECT that reads the
    /// row back as stored, when it can be found again. Run them inside one transaction (`transactionVerbs`) and roll it
    /// back when one fails or an UPDATE or DELETE didn’t touch exactly one row. See `MySQLRowChangeStatements`. Throws when
    /// a changed row can’t be found by anything, or not for sure (a TIMESTAMP key at a time the session’s zone shows twice).
    public func rowChangeStatements(_ changes: RelationalRowChanges, table: RelationalTableDetails, literals: Bool) throws
        -> [(sql: String, parameters: [RelationalParameter])] {
        try MySQLRowChangeStatements(changes: changes, table: table, literals: literals, comparesExactly: comparesExactly, sessionTimeZone: sessionTimeZone,
                                     isMariaDB: isMariaDBServer(server))
            .statements()
    }

    /// INSERTs of at most `rowsPerStatement` rows each, with literals of the columns’ types that read the same in every
    /// `sql_mode`.
    public func insertStatements(into table: RelationalObjectRef, columns: [RelationalColumn], rows: [RelationalRow], rowsPerStatement: Int) -> [String] {
        MySQLInsertStatements.statements(into: table, columns: columns, rows: rows, rowsPerStatement: rowsPerStatement)
    }

    /// `START TRANSACTION`, `COMMIT` and `ROLLBACK`. In MySQL, START TRANSACTION commits a transaction that’s already open.
    public var transactionVerbs: (begin: String, commit: String, rollback: String) {
        ("START TRANSACTION", "COMMIT", "ROLLBACK")
    }

    // MARK: Plans

    /// The statements that get a plan of one statement, each sent on its own, in order, on one connection with no
    /// transaction open. Estimated: `EXPLAIN FORMAT=JSON` (in the version-2 format on MySQL 8.3 and later, set for the
    /// session around it and put back after), then `SHOW WARNINGS` for the query as the optimizer rewrote it. Actual:
    /// `EXPLAIN ANALYZE` (MySQL 8.0.18 and later), which runs the statement, inside a transaction that’s rolled back so it
    /// changes nothing. The last statements put the connection back, so run them even when an earlier one fails;
    /// `MySQLExplain.explain` does all of this, uses a savepoint when a transaction is already open, and refuses what
    /// can’t be explained safely.
    public func explainScript(for sql: String, analyze: Bool) -> [String] {
        MySQLExplain.script(for: sql, analyze: analyze, server: server, inTransaction: false)
    }

    /// The plan in the results of running `explainScript`: the EXPLAIN result read into a plan (JSON in either version,
    /// the tree EXPLAIN ANALYZE and FORMAT=TREE give, or the traditional table), with the rewritten query and warnings that
    /// `SHOW WARNINGS` gave. Throws a sentence when there’s none.
    public func plan(from results: [RelationalResult], analyze: Bool) throws -> RelationalPlan {
        try MySQLExplain.plan(fromResults: results, isActual: analyze, server: server)
    }
}
