#if DEBUG
import AppKit
import PuggleDBKit

/// The Explorer area's launch options for SQL Server windows: `-DBSQLServerExplorer…` options that set up the explorer for a screenshot (rows expanded, a context menu, a search). They run after `-DBConnect` has connected the window's first
/// sample connection (`connectSampleSQLServer`), with the database `-DBSQLServerDatabase` names (else the connection's
/// own). Prefix new options `-DBSQLServer`, and list them here.
extension DebugLaunchOptions {
    static func applySQLServerExplorerOptions(in controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) async {}
}
#endif
