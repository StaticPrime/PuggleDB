import AppKit
import PuggleDBKit
import SwiftUI

/// The Table View of a table tab's items, or of a `DynamoDBItemList`'s: one row per item and one column per attribute,
/// the key attributes first, then the others in the order the items first have them. Each value shows with its type's
/// icon; a missing attribute is blank. Columns sort the items by clicking their headers (DynamoDB's own order is the
/// key's), a cell drags into the builder, a tab's simple value is edited by double-clicking it, and the context menu
/// has every attribute and item command.
struct DynamoDBItemsTableView: NSViewRepresentable {
    let source: any DynamoDBItemsSource

    func makeCoordinator() -> DynamoDBItemsTableController { DynamoDBItemsTableController(source: source) }

    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scrollView }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.reloadIfNeeded(revision: source.revision)
    }
}

@MainActor
final class DynamoDBItemsTableController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSTextFieldDelegate {
    let source: any DynamoDBItemsSource
    let scrollView = NSScrollView()
    private let table = DynamoDBItemsGridView()
    let commands: DynamoDBItemCommands
    /// The rows in the order shown.
    private var rows: [DynamoDBItemRow] = []
    /// The attribute of each column after "#".
    private var names: [String] = []
    private var revision = -1
    private var isReloading = false
    private static let number = NSUserInterfaceItemIdentifier("\u{1F}#")

    init(source: any DynamoDBItemsSource) {
        self.source = source
        commands = DynamoDBItemCommands(source: source)
        super.init()
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.style = .fullWidth
        table.rowHeight = 22
        table.intercellSpacing = NSSize(width: 8, height: 0)
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.gridStyleMask = [.solidVerticalGridLineMask]
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(doubleClicked(_:))
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        table.controller = self
        table.setAccessibilityLabel("Items, table")
        scrollView.documentView = table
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
        let selected = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
        rows = sorted(source.rows)
        let keyNames = source.keyNames
        var order = keyNames
        for row in rows {
            for name in row.item.names where !order.contains(name) { order.append(name) }
        }
        if order != names || table.numberOfColumns != order.count + 1 {
            names = order
            rebuildColumns()
        }
        table.reloadData()
        var indexes = IndexSet()
        for (index, row) in rows.enumerated() where selected.contains(row.id) || (selected.isEmpty && source.selectedRowIDs.contains(row.id)) {
            indexes.insert(index)
        }
        table.selectRowIndexes(indexes, byExtendingSelection: false)
        publishSelection()
    }

    private func rebuildColumns() {
        for column in table.tableColumns { table.removeTableColumn(column) }
        let numberColumn = NSTableColumn(identifier: Self.number)
        numberColumn.title = "#"
        numberColumn.width = 44
        numberColumn.minWidth = 30
        numberColumn.headerCell.font = .systemFont(ofSize: 11, weight: .semibold)
        table.addTableColumn(numberColumn)
        let keyNames = source.keyNames
        for name in names {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(name))
            column.title = name
            column.width = keyNames.contains(name) ? 150 : 140
            column.minWidth = 40
            column.headerCell.font = .systemFont(ofSize: 11, weight: keyNames.contains(name) ? .bold : .semibold)
            column.sortDescriptorPrototype = NSSortDescriptor(key: name, ascending: true)
            column.headerToolTip = keyNames.contains(name) ? "\(name) (key)" : name
            table.addTableColumn(column)
        }
    }

    /// The page's rows in the order the column headers ask; DynamoDB's own order when none.
    private func sorted(_ rows: [DynamoDBItemRow]) -> [DynamoDBItemRow] {
        guard let descriptor = table.sortDescriptors.first, let key = descriptor.key else { return rows }
        return rows.sorted { left, right in
            let order = DynamoDBValueText.viewOrder(left.item[key], right.item[key])
            return descriptor.ascending ? order == .orderedAscending : order == .orderedDescending
        }
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        reload()
    }

    // MARK: Data source

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn?.identifier, rows.indices.contains(row) else { return nil }
        let entry = rows[row]
        if column == Self.number {
            let identifier = NSUserInterfaceItemIdentifier("DynamoDBGridNumber")
            let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? ValueCellView ?? ValueCellView(identifier: identifier, showsIcon: true)
            let symbol: String? = entry.state == .unchanged && entry.problem == nil
                ? nil : DynamoDBItemsTreeController.stateSymbol(entry.state, problem: entry.problem)
            cell.show(text: "\(row + 1)", color: .secondaryLabelColor, icon: symbol,
                      iconColor: entry.problem != nil ? .systemRed : DynamoDBItemsTreeController.stateTint(entry.state))
            cell.toolTip = entry.problem
            return cell
        }
        let identifier = NSUserInterfaceItemIdentifier("DynamoDBGridCell")
        let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? ValueCellView ?? ValueCellView(identifier: identifier, showsIcon: true)
        if let value = entry.item[column.rawValue] {
            cell.show(text: DynamoDBValueText.cell(value, limit: 200), color: entry.state == .deleted ? .secondaryLabelColor : DynamoDBItemsTreeController.color(for: value),
                      icon: DynamoDBItemsTreeController.symbol(for: value), iconColor: DynamoDBItemsTreeController.color(for: value), monospaced: true)
            cell.toolTip = value.type.displayName + ": " + DynamoDBValueText.cell(value, limit: 2000)
        } else {
            cell.show(text: "", color: .tertiaryLabelColor)
            cell.toolTip = nil
        }
        cell.textField?.isEditable = false
        cell.textField?.delegate = self
        return cell
    }

    // MARK: Selection

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isReloading else { return }
        publishSelection()
    }

    private func publishSelection() {
        source.selectedRowIDs = table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil }
        if let cell = cells(clicked: false).first(where: { !$0.isItem }), let path = cell.path {
            source.selectedPath = (cell.rowID, path)
        } else {
            source.selectedPath = nil
        }
    }

    /// The selected rows' cells in the last clicked column, or the items themselves in the "#" column.
    private func cells(clicked: Bool) -> [DynamoDBItemCell] {
        var indexes = table.selectedRowIndexes
        if clicked, table.clickedRow >= 0, !indexes.contains(table.clickedRow) { indexes = IndexSet(integer: table.clickedRow) }
        let columnIndex = clicked && table.clickedColumn >= 0 ? table.clickedColumn : table.lastClickedColumn
        let name = columnIndex > 0 && columnIndex < table.numberOfColumns ? table.tableColumns[columnIndex].identifier.rawValue : nil
        return indexes.compactMap { index -> DynamoDBItemCell? in
            guard rows.indices.contains(index) else { return nil }
            let row = rows[index]
            if let name, let value = row.item[name] { return DynamoDBItemCell(rowID: row.id, path: DynamoDBAttributePath(name), value: value) }
            return DynamoDBItemCell(rowID: row.id, path: nil, value: .map(row.item))
        }
    }

    func commandsForSelection(clicked: Bool = false) -> DynamoDBItemCommands {
        commands.cells = cells(clicked: clicked)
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
    }

    // MARK: Editing in place

    @objc private func doubleClicked(_ sender: Any?) {
        let row = table.clickedRow, column = table.clickedColumn
        guard rows.indices.contains(row) else { return }
        guard column > 0, beginEditing(row: row, column: column) else {
            source.requestEdit(rows[row])
            return
        }
    }

    /// Edits a string, number, Boolean or binary value in its cell; true when it could.
    @discardableResult
    func beginEditing(row: Int, column: Int) -> Bool {
        guard source.allowsChanges, rows.indices.contains(row), column > 0, column < table.numberOfColumns else { return false }
        let entry = rows[row]
        let name = table.tableColumns[column].identifier.rawValue
        guard entry.state != .deleted, let value = entry.item[name] else { return false }
        switch value.type {
        case .string, .number, .bool, .binary: break
        default: return false
        }
        if source.keyNames.contains(name), entry.state != .added { return false }
        guard let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) as? ValueCellView, let field = cell.textField else { return false }
        field.stringValue = DynamoDBValueText.editing(value)
        field.textColor = .labelColor
        field.isEditable = true
        field.tag = row * 10_000 + column
        table.window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
        return true
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, field.isEditable else { return }
        field.isEditable = false
        let row = field.tag / 10_000, column = field.tag % 10_000
        let movement = notification.userInfo?["NSTextMovement"] as? Int
        guard movement != NSTextMovement.cancel.rawValue, let tab = source.itemsTab, rows.indices.contains(row), column < table.numberOfColumns else {
            table.reloadData()
            return
        }
        let entry = rows[row]
        let name = table.tableColumns[column].identifier.rawValue
        guard let old = entry.item[name], field.stringValue != DynamoDBValueText.editing(old) else {
            table.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: column))
            return
        }
        switch DynamoDBValueText.parse(field.stringValue, as: old.type) {
        case .success(let value):
            tab.setValue(value, at: DynamoDBAttributePath(name), in: entry)
        case .failure(let problem):
            tab.notice = .init(text: problem.message, isError: true)
            table.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: column))
        }
    }

    // MARK: Dragging into the builder

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        let column = table.lastClickedColumn
        guard rows.indices.contains(row), column > 0, column < table.numberOfColumns else { return nil }
        let name = table.tableColumns[column].identifier.rawValue
        return QueryPartDrag.dynamoDBAttribute(DynamoDBPathText.text(DynamoDBAttributePath(name)), value: rows[row].item[name]).pasteboardItem()
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
        source.itemsTab?.showsBuilder = true
    }
}

/// The table's grid: Return edits the clicked cell, Delete marks the selected items deleted, and the menu bar's item
/// commands reach the selection.
final class DynamoDBItemsGridView: NSTableView, ResultActions {
    weak var controller: DynamoDBItemsTableController?
    /// The column of the last click, so the commands and a drag act on that attribute.
    private(set) var lastClickedColumn = 1

    override func mouseDown(with event: NSEvent) {
        let column = self.column(at: convert(event.locationInWindow, from: nil))
        if column >= 0 { lastClickedColumn = column }
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        let column = self.column(at: convert(event.locationInWindow, from: nil))
        if column >= 0 { lastClickedColumn = column }
        super.rightMouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76:
            if selectedRow >= 0 { controller?.beginEditing(row: selectedRow, column: lastClickedColumn) }
        case 51, 117:
            controller?.commandsForSelection().deleteDocuments(nil)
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
