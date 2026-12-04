import AppKit
import PuggleDBKit

/// The PostgreSQL window's administration commands: Roles (and Manage Users, the roles that can log in), Privileges,
/// Server Status with its Activity, Locks and Settings, Table Health and the Query Profiler. They act on what the explorer
/// has selected (or, from its context menu, the row clicked), else the selected tab's connection. The commands a MongoDB
/// window has too (Manage Roles, Manage Users, Server Status, Query Profiler) share its selectors.
extension PostgresWindowController {
    func canPerformAdminCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(manageRoles(_:)), #selector(manageUsers(_:)), #selector(showServerStatus(_:)), #selector(showServerActivity(_:)),
             #selector(showServerLocks(_:)), #selector(showServerSettings(_:)), #selector(showQueryProfiler(_:)), #selector(showTableHealth(_:)):
            return adminConnection(for: workspace.treeSelection) != nil
        case #selector(showPrivileges(_:)):
            return privilegeTarget(for: workspace.treeSelection) != nil
        default:
            return nil
        }
    }

    /// The connected connection a selection is on, else the selected tab’s, else the window’s only one (as the toolbar
    /// does).
    func adminConnection(for selection: PostgresTreeSelection?) -> PostgresOpenConnection? {
        let connection = selection.flatMap { workspace.connection($0.connectionID) } ?? workspace.selectedTab?.connection
            ?? (workspace.connections.count == 1 ? workspace.connections.first : nil)
        return connection?.session != nil ? connection : nil
    }

    /// The database a selection is in, else the selected tab's, else the connection's own.
    func adminDatabase(for selection: PostgresTreeSelection?, on connection: PostgresOpenConnection) -> String {
        if let database = selection?.database { return database }
        if let tab = workspace.selectedTab, tab.connection.id == connection.id { return tab.database }
        return connection.profile.initialDatabase
    }

    // MARK: Roles

    @objc func manageRoles(_ sender: Any?) {
        openRoles(for: workspace.treeSelection)
    }

    /// Manage Users: the roles that can log in.
    @objc func manageUsers(_ sender: Any?) {
        openRoles(for: workspace.treeSelection, showing: .login)
    }

    func openRoles(for selection: PostgresTreeSelection?, showing filter: PostgresRolesModel.Filter? = nil) {
        guard let connection = adminConnection(for: selection) else { return }
        workspace.openRoles(in: connection, showing: filter)
    }

    // MARK: Privileges

    @objc func showPrivileges(_ sender: Any?) {
        openPrivileges(for: workspace.treeSelection)
    }

    func openPrivileges(for selection: PostgresTreeSelection?) {
        guard let (connection, target) = privilegeTarget(for: selection) else { return }
        workspace.openPrivileges(of: target, in: connection)
    }

    /// The object whose privileges a selection shows: a table, view or sequence, a schema, a database, a function.
    func privilegeTarget(for selection: PostgresTreeSelection?) -> (PostgresOpenConnection, PostgresPrivilegeTarget)? {
        guard let selection, let connection = workspace.connection(selection.connectionID), connection.session != nil else { return nil }
        switch selection {
        case .relation(_, let ref):
            let kind = connection.database(ref.database)?.schema(ref.schema)?.relations?.first { $0.ref == ref }?.kind
            return (connection, .relation(ref, kind: kind))
        case .schema(_, let database, let schema):
            return (connection, .schema(database: database, name: schema))
        case .database(_, let database):
            return (connection, .database(database))
        case .function(_, let database, let schema, let oid):
            guard let function = connection.database(database)?.schema(schema)?.functions?.first(where: { $0.oid == oid }) else { return nil }
            return (connection, .function(database: database, function))
        case .connection, .folder:
            return nil
        }
    }

    // MARK: Server status

    @objc func showServerStatus(_ sender: Any?) {
        openServerStatus(.charts, for: workspace.treeSelection)
    }

    @objc func showServerActivity(_ sender: Any?) {
        openServerStatus(.activity, for: workspace.treeSelection)
    }

    @objc func showServerLocks(_ sender: Any?) {
        openServerStatus(.locks, for: workspace.treeSelection)
    }

    @objc func showServerSettings(_ sender: Any?) {
        openServerStatus(.settings, for: workspace.treeSelection)
    }

    func openServerStatus(_ pane: PostgresServerStatusModel.Pane, for selection: PostgresTreeSelection?) {
        guard let connection = adminConnection(for: selection) else { return }
        workspace.openServerStatus(in: connection, pane: pane)
    }

    // MARK: Tables and statements

    @objc func showTableHealth(_ sender: Any?) {
        openTableHealth(for: workspace.treeSelection)
    }

    func openTableHealth(for selection: PostgresTreeSelection?) {
        guard let connection = adminConnection(for: selection) else { return }
        let model = workspace.openTableHealth(of: adminDatabase(for: selection, on: connection), in: connection, schema: selection?.schema)
        if let relation = selection?.relation { model?.selection = [relation] }
    }

    @objc func showQueryProfiler(_ sender: Any?) {
        openProfiler(for: workspace.treeSelection)
    }

    func openProfiler(for selection: PostgresTreeSelection?) {
        guard let connection = adminConnection(for: selection) else { return }
        workspace.openProfiler(in: connection, database: adminDatabase(for: selection, on: connection))
    }

    // MARK: Toolbar

    /// The toolbar's PostgreSQL tools and transfers.
    enum AdminTransferItem {
        static let importData = NSToolbarItem.Identifier("Import")
        static let export = NSToolbarItem.Identifier("Export")
        static let roles = NSToolbarItem.Identifier("Roles")
        static let activity = NSToolbarItem.Identifier("Activity")
        static let status = NSToolbarItem.Identifier("ServerStatus")
        static let all = [importData, export, roles, activity, status]
    }

    func makeAdminTransferToolbarItem(_ identifier: NSToolbarItem.Identifier) -> NSToolbarItem? {
        let made: (String, String, String, Selector)
        switch identifier {
        case AdminTransferItem.importData:
            made = ("Import", "square.and.arrow.down", "Import CSV, TSV or JSON into a Table (⇧⌘I)", #selector(importDocuments(_:)))
        case AdminTransferItem.export:
            made = ("Export", "square.and.arrow.up", "Export Rows to CSV, TSV, JSON or SQL (⇧⌘X)", #selector(exportDocuments(_:)))
        case AdminTransferItem.roles:
            made = ("Roles", "person.badge.key", "The Server’s Roles and Users", #selector(manageRoles(_:)))
        case AdminTransferItem.activity:
            made = ("Activity", "bolt.horizontal", "What the Server’s Processes Are Running", #selector(showServerActivity(_:)))
        case AdminTransferItem.status:
            made = ("Status", "gauge.with.dots.needle.33percent", "Server Status (⌥⌘S)", #selector(showServerStatus(_:)))
        default:
            return nil
        }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = made.0
        item.paletteLabel = made.0
        item.toolTip = made.2
        item.image = NSImage(systemSymbolName: made.1, accessibilityDescription: made.0)
        item.target = self
        item.action = made.3
        item.isBordered = true
        // Export and the server's tools are the main ones: the last to go to the » menu when the window runs short of room.
        if identifier != AdminTransferItem.importData, identifier != AdminTransferItem.roles { item.visibilityPriority = .high }
        return item
    }
}
