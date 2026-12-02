import AppKit
import PuggleDBKit

/// What MySQL adds to the shared transfers (Transfer area): Import…, Export…, Dump to SQL File…, Run SQL File…, Generate
/// Scripts…, copying and pasting tables and saving them as tasks are the shared sheets, reaching MySQL through the
/// dialect's transfer support. The commands MySQL alone needs go here, checked by `canPerformMySQLTransferCommand`.
/// Until the area adds them, there are none.
extension MySQLWindowController {
    /// Whether one of MySQL's own transfer commands can run now; nil for a command that isn't the area's.
    func canPerformMySQLTransferCommand(_ action: Selector) -> Bool? { nil }

    /// Sets one of the area's items' titles just before it shows. The title starts as the menu bar's
    /// (`MenuBuilder.followedTitle`).
    func updateMySQLTransferItem(_ menuItem: NSMenuItem) {}

    /// The shared transfer commands a MySQL window has no use for, hidden from its menu bar. None yet.
    static var mySQLTransferUnusedCommands: Set<Selector> { [] }

    /// The inspector panes and drawer panels the area adds to a MySQL window.
    var mySQLTransferPanels: [RelationalPanel] { [] }

    /// Menu items the area adds beyond the menu bar's own (at the end of their menus).
    static var mySQLTransferMenuItems: [MenuBuilder.Extra] { [] }

    /// Toolbar buttons the area adds.
    var mySQLTransferToolbarButtons: [RelationalToolbarButton] { [] }
}
