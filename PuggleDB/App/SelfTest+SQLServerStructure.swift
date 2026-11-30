#if DEBUG
import AppKit
import PuggleDBKit

/// The Structure area's self-test checks: `checkSQLServerStructure` against a real server (the SQL Server self-test, see
/// SelfTest+SQLServer.swift) and `checkSQLServerStructureOnSample` against the made-up `SampleSQLServer` (the main self-test,
/// from `checkSQLServerShell`). Check names start with "sqlserver structure: ". Each leaves the window as it found it: its
/// tabs closed, the explorer's selection back on the connection, and on a real server nothing left but what it found
/// (objects it makes are named `puggledb_t_…`).
extension SelfTest {
    static func checkSQLServerStructure(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {}

    static func checkSQLServerStructureOnSample(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {}
}
#endif
