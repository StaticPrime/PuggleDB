import Foundation

/// Snowflake's plans for the shared relational code: estimated ones from EXPLAIN USING JSON, actual ones from running the
/// statement and reading GET_QUERY_OPERATOR_STATS for it on the same session (`SnowflakeExplain`).
extension SnowflakeDialect {
    public func explainScript(for sql: String, analyze: Bool) -> [String] {
        SnowflakeExplain.script(for: sql, analyze: analyze)
    }

    public func plan(from results: [RelationalResult], analyze: Bool) throws -> RelationalPlan {
        try SnowflakeExplain.plan(fromResults: results)
    }
}
