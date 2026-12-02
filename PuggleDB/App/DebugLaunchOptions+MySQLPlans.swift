#if DEBUG
import AppKit
import PuggleDBKit

/// The Plans area's launch options in a MySQL window (`-DBWindowKind mysql -DBConnect 1`), for screenshots of the plan
/// tabs' screens. Its options start with `-DBMySQLPlans`. None yet.
extension DebugLaunchOptions {
    /// Sets up what the Plans area's launch options ask for, once the sample connection has connected (or failed) and
    /// the shared options are done; `database` is the one selected.
    static func applyMySQLPlansOptions(in controller: MySQLWindowController, connection: RelationalOpenConnection, database: String) async {}
}
#endif
