import AppKit
import PuggleDBKit
import SwiftUI

/// The SQL window's commands for table tabs (Table area): their rows (Add Row ⌘D, Duplicate Row ⇧⌘D, Delete Rows, Edit
/// Value…, Set NULL, Set DEFAULT, Submit Changes ⇧⌘S, Revert Changes, Preview SQL…, Go to Referenced Row, Rows
/// Referencing This ▸), their pages (⌘[ ⌘] ⌥⌘[ ⌥⌘], Page Size ▸), Count Rows, Table View ⌥⌘2 and Record View ⌥⌘4, Open
/// Query in Console, Filter by Selected Value, Add Selected Value to the Query Builder, Reverse Sort, and the shared
/// commands (Run, Stop, Show Visual Query Builder ⌘B, Clear Filter) when a table is the selected tab
/// (`performTableCommand`). They share PostgreSQL's selectors, so one menu item works in both windows; Rows Referencing
/// This is the SQL windows' own (`openRowsReferencing`, with `RelationalReferencingRowsMenu`). Each acts on the selected
/// tab's table.
extension RelationalWindowController {
    /// The selected tab's table, if it's one.
    var selectedTable: RelationalTableModel? { workspace.selectedTab?.table }

    /// Whether a table command can run now; nil for a command that isn't the area's. The shared commands are asked only
    /// while a table is the selected tab.
    func canPerformTableCommand(_ action: Selector) -> Bool? {
        let table = selectedTable
        let grid = table?.grid
        let idle = table.map { !$0.isSubmitting } ?? false
        switch action {
        case #selector(runQuery(_:)), #selector(clearQuery(_:)), #selector(toggleQueryBuilder(_:)):
            return table != nil
        case #selector(stopQuery(_:)):
            return table.map { $0.isRunning || $0.isCounting } ?? false
        case #selector(showTable(_:)), #selector(showRecordView(_:)), #selector(openQueryInConsole(_:)), #selector(setPageSize(_:)):
            return table != nil
        case #selector(countDocuments(_:)):
            return table.map { $0.ranQuery != nil && !$0.isCounting } ?? false
        case #selector(firstPage(_:)), #selector(previousPage(_:)):
            return table?.canGoToPrevious == true
        case #selector(nextPage(_:)):
            return table?.canGoToNext == true
        case #selector(lastPage(_:)):
            return table?.canGoToLast == true
        case #selector(insertDocument(_:)):
            return table.map { $0.editing.allowsChanges && !$0.grid.columns.isEmpty } ?? false && idle
        case #selector(duplicateRows(_:)):
            return table.map { $0.editing.allowsChanges && !$0.grid.selectedRows.isEmpty } ?? false && idle
        case #selector(deleteRows(_:)):
            guard let table, let grid, table.editing.allowsChanges, idle else { return false }
            return grid.selectedRows.contains { grid.rows.indices.contains($0) && (table.editing.changesExistingRows || grid.rows[$0].isNew) }
        case #selector(editCellValue(_:)):
            return grid?.selectedCells.isEmpty == false
        case #selector(setCellNull(_:)):
            guard let grid, idle else { return false }
            return grid.selectedCells.contains { grid.canEdit(row: $0.row, column: $0.column) && grid.columns[$0.column].isNullable }
        case #selector(setCellDefault(_:)):
            guard let grid, idle else { return false }
            return grid.selectedCells.contains { grid.canSetDefault(row: $0.row, column: $0.column) }
        case #selector(submitChanges(_:)), #selector(revertChanges(_:)):
            return table.map { $0.hasChanges && !$0.isSubmitting } ?? false
        case #selector(previewChanges(_:)):
            return table.map { $0.hasChanges && $0.dialect != nil } ?? false
        case #selector(goToReferencedRow(_:)):
            return table?.referencedRow() != nil
        case #selector(openRowsReferencing(_:)):
            return table.map { $0.referencingRows().contains { $0.whereClause != nil } } ?? false
        case #selector(filterBySelectedValue(_:)), #selector(addSelectedValueToQuery(_:)):
            return table?.canFilterBySelection == true
        case #selector(reverseSort(_:)):
            return table.map { !$0.sorts(in: $0.orderBy).isEmpty } ?? false
        default:
            return nil
        }
    }

    /// Sets a table command's item's title and checkmark just before it shows: rows' words for the commands MongoDB's
    /// windows share (Run Query, Count Rows, Add Row, Clear Filter), Show or Hide Visual Query Builder, the view's and
    /// the page size's checkmarks, Delete Rows or Keep Rows. The title starts as the menu bar's
    /// (`MenuBuilder.followedTitle`).
    func updateTableItem(_ menuItem: NSMenuItem) {
        let table = selectedTable
        switch menuItem.action {
        case #selector(runQuery(_:)) where table != nil:
            menuItem.title = "Run Query"
        case #selector(clearQuery(_:)) where table != nil:
            menuItem.title = "Clear Filter"
        case #selector(countDocuments(_:)):
            menuItem.title = "Count Rows"
        case #selector(insertDocument(_:)):
            menuItem.title = "Add Row"
        case #selector(toggleQueryBuilder(_:)) where table != nil:
            menuItem.title = table?.showsBuilder == true ? "Hide Visual Query Builder" : "Show Visual Query Builder"
        case #selector(showTable(_:)):
            menuItem.state = table?.view == .grid ? .on : .off
        case #selector(showRecordView(_:)):
            menuItem.state = table?.view == .record ? .on : .off
        case #selector(setPageSize(_:)):
            menuItem.state = table?.pagination.pageSize == menuItem.tag ? .on : .off
        case #selector(deleteRows(_:)):
            guard let table else { break }
            let grid = table.grid
            let rows = grid.selectedRows.filteredIndexSet { grid.rows.indices.contains($0) && !grid.rows[$0].isNew }
            menuItem.title = !rows.isEmpty && rows.allSatisfy { grid.rows[$0].isDeleted } ? "Keep Rows" : "Delete Rows"
        default:
            break
        }
    }

    /// A shared command (`RelationalWindowController.sharedCommands`) for the selected table: Run runs its query, Stop
    /// stops it, ⌘B shows or hides the builder, and Clear Filter empties the filter bar and the builder.
    func performTableCommand(_ action: Selector, sender: Any?) {
        guard let table = selectedTable else { return }
        switch action {
        case #selector(runQuery(_:)): table.run()
        case #selector(stopQuery(_:)): table.stop()
        case #selector(toggleQueryBuilder(_:)): table.toggleBuilder()
        case #selector(clearQuery(_:)): table.clearFilter()
        default: break
        }
    }

    // MARK: Rows

    /// Row ▸ Add Row (⌘D, Insert Document's key in a MongoDB window): a new row, at its defaults.
    @objc func insertDocument(_ sender: Any?) { selectedTable?.addRow() }

    /// Row ▸ Duplicate Row (⇧⌘D).
    @objc func duplicateRows(_ sender: Any?) { selectedTable?.duplicateSelectedRows() }

    /// Row ▸ Delete Rows: marked to be deleted when the changes are submitted (or kept again, when they all are).
    @objc func deleteRows(_ sender: Any?) { selectedTable?.deleteSelectedRows() }

    /// Row ▸ Edit Value…: the selected cell in the value editor.
    @objc func editCellValue(_ sender: Any?) { selectedTable?.editSelectedValue() }

    @objc func setCellNull(_ sender: Any?) { selectedTable?.setSelectionToNull() }

    @objc func setCellDefault(_ sender: Any?) { selectedTable?.setSelectionToDefault() }

    /// Row ▸ Submit Changes (⇧⌘S): every change waiting, in one transaction.
    @objc func submitChanges(_ sender: Any?) {
        guard let table = selectedTable else { return }
        Task { await table.submit() }
    }

    @objc func revertChanges(_ sender: Any?) { selectedTable?.revert() }

    /// Row ▸ Preview SQL…: what Submit sends, in a sheet.
    @objc func previewChanges(_ sender: Any?) { selectedTable?.showPreview() }

    @objc func goToReferencedRow(_ sender: Any?) { selectedTable?.goToReferencedRow() }

    /// Row ▸ Rows Referencing This ▸ (an item's tag is the reference's place among the table's): the rows in another table
    /// that point at the selected one. The submenu's own item does nothing; `RelationalReferencingRowsMenu` fills it.
    @objc func openRowsReferencing(_ sender: Any?) {
        guard let table = selectedTable, let item = sender as? NSMenuItem, item.submenu == nil else { return }
        let references = table.referencingRows()
        guard references.indices.contains(item.tag) else { return }
        table.openReferencingRows(references[item.tag].reference)
    }

    /// Query ▸ Filter by Selected Value: `column = value` (IS NULL for NULL) becomes the WHERE, and the rows run.
    @objc func filterBySelectedValue(_ sender: Any?) { selectedTable?.filterBySelection() }

    /// Query ▸ Add Selected Value to Query Builder: the selected cell as a condition in the builder.
    @objc func addSelectedValueToQuery(_ sender: Any?) { selectedTable?.addSelectionToQuery() }

    /// Query ▸ Reverse Sort: every column of the ORDER BY sorted the other way.
    @objc func reverseSort(_ sender: Any?) { selectedTable?.reverseSort() }

    // MARK: Pages and views

    /// Query ▸ Count Rows.
    @objc func countDocuments(_ sender: Any?) { selectedTable?.countRows() }

    @objc func firstPage(_ sender: Any?) { selectedTable?.firstPage() }

    @objc func previousPage(_ sender: Any?) { selectedTable?.previousPage() }

    @objc func nextPage(_ sender: Any?) { selectedTable?.nextPage() }

    @objc func lastPage(_ sender: Any?) { selectedTable?.lastPage() }

    /// Query ▸ Page Size ▸ (the size is the item's tag).
    @objc func setPageSize(_ sender: Any?) {
        guard let size = (sender as? NSMenuItem)?.tag, size > 0 else { return }
        selectedTable?.setPageSize(size)
    }

    /// View ▸ Table View (⌥⌘2).
    @objc func showTable(_ sender: Any?) { selectedTable?.view = .grid }

    /// View ▸ Record View (⌥⌘4).
    @objc func showRecordView(_ sender: Any?) { selectedTable?.view = .record }

    /// Query ▸ Open Query in Console: the table's query, as SQL, in a new console.
    @objc func openQueryInConsole(_ sender: Any?) { selectedTable?.openInConsole() }

    // MARK: Closing and quitting

    /// Before the window closes: tables with changes that haven't been submitted ask whether to discard them. False when
    /// it asked (it closes the window itself once answered, so the window's other questions come after).
    func tablesAllowClose(_ sender: NSWindow) -> Bool {
        let changed = workspace.tabs.compactMap(\.table).filter(\.hasChanges)
        guard !changed.isEmpty else { return true }
        askToDiscard(changed, when: "Close the window", over: sender) { sender.performClose(nil) }
        return false
    }

    /// Before a connection disconnects: its tables' unsubmitted changes are confirmed, then `disconnect` goes ahead.
    func confirmDiscardingTableChanges(of id: ConnectionProfile.ID, then disconnect: @escaping () -> Void) {
        let changed = workspace.tabs.filter { $0.connection.id == id }.compactMap(\.table).filter(\.hasChanges)
        guard !changed.isEmpty, let window = presentingWindow else { return disconnect() }
        askToDiscard(changed, when: "Disconnect", over: window, then: disconnect)
    }

    /// Asks whether to drop the changes waiting in some tables before `action`; `proceed` runs once they're dropped.
    private func askToDiscard(_ changed: [RelationalTableModel], when action: String, over window: NSWindow, then proceed: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = changed.count == 1 ? "\(action) without submitting the changes to \(changed[0].object.name)?"
            : "\(action) without submitting the changes to \(changed.count) tables?"
        alert.informativeText = "The changes haven’t been sent to the server. They’re lost when the tabs close."
        alert.addButton(withTitle: "Discard Changes").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            for table in changed { table.revert() }
            proceed()
        }
    }

    // MARK: What the area adds to the window

    /// The inspector panes and drawer panels tables offer.
    var tablePanels: [RelationalPanel] { [] }

    /// Menu items tables add beyond the menu bar's own (they go at the end of their menus): the selected cell as the
    /// filter or as a builder condition, and Reverse Sort, so the context menu's commands have menu bar items too.
    static var tableMenuItems: [MenuBuilder.Extra] {
        [
            MenuBuilder.Extra(menu: .query, item: MenuBuilder.item("Filter by Selected Value", #selector(filterBySelectedValue(_:)))),
            MenuBuilder.Extra(menu: .query, item: MenuBuilder.item("Add Selected Value to Query Builder", #selector(addSelectedValueToQuery(_:)))),
            MenuBuilder.Extra(menu: .query, item: MenuBuilder.item("Reverse Sort", #selector(reverseSort(_:)))),
        ]
    }

    /// Toolbar buttons tables add.
    var tableToolbarButtons: [RelationalToolbarButton] { [] }
}

extension RelationalTableModel {
    /// Asks before PuggleDB quits with table changes that haven't been submitted. Nil when there are none.
    static func confirmQuitting(_ app: AppModel) -> NSApplication.TerminateReply? {
        let changed = app.relationalWindows.flatMap { $0.workspace.tabs.compactMap(\.table) }.filter(\.hasChanges)
        guard !changed.isEmpty else { return nil }
        let alert = NSAlert()
        alert.messageText = changed.count == 1 ? "Quit without submitting the changes to \(changed[0].object.name)?"
            : "Quit without submitting the changes to \(changed.count) tables?"
        alert.informativeText = "The changes haven’t been sent to the server. They’re lost when PuggleDB quits. To keep them, cancel and submit them first."
        alert.addButton(withTitle: "Quit").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }
}

/// Row ▸ Rows Referencing This's submenu in a SQL window: the foreign keys that point at the selected row's table, each
/// opening the rows that point at the selected row, filled each time it opens from the key window's table tab.
final class RelationalReferencingRowsMenu: NSObject, NSMenuDelegate {
    static let shared = RelationalReferencingRowsMenu()

    /// The submenu, for MenuBuilder.
    static func makeMenu() -> NSMenu {
        let menu = NSMenu(title: "Rows Referencing This")
        menu.delegate = shared
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let table = (NSApp.keyWindow?.windowController as? RelationalWindowController)?.selectedTable
        for item in Self.items(for: table) { menu.addItem(item) }
    }

    /// The submenu's items for a table tab: each foreign key pointing at its table (disabled when the selected row has
    /// nothing for it to point at), or a line saying there are none.
    static func items(for table: RelationalTableModel?) -> [NSMenuItem] {
        let references = table?.referencingRows() ?? []
        guard let table, !references.isEmpty else {
            return [NSMenuItem(title: "No Foreign Keys Point Here", action: nil, keyEquivalent: "")]
        }
        return references.enumerated().map { index, entry in
            let item = NSMenuItem(title: RelationalTableModel.title(of: entry.reference, from: table.object.schema),
                                  action: entry.whereClause == nil ? nil : #selector(RelationalWindowController.openRowsReferencing(_:)), keyEquivalent: "")
            item.tag = index
            return item
        }
    }
}
