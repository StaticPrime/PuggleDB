import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The tabs of a Redshift window's operations tools, one each per connection: Running Queries (with the sessions),
/// Locks and Transactions, Query History and Workload.
enum RedshiftOpsToolKind: String, CaseIterable {
    case runningQueries
    case locks
    case queryHistory
    case workload

    var title: String {
        switch self {
        case .runningQueries: "Running Queries"
        case .locks: "Locks and Transactions"
        case .queryHistory: "Query History"
        case .workload: "Workload"
        }
    }

    var symbol: String {
        switch self {
        case .runningQueries: "bolt.horizontal.circle"
        case .locks: "lock"
        case .queryHistory: "clock.arrow.circlepath"
        case .workload: "tray.2"
        }
    }

    /// "redshift.runningQueries".
    var identity: String { "redshift." + rawValue }
}

/// A tab of a Redshift window's operations tools. Each reads when it opens and when the person refreshes; on a
/// provisioned cluster it can also read again at an interval while its tab is shown (`RedshiftOpsAutoRefresh`), never on
/// Serverless, which bills every query.
protocol RedshiftOpsTool: RelationalTabModel {}

extension RedshiftOpsTool {
    var tabArea: RelationalTabArea { .tool }

    /// The connection's signed-in cluster or workgroup; nil while it signs in again.
    var session: (any RedshiftSession)? { connection.redshiftSession }

    /// Provisioned cluster or Serverless workgroup, as the connection was saved.
    var deployment: RedshiftDeployment { RedshiftOpsTools.deployment(of: connection) }

    /// The Redshift window the tab is in, for its sheets and commands.
    var windowController: RedshiftWindowController? { hostWindow?.windowController as? RedshiftWindowController }
}

/// What the operations tools share about their connection.
enum RedshiftOpsTools {
    /// Provisioned cluster or Serverless workgroup: the session's, else the saved connection's.
    static func deployment(of connection: RelationalOpenConnection) -> RedshiftDeployment {
        connection.redshiftSession?.profile.deployment ?? connection.redshiftProfile?.deployment ?? .provisioned
    }

    /// Why a tool can't read now.
    static func notSignedIn(_ connection: RelationalOpenConnection) -> String {
        "“\(connection.name)” isn’t signed in. Connect to it in the explorer, then refresh."
    }
}

// MARK: Reading

/// What a tool's read is doing: reading, read, or failed with a sentence. A read asked for while one is running is
/// dropped rather than sent twice: on Serverless each is billed.
@Observable
final class RedshiftOpsReading {
    private(set) var isReading = false
    /// A read has finished at least once, whatever came of it.
    private(set) var hasFinished = false
    private(set) var problem: String?

    /// Runs a read on the connection's signed-in session; nil when it failed (the problem is kept), when there's no
    /// session, and when another read is running.
    func read<T>(on connection: RelationalOpenConnection, _ body: (any RedshiftSession) async throws -> T) async -> T? {
        guard let session = connection.redshiftSession else {
            problem = RedshiftOpsTools.notSignedIn(connection)
            hasFinished = true
            return nil
        }
        guard !isReading else { return nil }
        isReading = true
        defer {
            isReading = false
            hasFinished = true
        }
        do {
            let value = try await body(session)
            problem = nil
            return value
        } catch is CancellationError {
            return nil
        } catch {
            connection.noteFailure(error)
            problem = OpenConnection.message(error)
            return nil
        }
    }

    func clearProblem() {
        problem = nil
    }
}

// MARK: Refreshing by itself

/// Reads a tool again by itself at the interval the person picks, on a provisioned cluster only and only while the
/// tool's tab is shown; it holds still while a menu or a sheet is open. It starts off. On Serverless, which bills every
/// query, it isn't offered: the person refreshes.
@Observable
final class RedshiftOpsAutoRefresh {
    /// The intervals offered, in seconds; none on Serverless.
    let intervals: [Int]
    /// Seconds between reads; nil while the person refreshes by hand.
    var interval: Int? = RedshiftOpsRefresh.defaultInterval {
        didSet { if interval != oldValue { restart() } }
    }
    /// Why it holds still now; nil while it reads on time, or is off.
    private(set) var holdReason: String?
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var tick: (() async -> Void)?
    @ObservationIgnored private var isShown = false

    init(deployment: RedshiftDeployment) {
        intervals = RedshiftOpsRefresh.intervals(for: deployment)
        RedshiftOpsMenuTracking.shared.start()
    }

    /// Whether reading by itself is offered at all: on a provisioned cluster.
    var isOffered: Bool { !intervals.isEmpty }

    /// Whether it reads by itself now: offered, turned on, and the tab shown.
    var isRunning: Bool { loop != nil }

    /// The tab shows: reads by itself with `tick`, if it's turned on.
    func shown(_ tick: @escaping () async -> Void) {
        self.tick = tick
        isShown = true
        restart()
    }

    /// The tab is hidden: nothing is read until it shows again.
    func hidden() {
        isShown = false
        loop?.cancel()
        loop = nil
        holdReason = nil
    }

    /// The tab closes.
    func stop() {
        hidden()
        tick = nil
    }

    private func restart() {
        loop?.cancel()
        loop = nil
        holdReason = nil
        guard isShown, isOffered, let interval, interval > 0, tick != nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self else { return }
                if let reason = self.holdingReason() {
                    self.holdReason = reason
                    continue
                }
                self.holdReason = nil
                await self.tick?()
            }
        }
    }

    private func holdingReason() -> String? {
        if RedshiftOpsMenuTracking.shared.isMenuOpen { return "Holding still while a menu is open." }
        if window?.attachedSheet != nil { return "Holding still while a sheet is open." }
        return nil
    }
}

/// Whether a menu is open anywhere in PuggleDB: a tool reading by itself holds still meanwhile, so the rows under a
/// context menu don't change.
@MainActor
final class RedshiftOpsMenuTracking {
    static let shared = RedshiftOpsMenuTracking()

    private var openMenus = 0
    private var observers: [NSObjectProtocol] = []

    var isMenuOpen: Bool { openMenus > 0 }

    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { RedshiftOpsMenuTracking.shared.openMenus += 1 }
        })
        observers.append(center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { RedshiftOpsMenuTracking.shared.openMenus = max(RedshiftOpsMenuTracking.shared.openMenus - 1, 0) }
        })
    }
}

/// The status bar's refresh controls: when the list was read, how often it reads by itself (a provisioned cluster's
/// choice, off until picked), and Refresh.
struct RedshiftOpsRefreshControls: View {
    @Bindable var autoRefresh: RedshiftOpsAutoRefresh
    let readAt: Date?
    let isReading: Bool
    let refresh: () -> Void

    var body: some View {
        if let readAt {
            Text("Read at \(readAt.formatted(date: .omitted, time: .standard))").foregroundStyle(Theme.textTertiary).lineLimit(1)
        }
        if let reason = autoRefresh.holdReason {
            Label(reason, systemImage: "pause.circle").foregroundStyle(Theme.textTertiary).lineLimit(1).help(reason)
        }
        if autoRefresh.isOffered {
            Picker("Refresh", selection: $autoRefresh.interval) {
                Text("Refresh by Hand").tag(Int?.none)
                ForEach(autoRefresh.intervals, id: \.self) { seconds in Text("Every \(seconds) s").tag(Int?.some(seconds)) }
            }
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            .help("Reads again at this interval while this tab is shown, and never while it’s hidden")
        }
        BarButton(title: "Refresh", symbol: "arrow.clockwise", help: "Read it again now", isDisabled: isReading, action: refresh)
    }
}

// MARK: Bars

/// A plain sentence under a tool's filters: what reading costs, what Redshift doesn't show.
struct RedshiftOpsInfoBar: View {
    let text: String
    var symbol = "info.circle"

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(Theme.textSecondary)
            Text(text).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.bar)
    }
}

/// The bar a read's problem shows in, with Try Again.
struct RedshiftOpsProblemBar: View {
    let text: String
    let retry: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
            Text(text).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            BarButton(title: "Try Again", symbol: "arrow.clockwise", help: "Read it again", action: retry)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Theme.warning.opacity(0.08))
    }
}

/// The sentences a tool shows under its filters: a problem first, then what was left out and what Redshift doesn't show
/// the signed-in user, then what reading costs. Each comes with a divider under it.
struct RedshiftOpsNotes: View {
    let problem: String?
    let notes: [String]
    let retry: () -> Void

    var body: some View {
        if let problem {
            RedshiftOpsProblemBar(text: problem, retry: retry)
            Divider()
        }
        ForEach(notes, id: \.self) { note in
            RedshiftOpsInfoBar(text: note, symbol: note == RedshiftOpsRefresh.serverlessNote ? "dollarsign.circle" : "info.circle")
            Divider()
        }
    }
}

/// What a list shows over itself: that it's reading, that it has nothing (and why), or nothing at all.
struct RedshiftOpsListOverlay: View {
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

// MARK: Stopping

/// A stop that failed, in the words `RedshiftOpsStop.failure` gives it.
struct RedshiftOpsStopFailure: LocalizedError {
    let message: String

    var errorDescription: String? { message }
}

/// Runs a stop (Cancel Query, Terminate Session) for the shared review sheet: its statements on a pooled connection, or
/// on one of its own when they go through the superuser queue (`RelationalChange.usesOwnConnection`), and a failure in
/// the words that say what happened to the session.
final class RedshiftOpsStopRunner: RelationalChangeRunning {
    let connection: RelationalOpenConnection
    let action: RedshiftOpsStop.Action
    private let syntax: any RelationalSyntax

    /// Nil when the connection isn't signed in.
    init?(_ connection: RelationalOpenConnection, action: RedshiftOpsStop.Action) {
        guard let dialect = connection.dialect else { return nil }
        self.connection = connection
        self.action = action
        syntax = dialect
    }

    var name: String { connection.name }
    var displayColor: ConnectionColor? { connection.color }
    var isReadOnly: Bool { connection.isReadOnly }
    var isProduction: Bool { connection.isProduction }
    var isConnected: Bool { connection.redshiftSession != nil }
    var changeSyntax: any RelationalSyntax { syntax }

    func runChange(_ change: RelationalChange) async throws {
        guard let session = connection.redshiftSession else { throw DatabaseError.connection(message: RedshiftOpsTools.notSignedIn(connection)) }
        do {
            try await change.run(on: session)
        } catch {
            let cause = (error as? RelationalChange.Failure)?.cause ?? error
            if connection.noteFailure(cause) { throw error }
            throw RedshiftOpsStopFailure(message: RedshiftOpsStop.failure(cause, action: action))
        }
    }
}

/// The reviews the operations tools show before they stop anything.
enum RedshiftOpsReviews {
    /// The option that sends a superuser's stop through the superuser queue.
    static let superuserQueueOption = "superuserQueue"

    /// Shows the review of a stop over `window`, offering the superuser queue to a superuser on a provisioned cluster;
    /// `onDone` runs once it went through. Nil for a read-only connection, or one that isn't signed in.
    @discardableResult
    static func presentStop(_ review: RedshiftOpsStop.Review, offersSuperuserQueue: Bool, on connection: RelationalOpenConnection, over window: NSWindow?,
                            onDone: @escaping () -> Void) -> RelationalChangeState? {
        guard !connection.isReadOnly, let runner = RedshiftOpsStopRunner(connection, action: review.action) else { return nil }
        let options = offersSuperuserQueue ? [RelationalChangeOption(
            id: superuserQueueOption, title: "Run it in the superuser queue",
            help: "Sets the query group to superuser on a connection of its own first, so the stop doesn’t wait in a queue full of other work.",
            isOn: false)] : []
        var message = review.summary
        if !review.statementText.isEmpty {
            message += "\n\n" + (review.action == .cancel ? "The statement: " : "It’s running: ") + RedshiftOpsText.preview(review.statementText)
        }
        let (action, processID) = (review.action, review.processID)
        let state = RelationalChangeState(title: review.title, message: message, actionTitle: action.title, isDestructive: true, connection: runner,
                                          options: options, notes: review.notes) { chosen in
            let throughQueue = chosen[superuserQueueOption] == true
            var change = RelationalChange(statements: RedshiftOpsStop.statements(action, processID: processID, superuserQueue: throughQueue),
                                          mode: .eachOnItsOwn, database: connection.initialDatabase)
            change.usesOwnConnection = throughQueue
            change.runNote = throughQueue
                ? "Runs on a connection of its own, which is closed afterwards, so no other statement is left in the superuser queue."
                : "Runs on its own, outside a transaction."
            return change
        }
        state.onDone = onDone
        state.present(over: window)
        return state
    }
}

// MARK: Consoles

/// The person's own consoles on a connection, and the server's number for each one's session.
enum RedshiftOpsConsoles {
    /// Each console on `connection` in `workspace` with its session's process ID (`PG_BACKEND_PID()`), once connected.
    static func consoles(on connection: RelationalOpenConnection, in workspace: RelationalWorkspaceModel) -> [(console: RelationalConsoleModel, processID: Int?)] {
        workspace.tabs.compactMap { tab in
            guard tab.connection === connection, let console = tab.console else { return nil }
            return (console, processID(of: console))
        }
    }

    /// The process ID of a console's session; nil until it's connected.
    static func processID(of console: RelationalConsoleModel) -> Int? {
        console.processID ?? (console.serverConnection as? any RedshiftConnection).map { Int($0.processID) }
    }

    /// The process IDs of the person's consoles on `connection`.
    static func processIDs(on connection: RelationalOpenConnection, in workspace: RelationalWorkspaceModel) -> Set<Int> {
        Set(consoles(on: connection, in: workspace).compactMap(\.processID))
    }
}

// MARK: Words

/// How the operations tools write times, sizes and statements, and put text on the pasteboard.
enum RedshiftOpsText {
    /// Microseconds, as Redshift counts them: "350 ms", "1.5 s", "2 min 5 s".
    static func micros(_ value: Int64?) -> String {
        guard let value, value >= 0 else { return "" }
        return seconds(Double(value) / 1_000_000)
    }

    /// "350 ms", "1.5 s", "2 min 5 s", "3 h 10 min".
    static func seconds(_ value: Double?) -> String {
        guard let value, value >= 0 else { return "" }
        if value < 1 { return "\(Int((value * 1000).rounded())) ms" }
        if value < 60 { return String(format: value < 10 ? "%.1f s" : "%.0f s", value) }
        let whole = Int(value.rounded())
        if whole < 3600 { return "\(whole / 60) min \(whole % 60) s" }
        if whole < 86_400 { return "\(whole / 3600) h \(whole % 3600 / 60) min" }
        return "\(whole / 86_400) d \(whole % 86_400 / 3600) h"
    }

    /// "Today 09:30:02", or a date and time.
    static func time(_ date: Date?) -> String {
        guard let date else { return "" }
        return Calendar.current.isDateInToday(date) ? "Today " + date.formatted(date: .omitted, time: .standard)
            : date.formatted(date: .abbreviated, time: .standard)
    }

    static func bytes(_ count: Int64?) -> String {
        guard let count else { return "" }
        return ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    static func count(_ number: Int, _ one: String, _ many: String? = nil) -> String {
        number == 1 ? "1 \(one)" : "\(number.formatted()) \(many ?? one + "s")"
    }

    /// A statement on one line, cut at `limit` characters.
    static func preview(_ text: String, limit: Int = 300) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > limit ? String(line.prefix(limit)) + "…" : line
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
