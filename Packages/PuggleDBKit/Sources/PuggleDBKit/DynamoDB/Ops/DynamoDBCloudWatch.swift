import Foundation

/// One of a CloudWatch metric's dimensions: `TableName` = `orders`.
public struct DynamoDBMetricDimension: Hashable, Sendable {
    public var name: String
    public var value: String

    public init(_ name: String, _ value: String) {
        self.name = name
        self.value = value
    }
}

/// A CloudWatch metric: its namespace, name and dimensions. A metric is the whole set: `ConsumedReadCapacityUnits` with
/// `TableName` alone is the table's, and with `GlobalSecondaryIndexName` too an index's.
public struct DynamoDBMetric: Hashable, Sendable {
    public var namespace: String
    public var name: String
    public var dimensions: [DynamoDBMetricDimension]

    public init(_ name: String, _ dimensions: [DynamoDBMetricDimension], namespace: String = DynamoDBCloudWatch.namespace) {
        self.namespace = namespace
        self.name = name
        self.dimensions = dimensions
    }

    /// A dimension's value; nil when the metric hasn't that dimension.
    public func dimension(_ name: String) -> String? {
        dimensions.first { $0.name == name }?.value
    }

    /// The dimensions' names, sorted: what tells a table's metric from an index's.
    public var dimensionNames: Set<String> { Set(dimensions.map(\.name)) }

    var json: RelationalJSONValue {
        .members([
            ("Namespace", .string(namespace)), ("MetricName", .string(name)),
            ("Dimensions", .array(dimensions.map { .members([("Name", .string($0.name)), ("Value", .string($0.value))]) })),
        ])
    }

    init?(_ json: RelationalJSONValue) {
        guard let name = json.wireMember("MetricName")?.wireString else { return nil }
        let dimensions = json.wireObjects("Dimensions").map { DynamoDBMetricDimension($0.wireText("Name"), $0.wireText("Value")) }
        self.init(name, dimensions, namespace: json.wireMember("Namespace")?.wireString ?? DynamoDBCloudWatch.namespace)
    }
}

/// One query of a GetMetricData request: a metric, the length of each data point (`period`, in seconds) and the
/// statistic of each (`Sum`, `Average`, `Maximum`, `p99`).
public struct DynamoDBMetricQuery: Hashable, Sendable {
    /// The query's ID in the request, which its result carries: a lower-case letter, then letters, digits and `_`.
    public var id: String
    public var metric: DynamoDBMetric
    public var period: Int
    public var stat: String
    public var label: String?

    public init(id: String, metric: DynamoDBMetric, period: Int, stat: String, label: String? = nil) {
        self.id = id
        self.metric = metric
        self.period = period
        self.stat = stat
        self.label = label
    }

    var json: RelationalJSONValue {
        .members([
            ("Id", .string(id)),
            ("MetricStat", .members([("Metric", metric.json), ("Period", .number(String(period))), ("Stat", .string(stat))])),
            ("Label", label.map { .string($0) }),
            ("ReturnData", .bool(true)),
        ])
    }
}

/// One data point of a metric: when it starts and its value.
public struct DynamoDBMetricPoint: Hashable, Sendable {
    public var time: Date
    public var value: Double

    public init(time: Date, value: Double) {
        self.time = time
        self.value = value
    }
}

/// A query's result: its data points (oldest first), and CloudWatch's status for it. A result can be `Forbidden` (the
/// keys may not read that metric) or `PartialData` inside a reply that succeeded, so each result is shown on its own.
public struct DynamoDBMetricResult: Hashable, Sendable {
    public var id: String
    public var label: String
    public var points: [DynamoDBMetricPoint]
    /// "Complete", "PartialData", "InternalError" or "Forbidden".
    public var statusCode: String
    /// CloudWatch's messages about it ("ArithmeticError", "MaxQueryTimeRangeExceed"…), as "Code: value".
    public var messages: [String]

    public init(id: String, label: String = "", points: [DynamoDBMetricPoint] = [], statusCode: String = "Complete", messages: [String] = []) {
        self.id = id
        self.label = label
        self.points = points
        self.statusCode = statusCode
        self.messages = messages
    }

    /// The keys may not read the metric (`cloudwatch:GetMetricData`, or a policy's condition, refused it).
    public var isForbidden: Bool { statusCode == "Forbidden" }

    /// What's wrong with the result, in a sentence; nil when it's complete.
    public var problem: String? {
        switch statusCode {
        case "Complete", "PartialData": return nil
        case "Forbidden": return "CloudWatch didn’t allow reading it (cloudwatch:GetMetricData)" + (messages.isEmpty ? "." : ": " + messages.joined(separator: "; "))
        case "InternalError": return "CloudWatch couldn’t read it just now" + (messages.isEmpty ? "." : ": " + messages.joined(separator: "; "))
        default: return statusCode + (messages.isEmpty ? "" : ": " + messages.joined(separator: "; "))
        }
    }

    init(_ json: RelationalJSONValue) {
        let times = (json.wireMember("Timestamps")?.wireArray ?? []).map { $0.wireDate }
        let values = (json.wireMember("Values")?.wireArray ?? []).map { $0.wireDouble }
        var points: [DynamoDBMetricPoint] = []
        for (time, value) in zip(times, values) {
            guard let time, let value, value.isFinite else { continue }
            points.append(DynamoDBMetricPoint(time: time, value: value))
        }
        self.init(id: json.wireText("Id"), label: json.wireText("Label"), points: points.sorted { $0.time < $1.time },
                  statusCode: json.wireMember("StatusCode")?.wireString ?? "Complete",
                  messages: json.wireObjects("Messages").map { message in
                      [message.wireText("Code"), message.wireText("Value")].filter { !$0.isEmpty }.joined(separator: ": ")
                  })
    }
}

// MARK: GetMetricData

/// CloudWatch's GetMetricData: up to 500 queries' data points between two times, a page at a time (`nextToken`).
/// Sent in AWS JSON 1.0 (`GraniteServiceVersion20100801.GetMetricData`, signed for `monitoring`), oldest points first.
public struct DynamoDBGetMetricDataRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.cloudWatch
    public static let operation = "GetMetricData"
    /// The most queries one request may hold.
    public static let maxQueries = 500

    public var queries: [DynamoDBMetricQuery]
    /// The first time (inclusive).
    public var start: Date
    /// The last time (exclusive).
    public var end: Date
    public var nextToken: String?

    public init(queries: [DynamoDBMetricQuery], start: Date, end: Date, nextToken: String? = nil) {
        self.queries = queries
        self.start = start
        self.end = end
        self.nextToken = nextToken
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("MetricDataQueries", RelationalJSONValue.array(queries.map(\.json)))
        object.set("StartTime", RelationalJSONValue.epochSeconds(start))
        object.set("EndTime", RelationalJSONValue.epochSeconds(end))
        object.set("ScanBy", "TimestampAscending")
        object.set("NextToken", nextToken)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBMetricDataPage {
        let json = try DynamoDBWire.object(data, operation: operation, service: service)
        return DynamoDBMetricDataPage(results: json.wireObjects("MetricDataResults").map(DynamoDBMetricResult.init),
                                      nextToken: json.wireMember("NextToken")?.wireString,
                                      messages: json.wireObjects("Messages").map { $0.wireText("Value") }.filter { !$0.isEmpty })
    }
}

/// A page of GetMetricData's reply.
public struct DynamoDBMetricDataPage: Hashable, Sendable {
    public var results: [DynamoDBMetricResult]
    /// Where the next page starts; nil on the last.
    public var nextToken: String?
    /// CloudWatch's messages about the whole request.
    public var messages: [String]

    public init(results: [DynamoDBMetricResult], nextToken: String? = nil, messages: [String] = []) {
        self.results = results
        self.nextToken = nextToken
        self.messages = messages
    }
}

// MARK: ListMetrics

/// A filter on a dimension for ListMetrics: a name and value, or a name alone for any value.
public struct DynamoDBMetricDimensionFilter: Hashable, Sendable {
    public var name: String
    public var value: String?

    public init(_ name: String, _ value: String? = nil) {
        self.name = name
        self.value = value
    }
}

/// CloudWatch's ListMetrics: the metrics that had data in the last two weeks, filtered by namespace, name and
/// dimensions, up to 500 a page. It tells which operations, receiving regions and Kinesis destinations a table has
/// metrics for.
public struct DynamoDBListMetricsRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.cloudWatch
    public static let operation = "ListMetrics"

    public var namespace: String
    public var metricName: String?
    public var dimensions: [DynamoDBMetricDimensionFilter]
    public var nextToken: String?

    public init(namespace: String = DynamoDBCloudWatch.namespace, metricName: String? = nil, dimensions: [DynamoDBMetricDimensionFilter] = [],
                nextToken: String? = nil) {
        self.namespace = namespace
        self.metricName = metricName
        self.dimensions = dimensions
        self.nextToken = nextToken
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("Namespace", namespace)
        object.set("MetricName", metricName)
        if !dimensions.isEmpty {
            object.set("Dimensions", RelationalJSONValue.array(dimensions.map { .members([("Name", .string($0.name)), ("Value", $0.value.map { .string($0) })]) }))
        }
        object.set("NextToken", nextToken)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBListMetricsPage {
        let json = try DynamoDBWire.object(data, operation: operation, service: service)
        return DynamoDBListMetricsPage(metrics: json.wireObjects("Metrics").compactMap(DynamoDBMetric.init),
                                       nextToken: json.wireMember("NextToken")?.wireString)
    }
}

/// A page of ListMetrics' reply.
public struct DynamoDBListMetricsPage: Hashable, Sendable {
    public var metrics: [DynamoDBMetric]
    public var nextToken: String?

    public init(metrics: [DynamoDBMetric], nextToken: String? = nil) {
        self.metrics = metrics
        self.nextToken = nextToken
    }
}

// MARK: Reading

/// Reading DynamoDB's metrics from Amazon CloudWatch (namespace `AWS/DynamoDB`): every page of GetMetricData, in
/// requests of at most 500 queries, and ListMetrics.
public enum DynamoDBCloudWatch {
    /// DynamoDB's metrics' namespace.
    public static let namespace = "AWS/DynamoDB"

    /// The results of `queries` between `start` and `end`, by query ID, every page read and merged.
    public static func metricData(_ queries: [DynamoDBMetricQuery], from start: Date, to end: Date,
                                  client: DynamoDBClient) async throws -> [String: DynamoDBMetricResult] {
        var results: [String: DynamoDBMetricResult] = [:]
        var index = 0
        while index < queries.count {
            let batch = Array(queries[index..<min(index + DynamoDBGetMetricDataRequest.maxQueries, queries.count)])
            index += batch.count
            var token: String?
            var pages = 0
            repeat {
                try Task.checkCancellation()
                let page = try await client.send(DynamoDBGetMetricDataRequest(queries: batch, start: start, end: end, nextToken: token))
                for result in page.results {
                    if var known = results[result.id] {
                        known.points = (known.points + result.points).sorted { $0.time < $1.time }
                        known.statusCode = result.statusCode == "PartialData" ? known.statusCode : result.statusCode
                        known.messages += result.messages
                        results[result.id] = known
                    } else {
                        results[result.id] = result
                    }
                }
                token = page.nextToken.flatMap { $0.isEmpty ? nil : $0 }
                pages += 1
            } while token != nil && pages < 50
        }
        return results
    }

    /// The metrics in DynamoDB's namespace with these dimensions (a table's, `TableName` = its name), every page up to
    /// `maxPages` (500 a page).
    public static func listMetrics(dimensions: [DynamoDBMetricDimensionFilter], metricName: String? = nil, maxPages: Int = 10,
                                   client: DynamoDBClient) async throws -> [DynamoDBMetric] {
        var metrics: [DynamoDBMetric] = []
        var token: String?
        var pages = 0
        repeat {
            try Task.checkCancellation()
            let page = try await client.send(DynamoDBListMetricsRequest(metricName: metricName, dimensions: dimensions, nextToken: token))
            metrics += page.metrics
            token = page.nextToken.flatMap { $0.isEmpty ? nil : $0 }
            pages += 1
        } while token != nil && pages < maxPages
        return metrics
    }
}
