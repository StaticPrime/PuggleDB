import Foundation

/// T-SQL for table tabs, the query builder, row editing and plans: OFFSET/FETCH pages, the builder's clauses written and
/// read back, row changes with OUTPUT, and showplan XML read into plans.
extension SQLServerDialect {
    public var conditionOperators: [RelationalConditionOperator] {
        fatalError("SQLServerDialect.conditionOperators isn't built yet")
    }

    public func pageSQL(_ query: RelationalTableQuery, offset: Int, limit: Int, identity: [String]) -> String {
        fatalError("SQLServerDialect.pageSQL isn't built yet")
    }

    public func countSQL(_ query: RelationalTableQuery) -> String {
        fatalError("SQLServerDialect.countSQL isn't built yet")
    }

    public func selectSQL(_ query: RelationalTableQuery) -> String {
        fatalError("SQLServerDialect.selectSQL isn't built yet")
    }

    public func whereClause(_ root: RelationalConditionGroup, types: [String: RelationalColumnType]) -> String {
        fatalError("SQLServerDialect.whereClause isn't built yet")
    }

    public func orderByClause(_ sort: [RelationalSortColumn]) -> String {
        fatalError("SQLServerDialect.orderByClause isn't built yet")
    }

    public func selectList(_ columns: [RelationalSelectColumn]) -> [String] {
        fatalError("SQLServerDialect.selectList isn't built yet")
    }

    public func readConditions(_ whereClause: String) -> RelationalConditionGroup {
        fatalError("SQLServerDialect.readConditions isn't built yet")
    }

    public func readSort(_ orderBy: String) -> [RelationalSortColumn] {
        fatalError("SQLServerDialect.readSort isn't built yet")
    }

    public func rowChangeStatements(_ changes: RelationalRowChanges, table: RelationalTableDetails, literals: Bool) throws
        -> [(sql: String, parameters: [RelationalParameter])] {
        fatalError("SQLServerDialect.rowChangeStatements isn't built yet")
    }

    public func insertStatements(into table: RelationalObjectRef, columns: [RelationalColumn], rows: [RelationalRow], rowsPerStatement: Int) -> [String] {
        fatalError("SQLServerDialect.insertStatements isn't built yet")
    }

    public var transactionVerbs: (begin: String, commit: String, rollback: String) {
        fatalError("SQLServerDialect.transactionVerbs isn't built yet")
    }

    public func explainScript(for sql: String, analyze: Bool) -> [String] {
        fatalError("SQLServerDialect.explainScript isn't built yet")
    }

    public func plan(from results: [RelationalResult], analyze: Bool) throws -> RelationalPlan {
        fatalError("SQLServerDialect.plan isn't built yet")
    }
}
