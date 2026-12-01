import Foundation

/// MySQL’s SQL for table tabs, the query builder, row editing and plans: LIMIT/OFFSET pages, the builder’s clauses
/// written and read back, row changes by key (or by the whole row with LIMIT 1), and `EXPLAIN FORMAT=JSON` and
/// `EXPLAIN ANALYZE` read into plans.
extension MySQLDialect {
    public var conditionOperators: [RelationalConditionOperator] {
        fatalError("MySQLDialect.conditionOperators isn't built yet")
    }

    public func pageSQL(_ query: RelationalTableQuery, offset: Int, limit: Int, identity: [String]) -> String {
        fatalError("MySQLDialect.pageSQL isn't built yet")
    }

    public func countSQL(_ query: RelationalTableQuery) -> String {
        fatalError("MySQLDialect.countSQL isn't built yet")
    }

    public func selectSQL(_ query: RelationalTableQuery) -> String {
        fatalError("MySQLDialect.selectSQL isn't built yet")
    }

    public func whereClause(_ root: RelationalConditionGroup, types: [String: RelationalColumnType]) -> String {
        fatalError("MySQLDialect.whereClause isn't built yet")
    }

    public func orderByClause(_ sort: [RelationalSortColumn]) -> String {
        fatalError("MySQLDialect.orderByClause isn't built yet")
    }

    public func selectList(_ columns: [RelationalSelectColumn]) -> [String] {
        fatalError("MySQLDialect.selectList isn't built yet")
    }

    public func readConditions(_ whereClause: String) -> RelationalConditionGroup {
        fatalError("MySQLDialect.readConditions isn't built yet")
    }

    public func readSort(_ orderBy: String) -> [RelationalSortColumn] {
        fatalError("MySQLDialect.readSort isn't built yet")
    }

    public func rowChangeStatements(_ changes: RelationalRowChanges, table: RelationalTableDetails, literals: Bool) throws
        -> [(sql: String, parameters: [RelationalParameter])] {
        fatalError("MySQLDialect.rowChangeStatements isn't built yet")
    }

    public func insertStatements(into table: RelationalObjectRef, columns: [RelationalColumn], rows: [RelationalRow], rowsPerStatement: Int) -> [String] {
        fatalError("MySQLDialect.insertStatements isn't built yet")
    }

    public var transactionVerbs: (begin: String, commit: String, rollback: String) {
        fatalError("MySQLDialect.transactionVerbs isn't built yet")
    }

    public func explainScript(for sql: String, analyze: Bool) -> [String] {
        fatalError("MySQLDialect.explainScript isn't built yet")
    }

    public func plan(from results: [RelationalResult], analyze: Bool) throws -> RelationalPlan {
        fatalError("MySQLDialect.plan isn't built yet")
    }
}
