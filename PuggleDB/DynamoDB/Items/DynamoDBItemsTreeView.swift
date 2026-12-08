import AppKit
import PuggleDBKit
import SwiftUI

/// The Tree View of a table tab's items, or of a `DynamoDBItemList`'s: one row per item, opening into its attributes
/// (maps, lists and sets open further), with Attribute, Value and Type columns. Rows drag into the builder (several at
/// once), a tab's value is edited by double-clicking it, and the context menu has every attribute and item command.
/// Added, changed and deleted items are marked.
struct DynamoDBItemsTreeView: NSViewRepresentable {
    let source: any DynamoDBItemsSource

    func makeCoordinator() -> DynamoDBItemsTreeController { DynamoDBItemsTreeController(source: source) }

    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scrollView }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.reloadIfNeeded(revision: source.revision)
    }
}

/// A row of the tree: an item (no path) or one of its values.
final class DynamoDBItemNode: NSObject {
    let rowID: String
    let path: DynamoDBAttributePath?
    let label: String
    let value: DynamoDBValue
    /// Where the row is kept open across pages and edits.
    let stableKey: String
    let state: DynamoDBItemRow.State
    let problem: String?

    private var madeChildren: [DynamoDBItemNode]?

    /// The rows under it, made the first time they're asked for.
    var children: [DynamoDBItemNode] {
        if let madeChildren { return madeChildren }
        let made = makeChildren()
        madeChildren = made
        return made
    }

    private func makeChildren() -> [DynamoDBItemNode] {
        func child(_ path: DynamoDBAttributePath, _ label: String, _ value: DynamoDBValue) -> DynamoDBItemNode {
            DynamoDBItemNode(rowID: rowID, path: path, label: label, value: value, stableKey: stableKey + "\u{1F}" + label, state: state, problem: nil)
        }
        switch value {
        case .map(let map):
            return map.attributes.map { attribute in
                child(path.map { $0.appending(attribute.name) } ?? DynamoDBAttributePath(attribute.name), attribute.name, attribute.value)
            }
        case .list(let list):
            guard let path else { return [] }
            return list.enumerated().map { child(path.appending(index: $0.offset), "[\($0.offset)]", $0.element) }
        case .stringSet(let set):
            return set.enumerated().map { element(DynamoDBValue.string($0.element), $0.offset) }
        case .numberSet(let set):
            return set.enumerated().map { element(DynamoDBValue.number($0.element), $0.offset) }
        case .binarySet(let set):
            return set.enumerated().map { element(DynamoDBValue.binary($0.element), $0.offset) }
        default:
            return []
        }
    }

    /// A set's element: shown under the set, but a set's elements have no paths of their own.
    private func element(_ value: DynamoDBValue, _ offset: Int) -> DynamoDBItemNode {
        DynamoDBItemNode(rowID: rowID, path: nil, label: "·", value: value, stableKey: stableKey + "\u{1F}#\(offset)", state: state, problem: nil,
                         isSetElement: true)
    }

    /// Whether the row is an element of a set.
    let isSetElement: Bool

    init(rowID: String, path: DynamoDBAttributePath?, label: String, value: DynamoDBValue, stableKey: String, state: DynamoDBItemRow.State,
         problem: String?, isSetElement: Bool = false) {
        self.rowID = rowID
        self.path = path
        self.label = label
        self.value = value
        self.stableKey = stableKey
        self.state = state
        self.problem = problem
        self.isSetElement = isSetElement
    }

    var isItem: Bool { path == nil && !isSetElement }

    var hasChildren: Bool {
        switch value {
        case .map(let map): !map.isEmpty
        case .list(let list): !list.isEmpty
        case .stringSet(let set): !set.isEmpty
        case .numberSet(let set): !set.isEmpty
        case .binarySet(let set): !set.isEmpty
        default: false
        }
    }

    var cell: DynamoDBItemCell { DynamoDBItemCell(rowID: rowID, path: path, value: value) }
}

@MainActor
final class DynamoDBItemsTreeController: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate, NSTextFieldDelegate {
    let source: any DynamoDBItemsSource
    let scrollView = NSScrollView()
    private let outline = DynamoDBItemsOutlineView()
    let commands: DynamoDBItemCommands
    private var roots: [DynamoDBItemNode] = []
    private var revision = -1
    private var expanded: Set<String> = []
    private var isReloading = false

    private enum Column {
        static let key = NSUserInterfaceItemIdentifier("Key")
        static let value = NSUserInterfaceItemIdentifier("Value")
        static let type = NSUserInterfaceItemIdentifier("Type")
    }

    init(source: any DynamoDBItemsSource) {
        self.source = source
        commands = DynamoDBItemCommands(source: source)
        super.init()
        let columns: [(NSUserInterfaceItemIdentifier, String, width: CGFloat, minWidth: CGFloat)] = [
            (Column.key, "Attribute", 300, 140), (Column.value, "Value", 360, 120), (Column.type, "Type", 90, 60),
        ]
        for (identifier, title, width, minWidth) in columns {
            let column = NSTableColumn(identifier: identifier)
            column.title = title
            column.width = width
            column.minWidth = minWidth
            column.headerCell.font = .systemFont(ofSize: 11, weight: .semibold)
            outline.addTableColumn(column)
        }
        outline.outlineTableColumn = outline.tableColumns[0]
        outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        outline.usesAlternatingRowBackgroundColors = true
        outline.allowsMultipleSelection = true
        outline.style = .fullWidth
        outline.rowHeight = 22
        outline.intercellSpacing = NSSize(width: 6, height: 0)
        outline.indentationPerLevel = 14
        outline.autoresizesOutlineColumn = false
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(doubleClicked(_:))
        outline.setDraggingSourceOperationMask(.copy, forLocal: true)
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        outline.controller = self
        outline.setAccessibilityLabel("Items, tree")
        scrollView.documentView = outline
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
    }

    // MARK: Loading

    func reloadIfNeeded(revision: Int) {
        guard revision != self.revision else { return }
        self.revision = revision
        reload()
    }

    private func reload() {
        isReloading = true
        defer { isReloading = false }
        let selected = Set(outline.selectedRowIndexes.compactMap { (outline.item(atRow: $0) as? DynamoDBItemNode)?.stableKey })
        let keyNames = source.keyNames
        roots = source.rows.enumerated().map { offset, row in
            DynamoDBItemNode(rowID: row.id, path: nil, label: Self.label(row, number: offset + 1, keyNames: keyNames), value: .map(row.item),
                             stableKey: row.id, state: row.state, problem: row.problem)
        }
        outline.reloadData()
        func restore(_ nodes: [DynamoDBItemNode]) {
            for node in nodes where expanded.contains(node.stableKey) {
                outline.expandItem(node)
                restore(node.children)
            }
        }
        restore(roots)
        var indexes = IndexSet()
        for row in 0..<outline.numberOfRows {
            if let node = outline.item(atRow: row) as? DynamoDBItemNode, selected.contains(node.stableKey) { indexes.insert(row) }
        }
        if indexes.isEmpty, !source.selectedRowIDs.isEmpty {
            for row in 0..<outline.numberOfRows {
                if let node = outline.item(atRow: row) as? DynamoDBItemNode, node.isItem, source.selectedRowIDs.contains(node.rowID) { indexes.insert(row) }
            }
        }
        outline.selectRowIndexes(indexes, byExtendingSelection: false)
        publishSelection()
    }

    /// "(1) C-1 · 2026-01-03": the item's number and its key's values.
    static func label(_ row: DynamoDBItemRow, number: Int, keyNames: [String]) -> String {
        let key = keyNames.compactMap { row.item[$0].map { DynamoDBValueText.cell($0, limit: 60) } }.joined(separator: " · ")
        let mark: String = switch row.state {
        case .unchanged: ""
        case .added: " (new)"
        case .edited: " (changed)"
        case .deleted: " (deleted)"
        }
        return "(\(number)) " + key + mark
    }

    // MARK: Data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = item as? DynamoDBItemNode else { return roots.count }
        return node.children.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let node = item as? DynamoDBItemNode else { return roots[index] }
        return node.children[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? DynamoDBItemNode)?.hasChildren ?? false
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !isReloading, let node = notification.userInfo?["NSObject"] as? DynamoDBItemNode else { return }
        expanded.insert(node.stableKey)
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !isReloading, let node = notification.userInfo?["NSObject"] as? DynamoDBItemNode else { return }
        expanded.remove(node.stableKey)
    }

    // MARK: Cells

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? DynamoDBItemNode, let column = tableColumn?.identifier else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("DynamoDBTreeCell-" + column.rawValue)
        let cell = outlineView.makeView(withIdentifier: identifier, owner: self) as? ValueCellView
            ?? ValueCellView(identifier: identifier, showsIcon: column == Column.key)
        switch column {
        case Column.key:
            if node.isItem {
                cell.show(text: node.label, color: Self.stateColor(node.state), icon: Self.stateSymbol(node.state, problem: node.problem),
                          iconColor: node.problem != nil ? .systemRed : Self.stateTint(node.state), weight: .medium)
            } else {
                let isKey = node.path.map { $0.isTopLevel && source.keyNames.contains($0.attributeName) } ?? false
                cell.show(text: node.label, color: node.isSetElement ? .secondaryLabelColor : .labelColor,
                          icon: isKey ? "key.horizontal" : Self.symbol(for: node.value), iconColor: isKey ? Theme.keyNS : Self.color(for: node.value),
                          weight: isKey ? .semibold : .regular)
            }
        case Column.value:
            let text = node.isItem ? (node.problem ?? DynamoDBValueText.summary(node.value) ?? "") : Self.valueText(node.value)
            cell.show(text: text, color: node.isItem ? (node.problem != nil ? .systemRed : .secondaryLabelColor) : Self.color(for: node.value),
                      monospaced: !node.isItem)
            cell.textField?.isEditable = false
            cell.textField?.delegate = self
        default:
            cell.show(text: node.isItem ? "Item" : node.value.type.rawValue, color: .secondaryLabelColor)
        }
        cell.toolTip = column == Column.value ? (node.isItem ? node.problem : DynamoDBValueText.cell(node.value, limit: 2000)) : nil
        return cell
    }

    /// A value's one line: maps, lists and sets as their sizes once they're open, else their text.
    static func valueText(_ value: DynamoDBValue) -> String {
        switch value {
        case .map, .list, .stringSet, .numberSet, .binarySet: DynamoDBValueText.cell(value, limit: 300)
        default: DynamoDBValueText.cell(value)
        }
    }

    static func symbol(for value: DynamoDBValue) -> String {
        switch value.type {
        case .string: "quote.opening"
        case .number: "number"
        case .binary: "doc"
        case .bool: "checkmark.square"
        case .null: "circle.slash"
        case .map: "curlybraces"
        case .list: "list.bullet"
        case .stringSet, .numberSet, .binarySet: "square.stack.3d.up"
        }
    }

    static func color(for value: DynamoDBValue) -> NSColor {
        switch value.type {
        case .string, .stringSet: Theme.stringNS
        case .number, .numberSet: Theme.numberNS
        case .bool: Theme.boolNS
        case .null: Theme.nullNS
        case .binary, .binarySet: Theme.binaryNS
        case .map, .list: Theme.punctuationNS
        }
    }

    static func stateSymbol(_ state: DynamoDBItemRow.State, problem: String?) -> String {
        if problem != nil { return "exclamationmark.triangle.fill" }
        return switch state {
        case .unchanged: "doc.text"
        case .added: "plus.circle.fill"
        case .edited: "pencil.circle.fill"
        case .deleted: "minus.circle.fill"
        }
    }

    static func stateTint(_ state: DynamoDBItemRow.State) -> NSColor {
        switch state {
        case .unchanged: Theme.accentNS
        case .added: .systemGreen
        case .edited: .systemOrange
        case .deleted: .systemRed
        }
    }

    static func stateColor(_ state: DynamoDBItemRow.State) -> NSColor {
        state == .deleted ? .secondaryLabelColor : .labelColor
    }

    // MARK: Selection

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isReloading else { return }
        publishSelection()
    }

    private func selectedNodes(clicked: Bool = false) -> [DynamoDBItemNode] {
        let clickedRow = outline.clickedRow
        if clicked, clickedRow >= 0, !outline.selectedRowIndexes.contains(clickedRow) {
            return [outline.item(atRow: clickedRow)].compactMap { $0 as? DynamoDBItemNode }
        }
        return outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? DynamoDBItemNode }
    }

    private func publishSelection() {
        let nodes = selectedNodes()
        var ids: [String] = []
        for node in nodes where !ids.contains(node.rowID) { ids.append(node.rowID) }
        source.selectedRowIDs = ids
        if let node = nodes.first(where: { $0.path != nil }), let path = node.path {
            source.selectedPath = (node.rowID, path)
        } else {
            source.selectedPath = nil
        }
    }

    /// The commands act on the selection (or the clicked row, for a context menu).
    func commandsForSelection(clicked: Bool = false) -> DynamoDBItemCommands {
        commands.cells = selectedNodes(clicked: clicked).filter { !$0.isSetElement }.map(\.cell)
        return commands
    }

    /// Selects the rows of these items, for the self-test and the menu bar's commands.
    func select(rowIDs: [String]) {
        var indexes = IndexSet()
        for row in 0..<outline.numberOfRows {
            if let node = outline.item(atRow: row) as? DynamoDBItemNode, node.isItem, rowIDs.contains(node.rowID) { indexes.insert(row) }
        }
        outline.selectRowIndexes(indexes, byExtendingSelection: false)
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let built = commandsForSelection(clicked: true).menu()
        for item in built.items {
            built.removeItem(item)
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let expand = NSMenuItem(title: "Expand All", action: #selector(expandAll(_:)), keyEquivalent: "")
        expand.target = self
        let collapse = NSMenuItem(title: "Collapse All", action: #selector(collapseAll(_:)), keyEquivalent: "")
        collapse.target = self
        menu.addItem(expand)
        menu.addItem(collapse)
    }

    @objc func expandAll(_ sender: Any?) {
        let targets = selectedNodes(clicked: true)
        for node in targets.isEmpty ? roots : targets { outline.expandItem(node, expandChildren: true) }
    }

    @objc func collapseAll(_ sender: Any?) {
        for node in roots { outline.collapseItem(node, collapseChildren: true) }
        expanded.removeAll()
    }

    // MARK: Editing in place

    /// Whether a value is edited in its cell: strings, numbers, Booleans and binary values, not key attributes of
    /// items already written (their key would change: Edit Item does that).
    private func editsInPlace(_ node: DynamoDBItemNode) -> Bool {
        guard source.allowsChanges, let path = node.path, node.state != .deleted else { return false }
        switch node.value.type {
        case .string, .number, .bool, .binary: break
        default: return false
        }
        let isKey = path.isTopLevel && source.keyNames.contains(path.attributeName)
        return !isKey || node.state == .added
    }

    @objc private func doubleClicked(_ sender: Any?) {
        let row = outline.clickedRow
        guard row >= 0, let node = outline.item(atRow: row) as? DynamoDBItemNode else { return }
        if node.isItem {
            if let item = source.row(node.rowID) { source.requestEdit(item) }
            return
        }
        guard editsInPlace(node) else {
            if node.hasChildren {
                if outline.isItemExpanded(node) { outline.collapseItem(node) } else { outline.expandItem(node) }
            }
            return
        }
        beginEditing(row: row)
    }

    func beginEditing(row: Int) {
        guard let node = outline.item(atRow: row) as? DynamoDBItemNode, editsInPlace(node) else { return }
        let column = outline.column(withIdentifier: Column.value)
        guard let cell = outline.view(atColumn: column, row: row, makeIfNecessary: true) as? ValueCellView, let field = cell.textField else { return }
        field.stringValue = DynamoDBValueText.editing(node.value)
        field.textColor = .labelColor
        field.isEditable = true
        field.tag = row
        outline.window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, field.isEditable else { return }
        field.isEditable = false
        let movement = notification.userInfo?["NSTextMovement"] as? Int
        guard movement != NSTextMovement.cancel.rawValue, let tab = source.itemsTab, let node = outline.item(atRow: field.tag) as? DynamoDBItemNode,
              let path = node.path, let row = tab.row(node.rowID) else {
            reloadRow(field.tag)
            return
        }
        let text = field.stringValue
        guard text != DynamoDBValueText.editing(node.value) else {
            reloadRow(field.tag)
            return
        }
        switch DynamoDBValueText.parse(text, as: node.value.type) {
        case .success(let value):
            tab.setValue(value, at: path, in: row)
        case .failure(let problem):
            tab.notice = .init(text: problem.message, isError: true)
            reloadRow(field.tag)
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            control.abortEditing()
            (control as? NSTextField)?.isEditable = false
            reloadRow(control.tag)
            outline.window?.makeFirstResponder(outline)
            return true
        }
        return false
    }

    private func reloadRow(_ row: Int) {
        guard row >= 0, row < outline.numberOfRows else { return }
        outline.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integersIn: 0..<outline.numberOfColumns))
    }

    // MARK: Dragging into the builder

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        guard let node = item as? DynamoDBItemNode, let path = node.path else { return nil }
        return QueryPartDrag.dynamoDBAttribute(DynamoDBPathText.text(path), value: node.value).pasteboardItem()
    }

    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint,
                     forItems draggedItems: [Any]) {
        source.itemsTab?.showsBuilder = true
    }
}

/// The tree's outline: Return edits the selected value, Delete marks items deleted or removes an attribute, and the menu
/// bar's item commands reach the selection.
final class DynamoDBItemsOutlineView: NSOutlineView, ResultActions {
    weak var controller: DynamoDBItemsTreeController?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76:
            if selectedRow >= 0 { controller?.beginEditing(row: selectedRow) }
        case 51, 117:
            guard let commands = controller?.commandsForSelection() else { return }
            if commands.cells.contains(where: { $0.isItem }) { commands.deleteDocuments(nil) } else { commands.removeField(nil) }
        default:
            super.keyDown(with: event)
        }
    }

    private var commands: DynamoDBItemCommands? { controller?.commandsForSelection() }

    @objc func copy(_ sender: Any?) { commands?.copyValue(sender) }
    @objc func paste(_ sender: Any?) { commands?.pasteDocuments(sender) }
    @objc func copyValue(_ sender: Any?) { commands?.copyValue(sender) }
    @objc func copyField(_ sender: Any?) { commands?.copyField(sender) }
    @objc func copyFieldPath(_ sender: Any?) { commands?.copyFieldPath(sender) }
    @objc func copyDocuments(_ sender: Any?) { commands?.copyDocuments(sender) }
    @objc func pasteDocuments(_ sender: Any?) { commands?.pasteDocuments(sender) }
    @objc func viewDocument(_ sender: Any?) { commands?.viewDocument(sender) }
    @objc func editDocument(_ sender: Any?) { commands?.editDocument(sender) }
    @objc func duplicateDocument(_ sender: Any?) { commands?.duplicateDocument(sender) }
    @objc func deleteDocuments(_ sender: Any?) { commands?.deleteDocuments(sender) }
    @objc func editValue(_ sender: Any?) { commands?.editValue(sender) }
    @objc func addField(_ sender: Any?) { commands?.addField(sender) }
    @objc func renameField(_ sender: Any?) { commands?.renameField(sender) }
    @objc func removeField(_ sender: Any?) { commands?.removeField(sender) }
    @objc func addFieldToQuery(_ sender: Any?) { commands?.addFieldToQuery(sender) }
    @objc func addFieldToProjection(_ sender: Any?) { commands?.addFieldToProjection(sender) }
    @objc func addFieldToSort(_ sender: Any?) {}
}
