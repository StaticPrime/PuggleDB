import AppKit
import PuggleDBKit

/// What MySQL adds to the shared structure, definition and diagram tabs (Structure area): those tabs are the shared
/// `RelationalStructureModel`, `RelationalDDLModel` and `RelationalDiagramModel`, writing their SQL through the dialect's
/// DDL writer, and their commands (Structure, Show DDL, Script As ▸, New Object ▸, Add Column…, Show Diagram) are the
/// shared ones. The commands MySQL alone needs go here, checked by `canPerformMySQLStructureCommand`. Until the area
/// adds them, there are none.
extension MySQLWindowController {
    /// Whether one of MySQL's own structure commands can run now; nil for a command that isn't the area's.
    func canPerformMySQLStructureCommand(_ action: Selector) -> Bool? { nil }

    /// Sets one of the area's items' titles just before it shows. The title starts as the menu bar's
    /// (`MenuBuilder.followedTitle`).
    func updateMySQLStructureItem(_ menuItem: NSMenuItem) {}

    /// The shared structure commands a MySQL window has no use for, hidden from its menu bar. None yet.
    static var mySQLStructureUnusedCommands: Set<Selector> { [] }

    /// The inspector panes and drawer panels the area adds to a MySQL window.
    var mySQLStructurePanels: [RelationalPanel] { [] }

    /// Menu items the area adds beyond the menu bar's own (at the end of their menus).
    static var mySQLStructureMenuItems: [MenuBuilder.Extra] { [] }

    /// Toolbar buttons the area adds.
    var mySQLStructureToolbarButtons: [RelationalToolbarButton] { [] }
}
