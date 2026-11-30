import AppKit
import PuggleDBKit
import SwiftUI

/// The SQL window's commands for table tabs (Table area): their rows (Add Row ⌘D, Duplicate Row ⇧⌘D, Delete Rows, Edit
/// Value…, Set NULL, Set DEFAULT, Submit Changes ⇧⌘S, Revert Changes, Preview SQL…, Go to Referenced Row, Rows
/// Referencing This ▸), their pages, Count Rows, Table View and Record View, Open Query in Console, and the shared
/// commands (Run, Stop, Show Visual Query Builder, Clear Filter) when a table is the selected tab
/// (`performTableCommand`). They share PostgreSQL's selectors, so one menu item works in both windows; Rows Referencing
/// This is the SQL windows' own (`openRowsReferencing`, with `RelationalReferencingRowsMenu`). Until the Table area
/// builds them, they're disabled.
extension RelationalWindowController {
    /// The selected tab's table, if it's one.
    var selectedTable: RelationalTableModel? { workspace.selectedTab?.table }

    /// Whether a table command can run now; nil for a command that isn't the area's. The shared commands are asked only
    /// while a table is the selected tab.
    func canPerformTableCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(runQuery(_:)), #selector(stopQuery(_:)), #selector(toggleQueryBuilder(_:)), #selector(clearQuery(_:)):
            return false
        case #selector(insertDocument(_:)), #selector(duplicateRows(_:)), #selector(deleteRows(_:)), #selector(editCellValue(_:)),
             #selector(setCellNull(_:)), #selector(setCellDefault(_:)), #selector(submitChanges(_:)), #selector(revertChanges(_:)),
             #selector(previewChanges(_:)), #selector(goToReferencedRow(_:)), #selector(openRowsReferencing(_:)), #selector(countDocuments(_:)),
             #selector(firstPage(_:)), #selector(previousPage(_:)), #selector(nextPage(_:)), #selector(lastPage(_:)), #selector(setPageSize(_:)),
             #selector(showTable(_:)), #selector(showRecordView(_:)), #selector(openQueryInConsole(_:)):
            return false
        default:
            return nil
        }
    }

    /// Sets a table command's item's title and checkmark just before it shows (Table View's checkmark, the page size's).
    /// The title starts as the menu bar's (`MenuBuilder.followedTitle`).
    func updateTableItem(_ menuItem: NSMenuItem) {}

    /// A shared command (`RelationalWindowController.sharedCommands`) for the selected table.
    func performTableCommand(_ action: Selector, sender: Any?) {}

    // MARK: Rows

    /// Row ▸ Add Row (⌘D).
    @objc func insertDocument(_ sender: Any?) {}

    @objc func duplicateRows(_ sender: Any?) {}

    @objc func deleteRows(_ sender: Any?) {}

    @objc func editCellValue(_ sender: Any?) {}

    @objc func setCellNull(_ sender: Any?) {}

    @objc func setCellDefault(_ sender: Any?) {}

    @objc func submitChanges(_ sender: Any?) {}

    @objc func revertChanges(_ sender: Any?) {}

    @objc func previewChanges(_ sender: Any?) {}

    @objc func goToReferencedRow(_ sender: Any?) {}

    /// Row ▸ Rows Referencing This ▸ (a table and foreign key, from `representedObject`): the rows in another table that
    /// point at the selected one. The submenu's own item does nothing; `RelationalReferencingRowsMenu` fills it.
    @objc func openRowsReferencing(_ sender: Any?) {}

    // MARK: Pages and views

    /// Query ▸ Count Rows.
    @objc func countDocuments(_ sender: Any?) {}

    @objc func firstPage(_ sender: Any?) {}

    @objc func previousPage(_ sender: Any?) {}

    @objc func nextPage(_ sender: Any?) {}

    @objc func lastPage(_ sender: Any?) {}

    /// Query ▸ Page Size ▸ (the size is the item's tag).
    @objc func setPageSize(_ sender: Any?) {}

    /// View ▸ Table View (⌥⌘2).
    @objc func showTable(_ sender: Any?) {}

    /// View ▸ Record View (⌥⌘4).
    @objc func showRecordView(_ sender: Any?) {}

    /// Query ▸ Open Query in Console: the table's query, as SQL, in a new console.
    @objc func openQueryInConsole(_ sender: Any?) {}

    // MARK: Closing and quitting

    /// Before the window closes: tables with changes that haven't been submitted ask whether to discard them. False when
    /// it asked (it closes the window itself once answered).
    func tablesAllowClose(_ sender: NSWindow) -> Bool { true }

    /// Before a connection disconnects: its tables' unsubmitted changes are confirmed, then `disconnect` goes ahead.
    func confirmDiscardingTableChanges(of id: ConnectionProfile.ID, then disconnect: @escaping () -> Void) {
        disconnect()
    }

    // MARK: What the area adds to the window

    /// The inspector panes and drawer panels tables offer.
    var tablePanels: [RelationalPanel] { [] }

    /// Menu items tables add beyond the menu bar's own (they go at the end of their menus).
    static var tableMenuItems: [MenuBuilder.Extra] { [] }

    /// Toolbar buttons tables add.
    var tableToolbarButtons: [RelationalToolbarButton] { [] }
}

extension RelationalTableModel {
    /// Asks before PuggleDB quits with table changes that haven't been submitted. Nil when there are none.
    static func confirmQuitting(_ app: AppModel) -> NSApplication.TerminateReply? { nil }
}

/// Row ▸ Rows Referencing This's submenu in a SQL window: the foreign keys that point at the selected row's table, each
/// opening the rows that point at the selected row (Table area). It lists nothing until the Table area fills it.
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
        menu.addItem(NSMenuItem(title: "No Foreign Keys Point Here", action: nil, keyEquivalent: ""))
    }
}
