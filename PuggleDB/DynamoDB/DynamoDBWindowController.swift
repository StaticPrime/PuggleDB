import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// An Amazon DynamoDB window (`DatabaseKind.dynamoDB`), for AWS regions, DynamoDB local, custom endpoints and DAX
/// clusters: the explorer in the sidebar (each connection, its tables and their indexes), tabs beside it, and the status
/// line under them (where the connection in front reaches, whether through DAX, and whether it's read-only). Its
/// connections and tabs are its own (`workspace`). It's built the way PostgreSQL's window is, on
/// `DatabaseWindowController`, reusing the shared SQL editor, results grid and sheets through adapters where an area
/// needs them; it isn't a SQL window.
///
/// Each area of the window keeps its commands in an extension of its own, in its own folder, and joins the window through
/// the hooks gathered here and in `+Explorer`:
/// - `dynamoDB<Area>MenuItems`: items the area adds to the menu bar (`kindMenuItems`);
/// - `canPerformDynamoDB<Area>Command(_:)`: whether one of its commands can run, nil for a command that isn't the area's;
/// - `updateDynamoDB<Area>Item(_:)`: its items' titles and checkmarks as the window has them;
/// - `dynamoDB<Area>ToolbarButtons`: buttons it adds to the toolbar;
/// - `openDynamoDB<Area>Node` and `addDynamoDB<Area>Items`: opening an explorer row, and the row's context menu items;
/// - `dynamoDB<Area>ExplorerRows`: rows it adds under a connection or a table.
///
/// The areas are Connect (`Connect/`), Items (`Items/`), Console (`Console/`), Data (`Data/`: import, export, copy,
/// tasks and backups), Tables (`Tables/`), Ops (`Ops/`: metrics, global tables, streams) and DAX (`DAX/`).
///
/// Menu commands come here through the responder chain, as they go to the other kinds' windows; the ones several kinds
/// answer share their selectors, so one menu item works in every window, named in DynamoDB's words in DynamoDB windows
/// (`MenuBuilder`'s names: the Collection and Document menus are its Table and Item menus). The commands tabs share (Run,
/// Stop, Save Query, the pages and views…) are this class's: it sends them to the selected tab's model
/// (`DynamoDBTabModel.performSharedCommand`), so each area's tabs answer them without two areas declaring one selector.
final class DynamoDBWindowController: DatabaseWindowController, NSToolbarDelegate, NSMenuItemValidation, NSToolbarItemValidation {
    /// The window's connections and tabs.
    let workspace: DynamoDBWorkspaceModel
    let explorer: DynamoDBExplorerController

    init(app: AppModel) {
        let workspace = DynamoDBWorkspaceModel(app: app)
        self.workspace = workspace
        explorer = DynamoDBExplorerController(app: app, workspace: workspace)
        super.init(app: app, kind: .dynamoDB)
        explorer.owner = self
        let host = NSHostingController(rootView: DynamoDBWorkspaceView(app: app, workspace: workspace, window: self))
        host.sizingOptions = []
        install(sidebar: explorer, content: host, splitAutosaveName: "PuggleDBDynamoDBSplit", toolbarIdentifier: "PuggleDBDynamoDBWindow",
                toolbarDelegate: self, initialSidebarWidth: 260)
        workspace.hostWindow = window
        explorer.onConnect = { [weak self] in self?.showConnectionManager(nil) }
        followTitle()
        followToolbar()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Asks before closing the window with tabs that have something to lose (DynamoDBWindowController+Closing.swift).
    override func asksBeforeClosing(_ sender: NSWindow) -> Bool {
        closesWithPendingWork(sender)
    }

    /// Asks before disconnecting a connection with tabs that have something to lose (DynamoDBWindowController+Closing.swift).
    override func askBeforeDisconnecting(_ id: ConnectionProfile.ID, then disconnect: @escaping () -> Void) {
        disconnectsWithPendingWork(id, then: disconnect)
    }

    // MARK: What the areas add

    /// The menu items the window and its areas add beyond the menu bar's own (`MenuBuilder` puts each at the end of its
    /// menu, after a separator).
    static var kindMenuItems: [MenuBuilder.Extra] {
        let areas: [[MenuBuilder.Extra]] = [
            explorerMenuItems,
            dynamoDBConnectMenuItems,
            dynamoDBItemsMenuItems,
            dynamoDBConsoleMenuItems,
            dynamoDBDataMenuItems,
            dynamoDBTablesMenuItems,
            dynamoDBOpsMenuItems,
            dynamoDBDAXMenuItems,
        ]
        return areas.flatMap { $0 }
    }

    /// The buttons the areas add to the toolbar, between the window's own and Operations.
    var toolbarButtons: [RelationalToolbarButton] {
        dynamoDBConnectToolbarButtons + dynamoDBItemsToolbarButtons + dynamoDBConsoleToolbarButtons + dynamoDBDataToolbarButtons
            + dynamoDBTablesToolbarButtons + dynamoDBOpsToolbarButtons + dynamoDBDAXToolbarButtons
    }

    /// The first area that knows the command answers for it.
    func canPerformAreaCommand(_ action: Selector) -> Bool? {
        let areas: [(Selector) -> Bool?] = [
            canPerformExplorerCommand,
            canPerformDynamoDBConnectCommand,
            canPerformDynamoDBItemsCommand,
            canPerformDynamoDBConsoleCommand,
            canPerformDynamoDBDataCommand,
            canPerformDynamoDBTablesCommand,
            canPerformDynamoDBOpsCommand,
            canPerformDynamoDBDAXCommand,
        ]
        for area in areas {
            if let answer = area(action) { return answer }
        }
        return nil
    }

    /// Lets every area title its own items.
    func updateAreaItems(_ menuItem: NSMenuItem) {
        updateExplorerItem(menuItem)
        updateDynamoDBConnectItem(menuItem)
        updateDynamoDBItemsItem(menuItem)
        updateDynamoDBConsoleItem(menuItem)
        updateDynamoDBDataItem(menuItem)
        updateDynamoDBTablesItem(menuItem)
        updateDynamoDBOpsItem(menuItem)
        updateDynamoDBDAXItem(menuItem)
    }

    // MARK: The window's connections

    override var hasConnections: Bool { !workspace.connections.isEmpty }

    override func hasConnection(_ id: ConnectionProfile.ID) -> Bool { workspace.connection(id) != nil }

    override func open(_ saved: SavedConnection) {
        workspace.connect(saved)
    }

    override func disconnectAll() {
        for connection in workspace.connections { workspace.disconnect(connection.id) }
    }

    // MARK: Title

    /// The window's title and subtitle follow what's in front: the selected tab's connection and where the tab is
    /// ("orders · Items"), else the explorer's selection; a read-only connection says so first.
    private func followTitle() {
        withObservationTracking {
            updateTitle()
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.followTitle() }
        }
    }

    private func updateTitle() {
        guard let window else { return }
        func subtitle(_ connection: DynamoDBOpenConnection, _ place: String?) -> String {
            [connection.isReadOnly ? "Read-Only" : nil, place].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        }
        if let tab = workspace.selectedTab {
            window.title = tab.connection.name
            window.subtitle = subtitle(tab.connection, tab.location)
        } else if let selection = workspace.treeSelection, let connection = workspace.connection(selection.connectionID) {
            window.title = connection.name
            let place: String? = switch selection {
            case .connection: nil
            case .table(_, let table): table
            case .index(_, let table, let index): table + " · " + index
            case .areaRow(_, let table, _, _): table
            }
            window.subtitle = subtitle(connection, place)
        } else {
            window.title = workspace.connections.isEmpty ? "Not Connected" : "PuggleDB"
            window.subtitle = ""
        }
    }

    /// The toolbar's buttons are checked again whenever what they act on changes (nothing else makes AppKit check them in
    /// an automated run).
    private func followToolbar() {
        withObservationTracking {
            _ = workspace.treeRevision
            _ = workspace.treeSelection
            _ = workspace.treeSelections
            _ = workspace.selectedTabID
            _ = workspace.connections.count
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                self?.window?.toolbar?.validateVisibleItems()
                self?.followToolbar()
            }
        }
    }

    // MARK: Validation

    /// The commands several kinds of tab answer: this class has them, and sends them to the selected tab's model. A tab
    /// that doesn't answer one leaves it disabled.
    static let sharedCommands: Set<Selector> = [
        #selector(runQuery(_:)), #selector(runScript(_:)), #selector(stopQuery(_:)), #selector(showQueryCode(_:)), #selector(saveQuery(_:)),
        #selector(showQueryHistory(_:)), #selector(toggleQueryBuilder(_:)), #selector(clearQuery(_:)), #selector(countDocuments(_:)),
        #selector(insertDocument(_:)), #selector(showTree(_:)), #selector(showTable(_:)), #selector(showJSON(_:)), #selector(firstPage(_:)),
        #selector(previousPage(_:)), #selector(nextPage(_:)), #selector(lastPage(_:)), #selector(setPageSize(_:)),
    ]

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        guard let action = item.action else { return true }
        return canPerform(action)
    }

    /// Sets an item's title (and checkmark) as this window has it, then says whether it can run. The title starts from the
    /// menu bar's name for DynamoDB windows (`MenuBuilder.followedTitle`); the window's own items, then the areas', change
    /// it from there. A shared command is titled by the selected tab.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let action = menuItem.action else { return true }
        if let title = MenuBuilder.followedTitle(of: menuItem) { menuItem.title = title }
        updateShellItem(menuItem)
        if Self.sharedCommands.contains(action) {
            workspace.selectedTab?.model.updateSharedItem(menuItem)
        } else {
            updateAreaItems(menuItem)
        }
        return canPerform(action)
    }

    /// The window's own items: Disconnect names the connection.
    private func updateShellItem(_ menuItem: NSMenuItem) {
        switch menuItem.action {
        case #selector(disconnectSelected(_:)):
            menuItem.title = selectedConnection.map { "Disconnect “\($0.name)”" } ?? "Disconnect"
        default:
            break
        }
    }

    /// Whether a command can run in this window now, as its menu item and toolbar button say.
    func canPerform(_ action: Selector) -> Bool {
        if Self.sharedCommands.contains(action) {
            return workspace.selectedTab?.model.canPerformSharedCommand(action) ?? false
        }
        if let allowed = canPerformAreaCommand(action) { return allowed }
        switch action {
        case #selector(disconnectSelected(_:)), #selector(editSelectedConnection(_:)), #selector(refreshTree(_:)):
            return selectedConnection != nil
        case #selector(refreshSelected(_:)):
            return workspace.selectedTab != nil || selectedConnection != nil
        case #selector(closeTab(_:)):
            return workspace.selectedTab != nil
        case #selector(showNextTab(_:)), #selector(showPreviousTab(_:)):
            return workspace.tabs.count > 1
        case #selector(showConnectionManager(_:)), #selector(newConnection(_:)), #selector(showOperations(_:)), #selector(showTasks(_:)),
             #selector(showSavedQueries(_:)), #selector(showKeyboardShortcuts(_:)):
            return true
        default:
            // An area's command its area hasn't claimed.
            return false
        }
    }

    // MARK: What's selected

    /// The connection commands act on: the explorer's selection's, else the selected tab's, else the window's only one.
    var selectedConnection: DynamoDBOpenConnection? {
        if let id = workspace.treeSelection?.connectionID { return workspace.connection(id) }
        if let tab = workspace.selectedTab { return tab.connection }
        return workspace.connections.count == 1 ? workspace.connections.first : nil
    }

    /// The table commands act on (Open Table, a table's tools): the explorer's selection's, else the selected tab's (on the
    /// same connection).
    var selectedTable: String? {
        guard let connection = selectedConnection else { return nil }
        if let selection = workspace.treeSelection, selection.connectionID == connection.id, let table = selection.table { return table }
        if let tab = workspace.selectedTab, tab.connection === connection { return tab.model.tableName }
        return nil
    }

    /// Whether the keyboard is in the tabs rather than the explorer.
    var isTabContentFocused: Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return !responder.isDescendant(of: explorer.view)
    }

    // MARK: Commands

    @objc func editSelectedConnection(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        ConnectionManager.show(app: app, over: window, startingWith: .edit(connection.id))
    }

    /// Disconnects the selected connection, once what its tabs would lose has been asked about (`askBeforeDisconnecting`).
    @objc func disconnectSelected(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        askBeforeDisconnecting(connection.id) { [weak self] in self?.workspace.disconnect(connection.id) }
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

    @objc func closeTab(_ sender: Any?) {
        guard let tab = workspace.selectedTab else { return }
        workspace.closeTab(tab.id)
    }

    @objc func showNextTab(_ sender: Any?) { workspace.selectTab(offset: 1) }
    @objc func showPreviousTab(_ sender: Any?) { workspace.selectTab(offset: -1) }

    // MARK: The shared commands

    /// Run (⌘↩): the selected tab decides what it runs (a table's tab its Query or Scan, a console the statement at the
    /// cursor).
    @objc func runQuery(_ sender: Any?) { performSharedCommand(#selector(runQuery(_:)), sender) }
    /// Run All (⇧⌘↩).
    @objc func runScript(_ sender: Any?) { performSharedCommand(#selector(runScript(_:)), sender) }
    @objc func stopQuery(_ sender: Any?) { performSharedCommand(#selector(stopQuery(_:)), sender) }
    @objc func showQueryCode(_ sender: Any?) { performSharedCommand(#selector(showQueryCode(_:)), sender) }
    @objc func saveQuery(_ sender: Any?) { performSharedCommand(#selector(saveQuery(_:)), sender) }
    @objc func showQueryHistory(_ sender: Any?) { performSharedCommand(#selector(showQueryHistory(_:)), sender) }
    @objc func toggleQueryBuilder(_ sender: Any?) { performSharedCommand(#selector(toggleQueryBuilder(_:)), sender) }
    /// Clear Filter: a table tab's builder, emptied.
    @objc func clearQuery(_ sender: Any?) { performSharedCommand(#selector(clearQuery(_:)), sender) }
    /// Count Items: how many items a table's Query or Scan matches.
    @objc func countDocuments(_ sender: Any?) { performSharedCommand(#selector(countDocuments(_:)), sender) }
    /// Add Item… (⌘D).
    @objc func insertDocument(_ sender: Any?) { performSharedCommand(#selector(insertDocument(_:)), sender) }
    /// Tree View, Table View and JSON View (⌥⌘1–3): how a table's tab shows its items.
    @objc func showTree(_ sender: Any?) { performSharedCommand(#selector(showTree(_:)), sender) }
    @objc func showTable(_ sender: Any?) { performSharedCommand(#selector(showTable(_:)), sender) }
    @objc func showJSON(_ sender: Any?) { performSharedCommand(#selector(showJSON(_:)), sender) }
    /// The pages of a Query's or Scan's items (⌥⌘[, ⌘[, ⌘], ⌥⌘]).
    @objc func firstPage(_ sender: Any?) { performSharedCommand(#selector(firstPage(_:)), sender) }
    @objc func previousPage(_ sender: Any?) { performSharedCommand(#selector(previousPage(_:)), sender) }
    @objc func nextPage(_ sender: Any?) { performSharedCommand(#selector(nextPage(_:)), sender) }
    @objc func lastPage(_ sender: Any?) { performSharedCommand(#selector(lastPage(_:)), sender) }
    /// Query ▸ Page Size ▸ (the item's tag is the size).
    @objc func setPageSize(_ sender: Any?) { performSharedCommand(#selector(setPageSize(_:)), sender) }

    /// Sends one of the shared commands to the selected tab.
    func performSharedCommand(_ action: Selector, _ sender: Any?) {
        guard let model = workspace.selectedTab?.model, model.canPerformSharedCommand(action) == true else { return }
        model.performSharedCommand(action, sender: sender)
    }

    // MARK: Confirming changes

    /// Asks before a change (`RelationalChangeRisk`): an edit goes ahead, a delete asks when Settings ▸ Safety says to,
    /// and a change to many things at once (or one that can't be undone) always asks. True to go ahead. A DynamoDB
    /// connection names no environment, so these are the unspecified environment's rules in the SQL windows.
    func confirm(_ risk: RelationalChangeRisk, on connection: DynamoDBOpenConnection, title: String, message: String, action: String) async -> Bool {
        switch risk {
        case .edit:
            return true
        case .delete:
            guard app.settings.confirmsDeletes else { return true }
            return await ask(title, message, action: action, destructive: true, over: presentingWindow)
        case .bulk:
            return await ask(title, message, action: action, destructive: true, over: presentingWindow)
        }
    }
}
