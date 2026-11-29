import AppKit
import PuggleDBKit
import SwiftUI

/// The SQL window's commands for objects' structure and definitions (Structure area): Structure and Show DDL (shared
/// with PostgreSQL's windows), Script As ▸ (a script of the selected object, `scriptAs` with the kind as the item's
/// tag, see `scriptKinds`), and Show Diagram. The shared commands come here through `performStructureCommand` when a
/// structure, definition or diagram is the selected tab. Until the Structure area builds them, they're disabled.
extension RelationalWindowController {
    /// The selected tab's structure, if it's one.
    var selectedStructure: RelationalStructureModel? { workspace.selectedTab?.structure }

    /// The kinds of script Script As ▸ offers, in its order; each item's tag is its index here.
    static let scriptKinds = RelationalScriptKind.allCases

    /// Whether a structure command can run now; nil for a command that isn't the area's.
    func canPerformStructureCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(showStructure(_:)), #selector(showDDL(_:)), #selector(scriptAs(_:)), #selector(showDiagram(_:)):
            return false
        default:
            return nil
        }
    }

    /// Sets a structure command's item's title just before it shows (Script As ▸ offers only what the selected object
    /// can be scripted as). The title starts as the menu bar's (`MenuBuilder.followedTitle`).
    func updateStructureItem(_ menuItem: NSMenuItem) {}

    /// A shared command (`RelationalWindowController.sharedCommands`) for the selected structure, definition or diagram.
    func performStructureCommand(_ action: Selector, sender: Any?) {}

    /// Table ▸ Structure: the selected table's structure (`RelationalWorkspaceModel.openStructure`).
    @objc func showStructure(_ sender: Any?) {}

    /// Table ▸ Show DDL: the SQL that creates the selected object (`RelationalWorkspaceModel.openDDL`).
    @objc func showDDL(_ sender: Any?) {}

    /// Table ▸ Script As ▸ CREATE, ALTER, DROP… (the item's tag is the kind's index in `scriptKinds`).
    @objc func scriptAs(_ sender: Any?) {}

    /// Table ▸ Show Diagram: the selected database's (or schema's) tables and their foreign keys
    /// (`RelationalWorkspaceModel.openDiagram`).
    @objc func showDiagram(_ sender: Any?) {}

    // MARK: What the area adds to the window

    /// The inspector panes and drawer panels the structure area offers.
    var structurePanels: [RelationalPanel] { [] }

    /// Menu items the structure area adds beyond the menu bar's own (they go at the end of their menus).
    static var structureMenuItems: [MenuBuilder.Extra] { [] }

    /// Toolbar buttons the structure area adds.
    var structureToolbarButtons: [RelationalToolbarButton] { [] }
}
