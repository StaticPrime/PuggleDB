import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A table's Metrics tab: charts of its CloudWatch metrics (namespace AWS/DynamoDB) over a window from an hour to a
/// week, for the table or one of its global secondary indexes: capacity consumed against provisioned or the on-demand
/// maximum, throttle events and their causes, latency, throttled requests and system errors by operation, failed
/// conditions, time to live deletions, replication latency to each replica's region, and a Kinesis destination's
/// delay. Which per-operation and per-region charts there are comes from ListMetrics (what had data in the last two
/// weeks). It reads again every minute while it shows.
///
/// DynamoDB local has no CloudWatch: the tab says so and reads nothing.
@Observable
final class DynamoDBMetricsModel: DynamoDBTabModel {
    let connection: DynamoDBOpenConnection
    let table: String
    @ObservationIgnored weak var hostWindow: NSWindow? { didSet { polling.window = hostWindow } }
    let reading = DynamoDBOpsReading()
    let polling = DynamoDBOpsPolling(interval: 60)
    /// The table or index the charts are of: nil for the table.
    var index: String? { didSet { if index != oldValue { listed = nil; refresh() } } }
    var window: DynamoDBMetricWindow = .threeHours { didSet { if window != oldValue { refresh() } } }
    var latencyStat = "Average" { didSet { if latencyStat != oldValue { refresh() } } }
    private(set) var drawings: [DynamoDBChartDrawing] = []
    private(set) var opsTable: DynamoDBOpsTable?
    private(set) var range: (start: Date, end: Date)?
    /// The table's metrics as ListMetrics named them, kept for the next reading of the same table and index.
    @ObservationIgnored private var listed: [DynamoDBMetric]?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(connection: DynamoDBOpenConnection, table: String, index: String? = nil) {
        self.connection = connection
        self.table = table
        self.index = index
    }

    var tabTitle: String { index.map { "\($0) Metrics" } ?? DynamoDBOpsTool.metrics.title }
    var tabSymbol: String { DynamoDBOpsTool.metrics.symbol }
    var tableName: String? { table }

    func makeView(app: AppModel) -> AnyView { AnyView(DynamoDBMetricsView(model: self)) }

    /// Why there are no charts on this connection; nil when there can be.
    var refusal: String? { Self.refusal(connection.profile) }

    /// Why a connection's tables have no charts; nil when they can.
    static func refusal(_ profile: DynamoDBProfile) -> String? {
        profile.deployment == .local ? "DynamoDB local has no CloudWatch, so a table there has no metrics." : nil
    }

    /// The table's global secondary indexes, which have metrics of their own.
    var indexes: [String] { opsTable?.globalIndexNames ?? [] }

    func start() {
        guard refusal == nil else { return }
        polling.start(waitFirst: !drawings.isEmpty) { [weak self] in await self?.read(again: true) }
    }

    func disappeared() {
        polling.stop()
    }

    func close() {
        polling.stop()
        task?.cancel()
    }

    func refresh() {
        listed = nil
        task?.cancel()
        task = Task { await read(again: false) }
    }

    /// One reading: the table's description (for its billing, indexes and replicas), the metrics CloudWatch has for it
    /// when not known yet, and the charts' points.
    func read(again: Bool) async {
        guard refusal == nil else { return }
        let target: DynamoDBMetricTarget = index.map { .index(table: table, index: $0) } ?? .table(table)
        let region = connection.profile.effectiveRegion
        let known = again ? listed : nil
        let (window, stat, table) = (window, latencyStat, table)
        guard let result = await reading.read(on: connection, { client -> (DynamoDBOpsTable, DynamoDBMetrics.Reading) in
            let description = DynamoDBOpsTable(try await client.send(DynamoDBDescribeTableRequest(tableName: table)), connectionRegion: region)
            let reading = try await DynamoDBMetrics.read(target, table: description, window: window, latencyStat: stat, listed: known, client: client)
            return (description, reading)
        }) else { return }
        guard !Task.isCancelled else { return }
        opsTable = result.0
        drawings = result.1.drawings
        listed = result.1.listed
        range = (result.1.start, result.1.end)
        polling.noteRefreshed()
    }

    /// Whether the latency chart is there, for its statistic picker.
    var hasLatency: Bool { drawings.contains { $0.id == "latency" } }

    /// The window's span and point length in words: "1-minute points from 09:00 to 12:00".
    var rangeWords: String {
        guard let range else { return "" }
        let minutes = max(window.period / 60, 1)
        let points = minutes >= 60 ? "\(minutes / 60)-hour points" : "\(minutes)-minute points"
        return "\(points), \(DynamoDBOpsText.time(range.start)) to \(DynamoDBOpsText.time(range.end))"
    }
}

struct DynamoDBMetricsView: View {
    @Bindable var model: DynamoDBMetricsModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: model.connection, item: (symbol: "tablecells", name: model.table), tool: DynamoDBOpsTool.metrics.title) {
                BarButton(symbol: "arrow.clockwise", help: "Read the metrics again") { model.refresh() }
                    .disabled(model.refusal != nil)
            }
            Divider()
            if let refusal = model.refusal {
                EmptyStateView(symbol: DynamoDBOpsTool.metrics.symbol, title: "No Metrics", message: refusal)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                filters
                Divider()
                if let problem = model.reading.problem {
                    DynamoDBOpsProblemBar(text: problem) { model.refresh() }
                    Divider()
                }
                charts
                Divider()
                RelationalStatusBar {
                    if model.reading.isReading { ProgressView().controlSize(.small) }
                    Text(model.drawings.isEmpty ? "" : "\(DynamoDBOpsText.count(model.drawings.count, "chart")) · \(model.rangeWords)")
                        .lineLimit(1)
                    Spacer()
                    DynamoDBOpsPollingControls(polling: model.polling, intervals: [60, 300], what: "the metrics")
                }
            }
        }
        .background(Theme.surface)
        .onAppear { model.start() }
        .onDisappear { model.disappeared() }
    }

    private var filters: some View {
        RelationalToolFilterBar {
            Picker("Of", selection: $model.index) {
                Text("Table \(model.table)").tag(String?.none)
                ForEach(model.indexes, id: \.self) { index in Text("Index \(index)").tag(String?.some(index)) }
            }
            .fixedSize()
            .help("The table, or one of its global secondary indexes (a local one shares its table’s metrics)")
            Picker("Last", selection: $model.window) {
                ForEach(DynamoDBMetricWindow.allCases, id: \.self) { window in Text(window.title).tag(window) }
            }
            .fixedSize()
            .help("How far back the charts go")
            if model.hasLatency {
                Picker("Latency", selection: $model.latencyStat) {
                    ForEach(DynamoDBMetricCatalog.latencyStats, id: \.self) { stat in Text(stat).tag(stat) }
                }
                .fixedSize()
                .help("The statistic the latency chart shows")
            }
            Spacer(minLength: 0)
        }
    }

    private var charts: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 360), spacing: 12)], spacing: 12) {
                ForEach(model.drawings) { drawing in
                    DynamoDBMetricChartCard(drawing: drawing, window: model.window)
                }
            }
            .padding(12)
        }
        .overlay {
            if model.drawings.isEmpty {
                if !model.reading.hasFinished || model.reading.isReading {
                    ProgressView().controlSize(.small)
                } else if model.reading.problem == nil {
                    EmptyStateView(symbol: DynamoDBOpsTool.metrics.symbol, title: "No Metrics", message: "CloudWatch has no metrics for it yet.")
                }
            }
        }
    }
}
