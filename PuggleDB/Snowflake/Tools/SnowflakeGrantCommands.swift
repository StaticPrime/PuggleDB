import AppKit
import PuggleDBKit

/// Snowflake's access-control commands, each opening a tool tab (`SnowflakeUsersAndRolesModel`, `SnowflakeGrantsModel`)
/// or a sheet that shows its SQL before it runs:
/// - Connection ▸ Users and Roles (the shared Security command, named in Snowflake's words): the account's users, roles
///   and database roles; with a user or role selected in the explorer, that one.
/// - Connection ▸ Privileges: who may do what to the object the explorer has selected (a database, schema, table, view,
///   stage, function, warehouse…; a column or key stands for its table, a folder for the schema or database it's in),
///   with its future grants for a database or schema; the account's own privileges with nothing selected. A role or user
///   selected shows what it has, in Users and Roles.
///
/// The explorer's Users and Roles folders, and each user and role, open Users and Roles at what was double-clicked; their
/// context menus add New User…, New Role…, Edit User… and Grant Role…, a database's adds New Database Role…, and every
/// object with privileges of its own has Privileges. Browsing reads with SHOW and DESCRIBE, so it never wakes a warehouse.
extension SnowflakeWindowController {
    /// What the access tools add to the Connection menu, after the shared Users and Roles and Privileges.
    static var snowflakeAccessMenuItems: [MenuBuilder.Extra] {
        [
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("New User…", #selector(newSnowflakeUser(_:)), symbol: "person.badge.plus")),
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("New Role…", #selector(newSnowflakeRole(_:)), symbol: "person.2.badge.plus")),
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("New Database Role…", #selector(newSnowflakeDatabaseRole(_:)),
                                                                        symbol: "person.2.badge.plus")),
        ]
    }

    /// Whether an access command can run now; nil for a command that isn't the area's.
    func canPerformSnowflakeAccessCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(showSecurity(_:)), #selector(showPrivileges(_:)):
            return accessConnection != nil
        case #selector(newSnowflakeUser(_:)), #selector(newSnowflakeRole(_:)), #selector(editSnowflakeUser(_:)), #selector(grantSnowflakeRole(_:)):
            return accessConnection.map { !$0.isReadOnly } ?? false
        case #selector(newSnowflakeDatabaseRole(_:)):
            return accessConnection.map { !$0.isReadOnly && selectedDatabase != nil } ?? false
        default:
            return nil
        }
    }

    /// The signed-in Snowflake connection the commands act on: the explorer's selection's, else the selected tab's, else
    /// the window's only one.
    var accessConnection: RelationalOpenConnection? {
        guard let connection = selectedConnection, connection.snowflakeSession != nil else { return nil }
        return connection
    }

    // MARK: Commands

    /// Connection ▸ Users and Roles: the account's users, roles and database roles; with a user or role selected in the
    /// explorer, that one.
    @objc func showSecurity(_ sender: Any?) {
        guard let connection = accessConnection else { return }
        if let selection = workspace.treeSelection, selection.connectionID == connection.id, let node = selection.node,
           openSnowflakeAccessNode(node, connection: connection) {
            return
        }
        openUsersAndRoles(on: connection)
    }

    /// Connection ▸ Privileges: who may do what to the selected object (or the account), and its future grants.
    @objc func showPrivileges(_ sender: Any?) {
        guard let connection = accessConnection else { return }
        let selection = workspace.treeSelection.flatMap { $0.connectionID == connection.id ? $0 : nil }
        if let node = selection?.node, ["user", "role"].contains(node.kind) {
            openSnowflakeAccessNode(node, connection: connection, pane: .privileges)
            return
        }
        openSnowflakePrivileges(of: Self.privilegeObject(of: selection?.node), on: connection)
    }

    /// New User…: the user sheet, empty.
    @objc func newSnowflakeUser(_ sender: Any?) {
        guard let connection = accessConnection else { return }
        openUsersAndRoles(on: connection, pane: .users).newUser()
    }

    /// New Role…: a role's name and comment.
    @objc func newSnowflakeRole(_ sender: Any?) {
        guard let connection = accessConnection else { return }
        openUsersAndRoles(on: connection, pane: .roles).newRole()
    }

    /// New Database Role…: a role of the selected database (or the one the menu item names).
    @objc func newSnowflakeDatabaseRole(_ sender: Any?) {
        guard let connection = accessConnection, let database = (sender as? NSMenuItem)?.representedObject as? String ?? selectedDatabase else { return }
        let model = openUsersAndRoles(on: connection, pane: .databaseRoles)
        model.database = database
        model.newDatabaseRole()
    }

    /// Edit User…: the user the menu item names, in its sheet.
    @objc func editSnowflakeUser(_ sender: Any?) {
        guard let connection = accessConnection, let name = (sender as? NSMenuItem)?.representedObject as? String else { return }
        let model = openUsersAndRoles(on: connection, pane: .users)
        model.select(user: name) { model.editUser() }
    }

    /// Grant Role…: the role the menu item names, granted to a user or another role.
    @objc func grantSnowflakeRole(_ sender: Any?) {
        guard let connection = accessConnection, let name = (sender as? NSMenuItem)?.representedObject as? String else { return }
        let model = openUsersAndRoles(on: connection, pane: .roles)
        model.select(role: name) { model.grantSelectedRole() }
    }

    // MARK: Opening the tools

    @discardableResult
    func openUsersAndRoles(on connection: RelationalOpenConnection, pane: SnowflakeUsersAndRolesModel.Pane? = nil) -> SnowflakeUsersAndRolesModel {
        let model = workspace.openTool(SnowflakeUsersAndRolesModel.identity, in: connection) { SnowflakeUsersAndRolesModel(connection: connection) }
        model.controller = self
        if let pane { model.pane = pane }
        return model
    }

    @discardableResult
    func openSnowflakePrivileges(of object: SnowflakeGrantObject, on connection: RelationalOpenConnection) -> SnowflakeGrantsModel {
        let model = workspace.openTool(SnowflakeGrantsModel.identity(of: object), in: connection) { SnowflakeGrantsModel(connection: connection, object: object) }
        model.controller = self
        return model
    }

    /// Opens Users and Roles for an explorer node that stands for users or roles: a user or role (selected in the tool),
    /// or the Users or Roles folder (the tool showing that list); false for any other node. The explorer's double-click
    /// and Connection ▸ Users and Roles call it.
    @discardableResult
    func openSnowflakeAccessNode(_ node: RelationalExplorerNode, connection: RelationalOpenConnection,
                                 pane: SnowflakeUsersAndRolesModel.RolePane? = nil) -> Bool {
        guard let kind = SnowflakeExplorerKind(rawValue: node.kind), [.users, .roles, .user, .role].contains(kind), connection.snowflakeSession != nil else {
            return false
        }
        let model = openUsersAndRoles(on: connection, pane: kind == .users || kind == .user ? .users : .roles)
        let name = node.values["name"] ?? node.title
        if kind == .user { model.select(user: name) }
        if kind == .role {
            model.select(role: name)
            if let pane { model.rolePane = pane }
        }
        return true
    }

    /// The object Connection ▸ Privileges shows for an explorer node: the object it is (`SnowflakeGrantObject(explorerNode:)`),
    /// a column's, key's or index's table (or view), a folder's schema or database; the account for the connection, its
    /// top folders, and nothing selected.
    static func privilegeObject(of node: RelationalExplorerNode?) -> SnowflakeGrantObject {
        guard let node else { return .account }
        if let object = SnowflakeGrantObject(explorerNode: node) { return object }
        if let ref = node.object { return .schemaObject(node.id.contains("/view:") ? .view : .table, ref) }
        guard let database = node.database else { return .account }
        if let schema = node.values["schema"] { return .schema(database: database, name: schema) }
        return .database(database)
    }

    /// Tells the explorer the connection's users or roles changed, so its Users and Roles folders read them again.
    func noteSnowflakeAccessChanged(on connection: RelationalOpenConnection) {
        for id in [SnowflakeExplorerKind.users.rawValue, SnowflakeExplorerKind.roles.rawValue] { explorer.forgetSubtree(of: id, in: connection) }
    }

    // MARK: The explorer's menus

    /// What the access tools add to a node's context menu.
    func addSnowflakeAccessItems(for node: RelationalExplorerNode, connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {
        guard let kind = SnowflakeExplorerKind(rawValue: node.kind) else { return }
        let usersAndRoles = MenuBuilder.title("Security", in: .snowflake)
        let name = node.values["name"] ?? node.title
        switch kind {
        case .users:
            menu.command("New User…", #selector(newSnowflakeUser(_:)), symbol: "person.badge.plus", in: .create)
            menu.command(usersAndRoles, #selector(showSecurity(_:)), symbol: "person.2.badge.key", in: .manage)
        case .roles:
            menu.command("New Role…", #selector(newSnowflakeRole(_:)), symbol: "person.2.badge.plus", in: .create)
            menu.command(usersAndRoles, #selector(showSecurity(_:)), symbol: "person.2.badge.key", in: .manage)
        case .user:
            menu.command("Edit User…", #selector(editSnowflakeUser(_:)), symbol: "pencil", in: .open, representedObject: name)
            menu.command(usersAndRoles, #selector(showSecurity(_:)), symbol: "person.2.badge.key", in: .manage)
        case .role:
            menu.command("Grant Role…", #selector(grantSnowflakeRole(_:)), symbol: "person.badge.plus", in: .manage, representedObject: name)
            menu.command(usersAndRoles, #selector(showSecurity(_:)), symbol: "person.2.badge.key", in: .manage)
            menu.command("Privileges", #selector(showPrivileges(_:)), symbol: "key", in: .manage)
        case .database:
            menu.command("New Database Role…", #selector(newSnowflakeDatabaseRole(_:)), symbol: "person.2.badge.plus", in: .create,
                         representedObject: node.database)
            menu.command("Privileges", #selector(showPrivileges(_:)), symbol: "key", in: .manage)
        case .schema, .table, .view, .stage, .fileFormat, .sequence, .stream, .task, .pipe, .function, .procedure, .alert, .warehouse:
            menu.command("Privileges", #selector(showPrivileges(_:)), symbol: "key", in: .manage)
        default:
            break
        }
    }
}
