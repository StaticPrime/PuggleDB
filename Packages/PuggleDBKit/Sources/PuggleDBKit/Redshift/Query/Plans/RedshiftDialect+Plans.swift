import Foundation

/// Redshift's plans for the shared relational code: estimated ones from EXPLAIN's text, actual ones from running the
/// statement and reading what Redshift recorded of it in its SYS views on the same session (`RedshiftExplain`).
extension RedshiftDialect {
    /// EXPLAIN of the statement. `analyze` changes nothing here: Redshift records a run's plan a moment after it ends,
    /// which a script can't wait for, so actual plans come from `RedshiftExplain.explain`.
    public func explainScript(for sql: String, analyze: Bool) -> [String] {
        RedshiftExplain.script(for: sql, analyze: analyze)
    }

    /// The plan in EXPLAIN's rows.
    public func plan(from results: [RelationalResult], analyze: Bool) throws -> RelationalPlan {
        try RedshiftExplain.plan(fromResults: results)
    }
}
