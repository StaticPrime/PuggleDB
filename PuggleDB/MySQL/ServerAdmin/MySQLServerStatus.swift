import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Server Status tab of a MySQL connection (⌥⌘S): live charts of what the server does each second (threads,
/// queries, statements, InnoDB rows, network, the buffer pool's hit rate, transactions, temporary tables, connections,
/// row lock waits), from `SHOW GLOBAL STATUS` readings on a visible interval. A reading with nothing to compare (the
/// server restarted, or its counters were cleared) breaks the lines rather than drawing a spike. On Amazon Aurora,
/// Aurora's own counters show under the charts, and its commits join the Transactions chart.
@Observable
final class MySQLServerStatusModel: MySQLServerTool {
    static let identity = MySQLToolKind.serverStatus.identity()

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow? { didSet { polling.window = hostWindow } }
    let polling = MySQLServerPolling(interval: 2)
    private(set) var latestSample: MySQLStatusSample?
    private(set) var latestRates: MySQLStatusRates?
    private(set) var problem: String?
    private(set) var isRefreshing = false
    /// How many readings were taken, for the self-tests.
    private(set) var readings = 0
    private(set) var threadsChart = MySQLServerChartSeries()
    private(set) var queriesChart = MySQLServerChartSeries()
    private(set) var statementsChart = MySQLServerChartSeries()
    private(set) var rowsChart = MySQLServerChartSeries()
    private(set) var networkChart = MySQLServerChartSeries()
    private(set) var hitRateChart = MySQLServerChartSeries()
    private(set) var transactionsChart = MySQLServerChartSeries()
    private(set) var temporaryChart = MySQLServerChartSeries()
    private(set) var connectionsChart = MySQLServerChartSeries()
    private(set) var lockWaitsChart = MySQLServerChartSeries()
    @ObservationIgnored private var previousSample: MySQLStatusSample?

    init(connection: RelationalOpenConnection) {
        self.connection = connection
    }

    var tabTitle: String { MySQLToolKind.serverStatus.title }
    var tabSymbol: String { MySQLToolKind.serverStatus.symbol }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(MySQLServerStatusView(model: self)) }

    /// Starts reading on the interval, as the tab shows.
    func start() {
        polling.start { [weak self] in await self?.tick() }
    }

    /// The tab is hidden (another tab in front): the server isn't asked again until it shows.
    func disappeared() {
        polling.suspend()
    }

    func close() {
        polling.stop()
    }

    /// Refresh (⌘R): a reading now, paused or not.
    func refresh() {
        Task { await tick() }
    }

    /// One reading: the server's counters, added to the charts.
    func tick() async {
        guard let session else {
            problem = mySQLServerNotConnected
            return
        }
        while isRefreshing { try? await Task.sleep(for: .milliseconds(20)) }
        isRefreshing = true
        defer {
            isRefreshing = false
            polling.noteRefreshed()
        }
        do {
            let sample = try await MySQLServerActivity.sample(session: session)
            problem = nil
            record(sample)
        } catch {
            if error is CancellationError { return }
            if connection.noteFailure(error) { return }
            problem = MySQLServerText.message(error)
        }
    }

    /// Adds a reading to the charts: the rates since the reading before, or a gap when there's nothing to compare. The
    /// threads chart draws the reading's own gauges either way.
    func record(_ sample: MySQLStatusSample) {
        readings += 1
        threadsChart.add([("connected", Double(sample.threadsConnected ?? 0)), ("running", Double(sample.threadsRunning ?? 0))], at: sample.time)
        if let previousSample {
            if let rates = MySQLServerActivity.rates(from: previousSample, to: sample) {
                latestRates = rates
                let time = sample.time
                queriesChart.add([("queries", rates.queriesPerSecond), ("slow", rates.slowQueriesPerSecond)], at: time)
                statementsChart.add([("SELECT", rates.selectsPerSecond), ("INSERT", rates.insertsPerSecond), ("UPDATE", rates.updatesPerSecond),
                                     ("DELETE", rates.deletesPerSecond)], at: time)
                rowsChart.add([("read", rates.rowsReadPerSecond), ("inserted", rates.rowsInsertedPerSecond), ("updated", rates.rowsUpdatedPerSecond),
                               ("deleted", rates.rowsDeletedPerSecond)], at: time)
                networkChart.add([("received", rates.bytesReceivedPerSecond), ("sent", rates.bytesSentPerSecond)], at: time)
                if let hitRate = rates.bufferPoolHitRate { hitRateChart.add([("hit rate", hitRate)], at: time) } else { hitRateChart.gap() }
                var transactions = [("commits", rates.commitsPerSecond), ("rollbacks", rates.rollbacksPerSecond)]
                if let aurora = rates.auroraCommitsPerSecond { transactions.append(("Aurora commits", aurora)) }
                transactionsChart.add(transactions, at: time)
                temporaryChart.add([("in memory", max(rates.temporaryTablesPerSecond - rates.temporaryDiskTablesPerSecond, 0)),
                                    ("on disk", rates.temporaryDiskTablesPerSecond)], at: time)
                connectionsChart.add([("new", rates.connectionsPerSecond), ("refused", rates.abortedConnectsPerSecond),
                                      ("dropped", rates.abortedClientsPerSecond)], at: time)
                lockWaitsChart.add([("waits", rates.rowLockWaitsPerSecond)], at: time)
            } else {
                latestRates = nil
                for keyPath in [\MySQLServerStatusModel.queriesChart, \.statementsChart, \.rowsChart, \.networkChart, \.hitRateChart, \.transactionsChart,
                                \.temporaryChart, \.connectionsChart, \.lockWaitsChart] {
                    self[keyPath: keyPath].gap()
                }
            }
        }
        previousSample = sample
        latestSample = sample
    }

    /// When the server started, from its uptime.
    var serverStart: Date? {
        guard let sample = latestSample, let uptime = sample.uptime else { return nil }
        return sample.time.addingTimeInterval(-Double(uptime))
    }

    /// The share of `max_connections` in use.
    var connectionsUsed: Double? { latestRates?.connectionsUsedPercent }
}

// MARK: The view

/// The Server Status tab: the charts, then (on Amazon Aurora) Aurora's own counters, with the refresh interval and
/// Pause in the status bar.
struct MySQLServerStatusView: View {
    @Bindable var model: MySQLServerStatusModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: MySQLServerConnectionDisplay(model.connection), tool: "Server Status") {
                BarButton(symbol: "arrow.clockwise", help: "Read the counters now") { model.refresh() }
            }
            Divider()
            if let problem = model.problem {
                NoticeBar(text: problem)
                Divider()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 340), spacing: 12)], spacing: 12) {
                        MySQLServerChartCard(title: "Threads", unit: "connected and running", points: model.threadsChart.points)
                        MySQLServerChartCard(title: "Queries", unit: "per second", points: model.queriesChart.points)
                        MySQLServerChartCard(title: "Statements", unit: "per second", points: model.statementsChart.points)
                        MySQLServerChartCard(title: "InnoDB Rows", unit: "per second", points: model.rowsChart.points)
                        MySQLServerChartCard(title: "Network", unit: "bytes per second", points: model.networkChart.points,
                                             format: MySQLServerText.byteRate)
                        MySQLServerChartCard(title: "Buffer Pool Hit Rate", unit: "percent of reads from memory", points: model.hitRateChart.points,
                                             maximum: 100, format: MySQLServerText.percent)
                        MySQLServerChartCard(title: "Transactions", unit: "per second", points: model.transactionsChart.points)
                        MySQLServerChartCard(title: "Temporary Tables", unit: "made per second", points: model.temporaryChart.points)
                        MySQLServerChartCard(title: "Connections", unit: "per second", points: model.connectionsChart.points)
                        MySQLServerChartCard(title: "Row Lock Waits", unit: "per second", points: model.lockWaitsChart.points)
                    }
                    if model.isAurora, let sample = model.latestSample, !sample.auroraValues.isEmpty {
                        MySQLServerAuroraCounters(values: sample.auroraValues)
                    }
                }
                .padding(12)
            }
            .background(Theme.canvas)
            .overlay {
                if model.latestSample == nil && model.problem == nil {
                    ProgressView("Asking the server…").controlSize(.small)
                }
            }
            Divider()
            RelationalStatusBar {
                if model.isRefreshing { ProgressView().controlSize(.small) }
                MySQLServerStatusSummary(model: model)
                Spacer()
                MySQLServerPollingControls(polling: model.polling)
            }
        }
        .background(Theme.surface)
        .onAppear { model.start() }
        .onDisappear { model.disappeared() }
    }
}

/// The status bar's summary: how long the server has been up, its threads against `max_connections`, the buffer pool.
private struct MySQLServerStatusSummary: View {
    let model: MySQLServerStatusModel

    var body: some View {
        HStack(spacing: 12) {
            if let start = model.serverStart {
                Label("Up \(MySQLServerText.elapsed(since: start))", systemImage: "clock")
                    .help("Started \(MySQLServerText.full(start))")
            }
            if let sample = model.latestSample, let connected = sample.threadsConnected {
                let limit = sample.maxConnections.map { " of \($0.formatted())" } ?? ""
                let used = model.connectionsUsed.map { " (\(MySQLServerText.percent($0)))" } ?? ""
                Label("\(connected.formatted())\(limit) connected\(used), \((sample.threadsRunning ?? 0).formatted()) running", systemImage: "person.2")
                    .lineLimit(1)
            }
            if let bytes = model.latestSample?.bufferPoolBytes {
                Label("Buffer pool \(MySQLServerText.bytes(bytes))", systemImage: "memorychip").lineLimit(1)
            }
        }
    }
}

/// Amazon Aurora's own status counters (`Aurora…`, `aurora…`), as the latest reading has them.
private struct MySQLServerAuroraCounters: View {
    let values: [(name: String, value: String)]

    var body: some View {
        MySQLServerSection(title: "Amazon Aurora’s Counters", subtitle: "as the latest reading has them") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 16, alignment: .leading)], alignment: .leading, spacing: 4) {
                ForEach(values, id: \.name) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(item.name).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text(item.value).font(.code(11.5)).foregroundStyle(Theme.textPrimary).monospacedDigit().lineLimit(1).textSelection(.enabled)
                    }
                    .help("\(item.name) = \(item.value)")
                }
            }
        }
    }
}
