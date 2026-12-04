import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Server Status tab of a SQL Server connection (⌥⌘S): four live charts (processor time, waiting tasks, database
/// I/O and batch requests; on Azure SQL Database the database's resource use instead of the processors), the server's
/// processes with their blocking chains, details and Kill, waits by category, file I/O, expensive queries (recent ones
/// from Query Store or the plan cache, and those running now) and locks.
///
/// Everything refreshes on one visible interval (1 to 30 seconds), reading only what the pane in front shows (the
/// charts always), and holds still while a menu or a sheet is open, or when paused, so rows don't move under the
/// pointer. Rows keep their identity across refreshes (a session is its ID and sign-in time), and so the selection.
@Observable
final class SQLServerServerStatusModel: SQLServerAdminTool {
    enum Pane: String, CaseIterable, Identifiable {
        case charts = "Charts"
        case processes = "Processes"
        case waits = "Waits"
        case files = "File I/O"
        case queries = "Expensive Queries"
        case locks = "Locks"
        var id: Self { self }
    }

    /// Which expensive queries the Expensive Queries pane shows.
    enum QueryMode: String, CaseIterable, Identifiable {
        case recent = "Recent"
        case running = "Running Now"
        var id: Self { self }
    }

    static let identity = "sqlserver.status"
    /// The refresh intervals offered, in seconds.
    static let intervals: [Double] = [1, 2, 5, 10, 30]
    /// The least time between two plan-cache readings for recent expensive queries: shorter spans say little. (The
    /// self-tests shorten it.)
    static var minimumQuerySpan: TimeInterval = 10

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    var pane: Pane
    var interval: Double = 2 { didSet { restart() } }
    var isPaused = false
    /// Why the refresh holds now, beyond Pause: a menu or a sheet is open.
    private(set) var holdReason: String?
    private(set) var lastRefresh: Date?
    var notice: (text: String, isError: Bool)?

    // Charts
    private(set) var latestSample: SQLServerActivitySample?
    private(set) var latestRates: SQLServerActivityRates?
    private(set) var processorChart = SQLServerChartSeries()
    private(set) var waitingChart = SQLServerChartSeries()
    private(set) var ioChart = SQLServerChartSeries()
    private(set) var batchChart = SQLServerChartSeries()
    /// Azure SQL Database's use of its limits (CPU, data I/O, log writes), newest last.
    private(set) var resourceChart = SQLServerChartSeries()
    private(set) var latestResource: SQLServerResourceStatistic?
    private(set) var chartProblem: String?
    @ObservationIgnored private var previousSample: SQLServerActivitySample?
    @ObservationIgnored private var lastResourceEnd: Date?

    // Processes
    private(set) var processes: [SQLServerProcess] = []
    private(set) var chains: [SQLServerBlockingChain] = []
    private(set) var hasLoadedProcesses = false
    var processesProblem: String?
    var showsSystemSessions = false
    var showsSleeping = true
    var onlyBlocking = false
    var processSearch = ""
    /// The columns Processes is sorted by, the first first; none keeps the server's order.
    var processOrder: [KeyPathComparator<SQLServerProcess>] = []
    var detailLockOrder: [KeyPathComparator<SQLServerLock>] = []
    var selectedProcessIDs: Set<String> = [] { didSet { if selectedProcessIDs != oldValue { selectionChanged() } } }
    private(set) var details: SQLServerProcessDetails?
    private(set) var detailsProblem: String?
    private(set) var rollbackProgress: String?

    // Waits
    private(set) var waitRates: [SQLServerWaitRate] = []
    var waitsProblem: String?
    var showsIdleWaits = false
    var waitOrder: [KeyPathComparator<SQLServerWaitRate>] = []
    @ObservationIgnored private var previousWaits: SQLServerWaitSample?

    // File I/O
    private(set) var fileRates: [SQLServerFileIORate] = []
    var filesProblem: String?
    var fileOrder: [KeyPathComparator<SQLServerFileIORate>] = []
    @ObservationIgnored private var previousFiles: [SQLServerFileIOCounter]?

    // Expensive queries
    var queryMode: QueryMode = .recent { didSet { if queryMode != oldValue { refreshNow() } } }
    /// The database whose Query Store recent queries come from, kept by its scalars; nil for the plan cache, across
    /// every database. Choosing the other of two whose names differ only in how an accent is written (which a binary
    /// collation keeps apart) is a change, which views see too (`String`'s `==` takes the two for one, so a change
    /// between them as text isn't one Observation passes on).
    var queryDatabaseName: ScalarName? { didSet { if queryDatabaseName != oldValue { querySourceChanged() } } }
    /// The database whose Query Store recent queries come from, as written; nil for the plan cache.
    var queryDatabase: String? {
        get { queryDatabaseName?.text }
        set { queryDatabaseName = newValue.map(ScalarName.init) }
    }
    private(set) var querySource: SQLServerQueryStatsSource = .planCache
    private(set) var recentQueries: [SQLServerExpensiveQuery] = []
    private(set) var activeQueries: [SQLServerActiveQuery] = []
    var queriesProblem: String?
    var recentQueryOrder: [KeyPathComparator<SQLServerExpensiveQuery>] = []
    var activeQueryOrder: [KeyPathComparator<SQLServerActiveQuery>] = []
    private(set) var isMeasuringQueries = false
    var selectedQueryIDs: Set<String> = []
    /// The expensive queries, in the order of the column chosen.
    var shownRecentQueries: [SQLServerExpensiveQuery] { recentQueries.sorted(using: recentQueryOrder) }
    var shownActiveQueries: [SQLServerActiveQuery] { activeQueries.sorted(using: activeQueryOrder) }
    @ObservationIgnored private var baseSnapshot: SQLServerPlanCacheSnapshot?
    @ObservationIgnored private var lastQueryStoreRead: Date?

    // Locks
    private(set) var locks: [SQLServerLock] = []
    private(set) var hasLoadedLocks = false
    var locksProblem: String?
    var onlyWaitedLocks = false
    var includesDatabaseLocks = false { didSet { if includesDatabaseLocks != oldValue { refreshNow() } } }
    var lockSearch = ""
    var lockOrder: [KeyPathComparator<SQLServerLock>] = []

    private(set) var isRefreshing = false
    /// Readings asked for and not yet made: the one going and those waiting their turn (a pane chosen, the queries'
    /// source or mode changed, a session revealed, Try Again…); the refresh loop's own aren't counted.
    @ObservationIgnored private(set) var pendingReadings = 0
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var detailsTask: Task<Void, Never>?
    @ObservationIgnored private var isStarted = false

    init(connection: RelationalOpenConnection, pane: Pane = .charts) {
        self.connection = connection
        self.pane = pane
    }

    var tabTitle: String { "Server Status" }
    var tabSymbol: String { "gauge.with.dots.needle.33percent" }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(SQLServerServerStatusView(model: self)) }

    /// Azure SQL Database: the database's own sessions, waits and files, and resource use for the processors.
    var isAzure: Bool { connection.isAzureSQLDatabase }

    // MARK: Refreshing

    /// Starts refreshing (again, when the tab comes back into view).
    func start() {
        guard !isStarted else { return }
        isStarted = true
        restart()
    }

    func close() {
        loop?.cancel()
        detailsTask?.cancel()
        isStarted = false
    }

    /// Refresh (⌘R): reads what the pane shows now, paused or not.
    func refresh() {
        refreshNow()
    }

    /// Shows a pane, reading what it shows at once.
    func show(_ pane: Pane) {
        guard self.pane != pane else { return }
        self.pane = pane
        refreshNow()
    }

    private func restart() {
        loop?.cancel()
        guard isStarted else { return }
        let interval = interval
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if let reason = holdingReason() {
                    holdReason = reason
                } else {
                    holdReason = nil
                    await tick()
                }
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    private func holdingReason() -> String? {
        if isPaused { return "Paused." }
        if SQLServerMenuTracking.shared.isMenuOpen { return "Holding still while a menu is open." }
        if hostWindow?.attachedSheet != nil { return "Holding still while a sheet is open." }
        return nil
    }

    /// Reads what the pane shows now, whatever the interval says.
    func refreshNow() {
        pendingReadings += 1
        Task {
            await tick()
            pendingReadings -= 1
        }
    }

    /// One refresh: the charts, then what the pane in front shows. A refresh asked for while one is going waits for it,
    /// then reads again, so what it reads is the pane's as it is now.
    func tick() async {
        guard let session else {
            chartProblem = sqlServerNotConnected
            return
        }
        while isRefreshing { try? await Task.sleep(for: .milliseconds(20)) }
        isRefreshing = true
        defer {
            isRefreshing = false
            lastRefresh = Date()
        }
        await sampleCharts(session)
        switch pane {
        case .charts: break
        case .processes: await loadProcesses(session)
        case .waits: await loadWaits(session)
        case .files: await loadFiles(session)
        case .queries: await loadQueries(session)
        case .locks: await loadLocks(session)
        }
    }

    /// A refresh's error: a lost connection is the connection's to say; anything else is the pane's.
    private func failed(_ error: any Error) -> String? {
        if error is CancellationError { return nil }
        if connection.noteFailure(error) { return nil }
        return SQLServerAdminText.message(error)
    }

    // MARK: Charts

    private func sampleCharts(_ session: any SQLServerSession) async {
        do {
            let sample = try await SQLServerServerStatus.sample(session: session)
            chartProblem = nil
            record(sample)
            if isAzure { await sampleResources(session) }
        } catch {
            if let text = failed(error) { chartProblem = text }
        }
    }

    /// Adds a reading to the charts: rates since the reading before, or a gap when there's none to draw.
    func record(_ sample: SQLServerActivitySample) {
        if let previousSample {
            if let rates = SQLServerServerStatus.rates(from: previousSample, to: sample) {
                latestRates = rates
                if let processor = rates.processorTime { processorChart.add([("SQL Server", processor)], at: sample.time) } else { processorChart.gap() }
                waitingChart.add([("waiting", Double(rates.waitingTasks))], at: sample.time)
                ioChart.add([("read and written", rates.databaseIO)], at: sample.time)
                if let batches = rates.batchRequests { batchChart.add([("batches", batches)], at: sample.time) } else { batchChart.gap() }
            } else {
                latestRates = nil
                processorChart.gap()
                ioChart.gap()
                batchChart.gap()
                waitingChart.add([("waiting", Double(sample.waitingTasks))], at: sample.time)
            }
        }
        previousSample = sample
        latestSample = sample
    }

    private func sampleResources(_ session: any SQLServerSession) async {
        do {
            let rows = try await SQLServerServerStatus.resourceStatistics(limit: lastResourceEnd == nil ? 240 : 8, session: session)
            for row in rows.reversed() where lastResourceEnd.map({ row.end > $0 }) ?? true {
                resourceChart.add([("CPU", row.cpuPercent), ("data I/O", row.dataIOPercent), ("log writes", row.logWritePercent)], at: row.end)
                lastResourceEnd = row.end
            }
            latestResource = rows.first ?? latestResource
        } catch {
            if let text = failed(error) { chartProblem = text }
        }
    }

    /// Since when the server has been up.
    var serverStart: Date? { latestSample?.serverStart }

    // MARK: Processes

    private func loadProcesses(_ session: any SQLServerSession) async {
        do {
            let listed = try await SQLServerServerStatus.processes(session: session)
            processes = listed
            chains = SQLServerServerStatus.blockingChains(in: listed)
            hasLoadedProcesses = true
            processesProblem = nil
            let ids = Set(listed.map(\.id))
            if !selectedProcessIDs.isSubset(of: ids) { selectedProcessIDs = selectedProcessIDs.intersection(ids) }
            if let selected = selectedProcess { await loadDetails(of: selected, session: session) }
        } catch {
            if let text = failed(error) { processesProblem = text }
        }
    }

    /// The processes the filters let through.
    var shownProcesses: [SQLServerProcess] {
        let text = processSearch.trimmingCharacters(in: .whitespaces)
        let blocking = Set(chains.flatMap(Self.sessionIDs(in:)))
        return processes.filter { process in
            if !showsSystemSessions, !process.isUserProcess { return false }
            if !showsSleeping, process.status == "sleeping", !process.isHeadBlocker, process.openTransactionCount == 0 { return false }
            if onlyBlocking, !blocking.contains(process.sessionID) { return false }
            guard !text.isEmpty else { return true }
            return String(process.sessionID) == text
                || [process.login, process.database, process.application, process.hostName, process.command, process.waitType, process.status,
                    process.clientAddress]
                    .contains { $0?.localizedCaseInsensitiveContains(text) == true }
        }
        .sorted(using: processOrder)
    }

    static func sessionIDs(in chain: SQLServerBlockingChain) -> [Int] {
        [chain.process.sessionID] + chain.waiters.flatMap(sessionIDs(in:))
    }

    var selectedProcess: SQLServerProcess? {
        guard selectedProcessIDs.count == 1, let id = selectedProcessIDs.first else { return nil }
        return processes.first { $0.id == id }
    }

    func process(withSession sessionID: Int) -> SQLServerProcess? {
        processes.first { $0.sessionID == sessionID }
    }

    /// Sessions blocked by another, now.
    var blockedCount: Int { processes.filter(\.isBlocked).count }

    private func selectionChanged() {
        details = nil
        detailsProblem = nil
        rollbackProgress = nil
        detailsTask?.cancel()
        guard let process = selectedProcess, let session else { return }
        detailsTask = Task { await loadDetails(of: process, session: session) }
    }

    private func loadDetails(of process: SQLServerProcess, session: any SQLServerSession) async {
        do {
            let read = try await SQLServerServerStatus.details(of: process.sessionID, session: session)
            guard selectedProcess?.sessionID == process.sessionID else { return }
            details = read
            detailsProblem = nil
        } catch {
            if let text = failed(error) { detailsProblem = text }
        }
    }

    /// Selects a session in the Processes pane (from a lock, a blocker or a running query), showing it whatever the
    /// filters say.
    func reveal(_ sessionID: Int) {
        guard let process = process(withSession: sessionID) else {
            pane = .processes
            processSearch = String(sessionID)
            refreshNow()
            return
        }
        if !process.isUserProcess { showsSystemSessions = true }
        showsSleeping = true
        onlyBlocking = false
        processSearch = ""
        selectedProcessIDs = [process.id]
        if pane != .processes {
            pane = .processes
            refreshNow()
        }
    }

    // MARK: Kill

    /// Why the selected process can't be killed from here, or nil when it can.
    var killRefusal: String? {
        guard let process = selectedProcess else { return "Select one process." }
        if isReadOnly { return "The connection is read-only: PuggleDB doesn’t stop sessions on it." }
        return SQLServerServerStatus.killRefusal(for: process)
    }

    /// Kill Process…: shows `KILL <session>` with what it does, then stops the session.
    func killSelected() {
        guard let process = selectedProcess else { return }
        kill(process)
    }

    func kill(_ process: SQLServerProcess) {
        if let refusal = SQLServerServerStatus.killRefusal(for: process) {
            notice = (refusal, true)
            return
        }
        var message = "\(process.login.isEmpty ? "The session" : process.login + "’s session")"
        if !process.application.isEmpty { message += " from \(process.application)" }
        message += " is disconnected."
        if process.openTransactionCount > 0 {
            message += " It has \(SQLServerAdminText.plural(process.openTransactionCount, "open transaction")), which SQL Server rolls back."
        }
        let review = SQLServerChangeReview(title: "Kill session \(process.sessionID)?", message: message, actionTitle: "Kill Process", isDestructive: true,
                                           risk: .delete, connection: connection, changes: [SQLServerServerStatus.kill(process)])
        review.apply = { session in
            try await SQLServerServerStatus.stop(process, session: session)
            return []
        }
        review.onDone = { [weak self] _ in
            guard let self else { return }
            notice = ("Session \(process.sessionID) was stopped. If it was in a transaction, SQL Server is rolling it back: Rollback Progress says how far it’s got.", false)
            refreshNow()
        }
        review.present(over: hostWindow)
    }

    /// Asks how far a killed session's rollback has got.
    func readRollbackProgress() {
        guard let process = selectedProcess, let session else { return }
        Task {
            do {
                rollbackProgress = try await SQLServerServerStatus.rollbackProgress(of: process.sessionID, session: session)
                    ?? "Session \(process.sessionID) isn’t rolling back."
            } catch {
                rollbackProgress = failed(error)
            }
        }
    }

    // MARK: Plans and consoles

    /// Watches a running session's plan live, with the rows each operator has made so far, in a plan tab (the Plans
    /// area's), until its query ends.
    func showLivePlan(of sessionID: Int) {
        let database = process(withSession: sessionID)?.database ?? activeQueries.first { $0.sessionID == sessionID }?.database
            ?? connection.initialDatabase
        guard windowController?.watchLivePlan(sessionID: sessionID, database: database, in: connection) != nil else {
            notice = ("This server can’t show session \(sessionID)’s plan as it runs.", false)
            return
        }
    }

    /// Opens a recent query's plan from the plan cache in a plan tab (the Plans area's).
    func showPlan(of query: SQLServerExpensiveQuery) {
        guard let handle = query.planHandle else {
            notice = ("This query’s plan isn’t in the plan cache any more.", false)
            return
        }
        windowController?.openCachedPlan(handle: handle, statementStart: query.statementStart ?? 0, statementEnd: query.statementEnd ?? -1,
                                         title: "Plan · " + String(SQLServerAdminText.oneLine(query.statement).prefix(30)),
                                         database: query.database ?? connection.initialDatabase, in: connection)
    }

    /// Opens a statement in a new console on its database.
    func openInConsole(_ statement: String?, database: String?) {
        guard let statement, !statement.isEmpty, let workspace = connection.workspace else { return }
        let known = database.flatMap { connection.database($0)?.name }
        workspace.openConsole(in: connection, database: known, script: statement)
    }

    // MARK: Waits

    private func loadWaits(_ session: any SQLServerSession) async {
        do {
            let sample = try await SQLServerServerStatus.waits(session: session)
            if let previousWaits, let rates = SQLServerServerStatus.waitRates(from: previousWaits, to: sample, previous: waitRates) {
                waitRates = rates
            }
            previousWaits = sample
            waitsProblem = nil
        } catch {
            if let text = failed(error) { waitsProblem = text }
        }
    }

    var shownWaits: [SQLServerWaitRate] {
        waitRates.filter { showsIdleWaits || !$0.category.isHiddenByDefault }.sorted(using: waitOrder)
    }

    /// The files, in the order of the column chosen.
    var shownFileRates: [SQLServerFileIORate] { fileRates.sorted(using: fileOrder) }

    var hasWaitBaseline: Bool { previousWaits != nil }

    // MARK: File I/O

    private func loadFiles(_ session: any SQLServerSession) async {
        do {
            let counters = try await SQLServerServerStatus.fileIO(session: session)
            if let previousFiles, let rates = SQLServerServerStatus.fileIORates(from: previousFiles, to: counters) {
                fileRates = rates.sorted { ($0.readMegabytesPerSecond + $0.writtenMegabytesPerSecond) > ($1.readMegabytesPerSecond + $1.writtenMegabytesPerSecond) }
            }
            previousFiles = counters
            filesProblem = nil
        } catch {
            if let text = failed(error) { filesProblem = text }
        }
    }

    var hasFileBaseline: Bool { previousFiles != nil }

    // MARK: Expensive queries

    private func querySourceChanged() {
        recentQueries = []
        baseSnapshot = nil
        lastQueryStoreRead = nil
        guard let session else { return }
        let database = queryDatabase
        pendingReadings += 1
        Task {
            defer { pendingReadings -= 1 }
            let source = (try? await SQLServerServerStatus.expensiveQuerySource(for: database, session: session)) ?? .planCache
            // A database chosen while this one was asked about is asked about on its own.
            guard database?.scalarName == queryDatabase?.scalarName else { return }
            querySource = source
            refreshNow()
        }
    }

    private func loadQueries(_ session: any SQLServerSession) async {
        do {
            switch queryMode {
            case .running:
                activeQueries = try await SQLServerServerStatus.activeQueries(session: session)
            case .recent:
                switch querySource {
                case .queryStore(let database):
                    if let last = lastQueryStoreRead, Date().timeIntervalSince(last) < Self.minimumQuerySpan, !recentQueries.isEmpty { break }
                    recentQueries = try await SQLServerServerStatus.queryStoreExpensiveQueries(in: database, session: session)
                    lastQueryStoreRead = Date()
                    isMeasuringQueries = false
                case .planCache:
                    let snapshot = try await SQLServerServerStatus.planCacheSnapshot(session: session)
                    guard let base = baseSnapshot else {
                        baseSnapshot = snapshot
                        isMeasuringQueries = true
                        break
                    }
                    guard snapshot.time.timeIntervalSince(base.time) >= max(interval, Self.minimumQuerySpan) else { break }
                    let recent = SQLServerServerStatus.recentExpensiveQueries(from: base, to: snapshot) ?? []
                    recentQueries = try await SQLServerServerStatus.expensiveQueryTexts(recent, session: session)
                    baseSnapshot = snapshot
                    isMeasuringQueries = false
                }
            }
            queriesProblem = nil
        } catch {
            if let text = failed(error) { queriesProblem = text }
        }
    }

    /// The databases whose Query Store can be asked, for the source picker: the online user databases, with the one
    /// chosen among them (`databaseChoices`).
    var queryDatabases: [String] {
        connection.databaseChoices((connection.databases ?? []).filter { !$0.isSystem && $0.state.uppercased() == "ONLINE" }.map(\.name),
                                   keeping: queryDatabase ?? "")
    }

    var selectedRecentQuery: SQLServerExpensiveQuery? {
        guard let id = selectedQueryIDs.first else { return nil }
        return recentQueries.first { $0.id == id }
    }

    var selectedActiveQuery: SQLServerActiveQuery? {
        guard let id = selectedQueryIDs.first else { return nil }
        return activeQueries.first { $0.id == id }
    }

    // MARK: Locks

    private func loadLocks(_ session: any SQLServerSession) async {
        do {
            locks = try await SQLServerServerStatus.locks(includeDatabaseLocks: includesDatabaseLocks, session: session)
            hasLoadedLocks = true
            locksProblem = nil
        } catch {
            if let text = failed(error) { locksProblem = text }
        }
    }

    var shownLocks: [SQLServerLock] {
        let text = lockSearch.trimmingCharacters(in: .whitespaces)
        return locks.filter { lock in
            if onlyWaitedLocks, !lock.isWaiting { return false }
            guard !text.isEmpty else { return true }
            return String(lock.sessionID) == text
                || [lock.resourceType, lock.mode, lock.object, lock.database, lock.resourceDescription, lock.status]
                    .contains { $0?.localizedCaseInsensitiveContains(text) == true }
        }
        .sorted(using: lockOrder)
    }

    var waitedLockCount: Int { locks.filter(\.isWaiting).count }
}

