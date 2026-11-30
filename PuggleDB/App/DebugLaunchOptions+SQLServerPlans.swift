#if DEBUG
import AppKit
import PuggleDBKit

/// The Plans area's launch options for SQL Server windows: `-DBSQLServerPlan…` options that show a plan, a comparison or Live Query Statistics for a screenshot. They run after `-DBConnect` has connected the window's first
/// sample connection (`connectSampleSQLServer`), with the database `-DBSQLServerDatabase` names (else the connection's
/// own). Prefix new options `-DBSQLServer`, and list them here.
extension DebugLaunchOptions {
    static func applySQLServerPlansOptions(in controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) async {}
}
#endif
