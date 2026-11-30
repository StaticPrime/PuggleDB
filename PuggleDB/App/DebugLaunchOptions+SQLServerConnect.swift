#if DEBUG
import AppKit
import PuggleDBKit

/// The Connect area's launch options for SQL Server windows: `-DBSQLServerConnect…` options for the window's connection commands (the editor's own are `-DBManager sqlserver-…`). They run after `-DBConnect` has connected the window's first
/// sample connection (`connectSampleSQLServer`), with the database `-DBSQLServerDatabase` names (else the connection's
/// own). Prefix new options `-DBSQLServer`, and list them here.
extension DebugLaunchOptions {
    static func applySQLServerConnectOptions(in controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) async {}
}
#endif
