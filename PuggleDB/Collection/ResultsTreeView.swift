import AppKit
import PuggleDBKit
import SwiftUI

/// The Tree View: one row per document, opening into its fields, with Key, Value and Type columns. Rows can be
/// dragged into the visual query builder (several at once), values are edited by double-clicking them, and the context
/// menu has every field and document command.
struct ResultsTreeView: NSViewRepresentable {
    let model: CollectionTabModel
    let settings: AppSettings

    func makeCoordinator() -> ResultsTreeController { ResultsTreeController(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.reloadIfNeeded(revision: model.revision, dateDisplay: settings.dateDisplay)
    }
}

/// A row of the tree: a document (empty path) or one of its values.
final class ResultTreeNode: NSObject {
    let documentIndex: Int
    let path: FieldPath
    let key: String
    let value: BSONValue
    /// Where the row is kept open across pages and refreshes: the document's `_id` and the path.
    let stableKey: String
    private(set) lazy var children: [ResultTreeNode] = value.children.map { child in
        ResultTreeNode(documentIndex: documentIndex, path: path.appending(child.key), key: child.key, value: child.value,
                       stableKey: stableKey + "\u{1F}" + child.key)
    }

    init(documentIndex: Int, path: FieldPath, key: String, value: BSONValue, stableKey: String) {
        self.documentIndex = documentIndex
        self.path = path
        self.key = key
        self.value = value
        self.stableKey = stableKey
    }

    var cell: ResultCell { ResultCell(documentIndex: documentIndex, path: path, value: value) }
}

@MainActor
final class ResultsTreeController: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate, NSTextFieldDelegate {
    let model: CollectionTabModel
    let scrollView = NSScrollView()
    private let outline = ResultsOutlineView()
    private let commands: ResultCommands
    private var roots: [ResultTreeNode] = []
    private var revision = -1
    private var dateDisplay: DateDisplay = .utc
    /// Rows open across reloads, by `ResultTreeNode.stableKey`.
    private var expanded: Set<String> = []
    private var isReloading = false

    private enum Column {
        static let key = NSUserInterfaceItemIdentifier("Key")
        static let value = NSUserInterfaceItemIdentifier("Value")
        static let type = NSUserInterfaceItemIdentifier("Type")
    }

    /// Key's width when there's room: enough for "(10) {_id : 66f1c0a2e4b0c9a1d2f3e4d7}".
    private static let keyWidth: CGFloat = 340
    /// The columns fit the view until someone drags a column's edge; after that their widths are theirs.
    private var fitsColumns = true

    init(model: CollectionTabModel) {
        self.model = model
        commands = ResultCommands(model: model)
        super.init()
        let columns: [(NSUserInterfaceItemIdentifier, String, width: CGFloat, minWidth: CGFloat)] = [
            (Column.key, "Key", Self.keyWidth, 160), (Column.value, "Value", 360, 120), (Column.type, "Type", 100, 60),
        ]
        for (identifier, title, width, minWidth) in columns {
            let column = NSTableColumn(identifier: identifier)
            column.title = title
            column.width = width
            column.minWidth = minWidth
            if identifier == Column.type { column.resizingMask = .userResizingMask }
            column.headerCell.font = .systemFont(ofSize: 11, weight: .semibold)
            outline.addTableColumn(column)
        }
        outline.outlineTableColumn = outline.tableColumns[0]
        outline.columnAutoresizingStyle = .sequentialColumnAutoresizingStyle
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
        outline.setAccessibilityLabel("Documents, tree")
        scrollView.documentView = outline
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(viewResized(_:)), name: NSView.frameDidChangeNotification,
                                               object: scrollView.contentView)
    }

    // MARK: Column widths

    @objc private func viewResized(_ notification: Notification) {
        fitColumns()
    }

    /// Fits the columns to the view, so all three stay in sight beside the query builder: as the view narrows, Value
    /// gives up its width first and then Key, and as it widens Key gets its width back first. Type keeps its own.
    /// (AppKit's own column resizing only starts once the table is as wide as the view, which a table opening
    /// beside the builder never is.)
    private func fitColumns() {
        guard fitsColumns, outline.numberOfColumns == 3 else { return }
        let key = outline.tableColumns[0], value = outline.tableColumns[1], type = outline.tableColumns[2]
        // The spacing between and around the columns, as the table lays them out.
        let spacing = outline.rect(ofColumn: 2).maxX - (key.width + value.width + type.width)
        let room = scrollView.contentView.bounds.width - spacing - type.width
        guard room > key.minWidth + value.minWidth else { return }
        let keyWidth = max(key.minWidth, min(Self.keyWidth, room - value.minWidth))
        let valueWidth = max(value.minWidth, room - keyWidth)
        if key.width != keyWidth { key.width = keyWidth }
        if value.width != valueWidth { value.width = valueWidth }
    }

    func outlineViewColumnDidResize(_ notification: Notification) {
        if let header = outline.headerView, header.resizedColumn >= 0 { fitsColumns = false }
    }

    // MARK: Loading

    func reloadIfNeeded(revision: Int, dateDisplay: DateDisplay) {
        guard revision != self.revision || dateDisplay != self.dateDisplay else { return }
        self.revision = revision
        self.dateDisplay = dateDisplay
        reload()
    }

    private func reload() {
        isReloading = true
        defer { isReloading = false }
        let selectedKeys = Set(outline.selectedRowIndexes.compactMap { (outline.item(atRow: $0) as? ResultTreeNode)?.stableKey })
        roots = model.documents.enumerated().map { index, document in
            let idText = document["_id"].map { ShellSyntax.format($0) } ?? "#\(index)"
            return ResultTreeNode(documentIndex: index, path: FieldPath([]), key: Self.documentLabel(index: model.pagination.offset + index + 1, document: document),
                                  value: .document(document), stableKey: idText)
        }
        outline.reloadData()
        func restore(_ nodes: [ResultTreeNode]) {
            for node in nodes where expanded.contains(node.stableKey) {
                outline.expandItem(node)
                restore(node.children)
            }
        }
        restore(roots)
        if model.expandsFirstDocument, let first = roots.first {
            model.expandsFirstDocument = false
            expanded.insert(first.stableKey)
            outline.expandItem(first)
        }
        var rows = IndexSet()
        for row in 0..<outline.numberOfRows {
            if let node = outline.item(atRow: row) as? ResultTreeNode, selectedKeys.contains(node.stableKey) { rows.insert(row) }
        }
        outline.selectRowIndexes(rows, byExtendingSelection: false)
        publishSelection()
    }

    /// "(1) {_id : 66f1c0a2e4b0c9a1d2f3e4d7}", the way a document's row is labeled.
    static func documentLabel(index: Int, document: BSONDocument) -> String {
        guard let id = document["_id"] else { return "(\(index))" }
        let idText: String = switch id {
        case .objectId(let objectId): objectId.hex
        case .string(let string): string
        default: ShellSyntax.format(id)
        }
        return "(\(index)) {_id : \(idText)}"
    }

    // MARK: Data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = item as? ResultTreeNode else { return roots.count }
        return node.children.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let node = item as? ResultTreeNode else { return roots[index] }
        return node.children[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? ResultTreeNode)?.value.hasChildren ?? false
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !isReloading, let node = notification.userInfo?["NSObject"] as? ResultTreeNode else { return }
        expanded.insert(node.stableKey)
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !isReloading, let node = notification.userInfo?["NSObject"] as? ResultTreeNode else { return }
        expanded.remove(node.stableKey)
    }

    // MARK: Cells

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? ResultTreeNode, let column = tableColumn?.identifier else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("TreeCell-" + column.rawValue)
        let cell = outlineView.makeView(withIdentifier: identifier, owner: self) as? ValueCellView
            ?? ValueCellView(identifier: identifier, showsIcon: column == Column.key)
        switch column {
        case Column.key:
            cell.show(text: node.key, color: .labelColor, icon: node.path.isEmpty ? "doc.text" : ValueCellView.symbol(for: node.value),
                      iconColor: node.path.isEmpty ? Theme.accentNS : Theme.valueColorNS(node.value.type), weight: node.path.isEmpty ? .medium : .regular)
        case Column.value:
            cell.show(text: Self.valueText(node.value, dates: dateDisplay), color: Theme.valueColorNS(node.value.type), monospaced: true)
            cell.textField?.isEditable = false
            cell.textField?.delegate = self
        default:
            cell.show(text: node.path.isEmpty ? "Document" : (node.value.type == .document ? "Object" : node.value.typeDisplayName),
                      color: .secondaryLabelColor)
        }
        cell.toolTip = column == Column.value ? Self.valueText(node.value, dates: dateDisplay, limit: 2000) : nil
        return cell
    }

    /// A value as the tree and table show it: one line, bare where its icon and type already say what it is (an
    /// ObjectId's hex, an Int64's digits, a UUID), dates in the chosen time zone.
    static func valueText(_ value: BSONValue, dates: DateDisplay, limit: Int = 300) -> String {
        switch value {
        case .date(let date) where dates == .local:
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            formatter.timeZone = .current
            return formatter.string(from: date.date)
        case .date(let date):
            return date.iso8601String ?? value.cellText(limit: limit)
        case .objectId(let id):
            return id.hex
        case .int64(let int):
            return String(int)
        case .decimal128(let decimal):
            return decimal.description
        case .binary(let binary):
            return binary.uuid?.uuidString.lowercased() ?? value.cellText(limit: limit)
        default:
            return value.cellText(limit: limit)
        }
    }

    // MARK: Selection

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isReloading else { return }
        publishSelection()
    }

    private func selectedNodes(clicked: Bool = false) -> [ResultTreeNode] {
        let clickedRow = outline.clickedRow
        if clicked, clickedRow >= 0, !outline.selectedRowIndexes.contains(clickedRow) {
            return [outline.item(atRow: clickedRow)].compactMap { $0 as? ResultTreeNode }
        }
        return outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? ResultTreeNode }
    }

    private func publishSelection() {
        let nodes = selectedNodes()
        let indexes = Set(nodes.map(\.documentIndex)).sorted()
        model.selectedDocuments = indexes.compactMap { model.documents.indices.contains($0) ? model.documents[$0] : nil }
        model.selectedField = nodes.first.map { CollectionTabModel.SelectedField(documentIndex: $0.documentIndex, path: $0.path) }
    }

    /// The commands act on the selection (or the clicked row, for a context menu).
    func commandsForSelection(clicked: Bool = false) -> ResultCommands {
        commands.cells = selectedNodes(clicked: clicked).map(\.cell)
        return commands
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

    @objc private func doubleClicked(_ sender: Any?) {
        let row = outline.clickedRow
        guard row >= 0, let node = outline.item(atRow: row) as? ResultTreeNode else { return }
        if node.path.isEmpty || !ResultCommands.isEditableInPlace(node.value) || model.isReadOnly || node.path.dotted == "_id" {
            if node.value.hasChildren {
                if outline.isItemExpanded(node) { outline.collapseItem(node) } else { outline.expandItem(node) }
            }
            return
        }
        beginEditing(row: row)
    }

    func beginEditing(row: Int) {
        guard let node = outline.item(atRow: row) as? ResultTreeNode, !model.isReadOnly, !node.path.isEmpty,
              ResultCommands.isEditableInPlace(node.value), node.path.dotted != "_id" else { return }
        let column = outline.column(withIdentifier: Column.value)
        guard let cell = outline.view(atColumn: column, row: row, makeIfNecessary: true) as? ValueCellView,
              let field = cell.textField else { return }
        field.stringValue = ResultCommands.editingText(for: node.value)
        field.textColor = .labelColor
        field.isEditable = true
        field.tag = row
        outline.window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    func control(_ control: NSControl, textShouldEndEditing fieldEditor: NSText) -> Bool { true }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, field.isEditable else { return }
        field.isEditable = false
        let movement = notification.userInfo?["NSTextMovement"] as? Int
        guard movement != NSTextMovement.cancel.rawValue, let node = outline.item(atRow: field.tag) as? ResultTreeNode,
              model.documents.indices.contains(node.documentIndex) else {
            reloadRow(field.tag)
            return
        }
        let text = field.stringValue
        guard text != ResultCommands.editingText(for: node.value) else {
            reloadRow(field.tag)
            return
        }
        switch ResultCommands.typedValue(text, replacing: node.value) {
        case .success(let value):
            let document = model.documents[node.documentIndex]
            Task { await model.setField(node.path, to: value, in: document) }
        case .failure(let problem):
            model.notice = .init(text: problem.message, isError: true)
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

    // MARK: Dragging into the query builder

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        guard let node = item as? ResultTreeNode, !node.path.isEmpty, model.documents.indices.contains(node.documentIndex) else {
            return nil
        }
        let path = node.path.withoutArrayIndexes(in: model.documents[node.documentIndex])
        // An array element dragged on its own keeps its position, as it was dragged.
        let field = Int(node.path.last ?? "") != nil ? node.path.dotted : path.dotted
        return QueryPartDrag.field(field, value: node.value.hasChildren ? nil : node.value).pasteboardItem()
    }

    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint,
                     forItems draggedItems: [Any]) {
        model.resultDragStarted()
    }
}

/// The tree's outline: Return edits the selected value, Delete removes a field, and the menu bar's commands reach the
/// selection.
final class ResultsOutlineView: NSOutlineView, ResultActions {
    weak var controller: ResultsTreeController?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76:
            if selectedRow >= 0 { controller?.beginEditing(row: selectedRow) }
        case 51, 117:
            controller?.commandsForSelection().removeField(nil)
        default:
            super.keyDown(with: event)
        }
    }

    private var commands: ResultCommands? { controller?.commandsForSelection() }

    @objc func copy(_ sender: Any?) { commands?.copyValueAsText(sender) }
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
    @objc func addFieldToSort(_ sender: Any?) { commands?.addFieldToSort(sender) }
}

/// A cell: an optional type icon and one line of text.
final class ValueCellView: NSTableCellView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let showsIcon: Bool
    /// The text's own color, which a selected row's blue turns white.
    private var textColor = NSColor.labelColor

    init(identifier: NSUserInterfaceItemIdentifier, showsIcon: Bool) {
        self.showsIcon = showsIcon
        super.init(frame: .zero)
        self.identifier = identifier
        label.lineBreakMode = .byTruncatingTail
        label.cell?.truncatesLastVisibleLine = true
        label.maximumNumberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false
        label.focusRingType = .none
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.symbolConfiguration = .init(pointSize: 11, weight: .regular)
        addSubview(label)
        textField = label
        if showsIcon {
            addSubview(icon)
            imageView = icon
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
                icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 16),
                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 4),
            ])
        } else {
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2).isActive = true
        }
        NSLayoutConstraint.activate([
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(text: String, color: NSColor, icon symbol: String? = nil, iconColor: NSColor = .secondaryLabelColor,
              weight: NSFont.Weight = .regular, monospaced: Bool = false) {
        label.stringValue = text
        textColor = color
        applyTextColor()
        label.font = monospaced ? Theme.codeFont(12, weight) : .systemFont(ofSize: 12.5, weight: weight)
        if showsIcon {
            icon.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
            icon.contentTintColor = iconColor
        }
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        // A value being edited keeps the color its editing gave it.
        didSet { if !label.isEditable { applyTextColor() } }
    }

    /// Selected rows' text is white on the accent color, as a SQL table's is.
    private func applyTextColor() {
        label.textColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : textColor
    }

    /// The SF Symbol for a value's type, as the tree's keys and the table's cells show it.
    static func symbol(for value: BSONValue) -> String {
        switch value.type {
        case .objectId: "key.horizontal"
        case .string, .symbol: "quote.opening"
        case .int32, .int64, .double, .decimal128: "number"
        case .bool: "checkmark.square"
        case .document: "curlybraces"
        case .array: "list.bullet"
        case .date: "calendar"
        case .null: "circle.slash"
        case .undefined: "circle.dashed"
        case .binary: "doc"
        case .regex: "asterisk"
        case .timestamp: "clock"
        case .minKey: "arrow.down.to.line"
        case .maxKey: "arrow.up.to.line"
        case .javascript, .javascriptWithScope: "chevron.left.forwardslash.chevron.right"
        case .dbPointer: "link"
        }
    }
}
