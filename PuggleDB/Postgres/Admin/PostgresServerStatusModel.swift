import AppKit
import Observation
import PuggleDBKit

/// The Server Status tab of a PostgreSQL connection: live charts sampled from the server's statistics about once a
/// second, the server's processes (what each is running, and what it's waiting on) with Cancel and Terminate, the locks
/// they hold and wait for, and the server's settings.
@Observable
final class PostgresServerStatusModel: PostgresAdminModel {
    enum Pane: String, CaseIterable, Identifiable {
        case charts = "Charts"
        case activity = "Activity"
        case locks = "Locks"
        case settings = "Settings"
        var id: Self { self }
    }

    /// The charts that can be shown.
    enum Chart: String, CaseIterable, Identifiable {
        case transactions = "Transactions per Second"
        case cacheHits = "Cache Hit Ratio"
        case rows = "Rows per Second"
        case connections = "Connections"
        case temporaryFiles = "Temporary Files"
        var id: Self { self }

        var unit: String {
            switch self {
            case .transactions, .rows: "per second"
            case .cacheHits: "percent of blocks found in memory"
            case .connections: "by state"
            case .temporaryFiles: "written per second"
            }
        }
    }

    /// One value of one line at one time.
    struct Point: Identifiable, Hashable {
        let time: Date
        let series: String
        /// The stretch of line it's on: where there's nothing to draw (the statistics were reset, or nothing was read
        /// to measure), the line stops, and the next stretch starts.
        let segment: Int
        let value: Double
        var id: String { "\(time.timeIntervalSince1970)|\(series)" }
    }

    static let chartIntervals: [Double] = [1, 2, 5]
    static let activityIntervals: [Double] = [2, 3, 5]
    /// How many samples the charts keep: ten minutes at the shortest interval.
    static let keptSamples = 600
    /// What stopping another role's process takes, said when the server refuses it.
    static let stopNeeds = "Stopping another role’s process takes being a member of that role, or the pg_signal_backend role (which still can’t stop a superuser’s)."

    let connection: PostgresOpenConnection
    let session: any PostgresSession
    var pane: Pane
    // Charts
    private(set) var latest: PGServerSample?
    private(set) var latestRates: PGServerRates?
    private(set) var points: [Chart: [Point]] = [:]
    var interval: Double = 1 { didSet { restartCharts() } }
    var isPaused = false
    var hiddenCharts: Set<Chart> = []
    private(set) var chartProblem: String?
    /// When the server started.
    private(set) var serverStarted: Date?
    @ObservationIgnored private var previous: PGServerSample?
    @ObservationIgnored private var segments: [Chart: Int] = [:]
    /// The connection states seen so far, so each sample has every one of them (0 when none is in it) and the areas stack.
    @ObservationIgnored private var connectionStates: [String] = []
    @ObservationIgnored private var chartsTask: Task<Void, Never>?
    // Activity and locks
    private(set) var processes: [PGActivity] = []
    private(set) var locks: [PGLock] = []
    private(set) var hasLoadedActivity = false
    var activityInterval: Double = 2 { didSet { restartActivity() } }
    var refreshesActivity = true
    var showsIdle = true
    var showsBackground = false
    var activitySearch = ""
    var selectedProcessIDs: Set<Int32> = []
    private(set) var isLoadingActivity = false
    var activityNotice: (text: String, isError: Bool)?
    var onlyAwaitedLocks = false
    var locksSearch = ""
    @ObservationIgnored private var activityTask: Task<Void, Never>?
    // Settings
    private(set) var settings: [PGSetting] = []
    var settingsSearch = ""
    /// The category shown; empty for every one.
    var settingsCategory = ""
    var onlyChangedSettings = false
    var onlyPendingRestart = false
    var selectedSetting: PGSetting.ID?
    private(set) var isLoadingSettings = false
    var settingsProblem: String?
    @ObservationIgnored weak var hostWindow: NSWindow?
    @ObservationIgnored private var isStarted = false

    init(connection: PostgresOpenConnection, session: any PostgresSession, pane: Pane = .charts) {
        self.connection = connection
        self.session = session
        self.pane = pane
    }

    var isReadOnly: Bool { connection.isReadOnly }

    /// Starts sampling (again, when the tab comes back into view).
    func start() {
        isStarted = true
        restartCharts()
        restartActivity()
        if serverStarted == nil { loadServerStart() }
        if pane == .settings, settings.isEmpty { loadSettings() }
    }

    /// Shows a pane, reading what it shows when it hasn't yet.
    func show(_ pane: Pane) {
        self.pane = pane
        switch pane {
        case .charts: break
        case .activity, .locks: refreshActivity()
        case .settings: if settings.isEmpty { loadSettings() }
        }
    }

    func close() {
        chartsTask?.cancel()
        activityTask?.cancel()
        isStarted = false
    }

    // MARK: Charts

    private func restartCharts() {
        chartsTask?.cancel()
        guard isStarted else { return }
        let interval = interval
        chartsTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if !isPaused { await sample() }
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    private func sample() async {
        do {
            let sample = try await PGMonitoring.sample(session: session)
            chartProblem = nil
            record(sample)
        } catch is CancellationError {
        } catch {
            chartProblem = PostgresAdmin.message(error)
        }
    }

    private func loadServerStart() {
        let session = session
        Task {
            let result = try? await session.query("SELECT extract(epoch FROM pg_catalog.pg_postmaster_start_time())::float8",
                                                  in: session.profile.initialDatabase)
            if let text = result?.rows.first?.first ?? nil, let seconds = Double(text) {
                serverStarted = Date(timeIntervalSince1970: seconds)
            }
        }
    }

    /// Adds a sample to the charts: counters as rates since the sample before (a gap where there's none), connections
    /// as they are.
    func record(_ sample: PGServerSample) {
        let time = sample.time
        var added: [Chart: [Point]] = [:]
        func add(_ chart: Chart, _ series: String, _ value: Double) {
            added[chart, default: []].append(Point(time: time, series: series, segment: segments[chart] ?? 0, value: value))
        }
        if let previous {
            if let rates = PGMonitoring.rates(from: previous, to: sample) {
                latestRates = rates
                add(.transactions, "committed", max(rates.transactions - rates.rollbacks, 0))
                add(.transactions, "rolled back", rates.rollbacks)
                if let ratio = rates.cacheHitRatio { add(.cacheHits, "hit ratio", ratio * 100) } else { gap(.cacheHits) }
                add(.rows, "read", rates.rowsRead)
                add(.rows, "written", rates.rowsWritten)
                add(.temporaryFiles, "written", rates.tempBytes)
            } else {
                latestRates = nil
                for chart in [Chart.transactions, .cacheHits, .rows, .temporaryFiles] { gap(chart) }
            }
        }
        for state in sample.connectionsByState.keys where !connectionStates.contains(state) {
            connectionStates.append(state)
            connectionStates.sort { Self.stateOrder($0) < Self.stateOrder($1) }
        }
        for state in connectionStates { add(.connections, state, Double(sample.connectionsByState[state] ?? 0)) }
        for (chart, values) in added {
            var all = points[chart, default: []] + values
            let series = max(Set(all.map(\.series)).count, 1)
            if all.count > Self.keptSamples * series { all.removeFirst(all.count - Self.keptSamples * series) }
            points[chart] = all
        }
        previous = sample
        latest = sample
    }

    private func gap(_ chart: Chart) {
        segments[chart, default: 0] += 1
    }

    /// Busy states first, so they're at the bottom of the stack.
    static func stateOrder(_ state: String) -> Int {
        ["active", "idle in transaction", "idle in transaction (aborted)", "fastpath function call", "idle", "disabled", "unknown"]
            .firstIndex(of: state) ?? 50
    }

    /// The charts that have something to draw.
    var availableCharts: [Chart] {
        Chart.allCases.filter { !(points[$0] ?? []).isEmpty || ($0 != .connections && latest != nil) }
    }

    var shownCharts: [Chart] { availableCharts.filter { !hiddenCharts.contains($0) } }

    /// Client connections now, of the most the server allows.
    var connectionCount: Int { latest?.connectionsByState.values.reduce(0, +) ?? 0 }

    // MARK: Activity

    private func restartActivity() {
        activityTask?.cancel()
        guard isStarted else { return }
        let interval = activityInterval
        activityTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if pane == .activity || pane == .locks, refreshesActivity { await loadActivity() }
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    func refreshActivity() {
        Task { await loadActivity() }
    }

    func loadActivity() async {
        isLoadingActivity = true
        defer { isLoadingActivity = false }
        let session = session
        do {
            async let processes = PGMonitoring.activity(session: session)
            async let locks = PGMonitoring.locks(session: session)
            let (listed, held) = try await (processes, locks)
            self.processes = listed
            self.locks = held
            hasLoadedActivity = true
            selectedProcessIDs = selectedProcessIDs.intersection(Set(listed.map(\.processID)))
            if activityNotice?.isError == true { activityNotice = nil }
        } catch is CancellationError {
        } catch {
            activityNotice = (PostgresAdmin.message(error), true)
        }
    }

    /// Whether a process is a client's connection (a hidden one, whose type the server doesn't say, counts as one).
    static func isClient(_ process: PGActivity) -> Bool {
        process.backendType == "client backend" || process.backendType.isEmpty
    }

    /// The processes the filters let through.
    var shownProcesses: [PGActivity] {
        let text = activitySearch.trimmingCharacters(in: .whitespaces)
        return processes.filter { process in
            if !showsBackground, !Self.isClient(process) { return false }
            if !showsIdle, process.state == "idle" { return false }
            guard !text.isEmpty else { return true }
            return String(process.processID) == text
                || [process.database, process.user, process.application, process.clientAddress, process.query, process.state, process.backendType]
                    .contains { $0?.localizedCaseInsensitiveContains(text) == true }
        }
    }

    var selectedProcess: PGActivity? {
        guard let id = selectedProcessIDs.sorted().first else { return nil }
        return processes.first { $0.processID == id }
    }

    /// The processes waiting on `processID`.
    func blocked(by processID: Int32) -> [Int32] {
        processes.filter { $0.blockedBy.contains(processID) }.map(\.processID)
    }

    func locks(of processID: Int32) -> [PGLock] {
        locks.filter { $0.processID == processID }
    }

    /// The selected processes that can be stopped: client connections and the server's workers, not its own
    /// housekeeping (which it would start again).
    var stoppableSelection: [Int32] {
        processes.filter { selectedProcessIDs.contains($0.processID) }.map(\.processID)
    }

    /// Cancel Query (stops what a process is running) or Terminate (closes its connection), after asking.
    func stopSelected(terminating: Bool) {
        let chosen = stoppableSelection
        guard !chosen.isEmpty, !isReadOnly else { return }
        let session = session
        Task {
            let title: String
            let message: String
            if terminating {
                title = chosen.count == 1 ? "Terminate process \(chosen[0])?" : "Terminate \(chosen.count) processes?"
                message = "Their connections are closed, and a transaction left open is rolled back. Applications using them have to connect again."
            } else {
                title = chosen.count == 1 ? "Cancel the query of process \(chosen[0])?" : "Cancel the queries of \(chosen.count) processes?"
                message = "What they’re running stops with an error, and a transaction it was in fails. Their connections stay open."
            }
            guard await PostgresAdmin.ask(title, message, action: terminating ? "Terminate" : "Cancel Query", keep: terminating ? "Cancel" : "Keep Running",
                                          destructive: true, over: hostWindow) else { return }
            var asked = 0
            var gone = 0
            var failures: [String] = []
            for processID in chosen {
                do {
                    if try await PGMonitoring.stop(processID, terminating: terminating, session: session) { asked += 1 } else { gone += 1 }
                } catch {
                    failures.append("Process \(processID): " + PostgresAdmin.message(error, needs: Self.stopNeeds))
                }
            }
            if !failures.isEmpty {
                activityNotice = (failures.joined(separator: "\n"), true)
            } else {
                var text = terminating ? "Asked the server to close \(asked == 1 ? "the connection" : "\(asked) connections")."
                    : "Asked the server to cancel \(asked == 1 ? "the query" : "\(asked) queries")."
                if asked == 0 { text = "" }
                if gone > 0 { text += (text.isEmpty ? "" : " ") + (gone == 1 ? "One process had already ended." : "\(gone) processes had already ended.") }
                activityNotice = (text, false)
            }
            await loadActivity()
        }
    }

    /// Selects a process in the Activity pane (from a lock, or a process it's waiting on).
    func reveal(_ processID: Int32) {
        showsBackground = showsBackground || processes.first { $0.processID == processID }.map { !Self.isClient($0) } == true
        if processes.first(where: { $0.processID == processID })?.state == "idle" { showsIdle = true }
        activitySearch = ""
        selectedProcessIDs = [processID]
        pane = .activity
    }

    func copyQuery(_ process: PGActivity) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(process.query, forType: .string)
    }

    /// Opens a process's statement in a console on its database.
    func openInConsole(_ process: PGActivity) {
        guard let workspace = connection.workspace, !process.query.isEmpty else { return }
        workspace.openConsole(in: connection, database: process.database ?? session.profile.initialDatabase, script: process.query)
    }

    // MARK: Locks

    var shownLocks: [PGLock] {
        let text = locksSearch.trimmingCharacters(in: .whitespaces)
        return locks.filter { lock in
            if onlyAwaitedLocks, lock.isGranted { return false }
            guard !text.isEmpty else { return true }
            return String(lock.processID) == text
                || [lock.lockType, lock.mode, lock.relation, lock.database].contains { $0?.localizedCaseInsensitiveContains(text) == true }
        }
    }

    var awaitedLockCount: Int { locks.filter { !$0.isGranted }.count }

    // MARK: Settings

    func loadSettings() {
        isLoadingSettings = true
        let session = session
        Task {
            defer { isLoadingSettings = false }
            do {
                settings = try await PGMonitoring.settings(session: session)
                settingsProblem = nil
            } catch {
                settingsProblem = PostgresAdmin.message(error)
            }
        }
    }

    var settingCategories: [String] {
        Array(Set(settings.map(\.category))).sorted()
    }

    var shownSettings: [PGSetting] {
        let text = settingsSearch.trimmingCharacters(in: .whitespaces)
        return settings.filter { setting in
            if !settingsCategory.isEmpty, setting.category != settingsCategory { return false }
            if onlyChangedSettings, setting.source == "default" { return false }
            if onlyPendingRestart, !setting.pendingRestart { return false }
            guard !text.isEmpty else { return true }
            return setting.name.localizedCaseInsensitiveContains(text) || setting.description.localizedCaseInsensitiveContains(text)
                || setting.value.localizedCaseInsensitiveContains(text)
        }
    }

    var pendingRestartCount: Int { settings.filter(\.pendingRestart).count }

    func copySetting(_ setting: PGSetting) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("\(setting.name) = \(PostgresSettingText.value(setting))", forType: .string)
    }
}

/// A setting's value as people read it: in its unit, scaled ("128 MB" for 16384 blocks of 8kB, "1 min" for 60000 ms).
enum PostgresSettingText {
    static func value(_ setting: PGSetting) -> String {
        value(setting.value, unit: setting.unit)
    }

    static func value(_ text: String, unit: String?) -> String {
        guard let unit, !unit.isEmpty else { return text }
        guard let number = Int64(text) else { return "\(text) \(unit)" }
        // -1 (and for most, 0) mean off or no limit rather than an amount.
        if number < 0 { return text }
        let (multiplier, base) = split(unit)
        if let bytes = bytesPerUnit(base) {
            return bytesText(number * multiplier * bytes)
        }
        if let milliseconds = millisecondsPerUnit(base) {
            return timeText(Double(number * multiplier) * milliseconds)
        }
        return "\(text) \(unit)"
    }

    /// "8kB" as 8 and "kB"; "ms" as 1 and "ms".
    private static func split(_ unit: String) -> (Int64, String) {
        let digits = unit.prefix(while: \.isNumber)
        return (Int64(digits) ?? 1, String(unit.dropFirst(digits.count)))
    }

    private static func bytesPerUnit(_ unit: String) -> Int64? {
        switch unit {
        case "B": 1
        case "kB": 1024
        case "MB": 1024 * 1024
        case "GB": 1024 * 1024 * 1024
        case "TB": 1024 * 1024 * 1024 * 1024
        default: nil
        }
    }

    private static func millisecondsPerUnit(_ unit: String) -> Double? {
        switch unit {
        case "us": 0.001
        case "ms": 1
        case "s": 1000
        case "min": 60_000
        case "h": 3_600_000
        case "d": 86_400_000
        default: nil
        }
    }

    /// The largest unit the amount fills exactly, as the server writes them (1024 bytes to a kB): "128 MB", "4 GB", "1536 kB".
    static func bytesText(_ bytes: Int64) -> String {
        if bytes == 0 { return "0" }
        for (size, name) in [(Int64(1) << 40, "TB"), (Int64(1) << 30, "GB"), (Int64(1) << 20, "MB"), (Int64(1) << 10, "kB")] where bytes % size == 0 {
            return "\(bytes / size) \(name)"
        }
        return "\(bytes) bytes"
    }

    /// The largest unit the time fills exactly: "1 min", "30 s", "250 ms", "2 h".
    static func timeText(_ milliseconds: Double) -> String {
        if milliseconds == 0 { return "0" }
        for (size, name) in [(86_400_000.0, "d"), (3_600_000.0, "h"), (60_000.0, "min"), (1000.0, "s"), (1.0, "ms")]
        where milliseconds >= size && milliseconds.truncatingRemainder(dividingBy: size) == 0 {
            return "\(Int64(milliseconds / size)) \(name)"
        }
        return "\(Int64((milliseconds * 1000).rounded())) µs"
    }
}
