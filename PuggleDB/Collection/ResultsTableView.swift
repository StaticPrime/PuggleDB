import AppKit
import PuggleDBKit
import SwiftUI

/// Where the table is looking: the documents' top level, an embedded field of every document (Step Into Column), or
/// one document's value (Step Into Cell).
struct TableScope: Equatable {
    var path = FieldPath([])
    /// Set when stepped into one document's value.
    var documentIndex: Int?

    var isTop: Bool { path.isEmpty && documentIndex == nil }
}

/// The Table View: one row per document and one column per field, `_id` first, each value with its type's icon.
/// Objects and arrays can be stepped into (Return, or double-click), a single document's value with Shift; Delete steps
/// back out. A cell can be dragged into the visual query builder, edited by double-clicking it, and the context menu
/// has every field, document and column command.
struct ResultsTableView: View {
    let model: CollectionTabModel
    let settings: AppSettings

    var body: some View {
        VStack(spacing: 0) {
            if !model.tableScope.isTop {
                TablePathBar(model: model)
                Divider()
            }
            ResultsTableRepresentable(model: model, settings: settings)
        }
    }
}

/// "orders › address" or "orders › (3) items": where the table is, with each step back a button.
private struct TablePathBar: View {
    let model: CollectionTabModel

    var body: some View {
        HStack(spacing: 4) {
            Button(model.namespace.collection) { model.tableScope = TableScope() }
                .buttonStyle(.link)
            ForEach(Array(model.tableScope.path.keys.enumerated()), id: \.offset) { index, key in
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
                let isLast = index == model.tableScope.path.keys.count - 1
                let label = (index == 0 && model.tableScope.documentIndex != nil)
                    ? "(\(model.pagination.offset + (model.tableScope.documentIndex ?? 0) + 1)) \(key)" : key
                if isLast {
                    Text(label).font(.code(12, .semibold)).foregroundStyle(Theme.textPrimary)
                } else {
                    Button(label) {
                        model.tableScope.path = FieldPath(Array(model.tableScope.path.keys.prefix(index + 1)))
                    }
                    .buttonStyle(.link)
                    .font(.code(12))
                }
            }
            Spacer()
            Button {
                model.stepOut()
            } label: {
                Label("Step Out", systemImage: "arrow.uturn.left")
            }
            .controlSize(.small)
            .help("Step Out (Delete)")
        }
        .font(.code(12))
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(Theme.bar)
    }
}

private struct ResultsTableRepresentable: NSViewRepresentable {
    let model: CollectionTabModel
    let settings: AppSettings

    func makeCoordinator() -> ResultsTableController { ResultsTableController(model: model) }

    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scrollView }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.reloadIfNeeded(revision: model.revision, scope: model.tableScope, dateDisplay: settings.dateDisplay)
    }
}

/// One row of the table: which document it comes from, where its value is, and the value whose fields are the
/// columns.
private struct TableRow {
    var documentIndex: Int
    var basePath: FieldPath
    var value: BSONValue
    /// The row's label in the "#" column.
    var label: String

    func cellValue(_ key: String) -> BSONValue? {
        if key.contains(TableColumnKey.separator) {
            var current: BSONValue? = value
            for component in TableColumnKey.components(key) {
                guard case .document(let document)? = current else { return nil }
                current = document[component]
            }
            return current
        }
        return switch value {
        case .document(let document): document[key]
        case .array(let elements): Int(key).flatMap { elements.indices.contains($0) ? elements[$0] : nil }
        default: key == TableColumnKey.value ? value : nil
        }
    }
}

private enum TableColumnKey {
    static let number = "\u{1F}#"
    /// The column of a row that's a single value (an array of numbers stepped into, say).
    static let value = "\u{1F}value"
    /// Between the field names of an embedded field's column ("address", "city"), when embedded fields have columns
    /// of their own.
    static let separator: Character = "\u{1E}"

    static func components(_ key: String) -> [String] {
        key.split(separator: separator, omittingEmptySubsequences: false).map(String.init)
    }

    /// The column's title: "address.city" for an embedded field.
    static func title(_ key: String) -> String {
        key == value ? "value" : components(key).joined(separator: ".")
    }
}

@MainActor
final class ResultsTableController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSTextFieldDelegate {
    let model: CollectionTabModel
    let scrollView = NSScrollView()
    fileprivate let table = ResultsGridView()
    private let commands: ResultCommands
    private var rows: [TableRow] = []
    private var keys: [String] = []
    private var revision = -1
    private var scope = TableScope()
    private var dateDisplay: DateDisplay = .utc
    /// The column the table is sorted by, on this page only, and which way.
    private var sortKey: String?
    private var sortAscending = true
    /// Columns hidden with Hide Column.
    private var hiddenKeys: Set<String> = []

    init(model: CollectionTabModel) {
        self.model = model
        commands = ResultCommands(model: model)
        super.init()
        table.controller = self
        table.dataSource = self
        table.delegate = self
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.allowsColumnResizing = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.style = .fullWidth
        table.rowHeight = 22
        table.intercellSpacing = NSSize(width: 8, height: 0)
        table.gridStyleMask = [.solidVerticalGridLineMask]
        table.target = self
        table.doubleAction = #selector(doubleClicked(_:))
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        table.setAccessibilityLabel("Documents, table")
        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
    }

    // MARK: Loading

    func reloadIfNeeded(revision: Int, scope: TableScope, dateDisplay: DateDisplay) {
        guard revision != self.revision || scope != self.scope || dateDisplay != self.dateDisplay else { return }
        let scopeChanged = scope != self.scope
        self.revision = revision
        self.scope = scope
        self.dateDisplay = dateDisplay
        if scopeChanged { sortKey = nil }
        reload(rebuildColumns: true)
    }

    private func reload(rebuildColumns: Bool) {
        rows = Self.rows(of: model.documents, scope: scope, offset: model.pagination.offset)
        sortRows()
        let newKeys = Self.columnKeys(of: rows, embedded: model.showsEmbeddedFieldsAsColumns)
        if rebuildColumns || newKeys != keys {
            keys = newKeys
            rebuildTableColumns()
        }
        table.reloadData()
    }

    private static func rows(of documents: [BSONDocument], scope: TableScope, offset: Int) -> [TableRow] {
        if let index = scope.documentIndex {
            guard documents.indices.contains(index), let value = documents[index].value(at: scope.path) else { return [] }
            if case .array(let elements) = value {
                return elements.enumerated().map { position, element in
                    TableRow(documentIndex: index, basePath: scope.path.appending(String(position)), value: element, label: "[\(position)]")
                }
            }
            return [TableRow(documentIndex: index, basePath: scope.path, value: value, label: "\(offset + index + 1)")]
        }
        return documents.enumerated().map { index, document in
            let value: BSONValue = scope.path.isEmpty ? .document(document) : (document.value(at: scope.path) ?? .undefined)
            return TableRow(documentIndex: index, basePath: scope.path, value: value, label: "\(offset + index + 1)")
        }
    }

    /// The columns: every field of the rows' objects in the order they first appear (`_id` first), the positions of
    /// arrays, or one column when the rows are single values. With `embedded`, an embedded document's fields have
    /// columns of their own ("address.city") instead of one for the document.
    private static func columnKeys(of rows: [TableRow], embedded: Bool) -> [String] {
        var seen: Set<String> = []
        var keys: [String] = []
        var hasScalar = false
        for row in rows {
            switch row.value {
            case .document(let document):
                let fields = embedded ? embeddedKeys(of: document) : document.map(\.key)
                for key in fields where seen.insert(key).inserted { keys.append(key) }
            case .array(let elements):
                for position in elements.indices where seen.insert(String(position)).inserted { keys.append(String(position)) }
            case .undefined:
                continue
            default:
                hasScalar = true
            }
        }
        if let index = keys.firstIndex(of: "_id"), index > 0 {
            keys.remove(at: index)
            keys.insert("_id", at: 0)
        }
        if hasScalar || keys.isEmpty { keys.insert(TableColumnKey.value, at: 0) }
        return Array(keys.prefix(200))
    }

    /// A document's fields with each embedded document's fields in its place, at any depth; arrays, empty documents
    /// and `_id` stay whole.
    private static func embeddedKeys(of document: BSONDocument, prefix: String = "") -> [String] {
        var keys: [String] = []
        for element in document {
            let key = prefix.isEmpty ? element.key : prefix + String(TableColumnKey.separator) + element.key
            if case .document(let inner) = element.value, !inner.isEmpty, !(prefix.isEmpty && element.key == "_id") {
                keys += embeddedKeys(of: inner, prefix: key)
            } else {
                keys.append(key)
            }
        }
        return keys
    }

    private func rebuildTableColumns() {
        for column in table.tableColumns { table.removeTableColumn(column) }
        let number = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(TableColumnKey.number))
        number.title = "#"
        number.width = max(36, CGFloat(String(rows.count + model.pagination.offset).count) * 8 + 16)
        number.minWidth = 30
        number.headerCell.font = .systemFont(ofSize: 11, weight: .semibold)
        table.addTableColumn(number)
        for key in keys where !hiddenKeys.contains(key) {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(key))
            column.title = TableColumnKey.title(key)
            column.headerCell.font = .systemFont(ofSize: 11, weight: .semibold)
            column.minWidth = 40
            column.width = width(of: key)
            column.headerToolTip = (scope.path.isEmpty ? "" : scope.path.dotted + ".") + column.title
            column.sortDescriptorPrototype = NSSortDescriptor(key: key, ascending: true)
            table.addTableColumn(column)
        }
    }

    /// Wide enough for the header and the first rows' values, up to 300 points for text.
    private func width(of key: String) -> CGFloat {
        let font = Theme.codeFont(12)
        var widest = (TableColumnKey.title(key) as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold)]).width + 24
        for row in rows.prefix(60) {
            guard let value = row.cellValue(key) else { continue }
            let text = ResultsTreeController.valueText(value, dates: dateDisplay, limit: 80) as NSString
            widest = max(widest, text.size(withAttributes: [.font: font]).width + 30)
        }
        return min(max(widest, 60), 300)
    }

    // MARK: Data source and cells

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let key = tableColumn?.identifier.rawValue, rows.indices.contains(row) else { return nil }
        let isNumber = key == TableColumnKey.number
        let identifier = NSUserInterfaceItemIdentifier(isNumber ? "NumberCell" : "TableCell")
        let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? ValueCellView
            ?? ValueCellView(identifier: identifier, showsIcon: !isNumber)
        cell.textField?.delegate = self
        cell.textField?.isEditable = false
        if isNumber {
            cell.show(text: rows[row].label, color: Theme.textTertiaryNS, monospaced: true)
            return cell
        }
        guard let value = rows[row].cellValue(key) else {
            cell.show(text: "", color: .labelColor, icon: nil)
            cell.toolTip = "No \(TableColumnKey.title(key)) field"
            return cell
        }
        cell.show(text: ResultsTreeController.valueText(value, dates: dateDisplay), color: Theme.valueColorNS(value.type),
                  icon: ValueCellView.symbol(for: value), iconColor: Theme.valueColorNS(value.type), monospaced: true)
        cell.toolTip = "\(value.typeDisplayName): " + ResultsTreeController.valueText(value, dates: dateDisplay, limit: 1000)
        return cell
    }

    // MARK: Sorting (this page)

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let descriptor = tableView.sortDescriptors.first, let key = descriptor.key else { return }
        sortKey = key
        sortAscending = descriptor.ascending
        reload(rebuildColumns: false)
    }

    private func sortRows() {
        guard let sortKey else { return }
        let ascending = sortAscending
        rows.sort { left, right in
            let order = ValueOrder.compare(left.cellValue(sortKey), right.cellValue(sortKey))
            return ascending ? order < 0 : order > 0
        }
    }

    // MARK: Cells and selection

    /// The cell at a row and column, or nil for the "#" column (then the whole row's document).
    private func cell(row: Int, column: Int) -> ResultCell? {
        guard rows.indices.contains(row) else { return nil }
        let tableRow = rows[row]
        guard column >= 0, column < table.tableColumns.count else { return nil }
        let key = table.tableColumns[column].identifier.rawValue
        if key == TableColumnKey.number {
            guard model.documents.indices.contains(tableRow.documentIndex) else { return nil }
            return ResultCell(documentIndex: tableRow.documentIndex, path: FieldPath([]),
                              value: .document(model.documents[tableRow.documentIndex]))
        }
        guard let value = tableRow.cellValue(key) else { return nil }
        let path = key == TableColumnKey.value ? tableRow.basePath : FieldPath(tableRow.basePath.keys + TableColumnKey.components(key))
        return ResultCell(documentIndex: tableRow.documentIndex, path: path, value: value)
    }

    /// What the commands act on: the clicked cell for a context menu, otherwise the selected rows' cells in the
    /// column last clicked (or the documents).
    func commandsForSelection(clicked: Bool = false) -> ResultCommands {
        let column = clicked ? table.clickedColumn : table.lastClickedColumn
        let selected = table.selectedRowIndexes
        var targetRows: [Int]
        if clicked, table.clickedRow >= 0, !selected.contains(table.clickedRow) {
            targetRows = [table.clickedRow]
        } else {
            targetRows = Array(selected)
        }
        if targetRows.isEmpty, table.clickedRow >= 0 { targetRows = [table.clickedRow] }
        commands.cells = targetRows.compactMap { row in cell(row: row, column: column) ?? cell(row: row, column: 0) }
        return commands
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let indexes = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].documentIndex : nil }).sorted()
        model.selectedDocuments = indexes.compactMap { model.documents.indices.contains($0) ? model.documents[$0] : nil }
        if let row = table.selectedRowIndexes.first, let selected = cell(row: row, column: table.lastClickedColumn) {
            model.selectedField = .init(documentIndex: selected.documentIndex, path: selected.path)
        }
    }

    // MARK: Stepping in and out

    func stepInto(row: Int, column: Int, cellOnly: Bool) {
        guard let target = cell(row: row, column: column), !target.path.isEmpty, target.value.hasChildren else { return }
        if cellOnly || scope.documentIndex != nil || target.value.arrayValue.map({ _ in rows.count == 1 }) == true {
            model.tableScope = TableScope(path: target.path, documentIndex: target.documentIndex)
        } else {
            model.tableScope = TableScope(path: target.path)
        }
    }

    @objc private func doubleClicked(_ sender: Any?) {
        let row = table.clickedRow
        let column = table.clickedColumn
        guard row >= 0, let target = cell(row: row, column: column) else { return }
        if target.path.isEmpty {
            commandsForSelection(clicked: true).viewDocument(nil)
        } else if target.value.hasChildren {
            stepInto(row: row, column: column, cellOnly: NSEvent.modifierFlags.contains(.shift))
        } else {
            beginEditing(row: row, column: column)
        }
    }

    // MARK: Editing in place

    func beginEditing(row: Int, column: Int) {
        guard let target = cell(row: row, column: column), !target.path.isEmpty, !model.isReadOnly,
              ResultCommands.isEditableInPlace(target.value), target.path.dotted != "_id",
              let view = table.view(atColumn: column, row: row, makeIfNecessary: true) as? ValueCellView,
              let field = view.textField else { return }
        field.stringValue = ResultCommands.editingText(for: target.value)
        field.textColor = .labelColor
        field.isEditable = true
        field.tag = row << 12 | column
        table.window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, field.isEditable else { return }
        field.isEditable = false
        let row = field.tag >> 12
        let column = field.tag & 0xFFF
        let movement = notification.userInfo?["NSTextMovement"] as? Int
        guard movement != NSTextMovement.cancel.rawValue, let target = cell(row: row, column: column),
              model.documents.indices.contains(target.documentIndex) else {
            table.reloadData()
            return
        }
        let text = field.stringValue
        guard text != ResultCommands.editingText(for: target.value) else {
            table.reloadData()
            return
        }
        switch ResultCommands.typedValue(text, replacing: target.value) {
        case .success(let value):
            let document = model.documents[target.documentIndex]
            Task { await model.setField(target.path, to: value, in: document) }
        case .failure(let problem):
            model.notice = .init(text: problem.message, isError: true)
            table.reloadData()
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            control.abortEditing()
            (control as? NSTextField)?.isEditable = false
            table.reloadData()
            table.window?.makeFirstResponder(table)
            return true
        }
        return false
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = table.clickedRow
        let column = table.clickedColumn
        var columnItems: [NSMenuItem] = []
        if row >= 0, let target = cell(row: row, column: column), target.value.hasChildren, !target.path.isEmpty {
            columnItems.append(menuItem("Step Into Column", #selector(stepIntoClicked(_:)), key: "\r", modifiers: []))
            columnItems.append(menuItem("Step Into Cell", #selector(stepIntoCellClicked(_:)), key: "\r", modifiers: [.shift]))
        }
        if !scope.isTop {
            columnItems.append(menuItem("Step Out", #selector(stepOutClicked(_:))))
        }
        if column > 0 {
            columnItems.append(menuItem("Hide Column", #selector(hideColumnClicked(_:))))
        }
        if !hiddenKeys.isEmpty {
            columnItems.append(menuItem("Show All Columns", #selector(showAllColumns(_:))))
        }
        let built = commandsForSelection(clicked: true).menu(includingColumns: columnItems)
        for item in built.items {
            built.removeItem(item)
            menu.addItem(item)
        }
    }

    private func menuItem(_ title: String, _ action: Selector, key: String = "", modifiers: NSEvent.ModifierFlags = []) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = self
        return item
    }

    @objc private func stepIntoClicked(_ sender: Any?) { stepInto(row: table.clickedRow, column: table.clickedColumn, cellOnly: false) }
    @objc private func stepIntoCellClicked(_ sender: Any?) { stepInto(row: table.clickedRow, column: table.clickedColumn, cellOnly: true) }
    @objc private func stepOutClicked(_ sender: Any?) { model.stepOut() }

    @objc private func hideColumnClicked(_ sender: Any?) {
        let column = table.clickedColumn
        guard column > 0, column < table.tableColumns.count else { return }
        hiddenKeys.insert(table.tableColumns[column].identifier.rawValue)
        reload(rebuildColumns: true)
    }

    @objc private func showAllColumns(_ sender: Any?) {
        hiddenKeys.removeAll()
        reload(rebuildColumns: true)
    }

    // MARK: Dragging a cell into the query builder

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        // One field at a time from the table: the cell the drag started on.
        guard row == table.lastClickedRow,
              let target = cell(row: row, column: table.lastClickedColumn), !target.path.isEmpty,
              model.documents.indices.contains(target.documentIndex) else { return nil }
        let field = target.path.withoutArrayIndexes(in: model.documents[target.documentIndex]).dotted
        return QueryPartDrag.field(field, value: target.value.hasChildren ? nil : target.value).pasteboardItem()
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint,
                   forRowIndexes rowIndexes: IndexSet) {
        model.resultDragStarted()
    }
}

/// The table: it remembers the column last clicked (the cell a drag or a command is about), Return steps into a value,
/// Delete steps out, and the menu bar's commands reach the selection.
final class ResultsGridView: NSTableView, ResultActions {
    weak var controller: ResultsTableController?
    /// The column and row of the last mouse-down, so a drag carries that cell.
    private(set) var lastClickedColumn = 1
    private(set) var lastClickedRow = -1

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let column = self.column(at: point)
        if column >= 0 { lastClickedColumn = column }
        lastClickedRow = row(at: point)
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let column = self.column(at: point)
        if column >= 0 { lastClickedColumn = column }
        super.rightMouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76:
            if selectedRow >= 0 {
                controller?.stepInto(row: selectedRow, column: lastClickedColumn, cellOnly: event.modifierFlags.contains(.shift))
            }
        case 51:
            controller?.model.stepOut()
        case 117:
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

/// The order values sort in on a page: MongoDB's order of types (null, numbers, text, objects, arrays, binary,
/// ObjectId, booleans, dates…), then each type's own order. Missing values sort first.
enum ValueOrder {
    static func compare(_ left: BSONValue?, _ right: BSONValue?) -> Int {
        guard let left else { return right == nil ? 0 : -1 }
        guard let right else { return 1 }
        let leftRank = rank(left.type), rightRank = rank(right.type)
        if leftRank != rightRank { return leftRank < rightRank ? -1 : 1 }
        switch (left, right) {
        case let (.string(a), .string(b)): return a < b ? -1 : (a == b ? 0 : 1)
        case let (.bool(a), .bool(b)): return a == b ? 0 : (a ? 1 : -1)
        case let (.date(a), .date(b)): return a < b ? -1 : (a == b ? 0 : 1)
        case let (.objectId(a), .objectId(b)): return a < b ? -1 : (a == b ? 0 : 1)
        case let (.timestamp(a), .timestamp(b)): return a < b ? -1 : (a == b ? 0 : 1)
        default:
            if let a = number(left), let b = number(right) { return a < b ? -1 : (a == b ? 0 : 1) }
            let a = left.cellText(), b = right.cellText()
            return a < b ? -1 : (a == b ? 0 : 1)
        }
    }

    private static func number(_ value: BSONValue) -> Double? {
        switch value {
        case .int32(let int): Double(int)
        case .int64(let int): Double(int)
        case .double(let double): double
        case .decimal128(let decimal): Double(decimal.description)
        default: nil
        }
    }

    private static func rank(_ type: BSONType) -> Int {
        switch type {
        case .minKey: 0
        case .null, .undefined: 1
        case .int32, .int64, .double, .decimal128: 2
        case .string, .symbol: 3
        case .document: 4
        case .array: 5
        case .binary: 6
        case .objectId: 7
        case .bool: 8
        case .date: 9
        case .timestamp: 10
        case .regex: 11
        case .dbPointer, .javascript, .javascriptWithScope: 12
        case .maxKey: 13
        }
    }
}
