import AppKit
import Observation
import PuggleDBKit

/// A MySQL window, for Amazon Aurora MySQL and MySQL connections (`DatabaseKind.windowKind`): the shared SQL window
/// (`RelationalWindowController`: explorer, consoles, tables, structures, plans, transfers, inspector and drawer) with
/// MySQL's own parts added, each area in an extension of its own: `+Explorer`, `+Console`, `+Table`, `+Structure`,
/// `+Plans` and `+Transfer` (what MySQL adds to the shared areas), `+Admin` (accounts and privileges, server status,
/// processes, variables, InnoDB status, locks, top queries, logs, maintenance) and `+Aurora` (the cluster, failover,
/// reboots). Their commands, inspector panes, drawer panels, toolbar buttons and menu items join the shared areas'
/// through the overrides here; `+Toolbar` adds the database picker, Run, Explain and the Aurora badge.
///
/// Aurora's own parts show only when the server is Aurora (`RelationalOpenConnection.isAurora`), so the same window
/// serves plain MySQL when its tile turns on.
final class MySQLWindowController: RelationalWindowController {
    /// What the window keeps beyond the shared workspace: the Aurora instances its connections reached, what they're
    /// doing while they connect, and its own tools.
    let mySQL = MySQLWorkspaceModel()

    init(app: AppModel) {
        super.init(app: app, kind: .mySQL, name: "MySQL")
        mySQL.attach(to: workspace)
        // Until the Kit's MySQL explorer tree is in place, the explorer lists the databases alone.
        workspace.explorerTreeOverride = { _ in MySQLKitLayers.hasCatalog ? nil : MySQLDatabaseListTree() }
        followConnections()
        followConnectActivity()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: What MySQL's areas add

    override var panels: [RelationalPanel] {
        super.panels + mySQLExplorerPanels + mySQLConsolePanels + mySQLTablePanels + mySQLStructurePanels + mySQLPlansPanels + mySQLTransferPanels
            + adminPanels + mySQLAuroraPanels
    }

    override var toolbarButtons: [RelationalToolbarButton] {
        super.toolbarButtons + mySQLExplorerToolbarButtons + mySQLConsoleToolbarButtons + mySQLTableToolbarButtons + mySQLStructureToolbarButtons
            + mySQLPlansToolbarButtons + mySQLTransferToolbarButtons + adminToolbarButtons + mySQLAuroraToolbarButtons
    }

    override class var kindMenuItems: [MenuBuilder.Extra] {
        mySQLExplorerMenuItems + mySQLConsoleMenuItems + mySQLTableMenuItems + mySQLStructureMenuItems + mySQLPlansMenuItems + mySQLTransferMenuItems
            + adminMenuItems + mySQLAuroraMenuItems
    }

    /// The shared commands MySQL has no use for, as each area lists them (SQL Server's batches, its plan statistics and
    /// script commands, schemas): hidden in MySQL windows' menu bar, and disabled.
    override class var unusedSharedCommands: Set<Selector> {
        mySQLExplorerUnusedCommands.union(mySQLConsoleUnusedCommands).union(mySQLTableUnusedCommands).union(mySQLStructureUnusedCommands)
            .union(mySQLPlansUnusedCommands).union(mySQLTransferUnusedCommands)
    }

    override func canPerformAreaCommand(_ action: Selector) -> Bool? {
        canPerformMySQLToolbarCommand(action) ?? canPerformMySQLExplorerCommand(action) ?? canPerformMySQLConsoleCommand(action)
            ?? canPerformMySQLTableCommand(action) ?? canPerformMySQLStructureCommand(action) ?? canPerformMySQLPlansCommand(action)
            ?? canPerformMySQLTransferCommand(action) ?? canPerformAdminCommand(action) ?? canPerformMySQLAuroraCommand(action)
            ?? super.canPerformAreaCommand(action)
    }

    override func updateAreaItems(_ menuItem: NSMenuItem) {
        super.updateAreaItems(menuItem)
        updateMySQLExplorerItem(menuItem)
        updateMySQLConsoleItem(menuItem)
        updateMySQLTableItem(menuItem)
        updateMySQLStructureItem(menuItem)
        updateMySQLPlansItem(menuItem)
        updateMySQLTransferItem(menuItem)
        updateAdminItem(menuItem)
        updateMySQLAuroraItem(menuItem)
    }

    /// The administration and Aurora tools' questions before the window closes (a failover being watched, say).
    override func toolsAllowClose(_ sender: NSWindow) -> Bool {
        adminAllowsClose(sender) && mySQLAuroraAllowsClose(sender)
    }

    /// The administration and Aurora tools' questions before a connection disconnects.
    override func toolsAllowDisconnecting(_ connection: RelationalOpenConnection, then disconnect: @escaping () -> Void) {
        adminAllowsDisconnecting(connection) { [weak self] in
            self?.mySQLAuroraAllowsDisconnecting(connection, then: disconnect)
        }
    }

    /// The MySQL windows' tools' questions before PuggleDB quits (the consoles' transactions and the tables' changes are
    /// the shared areas' questions): `.terminateCancel` when one of them was answered by staying open.
    static func confirmQuitting(_ app: AppModel) -> NSApplication.TerminateReply? {
        #if DEBUG
        if DebugLaunchOptions.isAutomated { return nil }
        #endif
        for question in [confirmAdminQuitting, confirmMySQLAuroraQuitting] where question(app) == .terminateCancel {
            return .terminateCancel
        }
        return nil
    }

    // MARK: The toolbar (see +Toolbar)

    override var kindLeadingToolbarItems: [NSToolbarItem.Identifier] {
        [MySQLToolbarItem.database, MySQLToolbarItem.run, MySQLToolbarItem.explain]
    }

    override var kindTrailingToolbarItems: [NSToolbarItem.Identifier] {
        [MySQLToolbarItem.aurora]
    }

    override func makeKindToolbarItem(_ identifier: NSToolbarItem.Identifier, willBeInserted: Bool) -> NSToolbarItem? {
        makeMySQLToolbarItem(identifier)
    }

    // MARK: Connecting

    /// What the connector is doing, in a few words for the explorer's row under a connection that's connecting: “Waking up
    /// (20 s so far)…” while a paused serverless Aurora instance wakes, “Signing in as admin…”, and so on. (The toolbar's
    /// badge says it in full.)
    override func connectingMessage(for connection: RelationalOpenConnection) -> String {
        guard let progress = mySQL.connectProgress(of: connection) else { return super.connectingMessage(for: connection) }
        return switch progress {
        case .readingSecret: "Reading the secret…"
        case .makingToken: "Making the IAM token…"
        case .resolving: "Looking up the host…"
        case .connecting: "Connecting…"
        case .waitingForServer(let elapsed): "Waking up (\(elapsed.components.seconds) s so far)…"
        case .securing: "Securing the connection…"
        case .signingIn(let user): "Signing in as \(user)…"
        case .ready: "Connected."
        }
    }

    /// The window's MySQL model follows its connections: each Aurora connection that connects has its instance read.
    private func followConnections() {
        withObservationTracking {
            _ = workspace.treeRevision
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                self?.mySQL.connectionsChanged()
                self?.followConnections()
            }
        }
    }

    /// The explorer's connecting rows and the Aurora badge follow what the connector reports.
    private func followConnectActivity() {
        withObservationTracking {
            _ = MySQLConnectActivity.shared.progress
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.workspace.connections.contains(where: { if case .connecting = $0.state { true } else { false } }) { self.workspace.treeChanged() }
                self.followConnectActivity()
            }
        }
    }
}
