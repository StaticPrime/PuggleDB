import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A Redis window: the explorer in the sidebar (connections, their logical databases with how many keys each holds,
/// and each database's search indexes), tabs beside it (the Browser, Workbenches, Search and the server tools), the
/// drawer under the tabs (the CLI, the Command Helper and the Profiler), and the inspector on the right (Tips and
/// Tutorials), under the same kind of toolbar as the other windows. Its connections, tabs and panels are its own
/// (`workspace`).
///
/// Menu commands come here through the responder chain, as they go to `MainWindowController` and
/// `PostgresWindowController` in the other windows; the ones several kinds answer share their selectors, so one menu
/// item works in every window. Each area of the Redis window keeps its commands in an extension of its own
/// (`RedisWindowController+Browser`, `+Workbench`, `+Search`, `+Tools`, `+Transfer`, `+Connect`), checked by its
/// `canPerform<Area>Command(_:)`, which answers nil for a command that isn't the area's. A command no area claims is
/// disabled. The commands Workbench and Search share (Run, Stop, Save Query…) are this class's: it sends them to the
/// selected tab's area (`perform<Area>Command(_:sender:)`).
final class RedisWindowController: DatabaseWindowController, NSToolbarDelegate, NSMenuItemValidation, NSToolbarItemValidation {
    /// The window's connections, tabs and panels.
    let workspace: RedisWorkspaceModel
    let explorer: RedisExplorerController
    /// The inspector's split view item (Tips and Tutorials), on the right.
    let inspectorItem: NSSplitViewItem
    private var inspectorObservation: NSKeyValueObservation?
    /// Whether the window last asked the inspector's item to be collapsed: a change to the item that isn't this is the
    /// person's (dragging the inspector shut or open) or the split view's own (showing it as it was last).
    private var requestedInspectorCollapsed = true

    init(app: AppModel) {
        let workspace = RedisWorkspaceModel(app: app)
        self.workspace = workspace
        explorer = RedisExplorerController(app: app, workspace: workspace)
        let inspectorHost = NSHostingController(rootView: RedisInspectorView(inspector: workspace.inspector, app: app))
        inspectorHost.sizingOptions = []
        inspectorItem = NSSplitViewItem(inspectorWithViewController: inspectorHost)
        inspectorItem.minimumThickness = 250
        inspectorItem.maximumThickness = 420
        inspectorItem.canCollapse = true
        inspectorItem.isCollapsed = true
        super.init(app: app, kind: .redis)
        let host = NSHostingController(rootView: RedisWorkspaceView(app: app, workspace: workspace, window: self))
        host.sizingOptions = []
        install(sidebar: explorer, content: host, inspector: inspectorItem, splitAutosaveName: "PuggleDBRedisSplit",
                toolbarIdentifier: "PuggleDBRedisWindow", toolbarDelegate: self, initialSidebarWidth: 260)
        workspace.hostWindow = window
        explorer.onConnect = { [weak self] in self?.showConnectionManager(nil) }
        // The inspector shows as it did last; dragging it shut hides it.
        requestedInspectorCollapsed = inspectorItem.isCollapsed
        workspace.inspector.isShown = !inspectorItem.isCollapsed
        inspectorObservation = inspectorItem.observe(\.isCollapsed, options: [.new]) { [weak self] _, change in
            guard let collapsed = change.newValue else { return }
            // The split view changes its items on the main thread.
            MainActor.assumeIsolated { self?.inspectorItemChanged(collapsed: collapsed) }
        }
        followTitle()
        followToolbar()
        followInspector()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: The window's connections

    override var hasConnections: Bool { !workspace.connections.isEmpty }

    override func hasConnection(_ id: ConnectionProfile.ID) -> Bool { workspace.connection(id) != nil }

    /// A running Pub/Sub subscription or Profiler is asked about before the window closes (`toolsAllowClose`).
    override func asksBeforeClosing(_ sender: NSWindow) -> Bool { toolsAllowClose(sender) }

    override func open(_ saved: SavedConnection) {
        workspace.connect(saved)
    }

    /// Disconnects every connection and stops the drawer's, the inspector's and the overview's work: the window is
    /// closing, or PuggleDB quitting.
    override func disconnectAll() {
        for connection in workspace.connections { workspace.disconnect(connection.id) }
        workspace.closePanels()
    }

    // MARK: Title

    /// The window's title and subtitle follow what's in front: the selected tab's connection and where the tab is
    /// ("db0 · Browser"), else the explorer's selection. The database picker in the toolbar shows the database, and
    /// whether the connection is a production or a read-only one.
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
            window.subtitle = tab.location
        } else if let selection = workspace.treeSelection, let connection = workspace.connection(selection.connectionID) {
            window.title = connection.name
            window.subtitle = switch selection {
            case .connection: ""
            case .database(_, let database): "db\(database)"
            case .searchIndexes(_, let database): "db\(database) · Search Indexes"
            case .searchIndex(_, let database, let name): "db\(database) · \(name)"
            }
        } else {
            window.title = workspace.connections.isEmpty ? "Not Connected" : "PuggleDB"
            window.subtitle = ""
        }
    }

    /// The toolbar's buttons are checked again whenever what they act on changes (nothing else makes AppKit check them
    /// in an automated run).
    private func followToolbar() {
        withObservationTracking {
            _ = workspace.treeRevision
            _ = workspace.treeSelection
            _ = workspace.treeSelections
            _ = workspace.selectedTabID
            _ = workspace.connections.count
            _ = workspace.inspector.isShown
            _ = workspace.inspector.pane
            _ = workspace.inspector.tips.unreadCount
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                self?.window?.toolbar?.validateVisibleItems()
                self?.updateTipsBadge()
                self?.followToolbar()
            }
        }
    }

    // MARK: Validation

    /// The commands Workbench and Search share: this class answers them, and sends them to the selected tab's area.
    static let queryCommands: Set<Selector> = [
        #selector(runQuery(_:)), #selector(runScript(_:)), #selector(stopQuery(_:)), #selector(explainQuery(_:)), #selector(explainAnalyze(_:)),
        #selector(showQueryCode(_:)), #selector(saveQuery(_:)), #selector(showQueryHistory(_:)), #selector(toggleQueryBuilder(_:)),
        #selector(toggleRawOutput(_:)), #selector(toggleGroupResults(_:)), #selector(clearResults(_:)),
    ]

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        guard let action = item.action else { return true }
        if action == #selector(toggleTips(_:)) { updateTipsToolbarItem(item) }
        return canPerform(action)
    }

    /// Sets an item's title (and checkmark) as this window has it, then says whether it can run. The title starts from
    /// the menu bar's name for Redis windows (`MenuBuilder.followedTitle`); the window's own items, then the areas'
    /// (`update<Area>Item`), change it from there. A command Workbench and Search share is titled by the selected tab's
    /// area only.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let action = menuItem.action else { return true }
        if let title = MenuBuilder.followedTitle(of: menuItem) { menuItem.title = title }
        updateShellItem(menuItem)
        if Self.queryCommands.contains(action) {
            switch workspace.selectedTab?.category {
            case .workbench?: updateWorkbenchItem(menuItem)
            case .search?: updateSearchItem(menuItem)
            default: break
            }
        } else {
            updateBrowserItem(menuItem)
            updateWorkbenchItem(menuItem)
            updateSearchItem(menuItem)
            updateToolsItem(menuItem)
            updateTransferItem(menuItem)
            updateSeveralRowsItem(menuItem)
            updateConnectItem(menuItem)
        }
        return canPerform(action)
    }

    /// The window's own items: Disconnect names the connection, the drawer's and the inspector's say Show or Hide, and
    /// Switch Database checks the database in front.
    private func updateShellItem(_ menuItem: NSMenuItem) {
        func showOrHide(_ isShown: Bool, _ name: String) { menuItem.title = (isShown ? "Hide " : "Show ") + name }
        switch menuItem.action {
        case #selector(disconnectSelected(_:)):
            menuItem.title = selectedConnection.map { "Disconnect “\($0.name)”" } ?? "Disconnect"
        case #selector(toggleCLI(_:)):
            showOrHide(workspace.drawer.isShowing(.cli), "CLI")
        case #selector(toggleCommandHelper(_:)):
            showOrHide(workspace.drawer.isShowing(.commandHelper), "Command Helper")
        case #selector(toggleProfiler(_:)):
            showOrHide(workspace.drawer.isShowing(.profiler), "Profiler")
        case #selector(toggleTips(_:)):
            showOrHide(workspace.inspector.isShowing(.tips), "Tips")
        case #selector(toggleTutorials(_:)):
            showOrHide(workspace.inspector.isShowing(.tutorials), "Tutorials")
        case #selector(switchDatabase(_:)) where menuItem.submenu == nil:
            menuItem.state = menuItem.tag == workspace.frontDatabase ? .on : .off
        default:
            break
        }
    }

    /// Whether a command can run in this window now, as its menu item and toolbar button say.
    func canPerform(_ action: Selector) -> Bool {
        if Self.queryCommands.contains(action) {
            switch workspace.selectedTab?.category {
            case .workbench?: return canPerformWorkbenchCommand(action) ?? false
            case .search?: return canPerformSearchCommand(action) ?? false
            default: return false
            }
        }
        // With several rows selected in the explorer, the commands for one database wait.
        if let allowed = canPerformSeveralRowsCommand(action) { return allowed }
        if let allowed = canPerformBrowserCommand(action) ?? canPerformWorkbenchCommand(action) ?? canPerformSearchCommand(action)
            ?? canPerformToolsCommand(action) ?? canPerformTransferCommand(action) ?? canPerformConnectCommand(action) {
            return allowed
        }
        switch action {
        case #selector(disconnectSelected(_:)), #selector(editSelectedConnection(_:)), #selector(refreshTree(_:)):
            return selectedConnection != nil
        case #selector(refreshSelected(_:)):
            return workspace.selectedTab != nil || selectedConnection != nil
        case #selector(newConsole(_:)), #selector(openBrowser(_:)):
            return selectedConnection?.session != nil
        case #selector(switchDatabase(_:)):
            guard let connection = workspace.frontConnection else { return false }
            return connection.session != nil && connection.databaseCount > 1
        case #selector(closeTab(_:)):
            return workspace.selectedTab != nil
        case #selector(showNextTab(_:)), #selector(showPreviousTab(_:)):
            return workspace.tabs.count > 1
        case #selector(showQueryProfiler(_:)):
            return !workspace.connections.isEmpty
        case #selector(toggleCLI(_:)), #selector(toggleCommandHelper(_:)), #selector(toggleProfiler(_:)), #selector(toggleTips(_:)),
             #selector(toggleTutorials(_:)):
            return true
        case #selector(showConnectionManager(_:)), #selector(newConnection(_:)), #selector(showOperations(_:)), #selector(showTasks(_:)),
             #selector(showSavedQueries(_:)), #selector(showKeyboardShortcuts(_:)):
            return true
        default:
            // An area's command its area hasn't claimed yet.
            return false
        }
    }

    // MARK: What's selected

    /// The connection commands act on: the explorer's selection's, else the selected tab's, else the window's only one.
    var selectedConnection: RedisOpenConnection? {
        if let id = workspace.treeSelection?.connectionID { return workspace.connection(id) }
        if let tab = workspace.selectedTab { return tab.connection }
        return workspace.connections.count == 1 ? workspace.connections.first : nil
    }

    /// The logical database commands act on (Open Browser, New Workbench…): the explorer's selection's, else the selected
    /// tab's (on the same connection), else the connection's own.
    var selectedDatabase: Int? {
        guard let connection = selectedConnection else { return nil }
        if let selection = workspace.treeSelection, selection.connectionID == connection.id, let database = selection.database {
            return database
        }
        if let tab = workspace.selectedTab, tab.connection === connection, let database = tab.database { return database }
        return connection.profile.database
    }

    /// Whether the keyboard is in the tabs (or the drawer, or the inspector) rather than the explorer.
    var isTabContentFocused: Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return !responder.isDescendant(of: explorer.view)
    }

    // MARK: Commands

    @objc func editSelectedConnection(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        ConnectionManager.show(app: app, over: window, startingWith: .edit(connection.id))
    }

    /// Disconnects the selected connection, once a running Pub/Sub subscription or Profiler on it has been asked about
    /// (`toolsAllowDisconnecting`).
    @objc func disconnectSelected(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        askBeforeDisconnecting(connection.id) { [weak self] in self?.workspace.disconnect(connection.id) }
    }

    override func askBeforeDisconnecting(_ id: ConnectionProfile.ID, then disconnect: @escaping () -> Void) {
        guard let connection = workspace.connection(id) else { return disconnect() }
        toolsAllowDisconnecting(connection, then: disconnect)
    }

    /// Refresh (⌘R): the selected tab reads what it shows again (from the menu, or with the keyboard in the tabs);
    /// otherwise what the explorer has selected is listed again.
    @objc func refreshSelected(_ sender: Any?) {
        if let tab = workspace.selectedTab, sender is NSMenuItem || workspace.treeSelection == nil || isTabContentFocused {
            tab.model.refresh()
            return
        }
        explorer.refreshSelection()
    }

    /// Connection ▸ Refresh Connection.
    @objc func refreshTree(_ sender: Any?) {
        explorer.refreshSelection()
    }

    /// New Workbench (File ▸ New Console's place, ⌥⌘N): a Workbench on the selected database.
    @objc func newConsole(_ sender: Any?) {
        guard let connection = selectedConnection, connection.session != nil, let database = selectedDatabase else { return }
        workspace.openWorkbench(in: connection, database: database)
    }

    /// Open Browser (⌥⌘B): the selected database's Browser, opened or brought forward.
    @objc func openBrowser(_ sender: Any?) {
        guard let connection = selectedConnection, connection.session != nil, let database = selectedDatabase else { return }
        workspace.openBrowser(in: connection, database: database)
    }

    /// Connection ▸ Switch Database ▸ db3: see `chooseDatabase`. (The submenu's own item does nothing.)
    @objc func switchDatabase(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, item.submenu == nil else { return }
        chooseDatabase(item.tag)
    }

    /// The toolbar's database picker and Connection ▸ Switch Database: the selected tab shows another logical database
    /// (`RedisWorkspaceModel.switchDatabase(of:to:)`); with no tab that works in a database selected, the database's
    /// Browser opens.
    func chooseDatabase(_ database: Int) {
        guard let connection = workspace.frontConnection, connection.session != nil else { return }
        if let tab = workspace.selectedTab, tab.database != nil {
            workspace.switchDatabase(of: tab, to: database)
        } else {
            workspace.openBrowser(in: connection, database: database)
        }
    }

    @objc func closeTab(_ sender: Any?) {
        guard let tab = workspace.selectedTab else { return }
        workspace.closeTab(tab.id)
    }

    @objc func showNextTab(_ sender: Any?) { workspace.selectTab(offset: 1) }
    @objc func showPreviousTab(_ sender: Any?) { workspace.selectTab(offset: -1) }

    /// Connection ▸ Profiler (the Query Profiler's place): the drawer's Profiler panel.
    @objc func showQueryProfiler(_ sender: Any?) {
        workspace.drawer.show(.profiler)
    }

    // MARK: The drawer and the inspector

    @objc func toggleCLI(_ sender: Any?) { workspace.drawer.toggle(.cli) }
    @objc func toggleCommandHelper(_ sender: Any?) { workspace.drawer.toggle(.commandHelper) }
    @objc func toggleProfiler(_ sender: Any?) { workspace.drawer.toggle(.profiler) }
    /// The toolbar's Tips button and View ▸ Show Tips: the inspector on its Tips pane, or hidden when it shows them.
    @objc func toggleTips(_ sender: Any?) { workspace.inspector.toggle(.tips) }
    @objc func toggleTutorials(_ sender: Any?) { workspace.inspector.toggle(.tutorials) }

    /// The inspector's split view item follows `RedisInspectorModel.isShown`.
    private func followInspector() {
        withObservationTracking {
            _ = workspace.inspector.isShown
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                self?.applyInspector()
                self?.followInspector()
            }
        }
    }

    private func applyInspector() {
        let collapsed = !workspace.inspector.isShown
        requestedInspectorCollapsed = collapsed
        guard inspectorItem.isCollapsed != collapsed else { return }
        #if DEBUG
        if DebugLaunchOptions.isAutomated {
            inspectorItem.isCollapsed = collapsed
            return
        }
        #endif
        inspectorItem.animator().isCollapsed = collapsed
    }

    /// The inspector's item was collapsed or expanded: by the window (nothing to do), or by the person or the split
    /// view (the model follows).
    private func inspectorItemChanged(collapsed: Bool) {
        guard collapsed != requestedInspectorCollapsed else { return }
        requestedInspectorCollapsed = collapsed
        if workspace.inspector.isShown == collapsed { workspace.inspector.isShown = !collapsed }
    }

    // MARK: The shared query commands

    /// Run (⌘↩): Workbench and Search each decide what it runs.
    @objc func runQuery(_ sender: Any?) { performQueryCommand(#selector(runQuery(_:)), sender) }
    /// Run All (⇧⌘↩).
    @objc func runScript(_ sender: Any?) { performQueryCommand(#selector(runScript(_:)), sender) }
    @objc func stopQuery(_ sender: Any?) { performQueryCommand(#selector(stopQuery(_:)), sender) }
    @objc func explainQuery(_ sender: Any?) { performQueryCommand(#selector(explainQuery(_:)), sender) }
    /// Profile (Explain Analyze's place, ⌥⇧⌘E).
    @objc func explainAnalyze(_ sender: Any?) { performQueryCommand(#selector(explainAnalyze(_:)), sender) }
    @objc func showQueryCode(_ sender: Any?) { performQueryCommand(#selector(showQueryCode(_:)), sender) }
    @objc func saveQuery(_ sender: Any?) { performQueryCommand(#selector(saveQuery(_:)), sender) }
    @objc func showQueryHistory(_ sender: Any?) { performQueryCommand(#selector(showQueryHistory(_:)), sender) }
    @objc func toggleQueryBuilder(_ sender: Any?) { performQueryCommand(#selector(toggleQueryBuilder(_:)), sender) }
    /// Query ▸ Raw Output: replies as the server sent them, rather than laid out.
    @objc func toggleRawOutput(_ sender: Any?) { performQueryCommand(#selector(toggleRawOutput(_:)), sender) }
    /// Query ▸ Group Results: one result for everything a run ran, rather than one each.
    @objc func toggleGroupResults(_ sender: Any?) { performQueryCommand(#selector(toggleGroupResults(_:)), sender) }
    /// Query ▸ Clear Results.
    @objc func clearResults(_ sender: Any?) { performQueryCommand(#selector(clearResults(_:)), sender) }

    /// Sends one of the shared query commands to the selected tab's area.
    private func performQueryCommand(_ action: Selector, _ sender: Any?) {
        switch workspace.selectedTab?.category {
        case .workbench?: performWorkbenchCommand(action, sender: sender)
        case .search?: performSearchCommand(action, sender: sender)
        default: break
        }
    }

    // MARK: Confirming changes

    /// Asks before a change, as the connection's environment wants (see `RedisChangeRisk`): production connections
    /// ask about every change and have bulk changes confirmed by typing the connection's name; development ones ask
    /// only about bulk changes. True to go ahead.
    func confirm(_ risk: RedisChangeRisk, on connection: RedisOpenConnection, title: String, message: String, action: String) async -> Bool {
        let environment = connection.profile.environment
        switch risk {
        case .edit:
            guard environment == .production else { return true }
            return await ask(title, message, action: action, over: presentingWindow)
        case .delete:
            if environment == .development || (environment == .unspecified && !app.settings.confirmsDeletes) { return true }
            return await ask(title, message, action: action, destructive: true, over: presentingWindow)
        case .bulk:
            guard environment == .production else { return await ask(title, message, action: action, destructive: true, over: presentingWindow) }
            return await withCheckedContinuation { continuation in
                confirmByTyping(title: title, message: message + " To go ahead, type the connection’s name, “\(connection.name)”.",
                                name: connection.name, action: action,
                                perform: { continuation.resume(returning: true) }, otherwise: { continuation.resume(returning: false) })
            }
        }
    }

    // MARK: Logical databases

    /// The logical databases the database picker and Switch Database offer: every one the server has (only those with
    /// keys and the one in front, when it has more than 256).
    static func databaseChoices(for connection: RedisOpenConnection, including current: Int?) -> [Int] {
        guard connection.databaseCount > 256 else { return Array(0..<connection.databaseCount) }
        var choices = Set(connection.listedDatabases)
        if let current { choices.insert(current) }
        return choices.sorted()
    }

    /// "db3 — 1,204 keys", "db5 — empty", or "db3" before the keyspace is read.
    static func databaseTitle(_ database: Int, in connection: RedisOpenConnection) -> String {
        guard let keys = connection.keys(in: database) else { return "db\(database)" }
        return "db\(database) — " + (keys == 0 ? "empty" : keys == 1 ? "1 key" : "\(keys.formatted()) keys")
    }
}

/// Connection ▸ Switch Database's submenu: the logical databases of the connection in front, each with how many keys it
/// holds; the one in front is checked (`RedisWindowController.validateMenuItem`).
final class RedisDatabaseMenu: NSObject, NSMenuDelegate {
    static let shared = RedisDatabaseMenu()

    /// The submenu, for MenuBuilder.
    static func makeMenu() -> NSMenu {
        let menu = NSMenu(title: "Switch Database")
        menu.delegate = shared
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let controller = NSApp.mainWindow?.windowController as? RedisWindowController
            ?? (NSApp.delegate as? AppDelegate)?.app?.redisWindows.first
        guard let workspace = controller?.workspace, let connection = workspace.frontConnection, connection.session != nil else {
            menu.addItem(NSMenuItem(title: "Not Connected", action: nil, keyEquivalent: ""))
            return
        }
        for database in RedisWindowController.databaseChoices(for: connection, including: workspace.frontDatabase) {
            let item = NSMenuItem(title: RedisWindowController.databaseTitle(database, in: connection),
                                  action: #selector(RedisWindowController.switchDatabase(_:)), keyEquivalent: "")
            item.tag = database
            menu.addItem(item)
        }
    }
}
