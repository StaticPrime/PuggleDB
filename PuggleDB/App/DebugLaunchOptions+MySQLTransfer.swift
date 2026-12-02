#if DEBUG
import AppKit
import PuggleDBKit

/// The Transfer area's launch options in a MySQL window (`-DBWindowKind mysql -DBConnect 1`), for screenshots of the
/// transfer sheets (import, export, dump, scripts). Its options start with `-DBMySQLTransfer`. None yet.
extension DebugLaunchOptions {
    /// Sets up what the Transfer area's launch options ask for, once the sample connection has connected (or failed) and
    /// the shared options are done; `database` is the one selected.
    static func applyMySQLTransferOptions(in controller: MySQLWindowController, connection: RelationalOpenConnection, database: String) async {}
}
#endif
