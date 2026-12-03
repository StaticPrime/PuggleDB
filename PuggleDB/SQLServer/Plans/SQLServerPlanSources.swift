import Foundation
import PuggleDBKit

/// The plans SQL Server keeps, read for plan tabs: Query Store's (by plan number, in the database whose Query Store
/// holds them, through the Kit's `SQLServerQueryStore`) and the plan cache's (by plan handle, one statement or the
/// whole batch). Both read the plan as text, which keeps it whole however deep it nests (the `xml` forms are NULL past
/// 128 levels).
nonisolated enum SQLServerPlanSources {
    // MARK: Query Store

    static func storedQueries(matching text: String, in database: String, session: any RelationalSession) async throws -> [RelationalStoredQuery] {
        let queries = try await SQLServerQueryStore.findQueries(containing: text, in: database, limit: 100, session: try sqlServer(session))
        return queries.map { query in
            RelationalStoredQuery(id: Int(query.queryID), text: query.text.split(whereSeparator: \.isNewline).joined(separator: " "),
                                  planCount: query.planCount, lastRun: query.lastRun)
        }
    }

    static func storedPlans(of query: Int, in database: String, session: any RelationalSession) async throws -> [RelationalStoredPlan] {
        let plans = try await SQLServerQueryStore.plans(of: Int64(query), in: database, session: try sqlServer(session))
        return plans.map { plan in
            RelationalStoredPlan(id: Int(plan.planID), queryID: Int(plan.queryID), lastRun: plan.lastRun, isForced: plan.isForced, isParallel: plan.isParallel)
        }
    }

    static func storedPlan(_ id: Int, in database: String, session: any RelationalSession) async throws -> RelationalPlan {
        let text = try await SQLServerQueryStore.planXML(Int64(id), in: database, session: try sqlServer(session))
        guard let text, SQLServerShowplan.isShowplan(text) else {
            throw SQLServerPlanError("Query Store in “\(database)” has no plan numbered \(id).")
        }
        return try SQLServerShowplan.plan(fromXML: text)
    }

    private static func sqlServer(_ session: any RelationalSession) throws -> any SQLServerSession {
        guard let session = session as? any SQLServerSession else { throw SQLServerPlanError("Query Store is SQL Server’s: this isn’t a SQL Server connection.") }
        return session
    }

    // MARK: The plan cache

    /// A cached plan's showplan: the statement between two offsets (as `sys.dm_exec_query_stats` gives them; 0 and -1
    /// for the whole batch).
    static func cachedPlanSQL(handle: String, statementStart: Int, statementEnd: Int) -> String {
        "SELECT query_plan FROM sys.dm_exec_text_query_plan(\(handle), \(statementStart), \(statementEnd))"
    }

    /// Whether text is a plan handle as SQL Server writes one: `0x` and hex digits.
    static func isPlanHandle(_ text: String) -> Bool {
        text.count > 2 && text.count <= 130 && text.lowercased().hasPrefix("0x") && text.dropFirst(2).allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    static func cachedPlan(handle: String, statementStart: Int = 0, statementEnd: Int = -1, in database: String,
                           session: any RelationalSession) async throws -> RelationalPlan {
        guard isPlanHandle(handle) else { throw SQLServerPlanError("“\(handle)” isn’t a plan handle: plan handles start with 0x.") }
        let result = try await session.query(cachedPlanSQL(handle: handle, statementStart: statementStart, statementEnd: statementEnd), in: database)
        guard let text = result.rows.first.flatMap({ $0.first ?? nil }), SQLServerShowplan.isShowplan(text) else {
            throw SQLServerPlanError("The plan cache no longer has that plan: the server let it go. Run the query again to cache it anew.")
        }
        return try SQLServerShowplan.plan(fromXML: text)
    }
}
