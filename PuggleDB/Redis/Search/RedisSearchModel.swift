import AppKit
import Observation
import PuggleDBKit

/// A Search tab's state: a logical database's search indexes, the index chosen, the query on it (typed, or built in
/// the visual query builder) and its results (Search area).
///
/// The tab has two pages: the index list (with each index's details beside it) and the query page of one index (the
/// editor or the Query Library over the results, with the visual query builder or the index's details docked on the
/// right). Search indexes live in database 0 only: in any other database the tab says so and offers database 0.
@Observable
final class RedisSearchModel: RedisDatabaseTabModel {
    /// The tab's two pages.
    enum Page: Hashable {
        /// Every index, with its numbers.
        case indexes
        /// One index's query page (`selectedIndex`).
        case query
    }

    /// Whether the tab can show indexes now, and if not, why.
    enum Availability: Equatable {
        case connecting
        /// The connection failed or was lost, with why.
        case failed(String)
        /// The server has no search.
        case noSearch
        /// The tab is on a logical database other than 0, where no index can live.
        case otherDatabase
        case available
    }

    /// What the right side of the query page shows.
    enum SidePanel: Hashable {
        case builder
        case details
    }

    /// What the top of the query page shows.
    enum QueryPane: Hashable {
        case editor
        case library
    }

    let connection: RedisOpenConnection
    private(set) var database: Int
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// The index chosen, if any: the query page's.
    private(set) var selectedIndex: String?
    /// The saved search last opened (its index, command and builder state), and the saved query it came from. Its
    /// command is put in the editor, and its builder state in the builder, as it's opened.
    private(set) var pendingSearch: RedisSavedSearch?
    var savedQueryID: UUID?

    var page: Page = .indexes

    // MARK: The index list

    /// The indexes whose `FT.INFO` was read, in name order.
    private(set) var indexes: [RedisIndexInfo] = []
    /// The indexes whose `FT.INFO` failed, with why.
    private(set) var failures: [RedisIndexListFailure] = []
    /// Whether the list has been read at least once.
    private(set) var hasListed = false
    private(set) var isListing = false
    /// Why the list couldn't be read.
    private(set) var listError: String?
    /// The index list's filter: names containing it, ignoring case.
    var filter = ""
    /// The index selected in the list (its details show beside it).
    var listSelection: String?
    /// Whether the index list shows the selected index's details on the right.
    var showsListDetails = true
    /// A sentence about what just happened (a sample loaded, an index deleted), or what went wrong.
    var notice: RedisSearchNotice?
    /// Something being done to the indexes (loading sample data, deleting), for a progress line.
    private(set) var busy: String?

    // MARK: The query page

    /// The editor, its runs and their results.
    let query: RedisSearchQueryModel
    /// The visual query builder for the selected index.
    let builder: RedisSearchBuilderModel
    /// What the query page shows on its right, if anything.
    var sidePanel: SidePanel?
    var queryPane: QueryPane = .editor

    @ObservationIgnored private var listTask: Task<Void, Never>?
    @ObservationIgnored private var followTask: Task<Void, Never>?

    init(connection: RedisOpenConnection, database: Int) {
        self.connection = connection
        self.database = database
        query = RedisSearchQueryModel(connection: connection)
        builder = RedisSearchBuilderModel(connection: connection)
        query.search = self
        builder.onUseInEditor = { [weak self] line in self?.useInEditor(line) }
        builder.onRun = { [weak self] built in self?.query.run(built) }
        builder.onClose = { [weak self] in
            if self?.sidePanel == .builder { self?.sidePanel = nil }
        }
        builder.onReadEditor = { [weak self] in self?.query.commandTextAtCaret }
    }

    var showsBuilder: Bool { page == .query && sidePanel == .builder }

    var availability: Availability {
        guard connection.session != nil else {
            if case .failed(let message) = connection.state { return .failed(message) }
            return .connecting
        }
        guard connection.capabilities.search else { return .noSearch }
        guard RedisIndexes.supports(database: database) else { return .otherDatabase }
        return .available
    }

    /// Whether changes can be made: the connection isn't read-only (the client refuses writes there anyway).
    var canChange: Bool { availability == .available && !connection.isReadOnly }

    // MARK: Showing indexes

    /// Shows an index: the explorer's index rows open Search with it chosen, on its query page.
    func show(index: String) {
        let changed = selectedIndex != index
        selectedIndex = index
        page = .query
        if changed {
            query.indexChanged(to: index)
            builder.setIndex(index, info: info(named: index))
        }
        if listSelection == nil { listSelection = index }
    }

    /// Opens a saved search: its index, its command (and the visual query builder's state, when it was built there).
    func load(_ search: RedisSavedSearch, savedQueryID: UUID?) {
        show(index: search.index)
        pendingSearch = search
        self.savedQueryID = savedQueryID
        query.replaceText(search.command)
        query.problem = nil
        queryPane = .editor
        if let data = search.builder {
            do {
                builder.replace(with: try RedisQueryBuilder.decode(data))
                sidePanel = .builder
            } catch {
                builder.note = error.localizedDescription
            }
        }
    }

    /// Back to the index list.
    func showIndexList() {
        page = .indexes
        if let selectedIndex { listSelection = selectedIndex }
    }

    func switchDatabase(to database: Int) {
        self.database = database
        listTask?.cancel()
        indexes = []
        failures = []
        hasListed = false
        listError = nil
        notice = nil
        page = .indexes
        selectedIndex = nil
        query.indexChanged(to: nil)
        if availability == .available { refresh() }
    }

    func refresh() {
        guard availability == .available else { return }
        listIndexes()
        if page == .query, let selectedIndex { builder.reloadInfo(for: selectedIndex) }
    }

    func close() {
        listTask?.cancel()
        followTask?.cancel()
        query.close()
        builder.close()
    }

    /// Lists the indexes the first time the tab can (and again after the connection comes back).
    func listIfNeeded() {
        guard availability == .available, !hasListed, !isListing else { return }
        listIndexes()
    }

    // MARK: Listing

    /// Reads every index's `FT.INFO` again. While an index is still indexing what existed when it was made, the list
    /// is read again every second and a half until it's done.
    func listIndexes() {
        guard let session = connection.session, availability == .available else { return }
        listTask?.cancel()
        isListing = true
        listTask = Task { [weak self] in
            do {
                let list = try await RedisIndexes.list(session: session)
                guard let self, !Task.isCancelled else { return }
                apply(list)
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                isListing = false
                if connection.noteFailure(error) { return }
                listError = error.localizedDescription
                hasListed = true
            }
        }
    }

    private func apply(_ list: RedisIndexList) {
        indexes = list.indexes
        failures = list.failures
        listError = nil
        hasListed = true
        isListing = false
        let names = Set(allNames)
        if let selection = listSelection, !names.contains(selection) { listSelection = nil }
        if listSelection == nil { listSelection = selectedIndex.flatMap { names.contains($0) ? $0 : nil } ?? allNames.first }
        if let selectedIndex, let info = info(named: selectedIndex) { builder.indexInfoChanged(info) }
        followIndexing()
    }

    /// Reads the list again soon while an index is still indexing.
    private func followIndexing() {
        followTask?.cancel()
        guard indexes.contains(where: \.isIndexing) else { return }
        followTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, !Task.isCancelled, availability == .available else { return }
            listIndexes()
        }
    }

    /// Every index's name, those whose `FT.INFO` failed too, in name order.
    var allNames: [String] {
        (indexes.map(\.name) + failures.map(\.name)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// An index's `FT.INFO`, as last read.
    func info(named name: String) -> RedisIndexInfo? {
        indexes.first { $0.name == name }
    }

    /// Why an index's `FT.INFO` failed, when it did.
    func failure(named name: String) -> RedisIndexListFailure? {
        failures.first { $0.name == name }
    }

    /// The rows the index list shows: indexes whose name contains the filter.
    var rows: [RedisSearchIndexRow] {
        let wanted = filter.trimmingCharacters(in: .whitespaces)
        let all = indexes.map { RedisSearchIndexRow(info: $0) } + failures.map { RedisSearchIndexRow(failure: $0) }
        return all.filter { wanted.isEmpty || $0.name.range(of: wanted, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    // MARK: The index's saved searches

    /// The saved searches on an index of this connection (or saved without a connection), by name.
    func savedSearches(on index: String, in library: QueryLibrary) -> [SavedQuery] {
        library.queries.filter { query in
            guard case .redisSearch(let search) = query.body, search.index == index else { return false }
            return query.target.map { $0.connectionID == connection.id || $0.connectionID == nil } ?? true
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Where a search on an index runs, for saved searches and the history.
    func target(for index: String) -> QueryTarget {
        QueryTarget(connectionID: connection.id, connectionName: connection.name, database: String(RedisIndexes.database), collection: index)
    }

    // MARK: Opening the editor and the builder

    /// Puts a command into the editor (the builder's Use in Editor), on the editor pane.
    func useInEditor(_ line: String) {
        query.replaceText(line)
        queryPane = .editor
    }

    /// Shows or hides the visual query builder (⌘B). Opening it on an empty builder reads the editor's search into it,
    /// when the builder can show it.
    func toggleBuilder() {
        guard page == .query else { return }
        if sidePanel == .builder {
            sidePanel = nil
            return
        }
        if builder.builder.isEmpty, let text = query.commandTextAtCaret, !text.isEmpty {
            builder.read(text)
        }
        sidePanel = .builder
    }

    /// Shows or hides the index's details on the query page.
    func toggleDetails() {
        guard page == .query else {
            showsListDetails.toggle()
            return
        }
        sidePanel = sidePanel == .details ? nil : .details
    }

    // MARK: Sample data

    /// Loads a sample dataset into database 0 (never overwriting anything), then opens its index's Query Library with
    /// the searches worth trying on it. Returns what went wrong, if anything.
    @discardableResult
    func loadSample(_ dataset: RedisSearchSampleDataset, namespace: String = "") async -> String? {
        guard let session = connection.session, canChange else { return "Connect to a server with search first." }
        if connection.isProduction {
            let window = hostWindow?.windowController as? RedisWindowController
            guard await window?.confirm(.edit, on: connection, title: "Load the sample data on a production connection?",
                                        message: "\(dataset.keys.count) keys and the index “\(namespace + dataset.index.name)” are written to database 0.",
                                        action: "Load Sample Data") ?? false else { return "The sample data wasn’t loaded." }
        }
        busy = "Loading “\(dataset.title)”…"
        defer { busy = nil }
        do {
            let load = try await RedisSearchSampleData.load(dataset, namespace: namespace, session: session)
            notice = RedisSearchNotice(text: "Loaded “\(dataset.title)”: \(load.keyCount) keys, searchable with the index “\(load.index)”.", isError: false)
            await connection.refreshKeyspace()
            await connection.loadSearchIndexes(in: RedisIndexes.database)
            listIndexes()
            show(index: load.index)
            queryPane = .library
            return nil
        } catch is CancellationError {
            return "Stopped."
        } catch {
            if connection.noteFailure(error) { return error.localizedDescription }
            return error.localizedDescription
        }
    }

    // MARK: Deleting indexes

    /// Delete Index…: asks first (with “also delete its documents”, which is confirmed as a bulk change, by typing the
    /// connection's name on a production connection, and “also delete its saved searches” when it has any), then
    /// drops the index.
    func deleteIndex(_ name: String, app: AppModel) async {
        guard connection.session != nil, canChange else { return }
        let documents = info(named: name)?.documentCount ?? 0
        let saved = savedSearches(on: name, in: app.queries.library)
        let alert = NSAlert()
        alert.messageText = "Delete the search index “\(name)”?"
        alert.informativeText = "The index is dropped. Its documents stay unless you delete them too; that can’t be undone."
        let documentsBox = NSButton(checkboxWithTitle: documents == 1 ? "Also delete its document" : "Also delete its \(documents.formatted()) documents",
                                    target: nil, action: nil)
        let savedBox = NSButton(checkboxWithTitle: saved.count == 1 ? "Also delete its saved search" : "Also delete its \(saved.count) saved searches",
                                target: nil, action: nil)
        let stack = NSStackView(views: [documentsBox] + (saved.isEmpty ? [] : [savedBox]))
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.frame = NSRect(x: 0, y: 0, width: 300, height: saved.isEmpty ? 20 : 46)
        alert.accessoryView = stack
        alert.addButton(withTitle: "Delete Index").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard await CollectionTabModel.confirm(alert, over: hostWindow) else { return }
        let deletingDocuments = documentsBox.state == .on
        if deletingDocuments, connection.isProduction {
            let window = hostWindow?.windowController as? RedisWindowController
            guard await window?.confirm(.bulk, on: connection, title: "Delete “\(name)” and its documents?",
                                        message: "The index and its \(documents.formatted()) documents are deleted for good.",
                                        action: "Delete Index and Documents") ?? false else { return }
        }
        await drop(name, deletingDocuments: deletingDocuments, savedSearches: savedBox.state == .on ? Set(saved.map(\.id)) : [], app: app)
    }

    /// Drops an index (once Delete Index… has asked), deleting its documents too when asked (`DD`), and the saved
    /// searches given. Says how it went in `notice`; true when it was dropped.
    @discardableResult
    func drop(_ name: String, deletingDocuments: Bool, savedSearches: Set<UUID> = [], app: AppModel) async -> Bool {
        guard let session = connection.session, canChange else { return false }
        busy = "Deleting “\(name)”…"
        defer { busy = nil }
        do {
            try await RedisIndexes.drop(name, deletingDocuments: deletingDocuments, session: session)
            if !savedSearches.isEmpty { app.queries.edit { $0.remove(savedSearches) } }
            notice = RedisSearchNotice(text: deletingDocuments ? "Deleted the index “\(name)” and its documents." : "Deleted the index “\(name)”; its documents stay.",
                                       isError: false)
            if selectedIndex == name {
                selectedIndex = nil
                page = .indexes
                query.indexChanged(to: nil)
            }
            if deletingDocuments { await connection.refreshKeyspace() }
            await connection.loadSearchIndexes(in: RedisIndexes.database)
            listIndexes()
            return true
        } catch is CancellationError {
            return false
        } catch {
            if connection.noteFailure(error) { return false }
            notice = RedisSearchNotice(text: error.localizedDescription, isError: true)
            return false
        }
    }

    /// Called once an index was made (or changed) by the wizard: the list is read again and the index's query page
    /// opens.
    func indexCreated(_ name: String, change: RedisIndexChange, added: Bool) {
        var text = added ? "Added the fields to “\(name)”." : "Made the index “\(name)”."
        if !change.alsoSentTo.isEmpty {
            text += " The cluster has no search coordinator, so it was also sent to \(change.alsoSentTo.map(\.address).joined(separator: ", "))."
        }
        notice = RedisSearchNotice(text: text, isError: false)
        Task {
            await connection.loadSearchIndexes(in: RedisIndexes.database)
        }
        listIndexes()
        show(index: name)
        if added { builder.reloadInfo(for: name) }
    }

    // MARK: Browsing keys

    /// Browse Keys (and Keys Starting with …): the Browser of database 0, opened or brought forward, lists the keys of one
    /// of the index's prefixes (or every key, for an index without one) of the index's key type, read again from the start.
    func browseKeys(of index: String, prefix: String? = nil) {
        guard let workspace = connection.workspace else { return }
        let definition = info(named: index)?.definition
        let chosen = prefix ?? definition?.prefixes.first(where: { !$0.isEmpty })
        let pattern = chosen.map { RedisPattern.prefix(Data($0.utf8)) } ?? .all
        workspace.showKeys(matching: pattern.bytes, type: definition?.keyType.keyType, in: connection, database: RedisIndexes.database)
    }

    // MARK: Commands

    /// Whether one of the shared query commands can run on this tab now.
    func canPerform(_ action: Selector) -> Bool {
        typealias R = RedisWindowController
        switch action {
        case #selector(R.toggleQueryBuilder(_:)):
            return page == .query && availability == .available
        case #selector(R.runQuery(_:)), #selector(R.runScript(_:)):
            return page == .query && availability == .available && !query.isRunning && query.hasCommands
        case #selector(R.stopQuery(_:)):
            return query.isRunning
        case #selector(R.explainQuery(_:)), #selector(R.explainAnalyze(_:)):
            return page == .query && availability == .available && !query.isRunning && query.explainableCommand != nil
        case #selector(R.saveQuery(_:)):
            return page == .query && selectedIndex != nil && ((showsBuilder && !builder.builder.isEmpty) || query.hasCommands)
        case #selector(R.showQueryHistory(_:)):
            return page == .query && selectedIndex != nil
        case #selector(R.showQueryCode(_:)):
            return page == .query && query.hasCommands
        case #selector(R.toggleRawOutput(_:)):
            return true
        case #selector(R.clearResults(_:)):
            return !query.cards.isEmpty
        default:
            // Group Results doesn't apply: each command has a result of its own.
            return false
        }
    }
}

/// A sentence under the Search tab's header: what was done, or what went wrong.
struct RedisSearchNotice: Equatable {
    let text: String
    var isError = true
}

/// One row of the index list: an index with its numbers, or one whose `FT.INFO` failed.
nonisolated struct RedisSearchIndexRow: Identifiable, Hashable, Sendable {
    let name: String
    let info: RedisIndexInfo?
    /// Why `FT.INFO` failed, for a row without numbers.
    let failure: String?

    init(info: RedisIndexInfo) {
        name = info.name
        self.info = info
        failure = nil
    }

    init(failure: RedisIndexListFailure) {
        name = failure.name
        info = nil
        self.failure = failure.error.localizedDescription
    }

    var id: String { name }

    // Sortable columns (indexes whose FT.INFO failed sort first, at -1).
    var documents: Int64 { info?.documentCount ?? -1 }
    var records: Int64 { info?.recordCount ?? -1 }
    var terms: Int64 { info?.termCount ?? -1 }
    var fieldCount: Int { info?.fields.count ?? -1 }
    var progress: Double { info.map { $0.isIndexing ? $0.percentIndexed : 1 } ?? -1 }
    var indexingFailures: Int64 { info?.indexingFailures ?? -1 }
    var sortName: String { name.lowercased() }

    /// "dog:", "pup:" — or every key of its type.
    var prefixes: String {
        guard let definition = info?.definition else { return "" }
        let prefixes = definition.prefixes.filter { !$0.isEmpty }
        return prefixes.isEmpty ? "Every \(definition.keyType == .json ? "JSON document" : "hash")" : prefixes.map { "“\($0)”" }.joined(separator: ", ")
    }
}
