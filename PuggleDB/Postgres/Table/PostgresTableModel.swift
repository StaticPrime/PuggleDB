import AppKit
import Observation
import PuggleDBKit

/// A table tab: a table's (or a view's) rows a page at a time, filtered and sorted by the filter bar's WHERE and
/// ORDER BY (or the visual query builder, which follows the bar both ways), and edited in place: changes wait in the
/// grid until Submit sends them together, in one transaction.
@Observable
final class PostgresTableModel {
    let relation: PGRelationRef
    let connection: PostgresOpenConnection
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored weak var workspace: PostgresWorkspaceModel?

    // MARK: The table

    /// The table's columns, keys and the rest, once they're read.
    private(set) var details: PGTableDetails?
    private(set) var detailsError: String?

    // MARK: The filter bar

    /// The WHERE condition, without the word WHERE.
    var whereText = "" {
        didSet { if whereText != oldValue { checkFilter() } }
    }
    /// The ORDER BY list, without the words ORDER BY.
    var orderByText = "" {
        didSet { if orderByText != oldValue { checkFilter() } }
    }
    /// What keeps the WHERE or ORDER BY from being sent, and where it is in its text.
    private(set) var whereProblem: PostgresFilterProblem?
    private(set) var orderByProblem: PostgresFilterProblem?

    // MARK: The query builder

    private(set) var builder = PGQueryBuilder()
    var showsBuilder = false
    /// Why the builder couldn't follow the filter bar just now, or nil.
    private(set) var builderNote: String?
    /// The condition whose value field takes the keyboard when it appears: one just dropped in.
    var focusConditionID: UUID?
    @ObservationIgnored private var isWritingBar = false
    @ObservationIgnored private var rereadTask: Task<Void, Never>?

    // MARK: The rows

    let grid = PostgresResultsGridModel()
    private(set) var pagination: Pagination
    /// The query the rows come from: the last one run.
    private(set) var ranQuery: PGTableQuery?
    private(set) var isRunning = false
    private(set) var runError: String?
    /// How long the last page took.
    private(set) var elapsed: Duration?
    /// The rows on the page that came from the server (new rows aside).
    private(set) var pageRowCount = 0
    /// How many rows the query has: exactly, once counted (or when a page shows the last of them), and the
    /// planner's estimate otherwise.
    private(set) var exactTotal: Int?
    private(set) var estimatedTotal: Int?
    private(set) var isCounting = false
    private(set) var isSubmitting = false
    /// A short message about the last change (a submit's result, a failure), shown above the rows.
    var notice: PostgresTableNotice?
    /// The rows as a grid, or one row at a time with its fields listed down.
    var view: PostgresTableViewMode = .grid

    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var countTask: Task<Void, Never>?
    @ObservationIgnored private var estimateTask: Task<Void, Never>?
    @ObservationIgnored private var detailsTask: Task<Void, Never>?

    init(relation: PGRelationRef, connection: PostgresOpenConnection, settings: AppSettings, workspace: PostgresWorkspaceModel?,
         whereClause: String = "") {
        self.relation = relation
        self.connection = connection
        self.settings = settings
        self.workspace = workspace
        pagination = Pagination(pageSize: Pagination.pageSizes.contains(settings.pageSize) ? settings.pageSize : Pagination.defaultPageSize)
        showsBuilder = settings.opensQueryBuilder
        whereText = whereClause
        checkFilter()
        if !whereClause.isEmpty { builder = builder.postgresReading(whereClause: whereClause, orderBy: "") }
        grid.relation = relation
        grid.hostWindow = workspace?.hostWindow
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

    var session: (any PostgresSession)? { connection.session }
    var hostWindow: NSWindow? { workspace?.hostWindow }

    /// What the rows are filtered and sorted by now: the filter bar's text, and the builder's columns.
    var currentQuery: PGTableQuery {
        PGTableQuery(relation: relation, whereClause: whereText, orderBy: orderByText, columns: builder.postgresSelectColumns())
    }

    /// The columns' types by name, for the builder's SQL.
    var columnTypes: [String: PGType] {
        Dictionary((details?.columns ?? []).map { ($0.name, $0.type) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: Opening

    /// Reads the table's structure, then its first page.
    func start() {
        detailsTask?.cancel()
        guard let session else {
            runError = "“\(connection.name)” isn’t connected."
            return
        }
        isRunning = true
        let relation = relation
        detailsTask = Task { [weak self] in
            do {
                let details = try await PostgresCatalog.details(of: relation, session: session)
                guard let self, !Task.isCancelled else { return }
                self.details = details
                detailsError = nil
                isRunning = false
                grid.isEditable = editing.allowsChanges
                grid.allowsDeletingRows = editing == .full
                run()
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                detailsError = OpenConnection.message(error)
                runError = detailsError
                isRunning = false
            }
        }
    }

    // MARK: Editing allowed

    /// What can be changed here, and why not.
    var editing: PostgresTableEditing {
        if connection.isReadOnly {
            return .none("“\(connection.name)” is a read-only connection, so rows can’t be changed from here.")
        }
        guard let details else { return .none("The table’s structure hasn’t been read yet.") }
        switch details.relation.kind {
        case .view:
            return .none("Views show other tables’ rows, so they’re read-only here: change the tables they read instead.")
        case .materializedView:
            return .none("A materialized view keeps its query’s rows, so they can’t be changed: refresh the view instead.")
        case .sequence:
            return .none("A sequence has no rows to change.")
        case .table, .partitionedTable, .foreignTable:
            break
        }
        if details.rowIdentity.isEmpty {
            return .insertOnly("“\(relation.name)” has no primary key, or unique key of columns that can’t be NULL, to find its rows by, "
                + "so rows can be added to it here but not changed or deleted.")
        }
        return .full
    }

    // MARK: Running

    /// Runs the filter bar's WHERE and ORDER BY from the first page. Text with a problem is never sent.
    func run() {
        whenChangesSettled { [weak self] in
            guard let self else { return }
            guard details != nil else { return start() }
            guard whereProblem == nil, orderByProblem == nil else {
                notice = PostgresTableNotice(text: "Nothing was sent: the filter bar has a mistake (it’s underlined). Fix it, then run again.", isError: true)
                return
            }
            pagination.pageIndex = 0
            exactTotal = nil
            estimatedTotal = nil
            load(newQuery: true)
        }
    }

    /// Reads the page again, where it is.
    func refresh() {
        whenChangesSettled { [weak self] in
            guard let self else { return }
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
        guard !isRunning, ranQuery != nil else { return false }
        if let exactTotal { return pagination.offset + pageRowCount < exactTotal }
        return pageRowCount >= pagination.pageSize
    }
    /// Last Page counts the rows first, when they haven't been.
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

    func setPageSize(_ size: Int) {
        guard size != pagination.pageSize else { return }
        whenChangesSettled { [weak self] in
            guard let self else { return }
            pagination = pagination.resized(to: size)
            if ranQuery != nil { load(newQuery: false, query: ranQuery) }
        }
    }

    /// Stops the page that's being read.
    func stop() {
        runTask?.cancel()
        runTask = nil
        isRunning = false
    }

    func close() {
        grid.forgetUndo()
        runTask?.cancel()
        countTask?.cancel()
        estimateTask?.cancel()
        detailsTask?.cancel()
        rereadTask?.cancel()
    }

    private func load(newQuery: Bool, query: PGTableQuery? = nil) {
        guard let session else {
            runError = "“\(connection.name)” isn’t connected."
            return
        }
        let query = query ?? currentQuery
        let identity = editing == .full ? details?.rowIdentity ?? [] : []
        let sql = query.pageSQL(offset: pagination.offset, limit: pagination.pageSize, identity: identity)
        let database = relation.database
        let timeout = settings.queryTimeoutSeconds > 0 ? Duration.seconds(settings.queryTimeoutSeconds) : nil
        let knownTypes = columnTypes
        runTask?.cancel()
        isRunning = true
        runError = nil
        notice = nil
        runTask = Task { [weak self] in
            let clock = ContinuousClock()
            let started = clock.now
            do {
                let result = try await session.execute(sql, parameters: [], in: database, options: PGExecuteOptions(timeout: timeout)).last ?? PGResult()
                let elapsed = clock.now - started
                let unknown = Set(result.columns.filter { knownTypes[$0.name] == nil && PGType.builtin($0.typeOID) == nil }.map(\.typeOID))
                let types = unknown.isEmpty ? [:] : (try? await PostgresCatalog.types(oids: unknown, database: database, session: session)) ?? [:]
                guard let self, !Task.isCancelled else { return }
                showPage(result, types: types, query: query, elapsed: elapsed)
                if newQuery { estimate(query) }
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                runError = OpenConnection.message(error)
                isRunning = false
                ranQuery = query
                pageRowCount = 0
                grid.clear()
            }
        }
    }

    private func showPage(_ result: PGResult, types: [UInt32: PGType], query: PGTableQuery, elapsed: Duration) {
        ranQuery = query
        isRunning = false
        self.elapsed = elapsed
        pageRowCount = result.rows.count
        grid.show(columns: gridColumns(for: result.columns, types: types), rows: result.rows, rowNumberOffset: pagination.offset)
        grid.sortIndicators = Self.sorts(in: query.orderBy).filter { !$0.isExpression }.map { PostgresGridSort(column: $0.column, ascending: $0.ascending) }
        // A page that isn't full is the last one: the count is known.
        if result.rows.count < pagination.pageSize, result.rows.count > 0 || pagination.pageIndex == 0 {
            exactTotal = pagination.offset + result.rows.count
        }
    }

    /// The grid's columns: the page's columns with what the table says of each (keys, defaults, what can be edited).
    private func gridColumns(for columns: [PGColumn], types: [UInt32: PGType]) -> [PostgresGridColumn] {
        let editing = editing
        let identity = Set(details?.rowIdentity ?? [])
        let infos = Dictionary((details?.columns ?? []).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let foreignKeys = (details?.constraints ?? []).filter { $0.kind == .foreignKey }
        return columns.map { column in
            guard let info = infos[column.name] else {
                return PostgresGridColumn(column: column, type: PostgresResultsGridModel.type(of: column, types: types))
            }
            var resultColumn = column
            resultColumn.typeName = info.type.name
            var gridColumn = PostgresGridColumn(column: resultColumn, type: info.type)
            gridColumn.isPrimaryKey = info.isPrimaryKey || identity.contains(info.name)
            gridColumn.foreignKey = info.references ?? foreignKeys.first { $0.columns.contains(info.name) }?.foreignKey
            gridColumn.isNullable = info.isNullable
            gridColumn.comment = info.comment
            if let generated = info.generatedExpression {
                gridColumn.defaultDescription = "generated: " + generated
            } else if info.identity != .none {
                gridColumn.defaultDescription = info.identity == .always ? "the next identity value (GENERATED ALWAYS)" : "the next identity value"
            } else {
                gridColumn.defaultDescription = info.defaultExpression
            }
            let writable = info.generatedExpression == nil && info.identity != .always
            gridColumn.isEditable = editing == .full && writable
            gridColumn.isEditableInNewRows = editing.allowsChanges && writable
            return gridColumn
        }
    }

    /// The planner's estimate of the rows the query has: the table's own for every row, EXPLAIN's for a WHERE.
    private func estimate(_ query: PGTableQuery) {
        estimateTask?.cancel()
        guard exactTotal == nil, let session else { return }
        let condition = query.whereClause.trimmingCharacters(in: .whitespacesAndNewlines)
        if condition.isEmpty, let rows = details?.relation.estimatedRows, rows >= 0, details?.relation.kind != .partitionedTable {
            estimatedTotal = Int(rows)
            return
        }
        let sql = PGExplainPlan.explainSQL(for: PGTableQuery(relation: relation, whereClause: query.whereClause).selectSQL, analyze: false, buffers: false)
        let database = relation.database
        estimateTask = Task { [weak self] in
            guard let result = try? await session.query(sql, in: database), let json = result.rows.first?.first ?? nil,
                  let plan = try? PGExplainPlan.parse(json: json) else { return }
            guard let self, !Task.isCancelled else { return }
            estimatedTotal = Int(plan.root.planRows.rounded())
        }
    }

    /// Counts the query's rows exactly (within the query time limit), then does `then`.
    func countRows(then: (() -> Void)? = nil) {
        guard let session else { return }
        let query = ranQuery ?? currentQuery
        guard query.problems().whereProblem == nil else { return }
        countTask?.cancel()
        isCounting = true
        let database = relation.database
        let seconds = settings.queryTimeoutSeconds > 0 ? settings.queryTimeoutSeconds : 60
        countTask = Task { [weak self] in
            do {
                let result = try await session.execute(query.countSQL, parameters: [], in: database, options: PGExecuteOptions(timeout: .seconds(seconds))).last
                guard let self, !Task.isCancelled else { return }
                isCounting = false
                if let text = result?.rows.first?.first ?? nil, let total = Int(text) {
                    exactTotal = total
                    then?()
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                isCounting = false
                let timedOut = (error as? PGError)?.code == "57014"
                notice = PostgresTableNotice(text: timedOut ? "Counting took longer than \(seconds) seconds, so it was stopped."
                                                            : "The rows couldn’t be counted: " + OpenConnection.message(error), isError: true)
            }
        }
    }

    /// "1–500 of ~12,345", "1–40 of 40", "No rows".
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

    /// A header clicked: the ORDER BY sorts by its column (the other way, when it's sorted by it already), or, with
    /// ⇧, sorts by it after the columns it's sorted by. The rows run again.
    func sort(_ request: PostgresGridSortRequest) {
        guard grid.columns.indices.contains(request.column) else { return }
        whenChangesSettled { [weak self] in self?.sortNow(request) }
    }

    private func sortNow(_ request: PostgresGridSortRequest) {
        guard grid.columns.indices.contains(request.column) else { return }
        let name = grid.columns[request.column].name
        var sorts = Self.sorts(in: orderByText)
        let current = sorts.first { !$0.isExpression && $0.column == name }
        let isFirst = sorts.first.map { !$0.isExpression && $0.column == name } ?? false
        let ascending = request.ascending ?? ((request.adding || isFirst) ? !(current?.ascending ?? false) : true)
        if request.adding {
            if let index = sorts.firstIndex(where: { !$0.isExpression && $0.column == name }) {
                sorts[index].ascending = ascending
            } else {
                sorts.append(PGSortColumn(column: name, ascending: ascending))
            }
        } else {
            sorts = [PGSortColumn(id: current?.id ?? UUID(), column: name, ascending: ascending)]
        }
        orderByText = PGQueryBuilder(sort: sorts).postgresOrderByClause()
        readBarIntoBuilder()
        run()
    }

    /// The columns an ORDER BY sorts by.
    static func sorts(in orderBy: String) -> [PGSortColumn] {
        PGQueryBuilder().postgresReading(whereClause: "", orderBy: orderBy).sort
    }

    /// Reverse Sort: every column sorted ascending descends, and every one descending ascends; the rows run again.
    func reverseSort() {
        guard !Self.sorts(in: orderByText).isEmpty else { return }
        whenChangesSettled { [weak self] in
            guard let self else { return }
            var sorts = Self.sorts(in: orderByText)
            for index in sorts.indices { sorts[index].ascending.toggle() }
            orderByText = PGQueryBuilder(sort: sorts).postgresOrderByClause()
            readBarIntoBuilder()
            run()
        }
    }

    // MARK: The filter bar and the builder

    private func checkFilter() {
        let problems = PGTableQuery(relation: relation, whereClause: whereText, orderBy: orderByText).problems()
        whereProblem = problems.whereProblem.map { PostgresFilterProblem(message: $0.0, range: $0.1) }
        orderByProblem = problems.orderByProblem.map { PostgresFilterProblem(message: $0.0, range: $0.1) }
    }

    /// Changes the builder and writes its WHERE and ORDER BY into the filter bar at once.
    func editBuilder(_ change: (inout PGQueryBuilder) -> Void) {
        change(&builder)
        builderNote = nil
        isWritingBar = true
        defer { isWritingBar = false }
        whereText = builder.whereClause(types: columnTypes)
        orderByText = builder.postgresOrderByClause()
    }

    /// The filter bar's text changed (someone typed in it): the builder follows once typing pauses.
    func barEdited() {
        guard !isWritingBar else { return }
        rereadTask?.cancel()
        rereadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self?.readBarIntoBuilder()
        }
    }

    /// Reads the filter bar into the builder's rows, keeping the rows that didn't change and those switched off.
    /// Returns false when the bar's text has a problem (the builder then stays as it was, with a note).
    @discardableResult
    func readBarIntoBuilder() -> Bool {
        rereadTask?.cancel()
        if whereProblem != nil || orderByProblem != nil {
            let part = whereProblem != nil ? "WHERE" : "ORDER BY"
            builderNote = "The \(part) in the filter bar has a mistake, so the builder shows it as it was before. Fix it, or change something here to replace it."
            return false
        }
        builder = builder.postgresReading(whereClause: whereText, orderBy: orderByText)
        builderNote = nil
        return true
    }

    /// Clear: empties the WHERE, the ORDER BY and the builder.
    func clearFilter() {
        editBuilder { $0.clear() }
    }

    /// Shows or hides the builder, reading the bar into it first when it's empty.
    func toggleBuilder() {
        if !showsBuilder, builder.isEmpty { readBarIntoBuilder() }
        showsBuilder.toggle()
    }

    /// Adds an empty condition to a group, ready to have its column chosen.
    func addEmptyCondition(to groupID: UUID) {
        let condition = PGCondition(column: "", op: .equals, values: [])
        editBuilder { $0.add(condition, to: groupID) }
        focusConditionID = condition.id
    }

    // MARK: Dropping on the builder

    /// Something dropped on the builder: a column (with a cell's value) becomes a condition, a sort or a shown column,
    /// or takes over the condition it's dropped on; an item already in the builder moves.
    func drop(_ parts: [PostgresBuilderPart], on target: PostgresBuilderDropTarget) {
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

    func drop(_ part: PostgresBuilderPart, on target: PostgresBuilderDropTarget) {
        switch part {
        case .column(let drag):
            if let from = drag.relation, from != relation {
                builderNote = "“\(drag.column)” is a column of \(from.qualifiedName), not of \(relation.qualifiedName)."
                return
            }
            if let details, !details.columns.contains(where: { $0.name == drag.column }) {
                builderNote = "\(relation.qualifiedName) has no column “\(drag.column)”."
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
                    let to = min(max(0, (position ?? builder.sort.count + 1) > index ? (position ?? builder.sort.count + 1) - 1 : position ?? 0), builder.sort.count)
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
                    let to = min(max(0, (position ?? builder.columns.count + 1) > index ? (position ?? builder.columns.count + 1) - 1 : position ?? 0), builder.columns.count)
                    builder.columns.insert(item, at: to)
                }
            } else {
                dropColumn(builder.columns[index].column, value: nil, on: target)
            }
        }
    }

    /// A position counted as if the item being moved were already gone from its group.
    private static func adjusted(_ index: Int, moving id: UUID, in group: UUID, builder: PGQueryBuilder) -> Int {
        guard let location = builder.location(of: id), location.group == group, location.index < index else { return index }
        return index - 1
    }

    /// A column dropped: with a cell's value it's `column = value` (IS NULL for NULL), without one a condition on the
    /// column waiting for its value.
    private func dropColumn(_ column: String, value: String??, on target: PostgresBuilderDropTarget) {
        let type = columnTypes[column]
        switch target {
        case .onto(let conditionID, _, _):
            editBuilder { builder in
                builder.dropColumn(column, value: value ?? nil, type: type, onto: conditionID)
                if case .some(.none) = value {
                    builder.updateCondition(conditionID) { condition in
                        condition.op = .isNull
                        condition.values = []
                    }
                }
            }
            focusConditionID = conditionID
        case .before, .end:
            let condition: PGCondition = switch value {
            case .some(.some(let text)): PGCondition(column: column, op: .equals, values: [text])
            case .some(.none): PGCondition(column: column, op: .isNull)
            case .none: PGCondition(column: column, op: .equals, values: [])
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
                    let to = min(max(0, (index ?? builder.columns.count + 1) > existing ? (index ?? builder.columns.count + 1) - 1 : index ?? 0), builder.columns.count)
                    builder.columns.insert(item, at: to)
                } else {
                    builder.columns.insert(PGSelectColumn(column: column), at: min(max(0, index ?? builder.columns.count), builder.columns.count))
                }
            }
        }
    }

    /// Adds the selected cell (its column and value) to the builder as a condition, opening the builder.
    func addSelectionToQuery() {
        guard let (row, column) = grid.selectedCells.first, let drag = grid.drag(row: row, column: column) else { return }
        if !showsBuilder {
            if builder.isEmpty { readBarIntoBuilder() }
            showsBuilder = true
        }
        drop(.column(drag), on: .end(group: builder.root.id))
    }

    /// Filters by the selected cell's value: `column = value` (IS NULL for NULL) becomes the WHERE, and the rows run.
    func filterBySelection() {
        guard let (row, column) = grid.selectedCells.first, grid.columns.indices.contains(column) else { return }
        let name = PostgresSQL.quoteIdentifier(grid.columns[column].name)
        let condition = grid.value(row: row, column: column).map { name + " = " + PGValues.literal($0) } ?? name + " IS NULL"
        whenChangesSettled { [weak self] in
            guard let self else { return }
            whereText = condition
            readBarIntoBuilder()
            run()
        }
    }

    // MARK: Changing rows

    /// Adds a new row (every cell at its default), selects it, and starts typing into its first cell that takes a
    /// value.
    func addRow() {
        guard editing.allowsChanges, !grid.columns.isEmpty else { return }
        view = .grid
        let row = grid.addRow()
        if let column = grid.focusedColumn { grid.beginEditing(row: row, column: column) }
    }

    func duplicateSelectedRows() {
        guard editing.allowsChanges else { return }
        grid.duplicate(rows: grid.selectedRows)
    }

    func deleteSelectedRows() {
        guard editing.allowsChanges else { return }
        grid.delete(rows: grid.selectedRows)
    }

    func setSelectionToNull() {
        for (row, column) in grid.selectedCells where grid.canEdit(row: row, column: column) {
            if let problem = grid.setValue(nil, row: row, column: column) {
                notice = PostgresTableNotice(text: problem, isError: true)
                return
            }
        }
    }

    func setSelectionToDefault() {
        for (row, column) in grid.selectedCells { grid.setDefault(row: row, column: column) }
    }

    func editSelectedValue() {
        guard let (row, column) = grid.selectedCells.first else { return }
        grid.openValueEditor(row: row, column: column)
    }

    var hasChanges: Bool { grid.hasChanges }

    /// Drops the changes waiting.
    func revert() {
        grid.revertChanges()
        notice = nil
    }

    /// The statements a submit sends, one row's change each, in the order they're sent: deletes, updates, inserts.
    func plannedStatements() throws -> [PostgresRowStatement] {
        guard let details else { return [] }
        let identity = details.rowIdentity
        var deletes: [PostgresRowStatement] = []
        var updates: [PostgresRowStatement] = []
        var inserts: [PostgresRowStatement] = []
        for (index, row) in grid.rows.enumerated() where row.hasChanges {
            var changes = PGRowChanges()
            if row.isNew {
                if row.isDeleted { continue }
                var values: [String: String?] = [:]
                for column in row.edited where grid.columns.indices.contains(column) { values[grid.columns[column].name] = row.value(column) }
                changes.inserts = [values]
                changes.insertDefaults = [Set(row.defaults.compactMap { grid.columns.indices.contains($0) ? grid.columns[$0].name : nil })]
            } else {
                let key = try rowKey(row, identity: identity)
                if row.isDeleted {
                    changes.deletes = [key]
                } else {
                    var edits: [String: String?] = [:]
                    for column in row.edited where grid.columns.indices.contains(column) { edits[grid.columns[column].name] = row.value(column) }
                    changes.updates = [key: edits]
                }
            }
            for statement in try changes.statements(for: details) {
                let kind: PostgresRowStatement.Kind = row.isNew ? .insert : row.isDeleted ? .delete : .update
                let planned = PostgresRowStatement(row: index, kind: kind, sql: statement.sql, parameters: statement.parameters)
                switch kind {
                case .delete: deletes.append(planned)
                case .update: updates.append(planned)
                case .insert: inserts.append(planned)
                }
            }
        }
        return deletes + updates + inserts
    }

    /// A row as it was read: its identity columns' values, to find it by.
    private func rowKey(_ row: PostgresGridRow, identity: [String]) throws -> PGRowChanges.RowKey {
        var values: [String: String?] = [:]
        for name in identity {
            guard let column = grid.columnIndex(named: name), let original = row.original else {
                throw DatabaseError.invalidWrite(message: "The page doesn’t have the “\(name)” column to find its rows by, so nothing was changed.")
            }
            values[name] = original.indices.contains(column) ? original[column] : nil
        }
        return PGRowChanges.RowKey(values: values)
    }

    /// Why the changes can't be sent as they are: a new row without a value its column needs.
    func changesProblem() -> String? {
        guard let details else { return nil }
        let infos = Dictionary(details.columns.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        for (index, row) in grid.rows.enumerated() where row.isNew && !row.isDeleted {
            for column in row.defaults.sorted() where grid.columns.indices.contains(column) {
                guard let info = infos[grid.columns[column].name] else { continue }
                if !info.mayBeOmitted {
                    let number = index - pageRowCount + 1
                    return "New row \(number) needs a value for “\(info.name)”, which can’t be NULL and has no default."
                }
            }
        }
        return nil
    }

    /// Sends every change in one transaction on one connection: deletes, updates, then inserts. Each UPDATE and DELETE
    /// must touch exactly one row, or the whole transaction is rolled back. The rows the server returns (`RETURNING
    /// *`) replace the edited ones. Returns whether everything was saved.
    @discardableResult
    func submit() async -> Bool {
        guard grid.hasChanges, !isSubmitting, let session else { return false }
        if let problem = changesProblem() {
            notice = PostgresTableNotice(text: problem + " Nothing was sent.", isError: true)
            return false
        }
        let planned: [PostgresRowStatement]
        do {
            planned = try plannedStatements()
        } catch {
            notice = PostgresTableNotice(text: OpenConnection.message(error), isError: true)
            return false
        }
        guard !planned.isEmpty else {
            grid.applySubmitted([:])
            return true
        }
        isSubmitting = true
        defer { isSubmitting = false }
        do {
            let results = try await Self.runInTransaction(planned, database: relation.database, session: session)
            var applied: [Int: PGRow?] = [:]
            var counts = (updated: 0, added: 0, deleted: 0)
            for (statement, result) in zip(planned, results) {
                switch statement.kind {
                case .delete:
                    applied[statement.row] = .some(nil)
                    counts.deleted += 1
                case .update, .insert:
                    let current = grid.rows[statement.row].values
                    let stored = result.rows.first.map { grid.values(from: result, row: $0, current: current) } ?? current
                    applied[statement.row] = .some(stored)
                    if statement.kind == .update { counts.updated += 1 } else { counts.added += 1 }
                }
            }
            grid.applySubmitted(applied)
            pageRowCount += counts.added - counts.deleted
            if let total = exactTotal { exactTotal = total + counts.added - counts.deleted }
            if let total = estimatedTotal { estimatedTotal = max(0, total + counts.added - counts.deleted) }
            notice = PostgresTableNotice(text: Self.summary(counts), isError: false)
            return true
        } catch let failure as PostgresSubmitFailure {
            notice = PostgresTableNotice(text: failure.message(rowNumber: rowNumber(of: planned[failure.position])), isError: true)
            return false
        } catch {
            notice = PostgresTableNotice(text: "Nothing was saved: " + OpenConnection.message(error), isError: true)
            return false
        }
    }

    private func rowNumber(of statement: PostgresRowStatement) -> String {
        statement.kind == .insert ? "New row \(statement.row - pageRowCount + 1)" : "Row \(pagination.offset + statement.row + 1)"
    }

    private static func summary(_ counts: (updated: Int, added: Int, deleted: Int)) -> String {
        var parts: [String] = []
        if counts.updated > 0 { parts.append(counts.updated == 1 ? "1 row changed" : "\(counts.updated) rows changed") }
        if counts.added > 0 { parts.append(counts.added == 1 ? "1 row added" : "\(counts.added) rows added") }
        if counts.deleted > 0 { parts.append(counts.deleted == 1 ? "1 row deleted" : "\(counts.deleted) rows deleted") }
        return parts.isEmpty ? "Nothing needed saving." : parts.joined(separator: ", ") + "."
    }

    /// Runs the statements in a transaction on one pooled connection, and commits them only when every UPDATE and
    /// DELETE touched one row; otherwise rolls back and says which statement it was.
    nonisolated static func runInTransaction(_ statements: [PostgresRowStatement], database: String,
                                             session: any PostgresSession) async throws -> [PGResult] {
        try await session.withConnection(to: database) { connection in
            _ = try await connection.execute("BEGIN")
            var results: [PGResult] = []
            for (position, statement) in statements.enumerated() {
                do {
                    let result = try await connection.query(statement.sql, parameters: statement.parameters)
                    if statement.kind != .insert, result.rowCount != 1 {
                        throw PostgresSubmitFailure(position: position, reason: .rowCount(result.rowCount ?? 0, statement.kind))
                    }
                    results.append(result)
                } catch {
                    _ = try? await connection.execute("ROLLBACK")
                    if let failure = error as? PostgresSubmitFailure { throw failure }
                    throw PostgresSubmitFailure(position: position, reason: .server(PostgresSubmitFailure.text(of: error)))
                }
            }
            do {
                _ = try await connection.execute("COMMIT")
            } catch {
                _ = try? await connection.execute("ROLLBACK")
                throw error
            }
            return results
        }
    }

    /// The changes as SQL to read: BEGIN, each statement with its values written in, COMMIT ("" for none).
    func previewSQL() throws -> String {
        guard let details else { return "" }
        var changes = PGRowChanges()
        for row in grid.rows where row.hasChanges {
            if row.isNew {
                var values: [String: String?] = [:]
                for column in row.edited where grid.columns.indices.contains(column) { values[grid.columns[column].name] = row.value(column) }
                changes.inserts.append(values)
                changes.insertDefaults.append(Set(row.defaults.compactMap { grid.columns.indices.contains($0) ? grid.columns[$0].name : nil }))
            } else {
                let key = try rowKey(row, identity: details.rowIdentity)
                if row.isDeleted {
                    changes.deletes.insert(key)
                } else {
                    var edits: [String: String?] = [:]
                    for column in row.edited where grid.columns.indices.contains(column) { edits[grid.columns[column].name] = row.value(column) }
                    changes.updates[key] = edits
                }
            }
        }
        return try changes.previewSQL(for: details)
    }

    /// Asks what to do with the changes waiting before something that would drop them (another page, running
    /// again): submit them, discard them, or stay. Without changes, `action` runs at once.
    func whenChangesSettled(_ action: @escaping () -> Void) {
        guard grid.hasChanges else { return action() }
        let alert = NSAlert()
        alert.messageText = "Submit the changes to \(relation.name) first?"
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
    func confirmClosing(_ close: @escaping () -> Void) {
        guard grid.hasChanges else { return close() }
        let alert = NSAlert()
        alert.messageText = "Close \(relation.name) without submitting its changes?"
        alert.informativeText = "\(grid.changedRowCount == 1 ? "A row has" : "\(grid.changedRowCount) rows have") changes that haven’t been submitted. They’re lost when the tab closes."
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
        if let window = hostWindow { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
    }

    // MARK: Foreign keys

    /// The foreign key the focused cell is in, as a WHERE on the table it points at, from the selected row's values;
    /// nil when the cell isn't in one, or a value is NULL (then it points at nothing).
    func referencedRow() -> (table: PGRelationRef, whereClause: String)? {
        guard let details, let row = grid.selectedRow, let column = grid.focusedColumn, grid.columns.indices.contains(column) else { return nil }
        let name = grid.columns[column].name
        let constraint = details.constraints.first { $0.kind == .foreignKey && $0.columns.contains(name) && $0.foreignKey != nil }
        let target = constraint?.foreignKey ?? details.columns.first { $0.name == name }?.references
        guard let target else { return nil }
        let local = constraint?.columns ?? [name]
        guard local.count == target.columns.count else { return nil }
        var conditions: [String] = []
        for (localName, remoteName) in zip(local, target.columns) {
            guard let index = grid.columnIndex(named: localName), let value = grid.value(row: row, column: index) else { return nil }
            conditions.append(PostgresSQL.quoteIdentifier(remoteName) + " = " + PGValues.literal(value))
        }
        return (target.table, conditions.joined(separator: " AND "))
    }

    /// Opens the row the focused cell's foreign key points at, in a tab of its table filtered to it.
    func goToReferencedRow() {
        guard let (table, condition) = referencedRow() else { return }
        workspace?.openTable(table, in: connection, whereClause: condition)
    }

    /// The foreign keys pointing at this table, each with a WHERE on its table that finds the selected row's
    /// references; nil for a key whose referenced columns the page doesn't have or the row has NULL in.
    func referencingRows() -> [(reference: PGConstraintReference, whereClause: String?)] {
        guard let details else { return [] }
        let row = grid.selectedRow
        return details.referencedBy.map { reference in
            guard let row else { return (reference, nil) }
            var conditions: [String] = []
            for (theirs, ours) in zip(reference.columns, reference.referencedColumns) {
                guard let index = grid.columnIndex(named: ours), let value = grid.value(row: row, column: index), !grid.rows[row].isNew else {
                    return (reference, nil)
                }
                conditions.append(PostgresSQL.quoteIdentifier(theirs) + " = " + PGValues.literal(value))
            }
            return (reference, conditions.joined(separator: " AND "))
        }
    }

    /// Opens the rows of another table whose foreign key points at the selected row.
    func openReferencingRows(_ reference: PGConstraintReference) {
        guard let match = referencingRows().first(where: { $0.reference == reference }), let condition = match.whereClause else { return }
        workspace?.openTable(reference.table, in: connection, whereClause: condition)
    }

    /// "order_items (order_id)", for menus.
    static func title(of reference: PGConstraintReference, from schema: String) -> String {
        let table = reference.table.schema == schema ? reference.table.name : reference.table.schema + "." + reference.table.name
        return table + " (" + reference.columns.joined(separator: ", ") + ")"
    }

    // MARK: Elsewhere

    /// Opens the query in a SQL console on the table's database, ready to run.
    func openInConsole() {
        let query = whereProblem == nil && orderByProblem == nil ? currentQuery : (ranQuery ?? PGTableQuery(relation: relation))
        workspace?.openConsole(in: connection, database: relation.database, script: query.selectSQL + ";")
    }

    func showPreview() {
        PostgresChangesPreview.show(for: self, over: hostWindow)
    }

    // MARK: Menus

    /// The table tab's items in a cell's context menu.
    private func cellMenuItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        let editing = editing
        if editing.allowsChanges {
            items.append(PostgresMenuAction.item("Add Row") { [weak self] in self?.addRow() })
            let count = grid.selectedRows.count
            items.append(PostgresMenuAction.item(count > 1 ? "Duplicate \(count) Rows" : "Duplicate Row") { [weak self] in self?.duplicateSelectedRows() })
            let deletable = grid.selectedRows.filteredIndexSet { grid.rows.indices.contains($0) && (editing == .full || grid.rows[$0].isNew) }
            let restoring = !deletable.isEmpty && deletable.allSatisfy { grid.rows[$0].isDeleted }
            let deleteTitle = restoring ? (count > 1 ? "Keep \(count) Rows" : "Keep Row") : (count > 1 ? "Delete \(count) Rows" : "Delete Row")
            items.append(PostgresMenuAction.item(deleteTitle, enabled: !deletable.isEmpty) { [weak self] in self?.deleteSelectedRows() })
            items.append(.separator())
        }
        if let (row, column) = grid.selectedCells.first, grid.columns.indices.contains(column) {
            let name = grid.columns[column].name
            let value = grid.value(row: row, column: column)
            let isDefault = grid.rows[row].isNew && grid.rows[row].defaults.contains(column)
            if !isDefault {
                let shown = value.map { PGValues.display($0, type: grid.columns[column].type, limit: 24) } ?? "NULL"
                items.append(PostgresMenuAction.item(value == nil ? "Filter: \(name) IS NULL" : "Filter: \(name) = \(shown)") { [weak self] in
                    self?.filterBySelection()
                })
                items.append(PostgresMenuAction.item("Add to the Query Builder") { [weak self] in self?.addSelectionToQuery() })
            }
            if let (table, _) = referencedRow() {
                items.append(PostgresMenuAction.item("Go to Referenced Row in \(table.name)") { [weak self] in self?.goToReferencedRow() })
            }
        }
        let references = referencingRows()
        if !references.isEmpty {
            let parent = NSMenuItem(title: "Rows Referencing This", action: nil, keyEquivalent: "")
            let menu = NSMenu(title: "Rows Referencing This")
            for (reference, condition) in references {
                menu.addItem(PostgresMenuAction.item(Self.title(of: reference, from: relation.schema), enabled: condition != nil) { [weak self] in
                    self?.openReferencingRows(reference)
                })
            }
            parent.submenu = menu
            items.append(parent)
        }
        items.append(.separator())
        items.append(PostgresMenuAction.item(view == .record ? "Show as Table" : "Show Record") { [weak self] in
            guard let self else { return }
            view = view == .record ? .grid : .record
        })
        items.append(PostgresMenuAction.item("Refresh") { [weak self] in self?.refresh() })
        return items
    }

    /// The table tab's items in a header's context menu.
    private func headerMenuItems(_ column: Int) -> [NSMenuItem] {
        guard grid.columns.indices.contains(column) else { return [] }
        let name = grid.columns[column].name
        return [
            PostgresMenuAction.item("Add “\(name)” to the Query") { [weak self] in
                guard let self else { return }
                if !showsBuilder {
                    if builder.isEmpty { readBarIntoBuilder() }
                    showsBuilder = true
                }
                drop(.column(PostgresColumnDrag(column: name, relation: relation)), on: .end(group: builder.root.id))
            },
            PostgresMenuAction.item("Add “\(name)” to the Columns Shown") { [weak self] in
                guard let self else { return }
                if !showsBuilder {
                    if builder.isEmpty { readBarIntoBuilder() }
                    showsBuilder = true
                }
                drop(.column(PostgresColumnDrag(column: name, relation: relation)), on: .columns(nil))
            },
        ]
    }
}

extension PostgresTableModel: Hashable {
    static func == (lhs: PostgresTableModel, rhs: PostgresTableModel) -> Bool { lhs === rhs }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

// MARK: - Supporting types

/// What a table tab lets change.
enum PostgresTableEditing: Equatable {
    /// Rows can be changed, added and deleted.
    case full
    /// Rows can only be added (the table has no row identity), and why.
    case insertOnly(String)
    /// Nothing can be changed, and why.
    case none(String)

    var allowsChanges: Bool {
        if case .none = self { return false }
        return true
    }

    var reason: String? {
        switch self {
        case .full: nil
        case .insertOnly(let reason), .none(let reason): reason
        }
    }
}

enum PostgresTableViewMode: Hashable {
    case grid, record
}

struct PostgresTableNotice: Equatable {
    var text: String
    var isError: Bool
}

/// Something in the filter bar that keeps it from being sent, and where.
struct PostgresFilterProblem: Equatable {
    var message: String
    var range: NSRange
}

/// One statement of a submit: the row (its index in the grid) it changes, and how.
nonisolated struct PostgresRowStatement: Sendable {
    enum Kind: Sendable {
        case delete, update, insert
    }

    var row: Int
    var kind: Kind
    var sql: String
    var parameters: [String?]
}

/// Why a submit was rolled back: the statement (its position) the server refused, or one that didn't touch exactly
/// one row.
nonisolated struct PostgresSubmitFailure: Error {
    enum Reason: Sendable {
        case server(String)
        case rowCount(Int, PostgresRowStatement.Kind)
    }

    var position: Int
    var reason: Reason

    /// An error's sentence.
    static func text(of error: any Error) -> String {
        if let error = error as? LocalizedError, let description = error.errorDescription { return description }
        return error.localizedDescription
    }

    func message(rowNumber: String) -> String {
        switch reason {
        case .server(let text):
            return "Nothing was saved. \(rowNumber): \(text)"
        case .rowCount(let count, let kind):
            let verb = kind == .delete ? "deleted" : "changed"
            if count == 0 {
                return "Nothing was saved. \(rowNumber) wasn’t found: it may have been changed or deleted since the page was read. Refresh, then try again."
            }
            return "Nothing was saved. \(rowNumber) would have \(verb) \(count) rows rather than one, so the changes were rolled back."
        }
    }
}

/// Something that goes onto the builder.
enum PostgresBuilderPart {
    /// A column from a header, a cell (with its value) or the explorer.
    case column(PostgresColumnDrag)
    /// A condition or group already in the builder.
    case item(UUID)
    /// A sort column already in the builder.
    case sort(UUID)
    /// A shown column already in the builder.
    case selectColumn(UUID)
}

/// Where something is dropped in the builder.
enum PostgresBuilderDropTarget: Equatable {
    /// Before the item at `index` in a group.
    case before(group: UUID, index: Int)
    /// Onto a condition: a column takes it over (a cell's value too, when it has none); a moved item goes before it.
    case onto(condition: UUID, group: UUID, index: Int)
    /// At the end of a group.
    case end(group: UUID)
    /// In the ORDER BY, before the sort at an index (nil: at the end).
    case sort(Int?)
    /// In the columns shown, before the one at an index (nil: at the end).
    case columns(Int?)
}

/// A menu item that runs a closure: for the context menus the table tab adds to the grid's.
@MainActor
final class PostgresMenuAction: NSObject {
    private let action: () -> Void

    private init(_ action: @escaping () -> Void) {
        self.action = action
    }

    @objc private func perform(_ sender: Any?) { action() }

    static func item(_ title: String, enabled: Bool = true, action: @escaping () -> Void) -> NSMenuItem {
        let target = PostgresMenuAction(action)
        let item = NSMenuItem(title: title, action: enabled ? #selector(perform(_:)) : nil, keyEquivalent: "")
        item.target = target
        item.representedObject = target
        item.isEnabled = enabled
        return item
    }
}
