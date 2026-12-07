import AppKit
import PuggleDBKit

/// The Access area of a Redshift window: users, groups and roles (role hierarchies too), grants on every kind of
/// object and default privileges, and a Privileges tab for any object. Each command opens a tool tab or a sheet that
/// shows its SQL before it runs:
/// - Connection ▸ Users, Groups and Roles (the shared Security command, in Redshift's words): the cluster's or
///   workgroup's users, groups and roles, and who may use which IAM role (`RedshiftAccessModel`).
/// - Connection ▸ Privileges: who holds what on the object the explorer has selected (a database, schema, table, view,
///   function or procedure; a column, key or folder stands for its table, schema or database), edited in a grid
///   (`RedshiftAccessPrivilegesModel`); the connection's database with nothing selected.
/// - Connection ▸ Default Privileges: what objects made later in the selected database get (`RedshiftAccessDefaultsModel`).
/// - Connection ▸ New User…, New Group… and New Role….
///
/// Every database, schema, table, view, function, procedure and column in the explorer has Privileges in its context
/// menu; a database and a schema also have Default Privileges. The explorer lists no users, groups or roles: they
/// belong to the whole cluster or workgroup, and Users, Groups and Roles shows them. Nothing reads until a tab opens or
/// the person refreshes: on Serverless every query is billed.
extension RedshiftWindowController {
    /// What the area adds to the Connection menu, after the shared Users, Groups and Roles and Privileges.
    static var redshiftAccessMenuItems: [MenuBuilder.Extra] {
        [
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Default Privileges", #selector(showRedshiftDefaultPrivileges(_:)), symbol: "key.viewfinder")),
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("New User…", #selector(newRedshiftUser(_:)), symbol: "person.badge.plus")),
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("New Group…", #selector(newRedshiftGroup(_:)), symbol: "person.3")),
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("New Role…", #selector(newRedshiftRole(_:)), symbol: "person.2.badge.plus")),
        ]
    }

    /// Whether one of the area's commands can run now; nil for a command that isn't the area's.
    func canPerformRedshiftAccessCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(showSecurity(_:)):
            return accessConnection != nil
        case #selector(showPrivileges(_:)):
            guard let connection = accessConnection else { return false }
            return Self.privilegeObject(of: selectedAccessNode(on: connection), connection: connection) != nil
        case #selector(showRedshiftDefaultPrivileges(_:)):
            return accessConnection != nil && selectedDatabase != nil
        case #selector(newRedshiftUser(_:)), #selector(newRedshiftGroup(_:)), #selector(newRedshiftRole(_:)):
            return accessConnection.map { !$0.isReadOnly } ?? false
        default:
            return nil
        }
    }

    /// The signed-in Redshift connection the commands act on: the explorer's selection's, else the selected tab's, else
    /// the window's only one.
    var accessConnection: RelationalOpenConnection? {
        guard let connection = selectedConnection, connection.redshiftSession != nil else { return nil }
        return connection
    }

    /// The explorer's selected node, when it's on `connection`.
    private func selectedAccessNode(on connection: RelationalOpenConnection) -> RelationalExplorerNode? {
        guard let selection = workspace.treeSelection, selection.connectionID == connection.id else { return nil }
        return selection.node
    }

    // MARK: Commands

    /// Connection ▸ Users, Groups and Roles.
    @objc func showSecurity(_ sender: Any?) {
        guard let connection = accessConnection else { return }
        openRedshiftUsersGroupsAndRoles(on: connection)
    }

    /// Connection ▸ Privileges: who holds what on the selected object (or the connection's database), in a tab of its own.
    @objc func showPrivileges(_ sender: Any?) {
        guard let connection = accessConnection,
              let object = Self.privilegeObject(of: selectedAccessNode(on: connection), connection: connection) else { return }
        openRedshiftPrivileges(of: object, on: connection)
    }

    /// Connection ▸ Default Privileges: the selected database's (or the one the menu item names).
    @objc func showRedshiftDefaultPrivileges(_ sender: Any?) {
        guard let connection = accessConnection, let database = (sender as? NSMenuItem)?.representedObject as? String ?? selectedDatabase else { return }
        let model = workspace.openTool(RedshiftAccessDefaultsModel.identity(of: database), in: connection) {
            RedshiftAccessDefaultsModel(connection: connection, database: database)
        }
        model.controller = self
    }

    @objc func newRedshiftUser(_ sender: Any?) {
        guard let connection = accessConnection else { return }
        whenLoaded(openRedshiftUsersGroupsAndRoles(on: connection, pane: .users)) { $0.newUser() }
    }

    @objc func newRedshiftGroup(_ sender: Any?) {
        guard let connection = accessConnection else { return }
        whenLoaded(openRedshiftUsersGroupsAndRoles(on: connection, pane: .groups)) { $0.newGroup() }
    }

    @objc func newRedshiftRole(_ sender: Any?) {
        guard let connection = accessConnection else { return }
        whenLoaded(openRedshiftUsersGroupsAndRoles(on: connection, pane: .roles)) { $0.newRole() }
    }

    /// Does `action` once the tab has read its lists (the sheets offer the groups and roles there are).
    private func whenLoaded(_ model: RedshiftAccessModel, _ action: @escaping (RedshiftAccessModel) -> Void) {
        guard !model.hasLoaded else {
            action(model)
            return
        }
        Task { [weak model] in
            guard let model else { return }
            if !model.hasLoaded { await model.load() }
            action(model)
        }
    }

    // MARK: Opening the tools

    @discardableResult
    func openRedshiftUsersGroupsAndRoles(on connection: RelationalOpenConnection, pane: RedshiftAccessModel.Pane? = nil) -> RedshiftAccessModel {
        let model = workspace.openTool(RedshiftAccessModel.identity, in: connection) { RedshiftAccessModel(connection: connection) }
        model.controller = self
        if let pane { model.pane = pane }
        return model
    }

    @discardableResult
    func openRedshiftPrivileges(of object: RedshiftGrantObject, on connection: RelationalOpenConnection) -> RedshiftAccessPrivilegesModel {
        let model = workspace.openTool(RedshiftAccessPrivilegesModel.identity(of: object), in: connection) {
            RedshiftAccessPrivilegesModel(connection: connection, object: object)
        }
        model.controller = self
        return model
    }

    /// The explorer lists nothing of the area's own to open (its objects open as tables, views and routines do), so
    /// this opens nothing.
    func openRedshiftAccessNode(_ node: RelationalExplorerNode, connection: RelationalOpenConnection) -> Bool { false }

    /// The object Connection ▸ Privileges shows for an explorer node: the object it is (`RedshiftGrantObject(explorerNode:)`),
    /// the table a column or key belongs to, the schema or database a folder is in, and the connection's own database
    /// for the connection, the Cluster or Workgroup row and nothing selected. Nil for an external table and what's in
    /// it, whose privileges Lake Formation keeps, and where there's no database to name.
    static func privilegeObject(of node: RelationalExplorerNode?, connection: RelationalOpenConnection) -> RedshiftGrantObject? {
        if let node {
            if let object = RedshiftGrantObject(explorerNode: node) { return object }
            if node.object != nil { return nil }
            if let database = node.database {
                if let schema = node.values["schema"] { return .schema(database: database, name: schema) }
                return .database(database)
            }
        }
        let own = connection.initialDatabase
        return own.isEmpty ? nil : .database(own)
    }

    // MARK: The explorer's menus

    /// Adds Privileges to an object node's context menu: a database's, a schema's, a table's or view's (a column stands
    /// for its table), a function's or a procedure's; and Default Privileges to a database's and a schema's.
    func addRedshiftAccessItems(for node: RelationalExplorerNode, connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {
        let objects: [RedshiftExplorerKind] = [.database, .schema, .table, .view, .function, .procedure, .column]
        guard let kind = RedshiftExplorerKind(rawValue: node.kind), objects.contains(kind), RedshiftGrantObject(explorerNode: node) != nil else { return }
        menu.command("Privileges", #selector(showPrivileges(_:)), symbol: "key", in: .manage)
        if kind == .database || kind == .schema {
            menu.command("Default Privileges", #selector(showRedshiftDefaultPrivileges(_:)), symbol: "key.viewfinder", in: .manage,
                         representedObject: node.database)
        }
    }
}
