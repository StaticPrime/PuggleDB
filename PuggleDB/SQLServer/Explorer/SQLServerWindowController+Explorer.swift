import AppKit
import PuggleDBKit
import SwiftUI

/// What a SQL Server window adds to the shared explorer (`RelationalExplorerKindSupport`): the items of SQL Server's own
/// tools in the explorer's context menus, for the nodes they're about (Server Status and Server Properties on the
/// connection; Back Up, Restore, Database Tasks ▸ and Query Store on a database; Rebuild Indexes… and Update Statistics…
/// on a table; Security on logins, SQL Server Agent on jobs, Extended Events on sessions…), "New …" items on the
/// folders of things New Object ▸ makes, and the Details pane's SQL Server sections (`SQLServerExplorerDetails`): the
/// server's facts, extended properties with `MS_Description` (which SQL Server's sections edit, rather than the shared
/// Description), and a statistic's histogram. Every item is a menu-bar command, enabled as its area says.
extension SQLServerWindowController: RelationalExplorerKindSupport {
    typealias S = SQLServerWindowController

    var explorerEditsDescriptions: Bool { true }

    /// Query Store's reports open Query Store, the job activity list and Agent's logs SQL Server Agent, the server's
    /// logs Error Logs, and an Extended Events session Extended Events, when those tools can open.
    func openExplorerNode(_ node: RelationalExplorerNode, connection: RelationalOpenConnection) -> Bool {
        let action: Selector? = switch Self.explorerKind(of: node) {
        case .queryStoreReport?: #selector(S.showQueryStore(_:))
        case .jobActivity?, .job?, .agentLog?: #selector(S.showAgent(_:))
        case .serverLog?: #selector(S.showErrorLogs(_:))
        case .eventSession?: #selector(S.showExtendedEvents(_:))
        default: nil
        }
        guard let action, canPerform(action) else { return false }
        _ = perform(action, with: nil)
        return true
    }

    func explorerDetailsSections(for selection: RelationalTreeSelection, connection: RelationalOpenConnection) -> AnyView? {
        AnyView(SQLServerExplorerDetails(selection: selection, connection: connection, window: self))
    }

    func addExplorerItems(for selection: RelationalTreeSelection, connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {
        guard let node = selection.node else {
            connectionItems(connection, to: menu)
            return
        }
        guard let kind = Self.explorerKind(of: node) else { return }
        switch kind {
        case .databases:
            menu.command("New Database…", #selector(S.addDatabase(_:)), symbol: "cylinder", in: .create)
            if !connection.isAzureSQLDatabase {
                menu.command("Attach…", #selector(S.attachDatabase(_:)), symbol: "paperclip", in: .manage)
                menu.command("Restore Database…", #selector(S.restoreDatabase(_:)), symbol: "clock.arrow.circlepath", in: .manage)
            }
        case .database:
            databaseItems(connection, to: menu)
        case .table:
            menu.command("Rebuild Indexes…", #selector(S.rebuildIndexes(_:)), symbol: "arrow.triangle.2.circlepath", in: .manage)
            menu.command("Update Statistics…", #selector(S.updateStatistics(_:)), symbol: "chart.bar", in: .manage)
            menu.command("Privileges", #selector(S.showPrivileges(_:)), symbol: "lock.shield", in: .manage)
        case .view, .storedProcedure, .function, .sequence, .synonym, .userDefinedDataType, .userDefinedTableType, .xmlSchemaCollection:
            menu.command("Privileges", #selector(S.showPrivileges(_:)), symbol: "lock.shield", in: .manage)
        case .index, .indexes:
            menu.command("Rebuild Indexes…", #selector(S.rebuildIndexes(_:)), symbol: "arrow.triangle.2.circlepath", in: .manage)
        case .statistic, .statistics:
            menu.command("Update Statistics…", #selector(S.updateStatistics(_:)), symbol: "chart.bar", in: .manage)
        case .serverSecurity, .logins, .login, .serverRoles, .serverRole, .credentials, .credential, .audits, .audit, .serverAuditSpecifications,
             .serverAuditSpecification:
            menu.command("Security", #selector(S.showSecurity(_:)), symbol: "lock.shield", in: .manage)
        case .databaseSecurity, .users, .user, .roles, .databaseRoles, .databaseRole, .applicationRoles, .applicationRole:
            menu.command("Users and Roles", #selector(S.showDatabaseUsers(_:)), symbol: "person.2", in: .manage)
        case .schemas:
            menu.command("New Schema…", #selector(S.newSchema(_:)), symbol: "folder.badge.plus", in: .create)
            menu.command("Users and Roles", #selector(S.showDatabaseUsers(_:)), symbol: "person.2", in: .manage)
        case .queryStore, .queryStoreReport:
            menu.command("Query Store", #selector(S.showQueryStore(_:)), symbol: "chart.bar.xaxis", in: .open)
        case .agent, .jobs, .job, .jobActivity, .alerts, .alert, .operators, .operator, .proxies, .proxy, .agentLogs, .agentLog:
            menu.command("SQL Server Agent", #selector(S.showAgent(_:)), symbol: "clock.arrow.circlepath", in: .open)
        case .management, .extendedEvents, .eventSessions, .eventSession:
            menu.command("Extended Events", #selector(S.showExtendedEvents(_:)), symbol: "waveform.path.ecg", in: .open)
            menu.command("Query Profiler", #selector(S.showQueryProfiler(_:)), symbol: "stopwatch", in: .open)
        case .serverLogs, .serverLog:
            menu.command("Error Logs", #selector(S.showErrorLogs(_:)), symbol: "doc.text.magnifyingglass", in: .open)
        case .serverObjects, .linkedServers, .linkedServer:
            menu.command("Linked Servers", #selector(S.showLinkedServers(_:)), symbol: "link", in: .open)
        case .alwaysOn, .availabilityGroups, .availabilityGroup, .availabilityReplicas, .availabilityReplica, .availabilityDatabases,
             .availabilityDatabase, .availabilityGroupListeners, .availabilityGroupListener:
            menu.command("Always On", #selector(S.showAlwaysOn(_:)), symbol: "arrow.triangle.2.circlepath", in: .open)
        case .resourceGovernor, .resourcePools, .resourcePool, .workloadGroup:
            menu.command("Resource Governor", #selector(S.showResourceGovernor(_:)), symbol: "dial.medium", in: .open)
        case .storedProcedures:
            newObjectItem("New Stored Procedure…", kind: "procedure", to: menu)
        case .functions, .tableValuedFunctions, .scalarValuedFunctions:
            newObjectItem("New Function…", kind: "function", to: menu)
        case .triggers, .databaseTriggers:
            newObjectItem("New Trigger…", kind: "trigger", to: menu)
        case .sequences:
            newObjectItem("New Sequence…", kind: "sequence", to: menu)
        case .synonyms:
            newObjectItem("New Synonym…", kind: "synonym", to: menu)
        case .types, .userDefinedDataTypes, .userDefinedTableTypes:
            newObjectItem("New Type…", kind: "type", to: menu)
        default:
            break
        }
    }

    /// The connection's items: the server's tools, and on Azure SQL Database its own settings.
    private func connectionItems(_ connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {
        menu.command("Server Status", #selector(S.showServerStatus(_:)), symbol: "gauge.with.dots.needle.33percent", in: .manage)
        menu.command("Server Properties", #selector(S.showServerSettings(_:)), symbol: "slider.horizontal.3", in: .manage)
        menu.command("Security", #selector(S.showSecurity(_:)), symbol: "lock.shield", in: .manage)
        if connection.isAzureSQLDatabase {
            menu.command("Azure Settings", #selector(S.showAzureSettings(_:)), symbol: "cloud", in: .manage)
        } else {
            menu.command("Error Logs", #selector(S.showErrorLogs(_:)), symbol: "doc.text.magnifyingglass", in: .manage)
            menu.command("SQL Server Agent", #selector(S.showAgent(_:)), symbol: "clock.arrow.circlepath", in: .manage)
        }
        reportsSubmenu(databaseReports: false, to: menu)
    }

    /// A database's items: its properties, users, Query Store, backups and the tasks that take it offline or shrink it.
    private func databaseItems(_ connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {
        menu.command("Database Properties", #selector(S.showDatabaseProperties(_:)), symbol: "slider.horizontal.3", in: .manage)
        menu.command("Users and Roles", #selector(S.showDatabaseUsers(_:)), symbol: "person.2", in: .manage)
        menu.command("Query Store", #selector(S.showQueryStore(_:)), symbol: "chart.bar.xaxis", in: .manage)
        menu.command("Table Health", #selector(S.showTableHealth(_:)), symbol: "stethoscope", in: .manage)
        if !connection.isAzureSQLDatabase {
            menu.command("Back Up Database…", #selector(S.backUpDatabase(_:)), symbol: "externaldrive.badge.timemachine", in: .manage)
            menu.command("Restore Database…", #selector(S.restoreDatabase(_:)), symbol: "clock.arrow.circlepath", in: .manage)
        }
        menu.command("Backup History", #selector(S.showBackupHistory(_:)), symbol: "list.bullet.rectangle", in: .manage)
        var tasks: [NSMenuItem] = []
        if !connection.isAzureSQLDatabase {
            tasks += [RelationalExplorerMenu.item("Take Offline", #selector(S.takeDatabaseOffline(_:))),
                      RelationalExplorerMenu.item("Bring Online", #selector(S.bringDatabaseOnline(_:))), .separator(),
                      RelationalExplorerMenu.item("Detach…", #selector(S.detachDatabase(_:))), .separator()]
        }
        tasks += [RelationalExplorerMenu.item("Shrink…", #selector(S.shrinkDatabase(_:))),
                  RelationalExplorerMenu.item("Check Integrity…", #selector(S.checkDatabaseIntegrity(_:)))]
        for item in tasks where !item.isSeparatorItem { item.target = self }
        menu.submenu("Database Tasks", symbol: "wrench.and.screwdriver", in: .manage, items: tasks)
        reportsSubmenu(databaseReports: true, to: menu)
    }

    /// Reports ▸: the server's standard reports, or a database's.
    private func reportsSubmenu(databaseReports: Bool, to menu: RelationalExplorerMenu) {
        let items = Self.reportEntries.filter { $0.isDatabaseReport == databaseReports }.map { entry in
            let item = RelationalExplorerMenu.item(entry.title, #selector(S.showReport(_:)))
            item.representedObject = entry.id
            item.target = self
            return item
        }
        menu.submenu("Reports", symbol: "doc.richtext", in: .manage, items: items)
    }

    /// A folder's "New …" item: New Object ▸ for its kind.
    private func newObjectItem(_ title: String, kind: String, to menu: RelationalExplorerMenu) {
        menu.command(title, #selector(S.newObject(_:)), symbol: "plus", in: .create, representedObject: kind)
    }

    /// A node's kind in SQL Server's tree. PuggleDB's made-up server (the main self-test's) names a few kinds in words of
    /// its own, which are read as the tree's.
    static func explorerKind(of node: RelationalExplorerNode) -> SQLServerExplorerKind? {
        if let kind = SQLServerExplorerKind(rawValue: node.kind) { return kind }
        switch node.kind {
        case "security": return .serverSecurity
        case "errorLogs": return .serverLogs
        case "xeSession": return .eventSession
        case "procedures": return .storedProcedures
        case "procedure": return .storedProcedure
        case "key": return .primaryKey
        default: return nil
        }
    }
}
