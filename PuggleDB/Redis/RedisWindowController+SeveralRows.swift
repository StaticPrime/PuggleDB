import AppKit
import PuggleDBKit

/// The Redis window's commands for several databases selected in the explorer (Shift-click, ⌘-click): Export Keys…
/// writes a file for each, Copy Keys To… copies each into the database of the same number on the connection chosen,
/// and Flush Database… empties them all after asking once; Refresh reads the keyspace again. The commands for one
/// database (Open Browser, New Workbench, Database Analysis, Search Indexes, Import Keys…, Upload Commands…) wait until
/// one is selected.
extension RedisWindowController {
    /// The databases selected when several rows are, and they're all databases of one connected connection, in number
    /// order; nil otherwise.
    var severalDatabases: (connection: RedisOpenConnection, databases: [Int])? {
        let rows = workspace.treeSelections
        guard rows.count > 1, let first = rows.first, let connection = workspace.connection(first.connectionID), connection.session != nil else { return nil }
        var databases: [Int] = []
        for row in rows {
            guard case .database(let id, let database) = row, id == connection.id else { return nil }
            if !databases.contains(database) { databases.append(database) }
        }
        return (connection, databases.sorted())
    }

    /// Whether the menu bar's Export Keys… and Copy Keys To… act on the several databases selected: the keyboard isn't in
    /// the tabs (where they act on the Browser's keys).
    var actsOnSeveralDatabases: Bool {
        severalDatabases != nil && !isTabContentFocused
    }

    /// Commands for one database: with several rows selected in the explorer they wait.
    static let singleDatabaseCommands: Set<Selector> = [
        #selector(openBrowser(_:)), #selector(newConsole(_:)), #selector(showDatabaseAnalysis(_:)), #selector(showSearchIndexes(_:)),
        #selector(importDocuments(_:)), #selector(uploadCommands(_:)),
    ]

    /// Whether a command can run with several rows selected; nil for one that doesn't care, or when one row or none is.
    func canPerformSeveralRowsCommand(_ action: Selector) -> Bool? {
        guard workspace.treeSelections.count > 1 else { return nil }
        if Self.singleDatabaseCommands.contains(action) { return false }
        switch action {
        case #selector(exportSelectedDatabases(_:)), #selector(copySelectedDatabases(_:)):
            return severalDatabases != nil
        case #selector(exportDocuments(_:)), #selector(copyKeysTo(_:)):
            return isTabContentFocused ? nil : severalDatabases != nil
        case #selector(flushDatabase(_:)):
            guard let (connection, _) = severalDatabases else { return false }
            return !connection.isReadOnly
        default:
            return nil
        }
    }

    /// The menu bar's titles for several databases selected: "Flush 3 Databases…". Items the menu bar didn't build (the
    /// explorer's menus) keep theirs.
    func updateSeveralRowsItem(_ menuItem: NSMenuItem) {
        guard MenuBuilder.followedTitle(of: menuItem) != nil, let (_, databases) = severalDatabases else { return }
        let what = "\(databases.count.formatted()) Databases"
        switch menuItem.action {
        case #selector(flushDatabase(_:)): menuItem.title = "Flush \(what)…"
        case #selector(exportDocuments(_:)) where actsOnSeveralDatabases: menuItem.title = "Export \(what)…"
        case #selector(copyKeysTo(_:)) where actsOnSeveralDatabases: menuItem.title = "Copy \(what) To…"
        default: break
        }
    }

    // MARK: Commands

    /// Export Keys… for the databases selected together: one sheet, a file for each database.
    @objc func exportSelectedDatabases(_ sender: Any?) {
        guard let (connection, databases) = severalDatabases else { return }
        RedisExportKeysSheet.show(connection: connection, database: databases[0], databases: databases, connections: workspace.connections, over: window)
    }

    /// Copy Keys To… for the databases selected together: each into the database of the same number on the connection
    /// chosen.
    @objc func copySelectedDatabases(_ sender: Any?) {
        guard let (connection, databases) = severalDatabases else { return }
        RedisCopyKeysSheet.show(source: connection, database: databases[0], databases: databases, over: window)
    }
}
