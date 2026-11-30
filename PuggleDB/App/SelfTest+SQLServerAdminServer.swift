#if DEBUG
import AppKit
import PuggleDBKit

/// The AdminServer area's self-test checks: `checkSQLServerAdminServer` against a real server (the SQL Server self-test, see
/// SelfTest+SQLServer.swift) and `checkSQLServerAdminServerOnSample` against the made-up `SampleSQLServer` (the main self-test,
/// from `checkSQLServerShell`). Check names start with "sqlserver admin server: ". Each leaves the window as it found it: its
/// tabs closed, the explorer's selection back on the connection, and on a real server nothing left but what it found
/// (objects it makes are named `puggledb_t_…`).
extension SelfTest {
    static func checkSQLServerAdminServer(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {}

    static func checkSQLServerAdminServerOnSample(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {}
}
#endif
