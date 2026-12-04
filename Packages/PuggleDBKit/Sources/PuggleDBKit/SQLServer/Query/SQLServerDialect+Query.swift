import Foundation

/// T-SQL for table tabs, the query builder, row editing and plans: OFFSET/FETCH pages, the builder’s clauses written and
/// read back, row changes with OUTPUT, and showplan XML read into plans.
extension SQLServerDialect {
    // MARK: The builder

    /// What T-SQL can compare, in menu order: the comparisons, LIKE and its contains, starts with and ends with, regular
    /// expressions on SQL Server 2025 and Azure SQL Database (`REGEXP_LIKE`), IN and BETWEEN, IS NULL, IS TRUE and IS
    /// FALSE for `bit` columns (written `= 1` and `= 0`), has key for JSON on SQL Server 2022 and later
    /// (`JSON_PATH_EXISTS`), and custom SQL. T-SQL has no ILIKE (a column’s collation decides about case) and nothing
    /// that says “contains this value” for JSON.
    public var conditionOperators: [RelationalConditionOperator] {
        var operators: [RelationalConditionOperator] = [.equals, .notEquals, .less, .lessOrEqual, .greater, .greaterOrEqual, .like, .notLike,
                                                        .contains, .startsWith, .endsWith]
        if supportsRegularExpressions { operators += [.matchesRegex, .matchesRegexIgnoringCase] }
        operators += [.isIn, .notIn, .between, .notBetween, .isNull, .isNotNull, .isTrue, .isFalse]
        if supportsJSONPathExists { operators.append(.hasKey) }
        operators.append(.custom)
        return operators
    }

    /// `REGEXP_LIKE`: SQL Server 2025 and Azure SQL Database.
    var supportsRegularExpressions: Bool {
        guard let server else { return false }
        return (!server.engineEdition.isCloud && server.majorVersion >= 17) || server.isAzureSQLDatabase
    }

    /// `JSON_PATH_EXISTS`: SQL Server 2022 and later, Azure SQL Database and Managed Instance.
    var supportsJSONPathExists: Bool {
        guard let server else { return false }
        return (!server.engineEdition.isCloud && server.majorVersion >= 16) || server.isAzureSQLDatabase || server.isManagedInstance
    }

    /// A page of rows: `SELECT … FROM [dbo].[Orders] WHERE … ORDER BY … OFFSET n ROWS FETCH NEXT m ROWS ONLY`, ordered by
    /// the filter bar’s ORDER BY, then the identity columns it doesn’t name, so pages don’t overlap (by `(SELECT NULL)`
    /// with neither). `identity` is selected too when `columns` leaves it out. It runs in the object’s database.
    public func pageSQL(_ query: RelationalTableQuery, offset: Int, limit: Int, identity: [String]) -> String {
        SQLServerTableQuerySQL.page(query, offset: offset, limit: limit, identity: identity)
    }

    /// `SELECT COUNT_BIG(*) AS [count] FROM … WHERE …`.
    public func countSQL(_ query: RelationalTableQuery) -> String {
        SQLServerTableQuerySQL.count(query)
    }

    /// The whole SELECT without paging, with the filter bar’s WHERE and ORDER BY.
    public func selectSQL(_ query: RelationalTableQuery) -> String {
        SQLServerTableQuerySQL.select(query)
    }

    /// The builder’s WHERE condition in T-SQL: see `SQLServerConditionWriter` for how each operator and value is
    /// written.
    public func whereClause(_ root: RelationalConditionGroup, types: [String: RelationalColumnType]) -> String {
        SQLServerConditionWriter(types: types).whereClause(root)
    }

    /// The ORDER BY list: names quoted as needed, DESC, and NULLs placed with a `CASE WHEN … IS NULL` key where SQL
    /// Server wouldn’t put them.
    public func orderByClause(_ sort: [RelationalSortColumn]) -> String {
        SQLServerConditionWriter(types: [:]).orderBy(sort)
    }

    /// The columns to show, each once, quoted as needed.
    public func selectList(_ columns: [RelationalSelectColumn]) -> [String] {
        SQLServerConditionWriter.selectList(columns)
    }

    /// The builder rows a WHERE clause reads as; what it can’t read becomes custom rows, as written.
    public func readConditions(_ whereClause: String) -> RelationalConditionGroup {
        SQLServerConditionReader.root(from: whereClause)
    }

    /// The sort columns an ORDER BY list reads as; what it can’t read becomes expressions, as written.
    public func readSort(_ orderBy: String) -> [RelationalSortColumn] {
        SQLServerConditionReader.sort(from: orderBy)
    }

    /// The builder for WHERE and ORDER BY text typed in the filter bar, keeping `builder`’s rows where the text still
    /// says the same thing: their IDs, their own way of saying it (IS TRUE stays IS TRUE though the text says `= 1`), and
    /// the rows that write nothing (switched off, incomplete) among their neighbors. A section that’s switched off stays
    /// as it is. Writing, then reading, gives the same builder.
    public func reading(_ builder: RelationalQueryBuilder, whereClause: String, orderBy: String) -> RelationalQueryBuilder {
        SQLServerBuilderReading.reading(builder, whereClause: whereClause, orderBy: orderBy)
    }

    // MARK: Row changes

    /// The statements that make a tab’s changes, in order (deletes, updates, inserts), each with its parameters (or
    /// literals in their place, for a preview). Rows are found by the row identity; a table without one is changed
    /// optimistically, finding each row by every comparable column its row key holds (give the row key every column’s
    /// value as read). Each UPDATE and DELETE fails with a sentence unless it touched exactly one row, so run them
    /// inside one transaction (`transactionVerbs`) and roll it back when one fails. INSERT and UPDATE return the row as
    /// stored. See `SQLServerRowChangeStatements`. Throws when a changed row can’t be found by anything.
    public func rowChangeStatements(_ changes: RelationalRowChanges, table: RelationalTableDetails, literals: Bool) throws
        -> [(sql: String, parameters: [RelationalParameter])] {
        try SQLServerRowChangeStatements(changes: changes, table: table, literals: literals).statements()
    }

    /// INSERTs of at most `rowsPerStatement` rows each (at most 1,000, the most a VALUES list takes), with literals of
    /// the columns’ types; row version columns are left out.
    public func insertStatements(into table: RelationalObjectRef, columns: [RelationalColumn], rows: [RelationalRow], rowsPerStatement: Int) -> [String] {
        SQLServerInsertStatements.statements(into: table, columns: columns, rows: rows, rowsPerStatement: rowsPerStatement)
    }

    /// `BEGIN TRANSACTION`, `COMMIT TRANSACTION`, and a rollback that does nothing when the server has already rolled
    /// the transaction back (after an error that dooms it).
    public var transactionVerbs: (begin: String, commit: String, rollback: String) {
        ("BEGIN TRANSACTION", "COMMIT TRANSACTION", "IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION")
    }

    // MARK: Plans

    /// The batches that get a plan of one batch (`sql`, without `GO` lines), each sent on its own, in order, on one
    /// connection. Estimated: `SET SHOWPLAN_XML ON`, the batch (which doesn’t run), `SET SHOWPLAN_XML OFF`. Actual: the
    /// batch runs with `SET STATISTICS XML ON` inside a transaction that’s rolled back, so it changes nothing (a batch
    /// that rolls back or commits its own outermost transaction gets out of it). The batches after it put the connection
    /// back, each undoing one before it, the last first, so run each whose counterpart ran, even when the batch fails;
    /// `SQLServerShowplan.explain` does all of this.
    public func explainScript(for sql: String, analyze: Bool) -> [String] {
        explainScript(for: sql, analyze: analyze, inTransaction: false)
    }

    /// `explainScript(for:analyze:)` on a connection that has a transaction open when `inTransaction`: an actual plan’s
    /// batch then runs behind a savepoint the transaction is rolled back to, so the transaction and its changes stay.
    public func explainScript(for sql: String, analyze: Bool, inTransaction: Bool) -> [String] {
        guard analyze else { return ["SET SHOWPLAN_XML ON", sql, "SET SHOWPLAN_XML OFF"] }
        guard inTransaction else {
            return ["BEGIN TRANSACTION", "SET STATISTICS XML ON", sql, "SET STATISTICS XML OFF", "IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION"]
        }
        return ["SAVE TRANSACTION puggledb_plan", "SET STATISTICS XML ON", sql, "SET STATISTICS XML OFF", "ROLLBACK TRANSACTION puggledb_plan"]
    }

    /// The plan in the results of running `explainScript`: every showplan document they hold, read into one plan with
    /// every statement. Throws a sentence when there’s none.
    public func plan(from results: [RelationalResult], analyze: Bool) throws -> RelationalPlan {
        try SQLServerShowplan.plan(fromDocuments: SQLServerShowplan.documents(in: results), isActual: analyze)
    }
}
