#if DEBUG
import AppKit
import PuggleDBKit

/// The Structure area's launch options in a MySQL window (`-DBWindowKind mysql -DBConnect 1`), for screenshots of the
/// structure area's screens:
/// - `-DBMySQLStructureSheet table|view|event`: MySQL's New Table, New View or New Event sheet, in the selected database.
extension DebugLaunchOptions {
    /// Sets up what the Structure area's launch options ask for, once the sample connection has connected (or failed)
    /// and the shared options are done; `database` is the one selected.
    static func applyMySQLStructureOptions(in controller: MySQLWindowController, connection: RelationalOpenConnection, database: String) async {
        guard connection.session != nil, let sheet = defaults.string(forKey: "DBMySQLStructureSheet") else { return }
        switch sheet.lowercased() {
        case "table": MySQLObjectSheets.newTable(in: database, on: connection, over: controller.window)
        case "view": MySQLObjectSheets.newView(in: database, on: connection, over: controller.window)
        case "event": MySQLObjectSheets.newEvent(in: database, on: connection, over: controller.window)
        default: break
        }
    }
}
#endif
