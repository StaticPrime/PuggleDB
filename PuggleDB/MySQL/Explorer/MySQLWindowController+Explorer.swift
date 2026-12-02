import AppKit
import PuggleDBKit

/// What MySQL adds to the shared explorer (Explorer area): the sidebar itself is the shared `RelationalExplorerController`
/// showing the dialect's `MySQLExplorerTree` (databases with their tables, views, routines, triggers and events; users
/// and roles; Aurora's instances), and its shared commands (New Database…, Drop Database…, Rename, Drop, Truncate,
/// Duplicate, Find in Explorer, Copy Qualified Name…) work as they do for every SQL kind. The commands, panes and
/// menu items MySQL alone needs go here, checked by `canPerformMySQLExplorerCommand`. Until the area adds them, there
/// are none.
extension MySQLWindowController {
    /// Whether one of MySQL's own explorer commands can run now; nil for a command that isn't the area's.
    func canPerformMySQLExplorerCommand(_ action: Selector) -> Bool? { nil }

    /// Sets one of the area's items' titles just before it shows. The title starts as the menu bar's
    /// (`MenuBuilder.followedTitle`).
    func updateMySQLExplorerItem(_ menuItem: NSMenuItem) {}

    /// The shared explorer commands a MySQL window has no use for: MySQL has no schemas inside a database (what MySQL
    /// calls a schema is the database), so New Schema… and Drop Schema… are hidden.
    static var mySQLExplorerUnusedCommands: Set<Selector> {
        [#selector(newSchema(_:)), #selector(dropSchema(_:))]
    }

    /// The inspector panes and drawer panels the area adds to a MySQL window.
    var mySQLExplorerPanels: [RelationalPanel] { [] }

    /// Menu items the area adds beyond the menu bar's own (at the end of their menus).
    static var mySQLExplorerMenuItems: [MenuBuilder.Extra] { [] }

    /// Toolbar buttons the area adds.
    var mySQLExplorerToolbarButtons: [RelationalToolbarButton] { [] }
}
