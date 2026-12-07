import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The tabs of a Snowflake window's operations tools: Warehouses, Query History, Running Queries and Time Travel (the
/// account's dropped tables, schemas and databases), one each per connection.
enum SnowflakeOpsToolKind: String, CaseIterable {
    case warehouses
    case queryHistory
    case runningQueries
    case timeTravel

    var title: String {
        switch self {
        case .warehouses: "Warehouses"
        case .queryHistory: "Query History"
        case .runningQueries: "Running Queries"
        case .timeTravel: "Time Travel"
        }
    }

    var symbol: String {
        switch self {
        case .warehouses: "server.rack"
        case .queryHistory: "clock.arrow.circlepath"
        case .runningQueries: "bolt.horizontal.circle"
        case .timeTravel: "arrow.uturn.backward.circle"
        }
    }

    /// "snowflake.warehouses".
    var identity: String { "snowflake." + rawValue }
}

/// A tab of a Snowflake window's operations tools.
protocol SnowflakeOpsTool: RelationalTabModel {}

extension SnowflakeOpsTool {
    var tabArea: RelationalTabArea { .tool }

    /// The connection's signed-in account; nil while it signs in again.
    var session: (any SnowflakeSession)? { connection.snowflakeSession }

    /// The Snowflake window the tab is in, for its sheets and commands.
    var windowController: SnowflakeWindowController? { hostWindow?.windowController as? SnowflakeWindowController }

    /// Why a tool can't read now.
    var notConnected: String { "“\(connection.name)” isn’t signed in. Connect to it in the explorer, then refresh." }
}

// MARK: Refreshing

/// Refreshes a tool on a visible interval, while its tab is in front: it holds still while Pause is on, a menu is open or
/// a sheet is over the window, and while the tool says why it shouldn't ask now (`hold`).
@Observable
final class SnowflakeOpsPolling {
    /// The intervals offered, in seconds.
    static let intervals: [Double] = [5, 10, 30, 60]

    var interval: Double { didSet { if interval != oldValue { restart() } } }
    var isPaused = false
    /// Why the refresh holds now, beyond Pause.
    private(set) var holdReason: String?
    private(set) var lastRefresh: Date?
    @ObservationIgnored weak var window: NSWindow?
    /// Why the tool shouldn't be asked now (the warehouse it reads with would wake), or nil.
    @ObservationIgnored var hold: (() -> String?)?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var tick: (() async -> Void)?
    @ObservationIgnored private(set) var isSuspended = false

    init(interval: Double) {
        self.interval = interval
        SnowflakeOpsMenuTracking.shared.start()
    }

    /// Starts calling `tick` every interval (at once first), as the tab shows.
    func start(_ tick: @escaping () async -> Void) {
        self.tick = tick
        isSuspended = false
        restart()
    }

    /// Stops while the tab is hidden: nothing is asked until `start` again.
    func suspend() {
        isSuspended = true
        loop?.cancel()
        loop = nil
    }

    /// Stops, as the tab closes.
    func stop() {
        loop?.cancel()
        loop = nil
        tick = nil
    }

    func noteRefreshed() {
        lastRefresh = Date()
    }

    private func restart() {
        loop?.cancel()
        guard tick != nil, !isSuspended else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if let reason = holdingReason() {
                    holdReason = reason
                } else {
                    holdReason = nil
                    await tick?()
                }
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    private func holdingReason() -> String? {
        if isPaused { return "Paused." }
        if SnowflakeOpsMenuTracking.shared.isMenuOpen { return "Holding still while a menu is open." }
        if window?.attachedSheet != nil { return "Holding still while a sheet is open." }
        return hold?()
    }
}

/// Whether a menu is open anywhere in PuggleDB: the tools that refresh on a timer hold still meanwhile.
@MainActor
final class SnowflakeOpsMenuTracking {
    static let shared = SnowflakeOpsMenuTracking()

    private var openMenus = 0
    private var observers: [NSObjectProtocol] = []

    var isMenuOpen: Bool { openMenus > 0 }

    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { SnowflakeOpsMenuTracking.shared.openMenus += 1 }
        })
        observers.append(center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { SnowflakeOpsMenuTracking.shared.openMenus = max(SnowflakeOpsMenuTracking.shared.openMenus - 1, 0) }
        })
    }
}

/// The status bar's refresh controls: why it holds, the interval, Pause.
struct SnowflakeOpsPollingControls: View {
    @Bindable var polling: SnowflakeOpsPolling

    var body: some View {
        if let reason = polling.holdReason {
            Label(reason, systemImage: "pause.circle").foregroundStyle(Theme.textTertiary).lineLimit(1).help(reason)
        }
        Text("Refresh every").foregroundStyle(Theme.textTertiary)
        Picker("Refresh every", selection: $polling.interval) {
            ForEach(SnowflakeOpsPolling.intervals, id: \.self) { seconds in Text("\(Int(seconds)) s").tag(seconds) }
        }
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
        .help(polling.lastRefresh.map { "Last refreshed at \($0.formatted(date: .omitted, time: .standard))" } ?? "How often PuggleDB asks Snowflake")
        BarButton(title: polling.isPaused ? "Resume" : "Pause", symbol: polling.isPaused ? "play.fill" : "pause.fill",
                  help: polling.isPaused ? "Resume refreshing" : "Pause refreshing") { polling.isPaused.toggle() }
    }
}

// MARK: Reading

/// What a tool's read is doing: reading, read, or failed with a sentence (and whether that's Snowflake's "No active
/// warehouse", which the tab offers the warehouse picker for).
@Observable
final class SnowflakeOpsReading {
    private(set) var isReading = false
    private(set) var hasFinished = false
    private(set) var problem: String?
    private(set) var needsWarehouse = false

    /// Runs a read on the connection's account; nil when it failed (the problem is kept) or there's no session.
    func read<T>(on connection: RelationalOpenConnection, _ body: (any SnowflakeSession) async throws -> T) async -> T? {
        guard let session = connection.snowflakeSession else {
            problem = "“\(connection.name)” isn’t signed in. Connect to it in the explorer, then refresh."
            hasFinished = true
            return nil
        }
        isReading = true
        defer {
            isReading = false
            hasFinished = true
        }
        do {
            let value = try await body(session)
            problem = nil
            needsWarehouse = false
            return value
        } catch is CancellationError {
            return nil
        } catch {
            if connection.noteFailure(error) { return nil }
            needsWarehouse = SnowflakeWords.isNoWarehouse(error)
            problem = needsWarehouse ? SnowflakeWords.noWarehouse : OpenConnection.message(error)
            return nil
        }
    }

    func clearProblem() {
        problem = nil
        needsWarehouse = false
    }

    /// The session has no warehouse, so nothing is sent: the problem offers the warehouse picker.
    func noteNoWarehouse() {
        problem = SnowflakeWords.noWarehouse
        needsWarehouse = true
        hasFinished = true
    }
}

/// The warehouse a Snowflake connection's own sessions use, and its state from SHOW WAREHOUSES (which needs none):
/// whether reading something that needs a warehouse would wake it.
struct SnowflakeOpsSessionWarehouse {
    /// Empty when the sessions have no warehouse.
    let name: String
    /// Nil when SHOW WAREHOUSES doesn't list it (the role can't see it, or it's gone).
    let warehouse: SnowflakeWarehouse?

    var isRunning: Bool { warehouse?.state.isRunning == true }

    static func read(on session: any SnowflakeSession) async throws -> SnowflakeOpsSessionWarehouse {
        let name = await session.context.warehouse
        guard !name.isEmpty else { return SnowflakeOpsSessionWarehouse(name: "", warehouse: nil) }
        return SnowflakeOpsSessionWarehouse(name: name, warehouse: try await SnowflakeWarehouses.warehouse(named: name, on: session))
    }

    /// "COMPUTE_WH, which is suspended now: it starts, and uses credits until it suspends again".
    var wakeSentence: String {
        guard let warehouse, !warehouse.state.isRunning else { return name }
        let suspends = warehouse.autoSuspendSeconds.map { " (\(SnowflakeWarehouses.durationText($0)) after its last query)" } ?? ""
        return warehouse.autoResume
            ? "\(name), which is suspended now: it starts, and uses credits until it suspends again\(suspends)"
            : "\(name), which is suspended now and doesn’t resume by itself: resume it first"
    }
}

/// The bar a read's problem shows in: the sentence, Use Warehouse… when the session has none, and Try Again.
struct SnowflakeOpsProblemBar: View {
    let text: String
    var needsWarehouse = false
    var useWarehouse: (() -> Void)?
    let retry: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: needsWarehouse ? "cpu" : "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
            Text(text).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if needsWarehouse, let useWarehouse {
                BarButton(title: "Use Warehouse…", symbol: "cpu", help: "Choose a warehouse for the window’s sessions", action: useWarehouse)
            }
            BarButton(title: "Try Again", symbol: "arrow.clockwise", help: "Read it again", action: retry)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Theme.warning.opacity(0.08))
    }
}

/// A plain sentence under a tool's filters: what reading costs, what's held back.
struct SnowflakeOpsInfoBar: View {
    let text: String
    var symbol = "info.circle"

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(Theme.textSecondary)
            Text(text).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.bar)
    }
}

/// What a list shows over itself: that it's reading, that it has nothing, or nothing (it has rows, or a bar says why).
struct SnowflakeOpsListOverlay: View {
    let isLoading: Bool
    let isEmpty: Bool
    let symbol: String
    let title: String
    let message: String

    var body: some View {
        if isLoading {
            ProgressView().controlSize(.small)
        } else if isEmpty {
            EmptyStateView(symbol: symbol, title: title, message: message)
        }
    }
}

// MARK: Changes

/// Runs a change Snowflake's operations tools make for the shared review sheet (`RelationalChangeState`): each statement
/// on its own (Snowflake commits DDL as it runs), keeping what the last one answered (SYSTEM$CANCEL_QUERY's sentence).
final class SnowflakeOpsChangeRunner: RelationalChangeRunning {
    let connection: RelationalOpenConnection
    private let syntax: any RelationalSyntax
    /// The first value of the last statement's first row, when it gave one.
    private(set) var lastAnswer: String?

    /// Nil when the connection isn't signed in.
    init?(_ connection: RelationalOpenConnection) {
        guard let dialect = connection.dialect else { return nil }
        self.connection = connection
        syntax = dialect
    }

    var name: String { connection.name }
    var displayColor: ConnectionColor? { connection.color }
    var isReadOnly: Bool { connection.isReadOnly }
    var isProduction: Bool { connection.isProduction }
    var isConnected: Bool { connection.snowflakeSession != nil }
    var changeSyntax: any RelationalSyntax { syntax }

    func runChange(_ change: RelationalChange) async throws {
        guard let session = connection.snowflakeSession else { throw DatabaseError.connection(message: "“\(name)” isn’t signed in.") }
        let count = change.statements.count
        for (index, statement) in change.statements.enumerated() {
            do {
                let results = try await session.execute(statement, in: change.database)
                lastAnswer = results.last?.rows.first?.first ?? nil
            } catch {
                connection.noteFailure(error)
                throw RelationalChange.Failure.of(error, at: index, count: count, applied: Array(change.statements.prefix(index)))
            }
        }
    }
}

/// The reviews the operations tools show before anything changes.
enum SnowflakeOpsReview {
    /// A review of statements that each run on their own: `credits` (orange, under the SQL) says plainly when the change
    /// uses credits, `notes` the rest (`notesFor` when the options change them). `runNote` says how it runs, when the
    /// default words don't fit.
    @discardableResult
    static func present(title: String, message: String, action: String, statements: [String], credits: String? = nil, notes: [String] = [],
                        isDestructive: Bool = false, confirmName: String? = nil, runNote: String? = nil, options: [RelationalChangeOption] = [],
                        notesFor: (([String: Bool]) -> [String])? = nil, build: (([String: Bool]) -> [String])? = nil,
                        on connection: RelationalOpenConnection, over window: NSWindow?,
                        onDone: ((SnowflakeOpsChangeRunner) -> Void)? = nil) -> RelationalChangeState? {
        guard !connection.isReadOnly,
              let state = make(title: title, message: message, action: action, statements: statements, credits: credits, notes: notes,
                               isDestructive: isDestructive, confirmName: confirmName, runNote: runNote, options: options, notesFor: notesFor,
                               build: build, on: connection, onDone: onDone) else { return nil }
        state.present(over: window)
        return state
    }

    /// The review without showing it: a form's Review SQL… page (`RelationalFormFlow.makeChange`).
    static func make(title: String, message: String, action: String, statements: [String], credits: String? = nil, notes: [String] = [],
                     isDestructive: Bool = false, confirmName: String? = nil, runNote: String? = nil, options: [RelationalChangeOption] = [],
                     notesFor: (([String: Bool]) -> [String])? = nil, build: (([String: Bool]) -> [String])? = nil,
                     on connection: RelationalOpenConnection, onDone: ((SnowflakeOpsChangeRunner) -> Void)? = nil) -> RelationalChangeState? {
        guard let runner = SnowflakeOpsChangeRunner(connection) else { return nil }
        let state = RelationalChangeState(title: title, message: message, actionTitle: action, isDestructive: isDestructive, connection: runner,
                                          options: options, confirmName: confirmName, warning: credits, notes: notes, notesFor: notesFor) { chosen in
            let built = build?(chosen) ?? statements
            var change = RelationalChange(statements: built, mode: .eachOnItsOwn, database: "")
            change.runNote = runNote ?? (built.count > 1
                ? "Each statement runs on its own, as Snowflake commits each as it runs: if one fails, the ones before it stay done."
                : nil)
            return change
        }
        state.onDone = { onDone?(runner) }
        return state
    }
}

// MARK: Words

/// How the operations tools write numbers, times and sizes, and put text on the pasteboard.
enum SnowflakeOpsText {
    static func bytes(_ count: Int64?) -> String {
        guard let count else { return "" }
        return ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    /// "1.5 s", "2 min 5 s", "350 ms".
    static func seconds(_ value: Double?) -> String {
        guard let value else { return "" }
        if value < 1 { return "\(Int((value * 1000).rounded())) ms" }
        if value < 60 { return String(format: value < 10 ? "%.1f s" : "%.0f s", value) }
        let whole = Int(value.rounded())
        if whole < 3600 { return "\(whole / 60) min \(whole % 60) s" }
        return "\(whole / 3600) h \(whole % 3600 / 60) min"
    }

    /// "Today 09:30:02", or a date and time.
    static func time(_ date: Date?) -> String {
        guard let date else { return "" }
        return Calendar.current.isDateInToday(date) ? "Today " + date.formatted(date: .omitted, time: .standard)
            : date.formatted(date: .abbreviated, time: .standard)
    }

    static func count(_ number: Int, _ one: String, _ many: String? = nil) -> String {
        number == 1 ? "1 \(one)" : "\(number.formatted()) \(many ?? one + "s")"
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
