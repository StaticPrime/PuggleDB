import AppKit
import PuggleDBKit

/// SQLite's own tools in a SQLite window, each a tab on one database (`SQLiteToolKind`): Database Properties
/// (Connection ▸ Database Properties), Database Settings (Connection ▸ Database Settings, the menu bar's Server Settings
/// as SQLite names it) and Maintenance (the integrity, quick and foreign key checks; VACUUM, ANALYZE, REINDEX, optimize
/// and the WAL checkpoint; Back Up Database…). The Table menu's Check Table…, Analyze Table… and Rebuild Indexes… work on
/// the selected table. They work on the database in front: the explorer's selection (a database, or anything in one),
/// else the tab's.
extension SQLiteWindowController {
    /// The inspector panes and drawer panels the area adds.
    var sqliteToolsPanels: [RelationalPanel] { [] }

    /// Toolbar buttons the area adds.
    var sqliteToolsToolbarButtons: [RelationalToolbarButton] { [] }

    /// Menu items the area adds (at the end of their menus): Maintenance, and the two things done most often there.
    static var sqliteToolsMenuItems: [MenuBuilder.Extra] {
        [
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Maintenance", #selector(showSQLiteMaintenance(_:)), symbol: SQLiteToolKind.maintenance.symbol)),
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Check Integrity", #selector(checkSQLiteIntegrity(_:)))),
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Vacuum…", #selector(vacuumSQLiteDatabase(_:)))),
        ]
    }

    /// The area's commands: nil for a command that isn't one of them.
    func canPerformSQLiteToolsCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(showServerSettings(_:)), #selector(showDatabaseProperties(_:)), #selector(showSQLiteMaintenance(_:)),
             #selector(checkSQLiteIntegrity(_:)), #selector(backUpDatabase(_:)):
            return sqliteToolTarget != nil
        case #selector(vacuumSQLiteDatabase(_:)):
            return sqliteToolTarget.map { !$0.connection.isReadOnly } ?? false
        case #selector(checkTables(_:)):
            return sqliteTableTarget != nil
        case #selector(analyzeTables(_:)), #selector(rebuildIndexes(_:)):
            return sqliteTableTarget.map { !$0.connection.isReadOnly } ?? false
        default:
            return nil
        }
    }

    /// Sets an area item's title as the window has it.
    func updateSQLiteToolsItem(_ menuItem: NSMenuItem) {}

    // MARK: Targets

    /// The database the tools work on: the one selected in the explorer (a database, or anything in one), else the one in
    /// front, else `main`.
    var sqliteToolTarget: (connection: RelationalOpenConnection, database: String)? {
        if !isTabContentFocused || workspace.selectedTab == nil, let selection = workspace.treeSelection,
           let connection = workspace.connection(selection.connectionID), connection.sqliteSession != nil, let database = selection.database {
            return (connection, database)
        }
        guard let connection = workspace.frontConnection, connection.sqliteSession != nil else { return nil }
        return (connection, workspace.frontDatabase ?? "main")
    }

    /// The table Check Table…, Analyze Table… and Rebuild Indexes… work on: the one selected in the explorer, else the
    /// table tab's. Not a view, a virtual table, a shadow table or one of SQLite's own; none while several rows are
    /// selected in the explorer, as they work on one table.
    var sqliteTableTarget: (connection: RelationalOpenConnection, database: String, table: String)? {
        if !isTabContentFocused || workspace.selectedTab == nil {
            if workspace.treeSelections.count > 1 { return nil }
            if let (connection, node) = explorerNode {
                guard connection.sqliteSession != nil, SQLiteExplorerKind(rawValue: node.kind) == .table,
                      SQLiteExplorerTree.traits(of: node).isDisjoint(with: [.virtual, .shadow, .system]),
                      let database = node.database ?? node.object?.database, let name = node.object?.name else { return nil }
                return (connection, database, name)
            }
        }
        guard let tab = workspace.selectedTab, tab.connection.sqliteSession != nil, let table = tab.table, let details = table.details,
              details.viewDefinition == nil, details.object.traits.isDisjoint(with: [.virtual, .shadow, .system]) else { return nil }
        return (tab.connection, table.object.database, table.object.name)
    }

    // MARK: Opening the tools

    /// Opens a tool on a database, or brings forward the tab that has it.
    @discardableResult
    func openSQLiteTool<Model: SQLiteTool>(_ kind: SQLiteToolKind, database: String, on connection: RelationalOpenConnection, make: () -> Model) -> Model {
        workspace.openTool(kind.identity(database: database), in: connection, make: make)
    }

    /// The Maintenance tab of a database, opened or brought forward.
    @discardableResult
    func openSQLiteMaintenance(of database: String, on connection: RelationalOpenConnection) -> SQLiteMaintenanceModel {
        openSQLiteTool(.maintenance, database: database, on: connection) { SQLiteMaintenanceModel(connection: connection, database: database) }
    }

    /// Connection ▸ Database Settings.
    @objc func showServerSettings(_ sender: Any?) {
        guard let (connection, database) = sqliteToolTarget else { return }
        openSQLiteTool(.settings, database: database, on: connection) { SQLiteDatabaseSettingsModel(connection: connection, database: database) }
    }

    /// Connection ▸ Database Properties.
    @objc func showDatabaseProperties(_ sender: Any?) {
        guard let (connection, database) = sqliteToolTarget else { return }
        openSQLiteTool(.properties, database: database, on: connection) { SQLiteDatabasePropertiesModel(connection: connection, database: database) }
    }

    /// Connection ▸ Maintenance.
    @objc func showSQLiteMaintenance(_ sender: Any?) {
        guard let (connection, database) = sqliteToolTarget else { return }
        openSQLiteMaintenance(of: database, on: connection)
    }

    /// Connection ▸ Check Integrity: the database's integrity check, in its Maintenance tab.
    @objc func checkSQLiteIntegrity(_ sender: Any?) {
        guard let (connection, database) = sqliteToolTarget else { return }
        openSQLiteMaintenance(of: database, on: connection).check(.integrity)
    }

    /// Connection ▸ Vacuum…: VACUUM, shown first.
    @objc func vacuumSQLiteDatabase(_ sender: Any?) {
        guard let (connection, database) = sqliteToolTarget, !connection.isReadOnly else { return }
        openSQLiteMaintenance(of: database, on: connection).perform(.vacuum)
    }

    /// Connection ▸ Back Up Database…: a copy of the database in another file, from its Maintenance tab.
    @objc func backUpDatabase(_ sender: Any?) {
        guard let (connection, database) = sqliteToolTarget else { return }
        openSQLiteMaintenance(of: database, on: connection).chooseBackup()
    }

    /// Table ▸ Check Table…: the table's integrity check (with its indexes), in its database's Maintenance tab.
    @objc func checkTables(_ sender: Any?) {
        guard let (connection, database, table) = sqliteTableTarget else { return }
        openSQLiteMaintenance(of: database, on: connection).check(.integrity, table: table)
    }

    /// Table ▸ Analyze Table…: ANALYZE of the table, shown first.
    @objc func analyzeTables(_ sender: Any?) {
        guard let (connection, database, table) = sqliteTableTarget, !connection.isReadOnly else { return }
        openSQLiteMaintenance(of: database, on: connection).perform(.analyze(.table(table)))
    }

    /// Table ▸ Rebuild Indexes…: REINDEX of the table's indexes, shown first.
    @objc func rebuildIndexes(_ sender: Any?) {
        guard let (connection, database, table) = sqliteTableTarget, !connection.isReadOnly else { return }
        openSQLiteMaintenance(of: database, on: connection).perform(.reindex(.table(table)))
    }
}
