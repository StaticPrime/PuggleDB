#if DEBUG
import AppKit
import PuggleDBKit

/// The Structure area's launch options in a MySQL window (`-DBWindowKind mysql -DBConnect 1`), for screenshots of the
/// structure, definition and diagram tabs' screens. Its options start with `-DBMySQLStructure`. None yet.
extension DebugLaunchOptions {
    /// Sets up what the Structure area's launch options ask for, once the sample connection has connected (or failed) and
    /// the shared options are done; `database` is the one selected.
    static func applyMySQLStructureOptions(in controller: MySQLWindowController, connection: RelationalOpenConnection, database: String) async {}
}
#endif
