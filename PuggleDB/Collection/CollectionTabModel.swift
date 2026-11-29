import AppKit
import Observation
import PuggleDBKit

/// One collection tab: its query (the query bar and the visual query builder), the page of results it shows, the
/// count, and every change made to documents from it.
@Observable
final class CollectionTabModel {
    let namespace: CollectionNamespace
    let connection: OpenConnection
    let session: any MongoSession
    private let settings: AppSettings

    /// The query bar's text: query, projection, sort, skip and limit.
    var query = QueryText()
    /// Parse errors in the query bar, shown under each field.
    private(set) var queryErrors: QueryTextError?
    /// The visual query builder's contents.
    var builder = QueryBuilder()
    var showsBuilder = false
    var view: ResultView
    private(set) var pagination: Pagination
    /// Where the results come from: the query bar's find (the usual), an aggregation (the aggregation editor's output
    /// and stage panels, a shell's aggregate), or documents handed over as they are (a shell statement's value). Only
    /// a find's documents can be edited.
    enum Source: Equatable {
        case find
        case aggregation([BSONDocument], AggregateOptions)
        case documents([BSONDocument])

        var isFind: Bool { self == .find }
    }

    private(set) var source: Source = .find
    /// The query the results come from: the last one run (an empty one for an aggregation or documents).
    private(set) var spec: QuerySpec?
    private(set) var page: DocumentPage?
    private(set) var isRunning = false
    /// Why the last query failed.
    private(set) var runError: String?
    private(set) var count: ResultCount?
    /// Where the Table View is: the documents' top level, or a field stepped into.
    var tableScope = TableScope()
    /// A short message about the last change (a write's result or failure), shown above the results.
    var notice: Notice?
    /// Bumped each time the results change, so the views reload.
    private(set) var revision = 0
    /// Opens the Tree View's first document when the results next show (`-DBExpand`, for screenshots).
    var expandsFirstDocument = false
    /// Result (the documents) or Explain (the query's plan).
    var lowerTab: LowerTab = .result
    /// The documents selected in the results, in page order.
    var selectedDocuments: [BSONDocument] = []
    /// The value selected in the results, for the field commands: its document's index on the page and its path.
    var selectedField: SelectedField?
    /// The query's plan, once Explain has run.
    private(set) var explanation: BSONDocument?
    private(set) var isExplaining = false
    private(set) var explainError: String?
    /// The window the tab is in, for its sheets.
    @ObservationIgnored weak var hostWindow: NSWindow?

    enum LowerTab: Hashable {
        case result, explain, queryCode
    }

    /// A value in the results: which document (by its index on the page) and where in it.
    struct SelectedField: Equatable {
        var documentIndex: Int
        var path: FieldPath
    }

    private var runTask: Task<Void, Never>?
    private var countTask: Task<Void, Never>?

    struct Notice: Equatable {
        var text: String
        var isError: Bool
    }

    /// Where runs are recorded (none for the result panels of other tools, which record their own).
    @ObservationIgnored let queries: QueryLibraryModel?
    /// The saved query this tab's query was loaded from or saved as, so Save updates it.
    var savedQueryID: UUID?

    init(namespace: CollectionNamespace, connection: OpenConnection, session: any MongoSession, settings: AppSettings,
         queries: QueryLibraryModel? = nil) {
        self.namespace = namespace
        self.connection = connection
        self.session = session
        self.settings = settings
        self.queries = queries
        view = settings.defaultResultView
        pagination = Pagination(pageSize: Pagination.pageSizes.contains(settings.pageSize) ? settings.pageSize : Pagination.defaultPageSize)
        showsBuilder = settings.opensQueryBuilder
    }

    var documents: [BSONDocument] { page?.documents ?? [] }
    /// No editing: a read-only connection, or results that aren't the collection's own documents.
    var isReadOnly: Bool { connection.isReadOnly || !source.isFind || forcesReadOnly }
    /// Results that can't be edited although they're a find's (a SQL query's that leaves `_id` out, say).
    var forcesReadOnly = false
    /// The table gives an embedded document's fields columns of their own ("address.city"): SQL's results.
    var showsEmbeddedFieldsAsColumns = false

    /// Where this tab's queries run, for the history and saved queries.
    var target: QueryTarget {
        QueryTarget(connectionID: connection.id, connectionName: connection.name, database: namespace.database, collection: namespace.collection)
    }

    var pager: PagerState {
        PagerState(pagination: pagination, limit: spec?.limit, documentsOnPage: documents.count, count: count ?? .counting,
                   isRunning: isRunning, hasFailed: runError != nil)
    }

    // MARK: Running

    /// Runs the query bar's query from the first page. Text that doesn't parse is never sent: its errors show
    /// under the fields instead.
    func run(limitOne: Bool = false) {
        expandIDShorthand()
        switch query.querySpec(base: baseSpec) {
        case .success(var spec):
            queryErrors = nil
            if limitOne { spec.limit = 1 }
            if !source.isFind { forgetFields() }
            source = .find
            self.spec = spec
            pagination.pageIndex = 0
            tableScope = TableScope()
            explanation = nil
            if lowerTab == .explain { lowerTab = .result }
            queries?.record(.find(query), target: target)
            load(counting: true)
        case .failure(let errors):
            queryErrors = errors
        }
    }

    /// Runs a find given as a query (a shell's find): its filter, projection, sort, skip and limit go into the query
    /// bar, and the options the query bar can't show (hint, collation…) stay with this tab's runs.
    func run(find spec: QuerySpec) {
        query = QueryText(
            filter: spec.filter.isEmpty ? "" : ShellSyntax.format(.document(spec.filter)),
            projection: spec.projection.map { ShellSyntax.format(.document($0)) } ?? "",
            sort: spec.sort.map { ShellSyntax.format(.document($0)) } ?? "",
            skip: spec.skip > 0 ? String(spec.skip) : "",
            limit: spec.limit.map(String.init) ?? ""
        )
        findOptions = QuerySpec(hint: spec.hint, collation: spec.collation, allowDiskUse: spec.allowDiskUse, maxTimeMS: spec.maxTimeMS, comment: spec.comment)
        run()
    }

    /// A find's options beyond the query bar's fields, from `run(find:)`.
    @ObservationIgnored private var findOptions: QuerySpec?

    /// Shows an aggregation's results, from the first page: the pipeline as given, with its options (the time limit
    /// from Settings unless they set one).
    func run(pipeline: [BSONDocument], options: AggregateOptions) {
        var options = options
        if options.maxTimeMS == nil { options.maxTimeMS = max(settings.queryTimeoutSeconds, 0) * 1000 }
        forgetFields()
        source = .aggregation(pipeline, options)
        startShowing()
    }

    /// Shows documents as they are, without asking the server: a shell statement's value.
    func show(documents: [BSONDocument]) {
        forgetFields()
        source = .documents(documents)
        startShowing()
    }

    private func startShowing() {
        queryErrors = nil
        spec = QuerySpec()
        pagination.pageIndex = 0
        tableScope = TableScope()
        explanation = nil
        if lowerTab == .explain { lowerTab = .result }
        load(counting: true)
    }

    /// What every query starts from: the time limit set in Settings (0, Never, is no limit), and any options a
    /// shell's find came with.
    private var baseSpec: QuerySpec {
        var base = findOptions ?? QuerySpec()
        if base.maxTimeMS == nil { base.maxTimeMS = max(settings.queryTimeoutSeconds, 0) * 1000 }
        return base
    }

    /// Counts the query's matches without changing the page, and says how many.
    func runCount() {
        switch query.querySpec(base: baseSpec) {
        case .success(let spec):
            queryErrors = nil
            let session = session
            let namespace = namespace
            Task { [weak self] in
                do {
                    let total = try await session.count(of: namespace, spec: spec)
                    self?.notice = Notice(text: "\(total.formatted()) \(total == 1 ? "document matches" : "documents match") the query.", isError: false)
                } catch {
                    self?.notice = Notice(text: OpenConnection.message(error), isError: true)
                }
            }
        case .failure(let errors):
            queryErrors = errors
        }
    }

    /// A bare value typed into the query field is a search by `_id`: an ObjectId's 24 hex digits, a UUID, a number
    /// or a quoted string becomes `{ _id: … }`.
    private func expandIDShorthand() {
        let text = query.filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.hasPrefix("{") else { return }
        let value: BSONValue?
        if let id = ObjectId(hex: text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))) {
            value = .objectId(id)
        } else if let uuid = UUID(uuidString: text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))) {
            value = .binary(BSONBinary(uuid: uuid))
        } else {
            value = try? ShellSyntax.parseValue(text)
        }
        guard let value else { return }
        query.filter = ShellSyntax.format(.document(["_id": value]))
        queryBarEdited()
    }

    /// "Documents 1 to 50 of 1,234", "Documents 1 to 50" while counting, or "No documents".
    var documentsReadout: String {
        guard spec != nil, runError == nil else { return "" }
        let onPage = documents.count
        guard onPage > 0 else { return page == nil ? "" : "No documents" }
        let first = pagination.offset + 1
        let last = pagination.offset + onPage
        var text = "Documents \(first.formatted()) to \(last.formatted())"
        switch count {
        case .known(let total)?: text += " of \(total.formatted())"
        case .unavailable?: text += " of many"
        default: break
        }
        return text
    }

    /// "00:00:00.012", as the result toolbar shows how long the server took.
    static func elapsedText(_ duration: Duration) -> String {
        let milliseconds = Int(duration.components.seconds) * 1000 + Int(duration.components.attoseconds / 1_000_000_000_000_000)
        let hours = milliseconds / 3_600_000
        let minutes = milliseconds / 60000 % 60
        let seconds = milliseconds / 1000 % 60
        return String(format: "%02d:%02d:%02d.%03d", hours, minutes, seconds, milliseconds % 1000)
    }

    /// Clear Query: empties Query, Projection, Sort, Skip and Limit (and so the builder).
    func clearQuery() {
        query = QueryText()
        queryErrors = nil
        editBuilder { $0.clear() }
    }

    /// Reverses the sort: every ascending field descends, and every descending one ascends.
    func reverseSort() {
        guard let sort = try? ShellSyntax.parseDocument(query.sort) else { return }
        var reversed = BSONDocument()
        for element in sort {
            switch element.value.exactInteger {
            case .some(1): reversed.append(element.key, .int32(-1))
            case .some(-1): reversed.append(element.key, .int32(1))
            default: reversed.append(element.key, element.value)
            }
        }
        query.sort = ShellSyntax.format(.document(reversed))
        queryBarEdited()
        if spec != nil { run() }
    }

    /// The Table View steps back out of the field it's in, one level.
    func stepOut() {
        guard !tableScope.isTop else { return }
        var keys = tableScope.path.keys
        keys.removeLast()
        // Stepped into one document's value: its first step out goes back to every document.
        if tableScope.documentIndex != nil, keys.isEmpty {
            tableScope = TableScope()
        } else {
            tableScope.path = FieldPath(keys)
            if keys.isEmpty { tableScope.documentIndex = nil }
        }
    }

    // MARK: Explain

    /// Runs Explain on the query bar's query and shows the plan.
    func explain(verbosity: ExplainVerbosity = .executionStats) {
        let session = session
        let namespace = namespace
        let plan: @Sendable () async throws -> BSONDocument
        switch source {
        case .find:
            guard case .success(let spec) = query.querySpec(base: baseSpec) else { return run() }
            plan = { try await session.explain(namespace, spec: spec, verbosity: verbosity) }
        case .aggregation(let pipeline, let options):
            // A pipeline that writes is explained without running its writing stage.
            let read = CommandBuilder.pipelineWrites(pipeline) ? Array(pipeline.dropLast()) : pipeline
            plan = { try await session.explainAggregate(namespace, pipeline: read, options: options, verbosity: verbosity) }
        case .documents:
            return
        }
        lowerTab = .explain
        isExplaining = true
        explainError = nil
        Task { [weak self] in
            do {
                self?.explanation = try await plan()
            } catch {
                self?.explainError = OpenConnection.message(error)
            }
            self?.isExplaining = false
        }
    }

    /// Whether there's a query to explain: documents shown as they are have none.
    var canExplain: Bool {
        if case .documents = source { return false }
        return true
    }

    /// The query for Query Code: the query bar's (as typed now, or as last run if it doesn't parse), or the
    /// aggregation shown. Nil for documents shown as they are.
    var queryCodeInput: QueryCodeInput? {
        switch source {
        case .find:
            if case .success(let typed) = query.querySpec() { return .find(namespace, typed) }
            return .find(namespace, spec ?? QuerySpec())
        case .aggregation(let pipeline, var options):
            if options.maxTimeMS == max(settings.queryTimeoutSeconds, 0) * 1000 { options.maxTimeMS = nil }
            return .aggregate(namespace, pipeline: pipeline, options: options)
        case .documents:
            return nil
        }
    }

    // MARK: Asking for the document sheets

    func requestInsert() {
        guard !isReadOnly else { return }
        DocumentEditorWindow.insert(into: self, over: hostWindow)
    }

    func requestView() {
        guard !selectedDocuments.isEmpty else { return }
        DocumentEditorWindow.view(selectedDocuments, of: self, over: hostWindow)
    }

    func requestEdit() {
        guard let document = selectedDocuments.first, selectedDocuments.count == 1, !isReadOnly else { return }
        DocumentEditorWindow.edit(document, of: self, over: hostWindow)
    }

    func requestDelete() {
        let documents = selectedDocuments
        guard !documents.isEmpty, !isReadOnly else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if settings.confirmsDeletes {
                let alert = NSAlert()
                alert.messageText = documents.count == 1 ? "Delete this document?" : "Delete \(documents.count) documents?"
                alert.informativeText = "They’re removed from \(namespace.collection) at once. This can’t be undone."
                alert.addButton(withTitle: "Delete").hasDestructiveAction = true
                alert.addButton(withTitle: "Cancel")
                guard await Self.confirm(alert, over: hostWindow) else { return }
            }
            _ = await delete(documents)
        }
    }

    /// Shows an alert as a sheet (or on its own) and says whether its first button was chosen.
    static func confirm(_ alert: NSAlert, over window: NSWindow?) async -> Bool {
        guard let window else { return alert.runModal() == .alertFirstButtonReturn }
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in continuation.resume(returning: response == .alertFirstButtonReturn) }
        }
    }

    /// Runs the query again where the results are (the same page), and counts again.
    func refresh() {
        guard spec != nil else { return run() }
        load(counting: true)
    }

    func goToPage(_ index: Int) {
        guard spec != nil, index >= 0 else { return }
        pagination.pageIndex = index
        load(counting: false)
    }

    func nextPage() { if pager.canGoToNext { goToPage(pagination.pageIndex + 1) } }
    func previousPage() { if pager.canGoToPrevious { goToPage(pagination.pageIndex - 1) } }
    func firstPage() { if pager.canGoToFirst { goToPage(0) } }
    func lastPage() { if pager.canGoToLast, let last = pager.lastPageIndex { goToPage(last) } }

    func setPageSize(_ size: Int) {
        pagination = pagination.resized(to: size)
        if spec != nil { load(counting: false) }
    }

    /// Stops the query that's running.
    func stop() {
        runTask?.cancel()
        runTask = nil
        isRunning = false
    }

    func close() {
        runTask?.cancel()
        countTask?.cancel()
    }

    private func load(counting: Bool) {
        guard let spec else { return }
        runTask?.cancel()
        isRunning = true
        runError = nil
        let window = pagination.window(for: spec)
        let session = session
        let namespace = namespace
        let source = source
        runTask = Task { [weak self] in
            do {
                let page: DocumentPage
                switch source {
                case .find:
                    page = try await session.page(of: namespace, spec: spec, window: window)
                case .aggregation(let pipeline, let options):
                    page = try await session.aggregatePage(namespace, pipeline: pipeline, options: options, window: window)
                case .documents(let documents):
                    let start = min(window.skip, documents.count)
                    page = DocumentPage(documents: Array(documents[start..<min(start + window.limit, documents.count)]), window: window, duration: .zero)
                }
                guard let self, !Task.isCancelled else { return }
                self.page = page
                learnFields(from: page.documents)
                isRunning = false
                revision &+= 1
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                runError = OpenConnection.message(error)
                page = nil
                isRunning = false
                revision &+= 1
            }
        }
        if counting { countDocuments() }
    }

    /// Counts the results (next to the page, which never waits for it).
    func countDocuments() {
        guard let spec else { return }
        countTask?.cancel()
        count = .counting
        let session = session
        let namespace = namespace
        let source = source
        countTask = Task { [weak self] in
            let result: ResultCount
            do {
                switch source {
                case .find:
                    result = .known(try await session.count(of: namespace, spec: spec))
                case .aggregation(let pipeline, let options):
                    // A pipeline that writes returns nothing to count.
                    result = CommandBuilder.pipelineWrites(pipeline)
                        ? .known(0) : .known(try await session.aggregateCount(namespace, pipeline: pipeline, options: options))
                case .documents(let documents):
                    result = .known(documents.count)
                }
            } catch is CancellationError {
                return
            } catch {
                result = .unavailable
            }
            guard let self, !Task.isCancelled else { return }
            count = result
        }
    }

    // MARK: The query builder

    /// Why the builder couldn't follow the query bar just now (its text doesn't parse), or nil.
    private(set) var builderNote: String?
    /// The condition whose value field takes the keyboard when it appears: one just dropped in.
    var focusConditionID: UUID?
    /// Set while the builder writes into the query bar, so that write isn't read back into the builder.
    private var isWritingQueryBar = false
    private var rereadTask: Task<Void, Never>?

    /// Changes the builder and writes its query, projection and sort into the query bar at once.
    func editBuilder(_ change: (inout QueryBuilder) -> Void) {
        change(&builder)
        builderNote = nil
        writeBuilderToQueryBar()
    }

    private func writeBuilderToQueryBar() {
        isWritingQueryBar = true
        defer { isWritingQueryBar = false }
        let filter = builder.filter
        query.filter = filter.isEmpty ? "" : ShellSyntax.format(.document(filter))
        query.projection = builder.projectionDocument.map { ShellSyntax.format(.document($0)) } ?? ""
        query.sort = builder.sortDocument.map { ShellSyntax.format(.document($0)) } ?? ""
    }

    /// The query bar's text changed (someone typed in it): the builder follows once typing pauses.
    func queryBarEdited() {
        guard !isWritingQueryBar else { return }
        rereadTask?.cancel()
        rereadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self?.readQueryBarIntoBuilder()
        }
    }

    /// Reads the query bar into the builder's rows, keeping the rows that didn't change and those switched off.
    /// Returns false when the query bar's text doesn't parse (the builder then stays as it was, with a note).
    @discardableResult
    func readQueryBarIntoBuilder() -> Bool {
        switch query.querySpec() {
        case .success(let spec):
            builder = builder.reading(filter: spec.filter, projection: spec.projection, sort: spec.sort)
            builderNote = nil
            return true
        case .failure(let errors):
            let field = errors.fields.first?.field.displayName.lowercased() ?? "query"
            builderNote = "The \(field) in the query bar has a mistake, so the builder shows it as it was before. Fix it, or change something here to replace it."
            return false
        }
    }

    /// Adds an empty condition to a group, ready to have its field typed.
    func addEmptyCondition(to groupID: UUID) {
        let group = builder.group(groupID)
        let condition = Condition(field: "", op: .equals, value: .string(""))
        editBuilder { $0.add(condition, to: groupID) }
        if group?.match == .arrayElement { focusConditionID = condition.id }
    }

    /// Something dropped on the builder: a field from the results becomes a condition (or takes over the one it's
    /// dropped on), a projection field or a sort field; an item already in the builder moves.
    func drop(_ drag: QueryPartDrag, on target: BuilderDropTarget) {
        switch drag.kind {
        case .field:
            guard let field = drag.field else { return }
            dropField(field, value: drag.value, on: target)
        case .item:
            guard let id = drag.id else { return }
            switch target {
            case .before(let group, let index), .onto(_, let group, let index):
                editBuilder { $0.move(id, to: group, at: Self.adjusted(index, moving: id, in: group, builder: $0)) }
            case .end(let group):
                editBuilder { builder in
                    let count = builder.group(group)?.items.count ?? 0
                    builder.move(id, to: group, at: builder.location(of: id)?.group == group ? count - 1 : count)
                }
            case .projection, .sort:
                // A condition dropped on the projection or sort gives them its field.
                guard let condition = builder.condition(id), !condition.field.isEmpty else { return }
                dropField(condition.field, value: nil, on: target)
            }
        case .projection:
            guard let id = drag.id else { return }
            switch target {
            case .projection(let index): editBuilder { $0.moveProjectionField(id, to: index ?? $0.projection.count) }
            default:
                guard let field = builder.projection.first(where: { $0.id == id })?.field else { return }
                dropField(field, value: nil, on: target)
            }
        case .sort:
            guard let id = drag.id else { return }
            switch target {
            case .sort(let index): editBuilder { $0.moveSortField(id, to: index ?? $0.sort.count) }
            default:
                guard let field = builder.sort.first(where: { $0.id == id })?.field else { return }
                dropField(field, value: nil, on: target)
            }
        }
    }

    /// Several parts dropped together (fields dragged from the tree at once): each one in turn, after the one before.
    func drop(_ drags: [QueryPartDrag], on target: BuilderDropTarget) {
        var target = target
        for drag in drags {
            drop(drag, on: target)
            // The next one goes after this one; a field dropped onto a condition takes only the first.
            switch target {
            case .before(let group, let index): target = .before(group: group, index: index + 1)
            case .onto(_, let group, let index): target = .before(group: group, index: index + 1)
            case .projection(let index?): target = .projection(index + 1)
            case .sort(let index?): target = .sort(index + 1)
            default: break
            }
        }
    }

    /// A position counted as if the item being moved were already gone from its group.
    private static func adjusted(_ index: Int, moving id: UUID, in group: UUID, builder: QueryBuilder) -> Int {
        guard let location = builder.location(of: id), location.group == group, location.index < index else { return index }
        return index - 1
    }

    private func dropField(_ field: String, value: BSONValue?, on target: BuilderDropTarget) {
        switch target {
        case .onto(let conditionID, _, _):
            editBuilder { $0.dropField(field, value: value, onto: conditionID) }
            focusConditionID = conditionID
        case .before(let group, let index):
            let condition = Condition.forDroppedField(field, value: value)
            editBuilder { $0.add(condition, to: group, at: index) }
            focusConditionID = condition.id
        case .end(let group):
            // In an array-element group, a field from inside the array is named from the element.
            var name = field
            if let array = builder.group(group), array.match == .arrayElement, !array.arrayField.isEmpty {
                if name == array.arrayField { name = "" } else if name.hasPrefix(array.arrayField + ".") {
                    name = String(name.dropFirst(array.arrayField.count + 1))
                }
            }
            let condition = Condition.forDroppedField(name, value: value)
            editBuilder { $0.add(condition, to: group) }
            focusConditionID = condition.id
        case .projection(let index):
            editBuilder { $0.project(field, include: true, at: index) }
        case .sort(let index):
            editBuilder { $0.sortBy(field, ascending: true, at: index) }
        }
    }

    /// A drag started from the results: the builder opens to take it.
    func resultDragStarted() {
        if !showsBuilder { showsBuilder = true }
    }

    /// Every field path in the documents the results have shown (objects followed, arrays of objects followed by
    /// their elements' fields), for the builder's field menus. A find's fields stay on offer when a later page
    /// doesn't have them, so a field the projection leaves out can still be chosen, to sort by it or put it back;
    /// an aggregation's or a shell value's are its own. At most 300, in the order they first appeared.
    private(set) var knownFields: [String] = []
    /// The array fields among `knownFields`, for an array-element group's Array menu.
    private(set) var knownArrayFields: [String] = []

    /// Adds the fields of documents the results show to `knownFields`.
    private func learnFields(from documents: [BSONDocument]) {
        var seen = Set(knownFields)
        var fields = knownFields
        var arrays = knownArrayFields
        func visit(_ document: BSONDocument, prefix: String, depth: Int) {
            for element in document where fields.count < 300 {
                let path = prefix.isEmpty ? element.key : prefix + "." + element.key
                if seen.insert(path).inserted { fields.append(path) }
                guard depth < 5 else { continue }
                switch element.value {
                case .document(let inner):
                    visit(inner, prefix: path, depth: depth + 1)
                case .array(let elements):
                    if !arrays.contains(path) { arrays.append(path) }
                    for case .document(let inner) in elements.prefix(20) { visit(inner, prefix: path, depth: depth + 1) }
                default:
                    break
                }
            }
        }
        for document in documents.prefix(200) { visit(document, prefix: "", depth: 0) }
        if fields != knownFields { knownFields = fields }
        if arrays != knownArrayFields { knownArrayFields = arrays }
    }

    /// Forgets the fields learned so far, when the results start coming from somewhere else.
    private func forgetFields() {
        if !knownFields.isEmpty { knownFields = [] }
        if !knownArrayFields.isEmpty { knownArrayFields = [] }
    }

    // MARK: Changing documents

    /// Inserts documents, then shows them by running the query again.
    func insert(_ documents: [BSONDocument]) async -> Bool {
        do {
            let batch = try RawDocumentBatch(documents)
            let result = try await session.insert(batch, into: namespace, options: WriteOptions())
            report(result, verb: "inserted", count: result.inserted)
            refresh()
            return result.writeErrors.isEmpty
        } catch {
            notice = Notice(text: OpenConnection.message(error), isError: true)
            return false
        }
    }

    /// Replaces a document with an edited copy, matched by its `_id`.
    func replace(_ original: BSONDocument, with edited: BSONDocument) async -> Bool {
        guard let id = original["_id"] else {
            notice = Notice(text: "This document has no _id, so it can’t be changed.", isError: true)
            return false
        }
        do {
            let statement = UpdateStatement(filter: ["_id": id], update: .replacement(try EncodedDocument(edited)))
            let result = try await session.update([statement], in: namespace, options: WriteOptions())
            if let error = result.writeErrors.first {
                notice = Notice(text: error.message, isError: true)
                return false
            }
            if result.matched == 0 {
                notice = Notice(text: "The document wasn’t found: it may have been deleted or changed since the page loaded.", isError: true)
                refresh()
                return false
            }
            notice = nil
            refresh()
            return true
        } catch {
            notice = Notice(text: OpenConnection.message(error), isError: true)
            return false
        }
    }

    /// Sets one field of a document (`$set` by `_id`), or removes it (`$unset`) when `value` is nil.
    func setField(_ path: FieldPath, to value: BSONValue?, in document: BSONDocument) async -> Bool {
        guard let id = document["_id"] else {
            notice = Notice(text: "This document has no _id, so it can’t be changed.", isError: true)
            return false
        }
        let update: BSONDocument = if let value {
            ["$set": .document(BSONDocument(elements: [BSONElement(key: path.dotted, value: value)]))]
        } else {
            ["$unset": .document(BSONDocument(elements: [BSONElement(key: path.dotted, value: .string(""))]))]
        }
        do {
            let result = try await session.update([UpdateStatement(filter: ["_id": id], update: .operators(update))],
                                                  in: namespace, options: WriteOptions())
            if let error = result.writeErrors.first {
                notice = Notice(text: error.message, isError: true)
                return false
            }
            notice = nil
            refresh()
            return true
        } catch {
            notice = Notice(text: OpenConnection.message(error), isError: true)
            return false
        }
    }

    /// Runs one update statement (the field dialogs, the Update dialog) and says what it changed.
    func update(filter: BSONDocument, update: UpdateSpec, multi: Bool, upsert: Bool = false) async -> Bool {
        do {
            let statement = UpdateStatement(filter: filter, update: update, multi: multi, upsert: upsert)
            let result = try await session.update([statement], in: namespace, options: WriteOptions())
            if let error = result.writeErrors.first {
                notice = Notice(text: error.message, isError: true)
                return false
            }
            let matched = result.matched
            var text = matched == 0 && result.upserted.isEmpty
                ? "No documents matched, so nothing changed."
                : "\(result.modified.formatted()) of \(matched.formatted()) matching \(matched == 1 ? "document" : "documents") changed."
            if !result.upserted.isEmpty { text = "A new document was inserted (upsert)." }
            notice = Notice(text: text, isError: false)
            refresh()
            return true
        } catch {
            notice = Notice(text: OpenConnection.message(error), isError: true)
            return false
        }
    }

    /// Deletes every document a filter matches (the Delete dialog), or just the first.
    func deleteMatching(_ filter: BSONDocument, many: Bool) async -> Bool {
        do {
            let result = try await session.delete([DeleteStatement(filter: filter, limit: many ? .all : .one)], in: namespace,
                                                  options: WriteOptions())
            report(result, verb: "deleted", count: result.deleted)
            refresh()
            return result.writeErrors.isEmpty
        } catch {
            notice = Notice(text: OpenConnection.message(error), isError: true)
            return false
        }
    }

    /// Deletes documents by their `_id`s.
    func delete(_ documents: [BSONDocument]) async -> Bool {
        let ids = documents.compactMap { $0["_id"] }
        guard !ids.isEmpty else { return false }
        do {
            let statements = ids.map { DeleteStatement(filter: ["_id": $0], limit: .one) }
            let result = try await session.delete(statements, in: namespace, options: WriteOptions(ordered: false))
            report(result, verb: "deleted", count: result.deleted)
            refresh()
            return result.writeErrors.isEmpty
        } catch {
            notice = Notice(text: OpenConnection.message(error), isError: true)
            return false
        }
    }

    /// Inserts pasted documents. Any whose `_id` is already in the collection goes in again with a new ObjectId.
    func paste(_ documents: [BSONDocument]) async {
        do {
            let result = try await session.insert(try RawDocumentBatch(documents), into: namespace, options: WriteOptions(ordered: false))
            let duplicates = result.writeErrors.filter(\.isDuplicateID).map(\.index)
            var inserted = result.inserted
            if !duplicates.isEmpty {
                let renewed = duplicates.compactMap { documents.indices.contains($0) ? Self.withNewID(documents[$0]) : nil }
                let again = try await session.insert(try RawDocumentBatch(renewed), into: namespace, options: WriteOptions(ordered: false))
                inserted += again.inserted
            }
            let others = result.writeErrors.filter { !$0.isDuplicateID }
            if let error = others.first {
                notice = Notice(text: error.message, isError: true)
            } else {
                notice = Notice(text: "\(inserted) \(inserted == 1 ? "document" : "documents") pasted.", isError: false)
            }
            refresh()
        } catch {
            notice = Notice(text: OpenConnection.message(error), isError: true)
        }
    }

    /// Inserts a copy of a document with a new ObjectId.
    func duplicate(_ document: BSONDocument) async {
        _ = await insert([Self.withNewID(document)])
    }

    /// The document with a new ObjectId `_id`, first.
    static func withNewID(_ document: BSONDocument) -> BSONDocument {
        var copy = document
        copy["_id"] = nil
        return BSONDocument(elements: [BSONElement(key: "_id", value: .objectId(ObjectIdGenerator.next()))] + copy.elements)
    }

    /// Reads one document again from the server, in its place on the page.
    func reloadDocument(_ document: BSONDocument) async {
        guard let id = document["_id"], let index = documents.firstIndex(of: document) else { return }
        do {
            let fresh = try await session.page(of: namespace, spec: QuerySpec(filter: ["_id": id]), window: PageWindow(skip: 0, limit: 1))
            guard var current = page, current.documents.indices.contains(index) else { return }
            if let replacement = fresh.documents.first {
                current.documents[index] = replacement
                learnFields(from: [replacement])
            } else {
                current.documents.remove(at: index)
                notice = Notice(text: "That document isn’t in the collection any more.", isError: false)
            }
            page = current
            revision &+= 1
        } catch {
            notice = Notice(text: OpenConnection.message(error), isError: true)
        }
    }

    private func report(_ result: WriteResult, verb: String, count: Int) {
        if let error = result.writeErrors.first {
            let others = result.writeErrors.count - 1
            notice = Notice(text: error.message + (others > 0 ? " (and \(others) more)" : ""), isError: true)
        } else {
            notice = Notice(text: "\(count) \(count == 1 ? "document" : "documents") \(verb).", isError: false)
        }
    }
}
