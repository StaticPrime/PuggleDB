#if DEBUG
import AppKit
import PuggleDBKit

/// The Transfer area's self-test checks in a MySQL window: imports, exports, dumps, scripts and tasks against a real
/// server. Check names start "mysql transfer: ". Make only objects named `puggledb_t_…` (in a scratch database of that
/// name), and remove them; leave the window as it was found (tabs closed, the explorer's selection back on the
/// connection).
extension SelfTest {
    /// The main self-test's checks (`-DBSelfTest YES`, or `-DBSelfTestOnly mysql`), with no server: the area's menu
    /// items, sheets and views on made-up values, in a MySQL window whose connections never connect. None yet.
    static func checkMySQLTransferOffline(app: AppModel, controller: MySQLWindowController) async {}

    /// The MySQL self-test's checks (`-DBSelfTestMySQL YES`), against a real server, on the window's connected
    /// connection (`-DBSelfTestMySQLAreas transfer` runs only this area's). None yet.
    static func checkMySQLTransfer(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection) async {}
}
#endif
