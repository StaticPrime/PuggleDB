import AppKit
import PuggleDBKit

/// The DynamoDB explorer's context menus: what can be done to each kind of row. The explorer's own items (Copy Name,
/// Copy ARN, Refresh, and a connection's Edit Connection… and Disconnect) come with what each area adds for the row
/// (`addDynamoDB<Area>Items`), in `RelationalExplorerMenuGroup`'s order. The window's commands act on the explorer's
/// selection, which the row clicked joins first; several rows selected together get one menu for them all.
extension DynamoDBExplorerController: NSMenuDelegate, NSMenuItemValidation {
    typealias D = DynamoDBWindowController

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row) as? DynamoDBTreeItem else { return }
        // The menu acts on the row clicked: select it, so the window's commands act on it too. A row that's one of
        // several selected keeps them selected, and the menu acts on them all.
        if !outline.selectedRowIndexes.contains(row) {
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        let rows = selectedItems
        if rows.count > 1, rows.contains(item) {
            buildSeveral(menu, rows: rows)
            return
        }
        build(menu, for: item)
    }

    /// Fills `menu` with the row's items (for the context menu, and for the self-test).
    func build(_ menu: NSMenu, for item: DynamoDBTreeItem) {
        if case .message(_, _, let retry) = item.kind {
            if retry != nil { menu.addItem(local("Try Again", #selector(refreshClicked(_:)), nil, item)) }
            return
        }
        guard let selection = item.selection else { return }
        let built = DynamoDBExplorerMenu(window: owner, rows: [selection])
        switch item.kind {
        case .connection:
            built.command("Edit Connection…", #selector(D.editSelectedConnection(_:)), symbol: "pencil", in: .refresh)
            built.local("Refresh", #selector(refreshClicked(_:)), target: self, symbol: "arrow.clockwise", in: .refresh, representedObject: item)
            built.command("Disconnect", #selector(D.disconnectSelected(_:)), symbol: "eject", in: .remove)
        case .table(let id, let table):
            built.local("Copy Name", #selector(copyText(_:)), target: self, in: .copy, representedObject: table)
            if let arn = workspace.connection(id)?.facts(of: table)?.arn, !arn.isEmpty {
                built.local("Copy ARN", #selector(copyText(_:)), target: self, in: .copy, representedObject: arn)
            }
            built.local("Refresh", #selector(refreshClicked(_:)), target: self, symbol: "arrow.clockwise", in: .refresh, representedObject: item)
        case .index(_, _, let index):
            built.local("Copy Name", #selector(copyText(_:)), target: self, in: .copy, representedObject: index)
            built.local("Refresh", #selector(refreshClicked(_:)), target: self, symbol: "arrow.clockwise", in: .refresh, representedObject: item)
        case .areaRow(_, _, let row):
            if let text = row.dragText { built.local("Copy Name", #selector(copyText(_:)), target: self, in: .copy, representedObject: text) }
            built.local("Refresh", #selector(refreshClicked(_:)), target: self, symbol: "arrow.clockwise", in: .refresh, representedObject: item)
        case .message:
            break
        }
        if let connection = workspace.connection(selection.connectionID), connection.session != nil {
            owner?.addExplorerItems(for: [selection], connection: connection, to: built)
        }
        built.fill(menu)
    }

    /// The menu for several rows selected together. Tables of one connection get the areas' items for them all (Export,
    /// Delete…) and Copy Names; any rows refresh.
    func buildSeveral(_ menu: NSMenu, rows: [DynamoDBTreeItem]) {
        let selections = rows.compactMap(\.selection)
        let ids = Set(selections.map(\.connectionID))
        let built = DynamoDBExplorerMenu(window: owner, rows: selections)
        built.local("Refresh", #selector(refreshRowsClicked(_:)), target: self, symbol: "arrow.clockwise", in: .refresh, representedObject: rows)
        if ids.count == 1, let id = ids.first, let connection = workspace.connection(id), connection.session != nil {
            if !built.tables.isEmpty {
                built.local("Copy Names", #selector(copyText(_:)), target: self, in: .copy, representedObject: built.tables.joined(separator: "\n"))
            }
            owner?.addExplorerItems(for: selections, connection: connection, to: built)
        }
        built.fill(menu)
    }

    private func local(_ title: String, _ action: Selector, _ symbol: String?, _ object: Any?) -> NSMenuItem {
        let menuItem = DynamoDBExplorerMenu.item(title, action, symbol)
        menuItem.target = self
        menuItem.representedObject = object
        return menuItem
    }

    // MARK: Validation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        true
    }

    // MARK: Actions

    @objc func refreshClicked(_ sender: NSMenuItem) {
        if let item = sender.representedObject as? DynamoDBTreeItem { refresh(item) }
    }

    @objc func refreshRowsClicked(_ sender: NSMenuItem) {
        if let rows = sender.representedObject as? [DynamoDBTreeItem] { refresh(rows) }
    }

    @objc func copyText(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
