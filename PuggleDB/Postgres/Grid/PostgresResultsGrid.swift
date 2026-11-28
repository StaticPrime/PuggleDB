import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A grid of PostgreSQL rows, for SwiftUI: the table `model` keeps (see `PostgresResultsGridModel`). The same table
/// view stays with the model, so its column widths, order, hidden columns and scroll position last while the grid is
/// off screen (another tab in front, the record view).
struct PostgresResultsGrid: NSViewRepresentable {
    let model: PostgresResultsGridModel

    func makeNSView(context: Context) -> PostgresGridHostView {
        PostgresGridHostView(content: model.controller.scrollView)
    }

    func updateNSView(_ host: PostgresGridHostView, context: Context) {
        host.attach()
    }

    static func dismantleNSView(_ host: PostgresGridHostView, coordinator: ()) {
        host.detach()
    }
}

/// Holds the grid's scroll view for one SwiftUI view. When another view takes the scroll view, this one lets it go
/// without taking it back.
final class PostgresGridHostView: NSView {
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

// MARK: - Columns and rows

/// A column of a results grid: the result's column and its type, and, in a table tab, what the table says of it: its
/// keys, whether it can be edited, its default.
struct PostgresGridColumn: Hashable {
    var column: PGColumn
    var type: PGType
    /// Part of the primary key (or of the unique key that identifies rows).
    var isPrimaryKey = false
    /// Where it points, when it's in a foreign key.
    var foreignKey: PGForeignKeyTarget?
    /// Whether a row read from the table can have this cell changed.
    var isEditable = false
    /// Whether a new row's cell can be typed into: not for identity ALWAYS and generated columns.
    var isEditableInNewRows = false
    /// What a new row's cell left to DEFAULT gets: the default's expression, "generated", "identity".
    var defaultDescription: String?
    var isNullable = true
    var comment: String?

    init(column: PGColumn, type: PGType) {
        self.column = column
        self.type = type
    }

    var name: String { column.name }

    /// What the header's tooltip says: the name and type, the keys, the comment.
    var headerHelp: String {
        var lines = [name + " — " + (column.typeName.isEmpty ? type.name : column.typeName)]
        if isPrimaryKey { lines.append("Primary key") }
        if let foreignKey {
            lines.append("References " + foreignKey.table.qualifiedName + "(" + foreignKey.columns.joined(separator: ", ") + ")")
        }
        if !isNullable { lines.append("NOT NULL") }
        if let defaultDescription { lines.append("Default: " + defaultDescription) }
        if let comment, !comment.isEmpty { lines.append(comment) }
        return lines.joined(separator: "\n")
    }
}

/// A row of a results grid: its values, and while editing what's waiting to be submitted.
struct PostgresGridRow: Hashable {
    /// The values as the server sent them; nil for a row added here.
    var original: PGRow?
    /// The values shown: the original ones with this row's edits.
    var values: PGRow
    /// The columns (their indexes) edited and not submitted yet.
    var edited: Set<Int> = []
    /// A new row's columns left to their defaults (left out of its INSERT).
    var defaults: Set<Int> = []
    var isDeleted = false

    init(values: PGRow) {
        original = values
        self.values = values
    }

    init(newRowWith values: PGRow, defaults: Set<Int>) {
        original = nil
        self.values = values
        self.defaults = defaults
    }

    var isNew: Bool { original == nil }
    var hasChanges: Bool { isNew || isDeleted || !edited.isEmpty }

    func value(_ column: Int) -> String? {
        values.indices.contains(column) ? values[column] : nil
    }
}

/// A column the rows are sorted by, as the headers show it.
struct PostgresGridSort: Hashable {
    /// The column's name.
    var column: String
    var ascending: Bool
}

/// A header clicked to sort: by which column (an index into the grid's columns), which way (nil: the other way from
/// how it's sorted now, ascending at first), and whether it's added to the sort (⇧-click) rather than replacing it.
struct PostgresGridSortRequest: Hashable {
    var column: Int
    var ascending: Bool?
    var adding: Bool
}

// MARK: - The model

/// What a results grid shows and how: its columns and rows, which rows and cell are selected, and, while editing,
/// the changes waiting in the rows to be submitted. A SQL console shows a statement's rows with one, read-only; a
/// table tab shows a page of its table and edits it.
///
/// Read-only use takes three lines:
///
///     let grid = PostgresResultsGridModel()
///     grid.show(result, types: types)        // the statement's PGResult, and its columns' types by OID
///     PostgresResultsGrid(model: grid)       // in a SwiftUI view
///
/// Cells show `PGValues.display` (NULL as a dimmed NULL), numbers on the right; the full value is on hover and in the
/// value viewer (double-click, or ⌥↩). Rows or a single cell can be selected and moved through with the arrow keys;
/// ⌘C copies, and the context menu copies as CSV, TSV, JSON, SQL INSERTs, Markdown or HTML. Headers show the type and
/// keys on hover; columns can be resized, moved and hidden. Clicking a header sorts the rows here unless `onSort` is
/// set. A cell or header dragged out carries its column (and value) for the query builder (`PostgresColumnDrag`).
@Observable
final class PostgresResultsGridModel {
    private(set) var columns: [PostgresGridColumn] = []
    private(set) var rows: [PostgresGridRow] = []
    /// What the first row's number is after: the page's offset.
    var rowNumberOffset = 0 {
        didSet { if oldValue != rowNumberOffset { _controller?.reloadRows() } }
    }
    /// The table the rows come from: copied INSERTs name it, and drags carry it.
    var relation: PGRelationRef?
    /// Editing: cells can be typed into, rows added and deleted, and the changes wait in the rows until the owner
    /// submits them. Off for a console's results.
    var isEditable = false {
        didSet { if oldValue != isEditable { _controller?.reloadRows() } }
    }
    /// While editing, whether rows read from the table can be deleted (not without a row identity: only new rows go).
    var allowsDeletingRows = true
    /// The sort the headers show: the owner's ORDER BY, or the rows sorted here.
    var sortIndicators: [PostgresGridSort] = [] {
        didSet { if oldValue != sortIndicators { _controller?.updateSortIndicators() } }
    }
    /// The selected rows (indexes into `rows`), and the column of the cell in focus; nil when whole rows are selected.
    private(set) var selectedRows = IndexSet()
    private(set) var focusedColumn: Int?
    /// Why the last value typed into a cell was refused (it isn't of the column's type, say), for the owner to show.
    var editProblem: String?
    /// Bumped whenever the rows or their changes change, and when the columns do (`columnsRevision` too).
    private(set) var revision = 0
    private(set) var columnsRevision = 0

    /// The window, for the value editor's sheet.
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// A header clicked: the owner sorts (a table tab writes its ORDER BY). Without it, the grid sorts its rows.
    @ObservationIgnored var onSort: ((PostgresGridSortRequest) -> Void)?
    /// A cell or a header began to be dragged out (the table tab opens its query builder to take it).
    @ObservationIgnored var onDragStarted: (() -> Void)?
    /// A row's number double-clicked (the table tab shows the row in its record view).
    @ObservationIgnored var onOpenRow: ((Int) -> Void)?
    /// The owner's items for a cell's context menu, after the grid's own (the selection is already the clicked one).
    @ObservationIgnored var cellMenuItems: (() -> [NSMenuItem])?
    /// The owner's items for a header's context menu, for a column (its index).
    @ObservationIgnored var headerMenuItems: ((Int) -> [NSMenuItem])?

    @ObservationIgnored private var _controller: PostgresResultsGridController?

    init() {}

    /// The table view and its scroll view, made the first time they're needed.
    var controller: PostgresResultsGridController {
        if let _controller { return _controller }
        let made = PostgresResultsGridController(model: self)
        _controller = made
        return made
    }

    // MARK: Showing rows

    /// Shows a statement's rows, its columns typed from `types` (`PostgresCatalog.types(oids:)`), built-in types
    /// without it.
    func show(_ result: PGResult, types: [UInt32: PGType] = [:], rowNumberOffset: Int = 0) {
        show(columns: result.columns, types: types, rows: result.rows, rowNumberOffset: rowNumberOffset)
    }

    func show(columns: [PGColumn], types: [UInt32: PGType] = [:], rows: [PGRow], rowNumberOffset: Int = 0) {
        let gridColumns = columns.map { column in
            PostgresGridColumn(column: column, type: Self.type(of: column, types: types))
        }
        show(columns: gridColumns, rows: rows, rowNumberOffset: rowNumberOffset)
    }

    /// Shows rows with columns described in full (a table tab's: keys, editing, defaults). Any changes waiting in the
    /// rows shown before are dropped; the column layout (widths, order, hidden columns) stays while the columns do.
    func show(columns: [PostgresGridColumn], rows: [PGRow], rowNumberOffset: Int = 0) {
        let columnsChanged = columns != self.columns
        forgetUndo()
        self.columns = columns
        self.rows = rows.map(PostgresGridRow.init(values:))
        self.rowNumberOffset = rowNumberOffset
        editProblem = nil
        if columnsChanged {
            columnsRevision &+= 1
            sortIndicators = sortIndicators.filter { sort in columns.contains { $0.name == sort.column } }
        }
        let keptRows = selectedRows.filteredIndexSet { $0 < rows.count }
        selectedRows = keptRows
        if let focusedColumn, !columns.indices.contains(focusedColumn) { self.focusedColumn = nil }
        revision &+= 1
        _controller?.reload(columnsChanged: columnsChanged)
    }

    /// Empties the grid (a statement that returned no rows, a failed query).
    func clear() {
        show(columns: [PostgresGridColumn](), rows: [])
    }

    /// A column's type: from `types`, else the built-in type, else its name as the server gave it.
    static func type(of column: PGColumn, types: [UInt32: PGType]) -> PGType {
        types[column.typeOID] ?? PGType.builtin(column.typeOID)
            ?? PGType(oid: column.typeOID, name: column.typeName.isEmpty ? "unknown" : column.typeName, category: .other)
    }

    /// A value, nil for NULL (and for a cell that isn't there).
    func value(row: Int, column: Int) -> String? {
        rows.indices.contains(row) ? rows[row].value(column) : nil
    }

    /// The index of a column by name, the first one when names repeat.
    func columnIndex(named name: String) -> Int? {
        columns.firstIndex { $0.name == name }
    }

    // MARK: Selection

    /// Selects rows, and a cell in them when `column` is given, and scrolls to the first.
    func select(rows indexes: IndexSet, column: Int? = nil) {
        let valid = indexes.filteredIndexSet { $0 < rows.count }
        selectedRows = valid
        focusedColumn = column.flatMap { columns.indices.contains($0) ? $0 : nil }
        _controller?.applySelection()
    }

    /// The table view's selection, as the user changes it.
    func selectionChanged(rows indexes: IndexSet, column: Int?) {
        if selectedRows != indexes { selectedRows = indexes }
        if focusedColumn != column { focusedColumn = column }
    }

    /// The first selected row.
    var selectedRow: Int? { selectedRows.first }

    /// The cells the cell commands act on: the focused column of the selected rows.
    var selectedCells: [(row: Int, column: Int)] {
        guard let focusedColumn else { return [] }
        return selectedRows.map { ($0, focusedColumn) }
    }

    // MARK: Copying

    /// The columns as they're shown: in the grid's order, without the hidden ones.
    var shownColumns: [Int] {
        _controller?.shownColumns ?? Array(columns.indices)
    }

    /// Rows as text in a format (the shown columns, in their order), NULLs as the format writes them.
    func text(rows indexes: IndexSet, format: PGRowsText.Format, includesHeader: Bool = true) -> String {
        let shown = shownValues(rows: indexes)
        return PGRowsText.text(columns: shown.columns, rows: shown.rows, format: format, table: relation, includesHeader: includesHeader)
    }

    /// Rows as they're shown, for copies and exports: the shown columns in their order, and the rows' values with any
    /// edits not submitted yet.
    func shownValues(rows indexes: IndexSet) -> (columns: [PGColumn], rows: [PGRow]) {
        let shown = shownColumns
        let values = indexes.compactMap { rows.indices.contains($0) ? rows[$0] : nil }.map { row in shown.map { row.value($0) } }
        return (shown.map { columns[$0].column }, values)
    }

    /// What ⌘C copies: the focused cells' values, a line each (NULL as NULL), or with whole rows selected, the rows as
    /// tab-separated values without a header (spreadsheets read them).
    func copyText() -> String? {
        guard !selectedRows.isEmpty else { return nil }
        if let focusedColumn {
            return selectedRows.map { value(row: $0, column: focusedColumn) ?? "NULL" }.joined(separator: "\n")
        }
        return text(rows: selectedRows, format: .tsv, includesHeader: false)
    }

    // MARK: Dragging

    /// What a cell (or, with `row` nil, a column's header) carries when it's dragged out.
    func drag(row: Int?, column: Int) -> PostgresColumnDrag? {
        guard columns.indices.contains(column) else { return nil }
        let gridColumn = columns[column]
        guard let row, rows.indices.contains(row) else {
            return PostgresColumnDrag(column: gridColumn.name, relation: relation, typeName: gridColumn.type.name)
        }
        let gridRow = rows[row]
        // A new row's cell left to its default has no value to bring.
        if gridRow.isNew, gridRow.defaults.contains(column) {
            return PostgresColumnDrag(column: gridColumn.name, relation: relation, typeName: gridColumn.type.name)
        }
        return PostgresColumnDrag(column: gridColumn.name, value: .some(gridRow.value(column)), relation: relation, typeName: gridColumn.type.name)
    }

    // MARK: Editing

    /// Whether a cell can be typed into: editing is on, the row isn't deleted, and its column takes edits in rows of
    /// its kind.
    func canEdit(row: Int, column: Int) -> Bool {
        guard isEditable, rows.indices.contains(row), columns.indices.contains(column), !rows[row].isDeleted else { return false }
        return rows[row].isNew ? columns[column].isEditableInNewRows : columns[column].isEditable
    }

    /// Whether a cell can be set to DEFAULT: a new row's cell that can be typed into.
    func canSetDefault(row: Int, column: Int) -> Bool {
        canEdit(row: row, column: column) && rows[row].isNew
    }

    /// Why a value can't go in a column, or nil when it may (the server has the last word): NULL in a NOT NULL
    /// column, or text that isn't a value of the column's type.
    func problem(with value: String?, column: Int) -> String? {
        guard columns.indices.contains(column) else { return nil }
        let gridColumn = columns[column]
        guard let value else {
            return gridColumn.isNullable ? nil : "“\(gridColumn.name)” can’t be NULL."
        }
        return PGValues.problem(with: value, for: gridColumn.type)
    }

    /// Puts a value in a cell (nil for NULL), waiting to be submitted. Returns why it can't (and changes nothing then).
    @discardableResult
    func setValue(_ value: String?, row: Int, column: Int) -> String? {
        guard canEdit(row: row, column: column) else { return "This cell can’t be changed." }
        if let problem = problem(with: value, column: column) {
            editProblem = problem
            return problem
        }
        editProblem = nil
        if rows[row].values.indices.contains(column), rows[row].values[column] == value, !rows[row].defaults.contains(column) { return nil }
        registerUndo("Edit Value")
        var gridRow = rows[row]
        while gridRow.values.count < columns.count { gridRow.values.append(nil) }
        gridRow.values[column] = value
        if let original = gridRow.original {
            let before = original.indices.contains(column) ? original[column] : nil
            if before == value { gridRow.edited.remove(column) } else { gridRow.edited.insert(column) }
        } else {
            gridRow.defaults.remove(column)
            gridRow.edited.insert(column)
        }
        rows[row] = gridRow
        changed(rows: [row])
        return nil
    }

    /// Leaves a new row's cell to its default.
    func setDefault(row: Int, column: Int) {
        guard canSetDefault(row: row, column: column), !rows[row].defaults.contains(column) else { return }
        registerUndo("Set DEFAULT")
        rows[row].values[column] = nil
        rows[row].defaults.insert(column)
        rows[row].edited.remove(column)
        changed(rows: [row])
    }

    /// Adds a new row after the others, every cell at its default except those in `values` (by column index), and
    /// selects it. Returns its index.
    @discardableResult
    func addRow(values: [Int: String?] = [:]) -> Int {
        registerUndo("Add Row")
        var row = PostgresGridRow(newRowWith: PGRow(repeating: nil, count: columns.count), defaults: Set(columns.indices))
        for (column, value) in values where columns.indices.contains(column) && columns[column].isEditableInNewRows {
            row.values[column] = value
            row.defaults.remove(column)
            row.edited.insert(column)
        }
        rows.append(row)
        let index = rows.count - 1
        changed(rows: nil)
        let column = focusedColumn.flatMap { columns[$0].isEditableInNewRows ? $0 : nil } ?? columns.indices.first { columns[$0].isEditableInNewRows }
        select(rows: [index], column: column)
        return index
    }

    /// Adds a copy of each row as a new row: every cell a new row can take, except a primary key's with a default of
    /// its own (it gets the next one).
    func duplicate(rows indexes: IndexSet) {
        let sources = indexes.compactMap { rows.indices.contains($0) ? rows[$0] : nil }
        guard isEditable, !sources.isEmpty else { return }
        registerUndo(sources.count == 1 ? "Duplicate Row" : "Duplicate Rows")
        var added = IndexSet()
        for source in sources {
            var values: [Int: String?] = [:]
            for (index, column) in columns.enumerated() where column.isEditableInNewRows {
                if column.isPrimaryKey, column.defaultDescription != nil { continue }
                if source.isNew, source.defaults.contains(index) { continue }
                values[index] = source.value(index)
            }
            var row = PostgresGridRow(newRowWith: PGRow(repeating: nil, count: columns.count), defaults: Set(columns.indices))
            for (column, value) in values {
                row.values[column] = value
                row.defaults.remove(column)
                row.edited.insert(column)
            }
            rows.append(row)
            added.insert(rows.count - 1)
        }
        changed(rows: nil)
        select(rows: added, column: focusedColumn)
    }

    /// Marks rows to be deleted when the changes are submitted; new rows go at once. When every row given is marked
    /// already, they're kept after all.
    func delete(rows indexes: IndexSet) {
        let valid = indexes.filteredIndexSet { rows.indices.contains($0) && (allowsDeletingRows || rows[$0].isNew) }
        guard isEditable, !valid.isEmpty else { return }
        let restoring = valid.allSatisfy { rows[$0].isDeleted }
        registerUndo(restoring ? "Keep Rows" : valid.count == 1 ? "Delete Row" : "Delete Rows")
        for index in valid where !rows[index].isNew { rows[index].isDeleted = !restoring }
        let added = valid.filteredIndexSet { rows[$0].isNew }
        if !added.isEmpty {
            rows.remove(atOffsets: added)
            selectedRows = IndexSet()
        }
        changed(rows: nil)
        _controller?.applySelection()
    }

    /// Drops every change waiting: edited cells go back, new rows go, deleted rows stay.
    func revertChanges() {
        guard hasChanges else { return }
        registerUndo("Revert Changes")
        rows = rows.compactMap { row in
            guard let original = row.original else { return nil }
            return PostgresGridRow(values: original)
        }
        selectedRows = selectedRows.filteredIndexSet { $0 < rows.count }
        editProblem = nil
        changed(rows: nil)
        _controller?.applySelection()
    }

    /// Whether anything waits to be submitted.
    var hasChanges: Bool { rows.contains(where: \.hasChanges) }

    /// How many rows have changes waiting: edited, new or deleted.
    var changedRowCount: Int { rows.reduce(0) { $0 + ($1.hasChanges ? 1 : 0) } }

    /// After a submit: each row given gets the values the server stored (nil drops it, a deleted row), and nothing
    /// waits in any of them. `values` holds the grid's columns, in order.
    func applySubmitted(_ results: [Int: PGRow?]) {
        forgetUndo()
        var kept: [PostgresGridRow] = []
        for (index, row) in rows.enumerated() {
            if let result = results[index] {
                if let values = result { kept.append(PostgresGridRow(values: values)) }
            } else if let original = row.original, !row.hasChanges {
                kept.append(PostgresGridRow(values: original))
            } else {
                kept.append(row)
            }
        }
        rows = kept
        selectedRows = selectedRows.filteredIndexSet { $0 < rows.count }
        changed(rows: nil)
        _controller?.applySelection()
    }

    /// A row the server returned (`RETURNING *`, all the table's columns) as the grid's columns, by name; a column it
    /// doesn't have keeps `current`'s value.
    func values(from result: PGResult, row: PGRow, current: PGRow) -> PGRow {
        columns.indices.map { index in
            if let position = result.columns.firstIndex(where: { $0.name == columns[index].name }), row.indices.contains(position) {
                return row[position]
            }
            return current.indices.contains(index) ? current[index] : nil
        }
    }

    /// Opens a cell's value in the value editor (a viewer when it can't be changed).
    func openValueEditor(row: Int, column: Int) {
        _controller?.openValueEditor(row: row, column: column)
    }

    /// Starts typing into a cell, as double-clicking it does.
    func beginEditing(row: Int, column: Int) {
        _controller?.beginEditing(row: row, column: column)
    }

    /// Puts the keyboard in the grid.
    func focus() {
        _controller?.focus()
    }

    // MARK: Undo

    /// The window's undo manager: each change waiting can be undone (and redone) until the rows are read again or
    /// submitted, or the grid's tab closes.
    private var undoManager: UndoManager? { hostWindow?.undoManager ?? _controller?.tableView.undoManager }

    /// Records the rows as they are, so Undo puts them back.
    private func registerUndo(_ name: String) {
        guard isEditable, let undoManager else { return }
        let saved = (rows: rows, selection: selectedRows, focus: focusedColumn)
        undoManager.registerUndo(withTarget: self) { model in
            model.restore(saved.rows, selection: saved.selection, focus: saved.focus, name: name)
        }
        undoManager.setActionName(name)
    }

    private func restore(_ saved: [PostgresGridRow], selection: IndexSet, focus: Int?, name: String) {
        guard saved.allSatisfy({ $0.values.count == columns.count || $0.values.isEmpty }) else { return }
        registerUndo(name)
        rows = saved
        selectedRows = selection.filteredIndexSet { $0 < saved.count }
        focusedColumn = focus
        editProblem = nil
        changed(rows: nil)
        _controller?.applySelection()
    }

    /// Takes the grid's changes off the undo manager: the rows were read again, or the tab is closing.
    func forgetUndo() {
        undoManager?.removeAllActions(withTarget: self)
    }

    // MARK: Sorting here

    /// Sorts the rows here by a column (a console's, which has no ORDER BY to write), as the header asks.
    func sortRows(_ request: PostgresGridSortRequest) {
        guard columns.indices.contains(request.column) else { return }
        let name = columns[request.column].name
        let current = sortIndicators.first { $0.column == name }
        let ascending = request.ascending ?? (current.map { !$0.ascending } ?? true)
        var sorts = request.adding ? sortIndicators.filter { $0.column != name } : []
        sorts.append(PostgresGridSort(column: name, ascending: ascending))
        let keys: [(index: Int, type: PGType, ascending: Bool)] = sorts.compactMap { sort in
            columnIndex(named: sort.column).map { ($0, columns[$0].type, sort.ascending) }
        }
        let ordered = rows.enumerated().sorted { left, right in
            for key in keys {
                let order = PGValues.compare(left.element.value(key.index), right.element.value(key.index), type: key.type)
                if order != .orderedSame { return key.ascending ? order == .orderedAscending : order == .orderedDescending }
            }
            return left.offset < right.offset
        }
        rows = ordered.map(\.element)
        selectedRows = IndexSet()
        sortIndicators = sorts
        changed(rows: nil)
        _controller?.applySelection()
    }

    // MARK: Telling the table

    private func changed(rows indexes: IndexSet?) {
        revision &+= 1
        if let indexes { _controller?.reloadRows(indexes) } else { _controller?.reloadRows() }
    }
}
