#if DEBUG
import AppKit
import PuggleDBKit

/// The Admin area's self-test checks in a MySQL window: the administration tools against a real server (accounts,
/// status, processes, variables, InnoDB, locks, top queries, logs, maintenance). Check names start "mysql admin: ".
/// Make only objects named `puggledb_t_…` (in a scratch database of that name), and remove them; leave the window as it
/// was found (tabs closed, the explorer's selection back on the connection).
extension SelfTest {
    /// The main self-test's checks (`-DBSelfTest YES`, or `-DBSelfTestOnly mysql`), with no server: the area's menu
    /// items, sheets and views on made-up values, in a MySQL window whose connections never connect. None yet.
    static func checkMySQLServerAdminOffline(app: AppModel, controller: MySQLWindowController) async {}

    /// The MySQL self-test's checks (`-DBSelfTestMySQL YES`), against a real server, on the window's connected
    /// connection (`-DBSelfTestMySQLAreas admin` runs only this area's). None yet.
    static func checkMySQLServerAdmin(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection) async {}
}
#endif
