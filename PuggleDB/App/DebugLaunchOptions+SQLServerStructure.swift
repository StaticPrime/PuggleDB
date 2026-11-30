#if DEBUG
import AppKit
import PuggleDBKit

/// The Structure area's launch options for SQL Server windows: `-DBSQLServerStructure…` options that set up a structure or definition tab, or one of its sheets, for a screenshot. They run after `-DBConnect` has connected the window's first
/// sample connection (`connectSampleSQLServer`), with the database `-DBSQLServerDatabase` names (else the connection's
/// own). Prefix new options `-DBSQLServer`, and list them here.
extension DebugLaunchOptions {
    static func applySQLServerStructureOptions(in controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) async {}
}
#endif
