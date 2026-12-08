import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// One row of a table tab's items: an item as it was read (or added), as it shows with its pending change.
struct DynamoDBItemRow: Identifiable, Hashable {
    enum State: Hashable {
        case unchanged, added, edited, deleted
    }

    /// Stable across pages and edits: the item's key as read, or its change's ID for an added item.
    let id: String
    /// The item as the views show it: its edits applied.
    var item: DynamoDBItem
    /// The item as it was read; nil for an added one.
    var original: DynamoDBItem?
    var state: State
    /// The pending change, when there is one.
    var changeID: UUID?
    /// Why the change can't be sent, or why it failed when it was.
    var problem: String?
}

/// A table's tab in a DynamoDB window: a Query or Scan of the table or one of its indexes, built in the text fields or
/// the builder (each follows the other), read a page at a time, the items shown as a tree, a table or JSON, and edited,
/// added and deleted as pending changes sent together as a transaction or in batches.
@Observable
final class DynamoDBTableTabModel: DynamoDBTabModel {
    let connection: DynamoDBOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    let table: String
    @ObservationIgnored weak var app: AppModel?

    /// The table's description: its keys and indexes. Nil until it's read.
    private(set) var description: DynamoDBTableDescription?

    // MARK: The request

    /// The request as text: what the fields show and what runs.
    var request: DynamoDBSavedRequest
    /// The request as the builder holds it.
    var builder = DynamoDBRequestBuilder()
    /// Why the builder can't show the text (it doesn't read, or the builder has no way to say it).
    private(set) var builderProblem: String?
    /// Why the builder's request can't be written as text yet (a value that doesn't read, a key not typed).
    private(set) var builderIncomplete: String?
    var showsBuilder = true
    /// Parallel scan segments; 1 reads one at a time.
    var segments = 1
    /// The segments a parallel scan can be read in.
    static let segmentChoices = [1, 2, 4, 8, 16]
    var savedQueryID: UUID?

    // MARK: Results

    var view: ResultView = .tree
    /// The page's items as read.
    private(set) var items: [DynamoDBItem] = []
    /// The rows the views show: the page's items with their changes, then the added ones.
    private(set) var rows: [DynamoDBItemRow] = []
    /// Bumped whenever the rows change, for the views to reload.
    private(set) var revision = 0
    /// The page shown, from 0.
    private(set) var pageIndex = 0
    /// Where each page read so far starts; the last is where the next one does.
    private var cursors: [DynamoDBReadCursor] = [DynamoDBReadCursor()]
    /// The last page read.
    private(set) var page: DynamoDBReadPage?
    /// The request the shown pages were read with.
    private var ranRequest: DynamoDBSavedRequest?
    private var ranSegments = 1
    private(set) var isRunning = false
    private(set) var runError: String?
    /// Why the table, or the index read, can't be read yet ("“orders” is still being created…"): the tab says so and
    /// tries again until it can. Nil when it can.
    private(set) var notReady: String?
    var notice: Notice?
    private(set) var count: Count?
    /// The rows selected in the view in front, by ID.
    var selectedRowIDs: [String] = []
    /// The attribute selected in the tree or table, when one is.
    var selectedPath: (rowID: String, path: DynamoDBAttributePath)?
    /// The capacity each request used, newest last.
    private(set) var capacityLog: [CapacityEntry] = []

    // MARK: Pending changes

    private(set) var changes: DynamoDBItemChanges
    var submitMode: DynamoDBSubmitMode = .transaction
    /// A transaction's edits and deletes go through only if the attributes still hold what was read.
    var onlyIfUnchanged = true
    /// Why changes failed when sent, by change ID.
    private(set) var failures: [UUID: String] = [:]
    private(set) var isSubmitting = false

    /// Add Item… asked for before the table was described: the editor opens once it is.
    @ObservationIgnored private var addsOnceDescribed = false
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Describes the table every few seconds while it (or the index read) isn't ready.
    @ObservationIgnored private var readyTask: Task<Void, Never>?
    @ObservationIgnored private var countTask: Task<Void, Never>?

    /// A line under the results' toolbar.
    struct Notice: Equatable {
        var text: String
        var isError: Bool
    }

    /// Count Items: counting, or how many matched of how many were read.
    enum Count: Equatable {
        case counting(Int, scanned: Int)
        case counted(Int, scanned: Int)
        case failed(String)
    }

    /// One request's capacity.
    struct CapacityEntry: Identifiable, Equatable {
        let id = UUID()
        var date = Date()
        var operation: String
        var capacity: [DynamoDBConsumedCapacity]

        /// "Scan: 0.5 RCU", "TransactWriteItems: 4 WCU".
        var summary: String {
            let units = capacity.reduce(0.0) { $0 + ($1.total.capacityUnits ?? 0) }
            let isWrite = operation.contains("Write") || ["PutItem", "UpdateItem", "DeleteItem"].contains(operation)
            return operation + ": " + DynamoDBTableTabModel.unitsText(units) + (isWrite ? " WCU" : " RCU")
        }
    }

    init(connection: DynamoDBOpenConnection, table: String, indexName: String? = nil, app: AppModel?) {
        self.connection = connection
        self.table = table
        self.app = app
        request = DynamoDBSavedRequest(tableName: table, indexName: indexName, operation: .scan,
                                       consistentRead: app?.settings.dynamoDB.readsConsistently ?? false, limit: 50)
        changes = DynamoDBItemChanges(keyNames: [])
        builder = DynamoDBRequestBuilder(operation: .scan, indexName: indexName, consistentRead: request.consistentRead, limit: 50)
        Task { await start() }
    }

    // MARK: DynamoDBTabModel

    var tabTitle: String { table }
    var tabSymbol: String { "tablecells" }
    var tableName: String? { table }
    var isReadOnly: Bool { connection.isReadOnly }

    func refresh() {
        Task {
            await connection.describe(table)
            if let described = connection.descriptions[table] { adopt(described) }
            run(keepingPage: true)
        }
    }

    var pendingWork: String? {
        guard !changes.isEmpty else { return nil }
        return changes.count == 1 ? "1 unsubmitted change to \(table)" : "\(changes.count) unsubmitted changes to \(table)"
    }

    func discardPendingWork() {
        revertAll()
    }

    func close() {
        task?.cancel()
        countTask?.cancel()
        readyTask?.cancel()
    }

    func makeView(app: AppModel) -> AnyView {
        AnyView(DynamoDBTableTabView(model: self, app: app))
    }

    // MARK: Starting

    /// Reads the table's description, then the first page.
    private func start() async {
        guard let described = await connection.description(of: table) else {
            runError = connection.describeErrors[table] ?? "The table “\(table)” couldn’t be described."
            return
        }
        adopt(described)
        if let indexName = request.indexName, described.index(named: indexName) == nil { request.indexName = nil }
        if !target.allowsConsistentRead { request.consistentRead = false }
        builder.indexName = request.indexName
        builder.consistentRead = request.consistentRead
        readTextIntoBuilder()
        if let sentence = DynamoDBReadiness.notReady(described, indexName: request.indexName) {
            waitUntilReady(sentence)
        } else {
            run()
        }
        if addsOnceDescribed {
            addsOnceDescribed = false
            requestAdd()
        }
    }

    private func adopt(_ described: DynamoDBTableDescription) {
        description = described
        if changes.keyNames != described.keyAttributeNames {
            var renewed = DynamoDBItemChanges(keyNames: described.keyAttributeNames)
            for change in changes.changes {
                switch change.kind {
                case .add: if let item = change.edited { renewed.add(item) }
                case .edit: if let original = change.original, let edited = change.edited { renewed.edit(original: original, to: edited, originalIsWhole: change.originalIsWhole) }
                case .delete: if let original = change.original { renewed.delete(original: original, originalIsWhole: change.originalIsWhole) }
                }
            }
            changes = renewed
        }
    }

    /// The table, or the index read, with its keys.
    var target: DynamoDBReadTarget {
        description.flatMap { DynamoDBReadTarget(table: $0, indexName: request.indexName) }
            ?? description.flatMap { DynamoDBReadTarget(table: $0) }
            ?? DynamoDBReadTarget(table: DynamoDBTableDescription(tableName: table, keySchema: [DynamoDBKeyElement(attributeName: "", keyType: .hash)]))!
    }

    /// The indexes the request can read, global then local.
    var indexes: [DynamoDBIndexDescription] {
        (description?.globalSecondaryIndexes ?? []) + (description?.localSecondaryIndexes ?? [])
    }

    /// Whether the read gets whole items: no projection, and the table or an index that projects every attribute.
    var readsWholeItems: Bool {
        guard ranRequest?.projectionExpression.trimmingCharacters(in: .whitespaces).isEmpty ?? true else { return false }
        guard let indexName = ranRequest?.indexName, !indexName.isEmpty else { return true }
        return description?.index(named: indexName)?.projection?.projectionType == .all
    }

    // MARK: Text and builder

    /// The text changed (typed, opened or switched): the builder follows when it can read it.
    func textChanged() {
        readTextIntoBuilder()
    }

    private func readTextIntoBuilder() {
        guard description != nil else { return }
        builder.operation = request.operation
        builder.indexName = request.indexName
        switch DynamoDBRequestBuilder.reading(request, target: target, previous: builder) {
        case .success(let read):
            var read = read
            read.isFilterEnabled = builder.isFilterEnabled || !request.filterExpression.isEmpty
            builder = read
            builderProblem = nil
            builderIncomplete = nil
        case .failure(let error):
            builderProblem = error.message
        }
    }

    /// The builder changed: the text follows, once the builder's request is complete.
    func builderChanged() {
        guard description != nil else { return }
        builder.operation = request.operation
        builder.indexName = request.indexName
        switch builder.savedRequest(target: target) {
        case .success(let written):
            var updated = written
            updated.limit = request.limit
            request = updated
            builderProblem = nil
            builderIncomplete = nil
        case .failure(let error):
            builderIncomplete = error.message
        }
    }

    /// Changes the builder and writes its request as text.
    func changeBuilder(_ change: (inout DynamoDBRequestBuilder) -> Void) {
        change(&builder)
        builderChanged()
    }

    /// Query or Scan.
    func setOperation(_ operation: DynamoDBSavedRequest.Operation) {
        guard operation != request.operation else { return }
        request.operation = operation
        builder.operation = operation
        if operation == .scan {
            request.keyConditionExpression = ""
        }
        builderChanged()
        if operation == .query, builderIncomplete != nil {
            // The text keeps its filter until the key is typed.
            request.keyConditionExpression = ""
        }
    }

    /// The table, or one of its indexes.
    func setIndex(_ indexName: String?) {
        request.indexName = indexName
        builder.indexName = indexName
        if !target.allowsConsistentRead {
            request.consistentRead = false
            builder.consistentRead = false
        }
        builder.partitionValues = [:]
        builder.sortKeys = [:]
        builderChanged()
    }

    func setConsistentRead(_ on: Bool) {
        request.consistentRead = on && target.allowsConsistentRead
        builder.consistentRead = request.consistentRead
    }

    func setDescending(_ descending: Bool) {
        request.scanIndexForward = !descending
        builder.scanIndexForward = !descending
    }

    /// Clear Filter: the builder and the text emptied, keeping the operation, the index and how to read.
    func clearRequest() {
        builder.clear()
        request.keyConditionExpression = ""
        request.filterExpression = ""
        request.projectionExpression = ""
        request.names = [:]
        request.values = ""
        builderProblem = nil
        builderIncomplete = request.operation == .query ? "A Query needs the partition key’s value." : nil
    }

    // MARK: Running

    var canRun: Bool { description != nil && !isRunning }

    /// Runs the request from its first page.
    func run() {
        run(keepingPage: false)
    }

    /// Runs the request; with `keepingPage`, the page shown is read again from where it started.
    private func run(keepingPage: Bool) {
        guard description != nil else { return }
        let start: DynamoDBReadCursor
        if keepingPage, ranRequest == request, ranSegments == effectiveSegments, cursors.indices.contains(pageIndex) {
            start = cursors[pageIndex]
        } else {
            cursors = [DynamoDBReadCursor(segments: effectiveSegments)]
            pageIndex = 0
            start = cursors[0]
            count = nil
            notice = nil
        }
        readyTask?.cancel()
        notReady = nil
        app?.queries.record(.dynamoDBRequest(savedRequest), target: queryTarget)
        read(from: start, at: pageIndex)
    }

    /// Segments as the request reads them: a Query reads one.
    var effectiveSegments: Int { request.operation == .query ? 1 : max(1, segments) }

    /// The request as a saved query and Query History keep it: with a parallel Scan's segments.
    var savedRequest: DynamoDBSavedRequest {
        var saved = request
        saved.totalSegments = effectiveSegments > 1 ? effectiveSegments : nil
        return saved
    }

    private func read(from cursor: DynamoDBReadCursor, at index: Int) {
        task?.cancel()
        let request = request
        let segments = effectiveSegments
        let settings = DynamoDBPageReader.Settings(segments: segments, returnConsumedCapacity: capacityMode(write: false))
        isRunning = true
        runError = nil
        task = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.isRunning = false } }
            guard let session = connection.session else {
                runError = "Not connected."
                return
            }
            do {
                let read = try await DynamoDBPageReader.page(request, settings: settings, cursor: cursor, on: session.dataPlane)
                try Task.checkCancellation()
                ranRequest = request
                ranSegments = segments
                page = read
                pageIndex = index
                if cursors.count > index + 1 { cursors[index + 1] = read.next } else { cursors.append(read.next) }
                cursors.removeSubrange(min(cursors.count, index + 2)...)
                items = read.items
                logCapacity(request.operation.displayName, read.consumedCapacity)
                rebuildRows()
            } catch is CancellationError {
                return
            } catch {
                if connection.noteFailure(error) { return }
                if let sentence = await notReadySentence(after: error) { return waitUntilReady(sentence) }
                runError = DynamoDBOpenConnection.message(error)
            }
        }
    }

    func stop() {
        task?.cancel()
        countTask?.cancel()
        task = nil
        isRunning = false
        if case .counting(let found, let scanned)? = count { count = .counted(found, scanned: scanned) }
    }

    // MARK: Pages

    var canGoToNext: Bool { !isRunning && page?.hasMore == true }
    var canGoToPrevious: Bool { !isRunning && pageIndex > 0 }

    func nextPage() {
        guard canGoToNext, let next = page?.next else { return }
        read(from: next, at: pageIndex + 1)
    }

    func previousPage() {
        guard canGoToPrevious else { return }
        read(from: cursors[pageIndex - 1], at: pageIndex - 1)
    }

    func firstPage() {
        guard !isRunning, pageIndex > 0 else { return }
        read(from: cursors[0], at: 0)
    }

    /// Reads on past empty pages to the next page with items (or the end).
    func readOnPastEmptyPages() {
        guard canGoToNext else { return }
        task?.cancel()
        let request = request
        let segments = effectiveSegments
        let settings = DynamoDBPageReader.Settings(segments: segments, returnConsumedCapacity: capacityMode(write: false))
        var cursor = page?.next ?? DynamoDBReadCursor(segments: segments)
        var index = pageIndex + 1
        isRunning = true
        task = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.isRunning = false } }
            guard let session = connection.session else { return }
            do {
                while true {
                    let read = try await DynamoDBPageReader.page(request, settings: settings, cursor: cursor, on: session.dataPlane)
                    try Task.checkCancellation()
                    logCapacity(request.operation.displayName, read.consumedCapacity)
                    if cursors.count > index { cursors[index] = cursor } else { cursors.append(cursor) }
                    if read.items.isEmpty, read.hasMore {
                        cursor = read.next
                        index += 1
                        continue
                    }
                    page = read
                    pageIndex = index
                    cursors.removeSubrange(min(cursors.count, index + 1)...)
                    cursors.append(read.next)
                    items = read.items
                    rebuildRows()
                    break
                }
            } catch is CancellationError {
                return
            } catch {
                if connection.noteFailure(error) { return }
                if let sentence = await notReadySentence(after: error) { return waitUntilReady(sentence) }
                runError = DynamoDBOpenConnection.message(error)
            }
        }
    }

    // MARK: Not ready yet

    /// What an error means when the table or index read isn't ready: a backfilling index says so itself; a table that
    /// isn't found is described again to see whether it's still being created. Nil for any other error.
    func notReadySentence(after error: any Error) async -> String? {
        if let sentence = DynamoDBReadiness.sentence(for: error) { return sentence }
        guard DynamoDBReadiness.mayBeNotReady(error) else { return nil }
        await connection.describe(table)
        guard let described = connection.descriptions[table] else { return nil }
        adopt(described)
        return DynamoDBReadiness.notReady(described, indexName: request.indexName)
    }

    /// Says why the table or index can't be read yet, and describes the table every few seconds until it can, then runs.
    private func waitUntilReady(_ sentence: String) {
        notReady = sentence
        runError = nil
        readyTask?.cancel()
        readyTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self, !Task.isCancelled else { return }
                if await self.becameReady() {
                    self.run()
                    return
                }
                if self.notReady == nil { return }
            }
        }
    }

    /// Describes the table again: true once the table and the index read are ready. A table that can't be described any
    /// more (deleted while the tab waited) ends the wait with DynamoDB's words.
    private func becameReady() async -> Bool {
        await connection.describe(table)
        if let error = connection.describeErrors[table] {
            notReady = nil
            runError = error
            return false
        }
        guard let described = connection.descriptions[table] else { return false }
        adopt(described)
        notReady = DynamoDBReadiness.notReady(described, indexName: request.indexName)
        return notReady == nil
    }

    /// Try Again: describes the table now, and runs if it's ready; otherwise keeps waiting.
    func retryNow() {
        readyTask?.cancel()
        Task {
            if await becameReady() {
                run()
            } else if let notReady {
                waitUntilReady(notReady)
            }
        }
    }

    /// Items per page: the request's `Limit`.
    var pageSize: Int? { request.limit }

    func setPageSize(_ size: Int?) {
        request.limit = size
        builder.limit = size
        run()
    }

    /// "Items 1–50", "Page 3: no items (read on)".
    var itemsReadout: String {
        guard let page else { return isRunning ? "Reading…" : "" }
        let shown = rows.filter { $0.state != .added }.count
        let first = pageIndex * (request.limit ?? 0)
        var text = shown == 0 ? "No items on page \(pageIndex + 1)"
            : (request.limit != nil ? "Items \(first + 1)–\(first + shown)" : "Page \(pageIndex + 1): \(shown) items")
        if page.scannedCount != page.count { text += " (\(page.scannedCount) read)" }
        return text
    }

    // MARK: Counting

    /// Count Items: every page read with `Select` COUNT, the counts added up, until the end or Stop.
    func countItems() {
        countTask?.cancel()
        let request = request
        let segments = effectiveSegments
        let settings = DynamoDBPageReader.Settings(segments: segments, select: .count, returnConsumedCapacity: capacityMode(write: false))
        count = .counting(0, scanned: 0)
        countTask = Task { [weak self] in
            guard let self else { return }
            guard let session = connection.session else { return }
            var cursor = DynamoDBReadCursor(segments: segments)
            var found = 0, scanned = 0
            do {
                repeat {
                    let read = try await DynamoDBPageReader.page(request, settings: settings, cursor: cursor, on: session.dataPlane)
                    try Task.checkCancellation()
                    found += read.count
                    scanned += read.scannedCount
                    logCapacity(request.operation.displayName + " (count)", read.consumedCapacity)
                    count = .counting(found, scanned: scanned)
                    cursor = read.next
                } while !cursor.isFinished
                count = .counted(found, scanned: scanned)
            } catch is CancellationError {
                count = .counted(found, scanned: scanned)
            } catch {
                if connection.noteFailure(error) { return }
                count = .failed(DynamoDBOpenConnection.message(error))
            }
        }
    }

    var isCounting: Bool {
        if case .counting? = count { return true }
        return false
    }

    // MARK: Capacity

    /// `ReturnConsumedCapacity` as Settings say: per index for reads, in all for writes; none when capacity isn't shown.
    func capacityMode(write: Bool) -> DynamoDBReturnConsumedCapacity? {
        guard app?.settings.dynamoDB.showsConsumedCapacity ?? true else { return nil }
        return write ? .total : .indexes
    }

    func logCapacity(_ operation: String, _ capacity: [DynamoDBConsumedCapacity]) {
        guard !capacity.isEmpty else { return }
        capacityLog.append(CapacityEntry(operation: operation, capacity: capacity))
        if capacityLog.count > 200 { capacityLog.removeFirst(capacityLog.count - 200) }
    }

    /// The last read's capacity in a few words: "0.5 RCU".
    var lastCapacity: String? {
        capacityLog.last.map(\.summary)
    }

    static func unitsText(_ units: Double) -> String {
        units == units.rounded() ? String(Int(units)) : String(format: "%g", units)
    }

    // MARK: Rows

    private func rebuildRows() {
        var built: [DynamoDBItemRow] = []
        var seen: Set<UUID> = []
        let problems = description.map { changes.problems(table: $0, mode: submitMode) } ?? [:]
        for item in items {
            let key = changes.key(of: item)
            let id = DynamoDBJSON.text(key)
            if let change = changes.change(forOriginalKey: key) {
                seen.insert(change.id)
                let state: DynamoDBItemRow.State = change.kind == .delete ? .deleted : .edited
                built.append(DynamoDBItemRow(id: id, item: change.edited ?? item, original: item, state: state, changeID: change.id,
                                             problem: failures[change.id] ?? problems[change.id]))
            } else {
                built.append(DynamoDBItemRow(id: id, item: item, original: item, state: .unchanged))
            }
        }
        // Edits and deletes of items on other pages, and added items, after the page's own.
        for change in changes.changes where !seen.contains(change.id) {
            switch change.kind {
            case .add:
                built.append(DynamoDBItemRow(id: change.id.uuidString, item: change.edited ?? DynamoDBItem(), original: nil, state: .added,
                                             changeID: change.id, problem: failures[change.id] ?? problems[change.id]))
            case .edit, .delete:
                let original = change.original ?? DynamoDBItem()
                built.append(DynamoDBItemRow(id: DynamoDBJSON.text(changes.key(of: original)), item: change.edited ?? original, original: original,
                                             state: change.kind == .delete ? .deleted : .edited, changeID: change.id,
                                             problem: failures[change.id] ?? problems[change.id]))
            }
        }
        rows = built
        selectedRowIDs = selectedRowIDs.filter { id in built.contains { $0.id == id } }
        revision &+= 1
    }

    func row(_ id: String) -> DynamoDBItemRow? {
        rows.first { $0.id == id }
    }

    var selectedRows: [DynamoDBItemRow] {
        selectedRowIDs.compactMap(row)
    }

    // MARK: Changing items

    /// Records an item's new form: an edit of a read item, or a change to an added one.
    func setItem(_ edited: DynamoDBItem, of row: DynamoDBItemRow) {
        guard !isReadOnly else { return refuseWrite() }
        if row.state == .added, let id = row.changeID {
            changes.editAdded(id, to: edited)
        } else if let original = row.original {
            changes.edit(original: original, to: edited, originalIsWhole: readsWholeItems)
        }
        if let id = row.changeID { failures[id] = nil }
        rebuildRows()
    }

    /// Sets one value inside an item.
    func setValue(_ value: DynamoDBValue, at path: DynamoDBAttributePath, in row: DynamoDBItemRow) {
        var item = row.item
        do {
            try DynamoDBExpressionEvaluator.assign(value, at: path, in: &item)
        } catch {
            notice = Notice(text: error.message, isError: true)
            return
        }
        setItem(item, of: row)
    }

    /// Removes one attribute (or a value inside a map or list).
    func removeValue(at path: DynamoDBAttributePath, in row: DynamoDBItemRow) {
        guard !changes.keyNames.contains(path.attributeName) || !path.isTopLevel else {
            notice = Notice(text: "\(path.attributeName) is a key attribute: every item has it.", isError: true)
            return
        }
        var item = row.item
        DynamoDBExpressionEvaluator.remove(at: path, in: &item)
        setItem(item, of: row)
    }

    /// Renames a top-level attribute or a map key, keeping its value.
    func renameValue(at path: DynamoDBAttributePath, to name: String, in row: DynamoDBItemRow) {
        guard let value = DynamoDBExpressionEvaluator.value(at: path, in: row.item), case .name? = path.elements.last else { return }
        var item = row.item
        DynamoDBExpressionEvaluator.remove(at: path, in: &item)
        let parent = DynamoDBAttributePath(elements: Array(path.elements.dropLast()))
        let renamed = parent.map { $0.appending(name) } ?? DynamoDBAttributePath(name)
        do {
            try DynamoDBExpressionEvaluator.assign(value, at: renamed, in: &item)
        } catch {
            notice = Notice(text: error.message, isError: true)
            return
        }
        setItem(item, of: row)
    }

    /// Adds a new item.
    func addItem(_ item: DynamoDBItem) {
        guard !isReadOnly else { return refuseWrite() }
        let id = changes.add(item)
        rebuildRows()
        selectedRowIDs = [id.uuidString]
    }

    /// Marks items deleted (an added one just goes).
    func deleteRows(_ rows: [DynamoDBItemRow]) {
        guard !isReadOnly else { return refuseWrite() }
        for row in rows {
            if row.state == .added, let id = row.changeID {
                changes.revert(id)
            } else if let original = row.original {
                changes.delete(original: original, originalIsWhole: readsWholeItems)
            }
        }
        rebuildRows()
    }

    /// Drops a row's pending change.
    func revert(_ row: DynamoDBItemRow) {
        guard let id = row.changeID else { return }
        changes.revert(id)
        failures[id] = nil
        rebuildRows()
    }

    func revertAll() {
        changes.removeAll()
        failures = [:]
        rebuildRows()
    }

    private func refuseWrite() {
        notice = Notice(text: "This connection is read-only: items can’t be added, changed or deleted.", isError: true)
    }

    /// A new item's starting point: the table's keys, empty, with their types.
    var newItemTemplate: DynamoDBItem {
        guard let description else { return DynamoDBItem() }
        return DynamoDBItem(description.keySchema.map { element in
            let type = description.type(ofAttribute: element.attributeName) ?? .string
            let value: DynamoDBValue = switch type {
            case .number: .number(DynamoDBNumber(0))
            case .binary: .binary(Data())
            default: .string("")
            }
            return DynamoDBAttribute(name: element.attributeName, value: value)
        })
    }

    // MARK: Submitting

    /// What's wrong with the pending changes before they're sent, by change ID.
    var problems: [UUID: String] {
        description.map { changes.problems(table: $0, mode: submitMode) } ?? [:]
    }

    var canSubmit: Bool { !changes.isEmpty && !isSubmitting && !isReadOnly && description != nil }

    /// The requests Submit sends, for the Preview.
    var previewText: String {
        switch submitMode {
        case .transaction:
            let plan = changes.transactionPlan(tableName: table, onlyIfUnchanged: onlyIfUnchanged)
            guard !plan.isEmpty else { return "" }
            let request = DynamoDBTransactWriteItemsRequest(transactItems: plan.map(\.write), clientRequestToken: nil,
                                                            returnConsumedCapacity: capacityMode(write: true))
            var text = DynamoDBRequestPreview.text(request)
            if plan.count > DynamoDBTransactWriteItemsRequest.maxItems {
                text = "// A transaction takes at most \(DynamoDBTransactWriteItemsRequest.maxItems) writes; this one has \(plan.count).\n" + text
            }
            return text
        case .batch:
            return changes.batchRequests().map { chunk in
                DynamoDBRequestPreview.text(DynamoDBBatchWriteItemRequest(requestItems: [table: chunk.map(\.write)],
                                                                          returnConsumedCapacity: capacityMode(write: true)))
            }.joined(separator: "\n\n")
        }
    }

    /// Sends the pending changes: one transaction, or batches of 25. Deletes are asked about first.
    func submit(confirm: (String, String) async -> Bool) async {
        guard canSubmit, let description else {
            if isReadOnly { refuseWrite() }
            return
        }
        let problems = changes.problems(table: description, mode: submitMode)
        guard problems.isEmpty else {
            failures = problems
            rebuildRows()
            notice = Notice(text: problems.count == 1 ? "A change can’t be sent: \(problems.values.first ?? "")"
                : "\(problems.count) changes can’t be sent as they are. Each says why.", isError: true)
            return
        }
        let deletes = changes.changes.filter { $0.kind == .delete }.count
        if deletes > 0 {
            let title = deletes == 1 ? "Delete 1 item from “\(table)”?" : "Delete \(deletes) items from “\(table)”?"
            guard await confirm(title, "Deleted items can’t be brought back.") else { return }
        }
        guard let session = connection.session else { return }
        isSubmitting = true
        defer { isSubmitting = false }
        failures = [:]
        switch submitMode {
        case .transaction: await submitTransaction(session.dataPlane)
        case .batch: await submitBatches(session.dataPlane)
        }
        rebuildRows()
    }

    private func submitTransaction(_ dataPlane: any DynamoDBDataPlane) async {
        let plan = changes.transactionPlan(tableName: table, onlyIfUnchanged: onlyIfUnchanged)
        guard plan.count <= DynamoDBTransactWriteItemsRequest.maxItems else {
            notice = Notice(text: "A transaction takes at most \(DynamoDBTransactWriteItemsRequest.maxItems) writes, and these changes make "
                + "\(plan.count). Submit them as a batch, or fewer at a time.", isError: true)
            return
        }
        let request = DynamoDBTransactWriteItemsRequest(transactItems: plan.map(\.write), returnConsumedCapacity: capacityMode(write: true))
        do {
            let reply = try await dataPlane.transactWriteItems(request)
            logCapacity("TransactWriteItems", reply.consumedCapacity)
            let sent = changes.count
            changes.removeAll()
            notice = Notice(text: sent == 1 ? "1 change written." : "\(sent) changes written together.", isError: false)
            reread()
        } catch {
            if connection.noteFailure(error) { return }
            if let error = error as? DynamoDBError, !error.cancellationReasons.isEmpty {
                failures = DynamoDBItemChanges.failures(of: plan, reasons: error.cancellationReasons)
                let failed = failures.count
                notice = Notice(text: "The transaction was canceled, so nothing was written: "
                    + (failed == 1 ? "1 change failed." : "\(failed) changes failed.") + " Each says why.", isError: true)
            } else if let sentence = await notReadySentence(after: error) {
                notice = Notice(text: sentence, isError: true)
            } else {
                notice = Notice(text: DynamoDBOpenConnection.message(error), isError: true)
            }
        }
    }

    private func submitBatches(_ dataPlane: any DynamoDBDataPlane) async {
        var written = 0
        for chunk in changes.batchRequests() {
            let ids = Set(chunk.map(\.changeID))
            do {
                let reply = try await DynamoDBBatches.writeAll([table: chunk.map(\.write)], on: dataPlane, returnConsumedCapacity: capacityMode(write: true))
                logCapacity("BatchWriteItem", reply.consumedCapacity)
                changes.remove(ids)
                written += ids.count
            } catch {
                if connection.noteFailure(error) { return }
                let waiting = await notReadySentence(after: error)
                let message = waiting ?? DynamoDBOpenConnection.message(error)
                for id in ids { failures[id] = message }
                notice = Notice(text: (written == 0 ? "Nothing was written: " : "\(written) changes were written, then a batch failed: ") + message,
                                isError: true)
                reread()
                return
            }
        }
        notice = Notice(text: written == 1 ? "1 change written." : "\(written) changes written in batches.", isError: false)
        reread()
    }

    /// Reads the page shown again, after changes were written.
    private func reread() {
        run(keepingPage: true)
    }

    // MARK: Saved requests

    var queryTarget: QueryTarget {
        QueryTarget(connectionID: connection.id, connectionName: connection.name, database: connection.profile.effectiveRegion, collection: table)
    }

    /// Opens a saved or remembered request: its table must be this one. A parallel Scan reads in as many segments as it
    /// was saved with (at most 16, the most the tab offers).
    func load(_ saved: DynamoDBSavedRequest) {
        request = saved
        request.tableName = table
        request.totalSegments = nil
        let wanted = saved.operation == .scan ? max(1, saved.totalSegments ?? 1) : 1
        segments = Self.segmentChoices.last { $0 <= wanted } ?? 1
        if let indexName = saved.indexName, description?.index(named: indexName) == nil { request.indexName = nil }
        builder.limit = saved.limit
        readTextIntoBuilder()
        run()
    }

    /// Query Code: the request, a parallel Scan with its segments, as a program reading every page, in a sheet over the
    /// window.
    func showQueryCode() {
        guard let app else { return }
        DynamoDBQueryCodeSheet.show(savedRequest, connection: connection, settings: app.settings, over: hostWindow)
    }

    func save() {
        guard let queries = app?.queries else { return }
        SaveQuerySheet.show(body: .dynamoDBRequest(savedRequest), target: queryTarget, existing: savedQueryID, suggestedName: table, queries: queries,
                            over: hostWindow) { [weak self] id in self?.savedQueryID = id }
    }

    // MARK: Shared commands

    func canPerformSharedCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(DynamoDBWindowController.runQuery(_:)): canRun
        case #selector(DynamoDBWindowController.stopQuery(_:)): isRunning || isCounting
        case #selector(DynamoDBWindowController.saveQuery(_:)): description != nil
        case #selector(DynamoDBWindowController.showQueryCode(_:)): description != nil && app != nil
        case #selector(DynamoDBWindowController.showQueryHistory(_:)): true
        case #selector(DynamoDBWindowController.toggleQueryBuilder(_:)): true
        case #selector(DynamoDBWindowController.clearQuery(_:)): description != nil
        case #selector(DynamoDBWindowController.countDocuments(_:)): description != nil && !isCounting
        case #selector(DynamoDBWindowController.insertDocument(_:)): description != nil && !isReadOnly
        case #selector(DynamoDBWindowController.showTree(_:)), #selector(DynamoDBWindowController.showTable(_:)),
             #selector(DynamoDBWindowController.showJSON(_:)): true
        case #selector(DynamoDBWindowController.firstPage(_:)): !isRunning && pageIndex > 0
        case #selector(DynamoDBWindowController.previousPage(_:)): canGoToPrevious
        case #selector(DynamoDBWindowController.nextPage(_:)): canGoToNext
        case #selector(DynamoDBWindowController.lastPage(_:)): false
        case #selector(DynamoDBWindowController.setPageSize(_:)): true
        default: nil
        }
    }

    /// Opens the item editor (Add Item, Duplicate Item, Edit Item): a sheet over the window unless this is set (the
    /// self-test sets it to answer for the person).
    @ObservationIgnored var presentEditor: ((DynamoDBItemEditorRequest) -> Void)?
    /// Set by the view: shows Query History.
    var showsHistory = false

    func performSharedCommand(_ action: Selector, sender: Any?) {
        switch action {
        case #selector(DynamoDBWindowController.runQuery(_:)): run()
        case #selector(DynamoDBWindowController.stopQuery(_:)): stop()
        case #selector(DynamoDBWindowController.saveQuery(_:)): save()
        case #selector(DynamoDBWindowController.showQueryCode(_:)): showQueryCode()
        case #selector(DynamoDBWindowController.showQueryHistory(_:)): showsHistory.toggle()
        case #selector(DynamoDBWindowController.toggleQueryBuilder(_:)): showsBuilder.toggle()
        case #selector(DynamoDBWindowController.clearQuery(_:)): clearRequest()
        case #selector(DynamoDBWindowController.countDocuments(_:)): countItems()
        case #selector(DynamoDBWindowController.insertDocument(_:)): requestAdd()
        case #selector(DynamoDBWindowController.showTree(_:)): view = .tree
        case #selector(DynamoDBWindowController.showTable(_:)): view = .table
        case #selector(DynamoDBWindowController.showJSON(_:)): view = .json
        case #selector(DynamoDBWindowController.firstPage(_:)): firstPage()
        case #selector(DynamoDBWindowController.previousPage(_:)): previousPage()
        case #selector(DynamoDBWindowController.nextPage(_:)): nextPage()
        case #selector(DynamoDBWindowController.setPageSize(_:)):
            if let item = sender as? NSMenuItem { setPageSize(item.tag > 0 ? item.tag : nil) }
        default: break
        }
    }

    func updateSharedItem(_ menuItem: NSMenuItem) {
        switch menuItem.action {
        case #selector(DynamoDBWindowController.runQuery(_:)):
            menuItem.title = "Run " + request.operation.displayName
        case #selector(DynamoDBWindowController.toggleQueryBuilder(_:)):
            menuItem.title = showsBuilder ? "Hide Query Builder" : "Show Query Builder"
        case #selector(DynamoDBWindowController.showTree(_:)):
            menuItem.state = view == .tree ? .on : .off
        case #selector(DynamoDBWindowController.showTable(_:)):
            menuItem.state = view == .table ? .on : .off
        case #selector(DynamoDBWindowController.showJSON(_:)):
            menuItem.state = view == .json ? .on : .off
        case #selector(DynamoDBWindowController.setPageSize(_:)):
            menuItem.state = (menuItem.tag > 0 ? menuItem.tag : nil) == request.limit ? .on : .off
        case #selector(DynamoDBWindowController.lastPage(_:)):
            menuItem.toolTip = "DynamoDB reads forward from a key, so there's no last page to jump to."
        default:
            break
        }
    }

    // MARK: Item commands

    func requestAdd() {
        guard !isReadOnly else { return refuseWrite() }
        guard description != nil else {
            addsOnceDescribed = true
            return
        }
        present(DynamoDBItemEditorRequest(kind: .add, item: newItemTemplate, row: nil))
    }

    func requestDuplicate() {
        guard !isReadOnly, let row = selectedRows.first else { return }
        present(DynamoDBItemEditorRequest(kind: .duplicate, item: row.item, row: nil))
    }

    func requestEdit(_ row: DynamoDBItemRow? = nil) {
        guard let row = row ?? selectedRows.first else { return }
        present(DynamoDBItemEditorRequest(kind: isReadOnly || row.state == .deleted ? .view : .edit, item: row.item, row: row))
    }

    func requestView(_ row: DynamoDBItemRow? = nil) {
        guard let row = row ?? selectedRows.first else { return }
        present(DynamoDBItemEditorRequest(kind: .view, item: row.item, row: row))
    }

    private func present(_ request: DynamoDBItemEditorRequest) {
        if let presentEditor { return presentEditor(request) }
        let state = DynamoDBItemEditorState(request: request, table: description)
        state.saved = { [weak self] item in self?.editorFinished(request, item: item) }
        DynamoDBItemEditorSheet.show(state, over: hostWindow)
    }

    /// The editor's item came back.
    func editorFinished(_ request: DynamoDBItemEditorRequest, item: DynamoDBItem) {
        switch request.kind {
        case .add, .duplicate: addItem(item)
        case .edit: if let row = request.row.flatMap({ self.row($0.id) }) ?? request.row { setItem(item, of: row) }
        case .view: break
        }
    }

    // MARK: Builder drops

    /// An attribute dropped on the builder's filter, or added from the results: a row for it.
    func addFilterRow(path: String, value: DynamoDBValue?, to groupID: UUID? = nil, at index: Int? = nil) {
        let keys = target.keys
        if request.operation == .query, let value, keys.names.contains(path) {
            // A key attribute goes in the key condition: a Query's filter can't name one.
            changeBuilder { $0.setKeyValue(path, value: value, target: target) }
            return
        }
        changeBuilder { $0.filter.add(DynamoDBFilterCondition.forDropped(path: path, value: value), to: groupID, at: index) }
        showsBuilder = true
    }

    func addProjection(path: String) {
        changeBuilder { $0.project(path) }
        showsBuilder = true
    }
}

/// What the item editor opens for.
struct DynamoDBItemEditorRequest: Identifiable {
    enum Kind {
        case add, duplicate, edit, view
    }

    let id = UUID()
    var kind: Kind
    var item: DynamoDBItem
    var row: DynamoDBItemRow?
}
