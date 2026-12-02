#if DEBUG
import AppKit
import PuggleDBKit

/// The Table area's launch options in a MySQL window (`-DBWindowKind mysql -DBConnect 1 -DBMySQLTab table`), for
/// screenshots of a table tab's screens:
/// - `-DBMySQLTableWhere text`: the filter bar's WHERE, run;
/// - `-DBMySQLTableEdit column`: the value editor on the first row's value of that column (an ENUM's or SET's labels to
///   pick from, JSON laid out).
extension DebugLaunchOptions {
    /// Sets up what the Table area's launch options ask for, once the sample connection has connected (or failed) and
    /// the shared options are done; `database` is the one selected.
    static func applyMySQLTableOptions(in controller: MySQLWindowController, connection: RelationalOpenConnection, database: String) async {
        guard let table = controller.workspace.selectedTab?.table ?? controller.workspace.tabs.compactMap(\.table).first else { return }
        guard defaults.string(forKey: "DBMySQLTableWhere") != nil || defaults.string(forKey: "DBMySQLTableEdit") != nil else { return }
        table.startIfNeeded()
        for _ in 0..<300 where table.details == nil || table.isRunning {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if let filter = defaults.string(forKey: "DBMySQLTableWhere") {
            table.whereClause = filter
            _ = table.readBarIntoBuilder()
            table.run()
            for _ in 0..<200 where table.isRunning {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        if let name = defaults.string(forKey: "DBMySQLTableEdit"), let column = table.grid.columnIndex(named: name), !table.grid.rows.isEmpty {
            table.grid.openValueEditor(row: 0, column: column)
        }
    }
}
#endif
