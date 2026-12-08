import Foundation

/// How far back a table's charts go, and the length of each data point: one minute for the last few hours, five
/// minutes for a day, an hour for a week. CloudWatch keeps one-minute points for 15 days, so every window can be read.
public enum DynamoDBMetricWindow: String, CaseIterable, Hashable, Sendable {
    case hour, threeHours, twelveHours, day, threeDays, week

    public var title: String {
        switch self {
        case .hour: "1 hour"
        case .threeHours: "3 hours"
        case .twelveHours: "12 hours"
        case .day: "1 day"
        case .threeDays: "3 days"
        case .week: "1 week"
        }
    }

    /// The window's length in seconds.
    public var duration: TimeInterval {
        switch self {
        case .hour: 3600
        case .threeHours: 3 * 3600
        case .twelveHours: 12 * 3600
        case .day: 86400
        case .threeDays: 3 * 86400
        case .week: 7 * 86400
        }
    }

    /// Each data point's length in seconds: a multiple of 60, as DynamoDB's metrics need.
    public var period: Int {
        switch self {
        case .hour, .threeHours: 60
        case .twelveHours, .day: 300
        case .threeDays: 900
        case .week: 3600
        }
    }

    /// The window ending at `end`, its start and end on whole periods (CloudWatch rounds the start down, and answers
    /// fastest for times on whole periods).
    public func range(endingAt end: Date) -> (start: Date, end: Date) {
        let step = Double(period)
        let last = (end.timeIntervalSince1970 / step).rounded(.up) * step
        return (Date(timeIntervalSince1970: last - duration), Date(timeIntervalSince1970: last))
    }
}

/// What a value of a chart is.
public enum DynamoDBMetricUnit: String, Hashable, Sendable {
    /// Capacity units, items or requests per second (a `Sum` over each period, divided by its seconds).
    case perSecond
    /// How many in each period (a `Sum`).
    case count
    /// Milliseconds (an `Average`, a `Maximum` or a percentile).
    case milliseconds
    /// A percentage.
    case percent
    /// Capacity units, as configured (an `Average`).
    case units
}

/// One line of a chart: a metric, its statistic, and how its points are drawn.
public struct DynamoDBMetricSeries: Hashable, Sendable {
    /// The line's name in the legend: "Consumed", "Provisioned", "GetItem".
    public var label: String
    public var metric: DynamoDBMetric
    public var stat: String
    /// Each point divided by the period's seconds: a `Sum` drawn per second.
    public var perSecond: Bool
    /// A period without a point is drawn as zero: CloudWatch publishes counts of throttles and errors only when one
    /// happened. A line without it breaks where there's no point.
    public var fillsGaps: Bool
    /// The shortest period it's read with: 300 for DynamoDB's five-minute metrics (provisioned capacity, replication).
    public var minimumPeriod: Int

    public init(label: String, metric: DynamoDBMetric, stat: String, perSecond: Bool = false, fillsGaps: Bool = false, minimumPeriod: Int = 60) {
        self.label = label
        self.metric = metric
        self.stat = stat
        self.perSecond = perSecond
        self.fillsGaps = fillsGaps
        self.minimumPeriod = minimumPeriod
    }

    /// The period it's read with in a window.
    public func period(in window: DynamoDBMetricWindow) -> Int {
        max(window.period, minimumPeriod)
    }
}

/// A chart of a table or index: its title, what its values are, its lines, and a sentence about it.
public struct DynamoDBMetricChart: Identifiable, Hashable, Sendable {
    /// Stable for the chart's place: "read", "throttles", "latency".
    public var id: String
    public var title: String
    public var unit: DynamoDBMetricUnit
    public var series: [DynamoDBMetricSeries]
    /// What it shows, for its tooltip.
    public var note: String

    public init(id: String, title: String, unit: DynamoDBMetricUnit, series: [DynamoDBMetricSeries], note: String = "") {
        self.id = id
        self.title = title
        self.unit = unit
        self.series = series
        self.note = note
    }

    /// The unit's words, under the title: "units per second", "milliseconds".
    public var unitWords: String {
        switch unit {
        case .perSecond: series.first?.metric.name.hasPrefix("Consumed") == true ? "units per second" : "per second"
        case .count: "per period"
        case .milliseconds: "milliseconds"
        case .percent: "percent"
        case .units: "units"
        }
    }
}

/// What the charts are of: a table, or one of its global secondary indexes (a local one shares its table's capacity).
public enum DynamoDBMetricTarget: Hashable, Sendable {
    case table(String)
    case index(table: String, index: String)

    public var table: String {
        switch self {
        case .table(let table), .index(let table, _): table
        }
    }

    public var index: String? {
        if case .index(_, let index) = self { index } else { nil }
    }

    /// The dimensions every metric of it has.
    public var dimensions: [DynamoDBMetricDimension] {
        switch self {
        case .table(let table): [DynamoDBMetricDimension("TableName", table)]
        case .index(let table, let index): [DynamoDBMetricDimension("TableName", table), DynamoDBMetricDimension("GlobalSecondaryIndexName", index)]
        }
    }
}

/// The charts PuggleDB draws for a table or a global secondary index, from DynamoDB's metrics in CloudWatch
/// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/metrics-dimensions.html):
/// - read and write capacity consumed (per second) against what's provisioned, or the on-demand maximum;
/// - throttle events, and their causes when CloudWatch has them;
/// - for a table: throttled requests, latency and system errors by operation, failed conditions and transaction
///   conflicts, items deleted by time to live, replication latency to each replica's region, and a Kinesis Data Streams
///   destination's delay and failures;
/// - for an index being built: how far it is.
/// Metrics that depend on what happened (an operation's, a receiving region's) come from ListMetrics (`listed`), which
/// names those that had data in the last two weeks.
public enum DynamoDBMetricCatalog {
    /// The statistics the latency chart can show.
    public static let latencyStats = ["Average", "p50", "p90", "p99", "Maximum"]

    /// The order operations are listed in.
    static let operationOrder = ["GetItem", "BatchGetItem", "Query", "Scan", "PutItem", "UpdateItem", "DeleteItem", "BatchWriteItem", "TransactGetItems",
                                 "TransactWriteItems", "ExecuteStatement", "BatchExecuteStatement", "ExecuteTransaction", "GetRecords"]

    /// The charts of a table or index. `table` is its description (its billing, indexes and replicas), when known;
    /// `listed` the metrics ListMetrics gave for the table; `latencyStat` one of `latencyStats`.
    public static func charts(for target: DynamoDBMetricTarget, table: DynamoDBOpsTable?, listed: [DynamoDBMetric],
                              latencyStat: String = "Average") -> [DynamoDBMetricChart] {
        let dimensions = target.dimensions
        func metric(_ name: String, _ more: [DynamoDBMetricDimension] = []) -> DynamoDBMetric { DynamoDBMetric(name, dimensions + more) }
        func listedMetrics(_ name: String, with extra: String) -> [DynamoDBMetric] {
            listed.filter { $0.name == name && $0.dimension("TableName") == target.table && $0.dimensionNames == ["TableName", extra] }
        }
        func isListed(_ name: String) -> Bool {
            listed.contains { $0.name == name && $0.dimensions.count == dimensions.count && Set($0.dimensions) == Set(dimensions) }
        }
        let provisioned = target.index.flatMap { table?.indexIsProvisioned($0) } ?? table?.isProvisioned ?? false
        var charts: [DynamoDBMetricChart] = []

        // Capacity.
        for (id, side, word) in [("read", "Read", "read"), ("write", "Write", "write")] {
            var series = [DynamoDBMetricSeries(label: "Consumed", metric: metric("Consumed\(side)CapacityUnits"), stat: "Sum", perSecond: true, fillsGaps: true)]
            if side == "Write", target.index == nil {
                let sources = listed.filter { $0.name == "ConsumedWriteCapacityUnits" && $0.dimension("TableName") == target.table
                    && $0.dimensionNames == ["TableName", "Source"] }
                for source in sources.sorted(by: { ($0.dimension("Source") ?? "") < ($1.dimension("Source") ?? "") }) {
                    let value = source.dimension("Source") ?? ""
                    series.append(DynamoDBMetricSeries(label: value == "GlobalTable" ? "Replicated" : value == "Customer" ? "Your writes" : value,
                                                       metric: source, stat: "Sum", perSecond: true, fillsGaps: true))
                }
            }
            if provisioned || isListed("Provisioned\(side)CapacityUnits") {
                series.append(DynamoDBMetricSeries(label: "Provisioned", metric: metric("Provisioned\(side)CapacityUnits"), stat: "Average", minimumPeriod: 300))
            }
            if isListed("OnDemandMax\(side)RequestUnits") {
                series.append(DynamoDBMetricSeries(label: "On-demand maximum", metric: metric("OnDemandMax\(side)RequestUnits"), stat: "Average",
                                                   minimumPeriod: 300))
            }
            charts.append(DynamoDBMetricChart(id: id, title: "\(side) Capacity", unit: .perSecond, series: series,
                                              note: "The \(word) capacity units consumed each second, against the capacity provisioned or the on-demand maximum."))
        }

        // Throttling.
        charts.append(DynamoDBMetricChart(id: "throttles", title: "Throttle Events", unit: .count, series: [
            DynamoDBMetricSeries(label: "Reads", metric: metric("ReadThrottleEvents"), stat: "Sum", fillsGaps: true),
            DynamoDBMetricSeries(label: "Writes", metric: metric("WriteThrottleEvents"), stat: "Sum", fillsGaps: true),
        ], note: "Requests DynamoDB throttled: a batch of ten reads throttled counts ten, and a write to a table with three global indexes four."))
        let causes: [(String, String)] = [
            ("ProvisionedThroughput", "provisioned capacity"), ("KeyRangeThroughput", "a partition’s limit"),
            ("MaxOnDemandThroughput", "the on-demand maximum"), ("AccountLimit", "the account’s table quota"),
        ]
        var causeSeries: [DynamoDBMetricSeries] = []
        for (cause, words) in causes {
            for side in ["Read", "Write"] where isListed("\(side)\(cause)ThrottleEvents") {
                causeSeries.append(DynamoDBMetricSeries(label: "\(side)s: \(words)", metric: metric("\(side)\(cause)ThrottleEvents"), stat: "Sum", fillsGaps: true))
            }
        }
        if !causeSeries.isEmpty {
            charts.append(DynamoDBMetricChart(id: "causes", title: "Throttle Causes", unit: .count, series: causeSeries,
                                              note: "Which limit each throttled read or write ran into."))
        }

        if let index = target.index {
            if isListed("OnlineIndexPercentageProgress") || table?.indexIsBuilding(index) == true {
                charts.append(DynamoDBMetricChart(id: "build", title: "Index Build", unit: .percent, series: [
                    DynamoDBMetricSeries(label: "Progress", metric: metric("OnlineIndexPercentageProgress"), stat: "Maximum", minimumPeriod: 300),
                ], note: "How much of the table a new global secondary index has filled in."))
            }
            return charts
        }

        // By operation.
        func byOperation(_ name: String) -> [DynamoDBMetric] {
            listedMetrics(name, with: "Operation").sorted { first, second in
                let a = operationOrder.firstIndex(of: first.dimension("Operation") ?? "") ?? operationOrder.count
                let b = operationOrder.firstIndex(of: second.dimension("Operation") ?? "") ?? operationOrder.count
                return a == b ? (first.dimension("Operation") ?? "") < (second.dimension("Operation") ?? "") : a < b
            }
        }
        let latency = byOperation("SuccessfulRequestLatency")
        if !latency.isEmpty {
            let stat = latencyStats.contains(latencyStat) ? latencyStat : "Average"
            charts.append(DynamoDBMetricChart(id: "latency", title: "Latency", unit: .milliseconds, series: latency.map {
                DynamoDBMetricSeries(label: $0.dimension("Operation") ?? "", metric: $0, stat: stat)
            }, note: "How long DynamoDB took to answer successful requests (\(stat)), not counting the network."))
        }
        let throttled = byOperation("ThrottledRequests")
        if !throttled.isEmpty {
            charts.append(DynamoDBMetricChart(id: "throttledRequests", title: "Throttled Requests", unit: .count, series: throttled.map {
                DynamoDBMetricSeries(label: $0.dimension("Operation") ?? "", metric: $0, stat: "Sum", fillsGaps: true)
            }, note: "Requests with at least one throttled read or write; a batch counts only when all of it was throttled."))
        }
        let errors = byOperation("SystemErrors")
        if !errors.isEmpty {
            charts.append(DynamoDBMetricChart(id: "systemErrors", title: "System Errors", unit: .count, series: errors.map {
                DynamoDBMetricSeries(label: $0.dimension("Operation") ?? "", metric: $0, stat: "Sum", fillsGaps: true)
            }, note: "Requests that failed on AWS’s side (HTTP 500)."))
        }
        let returned = byOperation("ReturnedItemCount").filter { ["Query", "Scan", "ExecuteStatement"].contains($0.dimension("Operation") ?? "") }
        if !returned.isEmpty {
            charts.append(DynamoDBMetricChart(id: "returned", title: "Items Returned", unit: .count, series: returned.map {
                DynamoDBMetricSeries(label: $0.dimension("Operation") ?? "", metric: $0, stat: "Sum", fillsGaps: true)
            }, note: "Items Query, Scan and PartiQL SELECT gave back (not the items they read)."))
        }

        // Conditions, conflicts and time to live.
        var outcomes = [DynamoDBMetricSeries(label: "Failed conditions", metric: metric("ConditionalCheckFailedRequests"), stat: "Sum", fillsGaps: true)]
        if isListed("TransactionConflict") {
            outcomes.append(DynamoDBMetricSeries(label: "Transaction conflicts", metric: metric("TransactionConflict"), stat: "Sum", fillsGaps: true))
        }
        charts.append(DynamoDBMetricChart(id: "conditions", title: "Conditions and Conflicts", unit: .count, series: outcomes,
                                          note: "Writes whose condition wasn’t met, and items a transaction conflict refused."))
        if isListed("TimeToLiveDeletedItemCount") {
            charts.append(DynamoDBMetricChart(id: "ttl", title: "Time to Live Deletions", unit: .count, series: [
                DynamoDBMetricSeries(label: "Items deleted", metric: metric("TimeToLiveDeletedItemCount"), stat: "Sum", fillsGaps: true),
            ], note: "Items DynamoDB deleted because their time to live had passed."))
        }

        // Replicas.
        var regions = Set(listedMetrics("ReplicationLatency", with: "ReceivingRegion").compactMap { $0.dimension("ReceivingRegion") })
        for replica in table?.globalTable.replicas ?? [] where replica.regionName != table?.region {
            regions.insert(replica.regionName)
        }
        let legacyRegions = listedMetrics("PendingReplicationCount", with: "ReceivingRegion").compactMap { $0.dimension("ReceivingRegion") }
        if !regions.isEmpty, table?.globalTable.consistency != .strong {
            charts.append(DynamoDBMetricChart(id: "replication", title: "Replication Latency", unit: .milliseconds, series: regions.sorted().map {
                DynamoDBMetricSeries(label: $0, metric: metric("ReplicationLatency", [DynamoDBMetricDimension("ReceivingRegion", $0)]), stat: "Average",
                                     minimumPeriod: 60)
            }, note: "How long a write here took to reach each other replica’s region."))
        }
        if !legacyRegions.isEmpty {
            charts.append(DynamoDBMetricChart(id: "pending", title: "Pending Replication", unit: .count, series: legacyRegions.sorted().map {
                DynamoDBMetricSeries(label: $0, metric: metric("PendingReplicationCount", [DynamoDBMetricDimension("ReceivingRegion", $0)]), stat: "Sum",
                                     fillsGaps: true)
            }, note: "Writes waiting to reach each other region (global tables version 2017.11.29 only)."))
        }

        // A Kinesis Data Streams destination.
        let age = listedMetrics("AgeOfOldestUnreplicatedRecord", with: "DelegatedOperation")
        let failed = listedMetrics("FailedToReplicateRecordCount", with: "DelegatedOperation")
        let throttledPuts = listedMetrics("ThrottledPutRecordCount", with: "DelegatedOperation")
        if !age.isEmpty {
            charts.append(DynamoDBMetricChart(id: "kinesisAge", title: "Kinesis Delay", unit: .milliseconds, series: age.map {
                DynamoDBMetricSeries(label: "Oldest change not sent", metric: $0, stat: "Maximum")
            }, note: "How old the oldest change not yet in the Kinesis data stream is. After 168 hours DynamoDB turns the destination off."))
        }
        if !failed.isEmpty || !throttledPuts.isEmpty {
            charts.append(DynamoDBMetricChart(id: "kinesisFailures", title: "Kinesis Failures", unit: .count, series: failed.map {
                DynamoDBMetricSeries(label: "Records too large to send", metric: $0, stat: "Sum", fillsGaps: true)
            } + throttledPuts.map {
                DynamoDBMetricSeries(label: "Puts throttled", metric: $0, stat: "Sum", fillsGaps: true)
            }, note: "Records larger than the data stream takes, which are skipped, and puts the data stream throttled, which DynamoDB tries again."))
        }
        return charts
    }

    /// The query ID of a chart's line: "m_<chart>_<line>".
    static func queryID(chart: DynamoDBMetricChart, line: Int) -> String {
        let safe = chart.id.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : "_" }.joined()
        return "m_\(safe.lowercased())_\(line)"
    }

    /// The GetMetricData queries for charts in a window.
    public static func queries(for charts: [DynamoDBMetricChart], window: DynamoDBMetricWindow) -> [DynamoDBMetricQuery] {
        charts.flatMap { chart in
            chart.series.enumerated().map { line, series in
                DynamoDBMetricQuery(id: queryID(chart: chart, line: line), metric: series.metric, period: series.period(in: window), stat: series.stat,
                                    label: series.label)
            }
        }
    }

    /// The charts' lines drawn from GetMetricData's results, per second, with gaps filled where counts weren't
    /// published and broken where a value is missing.
    public static func drawings(of charts: [DynamoDBMetricChart], results: [String: DynamoDBMetricResult], window: DynamoDBMetricWindow,
                                start: Date, end: Date) -> [DynamoDBChartDrawing] {
        charts.map { chart in
            var lines: [DynamoDBChartLine] = []
            var problems: [String] = []
            for (index, series) in chart.series.enumerated() {
                let result = results[queryID(chart: chart, line: index)]
                if let problem = result?.problem { problems.append("\(series.label): \(problem)") }
                lines.append(line(series, points: result?.points ?? [], period: series.period(in: window), start: start, end: end))
            }
            return DynamoDBChartDrawing(chart: chart, lines: lines, problems: problems)
        }
    }

    /// One line's points: per second when it says so; a missing count drawn as zero; a new segment after a missing
    /// value.
    static func line(_ series: DynamoDBMetricSeries, points: [DynamoDBMetricPoint], period: Int, start: Date, end: Date) -> DynamoDBChartLine {
        let step = Double(period)
        let divisor = series.perSecond ? step : 1
        var drawn: [DynamoDBChartPoint] = []
        if series.fillsGaps {
            var byTime: [Int64: Double] = [:]
            for point in points { byTime[Int64(point.time.timeIntervalSince1970), default: 0] += point.value }
            let first = (start.timeIntervalSince1970 / step).rounded(.down) * step
            var time = first
            while time < end.timeIntervalSince1970 {
                drawn.append(DynamoDBChartPoint(time: Date(timeIntervalSince1970: time), value: (byTime[Int64(time)] ?? 0) / divisor, segment: 0))
                time += step
            }
            // Points CloudWatch gave at other times (another period's alignment) are kept as they are.
            let expected = Set(drawn.map { Int64($0.time.timeIntervalSince1970) })
            for point in points where !expected.contains(Int64(point.time.timeIntervalSince1970)) {
                drawn.append(DynamoDBChartPoint(time: point.time, value: point.value / divisor, segment: 0))
            }
            drawn.sort { $0.time < $1.time }
        } else {
            var segment = 0
            var previous: Date?
            for point in points {
                if let previous, point.time.timeIntervalSince(previous) > step * 1.5 { segment += 1 }
                drawn.append(DynamoDBChartPoint(time: point.time, value: point.value / divisor, segment: segment))
                previous = point.time
            }
        }
        return DynamoDBChartLine(label: series.label, points: drawn)
    }
}

/// One point of a drawn line; points of one `segment` are joined, and a new segment starts after a gap.
public struct DynamoDBChartPoint: Hashable, Sendable {
    public var time: Date
    public var value: Double
    public var segment: Int

    public init(time: Date, value: Double, segment: Int) {
        self.time = time
        self.value = value
        self.segment = segment
    }
}

/// A drawn line of a chart.
public struct DynamoDBChartLine: Hashable, Sendable {
    public var label: String
    public var points: [DynamoDBChartPoint]

    public init(label: String, points: [DynamoDBChartPoint]) {
        self.label = label
        self.points = points
    }

    /// The newest value.
    public var latest: Double? { points.last?.value }
}

/// A chart with its lines drawn, and what went wrong reading any of them.
public struct DynamoDBChartDrawing: Identifiable, Hashable, Sendable {
    public var chart: DynamoDBMetricChart
    public var lines: [DynamoDBChartLine]
    public var problems: [String]

    public init(chart: DynamoDBMetricChart, lines: [DynamoDBChartLine], problems: [String] = []) {
        self.chart = chart
        self.lines = lines
        self.problems = problems
    }

    public var id: String { chart.id }

    /// Whether any line has a point.
    public var hasData: Bool { lines.contains { !$0.points.isEmpty } }

    /// The largest value drawn.
    public var maximum: Double { lines.flatMap(\.points).map(\.value).max() ?? 0 }
}

/// Reading a table's or index's charts: the metrics CloudWatch has for the table (ListMetrics), the charts they make,
/// and their data points in a window (GetMetricData).
public enum DynamoDBMetrics {
    /// What a reading gives: the charts drawn, and the metrics listed (kept for the next reading of the same table).
    public struct Reading: Sendable {
        public var drawings: [DynamoDBChartDrawing]
        public var listed: [DynamoDBMetric]
        public var start: Date
        public var end: Date
    }

    /// Reads the charts of `target` over `window`, ending now. `listed` is a table's earlier ListMetrics, to reuse; nil
    /// lists them again. `client` is the region's (a replica's own, for its metrics).
    public static func read(_ target: DynamoDBMetricTarget, table: DynamoDBOpsTable?, window: DynamoDBMetricWindow, latencyStat: String = "Average",
                            listed: [DynamoDBMetric]? = nil, now: Date = Date(), client: DynamoDBClient) async throws -> Reading {
        let metrics: [DynamoDBMetric]
        if let listed {
            metrics = listed
        } else {
            metrics = try await DynamoDBCloudWatch.listMetrics(dimensions: [DynamoDBMetricDimensionFilter("TableName", target.table)], client: client)
        }
        let charts = DynamoDBMetricCatalog.charts(for: target, table: table, listed: metrics, latencyStat: latencyStat)
        let range = window.range(endingAt: now)
        let results = try await DynamoDBCloudWatch.metricData(DynamoDBMetricCatalog.queries(for: charts, window: window), from: range.start,
                                                              to: range.end, client: client)
        let drawings = DynamoDBMetricCatalog.drawings(of: charts, results: results, window: window, start: range.start, end: range.end)
        return Reading(drawings: drawings, listed: metrics, start: range.start, end: range.end)
    }
}
