#if DEBUG
import AppKit
import PuggleDBKit

/// The Console area's self-test checks in a MySQL window: consoles against a real server (runs, results, warnings,
/// transactions and session options). Check names start "mysql console: ". Make only objects named `puggledb_t_…` (in a
/// scratch database of that name), and remove them; leave the window as it was found (tabs closed, the explorer's
/// selection back on the connection).
extension SelfTest {
    /// The main self-test's checks (`-DBSelfTest YES`, or `-DBSelfTestOnly mysql`), with no server: the area's menu
    /// items, sheets and views on made-up values, in a MySQL window whose connections never connect. None yet.
    static func checkMySQLConsoleOffline(app: AppModel, controller: MySQLWindowController) async {}

    /// The MySQL self-test's checks (`-DBSelfTestMySQL YES`), against a real server, on the window's connected
    /// connection (`-DBSelfTestMySQLAreas console` runs only this area's). None yet.
    static func checkMySQLConsole(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection) async {}
}
#endif
