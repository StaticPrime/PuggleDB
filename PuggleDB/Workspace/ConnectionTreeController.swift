import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// One row of the connection tree. Rows are kept by key between reloads, so the outline keeps what's expanded and
/// selected.
final class TreeItem: NSObject {
    enum Kind {
        case connection(ConnectionProfile.ID)
        case database(ConnectionProfile.ID, String)
        /// A folder of a database's system collections or GridFS buckets.
        case folder(ConnectionProfile.ID, String, Folder)
        case collection(ConnectionProfile.ID, CollectionNamespace, CollectionInfo)
        /// A collection's Indexes folder, and its indexes.
        case indexFolder(ConnectionProfile.ID, CollectionNamespace)
        case index(ConnectionProfile.ID, CollectionNamespace, IndexInfo)
        case bucket(ConnectionProfile.ID, String, String)
        /// A row that says something: loading, an error with Retry, or that a database is empty.
        case message(String, isError: Bool, retry: (() -> Void)?)
    }

    enum Folder: String {
        case system = "System"
        case gridFS = "GridFS Buckets"
    }

    let key: String
    var kind: Kind

    init(key: String, kind: Kind) {
        self.key = key
        self.kind = kind
    }

    var selection: TreeSelection? {
        switch kind {
        case .connection(let id): .connection(id)
        case .database(let id, let name), .folder(let id, let name, _): .database(id, name)
        case .bucket(let id, let database, let bucket): .bucket(id, database, bucket)
        case .collection(let id, let namespace, _), .indexFolder(let id, let namespace), .index(let id, let namespace, _): .collection(id, namespace)
        case .message: nil
        }
    }
}

/// The sidebar: every connected server, its databases, and each database's collections, views, system collections
/// and GridFS buckets. Databases list their collections when they're first opened. Double-clicking a collection
/// opens it in a new tab; each row's context menu has what can be done to it. Several rows can be selected
/// (Shift-click, ⌘-click): their menu exports, copies, refreshes, clears and drops them together.
final class ConnectionTreeController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate, NSMenuItemValidation {
    private let app: AppModel
    /// The window's connections and tabs.
    private let workspace: WorkspaceModel
    private let outline = TreeOutlineView()
    private var items: [String: TreeItem] = [:]
    private var childRows: [String: [TreeItem]] = [:]
    private var roots: [TreeItem] = []
    private var isReloading = false
    /// "Not connected", shown in place of the tree when nothing is connected.
    private var emptyView: NSView?
    /// Opens the Connection Manager (set by the main window).
    var onConnect: (() -> Void)?
    /// The main window, for the sheets that dragging onto the tree opens (Paste Collections, Import).
    weak var windowController: MainWindowController?

    init(app: AppModel, workspace: WorkspaceModel) {
        self.app = app
        self.workspace = workspace
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        outline.headerView = nil
        outline.style = .sourceList
        outline.rowSizeStyle = .default
        outline.floatsGroupRows = false
        outline.indentationPerLevel = 14
        outline.autosaveExpandedItems = false
        outline.allowsMultipleSelection = true
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Name"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(doubleClicked(_:))
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        outline.setAccessibilityLabel("Connections")
        outline.registerForDraggedTypes([CollectionClipboard.type, .fileURL])
        outline.setDraggingSourceOperationMask(.copy, forLocal: true)
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        scroll.documentView = outline

        let empty = NSHostingView(rootView: SidebarEmptyView(app: app) { [weak self] in self?.onConnect?() })
        emptyView = empty
        empty.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(scroll)
        container.addSubview(empty)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            empty.topAnchor.constraint(equalTo: container.topAnchor),
            empty.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            empty.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            empty.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
        view = container
        followWorkspace()
    }

    // MARK: Following the workspace

    private func followWorkspace() {
        withObservationTracking {
            _ = workspace.treeRevision
            _ = workspace.treeSelection
            _ = workspace.treeSelections
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                self?.reload()
                self?.followWorkspace()
            }
        }
        reload()
    }

    /// Rebuilds the rows from the workspace, keeping the same objects for rows that are still there.
    private func reload() {
        isReloading = true
        defer { isReloading = false }
        var newItems: [String: TreeItem] = [:]
        var newChildren: [String: [TreeItem]] = [:]
        func make(_ key: String, _ kind: TreeItem.Kind) -> TreeItem {
            let item = items[key] ?? TreeItem(key: key, kind: kind)
            item.kind = kind
            newItems[key] = item
            return item
        }
        var newRoots: [TreeItem] = []
        for connection in workspace.connections {
            let id = connection.id
            let connectionKey = "c/\(id)"
            newRoots.append(make(connectionKey, .connection(id)))
            var rows: [TreeItem] = []
            switch connection.state {
            case .connecting:
                rows.append(make(connectionKey + "/connecting", .message("Connecting…", isError: false, retry: nil)))
            case .failed(let message):
                rows.append(make(connectionKey + "/failed", .message(message, isError: true, retry: { [weak connection] in connection?.start() })))
            case .connected:
                if let error = connection.databaseError {
                    rows.append(make(connectionKey + "/error", .message(error, isError: true, retry: { [weak connection] in
                        Task { await connection?.loadDatabases() }
                    })))
                } else if let databases = connection.databases {
                    for database in databases {
                        let databaseKey = connectionKey + "/d/" + database.name
                        rows.append(make(databaseKey, .database(id, database.name)))
                        newChildren[databaseKey] = databaseRows(database, connectionID: id, key: databaseKey, make: make,
                                                                children: &newChildren)
                    }
                    if databases.isEmpty {
                        rows.append(make(connectionKey + "/none", .message("No databases", isError: false, retry: nil)))
                    }
                } else {
                    rows.append(make(connectionKey + "/loading", .message("Loading databases…", isError: false, retry: nil)))
                }
            }
            newChildren[connectionKey] = rows
        }
        let expandedBefore = Set(items.keys.filter { key in items[key].map(outline.isItemExpanded) ?? false })
        let selectedKey = (outline.item(atRow: outline.selectedRow) as? TreeItem)?.key
        let selectedKeys = outline.selectedRowIndexes.compactMap { (outline.item(atRow: $0) as? TreeItem)?.key }
        let isNewConnection = newRoots.filter { items[$0.key] == nil }
        items = newItems
        childRows = newChildren
        roots = newRoots
        emptyView?.isHidden = !newRoots.isEmpty
        outline.reloadData()
        for key in expandedBefore.sorted(by: { $0.count < $1.count }) {
            if let item = items[key] { outline.expandItem(item) }
        }
        // A connection that just appeared opens to show its databases.
        for item in isNewConnection { outline.expandItem(item) }
        if workspace.treeSelections.count > 1 {
            restoreSeveral(keeping: selectedKeys)
            return
        }
        // Keep the selection on the same row (an index row stands for its collection), or follow the workspace's selection.
        if let selectedKey, let item = items[selectedKey], item.selection == workspace.treeSelection {
            revealAndSelect(item)
        } else if let wanted = workspace.treeSelection, let key = key(for: wanted), let item = items[key] {
            revealAndSelect(item)
        } else if let selectedKey, let item = items[selectedKey] {
            revealAndSelect(item)
        }
    }

    private func databaseRows(_ database: DatabaseNode, connectionID id: ConnectionProfile.ID, key: String,
                              make: (String, TreeItem.Kind) -> TreeItem, children: inout [String: [TreeItem]]) -> [TreeItem] {
        if let error = database.error {
            return [make(key + "/error", .message(error, isError: true, retry: { [weak database] in
                Task { await database?.loadCollections() }
            }))]
        }
        guard database.collections != nil else {
            return [make(key + "/loading", .message(database.isLoading ? "Loading collections…" : "", isError: false, retry: nil))]
        }
        var rows: [TreeItem] = database.userCollections.map { info in
            let namespace = CollectionNamespace(database: database.name, collection: info.name)
            let collectionKey = key + "/n/" + info.name
            if info.kind != .view {
                let folderKey = collectionKey + "/indexes"
                children[collectionKey] = [make(folderKey, .indexFolder(id, namespace))]
                if let error = database.indexErrors[info.name] {
                    children[folderKey] = [make(folderKey + "/error", .message(error, isError: true, retry: { [weak database] in
                        Task { await database?.loadIndexes(info.name) }
                    }))]
                } else if let indexes = database.indexes[info.name] {
                    children[folderKey] = indexes.map { make(folderKey + "/" + $0.name, .index(id, namespace, $0)) }
                } else {
                    children[folderKey] = [make(folderKey + "/loading", .message("Loading indexes…", isError: false, retry: nil))]
                }
            }
            return make(collectionKey, .collection(id, namespace, info))
        }
        let buckets = database.gridFSBuckets
        if !buckets.isEmpty {
            let folderKey = key + "/gridfs"
            rows.append(make(folderKey, .folder(id, database.name, .gridFS)))
            children[folderKey] = buckets.map { make(folderKey + "/" + $0, .bucket(id, database.name, $0)) }
        }
        let system = database.systemCollections
        if !system.isEmpty {
            let folderKey = key + "/system"
            rows.append(make(folderKey, .folder(id, database.name, .system)))
            children[folderKey] = system.map { info in
                make(folderKey + "/" + info.name, .collection(id, CollectionNamespace(database: database.name, collection: info.name), info))
            }
        }
        if rows.isEmpty {
            rows.append(make(key + "/empty", .message("No collections", isError: false, retry: nil)))
        }
        return rows
    }

    private func key(for selection: TreeSelection) -> String? {
        switch selection {
        case .connection(let id): "c/\(id)"
        case .database(let id, let name): "c/\(id)/d/\(name)"
        case .collection(let id, let namespace):
            items["c/\(id)/d/\(namespace.database)/n/\(namespace.collection)"] != nil
                ? "c/\(id)/d/\(namespace.database)/n/\(namespace.collection)"
                : "c/\(id)/d/\(namespace.database)/system/\(namespace.collection)"
        case .bucket(let id, let database, let bucket): "c/\(id)/d/\(database)/gridfs/\(bucket)"
        }
    }

    private func revealAndSelect(_ item: TreeItem) {
        expandAncestors(of: item)
        let row = outline.row(forItem: item)
        if row >= 0, outline.selectedRow != row || outline.numberOfSelectedRows > 1 {
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
    }

    /// Opens each row above a row, from the top: the outline only knows a row's parent once the parent is open. A row's
    /// key starts with its ancestors' keys ("c/…/d/shop/n/orders" is in "c/…/d/shop", in "c/…").
    private func expandAncestors(of item: TreeItem) {
        var prefix = ""
        for part in item.key.split(separator: "/", omittingEmptySubsequences: false).dropLast() {
            prefix = prefix.isEmpty ? String(part) : prefix + "/" + part
            if let ancestor = items[prefix], ancestor !== item, !outline.isItemExpanded(ancestor) { outline.expandItem(ancestor) }
        }
    }

    /// Selects again the several rows the workspace has selected: the rows selected before that still stand for one of
    /// them (an index row stands for its collection), and the rows its other selections name. Rows that aren't there
    /// any more are left out; the workspace keeps its selections.
    private func restoreSeveral(keeping selectedKeys: [String]) {
        let wanted = workspace.treeSelections
        var chosen: [TreeItem] = []
        var found: [TreeSelection] = []
        for key in selectedKeys {
            guard let item = items[key], let selection = item.selection, wanted.contains(selection) else { continue }
            chosen.append(item)
            found.append(selection)
        }
        for selection in wanted where !found.contains(selection) {
            if let key = key(for: selection), let item = items[key] { chosen.append(item) }
        }
        // Open every row's parents first: opening one moves the rows below it.
        for item in chosen { expandAncestors(of: item) }
        let rows = IndexSet(chosen.map { outline.row(forItem: $0) }.filter { $0 >= 0 })
        if outline.selectedRowIndexes != rows { outline.selectRowIndexes(rows, byExtendingSelection: false) }
    }

    /// Selects rows in the tree and the workspace, as Shift- and ⌘-clicking them does (for the self-test).
    func select(_ selections: [TreeSelection]) {
        workspace.treeSelections = selections.count > 1 ? selections : []
        workspace.treeSelection = selections.last
        reload()
    }

    /// The rows selected in the tree now, top to bottom.
    var selectedItems: [TreeItem] {
        outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? TreeItem }
    }

    // MARK: Data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let item = item as? TreeItem else { return roots.count }
        return childRows[item.key]?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let item = item as? TreeItem else { return roots[index] }
        return childRows[item.key]?[index] ?? roots[0]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let item = item as? TreeItem else { return false }
        switch item.kind {
        case .connection, .database, .folder, .indexFolder: return true
        case .collection(_, _, let info): return info.kind != .view && !(childRows[item.key] ?? []).isEmpty
        case .bucket, .message, .index: return false
        }
    }

    // MARK: Dragging

    /// Collections and buckets drag out as copied collections (and as their names, for other apps).
    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        guard let item = item as? TreeItem else { return nil }
        switch item.kind {
        case .collection(let id, let namespace, _):
            guard let connection = workspace.connection(id), !namespace.collection.hasPrefix("system.") else { return nil }
            return CollectionClipboard(connection: connection, namespaces: [namespace]).pasteboardItem
        case .bucket(let id, let database, let bucket):
            guard let connection = workspace.connection(id) else { return nil }
            return CollectionClipboard(connection: connection, namespaces: [".files", ".chunks"].map {
                CollectionNamespace(database: database, collection: bucket + $0)
            }).pasteboardItem
        case .database(let id, let name):
            // A database drags as all its collections, once they're listed.
            guard let connection = workspace.connection(id), let collections = connection.database(name)?.collections else { return nil }
            let namespaces = collections.filter { !$0.isSystem }.map { CollectionNamespace(database: name, collection: $0.name) }
            return namespaces.isEmpty ? nil : CollectionClipboard(connection: connection, namespaces: namespaces, database: name).pasteboardItem
        default:
            return nil
        }
    }

    /// Collections drop on a database (or a connection, or a collection's database) to be pasted there; files from the
    /// Finder drop on a collection, database or connection to be imported there.
    func outlineView(_ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem item: Any?,
                     proposedChildIndex index: Int) -> NSDragOperation {
        guard let target = dropTarget(for: item as? TreeItem, info: info) else { return [] }
        outlineView.setDropItem(target, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return .copy
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let target = dropTarget(for: item as? TreeItem, info: info), let windowController,
              let place = dropPlace(target), let connection = workspace.connection(place.connectionID) else { return false }
        let pasteboard = info.draggingPasteboard
        if let clipboard = CollectionClipboard.read(from: pasteboard) {
            windowController.paste(clipboard, into: connection, database: place.database)
            return true
        }
        let urls = ImportFilePicking.urls(in: pasteboard)
        guard !urls.isEmpty else { return false }
        windowController.importFiles(urls, connection: connection, database: place.database, collection: place.collection)
        return true
    }

    /// The row a drop lands on: a database or connection for collections (a collection's database), and a
    /// collection, database or connection for files. Nil when nothing can be dropped there.
    private func dropTarget(for item: TreeItem?, info: any NSDraggingInfo) -> TreeItem? {
        guard let item else { return nil }
        let pasteboard = info.draggingPasteboard
        let isCollections = pasteboard.availableType(from: [CollectionClipboard.type]) != nil
        let isFiles = !isCollections && pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        guard isCollections || isFiles else { return nil }
        let target: TreeItem
        switch item.kind {
        case .connection, .database:
            target = item
        case .collection:
            target = isFiles ? item : (outline.parent(forItem: item) as? TreeItem).flatMap(databaseRow) ?? item
        case .folder, .bucket:
            guard let database = (outline.parent(forItem: item) as? TreeItem).flatMap(databaseRow) else { return nil }
            target = database
        case .message, .indexFolder, .index:
            return nil
        }
        guard let place = dropPlace(target), let connection = workspace.connection(place.connectionID),
              connection.session != nil, !connection.isReadOnly else { return nil }
        return target
    }

    /// The database row an item is in (itself, or its folder's).
    private func databaseRow(_ item: TreeItem) -> TreeItem? {
        switch item.kind {
        case .database: item
        case .folder: (outline.parent(forItem: item) as? TreeItem).flatMap(databaseRow)
        default: nil
        }
    }

    private func dropPlace(_ item: TreeItem) -> (connectionID: ConnectionProfile.ID, database: String?, collection: String?)? {
        switch item.kind {
        case .connection(let id): (id, nil, nil)
        case .database(let id, let name): (id, name, nil)
        case .collection(let id, let namespace, _): (id, namespace.database, namespace.collection)
        default: nil
        }
    }

    // MARK: Copy and paste

    /// ⌘C in the tree copies the selected collection, bucket or database's collections.
    @objc func copy(_ sender: Any?) {
        windowController?.copyCollections(sender)
    }

    /// ⌘V pastes copied collections into the selected database (or connection).
    @objc func paste(_ sender: Any?) {
        windowController?.pasteCollections(sender)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(copy(_:)):
            return windowController?.validateMenuItem(NSMenuItem(title: "", action: #selector(MainWindowController.copyCollections(_:)), keyEquivalent: "")) ?? false
        case #selector(paste(_:)):
            return windowController?.validateMenuItem(NSMenuItem(title: "", action: #selector(MainWindowController.pasteCollections(_:)), keyEquivalent: "")) ?? false
        default:
            return true
        }
    }

    // MARK: Delegate

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? TreeItem else { return nil }
        let cell = outlineView.makeView(withIdentifier: TreeCellView.identifier, owner: self) as? TreeCellView ?? TreeCellView()
        cell.configure(item, workspace: workspace)
        return cell
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        guard let item = item as? TreeItem, case .message = item.kind else { return true }
        return false
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isReloading else { return }
        // Every row selected, each selection once (a collection and its index rows are one), and the row clicked last.
        var selections: [TreeSelection] = []
        for item in selectedItems {
            if let selection = item.selection, !selections.contains(selection) { selections.append(selection) }
        }
        let primary = (outline.item(atRow: outline.selectedRow) as? TreeItem)?.selection ?? selections.last
        let several = selections.count > 1 ? selections : []
        if workspace.treeSelections != several { workspace.treeSelections = several }
        if workspace.treeSelection != primary { workspace.treeSelection = primary }
    }

    func outlineViewItemWillExpand(_ notification: Notification) {
        guard !isReloading, let item = notification.userInfo?["NSObject"] as? TreeItem else { return }
        switch item.kind {
        case .database(let id, let name):
            guard let database = workspace.connection(id)?.database(name), database.collections == nil, !database.isLoading else { return }
            Task { await database.loadCollections() }
        case .indexFolder(let id, let namespace), .collection(let id, let namespace, _):
            // Opening a collection lists its indexes, so its Indexes folder shows how many.
            guard let database = workspace.connection(id)?.database(namespace.database), database.indexes[namespace.collection] == nil else { return }
            Task { await database.loadIndexes(namespace.collection) }
        default:
            break
        }
    }

    @objc private func doubleClicked(_ sender: Any?) {
        let row = outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row) as? TreeItem else { return }
        switch item.kind {
        case .collection(let id, let namespace, _):
            guard let connection = workspace.connection(id) else { return }
            workspace.openCollection(namespace, in: connection)
        case .bucket(let id, let database, let bucket):
            guard let connection = workspace.connection(id) else { return }
            workspace.openGridFS(bucket, database: database, in: connection)
        case .indexFolder(let id, let namespace), .index(let id, let namespace, _):
            guard let connection = workspace.connection(id) else { return }
            let manager = workspace.openIndexes(namespace, in: connection)
            if case .index(_, _, let index) = item.kind { manager?.select(index.name) }
        case .message(_, _, let retry?):
            retry()
        default:
            if outline.isItemExpanded(item) { outline.collapseItem(item) } else { outline.expandItem(item) }
        }
    }

    /// Opens a collection's row and its Indexes folder, listing its indexes.
    func revealIndexes(of namespace: CollectionNamespace, in id: ConnectionProfile.ID) {
        let collectionKey = "c/\(id)/d/\(namespace.database)/n/\(namespace.collection)"
        guard let collection = items[collectionKey] else { return }
        revealAndSelect(collection)
        outline.expandItem(collection)
        if let folder = items[collectionKey + "/indexes"] { outline.expandItem(folder) }
    }

    /// Refresh: the selected connection lists its databases again, a database its collections; with several rows
    /// selected, each of them.
    func refreshSelection() {
        refresh(selectedItems)
    }

    /// Refreshes rows: each connection, database and Indexes folder they're in once, however many of its rows there are.
    private func refresh(_ rows: [TreeItem]) {
        var done: Set<String> = []
        for item in rows {
            guard done.insert(Self.refreshTarget(item)).inserted else { continue }
            refresh(item)
        }
    }

    /// What refreshing a row reads again: its connection's databases, its database's collections, its collection's
    /// indexes.
    private static func refreshTarget(_ item: TreeItem) -> String {
        switch item.kind {
        case .connection(let id): "c \(id)"
        case .database(let id, let name), .folder(let id, let name, _), .bucket(let id, let name, _): "d \(id) \(name)"
        case .collection(let id, let namespace, _): "d \(id) \(namespace.database)"
        case .indexFolder(let id, let namespace), .index(let id, let namespace, _): "i \(id) \(namespace.database)\u{0} \(namespace.collection)"
        case .message: item.key
        }
    }

    private func refresh(_ item: TreeItem) {
        switch item.kind {
        case .connection(let id):
            guard let connection = workspace.connection(id) else { return }
            if case .failed = connection.state { connection.start() } else { Task { await connection.loadDatabases() } }
        case .database(let id, let name), .folder(let id, let name, _), .bucket(let id, let name, _):
            guard let database = workspace.connection(id)?.database(name) else { return }
            Task { await database.loadCollections() }
        case .collection(let id, let namespace, _):
            guard let database = workspace.connection(id)?.database(namespace.database) else { return }
            Task { await database.loadCollections() }
        case .indexFolder(let id, let namespace), .index(let id, let namespace, _):
            guard let database = workspace.connection(id)?.database(namespace.database) else { return }
            Task { await database.loadIndexes(namespace.collection) }
        case .message(_, _, let retry):
            retry?()
        }
    }

    // MARK: Context menus

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row) as? TreeItem else { return }
        // The menu acts on the row clicked: select it, so the main window's commands act on it too. A row that's one of
        // several selected keeps them selected, and the menu acts on them all.
        if !outline.selectedRowIndexes.contains(row) {
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        let rows = selectedItems
        if rows.count > 1, rows.contains(item) {
            buildSeveral(menu, rows: rows)
            return
        }
        build(menu, for: item)
    }

    /// The menu for several rows selected together. Collections, views and GridFS buckets of one connection are
    /// exported, copied, cleared and dropped together (the main window's commands, which act on every row selected);
    /// any rows refresh, and have their names copied.
    func buildSeveral(_ menu: NSMenu, rows: [TreeItem]) {
        typealias W = MainWindowController
        // The window's commands go to this window's controller, even when another window is key (a right-click doesn't
        // make a window key).
        let window = windowController
        func add(_ title: String, _ action: Selector, symbol: String) {
            let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
            menuItem.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            menuItem.target = window
            menu.addItem(menuItem)
        }
        func local(_ title: String, _ action: Selector, symbol: String? = nil, _ object: Any) {
            let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
            if let symbol { menuItem.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            menuItem.target = self
            menuItem.representedObject = object
            menu.addItem(menuItem)
        }
        let collections = rows.compactMap { item -> TreeItem.Kind? in
            switch item.kind {
            case .collection, .bucket: item.kind
            default: nil
            }
        }
        let connections = Set(rows.compactMap { $0.selection?.connectionID })
        if collections.count == rows.count, connections.count == 1 {
            let what = Self.severalName(collections)
            add("Export \(what)…", #selector(W.exportTreeSelection(_:)), symbol: "square.and.arrow.up")
            add("Copy \(what)", #selector(W.copyCollections(_:)), symbol: "doc.on.doc")
            menu.addItem(.separator())
            local("Refresh", #selector(refreshRowsClicked(_:)), symbol: "arrow.clockwise", rows)
            local("Copy Names", #selector(copyText(_:)), rows.compactMap(Self.name).joined(separator: "\n"))
            local("Copy Namespaces", #selector(copyText(_:)), rows.compactMap(Self.namespaceText).joined(separator: "\n"))
            menu.addItem(.separator())
            let clearable = collections.allSatisfy { if case .collection(_, _, let info) = $0 { info.kind != .view } else { false } }
            if clearable { add("Clear \(what)…", #selector(W.clearCollection(_:)), symbol: "eraser") }
            add("Drop \(what)…", #selector(W.dropCollection(_:)), symbol: "trash")
        } else {
            local("Refresh", #selector(refreshRowsClicked(_:)), symbol: "arrow.clockwise", rows)
            let names = rows.compactMap(Self.name)
            if !names.isEmpty { local("Copy Names", #selector(copyText(_:)), names.joined(separator: "\n")) }
        }
    }

    /// "3 Collections", "2 Buckets", "4 Items" for collections and buckets together.
    static func severalName(_ kinds: [TreeItem.Kind]) -> String {
        let buckets = kinds.filter { if case .bucket = $0 { true } else { false } }.count
        if buckets == 0 { return "\(kinds.count) Collections" }
        return buckets == kinds.count ? "\(kinds.count) Buckets" : "\(kinds.count) Items"
    }

    /// A row's name, as Copy Names copies it.
    private static func name(_ item: TreeItem) -> String? {
        switch item.kind {
        case .connection: nil
        case .database(_, let name): name
        case .folder(_, _, let folder): folder.rawValue
        case .collection(_, _, let info): info.name
        case .indexFolder: nil
        case .index(_, _, let index): index.name
        case .bucket(_, _, let bucket): bucket
        case .message: nil
        }
    }

    /// A collection's or bucket's namespace, as Copy Namespaces copies it.
    private static func namespaceText(_ item: TreeItem) -> String? {
        switch item.kind {
        case .collection(_, let namespace, _): namespace.description
        case .bucket(_, let database, let bucket): database + "." + bucket
        default: nil
        }
    }

    /// Fills `menu` with one row's items.
    private func build(_ menu: NSMenu, for item: TreeItem) {
        typealias W = MainWindowController
        func add(_ title: String, _ action: Selector, symbol: String? = nil) {
            let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
            if let symbol { menuItem.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            menu.addItem(menuItem)
        }
        func addRefresh() {
            let refreshItem = NSMenuItem(title: "Refresh", action: #selector(refreshClicked(_:)), keyEquivalent: "")
            refreshItem.target = self
            refreshItem.representedObject = item
            refreshItem.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
            menu.addItem(refreshItem)
        }
        func addCopy(_ title: String, _ text: String) {
            let copyItem = NSMenuItem(title: title, action: #selector(copyText(_:)), keyEquivalent: "")
            copyItem.target = self
            copyItem.representedObject = text
            menu.addItem(copyItem)
        }
        let hasCopiedCollections = CollectionClipboard.read() != nil
        switch item.kind {
        case .connection(let id):
            addRefresh()
            add("Open Shell", #selector(W.openShell(_:)), symbol: "terminal")
            add("Add Database…", #selector(W.addDatabase(_:)), symbol: "cylinder")
            menu.addItem(.separator())
            add("Import…", #selector(W.importDocuments(_:)), symbol: "square.and.arrow.down")
            if hasCopiedCollections { add("Paste Collections…", #selector(W.pasteCollections(_:)), symbol: "doc.on.clipboard") }
            menu.addItem(.separator())
            add("Server Status", #selector(W.showServerStatus(_:)), symbol: "gauge.with.dots.needle.33percent")
            add("Current Operations", #selector(W.showCurrentOperations(_:)), symbol: "list.bullet.rectangle")
            menu.addItem(.separator())
            add("Edit Connection…", #selector(W.editSelectedConnection(_:)), symbol: "pencil")
            if let connection = workspace.connection(id) {
                addCopy("Copy Connection String", ConnectionString.format(connection.profile))
            }
            menu.addItem(.separator())
            add("Disconnect", #selector(W.disconnectSelected(_:)), symbol: "eject")
        case .database(_, let name), .folder(_, let name, _):
            addRefresh()
            add("Open Shell", #selector(W.openShell(_:)), symbol: "terminal")
            add("Open SQL", #selector(W.openSQL(_:)), symbol: "text.word.spacing")
            add("Add Collection…", #selector(W.addCollection(_:)), symbol: "plus.rectangle")
            add("Add View…", #selector(W.addView(_:)), symbol: "eye")
            add("Add GridFS Bucket…", #selector(W.addGridFSBucket(_:)), symbol: "doc.on.doc")
            menu.addItem(.separator())
            add("Import…", #selector(W.importDocuments(_:)), symbol: "square.and.arrow.down")
            add("Export Collections…", #selector(W.exportDocuments(_:)), symbol: "square.and.arrow.up")
            add("Copy Database", #selector(W.copyCollections(_:)), symbol: "doc.on.doc")
            if hasCopiedCollections { add("Paste Collections…", #selector(W.pasteCollections(_:)), symbol: "doc.on.clipboard") }
            menu.addItem(.separator())
            add("Manage Users", #selector(W.manageUsers(_:)), symbol: "person.2")
            add("Manage Roles", #selector(W.manageRoles(_:)), symbol: "person.badge.key")
            menu.addItem(.separator())
            add("Database Statistics", #selector(W.showDatabaseStatistics(_:)), symbol: "chart.bar")
            add("Query Profiler", #selector(W.showQueryProfiler(_:)), symbol: "stopwatch")
            add("Current Operations", #selector(W.showCurrentOperations(_:)), symbol: "list.bullet.rectangle")
            menu.addItem(.separator())
            addCopy("Copy Database Name", name)
            menu.addItem(.separator())
            add("Drop Database…", #selector(W.dropDatabase(_:)), symbol: "trash")
        case .collection(_, let namespace, let info):
            add("Open in New Tab", #selector(W.openSelectedCollection(_:)), symbol: "macwindow.badge.plus")
            add("Open Aggregation Editor", #selector(W.openAggregationEditor(_:)), symbol: "square.stack.3d.up")
            add("Open Shell", #selector(W.openShell(_:)), symbol: "terminal")
            add("Open SQL", #selector(W.openSQL(_:)), symbol: "text.word.spacing")
            add("Insert Document…", #selector(W.insertDocumentIntoSelectedCollection(_:)), symbol: "plus.rectangle.on.rectangle")
            menu.addItem(.separator())
            if info.kind != .view { add("Import…", #selector(W.importDocuments(_:)), symbol: "square.and.arrow.down") }
            add("Export Collection…", #selector(W.exportDocuments(_:)), symbol: "square.and.arrow.up")
            add("Copy Collection", #selector(W.copyCollections(_:)), symbol: "doc.on.doc")
            if info.kind != .view { add("Duplicate Collection…", #selector(W.duplicateCollection(_:)), symbol: "plus.square.on.square") }
            menu.addItem(.separator())
            if info.kind != .view {
                add("Rename Collection…", #selector(W.renameCollection(_:)), symbol: "pencil")
                add("Indexes", #selector(W.showIndexes(_:)), symbol: "list.number")
                add("Validation Rules…", #selector(W.showValidationRules(_:)), symbol: "checkmark.shield")
            }
            add("Analyze Schema", #selector(W.analyzeSchema(_:)), symbol: "chart.bar.doc.horizontal")
            if info.kind != .view { add("Compare To…", #selector(W.compareCollection(_:)), symbol: "arrow.left.arrow.right") }
            add("Statistics", #selector(W.showCollectionStatistics(_:)), symbol: "chart.bar")
            addRefresh()
            menu.addItem(.separator())
            addCopy("Copy Collection Name", namespace.collection)
            addCopy("Copy Namespace", namespace.description)
            menu.addItem(.separator())
            if info.kind != .view { add("Clear Collection…", #selector(W.clearCollection(_:)), symbol: "eraser") }
            add(info.kind == .view ? "Drop View…" : "Drop Collection…", #selector(W.dropCollection(_:)), symbol: "trash")
        case .indexFolder:
            add("Open Index Manager", #selector(W.showIndexes(_:)), symbol: "list.number")
            add("Add Index…", #selector(W.addIndexToSelectedCollection(_:)), symbol: "plus")
            addRefresh()
        case .index(let id, let namespace, let index):
            let open = NSMenuItem(title: "Edit Index…", action: #selector(editIndexClicked(_:)), keyEquivalent: "")
            open.target = self
            open.representedObject = item
            open.isEnabled = index.name != "_id_" && workspace.connection(id)?.isReadOnly == false
            menu.addItem(open)
            let manager = NSMenuItem(title: "Show in Index Manager", action: #selector(showIndexClicked(_:)), keyEquivalent: "")
            manager.target = self
            manager.representedObject = item
            menu.addItem(manager)
            addCopy("Copy Index Name", index.name)
            addCopy("Copy Keys", ShellSyntax.format(.document(index.keys)))
            _ = namespace
        case .bucket(_, _, let bucket):
            add("Open Bucket", #selector(W.openGridFSBucket(_:)), symbol: "doc.on.doc")
            add("Add Files…", #selector(W.uploadFilesToBucket(_:)), symbol: "plus")
            add("Open the Files Collection", #selector(W.openSelectedCollection(_:)), symbol: "tablecells")
            menu.addItem(.separator())
            add("Export Bucket…", #selector(W.exportDocuments(_:)), symbol: "square.and.arrow.up")
            add("Copy Bucket", #selector(W.copyCollections(_:)), symbol: "doc.on.doc")
            addCopy("Copy Bucket Name", bucket)
            menu.addItem(.separator())
            add("Drop Bucket…", #selector(W.dropGridFSBucket(_:)), symbol: "trash")
        case .message(_, _, let retry):
            if retry != nil {
                let retryItem = NSMenuItem(title: "Try Again", action: #selector(refreshClicked(_:)), keyEquivalent: "")
                retryItem.target = self
                retryItem.representedObject = item
                menu.addItem(retryItem)
            }
        }
    }

    @objc private func editIndexClicked(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? TreeItem, case .index(let id, let namespace, let index) = item.kind,
              let connection = workspace.connection(id), let manager = workspace.openIndexes(namespace, in: connection) else { return }
        manager.select(index.name)
        manager.edit(index)
    }

    @objc private func showIndexClicked(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? TreeItem, case .index(let id, let namespace, let index) = item.kind,
              let connection = workspace.connection(id) else { return }
        workspace.openIndexes(namespace, in: connection)?.select(index.name)
    }

    @objc private func refreshClicked(_ sender: NSMenuItem) {
        if let item = sender.representedObject as? TreeItem { refresh(item) }
    }

    @objc private func refreshRowsClicked(_ sender: NSMenuItem) {
        if let rows = sender.representedObject as? [TreeItem] { refresh(rows) }
    }

    @objc private func copyText(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// The outline: Return opens the selected collection, as double-clicking does.
private final class TreeOutlineView: NSOutlineView {
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76, selectedRow >= 0 {
            // Up this window's own responder chain, so it works even when PuggleDB isn't in front.
            _ = tryToPerform(#selector(MainWindowController.openSelectedCollection(_:)), with: self)
            return
        }
        super.keyDown(with: event)
    }
}

/// One row's view: an icon (or a connection's colored dot), the name, and details on the right. The PostgreSQL
/// explorer's rows are these too (see `PostgresExplorerController`).
final class TreeCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("TreeCell")
    let icon = NSImageView()
    let dot = NSView()
    let label = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")
    let spinner = NSProgressIndicator()
    let lock = NSImageView()

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 5
        dot.layer?.borderWidth = 0.5
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.translatesAutoresizingMaskIntoConstraints = false
        detail.textColor = .secondaryLabelColor
        detail.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        detail.alignment = .right
        detail.setContentCompressionResistancePriority(.required, for: .horizontal)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        lock.translatesAutoresizingMaskIntoConstraints = false
        lock.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "read-only")
        lock.symbolConfiguration = .init(pointSize: 10, weight: .regular)
        lock.contentTintColor = .secondaryLabelColor
        for view in [icon, dot, label, detail, spinner, lock] { addSubview(view) }
        textField = label
        imageView = icon
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            dot.centerXAnchor.constraint(equalTo: icon.centerXAnchor),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 10),
            dot.heightAnchor.constraint(equalToConstant: 10),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            lock.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 4),
            lock.centerYAnchor.constraint(equalTo: centerYAnchor),
            detail.leadingAnchor.constraint(greaterThanOrEqualTo: lock.trailingAnchor, constant: 6),
            detail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            detail.centerYAnchor.constraint(equalTo: centerYAnchor),
            spinner.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Clears what the row showed before it was reused: no dot, lock, spinner or details, the label as plain text and
    /// the icon in the accent color.
    func reset() {
        dot.isHidden = true
        icon.isHidden = false
        lock.isHidden = true
        spinner.stopAnimation(nil)
        detail.stringValue = ""
        label.textColor = .labelColor
        label.font = .systemFont(ofSize: NSFont.systemFontSize)
        icon.contentTintColor = Theme.accentNS
    }

    func configure(_ item: TreeItem, workspace: WorkspaceModel) {
        reset()
        switch item.kind {
        case .connection(let id):
            let connection = workspace.connection(id)
            label.stringValue = connection?.name ?? ""
            label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
            icon.isHidden = true
            dot.isHidden = false
            let color = Theme.connectionColorNS(connection?.profile.color ?? .default)
            dot.layer?.backgroundColor = color.cgColor
            dot.layer?.borderColor = NSColor.separatorColor.cgColor
            lock.isHidden = connection?.isReadOnly != true
            if case .connecting? = connection?.state { spinner.startAnimation(nil) }
            if connection?.isLoadingDatabases == true { spinner.startAnimation(nil) }
            toolTip = connection.map { $0.profile.endpoint.hostsDescription }
            setAccessibilityLabel(label.stringValue + (connection?.isReadOnly == true ? ", read-only" : ""))
        case .database(let id, let name):
            label.stringValue = name
            icon.image = NSImage(systemSymbolName: "cylinder", accessibilityDescription: "database")
            let node = workspace.connection(id)?.database(name)
            if let size = node?.info?.sizeOnDisk, size > 0 {
                detail.stringValue = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
            }
            if node?.isLoading == true { spinner.startAnimation(nil) }
            toolTip = nil
        case .folder(_, _, let folder):
            label.stringValue = folder.rawValue
            icon.image = NSImage(systemSymbolName: folder == .system ? "gearshape" : "folder", accessibilityDescription: nil)
            icon.contentTintColor = .secondaryLabelColor
            toolTip = nil
        case .collection(_, _, let info):
            label.stringValue = info.name
            let symbol = switch info.kind {
            case .view: "eye"
            case .timeseries: "clock"
            default: info.isSystem ? "gearshape" : "tablecells"
            }
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            if info.isSystem { icon.contentTintColor = .secondaryLabelColor }
            toolTip = info.kind == .view ? "View on \(info.options["viewOn"]?.stringValue ?? "a collection")" : nil
            setAccessibilityLabel(info.kind == .view ? "\(info.name), view" : info.name)
        case .bucket(_, _, let bucket):
            label.stringValue = bucket
            icon.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "GridFS bucket")
            toolTip = nil
        case .indexFolder(let id, let namespace):
            label.stringValue = "Indexes"
            icon.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            icon.contentTintColor = .secondaryLabelColor
            if let count = workspace.connection(id)?.database(namespace.database)?.indexes[namespace.collection]?.count {
                detail.stringValue = "\(count)"
            }
            toolTip = nil
        case .index(_, _, let index):
            label.stringValue = index.name
            label.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            let hidden = index.document["hidden"] == .bool(true)
            icon.image = NSImage(systemSymbolName: hidden ? "eye.slash" : "list.number", accessibilityDescription: nil)
            if hidden { icon.contentTintColor = .secondaryLabelColor }
            toolTip = ShellSyntax.format(.document(index.keys))
            setAccessibilityLabel(index.name + (hidden ? ", hidden index" : ", index"))
        case .message(let text, let isError, let retry):
            label.stringValue = text + (retry != nil ? " — Double-click to try again" : "")
            label.textColor = isError ? Theme.dangerNS : .secondaryLabelColor
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            icon.image = isError ? NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil) : nil
            icon.contentTintColor = Theme.dangerNS
            if text.hasSuffix("…") { spinner.startAnimation(nil) }
            toolTip = text
        }
    }
}
