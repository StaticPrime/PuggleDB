import AppKit
import PuggleDBKit
import SwiftUI

/// What MySQL adds to the shared explorer (Explorer area): the sidebar itself is the shared `RelationalExplorerController`
/// showing the dialect's `MySQLExplorerTree` (databases with their tables, views, routines, triggers and events; users
/// and roles; Aurora's instances; the system databases only when the connection shows them), and its shared commands
/// (Open Table, New Console Here, Select Top Rows, Script As ▸, Copy Name, Rename…, Truncate…, Drop…, each through a
/// sheet that shows the SQL) work as they do for every SQL kind, planned the MySQL way (`MySQLExplorerPlanning.swift`).
///
/// MySQL's own items join the explorer's context menus (`RelationalExplorerKindSupport`): the server's tools on the
/// connection, a database's properties, privileges and table health, a table's maintenance, Accounts and Roles on users
/// and roles, the Aurora cluster on its instances, "New …" on the folders of code objects, and turning an event on or
/// off. Each is a menu-bar command, enabled as its area says (the administration and Aurora areas build theirs).
extension MySQLWindowController: RelationalExplorerKindSupport {
    typealias M = MySQLWindowController

    /// Whether one of MySQL's own explorer commands can run now; nil for a command that isn't the area's.
    func canPerformMySQLExplorerCommand(_ action: Selector) -> Bool? { nil }

    /// Sets one of the area's items' titles just before it shows. The title starts as the menu bar's
    /// (`MenuBuilder.followedTitle`).
    func updateMySQLExplorerItem(_ menuItem: NSMenuItem) {}

    /// The shared explorer commands a MySQL window has no use for: MySQL has no schemas inside a database (what MySQL
    /// calls a schema is the database), so New Schema… and Drop Schema… are hidden.
    static var mySQLExplorerUnusedCommands: Set<Selector> {
        [#selector(newSchema(_:)), #selector(dropSchema(_:))]
    }

    /// The inspector panes and drawer panels the area adds to a MySQL window.
    var mySQLExplorerPanels: [RelationalPanel] { [] }

    /// Menu items the area adds beyond the menu bar's own (at the end of their menus).
    static var mySQLExplorerMenuItems: [MenuBuilder.Extra] { [] }

    /// Toolbar buttons the area adds.
    var mySQLExplorerToolbarButtons: [RelationalToolbarButton] { [] }

    // MARK: RelationalExplorerKindSupport

    /// MySQL's comments are the shared Description section's to edit.
    var explorerEditsDescriptions: Bool { false }

    /// A user or role opens Accounts and Roles at that account (the Users and Roles folders open it filtered), and the
    /// Aurora cluster or one of its instances opens the cluster view, when those tools can open.
    func openExplorerNode(_ node: RelationalExplorerNode, connection: RelationalOpenConnection) -> Bool {
        if openAccountsNode(node, connection: connection) { return true }
        let action: Selector? = switch MySQLExplorerKind(rawValue: node.kind) {
        case .user?, .role?: #selector(M.showSecurity(_:))
        case .cluster?, .instance?: connection.isAurora ? #selector(M.showAuroraCluster(_:)) : nil
        default: nil
        }
        guard let action, canPerform(action) else { return false }
        _ = perform(action, with: nil)
        return true
    }

    func explorerDetailsSections(for selection: RelationalTreeSelection, connection: RelationalOpenConnection) -> AnyView? { nil }

    func addExplorerItems(for selection: RelationalTreeSelection, connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {
        guard let node = selection.node else {
            serverItems(connection, to: menu)
            return
        }
        switch MySQLExplorerKind(rawValue: node.kind) {
        case .databases?:
            if !menu.contains(#selector(addDatabase(_:))) { menu.command("New Database…", #selector(addDatabase(_:)), symbol: "cylinder", in: .create) }
        case .database?:
            menu.command("New Event…", #selector(M.newEvent(_:)), symbol: "calendar.badge.clock", in: .create)
            menu.command("Database Properties", #selector(M.showDatabaseProperties(_:)), symbol: "slider.horizontal.3", in: .manage)
            menu.command("Privileges", #selector(M.showPrivileges(_:)), symbol: "lock.shield", in: .manage)
            menu.command("Table Health", #selector(M.showTableHealth(_:)), symbol: "stethoscope", in: .manage)
        case .table?:
            menu.command("Analyze Table…", #selector(M.analyzeTables(_:)), symbol: "chart.bar", in: .manage)
            menu.command("Optimize Table…", #selector(M.optimizeTables(_:)), symbol: "arrow.triangle.2.circlepath", in: .manage)
            menu.command("Check Table…", #selector(M.checkTables(_:)), symbol: "checkmark.shield", in: .manage)
            menu.command("Privileges", #selector(M.showPrivileges(_:)), symbol: "lock.shield", in: .manage)
        case .view?, .storedProcedure?, .function?:
            menu.command("Privileges", #selector(M.showPrivileges(_:)), symbol: "lock.shield", in: .manage)
        case .storedProcedures?:
            menu.command("New Procedure…", #selector(newObject(_:)), symbol: "plus", in: .create, representedObject: "procedure")
        case .functions?:
            menu.command("New Function…", #selector(newObject(_:)), symbol: "plus", in: .create, representedObject: "function")
        case .triggers?:
            menu.command("New Trigger…", #selector(newObject(_:)), symbol: "plus", in: .create, representedObject: "trigger")
        case .events?:
            menu.command("New Event…", #selector(M.newEvent(_:)), symbol: "calendar.badge.clock", in: .create)
        case .event?:
            menu.command("Enable Event", #selector(M.enableEvent(_:)), symbol: "play.circle", in: .change)
            menu.command("Disable Event", #selector(M.disableEvent(_:)), symbol: "pause.circle", in: .change)
        case .users?, .user?, .roles?, .role?:
            menu.command("Accounts and Roles", #selector(M.showSecurity(_:)), symbol: "person.2", in: .manage)
        case .cluster?, .instance?:
            if connection.isAurora { menu.command("Aurora Cluster", #selector(M.showAuroraCluster(_:)), symbol: "server.rack", in: .manage) }
        default:
            break
        }
    }

    /// The connection's items: the server's tools, and on Aurora its cluster.
    private func serverItems(_ connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {
        menu.command("Server Status", #selector(M.showServerStatus(_:)), symbol: "gauge.with.dots.needle.33percent", in: .manage)
        menu.command("Processes", #selector(M.showServerActivity(_:)), symbol: "list.bullet.rectangle", in: .manage)
        menu.command("Server Variables", #selector(M.showServerSettings(_:)), symbol: "slider.horizontal.3", in: .manage)
        menu.command("Accounts and Roles", #selector(M.showSecurity(_:)), symbol: "person.2", in: .manage)
        menu.command("Server Logs", #selector(M.showErrorLogs(_:)), symbol: "doc.text.magnifyingglass", in: .manage)
        if connection.isAurora { menu.command("Aurora Cluster", #selector(M.showAuroraCluster(_:)), symbol: "server.rack", in: .manage) }
    }
}
