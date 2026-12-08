import AppKit
import PuggleDBKit

/// The grid’s table view and what it does: cells drawn by their type, row numbers, headers with keys and types, rows
/// or a cell selected and moved through with the keyboard, copying, dragging a cell or a header out, and editing in
/// place (`RelationalResultsGridModel` holds the rows; this class shows them). Values read through the model’s
/// `values`, and SQL is written by its `dialect`.
@MainActor
final class RelationalResultsGridController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSTextFieldDelegate {
    unowned let model: RelationalResultsGridModel
    let scrollView = NSScrollView()
    let tableView = RelationalGridTableView()
    private let headerView = RelationalGridHeaderView()
    private let cellMenu = NSMenu()
    private let headerMenu = NSMenu()
    /// The cell being typed into.
    private var editing: (row: Int, column: Int)?
    /// Set while the table’s selection is being made to match the model’s.
    private var isApplyingSelection = false
    /// The column a click is about to focus (nil for the row numbers), until the selection follows it.
    private var clickedFocus: Int??

    static let numberID = NSUserInterfaceItemIdentifier("#")

    init(model: RelationalResultsGridModel) {
        self.model = model
        super.init()
        tableView.controller = self
        tableView.dataSource = self
        tableView.delegate = self
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
        tableView.allowsColumnReordering = true
        tableView.allowsColumnResizing = true
        tableView.allowsColumnSelection = false
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.style = .fullWidth
        tableView.rowHeight = 22
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.gridStyleMask = [.solidVerticalGridLineMask]
        tableView.gridColor = Theme.dividerNS
        tableView.target = self
        tableView.doubleAction = #selector(doubleClicked(_:))
        tableView.setDraggingSourceOperationMask(.copy, forLocal: true)
        tableView.setDraggingSourceOperationMask(.copy, forLocal: false)
        tableView.setAccessibilityLabel("Rows")
        headerView.controller = self
        tableView.headerView = headerView
        cellMenu.delegate = self
        tableView.menu = cellMenu
        headerMenu.delegate = self
        headerView.menu = headerMenu
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = Theme.surfaceNS
        reload(columnsChanged: true)
    }

    // MARK: Columns

    /// The model’s column a table column shows, nil for the row numbers.
    func modelColumn(_ tableColumn: NSTableColumn) -> Int? {
        let raw = tableColumn.identifier.rawValue
        guard raw.hasPrefix("c") else { return nil }
        return Int(raw.dropFirst())
    }

    func modelColumn(atTableColumn index: Int) -> Int? {
        guard index >= 0, index < tableView.tableColumns.count else { return nil }
        return modelColumn(tableView.tableColumns[index])
    }

    /// Where a model’s column is in the table now (columns move), nil when it’s hidden.
    func tableColumnIndex(for column: Int) -> Int? {
        let index = tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("c\(column)"))
        guard index >= 0, !tableView.tableColumns[index].isHidden else { return nil }
        return index
    }

    /// The model’s columns as they’re shown: in the table’s order, the hidden ones left out.
    var shownColumns: [Int] {
        tableView.tableColumns.compactMap { $0.isHidden ? nil : modelColumn($0) }
    }

    var hiddenColumns: [Int] {
        tableView.tableColumns.compactMap { $0.isHidden ? modelColumn($0) : nil }
    }

    private func rebuildColumns() {
        for column in tableView.tableColumns { tableView.removeTableColumn(column) }
        let number = NSTableColumn(identifier: Self.numberID)
        number.title = "#"
        number.headerCell = RelationalGridHeaderCell(textCell: "#")
        number.headerCell.font = .systemFont(ofSize: 11, weight: .semibold)
        number.headerCell.alignment = .right
        number.minWidth = 30
        number.resizingMask = .userResizingMask
        number.headerToolTip = "Row numbers: click to select every row"
        tableView.addTableColumn(number)
        sizeNumberColumn()
        for (index, gridColumn) in model.columns.enumerated() {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c\(index)"))
            let header = RelationalGridHeaderCell(textCell: gridColumn.name)
            header.font = .systemFont(ofSize: 11, weight: .semibold)
            header.keys = (gridColumn.isPrimaryKey ? 1 : 0) | (gridColumn.foreignKey != nil ? 2 : 0)
            column.headerCell = header
            column.title = gridColumn.name
            column.headerToolTip = gridColumn.headerHelp(using: model.dialect)
            column.minWidth = 40
            column.maxWidth = 2000
            column.resizingMask = .userResizingMask
            column.width = width(of: index, rows: 60)
            tableView.addTableColumn(column)
        }
    }

    /// Wide enough for the header and the values of the first `rows` rows, up to 320 points.
    private func width(of column: Int, rows count: Int?, limit: CGFloat = 320) -> CGFloat {
        let gridColumn = model.columns[column]
        let headerFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let keys: CGFloat = gridColumn.isPrimaryKey || gridColumn.foreignKey != nil ? 16 : 0
        var widest = (gridColumn.name as NSString).size(withAttributes: [.font: headerFont]).width + 26 + keys
        let font = Theme.codeFont(12)
        let icon: CGFloat = gridColumn.type.category == .boolean ? 18 : 0
        let rows = count.map { Array(model.rows.prefix($0)) } ?? model.rows
        // Room for a new row’s DEFAULT.
        if model.isEditable { widest = max(widest, ("DEFAULT" as NSString).size(withAttributes: [.font: Theme.codeFont(11)]).width + 16) }
        for row in rows {
            let text = row.value(column).map { model.values.display($0, type: gridColumn.type, limit: 120) } ?? model.missingText
            widest = max(widest, (text as NSString).size(withAttributes: [.font: font]).width + 16 + icon)
        }
        return min(max(widest, 56), limit)
    }

    private func sizeNumberColumn() {
        guard let number = tableView.tableColumn(withIdentifier: Self.numberID) else { return }
        let digits = String(model.rowNumberOffset + max(model.rows.count, 1)).count
        let wanted = max(36, CGFloat(digits) * 8 + 18)
        if abs(number.width - wanted) > 0.5 { number.width = wanted }
    }

    func sizeToFit(column: Int) {
        guard let index = tableColumnIndex(for: column) else { return }
        tableView.tableColumns[index].width = width(of: column, rows: nil, limit: 1200)
    }

    func setHidden(_ hidden: Bool, column: Int) {
        let index = tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("c\(column)"))
        guard index >= 0 else { return }
        // At least one column stays.
        if hidden, shownColumns.count <= 1 { return }
        tableView.tableColumns[index].isHidden = hidden
        if hidden, model.focusedColumn == column { model.selectionChanged(rows: model.selectedRows, column: nil) }
        updateFocusDrawing()
    }

    func showAllColumns() {
        for column in tableView.tableColumns { column.isHidden = false }
    }

    // MARK: Reloading

    func reload(columnsChanged: Bool) {
        cancelEditing()
        if columnsChanged { rebuildColumns() }
        sizeNumberColumn()
        tableView.reloadData()
        updateSortIndicators()
        applySelection()
    }

    func reloadRows() {
        cancelEditing()
        sizeNumberColumn()
        tableView.reloadData()
        applySelection()
    }

    func reloadRows(_ indexes: IndexSet) {
        let valid = indexes.filteredIndexSet { $0 < tableView.numberOfRows }
        guard !valid.isEmpty else { return }
        tableView.reloadData(forRowIndexes: valid, columnIndexes: IndexSet(integersIn: 0..<tableView.numberOfColumns))
        for row in valid {
            (tableView.rowView(atRow: row, makeIfNecessary: false) as? RelationalGridRowView)?.state = rowState(row)
        }
        updateFocusDrawing()
    }

    func updateSortIndicators() {
        var highlighted: NSTableColumn?
        for column in tableView.tableColumns {
            guard let index = modelColumn(column), model.columns.indices.contains(index),
                  let sort = model.sortIndicators.first(where: { ScalarName.same($0.column, model.columns[index].name) }) else {
                tableView.setIndicatorImage(nil, in: column)
                continue
            }
            tableView.setIndicatorImage(NSImage(named: sort.ascending ? "NSAscendingSortIndicator" : "NSDescendingSortIndicator"), in: column)
            if highlighted == nil, model.sortIndicators.first.map({ ScalarName.same($0.column, sort.column) }) == true { highlighted = column }
        }
        tableView.highlightedTableColumn = highlighted
    }

    // MARK: Selection

    func applySelection() {
        isApplyingSelection = true
        defer { isApplyingSelection = false }
        let rows = model.selectedRows.filteredIndexSet { $0 < tableView.numberOfRows }
        if tableView.selectedRowIndexes != rows { tableView.selectRowIndexes(rows, byExtendingSelection: false) }
        if let first = rows.first { tableView.scrollRowToVisible(first) }
        if let column = model.focusedColumn, let index = tableColumnIndex(for: column) { tableView.scrollColumnToVisible(index) }
        updateFocusDrawing()
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isApplyingSelection else { return }
        let focus = clickedFocus ?? model.focusedColumn
        model.selectionChanged(rows: tableView.selectedRowIndexes, column: tableView.selectedRowIndexes.isEmpty ? nil : focus)
        updateFocusDrawing()
    }

    /// A click is about to land on a column (−1 off the columns): its cell takes the focus, the row numbers give it up.
    func willClick(tableColumn index: Int) {
        guard index >= 0 else {
            clickedFocus = nil
            return
        }
        clickedFocus = .some(modelColumn(atTableColumn: index))
    }

    /// The click is over: the focus is where it landed, even when the selection didn’t change.
    func didClick() {
        if let focus = clickedFocus {
            model.selectionChanged(rows: tableView.selectedRowIndexes, column: tableView.selectedRowIndexes.isEmpty ? nil : focus)
            updateFocusDrawing()
        }
        clickedFocus = nil
    }

    /// Outlines the focused cell of each selected row.
    func updateFocusDrawing() {
        let focus = model.focusedColumn
        let selected = model.selectedRows
        tableView.enumerateAvailableRowViews { rowView, row in
            for index in 0..<rowView.numberOfColumns {
                guard let cell = rowView.view(atColumn: index) as? RelationalGridCellView else { continue }
                let column = self.modelColumn(atTableColumn: index)
                cell.isFocusedCell = column != nil && column == focus && selected.contains(row)
            }
        }
    }

    /// Moves the focused cell left or right through the shown columns (into the first row, when none is selected).
    func moveFocus(by offset: Int) {
        let shown = shownColumns
        guard !shown.isEmpty, tableView.numberOfRows > 0 else { return }
        var rows = model.selectedRows
        if rows.isEmpty {
            rows = [0]
            tableView.selectRowIndexes(rows, byExtendingSelection: false)
        }
        let next: Int
        if let focus = model.focusedColumn, let position = shown.firstIndex(of: focus) {
            next = shown[min(max(position + offset, 0), shown.count - 1)]
        } else {
            next = offset >= 0 ? shown[0] : shown[shown.count - 1]
        }
        model.selectionChanged(rows: rows, column: next)
        if let index = tableColumnIndex(for: next) { tableView.scrollColumnToVisible(index) }
        updateFocusDrawing()
    }

    func clearFocus() {
        model.selectionChanged(rows: model.selectedRows, column: nil)
        updateFocusDrawing()
    }

    func focus() {
        tableView.window?.makeFirstResponder(tableView)
    }

    // MARK: Cells

    func numberOfRows(in tableView: NSTableView) -> Int { model.rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, model.rows.indices.contains(row) else { return nil }
        guard let column = modelColumn(tableColumn) else {
            let cell = tableView.makeView(withIdentifier: Self.numberID, owner: self) as? RelationalGridCellView
                ?? RelationalGridCellView(identifier: Self.numberID)
            let gridRow = model.rows[row]
            let label = gridRow.isNew ? "New" : "\(model.rowNumberOffset + row + 1)"
            let color: NSColor = gridRow.isNew ? RelationalGridStyle.newRowTextNS : Theme.textTertiaryNS
            cell.show(text: label, color: color, font: .monospacedDigitSystemFont(ofSize: 11, weight: .regular), alignment: .right,
                      struck: gridRow.isDeleted)
            cell.toolTip = gridRow.isNew ? "A new row, added when the changes are submitted"
                : gridRow.isDeleted ? "Deleted when the changes are submitted" : nil
            cell.tint = nil
            cell.isFocusedCell = false
            return cell
        }
        guard model.columns.indices.contains(column) else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("Cell")
        let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? RelationalGridCellView ?? RelationalGridCellView(identifier: identifier)
        configure(cell, row: row, column: column)
        return cell
    }

    private func configure(_ cell: RelationalGridCellView, row: Int, column: Int) {
        let gridRow = model.rows[row]
        let gridColumn = model.columns[column]
        let type = gridColumn.type
        let font = Theme.codeFont(12)
        let alignment: NSTextAlignment = type.category.isNumeric ? .right : .left
        if gridRow.isNew, gridRow.defaults.contains(column) {
            cell.show(text: "DEFAULT", color: Theme.textTertiaryNS, font: Theme.codeFont(11), alignment: alignment)
            cell.toolTip = gridColumn.defaultDescription.map { "Left to its default: \($0)" }
                ?? "Left out of the INSERT: the server puts NULL here, unless it has a default"
        } else if let value = gridRow.value(column) {
            var text = model.values.display(value, type: type, limit: 500)
            let isCut = gridRow.truncated.contains(column)
            if isCut, !text.hasSuffix("…") { text += "…" }
            var symbol: String?
            var symbolColor = Theme.textTertiaryNS
            if type.category == .boolean {
                let isTrue = RelationalGridStyle.isTrue(value)
                symbol = isTrue ? "checkmark.square.fill" : "square"
                symbolColor = isTrue ? Theme.boolNS : Theme.textTertiaryNS
            }
            cell.show(text: text, color: RelationalGridStyle.color(for: type.category), font: font, alignment: alignment, symbol: symbol,
                      symbolColor: symbolColor, struck: gridRow.isDeleted)
            cell.toolTip = isCut ? Self.cutHelp : help(for: value, type: type, shown: text)
        } else {
            cell.show(text: model.missingText, color: Theme.nullNS, font: Theme.codeFont(11), alignment: alignment, struck: gridRow.isDeleted)
            cell.toolTip = model.missingHelp ?? model.missingText
        }
        cell.tint = gridRow.edited.contains(column) && !gridRow.isNew ? RelationalGridStyle.editedCellNS : nil
        cell.isFocusedCell = model.focusedColumn == column && model.selectedRows.contains(row)
    }

    /// What a value cut short when it was read says on hover.
    static let cutHelp = "Only the start of this value was read: it was cut short to keep the rows quick to show, so it can’t be edited here."

    /// The whole value on hover (up to a long page of it), when the cell shows less than all of it.
    private func help(for value: String, type: RelationalColumnType, shown: String) -> String? {
        let whole = type.category == .json ? model.values.editingText(value, type: type) : value
        if whole == shown, whole.count <= 40 { return nil }
        let limit = 6000
        guard whole.count > limit else { return whole }
        return String(whole.prefix(limit)) + "…\n\n(\(whole.count.formatted()) characters: open the value to see it all)"
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = tableView.makeView(withIdentifier: NSUserInterfaceItemIdentifier("Row"), owner: self) as? RelationalGridRowView ?? RelationalGridRowView()
        view.identifier = NSUserInterfaceItemIdentifier("Row")
        view.state = rowState(row)
        return view
    }

    private func rowState(_ row: Int) -> RelationalGridRowView.State {
        guard model.rows.indices.contains(row) else { return .normal }
        let gridRow = model.rows[row]
        if gridRow.isDeleted { return .deleted }
        if gridRow.isNew { return .new }
        return .normal
    }

    // MARK: Headers

    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        guard let column = modelColumn(tableColumn) else {
            tableView.selectAll(nil)
            clearFocus()
            return
        }
        sort(RelationalGridSortRequest(column: column, ascending: nil, adding: NSEvent.modifierFlags.contains(.shift)))
    }

    func sort(_ request: RelationalGridSortRequest) {
        if let onSort = model.onSort { onSort(request) } else { model.sortRows(request) }
    }

    func tableView(_ tableView: NSTableView, shouldReorderColumn columnIndex: Int, toColumn newColumnIndex: Int) -> Bool {
        columnIndex > 0 && newColumnIndex > 0
    }

    // MARK: Clicking and the keyboard

    @objc private func doubleClicked(_ sender: Any?) {
        let row = tableView.clickedRow
        guard row >= 0 else { return }
        guard let column = modelColumn(atTableColumn: tableView.clickedColumn) else {
            if tableView.clickedColumn >= 0 { model.onOpenRow?(row) }
            return
        }
        editOrOpen(row: row, column: column)
    }

    /// Types into the cell when it can be changed (or opens it in the value editor, for a long or structured value);
    /// otherwise shows its value.
    func editOrOpen(row: Int, column: Int) {
        if model.canEdit(row: row, column: column) {
            beginEditing(row: row, column: column)
        } else {
            openValueEditor(row: row, column: column)
        }
    }

    /// A key the grid answers: the arrows move the focused cell, Return edits it (⌥↩ opens the value editor), Delete
    /// deletes the selected rows, Escape gives the focus back to whole rows, and typing starts editing the cell.
    func handleKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch event.keyCode {
        case 123 where modifiers.isEmpty:
            moveFocus(by: -1)
            return true
        case 124 where modifiers.isEmpty:
            moveFocus(by: 1)
            return true
        case 36, 76:
            guard let row = model.selectedRow else { return false }
            let column = model.focusedColumn ?? shownColumns.first
            guard let column else { return false }
            if modifiers.contains(.option) { openValueEditor(row: row, column: column) } else { editOrOpen(row: row, column: column) }
            return true
        case 51, 117:
            guard model.isEditable, !model.selectedRows.isEmpty else { return false }
            model.delete(rows: model.selectedRows)
            return true
        case 53:
            guard model.focusedColumn != nil else { return false }
            clearFocus()
            return true
        default:
            guard model.isEditable, modifiers.isSubset(of: [.shift]), let row = model.selectedRow, model.selectedRows.count == 1,
                  let column = model.focusedColumn, model.canEdit(row: row, column: column),
                  let characters = event.characters, !characters.isEmpty,
                  characters.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && $0.value < 0xF700 }) else { return false }
            beginEditing(row: row, column: column, typed: characters)
            return true
        }
    }

    // MARK: Editing in place

    /// Values edited in the value editor rather than in their cell: JSON (laid out), binary, XML, ENUM and SET (picked
    /// from their labels), and long or multi-line text.
    static func editsInSheet(_ value: String?, type: RelationalColumnType) -> Bool {
        if [.json, .binary, .xml].contains(type.category) { return true }
        // ENUM and SET values are picked from their labels there.
        if type.choiceLabels != nil { return true }
        guard let value else { return false }
        return value.count > 300 || value.contains(where: \.isNewline)
    }

    /// A value as its cell’s editor shows it: booleans written `t` and `f` as true and false, NULL empty.
    static func editingText(_ value: String?, type: RelationalColumnType) -> String {
        guard let value else { return "" }
        if type.category == .boolean {
            if value == "t" { return "true" }
            if value == "f" { return "false" }
        }
        return value
    }

    func beginEditing(row: Int, column: Int, typed: String? = nil) {
        guard model.canEdit(row: row, column: column) else {
            NSSound.beep()
            return
        }
        let gridRow = model.rows[row]
        let type = model.columns[column].type
        let isDefault = gridRow.isNew && gridRow.defaults.contains(column)
        if typed == nil, !isDefault, Self.editsInSheet(gridRow.value(column), type: type) {
            openValueEditor(row: row, column: column)
            return
        }
        cancelEditing()
        if model.selectedRows != [row] || model.focusedColumn != column { model.select(rows: [row], column: column) }
        guard let index = tableColumnIndex(for: column) else { return }
        tableView.scrollRowToVisible(row)
        tableView.scrollColumnToVisible(index)
        guard let cell = tableView.view(atColumn: index, row: row, makeIfNecessary: true) as? RelationalGridCellView else { return }
        editing = (row, column)
        model.editProblem = nil
        cell.beginEditing(text: typed ?? (isDefault ? "" : Self.editingText(gridRow.value(column), type: type)), delegate: self)
        tableView.window?.makeFirstResponder(cell.label)
        if let editor = cell.label.currentEditor() {
            if typed == nil {
                editor.selectAll(nil)
            } else {
                editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0)
            }
        }
    }

    /// What typed text puts in the cell: nil when it changes nothing (the same text, scalar by scalar, or nothing typed
    /// into a NULL or DEFAULT cell), `.some(nil)` for NULL (an emptied cell of a type that has no empty value). Text that
    /// differs only in how an accent is written is a change, which the server stores as it’s written.
    func typedValue(_ text: String, row: Int, column: Int) -> String?? {
        guard model.rows.indices.contains(row), model.columns.indices.contains(column) else { return nil }
        let gridRow = model.rows[row]
        let type = model.columns[column].type
        if gridRow.isNew, gridRow.defaults.contains(column) { return text.isEmpty ? nil : .some(text) }
        if ScalarName.same(text, Self.editingText(gridRow.value(column), type: type)) { return nil }
        if text.isEmpty, type.category != .text, type.category != .other { return .some(nil) }
        return .some(text)
    }

    func control(_ control: NSControl, textShouldEndEditing fieldEditor: NSText) -> Bool {
        guard let editing, let value = typedValue(fieldEditor.string, row: editing.row, column: editing.column) else { return true }
        if let problem = model.problem(with: value, column: editing.column) {
            model.editProblem = problem
            NSSound.beep()
            return false
        }
        return true
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, let editing else { return }
        self.editing = nil
        let text = field.stringValue
        (field.superview as? RelationalGridCellView)?.endEditing()
        let movement = notification.userInfo?["NSTextMovement"] as? Int
        if movement != NSTextMovement.cancel.rawValue, let value = typedValue(text, row: editing.row, column: editing.column) {
            model.setValue(value, row: editing.row, column: editing.column)
        } else {
            reloadRows([editing.row])
        }
        tableView.window?.makeFirstResponder(tableView)
        // Tab and Shift-Tab go on to the next or previous cell that can be changed.
        if movement == NSTextMovement.tab.rawValue || movement == NSTextMovement.backtab.rawValue {
            let shown = shownColumns
            guard let position = shown.firstIndex(of: editing.column) else { return }
            let step = movement == NSTextMovement.tab.rawValue ? 1 : -1
            var next = position + step
            while shown.indices.contains(next) {
                if model.canEdit(row: editing.row, column: shown[next]) {
                    beginEditing(row: editing.row, column: shown[next])
                    return
                }
                next += step
            }
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            control.abortEditing()
            cancelEditing()
            model.editProblem = nil
            tableView.window?.makeFirstResponder(tableView)
            return true
        }
        return false
    }

    /// Stops typing into a cell without keeping what was typed.
    private func cancelEditing() {
        guard let editing else { return }
        self.editing = nil
        if let index = tableColumnIndex(for: editing.column), editing.row < tableView.numberOfRows,
           let cell = tableView.view(atColumn: index, row: editing.row, makeIfNecessary: false) as? RelationalGridCellView {
            cell.label.abortEditing()
            cell.endEditing()
            if editing.row < model.rows.count { configure(cell, row: editing.row, column: editing.column) }
        }
    }

    // MARK: The value editor

    func openValueEditor(row: Int, column: Int) {
        guard model.rows.indices.contains(row), model.columns.indices.contains(column) else { return }
        let gridRow = model.rows[row]
        let isDefault = gridRow.isNew && gridRow.defaults.contains(column)
        let editable = model.canEdit(row: row, column: column)
        RelationalValueEditor.show(column: model.columns[column], value: isDefault ? nil : gridRow.value(column), isDefault: isDefault,
                                   canSetDefault: model.canSetDefault(row: row, column: column), isTruncated: gridRow.truncated.contains(column),
                                   values: model.values,
                                   over: model.hostWindow ?? tableView.window,
                                   commit: editable ? { [weak self] edit in self?.apply(edit, row: row, column: column) } : nil)
    }

    private func apply(_ edit: RelationalValueEdit, row: Int, column: Int) {
        switch edit {
        case .value(let value): model.setValue(value, row: row, column: column)
        case .setDefault: model.setDefault(row: row, column: column)
        }
    }

    // MARK: Copying

    func copySelection() {
        guard let text = model.copyText() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func copyAs(_ sender: NSMenuItem) {
        guard let format = RelationalCopyFormat(rawValue: sender.representedObject as? String ?? ""), !model.selectedRows.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(model.text(rows: model.selectedRows, format: format), forType: .string)
    }

    @objc private func copyValue(_ sender: Any?) { copySelection() }

    @objc private func copyColumnName(_ sender: NSMenuItem) {
        guard let column = sender.representedObject as? Int, model.columns.indices.contains(column) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(model.columns[column].name, forType: .string)
    }

    // MARK: Dragging out

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        // One cell at a time: the one the drag started on.
        guard row == self.tableView.lastClickedRow, let column = modelColumn(atTableColumn: self.tableView.lastClickedColumn),
              editing == nil, let drag = model.drag(row: row, column: column) else { return nil }
        return drag.pasteboardItem(using: model.dialect)
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint,
                   forRowIndexes rowIndexes: IndexSet) {
        let row = self.tableView.lastClickedRow
        let column = self.tableView.lastClickedColumn
        if row >= 0, column >= 0, let image = Self.image(of: tableView.frameOfCell(atColumn: column, row: row), in: tableView) {
            session.enumerateDraggingItems(options: [], for: tableView, classes: [NSPasteboardItem.self], searchOptions: [:]) { item, _, _ in
                item.setDraggingFrame(tableView.frameOfCell(atColumn: column, row: row), contents: image)
            }
        }
        model.onDragStarted?()
    }

    /// A header began to be dragged down out of the header: its column goes to the query builder.
    func beginHeaderDrag(tableColumn index: Int, event: NSEvent) {
        guard let column = modelColumn(atTableColumn: index), let drag = model.drag(row: nil, column: column) else { return }
        let item = NSDraggingItem(pasteboardWriter: drag.pasteboardItem(using: model.dialect))
        let frame = headerView.headerRect(ofColumn: index)
        item.setDraggingFrame(frame, contents: Self.image(of: frame, in: headerView))
        headerView.beginDraggingSession(with: [item], event: event, source: headerView)
        model.onDragStarted?()
    }

    func canDragHeader(_ index: Int) -> Bool {
        modelColumn(atTableColumn: index) != nil
    }

    private static func image(of rect: NSRect, in view: NSView) -> NSImage? {
        guard rect.width > 0, rect.height > 0, let rep = view.bitmapImageRepForCachingDisplay(in: rect) else { return nil }
        view.cacheDisplay(in: rect, to: rep)
        let image = NSImage(size: rect.size)
        image.addRepresentation(rep)
        return image
    }

    // MARK: Context menus

    /// A right-click on a row that isn’t selected selects it, and the cell clicked takes the focus, so the menu’s
    /// commands act on what was clicked.
    func prepareContextMenu(row: Int, tableColumn: Int) {
        guard row >= 0 else { return }
        let column = modelColumn(atTableColumn: tableColumn)
        if !model.selectedRows.contains(row) {
            model.select(rows: [row], column: column)
        } else if tableColumn >= 0 {
            model.selectionChanged(rows: model.selectedRows, column: column)
            updateFocusDrawing()
        }
    }

    /// Shows the selected cell’s context menu (or its column header’s) where it is, as a right-click there would.
    func showContextMenu(forHeader: Bool) {
        if forHeader {
            guard let column = model.focusedColumn ?? shownColumns.first, let index = tableColumnIndex(for: column) else { return }
            headerView.menuColumn = index
            let rect = headerView.headerRect(ofColumn: index)
            headerMenu.popUp(positioning: nil, at: NSPoint(x: rect.minX + 12, y: rect.maxY), in: headerView)
        } else {
            guard let row = model.selectedRow else { return }
            let index = model.focusedColumn.flatMap(tableColumnIndex(for:)) ?? 1
            let rect = tableView.frameOfCell(atColumn: index, row: row)
            cellMenu.popUp(positioning: nil, at: NSPoint(x: rect.minX + 12, y: rect.maxY), in: tableView)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu === headerMenu {
            buildHeaderMenu(menu)
        } else {
            buildCellMenu(menu)
        }
    }

    private func buildCellMenu(_ menu: NSMenu) {
        guard !model.selectedRows.isEmpty else { return }
        let rows = model.selectedRows
        let cells = model.selectedCells
        let count = rows.count
        let copy = item(cells.isEmpty ? (count == 1 ? "Copy Row" : "Copy \(count) Rows") : (cells.count == 1 ? "Copy Value" : "Copy \(cells.count) Values"),
                        #selector(copyValue(_:)))
        menu.addItem(copy)
        let copyAs = NSMenuItem(title: count == 1 ? "Copy Row As" : "Copy \(count) Rows As", action: nil, keyEquivalent: "")
        let formats = NSMenu(title: "Copy As")
        for format in RelationalCopyFormat.allCases {
            let formatItem = item(format == .sqlInsert ? model.insertsTitle : format.title, #selector(copyAs(_:)))
            formatItem.representedObject = format.rawValue
            formats.addItem(formatItem)
        }
        copyAs.submenu = formats
        menu.addItem(copyAs)
        if let column = model.focusedColumn {
            let name = item("Copy Column Name", #selector(copyColumnName(_:)))
            name.representedObject = column
            menu.addItem(name)
        }
        if let (row, column) = cells.first {
            menu.addItem(.separator())
            let editable = model.canEdit(row: row, column: column)
            menu.addItem(item(editable ? "Edit Value…" : "View Value…", #selector(openFocusedValue(_:))))
            if model.isEditable {
                let canNull = cells.contains { model.canEdit(row: $0.row, column: $0.column) } && model.columns[column].isNullable
                menu.addItem(item("Set NULL", #selector(setNullClicked(_:)), enabled: canNull))
                menu.addItem(item("Set DEFAULT", #selector(setDefaultClicked(_:)), enabled: cells.contains { model.canSetDefault(row: $0.row, column: $0.column) }))
            }
        }
        if let extra = model.cellMenuItems?(), !extra.isEmpty {
            menu.addItem(.separator())
            extra.forEach(menu.addItem)
        }
    }

    private func buildHeaderMenu(_ menu: NSMenu) {
        let index = headerView.menuColumn
        guard let column = modelColumn(atTableColumn: index), model.columns.indices.contains(column) else {
            if !hiddenColumns.isEmpty { menu.addItem(item("Show All Columns", #selector(showAllColumnsClicked(_:)))) }
            return
        }
        let name = model.columns[column].name
        for (title, ascending) in [("Sort Ascending", true), ("Sort Descending", false)] {
            let sortItem = item(title, #selector(sortClicked(_:)))
            sortItem.representedObject = [column, ascending ? 1 : 0]
            if let first = model.sortIndicators.first, ScalarName.same(first.column, name), first.ascending == ascending { sortItem.state = .on }
            menu.addItem(sortItem)
        }
        menu.addItem(.separator())
        let hide = item("Hide “\(name)”", #selector(hideColumnClicked(_:)), enabled: shownColumns.count > 1)
        hide.representedObject = column
        menu.addItem(hide)
        if !hiddenColumns.isEmpty { menu.addItem(item("Show All Columns", #selector(showAllColumnsClicked(_:)))) }
        let columnsItem = NSMenuItem(title: "Columns", action: nil, keyEquivalent: "")
        let list = NSMenu(title: "Columns")
        for (position, gridColumn) in model.columns.enumerated() {
            let toggle = item(gridColumn.name, #selector(toggleColumnClicked(_:)))
            toggle.representedObject = position
            toggle.state = tableColumnIndex(for: position) != nil ? .on : .off
            list.addItem(toggle)
        }
        columnsItem.submenu = list
        menu.addItem(columnsItem)
        let fit = item("Size to Fit", #selector(sizeToFitClicked(_:)))
        fit.representedObject = column
        menu.addItem(fit)
        menu.addItem(.separator())
        let copyName = item("Copy Column Name", #selector(copyColumnName(_:)))
        copyName.representedObject = column
        menu.addItem(copyName)
        if let extra = model.headerMenuItems?(column), !extra.isEmpty {
            menu.addItem(.separator())
            extra.forEach(menu.addItem)
        }
    }

    private func item(_ title: String, _ action: Selector, enabled: Bool = true) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: enabled ? action : nil, keyEquivalent: "")
        menuItem.target = self
        menuItem.isEnabled = enabled
        return menuItem
    }

    @objc private func openFocusedValue(_ sender: Any?) {
        guard let (row, column) = model.selectedCells.first else { return }
        openValueEditor(row: row, column: column)
    }

    @objc private func setNullClicked(_ sender: Any?) {
        for (row, column) in model.selectedCells where model.canEdit(row: row, column: column) {
            model.setValue(nil, row: row, column: column)
        }
    }

    @objc private func setDefaultClicked(_ sender: Any?) {
        for (row, column) in model.selectedCells { model.setDefault(row: row, column: column) }
    }

    @objc private func sortClicked(_ sender: NSMenuItem) {
        guard let values = sender.representedObject as? [Int], values.count == 2 else { return }
        sort(RelationalGridSortRequest(column: values[0], ascending: values[1] == 1, adding: false))
    }

    @objc private func hideColumnClicked(_ sender: NSMenuItem) {
        guard let column = sender.representedObject as? Int else { return }
        setHidden(true, column: column)
    }

    @objc private func toggleColumnClicked(_ sender: NSMenuItem) {
        guard let column = sender.representedObject as? Int else { return }
        setHidden(tableColumnIndex(for: column) != nil, column: column)
    }

    @objc private func showAllColumnsClicked(_ sender: Any?) { showAllColumns() }

    @objc private func sizeToFitClicked(_ sender: NSMenuItem) {
        guard let column = sender.representedObject as? Int else { return }
        sizeToFit(column: column)
    }
}

// MARK: - The table view

/// The grid’s table: it remembers where the last click was (the cell a drag or a command is about), answers the
/// grid’s keys, and copies.
final class RelationalGridTableView: NSTableView, NSMenuItemValidation {
    weak var controller: RelationalResultsGridController?
    private(set) var lastClickedColumn = -1
    private(set) var lastClickedRow = -1

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        lastClickedColumn = column(at: point)
        lastClickedRow = row(at: point)
        // A Control-click is a right-click: its menu acts on the row clicked.
        if event.modifierFlags.contains(.control) {
            controller?.prepareContextMenu(row: lastClickedRow, tableColumn: lastClickedColumn)
            return super.mouseDown(with: event)
        }
        controller?.willClick(tableColumn: lastClickedColumn)
        super.mouseDown(with: event)
        controller?.didClick()
    }

    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        lastClickedColumn = column(at: point)
        lastClickedRow = row(at: point)
        controller?.prepareContextMenu(row: lastClickedRow, tableColumn: lastClickedColumn)
        super.rightMouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if controller?.handleKey(event) == true { return }
        super.keyDown(with: event)
    }

    @objc func copy(_ sender: Any?) { controller?.copySelection() }

    /// Edit ▸ Copy Value (⌥⌘C): the focused cells' values, or the selected rows, as ⌘C copies them.
    @objc func copyValue(_ sender: Any?) { controller?.copySelection() }

    /// Edit ▸ Delete: the selected rows are deleted when the changes are submitted.
    @objc func delete(_ sender: Any?) {
        guard let model = controller?.model, model.isEditable else { return }
        model.delete(rows: model.selectedRows)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(copy(_:)), #selector(copyValue(_:)): !selectedRowIndexes.isEmpty
        case #selector(delete(_:)): controller?.model.isEditable == true && !selectedRowIndexes.isEmpty
        default: true
        }
    }
}

// MARK: - Headers

/// The header row: right-clicking a header gives that column’s menu, and dragging a header down out of the row
/// carries its column to the query builder (sideways it moves the column, as ever).
final class RelationalGridHeaderView: NSTableHeaderView, NSDraggingSource {
    weak var controller: RelationalResultsGridController?
    /// The column the menu is for.
    var menuColumn = -1

    override func menu(for event: NSEvent) -> NSMenu? {
        menuColumn = column(at: convert(event.locationInWindow, from: nil))
        return super.menu(for: event)
    }

    override func mouseDown(with event: NSEvent) {
        let start = convert(event.locationInWindow, from: nil)
        let index = column(at: start)
        guard index >= 0, let window, controller?.canDragHeader(index) == true else { return super.mouseDown(with: event) }
        // Near a column’s edge is where it’s resized.
        let rect = headerRect(ofColumn: index)
        guard start.x > rect.minX + 4, start.x < rect.maxX - 6 else { return super.mouseDown(with: event) }
        // Peek at the mouse until it has gone somewhere: down (or up) out of the header drags the column out;
        // anything else is the header’s own click or drag, which gets the events from here.
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: .distantFuture, inMode: .eventTracking, dequeue: false) {
            guard next.type == .leftMouseDragged else { break }
            let point = convert(next.locationInWindow, from: nil)
            let dx = abs(point.x - start.x)
            let dy = abs(point.y - start.y)
            if dx < 4, dy < 4 {
                _ = window.nextEvent(matching: [.leftMouseDragged], until: .distantFuture, inMode: .eventTracking, dequeue: true)
                continue
            }
            if dy > dx {
                _ = window.nextEvent(matching: [.leftMouseDragged], until: .distantFuture, inMode: .eventTracking, dequeue: true)
                controller?.beginHeaderDrag(tableColumn: index, event: next)
                return
            }
            break
        }
        super.mouseDown(with: event)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}

/// A header with a key before its name: a gold key for the primary key, a blue link for a foreign key. (Only plain
/// values are kept here: AppKit copies header cells bit for bit.)
final class RelationalGridHeaderCell: NSTableHeaderCell {
    /// 1: primary key, 2: foreign key, 3: both.
    var keys: UInt8 = 0

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        guard keys != 0 else { return super.drawInterior(withFrame: cellFrame, in: controlView) }
        var frame = cellFrame
        var x = frame.minX + 4
        for (bit, symbol, color) in [(UInt8(1), "key.fill", RelationalGridStyle.primaryKeyNS), (2, "link", RelationalGridStyle.foreignKeyNS)]
            where keys & bit != 0 {
            let configuration = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold).applying(.init(paletteColors: [color]))
            if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(configuration) {
                let size = image.size
                image.draw(in: NSRect(x: x, y: frame.midY - size.height / 2, width: size.width, height: size.height))
                x += size.width + 2
            }
        }
        let used = x - frame.minX - 2
        frame.origin.x += used
        frame.size.width -= used
        super.drawInterior(withFrame: frame, in: controlView)
    }
}

// MARK: - Cells and rows

/// A cell: its value (a boolean with a box), NULL dimmed, DEFAULT in a new row; tinted when it’s edited, outlined when
/// it’s the focused cell, struck through in a deleted row; typed into when it’s edited in place.
final class RelationalGridCellView: NSTableCellView {
    let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private var labelLeading: NSLayoutConstraint!
    private var textColor = NSColor.labelColor
    private var isEditingValue = false
    var tint: NSColor? {
        didSet { if tint != oldValue { needsDisplay = true } }
    }
    var isFocusedCell = false {
        didSet { if isFocusedCell != oldValue { needsDisplay = true } }
    }

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        wantsLayer = true
        label.lineBreakMode = .byTruncatingTail
        label.usesSingleLineMode = true
        label.maximumNumberOfLines = 1
        label.cell?.truncatesLastVisibleLine = true
        label.translatesAutoresizingMaskIntoConstraints = false
        label.focusRingType = .none
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.isHidden = true
        addSubview(icon)
        addSubview(label)
        textField = label
        labelLeading = label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 13),
            labelLeading,
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(text: String, color: NSColor, font: NSFont, alignment: NSTextAlignment, symbol: String? = nil,
              symbolColor: NSColor = .secondaryLabelColor, struck: Bool = false) {
        textColor = color
        label.font = font
        label.alignment = alignment
        if struck {
            label.attributedStringValue = NSAttributedString(string: text, attributes: [
                .font: font, .foregroundColor: color, .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                .paragraphStyle: Self.paragraph(alignment),
            ])
        } else {
            label.stringValue = text
            applyTextColor()
        }
        if let symbol {
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
            icon.contentTintColor = symbolColor
            icon.isHidden = false
            labelLeading.constant = 23
        } else {
            icon.isHidden = true
            labelLeading.constant = 6
        }
    }

    private static func paragraph(_ alignment: NSTextAlignment) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        return style
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyTextColor() }
    }

    /// Selected rows’ text is white on the accent color.
    private func applyTextColor() {
        guard !isEditingValue else { return }
        label.textColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : textColor
    }

    func beginEditing(text: String, delegate: any NSTextFieldDelegate) {
        isEditingValue = true
        label.isEditable = true
        label.isSelectable = true
        label.drawsBackground = true
        label.backgroundColor = .textBackgroundColor
        label.textColor = .textColor
        label.font = Theme.codeFont(12)
        label.lineBreakMode = .byClipping
        label.stringValue = text
        label.delegate = delegate
    }

    func endEditing() {
        isEditingValue = false
        label.isEditable = false
        label.isSelectable = false
        label.drawsBackground = false
        label.lineBreakMode = .byTruncatingTail
        label.delegate = nil
        applyTextColor()
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = tint?.cgColor
            layer?.borderColor = isFocusedCell ? Theme.accentNS.cgColor : nil
        }
        layer?.borderWidth = isFocusedCell ? 2 : 0
        layer?.cornerRadius = isFocusedCell ? 3 : 0
    }
}

/// A row: tinted green when it’s new, red when it’s to be deleted, with a stripe in the same color at its start that
/// shows through the selection.
final class RelationalGridRowView: NSTableRowView {
    /// What’s waiting for the row: nothing, an INSERT or a DELETE.
    enum State {
        case normal, new, deleted
    }

    var state = State.normal {
        didSet { if state != oldValue { needsDisplay = true } }
    }

    private var color: NSColor? {
        switch state {
        case .normal: nil
        case .new: RelationalGridStyle.newRowNS
        case .deleted: RelationalGridStyle.deletedRowNS
        }
    }

    /// How much of its color a new or deleted row takes.
    static let tint = 0.16

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        guard let color else { return }
        color.withAlphaComponent(Self.tint).setFill()
        bounds.fill()
        drawStripe(color)
    }

    override func drawSelection(in dirtyRect: NSRect) {
        super.drawSelection(in: dirtyRect)
        if let color { drawStripe(color) }
    }

    private func drawStripe(_ color: NSColor) {
        color.setFill()
        NSRect(x: 0, y: 0, width: 3, height: bounds.height).fill()
    }
}

/// The grid’s colors.
enum RelationalGridStyle {
    /// The color values of a kind are written in: numbers, dates, booleans and the like each have theirs; text is
    /// plain.
    static func color(for category: RelationalValueCategory) -> NSColor {
        switch category {
        case .integer, .decimal, .floatingPoint, .money: Theme.numberNS
        case .boolean: Theme.boolNS
        case .date, .time, .timestamp, .timestampWithTimeZone, .interval: Theme.dateNS
        case .uuid: Theme.objectIdNS
        case .json: Theme.codeNS
        case .binary: Theme.binaryNS
        case .network, .bitString: Theme.regexNS
        default: Theme.textPrimaryNS
        }
    }

    /// Whether a boolean’s text is true: `t` (PostgreSQL), `true` or `1` (SQL Server’s bit).
    static func isTrue(_ value: String) -> Bool {
        value == "t" || value == "1" || value.caseInsensitiveCompare("true") == .orderedSame
    }

    static let editedCellNS = Theme.dynamicNS(light: 0xF6B93B, dark: 0xC98A1B, lightAlpha: 0.30, darkAlpha: 0.30)
    static let newRowNS = Theme.dynamicNS(light: 0x30A46C, dark: 0x4CC38A)
    /// A new row's “New”, where its number would be: in light, dark enough to read at 4.5:1 on the row's green over the
    /// other rows' color too.
    static let newRowTextNS = Theme.dynamicNS(light: 0x1D7047, dark: 0x6FD9A1)
    static let deletedRowNS = Theme.dynamicNS(light: 0xE5484D, dark: 0xFF6369)
    static let primaryKeyNS = Theme.dynamicNS(light: 0xB7860B, dark: 0xF2C94C)
    static let foreignKeyNS = Theme.dynamicNS(light: 0x0A8AC9, dark: 0x3DC3F2)
}
