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
/// connection, a database's properties, privileges and table health, a table's maintenance and New Trigger…, Edit… on a
/// procedure, function or trigger, Accounts and Roles on users and roles, the Aurora cluster on its instances, "New …" on
/// the folders of code objects, and turning an event on or off. Each is a menu-bar command, enabled as its area says (the
/// administration and Aurora areas build theirs). With several rows selected, only the tables' maintenance joins, as it
/// works on every table selected. The Details pane is MySQL's too: its properties in MySQL's words
/// (`MySQLExplorerFacts`), and its sections (`MySQLExplorerDetails`: lists, SQL, comments, the server's facts).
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

    /// MySQL's comments are its own sections' to edit: only tables, columns, routines and events have one to change, and
    /// a column's is changed with its whole definition.
    var explorerEditsDescriptions: Bool { true }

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

    func explorerDetailsSections(for selection: RelationalTreeSelection, connection: RelationalOpenConnection) -> AnyView? {
        MySQLExplorerDetails(selection: selection, connection: connection, window: self).map { AnyView($0) }
    }

    func explorerProperties(for selection: RelationalTreeSelection, connection: RelationalOpenConnection) -> [(String, String)]? {
        let model = MySQLExplorerDetailsModel.of(workspace)
        return selection.node.flatMap {
            MySQLExplorerFacts.properties(of: $0, subject: model.subject(for: selection), problem: model.problem(for: selection), server: connection.mySQLServerInfo)
        }
    }

    func readExplorerDetails(for selection: RelationalTreeSelection, connection: RelationalOpenConnection) async throws -> RelationalTableDetails? {
        try await MySQLExplorerDetailsModel.of(workspace).load(selection, connection: connection)
    }

    /// Shows one of a table's or view's parts (a column, an index, a key…) in the sidebar, under its folder. False when it
    /// isn't there.
    @discardableResult
    func revealDetail(_ target: RelationalDefinitionTarget, in folder: MySQLExplorerKind, of node: RelationalExplorerNode,
                      connection: RelationalOpenConnection) async -> Bool {
        if connection.explorerChildren[node.id] == nil { await connection.loadChildren(of: node) }
        guard let folderNode = connection.explorerChildren[node.id]?.first(where: { $0.kind == folder.rawValue }) else { return false }
        if connection.explorerChildren[folderNode.id] == nil { await connection.loadChildren(of: folderNode) }
        guard let item = connection.explorerChildren[folderNode.id]?.first(where: { $0.target == target }) else { return false }
        return await explorer.reveal(item, in: connection)
    }

    func addExplorerItems(for selection: RelationalTreeSelection, connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {
        guard let node = selection.node else {
            serverItems(connection, to: menu)
            return
        }
        if workspace.treeSelections.count > 1 {
            if MySQLExplorerKind(rawValue: node.kind) == .table {
                menu.command("Analyze Tables…", #selector(M.analyzeTables(_:)), symbol: "chart.bar", in: .manage)
                menu.command("Optimize Tables…", #selector(M.optimizeTables(_:)), symbol: "arrow.triangle.2.circlepath", in: .manage)
                menu.command("Check Tables…", #selector(M.checkTables(_:)), symbol: "checkmark.shield", in: .manage)
            }
            return
        }
        switch MySQLExplorerKind(rawValue: node.kind) {
        case .databases?:
            if !menu.contains(#selector(addDatabase(_:))) { menu.command("New Database…", #selector(addDatabase(_:)), symbol: "cylinder", in: .create) }
        case .database?:
            menu.command("New Event…", #selector(M.newEvent(_:)), symbol: "calendar.badge.clock", in: .create)
            tool(.databaseProperties, #selector(M.showDatabaseProperties(_:)), to: menu)
            tool(.privileges, #selector(M.showPrivileges(_:)), to: menu)
            tool(.tableHealth, #selector(M.showTableHealth(_:)), to: menu)
        case .table?:
            menu.command("New Trigger…", #selector(newObject(_:)), symbol: "plus", in: .create, representedObject: "trigger")
            menu.command("Analyze Table…", #selector(M.analyzeTables(_:)), symbol: "chart.bar", in: .manage)
            menu.command("Optimize Table…", #selector(M.optimizeTables(_:)), symbol: "arrow.triangle.2.circlepath", in: .manage)
            menu.command("Check Table…", #selector(M.checkTables(_:)), symbol: "checkmark.shield", in: .manage)
            tool(.privileges, #selector(M.showPrivileges(_:)), to: menu)
        case .storedProcedure?, .function?:
            editItem(node, to: menu)
            tool(.privileges, #selector(M.showPrivileges(_:)), to: menu)
        case .view?:
            tool(.privileges, #selector(M.showPrivileges(_:)), to: menu)
        case .trigger?:
            editItem(node, to: menu)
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
            tool(.accounts, #selector(M.showSecurity(_:)), to: menu)
        case .cluster?, .instance?:
            if connection.isAurora { tool(.auroraCluster, #selector(M.showAuroraCluster(_:)), to: menu) }
        default:
            break
        }
    }

    /// Edit Procedure…, Edit Function… or Edit Trigger…, for one of them.
    private func editItem(_ node: RelationalExplorerNode, to menu: RelationalExplorerMenu) {
        guard let target = node.target else { return }
        menu.command(Self.editTitle(of: target), #selector(M.editStoredProgram(_:)), symbol: "square.and.pencil", in: .open)
    }

    /// One of the window's tools, with its tab's name and icon.
    private func tool(_ kind: MySQLToolKind, _ action: Selector, to menu: RelationalExplorerMenu) {
        menu.command(kind.title, action, symbol: kind.symbol, in: .manage)
    }

    /// The connection's items: the server's tools, as the Connection menu has them, and on Aurora its cluster.
    private func serverItems(_ connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {
        tool(.serverStatus, #selector(M.showServerStatus(_:)), to: menu)
        tool(.processes, #selector(M.showServerActivity(_:)), to: menu)
        tool(.locks, #selector(M.showServerLocks(_:)), to: menu)
        tool(.variables, #selector(M.showServerSettings(_:)), to: menu)
        tool(.innoDBStatus, #selector(M.showInnoDBStatus(_:)), to: menu)
        tool(.topQueries, #selector(M.showTopQueries(_:)), to: menu)
        tool(.logs, #selector(M.showErrorLogs(_:)), to: menu)
        menu.command(MySQLReplicationModel.title, #selector(M.showReplication(_:)), symbol: MySQLReplicationModel.symbol, in: .manage)
        tool(.accounts, #selector(M.showSecurity(_:)), to: menu)
        if connection.isAurora { tool(.auroraCluster, #selector(M.showAuroraCluster(_:)), to: menu) }
    }
}
