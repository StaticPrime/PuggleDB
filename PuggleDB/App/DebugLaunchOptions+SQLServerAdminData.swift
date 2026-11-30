#if DEBUG
import AppKit
import PuggleDBKit

/// The AdminData area's launch options for SQL Server windows: `-DBSQLServerData…` options (and `-DBSQLServerTab` names) that open backups, restores, SQL Server Agent, Extended Events, the Query Profiler and Query Store for a screenshot. They run after `-DBConnect` has connected the window's first
/// sample connection (`connectSampleSQLServer`), with the database `-DBSQLServerDatabase` names (else the connection's
/// own). Prefix new options `-DBSQLServer`, and list them here.
extension DebugLaunchOptions {
    static func applySQLServerAdminDataOptions(in controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) async {}
}
#endif
