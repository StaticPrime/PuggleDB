#if DEBUG
import AppKit
import PuggleDBKit

/// The Explorer area's launch options in a MySQL window (`-DBWindowKind mysql -DBConnect 1`), for screenshots of the
/// explorer's screens:
/// - `-DBMySQLExplorerExpand YES`: the selected database's tables shown, `-DBMySQLObject`'s table (customers) selected;
/// - `-DBMySQLExplorerSearch text`: the explorer's search for the text.
extension DebugLaunchOptions {
    /// Sets up what the Explorer area's launch options ask for, once the sample connection has connected (or failed) and
    /// the shared options are done; `database` is the one selected.
    static func applyMySQLExplorerOptions(in controller: MySQLWindowController, connection: RelationalOpenConnection, database: String) async {
        guard connection.session != nil else { return }
        if defaults.bool(forKey: "DBMySQLExplorerExpand") {
            await connection.loadExplorerRoots()
            guard let folder = (connection.explorerRoots ?? []).first(where: { $0.kind == "databases" }) else { return }
            await connection.loadChildren(of: folder)
            guard let databaseNode = (connection.explorerChildren[folder.id] ?? []).first(where: { $0.database == database }) else { return }
            await connection.loadChildren(of: databaseNode)
            guard let tables = (connection.explorerChildren[databaseNode.id] ?? []).first(where: { $0.kind == "tables" }) else { return }
            await connection.loadChildren(of: tables)
            let wanted = sampleMySQLObject(in: database).name
            if let table = (connection.explorerChildren[tables.id] ?? []).first(where: { $0.title == wanted }) {
                _ = await controller.explorer.reveal(table, in: connection)
            }
        }
        if let text = defaults.string(forKey: "DBMySQLExplorerSearch") {
            controller.explorer.searchFor(text)
        }
    }
}
#endif
