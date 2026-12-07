import AppKit
import PuggleDBKit
import SwiftUI

/// What Redshift adds to the shared explorer: the sidebar is the shared `RelationalExplorerController` showing the
/// dialect's explorer tree (the Kit's `RedshiftExplorerTree`), and its shared commands work as they do for every SQL kind.
///
/// Redshift's areas add to it through two hooks each, gathered here: `openRedshift<Area>Node` opens a node the area shows
/// in a tool of its own (double-click or Return), and `addRedshift<Area>Items` adds the area's items to a node's context
/// menu. The Details pane's Properties rows and sections are the catalog area's (`redshiftCatalogProperties`,
/// `readRedshiftCatalogDetails` and `redshiftCatalogDetailsSections`). The Description section edits COMMENT, as every SQL
/// kind's does.
extension RedshiftWindowController: RelationalExplorerKindSupport {
    /// Whether one of the explorer's Redshift commands can run now; nil for a command that isn't one of them.
    func canPerformRedshiftExplorerCommand(_ action: Selector) -> Bool? { nil }

    // MARK: RelationalExplorerKindSupport

    var explorerEditsDescriptions: Bool { false }

    /// The first area that opens the node opens it.
    func openExplorerNode(_ node: RelationalExplorerNode, connection: RelationalOpenConnection) -> Bool {
        let areas: [(RelationalExplorerNode, RelationalOpenConnection) -> Bool] = [
            openRedshiftSessionNode,
            openRedshiftCatalogNode,
            openRedshiftDDLNode,
            openRedshiftQueryNode,
            openRedshiftTransferNode,
            openRedshiftOpsNode,
            openRedshiftHealthNode,
            openRedshiftAccessNode,
            openRedshiftSharingNode,
            openRedshiftClusterNode,
            openRedshiftSignInNode,
        ]
        return areas.contains { $0(node, connection) }
    }

    func explorerProperties(for selection: RelationalTreeSelection, connection: RelationalOpenConnection) -> [(String, String)]? {
        redshiftCatalogProperties(for: selection, connection: connection)
    }

    func readExplorerDetails(for selection: RelationalTreeSelection, connection: RelationalOpenConnection) async throws -> RelationalTableDetails? {
        try await readRedshiftCatalogDetails(for: selection, connection: connection)
    }

    func explorerDetailsSections(for selection: RelationalTreeSelection, connection: RelationalOpenConnection) -> AnyView? {
        redshiftCatalogDetailsSections(for: selection, connection: connection)
    }

    /// Each area's items for the node a context menu is for; none when several rows are selected.
    func addExplorerItems(for selection: RelationalTreeSelection, connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {
        guard workspace.treeSelections.count <= 1, let node = selection.node else { return }
        addRedshiftSessionItems(for: node, connection: connection, to: menu)
        addRedshiftCatalogItems(for: node, connection: connection, to: menu)
        addRedshiftDDLItems(for: node, connection: connection, to: menu)
        addRedshiftQueryItems(for: node, connection: connection, to: menu)
        addRedshiftTransferItems(for: node, connection: connection, to: menu)
        addRedshiftOpsItems(for: node, connection: connection, to: menu)
        addRedshiftHealthItems(for: node, connection: connection, to: menu)
        addRedshiftAccessItems(for: node, connection: connection, to: menu)
        addRedshiftSharingItems(for: node, connection: connection, to: menu)
        addRedshiftClusterItems(for: node, connection: connection, to: menu)
        addRedshiftSignInItems(for: node, connection: connection, to: menu)
    }
}
