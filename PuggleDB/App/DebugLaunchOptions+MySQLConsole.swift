#if DEBUG
import AppKit
import PuggleDBKit

/// The Console area's launch options in a MySQL window (`-DBWindowKind mysql -DBConnect 1`), for screenshots of a
/// console's screens (its runs, results, sheets). Its options start with `-DBMySQLConsole`. None yet.
extension DebugLaunchOptions {
    /// Sets up what the Console area's launch options ask for, once the sample connection has connected (or failed) and
    /// the shared options are done; `database` is the one selected.
    static func applyMySQLConsoleOptions(in controller: MySQLWindowController, connection: RelationalOpenConnection, database: String) async {}
}
#endif
