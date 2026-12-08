import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A grid of rows from any SQL database, for SwiftUI: the table `model` keeps (see `RelationalResultsGridModel`). The
/// same table view stays with the model, so its column widths, order, hidden columns and scroll position last while
/// the grid is off screen (another tab in front, the record view).
struct RelationalResultsGrid: NSViewRepresentable {
    let model: RelationalResultsGridModel

    func makeNSView(context: Context) -> RelationalGridHostView {
        RelationalGridHostView(content: model.controller.scrollView)
    }

    func updateNSView(_ host: RelationalGridHostView, context: Context) {
        host.attach()
    }

    static func dismantleNSView(_ host: RelationalGridHostView, coordinator: ()) {
        host.detach()
    }
}

/// Holds the grid’s scroll view for one SwiftUI view. When another view takes the scroll view, this one lets it go
/// without taking it back.
final class RelationalGridHostView: NSView {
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

/// A column of a results grid: the result’s column and its type, and, in a table tab, what the table says of it: its
/// keys, whether it can be edited, its default.
struct RelationalGridColumn: Hashable {
    /// The column as the result describes it.
    var column: RelationalColumn
    /// Its type in full (the catalog’s, with an enum’s labels), which the grid shows, sorts and checks values by.
    var type: RelationalColumnType
    /// Part of the primary key (or of the unique key that identifies rows).
    var isPrimaryKey = false
    /// Where it points, when it’s in a foreign key.
    var foreignKey: RelationalForeignKeyTarget?
    /// Whether a row read from the table can have this cell changed.
    var isEditable = false
    /// Whether a new row’s cell can be typed into: not for identity and computed columns.
    var isEditableInNewRows = false
    /// What a new row’s cell left to DEFAULT gets: the default’s expression, “generated”, “identity”.
    var defaultDescription: String?
    var isNullable = true
    var comment: String?

    /// A column typed as the result types it, unless `type` gives its full type.
    init(column: RelationalColumn, type: RelationalColumnType? = nil) {
        self.column = column
        self.type = type ?? column.type
    }

    var name: String { column.name }

    /// The type’s name to show: as the result names it, else as the full type does.
    var typeLabel: String { column.type.name.isEmpty ? type.name : column.type.name }

    /// What the header’s tooltip says: the name and type, the keys, the comment. `syntax` writes the table a foreign key
    /// points at.
    func headerHelp(using syntax: (any RelationalSyntax)?) -> String {
        var lines = [name + " — " + typeLabel]
        if isPrimaryKey { lines.append("Primary key") }
        if let foreignKey {
            let table = syntax?.qualifiedName(foreignKey.table) ?? foreignKey.table.displayName
            lines.append("References " + table + "(" + foreignKey.columns.joined(separator: ", ") + ")")
        }
        if !isNullable { lines.append("NOT NULL") }
        if let defaultDescription { lines.append("Default: " + defaultDescription) }
        if let comment, !comment.isEmpty { lines.append(comment) }
        return lines.joined(separator: "\n")
    }
}

/// A row of a results grid: its values, and while editing what’s waiting to be submitted.
struct RelationalGridRow: Hashable {
    /// The values as the server sent them; nil for a row added here.
    var original: RelationalRow?
    /// The values shown: the original ones with this row’s edits.
    var values: RelationalRow
    /// The columns (their indexes) edited and not submitted yet.
    var edited: Set<Int> = []
    /// A new row’s columns left to their defaults (left out of its INSERT).
    var defaults: Set<Int> = []
    var isDeleted = false
    /// The columns whose values were cut short when they were read (`RelationalExecuteOptions.maxValueLength`): what’s
    /// shown is only their start, so they can’t be edited, and a drag brings their column without the value.
    var truncated: Set<Int> = []

    init(values: RelationalRow, truncated: Set<Int> = []) {
        original = values
        self.values = values
        self.truncated = truncated
    }

    init(newRowWith values: RelationalRow, defaults: Set<Int>) {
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

/// A column the rows are sorted by, as the headers show it. Its column is the name the server gave, so two sorts are
/// one only when their columns' names are the same scalar by scalar: after sorting by one of two columns whose names
/// differ only in how an accent is written, sorting by the other alone is a change, and its header shows the arrow.
struct RelationalGridSort: Hashable {
    /// The column’s name.
    var column: String
    var ascending: Bool

    static func == (lhs: RelationalGridSort, rhs: RelationalGridSort) -> Bool {
        lhs.ascending == rhs.ascending && ScalarName.same(lhs.column, rhs.column)
    }

    func hash(into hasher: inout Hasher) {
        ScalarName.hash(column, into: &hasher)
        hasher.combine(ascending)
    }
}

/// A header clicked to sort: by which column (an index into the grid’s columns), which way (nil: the other way from
/// how it’s sorted now, ascending at first), and whether it’s added to the sort (⇧-click) rather than replacing it.
struct RelationalGridSortRequest: Hashable {
    var column: Int
    var ascending: Bool?
    var adding: Bool
}

/// The formats rows are copied in.
enum RelationalCopyFormat: String, Hashable, CaseIterable {
    case csv, tsv, json, sqlInsert, markdown, html

    /// How the Copy As menu names it.
    var title: String {
        switch self {
        case .csv: "CSV"
        case .tsv: "Tab-Separated Values"
        case .json: "JSON"
        case .sqlInsert: "SQL INSERT"
        case .markdown: "Markdown Table"
        case .html: "HTML Table"
        }
    }
}

/// Rows to write as text: what a grid’s `rowsWriter` gets.
struct RelationalRowsTextRequest {
    var columns: [RelationalColumn]
    var rows: [RelationalRow]
    var format: RelationalCopyFormat
    /// The table the rows come from, for INSERTs; nil when it isn’t known.
    var table: RelationalObjectRef?
    /// For CSV, TSV and HTML.
    var includesHeader: Bool
}

// MARK: - The model

/// What a results grid shows and how: its columns and rows, which rows and cell are selected, and, while editing,
/// the changes waiting in the rows to be submitted. A SQL console shows a statement’s rows with one, read-only; a
/// table tab shows a page of its table and edits it. It works for any SQL kind: values are shown, sorted and checked
/// by `values`, and SQL is written by `dialect`.
///
/// Read-only use takes four lines:
///
///     let grid = RelationalResultsGridModel()
///     grid.values = session.dialect.values      // how the kind’s values read
///     grid.dialect = session.dialect            // copied INSERTs, quoted names
///     grid.show(result.columns, rows: result.rows)
///     RelationalResultsGrid(model: grid)        // in a SwiftUI view
///
/// Cells show `values.display` (NULL as a dimmed NULL), numbers on the right; the full value is on hover and in the
/// value viewer (double-click, or ⌥↩). Rows or a single cell can be selected and moved through with the arrow keys;
/// ⌘C copies, and the context menu copies as CSV, TSV, JSON, SQL INSERTs, Markdown or HTML. Headers show the type and
/// keys on hover; columns can be resized, moved and hidden. Clicking a header sorts the rows here unless `onSort` is
/// set. A cell or header dragged out carries its column (and value) for the query builder (`RelationalColumnDrag`).
@Observable
final class RelationalResultsGridModel {
    private(set) var columns: [RelationalGridColumn] = []
    private(set) var rows: [RelationalGridRow] = []
    /// What the first row’s number is after: the page’s offset.
    var rowNumberOffset = 0 {
        didSet { if oldValue != rowNumberOffset { _controller?.reloadRows() } }
    }
    /// The table the rows come from: copied INSERTs name it, and drags carry it.
    var table: RelationalObjectRef?
    /// Editing: cells can be typed into, rows added and deleted, and the changes wait in the rows until the owner
    /// submits them. Off for a console’s results.
    var isEditable = false {
        didSet { if oldValue != isEditable { _controller?.reloadRows() } }
    }
    /// While editing, whether rows read from the table can be deleted (not without a row identity: only new rows go).
    var allowsDeletingRows = true
    /// The sort the headers show: the owner’s ORDER BY, or the rows sorted here.
    var sortIndicators: [RelationalGridSort] = [] {
        didSet { if oldValue != sortIndicators { _controller?.updateSortIndicators() } }
    }
    /// The selected rows (indexes into `rows`), and the column of the cell in focus; nil when whole rows are selected.
    private(set) var selectedRows = IndexSet()
    private(set) var focusedColumn: Int?
    /// Why the last value typed into a cell was refused (it isn’t of the column’s type, say), for the owner to show.
    var editProblem: String?
    /// Bumped whenever the rows or their changes change, and when the columns do (`columnsRevision` too).
    private(set) var revision = 0
    private(set) var columnsRevision = 0

    /// How the kind’s values are shown, sorted and checked.
    @ObservationIgnored var values: any RelationalValueSemantics = RelationalPlainValues() {
        didSet { _controller?.reloadRows() }
    }
    /// The kind’s SQL: copied INSERTs, names in drags and in the headers’ tooltips. Nil writes plain SQL.
    @ObservationIgnored var dialect: (any RelationalSyntax & RelationalQueryWriting)?
    /// Writes rows as text in place of the shared writers, for a kind whose copies must read exactly as its own exports
    /// do. Nil writes CSV, TSV, JSON, Markdown and HTML with `RelationalRowsText`, and INSERTs with `dialect`.
    @ObservationIgnored var rowsWriter: ((RelationalRowsTextRequest) -> String)?
    /// ⌘C puts the column names before whole rows (a console, when its kind's Settings say so).
    @ObservationIgnored var copiesHeaders = false
    /// What a nil cell shows and what ⌘C copies for it: NULL in the SQL kinds; a kind whose rows can lack a column
    /// altogether (DynamoDB’s items) shows those cells empty. Set before the rows are shown.
    @ObservationIgnored var missingText = "NULL"
    /// The tooltip of a nil cell; nil shows `missingText`.
    @ObservationIgnored var missingHelp: String?
    /// What Copy As calls the INSERTs rows are copied as: SQL INSERT, unless the kind’s INSERTs are in a language of
    /// their own (DynamoDB’s PartiQL).
    @ObservationIgnored var insertsTitle = RelationalCopyFormat.sqlInsert.title

    /// The window, for the value editor’s sheet.
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// A header clicked: the owner sorts (a table tab writes its ORDER BY). Without it, the grid sorts its rows.
    @ObservationIgnored var onSort: ((RelationalGridSortRequest) -> Void)?
    /// A cell or a header began to be dragged out (the table tab opens its query builder to take it).
    @ObservationIgnored var onDragStarted: (() -> Void)?
    /// A row’s number double-clicked (the table tab shows the row in its record view).
    @ObservationIgnored var onOpenRow: ((Int) -> Void)?
    /// The owner’s items for a cell’s context menu, after the grid’s own (the selection is already the clicked one).
    @ObservationIgnored var cellMenuItems: (() -> [NSMenuItem])?
    /// The owner’s items for a header’s context menu, for a column (its index).
    @ObservationIgnored var headerMenuItems: ((Int) -> [NSMenuItem])?

    @ObservationIgnored private var _controller: RelationalResultsGridController?

    init() {}

    /// The table view and its scroll view, made the first time they’re needed.
    var controller: RelationalResultsGridController {
        if let _controller { return _controller }
        let made = RelationalResultsGridController(model: self)
        _controller = made
        return made
    }

    // MARK: Showing rows

    /// Shows a result’s rows, each column typed as the result types it; `truncatedCells` (a result’s) are the values cut
    /// short when they were read.
    func show(_ columns: [RelationalColumn], rows: [RelationalRow], rowNumberOffset: Int = 0, truncatedCells: Set<RelationalCellIndex> = []) {
        show(columns: columns.map { RelationalGridColumn(column: $0) }, rows: rows, rowNumberOffset: rowNumberOffset, truncatedCells: truncatedCells)
    }

    /// Shows rows with columns described in full (a table tab’s: keys, editing, defaults). Any changes waiting in the
    /// rows shown before are dropped; the column layout (widths, order, hidden columns) stays while the columns do.
    /// `truncatedCells` are the values cut short when they were read: they show as cut, and can’t be edited.
    func show(columns: [RelationalGridColumn], rows: [RelationalRow], rowNumberOffset: Int = 0, truncatedCells: Set<RelationalCellIndex> = []) {
        let columnsChanged = columns != self.columns
        forgetUndo()
        self.columns = columns
        var truncated: [Int: Set<Int>] = [:]
        for cell in truncatedCells { truncated[cell.row, default: []].insert(cell.column) }
        self.rows = rows.enumerated().map { RelationalGridRow(values: $0.element, truncated: truncated[$0.offset] ?? []) }
        self.rowNumberOffset = rowNumberOffset
        editProblem = nil
        if columnsChanged {
            columnsRevision &+= 1
            sortIndicators = sortIndicators.filter { sort in columns.contains { ScalarName.same($0.name, sort.column) } }
        }
        let keptRows = selectedRows.filteredIndexSet { $0 < rows.count }
        selectedRows = keptRows
        if let focusedColumn, !columns.indices.contains(focusedColumn) { self.focusedColumn = nil }
        revision &+= 1
        _controller?.reload(columnsChanged: columnsChanged)
    }

    /// Empties the grid (a statement that returned no rows, a failed query).
    func clear() {
        show(columns: [RelationalGridColumn](), rows: [])
    }

    /// A value, nil for NULL (and for a cell that isn’t there).
    func value(row: Int, column: Int) -> String? {
        rows.indices.contains(row) ? rows[row].value(column) : nil
    }

    /// Whether a cell’s value was cut short when it was read.
    func isTruncated(row: Int, column: Int) -> Bool {
        rows.indices.contains(row) && rows[row].truncated.contains(column)
    }

    /// The index of a column by its name as the server gave it, scalar by scalar, so of two whose names differ only in
    /// how an accent is written each is found by its own; the first one when names repeat.
    func columnIndex(named name: String) -> Int? {
        columns.firstIndex { ScalarName.same($0.name, name) }
    }

    // MARK: Selection

    /// Selects rows, and a cell in them when `column` is given, and scrolls to the first.
    func select(rows indexes: IndexSet, column: Int? = nil) {
        let valid = indexes.filteredIndexSet { $0 < rows.count }
        selectedRows = valid
        focusedColumn = column.flatMap { columns.indices.contains($0) ? $0 : nil }
        _controller?.applySelection()
    }

    /// The table view’s selection, as the user changes it.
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

    /// The columns as they’re shown: in the grid’s order, without the hidden ones.
    var shownColumns: [Int] {
        _controller?.shownColumns ?? Array(columns.indices)
    }

    /// Rows as text in a format (the shown columns, in their order), NULLs as the format writes them.
    func text(rows indexes: IndexSet, format: RelationalCopyFormat, includesHeader: Bool = true) -> String {
        let shown = shownValues(rows: indexes)
        if let rowsWriter {
            return rowsWriter(RelationalRowsTextRequest(columns: shown.columns, rows: shown.rows, format: format, table: table, includesHeader: includesHeader))
        }
        guard let shared = RelationalRowsText.Format(rawValue: format.rawValue) else {
            let target = table ?? RelationalObjectRef(database: "", schema: "", name: "my_table")
            if let dialect {
                return dialect.insertStatements(into: target, columns: shown.columns, rows: shown.rows, rowsPerStatement: 1).joined(separator: "\n")
            }
            return RelationalPlainValues.insertStatements(into: target, columns: shown.columns, rows: shown.rows).joined(separator: "\n")
        }
        return RelationalRowsText.text(columns: shown.columns, rows: shown.rows, format: shared, includesHeader: includesHeader)
    }

    /// Rows as they’re shown, for copies and exports: the shown columns in their order, and the rows’ values with any
    /// edits not submitted yet.
    func shownValues(rows indexes: IndexSet) -> (columns: [RelationalColumn], rows: [RelationalRow]) {
        let shown = shownColumns
        let values = indexes.compactMap { rows.indices.contains($0) ? rows[$0] : nil }.map { row in shown.map { row.value($0) } }
        return (shown.map { columns[$0].column }, values)
    }

    /// What ⌘C copies: the focused cells’ values, a line each (NULL as `missingText`), or with whole rows selected, the rows as
    /// tab-separated values (spreadsheets read them), without a header unless `copiesHeaders`.
    func copyText() -> String? {
        guard !selectedRows.isEmpty else { return nil }
        if let focusedColumn {
            return selectedRows.map { value(row: $0, column: focusedColumn) ?? missingText }.joined(separator: "\n")
        }
        return text(rows: selectedRows, format: .tsv, includesHeader: copiesHeaders)
    }

    // MARK: Dragging

    /// What a cell (or, with `row` nil, a column’s header) carries when it’s dragged out.
    func drag(row: Int?, column: Int) -> RelationalColumnDrag? {
        guard columns.indices.contains(column) else { return nil }
        let gridColumn = columns[column]
        guard let row, rows.indices.contains(row) else {
            return RelationalColumnDrag(column: gridColumn.name, table: table, typeName: gridColumn.type.name)
        }
        let gridRow = rows[row]
        // A new row’s cell left to its default has no value to bring, nor has a value cut short.
        if gridRow.isNew && gridRow.defaults.contains(column) || gridRow.truncated.contains(column) {
            return RelationalColumnDrag(column: gridColumn.name, table: table, typeName: gridColumn.type.name)
        }
        return RelationalColumnDrag(column: gridColumn.name, value: .some(gridRow.value(column)), table: table, typeName: gridColumn.type.name)
    }

    // MARK: Editing

    /// Whether a cell can be typed into: editing is on, the row isn’t deleted, its value wasn’t cut short, and its column
    /// takes edits in rows of its kind.
    func canEdit(row: Int, column: Int) -> Bool {
        guard isEditable, rows.indices.contains(row), columns.indices.contains(column), !rows[row].isDeleted, !rows[row].truncated.contains(column)
        else { return false }
        return rows[row].isNew ? columns[column].isEditableInNewRows : columns[column].isEditable
    }

    /// Whether a cell can be set to DEFAULT: a new row’s cell that can be typed into.
    func canSetDefault(row: Int, column: Int) -> Bool {
        canEdit(row: row, column: column) && rows[row].isNew
    }

    /// Why a value can’t go in a column, or nil when it may (the server has the last word): NULL in a NOT NULL
    /// column, or text that isn’t a value of the column’s type.
    func problem(with value: String?, column: Int) -> String? {
        guard columns.indices.contains(column) else { return nil }
        let gridColumn = columns[column]
        guard let value else {
            return gridColumn.isNullable ? nil : "“\(gridColumn.name)” can’t be NULL."
        }
        return values.problem(with: value, for: gridColumn.type)
    }

    /// Puts a value in a cell (nil for NULL), waiting to be submitted. Returns why it can’t (and changes nothing then).
    @discardableResult
    func setValue(_ value: String?, row: Int, column: Int) -> String? {
        guard canEdit(row: row, column: column) else { return "This cell can’t be changed." }
        if let problem = problem(with: value, column: column) {
            editProblem = problem
            return problem
        }
        editProblem = nil
        if rows[row].values.indices.contains(column), Self.isSameValue(rows[row].values[column], value), !rows[row].defaults.contains(column) { return nil }
        registerUndo("Edit Value")
        var gridRow = rows[row]
        while gridRow.values.count < columns.count { gridRow.values.append(nil) }
        gridRow.values[column] = value
        if let original = gridRow.original {
            let before = original.indices.contains(column) ? original[column] : nil
            if Self.isSameValue(before, value) { gridRow.edited.remove(column) } else { gridRow.edited.insert(column) }
        } else {
            gridRow.defaults.remove(column)
            gridRow.edited.insert(column)
        }
        rows[row] = gridRow
        changed(rows: [row])
        return nil
    }

    /// Whether two values (nil for NULL) are one, scalar by scalar. `String` takes text that differs only in how an
    /// accent is written (`é`, and `e` followed by U+0301) for the same, but every server stores what’s written, so a
    /// value edited only that way is a change that’s kept and sent.
    static func isSameValue(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case let (lhs?, rhs?): ScalarName.same(lhs, rhs)
        default: false
        }
    }

    /// Leaves a new row’s cell to its default.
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
        var row = RelationalGridRow(newRowWith: RelationalRow(repeating: nil, count: columns.count), defaults: Set(columns.indices))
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

    /// Adds a copy of each row as a new row: every cell a new row can take, except a primary key’s with a default of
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
            var row = RelationalGridRow(newRowWith: RelationalRow(repeating: nil, count: columns.count), defaults: Set(columns.indices))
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
    /// already, they’re kept after all.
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
            return RelationalGridRow(values: original, truncated: row.truncated)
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

    /// After a submit: each row given gets the values the server stored (nil drops it, a deleted row), whole, and
    /// nothing waits in any of them. `values` holds the grid’s columns, in order.
    func applySubmitted(_ results: [Int: RelationalRow?]) {
        forgetUndo()
        var kept: [RelationalGridRow] = []
        for (index, row) in rows.enumerated() {
            if let result = results[index] {
                if let values = result { kept.append(RelationalGridRow(values: values)) }
            } else if let original = row.original, !row.hasChanges {
                kept.append(RelationalGridRow(values: original, truncated: row.truncated))
            } else {
                kept.append(row)
            }
        }
        rows = kept
        selectedRows = selectedRows.filteredIndexSet { $0 < rows.count }
        changed(rows: nil)
        _controller?.applySelection()
    }

    /// A row the server returned (all the table’s columns, named `names`) as the grid’s columns, by name scalar by
    /// scalar, so of two columns whose names differ only in how an accent is written each gets its own value; a column
    /// it doesn’t have keeps `current`’s value.
    func values(fromColumnsNamed names: [String], row: RelationalRow, current: RelationalRow) -> RelationalRow {
        columns.indices.map { index in
            if let position = names.firstIndex(where: { ScalarName.same($0, columns[index].name) }), row.indices.contains(position) {
                return row[position]
            }
            return current.indices.contains(index) ? current[index] : nil
        }
    }

    /// Opens a cell’s value in the value editor (a viewer when it can’t be changed).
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

    /// The window’s undo manager: each change waiting can be undone (and redone) until the rows are read again or
    /// submitted, or the grid’s tab closes.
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

    private func restore(_ saved: [RelationalGridRow], selection: IndexSet, focus: Int?, name: String) {
        guard saved.allSatisfy({ $0.values.count == columns.count || $0.values.isEmpty }) else { return }
        registerUndo(name)
        rows = saved
        selectedRows = selection.filteredIndexSet { $0 < saved.count }
        focusedColumn = focus
        editProblem = nil
        changed(rows: nil)
        _controller?.applySelection()
    }

    /// Takes the grid’s changes off the undo manager: the rows were read again, or the tab is closing.
    func forgetUndo() {
        undoManager?.removeAllActions(withTarget: self)
    }

    // MARK: Sorting here

    /// Sorts the rows here by a column (a console’s, which has no ORDER BY to write), as the header asks.
    func sortRows(_ request: RelationalGridSortRequest) {
        guard columns.indices.contains(request.column) else { return }
        let name = columns[request.column].name
        let current = sortIndicators.first { ScalarName.same($0.column, name) }
        let ascending = request.ascending ?? (current.map { !$0.ascending } ?? true)
        var sorts = request.adding ? sortIndicators.filter { !ScalarName.same($0.column, name) } : []
        sorts.append(RelationalGridSort(column: name, ascending: ascending))
        let keys: [(index: Int, type: RelationalColumnType, ascending: Bool)] = sorts.compactMap { sort in
            columnIndex(named: sort.column).map { ($0, columns[$0].type, sort.ascending) }
        }
        let semantics = values
        let ordered = rows.enumerated().sorted { left, right in
            for key in keys {
                let order = semantics.compare(left.element.value(key.index), right.element.value(key.index), type: key.type)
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
