import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// One row of the PostgreSQL explorer. Rows are kept by key between reloads, so the outline keeps what's expanded and
/// selected. A row's key starts with its ancestors' keys: "c/<id>/d/shop/s/public/f/tables/orders/rf/columns/id".
final class PostgresTreeItem: NSObject {
    enum Kind {
        case connection(ConnectionProfile.ID)
        case database(ConnectionProfile.ID, String)
        case schema(ConnectionProfile.ID, database: String, schema: String)
        case folder(ConnectionProfile.ID, database: String, schema: String, PostgresObjectFolder)
        /// A table, view, materialized view or sequence (a partitioned table's partitions are in a folder under it).
        case relation(ConnectionProfile.ID, PGRelation)
        case function(ConnectionProfile.ID, database: String, PGFunction)
        /// One of the folders under a table or view: its columns, keys and constraints, indexes, triggers, partitions.
        case relationFolder(ConnectionProfile.ID, PGRelation, PostgresRelationFolder)
        /// A column, and whether a foreign key starts from it.
        case column(ConnectionProfile.ID, PGRelationRef, PGColumnInfo, isForeignKey: Bool)
        case constraint(ConnectionProfile.ID, PGRelationRef, PGConstraint)
        case index(ConnectionProfile.ID, PGRelationRef, PGIndex)
        case trigger(ConnectionProfile.ID, PGRelationRef, PGTrigger)
        /// A row that says something: loading, an error with Retry, or that a folder is empty.
        case message(String, isError: Bool, retry: (() -> Void)?)
    }

    let key: String
    var kind: Kind

    init(key: String, kind: Kind) {
        self.key = key
        self.kind = kind
    }

    /// What the toolbar and menus act on when the row is selected: a table's columns, keys, indexes and triggers
    /// stand for their table.
    var selection: PostgresTreeSelection? {
        switch kind {
        case .connection(let id): .connection(id)
        case .database(let id, let name): .database(id, name)
        case .schema(let id, let database, let schema): .schema(id, database: database, schema: schema)
        case .folder(let id, let database, let schema, let folder): .folder(id, database: database, schema: schema, folder)
        case .relation(let id, let relation), .relationFolder(let id, let relation, _): .relation(id, relation.ref)
        case .column(let id, let relation, _, _), .constraint(let id, let relation, _), .index(let id, let relation, _),
             .trigger(let id, let relation, _):
            .relation(id, relation)
        case .function(let id, let database, let function): .function(id, database: database, schema: function.schema, oid: function.oid)
        case .message: nil
        }
    }

    /// The connection the row is in.
    var connectionID: ConnectionProfile.ID? { selection?.connectionID }
}

extension PostgresTreeItem.Kind {
    /// A table's folder, a column, a key, an index or a trigger: its name matters more than the detail beside it.
    var namesFirst: Bool {
        switch self {
        case .relationFolder, .column, .constraint, .index, .trigger: true
        default: false
        }
    }
}

/// The folders under a table or view in the explorer.
enum PostgresRelationFolder: String, CaseIterable, Hashable {
    case columns = "Columns"
    case constraints = "Keys and Constraints"
    case indexes = "Indexes"
    case triggers = "Triggers"
    case partitions = "Partitions"

    /// A short name for the explorer's row keys.
    var key: String {
        switch self {
        case .columns: "columns"
        case .constraints: "keys"
        case .indexes: "indexes"
        case .triggers: "triggers"
        case .partitions: "partitions"
        }
    }
}

/// The PostgreSQL window's sidebar: every connected server, the databases on it (all of them, or only the
/// connection's own), each database's schemas, and each schema's tables, views, materialized views, functions and
/// sequences in folders. Databases list their schemas when they're first opened, schemas what's in them, and tables
/// and views their columns, keys and constraints, indexes and triggers. Double-clicking a table or view (or Return)
/// opens its rows in a new tab; each row's context menu has what can be done to it (PostgresExplorerMenus.swift), and
/// tables, views, columns and functions drag out as their names, for editors. Several rows can be selected
/// (Shift-click, ⌘-click): their menu exports, copies, refreshes, truncates and drops their tables together.
final class PostgresExplorerController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    let app: AppModel
    /// The window's connections and tabs.
    let workspace: PostgresWorkspaceModel
    let outline = PostgresOutlineView()
    private var items: [String: PostgresTreeItem] = [:]
    private var childRows: [String: [PostgresTreeItem]] = [:]
    private var roots: [PostgresTreeItem] = []
    private var isReloading = false
    /// "Not connected", shown in place of the tree when nothing is connected.
    private var emptyView: NSView?
    /// Opens the Connection Manager (set by the window).
    var onConnect: (() -> Void)?

    init(app: AppModel, workspace: PostgresWorkspaceModel) {
        self.app = app
        self.workspace = workspace
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The window the explorer is in, whose commands its menus use.
    var windowController: PostgresWindowController? { view.window?.windowController as? PostgresWindowController }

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
        outline.setAccessibilityLabel("Databases")
        scroll.documentView = outline
        NotificationCenter.default.addObserver(self, selector: #selector(columnResized(_:)), name: NSOutlineView.columnDidResizeNotification,
                                               object: outline)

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
        var newItems: [String: PostgresTreeItem] = [:]
        var newChildren: [String: [PostgresTreeItem]] = [:]
        func make(_ key: String, _ kind: PostgresTreeItem.Kind) -> PostgresTreeItem {
            let item = items[key] ?? PostgresTreeItem(key: key, kind: kind)
            item.kind = kind
            newItems[key] = item
            return item
        }
        var newRoots: [PostgresTreeItem] = []
        for connection in workspace.connections {
            let id = connection.id
            let connectionKey = Self.connectionKey(id)
            newRoots.append(make(connectionKey, .connection(id)))
            var rows: [PostgresTreeItem] = []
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
                        let databaseKey = Self.databaseKey(id, database.name)
                        rows.append(make(databaseKey, .database(id, database.name)))
                        newChildren[databaseKey] = schemaRows(database, connectionID: id, key: databaseKey, make: make, children: &newChildren)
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
        let selectedKey = (outline.item(atRow: outline.selectedRow) as? PostgresTreeItem)?.key
        let selectedKeys = outline.selectedRowIndexes.compactMap { (outline.item(atRow: $0) as? PostgresTreeItem)?.key }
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

    private func schemaRows(_ database: PostgresDatabaseNode, connectionID id: ConnectionProfile.ID, key: String,
                            make: (String, PostgresTreeItem.Kind) -> PostgresTreeItem, children: inout [String: [PostgresTreeItem]]) -> [PostgresTreeItem] {
        if let error = database.error {
            return [make(key + "/error", .message(error, isError: true, retry: { [weak database] in
                Task { await database?.loadSchemas() }
            }))]
        }
        guard let schemas = database.schemas else {
            return [make(key + "/loading", .message(database.isLoading ? "Loading schemas…" : "", isError: false, retry: nil))]
        }
        let rows = schemas.map { schema in
            let schemaKey = Self.schemaKey(id, database.name, schema.name)
            children[schemaKey] = folderRows(schema, connectionID: id, key: schemaKey, make: make, children: &children)
            return make(schemaKey, .schema(id, database: database.name, schema: schema.name))
        }
        return rows.isEmpty ? [make(key + "/empty", .message("No schemas", isError: false, retry: nil))] : rows
    }

    private func folderRows(_ schema: PostgresSchemaNode, connectionID id: ConnectionProfile.ID, key: String,
                            make: (String, PostgresTreeItem.Kind) -> PostgresTreeItem, children: inout [String: [PostgresTreeItem]]) -> [PostgresTreeItem] {
        if let error = schema.error {
            return [make(key + "/error", .message(error, isError: true, retry: { [weak schema] in
                Task { await schema?.loadObjects() }
            }))]
        }
        guard schema.isLoaded else {
            return [make(key + "/loading", .message(schema.isLoading ? "Loading…" : "", isError: false, retry: nil))]
        }
        var folders: [PostgresTreeItem] = []
        for folder in PostgresObjectFolder.allCases {
            let folderKey = key + "/f/" + folder.key
            if folder == .functions {
                children[folderKey] = (schema.functions ?? []).map { function in
                    make(folderKey + "/" + Self.escape("\(function.oid)"), .function(id, database: schema.database, function))
                }
            } else {
                let relations = schema.relations(in: folder)
                // A partition is listed under its partitioned table, when that's in the same folder. Names are told
                // apart scalar by scalar, as PostgreSQL does.
                let names = Set(relations.map { ScalarName($0.ref.name) })
                func parent(_ relation: PGRelation) -> ScalarName? {
                    guard let parent = relation.partitionOf else { return nil }
                    if names.contains(ScalarName(parent)) { return ScalarName(parent) }
                    let unqualified = parent.split(separator: ".").last.map { ScalarName(String($0).trimmingCharacters(in: CharacterSet(charactersIn: "\""))) }
                    return unqualified.flatMap { names.contains($0) ? $0 : nil }
                }
                let partitions = Dictionary(grouping: relations.filter { parent($0) != nil }) { parent($0) ?? ScalarName("") }
                func rows(_ relations: [PGRelation], under parentKey: String) -> [PostgresTreeItem] {
                    relations.map { relation in
                        let relationKey = parentKey + "/" + Self.escape(relation.ref.name)
                        var own = relationRows(relation, schema: schema, connectionID: id, key: relationKey, make: make, children: &children)
                        if let partitions = partitions[ScalarName(relation.ref.name)], !partitions.isEmpty {
                            let partitionsKey = relationKey + "/rf/" + PostgresRelationFolder.partitions.key
                            children[partitionsKey] = rows(partitions, under: partitionsKey)
                            own.append(make(partitionsKey, .relationFolder(id, relation, .partitions)))
                        }
                        if !own.isEmpty { children[relationKey] = own }
                        return make(relationKey, .relation(id, relation))
                    }
                }
                children[folderKey] = rows(relations.filter { parent($0) == nil }, under: folderKey)
            }
            folders.append(make(folderKey, .folder(id, database: schema.database, schema: schema.name, folder)))
        }
        return folders
    }

    /// What's under a table or view: a folder each for its columns, keys and constraints, indexes and triggers (the
    /// last three only when it has some), once they're read; until then a row saying they're loading (or nothing,
    /// before it's opened). Sequences have nothing under them.
    private func relationRows(_ relation: PGRelation, schema: PostgresSchemaNode, connectionID id: ConnectionProfile.ID, key: String,
                              make: (String, PostgresTreeItem.Kind) -> PostgresTreeItem,
                              children: inout [String: [PostgresTreeItem]]) -> [PostgresTreeItem] {
        guard relation.kind != .sequence else { return [] }
        let name = relation.ref.name
        guard let details = schema.details[ScalarName(name)] else {
            if let error = schema.detailErrors[ScalarName(name)] {
                return [make(key + "/error", .message(error, isError: true, retry: { [weak schema] in
                    Task { await schema?.loadDetails(of: name) }
                }))]
            }
            return [make(key + "/loading", .message(schema.loadingDetails.contains(ScalarName(name)) ? "Loading…" : "", isError: false, retry: nil))]
        }
        let ref = relation.ref
        var rows: [PostgresTreeItem] = []
        func folder(_ folder: PostgresRelationFolder, _ rowsInFolder: (String) -> [PostgresTreeItem]) {
            let folderKey = key + "/rf/" + folder.key
            let folderRows = rowsInFolder(folderKey)
            guard folder == .columns || !folderRows.isEmpty else { return }
            children[folderKey] = folderRows
            rows.append(make(folderKey, .relationFolder(id, relation, folder)))
        }
        let foreignKeyColumns = Set(details.constraints.filter { $0.kind == .foreignKey }.flatMap(\.columns))
        folder(.columns) { folderKey in
            details.columns.map { column in
                make(folderKey + "/" + Self.escape(column.name),
                     .column(id, ref, column, isForeignKey: column.references != nil || foreignKeyColumns.contains(column.name)))
            }
        }
        folder(.constraints) { folderKey in
            details.constraints.filter { $0.kind != .notNull }.map { make(folderKey + "/" + Self.escape($0.name), .constraint(id, ref, $0)) }
        }
        folder(.indexes) { folderKey in
            details.indexes.map { make(folderKey + "/" + Self.escape($0.name), .index(id, ref, $0)) }
        }
        folder(.triggers) { folderKey in
            details.triggers.map { make(folderKey + "/" + Self.escape($0.name), .trigger(id, ref, $0)) }
        }
        return rows
    }

    // MARK: Keys

    /// A name as part of a key: "/" (and "%", which escapes it) can't stand for themselves, and a scalar outside ASCII
    /// is written as its UTF-8 bytes, so two names that differ only in how an accent is written (two objects to
    /// PostgreSQL) make two keys, which as `String`s they wouldn't.
    nonisolated private static func escape(_ name: String) -> String {
        var escaped = ""
        for scalar in name.unicodeScalars {
            switch scalar {
            case "%": escaped += "%25"
            case "/": escaped += "%2F"
            case _ where scalar.isASCII: escaped.unicodeScalars.append(scalar)
            default: for byte in String(scalar).utf8 { escaped += String(format: "%%%02X", byte) }
            }
        }
        return escaped
    }

    private static func connectionKey(_ id: ConnectionProfile.ID) -> String { "c/\(id)" }
    private static func databaseKey(_ id: ConnectionProfile.ID, _ database: String) -> String { connectionKey(id) + "/d/" + escape(database) }
    private static func schemaKey(_ id: ConnectionProfile.ID, _ database: String, _ schema: String) -> String {
        databaseKey(id, database) + "/s/" + escape(schema)
    }

    /// The row showing what's selected: found by its key, or (for a table, whose folder and parent table aren't in the
    /// selection) by looking for the table's own row.
    private func item(for selection: PostgresTreeSelection) -> PostgresTreeItem? {
        let key: String? = switch selection {
        case .connection(let id): Self.connectionKey(id)
        case .database(let id, let name): Self.databaseKey(id, name)
        case .schema(let id, let database, let schema): Self.schemaKey(id, database, schema)
        case .folder(let id, let database, let schema, let folder): Self.schemaKey(id, database, schema) + "/f/" + folder.key
        case .function(let id, let database, let schema, let oid): Self.schemaKey(id, database, schema) + "/f/functions/\(oid)"
        case .relation: nil
        }
        if let key { return items[key] }
        guard case .relation(let id, let ref) = selection else { return nil }
        return items.values.first { item in
            if case .relation(let itemID, let relation) = item.kind { itemID == id && relation.ref == ref } else { false }
        }
    }

    private func revealAndSelect(_ item: PostgresTreeItem) {
        expandAncestors(of: item)
        let row = outline.row(forItem: item)
        if row >= 0, outline.selectedRow != row || outline.numberOfSelectedRows > 1 {
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
    }

    /// Opens each row above a row, from the top: the outline only knows a row's parent once the parent is open.
    private func expandAncestors(of item: PostgresTreeItem) {
        var prefix = ""
        for part in item.key.split(separator: "/", omittingEmptySubsequences: false).dropLast() {
            prefix = prefix.isEmpty ? String(part) : prefix + "/" + part
            if let ancestor = items[prefix], ancestor !== item, !outline.isItemExpanded(ancestor) { outline.expandItem(ancestor) }
        }
    }

    /// Selects again the several rows the workspace has selected: the rows selected before that still stand for one of
    /// them (a table's column stands for its table), and the rows its other selections name. Rows that aren't there
    /// any more are left out; the workspace keeps its selections.
    private func restoreSeveral(keeping selectedKeys: [String]) {
        let wanted = workspace.treeSelections
        var chosen: [PostgresTreeItem] = []
        var found: [PostgresTreeSelection] = []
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
    var selectedItems: [PostgresTreeItem] {
        outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? PostgresTreeItem }
    }

    /// Selects rows in the explorer and the workspace, as Shift- and ⌘-clicking them does (for the self-test).
    func select(_ selections: [PostgresTreeSelection]) {
        workspace.treeSelections = selections.count > 1 ? selections : []
        workspace.treeSelection = selections.last
        reload()
    }

    // MARK: Data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let item = item as? PostgresTreeItem else { return roots.count }
        return childRows[item.key]?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let item = item as? PostgresTreeItem else { return roots[index] }
        return childRows[item.key]?[index] ?? roots[0]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let item = item as? PostgresTreeItem else { return false }
        switch item.kind {
        case .connection, .database, .schema: return true
        case .folder, .relation, .relationFolder: return !(childRows[item.key] ?? []).isEmpty
        case .function, .column, .constraint, .index, .trigger, .message: return false
        }
    }

    // MARK: Dragging

    /// Tables, views and functions drag out as their qualified names, columns and schemas as their own: text for the
    /// console and other editors.
    /// A row drags out as everything it can be: tables as a copy, to drop on a schema of any connection; a column as a
    /// column for the visual query builder; and its name as SQL text, for editors.
    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        guard let item = item as? PostgresTreeItem else { return nil }
        let text = Self.dragText(item.kind)
        let pasteboardItem: NSPasteboardItem
        if let tables = tableCopyItem(for: item) {
            pasteboardItem = tables
        } else if case .column(_, let relation, let column, _) = item.kind {
            pasteboardItem = PostgresColumnDrag(column: column.name, relation: relation, typeName: column.type.name).pasteboardItem(using: PostgresDialect())
        } else if text != nil {
            pasteboardItem = NSPasteboardItem()
        } else {
            return nil
        }
        // An editor takes the name of what's dragged (a schema's own, not its tables').
        if let text { pasteboardItem.setString(text, forType: .string) }
        return pasteboardItem
    }

    static func dragText(_ kind: PostgresTreeItem.Kind) -> String? {
        switch kind {
        case .relation(_, let relation): relation.ref.qualifiedName
        case .column(_, _, let column, _): PostgresSQL.quoteIdentifier(column.name)
        case .function(_, _, let function): PostgresSQL.quoteIdentifier(function.schema) + "." + PostgresSQL.quoteIdentifier(function.name)
        case .schema(_, _, let schema): PostgresSQL.quoteIdentifier(schema)
        default: nil
        }
    }

    // MARK: Delegate

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? PostgresTreeItem else { return nil }
        let cell = outlineView.makeView(withIdentifier: TreeCellView.identifier, owner: self) as? TreeCellView ?? TreeCellView()
        configure(cell, item)
        return cell
    }

    private func configure(_ cell: TreeCellView, _ item: PostgresTreeItem) {
        cell.configure(item, workspace: workspace, childCount: childRows[item.key]?.count ?? 0)
        let row = outline.row(forItem: item)
        if item.kind.namesFirst, row >= 0 { cell.fitDetail(within: outline.frameOfCell(atColumn: 0, row: row).width) }
    }

    /// The sidebar changed width: the rows whose details give way to their names fit them again.
    @objc private func columnResized(_ notification: Notification) {
        outline.enumerateAvailableRowViews { rowView, row in
            guard let cell = rowView.view(atColumn: 0) as? TreeCellView, let item = outline.item(atRow: row) as? PostgresTreeItem,
                  item.kind.namesFirst else { return }
            configure(cell, item)
        }
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        guard let item = item as? PostgresTreeItem, case .message = item.kind else { return true }
        return false
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isReloading else { return }
        // Every row selected, each selection once (a table and its columns are one), and the row clicked last.
        var selections: [PostgresTreeSelection] = []
        for item in selectedItems {
            if let selection = item.selection, !selections.contains(selection) { selections.append(selection) }
        }
        let primary = selectedItem?.selection ?? selections.last
        let several = selections.count > 1 ? selections : []
        if workspace.treeSelections != several { workspace.treeSelections = several }
        if workspace.treeSelection != primary { workspace.treeSelection = primary }
    }

    func outlineViewItemWillExpand(_ notification: Notification) {
        guard !isReloading, let item = notification.userInfo?["NSObject"] as? PostgresTreeItem else { return }
        switch item.kind {
        case .database(let id, let name):
            guard let database = workspace.connection(id)?.database(name), database.schemas == nil, !database.isLoading else { return }
            Task { await database.loadSchemas() }
        case .schema(let id, let database, let name):
            guard let schema = workspace.connection(id)?.database(database)?.schema(name), !schema.isLoaded, !schema.isLoading else { return }
            Task { await schema.loadObjects() }
        case .relation(let id, let relation):
            // Opening a table or view reads its columns, keys, indexes and triggers.
            guard relation.kind != .sequence, let schema = workspace.schemaNode(of: relation.ref, in: id),
                  schema.details[ScalarName(relation.ref.name)] == nil, !schema.loadingDetails.contains(ScalarName(relation.ref.name)) else { return }
            Task { await schema.loadDetails(of: relation.ref.name) }
        default:
            break
        }
    }

    @objc private func doubleClicked(_ sender: Any?) {
        let row = outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row) as? PostgresTreeItem else { return }
        switch item.kind {
        case .relation(_, let relation) where relation.kind.hasRows:
            open(item)
        case .column(let id, let relation, let column, _):
            guard let connection = workspace.connection(id) else { return }
            workspace.openStructure(relation, in: connection).structure?.select(.columns, column.name)
        case .constraint(let id, let relation, let constraint):
            guard let connection = workspace.connection(id) else { return }
            workspace.openStructure(relation, in: connection).structure?.select(.constraints, constraint.name)
        case .index(let id, let relation, let index):
            guard let connection = workspace.connection(id) else { return }
            workspace.openStructure(relation, in: connection).structure?.select(.indexes, index.name)
        case .trigger(let id, let relation, let trigger):
            guard let connection = workspace.connection(id) else { return }
            workspace.openStructure(relation, in: connection).structure?.select(.triggers, trigger.name)
        case .function(let id, let database, let function):
            guard let connection = workspace.connection(id) else { return }
            workspace.openDDL(.function(database: database, oid: function.oid), named: function.name, schema: function.schema, in: connection)
        case .message(_, _, let retry?):
            retry()
        default:
            if outline.isItemExpanded(item) { outline.collapseItem(item) } else { outline.expandItem(item) }
        }
    }

    /// Return: the selected table or view opens, as double-clicking it does.
    func openSelected() {
        guard let item = outline.item(atRow: outline.selectedRow) as? PostgresTreeItem else { return }
        open(item)
    }

    private func open(_ item: PostgresTreeItem) {
        guard case .relation(let id, let relation) = item.kind, relation.kind.hasRows, let connection = workspace.connection(id) else { return }
        workspace.openTable(relation.ref, in: connection)
    }

    /// The row selected, if any.
    var selectedItem: PostgresTreeItem? { outline.item(atRow: outline.selectedRow) as? PostgresTreeItem }

    /// Refresh: the selected connection lists its databases again (or connects again, after a failure), a database
    /// its schemas, a schema (or anything in it) what's in it, and a table its columns, keys, indexes and triggers.
    /// With several rows selected, each of them; with nothing selected, the window's only connection is refreshed.
    func refreshSelection() {
        let rows = selectedItems
        if !rows.isEmpty {
            refresh(rows)
        } else if workspace.connections.count == 1, let connection = workspace.connections.first {
            refresh(connection)
        }
    }

    /// Refreshes rows: each connection, database and schema once, however many of its rows there are, and each table's
    /// details once.
    func refresh(_ rows: [PostgresTreeItem]) {
        var done: Set<String> = []
        for item in rows {
            guard done.insert(Self.refreshTarget(item)).inserted else { continue }
            refresh(item)
        }
    }

    /// What refreshing a row reads again: its connection's databases, its database's schemas, its schema's objects, its
    /// table's details.
    private static func refreshTarget(_ item: PostgresTreeItem) -> String {
        switch item.kind {
        case .connection(let id): connectionKey(id)
        case .database(let id, let name): databaseKey(id, name)
        case .schema(let id, let database, let schema), .folder(let id, let database, let schema, _): schemaKey(id, database, schema)
        case .function(let id, let database, let function): schemaKey(id, database, function.schema)
        case .relation(let id, let relation), .relationFolder(let id, let relation, _):
            schemaKey(id, relation.ref.database, relation.ref.schema) + "/r/" + escape(relation.ref.name)
        case .column(let id, let relation, _, _), .constraint(let id, let relation, _), .index(let id, let relation, _), .trigger(let id, let relation, _):
            schemaKey(id, relation.database, relation.schema) + "/details/" + escape(relation.name)
        case .message: item.key
        }
    }

    func refresh(_ connection: PostgresOpenConnection) {
        if case .failed = connection.state { connection.start() } else { Task { await connection.loadDatabases() } }
    }

    func refresh(_ item: PostgresTreeItem) {
        switch item.kind {
        case .connection(let id):
            guard let connection = workspace.connection(id) else { return }
            refresh(connection)
        case .database(let id, let name):
            guard let database = workspace.connection(id)?.database(name) else { return }
            Task { await database.loadSchemas() }
        case .schema(let id, let database, let schema), .folder(let id, let database, let schema, _):
            guard let node = workspace.connection(id)?.database(database)?.schema(schema) else { return }
            Task { await node.loadObjects() }
        case .relation(let id, let relation), .relationFolder(let id, let relation, _):
            // The schema's list (for its estimates and sizes), and this table's details if they're shown.
            guard let node = workspace.schemaNode(of: relation.ref, in: id) else { return }
            Task {
                await node.loadObjects(reloadingDetails: false)
                if node.details[ScalarName(relation.ref.name)] != nil || node.detailErrors[ScalarName(relation.ref.name)] != nil {
                    await node.loadDetails(of: relation.ref.name)
                }
            }
        case .column(let id, let relation, _, _), .constraint(let id, let relation, _), .index(let id, let relation, _),
             .trigger(let id, let relation, _):
            guard let node = workspace.schemaNode(of: relation, in: id) else { return }
            Task { await node.loadDetails(of: relation.name) }
        case .function(let id, let database, let function):
            guard let node = workspace.connection(id)?.database(database)?.schema(function.schema) else { return }
            Task { await node.loadObjects() }
        case .message(_, _, let retry):
            retry?()
        }
    }

    /// Selects a row by what it shows and opens it, opening the rows above it too (for debug runs' screenshots).
    func reveal(_ selection: PostgresTreeSelection) {
        guard let item = item(for: selection) else { return }
        revealAndSelect(item)
        outline.expandItem(item)
    }

    /// Opens one of a table's folders (its columns, say), once the table's details are read: for debug runs and the
    /// self-test.
    func revealFolder(_ folder: PostgresRelationFolder, of relation: PGRelationRef, in id: ConnectionProfile.ID) {
        guard let table = item(for: .relation(id, relation)) else { return }
        revealAndSelect(table)
        outline.expandItem(table)
        if let row = childRows[table.key]?.first(where: { if case .relationFolder(_, _, folder) = $0.kind { true } else { false } }) {
            outline.expandItem(row)
        }
    }

    /// The row showing a selection (a table's own row, for a table), for debug runs and the self-test.
    func treeItem(for selection: PostgresTreeSelection) -> PostgresTreeItem? { item(for: selection) }

    /// Selects a row, opening the rows above it.
    func select(_ item: PostgresTreeItem) { revealAndSelect(item) }

    /// Selects a row and opens its context menu by it (for debug runs' screenshots).
    func popUpMenu(for item: PostgresTreeItem) {
        revealAndSelect(item)
        let row = outline.row(forItem: item)
        guard row >= 0 else { return }
        let menu = NSMenu()
        build(menu, for: item)
        let rect = outline.rect(ofRow: row)
        menu.popUp(positioning: nil, at: NSPoint(x: rect.minX + 70, y: rect.maxY - 2), in: outline)
    }

    /// The rows under a row, for the self-test.
    func children(of selection: PostgresTreeSelection) -> [PostgresTreeItem] {
        item(for: selection).flatMap { childRows[$0.key] } ?? []
    }

    func children(of item: PostgresTreeItem) -> [PostgresTreeItem] {
        childRows[item.key] ?? []
    }

    /// The row with this key, for the self-test.
    func row(_ key: String) -> PostgresTreeItem? { items[key] }
}

/// The outline: Return opens the selected table, as double-clicking does.
final class PostgresOutlineView: NSOutlineView {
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
    /// A row of the PostgreSQL explorer, in the connection tree's style: connections with their color, databases with
    /// their size, folders with how many objects they hold, tables with about how many rows they have, and columns
    /// with their type.
    func configure(_ item: PostgresTreeItem, workspace: PostgresWorkspaceModel, childCount: Int) {
        reset()
        toolTip = nil
        defer { fitDetail(item.kind) }
        switch item.kind {
        case .connection(let id):
            let connection = workspace.connection(id)
            label.stringValue = connection?.name ?? ""
            label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
            icon.isHidden = true
            dot.isHidden = false
            dot.layer?.backgroundColor = Theme.connectionColorNS(connection?.saved.color ?? .default).cgColor
            dot.layer?.borderColor = NSColor.separatorColor.cgColor
            lock.isHidden = connection?.isReadOnly != true
            if case .connecting? = connection?.state { spinner.startAnimation(nil) }
            if connection?.isLoadingDatabases == true { spinner.startAnimation(nil) }
            toolTip = connection?.profile.serverDescription
            setAccessibilityLabel(label.stringValue + (connection?.isReadOnly == true ? ", read-only" : ""))
        case .database(let id, let name):
            label.stringValue = name
            icon.image = NSImage(systemSymbolName: "cylinder", accessibilityDescription: "database")
            let node = workspace.connection(id)?.database(name)
            if let size = node?.info?.size, size > 0 {
                detail.stringValue = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
            }
            if node?.isLoading == true { spinner.startAnimation(nil) }
            toolTip = node?.info?.comment
            setAccessibilityLabel(name)
        case .schema(let id, let database, let name):
            label.stringValue = name
            icon.image = NSImage(systemSymbolName: "square.3.layers.3d", accessibilityDescription: "schema")
            let node = workspace.connection(id)?.database(database)?.schema(name)
            if node?.isLoading == true { spinner.startAnimation(nil) }
            toolTip = node?.info.comment
            setAccessibilityLabel(name + ", schema")
        case .folder(_, _, _, let folder):
            label.stringValue = folder.rawValue
            icon.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            icon.contentTintColor = .secondaryLabelColor
            detail.stringValue = "\(childCount)"
            setAccessibilityLabel("\(folder.rawValue), \(childCount)")
        case .relation(let id, let relation):
            label.stringValue = relation.ref.name
            icon.image = NSImage(systemSymbolName: Self.symbol(relation.kind), accessibilityDescription: nil)
            // The planner's estimate, for what keeps rows of its own (a partitioned table's are in its partitions).
            let rows = relation.kind == .table || relation.kind == .materializedView ? relation.estimatedRows : -1
            if rows >= 0 { detail.stringValue = rows.formatted() }
            if workspace.schemaNode(of: relation.ref, in: id)?.loadingDetails.contains(ScalarName(relation.ref.name)) == true {
                detail.stringValue = ""
                spinner.startAnimation(nil)
            }
            var tip = relation.kind.displayName
            if rows >= 0 { tip += " · about \(rows.formatted()) \(rows == 1 ? "row" : "rows")" }
            if let size = relation.totalSize { tip += " · " + ByteCountFormatter.string(fromByteCount: size, countStyle: .file) }
            if let comment = relation.comment, !comment.isEmpty { tip += "\n" + comment }
            toolTip = tip
            setAccessibilityLabel("\(relation.ref.name), \(relation.kind.displayName.lowercased())")
        case .function(_, _, let function):
            label.stringValue = function.signature
            icon.image = NSImage(systemSymbolName: "function", accessibilityDescription: nil)
            let returns = function.result.isEmpty ? "" : " returning \(function.result)"
            toolTip = "\(function.kind.rawValue.capitalized)\(returns), in \(function.language)" + (function.comment.map { "\n" + $0 } ?? "")
            setAccessibilityLabel("\(function.name), \(function.kind.rawValue)")
        case .relationFolder(_, _, let folder):
            label.stringValue = folder.rawValue
            icon.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            icon.contentTintColor = .secondaryLabelColor
            detail.stringValue = "\(childCount)"
            setAccessibilityLabel("\(folder.rawValue), \(childCount)")
        case .column(_, _, let column, let isForeignKey):
            label.stringValue = column.name
            detail.stringValue = Self.shortType(column.type.name)
            if column.isPrimaryKey {
                icon.image = NSImage(systemSymbolName: "key.fill", accessibilityDescription: "primary key")
                icon.contentTintColor = Theme.objectIdNS
            } else if isForeignKey {
                icon.image = NSImage(systemSymbolName: "key", accessibilityDescription: "foreign key")
                icon.contentTintColor = Theme.accentNS
            } else {
                icon.image = NSImage(systemSymbolName: Self.symbol(column.type.category), accessibilityDescription: nil)
                icon.contentTintColor = .secondaryLabelColor
            }
            var tip = column.type.name + (column.isNullable ? "" : " · not null")
            if let expression = column.generatedExpression {
                tip += " · generated from " + expression
            } else if column.identity != .none {
                tip += column.identity == .always ? " · identity (always)" : " · identity (by default)"
            } else if let expression = column.defaultExpression {
                tip += " · default " + expression
            }
            if let target = column.references { tip += "\nReferences " + target.table.qualifiedName + " (" + target.columns.joined(separator: ", ") + ")" }
            if let comment = column.comment, !comment.isEmpty { tip += "\n" + comment }
            toolTip = tip
            let role = column.isPrimaryKey ? ", primary key" : isForeignKey ? ", foreign key" : ""
            setAccessibilityLabel("\(column.name), \(column.type.name)\(role)")
        case .constraint(_, let relation, let constraint):
            label.stringValue = constraint.name
            label.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            icon.image = NSImage(systemSymbolName: Self.symbol(constraint.kind), accessibilityDescription: nil)
            icon.contentTintColor = constraint.kind == .primaryKey ? Theme.objectIdNS : Theme.accentNS
            detail.stringValue = Self.summary(constraint, on: relation)
            toolTip = constraint.definition + (constraint.isValidated ? "" : "\nNot yet checked against the rows already there (NOT VALID).")
                + (constraint.comment.map { "\n" + $0 } ?? "")
            setAccessibilityLabel("\(constraint.name), \(Self.summary(constraint, on: relation))")
        case .index(_, _, let index):
            label.stringValue = index.name
            label.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            if index.isValid {
                icon.image = NSImage(systemSymbolName: "list.number", accessibilityDescription: nil)
            } else {
                icon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "invalid")
                icon.contentTintColor = Theme.dangerNS
            }
            detail.stringValue = Self.summary(index)
            toolTip = index.definition + (index.isValid ? "" : "\nInvalid: an unfinished or failed CREATE INDEX CONCURRENTLY. Drop it and make it again.")
                + (index.comment.map { "\n" + $0 } ?? "")
            setAccessibilityLabel("\(index.name), \(Self.summary(index)) index")
        case .trigger(_, _, let trigger):
            label.stringValue = trigger.name
            label.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            icon.image = NSImage(systemSymbolName: trigger.isEnabled ? "bolt" : "bolt.slash", accessibilityDescription: nil)
            if !trigger.isEnabled { icon.contentTintColor = .secondaryLabelColor }
            detail.stringValue = Self.timing(trigger)
            toolTip = trigger.definition + (trigger.isEnabled ? "" : "\nDisabled.") + (trigger.comment.map { "\n" + $0 } ?? "")
            setAccessibilityLabel("\(trigger.name), trigger" + (trigger.isEnabled ? "" : ", disabled"))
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

    /// A column's, a key's or an index's name matters more than what's beside it (its type, its kind): the name keeps
    /// its room, and the detail shows only when it fits whole (`fitDetail(within:)`).
    private func fitDetail(_ kind: PostgresTreeItem.Kind) {
        detail.setContentCompressionResistancePriority(kind.namesFirst ? .defaultLow - 1 : .required, for: .horizontal)
    }

    /// Leaves the detail out when it wouldn't fit beside the whole name in a cell `width` wide.
    func fitDetail(within width: CGFloat) {
        guard !detail.stringValue.isEmpty else { return }
        // The icon and its margins, the space before the detail, and the margin after it.
        let needed = 25 + label.intrinsicContentSize.width + 6 + detail.intrinsicContentSize.width + 4
        if needed > width { detail.stringValue = "" }
    }

    /// Each kind of relation's icon.
    static func symbol(_ kind: PGRelationKind) -> String {
        switch kind {
        case .table, .partitionedTable: "tablecells"
        case .foreignTable: "tablecells.badge.ellipsis"
        case .view: "eye"
        case .materializedView: "eye.square"
        case .sequence: "number"
        }
    }

    /// A column's icon, from its type.
    static func symbol(_ category: PGTypeCategory) -> String {
        switch category {
        case .boolean: "checkmark.square"
        case .integer, .decimal, .floatingPoint, .money, .bitString: "number"
        case .text: "textformat"
        case .binary: "doc"
        case .json: "curlybraces"
        case .xml: "chevron.left.forwardslash.chevron.right"
        case .uuid: "barcode"
        case .date: "calendar"
        case .time: "clock"
        case .timestamp: "calendar.badge.clock"
        case .interval: "timer"
        case .network: "network"
        case .geometric: "triangle"
        case .textSearch: "magnifyingglass"
        case .range: "arrow.left.and.right"
        case .array: "square.stack"
        case .enumeration: "list.bullet"
        case .composite: "rectangle.3.group"
        case .other: "circle.dashed"
        }
    }

    /// Each kind of constraint's icon.
    static func symbol(_ kind: PGConstraint.Kind) -> String {
        switch kind {
        case .primaryKey: "key.fill"
        case .foreignKey: "key"
        case .unique: "checkmark.seal"
        case .check: "checkmark.shield"
        case .exclusion: "xmark.shield"
        case .notNull: "exclamationmark.circle"
        }
    }

    /// A type's shorter name for the tree: timestamptz for "timestamp with time zone", varchar(40) for "character
    /// varying(40)".
    static func shortType(_ name: String) -> String {
        let names = [("timestamp with time zone", "timestamptz"), ("timestamp without time zone", "timestamp"),
                     ("time with time zone", "timetz"), ("time without time zone", "time"), ("character varying", "varchar"),
                     ("double precision", "float8"), ("character", "char"), ("bit varying", "varbit")]
        for (long, short) in names where name.hasPrefix(long) {
            return short + name.dropFirst(long.count)
        }
        return name
    }

    /// "primary key", "→ customers", "unique", "check", "exclusion".
    static func summary(_ constraint: PGConstraint, on relation: PGRelationRef) -> String {
        switch constraint.kind {
        case .primaryKey: return "primary key"
        case .foreignKey:
            guard let target = constraint.foreignKey?.table else { return "foreign key" }
            return "→ " + (target.schema == relation.schema ? target.name : target.schema + "." + target.name)
        case .unique: return "unique"
        case .check: return "check"
        case .exclusion: return "exclusion"
        case .notNull: return "not null"
        }
    }

    /// "unique · btree", "gin".
    static func summary(_ index: PGIndex) -> String {
        guard index.isValid else { return "invalid" }
        return (index.isPrimary ? "primary · " : index.isUnique ? "unique · " : "") + index.method
    }

    private static let timingPattern = try? NSRegularExpression(pattern: #"\b(BEFORE|AFTER|INSTEAD OF)\s+(.+?)\s+ON\s"#)

    /// "before update", "after insert or delete", from a trigger's definition.
    static func timing(_ trigger: PGTrigger) -> String {
        guard let regex = timingPattern,
              let match = regex.firstMatch(in: trigger.definition, range: NSRange(trigger.definition.startIndex..., in: trigger.definition)),
              let when = Range(match.range(at: 1), in: trigger.definition), let events = Range(match.range(at: 2), in: trigger.definition)
        else { return "" }
        let what = trigger.definition[events].replacingOccurrences(of: #"\s+OF\s+.*"#, with: "", options: .regularExpression)
        return (trigger.definition[when] + " " + what).lowercased()
    }
}
