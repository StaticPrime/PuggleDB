import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// One row of the DynamoDB explorer. Rows are kept by key between reloads, so the outline keeps what's expanded and
/// selected. A row's key starts with its ancestors' keys: "c/<id>/t/orders/i/status-index".
final class DynamoDBTreeItem: NSObject {
    enum Kind {
        case connection(ConnectionProfile.ID)
        case table(ConnectionProfile.ID, String)
        case index(ConnectionProfile.ID, table: String, index: String)
        /// A row an area added (`DynamoDBExplorerRow`), under a connection, a table or another of its rows.
        case areaRow(ConnectionProfile.ID, table: String?, row: DynamoDBExplorerRow)
        /// A row that says something: connecting, an error with Retry, or that there are no tables.
        case message(String, isError: Bool, retry: (() -> Void)?)
    }

    let key: String
    var kind: Kind

    init(key: String, kind: Kind) {
        self.key = key
        self.kind = kind
    }

    /// What the toolbar and menus act on when the row is selected.
    var selection: DynamoDBTreeSelection? {
        switch kind {
        case .connection(let id): .connection(id)
        case .table(let id, let table): .table(id, table: table)
        case .index(let id, let table, let index): .index(id, table: table, index: index)
        case .areaRow(let id, let table, let row): .areaRow(id, table: table, area: row.area, id: row.id)
        case .message: nil
        }
    }

    /// The connection the row is in.
    var connectionID: ConnectionProfile.ID? { selection?.connectionID }
}

/// The DynamoDB window's sidebar: every connection, its tables (every page of ListTables, by name), and under a table its
/// global and local secondary indexes once DescribeTable has read it (a table describes itself as it opens or is
/// selected). The areas add rows of their own under a connection or a table (`dynamoDB<Area>ExplorerRows`).
///
/// The filter field above the tables narrows them by name. Double-clicking a row (or Return) asks the areas to open it
/// (`openDynamoDB<Area>Node`: a table's items, an index's Query), else opens or closes it; each row's context menu has
/// the explorer's items and the areas' (`addDynamoDB<Area>Items`). Tables and indexes drag out as their names, for
/// editors and consoles. Several rows can be selected (Shift-click, ⌘-click): their menu acts on them together. The pane
/// under the tree sums up the table or index selected (`DynamoDBTableSummaryView`).
final class DynamoDBExplorerController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSSearchFieldDelegate {
    let app: AppModel
    /// The window's connections and tabs.
    let workspace: DynamoDBWorkspaceModel
    /// The window, whose areas add rows and menu items. Set before the explorer's view loads.
    weak var owner: DynamoDBWindowController?
    let outline = DynamoDBOutlineView()
    let filterField = NSSearchField()
    /// What the filter field narrows the tables to (by name, ignoring case); empty for every table.
    private(set) var filterText = ""
    private var items: [String: DynamoDBTreeItem] = [:]
    private var childRows: [String: [DynamoDBTreeItem]] = [:]
    private var roots: [DynamoDBTreeItem] = []
    private var isReloading = false
    /// "Not connected", shown in place of the tree when nothing is connected.
    private var emptyView: NSView?
    /// Opens the Connection Manager (set by the window).
    var onConnect: (() -> Void)?

    init(app: AppModel, workspace: DynamoDBWorkspaceModel) {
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
        outline.onReturn = { [weak self] in self?.openSelected() }
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        outline.setDraggingSourceOperationMask(.copy, forLocal: true)
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.setAccessibilityLabel("Tables")
        outline.setAccessibilityIdentifier("dynamoDBExplorer")
        scroll.documentView = outline

        filterField.placeholderString = "Filter Tables"
        filterField.controlSize = .small
        filterField.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        filterField.sendsSearchStringImmediately = true
        filterField.delegate = self
        filterField.target = self
        filterField.action = #selector(filterChanged(_:))
        filterField.setAccessibilityLabel("Filter tables by name")
        filterField.setAccessibilityIdentifier("dynamoDBExplorerFilter")
        filterField.translatesAutoresizingMaskIntoConstraints = false

        let summary = NSHostingView(rootView: DynamoDBTableSummaryView(workspace: workspace))
        summary.sizingOptions = [.intrinsicContentSize]
        summary.translatesAutoresizingMaskIntoConstraints = false

        let empty = NSHostingView(rootView: SidebarEmptyView(app: app) { [weak self] in self?.onConnect?() })
        emptyView = empty
        empty.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        for view in [filterField, scroll, summary, empty] { container.addSubview(view) }
        NSLayoutConstraint.activate([
            filterField.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor, constant: 6),
            filterField.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            filterField.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: filterField.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: summary.topAnchor),
            summary.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            summary.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            summary.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            empty.topAnchor.constraint(equalTo: container.topAnchor),
            empty.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            empty.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            empty.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
        view = container
        followWorkspace()
    }

    // MARK: Following the workspace

    /// Reloads whenever anything the rows were built from changes: the connections, their tables and descriptions, the
    /// selection, and whatever the areas' rows read (`workspace.treeChanged()` forces it).
    private func followWorkspace() {
        withObservationTracking {
            _ = workspace.treeRevision
            _ = workspace.treeSelection
            _ = workspace.treeSelections
            reload()
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.followWorkspace() }
        }
    }

    /// Rebuilds the rows from the workspace, keeping the same objects for rows that are still there.
    private func reload() {
        isReloading = true
        defer { isReloading = false }
        var newItems: [String: DynamoDBTreeItem] = [:]
        var newChildren: [String: [DynamoDBTreeItem]] = [:]
        func make(_ key: String, _ kind: DynamoDBTreeItem.Kind) -> DynamoDBTreeItem {
            let item = items[key] ?? DynamoDBTreeItem(key: key, kind: kind)
            item.kind = kind
            newItems[key] = item
            return item
        }
        var newRoots: [DynamoDBTreeItem] = []
        for connection in workspace.connections {
            let id = connection.id
            let connectionKey = Self.connectionKey(id)
            newRoots.append(make(connectionKey, .connection(id)))
            var rows: [DynamoDBTreeItem] = []
            switch connection.state {
            case .connecting:
                let words = switch connection.loss {
                case .credentials?: "Signing in again…"
                case .connection?: "Reconnecting…"
                case nil: "Connecting…"
                }
                rows.append(make(connectionKey + "/connecting", .message(words, isError: false, retry: nil)))
            case .failed(let message):
                rows.append(make(connectionKey + "/failed", .message(message, isError: true, retry: { [weak connection] in connection?.start() })))
            case .connected:
                rows += areaRows(under: .connection(id), connection: connection, key: connectionKey, table: nil, make: make, children: &newChildren)
                if let error = connection.tablesError {
                    rows.append(make(connectionKey + "/error", .message(error, isError: true, retry: { [weak connection] in
                        Task { await connection?.listTables() }
                    })))
                }
                if let tables = connection.tables {
                    let shown = filtered(tables)
                    if tables.isEmpty {
                        rows.append(make(connectionKey + "/none", .message("No tables", isError: false, retry: nil)))
                    } else if shown.isEmpty {
                        rows.append(make(connectionKey + "/nomatch", .message("No tables match “\(filterText)”", isError: false, retry: nil)))
                    }
                    for table in shown {
                        let tableKey = Self.tableKey(id, table)
                        rows.append(make(tableKey, .table(id, table)))
                        newChildren[tableKey] = tableRows(connection, table: table, key: tableKey, make: make, children: &newChildren)
                    }
                } else if connection.tablesError == nil {
                    rows.append(make(connectionKey + "/listing", .message("Listing tables…", isError: false, retry: nil)))
                }
            }
            newChildren[connectionKey] = rows
        }
        let expandedBefore = Set(items.keys.filter { key in items[key].map(outline.isItemExpanded) ?? false })
        let selectedKey = (outline.item(atRow: outline.selectedRow) as? DynamoDBTreeItem)?.key
        let selectedKeys = outline.selectedRowIndexes.compactMap { (outline.item(atRow: $0) as? DynamoDBTreeItem)?.key }
        let isNewConnection = newRoots.filter { items[$0.key] == nil }
        items = newItems
        childRows = newChildren
        roots = newRoots
        emptyView?.isHidden = !newRoots.isEmpty
        filterField.isHidden = newRoots.isEmpty
        outline.reloadData()
        for key in expandedBefore.sorted(by: { $0.count < $1.count }) {
            if let item = items[key] { outline.expandItem(item) }
        }
        // A connection that just appeared opens to show its tables.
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

    /// What's under a table: its indexes once described (a message while it's read, or why it couldn't be), then the
    /// rows the areas add under it.
    private func tableRows(_ connection: DynamoDBOpenConnection, table: String, key: String, make: (String, DynamoDBTreeItem.Kind) -> DynamoDBTreeItem,
                           children: inout [String: [DynamoDBTreeItem]]) -> [DynamoDBTreeItem] {
        let id = connection.id
        if let error = connection.describeErrors[table] {
            return [make(key + "/error", .message(error, isError: true, retry: { [weak connection] in Task { await connection?.describe(table) } }))]
        }
        guard let facts = connection.facts(of: table) else {
            // Not read yet: the row opens (and reads the table) like one that has indexes.
            return [make(key + "/reading", .message("Reading the table…", isError: false, retry: nil))]
        }
        var rows = facts.indexes.map { make(key + "/i/" + Self.escape($0.name), .index(id, table: table, index: $0.name)) }
        rows += areaRows(under: .table(id, table: table), connection: connection, key: key, table: table, make: make, children: &children)
        return rows
    }

    /// The rows the areas add under a row, each with the rows they add under it in turn.
    private func areaRows(under parent: DynamoDBTreeSelection, connection: DynamoDBOpenConnection, key: String, table: String?,
                          make: (String, DynamoDBTreeItem.Kind) -> DynamoDBTreeItem, children: inout [String: [DynamoDBTreeItem]],
                          depth: Int = 0) -> [DynamoDBTreeItem] {
        guard let owner, depth < 8 else { return [] }
        return owner.explorerRows(under: parent, connection: connection).map { row in
            let rowKey = key + "/a/" + Self.escape(row.area) + "/" + Self.escape(row.id)
            let item = make(rowKey, .areaRow(connection.id, table: table, row: row))
            if row.isExpandable {
                children[rowKey] = areaRows(under: .areaRow(connection.id, table: table, area: row.area, id: row.id), connection: connection,
                                            key: rowKey, table: table, make: make, children: &children, depth: depth + 1)
            }
            return item
        }
    }

    /// The tables the filter leaves.
    private func filtered(_ tables: [String]) -> [String] {
        let text = filterText.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return tables }
        return tables.filter { $0.localizedCaseInsensitiveContains(text) }
    }

    // MARK: Keys

    /// A name as part of a key: "/" (and "%", which escapes it) can't stand for themselves.
    nonisolated private static func escape(_ name: String) -> String {
        name.replacingOccurrences(of: "%", with: "%25").replacingOccurrences(of: "/", with: "%2F")
    }

    private static func connectionKey(_ id: ConnectionProfile.ID) -> String { "c/\(id)" }
    private static func tableKey(_ id: ConnectionProfile.ID, _ table: String) -> String { connectionKey(id) + "/t/" + escape(table) }

    /// The row showing what's selected.
    private func item(for selection: DynamoDBTreeSelection) -> DynamoDBTreeItem? {
        switch selection {
        case .connection(let id): return items[Self.connectionKey(id)]
        case .table(let id, let table): return items[Self.tableKey(id, table)]
        case .index(let id, let table, let index): return items[Self.tableKey(id, table) + "/i/" + Self.escape(index)]
        case .areaRow:
            return items.values.first { $0.selection == selection }
        }
    }

    private func revealAndSelect(_ item: DynamoDBTreeItem) {
        expandAncestors(of: item)
        let row = outline.row(forItem: item)
        if row >= 0, outline.selectedRow != row || outline.numberOfSelectedRows > 1 {
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
    }

    /// Opens each row above a row, from the top: the outline only knows a row's parent once the parent is open.
    private func expandAncestors(of item: DynamoDBTreeItem) {
        var prefix = ""
        for part in item.key.split(separator: "/", omittingEmptySubsequences: false).dropLast() {
            prefix = prefix.isEmpty ? String(part) : prefix + "/" + part
            if let ancestor = items[prefix], ancestor !== item, !outline.isItemExpanded(ancestor) { outline.expandItem(ancestor) }
        }
    }

    /// Selects again the several rows the workspace has selected: the rows selected before that still stand for one of
    /// them, and the rows its other selections name. Rows that aren't there any more (a table deleted, or filtered out)
    /// are left out; the workspace keeps its selections.
    private func restoreSeveral(keeping selectedKeys: [String]) {
        let wanted = workspace.treeSelections
        var chosen: [DynamoDBTreeItem] = []
        var found: [DynamoDBTreeSelection] = []
        for key in selectedKeys {
            guard let item = items[key], let selection = item.selection, wanted.contains(selection) else { continue }
            chosen.append(item)
            found.append(selection)
        }
        for selection in wanted where !found.contains(selection) {
            if let item = item(for: selection) { chosen.append(item) }
        }
        for item in chosen { expandAncestors(of: item) }
        let rows = IndexSet(chosen.map { outline.row(forItem: $0) }.filter { $0 >= 0 })
        if outline.selectedRowIndexes != rows { outline.selectRowIndexes(rows, byExtendingSelection: false) }
    }

    /// The rows selected now, top to bottom.
    var selectedItems: [DynamoDBTreeItem] {
        outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? DynamoDBTreeItem }
    }

    /// The row selected, if any.
    var selectedItem: DynamoDBTreeItem? { outline.item(atRow: outline.selectedRow) as? DynamoDBTreeItem }

    /// Selects rows in the explorer and the workspace, as Shift- and ⌘-clicking them does (for the self-test).
    func select(_ selections: [DynamoDBTreeSelection]) {
        workspace.treeSelections = selections.count > 1 ? selections : []
        workspace.treeSelection = selections.last
        reload()
    }

    // MARK: Filtering

    @objc private func filterChanged(_ sender: NSSearchField) {
        setFilter(sender.stringValue)
    }

    /// Narrows the tables to those whose names have `text` in them, ignoring case; empty shows them all.
    func setFilter(_ text: String) {
        if filterField.stringValue != text { filterField.stringValue = text }
        guard text != filterText else { return }
        filterText = text
        reload()
    }

    /// Edit ▸ Filter Tables…: the keyboard goes to the filter field.
    func focusFilter() {
        view.window?.makeFirstResponder(filterField)
    }

    /// Escape in the filter field clears it and goes back to the tables.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        setFilter("")
        view.window?.makeFirstResponder(outline)
        return true
    }

    // MARK: Data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let item = item as? DynamoDBTreeItem else { return roots.count }
        return childRows[item.key]?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let item = item as? DynamoDBTreeItem else { return roots[index] }
        return childRows[item.key]?[index] ?? roots[0]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let item = item as? DynamoDBTreeItem else { return false }
        switch item.kind {
        case .connection: return true
        case .table, .areaRow: return !(childRows[item.key] ?? []).isEmpty
        case .index, .message: return false
        }
    }

    // MARK: Dragging

    /// Tables and indexes drag out as their names, for the PartiQL console and other editors; an area's row as it says.
    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        guard let item = item as? DynamoDBTreeItem, let text = Self.dragText(item.kind) else { return nil }
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(text, forType: .string)
        return pasteboardItem
    }

    static func dragText(_ kind: DynamoDBTreeItem.Kind) -> String? {
        switch kind {
        case .table(_, let table): table
        case .index(_, _, let index): index
        case .areaRow(_, _, let row): row.dragText
        default: nil
        }
    }

    // MARK: Delegate

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? DynamoDBTreeItem else { return nil }
        let cell = outlineView.makeView(withIdentifier: TreeCellView.identifier, owner: self) as? TreeCellView ?? TreeCellView()
        cell.configure(item, workspace: workspace)
        return cell
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        guard let item = item as? DynamoDBTreeItem, case .message = item.kind else { return true }
        return false
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isReloading else { return }
        // Every row selected, each once, and the row clicked last.
        var selections: [DynamoDBTreeSelection] = []
        for item in selectedItems {
            if let selection = item.selection, !selections.contains(selection) { selections.append(selection) }
        }
        let primary = selectedItem?.selection ?? selections.last
        let several = selections.count > 1 ? selections : []
        if workspace.treeSelections != several { workspace.treeSelections = several }
        if workspace.treeSelection != primary { workspace.treeSelection = primary }
        // A table selected alone is described, for the summary under the tree.
        if several.isEmpty, let primary, let table = primary.table { describeIfNeeded(table, on: primary.connectionID) }
    }

    func outlineViewItemWillExpand(_ notification: Notification) {
        guard !isReloading, let item = notification.userInfo?["NSObject"] as? DynamoDBTreeItem, case .table(let id, let table) = item.kind else { return }
        // Opening a table reads its indexes, the first time.
        describeIfNeeded(table, on: id)
    }

    /// Reads a table's description unless it's been read, is being read, or couldn't be (Retry reads it again).
    private func describeIfNeeded(_ table: String, on id: ConnectionProfile.ID) {
        guard let connection = workspace.connection(id), connection.session != nil, connection.descriptions[table] == nil,
              connection.describeErrors[table] == nil, !connection.describing.contains(table) else { return }
        Task { await connection.describe(table) }
    }

    @objc private func doubleClicked(_ sender: Any?) {
        let row = outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row) as? DynamoDBTreeItem else { return }
        open(item)
    }

    /// Return: the selected row opens, as double-clicking it does.
    func openSelected() {
        guard let item = selectedItem else { return }
        open(item)
    }

    /// Opens a row: the areas open a table, an index or their own rows (`openDynamoDB<Area>Node`: a table's items); a
    /// row none of them opens, and a connection, opens or closes; a message with Retry tries again.
    func open(_ item: DynamoDBTreeItem) {
        if case .message(_, _, let retry?) = item.kind {
            retry()
            return
        }
        if let selection = item.selection, let connection = workspace.connection(selection.connectionID), connection.session != nil,
           selection != .connection(connection.id), owner?.openExplorerNode(selection, connection: connection) == true {
            return
        }
        guard outlineView(outline, isItemExpandable: item) else { return }
        if outline.isItemExpanded(item) { outline.collapseItem(item) } else { outline.expandItem(item) }
    }

    // MARK: Refreshing

    /// Refresh: the selected connection lists its tables again (or connects again, after a failure), a table or index
    /// reads its table's description again. With several rows selected, each of them; with nothing selected, the window's
    /// only connection is refreshed.
    func refreshSelection() {
        let rows = selectedItems
        if !rows.isEmpty {
            refresh(rows)
        } else if workspace.connections.count == 1, let connection = workspace.connections.first {
            refresh(connection)
        }
    }

    /// Refreshes rows: each connection once however many of its rows are selected, and each table once. A connection
    /// refreshed lists its tables again and describes again those it had described, so its tables' rows selected with
    /// it aren't refreshed a second time.
    func refresh(_ rows: [DynamoDBTreeItem]) {
        let connections = Set(rows.compactMap { item -> ConnectionProfile.ID? in
            switch item.kind {
            case .connection(let id), .areaRow(let id, nil, _): id
            default: nil
            }
        })
        var done: Set<String> = []
        for item in rows {
            let target: String
            switch item.kind {
            case .connection(let id), .areaRow(let id, nil, _):
                target = Self.connectionKey(id)
            case .table(let id, let table), .index(let id, let table, _), .areaRow(let id, let table?, _):
                guard !connections.contains(id) else { continue }
                target = Self.tableKey(id, table)
            case .message:
                target = item.key
            }
            guard done.insert(target).inserted else { continue }
            refresh(item)
        }
    }

    func refresh(_ connection: DynamoDBOpenConnection) {
        if case .failed = connection.state { connection.start() } else { Task { await connection.listTables() } }
    }

    func refresh(_ item: DynamoDBTreeItem) {
        switch item.kind {
        case .connection(let id), .areaRow(let id, nil, _):
            guard let connection = workspace.connection(id) else { return }
            refresh(connection)
            workspace.treeChanged()
        case .table(let id, let table), .index(let id, let table, _), .areaRow(let id, let table?, _):
            guard let connection = workspace.connection(id) else { return }
            Task { await connection.describe(table) }
            workspace.treeChanged()
        case .message(_, _, let retry):
            retry?()
        }
    }

    // MARK: For the window and the self-test

    /// Selects a row by what it shows and opens it, opening the rows above it too.
    func reveal(_ selection: DynamoDBTreeSelection) {
        guard let item = item(for: selection) else { return }
        revealAndSelect(item)
        outline.expandItem(item)
    }

    /// The row showing a selection.
    func treeItem(for selection: DynamoDBTreeSelection) -> DynamoDBTreeItem? { item(for: selection) }

    /// The rows under a row.
    func children(of selection: DynamoDBTreeSelection) -> [DynamoDBTreeItem] {
        item(for: selection).flatMap { childRows[$0.key] } ?? []
    }

    /// The rows under a connection's row.
    func children(ofConnection id: ConnectionProfile.ID) -> [DynamoDBTreeItem] {
        childRows[Self.connectionKey(id)] ?? []
    }

    /// The tables the explorer lists under a connection now, after the filter.
    func listedTables(_ id: ConnectionProfile.ID) -> [String] {
        children(ofConnection: id).compactMap { item in if case .table(_, let table) = item.kind { table } else { nil } }
    }

    /// Selects a row and opens its context menu by it (for debug runs' screenshots).
    func popUpMenu(for item: DynamoDBTreeItem) {
        revealAndSelect(item)
        let row = outline.row(forItem: item)
        guard row >= 0 else { return }
        let menu = NSMenu()
        build(menu, for: item)
        let rect = outline.rect(ofRow: row)
        menu.popUp(positioning: nil, at: NSPoint(x: rect.minX + 70, y: rect.maxY - 2), in: outline)
    }
}

/// The outline: Return opens the selected row, as double-clicking does.
final class DynamoDBOutlineView: NSOutlineView {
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
    /// A row of the DynamoDB explorer, in the connection tree's style: connections with their color and how many tables
    /// they have, tables with their status when it isn't Active, indexes with GSI or LSI, the areas' rows, and messages.
    func configure(_ item: DynamoDBTreeItem, workspace: DynamoDBWorkspaceModel) {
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
            if connection?.isListingTables == true { spinner.startAnimation(nil) }
            if let tables = connection?.tables, connection?.isListingTables != true { detail.stringValue = tables.count.formatted() }
            toolTip = connection.map { DynamoDBConnectionPlace.long($0.profile) }
            setAccessibilityLabel(label.stringValue + (connection?.isReadOnly == true ? ", read-only" : "")
                + (connection?.tables.map { ", \($0.count) \($0.count == 1 ? "table" : "tables")" } ?? ""))
        case .table(let id, let table):
            label.stringValue = table
            icon.image = NSImage(systemSymbolName: "tablecells", accessibilityDescription: "table")
            let connection = workspace.connection(id)
            let facts = connection?.facts(of: table)
            if let facts, facts.isBusy { detail.stringValue = DynamoDBTableFacts.statusWords(facts.status) }
            if connection?.describing.contains(table) == true { spinner.startAnimation(nil) }
            if let facts {
                toolTip = [facts.keyWords, DynamoDBTableFacts.approximateCount(facts.itemCount)].filter { !$0.isEmpty }.joined(separator: "\n")
            }
            setAccessibilityLabel(table + ", table" + (facts.map { $0.isBusy ? ", " + DynamoDBTableFacts.statusWords($0.status) : "" } ?? ""))
        case .index(let id, let table, let name):
            label.stringValue = name
            icon.image = NSImage(systemSymbolName: "list.bullet.indent", accessibilityDescription: "index")
            icon.contentTintColor = .secondaryLabelColor
            let index = workspace.connection(id)?.facts(of: table)?.index(name)
            if let index {
                detail.stringValue = index.isBackfilling ? "Backfilling" : index.status.isEmpty || index.status == "ACTIVE"
                    ? index.shortKind : DynamoDBTableFacts.statusWords(index.status)
                toolTip = (index.isGlobal ? "Global secondary index" : "Local secondary index") + "\n" + index.keyWords
            }
            setAccessibilityLabel(name + (index.map { $0.isGlobal ? ", global secondary index" : ", local secondary index" } ?? ""))
        case .areaRow(_, _, let row):
            label.stringValue = row.title
            icon.image = NSImage(systemSymbolName: row.symbol, accessibilityDescription: nil)
            detail.stringValue = row.detail
            if row.isLoading { spinner.startAnimation(nil) }
            toolTip = row.toolTip
            setAccessibilityLabel(row.title + (row.detail.isEmpty ? "" : ", " + row.detail))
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
