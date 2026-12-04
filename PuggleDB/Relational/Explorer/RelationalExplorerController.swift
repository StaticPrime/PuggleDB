import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A SQL window's sidebar (Explorer area): every connected server and what's in it, as the kind's explorer tree has it
/// (`RelationalOpenConnection.explorerRoots` and `loadChildren(of:)`). Nodes are read as they're opened, with a spinner
/// on the row meanwhile; rows carry the tree's badges and dimmed states, folders their counts. Several rows can be
/// selected, and the arrow keys, Return (open), type-ahead and the context menus (RelationalExplorerController+Menus)
/// work from the keyboard. Selecting a row sets `RelationalWorkspaceModel.treeSelection` (and `treeSelections`), which
/// the menus, the toolbar and the inspector act on.
///
/// Above the tree, a search field finds objects, columns, schemas and principals in every database
/// (`RelationalExplorerTree.search`); Return on a result reveals it in the tree. Below it, a filter narrows each
/// connection's tree to the names that match, as far as it's been read, and is remembered for the connection. Rows drag
/// out as their names (and columns as columns, for the query builders). The tree refreshes when asked, after the
/// changes the explorer makes, when another area says it changed the catalog (`noteCatalogChange`), and when the window
/// comes forward and the kind's dialect finds that a database changed (`RelationalExplorerPlanning.explorerStamps`).
final class RelationalExplorerController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    let app: AppModel
    /// The window's connections and tabs.
    let workspace: RelationalWorkspaceModel
    /// Opens the Connection Manager (set by the window).
    var onConnect: (() -> Void)?
    let outline = RelationalExplorerOutlineView()
    let searchField = NSSearchField()
    let filterField = NSSearchField()
    /// The search across every database, while the search field has text.
    let search = RelationalExplorerSearch()
    private var emptyView: NSView?
    /// The bar under the tree that holds the filter field.
    private(set) var filterBar = NSView()

    /// Every row made so far, by key, so a row keeps its object (and the outline its state) across reloads.
    private(set) var items: [String: RelationalExplorerItem] = [:]
    /// The rows under each row as shown now ("" for the top), made as the outline asks for them.
    private var childCache: [String: [RelationalExplorerItem]] = [:]
    /// The rows the person opened (or the explorer opened for them once), by key.
    private var expandedKeys: Set<String> = []
    /// Every key the explorer has made a row for: a row new to it may open by itself (a new connection, Databases).
    private var knownKeys: Set<String> = []
    /// Whether a node matched its connection's filter or has something under it that does, worked out once a reload.
    private var shownCache: [String: Bool] = [:]
    /// Children being read at the explorer's request, so a reload doesn't ask again.
    private var pendingLoads: Set<String> = []
    private var isReloading = false
    private var reloadScheduled = false
    private var selectionSyncScheduled = false
    /// Each connection's catalog stamps as last seen, by database, for the check for changes.
    private var stamps: [ConnectionProfile.ID: RelationalCatalogStamps] = [:]
    private var lastStampCheck: [ConnectionProfile.ID: ContinuousClock.Instant] = [:]
    /// Watches the window coming forward (removed as the explorer goes).
    nonisolated(unsafe) private var keyObserver: NSObjectProtocol?

    init(app: AppModel, workspace: RelationalWorkspaceModel) {
        self.app = app
        self.workspace = workspace
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
    }

    /// The window the explorer is in, whose commands its menus use.
    var windowController: RelationalWindowController? { view.window?.windowController as? RelationalWindowController }

    // MARK: Views

    override func loadView() {
        let container = NSView()
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        outline.headerView = nil
        outline.style = .sourceList
        outline.rowSizeStyle = .default
        outline.floatsGroupRows = false
        outline.indentationPerLevel = 13
        outline.autosaveExpandedItems = false
        outline.allowsMultipleSelection = true
        outline.allowsTypeSelect = true
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Name"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(doubleClicked(_:))
        outline.onReturn = { [weak self] in self?.openSelected() }
        outline.onFind = { [weak self] in self?.focusSearch() }
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        outline.setDraggingSourceOperationMask(.copy, forLocal: true)
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.registerForDraggedTypes(RelationalWindowController.transferDraggedTypes)
        outline.setAccessibilityLabel("Databases")
        scroll.documentView = outline
        NotificationCenter.default.addObserver(self, selector: #selector(columnResized(_:)), name: NSOutlineView.columnDidResizeNotification, object: outline)

        configureSearchField()
        searchField.translatesAutoresizingMaskIntoConstraints = false
        filterBar = makeFilterBar()
        filterBar.translatesAutoresizingMaskIntoConstraints = false

        let empty = NSHostingView(rootView: SidebarEmptyView(app: app) { [weak self] in self?.onConnect?() })
        emptyView = empty
        empty.translatesAutoresizingMaskIntoConstraints = false
        for view in [scroll, searchField, filterBar, empty] { container.addSubview(view) }
        let guide = container.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: guide.topAnchor, constant: 6),
            searchField.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            searchField.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            scroll.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: filterBar.topAnchor),
            filterBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            filterBar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            filterBar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            empty.topAnchor.constraint(equalTo: guide.topAnchor),
            empty.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            empty.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            empty.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
        view = container
        followWorkspace()
        followSelection()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard keyObserver == nil, let window = view.window else { return }
        // The window coming forward is when the tree is checked for changes made elsewhere.
        keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.checkForChanges() }
            }
        }
    }

    // MARK: Following the workspace

    /// Rows are made again whenever the tree's data changes (a connection opened or closed, a node's children read,
    /// a search's results).
    private func followWorkspace() {
        withObservationTracking {
            _ = workspace.treeRevision
            _ = workspace.connections.count
            _ = search.revision
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                self?.scheduleReload()
                self?.followWorkspace()
            }
        }
        reload()
    }

    /// The outline's selection follows the workspace's, when something else changes it (a reveal, a launch option).
    private func followSelection() {
        withObservationTracking {
            _ = workspace.treeSelection
            _ = workspace.treeSelections
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                self?.scheduleSelectionSync()
                self?.followSelection()
            }
        }
    }

    private func scheduleReload() {
        guard !reloadScheduled else { return }
        reloadScheduled = true
        DispatchQueue.main.async { [weak self] in self?.reload() }
    }

    private func scheduleSelectionSync() {
        guard !selectionSyncScheduled else { return }
        selectionSyncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            selectionSyncScheduled = false
            guard !isReloading else { return }
            isReloading = true
            defer { isReloading = false }
            restoreSelection()
        }
    }

    /// Makes the rows again from the workspace, keeping each row's object, what's open and what's selected.
    func reload() {
        reloadScheduled = false
        isReloading = true
        defer { isReloading = false }
        childCache = [:]
        shownCache = [:]
        for connection in workspace.connections { loadRootsIfNeeded(connection) }
        outline.reloadData()
        expand(childItems(of: nil))
        restoreSelection()
        let hasConnections = !workspace.connections.isEmpty
        emptyView?.isHidden = hasConnections
        searchField.isHidden = !hasConnections
        filterBar.isHidden = !hasConnections
        updateFilterField()
    }

    /// Opens the rows that should be open, from the top down: the ones the person opened, new connections and their
    /// Databases folder (once), and, while a connection is filtered, every row with a match under it.
    private func expand(_ rows: [RelationalExplorerItem]) {
        for item in rows {
            if !knownKeys.contains(item.key) {
                knownKeys.insert(item.key)
                if opensByItself(item) { expandedKeys.insert(item.key) }
            }
            guard shouldBeExpanded(item) else { continue }
            if !outline.isItemExpanded(item) { outline.expandItem(item) }
            // An open node whose children were forgotten (a refresh, a change) reads them again.
            if case .node(let id, let node) = item.kind, let connection = workspace.connection(id) { load(node, in: connection) }
            expand(childItems(of: item))
        }
    }

    private func opensByItself(_ item: RelationalExplorerItem) -> Bool {
        switch item.kind {
        case .connection: return true
        case .node(_, let node): return node.kind == "databases"
        default: return false
        }
    }

    private func shouldBeExpanded(_ item: RelationalExplorerItem) -> Bool {
        switch item.kind {
        case .searchGroup:
            return true
        case .node(let id, let node):
            if expandedKeys.contains(item.key) { return true }
            // A filtered connection shows its matches: what holds them is opened.
            guard !item.isUnfiltered, let filter = filterText(for: id), let connection = workspace.connection(id) else { return false }
            return connection.explorerChildren[node.id] != nil && !Self.matches(node, filter) && isShown(node, in: connection, filter: filter)
        case .connection:
            return expandedKeys.contains(item.key)
        case .message, .result:
            return false
        }
    }

    // MARK: Rows

    /// The rows under a row ("" for the top), as shown now: made the first time the outline asks, then kept until
    /// the next reload.
    func childItems(of parent: RelationalExplorerItem?) -> [RelationalExplorerItem] {
        let key = parent?.key ?? ""
        if let cached = childCache[key] { return cached }
        let rows = makeChildren(of: parent)
        childCache[key] = rows
        return rows
    }

    private func make(_ key: String, _ kind: RelationalExplorerItem.Kind, unfiltered: Bool = false) -> RelationalExplorerItem {
        let item = items[key] ?? RelationalExplorerItem(key: key, kind: kind)
        item.kind = kind
        item.isUnfiltered = unfiltered
        items[key] = item
        return item
    }

    private func makeChildren(of parent: RelationalExplorerItem?) -> [RelationalExplorerItem] {
        guard let parent else {
            if search.isActive {
                return workspace.connections.filter { search.states[$0.id] != nil }.map { make(RelationalExplorerItem.groupKey($0.id), .searchGroup($0.id)) }
            }
            return workspace.connections.map { make(RelationalExplorerItem.connectionKey($0.id), .connection($0.id)) }
        }
        switch parent.kind {
        case .connection(let id):
            guard let connection = workspace.connection(id) else { return [] }
            switch connection.state {
            case .connecting:
                // The kind's window may say what its connector is doing (an Aurora database waking up).
                let message = windowController?.connectingMessage(for: connection) ?? "Connecting…"
                return [make(RelationalExplorerItem.messageKey(under: parent.key, "connecting"), .message(id, message, isError: false, retry: nil))]
            case .failed(let message):
                return [make(RelationalExplorerItem.messageKey(under: parent.key, "failed"),
                             .message(id, message, isError: true, retry: { [weak connection] in connection?.start() }))]
            case .connected:
                if let roots = connection.explorerRoots {
                    return nodeRows(roots, in: connection, parentKey: parent.key, unfiltered: false)
                }
                if let error = connection.explorerErrors[""] {
                    return [make(RelationalExplorerItem.messageKey(under: parent.key, "error"), .message(id, error, isError: true, retry: { [weak self, weak connection] in
                        guard let self, let connection else { return }
                        load(nil, in: connection, force: true)
                    }))]
                }
                return []
            }
        case .node(let id, let node):
            guard let connection = workspace.connection(id) else { return [] }
            if let children = connection.explorerChildren[node.id] {
                guard !children.isEmpty else {
                    return [make(RelationalExplorerItem.messageKey(under: parent.key, "empty"), .message(id, "Empty", isError: false, retry: nil))]
                }
                let filter = filterText(for: id)
                let unfiltered = parent.isUnfiltered || filter.map { Self.matches(node, $0) } ?? true
                return nodeRows(children, in: connection, parentKey: parent.key, unfiltered: unfiltered)
            }
            if let error = connection.explorerErrors[node.id] {
                return [make(RelationalExplorerItem.messageKey(under: parent.key, "error"), .message(id, error, isError: true, retry: { [weak self, weak connection] in
                    guard let self, let connection else { return }
                    load(node, in: connection, force: true)
                }))]
            }
            return []
        case .searchGroup(let id):
            switch search.states[id] {
            case .searching?:
                return [make(RelationalExplorerItem.messageKey(under: parent.key, "searching"), .message(id, "Searching…", isError: false, retry: nil))]
            case .failed(let message)?:
                return [make(RelationalExplorerItem.messageKey(under: parent.key, "failed"), .message(id, message, isError: true, retry: nil))]
            case .found(let nodes)?:
                guard !nodes.isEmpty else {
                    return [make(RelationalExplorerItem.messageKey(under: parent.key, "none"), .message(id, "Nothing found", isError: false, retry: nil))]
                }
                return nodes.map { make(RelationalExplorerItem.resultKey(id, $0.id), .result(id, $0)) }
            case nil:
                return []
            }
        case .message, .result:
            return []
        }
    }

    /// Rows for a connection's nodes, leaving out the ones its filter hides.
    private func nodeRows(_ nodes: [RelationalExplorerNode], in connection: RelationalOpenConnection, parentKey: String,
                          unfiltered: Bool) -> [RelationalExplorerItem] {
        let filter = unfiltered ? nil : filterText(for: connection.id)
        let shown = filter.map { filter in nodes.filter { isShown($0, in: connection, filter: filter) } } ?? nodes
        if shown.isEmpty, !nodes.isEmpty {
            return [make(RelationalExplorerItem.messageKey(under: parentKey, "filtered"),
                         .message(connection.id, "Nothing here matches the filter", isError: false, retry: nil))]
        }
        return shown.map { node in
            make(RelationalExplorerItem.nodeKey(connection.id, node.id), .node(connection.id, node),
                 unfiltered: unfiltered || filter.map { Self.matches(node, $0) } ?? false)
        }
    }

    // MARK: The filter

    /// A connection's filter, when it has one.
    func filterText(for id: ConnectionProfile.ID) -> String? {
        let text = RelationalExplorerFilters.text(for: id).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    /// Whether a node's name has the filter's text in it.
    static func matches(_ node: RelationalExplorerNode, _ filter: String) -> Bool {
        node.title.localizedCaseInsensitiveContains(filter)
    }

    /// Whether a filtered connection shows a node: one whose name matches, one with a match among what's been read
    /// under it, and a folder (or a database, a schema) not read yet, which may hold matches.
    private func isShown(_ node: RelationalExplorerNode, in connection: RelationalOpenConnection, filter: String) -> Bool {
        let key = connection.id.rawValue.uuidString + "\u{1F}" + node.id
        if let known = shownCache[key] { return known }
        shownCache[key] = false
        let shown: Bool
        if Self.matches(node, filter) {
            shown = true
        } else if let children = connection.explorerChildren[node.id] {
            shown = children.contains { isShown($0, in: connection, filter: filter) }
        } else {
            shown = node.isContainer && node.isExpandable
        }
        shownCache[key] = shown
        return shown
    }

    /// Sets a connection's filter (empty for none), remembered for the connection, and shows the tree with it.
    func setFilter(_ text: String, for id: ConnectionProfile.ID) {
        RelationalExplorerFilters.set(text, for: id)
        scheduleReload()
    }

    // MARK: Reading the tree

    /// Reads a connection's top nodes when it's connected and they haven't been read.
    private func loadRootsIfNeeded(_ connection: RelationalOpenConnection) {
        guard connection.session != nil, connection.explorerRoots == nil, connection.explorerErrors[""] == nil else { return }
        load(nil, in: connection)
    }

    /// Reads a node's children (the top nodes for nil), unless they're read or being read; `force` reads them again
    /// after an error.
    func load(_ node: RelationalExplorerNode?, in connection: RelationalOpenConnection, force: Bool = false) {
        let id = node?.id ?? ""
        let key = connection.id.rawValue.uuidString + "\u{1F}" + id
        guard !pendingLoads.contains(key), !connection.loadingNodes.contains(id), connection.session != nil else { return }
        if !force {
            if let node {
                guard connection.explorerChildren[node.id] == nil, connection.explorerErrors[node.id] == nil else { return }
            } else {
                guard connection.explorerRoots == nil, connection.explorerErrors[""] == nil else { return }
            }
        }
        pendingLoads.insert(key)
        Task { [weak self, weak connection] in
            if let connection {
                if let node { await connection.loadChildren(of: node) } else { await connection.loadExplorerRoots() }
            }
            self?.pendingLoads.remove(key)
        }
    }

    /// Reads a node's children and waits for them (for reveals and the self-test).
    func loadAndWait(_ node: RelationalExplorerNode, in connection: RelationalOpenConnection) async {
        if connection.explorerChildren[node.id] != nil { return }
        await connection.loadChildren(of: node)
    }

    // MARK: Data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        childItems(of: item as? RelationalExplorerItem).count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        let rows = childItems(of: item as? RelationalExplorerItem)
        return rows.indices.contains(index) ? rows[index] : RelationalExplorerItem(key: "missing", kind: .message(ConnectionProfile.ID(UUID()), "", isError: false, retry: nil))
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let item = item as? RelationalExplorerItem else { return false }
        switch item.kind {
        case .connection, .searchGroup: return true
        case .node(_, let node): return node.isExpandable
        case .message, .result: return false
        }
    }

    func outlineView(_ outlineView: NSOutlineView, typeSelectStringFor tableColumn: NSTableColumn?, item: Any) -> String? {
        guard let item = item as? RelationalExplorerItem else { return nil }
        switch item.kind {
        case .connection(let id): return workspace.connection(id)?.name
        case .node(_, let node), .result(_, let node): return node.title
        case .message, .searchGroup: return nil
        }
    }

    // MARK: Delegate

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? RelationalExplorerItem else { return nil }
        let cell = outlineView.makeView(withIdentifier: RelationalExplorerCellView.identifier, owner: self) as? RelationalExplorerCellView
            ?? RelationalExplorerCellView()
        configure(cell, item)
        return cell
    }

    private func configure(_ cell: RelationalExplorerCellView, _ item: RelationalExplorerItem) {
        switch item.kind {
        case .connection(let id):
            let connection = workspace.connection(id)
            let isBusy: Bool = if case .connecting? = connection?.state { true } else {
                connection?.isLoadingDatabases == true || connection?.loadingNodes.contains("") == true
            }
            cell.showConnection(connection, name: connection?.name ?? "", isFiltered: filterText(for: id) != nil, isBusy: isBusy)
        case .node(let id, let node):
            let connection = workspace.connection(id)
            var count: String?
            if node.isFolder, let children = connection?.explorerChildren[node.id] {
                let shown = childItems(of: item).filter { $0.node != nil }.count
                count = shown == children.count ? children.count.formatted() : "\(shown.formatted()) of \(children.count.formatted())"
            }
            cell.showNode(node, count: count, isLoading: connection?.loadingNodes.contains(node.id) == true)
        case .message(_, let text, let isError, let retry):
            cell.showMessage(text, isError: isError, canRetry: retry != nil)
        case .searchGroup(let id):
            let connection = workspace.connection(id)
            let count: String = switch search.states[id] {
            case .found(let nodes)?: nodes.count >= RelationalExplorerSearch.limit ? "\(nodes.count)+" : "\(nodes.count)"
            default: ""
            }
            cell.showGroup(connection?.name ?? "", color: connection?.color, count: count)
        case .result(_, let node):
            cell.showNode(node, count: nil, isLoading: false, location: Self.location(of: node))
        }
        let row = outline.row(forItem: item)
        if row >= 0 { cell.fitDetail(within: outline.frameOfCell(atColumn: 0, row: row).width) }
    }

    /// Where a search result is: its database and, for what belongs to a table, the table ("pugshop · dbo.Orders"); the
    /// server for what isn't in a database.
    static func location(of node: RelationalExplorerNode) -> String {
        var parts: [String] = []
        if let database = node.database { parts.append(database) }
        if let object = node.object, node.target?.objectRef != object { parts.append(object.displayName) }
        return parts.isEmpty ? "Server" : parts.joined(separator: " · ")
    }

    /// The sidebar changed width: the rows fit their details again.
    @objc private func columnResized(_ notification: Notification) {
        outline.enumerateAvailableRowViews { rowView, row in
            guard let cell = rowView.view(atColumn: 0) as? RelationalExplorerCellView, let item = outline.item(atRow: row) as? RelationalExplorerItem else {
                return
            }
            configure(cell, item)
        }
    }

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        if case .searchGroup = (item as? RelationalExplorerItem)?.kind { return true }
        return false
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        (item as? RelationalExplorerItem)?.selection != nil
    }

    func outlineView(_ outlineView: NSOutlineView, shouldShowOutlineCellForItem item: Any) -> Bool {
        if case .searchGroup = (item as? RelationalExplorerItem)?.kind { return false }
        return true
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isReloading else { return }
        let rows = outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? RelationalExplorerItem }
        let selections = rows.compactMap(\.selection)
        let primary = (outline.item(atRow: outline.selectedRow) as? RelationalExplorerItem)?.selection ?? selections.last
        let many = selections.count > 1 ? selections : []
        if workspace.treeSelections != many { workspace.treeSelections = many }
        if workspace.treeSelection != primary { workspace.treeSelection = primary }
    }

    func outlineViewItemWillExpand(_ notification: Notification) {
        guard let item = notification.userInfo?["NSObject"] as? RelationalExplorerItem else { return }
        switch item.kind {
        case .connection(let id):
            if let connection = workspace.connection(id) { loadRootsIfNeeded(connection) }
        case .node(let id, let node):
            guard let connection = workspace.connection(id) else { return }
            load(node, in: connection)
        default:
            break
        }
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !isReloading, let item = notification.userInfo?["NSObject"] as? RelationalExplorerItem else { return }
        expandedKeys.insert(item.key)
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !isReloading, let item = notification.userInfo?["NSObject"] as? RelationalExplorerItem else { return }
        expandedKeys.remove(item.key)
    }

    // MARK: Selection

    /// Selects the rows the workspace has selected; rows that aren't shown (not read yet, or under a closed row whose
    /// path can't be found) are left alone, and the workspace keeps its selection.
    private func restoreSelection() {
        let wanted = workspace.treeSelections.isEmpty ? workspace.treeSelection.map { [$0] } ?? [] : workspace.treeSelections
        let rows = IndexSet(wanted.compactMap { selection in itemShowing(selection).map(revealRow) }.filter { $0 >= 0 })
        if outline.selectedRowIndexes != rows { outline.selectRowIndexes(rows, byExtendingSelection: false) }
    }

    /// The row showing a selection: the connection's, the node's (or, while searching, its result's), opening the rows
    /// above it when they've been read.
    func itemShowing(_ selection: RelationalTreeSelection) -> RelationalExplorerItem? {
        switch selection {
        case .connection(let id):
            return search.isActive ? nil : items[RelationalExplorerItem.connectionKey(id)]
        case .node(let id, let node):
            if search.isActive {
                guard let item = items[RelationalExplorerItem.resultKey(id, node.id)], outline.row(forItem: item) >= 0 else { return nil }
                return item
            }
            guard let connection = workspace.connection(id) else { return nil }
            if let path = path(to: node, in: connection) { return openPath(path, in: connection) }
            return nil
        }
    }

    /// The row's index, scrolled to.
    private func revealRow(_ item: RelationalExplorerItem) -> Int {
        outline.row(forItem: item)
    }

    /// The nodes from the top of a connection's tree down to a node, as far as the tree has been read: the node itself,
    /// or one standing for the same thing (a launch option's made-up database node).
    func path(to node: RelationalExplorerNode, in connection: RelationalOpenConnection) -> [RelationalExplorerNode]? {
        guard let roots = connection.explorerRoots else { return nil }
        var queue: [[RelationalExplorerNode]] = roots.map { [$0] }
        var fallback: [RelationalExplorerNode]?
        var seen: Set<String> = []
        while !queue.isEmpty {
            let path = queue.removeFirst()
            guard let last = path.last, seen.insert(last.id).inserted else { continue }
            if last.id == node.id { return path }
            if fallback == nil, Self.standsForSame(last, node) { fallback = path }
            for child in connection.explorerChildren[last.id] ?? [] { queue.append(path + [child]) }
        }
        return fallback
    }

    /// Whether two nodes stand for the same thing though their IDs differ: the same kind in the same database, naming
    /// the same object (or with the same title).
    static func standsForSame(_ lhs: RelationalExplorerNode, _ rhs: RelationalExplorerNode) -> Bool {
        guard lhs.kind == rhs.kind, lhs.database == rhs.database else { return false }
        if lhs.kind == RelationalExplorerKinds.database { return lhs.database != nil }
        if let left = lhs.target, let right = rhs.target { return left == right }
        if let left = lhs.object, let right = rhs.object, lhs.kind == RelationalExplorerKinds.table || lhs.kind == RelationalExplorerKinds.view {
            return left == right
        }
        return false
    }

    /// Opens the rows along a path (each must be shown, or the path stops) and gives the last one's row.
    private func openPath(_ path: [RelationalExplorerNode], in connection: RelationalOpenConnection) -> RelationalExplorerItem? {
        guard let connectionItem = items[RelationalExplorerItem.connectionKey(connection.id)] else { return nil }
        var parent = connectionItem
        if !path.isEmpty, !outline.isItemExpanded(parent) {
            outline.expandItem(parent)
            expandedKeys.insert(parent.key)
        }
        for (index, node) in path.enumerated() {
            guard let item = childItems(of: parent).first(where: { $0.node?.id == node.id }) else { return nil }
            if index == path.count - 1 { return item }
            if !outline.isItemExpanded(item) {
                outline.expandItem(item)
                expandedKeys.insert(item.key)
            }
            parent = item
        }
        return nil
    }

    // MARK: Opening

    @objc private func doubleClicked(_ sender: Any?) {
        let row = outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row) as? RelationalExplorerItem else { return }
        open(item)
    }

    /// Return: the selected row opens, as double-clicking it does.
    func openSelected() {
        guard let item = outline.item(atRow: outline.selectedRow) as? RelationalExplorerItem else { return }
        open(item)
    }

    /// Opens a row: a table's or view's rows in a tab; a column, key, index or trigger in its table's structure; a
    /// routine, sequence or other object's definition; a search result where it is in the tree; Retry for a row that
    /// says something went wrong. Folders and databases open and close.
    func open(_ item: RelationalExplorerItem) {
        switch item.kind {
        case .message(_, _, _, let retry?):
            retry()
        case .result(let id, let node):
            guard let connection = workspace.connection(id) else { return }
            Task { await reveal(node, in: connection) }
        case .node(let id, let node):
            guard let connection = workspace.connection(id), connection.session != nil else { return }
            if let kind = windowController as? any RelationalExplorerKindSupport, kind.openExplorerNode(node, connection: connection) { return }
            if node.opensAsTable, let object = node.object {
                workspace.openTable(object, in: connection)
            } else if node.isExpandable {
                if outline.isItemExpanded(item) { outline.collapseItem(item) } else { outline.expandItem(item) }
            } else if let object = node.object, node.target?.objectRef != object {
                workspace.openStructure(object, in: connection)
            } else if let target = node.target {
                workspace.openDDL(target, kind: .create, in: connection)
            }
        case .connection:
            if outline.isItemExpanded(item) { outline.collapseItem(item) } else { outline.expandItem(item) }
        default:
            break
        }
    }

    // MARK: Refreshing

    /// Refresh on the explorer (⌘R there, Connection ▸ Refresh Connection): the selected connection reads its databases
    /// and its tree again (or connects again, after a failure); a node reads what's under it again (a column, its
    /// table's columns). With nothing selected, the window's only connection is refreshed.
    func refreshSelection() {
        let selections = workspace.treeSelections.isEmpty ? workspace.treeSelection.map { [$0] } ?? [] : workspace.treeSelections
        if selections.isEmpty, workspace.connections.count == 1, let connection = workspace.connections.first {
            refresh(connection)
            return
        }
        for selection in selections {
            guard let connection = workspace.connection(selection.connectionID) else { continue }
            if let node = selection.node { refresh(node, in: connection) } else { refresh(connection) }
        }
    }

    /// A connection reads everything again: its databases, and every part of its tree that's open.
    func refresh(_ connection: RelationalOpenConnection) {
        if case .failed = connection.state {
            connection.start()
            return
        }
        for key in Array(connection.explorerChildren.keys) { connection.forgetChildren(of: key) }
        Task {
            await connection.refreshDatabases()
            await connection.loadExplorerRoots()
        }
    }

    /// A node reads what's under it again; a node with nothing under it, its parent's children.
    func refresh(_ node: RelationalExplorerNode, in connection: RelationalOpenConnection) {
        if node.kind == RelationalExplorerKinds.database || node.kind == "databases" {
            Task { await connection.refreshDatabases() }
        }
        if node.isExpandable {
            forgetSubtree(of: node.id, in: connection)
        } else if let parent = path(to: node, in: connection)?.dropLast().last {
            forgetSubtree(of: parent.id, in: connection)
        } else {
            refresh(connection)
        }
    }

    /// Forgets what's been read under a node, all the way down, so the open rows read it again.
    func forgetSubtree(of nodeID: String, in connection: RelationalOpenConnection) {
        var ids: [String] = []
        var queue = [nodeID]
        var seen: Set<String> = []
        while !queue.isEmpty {
            let id = queue.removeFirst()
            guard seen.insert(id).inserted else { continue }
            ids.append(id)
            queue += (connection.explorerChildren[id] ?? []).map(\.id)
        }
        for id in ids { connection.forgetChildren(of: id) }
    }

    /// Another area changed a connection's catalog (DDL it ran: a structure change, a console's CREATE): the database's
    /// open parts of the tree are read again (the database the server takes the name for, by `RelationalDatabaseNames`),
    /// or with no database the whole connection's, and its databases.
    func noteCatalogChange(on connection: RelationalOpenConnection, database: String?) {
        guard let database else {
            refresh(connection)
            return
        }
        let isNamed = { (name: String) in RelationalDatabaseNames.areSame(name, database, kind: connection.kind, dialect: connection.dialect) }
        for node in loadedNodes(in: connection) where node.kind == RelationalExplorerKinds.database && node.database.map(isNamed) == true {
            forgetSubtree(of: node.id, in: connection)
        }
    }

    /// A connection's databases changed (one made, dropped or renamed): its database list and the folders listing them
    /// are read again.
    func noteDatabasesChanged(on connection: RelationalOpenConnection) {
        Task { await connection.refreshDatabases() }
        let parents = Set(loadedNodes(in: connection).compactMap { node -> String? in
            guard node.kind == RelationalExplorerKinds.database else { return nil }
            return path(to: node, in: connection)?.dropLast().last?.id
        })
        for id in parents { connection.forgetChildren(of: id) }
        if parents.isEmpty { Task { await connection.loadExplorerRoots() } }
    }

    /// Every node of a connection's tree that's been read.
    func loadedNodes(in connection: RelationalOpenConnection) -> [RelationalExplorerNode] {
        (connection.explorerRoots ?? []) + connection.explorerChildren.values.flatMap { $0 }
    }

    /// Checks each connection's open databases for changes made elsewhere, when the kind's dialect can tell
    /// (`RelationalExplorerPlanning.explorerStamps`), at most every 20 seconds (`force` checks now); a database that
    /// changed since the last check reads its open parts again.
    func checkForChanges(force: Bool = false) async {
        let now = ContinuousClock.now
        for connection in workspace.connections {
            guard let session = connection.session, let planner = session.dialect as? any RelationalExplorerPlanning else { continue }
            if !force, let last = lastStampCheck[connection.id], last.duration(to: now) < .seconds(20) { continue }
            // Told apart by their names as written: of two whose names differ only in how an accent is written, each is checked.
            let databases = loadedNodes(in: connection).filter { $0.kind == RelationalExplorerKinds.database && connection.explorerChildren[$0.id] != nil }
                .compactMap(\.database).uniqueByScalars()
            guard !databases.isEmpty else { continue }
            lastStampCheck[connection.id] = now
            guard let found = try? await planner.explorerStamps(of: databases.sorted(), session: session) else { continue }
            for database in stamps[connection.id, default: RelationalCatalogStamps()].take(found) {
                noteCatalogChange(on: connection, database: database)
            }
        }
    }

    // MARK: Revealing

    /// Shows a node in the tree, wherever it is: the search is cleared, the nodes above it are read and opened (those
    /// whose IDs start its path first, then the folders of its database), and it's selected. False when it can't be
    /// found within a few dozen reads.
    @discardableResult
    func reveal(_ node: RelationalExplorerNode, in connection: RelationalOpenConnection) async -> Bool {
        if search.isActive { clearSearch() }
        if connection.explorerRoots == nil { await connection.loadExplorerRoots() }
        var reads = 0
        while reads < 40 {
            if let path = path(to: node, in: connection) {
                reload()
                guard let item = openPath(path, in: connection) else { return false }
                if let selection = item.selection { select([selection]) }
                let row = outline.row(forItem: item)
                if row >= 0 { outline.scrollRowToVisible(row) }
                view.window?.makeFirstResponder(outline)
                return true
            }
            guard let next = nextToRead(toward: node, in: connection) else { return false }
            await connection.loadChildren(of: next)
            if connection.explorerChildren[next.id] == nil { return false }
            reads += 1
        }
        return false
    }

    /// The node to read next while looking for one: a read node's unread child whose ID begins the wanted one's path,
    /// else a folder (or database) in the wanted node's database, or a folder holding databases.
    private func nextToRead(toward node: RelationalExplorerNode, in connection: RelationalOpenConnection) -> RelationalExplorerNode? {
        let unread = loadedNodes(in: connection).filter { $0.isExpandable && connection.explorerChildren[$0.id] == nil && connection.explorerErrors[$0.id] == nil }
        if let prefix = unread.filter({ node.id.hasPrefix($0.id + "/") }).max(by: { $0.id.count < $1.id.count }) { return prefix }
        if let database = node.database {
            if let own = unread.first(where: { $0.kind == RelationalExplorerKinds.database && $0.database == database }) { return own }
            if let folder = unread.first(where: { $0.isFolder && $0.database == database && !$0.isDimmed }) { return folder }
            return unread.first { $0.isFolder && $0.database == nil && $0.kind == "databases" }
                ?? unread.first { $0.isFolder && $0.database == nil && $0.title.localizedCaseInsensitiveContains("database") }
        }
        return unread.first { $0.isFolder && $0.database == nil }
    }

    /// Selects nodes (or connections) in the tree and the workspace.
    func select(_ selections: [RelationalTreeSelection]) {
        workspace.treeSelections = selections.count > 1 ? selections : []
        workspace.treeSelection = selections.last
        isReloading = true
        restoreSelection()
        isReloading = false
    }

    // MARK: What the self-test and debug runs look at

    /// The row with a key.
    func row(_ key: String) -> RelationalExplorerItem? { items[key] }

    /// The row showing a connection's node, when it's shown.
    func item(for nodeID: String, in id: ConnectionProfile.ID) -> RelationalExplorerItem? {
        guard let item = items[RelationalExplorerItem.nodeKey(id, nodeID)], outline.row(forItem: item) >= 0 else { return nil }
        return item
    }

    /// Whether a row is open.
    func isExpanded(_ item: RelationalExplorerItem) -> Bool { outline.isItemExpanded(item) }

    /// Opens a row, as clicking its triangle does.
    func expand(_ item: RelationalExplorerItem) {
        outline.expandItem(item)
    }

    /// The row's view as it's drawn now.
    func cell(for item: RelationalExplorerItem) -> RelationalExplorerCellView? {
        let row = outline.row(forItem: item)
        guard row >= 0 else { return nil }
        return outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? RelationalExplorerCellView
    }
}

/// The explorer's outline: Return opens the selected row (as double-clicking does), and ⌘F goes to the search field.
final class RelationalExplorerOutlineView: NSOutlineView {
    var onReturn: (() -> Void)?
    var onFind: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76, selectedRow >= 0, let onReturn {
            onReturn()
            return
        }
        super.keyDown(with: event)
    }

    /// Edit ▸ Find ▸ Find… (⌘F) with the explorer focused searches the explorer.
    @objc override func performTextFinderAction(_ sender: Any?) {
        if let item = sender as? NSMenuItem, item.tag != NSTextFinder.Action.showFindInterface.rawValue { return }
        onFind?()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(performTextFinderAction(_:)) { return item.tag == NSTextFinder.Action.showFindInterface.rawValue }
        return super.validateUserInterfaceItem(item)
    }
}

/// The explorer's filters, one per connection, kept between launches.
enum RelationalExplorerFilters {
    private static func key(_ id: ConnectionProfile.ID) -> String { "RelationalExplorerFilter." + id.rawValue.uuidString }

    static func text(for id: ConnectionProfile.ID) -> String {
        UserDefaults.standard.string(forKey: key(id)) ?? ""
    }

    static func set(_ text: String, for id: ConnectionProfile.ID) {
        if text.isEmpty { UserDefaults.standard.removeObject(forKey: key(id)) } else { UserDefaults.standard.set(text, forKey: key(id)) }
    }
}
