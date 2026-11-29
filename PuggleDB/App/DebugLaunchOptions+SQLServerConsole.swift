#if DEBUG
import AppKit
import PuggleDBKit

/// The Console area's launch options for SQL Server windows: `-DBSQLServerConsole…` options that set up a console for a screenshot (a script, a run, a pane). They run after `-DBConnect` has connected the window's first
/// sample connection (`connectSampleSQLServer`), with the database `-DBSQLServerDatabase` names (else the connection's
/// own). Prefix new options `-DBSQLServer`, and list them here.
extension DebugLaunchOptions {
    static func applySQLServerConsoleOptions(in controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) async {}
}
#endif
