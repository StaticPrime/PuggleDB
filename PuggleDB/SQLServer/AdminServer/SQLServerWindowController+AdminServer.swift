import AppKit
import PuggleDBKit
import SwiftUI

/// The SQL Server window's commands for looking after the server (AdminServer area): Server Status (⌥⌘S) with its
/// processes and locks, Server Properties and Database Properties, Security (logins, server roles, credentials,
/// audits), Users and Roles, Privileges, Table Health with Rebuild Indexes…, Update Statistics… and Check Integrity…,
/// Error Logs, Reports ▸ (see `reportEntries`), Resource Governor, Always On, Linked Servers and, on Azure SQL
/// Database, Azure Settings. Server Status, Server Activity, Locks, Server Settings, Privileges and Table Health share
/// PostgreSQL's selectors. The toolbar's Status and Activity buttons are the area's too, and so are the Tools menu's
/// Kill Process… and Pause Server Status.
///
/// Each opens a tab of its own (`RelationalWorkspaceModel.openTool`), one per connection (or database), or a sheet
/// that shows its T-SQL. They act on what the explorer has selected, else the selected tab's connection and database.
/// A feature the server doesn't have (SQL Server Agent's error log on Azure SQL Database, Resource Governor on
/// Standard Edition before 2025…) is disabled, its menu item's tooltip saying why.
extension SQLServerWindowController {
    /// Reports ▸, in its order: each item's `representedObject` is the report's ID (`SQLServerReport.rawValue`), which
    /// `showReport` reads; the database's reports come after the server's.
    static let reportEntries: [(id: String, title: String, isDatabaseReport: Bool)] =
        (SQLServerReport.allCases.filter { $0.scope == .server } + SQLServerReport.allCases.filter { $0.scope == .database })
            .map { ($0.rawValue, $0.title, $0.scope == .database) }

    /// Whether a server command can run now; nil for a command that isn't the area's.
    func canPerformAdminServerCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(showServerStatus(_:)), #selector(showServerActivity(_:)), #selector(showServerLocks(_:)), #selector(showServerSettings(_:)),
             #selector(showSecurity(_:)):
            return adminConnection != nil
        case #selector(showDatabaseProperties(_:)), #selector(showDatabaseUsers(_:)), #selector(showTableHealth(_:)), #selector(checkDatabaseIntegrity(_:)):
            return adminConnection != nil && adminDatabase != nil
        case #selector(showPrivileges(_:)):
            return privilegeSecurable() != nil
        case #selector(rebuildIndexes(_:)), #selector(updateStatistics(_:)):
            return adminConnection.map { !$0.isReadOnly } == true && healthTable != nil
        case #selector(showErrorLogs(_:)), #selector(showResourceGovernor(_:)), #selector(showAlwaysOn(_:)), #selector(showLinkedServers(_:)),
             #selector(showAzureSettings(_:)), #selector(showReport(_:)):
            return adminConnection != nil && unavailableReason(of: action) == nil
        case #selector(killServerProcess(_:)):
            return frontServerStatus?.killRefusal == nil
        case #selector(toggleServerStatusPause(_:)):
            return frontServerStatus != nil
        default:
            return nil
        }
    }

    /// Sets a server command's item's title just before it shows (the title starts as the menu bar's,
    /// `MenuBuilder.followedTitle`), and its tooltip to why it can't run here, when it can't.
    func updateAdminServerItem(_ menuItem: NSMenuItem) {
        guard let action = menuItem.action else { return }
        switch action {
        case #selector(showReport(_:)):
            SQLServerAdminValidation.report = (menuItem.representedObject as? String).flatMap(SQLServerReport.init(rawValue:))
            menuItem.toolTip = unavailableReason(of: action)
        case #selector(showErrorLogs(_:)), #selector(showResourceGovernor(_:)), #selector(showAlwaysOn(_:)), #selector(showLinkedServers(_:)),
             #selector(showAzureSettings(_:)):
            menuItem.toolTip = unavailableReason(of: action)
        case #selector(toggleServerStatusPause(_:)):
            menuItem.title = frontServerStatus?.isPaused == true ? "Resume Server Status" : "Pause Server Status"
        case #selector(killServerProcess(_:)):
            menuItem.title = frontServerStatus?.selectedProcess.map { "Kill Session \($0.sessionID)…" } ?? "Kill Process…"
        default:
            break
        }
    }

    // MARK: What the commands act on

    /// The connected SQL Server connection commands act on: the explorer's selection's, else the selected tab's, else
    /// the window's only one.
    var adminConnection: RelationalOpenConnection? {
        guard let connection = selectedConnection, connection.sqlServerSession != nil else { return nil }
        return connection
    }

    /// The database commands act on: the explorer's selection's, else the selected tab's, else the connection's own.
    var adminDatabase: String? {
        guard let connection = adminConnection else { return nil }
        if connection.isAzureSQLDatabase, let own = selectedDatabase, own.lowercased() == "master" {
            return connection.initialDatabase.isEmpty ? own : connection.initialDatabase
        }
        return selectedDatabase
    }

    /// Why a server-wide feature can't be used on the connection, or nil when it can (or there's no connection).
    func unavailableReason(of action: Selector) -> String? {
        guard let server = adminConnection?.sqlServerInfo else { return nil }
        switch action {
        case #selector(showErrorLogs(_:)): return SQLServerErrorLog.unavailableReason(.sqlServer, server: server)
        case #selector(showResourceGovernor(_:)): return SQLServerTopology.resourceGovernorUnavailableReason(server: server)
        case #selector(showAlwaysOn(_:)): return SQLServerTopology.alwaysOnUnavailableReason(server: server)
        case #selector(showLinkedServers(_:)): return SQLServerTopology.linkedServersUnavailableReason(server: server)
        case #selector(showAzureSettings(_:)): return SQLServerAzure.unavailableReason(server: server)
        case #selector(showReport(_:)):
            guard let report = SQLServerAdminValidation.report else { return nil }
            if let reason = report.unavailableReason(server: server) { return reason }
            if report.scope == .database, adminDatabase == nil { return "Select a database for its reports." }
            return nil
        default: return nil
        }
    }

    /// The Server Status tab in front, for the Tools menu's commands.
    var frontServerStatus: SQLServerServerStatusModel? {
        workspace.selectedTab?.model as? SQLServerServerStatusModel
    }

    /// The table Rebuild Indexes… and Update Statistics… act on: the explorer's selected table (or one of its columns,
    /// indexes or statistics), else the selected tab's table.
    var healthTable: RelationalObjectRef? {
        if let node = workspace.treeSelection?.node, let object = node.object,
           ["table", "column", "index", "statistic", "indexes", "statistics", "columns"].contains(node.kind) {
            return object
        }
        if workspace.treeSelection?.node == nil || isTabContentFocused, let tab = workspace.selectedTab {
            if let table = tab.table { return table.object }
            if let structure = tab.structure { return structure.object }
            if let health = tab.model as? SQLServerTableHealthModel, let table = health.selectedTables.first { return table }
        }
        return nil
    }

    /// What Privileges shows: the explorer's selected object, schema, principal or database, or the server for the
    /// connection itself (the database on Azure SQL Database, which has no server-level permissions).
    func privilegeSecurable() -> SQLServerSecurable? {
        guard let connection = adminConnection else { return nil }
        let azure = connection.isAzureSQLDatabase
        guard let selection = workspace.treeSelection, selection.connectionID == connection.id else {
            if let tab = workspace.selectedTab, tab.connection === connection {
                if let table = tab.table { return .object(table.object) }
                if let structure = tab.structure { return .object(structure.object) }
                if let database = tab.database { return .database(database) }
            }
            return azure ? adminDatabase.map { .database($0) } : .server
        }
        guard let node = selection.node else { return azure ? adminDatabase.map { .database($0) } : .server }
        return Self.securable(of: node, azure: azure)
    }

    /// The securable an explorer node stands for, if it stands for one.
    static func securable(of node: RelationalExplorerNode, azure: Bool) -> SQLServerSecurable? {
        let database = node.database
        let name = node.values["name"] ?? node.title
        func inDatabase(_ make: (String, String) -> SQLServerSecurable) -> SQLServerSecurable? { database.map { make($0, name) } }
        switch node.kind {
        case "database": return .database(database ?? node.title)
        case "login": return azure ? nil : .login(name)
        case "serverRole": return azure ? nil : .serverRole(name)
        case "endpoint": return .endpoint(name)
        case "availabilityGroup": return .availabilityGroup(name)
        case "user": return inDatabase { .user(database: $0, name: $1) }
        case "role", "databaseRole": return inDatabase { .role(database: $0, name: $1) }
        case "applicationRole": return inDatabase { .applicationRole(database: $0, name: $1) }
        case "certificate": return inDatabase { .certificate(database: $0, name: $1) }
        case "asymmetricKey": return inDatabase { .asymmetricKey(database: $0, name: $1) }
        case "symmetricKey": return inDatabase { .symmetricKey(database: $0, name: $1) }
        case "assembly": return inDatabase { .assembly(database: $0, name: $1) }
        case "fullTextCatalog": return inDatabase { .fullTextCatalog(database: $0, name: $1) }
        case "databaseScopedCredential": return inDatabase { .databaseScopedCredential(database: $0, name: $1) }
        default: break
        }
        switch node.target {
        case .schema(let database, let name)?:
            return .schema(database: database, name: name)
        case .routine(let routine)?:
            return .object(RelationalObjectRef(database: routine.database, schema: routine.schema, name: routine.name))
        case .other(let kind, let database?, let schema?, let name, nil)?:
            let ref = RelationalObjectRef(database: database, schema: schema, name: name)
            if kind.lowercased().contains("xmlschema") { return .xmlSchemaCollection(ref) }
            if kind.lowercased().contains("type") { return .type(ref) }
            return .object(ref)
        default:
            break
        }
        if let object = node.object, ["table", "view", "externalTable"].contains(node.kind) { return .object(object) }
        return nil
    }

    // MARK: Server Status

    /// Connection ▸ Server Status (⌥⌘S): charts, processes, waits, file I/O, expensive queries and locks.
    @objc func showServerStatus(_ sender: Any?) { openServerStatus(.charts) }

    /// Connection ▸ Server Activity: Server Status on its processes, with the blocking tree.
    @objc func showServerActivity(_ sender: Any?) { openServerStatus(.processes) }

    /// Connection ▸ Locks: Server Status on its locks.
    @objc func showServerLocks(_ sender: Any?) { openServerStatus(.locks) }

    /// Opens (or brings forward) the connection's Server Status tab on a pane.
    @discardableResult
    func openServerStatus(_ pane: SQLServerServerStatusModel.Pane) -> SQLServerServerStatusModel? {
        guard let connection = adminConnection else { return nil }
        let model = workspace.openTool(SQLServerServerStatusModel.identity, in: connection) { SQLServerServerStatusModel(connection: connection, pane: pane) }
        model.show(pane)
        return model
    }

    /// Tools ▸ Kill Process…: the front Server Status tab's selected session, after showing `KILL`.
    @objc func killServerProcess(_ sender: Any?) {
        frontServerStatus?.killSelected()
    }

    /// Tools ▸ Pause Server Status (or Resume): stops the front Server Status tab refreshing, or starts it again.
    @objc func toggleServerStatusPause(_ sender: Any?) {
        frontServerStatus?.isPaused.toggle()
    }

    // MARK: Properties

    /// Connection ▸ Server Properties: the server's configuration, with what needs a restart.
    @objc func showServerSettings(_ sender: Any?) { openServerProperties() }

    @discardableResult
    func openServerProperties() -> SQLServerServerPropertiesModel? {
        guard let connection = adminConnection else { return nil }
        return workspace.openTool(SQLServerServerPropertiesModel.identity, in: connection) { SQLServerServerPropertiesModel(connection: connection) }
    }

    /// Connection ▸ Database Properties: the selected database's options, files and filegroups.
    @objc func showDatabaseProperties(_ sender: Any?) { openDatabaseProperties() }

    @discardableResult
    func openDatabaseProperties(of database: String? = nil) -> SQLServerDatabasePropertiesModel? {
        guard let connection = adminConnection, let database = database ?? adminDatabase else { return nil }
        return workspace.openTool(SQLServerDatabasePropertiesModel.identity(database), in: connection) {
            SQLServerDatabasePropertiesModel(connection: connection, database: database)
        }
    }

    // MARK: Security

    /// Connection ▸ Security: logins, server roles, credentials and audits.
    @objc func showSecurity(_ sender: Any?) { openSecurity() }

    @discardableResult
    func openSecurity(_ pane: SQLServerSecurityModel.Pane? = nil) -> SQLServerSecurityModel? {
        guard let connection = adminConnection else { return nil }
        let model = workspace.openTool(SQLServerSecurityModel.identity, in: connection) { SQLServerSecurityModel(connection: connection) }
        if let pane { model.show(pane) }
        return model
    }

    /// Connection ▸ Users and Roles: the selected database's users, roles, application roles and schemas.
    @objc func showDatabaseUsers(_ sender: Any?) { openDatabaseUsers() }

    @discardableResult
    func openDatabaseUsers(of database: String? = nil, pane: SQLServerDatabaseUsersModel.Pane? = nil) -> SQLServerDatabaseUsersModel? {
        guard let connection = adminConnection, let database = database ?? adminDatabase else { return nil }
        let model = workspace.openTool(SQLServerDatabaseUsersModel.identity(database), in: connection) {
            SQLServerDatabaseUsersModel(connection: connection, database: database)
        }
        if let pane { model.show(pane) }
        return model
    }

    /// Connection ▸ Privileges: who may do what to the selected object, schema, principal or database (or the server).
    @objc func showPrivileges(_ sender: Any?) {
        guard let securable = privilegeSecurable() else { return }
        openPrivileges(of: securable)
    }

    @discardableResult
    func openPrivileges(of securable: SQLServerSecurable) -> SQLServerPrivilegesModel? {
        guard let connection = adminConnection else { return nil }
        return workspace.openTool(SQLServerPrivilegesModel.identity(securable), in: connection) {
            SQLServerPrivilegesModel(connection: connection, securable: securable)
        }
    }

    // MARK: Health

    /// Connection ▸ Table Health: index fragmentation, statistics, unused and missing indexes, integrity checks.
    @objc func showTableHealth(_ sender: Any?) { openTableHealth() }

    @discardableResult
    func openTableHealth(of database: String? = nil, pane: SQLServerTableHealthModel.Pane? = nil) -> SQLServerTableHealthModel? {
        guard let connection = adminConnection, let database = database ?? adminDatabase else { return nil }
        let model = workspace.openTool(SQLServerTableHealthModel.identity(database), in: connection) {
            SQLServerTableHealthModel(connection: connection, database: database)
        }
        if let pane { model.show(pane) }
        return model
    }

    /// Table ▸ Rebuild Indexes…: the selected table's indexes rebuilt or reorganized, as their fragmentation says.
    @objc func rebuildIndexes(_ sender: Any?) {
        guard let connection = adminConnection, let table = healthTable else { return }
        SQLServerHealthSheets.rebuildIndexes(of: table, connection: connection, over: window)
    }

    /// Table ▸ Update Statistics…: the selected table's statistics read again.
    @objc func updateStatistics(_ sender: Any?) {
        guard let connection = adminConnection, let table = healthTable else { return }
        SQLServerHealthSheets.updateStatistics(of: table, connection: connection, over: window)
    }

    /// Connection ▸ Database Tasks ▸ Check Integrity…: DBCC CHECKDB on the selected database, and its history.
    @objc func checkDatabaseIntegrity(_ sender: Any?) {
        guard let connection = adminConnection, let database = adminDatabase else { return }
        SQLServerHealthSheets.checkIntegrity(of: database, connection: connection, over: window)
    }

    // MARK: Logs and reports

    /// Connection ▸ Error Logs: the server's error logs, newest first, searched on the server.
    @objc func showErrorLogs(_ sender: Any?) { openErrorLogs() }

    @discardableResult
    func openErrorLogs() -> SQLServerErrorLogModel? {
        guard let connection = adminConnection else { return nil }
        return workspace.openTool(SQLServerErrorLogModel.identity, in: connection) { SQLServerErrorLogModel(connection: connection) }
    }

    /// Connection ▸ Reports ▸ (the report's ID is the item's `representedObject`, see `reportEntries`): the report in a
    /// tab of its own, the database's for a database report.
    @objc func showReport(_ sender: Any?) {
        let id = (sender as? NSMenuItem)?.representedObject as? String ?? (sender as? String)
        guard let report = id.flatMap(SQLServerReport.init(rawValue:)) else { return }
        openReport(report)
    }

    @discardableResult
    func openReport(_ report: SQLServerReport, database: String? = nil) -> SQLServerReportModel? {
        guard let connection = adminConnection, let server = connection.sqlServerInfo, report.unavailableReason(server: server) == nil else { return nil }
        let database = report.scope == .database ? database ?? adminDatabase : nil
        if report.scope == .database, database == nil { return nil }
        return workspace.openTool(SQLServerReportModel.identity(report, database: database), in: connection) {
            SQLServerReportModel(connection: connection, report: report, database: database)
        }
    }

    // MARK: The rest of the server

    /// Connection ▸ Resource Governor: its pools, workload groups and classifier, read-only.
    @objc func showResourceGovernor(_ sender: Any?) { openTopology(.resourceGovernor) }

    /// Connection ▸ Always On: availability groups, replicas and databases, read-only.
    @objc func showAlwaysOn(_ sender: Any?) { openTopology(.alwaysOn) }

    /// Connection ▸ Linked Servers: the server's linked servers, with Test Connection.
    @objc func showLinkedServers(_ sender: Any?) { openTopology(.linkedServers) }

    @discardableResult
    func openTopology(_ view: SQLServerTopologyModel.View) -> SQLServerTopologyModel? {
        guard let connection = adminConnection else { return nil }
        return workspace.openTool(SQLServerTopologyModel.identity(view), in: connection) { SQLServerTopologyModel(connection: connection, view: view) }
    }

    /// Connection ▸ Azure Settings: an Azure SQL Database's firewall rules, resource use, service objective, automatic
    /// tuning and geo-replication.
    @objc func showAzureSettings(_ sender: Any?) { openAzureSettings() }

    @discardableResult
    func openAzureSettings(_ pane: SQLServerAzureSettingsModel.Pane? = nil) -> SQLServerAzureSettingsModel? {
        guard let connection = adminConnection, unavailableReason(of: #selector(showAzureSettings(_:))) == nil else { return nil }
        let model = workspace.openTool(SQLServerAzureSettingsModel.identity, in: connection) {
            SQLServerAzureSettingsModel(connection: connection, database: adminDatabase ?? connection.initialDatabase)
        }
        if let pane { model.show(pane) }
        return model
    }

    // MARK: What the area adds to the window

    /// The inspector panes and drawer panels the AdminServer area offers.
    var adminServerPanels: [RelationalPanel] { [] }

    /// Menu items the AdminServer area adds beyond the menu bar's own: the Tools menu's Kill Process… and Pause Server
    /// Status, for the Server Status tab in front.
    static var adminServerMenuItems: [MenuBuilder.Extra] {
        [
            MenuBuilder.Extra(menu: .tools, item: NSMenuItem(title: "Kill Process…", action: #selector(killServerProcess(_:)), keyEquivalent: "")),
            MenuBuilder.Extra(menu: .tools, item: NSMenuItem(title: "Pause Server Status", action: #selector(toggleServerStatusPause(_:)), keyEquivalent: "")),
        ]
    }

    /// The toolbar's Status and Activity buttons.
    var adminServerToolbarButtons: [RelationalToolbarButton] {
        [
            RelationalToolbarButton(identifier: NSToolbarItem.Identifier("Activity"), label: "Activity", symbol: "bolt.horizontal",
                                    toolTip: "What the Server’s Processes Are Running", action: #selector(showServerActivity(_:)), visibilityPriority: .high),
            RelationalToolbarButton(identifier: NSToolbarItem.Identifier("ServerStatus"), label: "Status", symbol: "gauge.with.dots.needle.33percent",
                                    toolTip: "Server Status (⌥⌘S)", action: #selector(showServerStatus(_:)), visibilityPriority: .high),
        ]
    }
}

/// The report whose Reports ▸ item is being validated: `validateMenuItem` titles an item (`updateAdminServerItem`)
/// before asking whether its command can run (`canPerformAdminServerCommand`), which has only the selector.
@MainActor
enum SQLServerAdminValidation {
    static var report: SQLServerReport?
}
