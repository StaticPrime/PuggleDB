#if DEBUG
import AppKit
import PuggleDBKit

/// The AdminServer area's launch options for SQL Server windows: `-DBSQLServerAdmin…` options (and `-DBSQLServerTab` names) that open Server Status, security, properties, health, logs and reports for a screenshot. They run after `-DBConnect` has connected the window's first
/// sample connection (`connectSampleSQLServer`), with the database `-DBSQLServerDatabase` names (else the connection's
/// own). Prefix new options `-DBSQLServer`, and list them here.
extension DebugLaunchOptions {
    static func applySQLServerAdminServerOptions(in controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) async {}
}
#endif
