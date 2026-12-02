#if DEBUG
import AppKit
import PuggleDBKit

/// The Aurora area's launch options in a MySQL window (`-DBWindowKind mysql -DBConnect 1`), for screenshots of the
/// Aurora cluster view and its sheets (failover, reboot). Its options start with `-DBMySQLAurora`. None yet.
extension DebugLaunchOptions {
    /// Sets up what the Aurora area's launch options ask for, once the sample connection has connected (or failed) and
    /// the shared options are done; `database` is the one selected.
    static func applyMySQLAuroraOptions(in controller: MySQLWindowController, connection: RelationalOpenConnection, database: String) async {}
}
#endif
