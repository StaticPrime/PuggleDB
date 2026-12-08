import AppKit
import PuggleDBKit

/// The explorer's place in a DynamoDB window: its commands (Edit ▸ Filter Tables… and View ▸ Reveal in Sidebar, the
/// menu bar's items that SQL windows answer too), and the hooks that gather what each area adds to it.
///
/// An area joins the explorer through three hooks in its own file (`<Area>/DynamoDBWindowController+<Area>.swift`):
/// - `dynamoDB<Area>ExplorerRows(under:connection:) -> [DynamoDBExplorerRow]`: its rows under a connection
///   (`.connection`), a table (`.table`) or one of its own rows (`.areaRow`, when that row `isExpandable`). The explorer
///   reloads when anything observable they read changes, or when the area calls `workspace.treeChanged()`.
/// - `openDynamoDB<Area>Node(_:connection:) -> Bool`: opens a table, an index or a row on double-click or Return; true
///   when it did. The first area that opens it wins; a row none opens, opens or closes.
/// - `addDynamoDB<Area>Items(for:connection:to:)`: its items in the context menu of one row, or of several selected
///   together (`rows.count > 1`, all on one connection; `menu.tables` lists them when they're all tables), in the menu's
///   groups (`RelationalExplorerMenuGroup`: `.open`, `.create`, `.transfer`, `.manage`, `.change`, `.remove`…).
extension DynamoDBWindowController {
    /// The explorer adds no items of its own: Filter Tables… and Reveal in Sidebar are the menu bar's (a SQL window's
    /// explorer has them too, under the same selectors).
    static var explorerMenuItems: [MenuBuilder.Extra] { [] }

    func canPerformExplorerCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(filterExplorer(_:)):
            return !workspace.connections.isEmpty
        case #selector(revealInSidebar(_:)):
            return revealTarget != nil
        default:
            return nil
        }
    }

    /// The explorer's items keep the menu bar's names for DynamoDB windows (Filter Explorer… is Filter Tables…).
    func updateExplorerItem(_ menuItem: NSMenuItem) {}

    /// Edit ▸ Filter Tables…: the filter above the explorer's tables, with the sidebar shown.
    @objc func filterExplorer(_ sender: Any?) {
        if split.splitViewItems.first?.isCollapsed == true { split.splitViewItems.first?.animator().isCollapsed = false }
        explorer.focusFilter()
    }

    /// The table the selected tab shows, on its connection.
    private var revealTarget: (connection: DynamoDBOpenConnection, table: String)? {
        guard let tab = workspace.selectedTab, let table = tab.model.tableName else { return nil }
        return (tab.connection, table)
    }

    /// View ▸ Reveal in Sidebar (⇧⌘J): the selected tab's table, selected in the explorer (the filter cleared when it
    /// hides the table).
    @objc func revealInSidebar(_ sender: Any?) {
        guard let target = revealTarget else { return }
        if split.splitViewItems.first?.isCollapsed == true { split.splitViewItems.first?.animator().isCollapsed = false }
        if !explorer.filterText.isEmpty, !target.table.localizedCaseInsensitiveContains(explorer.filterText) { explorer.setFilter("") }
        workspace.treeSelection = .table(target.connection.id, table: target.table)
        explorer.reveal(.table(target.connection.id, table: target.table))
        window?.makeFirstResponder(explorer.outline)
    }

    // MARK: What the areas add

    /// The rows every area adds under a row, area by area.
    func explorerRows(under parent: DynamoDBTreeSelection, connection: DynamoDBOpenConnection) -> [DynamoDBExplorerRow] {
        dynamoDBConnectExplorerRows(under: parent, connection: connection)
            + dynamoDBItemsExplorerRows(under: parent, connection: connection)
            + dynamoDBConsoleExplorerRows(under: parent, connection: connection)
            + dynamoDBDataExplorerRows(under: parent, connection: connection)
            + dynamoDBTablesExplorerRows(under: parent, connection: connection)
            + dynamoDBOpsExplorerRows(under: parent, connection: connection)
            + dynamoDBDAXExplorerRows(under: parent, connection: connection)
    }

    /// Opens a row: the first area that opens it says so.
    func openExplorerNode(_ node: DynamoDBTreeSelection, connection: DynamoDBOpenConnection) -> Bool {
        let areas: [(DynamoDBTreeSelection, DynamoDBOpenConnection) -> Bool] = [
            openDynamoDBItemsNode, openDynamoDBConsoleNode, openDynamoDBTablesNode, openDynamoDBDataNode, openDynamoDBOpsNode,
            openDynamoDBDAXNode, openDynamoDBConnectNode,
        ]
        return areas.contains { $0(node, connection) }
    }

    /// Every area's context menu items for rows.
    func addExplorerItems(for rows: [DynamoDBTreeSelection], connection: DynamoDBOpenConnection, to menu: DynamoDBExplorerMenu) {
        addDynamoDBConnectItems(for: rows, connection: connection, to: menu)
        addDynamoDBItemsItems(for: rows, connection: connection, to: menu)
        addDynamoDBConsoleItems(for: rows, connection: connection, to: menu)
        addDynamoDBDataItems(for: rows, connection: connection, to: menu)
        addDynamoDBTablesItems(for: rows, connection: connection, to: menu)
        addDynamoDBOpsItems(for: rows, connection: connection, to: menu)
        addDynamoDBDAXItems(for: rows, connection: connection, to: menu)
    }
}
