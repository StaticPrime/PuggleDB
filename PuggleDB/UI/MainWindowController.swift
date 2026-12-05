import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A MongoDB window: the connection tree in the sidebar, and the tabs (collections and the other tools) beside it,
/// under a standard macOS toolbar. Its connections and tabs are its own (`workspace`). Menu commands come here through
/// the responder chain.
final class MainWindowController: DatabaseWindowController, NSToolbarDelegate, NSMenuItemValidation, NSToolbarItemValidation {
    /// The window's connections and tabs.
    let workspace: WorkspaceModel
    private let tree: ConnectionTreeController
    /// The connection tree, for the self-test.
    var connectionTree: ConnectionTreeController { tree }

    init(app: AppModel) {
        workspace = WorkspaceModel(app: app)
        tree = ConnectionTreeController(app: app, workspace: workspace)
        super.init(app: app, kind: .mongoDB)
        let host = NSHostingController(rootView: WorkspaceView(app: app, workspace: workspace, window: self))
        host.sizingOptions = []
        install(sidebar: tree, content: host, splitAutosaveName: "PuggleDBMainSplit", toolbarIdentifier: "PuggleDBMainWindow",
                toolbarDelegate: self)
        workspace.hostWindow = window
        tree.onConnect = { [weak self] in self?.showConnectionManager(nil) }
        tree.windowController = self
        followTitle()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: The window's connections

    override var hasConnections: Bool { !workspace.connections.isEmpty }

    override func hasConnection(_ id: ConnectionProfile.ID) -> Bool { workspace.connection(id) != nil }

    override func open(_ saved: SavedConnection) {
        workspace.connect(saved)
    }

    override func disconnectAll() {
        for connection in workspace.connections { workspace.disconnect(connection.id) }
    }

    /// The window's title and subtitle follow what's in front: the selected tab's connection, and its database and
    /// collection.
    private func followTitle() {
        withObservationTracking {
            updateTitle()
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.followTitle() }
        }
    }

    private func updateTitle() {
        guard let window else { return }
        if let tab = workspace.selectedTab, let model = tab.collection {
            window.title = model.connection.name
            window.subtitle = (model.isReadOnly ? "Read-Only · " : "") + model.namespace.description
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
        static let refresh = NSToolbarItem.Identifier("Refresh")
        static let collection = NSToolbarItem.Identifier("OpenCollection")
        static let builder = NSToolbarItem.Identifier("QueryBuilder")
        static let insert = NSToolbarItem.Identifier("InsertDocument")
        static let aggregate = NSToolbarItem.Identifier("Aggregate")
        static let shell = NSToolbarItem.Identifier("Shell")
        static let savedQueries = NSToolbarItem.Identifier("SavedQueries")
        static let importData = NSToolbarItem.Identifier("Import")
        static let export = NSToolbarItem.Identifier("Export")
        static let operations = NSToolbarItem.Identifier("Operations")
        static let serverStatus = NSToolbarItem.Identifier("ServerStatus")
        static let users = NSToolbarItem.Identifier("Users")
        static let roles = NSToolbarItem.Identifier("Roles")
        static let indexes = NSToolbarItem.Identifier("Indexes")
        static let sql = NSToolbarItem.Identifier("SQL")
        static let schema = NSToolbarItem.Identifier("Schema")
        static let compare = NSToolbarItem.Identifier("Compare")
        static let profiler = NSToolbarItem.Identifier("Profiler")
        static let tasks = NSToolbarItem.Identifier("Tasks")
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Item.connect, .sidebarTrackingSeparator, Item.disconnect, Item.collection, Item.aggregate, Item.shell, Item.refresh, .flexibleSpace,
         Item.importData, Item.export, Item.savedQueries, Item.insert, Item.builder, Item.operations]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [Item.sql, Item.schema, Item.compare, Item.profiler, Item.tasks, Item.serverStatus, Item.users,
                                                  Item.roles, Item.indexes, .space, .flexibleSpace, .toggleSidebar]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch identifier {
        case Item.connect:
            return button(identifier, "Connect", "powerplug", "Connection Manager (⌘N)", #selector(showConnectionManager(_:)))
        case Item.disconnect:
            return button(identifier, "Disconnect", "eject", "Disconnect the Selected Connection (⌃⌥D)", #selector(disconnectSelected(_:)),
                          priority: .low)
        case Item.refresh:
            return button(identifier, "Refresh", "arrow.clockwise", "Refresh (⌘R)", #selector(refreshSelected(_:)))
        case Item.collection:
            return button(identifier, "Collection", "tablecells", "Open the Selected Collection in a New Tab (⌘T)", #selector(openSelectedCollection(_:)))
        case Item.insert:
            return button(identifier, "Insert", "plus.rectangle.on.rectangle", "Insert Document (⌘D)", #selector(insertDocument(_:)))
        case Item.aggregate:
            return button(identifier, "Aggregate", "square.stack.3d.up", "Open the Aggregation Editor on the Selected Collection (⇧⌘A)",
                          #selector(openAggregationEditor(_:)))
        case Item.shell:
            return button(identifier, "Shell", "terminal", "Open a Shell on the Selected Connection (⌘L)", #selector(openShell(_:)))
        case Item.savedQueries:
            return button(identifier, "Queries", "bookmark", "Saved Queries (⌘O)", #selector(showSavedQueries(_:)))
        case Item.builder:
            return button(identifier, "Query Builder", "rectangle.righthalf.inset.filled", "Show or Hide the Visual Query Builder (⌘B)",
                          #selector(toggleQueryBuilder(_:)))
        case Item.importData:
            return button(identifier, "Import", "square.and.arrow.down", "Import JSON, CSV, BSON or a Dump (⇧⌘I)", #selector(importDocuments(_:)))
        case Item.export:
            return button(identifier, "Export", "square.and.arrow.up", "Export to JSON, CSV or a Dump (⇧⌘X)", #selector(exportDocuments(_:)),
                          priority: .high)
        case Item.operations:
            return makeOperationsItem(identifier, willBeInserted: flag)
        case Item.serverStatus:
            return button(identifier, "Status", "gauge.with.dots.needle.33percent", "Server Status (⌥⌘S)", #selector(showServerStatus(_:)),
                          priority: .high)
        case Item.users:
            return button(identifier, "Users", "person.2", "Manage the Selected Database’s Users", #selector(manageUsers(_:)))
        case Item.roles:
            return button(identifier, "Roles", "person.badge.key", "Manage the Selected Database’s Roles", #selector(manageRoles(_:)))
        case Item.indexes:
            return button(identifier, "Indexes", "list.number", "Index Manager (⌥⌘I)", #selector(showIndexes(_:)))
        case Item.sql:
            return button(identifier, "SQL", "text.word.spacing", "Open SQL on the Selected Database (⇧⌘L)", #selector(openSQL(_:)))
        case Item.schema:
            return button(identifier, "Schema", "chart.bar.doc.horizontal", "Analyze the Selected Collection’s Schema", #selector(analyzeSchema(_:)))
        case Item.compare:
            return button(identifier, "Compare", "arrow.left.arrow.right", "Compare the Selected Collection with Another", #selector(compareCollection(_:)))
        case Item.profiler:
            return button(identifier, "Profiler", "stopwatch", "Query Profiler of the Selected Database", #selector(showQueryProfiler(_:)))
        case Item.tasks:
            return button(identifier, "Tasks", "checklist", "Tasks (⌥⌘T)", #selector(showTasks(_:)))
        default:
            return nil
        }
    }

    /// A toolbar button for a menu command; `priority` says how readily it goes to the » menu when the window runs
    /// short of room (Disconnect first, Export and Status last, as in the other windows).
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
        if action == #selector(toggleQueryBuilder(_:)) {
            menuItem.title = selectedCollection?.showsBuilder == true ? "Hide Visual Query Builder" : "Show Visual Query Builder"
        }
        if action == #selector(runQuery(_:)) {
            menuItem.title = selectedShell != nil || selectedSQL != nil ? "Run Statement" : selectedAggregation != nil ? "Run Pipeline" : "Run Query"
        }
        if action == #selector(runScript(_:)) {
            // A PostgreSQL window calls it Run All.
            menuItem.title = "Run Entire Script"
        }
        // A PostgreSQL window calls these Count Rows and Add Row: their own names come back here.
        if action == #selector(countDocuments(_:)) { menuItem.title = "Count Documents" }
        if action == #selector(insertDocument(_:)) { menuItem.title = "Insert Document…" }
        if action == #selector(disconnectSelected(_:)) {
            let name = selectedConnection?.name
            menuItem.title = name.map { "Disconnect “\($0)”" } ?? "Disconnect"
        }
        if let view = ResultView.allCases.first(where: { $0.selector == action }) {
            menuItem.state = selectedCollection?.view == view ? .on : .off
        }
        updateSeveralRowsTitle(menuItem)
        return canPerform(action)
    }

    private func canPerform(_ action: Selector) -> Bool {
        if let allowed = canPerformSeveralRowsCommand(action) { return allowed }
        if let allowed = canPerformToolCommand(action) { return allowed }
        if let allowed = canPerformTransferCommand(action) { return allowed }
        if let allowed = canPerformAdminCommand(action) { return allowed }
        if let allowed = canPerformAnalysisCommand(action) { return allowed }
        if let allowed = canPerformCatalogCommand(action) { return allowed }
        switch action {
        case #selector(disconnectSelected(_:)), #selector(editSelectedConnection(_:)):
            return selectedConnection != nil
        case #selector(refreshSelected(_:)):
            return selectedCollection != nil || selectedConnection?.session != nil
        case #selector(openSelectedCollection(_:)):
            return workspace.treeSelection?.openableNamespace != nil && selectedConnection?.session != nil
        case #selector(insertDocument(_:)):
            return selectedCollection.map { !$0.isReadOnly } ?? false
        case #selector(runQuery(_:)):
            return selectedCollection != nil || selectedAggregation != nil || selectedSQL != nil || selectedShell.map { !$0.isRunning } == true
        case #selector(toggleQueryBuilder(_:)), #selector(showTable(_:)), #selector(showTree(_:)),
             #selector(showJSON(_:)), #selector(countDocuments(_:)), #selector(nextPage(_:)), #selector(previousPage(_:)),
             #selector(firstPage(_:)), #selector(lastPage(_:)):
            return selectedCollection != nil
        case #selector(stopQuery(_:)):
            return selectedCollection?.isRunning == true || selectedShell?.isRunning == true || selectedSQL?.isRunning == true
                || selectedAggregation.map { [$0.output, $0.stageInput, $0.stageOutput].contains { $0.isRunning } } == true
        case #selector(closeTab(_:)):
            return workspace.selectedTab != nil
        case #selector(showNextTab(_:)), #selector(showPreviousTab(_:)):
            return workspace.tabs.count > 1
        default:
            return true
        }
    }

    // MARK: What's selected

    /// The connection the tree has selected, or the selected tab's.
    var selectedConnection: OpenConnection? {
        if let id = workspace.treeSelection?.connectionID { return workspace.connection(id) }
        return workspace.selectedTab.flatMap { workspace.connection($0.connectionID) }
    }

    var selectedCollection: CollectionTabModel? { workspace.selectedTab?.collection }

    // MARK: Actions

    @objc func editSelectedConnection(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        ConnectionManager.show(app: app, over: window, startingWith: .edit(connection.id))
    }

    @objc func disconnectSelected(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        workspace.disconnect(connection.id)
    }

    @objc func refreshSelected(_ sender: Any?) {
        if let model = selectedCollection, sender is NSMenuItem || workspace.treeSelection == nil || isContentFocused {
            model.refresh()
            return
        }
        tree.refreshSelection()
    }

    /// Whether the keyboard is in the tabs' area rather than the tree.
    var isContentFocused: Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return !responder.isDescendant(of: tree.view)
    }

    /// Opens the selected collection in a new tab; a bucket opens its files (from its menu's Open the Files Collection,
    /// as a collection).
    @objc func openSelectedCollection(_ sender: Any?) {
        guard let selection = workspace.treeSelection, let namespace = selection.openableNamespace,
              let connection = workspace.connection(selection.connectionID) else { return }
        if case .bucket(_, let database, let bucket) = selection, !(sender is NSMenuItem) {
            workspace.openGridFS(bucket, database: database, in: connection)
            return
        }
        workspace.openCollection(namespace, in: connection)
    }

    @objc func insertDocument(_ sender: Any?) {
        guard let model = selectedCollection else { return }
        DocumentEditorWindow.insert(into: model, over: window)
    }

    @objc func toggleQueryBuilder(_ sender: Any?) {
        guard let model = selectedCollection else { return }
        if !model.showsBuilder, model.builder.isEmpty { model.readQueryBarIntoBuilder() }
        model.showsBuilder.toggle()
    }

    @objc func runQuery(_ sender: Any?) {
        if let shell = selectedShell { return shell.runStatement(selection: shell.editorSelection) }
        if let sql = selectedSQL { return sql.runStatement() }
        if let aggregation = selectedAggregation { return aggregation.run() }
        selectedCollection?.run()
    }

    @objc func stopQuery(_ sender: Any?) {
        selectedShell?.stop()
        selectedSQL?.stop()
        selectedAggregation?.stop()
        selectedCollection?.stop()
    }
    @objc func countDocuments(_ sender: Any?) { selectedCollection?.countDocuments() }
    @objc func nextPage(_ sender: Any?) { selectedCollection?.nextPage() }
    @objc func previousPage(_ sender: Any?) { selectedCollection?.previousPage() }
    @objc func firstPage(_ sender: Any?) { selectedCollection?.firstPage() }
    @objc func lastPage(_ sender: Any?) { selectedCollection?.lastPage() }
    @objc func showTable(_ sender: Any?) { selectedCollection?.view = .table }
    @objc func showTree(_ sender: Any?) { selectedCollection?.view = .tree }
    @objc func showJSON(_ sender: Any?) { selectedCollection?.view = .json }

    @objc func closeTab(_ sender: Any?) {
        guard let tab = workspace.selectedTab else { return }
        workspace.closeTab(tab.id)
    }

    @objc func showNextTab(_ sender: Any?) { workspace.selectTab(offset: 1) }

    /// Opens a collection's Indexes folder in the connection tree.
    func revealIndexes(of namespace: CollectionNamespace, in connection: OpenConnection) {
        tree.revealIndexes(of: namespace, in: connection.id)
    }
    @objc func showPreviousTab(_ sender: Any?) { workspace.selectTab(offset: -1) }
}

extension ResultView {
    /// The View menu's command for this view.
    var selector: Selector {
        switch self {
        case .table: #selector(MainWindowController.showTable(_:))
        case .tree: #selector(MainWindowController.showTree(_:))
        case .json: #selector(MainWindowController.showJSON(_:))
        }
    }
}
