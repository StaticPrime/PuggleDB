import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A PostgreSQL window: the explorer in the sidebar (connections, databases, schemas and what's in them), and tabs
/// beside it (SQL consoles, tables' rows and structure), under the same toolbar and split view as a MongoDB window.
/// Its connections and tabs are its own (`workspace`).
///
/// Menu commands come here through the responder chain, as they go to `MainWindowController` in a MongoDB window. The
/// ones both kinds answer (Disconnect, Refresh, Close Tab…) share their selectors, so one menu item works in either
/// window; a MongoDB command this class doesn't answer is disabled here, and PostgreSQL's own (New Console) are
/// disabled in a MongoDB window.
final class PostgresWindowController: DatabaseWindowController, NSToolbarDelegate, NSMenuItemValidation, NSToolbarItemValidation {
    /// The window's connections and tabs.
    let workspace: PostgresWorkspaceModel
    let explorer: PostgresExplorerController

    init(app: AppModel) {
        workspace = PostgresWorkspaceModel(app: app)
        explorer = PostgresExplorerController(app: app, workspace: workspace)
        super.init(app: app, kind: .postgreSQL)
        let host = NSHostingController(rootView: PostgresWorkspaceView(app: app, workspace: workspace, window: self))
        host.sizingOptions = []
        // The explorer goes deeper than MongoDB's tree (schemas and folders): it starts wider.
        install(sidebar: explorer, content: host, splitAutosaveName: "PuggleDBPostgresSplit", toolbarIdentifier: "PuggleDBPostgresWindow",
                toolbarDelegate: self, initialSidebarWidth: 280)
        workspace.hostWindow = window
        explorer.onConnect = { [weak self] in self?.showConnectionManager(nil) }
        explorer.enableTableDragging()
        followTitle()
        followToolbar()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: The window's connections

    override var hasConnections: Bool { !workspace.connections.isEmpty }

    override func hasConnection(_ id: ConnectionProfile.ID) -> Bool { workspace.connection(id) != nil }

    /// Unsubmitted table changes and open console transactions are asked about before the window closes.
    override func asksBeforeClosing(_ sender: NSWindow) -> Bool { tablesAndConsolesAllowClose(sender) }

    override func open(_ saved: SavedConnection) {
        workspace.connect(saved)
    }

    override func disconnectAll() {
        for connection in workspace.connections { workspace.disconnect(connection.id) }
    }

    // MARK: Title

    /// The window's title and subtitle follow what's in front: the selected tab's connection and what it shows, else
    /// the explorer's selected connection.
    private func followTitle() {
        withObservationTracking {
            updateTitle()
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.followTitle() }
        }
    }

    private func updateTitle() {
        guard let window else { return }
        if let tab = workspace.selectedTab {
            window.title = tab.connection.name
            window.subtitle = (tab.connection.isReadOnly ? "Read-Only · " : "") + tab.location
        } else if let id = workspace.treeSelection?.connectionID, let connection = workspace.connection(id) {
            window.title = connection.name
            window.subtitle = connection.isReadOnly ? "Read-Only" : ""
        } else {
            window.title = workspace.connections.isEmpty ? "Not Connected" : "PuggleDB"
            window.subtitle = ""
        }
    }

    // MARK: Toolbar

    private enum Item {
        static let connect = NSToolbarItem.Identifier("Connect")
        static let disconnect = NSToolbarItem.Identifier("Disconnect")
        static let newConsole = NSToolbarItem.Identifier("NewConsole")
        static let refresh = NSToolbarItem.Identifier("Refresh")
        static let operations = NSToolbarItem.Identifier("Operations")
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Item.connect, .sidebarTrackingSeparator, .toggleSidebar, Item.disconnect, Item.newConsole, Item.refresh, .flexibleSpace]
            + AdminTransferItem.all + [Item.operations]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.space, .flexibleSpace]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch identifier {
        case Item.connect:
            button(identifier, "Connect", "powerplug", "Connection Manager (⌘N)", #selector(showConnectionManager(_:)))
        case Item.disconnect:
            button(identifier, "Disconnect", "eject", "Disconnect the Selected Connection (⌃⌥D)", #selector(disconnectSelected(_:)), priority: .low)
        case Item.newConsole:
            button(identifier, "Console", "terminal", "New SQL Console on the Selected Database (⌥⌘N)", #selector(newConsole(_:)))
        case Item.refresh:
            button(identifier, "Refresh", "arrow.clockwise", "Refresh (⌘R)", #selector(refreshSelected(_:)))
        case Item.operations:
            makeOperationsItem(identifier, willBeInserted: flag)
        default:
            makeAdminTransferToolbarItem(identifier)
        }
    }

    /// A toolbar button for a menu command; `priority` says how readily it goes to the » menu when the window runs
    /// short of room (Disconnect first; Export, Activity and Status last, as in the other SQL windows).
    private func button(_ identifier: NSToolbarItem.Identifier, _ label: String, _ symbol: String, _ tooltip: String,
                        _ action: Selector, priority: NSToolbarItem.VisibilityPriority = .standard) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = label
        item.paletteLabel = label
        item.toolTip = tooltip
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.target = self
        item.action = action
        item.isBordered = true
        item.visibilityPriority = priority
        return item
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        guard let action = item.action else { return true }
        return canPerform(action)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let action = menuItem.action else { return true }
        if action == #selector(disconnectSelected(_:)) {
            let name = selectedConnection?.name
            menuItem.title = name.map { "Disconnect “\($0)”" } ?? "Disconnect"
        }
        titleConsoleItem(menuItem)
        retitleTableCommand(menuItem)
        retitleTransferItem(menuItem)
        retitleSeveralRowsItem(menuItem)
        return canPerform(action)
    }

    private func canPerform(_ action: Selector) -> Bool {
        // Run and Stop are shared by consoles and tables: the selected tab's kind answers first.
        if selectedConsole != nil, let allowed = canPerformConsoleCommand(action) { return allowed }
        if selectedTable != nil, let allowed = canPerformTableCommand(action) { return allowed }
        if let allowed = canPerformConsoleCommand(action) { return allowed }
        if let allowed = canPerformTableCommand(action) { return allowed }
        // With several rows selected in the explorer, the commands for one object wait.
        if let allowed = canPerformSeveralRowsCommand(action) { return allowed }
        if let allowed = canPerformExplorerCommand(action) { return allowed }
        if let allowed = canPerformAdminCommand(action) ?? canPerformTransferCommand(action) { return allowed }
        switch action {
        case #selector(disconnectSelected(_:)), #selector(editSelectedConnection(_:)):
            return selectedConnection != nil
        case #selector(refreshSelected(_:)), #selector(refreshTree(_:)), #selector(newConsole(_:)):
            return selectedConnection?.session != nil
        case #selector(closeTab(_:)):
            return workspace.selectedTab != nil
        case #selector(showNextTab(_:)), #selector(showPreviousTab(_:)):
            return workspace.tabs.count > 1
        default:
            return true
        }
    }

    // MARK: What's selected

    /// The connection the explorer has selected, or the selected tab's, or the window's only one.
    var selectedConnection: PostgresOpenConnection? {
        if let id = workspace.treeSelection?.connectionID { return workspace.connection(id) }
        if let tab = workspace.selectedTab { return tab.connection }
        return workspace.connections.count == 1 ? workspace.connections.first : nil
    }

    /// The database a new console opens on: the explorer's selection's, else the selected tab's, else the
    /// connection's own.
    private var selectedDatabase: String? {
        if let database = workspace.treeSelection?.database { return database }
        if let tab = workspace.selectedTab { return tab.database }
        return selectedConnection?.profile.initialDatabase
    }

    // MARK: Commands

    @objc func editSelectedConnection(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        ConnectionManager.show(app: app, over: window, startingWith: .edit(connection.id))
    }

    @objc func disconnectSelected(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        askBeforeDisconnecting(connection.id) { [weak self] in self?.workspace.disconnect(connection.id) }
    }

    override func askBeforeDisconnecting(_ id: ConnectionProfile.ID, then disconnect: @escaping () -> Void) {
        guard let connection = workspace.connection(id) else { return disconnect() }
        // Consoles' open transactions are settled first, then tables' unsubmitted changes are confirmed.
        settleConsoles(of: connection) { [weak self] in
            self?.confirmDiscardingTableChanges(of: connection.id, then: disconnect)
        }
    }

    /// Refresh (⌘R): the selected table tab reads its page again (from the menu, or with the keyboard in the tabs);
    /// otherwise what the explorer has selected is listed again.
    @objc func refreshSelected(_ sender: Any?) {
        if let table = selectedTable, sender is NSMenuItem || workspace.treeSelection == nil || isTableContentFocused {
            table.refresh()
            return
        }
        explorer.refreshSelection()
    }

    /// Connection ▸ Refresh Connection.
    @objc func refreshTree(_ sender: Any?) {
        explorer.refreshSelection()
    }

    /// Opens a SQL console on the selected database.
    @objc func newConsole(_ sender: Any?) {
        guard let connection = selectedConnection, connection.session != nil else { return }
        workspace.openConsole(in: connection, database: selectedDatabase ?? connection.profile.initialDatabase)
    }

    @objc func closeTab(_ sender: Any?) {
        guard let tab = workspace.selectedTab else { return }
        workspace.closeTab(tab.id)
    }

    @objc func showNextTab(_ sender: Any?) { workspace.selectTab(offset: 1) }
    @objc func showPreviousTab(_ sender: Any?) { workspace.selectTab(offset: -1) }
}
