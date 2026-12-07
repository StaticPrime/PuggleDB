import AppKit
import PuggleDBKit
import SwiftUI

/// What Snowflake adds to the shared explorer: the sidebar is the shared `RelationalExplorerController` showing the
/// dialect's `SnowflakeExplorerTree` (Databases with their schemas and every kind of object in them, the system and
/// shared databases apart, then Warehouses, Roles and Users), read with SHOW and DESCRIBE so browsing never wakes a
/// warehouse. Its shared commands work as they do for every SQL kind, with DROP and rename naming a dynamic or Iceberg
/// table as one (`SnowflakeExplorerTree.ddlTarget(of:)`).
///
/// Snowflake's own items join the context menus: Use Warehouse on a warehouse, Use Role on a role, Use Database on a
/// database and Use Schema on a schema, which change the console in front (else the window's sessions) as the toolbar's
/// pickers do. The Description section edits COMMENT, as every SQL kind's does.
extension SnowflakeWindowController: RelationalExplorerKindSupport {
    /// Whether one of the area's commands can run now; nil for a command that isn't the area's. Warehouses, roles and
    /// users are renamed and dropped from their own tools, not the explorer.
    func canPerformSnowflakeExplorerCommand(_ action: Selector) -> Bool? {
        guard action == #selector(renameTable(_:)) || action == #selector(dropTable(_:)), let node = workspace.treeSelection?.node,
              let kind = SnowflakeExplorerKind(rawValue: node.kind), [.warehouse, .role, .user].contains(kind) else { return nil }
        return false
    }

    // MARK: RelationalExplorerKindSupport

    var explorerEditsDescriptions: Bool { false }

    func openExplorerNode(_ node: RelationalExplorerNode, connection: RelationalOpenConnection) -> Bool {
        openSnowflakeStageNode(node, connection: connection) || openSnowflakeAccessNode(node, connection: connection)
    }

    func explorerDetailsSections(for selection: RelationalTreeSelection, connection: RelationalOpenConnection) -> AnyView? { nil }

    func addExplorerItems(for selection: RelationalTreeSelection, connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {
        guard workspace.treeSelections.count <= 1, let node = selection.node, let kind = SnowflakeExplorerKind(rawValue: node.kind) else { return }
        addSnowflakeStageItems(for: node, connection: connection, to: menu)
        addSnowflakeAccessItems(for: node, connection: connection, to: menu)
        switch kind {
        case .warehouse:
            menu.command("Use Warehouse", #selector(useSnowflakeWarehouse(_:)), symbol: "cpu", in: .manage, representedObject: node.title)
        case .role:
            menu.command("Use Role", #selector(useSnowflakeRole(_:)), symbol: "person.badge.key", in: .manage, representedObject: node.title)
        case .database:
            if let name = node.database {
                menu.command("Use Database", #selector(useSnowflakeDatabase(_:)), symbol: "cylinder", in: .manage, representedObject: name)
            }
        case .schema:
            if let database = node.database, let schema = node.values["schema"] {
                menu.command("Use Schema", #selector(useSnowflakeSchema(_:)), symbol: "folder", in: .manage, representedObject: [database, schema])
            }
        default:
            break
        }
        addSnowflakeOpsExplorerItems(for: node, connection: connection, to: menu)
    }
}
