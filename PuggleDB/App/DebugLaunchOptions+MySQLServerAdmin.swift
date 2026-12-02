#if DEBUG
import AppKit
import PuggleDBKit

/// The Admin area's launch options in a MySQL window (`-DBWindowKind mysql -DBConnect 1`), for screenshots of the
/// administration tools' tabs and sheets (processes, variables, accounts…). Its options start with `-DBMySQLServerAdmin`.
/// None yet.
extension DebugLaunchOptions {
    /// Sets up what the Admin area's launch options ask for, once the sample connection has connected (or failed) and
    /// the shared options are done; `database` is the one selected.
    static func applyMySQLServerAdminOptions(in controller: MySQLWindowController, connection: RelationalOpenConnection, database: String) async {}
}
#endif
