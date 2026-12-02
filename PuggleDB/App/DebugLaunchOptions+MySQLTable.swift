#if DEBUG
import AppKit
import PuggleDBKit

/// The Table area's launch options in a MySQL window (`-DBWindowKind mysql -DBConnect 1`), for screenshots of a table
/// tab's screens (its filters, edits, sheets). Its options start with `-DBMySQLTable`. None yet.
extension DebugLaunchOptions {
    /// Sets up what the Table area's launch options ask for, once the sample connection has connected (or failed) and
    /// the shared options are done; `database` is the one selected.
    static func applyMySQLTableOptions(in controller: MySQLWindowController, connection: RelationalOpenConnection, database: String) async {}
}
#endif
