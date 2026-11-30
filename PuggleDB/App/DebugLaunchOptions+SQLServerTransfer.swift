#if DEBUG
import AppKit
import PuggleDBKit

/// The Transfer area's launch options for SQL Server windows: `-DBSQLServerTransfer…` options that open an import, export, copy, dump or Generate Scripts sheet for a screenshot. They run after `-DBConnect` has connected the window's first
/// sample connection (`connectSampleSQLServer`), with the database `-DBSQLServerDatabase` names (else the connection's
/// own). Prefix new options `-DBSQLServer`, and list them here.
extension DebugLaunchOptions {
    static func applySQLServerTransferOptions(in controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) async {}
}
#endif
