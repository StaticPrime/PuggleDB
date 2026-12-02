#if DEBUG
import AppKit
import PuggleDBKit

/// The Structure area's self-test checks in a MySQL window: structure, definition and diagram tabs against a real
/// server, and their sheets' SQL. Check names start "mysql structure: ". Make only objects named `puggledb_t_…` (in a
/// scratch database of that name), and remove them; leave the window as it was found (tabs closed, the explorer's
/// selection back on the connection).
extension SelfTest {
    /// The main self-test's checks (`-DBSelfTest YES`, or `-DBSelfTestOnly mysql`), with no server: the area's menu
    /// items, sheets and views on made-up values, in a MySQL window whose connections never connect. None yet.
    static func checkMySQLStructureOffline(app: AppModel, controller: MySQLWindowController) async {}

    /// The MySQL self-test's checks (`-DBSelfTestMySQL YES`), against a real server, on the window's connected
    /// connection (`-DBSelfTestMySQLAreas structure` runs only this area's). None yet.
    static func checkMySQLStructure(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection) async {}
}
#endif
