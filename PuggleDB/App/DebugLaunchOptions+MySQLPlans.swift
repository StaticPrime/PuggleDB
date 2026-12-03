#if DEBUG
import AppKit
import PuggleDBKit

/// The Plans area's launch options in a MySQL window (`-DBWindowKind mysql -DBConnect 1`), for screenshots of MySQL's
/// plans in the shared plan views:
/// - `-DBMySQLPlansExplain estimated|actual`: a join of the sample database explained, in a plan tab of its own.
extension DebugLaunchOptions {
    /// Sets up what the Plans area's launch options ask for, once the sample connection has connected (or failed) and
    /// the shared options are done; `database` is the one selected.
    static func applyMySQLPlansOptions(in controller: MySQLWindowController, connection: RelationalOpenConnection, database: String) async {
        guard let mode = defaults.string(forKey: "DBMySQLPlansExplain"), let session = connection.session, let support = connection.planSupport else { return }
        let sql = "SELECT customers.name, COUNT(*) AS orders FROM customers JOIN orders ON orders.customer_id = customers.id "
            + "WHERE orders.status <> 'cancelled' GROUP BY customers.name ORDER BY orders DESC"
        let analyze = mode == "actual"
        guard let explanation = try? await session.withConnection(to: database, { try await support.explain(sql, analyze: analyze, on: $0) }) else { return }
        controller.workspace.openPlan(explanation.plan, title: analyze ? RelationalConsoleWords.mySQL.actualPlan : RelationalConsoleWords.mySQL.estimatedPlan, in: connection, rolledBack: explanation.wasRolledBack,
                                      batch: sql, database: database)
    }
}
#endif
