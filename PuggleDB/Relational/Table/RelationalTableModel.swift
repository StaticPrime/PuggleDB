import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A table’s or a view’s rows in a tab of a SQL window, a page at a time (Table area): filtered and sorted by the filter
/// bar’s WHERE and ORDER BY, or by the visual query builder, which follows the bar both ways; and edited in place, the
/// changes waiting in the grid until Submit Changes sends them together, in one transaction. The window opens it
/// (`RelationalWorkspaceModel.openTable`) and sends it the commands tables answer (`RelationalWindowController+Table`).
///
/// It works for any SQL kind: the connection’s dialect writes every statement it sends (pages, counts, the builder’s
/// clauses, row changes) and reads the catalog, so MySQL and SQLite tables can use it as SQL Server’s do.
@Observable
final class RelationalTableModel: RelationalDatabaseTabModel {
    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow? {
        didSet { grid.hostWindow = hostWindow }
    }
    /// The table or view.
    let object: RelationalObjectRef

    /// Values longer than this many characters (bytes, for binary) are cut when a page is read, so one huge value can’t
    /// stall the grid; a cut value shows as cut, and can’t be edited or used to find its row.
    nonisolated static let maxValueLength = 1_000_000

    // MARK: The table

    /// The table’s columns, keys and the rest, once they’re read.
    private(set) var details: RelationalTableDetails?
    private(set) var detailsError: String?
    /// Whether the dialect can find a changed row of a table without a key by every value it had (SQL Server can).
    private(set) var findsRowsByValue = false
    /// What the kind’s catalog says limits changing the rows, beyond the details (`RelationalTableDetailsReading`).
    private(set) var editingFacts = RelationalTableEditingFacts()

    // MARK: The filter bar

    /// The filter bar’s WHERE, without the word.
    var whereClause: String
    /// The filter bar’s ORDER BY, without the words.
    var orderBy = ""

    /// What keeps the WHERE from being sent, and where it is in its text; nil when it may be sent.
    var whereProblem: RelationalTableFilterProblem? { problem(in: whereClause) }
    /// What keeps the ORDER BY from being sent.
    var orderByProblem: RelationalTableFilterProblem? { problem(in: orderBy) }

    // MARK: The query builder

    private(set) var builder = RelationalQueryBuilder()
    var showsBuilder = false
    /// Why the builder couldn’t follow the filter bar just now, or nil.
    private(set) var builderNote: String?
    /// The condition whose value field takes the keyboard when it appears: one just dropped in.
    var focusConditionID: UUID?
    @ObservationIgnored private var isWritingBar = false
    @ObservationIgnored private var rereadTask: Task<Void, Never>?

    // MARK: The rows

    let grid = RelationalResultsGridModel()
    private(set) var pagination: Pagination
    /// The query the rows come from: the last one run.
    private(set) var ranQuery: RelationalTableQuery?
    private(set) var isRunning = false
    private(set) var runError: String?
    /// How long the last page took.
    private(set) var elapsed: Duration?
    /// The rows on the page that came from the server (new rows aside).
    private(set) var pageRowCount = 0
    /// How many rows the query has: exactly, once counted (or when a page shows the last of them), and the server’s
    /// estimate of the table’s rows otherwise (without a WHERE).
    private(set) var exactTotal: Int?
    private(set) var estimatedTotal: Int?
    private(set) var isCounting = false
    private(set) var isSubmitting = false
    /// A short message about the last change (a submit’s result, a failure), shown above the rows.
    var notice: RelationalTableNotice?
    /// The rows as a grid, or one row at a time with its fields listed down.
    var view: RelationalTableViewMode = .grid

    /// Whether the tab was opened filtered (a foreign key’s row, the rows pointing at one): it then isn’t the table’s
    /// own tab, which opening the table brings forward.
    @ObservationIgnored private let openedFiltered: Bool
    /// The dialect last seen, for when the connection is lost (its tabs stay).
    @ObservationIgnored private var knownDialect: (any RelationalDialect)?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var countTask: Task<Void, Never>?
    @ObservationIgnored private var detailsTask: Task<Void, Never>?

    init(connection: RelationalOpenConnection, object: RelationalObjectRef, whereClause: String = "") {
        self.connection = connection
        self.object = object
        self.whereClause = whereClause
        openedFiltered = !whereClause.isEmpty
        let settings = connection.workspace?.app?.settings
        let size = settings?.pageSize ?? Pagination.defaultPageSize
        pagination = Pagination(pageSize: Pagination.pageSizes.contains(size) ? size : Pagination.defaultPageSize)
        showsBuilder = settings?.opensQueryBuilder ?? false
        knownDialect = connection.dialect
        if !whereClause.isEmpty, let dialect = knownDialect {
            builder = RelationalTableBuilderReader.reading(builder, whereClause: whereClause, orderBy: "", using: dialect)
        }
        grid.table = object
        if let dialect = knownDialect { use(dialect) }
        grid.onSort = { [weak self] request in self?.sort(request) }
        grid.onDragStarted = { [weak self] in
            guard let self, !showsBuilder else { return }
            if builder.isEmpty { readBarIntoBuilder() }
            showsBuilder = true
        }
        grid.onOpenRow = { [weak self] row in
            self?.grid.select(rows: [row], column: self?.grid.focusedColumn)
            self?.view = .record
        }
        grid.cellMenuItems = { [weak self] in self?.cellMenuItems() ?? [] }
        grid.headerMenuItems = { [weak self] column in self?.headerMenuItems(column) ?? [] }
    }

    /// What a table tab shows, so opening the same object again brings it forward.
    static func identity(for object: RelationalObjectRef) -> String {
        RelationalTabIdentity.make("table", object.database, object.schema, object.name)
    }

    var session: (any RelationalSession)? { connection.session }

    /// The kind’s SQL and values: the connection’s, or the last one seen while it’s lost.
    var dialect: (any RelationalDialect)? {
        if let current = connection.dialect {
            knownDialect = current
            return current
        }
        return knownDialect
    }

    /// The grid shows and checks values as the dialect’s kind does, and writes its SQL (copied INSERTs, drags).
    private func use(_ dialect: any RelationalDialect) {
        grid.values = dialect.values
        grid.dialect = dialect
    }

    /// What the rows are filtered and sorted by now: the filter bar’s text, and the builder’s columns.
    var currentQuery: RelationalTableQuery {
        RelationalTableQuery(object: object, whereClause: whereClause, orderBy: orderBy, columns: dialect?.selectList(builder.columns) ?? [])
    }

    /// The columns’ types by name, for the builder’s SQL: two columns whose names differ only in how an accent is written
    /// keep a type each.
    var columnTypes: RelationalColumnTypes {
        RelationalColumnTypes((details?.columns ?? []).map { ($0.name, $0.type) })
    }

    /// Whether the table’s rows are read with every digit of their numbers asked for: its server rounds some unless it
    /// is (MySQL’s FLOAT).
    private var asksForExactNumbers: Bool {
        dialect?.asksForExactNumbers(details?.columns.map(\.type)) ?? false
    }

    /// The time limit for reading a page, from Settings (none when it’s 0).
    private var queryTimeout: Duration? {
        let seconds = connection.workspace?.app?.settings.queryTimeoutSeconds ?? 60
        return seconds > 0 ? .seconds(seconds) : nil
    }

    // MARK: Opening

    /// Reads the table’s structure, then its first page. The tab starts it the first time it shows (`startIfNeeded`);
    /// Try Again starts it again.
    func start() {
        detailsTask?.cancel()
        guard let session, let dialect else {
            runError = "“\(connection.name)” isn’t connected."
            return
        }
        use(dialect)
        isRunning = true
        runError = nil
        let object = object
        let catalog = dialect.catalog
        detailsTask = Task { [weak self] in
            do {
                let read = if let rich = catalog as? any RelationalTableDetailsReading {
                    try await rich.editingDetails(of: object, session: session)
                } else {
                    (details: try await catalog.details(of: object, session: session), facts: RelationalTableEditingFacts())
                }
                let details = read.details
                guard let self, !Task.isCancelled else { return }
                self.details = details
                editingFacts = read.facts
                detailsError = nil
                findsRowsByValue = Self.findsRowsByValue(in: details, using: dialect)
                isRunning = false
                run()
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                isRunning = false
                _ = connection.noteFailure(error)
                detailsError = OpenConnection.message(error)
                runError = detailsError
            }
        }
    }

    /// Starts the tab the first time it shows; later appearances keep what it shows.
    func startIfNeeded() {
        guard details == nil, detailsTask == nil, !isRunning else { return }
        start()
    }

    /// Whether the dialect writes changes for a table without a key, finding each row by the values it had: it’s asked
    /// to write the delete of a row holding every column.
    private static func findsRowsByValue(in details: RelationalTableDetails, using dialect: any RelationalDialect) -> Bool {
        guard details.rowIdentity.isEmpty, !details.columns.isEmpty else { return false }
        let key = RelationalRowChanges.RowKey(values: Dictionary(details.columns.map { (ScalarName($0.name), Optional("0")) }, uniquingKeysWith: { first, _ in first }))
        return (try? dialect.rowChangeStatements(RelationalRowChanges(deletes: [key]), table: details, literals: true)).map { !$0.isEmpty } ?? false
    }

    // MARK: What can be changed

    /// What can be changed here, and why not more.
    var editing: RelationalTableEditing {
        if connection.isReadOnly {
            return .none("“\(connection.name)” is a read-only connection, so rows can’t be changed from here.")
        }
        guard let details else { return .none("The table’s structure hasn’t been read yet.") }
        let name = object.name
        switch details.object.kind {
        case .view:
            if connection.kind.windowKind == .sqlite { return sqliteViewEditing(details) }
            return .none("Views show other tables’ rows, so they’re read-only here: change the tables they read instead.")
        case .materializedView:
            return .none("A materialized view keeps its query’s rows, so they can’t be changed: refresh the view instead.")
        case .sequence:
            return .none("A sequence has no rows to change.")
        case .synonym:
            return .none("“\(name)” is a synonym, another name for an object: open that object to change its rows.")
        case .externalTable:
            return .none("“\(name)” is an external table, whose rows are kept outside the database, so they can’t be changed from here.")
        case .table, .partitionedTable, .foreignTable:
            break
        }
        if details.object.traits.contains(.historyTable) {
            return .none("“\(name)” is a temporal table’s history: the server writes its rows, so they can’t be changed.")
        }
        if details.object.traits.contains(.shadow) {
            return .none("“\(name)” is a shadow table, where a virtual table keeps its data: it changes only through its virtual table.")
        }
        if details.object.traits.contains(.virtual) {
            return .none("“\(name)” is a virtual table, whose module keeps its rows, so they’re read-only here: change them with SQL in a console.")
        }
        if connection.kind.windowKind == .sqlite, details.object.traits.contains(.system) {
            return .none("“\(name)” is one of SQLite’s own tables, which SQLite writes itself, so its rows are read-only here.")
        }
        if let reason = editingFacts.insertOnlyReason { return .insertOnly(reason) }
        if connection.kind.windowKind == .snowflake, let editing = Self.snowflakeEditing(details) { return editing }
        if connection.kind.windowKind == .redshift, let editing = Self.redshiftEditing(details) { return editing }
        guard details.rowIdentity.isEmpty else { return .full }
        guard findsRowsByValue else {
            return .insertOnly("“\(name)” has no primary key, or unique key of columns that can’t be NULL, to find its rows by, so rows can be added to it here "
                + "but not changed or deleted.")
        }
        if let shown = ranQuery?.columns, !shown.isEmpty {
            return .insertOnly("“\(name)” has no key, so a changed row is found by all its values, and the page shows only some of its columns: rows can be "
                + "added, but not changed or deleted. Show every column to change them.")
        }
        return .optimistic("“\(name)” has no primary key or unique key, so a changed row is found by every value it had when it was read: if someone "
            + "changed it since, nothing is saved.")
    }

    // MARK: Running

    /// Runs the filter bar’s WHERE and ORDER BY from the first page. Text with a problem is never sent.
    func run() {
        whenChangesSettled { [weak self] in
            guard let self else { return }
            guard details != nil else { return start() }
            guard whereProblem == nil, orderByProblem == nil else {
                notice = RelationalTableNotice(text: "Nothing was sent: the filter bar has a mistake (it’s underlined). Fix it, then run again.", isError: true)
                return
            }
            pagination.pageIndex = 0
            exactTotal = nil
            estimatedTotal = nil
            load(newQuery: true)
        }
    }

    /// Reads the page again, where it is (Refresh, ⌘R).
    func refresh() {
        whenChangesSettled { [weak self] in
            guard let self else { return }
            guard details != nil else { return start() }
            guard ranQuery != nil else { return run() }
            exactTotal = nil
            load(newQuery: true, query: ranQuery)
        }
    }

    func goToPage(_ index: Int) {
        guard ranQuery != nil, index >= 0 else { return }
        whenChangesSettled { [weak self] in
            guard let self else { return }
            pagination.pageIndex = index
            load(newQuery: false, query: ranQuery)
        }
    }

    var canGoToPrevious: Bool { !isRunning && ranQuery != nil && pagination.pageIndex > 0 }

    var canGoToNext: Bool {
        guard !isRunning, ranQuery != nil, runError == nil else { return false }
        if let exactTotal { return pagination.offset + pageRowCount < exactTotal }
        return pageRowCount >= pagination.pageSize
    }

    /// Last Page counts the rows first, when they haven’t been.
    var canGoToLast: Bool { canGoToNext }

    func firstPage() { if canGoToPrevious { goToPage(0) } }
    func previousPage() { if canGoToPrevious { goToPage(pagination.pageIndex - 1) } }
    func nextPage() { if canGoToNext { goToPage(pagination.pageIndex + 1) } }

    func lastPage() {
        guard canGoToLast else { return }
        if let exactTotal {
            goToPage(Pagination.pageCount(total: exactTotal, pageSize: pagination.pageSize) - 1)
        } else {
            countRows { [weak self] in
                guard let self, let total = exactTotal else { return }
                goToPage(Pagination.pageCount(total: total, pageSize: pagination.pageSize) - 1)
            }
        }
    }

    /// Shows pages of `size` rows, on the page that holds the first row shown now.
    func setPageSize(_ size: Int) {
        guard size != pagination.pageSize, size > 0 else { return }
        whenChangesSettled { [weak self] in
            guard let self else { return }
            pagination = pagination.resized(to: size)
            if ranQuery != nil { load(newQuery: false, query: ranQuery) }
        }
    }

    /// Stops the page or the count that’s being read.
    func stop() {
        runTask?.cancel()
        runTask = nil
        countTask?.cancel()
        countTask = nil
        isRunning = false
        isCounting = false
    }

    private func load(newQuery: Bool, query: RelationalTableQuery? = nil) {
        guard let session, let dialect else {
            runError = "“\(connection.name)” isn’t connected."
            return
        }
        use(dialect)
        let query = query ?? currentQuery
        let sql = dialect.pageSQL(query, offset: pagination.offset, limit: pagination.pageSize, identity: details?.rowIdentity ?? [])
        let database = object.database
        let timeout = queryTimeout
        let exactNumbers = asksForExactNumbers
        runTask?.cancel()
        isRunning = true
        runError = nil
        notice = nil
        runTask = Task { [weak self] in
            let clock = ContinuousClock()
            let started = clock.now
            do {
                var options = RelationalExecuteOptions(timeout: timeout, maxValueLength: Self.maxValueLength, exactNumbers: exactNumbers)
                var page = try await session.execute(sql, parameters: [], in: database, options: options).last(where: \.hasResultSet) ?? RelationalResult()
                // A column that came to hold rounded numbers after the table's structure was read: the page is read again.
                if !exactNumbers, dialect.asksForExactNumbers(page.columns.map(\.type)) {
                    options.exactNumbers = true
                    page = try await session.execute(sql, parameters: [], in: database, options: options).last(where: \.hasResultSet) ?? RelationalResult()
                }
                let elapsed = clock.now - started
                guard let self, !Task.isCancelled else { return }
                showPage(page, query: query, elapsed: elapsed)
                if newQuery { estimate(query) }
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                isRunning = false
                ranQuery = query
                pageRowCount = 0
                grid.clear()
                _ = connection.noteFailure(error)
                runError = (error as? any RelationalServerError)?.isTimeout == true
                    ? "Reading the page took longer than the query time limit in Settings, so it was stopped. Narrow it with a WHERE, or try a smaller page."
                    : OpenConnection.message(error)
            }
        }
    }

    private func showPage(_ result: RelationalResult, query: RelationalTableQuery, elapsed: Duration) {
        ranQuery = query
        isRunning = false
        self.elapsed = elapsed
        pageRowCount = result.rows.count
        let editing = editing
        grid.isEditable = editing.allowsChanges
        grid.allowsDeletingRows = editing.changesExistingRows
        grid.show(columns: gridColumns(for: result.columns), rows: result.rows, rowNumberOffset: pagination.offset, truncatedCells: result.truncatedCells)
        grid.sortIndicators = sorts(in: query.orderBy).filter { !$0.isExpression }.map { RelationalGridSort(column: $0.column, ascending: $0.ascending) }
        // A page that isn’t full is the last one: the count is known.
        if result.rows.count < pagination.pageSize, result.rows.count > 0 || pagination.pageIndex == 0 {
            exactTotal = pagination.offset + result.rows.count
        }
    }

    /// The grid’s columns: the page’s columns with what the table says of each (keys, defaults, what can be edited).
    /// Identity, computed, row version and GENERATED ALWAYS columns are the server’s to write. Names are matched scalar
    /// by scalar: of two columns whose names differ only in how an accent is written, each has what the table says of it.
    private func gridColumns(for columns: [RelationalColumn]) -> [RelationalGridColumn] {
        let editing = editing
        let identity = Set((details?.rowIdentity ?? []).map(ScalarName.init))
        let infos = Dictionary((details?.columns ?? []).map { (ScalarName($0.name), $0) }, uniquingKeysWith: { first, _ in first })
        let foreignKeys = (details?.constraints ?? []).filter { $0.kind == .foreignKey }
        return columns.map { column in
            guard let info = infos[ScalarName(column.name)] else {
                // A row identifier the table's columns don't list (SQLite's rowid) finds rows, and is never written.
                var gridColumn = RelationalGridColumn(column: column)
                gridColumn.isPrimaryKey = identity.contains(ScalarName(column.name))
                return gridColumn
            }
            // The catalog’s type, with the result’s own identity for it (its collation) when the catalog has none.
            var type = info.type
            if type.nativeID.isEmpty { type.nativeID = column.type.nativeID }
            var gridColumn = RelationalGridColumn(column: column, type: type)
            gridColumn.isPrimaryKey = info.isPrimaryKey || identity.contains(ScalarName(info.name))
            gridColumn.foreignKey = info.references ?? foreignKeys.first { $0.columns.containsByScalars(info.name) }?.foreignKey
            gridColumn.isNullable = info.isNullable
            let readOnly = editingFacts.readOnlyColumns[info.name]
            gridColumn.comment = [info.comment, readOnly].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n").nilIfEmpty
            gridColumn.defaultDescription = Self.defaultDescription(of: info)
            let writable = info.isWritable && readOnly == nil
            gridColumn.isEditable = editing.changesExistingRows && writable
            gridColumn.isEditableInNewRows = editing.allowsChanges && writable
            return gridColumn
        }
    }

    /// What a new row’s cell left to DEFAULT gets, as a header’s tooltip says it.
    private static func defaultDescription(of info: RelationalColumnInfo) -> String? {
        if let computed = info.computedExpression { return "computed: " + computed }
        if info.isRowVersion { return "a row version the server writes" }
        if info.isGeneratedAlways { return "filled in by the server (GENERATED ALWAYS)" }
        if info.identity != .none { return "the next identity value" }
        return info.defaultExpression
    }

    /// The server’s estimate of the rows, for a page without a WHERE: the table’s own. With a WHERE there’s none until
    /// the rows are counted.
    private func estimate(_ query: RelationalTableQuery) {
        guard exactTotal == nil else { return }
        let condition = query.whereClause.trimmingCharacters(in: .whitespacesAndNewlines)
        if condition.isEmpty, let rows = details?.object.estimatedRows, rows >= 0 {
            estimatedTotal = Int(rows)
        } else {
            estimatedTotal = nil
        }
    }

    /// Counts the query’s rows exactly (Count Rows), within the query time limit, then does `then`.
    func countRows(then: (() -> Void)? = nil) {
        guard let session, let dialect else { return }
        let query = ranQuery ?? currentQuery
        guard problem(in: query.whereClause) == nil else { return }
        countTask?.cancel()
        isCounting = true
        let sql = dialect.countSQL(query)
        let database = object.database
        let configured = connection.workspace?.app?.settings.queryTimeoutSeconds ?? 60
        let seconds = configured > 0 ? configured : 60
        countTask = Task { [weak self] in
            do {
                let results = try await session.execute(sql, parameters: [], in: database, options: RelationalExecuteOptions(timeout: .seconds(seconds)))
                guard let self, !Task.isCancelled else { return }
                isCounting = false
                if let text = results.last(where: \.hasResultSet)?.rows.first?.first ?? nil, let total = Int(text) {
                    exactTotal = total
                    then?()
                } else {
                    notice = RelationalTableNotice(text: "The rows couldn’t be counted: the server didn’t answer with a number.", isError: true)
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                isCounting = false
                if connection.noteFailure(error) { return }
                let timedOut = (error as? any RelationalServerError)?.isTimeout == true
                notice = RelationalTableNotice(text: timedOut ? "Counting took longer than \(seconds) seconds, so it was stopped."
                                                              : "The rows couldn’t be counted: " + OpenConnection.message(error), isError: true)
            }
        }
    }

    /// “1–50 of ~1,204”, “1–40 of 40”, “No rows”.
    var readout: String {
        guard ranQuery != nil, runError == nil else { return "" }
        guard pageRowCount > 0 else { return grid.rows.isEmpty ? "No rows" : "" }
        let first = pagination.offset + 1
        let last = pagination.offset + pageRowCount
        var text = first.formatted() + "–" + last.formatted()
        if let exactTotal {
            text += " of " + max(exactTotal, last).formatted()
        } else if let estimatedTotal {
            text += " of ~" + max(estimatedTotal, last).formatted()
        }
        return text
    }

    // MARK: Sorting by a header

    /// A header clicked: the ORDER BY sorts by its column (the other way, when it’s sorted by it already), or, with ⇧,
    /// sorts by it after the columns it’s sorted by. The rows run again.
    func sort(_ request: RelationalGridSortRequest) {
        guard grid.columns.indices.contains(request.column) else { return }
        whenChangesSettled { [weak self] in self?.sortNow(request) }
    }

    private func sortNow(_ request: RelationalGridSortRequest) {
        guard grid.columns.indices.contains(request.column), let dialect else { return }
        let name = grid.columns[request.column].name
        var sorts = sorts(in: orderBy)
        // The header's column by its scalars, as the grid finds it: of two whose names differ only in how an accent is
        // written, sorting by one is no sort by the other.
        func isHeader(_ sort: RelationalSortColumn) -> Bool { !sort.isExpression && ScalarName.same(sort.column, name) }
        let current = sorts.first(where: isHeader)
        let isFirst = sorts.first.map(isHeader) ?? false
        let ascending = request.ascending ?? ((request.adding || isFirst) ? !(current?.ascending ?? false) : true)
        if request.adding {
            if let index = sorts.firstIndex(where: isHeader) {
                sorts[index].ascending = ascending
            } else {
                sorts.append(RelationalSortColumn(column: name, ascending: ascending))
            }
        } else {
            sorts = [RelationalSortColumn(id: current?.id ?? UUID(), column: name, ascending: ascending)]
        }
        orderBy = dialect.orderByClause(sorts)
        readBarIntoBuilder()
        run()
    }

    /// The columns an ORDER BY sorts by.
    func sorts(in orderBy: String) -> [RelationalSortColumn] {
        guard !orderBy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let dialect else { return [] }
        return dialect.readSort(orderBy)
    }

    /// Reverse Sort: every column sorted ascending descends, and every one descending ascends; the rows run again.
    func reverseSort() {
        guard !sorts(in: orderBy).isEmpty else { return }
        whenChangesSettled { [weak self] in
            guard let self, let dialect else { return }
            var sorts = sorts(in: orderBy)
            for index in sorts.indices { sorts[index].ascending.toggle() }
            orderBy = dialect.orderByClause(sorts)
            readBarIntoBuilder()
            run()
        }
    }

    // MARK: The filter bar and the builder

    /// What keeps a clause from being sent (an unclosed quote or parenthesis, a semicolon that would end the
    /// statement), as the dialect sees it; nil for empty text.
    private func problem(in text: String) -> RelationalTableFilterProblem? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let dialect else { return nil }
        return dialect.clauseProblem(in: text).map { RelationalTableFilterProblem(message: $0.message, range: $0.range) }
    }

    /// Changes the builder and writes its WHERE and ORDER BY into the filter bar at once.
    func editBuilder(_ change: (inout RelationalQueryBuilder) -> Void) {
        change(&builder)
        builderNote = nil
        guard let dialect else { return }
        isWritingBar = true
        defer { isWritingBar = false }
        whereClause = builder.whereClause(using: dialect, types: columnTypes)
        orderBy = builder.orderByClause(using: dialect)
    }

    /// The filter bar’s text changed (someone typed in it): the builder follows once typing pauses.
    func barEdited() {
        guard !isWritingBar else { return }
        rereadTask?.cancel()
        rereadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self?.readBarIntoBuilder()
        }
    }

    /// Reads the filter bar into the builder’s rows, keeping the rows that didn’t change and those switched off.
    /// Returns false when the bar’s text has a problem (the builder then stays as it was, with a note).
    @discardableResult
    func readBarIntoBuilder() -> Bool {
        rereadTask?.cancel()
        if whereProblem != nil || orderByProblem != nil {
            let part = whereProblem != nil ? "WHERE" : "ORDER BY"
            builderNote = "The \(part) in the filter bar has a mistake, so the builder shows it as it was before. Fix it, or change something here to "
                + "replace it."
            return false
        }
        guard let dialect else { return false }
        builder = RelationalTableBuilderReader.reading(builder, whereClause: whereClause, orderBy: orderBy, using: dialect, types: columnTypes)
        builderNote = nil
        return true
    }

    /// Clear Filter: empties the WHERE, the ORDER BY and the builder.
    func clearFilter() {
        editBuilder { $0.clear() }
    }

    /// Shows or hides the builder, reading the bar into it first when it’s empty.
    func toggleBuilder() {
        if !showsBuilder, builder.isEmpty { readBarIntoBuilder() }
        showsBuilder.toggle()
    }

    /// Adds an empty condition to a group, ready to have its column chosen.
    func addEmptyCondition(to groupID: UUID) {
        let condition = RelationalCondition(column: "", op: .equals, values: [])
        editBuilder { $0.add(condition, to: groupID) }
        focusConditionID = condition.id
    }

    // MARK: Dropping on the builder

    /// Something dropped on the builder: a column (with a cell’s value) becomes a condition, a sort or a shown column,
    /// or takes over the condition it’s dropped on; an item already in the builder moves.
    func drop(_ parts: [RelationalBuilderPart], on target: RelationalBuilderDropTarget) {
        var target = target
        for part in parts {
            drop(part, on: target)
            // The next one goes after this one.
            switch target {
            case .before(let group, let index), .onto(_, let group, let index): target = .before(group: group, index: index + 1)
            case .sort(let index?): target = .sort(index + 1)
            case .columns(let index?): target = .columns(index + 1)
            default: break
            }
        }
    }

    func drop(_ part: RelationalBuilderPart, on target: RelationalBuilderDropTarget) {
        switch part {
        case .column(let drag):
            if let from = drag.table, from != object {
                builderNote = "“\(drag.column)” is a column of \(from.displayName), not of \(object.displayName)."
                return
            }
            if let details, !details.columns.contains(where: { ScalarName.same($0.name, drag.column) }) {
                builderNote = "\(object.displayName) has no column “\(drag.column)”."
                return
            }
            dropColumn(drag.column, value: drag.cellValue, on: target)
        case .item(let id):
            switch target {
            case .before(let group, let index), .onto(_, let group, let index):
                editBuilder { $0.move(id, to: group, at: Self.adjusted(index, moving: id, in: group, builder: $0)) }
            case .end(let group):
                editBuilder { builder in
                    let count = builder.group(group)?.items.count ?? 0
                    builder.move(id, to: group, at: builder.location(of: id)?.group == group ? count - 1 : count)
                }
            case .sort, .columns:
                guard let column = builder.condition(id)?.column, !column.isEmpty else { return }
                dropColumn(column, value: nil, on: target)
            }
        case .sort(let id):
            guard let index = builder.sort.firstIndex(where: { $0.id == id }) else { return }
            if case .sort(let position) = target {
                editBuilder { builder in
                    let item = builder.sort.remove(at: index)
                    let end = builder.sort.count + 1
                    let to = min(max(0, (position ?? end) > index ? (position ?? end) - 1 : position ?? 0), builder.sort.count)
                    builder.sort.insert(item, at: to)
                }
            } else if !builder.sort[index].isExpression {
                dropColumn(builder.sort[index].column, value: nil, on: target)
            }
        case .selectColumn(let id):
            guard let index = builder.columns.firstIndex(where: { $0.id == id }) else { return }
            if case .columns(let position) = target {
                editBuilder { builder in
                    let item = builder.columns.remove(at: index)
                    let end = builder.columns.count + 1
                    let to = min(max(0, (position ?? end) > index ? (position ?? end) - 1 : position ?? 0), builder.columns.count)
                    builder.columns.insert(item, at: to)
                }
            } else {
                dropColumn(builder.columns[index].column, value: nil, on: target)
            }
        }
    }

    /// A position counted as if the item being moved were already gone from its group.
    private static func adjusted(_ index: Int, moving id: UUID, in group: UUID, builder: RelationalQueryBuilder) -> Int {
        guard let location = builder.location(of: id), location.group == group, location.index < index else { return index }
        return index - 1
    }

    /// A column dropped: with a cell’s value it’s `column = value` (IS NULL for NULL), without one a condition on the
    /// column waiting for its value.
    private func dropColumn(_ column: String, value: String??, on target: RelationalBuilderDropTarget) {
        let category = columnTypes[column]?.category
        switch target {
        case .onto(let conditionID, _, _):
            editBuilder { builder in
                builder.dropColumn(column, value: value ?? nil, category: category, onto: conditionID)
                if case .some(.none) = value {
                    builder.updateCondition(conditionID) { condition in
                        condition.op = .isNull
                        condition.values = []
                    }
                }
            }
            focusConditionID = conditionID
        case .before, .end:
            let condition: RelationalCondition = switch value {
            case .some(.some(let text)): RelationalCondition(column: column, op: .equals, values: [text])
            case .some(.none): RelationalCondition(column: column, op: .isNull)
            case .none: RelationalCondition(column: column, op: .equals, values: [])
            }
            if case .before(let group, let index) = target {
                editBuilder { $0.add(condition, to: group, at: index) }
            } else if case .end(let group) = target {
                editBuilder { $0.add(condition, to: group) }
            }
            focusConditionID = condition.id
        case .sort(let index):
            editBuilder { $0.sortBy(column, ascending: true, at: index) }
        case .columns(let index):
            editBuilder { builder in
                if let existing = builder.columns.firstIndex(where: { $0.column == column }) {
                    let item = builder.columns.remove(at: existing)
                    let end = builder.columns.count + 1
                    let to = min(max(0, (index ?? end) > existing ? (index ?? end) - 1 : index ?? 0), builder.columns.count)
                    builder.columns.insert(item, at: to)
                } else {
                    builder.columns.insert(RelationalSelectColumn(column: column), at: min(max(0, index ?? builder.columns.count), builder.columns.count))
                }
            }
        }
    }

    /// Whether the selected cell’s value can make a condition: it’s there whole (not cut short), and a new row’s cell
    /// isn’t left to its default.
    var canFilterBySelection: Bool {
        guard let (row, column) = grid.selectedCells.first, grid.columns.indices.contains(column), grid.rows.indices.contains(row) else { return false }
        return !grid.isTruncated(row: row, column: column) && !(grid.rows[row].isNew && grid.rows[row].defaults.contains(column))
    }

    /// Adds the selected cell (its column and value) to the builder as a condition, opening the builder.
    func addSelectionToQuery() {
        guard canFilterBySelection, let (row, column) = grid.selectedCells.first, let drag = grid.drag(row: row, column: column) else { return }
        if !showsBuilder {
            if builder.isEmpty { readBarIntoBuilder() }
            showsBuilder = true
        }
        drop(.column(drag), on: .end(group: builder.root.id))
    }

    /// Filters by the selected cell’s value: `column = value` (IS NULL for NULL), as the dialect writes it, becomes the
    /// WHERE, and the rows run.
    func filterBySelection() {
        guard canFilterBySelection, let (row, column) = grid.selectedCells.first, let dialect else { return }
        let name = grid.columns[column].name
        let condition = grid.value(row: row, column: column).map { RelationalCondition(column: name, op: .equals, values: [$0]) }
            ?? RelationalCondition(column: name, op: .isNull)
        let text = dialect.whereClause(RelationalConditionGroup(items: [.condition(condition)]), types: columnTypes)
        whenChangesSettled { [weak self] in
            guard let self else { return }
            whereClause = text
            readBarIntoBuilder()
            run()
        }
    }

    // MARK: Changing rows

    /// Adds a new row (every cell at its default), selects it, and starts typing into its first cell that takes a value.
    func addRow() {
        guard editing.allowsChanges, !grid.columns.isEmpty, !isSubmitting else { return }
        view = .grid
        let row = grid.addRow()
        if let column = grid.focusedColumn { grid.beginEditing(row: row, column: column) }
    }

    /// Adds a copy of each selected row as a new row. A row holding a value that was cut short when it was read isn’t
    /// copied, since the copy would hold only its start.
    func duplicateSelectedRows() {
        guard editing.allowsChanges, !isSubmitting else { return }
        let rows = grid.selectedRows.filteredIndexSet { grid.rows.indices.contains($0) }
        if let cut = rows.first(where: { row in grid.rows[row].truncated.contains { grid.columns.indices.contains($0) && grid.columns[$0].isEditableInNewRows } }) {
            notice = RelationalTableNotice(text: "\(rowNumber(ofGridRow: cut)) holds a value too long to read whole into the grid, so it isn’t copied: "
                + "the copy would hold only its start.", isError: true)
            return
        }
        grid.duplicate(rows: rows)
    }

    /// Marks the selected rows to be deleted when the changes are submitted (new rows go at once).
    func deleteSelectedRows() {
        guard editing.allowsChanges, !isSubmitting else { return }
        grid.delete(rows: grid.selectedRows)
    }

    /// Set NULL: the selected cells, saying why when one can’t be.
    func setSelectionToNull() {
        for (row, column) in grid.selectedCells where grid.canEdit(row: row, column: column) {
            if let problem = grid.setValue(nil, row: row, column: column) {
                notice = RelationalTableNotice(text: problem, isError: true)
                return
            }
        }
    }

    /// Set DEFAULT: the selected new rows’ cells, left to their defaults.
    func setSelectionToDefault() {
        for (row, column) in grid.selectedCells { grid.setDefault(row: row, column: column) }
    }

    /// Edit Value…: the selected cell in the value editor (a viewer when it can’t be changed).
    func editSelectedValue() {
        guard let (row, column) = grid.selectedCells.first else { return }
        grid.openValueEditor(row: row, column: column)
    }

    /// Whether it has changes that haven’t been submitted: closing the tab, disconnecting and quitting ask about them.
    var hasChanges: Bool { grid.hasChanges }

    /// Revert Changes: drops the changes waiting.
    func revert() {
        grid.revertChanges()
        notice = nil
    }

    /// The statements a submit sends, one row’s change each, in the order they’re sent: deletes, updates, inserts.
    func plannedStatements() throws -> [RelationalTableRowStatement] {
        guard let details, let dialect else { return [] }
        var deletes: [RelationalTableRowStatement] = []
        var updates: [RelationalTableRowStatement] = []
        var inserts: [RelationalTableRowStatement] = []
        for (index, row) in grid.rows.enumerated() where row.hasChanges {
            guard let changes = try changes(of: row) else { continue }
            let kind: RelationalTableRowStatement.Kind = row.isNew ? .insert : row.isDeleted ? .delete : .update
            for statement in try dialect.rowChangeStatements(changes, table: details, literals: false) {
                let planned = RelationalTableRowStatement(row: index, kind: kind, sql: statement.sql, parameters: statement.parameters)
                switch kind {
                case .delete: deletes.append(planned)
                case .update: updates.append(planned)
                case .insert: inserts.append(planned)
                }
            }
        }
        return deletes + updates + inserts
    }

    /// One row’s changes as the dialect takes them; nil for a row with nothing to send.
    private func changes(of row: RelationalGridRow) throws -> RelationalRowChanges? {
        var changes = RelationalRowChanges()
        if row.isNew {
            guard !row.isDeleted else { return nil }
            var values: [ScalarName: String?] = [:]
            for column in row.edited where grid.columns.indices.contains(column) { values[ScalarName(grid.columns[column].name)] = row.value(column) }
            changes.inserts = [values]
            changes.insertDefaults = [Set(row.defaults.compactMap { grid.columns.indices.contains($0) ? ScalarName(grid.columns[$0].name) : nil })]
        } else {
            let key = try rowKey(row)
            if row.isDeleted {
                changes.deletes = [key]
            } else {
                var edits: [ScalarName: String?] = [:]
                for column in row.edited where grid.columns.indices.contains(column) { edits[ScalarName(grid.columns[column].name)] = row.value(column) }
                guard !edits.isEmpty else { return nil }
                changes.updates = [key: edits]
            }
        }
        return changes
    }

    /// A row as it was read, to find it by: its key columns’ values, or for a table without a key every value it had
    /// (but those cut short when they were read).
    private func rowKey(_ row: RelationalGridRow) throws -> RelationalRowChanges.RowKey {
        guard let details, let original = row.original else {
            throw DatabaseError.invalidWrite(message: "The row wasn’t read from the table, so it can’t be found there. Nothing was changed.")
        }
        var values: [ScalarName: String?] = [:]
        let identity = details.rowIdentity
        if identity.isEmpty {
            let known = Set(details.columns.map { ScalarName($0.name) })
            for (index, column) in grid.columns.enumerated() where known.contains(ScalarName(column.name)) && !row.truncated.contains(index) {
                values[ScalarName(column.name)] = original.indices.contains(index) ? original[index] : nil
            }
        } else {
            for name in identity {
                guard let column = grid.columnIndex(named: name) else {
                    throw DatabaseError.invalidWrite(message: "The page doesn’t have the “\(name)” column to find its rows by, so nothing was changed.")
                }
                guard !row.truncated.contains(column) else {
                    throw DatabaseError.invalidWrite(message: "A row’s “\(name)” value was too long to read whole, so the row can’t be found by it. "
                        + "Nothing was changed.")
                }
                values[ScalarName(name)] = original.indices.contains(column) ? original[column] : nil
            }
        }
        return RelationalRowChanges.RowKey(values: values)
    }

    /// Why the changes can’t be sent as they are: a new row without a value its column needs.
    func changesProblem() -> String? {
        guard let details else { return nil }
        let infos = Dictionary(details.columns.map { (ScalarName($0.name), $0) }, uniquingKeysWith: { first, _ in first })
        for (index, row) in grid.rows.enumerated() where row.isNew && !row.isDeleted {
            for column in row.defaults.sorted() where grid.columns.indices.contains(column) {
                guard let info = infos[ScalarName(grid.columns[column].name)], !info.mayBeOmitted else { continue }
                return "\(rowNumber(ofGridRow: index)) needs a value for “\(info.name)”, which can’t be NULL and has no default."
            }
        }
        return nil
    }

    /// Submit Changes (⇧⌘S): sends every change in one transaction on one connection (deletes, updates, then inserts),
    /// after asking on a production connection. Each UPDATE and DELETE must touch exactly one row, or the whole
    /// transaction is rolled back and nothing is saved (in a table that keeps each change as it’s made,
    /// `RelationalChangeKeeping`, what went before stays, and the notice says so). The rows the server returns (as it
    /// stored them: generated keys, defaults, what triggers changed) replace the edited ones. Returns whether everything
    /// was saved.
    @discardableResult
    func submit() async -> Bool {
        guard grid.hasChanges, !isSubmitting else { return false }
        guard let session, let dialect, details != nil else {
            notice = RelationalTableNotice(text: "“\(connection.name)” isn’t connected, so nothing was sent.", isError: true)
            return false
        }
        guard editing.allowsChanges else {
            notice = RelationalTableNotice(text: (editing.reason ?? "Rows can’t be changed here.") + " Nothing was sent.", isError: true)
            return false
        }
        if let problem = changesProblem() {
            notice = RelationalTableNotice(text: problem + " Nothing was sent.", isError: true)
            return false
        }
        let planned: [RelationalTableRowStatement]
        do {
            planned = try plannedStatements()
        } catch {
            notice = RelationalTableNotice(text: OpenConnection.message(error), isError: true)
            return false
        }
        guard !planned.isEmpty else {
            grid.applySubmitted([:])
            return true
        }
        guard await confirmSubmitting(planned) else { return false }
        isSubmitting = true
        // Nothing changes in the grid while its rows are being sent.
        let wasEditable = grid.isEditable
        grid.isEditable = false
        defer {
            isSubmitting = false
            grid.isEditable = wasEditable
        }
        do {
            let options = RelationalExecuteOptions(timeout: queryTimeout, exactNumbers: asksForExactNumbers)
            let results = try await Self.runInTransaction(planned, verbs: dialect.transactionVerbs, database: object.database, session: session,
                                                          options: options)
            grid.isEditable = wasEditable
            notice = RelationalTableNotice(text: take(results, of: planned), isError: false)
            return true
        } catch let failure as RelationalTableSubmitFailure {
            let row = rowNumber(of: planned[failure.position])
            var text = failure.message(rowNumber: row)
            if failure.keptSomething, let details, let why = (dialect as? any RelationalChangeKeeping)?.keepsChanges(in: details) {
                grid.isEditable = wasEditable
                text = failure.message(rowNumber: row, keeping: why, saved: failure.done.isEmpty ? nil : take(failure.done, of: planned))
            }
            notice = RelationalTableNotice(text: text, isError: true)
            return false
        } catch is CancellationError {
            notice = RelationalTableNotice(text: "Submitting was stopped, so nothing was saved.", isError: true)
            return false
        } catch {
            _ = connection.noteFailure(error)
            notice = RelationalTableNotice(text: "Nothing was saved: " + OpenConnection.message(error), isError: true)
            return false
        }
    }

    /// Takes what a submit’s statements did (the first of them, when the rest didn’t run): the rows the server returned
    /// replace the edited ones, and the counts follow. Returns it in words.
    private func take(_ results: [[RelationalResult]], of planned: [RelationalTableRowStatement]) -> String {
        var applied: [Int: RelationalRow?] = [:]
        var changed = Set<Int>()
        var added = Set<Int>()
        var deleted = Set<Int>()
        for (statement, ran) in zip(planned, results) {
            switch statement.kind {
            case .delete:
                applied[statement.row] = .some(nil)
                deleted.insert(statement.row)
            case .update, .insert:
                let current = grid.rows[statement.row].values
                let stored = ran.last { $0.hasResultSet && !$0.rows.isEmpty }
                    .map { grid.values(fromColumnsNamed: $0.columns.map(\.name), row: $0.rows[0], current: current) } ?? current
                applied[statement.row] = .some(stored)
                if statement.kind == .update { changed.insert(statement.row) } else { added.insert(statement.row) }
            }
        }
        grid.applySubmitted(applied)
        pageRowCount += added.count - deleted.count
        if let total = exactTotal { exactTotal = total + added.count - deleted.count }
        if let total = estimatedTotal { estimatedTotal = max(0, total + added.count - deleted.count) }
        return Self.summary(updated: changed.count, added: added.count, deleted: deleted.count)
    }

    /// On a production connection, asks before the changes go: deleting rows asks with a destructive button, and
    /// deleting ten or more has the connection’s name typed. Elsewhere it doesn’t ask: the changes waited in the grid,
    /// marked, until Submit.
    private func confirmSubmitting(_ planned: [RelationalTableRowStatement]) async -> Bool {
        guard connection.isProduction, let controller = hostWindow?.windowController as? RelationalWindowController else { return true }
        let deletes = Set(planned.filter { $0.kind == .delete }.map(\.row)).count
        let risk: RelationalChangeRisk = deletes >= 10 ? .bulk : deletes > 0 ? .delete : .edit
        return await controller.confirm(risk, on: connection, title: "Submit the changes to \(object.name)?",
                                        message: "“\(connection.name)” is a production connection. Submit sends what’s waiting in one transaction: "
                                            + waitingSummary + ".",
                                        action: "Submit")
    }

    /// What’s waiting to be submitted: “2 rows changed, 1 new row, 1 row to delete”.
    var waitingSummary: String {
        let rows = grid.rows
        let edited = rows.filter { !$0.isNew && !$0.isDeleted && !$0.edited.isEmpty }.count
        let added = rows.filter(\.isNew).count
        let deleted = rows.filter(\.isDeleted).count
        var parts: [String] = []
        if edited > 0 { parts.append(edited == 1 ? "1 row changed" : "\(edited) rows changed") }
        if added > 0 { parts.append(added == 1 ? "1 new row" : "\(added) new rows") }
        if deleted > 0 { parts.append(deleted == 1 ? "1 row to delete" : "\(deleted) rows to delete") }
        return parts.joined(separator: ", ")
    }

    /// “Row 12” for a row read from the table (counted from the first page), “New row 2” for one added here.
    private func rowNumber(ofGridRow index: Int) -> String {
        guard grid.rows.indices.contains(index), grid.rows[index].isNew else { return "Row \(pagination.offset + index + 1)" }
        return "New row \(index - pageRowCount + 1)"
    }

    private func rowNumber(of statement: RelationalTableRowStatement) -> String {
        statement.kind == .insert ? "New row \(statement.row - pageRowCount + 1)" : "Row \(pagination.offset + statement.row + 1)"
    }

    private static func summary(updated: Int, added: Int, deleted: Int) -> String {
        var parts: [String] = []
        if updated > 0 { parts.append(updated == 1 ? "1 row changed" : "\(updated) rows changed") }
        if added > 0 { parts.append(added == 1 ? "1 row added" : "\(added) rows added") }
        if deleted > 0 { parts.append(deleted == 1 ? "1 row deleted" : "\(deleted) rows deleted") }
        return parts.isEmpty ? "Nothing needed saving." : parts.joined(separator: ", ") + "."
    }

    /// Runs the statements in a transaction on one pooled connection, and commits them only when every one ran and
    /// every UPDATE and DELETE touched one row; otherwise rolls back and says which statement it was. (SQL Server’s
    /// statements check their own row counts, and fail with a sentence.)
    nonisolated static func runInTransaction(_ statements: [RelationalTableRowStatement], verbs: (begin: String, commit: String, rollback: String),
                                             database: String, session: any RelationalSession, options: RelationalExecuteOptions) async throws
        -> [[RelationalResult]] {
        try await session.withConnection(to: database) { connection in
            _ = try await connection.execute(verbs.begin)
            var results: [[RelationalResult]] = []
            for (position, statement) in statements.enumerated() {
                do {
                    let ran = try await connection.execute(statement.sql, parameters: statement.parameters, options: options)
                    if statement.kind != .insert, let count = soleCount(ran), count != 1 {
                        throw RelationalTableSubmitFailure(position: position, reason: .rowCount(count, statement.kind))
                    }
                    results.append(ran)
                } catch {
                    _ = try? await connection.execute(verbs.rollback)
                    if var failure = error as? RelationalTableSubmitFailure {
                        failure.done = results
                        throw failure
                    }
                    if error is CancellationError { throw error }
                    throw RelationalTableSubmitFailure(position: position, reason: .server(RelationalTableSubmitFailure.text(of: error)), done: results)
                }
            }
            do {
                _ = try await connection.execute(verbs.commit)
            } catch {
                _ = try? await connection.execute(verbs.rollback)
                throw error
            }
            return results
        }
    }

    /// The count of a statement that answered with one result: the rows an UPDATE or DELETE says it touched, or the
    /// rows it returned (OUTPUT, RETURNING). Nil otherwise (several results, as a read-back SELECT or a trigger’s own
    /// counts give, or none counted).
    nonisolated private static func soleCount(_ results: [RelationalResult]) -> Int? {
        guard results.count == 1, let only = results.first else { return nil }
        return only.rowsAffected
    }

    /// Preview SQL: the changes as SQL to read, exactly as Submit sends them but with their values written in, inside
    /// the transaction’s own statements (“” for none).
    func previewSQL() throws -> String {
        guard let details, let dialect else { return "" }
        var deletes: [String] = []
        var updates: [String] = []
        var inserts: [String] = []
        for row in grid.rows where row.hasChanges {
            guard let changes = try changes(of: row) else { continue }
            let statements = try dialect.rowChangeStatements(changes, table: details, literals: true).map(\.sql)
            if row.isNew { inserts += statements } else if row.isDeleted { deletes += statements } else { updates += statements }
        }
        let statements = deletes + updates + inserts
        guard !statements.isEmpty else { return "" }
        let verbs = dialect.transactionVerbs
        return RelationalSQLColoring.script([verbs.begin] + statements + [verbs.commit])
    }

    /// Asks what to do with the changes waiting before something that would drop them (another page, running again):
    /// submit them, discard them, or stay. Without changes, `action` runs at once.
    func whenChangesSettled(_ action: @escaping () -> Void) {
        guard grid.hasChanges else { return action() }
        let alert = NSAlert()
        alert.messageText = "Submit the changes to \(object.name) first?"
        alert.informativeText = "\(grid.changedRowCount == 1 ? "A row has" : "\(grid.changedRowCount) rows have") changes that haven’t been submitted. "
            + "The rows are read again without them unless they’re submitted."
        alert.addButton(withTitle: "Submit")
        alert.addButton(withTitle: "Discard Changes").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn:
                Task { if await self.submit() { action() } }
            case .alertSecondButtonReturn:
                grid.revertChanges()
                action()
            default:
                break
            }
        }
        if let window = hostWindow { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
    }

    /// Asks before the tab closes with changes waiting; `close` runs when it may.
    func askBeforeClosing(over window: NSWindow?, then close: @escaping () -> Void) {
        guard grid.hasChanges else { return close() }
        let alert = NSAlert()
        alert.messageText = "Close \(object.name) without submitting its changes?"
        alert.informativeText = "\(grid.changedRowCount == 1 ? "A row has" : "\(grid.changedRowCount) rows have") changes that haven’t been submitted. "
            + "They’re lost when the tab closes."
        alert.addButton(withTitle: "Submit and Close")
        alert.addButton(withTitle: "Discard Changes").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn:
                Task { if await self.submit() { close() } }
            case .alertSecondButtonReturn:
                grid.revertChanges()
                close()
            default:
                break
            }
        }
        if let window = window ?? hostWindow { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
    }

    // MARK: Foreign keys

    /// The foreign key the focused cell is in, as a WHERE on the table it points at (written by the dialect) from the
    /// selected row’s values; nil when the cell isn’t in one, or a value is NULL (it then points at nothing) or was cut
    /// short.
    func referencedRow() -> (table: RelationalObjectRef, whereClause: String)? {
        guard let details, let dialect, let row = grid.selectedRow, let column = grid.focusedColumn, grid.columns.indices.contains(column) else { return nil }
        let name = grid.columns[column].name
        let constraint = details.constraints.first { $0.kind == .foreignKey && $0.columns.containsByScalars(name) && $0.foreignKey != nil }
        guard let target = constraint?.foreignKey ?? details.columns.first(where: { ScalarName.same($0.name, name) })?.references else { return nil }
        let local = constraint?.columns ?? [name]
        guard local.count == target.columns.count else { return nil }
        var conditions: [RelationalConditionItem] = []
        var types = RelationalColumnTypes()
        for (localName, remoteName) in zip(local, target.columns) {
            guard let index = grid.columnIndex(named: localName), let value = grid.value(row: row, column: index),
                  !grid.isTruncated(row: row, column: index) else { return nil }
            conditions.append(.condition(RelationalCondition(column: remoteName, op: .equals, values: [value])))
            types[remoteName] = grid.columns[index].type
        }
        let text = dialect.whereClause(RelationalConditionGroup(items: conditions), types: types)
        return text.isEmpty ? nil : (target.table, text)
    }

    /// Go to Referenced Row: the row the focused cell’s foreign key points at, in a tab of its table filtered to it.
    func goToReferencedRow() {
        guard let (table, condition) = referencedRow() else { return }
        connection.workspace?.openTable(table, in: connection, whereClause: condition)
    }

    /// The foreign keys pointing at this table, each with a WHERE on its table (written by the dialect) that finds the
    /// rows referring to the selected row as it was read; nil for a key whose referenced columns the page doesn’t have,
    /// or the row has NULL in, or for a new row.
    func referencingRows() -> [(reference: RelationalConstraintReference, whereClause: String?)] {
        guard let details else { return [] }
        let row = grid.selectedRow
        return details.referencedBy.map { reference in
            guard let row, let dialect, grid.rows.indices.contains(row), let original = grid.rows[row].original else { return (reference, nil) }
            var conditions: [RelationalConditionItem] = []
            var types = RelationalColumnTypes()
            for (theirs, ours) in zip(reference.columns, reference.referencedColumns) {
                guard let index = grid.columnIndex(named: ours), original.indices.contains(index), let value = original[index],
                      !grid.isTruncated(row: row, column: index) else { return (reference, nil) }
                conditions.append(.condition(RelationalCondition(column: theirs, op: .equals, values: [value])))
                types[theirs] = grid.columns[index].type
            }
            let text = dialect.whereClause(RelationalConditionGroup(items: conditions), types: types)
            return (reference, text.isEmpty ? nil : text)
        }
    }

    /// Rows Referencing This ▸: the rows of another table whose foreign key points at the selected row.
    func openReferencingRows(_ reference: RelationalConstraintReference) {
        guard let match = referencingRows().first(where: { $0.reference == reference }), let condition = match.whereClause else { return }
        connection.workspace?.openTable(reference.table, in: connection, whereClause: condition)
    }

    /// “Orders (CustomerID)”, for menus: the table (with its schema when it isn’t this table’s) and the key’s columns.
    static func title(of reference: RelationalConstraintReference, from schema: String) -> String {
        let table = reference.table.schema == schema ? reference.table.name : reference.table.displayName
        return table + " (" + reference.columns.joined(separator: ", ") + ")"
    }

    // MARK: Elsewhere

    /// The query as SQL to run elsewhere: the whole SELECT, without paging (Open Query in Console, Copy SELECT). The
    /// filter bar’s text when it may be sent, else the last query run.
    var querySQL: String? {
        guard let dialect else { return nil }
        let query = whereProblem == nil && orderByProblem == nil ? currentQuery : (ranQuery ?? RelationalTableQuery(object: object))
        return dialect.selectSQL(query) + ";"
    }

    /// Open Query in Console: the query in a new console on the table’s database, ready to run.
    func openInConsole() {
        guard let sql = querySQL else { return }
        connection.workspace?.openConsole(in: connection, database: object.database, script: sql)
    }

    /// Copy SELECT: the query, on the pasteboard.
    func copyQuery() {
        guard let sql = querySQL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(sql, forType: .string)
    }

    /// What Export… exports from the tab first: every row the filter gives, in its order and with its columns (the last
    /// query run, else the filter bar’s); the table itself when the query has no WHERE, ORDER BY or columns of its own.
    var exportSource: RelationalExportSource {
        let query = ranQuery ?? currentQuery
        let isPlain = query.whereClause.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && query.orderBy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && query.columns.isEmpty
        return .object(object, isPlain ? nil : query)
    }

    /// The selected rows as they’re shown (edits included), for Export…; nil without a selection.
    var exportSelection: RelationalExportSource? {
        let selected = grid.selectedRows.filteredIndexSet { grid.rows.indices.contains($0) }
        guard !selected.isEmpty else { return nil }
        let rows = grid.shownValues(rows: selected)
        return .rows(columns: rows.columns, rows: rows.rows, name: object.name)
    }

    /// Whether Export Rows… can run: the connection is connected.
    var canExport: Bool { connection.session != nil }

    /// Export Rows…: the Transfer area’s Export sheet, with what the tab offers (`exportChoices`).
    @discardableResult
    func export() -> RelationalExportState? {
        guard canExport else { return nil }
        return RelationalExportSheet.show(exportChoices(), name: exportName, connection: connection, over: hostWindow)
    }

    /// Open Structure: the table’s structure tab.
    func openStructure() {
        connection.workspace?.openStructure(object, in: connection)
    }

    /// Preview SQL…: the statements Submit sends, in a sheet.
    func showPreview() {
        guard dialect != nil else { return }
        RelationalChangesPreview.show(for: self, over: hostWindow)
    }

    // MARK: Menus

    /// The table tab’s items in a cell’s context menu.
    private func cellMenuItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        let editing = editing
        if editing.allowsChanges {
            items.append(RelationalTableMenuAction.item("Add Row") { [weak self] in self?.addRow() })
            let count = grid.selectedRows.count
            items.append(RelationalTableMenuAction.item(count > 1 ? "Duplicate \(count) Rows" : "Duplicate Row") { [weak self] in
                self?.duplicateSelectedRows()
            })
            let deletable = grid.selectedRows.filteredIndexSet { grid.rows.indices.contains($0) && (editing.changesExistingRows || grid.rows[$0].isNew) }
            let restoring = !deletable.isEmpty && deletable.allSatisfy { grid.rows[$0].isDeleted }
            let deleteTitle = restoring ? (count > 1 ? "Keep \(count) Rows" : "Keep Row") : (count > 1 ? "Delete \(count) Rows" : "Delete Row")
            items.append(RelationalTableMenuAction.item(deleteTitle, enabled: !deletable.isEmpty) { [weak self] in self?.deleteSelectedRows() })
            items.append(.separator())
        }
        if let (row, column) = grid.selectedCells.first, grid.columns.indices.contains(column) {
            let name = grid.columns[column].name
            let value = grid.value(row: row, column: column)
            if canFilterBySelection {
                let shown = value.map { grid.values.display($0, type: grid.columns[column].type, limit: 24) } ?? "NULL"
                items.append(RelationalTableMenuAction.item(value == nil ? "Filter: \(name) IS NULL" : "Filter: \(name) = \(shown)") { [weak self] in
                    self?.filterBySelection()
                })
                items.append(RelationalTableMenuAction.item("Add to the Query Builder") { [weak self] in self?.addSelectionToQuery() })
            }
            if let (table, _) = referencedRow() {
                items.append(RelationalTableMenuAction.item("Go to Referenced Row in \(table.name)") { [weak self] in self?.goToReferencedRow() })
            }
        }
        let references = referencingRows()
        if !references.isEmpty {
            let parent = NSMenuItem(title: "Rows Referencing This", action: nil, keyEquivalent: "")
            let menu = NSMenu(title: "Rows Referencing This")
            for (reference, condition) in references {
                menu.addItem(RelationalTableMenuAction.item(Self.title(of: reference, from: object.schema), enabled: condition != nil) { [weak self] in
                    self?.openReferencingRows(reference)
                })
            }
            parent.submenu = menu
            items.append(parent)
        }
        items.append(.separator())
        items.append(RelationalTableMenuAction.item(view == .record ? "Show as Table" : "Show Record") { [weak self] in
            guard let self else { return }
            view = view == .record ? .grid : .record
        })
        items.append(RelationalTableMenuAction.item("Refresh") { [weak self] in self?.refresh() })
        return items
    }

    /// The table tab’s items in a header’s context menu.
    private func headerMenuItems(_ column: Int) -> [NSMenuItem] {
        guard grid.columns.indices.contains(column) else { return [] }
        let name = grid.columns[column].name
        return [
            RelationalTableMenuAction.item("Add “\(name)” to the Query") { [weak self] in
                guard let self else { return }
                openBuilder()
                drop(.column(RelationalColumnDrag(column: name, table: object)), on: .end(group: builder.root.id))
            },
            RelationalTableMenuAction.item("Add “\(name)” to the Columns Shown") { [weak self] in
                guard let self else { return }
                openBuilder()
                drop(.column(RelationalColumnDrag(column: name, table: object)), on: .columns(nil))
            },
        ]
    }

    /// Shows the builder, reading the bar into it first when it’s empty.
    private func openBuilder() {
        guard !showsBuilder else { return }
        if builder.isEmpty { readBarIntoBuilder() }
        showsBuilder = true
    }

    // MARK: The tab

    var database: String { object.database }

    var tabArea: RelationalTabArea { .table }

    var tabTitle: String { object.name }

    var tabSymbol: String {
        guard let details else { return "tablecells" }
        switch details.object.kind {
        case .view, .materializedView: return "eye"
        case .synonym: return "arrow.triangle.turn.up.right.diamond"
        case .externalTable, .foreignTable: return "externaldrive"
        default: return details.object.traits.contains(.temporal) || details.object.traits.contains(.historyTable) ? "clock.arrow.circlepath" : "tablecells"
        }
    }

    /// The table’s own tab is found again by its object; one opened filtered is a tab of its own.
    var tabIdentity: String? { openedFiltered ? nil : Self.identity(for: object) }

    /// Stops what it’s reading as the tab closes, and takes its changes off the undo manager.
    func close() {
        grid.forgetUndo()
        runTask?.cancel()
        countTask?.cancel()
        detailsTask?.cancel()
        rereadTask?.cancel()
    }

    func makeView(app: AppModel) -> AnyView {
        AnyView(RelationalTableView(model: self))
    }
}

// MARK: - The shared views’ hosts

extension RelationalTableModel: RelationalQueryBuilderHost, RelationalRecordHost, RelationalChangesSubmitting {
    var builderColumns: [RelationalBuilderColumn] {
        (details?.columns ?? []).map { RelationalBuilderColumn(name: $0.name, type: $0.type) }
    }

    var builderTypes: RelationalColumnTypes { columnTypes }
    var builderDialect: any RelationalQueryWriting { dialect ?? RelationalTablePlainSQL() }
    var builderValues: any RelationalValueSemantics { dialect?.values ?? RelationalPlainValues() }
    /// The key columns come along when only some columns are shown, so rows found by their key stay editable.
    var builderAddsKeyColumns: Bool { editing == .full }

    func showAsTable() {
        view = .grid
    }

    var changesTarget: String { dialect?.qualifiedName(object) ?? object.displayName }
    var changesSyntax: any RelationalSyntax { dialect ?? RelationalTablePlainSQL() }
}

extension RelationalTableModel: RelationalExportOffering {
    /// What Export… (⇧⌘X, or the tab’s Export Rows…) offers for the tab: the rows its filter gives (every page, in its
    /// order and with its columns), the rows selected, and with a filter, every row of the table.
    func exportChoices() -> [RelationalExportChoice] {
        let query = ranQuery ?? currentQuery
        let filtered = !query.whereClause.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let total = exactTotal.map { " (\($0.formatted()))" } ?? ""
        var choices = [RelationalExportChoice(filtered ? "The rows the filter gives\(total)" : "Every row of \(object.name)\(total)", exportSource)]
        if let selection = exportSelection {
            choices.append(RelationalExportChoice(RelationalExportSheet.title(for: selection), selection))
        }
        if filtered {
            choices.append(RelationalExportChoice("Every row of \(object.name)", .object(object, nil)))
        }
        return choices
    }

    /// The file’s name: the table’s.
    var exportName: String { object.name }
}

/// SQL that writes nothing, for a table tab whose connection never connected (its dialect is unknown): the builder and
/// the preview then show nothing rather than another kind’s SQL.
nonisolated private struct RelationalTablePlainSQL: RelationalSyntax, RelationalQueryWriting {
    func quoteIdentifier(_ name: String) -> String { name }
    func qualifiedName(_ object: RelationalObjectRef) -> String { object.displayName }
    func stringLiteral(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "''") + "'" }
    func typedLiteral(_ text: String?, type: RelationalColumnType) -> String { text.map(stringLiteral) ?? "NULL" }
    func tokens(in text: String) -> [RelationalToken] { [] }
    func statements(in script: String) -> [SQLStatement] { [] }
    func statement(at location: Int, in script: String) -> SQLStatement? { nil }
    func batches(in script: String) throws -> [RelationalBatch] { [] }
    func batch(at location: Int, in script: String) -> RelationalBatch? { nil }
    func parameterNames(in sql: String) -> [String] { [] }
    func prepare(_ sql: String, values: [String: String?]) -> (sql: String, parameters: [RelationalParameter]) { (sql, []) }
    func changesData(_ sql: String) -> Bool { true }
    func readOnlyRefusal(_ sql: String) -> String? { nil }
    func format(_ sql: String) -> String { sql }
    func clauseProblem(in text: String) -> (message: String, range: NSRange)? { nil }
    func completions(in text: String, cursor: Int, catalog: RelationalCompletionCatalog) -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        (ShellCompletions(range: NSRange(location: cursor, length: 0), items: []), [])
    }

    var conditionOperators: [RelationalConditionOperator] { [.equals, .custom] }
    func pageSQL(_ query: RelationalTableQuery, offset: Int, limit: Int, identity: [String]) -> String { "" }
    func countSQL(_ query: RelationalTableQuery) -> String { "" }
    func selectSQL(_ query: RelationalTableQuery) -> String { "" }
    func whereClause(_ root: RelationalConditionGroup, types: [String: RelationalColumnType]) -> String { "" }
    func orderByClause(_ sort: [RelationalSortColumn]) -> String { "" }
    func selectList(_ columns: [RelationalSelectColumn]) -> [String] { [] }
    func readConditions(_ whereClause: String) -> RelationalConditionGroup { RelationalConditionGroup() }
    func readSort(_ orderBy: String) -> [RelationalSortColumn] { [] }
    func rowChangeStatements(_ changes: RelationalRowChanges, table: RelationalTableDetails, literals: Bool) throws
        -> [(sql: String, parameters: [RelationalParameter])] { [] }
    func insertStatements(into table: RelationalObjectRef, columns: [RelationalColumn], rows: [RelationalRow], rowsPerStatement: Int) -> [String] { [] }
    var transactionVerbs: (begin: String, commit: String, rollback: String) { ("BEGIN", "COMMIT", "ROLLBACK") }
}


private extension String {
    /// The text, or nil when it’s empty.
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
