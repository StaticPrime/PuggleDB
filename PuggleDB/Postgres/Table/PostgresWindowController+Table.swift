import AppKit
import PuggleDBKit

/// A PostgreSQL window's commands for its table tabs. The ones it shares with MongoDB's collection tabs keep their
/// selectors and are given rows' words (Run Query, Count Rows, Add Row for Insert Document's ⌘D, the paging, the
/// builder's switch); PostgreSQL's own (Submit Changes, Set NULL, Go to Referenced Row…) are here too. Each acts on the
/// selected tab's table.
extension PostgresWindowController {
    /// The selected tab's table, when it's a table tab.
    var selectedTable: PostgresTableModel? { workspace.selectedTab?.table }

    /// Whether the keyboard is in the tabs' area rather than the explorer.
    var isTableContentFocused: Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return !responder.isDescendant(of: explorer.view)
    }

    /// Whether a table command can run now; nil for a command that isn't one.
    func canPerformTableCommand(_ action: Selector) -> Bool? {
        let table = selectedTable
        let grid = table?.grid
        switch action {
        case #selector(runQuery(_:)), #selector(clearQuery(_:)), #selector(toggleQueryBuilder(_:)), #selector(showTable(_:)),
             #selector(showRecordView(_:)), #selector(openQueryInConsole(_:)), #selector(setPageSize(_:)):
            return table != nil
        case #selector(stopQuery(_:)):
            return table?.isRunning == true
        case #selector(countDocuments(_:)):
            return table.map { $0.ranQuery != nil && !$0.isCounting } ?? false
        case #selector(firstPage(_:)), #selector(previousPage(_:)):
            return table?.canGoToPrevious == true
        case #selector(nextPage(_:)):
            return table?.canGoToNext == true
        case #selector(lastPage(_:)):
            return table?.canGoToLast == true
        case #selector(insertDocument(_:)):
            return table.map { $0.editing.allowsChanges && !$0.grid.columns.isEmpty } ?? false
        case #selector(duplicateRows(_:)):
            return table.map { $0.editing.allowsChanges && !$0.grid.selectedRows.isEmpty } ?? false
        case #selector(deleteRows(_:)):
            guard let table, let grid, table.editing.allowsChanges else { return false }
            return grid.selectedRows.contains { grid.rows.indices.contains($0) && (table.editing == .full || grid.rows[$0].isNew) }
        case #selector(editCellValue(_:)):
            return grid?.selectedCells.isEmpty == false
        case #selector(setCellNull(_:)):
            guard let grid else { return false }
            return grid.selectedCells.contains { grid.canEdit(row: $0.row, column: $0.column) && grid.columns[$0.column].isNullable }
        case #selector(setCellDefault(_:)):
            guard let grid else { return false }
            return grid.selectedCells.contains { grid.canSetDefault(row: $0.row, column: $0.column) }
        case #selector(submitChanges(_:)), #selector(revertChanges(_:)), #selector(previewChanges(_:)):
            return table.map { $0.hasChanges && !$0.isSubmitting } ?? false
        case #selector(goToReferencedRow(_:)):
            return table?.referencedRow() != nil
        case #selector(openReferencingRows(_:)):
            return table.map { !$0.referencingRows().isEmpty } ?? false
        default:
            return nil
        }
    }

    /// Gives the commands shared with MongoDB's windows the words for rows (MongoDB's controller gives them theirs back).
    func retitleTableCommand(_ item: NSMenuItem) {
        switch item.action {
        case #selector(runQuery(_:)) where selectedTable != nil:
            item.title = "Run Query"
        case #selector(countDocuments(_:)):
            item.title = "Count Rows"
        case #selector(insertDocument(_:)):
            item.title = "Add Row"
        case #selector(toggleQueryBuilder(_:)):
            item.title = selectedTable?.showsBuilder == true ? "Hide Visual Query Builder" : "Show Visual Query Builder"
        case #selector(showTable(_:)):
            item.state = selectedTable?.view == .grid ? .on : .off
        default:
            break
        }
    }

    // MARK: Shared with MongoDB's collection tabs

    /// Run (⌘↩) and Stop, shared with consoles: they act on the selected tab, whichever kind it is.
    @objc func runQuery(_ sender: Any?) {
        if let console = selectedConsole { console.runAtCursor() } else { selectedTable?.run() }
    }

    @objc func stopQuery(_ sender: Any?) {
        if let console = selectedConsole { console.stop() } else { selectedTable?.stop() }
    }
    @objc func countDocuments(_ sender: Any?) { selectedTable?.countRows() }
    @objc func clearQuery(_ sender: Any?) { selectedTable?.clearFilter() }
    @objc func firstPage(_ sender: Any?) { selectedTable?.firstPage() }
    @objc func previousPage(_ sender: Any?) { selectedTable?.previousPage() }
    @objc func nextPage(_ sender: Any?) { selectedTable?.nextPage() }
    @objc func lastPage(_ sender: Any?) { selectedTable?.lastPage() }
    @objc func toggleQueryBuilder(_ sender: Any?) { selectedTable?.toggleBuilder() }
    @objc func showTable(_ sender: Any?) { selectedTable?.view = .grid }

    @objc func setPageSize(_ sender: Any?) {
        guard let size = (sender as? NSMenuItem)?.tag, size > 0 else { return }
        selectedTable?.setPageSize(size)
    }

    /// ⌘D, Insert Document in a MongoDB window: a new row, at its defaults.
    @objc func insertDocument(_ sender: Any?) { selectedTable?.addRow() }

    // MARK: PostgreSQL's own

    @objc func showRecordView(_ sender: Any?) { selectedTable?.view = .record }
    @objc func duplicateRows(_ sender: Any?) { selectedTable?.duplicateSelectedRows() }
    @objc func deleteRows(_ sender: Any?) { selectedTable?.deleteSelectedRows() }
    @objc func editCellValue(_ sender: Any?) { selectedTable?.editSelectedValue() }
    @objc func setCellNull(_ sender: Any?) { selectedTable?.setSelectionToNull() }
    @objc func setCellDefault(_ sender: Any?) { selectedTable?.setSelectionToDefault() }
    @objc func revertChanges(_ sender: Any?) { selectedTable?.revert() }
    @objc func previewChanges(_ sender: Any?) { selectedTable?.showPreview() }
    @objc func goToReferencedRow(_ sender: Any?) { selectedTable?.goToReferencedRow() }
    @objc func openQueryInConsole(_ sender: Any?) { selectedTable?.openInConsole() }

    @objc func submitChanges(_ sender: Any?) {
        guard let table = selectedTable else { return }
        Task { await table.submit() }
    }

    /// One of Rows Referencing This's items: its tag is the reference's place among the table's.
    @objc func openReferencingRows(_ sender: Any?) {
        guard let table = selectedTable, let index = (sender as? NSMenuItem)?.tag else { return }
        let references = table.referencingRows()
        guard references.indices.contains(index) else { return }
        table.openReferencingRows(references[index].reference)
    }

    /// Before the window closes: tables with changes that haven't been submitted ask first, then consoles with
    /// transactions open. Once answered, the window closes again with `performClose`, so the jobs running on its
    /// connections are asked about after.
    func tablesAndConsolesAllowClose(_ sender: NSWindow) -> Bool {
        let changed = workspace.tabs.compactMap(\.table).filter(\.hasChanges)
        guard !changed.isEmpty else { return shouldCloseWithConsoles() }
        askToDiscard(changed, when: "Close the window", over: sender) { sender.performClose(nil) }
        return false
    }

    /// Disconnecting closes the connection's tabs: with changes that haven't been submitted in its tables, it asks
    /// first, and `disconnect` runs once they may go.
    func confirmDiscardingTableChanges(of id: ConnectionProfile.ID, then disconnect: @escaping () -> Void) {
        let changed = workspace.tabs.filter { $0.connection.id == id }.compactMap(\.table).filter(\.hasChanges)
        guard !changed.isEmpty, let window = presentingWindow else { return disconnect() }
        askToDiscard(changed, when: "Disconnect", over: window, then: disconnect)
    }

    private func askToDiscard(_ changed: [PostgresTableModel], when action: String, over window: NSWindow, then proceed: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = changed.count == 1 ? "\(action) without submitting the changes to \(changed[0].relation.name)?"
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
}

extension PostgresTableModel {
    /// Asks before quitting drops changes that table tabs haven't submitted; nil when no tab has any.
    static func confirmQuitting(_ app: AppModel) -> NSApplication.TerminateReply? {
        let changed = app.postgresWindows.flatMap { $0.workspace.tabs.compactMap(\.table) }.filter(\.hasChanges)
        guard !changed.isEmpty else { return nil }
        let alert = NSAlert()
        alert.messageText = changed.count == 1 ? "Quit without submitting the changes to \(changed[0].relation.name)?"
            : "Quit without submitting the changes to \(changed.count) tables?"
        alert.informativeText = "The changes haven’t been sent to the server. They’re lost when PuggleDB quits. To keep them, cancel and submit them first."
        alert.addButton(withTitle: "Quit").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }
}

/// The menu bar's Rows Referencing This: a submenu listing the tables whose foreign keys point at the selected
/// table, filled each time it opens from the key window's table tab.
@MainActor
final class PostgresReferencingRowsMenu: NSObject, NSMenuDelegate {
    static let shared = PostgresReferencingRowsMenu()

    /// The submenu, for MenuBuilder.
    static func makeMenu() -> NSMenu {
        let menu = NSMenu(title: "Rows Referencing This")
        menu.delegate = shared
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let table = (NSApp.keyWindow?.windowController as? PostgresWindowController)?.selectedTable
        let references = table?.referencingRows() ?? []
        guard let table, !references.isEmpty else {
            menu.addItem(NSMenuItem(title: "No Tables Refer to This One", action: nil, keyEquivalent: ""))
            return
        }
        for (index, entry) in references.enumerated() {
            let item = NSMenuItem(title: PostgresTableModel.title(of: entry.reference, from: table.relation.schema),
                                  action: entry.whereClause == nil ? nil : #selector(PostgresWindowController.openReferencingRows(_:)), keyEquivalent: "")
            item.tag = index
            menu.addItem(item)
        }
    }
}
