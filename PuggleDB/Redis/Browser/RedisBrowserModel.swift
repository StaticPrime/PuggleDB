import AppKit
import Observation
import PuggleDBKit

/// A Browser tab's state: a logical database's keys (scanned, filtered, as a list or a tree) and the selected key's value (Browser area).
///
/// Keys arrive a page at a time: SCAN with the filter's pattern and type (`RedisKeyScanner`), the one key an exact name
/// names, or in “search by values” mode the keys a search index finds (`RedisSearch.browse`). Scan More adds the next
/// page, Scan to the End keeps going until it's done (or Stop). Every key is kept once, whatever SCAN repeats. What the
/// list shows about each key (type, time to live, length, memory) is read only for the rows on screen, a moment after
/// they come into view. The tree is built off the main thread (`RedisKeyTreeStore`). The key list itself is AppKit
/// (`RedisKeyListController`, kept here so it lasts while another tab is in front).
@Observable
final class RedisBrowserModel: RedisDatabaseTabModel {
    /// Whether the pattern field filters key names, or a search index finds keys by their values.
    enum SearchMode: String {
        case keyName, values
    }

    /// How the list is sorted: by a column, either way.
    struct SortOrder: Equatable {
        enum Column: String { case name, ttl, length, memory, type }
        var column: Column = .name
        var ascending = true
    }

    let connection: RedisOpenConnection
    private(set) var database: Int
    @ObservationIgnored weak var hostWindow: NSWindow?

    // MARK: What's shown

    /// A list with columns, or a tree of folders; remembered for the connection's database.
    private(set) var viewMode: RedisBrowserViewMode = .tree
    private(set) var searchMode: SearchMode = .keyName
    /// The pattern field's text (applied with Return).
    var patternText = ""
    /// The filter the keys were scanned with.
    private(set) var filter = RedisKeyFilter.all
    /// The last patterns applied in this database, most recent first.
    private(set) var recentPatterns: [String] = []
    private(set) var sortOrder = SortOrder()

    // MARK: Search by values

    /// The server's search indexes, once listed.
    private(set) var indexes: [String]?
    private(set) var indexError: String?
    private(set) var isLoadingIndexes = false
    /// The index searched.
    private(set) var selectedIndex: String?
    /// The query field's text (applied with Return).
    var queryText = ""
    /// The query the keys were found with.
    private(set) var appliedQuery: String?
    private(set) var recentQueries: [String] = []

    // MARK: Keys

    /// Every key found, in the order they came, each once.
    @ObservationIgnored private(set) var keys: [RedisKey] = []
    @ObservationIgnored private var keySet = Set<RedisKey>()
    /// The keys in the list's order (`sortOrder`).
    @ObservationIgnored private(set) var sortedKeys: [RedisKey] = []
    /// Whether keys came while the tree showed, so the list sorts them in when it shows (rather than on every page).
    @ObservationIgnored private var sortedKeysAreStale = false
    /// What the list shows about each key, as far as it's been read.
    @ObservationIgnored private(set) var infos: [RedisKey: RedisKeyInfo] = [:]
    /// Keys whose type a page told (the filter's type, or an exact name's), before their information is read.
    @ObservationIgnored private var knownTypes: [RedisKey: RedisKeyType] = [:]
    @ObservationIgnored private var requestedInfo = Set<RedisKey>()
    /// How many keys are listed (for views to follow).
    private(set) var keyCount = 0
    /// Counts up whenever keys' information arrives.
    private(set) var infoRevision = 0
    /// Where a scan has got to; nil before the first page or in “search by values” mode.
    private(set) var scanState: RedisScanState?
    /// The last page of a search by values.
    private(set) var searchPage: RedisSearchBrowsePage?
    /// Whether the last page looked up one key by its exact name.
    private(set) var wasExactLookup = false
    private(set) var isScanning = false
    /// Whether Scan to the End is running.
    private(set) var isScanningToEnd = false
    private(set) var scanError: String?
    /// When the keys were last read from the start.
    private(set) var lastRefreshed: Date?

    // MARK: Tree

    @ObservationIgnored let treeStore = RedisKeyTreeStore()
    /// The tree as it was last built.
    @ObservationIgnored private(set) var treeSnapshot = RedisKeyTreeStore.Snapshot.empty
    /// The tree's open folders, remembered for the connection's database.
    @ObservationIgnored private(set) var expandedFolders = Set<RedisKeyTree.FolderID>()
    /// Counts up whenever a new tree arrives.
    private(set) var treeRevision = 0
    @ObservationIgnored private var pendingTreeKeys: [RedisKey] = []
    @ObservationIgnored private var treeFlushScheduled = false
    /// The last change handed to the tree, which the next one waits for, so changes reach it in order.
    @ObservationIgnored private var treeWork: Task<Void, Never>?

    // MARK: Selection

    /// The keys selected in the list or the tree.
    private(set) var selectedKeys: [RedisKey] = []
    /// The folder selected in the tree, when no key is.
    private(set) var selectedFolder: RedisKeyTree.Folder?
    /// The selected key's details (one key selected).
    private(set) var details: RedisKeyDetailsModel?
    /// Whether the key list is hidden, so a wide value has the whole tab.
    var isListCollapsed = false

    // MARK: Refreshing the list

    /// Whether the key list reads its keys again every `refreshInterval` seconds (while the window shows).
    private(set) var isAutoRefreshing = false
    /// Seconds between automatic refreshes (1 to 999.9); remembered for the connection's database.
    private(set) var refreshInterval: Double = 10
    @ObservationIgnored private var refreshTimer: Timer?

    // MARK: Notices

    /// A line under the filter bar: what went wrong, or what was done.
    var notice: RedisBrowserNotice?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    // MARK: Work

    /// The AppKit key list (a table and a tree), kept with the model.
    @ObservationIgnored lazy var listController = RedisKeyListController(model: self)
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    /// Counts up with every scan from the start, so pages of an older scan are dropped.
    @ObservationIgnored private var generation = 0
    /// Whether the server has arrays (`ARGET`), once asked.
    private(set) var hasArrays = false
    /// Whether a JSON key was shown to the Tips pane since the last scan from the start.
    @ObservationIgnored private var notedJSONKey = false
    #if DEBUG
    /// The longest a page of keys or a new tree took on the main thread, for the self-test.
    @ObservationIgnored var longestMainThreadStep: TimeInterval = 0
    #endif
    @ObservationIgnored private var memorySaveTask: Task<Void, Never>?

    init(connection: RedisOpenConnection, database: Int) {
        self.connection = connection
        self.database = database
        loadMemory()
        Task { [weak self] in
            await self?.start()
        }
    }

    // MARK: The tab

    func switchDatabase(to database: Int) {
        guard database != self.database else { return }
        saveMemory()
        connection.workspace?.inspector.tips.noteDatabaseSwitch(on: connection, from: self.database, to: database)
        self.database = database
        select([])
        searchMode = .keyName
        loadMemory()
        listController.viewModeChanged()
        startScan()
    }

    /// Refresh (⌘R): the keys read again from the start, with the same filter.
    func refresh() {
        startScan(keepingSelection: true)
    }

    func close() {
        scanTask?.cancel()
        refreshTimer?.invalidate()
        refreshTimer = nil
        details?.close()
        noticeTask?.cancel()
        saveMemory()
    }

    var app: AppModel? { connection.workspace?.app }
    var session: (any RedisSession)? { connection.session }
    /// The window's controller, for confirmations and sheets.
    var windowController: RedisWindowController? { hostWindow?.windowController as? RedisWindowController }
    /// The format values show in: the window's choice (Value ▸ Format).
    var format: RedisValueFormat { connection.workspace?.valueFormat ?? .unicode }
    /// Whether the list measures keys' memory: never on a production connection.
    var showsMemory: Bool { !connection.isProduction }
    /// Whether this tab is the one in front.
    var isFront: Bool { connection.workspace?.selectedTab?.browser === self }

    /// Why nothing can be changed, for a disabled control's tooltip; nil when changes are allowed.
    var readOnlyReason: String? {
        connection.isReadOnly ? "The connection is read-only: PuggleDB changes nothing on it. Turn off Read-Only in Edit Connection… to make changes." : nil
    }

    /// Whether keys can be changed: connected, and not read-only.
    var canChange: Bool { session != nil && !connection.isReadOnly }

    private func start() async {
        // The connection may still be connecting when the tab opens.
        for _ in 0..<400 where session == nil {
            if case .failed = connection.state { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard session != nil else { return }
        if keys.isEmpty, !isScanning { startScan() }
        Task { await probeArrays() }
    }

    /// Asks the server once whether it has arrays, for the type filter and New Key.
    private func probeArrays() async {
        guard let session, session.server.version >= RedisVersion(8) else { return }
        hasArrays = await RedisArrayKeys(session: session, database: database).isAvailable()
    }

    // MARK: Memory

    private func loadMemory() {
        guard let app else { return }
        let place = RedisBrowserMemory.place(connection.id, database: database, in: app.settings)
        viewMode = place.viewMode ?? .tree
        expandedFolders = place.folders
        recentPatterns = place.recentPatterns
        recentQueries = place.recentQueries
        refreshInterval = min(max(place.refreshInterval ?? 10, 1), 999.9)
    }

    /// Saves what's remembered about the database, soon (so expanding folders quickly writes once).
    private func scheduleMemorySave() {
        memorySaveTask?.cancel()
        memorySaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            self?.saveMemory()
        }
    }

    private func saveMemory() {
        guard let app else { return }
        let viewMode = viewMode, folders = expandedFolders, patterns = recentPatterns, queries = recentQueries, interval = refreshInterval
        RedisBrowserMemory.update(connection.id, database: database, in: app.settings) { place in
            place.viewMode = viewMode
            place.setFolders(folders)
            place.recentPatterns = patterns
            place.recentQueries = queries
            place.refreshInterval = interval
        }
    }

    // MARK: View mode and sorting

    /// Shows the keys as a list or a tree (View ▸ Show Keys as Tree ⌥⌘1, as List ⌥⌘2). The keys loaded stay.
    func setViewMode(_ mode: RedisBrowserViewMode) {
        guard mode != viewMode else { return }
        viewMode = mode
        if mode == .list, sortedKeysAreStale { resort() }
        listController.viewModeChanged()
        scheduleMemorySave()
    }

    /// Sorts the list by a column (its header was clicked).
    func setSortOrder(_ order: SortOrder) {
        guard order != sortOrder else { return }
        sortOrder = order
        resort()
    }

    /// Puts the keys in the list's order again: off the main thread when there are many.
    private func resort() {
        let order = sortOrder
        let keys = self.keys
        let infos = self.infos
        sortedKeysAreStale = false
        if keys.count < 5_000 {
            sortedKeys = Self.sorted(keys, by: order, infos: infos)
            listController.keysChanged()
            return
        }
        let generation = generation
        Task { [weak self] in
            let sorted = await Self.sortedOffMain(keys, by: order, infos: infos)
            guard let self, self.generation == generation, self.sortOrder == order, self.keys.count == sorted.count else { return }
            sortedKeys = sorted
            listController.keysChanged()
        }
    }

    @concurrent
    nonisolated private static func sortedOffMain(_ keys: [RedisKey], by order: SortOrder, infos: [RedisKey: RedisKeyInfo]) async -> [RedisKey] {
        sorted(keys, by: order, infos: infos)
    }

    /// Keys in a sort order. Keys whose time to live, length or memory isn't known yet go last, whichever way it sorts
    /// (and among themselves by name).
    nonisolated static func sorted(_ keys: [RedisKey], by order: SortOrder, infos: [RedisKey: RedisKeyInfo]) -> [RedisKey] {
        func number(_ key: RedisKey) -> Double? {
            guard let info = infos[key] else { return nil }
            switch order.column {
            case .ttl:
                switch info.ttl {
                case .expires(let milliseconds)?: return Double(milliseconds)
                case .persistent?: return order.ascending ? .greatestFiniteMagnitude : -.greatestFiniteMagnitude
                default: return nil
                }
            case .length: return info.length.map(Double.init)
            case .memory: return info.memoryUsage.bytes.map(Double.init)
            case .name, .type: return nil
            }
        }
        switch order.column {
        case .name:
            let ascending = keys.sorted(by: RedisKeyOrder.precedes)
            return order.ascending ? ascending : ascending.reversed()
        case .type:
            return keys.sorted { a, b in
                let ta = infos[a]?.type?.rawValue ?? "~"
                let tb = infos[b]?.type?.rawValue ?? "~"
                if ta != tb { return order.ascending ? ta < tb : ta > tb }
                return RedisKeyOrder.precedes(a, b)
            }
        case .ttl, .length, .memory:
            return keys.sorted { a, b in
                switch (number(a), number(b)) {
                case let (x?, y?) where x != y: return order.ascending ? x < y : x > y
                case (_?, nil): return true
                case (nil, _?): return false
                default: return RedisKeyOrder.precedes(a, b)
                }
            }
        }
    }

    /// New keys merged into the sorted list (by name), or the list sorted again (by anything else, when few).
    private func insertSorted(_ newKeys: [RedisKey]) {
        guard !newKeys.isEmpty else { return }
        guard sortOrder.column == .name else {
            sortedKeys += newKeys
            if keys.count < 5_000 { sortedKeys = Self.sorted(keys, by: sortOrder, infos: infos) }
            return
        }
        let ascending = sortOrder.ascending
        let page = newKeys.sorted { ascending ? RedisKeyOrder.precedes($0, $1) : RedisKeyOrder.precedes($1, $0) }
        if sortedKeys.isEmpty {
            sortedKeys = page
            return
        }
        var merged: [RedisKey] = []
        merged.reserveCapacity(sortedKeys.count + page.count)
        var i = 0
        var j = 0
        while i < sortedKeys.count, j < page.count {
            let pageFirst = ascending ? RedisKeyOrder.precedes(page[j], sortedKeys[i]) : RedisKeyOrder.precedes(sortedKeys[i], page[j])
            if pageFirst {
                merged.append(page[j])
                j += 1
            } else {
                merged.append(sortedKeys[i])
                i += 1
            }
        }
        merged += sortedKeys[i...]
        merged += page[j...]
        sortedKeys = merged
    }

    // MARK: Filters

    /// How many keys a page looks at before it stops without finding enough (Settings ▸ Results).
    private var keysToScan: Int {
        app?.settings.redisKeysToScan ?? RedisKeyScanner.defaultKeysToScan
    }

    /// The page size a scan asks for: 500 keys for the list, 10,000 for the tree.
    private var pageSize: Int {
        viewMode == .tree ? RedisKeyScanner.treePageSize : RedisKeyScanner.listPageSize
    }

    /// Applies the pattern field (Return): a glob pattern, or a name without wildcards, which is looked up exactly.
    func applyPattern() {
        let text = patternText.trimmingCharacters(in: .whitespaces)
        let pattern = text.isEmpty ? RedisPattern.all : RedisPattern(text: text)
        if !text.isEmpty {
            recentPatterns = RedisBrowserPlaceMemory.remembering(text, in: recentPatterns)
            scheduleMemorySave()
        }
        setFilter(RedisKeyFilter(pattern: pattern, type: filter.type))
    }

    /// Clears the pattern (Esc in the field), keeping the type.
    func clearPattern() {
        patternText = ""
        guard !filter.pattern.matchesEverything else { return }
        setFilter(RedisKeyFilter(pattern: .all, type: filter.type))
    }

    /// Shows only keys of one type, or of every type (nil).
    func setTypeFilter(_ type: RedisKeyType?) {
        guard type != filter.type else { return }
        setFilter(RedisKeyFilter(pattern: filter.pattern, type: type))
    }

    /// Shows the keys that match a filter: the tree's open folders are kept, and a new scan starts.
    func setFilter(_ newFilter: RedisKeyFilter) {
        filter = newFilter
        patternText = newFilter.pattern.matchesEverything ? "" : newFilter.pattern.text
        startScan()
    }

    /// Shows the keys a filter matches, filtering names (not searching values), and selects keys once they're listed: the
    /// pattern goes in the field, the type in the type filter, and the keys are read again from the start (on a tab just
    /// opened, once it's connected). Database Analysis's top keys and namespaces, Search's Browse Keys and the tutorials'
    /// links to the Browser come this way (`RedisWorkspaceModel.showKeys(matching:type:in:database:)`).
    func show(_ newFilter: RedisKeyFilter, selecting keysToSelect: [RedisKey] = []) {
        searchMode = .keyName
        filter = newFilter
        patternText = newFilter.pattern.matchesEverything ? "" : newFilter.pattern.text
        startScan(selecting: keysToSelect)
    }

    /// Whether the list has a key.
    func lists(_ key: RedisKey) -> Bool {
        keySet.contains(key)
    }

    /// Forgets the recent patterns (or queries).
    func clearRecents() {
        if searchMode == .values { recentQueries = [] } else { recentPatterns = [] }
        scheduleMemorySave()
    }

    // MARK: Search by values

    /// Whether the server has search, so the filter bar offers “Values”.
    var offersSearch: Bool { connection.capabilities.search }

    /// Why search by values can't be used in this database (search reads database 0 only); nil when it can.
    var searchUnavailableReason: String? {
        guard offersSearch else { return "This server doesn’t have search." }
        return RedisIndexes.supports(database: database) ? nil : "Search indexes only read database 0, and this is db\(database). Switch to db0 to search by values."
    }

    /// Switches between filtering names and searching values.
    func setSearchMode(_ mode: SearchMode) {
        guard mode != searchMode else { return }
        searchMode = mode
        if mode == .values {
            if indexes == nil { loadIndexes() }
            if selectedIndex != nil, searchUnavailableReason == nil { startScan() } else { clearKeys() }
        } else {
            startScan()
        }
    }

    /// Lists the server's search indexes (`FT._LIST` on every primary).
    func loadIndexes() {
        guard let session, offersSearch else { return }
        isLoadingIndexes = true
        Task { [weak self] in
            do {
                let names = try await RedisIndexes.names(session: session)
                guard let self else { return }
                indexes = names
                indexError = nil
                if let selected = selectedIndex, !names.contains(selected) { selectedIndex = nil }
                if selectedIndex == nil, names.count == 1 { chooseIndex(names[0]) }
            } catch {
                guard let self else { return }
                if error is CancellationError || connection.noteFailure(error) { return }
                indexError = OpenConnection.message(error)
            }
            self?.isLoadingIndexes = false
        }
    }

    /// Searches another index, with the query field's query (or everything).
    func chooseIndex(_ name: String) {
        selectedIndex = name
        select([])
        applyQuery()
    }

    /// Applies the query field (Return).
    func applyQuery() {
        let text = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        appliedQuery = text.isEmpty ? "*" : text
        if !text.isEmpty {
            recentQueries = RedisBrowserPlaceMemory.remembering(text, in: recentQueries)
            scheduleMemorySave()
        }
        guard selectedIndex != nil else { return }
        startScan()
    }

    /// Opens the Search tab, where indexes are made (“Create Index…”).
    func openSearchForIndexes() {
        connection.workspace?.openSearch(in: connection, database: 0)
    }

    // MARK: Scanning

    /// Reads the keys again from the start: the first page for the filter (or the search). The selection stays when
    /// asked and the key is still there.
    func startScan(keepingSelection: Bool = false, selecting keysToSelect: [RedisKey]? = nil) {
        scanTask?.cancel()
        generation += 1
        let generation = generation
        let selection = keysToSelect ?? (keepingSelection ? selectedKeys : [])
        if !keepingSelection { select([]) }
        clearKeys()
        guard let session else { return }
        isScanning = true
        scanError = nil
        lastRefreshed = Date()
        let filter = filter
        let size = pageSize
        let database = database
        let keysToScan = keysToScan
        if searchMode == .values {
            guard let index = selectedIndex, searchUnavailableReason == nil else {
                isScanning = false
                return
            }
            let query = appliedQuery ?? "*"
            scanTask = Task { [weak self] in
                do {
                    let page = try await RedisSearch.browse(index: index, query: query, offset: 0, limit: size, session: session)
                    self?.apply(page, generation: generation, selection: selection)
                } catch {
                    self?.scanFailed(error, generation: generation)
                }
            }
            return
        }
        scanTask = Task { [weak self] in
            do {
                let page = try await RedisKeyScanner(session: session, database: database, keysToScan: keysToScan).firstPage(filter, size: size)
                self?.apply(page, generation: generation, selection: selection)
            } catch {
                self?.scanFailed(error, generation: generation)
            }
        }
    }

    /// Whether Scan More can find more: the scan (or the search) hasn't reached its end.
    var canScanMore: Bool {
        guard session != nil, !isScanning else { return false }
        if searchMode == .values { return searchPage?.nextOffset != nil }
        guard let scanState else { return false }
        return !scanState.isFinished && !wasExactLookup
    }

    /// Scan More: the next page.
    func scanMore() {
        guard canScanMore, let session else { return }
        let generation = generation
        isScanning = true
        scanError = nil
        let size = pageSize
        if searchMode == .values {
            guard let index = selectedIndex, let offset = searchPage?.nextOffset else { return }
            let query = appliedQuery ?? "*"
            scanTask = Task { [weak self] in
                do {
                    let page = try await RedisSearch.browse(index: index, query: query, offset: offset, limit: size, session: session)
                    self?.apply(page, generation: generation, selection: nil)
                } catch {
                    self?.scanFailed(error, generation: generation)
                }
            }
            return
        }
        guard let state = scanState else { return }
        let database = database
        let keysToScan = keysToScan
        scanTask = Task { [weak self] in
            do {
                let page = try await RedisKeyScanner(session: session, database: database, keysToScan: keysToScan).nextPage(after: state, size: size)
                self?.apply(page, generation: generation, selection: nil)
            } catch {
                self?.scanFailed(error, generation: generation)
            }
        }
    }

    /// Scan to the End: pages until the scan (or the search) is done, each shown as it comes, with the progress in the
    /// footer; Stop (`stopScanning`) keeps what was found.
    func scanToEnd() {
        guard canScanMore, let session else { return }
        let generation = generation
        isScanning = true
        isScanningToEnd = true
        scanError = nil
        if searchMode == .values {
            guard let index = selectedIndex else { return }
            let query = appliedQuery ?? "*"
            scanTask = Task { [weak self] in
                do {
                    while let offset = self?.searchPage?.nextOffset, !Task.isCancelled {
                        let page = try await RedisSearch.browse(index: index, query: query, offset: offset, limit: RedisKeyScanner.treePageSize,
                                                                session: session)
                        guard let self, self.generation == generation else { return }
                        apply(page, generation: generation, selection: nil, finishing: page.nextOffset == nil)
                    }
                    self?.finishScanToEnd(generation: generation)
                } catch {
                    self?.scanFailed(error, generation: generation)
                }
            }
            return
        }
        guard let state = scanState else { return }
        let database = database
        let keysToScan = keysToScan
        scanTask = Task { [weak self] in
            // The pages come in on another thread; the tab closing cancels the scan.
            let owner = self
            do {
                let scanner = RedisKeyScanner(session: session, database: database, keysToScan: keysToScan)
                _ = try await scanner.scanToEnd(after: state, size: RedisKeyScanner.treePageSize) { page in
                    await owner?.apply(page, generation: generation, selection: nil, finishing: false)
                }
                owner?.finishScanToEnd(generation: generation)
            } catch {
                owner?.scanFailed(error, generation: generation)
            }
        }
    }

    /// Stops Scan More or Scan to the End; what was found stays, and scanning can go on from there.
    func stopScanning() {
        guard isScanning else { return }
        scanTask?.cancel()
        isScanning = false
        isScanningToEnd = false
        flushTree()
    }

    private func finishScanToEnd(generation: Int) {
        guard generation == self.generation else { return }
        isScanning = false
        isScanningToEnd = false
        flushTree()
    }

    private func scanFailed(_ error: any Error, generation: Int) {
        guard generation == self.generation else { return }
        isScanning = false
        isScanningToEnd = false
        flushTree()
        if error is CancellationError { return }
        if connection.noteFailure(error) { return }
        scanError = OpenConnection.message(error)
    }

    /// Takes every key out, before a scan from the start.
    private func clearKeys() {
        keys = []
        keySet = []
        sortedKeys = []
        sortedKeysAreStale = false
        notedJSONKey = false
        knownTypes = [:]
        requestedInfo = []
        pendingTreeKeys = []
        keyCount = 0
        scanState = nil
        searchPage = nil
        wasExactLookup = false
        isScanning = false
        isScanningToEnd = false
        let expanded = expandedFolders
        let settings = treeSettings
        changeTree { await $0.reset([], settings: settings, expanded: expanded) }
        listController.keysChanged()
    }

    /// Hands a change to the tree off the main thread, after the changes before it, and shows the tree it makes.
    private func changeTree(_ change: @escaping @Sendable (RedisKeyTreeStore) async -> RedisKeyTreeStore.Snapshot) {
        let previous = treeWork
        let store = treeStore
        treeWork = Task { [weak self] in
            await previous?.value
            let snapshot = await change(store)
            self?.applyTree(snapshot)
        }
    }

    /// How the connection splits names into the tree's folders.
    var treeSettings: RedisKeyTree.Settings {
        RedisKeyTree.Settings(delimiters: connection.profile.keyDelimiters)
    }

    private func apply(_ page: RedisScanPage, generation: Int, selection: [RedisKey]?, finishing: Bool = true) {
        guard generation == self.generation else { return }
        #if DEBUG
        let started = Date()
        defer { longestMainThreadStep = max(longestMainThreadStep, Date().timeIntervalSince(started)) }
        #endif
        scanState = page.state
        wasExactLookup = page.isExactLookup
        if let type = page.type {
            for key in page.keys where infos[key]?.type == nil { knownTypes[key] = type }
        }
        add(page.keys)
        if finishing {
            isScanning = false
            isScanningToEnd = false
        }
        restore(selection)
        connection.workspace?.inspector.tips.noteKeyList(on: connection, database: database, totalKeys: page.state.total.map(Int64.init), keys: page.keys,
                                                         types: page.keys.map { type(of: $0) ?? RedisKeyType(rawValue: "") })
    }

    private func apply(_ page: RedisSearchBrowsePage, generation: Int, selection: [RedisKey]?, finishing: Bool = true) {
        guard generation == self.generation else { return }
        searchPage = page
        wasExactLookup = false
        add(page.keys)
        if finishing {
            isScanning = false
            isScanningToEnd = false
        }
        restore(selection)
    }

    /// Selects the keys that were selected before a refresh, when they're still there.
    private func restore(_ selection: [RedisKey]?) {
        guard let selection, !selection.isEmpty else { return }
        let still = selection.filter { keySet.contains($0) }
        if still.isEmpty {
            // The key may lie past the first page: keep it open when it still exists.
            if selection.count == 1, let details, details.key == selection[0] {
                details.refresh()
            } else {
                select([])
            }
            return
        }
        let opened = details?.key
        select(still)
        if still.count == 1, opened == still[0] { details?.refresh() }
    }

    /// Adds keys the list doesn't have (SCAN repeats some): to the list in its order, and to the tree off the main thread.
    private func add(_ found: [RedisKey]) {
        var new: [RedisKey] = []
        new.reserveCapacity(found.count)
        for key in found where keySet.insert(key).inserted { new.append(key) }
        guard !new.isEmpty else {
            listController.keysChanged()
            return
        }
        keys += new
        if viewMode == .list {
            insertSorted(new)
        } else {
            sortedKeysAreStale = true
        }
        keyCount = keys.count
        pendingTreeKeys += new
        if isScanningToEnd {
            scheduleTreeFlush()
        } else {
            flushTree()
        }
        listController.keysChanged()
    }

    /// While Scan to the End runs, the tree takes the keys found every half second or so, rather than page by page.
    private func scheduleTreeFlush() {
        guard !treeFlushScheduled else { return }
        treeFlushScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            self?.treeFlushScheduled = false
            self?.flushTree()
        }
    }

    /// Hands the keys found since the last time to the tree.
    private func flushTree() {
        guard !pendingTreeKeys.isEmpty else { return }
        let batch = pendingTreeKeys
        pendingTreeKeys = []
        let expanded = expandedFolders
        changeTree { await $0.add(batch, expanded: expanded) }
    }

    private func applyTree(_ snapshot: RedisKeyTreeStore.Snapshot) {
        guard snapshot.generation > treeSnapshot.generation else { return }
        #if DEBUG
        let started = Date()
        defer { longestMainThreadStep = max(longestMainThreadStep, Date().timeIntervalSince(started)) }
        #endif
        treeSnapshot = snapshot
        treeRevision &+= 1
        listController.treeChanged()
    }

    // MARK: The tree's folders

    /// A folder was opened or closed in the tree: remembered for the database.
    func setFolder(_ folder: RedisKeyTree.FolderID, expanded: Bool) {
        let changed = expanded ? expandedFolders.insert(folder).inserted : expandedFolders.remove(folder) != nil
        if changed { scheduleMemorySave() }
    }

    /// A folder's rows, from the snapshot when it has them, else worked out (a folder opened since the snapshot).
    func treeChildren(of folder: RedisKeyTree.FolderID) -> [RedisKeyTree.Node] {
        treeSnapshot.children[folder] ?? treeSnapshot.tree.children(of: folder)
    }

    // MARK: Keys' information

    /// The rows on screen: their keys' information is read, a moment later, when it isn't yet.
    func keysCameIntoView(_ visible: [RedisKey]) {
        let wanted = visible.filter { infos[$0] == nil && !requestedInfo.contains($0) && keySet.contains($0) }
        guard !wanted.isEmpty, let session else { return }
        requestedInfo.formUnion(wanted)
        let generation = generation
        let type = searchMode == .keyName ? filter.type : nil
        let memory = showsMemory
        let operations = RedisKeyOperations(session: session, database: database)
        Task { [weak self] in
            var start = 0
            while start < wanted.count {
                let chunk = Array(wanted[start..<min(start + 100, wanted.count)])
                start += chunk.count
                do {
                    let read = try await operations.info(for: chunk, type: type, length: true, memoryUsage: memory)
                    guard let self, self.generation == generation else { return }
                    received(read)
                } catch {
                    guard let self else { return }
                    for key in chunk { requestedInfo.remove(key) }
                    if error is CancellationError || connection.noteFailure(error) { return }
                    showNotice(OpenConnection.message(error), isError: true)
                    return
                }
            }
        }
    }

    private func received(_ read: [RedisKeyInfo]) {
        var gone: [RedisKey] = []
        for info in read {
            if !info.exists {
                gone.append(info.key)
            } else {
                infos[info.key] = info
            }
        }
        infoRevision &+= 1
        if !gone.isEmpty { removeKeys(gone, deleted: false) }
        listController.infosChanged(read.map(\.key))
        // A JSON key on screen, once a scan: the Tips pane looks for search indexes.
        if !notedJSONKey, let json = read.first(where: { $0.type == .json }) {
            notedJSONKey = true
            connection.workspace?.inspector.tips.noteKeyList(on: connection, database: database, totalKeys: scanState?.total.map(Int64.init),
                                                             keys: [json.key], types: [.json])
        }
    }

    /// What's known of a key's type: its information's, or the page's.
    func type(of key: RedisKey) -> RedisKeyType? {
        infos[key]?.type ?? knownTypes[key]
    }

    /// Updates what the list shows about a key (its details read it again).
    func updateInfo(_ info: RedisKeyInfo) {
        guard keySet.contains(info.key) else { return }
        infos[info.key] = info
        infoRevision &+= 1
        listController.infosChanged([info.key])
    }

    // MARK: Changing the list

    /// Takes keys out of the list and the tree: deleted, expired or renamed away. With `deleted`, the explorer's counts
    /// are read again.
    func removeKeys(_ removed: [RedisKey], deleted: Bool) {
        let gone = Set(removed).intersection(keySet)
        if !gone.isEmpty {
            keySet.subtract(gone)
            keys.removeAll { gone.contains($0) }
            sortedKeys.removeAll { gone.contains($0) }
            for key in gone {
                infos[key] = nil
                knownTypes[key] = nil
                requestedInfo.remove(key)
            }
            keyCount = keys.count
            let expanded = expandedFolders
            let batch = Array(gone)
            changeTree { await $0.remove(batch, expanded: expanded) }
            listController.keysChanged()
        }
        if selectedKeys.contains(where: { removed.contains($0) }) {
            select(selectedKeys.filter { !removed.contains($0) })
        }
        if deleted { Task { await connection.refreshKeyspace() } }
    }

    /// Adds a key that was just made (New Key, Duplicate, a rename) when the filter would show it, and selects it.
    func keyAppeared(_ key: RedisKey, type: RedisKeyType, select shouldSelect: Bool = true) {
        let matches = searchMode == .keyName && (filter.exactName.map { $0 == key } ?? filter.matches(key, type: type))
        if matches, !keySet.contains(key) {
            knownTypes[key] = type
            add([key])
        }
        if shouldSelect {
            if keySet.contains(key) {
                listController.select([key])
            }
            if details?.key != key { openDetails(for: key, type: type) }
        }
        Task { await connection.refreshKeyspace() }
    }

    /// A key was renamed: its row takes the new name (when the filter shows it), and stays selected.
    func keyRenamed(_ key: RedisKey, to newName: RedisKey) {
        let type = type(of: key)
        var info = infos[key]
        info?.key = newName
        removeKeys([key], deleted: false)
        if let info { infos[newName] = info }
        keyAppeared(newName, type: type ?? .string)
    }

    // MARK: Selection

    /// The list's selection changed: one key opens its details; several show what can be done to them all; a folder in
    /// the tree shows its keys' count and pattern.
    func selectionChanged(_ keys: [RedisKey], folder: RedisKeyTree.Folder?) {
        selectedFolder = keys.isEmpty ? folder : nil
        guard keys != selectedKeys else { return }
        selectedKeys = keys
        if keys.count == 1 {
            if details?.key != keys[0] { openDetails(for: keys[0], type: type(of: keys[0])) }
        } else {
            details?.close()
            details = nil
        }
    }

    /// Selects keys in the list (and closes the details when none are left).
    func select(_ keys: [RedisKey]) {
        selectedKeys = keys
        selectedFolder = nil
        if keys.count == 1 {
            if details?.key != keys[0] { openDetails(for: keys[0], type: type(of: keys[0])) }
        } else {
            details?.close()
            details = nil
        }
        listController.select(keys)
    }

    /// Opens a key's details, selecting its row when the list has it (a key named elsewhere, or past the pages read).
    func open(_ key: RedisKey) {
        if keySet.contains(key) {
            select([key])
            listController.reveal(key)
        } else {
            openDetails(for: key, type: type(of: key))
            listController.select([key])
        }
    }

    private func openDetails(for key: RedisKey, type: RedisKeyType?) {
        details?.close()
        selectedKeys = [key]
        selectedFolder = nil
        details = RedisKeyDetailsModel(browser: self, key: key, type: type, info: infos[key])
    }

    /// The window's format changed (Value ▸ Format): the value on screen shows in it.
    func formatChanged() {
        details?.formatChanged(format)
    }

    // MARK: Refreshing the list

    /// Turns the key list's automatic refresh on or off.
    func setAutoRefresh(_ on: Bool) {
        isAutoRefreshing = on
        refreshTimer?.invalidate()
        refreshTimer = nil
        guard on else { return }
        let timer = Timer(timeInterval: refreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.autoRefreshFired() }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    /// Changes how often the key list refreshes itself (1 to 999.9 seconds).
    func setRefreshInterval(_ seconds: Double) {
        refreshInterval = min(max((seconds * 10).rounded() / 10, 1), 999.9)
        scheduleMemorySave()
        if isAutoRefreshing { setAutoRefresh(true) }
    }

    /// Refreshes the list, unless the window is hidden, the tab isn't in front or it's busy: then the tick waits.
    private func autoRefreshFired() {
        guard isFront, !isScanning, let window = hostWindow, window.isVisible, window.occlusionState.contains(.visible) else { return }
        refresh()
    }

    // MARK: Notices

    /// Shows a line under the filter bar; a success goes away by itself.
    func showNotice(_ text: String, isError: Bool) {
        notice = RedisBrowserNotice(text: text, isError: isError)
        noticeTask?.cancel()
        guard !isError else { return }
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

}

/// A line under the Browser's filter bar.
struct RedisBrowserNotice: Equatable {
    var text: String
    var isError: Bool
}
