import Foundation

// SQLite's plans for the shared relational code, from EXPLAIN QUERY PLAN.

extension SQLiteDialect {
    /// `["EXPLAIN QUERY PLAN " + sql]` for one statement. SQLite's plan with what happened needs the statement's scan
    /// status, which no SQL reads, so an actual plan comes from `SQLiteExplain.explain(_:analyze:on:)`; here `analyze`
    /// gives the estimated plan too.
    public func explainScript(for sql: String, analyze: Bool) -> [String] {
        ["EXPLAIN QUERY PLAN " + SQLiteExplain.withoutExplain(sql).trimmingCharacters(in: .whitespacesAndNewlines)]
    }

    /// The plan in EXPLAIN QUERY PLAN's results: one statement for each such result.
    public func plan(from results: [RelationalResult], analyze: Bool) throws -> RelationalPlan {
        try SQLiteExplain.plan(fromResults: results)
    }
}
