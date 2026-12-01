import AppKit
import PuggleDBKit

/// A SQL Server window, for SQL Server and Azure SQL Database connections (`DatabaseKind.windowKind`): the shared SQL
/// window (`RelationalWindowController`) with SQL Server's own areas added, each in an extension of its own:
/// `+AdminServer` (Server Status, security, properties, health, logs, reports, Resource Governor, Always On, linked
/// servers, Azure) and `+AdminData` (backups and restores, database tasks, SQL Server Agent, Extended Events, the Query
/// Profiler, Query Store) and `+Connect` (signing out of Microsoft Entra ID). Their commands, inspector panes, drawer
/// panels, toolbar buttons and menu items join the shared areas' through the overrides here.
final class SQLServerWindowController: RelationalWindowController {
    init(app: AppModel) {
        super.init(app: app, kind: .sqlServer, name: "SQLServer")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var panels: [RelationalPanel] {
        super.panels + adminServerPanels + adminDataPanels
    }

    override var toolbarButtons: [RelationalToolbarButton] {
        super.toolbarButtons + adminServerToolbarButtons + adminDataToolbarButtons
    }

    override class var kindMenuItems: [MenuBuilder.Extra] {
        adminServerMenuItems + adminDataMenuItems + connectMenuItems
    }

    override func canPerformAreaCommand(_ action: Selector) -> Bool? {
        canPerformAdminServerCommand(action) ?? canPerformAdminDataCommand(action) ?? canPerformConnectCommand(action)
            ?? super.canPerformAreaCommand(action)
    }

    override func updateAreaItems(_ menuItem: NSMenuItem) {
        super.updateAreaItems(menuItem)
        updateAdminServerItem(menuItem)
        updateAdminDataItem(menuItem)
    }

    /// A running Query Profiler is asked about before the window closes, since closing drops its event session.
    /// Extended Events sessions live on the server and keep running, so they aren't.
    override func toolsAllowClose(_ sender: NSWindow) -> Bool {
        adminDataAllowsClose(sender)
    }

    /// A Query Profiler running on the connection is asked about before it disconnects; Extended Events sessions keep
    /// running on the server.
    override func toolsAllowDisconnecting(_ connection: RelationalOpenConnection, then disconnect: @escaping () -> Void) {
        adminDataAllowsDisconnecting(connection, then: disconnect)
    }
}
