import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A window for a SQL database (SQL Server's, and the SQL databases to come): the explorer in the sidebar, tabs beside
/// it (consoles, tables, structures, definitions, plans and the kind's own tools), the drawer under the tabs and the
/// inspector on the right, under the same kind of toolbar as the other windows. Its connections, tabs and panels are
/// its own (`workspace`). A kind's window is a subclass (`SQLServerWindowController`) that adds its own areas.
///
/// Menu commands come here through the responder chain, as they go to the other kinds' windows; the ones several kinds
/// answer share their selectors, so one menu item works in every window. Each area keeps its commands in an extension
/// of its own (`RelationalWindowController+Console`, `+Table`, `+Explorer`, `+Structure`, `+Transfer`, `+Plans`),
/// checked by its `canPerform<Area>Command(_:)`, which answers nil for a command that isn't the area's; a command no
/// area claims is disabled. The commands consoles, tables and plan tabs share (Run, Stop, Explain, Save Query…) are
/// this class's: it sends them to the selected tab's area (`performSharedCommand`). Areas add inspector panes, drawer
/// panels, toolbar buttons and menu items through `panels`, `toolbarButtons` and `areaMenuItems`.
class RelationalWindowController: DatabaseWindowController, NSToolbarDelegate, NSMenuItemValidation, NSToolbarItemValidation {
    /// The window's connections, tabs and panels.
    let workspace: RelationalWorkspaceModel
    let explorer: RelationalExplorerController
    /// The inspector's split view item, on the right.
    let inspectorItem: NSSplitViewItem
    private var inspectorObservation: NSKeyValueObservation?
    /// Whether the window last asked the inspector's item to be collapsed: a change to the item that isn't this is the
    /// person's (dragging the inspector shut or open) or the split view's own (showing it as it was last).
    private var requestedInspectorCollapsed = true

    /// A window of `kind`; `name` names its toolbar ("PuggleDB<name>Window") and its split view
    /// ("PuggleDB<name>Split"): "SQLServer".
    init(app: AppModel, kind: DatabaseKind, name: String) {
        let workspace = RelationalWorkspaceModel(app: app, kind: kind)
        self.workspace = workspace
        explorer = RelationalExplorerController(app: app, workspace: workspace)
        let inspectorHost = NSHostingController(rootView: RelationalInspectorView(inspector: workspace.inspector, app: app))
        inspectorHost.sizingOptions = []
        inspectorItem = NSSplitViewItem(inspectorWithViewController: inspectorHost)
        inspectorItem.minimumThickness = 250
        inspectorItem.maximumThickness = 420
        inspectorItem.canCollapse = true
        inspectorItem.isCollapsed = true
        super.init(app: app, kind: kind)
        let host = NSHostingController(rootView: RelationalWorkspaceView(app: app, workspace: workspace, window: self))
        host.sizingOptions = []
        // The explorer goes deeper than MongoDB's tree (databases, folders, schemas): it starts wider.
        install(sidebar: explorer, content: host, inspector: inspectorItem, splitAutosaveName: "PuggleDB\(name)Split",
                toolbarIdentifier: "PuggleDB\(name)Window", toolbarDelegate: self, initialSidebarWidth: 280)
        workspace.hostWindow = window
        let offered = self.panels
        workspace.inspector.setPanes(offered.filter { $0.place == .inspector })
        workspace.drawer.setPanels(offered.filter { $0.place == .drawer })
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

    // MARK: What the areas add

    /// The inspector panes and drawer panels every area offers, in order. A kind's window adds its own areas'.
    var panels: [RelationalPanel] {
        explorerPanels + consolePanels + tablePanels + structurePanels + plansPanels + transferPanels
    }

    /// The buttons the areas add to the toolbar, between its own and Operations. A kind's window adds its own areas'.
    var toolbarButtons: [RelationalToolbarButton] {
        explorerToolbarButtons + consoleToolbarButtons + tableToolbarButtons + structureToolbarButtons + plansToolbarButtons + transferToolbarButtons
    }

    /// The menu items the shared areas add beyond the menu bar's own (`MenuBuilder` puts each at the end of its menu,
    /// once for every kind of SQL window).
    static var sharedAreaMenuItems: [MenuBuilder.Extra] {
        consoleMenuItems + tableMenuItems + explorerMenuItems + structureMenuItems + plansMenuItems + transferMenuItems
    }

    /// The menu items a kind's own areas add (`SQLServerWindowController`'s AdminServer and AdminData areas); none here.
    class var kindMenuItems: [MenuBuilder.Extra] { [] }

    /// Every menu item the window's areas add: the shared areas' and the kind's own.
    static var areaMenuItems: [MenuBuilder.Extra] { sharedAreaMenuItems + kindMenuItems }

    /// Shared commands a kind's windows answer, being SQL windows, but have no use for (a MySQL window has no batches
    /// and no schemas): the menu bar hides them in its windows (`MenuBuilder.owners(of:)` leaves the kind out), and
    /// `canPerform` disables them, since a hidden item still answers its shortcut. None here.
    class var unusedSharedCommands: Set<Selector> { [] }

    // MARK: A kind's own objects

    /// The kinds of new object (`newObjectKinds`' IDs) the window's kind doesn't have, left out of New Object ▸ and of the
    /// explorer's New ▸ (MySQL's window has no sequences, synonyms or alias types). None here.
    class var unusedNewObjectKinds: Set<String> { [] }

    /// The kinds of new object the window makes with sheets of its own (`makeOwnObject`), wherever a database is selected,
    /// rather than with a template in a console: MySQL's procedures, functions and triggers. None here.
    class var ownNewObjectKinds: Set<String> { [] }

    /// Whether New Object ▸ offers a kind of object on what's selected now, beyond the kinds the window makes at all (MySQL's
    /// views have no indexes). Every kind here.
    func offersNewObject(_ kind: String) -> Bool { true }

    /// Makes a new object of one of `ownNewObjectKinds` in a database, on a table when one is selected.
    func makeOwnObject(_ kind: String, in database: String, table: RelationalObjectRef?, on connection: RelationalOpenConnection) {}

    /// Whether the window edits what a target names in a sheet of its own (`editOwnObject`): MySQL's procedures, functions
    /// and triggers. Nothing here.
    class func editsOwnObject(_ target: RelationalDefinitionTarget) -> Bool { false }

    /// Opens what a target names to edit, in the window's own sheet.
    func editOwnObject(_ target: RelationalDefinitionTarget, on connection: RelationalOpenConnection) {}

    // MARK: What a kind adds to the toolbar and the explorer

    /// The kind's own toolbar items that aren't plain buttons (a database picker, a status badge), made by
    /// `makeKindToolbarItem`: these go after Disconnect, before Console. None here.
    var kindLeadingToolbarItems: [NSToolbarItem.Identifier] { [] }

    /// The kind's own toolbar items that go on the right, after the flexible space and before the areas' buttons. None
    /// here.
    var kindTrailingToolbarItems: [NSToolbarItem.Identifier] { [] }

    /// Makes one of the kind's own toolbar items (`kindLeadingToolbarItems`, `kindTrailingToolbarItems`); nil for an
    /// identifier that isn't one.
    func makeKindToolbarItem(_ identifier: NSToolbarItem.Identifier, willBeInserted: Bool) -> NSToolbarItem? { nil }

    /// What the explorer says under a connection while it connects: "Connecting…" here; a kind's window can say what
    /// its connector is doing ("Waking the database up (20 seconds so far)…"), calling `workspace.treeChanged()` when
    /// that changes.
    func connectingMessage(for connection: RelationalOpenConnection) -> String { "Connecting…" }

    /// What the explorer's DROP and rename name for a node: its target here; a kind whose tree opens one kind of object
    /// like another (a Snowflake dynamic table like a table) names it in its own words.
    func ddlTarget(of node: RelationalExplorerNode) -> RelationalDefinitionTarget? { node.target }

    // MARK: The window's connections

    override var hasConnections: Bool { !workspace.connections.isEmpty }

    override func hasConnection(_ id: ConnectionProfile.ID) -> Bool { workspace.connection(id) != nil }

    /// Unsubmitted table changes, structure changes not applied, open console transactions and the kind's running tools
    /// are asked about before the window closes.
    override func asksBeforeClosing(_ sender: NSWindow) -> Bool {
        tablesAllowClose(sender) && structuresAllowClose(sender) && consolesAllowClose(sender) && toolsAllowClose(sender)
    }

    override func open(_ saved: SavedConnection) {
        workspace.connect(saved)
    }

    /// Disconnects every connection and stops what the areas keep: the window is closing, or PuggleDB quitting.
    override func disconnectAll() {
        for connection in workspace.connections { workspace.disconnect(connection.id) }
        workspace.closeAreaStates()
    }

    /// A kind's own tools' questions before the window closes (a running session to stop): true to go on closing,
    /// false when it asked (and closes the window itself once answered).
    func toolsAllowClose(_ sender: NSWindow) -> Bool { true }

    /// A kind's own tools' questions before a connection disconnects; `disconnect` goes ahead once they're answered.
    func toolsAllowDisconnecting(_ connection: RelationalOpenConnection, then disconnect: @escaping () -> Void) {
        disconnect()
    }

    // MARK: Title

    /// The window's title and subtitle follow what's in front: the selected tab's connection and where the tab is
    /// ("pugshop · Orders"), else the explorer's selection; a read-only connection says so first. (A production one says
    /// so once, in its tabs' headers, with a shield beside it in the explorer.)
    private func followTitle() {
        withObservationTracking {
            updateTitle()
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.followTitle() }
        }
    }

    private func updateTitle() {
        guard let window else { return }
        func subtitle(_ connection: RelationalOpenConnection, _ place: String?) -> String {
            ([connection.isReadOnly ? "Read-Only" : nil, place].compactMap { $0 }.filter { !$0.isEmpty }).joined(separator: " · ")
        }
        if let tab = workspace.selectedTab {
            window.title = tab.connection.name
            window.subtitle = subtitle(tab.connection, tab.location)
        } else if let selection = workspace.treeSelection, let connection = workspace.connection(selection.connectionID) {
            window.title = connection.name
            let place = selection.node.map { node in
                guard let database = node.database, database != node.title else { return node.title }
                return database + " · " + node.title
            }
            window.subtitle = subtitle(connection, place)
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
            _ = workspace.selectedTabID
            _ = workspace.connections.count
            _ = workspace.inspector.isShown
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                self?.window?.toolbar?.validateVisibleItems()
                self?.followToolbar()
            }
        }
    }

    // MARK: Validation

    /// The commands consoles, tables, structures and plan tabs share: this class answers them, and sends them to the
    /// selected tab's area.
    static let sharedCommands: Set<Selector> = [
        #selector(runQuery(_:)), #selector(runScript(_:)), #selector(stopQuery(_:)), #selector(explainQuery(_:)), #selector(explainAnalyze(_:)),
        #selector(showQueryCode(_:)), #selector(saveQuery(_:)), #selector(showQueryHistory(_:)), #selector(toggleQueryBuilder(_:)),
        #selector(clearQuery(_:)),
    ]

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        guard let action = item.action else { return true }
        return canPerform(action)
    }

    /// Sets an item's title (and checkmark) as this window has it, then says whether it can run. The title starts from
    /// the menu bar's name for the window's kind (`MenuBuilder.followedTitle`); the window's own items, then the areas'
    /// (`update<Area>Item`), change it from there. A shared command is titled by the selected tab's area only.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let action = menuItem.action else { return true }
        if let title = MenuBuilder.followedTitle(of: menuItem) { menuItem.title = title }
        updateShellItem(menuItem)
        if Self.sharedCommands.contains(action) {
            switch workspace.selectedTab?.area {
            case .console?: updateConsoleItem(menuItem)
            case .table?: updateTableItem(menuItem)
            case .structure?: updateStructureItem(menuItem)
            case .plans?: updatePlansItem(menuItem)
            case .tool?: updateToolItem(menuItem)
            case nil: break
            }
        } else {
            updateAreaItems(menuItem)
        }
        return canPerform(action)
    }

    /// The window's own items: Disconnect names the connection, and Show Inspector says Show or Hide.
    private func updateShellItem(_ menuItem: NSMenuItem) {
        switch menuItem.action {
        case #selector(disconnectSelected(_:)):
            menuItem.title = selectedConnection.map { "Disconnect “\($0.name)”" } ?? "Disconnect"
        case #selector(toggleInspector(_:)):
            menuItem.title = workspace.inspector.isShown ? "Hide Inspector" : "Show Inspector"
        default:
            break
        }
    }

    /// Lets every area title its own items. A kind's window adds its own areas'.
    func updateAreaItems(_ menuItem: NSMenuItem) {
        updateConsoleItem(menuItem)
        updateTableItem(menuItem)
        updateExplorerItem(menuItem)
        updateStructureItem(menuItem)
        updatePlansItem(menuItem)
        updateTransferItem(menuItem)
    }

    /// Whether a command can run in this window now, as its menu item and toolbar button say.
    func canPerform(_ action: Selector) -> Bool {
        if Self.unusedSharedCommands.contains(action) { return false }
        if Self.sharedCommands.contains(action) { return canPerformSharedCommand(action) }
        if let allowed = canPerformAreaCommand(action) { return allowed }
        switch action {
        case #selector(disconnectSelected(_:)), #selector(editSelectedConnection(_:)), #selector(refreshTree(_:)):
            return selectedConnection != nil
        case #selector(refreshSelected(_:)):
            return workspace.selectedTab != nil || selectedConnection != nil
        case #selector(newConsole(_:)):
            return selectedConnection?.session != nil
        case #selector(closeTab(_:)):
            return workspace.selectedTab != nil
        case #selector(showNextTab(_:)), #selector(showPreviousTab(_:)):
            return workspace.tabs.count > 1
        case #selector(toggleInspector(_:)):
            return !workspace.inspector.panes.isEmpty
        case #selector(showConnectionManager(_:)), #selector(newConnection(_:)), #selector(showOperations(_:)), #selector(showTasks(_:)),
             #selector(showSavedQueries(_:)), #selector(showKeyboardShortcuts(_:)):
            return true
        default:
            // An area's command its area hasn't claimed.
            return false
        }
    }

    /// Whether an area's own command can run; nil when no area claims it. A kind's window asks its own areas too.
    func canPerformAreaCommand(_ action: Selector) -> Bool? {
        canPerformConsoleCommand(action) ?? canPerformTableCommand(action) ?? canPerformExplorerCommand(action)
            ?? canPerformStructureCommand(action) ?? canPerformPlansCommand(action) ?? canPerformTransferCommand(action)
    }

    /// Whether a shared command can run, as the selected tab's area says.
    private func canPerformSharedCommand(_ action: Selector) -> Bool {
        switch workspace.selectedTab?.area {
        case .console?: canPerformConsoleCommand(action) ?? false
        case .table?: canPerformTableCommand(action) ?? false
        case .structure?: canPerformStructureCommand(action) ?? false
        case .plans?: canPerformPlansCommand(action) ?? false
        case .tool?: canPerformToolCommand(action) ?? false
        case nil: false
        }
    }

    /// The selected tab's tool, when it's one of the kind's own that answers shared commands.
    private var selectedTool: (any RelationalToolTabModel)? { workspace.selectedTab?.model as? any RelationalToolTabModel }

    /// Whether a shared command can run in a tool of the kind's own (`RelationalTabArea.tool`): its model says, when
    /// it's a `RelationalToolTabModel`.
    func canPerformToolCommand(_ action: Selector) -> Bool? { selectedTool?.canPerformSharedCommand(action) }

    /// A shared command for a tool of the kind's own in front.
    func performToolCommand(_ action: Selector, sender: Any?) { selectedTool?.performSharedCommand(action, sender: sender) }

    /// Sets a shared command's item's title for a tool of the kind's own in front.
    func updateToolItem(_ menuItem: NSMenuItem) { selectedTool?.updateSharedItem(menuItem) }

    // MARK: What's selected

    /// The connection commands act on: the explorer's selection's, else the selected tab's, else the window's only one.
    var selectedConnection: RelationalOpenConnection? {
        if let id = workspace.treeSelection?.connectionID { return workspace.connection(id) }
        if let tab = workspace.selectedTab { return tab.connection }
        return workspace.connections.count == 1 ? workspace.connections.first : nil
    }

    /// The database commands act on (New Console, Back Up…): the explorer's selection's, else the selected tab's (on the
    /// same connection), else the connection's own.
    var selectedDatabase: String? {
        guard let connection = selectedConnection else { return nil }
        if let selection = workspace.treeSelection, selection.connectionID == connection.id, let database = selection.database { return database }
        if let tab = workspace.selectedTab, tab.connection === connection, let database = tab.database { return database }
        let own = connection.initialDatabase
        return own.isEmpty ? nil : own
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

    /// Disconnects the selected connection, once its consoles' open transactions, its tables' unsubmitted changes, its
    /// structure changes not applied and the kind's running tools on it have been asked about.
    @objc func disconnectSelected(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        askBeforeDisconnecting(connection.id) { [weak self] in self?.workspace.disconnect(connection.id) }
    }

    override func askBeforeDisconnecting(_ id: ConnectionProfile.ID, then disconnect: @escaping () -> Void) {
        guard let connection = workspace.connection(id) else { return disconnect() }
        settleConsoles(of: connection) { [weak self] in
            self?.confirmDiscardingTableChanges(of: connection.id) { [weak self] in
                self?.confirmDiscardingStructureChanges(of: connection.id) { [weak self] in
                    self?.toolsAllowDisconnecting(connection, then: disconnect)
                }
            }
        }
    }

    /// Refresh (⌘R): the selected tab reads what it shows again (from the menu, or with the keyboard in the tabs);
    /// otherwise what the explorer has selected is read again.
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

    /// File ▸ New Console (⌥⌘N): a console on the selected database.
    @objc func newConsole(_ sender: Any?) {
        guard let connection = selectedConnection, connection.session != nil else { return }
        workspace.openConsole(in: connection, database: selectedDatabase)
    }

    @objc func closeTab(_ sender: Any?) {
        guard let tab = workspace.selectedTab else { return }
        workspace.closeTab(tab.id)
    }

    @objc func showNextTab(_ sender: Any?) { workspace.selectTab(offset: 1) }
    @objc func showPreviousTab(_ sender: Any?) { workspace.selectTab(offset: -1) }

    /// View ▸ Show Inspector (⌃⌘I) and the toolbar's Inspector button: the inspector, on the pane it showed last, or
    /// hidden.
    @objc func toggleInspector(_ sender: Any?) { workspace.inspector.toggle() }

    // MARK: The shared commands

    /// Run (⌘↩): the selected tab's area decides what it runs (a console: the selection, else the statement at the
    /// cursor; a table: its query).
    @objc func runQuery(_ sender: Any?) { performSharedCommand(#selector(runQuery(_:)), sender) }
    /// Run All (⇧⌘↩).
    @objc func runScript(_ sender: Any?) { performSharedCommand(#selector(runScript(_:)), sender) }
    @objc func stopQuery(_ sender: Any?) { performSharedCommand(#selector(stopQuery(_:)), sender) }
    /// Show Estimated Plan (⇧⌘E).
    @objc func explainQuery(_ sender: Any?) { performSharedCommand(#selector(explainQuery(_:)), sender) }
    /// Show Actual Plan (⌥⇧⌘E).
    @objc func explainAnalyze(_ sender: Any?) { performSharedCommand(#selector(explainAnalyze(_:)), sender) }
    @objc func showQueryCode(_ sender: Any?) { performSharedCommand(#selector(showQueryCode(_:)), sender) }
    @objc func saveQuery(_ sender: Any?) { performSharedCommand(#selector(saveQuery(_:)), sender) }
    @objc func showQueryHistory(_ sender: Any?) { performSharedCommand(#selector(showQueryHistory(_:)), sender) }
    @objc func toggleQueryBuilder(_ sender: Any?) { performSharedCommand(#selector(toggleQueryBuilder(_:)), sender) }
    /// Clear Filter: a table's filter bar and builder, emptied.
    @objc func clearQuery(_ sender: Any?) { performSharedCommand(#selector(clearQuery(_:)), sender) }

    /// Sends one of the shared commands to the selected tab's area.
    func performSharedCommand(_ action: Selector, _ sender: Any?) {
        switch workspace.selectedTab?.area {
        case .console?: performConsoleCommand(action, sender: sender)
        case .table?: performTableCommand(action, sender: sender)
        case .structure?: performStructureCommand(action, sender: sender)
        case .plans?: performPlansCommand(action, sender: sender)
        case .tool?: performToolCommand(action, sender: sender)
        case nil: break
        }
    }

    // MARK: Confirming changes

    /// Asks before a change, as the connection's environment wants (see `RelationalChangeRisk`): production connections
    /// ask about every change and have bulk changes confirmed by typing the connection's name; development ones ask only
    /// about bulk changes. True to go ahead.
    func confirm(_ risk: RelationalChangeRisk, on connection: RelationalOpenConnection, title: String, message: String, action: String) async -> Bool {
        switch risk {
        case .edit:
            guard connection.isProduction else { return true }
            return await ask(title, message, action: action, over: presentingWindow)
        case .delete:
            if connection.isDevelopment || (!connection.isProduction && !app.settings.confirmsDeletes) { return true }
            return await ask(title, message, action: action, destructive: true, over: presentingWindow)
        case .bulk:
            guard connection.isProduction else { return await ask(title, message, action: action, destructive: true, over: presentingWindow) }
            return await withCheckedContinuation { continuation in
                confirmByTyping(title: title, message: message + " To go ahead, type the connection’s name, “\(connection.name)”.",
                                name: connection.name, action: action,
                                perform: { continuation.resume(returning: true) }, otherwise: { continuation.resume(returning: false) })
            }
        }
    }

    // MARK: The inspector

    /// The inspector's split view item follows `RelationalInspectorModel.isShown`.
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
}

/// How much a change could cost, which decides how a SQL window asks before it (`RelationalWindowController.confirm`).
enum RelationalChangeRisk {
    /// A change to data or structure that can be put back: editing rows, altering an object.
    case edit
    /// Deleting something: rows, an object, a login.
    case delete
    /// A change to many things at once, or one that can't be undone: truncating, dropping a database, restoring over one.
    case bulk
}

/// A toolbar button an area adds to a SQL window (`RelationalWindowController.toolbarButtons`): a menu command's, so
/// it's enabled when the command is.
struct RelationalToolbarButton {
    let identifier: NSToolbarItem.Identifier
    let label: String
    /// An SF Symbol's name.
    let symbol: String
    let toolTip: String
    let action: Selector
    /// When the window runs short of room: a main tool's `.high` keeps its place while the others go to the » menu.
    var visibilityPriority: NSToolbarItem.VisibilityPriority = .standard
}
