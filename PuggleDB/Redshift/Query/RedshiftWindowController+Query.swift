import AppKit
import PuggleDBKit

/// The Query area of a Redshift window: table tabs' pages, filters and row changes, the query builder, and estimated and
/// actual plans. They're the shared SQL window's, written in Redshift's SQL by the Kit's `RedshiftDialect`: what can be
/// changed is `RelationalTableModel.redshiftEditing`, and plans are `RedshiftDialect`'s `RelationalPlanSupport`
/// (`RedshiftPlanSupport.swift`), so the shared commands (Open Table, Count Rows, Submit Changes, Show Estimated Plan,
/// Show Actual Plan, Open Plan File…, Compare Plans) serve Redshift as they are, and the area adds none of its own.
///
/// Its menu items, commands and explorer items would join the window's through these hooks: `kindMenuItems` and
/// `canPerformAreaCommand` (RedshiftWindowController.swift), and `openExplorerNode` and `addExplorerItems` (`+Explorer`).
extension RedshiftWindowController {
    /// What the area adds to the menu bar: nothing, as the shared Table, Row and Query menus have its commands.
    static var redshiftQueryMenuItems: [MenuBuilder.Extra] { [] }

    /// Whether one of the area's commands can run now; nil for a command that isn't the area's, which every command is.
    func canPerformRedshiftQueryCommand(_ action: Selector) -> Bool? { nil }

    /// Opens a node the area shows in a tool of its own; the area has none (a table opens in the shared table tab).
    func openRedshiftQueryNode(_ node: RelationalExplorerNode, connection: RelationalOpenConnection) -> Bool { false }

    /// Adds the area's items to a node's context menu; the area adds none.
    func addRedshiftQueryItems(for node: RelationalExplorerNode, connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {}
}
