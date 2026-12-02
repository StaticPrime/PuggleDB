#if DEBUG
import AppKit
import PuggleDBKit

/// The Explorer area's launch options in a MySQL window (`-DBWindowKind mysql -DBConnect 1`), for screenshots of the
/// explorer's screens (its rows' menus, sheets, search). Its options start with `-DBMySQLExplorer`. None yet.
extension DebugLaunchOptions {
    /// Sets up what the Explorer area's launch options ask for, once the sample connection has connected (or failed) and
    /// the shared options are done; `database` is the one selected.
    static func applyMySQLExplorerOptions(in controller: MySQLWindowController, connection: RelationalOpenConnection, database: String) async {}
}
#endif
