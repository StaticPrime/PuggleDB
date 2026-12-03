import AppKit
import PuggleDBKit

/// What MySQL adds to the shared table tabs (Table area): a table tab is the shared `RelationalTableModel` (pages,
/// filters and sorting kept in step with the visual query builder, edits submitted together with Preview SQL and read
/// back as stored, foreign keys to follow, the record view), writing MySQL through the dialect's query writing: pages
/// with LIMIT and OFFSET, each row change one statement finding its row by key (or, for a table without one, by every
/// value it had, LIMIT 1, which the tab's banner explains), generated columns left to the server. FLOAT values have
/// every digit: a table with a FLOAT column has its pages read as the dialect asks (`asksForExactNumbers`), since MySQL's
/// text rows round them. The builder reads the filter bar back MySQL's way (`MySQLTableSupport.swift`), and ENUM and SET
/// values are picked from their labels in the value editor (JSON laid out, binary from and to files, BIT as binary digits
/// and spatial values as WKT, each checked as it's typed). The commands are the shared ones (Add Row, Submit Changes,
/// Preview SQL…, Go to Referenced Row…); MySQL needs none of its own.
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
