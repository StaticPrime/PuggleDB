import AppKit
import PuggleDBKit
import SwiftUI

/// What every administration tool's model has: its connection, the window for its sheets, and a way to stop what it's
/// doing as its tab closes.
protocol PostgresAdminModel: AnyObject {
    var connection: PostgresOpenConnection { get }
    var hostWindow: NSWindow? { get set }
    func close()
}

/// A PostgreSQL window's administration tools, each in a tab of its own (`PostgresTab.Kind.admin`): the roles, an
/// object's privileges, the server's status (charts, activity, locks and settings), a database's table health and the
/// query profiler. A tool is compared by its model, so a tab kind holding one stays `Hashable`.
enum PostgresAdminTool: Hashable {
    case roles(PostgresRolesModel)
    case privileges(PostgresPrivilegesModel)
    case serverStatus(PostgresServerStatusModel)
    case tableHealth(PostgresTableHealthModel)
    case profiler(PostgresProfilerModel)

    var model: any PostgresAdminModel {
        switch self {
        case .roles(let model): model
        case .privileges(let model): model
        case .serverStatus(let model): model
        case .tableHealth(let model): model
        case .profiler(let model): model
        }
    }

    static func == (lhs: PostgresAdminTool, rhs: PostgresAdminTool) -> Bool {
        lhs.model === rhs.model
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(model))
    }

    /// Which tab it is: opening a tool with the same key on the same connection brings its tab forward.
    var key: String {
        switch self {
        case .roles: Self.rolesKey
        case .privileges(let model): Self.privilegesKey(model.target)
        case .serverStatus: Self.serverStatusKey
        case .tableHealth(let model): Self.tableHealthKey(model.database)
        case .profiler: Self.profilerKey
        }
    }

    static let rolesKey = "roles"
    static let serverStatusKey = "status"
    static let profilerKey = "profiler"
    static func privilegesKey(_ target: PostgresPrivilegeTarget) -> String { "privileges/" + target.key }
    static func tableHealthKey(_ database: String) -> String { "health/" + database }

    var title: String {
        switch self {
        case .roles: "Roles"
        case .privileges(let model): model.target.name
        case .serverStatus: "Server Status"
        case .tableHealth: "Table Health"
        case .profiler: "Query Profiler"
        }
    }

    var subtitle: String {
        switch self {
        case .roles(let model): model.connection.name
        case .privileges(let model): "Privileges · " + model.target.place
        case .serverStatus(let model): model.connection.name
        case .tableHealth(let model): "\(model.database) · \(model.connection.name)"
        case .profiler(let model): model.connection.name
        }
    }

    var symbol: String {
        switch self {
        case .roles: "person.badge.key"
        case .privileges: "lock.shield"
        case .serverStatus: "gauge.with.dots.needle.33percent"
        case .tableHealth: "stethoscope"
        case .profiler: "stopwatch"
        }
    }

    /// The database it works in, when it works in one.
    var database: String? {
        switch self {
        case .roles, .serverStatus: nil
        case .privileges(let model): model.target.database
        case .tableHealth(let model): model.database
        case .profiler(let model): model.database
        }
    }

    /// The table or view whose privileges it shows.
    var relation: PGRelationRef? {
        if case .privileges(let model) = self, case .relation(let ref, _) = model.target { return ref }
        return nil
    }

    var hostWindow: NSWindow? {
        get { model.hostWindow }
        nonmutating set { model.hostWindow = newValue }
    }

    func close() {
        model.close()
    }
}

extension PostgresTab {
    /// The administration tool it shows, if it shows one.
    var adminTool: PostgresAdminTool? {
        if case .admin(let tool) = kind { tool } else { nil }
    }
}

/// Each tool's view, for `PostgresWorkspaceView.tabContent`.
struct PostgresAdminToolView: View {
    let tool: PostgresAdminTool

    var body: some View {
        switch tool {
        case .roles(let model): PostgresRolesView(model: model)
        case .privileges(let model): PostgresPrivilegesView(model: model)
        case .serverStatus(let model): PostgresServerStatusView(model: model)
        case .tableHealth(let model): PostgresTableHealthView(model: model)
        case .profiler(let model): PostgresProfilerView(model: model)
        }
    }
}

// MARK: Opening the tools

extension PostgresWorkspaceModel {
    /// The Roles tab of a connection: every role, a filter for those that can log in or the groups.
    @discardableResult
    func openRoles(in connection: PostgresOpenConnection, showing filter: PostgresRolesModel.Filter? = nil) -> PostgresRolesModel? {
        let tool = openAdmin(key: PostgresAdminTool.rolesKey, in: connection) {
            guard let session = connection.session else { return nil }
            return .roles(PostgresRolesModel(connection: connection, session: session))
        }
        guard case .roles(let model)? = tool else { return nil }
        if let filter { model.filter = filter }
        return model
    }

    /// The Privileges tab of an object: who may do what with it.
    @discardableResult
    func openPrivileges(of target: PostgresPrivilegeTarget, in connection: PostgresOpenConnection) -> PostgresPrivilegesModel? {
        let tool = openAdmin(key: PostgresAdminTool.privilegesKey(target), in: connection) {
            guard let session = connection.session else { return nil }
            return .privileges(PostgresPrivilegesModel(target: target, connection: connection, session: session))
        }
        if case .privileges(let model)? = tool { return model }
        return nil
    }

    /// The Server Status tab of a connection, on one of its panes.
    @discardableResult
    func openServerStatus(in connection: PostgresOpenConnection, pane: PostgresServerStatusModel.Pane = .charts) -> PostgresServerStatusModel? {
        let tool = openAdmin(key: PostgresAdminTool.serverStatusKey, in: connection) {
            guard let session = connection.session else { return nil }
            return .serverStatus(PostgresServerStatusModel(connection: connection, session: session, pane: pane))
        }
        guard case .serverStatus(let model)? = tool else { return nil }
        model.show(pane)
        return model
    }

    /// The Table Health tab of a database.
    @discardableResult
    func openTableHealth(of database: String, in connection: PostgresOpenConnection, schema: String? = nil) -> PostgresTableHealthModel? {
        let tool = openAdmin(key: PostgresAdminTool.tableHealthKey(database), in: connection) {
            guard let session = connection.session else { return nil }
            return .tableHealth(PostgresTableHealthModel(database: database, connection: connection, session: session))
        }
        guard case .tableHealth(let model)? = tool else { return nil }
        if let schema { model.schema = schema }
        return model
    }

    /// The Query Profiler tab of a connection, reading the statements' totals through `database` when the extension
    /// is installed there.
    @discardableResult
    func openProfiler(in connection: PostgresOpenConnection, database: String) -> PostgresProfilerModel? {
        let tool = openAdmin(key: PostgresAdminTool.profilerKey, in: connection) {
            guard let session = connection.session else { return nil }
            return .profiler(PostgresProfilerModel(connection: connection, session: session, database: database))
        }
        if case .profiler(let model)? = tool { return model }
        return nil
    }

    /// The tabs of a connection showing a tool of this kind, for refreshing them after a change made elsewhere.
    func adminTools(of connection: PostgresOpenConnection) -> [PostgresAdminTool] {
        tabs.filter { $0.connection.id == connection.id }.compactMap(\.adminTool)
    }
}
