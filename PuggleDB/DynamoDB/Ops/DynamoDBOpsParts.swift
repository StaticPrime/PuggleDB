import AppKit
import Observation
import PuggleDBKit
import SwiftUI

// MARK: Reading

/// What an Ops tab's read is doing: reading, read, or failed with AWS's sentence. A read that finds the connection
/// lost or its credentials expired hands that to the connection (`noteFailure`), which offers to connect again.
@Observable
final class DynamoDBOpsReading {
    private(set) var isReading = false
    private(set) var hasFinished = false
    private(set) var problem: String?

    /// Runs `body` with the connection's client; nil when it isn't connected or the read failed (`problem` says why).
    func read<Value>(on connection: DynamoDBOpenConnection, _ body: (DynamoDBClient) async throws -> Value) async -> Value? {
        guard let session = connection.session else {
            problem = "“\(connection.name)” isn’t connected. Connect it again to read this."
            hasFinished = true
            return nil
        }
        isReading = true
        defer {
            isReading = false
            hasFinished = true
        }
        do {
            let value = try await body(session.client)
            problem = nil
            return value
        } catch is CancellationError {
            return nil
        } catch {
            if connection.noteFailure(error) { return nil }
            problem = DynamoDBOpenConnection.message(error)
            return nil
        }
    }

    /// Says what went wrong without a read: a change's error.
    func fail(_ text: String) {
        problem = text
        hasFinished = true
    }

    func clearProblem() {
        problem = nil
    }
}

/// Calls a read again every few seconds while the tab shows, holding still while a sheet is open over the window or
/// it's paused.
@Observable
final class DynamoDBOpsPolling {
    var interval: Double { didSet { if interval != oldValue { restart() } } }
    var isPaused = false { didSet { if isPaused != oldValue { restart() } } }
    private(set) var lastRefresh: Date?
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var tick: (() async -> Void)?
    /// Whether the first tick waits an interval (the tab read already as it opened).
    @ObservationIgnored private var waitsFirst = false

    init(interval: Double) {
        self.interval = interval
    }

    /// Starts calling `tick` every interval, at once first unless `waitFirst`.
    func start(waitFirst: Bool = false, _ tick: @escaping () async -> Void) {
        self.tick = tick
        waitsFirst = waitFirst
        restart()
    }

    /// Stops while the tab is hidden, or as it closes.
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
        guard let tick, !isPaused else { return }
        let waitFirst = waitsFirst
        loop = Task { [weak self] in
            if waitFirst { try? await Task.sleep(for: .seconds(self?.interval ?? 60)) }
            while !Task.isCancelled {
                guard let self else { return }
                if window?.attachedSheet == nil { await tick() }
                try? await Task.sleep(for: .seconds(interval))
            }
        }
        waitsFirst = true
    }
}

// MARK: Words

/// Sentences and formats the Ops tabs share.
enum DynamoDBOpsText {
    /// "1 replica", "3 replicas".
    static func count(_ number: Int, _ singular: String, _ plural: String? = nil) -> String {
        "\(number.formatted()) " + (number == 1 ? singular : plural ?? singular + "s")
    }

    /// A metric's value in a few characters: "0.25", "12", "1.4K", "2.1M".
    static func number(_ value: Double) -> String {
        let size = abs(value)
        if size >= 1_000_000 { return (value / 1_000_000).formatted(.number.precision(.fractionLength(0...1))) + "M" }
        if size >= 10_000 { return (value / 1000).formatted(.number.precision(.fractionLength(0...1))) + "K" }
        if size >= 100 || size == size.rounded() { return value.formatted(.number.precision(.fractionLength(0))) }
        if size >= 1 { return value.formatted(.number.precision(.fractionLength(0...1))) }
        return value.formatted(.number.precision(.significantDigits(1...2)))
    }

    /// A region by its name and code: "Europe (Ireland) · eu-west-1".
    static func region(_ code: String) -> String {
        let known = AWSRegion.commercial.first { $0.code == code }
        return known.map { "\($0.name) · \(code)" } ?? code
    }

    /// Copies text to the pasteboard.
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// A time with its date when it isn't today.
    static func time(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .standard) : date.formatted(date: .abbreviated, time: .standard)
    }
}

// MARK: Bars

/// The bar a read's problem shows in: AWS's sentence, and Try Again.
struct DynamoDBOpsProblemBar: View {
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

/// A plain sentence under a tab's header: what a tool can't do here, what a change means.
struct DynamoDBOpsInfoBar: View {
    let text: String
    var symbol = "info.circle"
    var color: Color = Theme.textSecondary

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(text).font(.db(11.5)).foregroundStyle(Theme.textSecondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.bar)
    }
}

/// The status bar's refresh controls: how often, and Pause.
struct DynamoDBOpsPollingControls: View {
    @Bindable var polling: DynamoDBOpsPolling
    let intervals: [Double]
    let what: String

    var body: some View {
        Text("Refresh every").foregroundStyle(Theme.textTertiary)
        Picker("Refresh every", selection: $polling.interval) {
            ForEach(intervals, id: \.self) { seconds in Text(seconds >= 60 ? "\(Int(seconds / 60)) min" : "\(Int(seconds)) s").tag(seconds) }
        }
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
        .help(polling.lastRefresh.map { "Last refreshed at \($0.formatted(date: .omitted, time: .standard))" } ?? "How often PuggleDB reads \(what) again")
        BarButton(title: polling.isPaused ? "Resume" : "Pause", symbol: polling.isPaused ? "play.fill" : "pause.fill",
                  help: polling.isPaused ? "Resume refreshing" : "Pause refreshing") { polling.isPaused.toggle() }
    }
}

// MARK: Charts

/// A chart of a table's or index's metric in a card: the shared chart card (`MySQLServerChartCard`), fed the drawing's
/// lines, with the times as the window needs them, the chart's note as its help, and what CloudWatch couldn't read.
struct DynamoDBMetricChartCard: View {
    let drawing: DynamoDBChartDrawing
    let window: DynamoDBMetricWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            MySQLServerChartCard(title: drawing.chart.title, unit: drawing.chart.unitWords, points: points, maximum: maximum, format: DynamoDBOpsText.number,
                                 waiting: drawing.problems.isEmpty ? "No data points in this window." : "CloudWatch couldn’t read it.",
                                 timeFormat: timeFormat)
                .help(drawing.chart.note)
            ForEach(drawing.problems, id: \.self) { problem in
                Label(problem, systemImage: "exclamationmark.triangle").font(.db(11)).foregroundStyle(Theme.warning).lineLimit(2).help(problem)
            }
        }
    }

    private var points: [MySQLServerChartPoint] {
        drawing.lines.flatMap { line in
            line.points.map { MySQLServerChartPoint(time: $0.time, series: line.label, segment: $0.segment, value: $0.value) }
        }
        .sorted { $0.time < $1.time }
    }

    /// A percentage goes to 100; the rest grow from what's drawn.
    private var maximum: Double? {
        drawing.chart.unit == .percent ? 100 : nil
    }

    private var timeFormat: Date.FormatStyle {
        switch window {
        case .hour, .threeHours, .twelveHours: .dateTime.hour(.defaultDigits(amPM: .omitted)).minute()
        case .day, .threeDays, .week: .dateTime.day().month(.abbreviated).hour(.defaultDigits(amPM: .omitted)).minute()
        }
    }
}

// MARK: Tabs

/// The Ops tools a table has, as the Table menu and the explorer name them.
enum DynamoDBOpsTool: String, CaseIterable {
    case metrics, insights, replicas, stream, kinesis

    var title: String {
        switch self {
        case .metrics: "Metrics"
        case .insights: "Contributor Insights"
        case .replicas: "Global Table"
        case .stream: "Stream Records"
        case .kinesis: "Kinesis Data Streams"
        }
    }

    /// The Table menu's item: "Metrics", "Global Table Replicas…".
    var menuTitle: String {
        switch self {
        case .replicas: "Global Table Replicas"
        default: title
        }
    }

    var symbol: String {
        switch self {
        case .metrics: "chart.xyaxis.line"
        case .insights: "flame"
        case .replicas: "globe"
        case .stream: "dot.radiowaves.left.and.right"
        case .kinesis: "arrow.triangle.branch"
        }
    }

    /// The tab's identity for a table (and index), so asking again brings the tab forward.
    func identity(table: String, index: String? = nil) -> String {
        "ops.\(rawValue).\(table)" + (index.map { ".\($0)" } ?? "")
    }
}
