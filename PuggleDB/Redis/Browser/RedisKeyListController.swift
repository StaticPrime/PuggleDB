import AppKit
import PuggleDBKit
import SwiftUI

/// A row of the key tree: a folder or a key. Rows are kept by identity between rebuilds, so the outline keeps what's
/// open and selected.
final class RedisKeyTreeItem: NSObject {
    let id: RedisKeyTree.NodeID
    var node: RedisKeyTree.Node

    init(node: RedisKeyTree.Node) {
        id = node.id
        self.node = node
    }

    var key: RedisKey? {
        if case .key(let leaf) = node { leaf.key } else { nil }
    }

    var folder: RedisKeyTree.Folder? {
        if case .folder(let folder) = node { folder } else { nil }
    }
}

/// The Browser's key list in AppKit, kept by the tab's model so its scroll position and selection last while another
/// tab is in front: a table with real column headers (type, name, time to live, length, memory; click a header to
/// sort) or an outline of folders split on the connection's delimiters, each folder with its keys and its share of the
/// keys loaded. What a row shows about its key is read a moment after it comes into view. Each row has a context
/// menu; ⌘C copies the selected names, and the Delete key deletes the selected keys after asking.
final class RedisKeyListController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate,
                                    NSMenuDelegate {
    private unowned let model: RedisBrowserModel
    /// What the SwiftUI view shows: the table or the outline, whichever the model's view mode says.
    let container = NSView()
    let table = RedisKeyTableView()
    let outline = RedisKeyOutlineView()
    private let tableScroll = NSScrollView()
    private let outlineScroll = NSScrollView()
    private var items: [RedisKeyTree.NodeID: RedisKeyTreeItem] = [:]
    private var childCache: [RedisKeyTree.FolderID: [RedisKeyTreeItem]] = [:]
    /// Set while the controller changes the selection or the expansion itself, so the model isn't told.
    private var isApplying = false
    private var visibleTask: Task<Void, Never>?
    private var hasExpandedOnce = false

    init(model: RedisBrowserModel) {
        self.model = model
        super.init()
        buildTable()
        buildOutline()
        for scroll in [tableScroll, outlineScroll] {
            scroll.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(scroll)
            NSLayoutConstraint.activate([
                scroll.topAnchor.constraint(equalTo: container.topAnchor),
                scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            ])
            scroll.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(scrolled(_:)), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
            // The columns fit the pane as it's resized: the name takes up the difference.
            scroll.contentView.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(resized(_:)), name: NSView.frameDidChangeNotification, object: scroll.contentView)
        }
        viewModeChanged()
    }

    @objc private func resized(_ notification: Notification) {
        guard let clip = notification.object as? NSClipView else { return }
        let view: NSTableView = clip === tableScroll.contentView ? table : outline
        fitColumns(of: view, to: clip.bounds.width)
    }

    /// Gives the name column whatever width the other columns leave, so every column shows.
    private func fitColumns(of view: NSTableView, to width: CGFloat) {
        guard width > 0, let name = view.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("name")) else { return }
        let others = view.tableColumns.filter { $0 !== name && !$0.isHidden }.reduce(CGFloat(0)) { $0 + $1.width }
        let spacing = view.intercellSpacing.width * CGFloat(view.tableColumns.filter { !$0.isHidden }.count) + 24
        let wanted = max(name.minWidth, width - others - spacing)
        if abs(name.width - wanted) > 0.5 { name.width = wanted }
    }

    // MARK: Building

    private static func column(_ id: String, _ title: String, width: CGFloat, min: CGFloat, grows: Bool = false, alignment: NSTextAlignment = .left,
                               ascending: Bool = true) -> NSTableColumn {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
        column.title = title
        column.width = width
        column.minWidth = min
        column.resizingMask = grows ? [.autoresizingMask, .userResizingMask] : .userResizingMask
        column.headerCell.alignment = alignment
        column.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: ascending)
        return column
    }

    private func configure(_ view: NSTableView, scroll: NSScrollView, label: String) {
        view.usesAlternatingRowBackgroundColors = true
        view.style = .inset
        view.rowHeight = 24
        view.allowsMultipleSelection = true
        view.allowsColumnReordering = false
        view.columnAutoresizingStyle = .noColumnAutoresizing
        view.intercellSpacing = NSSize(width: 6, height: 0)
        view.setAccessibilityLabel(label)
        let menu = NSMenu()
        menu.delegate = self
        view.menu = menu
        scroll.documentView = view
        // Hosted in SwiftUI, under the toolbar: the scroll view mustn't add the window's insets (its header would sit
        // over the first rows).
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.clipsToBounds = true
        view.registerForDraggedTypes([.fileURL])
        view.setDraggingSourceOperationMask(.copy, forLocal: false)
    }

    private func buildTable() {
        table.addTableColumn(Self.column("type", "Type", width: 84, min: 60))
        table.addTableColumn(Self.column("name", "Name", width: 260, min: 120, grows: true))
        table.addTableColumn(Self.column("ttl", "TTL", width: 74, min: 50, alignment: .right))
        table.addTableColumn(Self.column("length", "Length", width: 70, min: 50, alignment: .right, ascending: false))
        table.addTableColumn(Self.column("memory", "Memory", width: 76, min: 50, alignment: .right, ascending: false))
        table.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        table.dataSource = self
        table.delegate = self
        configure(table, scroll: tableScroll, label: "Keys")
        table.onDelete = { [weak self] in self?.deleteSelected() }
        table.onCopy = { [weak self] in self?.copySelected() }
    }

    private func buildOutline() {
        let name = Self.column("name", "Name", width: 300, min: 140, grows: true)
        name.sortDescriptorPrototype = nil
        outline.addTableColumn(name)
        outline.outlineTableColumn = name
        for column in [Self.column("ttl", "TTL", width: 74, min: 50, alignment: .right), Self.column("length", "Length", width: 70, min: 50, alignment: .right),
                       Self.column("memory", "Memory", width: 76, min: 50, alignment: .right)] {
            column.sortDescriptorPrototype = nil
            outline.addTableColumn(column)
        }
        outline.indentationPerLevel = 14
        outline.autosaveExpandedItems = false
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(outlineDoubleClicked(_:))
        configure(outline, scroll: outlineScroll, label: "Key tree")
        outline.onDelete = { [weak self] in self?.deleteSelected() }
        outline.onCopy = { [weak self] in self?.copySelected() }
        outline.onToggle = { [weak self] in self?.toggleSelectedFolder() }
    }

    // MARK: Following the model

    /// Shows the table or the outline, with the memory column only where memory is measured.
    func viewModeChanged() {
        let isTree = model.viewMode == .tree
        tableScroll.isHidden = isTree
        outlineScroll.isHidden = !isTree
        let showsMemory = model.showsMemory
        table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("memory"))?.isHidden = !showsMemory
        outline.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("memory"))?.isHidden = !showsMemory
        fitColumns(of: table, to: tableScroll.contentView.bounds.width)
        fitColumns(of: outline, to: outlineScroll.contentView.bounds.width)
        if isTree { treeChanged() } else { keysChanged() }
        select(model.selectedKeys)
    }

    /// The list's keys changed: the table reloads, keeping its selection.
    func keysChanged() {
        guard model.viewMode == .list else { return }
        isApplying = true
        table.reloadData()
        applySelection(to: table)
        isApplying = false
        scheduleVisibleInfo()
    }

    /// A new tree arrived: the outline reloads, keeping its open folders, its selection and where it was scrolled.
    func treeChanged() {
        guard model.viewMode == .tree else { return }
        let origin = outlineScroll.contentView.bounds.origin
        isApplying = true
        childCache = [:]
        for (folderID, nodes) in model.treeSnapshot.children {
            childCache[folderID] = nodes.map(item(for:))
        }
        outline.reloadData()
        var folders = model.expandedFolders
        if !hasExpandedOnce, folders.isEmpty, model.keyCount > 0 {
            folders = Set(model.treeSnapshot.tree.foldersToExpand)
            for folder in folders { model.setFolder(folder, expanded: true) }
        }
        if model.keyCount > 0 { hasExpandedOnce = true }
        for folder in folders.sorted(by: { $0.segments.count < $1.segments.count }) {
            if let item = items[.folder(folder)], outline.row(forItem: item) >= 0 { outline.expandItem(item) }
        }
        applySelection(to: outline)
        outlineScroll.contentView.scroll(to: origin)
        outlineScroll.reflectScrolledClipView(outlineScroll.contentView)
        isApplying = false
        scheduleVisibleInfo()
    }

    /// Keys' information arrived: their rows on screen show it.
    func infosChanged(_ keys: [RedisKey]) {
        let view: NSTableView = model.viewMode == .tree ? outline : table
        let visible = view.rows(in: view.visibleRect)
        guard visible.length > 0 else { return }
        view.reloadData(forRowIndexes: IndexSet(integersIn: visible.location..<(visible.location + visible.length)),
                        columnIndexes: IndexSet(integersIn: 0..<view.numberOfColumns))
    }

    /// Selects keys (in the tree, opening their folders), and scrolls the first into view.
    func select(_ keys: [RedisKey]) {
        isApplying = true
        if model.viewMode == .tree {
            for key in keys { revealInTree(key) }
            applySelection(to: outline)
        } else {
            applySelection(to: table)
        }
        isApplying = false
    }

    /// Scrolls a key's row into view.
    func reveal(_ key: RedisKey) {
        if model.viewMode == .tree {
            revealInTree(key)
            if let item = items[.key(key)] {
                let row = outline.row(forItem: item)
                if row >= 0 { outline.scrollRowToVisible(row) }
            }
        } else if let row = model.sortedKeys.firstIndex(of: key) {
            table.scrollRowToVisible(row)
        }
    }

    private func revealInTree(_ key: RedisKey) {
        for folder in model.treeSnapshot.tree.ancestors(of: key) {
            if let item = items[.folder(folder)], outline.row(forItem: item) >= 0, !outline.isItemExpanded(item) {
                outline.expandItem(item)
            }
        }
    }

    private func applySelection(to view: NSTableView) {
        let wanted = Set(model.selectedKeys)
        var rows = IndexSet()
        if view === table {
            if !wanted.isEmpty {
                for (index, key) in model.sortedKeys.enumerated() where wanted.contains(key) { rows.insert(index) }
            }
        } else {
            for key in wanted {
                if let item = items[.key(key)] {
                    let row = outline.row(forItem: item)
                    if row >= 0 { rows.insert(row) }
                }
            }
            if wanted.isEmpty, let folder = model.selectedFolder, let item = items[.folder(folder.id)] {
                let row = outline.row(forItem: item)
                if row >= 0 { rows.insert(row) }
            }
        }
        // Scrolls to the selection only when it changes, so new pages don't pull the list back while it's scrolled.
        guard view.selectedRowIndexes != rows else { return }
        view.selectRowIndexes(rows, byExtendingSelection: false)
        if let first = rows.first { view.scrollRowToVisible(first) }
    }

    // MARK: Rows on screen

    @objc private func scrolled(_ notification: Notification) {
        scheduleVisibleInfo()
    }

    /// Asks for the information of the keys on screen, a tenth of a second after the list stops moving.
    private func scheduleVisibleInfo() {
        visibleTask?.cancel()
        visibleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self else { return }
            model.keysCameIntoView(visibleKeys())
        }
    }

    /// The keys of the rows on screen.
    func visibleKeys() -> [RedisKey] {
        if model.viewMode == .tree {
            let range = outline.rows(in: outline.visibleRect)
            guard range.length > 0 else { return [] }
            return (range.location..<(range.location + range.length)).compactMap { (outline.item(atRow: $0) as? RedisKeyTreeItem)?.key }
        }
        let range = table.rows(in: table.visibleRect)
        let keys = model.sortedKeys
        guard range.length > 0, range.location < keys.count else { return [] }
        return Array(keys[range.location..<min(range.location + range.length, keys.count)])
    }

    // MARK: The table

    func numberOfRows(in tableView: NSTableView) -> Int {
        model.sortedKeys.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn, row < model.sortedKeys.count else { return nil }
        let key = model.sortedKeys[row]
        return cell(for: column.identifier.rawValue, key: key, in: tableView)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isApplying else { return }
        let keys = model.sortedKeys
        model.selectionChanged(table.selectedRowIndexes.compactMap { $0 < keys.count ? keys[$0] : nil }, folder: nil)
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let descriptor = tableView.sortDescriptors.first, let key = descriptor.key,
              let column = RedisBrowserModel.SortOrder.Column(rawValue: key) else { return }
        model.setSortOrder(RedisBrowserModel.SortOrder(column: column, ascending: descriptor.ascending))
    }

    // MARK: The outline

    private func item(for node: RedisKeyTree.Node) -> RedisKeyTreeItem {
        if let existing = items[node.id] {
            existing.node = node
            return existing
        }
        let made = RedisKeyTreeItem(node: node)
        items[node.id] = made
        return made
    }

    private func children(of folder: RedisKeyTree.FolderID) -> [RedisKeyTreeItem] {
        if let cached = childCache[folder] { return cached }
        let made = model.treeChildren(of: folder).map(item(for:))
        childCache[folder] = made
        return made
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let item = item as? RedisKeyTreeItem else { return children(of: .root).count }
        guard let folder = item.folder else { return 0 }
        return children(of: folder.id).count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        let folder = (item as? RedisKeyTreeItem)?.folder?.id ?? .root
        return children(of: folder)[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? RedisKeyTreeItem)?.folder != nil
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let column = tableColumn, let item = item as? RedisKeyTreeItem else { return nil }
        let id = column.identifier.rawValue
        switch item.node {
        case .folder(let folder):
            switch id {
            case "name":
                let cell = reuse(RedisFolderCellView.self, "folder", in: outlineView)
                cell.configure(folder, name: RedisKey(folder.name).shown(in: model.connection), pattern: model.pattern(for: folder.id)?.text)
                return cell
            case "length":
                // A folder's length is how many of the loaded keys it holds.
                let cell = reuse(RedisTextCellView.self, "number", in: outlineView)
                cell.configure(folder.keyCount.formatted(), font: .monospacedDigitSystemFont(ofSize: 12, weight: .regular), color: Theme.textSecondaryNS,
                               alignment: .right, help: RedisBrowserText.keys(folder.keyCount) + " loaded in this folder")
                return cell
            default:
                return nil
            }
        case .key(let leaf):
            if id == "name" {
                let cell = reuse(RedisLeafCellView.self, "leaf", in: outlineView)
                cell.configure(type: model.type(of: leaf.key), name: RedisKey(leaf.name).shown(in: model.connection), fullName: leaf.key.shown(in: model.connection),
                               isLoaded: model.infos[leaf.key] != nil)
                return cell
            }
            return cell(for: id, key: leaf.key, in: outlineView)
        }
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isApplying else { return }
        let selected = outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? RedisKeyTreeItem }
        let keys = selected.compactMap(\.key)
        let folder = keys.isEmpty && selected.count == 1 ? selected[0].folder : nil
        model.selectionChanged(keys, folder: folder)
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard let item = notification.userInfo?["NSObject"] as? RedisKeyTreeItem, let folder = item.folder else { return }
        if !isApplying { model.setFolder(folder.id, expanded: true) }
        scheduleVisibleInfo()
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !isApplying, let item = notification.userInfo?["NSObject"] as? RedisKeyTreeItem, let folder = item.folder else { return }
        model.setFolder(folder.id, expanded: false)
    }

    @objc private func outlineDoubleClicked(_ sender: Any?) {
        let row = outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row) as? RedisKeyTreeItem, item.folder != nil else { return }
        if outline.isItemExpanded(item) { outline.collapseItem(item) } else { outline.expandItem(item) }
    }

    /// Space on a folder opens or closes it.
    private func toggleSelectedFolder() {
        guard outline.selectedRowIndexes.count == 1, let item = outline.item(atRow: outline.selectedRow) as? RedisKeyTreeItem, item.folder != nil else { return }
        if outline.isItemExpanded(item) { outline.collapseItem(item) } else { outline.expandItem(item) }
    }

    // MARK: Dropping files

    /// The file a drag carries, when it carries one.
    private func droppedFile(_ info: any NSDraggingInfo) -> URL? {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])?.first as? URL
    }

    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard model.canChange, droppedFile(info) != nil else { return [] }
        tableView.setDropRow(-1, dropOperation: .on)
        return .copy
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        let files = ImportFilePicking.urls(in: info.draggingPasteboard)
        guard !files.isEmpty else { return false }
        model.importDropped(files)
        return true
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        guard model.canChange, droppedFile(info) != nil else { return [] }
        outlineView.setDropItem(nil, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return .copy
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        let files = ImportFilePicking.urls(in: info.draggingPasteboard)
        guard !files.isEmpty else { return false }
        model.importDropped(files)
        return true
    }

    // MARK: Cells

    private func reuse<Cell: NSTableCellView>(_ type: Cell.Type, _ id: String, in view: NSTableView) -> Cell {
        let identifier = NSUserInterfaceItemIdentifier(id)
        if let cell = view.makeView(withIdentifier: identifier, owner: nil) as? Cell { return cell }
        let cell = Cell()
        cell.identifier = identifier
        return cell
    }

    private func cell(for column: String, key: RedisKey, in view: NSTableView) -> NSView? {
        let info = model.infos[key]
        switch column {
        case "type":
            let cell = reuse(RedisTypeCellView.self, "type", in: view)
            cell.configure(model.type(of: key))
            return cell
        case "name":
            let cell = reuse(RedisTextCellView.self, "name", in: view)
            let name = key.shown(in: model.connection)
            cell.configure(name, font: Theme.codeFont(12), color: Theme.textPrimaryNS, alignment: .left, help: name)
            return cell
        case "ttl":
            let cell = reuse(RedisTextCellView.self, "number", in: view)
            cell.configure(RedisBrowserText.ttl(info?.ttl), font: .systemFont(ofSize: 12), color: Theme.textSecondaryNS, alignment: .right,
                           help: info?.ttl.map { RedisBrowserText.ttlDetail($0) } ?? "")
            return cell
        case "length":
            let cell = reuse(RedisTextCellView.self, "number", in: view)
            cell.configure(RedisBrowserText.length(info?.length), font: .monospacedDigitSystemFont(ofSize: 12, weight: .regular),
                           color: Theme.textSecondaryNS, alignment: .right, help: RedisBrowserText.lengthDetail(info?.length, type: info?.type))
            return cell
        case "memory":
            let cell = reuse(RedisTextCellView.self, "number", in: view)
            cell.configure(RedisBrowserText.memory(info?.memoryUsage), font: .monospacedDigitSystemFont(ofSize: 12, weight: .regular),
                           color: Theme.textSecondaryNS, alignment: .right, help: RedisBrowserText.memoryHelp(info?.memoryUsage))
            return cell
        default:
            return nil
        }
    }

    // MARK: Selection's commands

    /// The keys selected in whichever view is showing.
    private var selectedKeys: [RedisKey] {
        if model.viewMode == .tree {
            return outline.selectedRowIndexes.compactMap { (outline.item(atRow: $0) as? RedisKeyTreeItem)?.key }
        }
        let keys = model.sortedKeys
        return table.selectedRowIndexes.compactMap { $0 < keys.count ? keys[$0] : nil }
    }

    private func deleteSelected() {
        let keys = selectedKeys
        if !keys.isEmpty {
            model.deleteKeys(keys)
        } else if let folder = model.selectedFolder {
            deleteFolderKeys(folder)
        }
    }

    private func copySelected() {
        let keys = selectedKeys
        if !keys.isEmpty {
            model.copyNames(keys)
        } else if let folder = model.selectedFolder, let pattern = model.pattern(for: folder.id) {
            copyToPasteboard(pattern.text)
        }
    }

    private func deleteFolderKeys(_ folder: RedisKeyTree.Folder) {
        guard let pattern = model.pattern(for: folder.id) else {
            model.showNotice("This folder’s keys can’t be matched by one pattern (its name opens a hash tag it doesn’t close, or a delimiter is longer "
                             + "than a byte). Delete them from the list instead.", isError: true)
            return
        }
        model.deleteKeysMatching(filter: RedisKeyFilter(pattern: pattern, type: model.filter.type), folderKeys: folder.keyCount)
    }

    // MARK: Context menus

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let view: NSTableView = model.viewMode == .tree ? outline : table
        guard view.clickedRow >= 0 else { return }
        build(menu, forRow: view.clickedRow)
    }

    /// Fills a row's context menu (the clicked row's, or for the self-test any row's). The menu acts on the
    /// selection, which the row joins (or replaces when it isn't in it).
    func build(_ menu: NSMenu, forRow row: Int) {
        let view: NSTableView = model.viewMode == .tree ? outline : table
        if !view.selectedRowIndexes.contains(row) {
            view.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        if view === outline, let item = outline.item(atRow: row) as? RedisKeyTreeItem, let folder = item.folder {
            buildFolderMenu(menu, folder)
            return
        }
        buildKeyMenu(menu, keys: selectedKeys)
    }

    /// The row a key or a folder shows in, in whichever view is showing; nil when it isn't showing.
    func row(of node: RedisKeyTree.NodeID) -> Int? {
        if model.viewMode == .tree {
            guard let item = items[node] else { return nil }
            let row = outline.row(forItem: item)
            return row >= 0 ? row : nil
        }
        guard case .key(let key) = node else { return nil }
        return model.sortedKeys.firstIndex(of: key)
    }

    private func buildKeyMenu(_ menu: NSMenu, keys: [RedisKey]) {
        guard !keys.isEmpty else { return }
        let writable = model.canChange
        func add(_ title: String, _ symbol: String?, enabled: Bool = true, _ action: @escaping () -> Void) {
            let item = RedisClosureMenuItem.make(title: title, action: action)
            if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            item.isEnabled = enabled
            if !enabled, let reason = model.readOnlyReason { item.toolTip = reason }
            menu.addItem(item)
        }
        menu.autoenablesItems = false
        add(keys.count == 1 ? "Copy Name" : "Copy \(keys.count) Names", "doc.on.doc") { [weak self] in self?.model.copyNames(keys) }
        add(keys.count == 1 ? "Copy Name as Hex" : "Copy Names as Hex", nil) { [weak self] in self?.model.copyNames(keys, hex: true) }
        if keys.count == 1, let key = keys.first {
            menu.addItem(.separator())
            add("Rename…", "pencil", enabled: writable) { [weak self] in self?.model.promptRename(key) }
            add("Set Time to Live…", "timer", enabled: writable) { [weak self] in self?.model.promptTTL(key) }
            add("Duplicate…", "plus.square.on.square", enabled: writable) { [weak self] in self?.model.duplicate(key) }
        }
        menu.addItem(.separator())
        add(keys.count == 1 ? "Export…" : "Export \(keys.count) Keys…", "square.and.arrow.up") { [weak self] in self?.model.exportKeys(keys) }
        add(keys.count == 1 ? "Copy To…" : "Copy \(keys.count) Keys To…", "doc.on.doc.fill") { [weak self] in self?.model.copyKeys(keys) }
        menu.addItem(.separator())
        add(keys.count == 1 ? "Delete…" : "Delete \(keys.count) Keys…", "trash", enabled: writable) { [weak self] in self?.model.deleteKeys(keys) }
        if keys.count == 1, let key = keys.first {
            menu.addItem(.separator())
            if model.viewMode == .tree {
                add("Show in List", "list.bullet") { [weak self] in self?.model.show(key, in: .list) }
            } else {
                add("Show in Tree", "list.bullet.indent") { [weak self] in self?.model.show(key, in: .tree) }
            }
        }
    }

    private func buildFolderMenu(_ menu: NSMenu, _ folder: RedisKeyTree.Folder) {
        menu.autoenablesItems = false
        let pattern = model.pattern(for: folder.id)
        let filter = RedisClosureMenuItem.make(title: "Show Only This Folder’s Keys") { [weak self] in self?.model.filter(on: folder.id) }
        filter.isEnabled = pattern != nil
        menu.addItem(filter)
        let copy = RedisClosureMenuItem.make(title: "Copy Pattern") { copyToPasteboard(pattern?.text ?? "") }
        copy.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        copy.isEnabled = pattern != nil
        menu.addItem(copy)
        menu.addItem(.separator())
        let export = RedisClosureMenuItem.make(title: "Export Keys Matching…") { [weak self] in self?.model.exportKeys(in: folder.id) }
        export.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: nil)
        export.isEnabled = pattern != nil
        menu.addItem(export)
        let copyTo = RedisClosureMenuItem.make(title: "Copy Keys Matching To…") { [weak self] in self?.model.copyKeys(in: folder.id) }
        copyTo.isEnabled = pattern != nil
        menu.addItem(copyTo)
        menu.addItem(.separator())
        let delete = RedisClosureMenuItem.make(title: "Delete Keys Matching…") { [weak self] in self?.deleteFolderKeys(folder) }
        delete.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        delete.isEnabled = model.canChange && pattern != nil
        delete.toolTip = model.readOnlyReason ?? (pattern == nil ? "This folder’s keys can’t be matched by one pattern." : nil)
        menu.addItem(delete)
    }
}

/// Menu items that run a closure: the closure is kept by an object that's the item's target (and its represented
/// object, which keeps it alive).
enum RedisClosureMenuItem {
    static func make(title: String, action handler: @escaping () -> Void) -> NSMenuItem {
        let action = RedisMenuAction(handler)
        let item = NSMenuItem(title: title, action: #selector(RedisMenuAction.run(_:)), keyEquivalent: "")
        item.target = action
        item.representedObject = action
        return item
    }
}

/// A menu item's closure.
final class RedisMenuAction: NSObject {
    private let handler: () -> Void

    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }

    @objc func run(_ sender: Any?) { handler() }
}

// MARK: The views

/// The key list's table: the Delete key (not ⌘⌫) deletes the selection, after asking; ⌘C copies the names.
final class RedisKeyTableView: NSTableView {
    var onDelete: (() -> Void)?
    var onCopy: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function])
        if modifiers.isEmpty, event.keyCode == 51 || event.keyCode == 117 {
            onDelete?()
            return
        }
        super.keyDown(with: event)
    }

    @objc func copy(_ sender: Any?) { onCopy?() }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return selectedRow >= 0 }
        return super.validateUserInterfaceItem(item)
    }
}

/// The key tree: the Delete key deletes the selected keys, ⌘C copies their names, Space opens or closes a folder.
final class RedisKeyOutlineView: NSOutlineView {
    var onDelete: (() -> Void)?
    var onCopy: (() -> Void)?
    var onToggle: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function])
        if modifiers.isEmpty, event.keyCode == 51 || event.keyCode == 117 {
            onDelete?()
            return
        }
        if modifiers.isEmpty, event.keyCode == 49 {
            onToggle?()
            return
        }
        super.keyDown(with: event)
    }

    @objc func copy(_ sender: Any?) { onCopy?() }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return selectedRow >= 0 }
        return super.validateUserInterfaceItem(item)
    }
}

/// A cell of text: a name, or a number on the right.
final class RedisTextCellView: NSTableCellView {
    private let label = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingMiddle
        label.cell?.truncatesLastVisibleLine = true
        addSubview(label)
        textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(_ text: String, font: NSFont, color: NSColor, alignment: NSTextAlignment, help: String) {
        label.stringValue = text
        label.font = font
        label.textColor = color
        label.alignment = alignment
        toolTip = help.isEmpty ? nil : help
    }
}

/// A key's type as a small colored capsule.
final class RedisTypeBadgeView: NSView {
    var type: RedisKeyType? {
        didSet {
            needsDisplay = true
            setAccessibilityLabel(type.map { "Type: " + $0.displayName } ?? "Type not read yet")
        }
    }

    override var intrinsicContentSize: NSSize {
        let width = (RedisTypeStyle.label(type) as NSString).size(withAttributes: [.font: Self.font]).width
        return NSSize(width: ceil(width) + 12, height: 17)
    }

    private static let font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)

    override func draw(_ dirtyRect: NSRect) {
        let color = RedisTypeStyle.colorNS(type)
        let text = RedisTypeStyle.label(type) as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: color]
        let size = text.size(withAttributes: attributes)
        let width = min(bounds.width, ceil(size.width) + 12)
        let rect = NSRect(x: 0, y: (bounds.height - 17) / 2, width: width, height: 17)
        color.withAlphaComponent(0.14).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 8.5, yRadius: 8.5).fill()
        text.draw(in: NSRect(x: rect.minX + 6, y: rect.minY + (17 - size.height) / 2, width: rect.width - 12, height: size.height),
                  withAttributes: attributes)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// The list's type column.
final class RedisTypeCellView: NSTableCellView {
    private let badge = RedisTypeBadgeView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        badge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(badge)
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            badge.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.heightAnchor.constraint(equalToConstant: 18),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(_ type: RedisKeyType?) {
        badge.type = type
        badge.invalidateIntrinsicContentSize()
    }
}

/// A key in the tree: its type and the last part of its name (the whole name in the tooltip).
final class RedisLeafCellView: NSTableCellView {
    private let badge = RedisTypeBadgeView()
    private let label = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        badge.translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = Theme.codeFont(12)
        label.lineBreakMode = .byTruncatingMiddle
        addSubview(badge)
        addSubview(label)
        textField = label
        badge.setContentHuggingPriority(.required, for: .horizontal)
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: leadingAnchor),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.heightAnchor.constraint(equalToConstant: 18),
            label.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(type: RedisKeyType?, name: String, fullName: String, isLoaded: Bool) {
        badge.type = type
        badge.invalidateIntrinsicContentSize()
        label.stringValue = name.isEmpty ? "(empty)" : name
        label.textColor = name.isEmpty ? Theme.textTertiaryNS : Theme.textPrimaryNS
        toolTip = fullName
    }
}

/// A folder in the tree: its name, then its share of the keys loaded (how many keys it holds shows in the Length
/// column). In a narrow column the share gives way before the name is shortened.
final class RedisFolderCellView: NSTableCellView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let share = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        for view in [icon, label, share] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        icon.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        icon.contentTintColor = Theme.accentNS
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        label.font = Theme.codeFont(12, .medium)
        label.lineBreakMode = .byTruncatingMiddle
        share.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        share.alignment = .right
        share.textColor = Theme.textTertiaryNS
        share.lineBreakMode = .byClipping
        label.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(NSLayoutConstraint.Priority.defaultHigh.rawValue + 1), for: .horizontal)
        share.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let shareWidth = share.widthAnchor.constraint(equalToConstant: 34)
        shareWidth.priority = .defaultHigh
        textField = label
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            share.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 6),
            share.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            shareWidth,
            share.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(_ folder: RedisKeyTree.Folder, name: String, pattern: String?) {
        label.stringValue = name.isEmpty ? "(empty)" : name
        share.stringValue = RedisBrowserText.share(folder.fraction)
        let share = String(format: "%.2f", folder.fraction * 100)
        toolTip = [pattern, "\(RedisBrowserText.keys(folder.keyCount)) (\(share)% of the keys loaded)"].compactMap { $0 }.joined(separator: "\n")
        setAccessibilityLabel("Folder \(name), \(RedisBrowserText.keys(folder.keyCount))")
    }
}

/// Shows the key list's AppKit view in SwiftUI. The same view stays with the model, so its scroll position and
/// selection last while another tab is in front.
struct RedisKeyListView: NSViewRepresentable {
    let model: RedisBrowserModel

    func makeNSView(context: Context) -> RedisKeyListHostView {
        RedisKeyListHostView(content: model.listController.container)
    }

    func updateNSView(_ host: RedisKeyListHostView, context: Context) {
        host.attach()
    }

    static func dismantleNSView(_ host: RedisKeyListHostView, coordinator: ()) {
        host.detach()
    }
}

/// Holds the key list for one SwiftUI view; when another view takes it, this one lets it go.
final class RedisKeyListHostView: NSView {
    private let content: NSView

    init(content: NSView) {
        self.content = content
        super.init(frame: .zero)
        attach()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func attach() {
        guard content.superview !== self else { return }
        content.removeFromSuperview()
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    func detach() {
        if content.superview === self { content.removeFromSuperview() }
    }
}
