#if DEBUG
import AppKit
import PuggleDBKit

/// The Table area's launch options for SQL Server windows: `-DBSQLServerTable…` options that set up a table tab for a screenshot (a filter, a selected cell, edits waiting). They run after `-DBConnect` has connected the window's first
/// sample connection (`connectSampleSQLServer`), with the database `-DBSQLServerDatabase` names (else the connection's
/// own). Prefix new options `-DBSQLServer`, and list them here.
extension DebugLaunchOptions {
    static func applySQLServerTableOptions(in controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) async {}
}
#endif
