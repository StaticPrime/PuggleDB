import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// One row of the Redis explorer. Rows are kept by key between reloads, so the outline keeps what's expanded and
/// selected. A row's key starts with its ancestors' keys: "c/<id>/d/3/search/idx%3Apugs".
final class RedisTreeItem: NSObject {
    enum Kind {
        case connection(ConnectionProfile.ID)
        case database(ConnectionProfile.ID, Int)
        /// A logical database's Search Indexes folder.
        case searchIndexes(ConnectionProfile.ID, database: Int)
        case searchIndex(ConnectionProfile.ID, database: Int, name: String)
        /// A row that says something: connecting, an error with Retry, or that a folder is empty.
        case message(String, isError: Bool, retry: (() -> Void)?)
    }

    let key: String
    var kind: Kind

    init(key: String, kind: Kind) {
        self.key = key
        self.kind = kind
    }

    /// What the toolbar and menus act on when the row is selected.
    var selection: RedisTreeSelection? {
        switch kind {
        case .connection(let id): .connection(id)
        case .database(let id, let database): .database(id, database)
        case .searchIndexes(let id, let database): .searchIndexes(id, database: database)
        case .searchIndex(let id, let database, let name): .searchIndex(id, database: database, name: name)
        case .message: nil
        }
    }

    /// The connection the row is in.
    var connectionID: ConnectionProfile.ID? { selection?.connectionID }
}

/// The Redis window's sidebar: every connected server, its logical databases (those with keys and the connection's own,
/// or all of them with Show All Databases) with how many keys each holds, and under a database, when the server has
/// search, its Search Indexes. Double-clicking a database (or Return) opens its Browser, an index its Search; each row's
/// context menu has what can be done to it (RedisExplorerMenus.swift); databases drag out as their numbers and indexes
/// as their names, for editors. A file dropped on a database is uploaded (a file of commands) or imported (a key file)
/// into it, as File ▸ Upload Commands… and Import Keys… do. Several databases can be selected (Shift-click, ⌘-click):
/// their menu refreshes, flushes, exports and copies them together.
final class RedisExplorerController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    let app: AppModel
    /// The window's connections and tabs.
    let workspace: RedisWorkspaceModel
    let outline = RedisOutlineView()
    private var items: [String: RedisTreeItem] = [:]
    private var childRows: [String: [RedisTreeItem]] = [:]
    private var roots: [RedisTreeItem] = []
    private var isReloading = false
    /// "Not connected", shown in place of the tree when nothing is connected.
    private var emptyView: NSView?
    /// Opens the Connection Manager (set by the window).
    var onConnect: (() -> Void)?

    init(app: AppModel, workspace: RedisWorkspaceModel) {
        self.app = app
        self.workspace = workspace
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The window the explorer is in, whose commands its menus use.
    var windowController: RedisWindowController? { view.window?.windowController as? RedisWindowController }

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
        outline.onReturn = { [weak self] in self?.openSelected() }
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        outline.setDraggingSourceOperationMask(.copy, forLocal: true)
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.registerForDraggedTypes([.fileURL])
        outline.setAccessibilityLabel("Databases")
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
        var newItems: [String: RedisTreeItem] = [:]
        var newChildren: [String: [RedisTreeItem]] = [:]
        func make(_ key: String, _ kind: RedisTreeItem.Kind) -> RedisTreeItem {
            let item = items[key] ?? RedisTreeItem(key: key, kind: kind)
            item.kind = kind
            newItems[key] = item
            return item
        }
        var newRoots: [RedisTreeItem] = []
        for connection in workspace.connections {
            let id = connection.id
            let connectionKey = Self.connectionKey(id)
            newRoots.append(make(connectionKey, .connection(id)))
            var rows: [RedisTreeItem] = []
            switch connection.state {
            case .connecting:
                rows.append(make(connectionKey + "/connecting", .message(connection.wasLost ? "Reconnecting…" : "Connecting…", isError: false, retry: nil)))
            case .failed(let message):
                rows.append(make(connectionKey + "/failed", .message(message, isError: true, retry: { [weak connection] in connection?.start() })))
            case .connected:
                // When INFO is refused (a user without it), the databases are listed anyway, without their keys.
                if let error = connection.keyspaceError {
                    rows.append(make(connectionKey + "/error", .message(error, isError: true, retry: { [weak connection] in
                        Task { await connection?.refreshKeyspace() }
                    })))
                }
                if connection.keyspace == nil, connection.keyspaceError == nil {
                    rows.append(make(connectionKey + "/loading", .message("Reading the keyspace…", isError: false, retry: nil)))
                } else {
                    for database in connection.listedDatabases {
                        let databaseKey = Self.databaseKey(id, database)
                        rows.append(make(databaseKey, .database(id, database)))
                        newChildren[databaseKey] = searchRows(connection, database: database, key: databaseKey, make: make, children: &newChildren)
                    }
                }
            }
            newChildren[connectionKey] = rows
        }
        let expandedBefore = Set(items.keys.filter { key in items[key].map(outline.isItemExpanded) ?? false })
        let selectedKey = (outline.item(atRow: outline.selectedRow) as? RedisTreeItem)?.key
        let selectedKeys = outline.selectedRowIndexes.compactMap { (outline.item(atRow: $0) as? RedisTreeItem)?.key }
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
        // Keep the selection on the same row, or follow the workspace's selection.
        if let selectedKey, let item = items[selectedKey], item.selection == workspace.treeSelection {
            revealAndSelect(item)
        } else if let wanted = workspace.treeSelection, let item = item(for: wanted) {
            revealAndSelect(item)
        } else if let selectedKey, let item = items[selectedKey] {
            revealAndSelect(item)
        }
    }

    /// What's under a database: its Search Indexes folder, when the server has search, holding the indexes once listed.
    /// Only database 0 has one: indexes live there, and read only its keys.
    private func searchRows(_ connection: RedisOpenConnection, database: Int, key: String, make: (String, RedisTreeItem.Kind) -> RedisTreeItem,
                            children: inout [String: [RedisTreeItem]]) -> [RedisTreeItem] {
        guard connection.capabilities.search, RedisIndexes.supports(database: database) else { return [] }
        let id = connection.id
        let folderKey = key + "/search"
        var rows: [RedisTreeItem] = []
        if let error = connection.searchIndexErrors[database] {
            rows.append(make(folderKey + "/error", .message(error, isError: true, retry: { [weak connection] in
                Task { await connection?.loadSearchIndexes(in: database) }
            })))
        } else if let names = connection.searchIndexes[database] {
            rows = names.map { make(folderKey + "/" + Self.escape($0), .searchIndex(id, database: database, name: $0)) }
            if rows.isEmpty { rows.append(make(folderKey + "/none", .message("No search indexes", isError: false, retry: nil))) }
        } else {
            rows.append(make(folderKey + "/loading", .message(connection.loadingSearchIndexes.contains(database) ? "Listing indexes…" : "",
                                                             isError: false, retry: nil)))
        }
        children[folderKey] = rows
        return [make(folderKey, .searchIndexes(id, database: database))]
    }

    // MARK: Keys

    /// A name as part of a key: "/" (and "%", which escapes it) can't stand for themselves.
    nonisolated private static func escape(_ name: String) -> String {
        name.replacingOccurrences(of: "%", with: "%25").replacingOccurrences(of: "/", with: "%2F")
    }

    private static func connectionKey(_ id: ConnectionProfile.ID) -> String { "c/\(id)" }
    private static func databaseKey(_ id: ConnectionProfile.ID, _ database: Int) -> String { connectionKey(id) + "/d/\(database)" }

    /// The row showing what's selected.
    private func item(for selection: RedisTreeSelection) -> RedisTreeItem? {
        switch selection {
        case .connection(let id): items[Self.connectionKey(id)]
        case .database(let id, let database): items[Self.databaseKey(id, database)]
        case .searchIndexes(let id, let database): items[Self.databaseKey(id, database) + "/search"]
        case .searchIndex(let id, let database, let name): items[Self.databaseKey(id, database) + "/search/" + Self.escape(name)]
        }
    }

    private func revealAndSelect(_ item: RedisTreeItem) {
        expandAncestors(of: item)
        let row = outline.row(forItem: item)
        if row >= 0, outline.selectedRow != row || outline.numberOfSelectedRows > 1 {
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
    }

    /// Opens each row above a row, from the top: the outline only knows a row's parent once the parent is open.
    private func expandAncestors(of item: RedisTreeItem) {
        var prefix = ""
        for part in item.key.split(separator: "/", omittingEmptySubsequences: false).dropLast() {
            prefix = prefix.isEmpty ? String(part) : prefix + "/" + part
            if let ancestor = items[prefix], ancestor !== item, !outline.isItemExpanded(ancestor) { outline.expandItem(ancestor) }
        }
    }

    /// Selects again the several rows the workspace has selected: the rows selected before that still stand for one of
    /// them, and the rows its other selections name. Rows that aren't there any more (a database the keyspace no
    /// longer lists) are left out; the workspace keeps its selections.
    private func restoreSeveral(keeping selectedKeys: [String]) {
        let wanted = workspace.treeSelections
        var chosen: [RedisTreeItem] = []
        var found: [RedisTreeSelection] = []
        for key in selectedKeys {
            guard let item = items[key], let selection = item.selection, wanted.contains(selection) else { continue }
            chosen.append(item)
            found.append(selection)
        }
        for selection in wanted where !found.contains(selection) {
            if let item = item(for: selection) { chosen.append(item) }
        }
        // Open every row's parents first: opening one moves the rows below it.
        for item in chosen { expandAncestors(of: item) }
        let rows = IndexSet(chosen.map { outline.row(forItem: $0) }.filter { $0 >= 0 })
        if outline.selectedRowIndexes != rows { outline.selectRowIndexes(rows, byExtendingSelection: false) }
    }

    /// The rows selected now, top to bottom.
    var selectedItems: [RedisTreeItem] {
        outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? RedisTreeItem }
    }

    /// Selects rows in the explorer and the workspace, as Shift- and ⌘-clicking them does (for the self-test).
    func select(_ selections: [RedisTreeSelection]) {
        workspace.treeSelections = selections.count > 1 ? selections : []
        workspace.treeSelection = selections.last
        reload()
    }

    // MARK: Data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let item = item as? RedisTreeItem else { return roots.count }
        return childRows[item.key]?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let item = item as? RedisTreeItem else { return roots[index] }
        return childRows[item.key]?[index] ?? roots[0]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let item = item as? RedisTreeItem else { return false }
        switch item.kind {
        case .connection, .searchIndexes: return true
        case .database: return !(childRows[item.key] ?? []).isEmpty
        case .searchIndex, .message: return false
        }
    }

    // MARK: Dragging

    /// Databases drag out as their numbers (what `SELECT` takes) and indexes as their names: text for the Workbench, the
    /// CLI and other editors.
    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        guard let item = item as? RedisTreeItem, let text = Self.dragText(item.kind) else { return nil }
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(text, forType: .string)
        return pasteboardItem
    }

    static func dragText(_ kind: RedisTreeItem.Kind) -> String? {
        switch kind {
        case .database(_, let database): String(database)
        case .searchIndex(_, _, let name): name
        default: nil
        }
    }

    // MARK: Dropping files

    /// The file a drag carries, when it carries one.
    private static func droppedFile(_ info: any NSDraggingInfo) -> URL? {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])?.first as? URL
    }

    /// Where a file dropped on a row goes: the row's database (database 0, for its Search Indexes and their rows), when
    /// its connection is connected and may be written to; with the database's row, which the drop highlights.
    func dropTarget(for item: RedisTreeItem?) -> (connection: RedisOpenConnection, database: Int, row: RedisTreeItem)? {
        let id: ConnectionProfile.ID
        let database: Int
        switch item?.kind {
        case .database(let connectionID, let number)?, .searchIndexes(let connectionID, let number)?, .searchIndex(let connectionID, let number, _)?:
            id = connectionID
            database = number
        default:
            return nil
        }
        guard let connection = workspace.connection(id), connection.session != nil, !connection.isReadOnly,
              let row = items[Self.databaseKey(id, database)] else { return nil }
        return (connection, database, row)
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        guard Self.droppedFile(info) != nil, let target = dropTarget(for: item as? RedisTreeItem) else { return [] }
        outlineView.setDropItem(target.row, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return .copy
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let file = Self.droppedFile(info), let item = item as? RedisTreeItem, let target = dropTarget(for: item) else { return false }
        let files = ImportFilePicking.urls(in: info.draggingPasteboard)
        if files.count > 1 {
            // Several files: Import Keys… takes them all, key files and files of commands alike.
            windowController?.importKeys(from: files, into: target.connection, database: target.database)
            return true
        }
        Task { _ = await dropFile(file, on: item) }
        return true
    }

    /// A file dropped on a database: a file of commands opens Upload Commands… for it, a key file Import Keys…
    /// (`RedisWindowController.openDroppedFile`). Returns the sheet's state, nil when the row takes no files.
    @discardableResult
    func dropFile(_ file: URL, on item: RedisTreeItem) async -> AnyObject? {
        guard let target = dropTarget(for: item), let windowController else { return nil }
        return await windowController.openDroppedFile(file, into: target.connection, database: target.database)
    }

    // MARK: Delegate

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? RedisTreeItem else { return nil }
        let cell = outlineView.makeView(withIdentifier: TreeCellView.identifier, owner: self) as? TreeCellView ?? TreeCellView()
        cell.configure(item, workspace: workspace)
        return cell
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        guard let item = item as? RedisTreeItem, case .message = item.kind else { return true }
        return false
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isReloading else { return }
        // Every row selected, each once, and the row clicked last.
        var selections: [RedisTreeSelection] = []
        for item in selectedItems {
            if let selection = item.selection, !selections.contains(selection) { selections.append(selection) }
        }
        let primary = selectedItem?.selection ?? selections.last
        let several = selections.count > 1 ? selections : []
        if workspace.treeSelections != several { workspace.treeSelections = several }
        if workspace.treeSelection != primary { workspace.treeSelection = primary }
    }

    func outlineViewItemWillExpand(_ notification: Notification) {
        guard !isReloading, let item = notification.userInfo?["NSObject"] as? RedisTreeItem else { return }
        // Opening a database's Search Indexes lists them, the first time.
        guard case .searchIndexes(let id, let database) = item.kind, let connection = workspace.connection(id),
              connection.searchIndexes[database] == nil, connection.searchIndexErrors[database] == nil,
              !connection.loadingSearchIndexes.contains(database) else { return }
        Task { await connection.loadSearchIndexes(in: database) }
    }

    @objc private func doubleClicked(_ sender: Any?) {
        let row = outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row) as? RedisTreeItem else { return }
        switch item.kind {
        case .database, .searchIndex:
            open(item)
        case .message(_, _, let retry?):
            retry()
        default:
            if outline.isItemExpanded(item) { outline.collapseItem(item) } else { outline.expandItem(item) }
        }
    }

    /// Return: the selected database's Browser, or the selected index's Search, opens, as double-clicking does.
    func openSelected() {
        guard let item = selectedItem else { return }
        open(item)
    }

    /// Opens a database's Browser, or an index in its database's Search.
    func open(_ item: RedisTreeItem) {
        switch item.kind {
        case .database(let id, let database):
            guard let connection = workspace.connection(id), connection.session != nil else { return }
            workspace.openBrowser(in: connection, database: database)
        case .searchIndex(let id, let database, let name):
            guard let connection = workspace.connection(id), connection.session != nil else { return }
            workspace.openSearch(in: connection, database: database).show(index: name)
        default:
            break
        }
    }

    /// The row selected, if any.
    var selectedItem: RedisTreeItem? { outline.item(atRow: outline.selectedRow) as? RedisTreeItem }

    /// Refresh: the selected connection reads its keyspace again (or connects again, after a failure), a database's
    /// Search Indexes are listed again. With several rows selected, each of them; with nothing selected, the window's
    /// only connection is refreshed.
    func refreshSelection() {
        let rows = selectedItems
        if !rows.isEmpty {
            refresh(rows)
        } else if workspace.connections.count == 1, let connection = workspace.connections.first {
            refresh(connection)
        }
    }

    /// Refreshes rows: each connection's keyspace once, however many of its databases are selected (one INFO counts
    /// them all), and each database's search indexes once.
    func refresh(_ rows: [RedisTreeItem]) {
        var done: Set<String> = []
        for item in rows {
            let target = switch item.kind {
            case .connection(let id), .database(let id, _): Self.connectionKey(id)
            case .searchIndexes(let id, let database), .searchIndex(let id, let database, _): Self.databaseKey(id, database) + "/search"
            case .message: item.key
            }
            guard done.insert(target).inserted else { continue }
            refresh(item)
        }
    }

    func refresh(_ connection: RedisOpenConnection) {
        if case .failed = connection.state { connection.start() } else { Task { await connection.refreshKeyspace() } }
    }

    func refresh(_ item: RedisTreeItem) {
        switch item.kind {
        case .connection(let id), .database(let id, _):
            guard let connection = workspace.connection(id) else { return }
            refresh(connection)
        case .searchIndexes(let id, let database), .searchIndex(let id, let database, _):
            guard let connection = workspace.connection(id) else { return }
            Task { await connection.loadSearchIndexes(in: database) }
        case .message(_, _, let retry):
            retry?()
        }
    }

    /// Selects a row by what it shows and opens it, opening the rows above it too (for debug runs and the self-test).
    func reveal(_ selection: RedisTreeSelection) {
        guard let item = item(for: selection) else { return }
        revealAndSelect(item)
        outline.expandItem(item)
    }

    /// The row showing a selection, for debug runs and the self-test.
    func treeItem(for selection: RedisTreeSelection) -> RedisTreeItem? { item(for: selection) }

    /// The rows under a row, for the self-test.
    func children(of selection: RedisTreeSelection) -> [RedisTreeItem] {
        item(for: selection).flatMap { childRows[$0.key] } ?? []
    }

    /// The rows under a connection's row, for the self-test.
    func children(ofConnection id: ConnectionProfile.ID) -> [RedisTreeItem] {
        childRows[Self.connectionKey(id)] ?? []
    }

    /// Selects a row and opens its context menu by it (for debug runs' screenshots).
    func popUpMenu(for item: RedisTreeItem) {
        revealAndSelect(item)
        let row = outline.row(forItem: item)
        guard row >= 0 else { return }
        let menu = NSMenu()
        build(menu, for: item)
        let rect = outline.rect(ofRow: row)
        menu.popUp(positioning: nil, at: NSPoint(x: rect.minX + 70, y: rect.maxY - 2), in: outline)
    }
}

/// The outline: Return opens the selected database or index, as double-clicking does.
final class RedisOutlineView: NSOutlineView {
    var onReturn: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76, selectedRow >= 0, let onReturn {
            onReturn()
            return
        }
        super.keyDown(with: event)
    }
}

extension TreeCellView {
    /// A row of the Redis explorer, in the connection tree's style: connections with their color, databases with how
    /// many keys they hold, the Search Indexes folder with how many indexes, and messages.
    func configure(_ item: RedisTreeItem, workspace: RedisWorkspaceModel) {
        reset()
        toolTip = nil
        switch item.kind {
        case .connection(let id):
            let connection = workspace.connection(id)
            label.stringValue = connection?.name ?? ""
            label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
            icon.isHidden = true
            dot.isHidden = false
            dot.layer?.backgroundColor = Theme.connectionColorNS(connection?.color ?? .default).cgColor
            dot.layer?.borderColor = NSColor.separatorColor.cgColor
            lock.isHidden = connection?.isReadOnly != true
            if case .connecting? = connection?.state { spinner.startAnimation(nil) }
            if connection?.isLoadingKeyspace == true { spinner.startAnimation(nil) }
            var tip = connection?.profile.serverDescription ?? ""
            if let server = connection?.server {
                tip += "\nRedis \(server.version)" + (server.mode == .standalone ? "" : ", \(server.mode.rawValue)")
            }
            if connection?.isProduction == true { tip += "\nProduction" }
            toolTip = tip
            setAccessibilityLabel(label.stringValue + (connection?.isReadOnly == true ? ", read-only" : "")
                + (connection?.isProduction == true ? ", production" : ""))
        case .database(let id, let database):
            label.stringValue = "db\(database)"
            icon.image = NSImage(systemSymbolName: "cylinder", accessibilityDescription: "database")
            let connection = workspace.connection(id)
            let keys = connection?.keys(in: database)
            if let keys { detail.stringValue = keys.formatted() }
            if let entry = connection?.keyspaceEntry(for: database) {
                toolTip = "\(entry.keys.formatted()) \(entry.keys == 1 ? "key" : "keys")" + (entry.expires > 0 ? ", \(entry.expires.formatted()) with a time to live" : "")
            } else if keys != nil {
                toolTip = "No keys"
            }
            setAccessibilityLabel("Database \(database)" + (keys.map { ", \($0) \($0 == 1 ? "key" : "keys")" } ?? ""))
        case .searchIndexes(let id, let database):
            label.stringValue = "Search Indexes"
            icon.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            icon.contentTintColor = .secondaryLabelColor
            let connection = workspace.connection(id)
            if let names = connection?.searchIndexes[database] { detail.stringValue = "\(names.count)" }
            if connection?.loadingSearchIndexes.contains(database) == true { spinner.startAnimation(nil) }
            setAccessibilityLabel("Search Indexes" + (connection?.searchIndexes[database].map { ", \($0.count)" } ?? ""))
        case .searchIndex(_, _, let name):
            label.stringValue = name
            icon.image = NSImage(systemSymbolName: "text.magnifyingglass", accessibilityDescription: nil)
            toolTip = name
            setAccessibilityLabel("\(name), search index")
        case .message(let text, let isError, let retry):
            label.stringValue = text + (retry != nil ? " — Double-click to try again" : "")
            label.textColor = isError ? Theme.dangerNS : .secondaryLabelColor
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            icon.image = isError ? NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil) : nil
            icon.contentTintColor = Theme.dangerNS
            if text.hasSuffix("…") { spinner.startAnimation(nil) }
            toolTip = text
            setAccessibilityLabel(text)
        }
    }
}
