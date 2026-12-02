import AppKit
import Charts
import Observation
import PuggleDBKit
import SwiftUI

/// A tab of one of the MySQL window's administration tools (Server Status, Processes, Accounts and Roles…): one of the
/// window's own tools (`RelationalTabArea.tool`), with the connection's MySQL session and server facts at hand.
protocol MySQLServerTool: RelationalTabModel {}

extension MySQLServerTool {
    var tabArea: RelationalTabArea { .tool }

    /// The connection's MySQL session; nil while it's connecting again.
    var session: (any MySQLSession)? { connection.mySQLSession }

    /// What the server said about itself.
    var server: MySQLServerInfo? { connection.mySQLServerInfo }

    /// Amazon Aurora's own parts show only when the server is Aurora.
    var isAurora: Bool { connection.isAurora }

    var isReadOnly: Bool { connection.isReadOnly }

    /// The MySQL window the tab is in, for confirming changes and opening other tabs.
    var windowController: MySQLWindowController? { hostWindow?.windowController as? MySQLWindowController }

    /// What the area learned the connection's account may not change (`MySQLServerAccess`).
    var access: MySQLServerAccess { MySQLServerAccess.of(connection) }

    /// Why one of the area's changes can't be made here: a read-only connection, or a privilege the server said the
    /// account lacks; nil when it can.
    func editRefusal(_ area: MySQLServerAccess.Area) -> String? {
        if isReadOnly { return "The connection is read-only: PuggleDB changes nothing on it." }
        return access.refusal(area)
    }
}

/// What the tool chrome shows about a connection (its name, color, read-only and production marks), for the area's
/// headers.
final class MySQLServerConnectionDisplay: RelationalConnectionDisplay {
    let connection: RelationalOpenConnection

    init(_ connection: RelationalOpenConnection) {
        self.connection = connection
    }

    var name: String { connection.name }
    var displayColor: ConnectionColor? { connection.color }
    var isReadOnly: Bool { connection.isReadOnly }
    var isProduction: Bool { connection.isProduction }
}

/// Why a tool can't read now: no session (the connection is connecting again, or was lost).
let mySQLServerNotConnected = "The connection isn’t open. Reconnect, then refresh."

// MARK: What the account may change

/// What the connection's account turned out not to be allowed to change, area by area: once the server refuses one of
/// an area's changes for want of a privilege (1227 and its kin), that area turns read-only and says why, until the
/// connection disconnects. Kept with the connection (`RelationalOpenConnection.areaState`), so every tab of the area
/// knows.
@Observable
final class MySQLServerAccess {
    /// The parts of the administration a privilege error turns read-only.
    enum Area: String, CaseIterable {
        /// Accounts, roles and their privileges.
        case accounts
        /// Global settings.
        case variables
        /// Stopping connections and statements.
        case processes
        /// Emptying or rotating the logs.
        case logs
        /// Clearing the statement statistics.
        case topQueries
        /// Analyzing, optimizing and dropping indexes.
        case maintenance
        /// Amazon Aurora's binary log retention.
        case replication
        /// A database's character set, collation and options.
        case databases

        /// What the account can't change, for the sentence: “change accounts”.
        var words: String {
            switch self {
            case .accounts: "change accounts and privileges"
            case .variables: "change global settings"
            case .processes: "stop other accounts’ connections"
            case .logs: "empty the logs"
            case .topQueries: "clear the statement statistics"
            case .maintenance: "maintain tables"
            case .replication: "change replication settings"
            case .databases: "change databases"
            }
        }
    }

    private(set) var refusals: [Area: String] = [:]

    /// The record for a connection.
    static func of(_ connection: RelationalOpenConnection) -> MySQLServerAccess {
        connection.areaState("admin.access") { MySQLServerAccess() }
    }

    /// Why an area is read-only now, as a sentence; nil while it isn't.
    func refusal(_ area: Area) -> String? { refusals[area] }

    /// Notes a refused change: when the server said a privilege was missing, the area turns read-only, saying so with
    /// the change's advice. True when it did.
    @discardableResult
    func note(_ error: any Error, in area: Area?) -> Bool {
        guard let area, let error = error as? MySQLServerAdminChangeError, error.isPrivilegeError else { return false }
        let why = error.advice ?? error.serverMessage.message
        refusals[area] = "This account can’t \(area.words) here, so PuggleDB shows them read-only. \(why)"
        return true
    }

    /// Notes a refusal the area found itself (a Kit sentence for a privilege it lacks).
    func note(_ sentence: String, in area: Area) {
        refusals[area] = sentence
    }
}

// MARK: Words and numbers

/// How the administration's tools write numbers, times and errors.
nonisolated enum MySQLServerText {
    /// An error as a sentence (Kit errors already are).
    @MainActor
    static func message(_ error: any Error) -> String {
        OpenConnection.message(error)
    }

    /// "4 s", "12 min", "3 h 20 min": how long something has been going.
    static func elapsed(since date: Date?, now: Date = Date()) -> String {
        guard let date else { return "" }
        return duration(seconds: max(now.timeIntervalSince(date), 0))
    }

    /// "0.4 ms", "12 s", "3 min 20 s", "2 d 4 h".
    static func duration(seconds: Double) -> String {
        if seconds < 0.001 { return seconds == 0 ? "0" : String(format: "%.0f µs", seconds * 1_000_000) }
        if seconds < 1 { return String(format: seconds < 0.01 ? "%.2f ms" : "%.0f ms", seconds * 1000) }
        if seconds < 60 { return String(format: seconds < 10 ? "%.1f s" : "%.0f s", seconds) }
        return Duration.seconds(seconds.rounded()).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
    }

    /// When something happened, short: the time for today's, the day and time for this year's, the date otherwise.
    static func when(_ date: Date?) -> String {
        guard let date else { return "" }
        if Calendar.current.isDateInToday(date) { return date.formatted(date: .omitted, time: .standard) }
        if Calendar.current.isDate(date, equalTo: .now, toGranularity: .year) {
            return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    /// A date in full, for a tooltip.
    static func full(_ date: Date?) -> String {
        date?.formatted(date: .complete, time: .standard) ?? ""
    }

    /// Bytes as people read them: "0 bytes", "12 KB", "1.4 GB".
    static func bytes(_ value: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .binary
        formatter.allowsNonnumericFormatting = false
        return formatter.string(fromByteCount: value)
    }

    /// InnoDB's shouting section titles in title case: "BUFFER POOL AND MEMORY" → "Buffer Pool and Memory", "FILE I/O"
    /// → "File I/O".
    static func titleCase(_ title: String) -> String {
        let small: Set<String> = ["and", "or", "of", "the", "for", "in", "on", "a", "an", "to"]
        return title.lowercased().split(separator: " ").enumerated().map { index, word in
            let word = String(word)
            if word == "i/o" { return "I/O" }
            if index > 0 && small.contains(word) { return word }
            return word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
    }

    /// A count with grouping: "12,480".
    static func count(_ value: Int64) -> String {
        value.formatted()
    }

    /// A rate or amount: whole above 10, one decimal below, "0" for nothing.
    static func number(_ value: Double) -> String {
        if value == 0 { return "0" }
        if abs(value) >= 10 { return Int64(value.rounded()).formatted() }
        return value.formatted(.number.precision(.fractionLength(0...1)))
    }

    /// A percentage: "42%", "4.5%".
    static func percent(_ value: Double) -> String {
        (abs(value) >= 10 ? Int(value.rounded()).formatted() : value.formatted(.number.precision(.fractionLength(0...1)))) + "%"
    }

    /// Bytes per second: "0", "12 KB/s".
    static func byteRate(_ value: Double) -> String {
        value == 0 ? "0" : bytes(Int64(value.rounded())) + "/s"
    }

    /// Text on one line, its runs of white space made single spaces.
    static func oneLine(_ text: String?) -> String {
        (text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// "a", "a and b", "a, b and c".
    static func list(_ items: [String]) -> String {
        guard items.count > 1, let last = items.last else { return items.first ?? "" }
        return items.dropLast().joined(separator: ", ") + " and " + last
    }

    /// "1 account", "3 accounts".
    static func plural(_ count: Int, _ one: String, _ many: String? = nil) -> String {
        "\(count.formatted()) \(count == 1 ? one : many ?? one + "s")"
    }

    /// Copies text to the clipboard.
    @MainActor
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Whether a row matches a search: every word of it appears in one of the texts, in any case.
    static func matches(_ search: String, _ texts: String?...) -> Bool {
        let words = search.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        let haystack = texts.compactMap { $0?.lowercased() }.joined(separator: " ")
        return words.allSatisfy { haystack.contains($0) }
    }
}

// MARK: Refreshing on a timer

/// A tool's refresh on a visible interval (1 to 30 seconds), which holds still while paused, while a menu is open or
/// while a sheet is up, so rows don't move under the pointer: Server Status, Processes and Locks. It runs only while
/// its tab is shown (`start` as it shows, `suspend` as it's hidden), so a hidden tab never keeps a serverless instance
/// awake.
@Observable
final class MySQLServerPolling {
    /// The intervals offered, in seconds.
    static let intervals: [Double] = [1, 2, 5, 10, 30]

    var interval: Double { didSet { if interval != oldValue { restart() } } }
    var isPaused = false
    /// Why the refresh holds now, beyond Pause.
    private(set) var holdReason: String?
    private(set) var lastRefresh: Date?
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var tick: (() async -> Void)?
    /// The tab is hidden: a change of interval doesn't start the loop again.
    @ObservationIgnored private(set) var isSuspended = false

    init(interval: Double) {
        self.interval = interval
    }

    /// Starts calling `tick` every interval (at once first), as the tab shows, or again as it shows once more.
    func start(_ tick: @escaping () async -> Void) {
        self.tick = tick
        isSuspended = false
        restart()
    }

    /// Stops refreshing while the tab is hidden (another tab in front): nothing is asked until `start` again.
    func suspend() {
        isSuspended = true
        loop?.cancel()
        loop = nil
    }

    /// Stops refreshing, as the tab closes.
    func stop() {
        loop?.cancel()
        loop = nil
        tick = nil
    }

    /// Notes a refresh made now, by the timer or by hand.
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
                    lastRefresh = Date()
                }
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    private func holdingReason() -> String? {
        if isPaused { return "Paused." }
        if MySQLServerMenuTracking.shared.isMenuOpen { return "Holding still while a menu is open." }
        if window?.attachedSheet != nil { return "Holding still while a sheet is open." }
        return nil
    }
}

/// Whether a menu is open anywhere in PuggleDB (the menu bar's, a context menu, a pop-up button's): the tools that
/// refresh on a timer hold still meanwhile.
@MainActor
final class MySQLServerMenuTracking {
    static let shared = MySQLServerMenuTracking()

    private(set) var openMenus = 0
    private var observers: [NSObjectProtocol] = []

    var isMenuOpen: Bool { openMenus > 0 }

    private init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { MySQLServerMenuTracking.shared.openMenus += 1 }
        })
        observers.append(center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { MySQLServerMenuTracking.shared.openMenus = max(MySQLServerMenuTracking.shared.openMenus - 1, 0) }
        })
    }
}

/// The status bar's refresh controls for a tool that refreshes on a timer: why it holds, the interval, Pause.
struct MySQLServerPollingControls: View {
    @Bindable var polling: MySQLServerPolling

    var body: some View {
        if let reason = polling.holdReason {
            Label(reason, systemImage: "pause.circle").foregroundStyle(Theme.textTertiary).lineLimit(1)
        }
        Text("Refresh every").foregroundStyle(Theme.textTertiary)
        Picker("Refresh every", selection: $polling.interval) {
            ForEach(MySQLServerPolling.intervals, id: \.self) { seconds in Text("\(Int(seconds)) s").tag(seconds) }
        }
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
        .help(polling.lastRefresh.map { "Last refreshed at \($0.formatted(date: .omitted, time: .standard))" } ?? "How often PuggleDB asks the server")
        BarButton(title: polling.isPaused ? "Resume" : "Pause", symbol: polling.isPaused ? "play.fill" : "pause.fill",
                  help: polling.isPaused ? "Resume refreshing" : "Pause refreshing") { polling.isPaused.toggle() }
    }
}

// MARK: Shared views

/// A tool's whole tab when it can't show anything here: why, with what to do.
struct MySQLServerUnavailableView: View {
    let symbol: String
    let title: String
    let reason: String

    var body: some View {
        EmptyStateView(symbol: symbol, title: title, message: reason)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.canvas)
    }
}

/// What a list shows over itself while it's first read, when reading it failed, or when there's nothing in it.
struct MySQLServerLoadOverlay: View {
    let isLoading: Bool
    let isEmpty: Bool
    var problem: String?
    let emptySymbol: String
    let emptyTitle: String
    let emptyMessage: String

    var body: some View {
        if isLoading && isEmpty {
            ProgressView("Asking the server…").controlSize(.small)
        } else if let problem, isEmpty {
            EmptyStateView(symbol: "exclamationmark.triangle", title: "Couldn’t Read It", message: problem)
        } else if isEmpty && !isLoading {
            EmptyStateView(symbol: emptySymbol, title: emptyTitle, message: emptyMessage)
        }
    }
}

/// A sentence on why something can't run, why the last run stopped, or what to know.
struct MySQLServerProblemBox: View {
    let text: String
    var symbol = "xmark.octagon.fill"
    var color: Color = Theme.danger

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(text).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(color.opacity(0.08)))
    }
}

/// A bar under a tool's header saying why it shows things read-only (a read-only connection, Amazon Aurora's rules, or
/// a privilege the account lacks).
struct MySQLServerReadOnlyBar: View {
    let text: String
    var symbol = "lock.fill"

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(Theme.warning)
            Text(text).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.warning.opacity(0.09))
    }
}

/// A label and its value on one line, for the facts panes.
struct MySQLServerFactRow: View {
    let label: String
    let value: String
    var isCode = false
    var help: String?
    var labelWidth: CGFloat = 180

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).font(.db(12)).foregroundStyle(Theme.textSecondary).frame(width: labelWidth, alignment: .trailing)
            Text(value.isEmpty ? "—" : value)
                .font(isCode ? .code(12) : .db(12))
                .foregroundStyle(value.isEmpty ? Theme.textTertiary : Theme.textPrimary)
                .textSelection(.enabled)
                .lineLimit(4)
                .help(help ?? value)
            Spacer(minLength: 0)
        }
    }
}

/// A titled group of facts or settings.
struct MySQLServerSection<Content: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title).font(.db(13, .semibold))
                if let subtitle { Text(subtitle).font(.db(11)).foregroundStyle(Theme.textTertiary) }
            }
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.divider))
    }
}

/// Text that may be long (a statement, a log message), in a scroll view that can be selected and copied.
struct MySQLServerCodeBox: View {
    let text: String
    var placeholder = "Nothing to show."
    var accessibilityLabel = "Text"

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            Text(text.isEmpty ? placeholder : text)
                .font(.code(11.5))
                .foregroundStyle(text.isEmpty ? Theme.textTertiary : Theme.textPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(8)
        }
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
        .accessibilityLabel(accessibilityLabel)
    }
}

// MARK: Charts

/// One value of one line at one time, for the live charts. Where there's nothing to draw (the server restarted, its
/// counters were cleared), the line stops and the next stretch (`segment`) starts.
struct MySQLServerChartPoint: Identifiable, Hashable {
    let time: Date
    let series: String
    let segment: Int
    let value: Double

    var id: String { "\(series)/\(segment)/\(time.timeIntervalSince1970)" }
}

/// A chart's lines: points added as readings come, a gap where a reading has nothing to draw.
struct MySQLServerChartSeries {
    private(set) var points: [MySQLServerChartPoint] = []
    private var segment = 0
    var limit = 600

    mutating func add(_ values: [(series: String, value: Double)], at time: Date) {
        points += values.map { MySQLServerChartPoint(time: time, series: $0.series, segment: segment, value: $0.value) }
        let lines = max(Set(points.map(\.series)).count, 1)
        if points.count > limit * lines { points.removeFirst(points.count - limit * lines) }
    }

    /// Nothing to draw for this reading: the line breaks here.
    mutating func gap() {
        segment += 1
    }
}

/// A live chart in a card: its title and unit, the latest values, and the lines.
struct MySQLServerChartCard: View {
    let title: String
    let unit: String
    let points: [MySQLServerChartPoint]
    var maximum: Double?
    var format: (Double) -> String = MySQLServerText.number
    var waiting = "Waiting for a second reading…"

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.db(12.5, .semibold))
                Text(unit).font(.db(10.5)).foregroundStyle(Theme.textTertiary).lineLimit(1)
                Spacer()
            }
            Text(latestText.isEmpty ? " " : latestText)
                .font(.db(11, .medium)).foregroundStyle(Theme.textSecondary).monospacedDigit().lineLimit(1).truncationMode(.tail)
            if points.isEmpty {
                Text(waiting).font(.db(11)).foregroundStyle(Theme.textTertiary).frame(maxWidth: .infinity, minHeight: 140)
            } else {
                Chart(points) { point in
                    LineMark(x: .value("Time", point.time), y: .value(unit, point.value), series: .value("Line", "\(point.series) \(point.segment)"))
                        .foregroundStyle(by: .value("Series", point.series))
                        .interpolationMethod(.monotone)
                }
                .chartLegend(Set(points.map(\.series)).count > 1 ? .visible : .hidden)
                .chartLegend(position: .bottom, alignment: .leading)
                .chartYScale(domain: 0...yTop)
                // Room at the end, so the latest time's label isn't cut off.
                .chartXScale(range: .plotDimension(startPadding: 2, endPadding: 26))
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine()
                        AxisValueLabel { if let number = value.as(Double.self) { Text(format(number)) } }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                        AxisGridLine()
                        AxisValueLabel(format: .dateTime.hour(.defaultDigits(amPM: .omitted)).minute().second())
                    }
                }
                .frame(height: 140)
                .accessibilityLabel("\(title) chart")
                .accessibilityValue(latestText)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.divider))
    }

    private var yTop: Double {
        if let maximum { return maximum }
        return max((points.map(\.value).max() ?? 1) * 1.15, 1)
    }

    private var latestText: String {
        guard let time = points.last?.time else { return "" }
        return points.filter { $0.time == time }.map { "\($0.series) \(format($0.value))" }.joined(separator: " · ")
    }
}
