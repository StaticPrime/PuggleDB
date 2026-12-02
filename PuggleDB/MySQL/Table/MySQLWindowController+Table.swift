import AppKit
import PuggleDBKit

/// What MySQL adds to the shared table tabs (Table area): a table tab is the shared `RelationalTableModel` (pages,
/// filters and sorting, the visual query builder, edits submitted in one transaction), and its commands (Add Row,
/// Submit Changes, Preview SQL…, Go to Referenced Row…) are the shared ones. The commands MySQL alone needs go here,
/// checked by `canPerformMySQLTableCommand`. Until the area adds them, there are none.
extension MySQLWindowController {
    /// Whether one of MySQL's own table commands can run now; nil for a command that isn't the area's.
    func canPerformMySQLTableCommand(_ action: Selector) -> Bool? { nil }

    /// Sets one of the area's items' titles just before it shows. The title starts as the menu bar's
    /// (`MenuBuilder.followedTitle`).
    func updateMySQLTableItem(_ menuItem: NSMenuItem) {}

    /// The shared table commands a MySQL window has no use for, hidden from its menu bar. None yet.
    static var mySQLTableUnusedCommands: Set<Selector> { [] }

    /// The inspector panes and drawer panels the area adds to a MySQL window.
    var mySQLTablePanels: [RelationalPanel] { [] }

    /// Menu items the area adds beyond the menu bar's own (at the end of their menus).
    static var mySQLTableMenuItems: [MenuBuilder.Extra] { [] }

    /// Toolbar buttons the area adds.
    var mySQLTableToolbarButtons: [RelationalToolbarButton] { [] }
}
