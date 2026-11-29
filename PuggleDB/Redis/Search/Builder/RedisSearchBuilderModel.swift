import AppKit
import Observation
import PuggleDBKit

/// The visual query builder's state, wherever it's docked (the Search tab's query page, or a Workbench): the search
/// being built (`RedisQueryBuilder`), the index's fields from `FT.INFO` (the palette, and what the checks check
/// against), the clauses selected for the keyboard's and the context menus' commands, TAG values offered from
/// `FT.TAGVALS`, and the server's opinion of the query (`FT.EXPLAIN`). Every change can be undone.
///
/// The host says what Use in Editor and Run do (`onUseInEditor`, `onRun`) and what closing the panel does.
@Observable
final class RedisSearchBuilderModel {
    let connection: RedisOpenConnection
    /// The search being built.
    private(set) var builder: RedisQueryBuilder
    /// The index's `FT.INFO`, once read.
    private(set) var info: RedisIndexInfo?
    /// The index's fields, as the builder offers them.
    private(set) var fields: [RedisQueryBuilderField] = []
    private(set) var isLoadingFields = false
    /// Why the index's fields couldn't be read.
    private(set) var fieldsError: String?
    /// Whether the header offers a choice of index (in a Workbench; the query page's index is its own).
    var allowsIndexChoice = false
    /// The indexes the header offers.
    private(set) var indexNames: [String] = []
    /// The clauses and groups selected (for Group, Move Up, Move Down, Delete).
    var selection: Set<UUID> = []
    /// A clause just added, whose editor takes the keyboard.
    var focusID: UUID?
    /// Why a hand-written search couldn't be shown in the builder, or a stored one opened.
    var note: String?
    /// What the server said when the query was checked with it.
    private(set) var serverCheck: ServerCheck = .none
    /// TAG fields' values, as `FT.TAGVALS` gave them, by field.
    private(set) var tagValues: [String: [String]] = [:]
    /// The vector being fetched from a document, by the clause (or the vector search, by the root's ID).
    private(set) var fetchingVector: UUID?
    /// Why a vector couldn't be taken from a document.
    var vectorError: String?
    /// The builder's own Undo.
    @ObservationIgnored let undoManager = UndoManager()

    /// Use in Editor: the command as a line.
    @ObservationIgnored var onUseInEditor: ((String) -> Void)?
    /// Run: the builder to run.
    @ObservationIgnored var onRun: ((RedisQueryBuilder) -> Void)?
    /// The panel's close button.
    @ObservationIgnored var onClose: (() -> Void)?
    /// Read the Editor: the host editor's search, for the builder to read.
    @ObservationIgnored var onReadEditor: (() -> String?)?
    @ObservationIgnored private var infoTask: Task<Void, Never>?
    @ObservationIgnored private var checkTask: Task<Void, Never>?

    /// What `FT.EXPLAIN` made of the query.
    enum ServerCheck: Equatable {
        case none
        case checking
        /// The server reads it, for this command.
        case fine(String)
        /// The server refused it, with why.
        case failed(String)
    }

    init(connection: RedisOpenConnection, index: String = "") {
        self.connection = connection
        builder = RedisQueryBuilder(index: index)
        // Each change is a step of its own, even several made at once (a drop that adds and groups).
        undoManager.groupsByEvent = false
    }

    /// A builder for a host other than the Search tab (a Workbench's ⌘B): it offers a choice of index (listing them
    /// now), puts its command into the host's editor with Use in Editor, runs it with Run, and closes with the panel's
    /// close button. Show it with `RedisSearchBuilderPanel(model:)`.
    static func hosted(on connection: RedisOpenConnection, useInEditor: @escaping (String) -> Void, run: @escaping (RedisQueryBuilder) -> Void,
                       close: @escaping () -> Void, readEditor: (() -> String?)? = nil) -> RedisSearchBuilderModel {
        let model = RedisSearchBuilderModel(connection: connection)
        model.allowsIndexChoice = true
        model.onUseInEditor = useInEditor
        model.onRun = run
        model.onClose = close
        model.onReadEditor = readEditor
        model.loadIndexNames()
        return model
    }

    // MARK: The index

    /// Builds a search on an index, reading its fields (from `info` when it's at hand). What was built on another
    /// index is cleared.
    func setIndex(_ name: String, info: RedisIndexInfo? = nil) {
        guard name != builder.index || self.info == nil else { return }
        if name != builder.index {
            let mode = builder.mode
            builder = RedisQueryBuilder(index: name, mode: mode)
            selection = []
            undoManager.removeAllActions()
            serverCheck = .none
            tagValues = [:]
            note = nil
        }
        if let info {
            indexInfoChanged(info)
        } else {
            reloadInfo(for: name)
        }
    }

    /// The index's `FT.INFO` was read again (by the index list).
    func indexInfoChanged(_ info: RedisIndexInfo) {
        guard info.name == builder.index else { return }
        self.info = info
        fields = RedisQueryBuilder.fields(of: info)
        fieldsError = nil
    }

    /// Reads the index's `FT.INFO` for its fields.
    func reloadInfo(for name: String) {
        guard let session = connection.session, !name.isEmpty else { return }
        infoTask?.cancel()
        isLoadingFields = true
        infoTask = Task { [weak self] in
            do {
                let info = try await RedisIndexes.info(name, session: session)
                guard let self, !Task.isCancelled else { return }
                isLoadingFields = false
                indexInfoChanged(info)
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                isLoadingFields = false
                if connection.noteFailure(error) { return }
                fieldsError = error.localizedDescription
            }
        }
    }

    /// Lists the indexes for the header's choice (in a Workbench).
    func loadIndexNames() {
        guard let session = connection.session, connection.capabilities.search else { return }
        Task { [weak self] in
            let names = (try? await RedisIndexes.names(session: session)) ?? []
            guard let self else { return }
            indexNames = names
            if builder.index.isEmpty, let first = names.first { setIndex(first) }
        }
    }

    /// The field with a name.
    func field(named name: String?) -> RedisQueryBuilderField? {
        guard let name else { return nil }
        return fields.first { $0.name == name }
    }

    /// The palette's sections: fields grouped by type.
    var palette: [RedisQueryBuilderPaletteSection] { RedisQueryBuilder.palette(for: fields) }

    // MARK: Editing

    /// Changes the search, so Undo can take it back.
    func edit(_ actionName: String = "Change Search", _ change: (inout RedisQueryBuilder) -> Void) {
        let before = builder
        change(&builder)
        guard builder != before else { return }
        registerUndo(restoring: before, actionName: actionName)
        serverCheck = .none
    }

    private func registerUndo(restoring previous: RedisQueryBuilder, actionName: String) {
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: self) { model in
            let current = model.builder
            model.builder = previous
            model.serverCheck = .none
            model.registerUndo(restoring: current, actionName: actionName)
        }
        undoManager.setActionName(actionName)
        undoManager.endUndoGrouping()
    }

    /// Replaces the whole search (a saved search, a sample, text read back), on its index.
    func replace(with newBuilder: RedisQueryBuilder) {
        let before = builder
        let indexChanged = newBuilder.index != builder.index
        builder = newBuilder
        note = nil
        selection = []
        serverCheck = .none
        if indexChanged {
            info = nil
            fields = []
            tagValues = [:]
            undoManager.removeAllActions()
            reloadInfo(for: newBuilder.index)
        } else {
            registerUndo(restoring: before, actionName: "Replace Search")
        }
    }

    /// Reads a hand-written search into the builder, keeping what's selected where it says the same; when the builder
    /// can't show it, `note` says why and nothing changes.
    @discardableResult
    func read(_ text: String) -> Bool {
        do {
            var read = try builder.reading(text, fields: fields)
            if read.index.isEmpty { read.index = builder.index }
            if !builder.index.isEmpty, read.index != builder.index, !allowsIndexChoice {
                note = "That search is on “\(read.index)”, not on “\(builder.index)”; open it on its own index’s page."
                return false
            }
            replace(with: read)
            return true
        } catch {
            note = error.localizedDescription
            return false
        }
    }

    /// Clear: every clause, the vector search and every step go; the options stay.
    func clear() {
        edit("Clear") { $0.clear() }
        selection = []
    }

    /// Adds a clause for a field (nil: text in every TEXT field), or the vector search for a VECTOR field when there's
    /// none, to a group (the root by default); the new clause is selected and takes the keyboard.
    func add(_ field: RedisQueryBuilderField?, to group: UUID? = nil, at index: Int? = nil) {
        var added: UUID?
        edit("Add Clause") { builder in
            if let field {
                added = builder.drop(field, into: group, at: index)
            } else {
                added = builder.addClause(for: nil, to: group, at: index)
            }
        }
        if let added {
            selection = [added]
            focusID = added
        }
    }

    // MARK: Selection commands

    /// The selected items in reading order, without the root.
    var selectedItems: [UUID] {
        selection.filter { $0 != builder.root.id && builder.item($0) != nil }.sorted { lhs, rhs in
            readingIndex(lhs) < readingIndex(rhs)
        }
    }

    private func readingIndex(_ id: UUID) -> Int {
        var order: [UUID] = []
        func visit(_ group: RedisQueryBuilderGroup) {
            for item in group.items {
                order.append(item.id)
                if case .group(let inner) = item { visit(inner) }
            }
        }
        visit(builder.root)
        return order.firstIndex(of: id) ?? Int.max
    }

    var canGroupSelection: Bool { !selectedItems.isEmpty }
    var canMoveSelectionUp: Bool {
        guard selectedItems.count == 1, let id = selectedItems.first, let location = builder.location(of: id) else { return false }
        return location.index > 0
    }
    var canMoveSelectionDown: Bool {
        guard selectedItems.count == 1, let id = selectedItems.first, let location = builder.location(of: id),
              let group = builder.group(location.group) else { return false }
        return location.index + 1 < group.items.count
    }

    /// Group Selected (⌥⌘G): the selected clauses in a new All group.
    func groupSelection(_ match: RedisQueryBuilderGroup.Match = .all) {
        let ids = selectedItems
        var group: UUID?
        edit("Group Clauses") { group = $0.groupItems(ids, match: match) }
        if let group { selection = [group] }
    }

    func moveSelectionUp() {
        guard let id = selectedItems.first, selectedItems.count == 1 else { return }
        edit("Move Up") { $0.moveUp(id) }
    }

    func moveSelectionDown() {
        guard let id = selectedItems.first, selectedItems.count == 1 else { return }
        edit("Move Down") { $0.moveDown(id) }
    }

    func deleteSelection() {
        let ids = selectedItems
        guard !ids.isEmpty else { return }
        edit(ids.count == 1 ? "Delete Clause" : "Delete Clauses") { builder in
            for id in ids { builder.remove(id) }
        }
        selection = []
    }

    /// Selects an item: alone, or added to (or taken from) the selection with ⌘ or ⇧.
    func select(_ id: UUID, extending: Bool) {
        if extending {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        } else {
            selection = [id]
        }
    }

    // MARK: Drag and drop

    /// What a drop on the canvas does.
    enum DropTarget: Equatable {
        /// At the end of a group.
        case end(group: UUID)
        /// Before an item, in its group (reordering).
        case before(item: UUID)
        /// Onto an item's edge: both go into a new group.
        case wrap(item: UUID)
    }

    /// Drops fields (from the palette, or field names from elsewhere) or the builder's own items on the canvas.
    func drop(_ parts: [QueryPartDrag], on target: DropTarget) {
        for part in parts {
            switch part.kind {
            case .field:
                guard let name = part.field else { continue }
                let field = field(named: name)
                guard field != nil || name.isEmpty else { continue }
                switch target {
                case .end(let group): add(field, to: group)
                case .before(let item):
                    guard let location = builder.location(of: item) else { continue }
                    add(field, to: location.group, at: location.index)
                case .wrap(let item):
                    var added: UUID?
                    edit("Group Clauses") { builder in
                        guard let location = builder.location(of: item) else { return }
                        added = field.flatMap { builder.drop($0, into: location.group, at: location.index + 1) }
                            ?? (field == nil ? builder.addClause(for: nil, to: location.group, at: location.index + 1) : nil)
                        if let added { builder.wrap(added, with: item) }
                    }
                    if let added {
                        selection = [added]
                        focusID = added
                    }
                }
            case .item:
                guard let id = part.id else { continue }
                if builder.pipeline.contains(where: { $0.id == id }) { continue }
                switch target {
                case .end(let group):
                    edit("Move Clause") { builder in
                        let count = builder.group(group)?.items.count ?? 0
                        builder.move(id, to: group, at: count)
                    }
                case .before(let item):
                    guard item != id else { continue }
                    edit("Move Clause") { builder in
                        guard let location = builder.location(of: item) else { return }
                        builder.move(id, to: location.group, at: location.index)
                    }
                case .wrap(let item):
                    guard item != id else { continue }
                    var group: UUID?
                    edit("Group Clauses") { group = $0.wrap(id, with: item) }
                    if let group { selection = [group] }
                }
            case .projection, .sort:
                continue
            }
        }
    }

    /// Moves a pipeline step dropped before another (or to the end, for nil).
    func dropStep(_ id: UUID, before target: UUID?) {
        guard id != target, let from = builder.pipeline.firstIndex(where: { $0.id == id }) else { return }
        let destination = target.flatMap { target in builder.pipeline.firstIndex { $0.id == target } } ?? builder.pipeline.count
        edit("Move Step") { $0.moveSteps(fromOffsets: IndexSet(integer: from), toOffset: destination) }
    }

    // MARK: Checks

    /// What's wrong or worth knowing, checked against the index's fields once they're read.
    var problems: [RedisQueryBuilderProblem] {
        builder.problems(fields: fields.isEmpty ? nil : fields)
    }

    /// The problems about one clause, group, step or reducer.
    func problems(for id: UUID) -> [RedisQueryBuilderProblem] {
        problems.filter { $0.itemID == id }
    }

    /// Check with Server: `FT.EXPLAIN` of the query, which runs nothing.
    func checkWithServer() {
        guard let session = connection.session else { return }
        checkTask?.cancel()
        serverCheck = .checking
        let built = builder
        checkTask = Task { [weak self] in
            let error = await built.validateOnServer(session: session)
            guard let self, !Task.isCancelled else { return }
            if let error {
                if connection.noteFailure(error) { return }
                serverCheck = .failed(error.localizedDescription)
            } else {
                serverCheck = builder == built ? .fine(built.line) : .none
            }
        }
    }

    // MARK: Values from the server

    /// A TAG field's values (`FT.TAGVALS`), read once for the value menu.
    func loadTagValues(for field: String) {
        guard tagValues[field] == nil, let session = connection.session, !builder.index.isEmpty else { return }
        tagValues[field] = []
        let index = builder.index
        Task { [weak self] in
            let values = (try? await RedisIndexes.tagValues(index: index, field: field, session: session)) ?? []
            self?.tagValues[field] = values.map { String(decoding: $0, as: UTF8.self) }
        }
    }

    /// Takes a vector from another document's field (`HGET`, or `JSON.GET` of its path) for a vector range clause or
    /// (with the root's ID) the vector search.
    func fetchVector(key: String, for id: UUID, fieldName: String) {
        guard let session = connection.session, let field = field(named: fieldName) else { return }
        let keyType = info?.definition.keyType ?? .hash
        fetchingVector = id
        vectorError = nil
        Task { [weak self] in
            do {
                let vector = try await RedisQueryBuilder.vector(fromKey: RedisKey(key), field: field.identifier, keyType: keyType,
                                                                dataType: field.vector?.dataType ?? .float32, dimensions: field.vector?.dimensions,
                                                                session: session)
                guard let self else { return }
                fetchingVector = nil
                setVector(vector, for: id)
            } catch {
                guard let self else { return }
                fetchingVector = nil
                if connection.noteFailure(error) { return }
                vectorError = error.localizedDescription
            }
        }
    }

    /// Sets the vector of a vector range clause, or (for the root's ID) of the vector search.
    func setVector(_ vector: RedisQueryBuilderVector, for id: UUID) {
        edit("Change Vector") { builder in
            if id == builder.root.id {
                builder.vectorSearch?.vector = vector
            } else {
                builder.updateClause(id) { clause in
                    if case .vectorRange(var range) = clause.condition {
                        range.vector = vector
                        clause.condition = .vectorRange(range)
                    }
                }
            }
        }
    }

    func close() {
        infoTask?.cancel()
        checkTask?.cancel()
    }
}
