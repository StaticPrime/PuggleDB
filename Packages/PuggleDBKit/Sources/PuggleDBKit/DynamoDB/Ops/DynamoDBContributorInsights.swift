import Foundation

/// What CloudWatch Contributor Insights reports for a table or index: every key read or written and the throttled ones
/// (the default), or only the throttled keys.
public enum DynamoDBContributorInsightsMode: String, CaseIterable, Hashable, Sendable {
    case accessedAndThrottledKeys = "ACCESSED_AND_THROTTLED_KEYS"
    case throttledKeys = "THROTTLED_KEYS"

    public var title: String {
        switch self {
        case .accessedAndThrottledKeys: "Accessed and throttled keys"
        case .throttledKeys: "Throttled keys only"
        }
    }
}

/// Contributor Insights on one table or index: whether it's on, how, and its CloudWatch rules.
public struct DynamoDBContributorInsights: Hashable, Sendable {
    public var tableName: String
    public var indexName: String?
    /// "ENABLING", "ENABLED", "DISABLING", "DISABLED" or "FAILED".
    public var status: String
    public var mode: DynamoDBContributorInsightsMode?
    /// The CloudWatch Contributor Insights rules DynamoDB made: "DynamoDBContributorInsights-PKC-orders-1733580000000".
    public var ruleNames: [String]
    public var lastUpdated: Date?
    /// Why turning it on failed, in AWS's words.
    public var failure: String?

    public init(tableName: String, indexName: String? = nil, status: String, mode: DynamoDBContributorInsightsMode? = nil, ruleNames: [String] = [],
                lastUpdated: Date? = nil, failure: String? = nil) {
        self.tableName = tableName
        self.indexName = indexName
        self.status = status
        self.mode = mode
        self.ruleNames = ruleNames
        self.lastUpdated = lastUpdated
        self.failure = failure
    }

    init(_ json: RelationalJSONValue) {
        let failure = json.wireMember("FailureException").map { exception in
            [exception.wireMember("ExceptionName")?.wireString, exception.wireMember("ExceptionDescription")?.wireString]
                .compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: ": ")
        }
        self.init(tableName: json.wireText("TableName"), indexName: json.wireMember("IndexName")?.wireString,
                  status: json.wireMember("ContributorInsightsStatus")?.wireString ?? "DISABLED",
                  mode: json.wireMember("ContributorInsightsMode")?.wireString.flatMap(DynamoDBContributorInsightsMode.init(rawValue:)),
                  ruleNames: json.wireMember("ContributorInsightsRuleList")?.wireStrings ?? [],
                  lastUpdated: json.wireMember("LastUpdateDateTime")?.wireDate, failure: failure?.isEmpty == false ? failure : nil)
    }

    public var isEnabled: Bool { status == "ENABLED" }

    /// Turning on or off: DynamoDB takes no other change to it meanwhile.
    public var isChanging: Bool { status == "ENABLING" || status == "DISABLING" }

    public var statusWords: String {
        switch status {
        case "ENABLED": "On"
        case "ENABLING": "Turning on"
        case "DISABLING": "Turning off"
        case "DISABLED": "Off"
        case "FAILED": "Failed"
        default: status
        }
    }

    /// Its rules by kind, in the order the tab shows them.
    public var rules: [DynamoDBContributorInsightsRule] {
        ruleNames.compactMap(DynamoDBContributorInsightsRule.init(name:)).sorted { $0.kind.order < $1.kind.order }
    }
}

/// One of the CloudWatch Contributor Insights rules DynamoDB makes for a table or index.
public struct DynamoDBContributorInsightsRule: Hashable, Sendable, Identifiable {
    /// What a rule counts, by the letters in its name.
    public enum Kind: String, CaseIterable, Hashable, Sendable {
        /// Most accessed partition keys ("PKC").
        case accessedPartitionKeys = "PKC"
        /// Most accessed items, by partition and sort key ("SKC").
        case accessedItems = "SKC"
        /// Most throttled partition keys ("PKT").
        case throttledPartitionKeys = "PKT"
        /// Most throttled items, by partition and sort key ("SKT").
        case throttledItems = "SKT"

        public var title: String {
            switch self {
            case .accessedPartitionKeys: "Most accessed partition keys"
            case .accessedItems: "Most accessed items"
            case .throttledPartitionKeys: "Most throttled partition keys"
            case .throttledItems: "Most throttled items"
            }
        }

        /// What its numbers count.
        public var unit: String {
            switch self {
            case .accessedPartitionKeys, .accessedItems: "reads and writes"
            case .throttledPartitionKeys, .throttledItems: "throttled requests"
            }
        }

        var order: Int {
            switch self {
            case .accessedPartitionKeys: 0
            case .accessedItems: 1
            case .throttledPartitionKeys: 2
            case .throttledItems: 3
            }
        }
    }

    public var name: String
    public var kind: Kind

    /// A rule by its name: "DynamoDBContributorInsights-PKC-orders-1733580000000". Nil for a name that isn't one of
    /// DynamoDB's.
    public init?(name: String) {
        let parts = name.split(separator: "-", maxSplits: 2)
        guard parts.count >= 2, parts[0] == "DynamoDBContributorInsights", let kind = Kind(rawValue: String(parts[1])) else { return nil }
        self.name = name
        self.kind = kind
    }

    public var id: String { name }
}

/// One key's share of a rule's count.
public struct DynamoDBInsightContributor: Hashable, Sendable, Identifiable {
    /// Its key values, in the rule's order (the partition key's, then the sort key's), as CloudWatch reports them.
    public var keys: [String]
    /// Its count over the whole report.
    public var total: Double
    /// Its count in each period.
    public var points: [DynamoDBMetricPoint]

    public init(keys: [String], total: Double, points: [DynamoDBMetricPoint] = []) {
        self.keys = keys
        self.total = total
        self.points = points
    }

    public var id: [String] { keys }
}

/// GetInsightRuleReport's answer: a rule's top contributors over a time range.
public struct DynamoDBInsightReport: Hashable, Sendable {
    /// What each key value is: ["PartitionKey"], ["PartitionKey", "SortKey"].
    public var keyLabels: [String]
    /// "Sum" or "UniqueCount".
    public var aggregationStatistic: String?
    /// The rule's whole count over the range.
    public var aggregateValue: Double?
    /// About how many keys contributed.
    public var approximateUniqueCount: Int?
    /// The top contributors, most first.
    public var contributors: [DynamoDBInsightContributor]
    /// The rule's whole count in each period.
    public var points: [DynamoDBMetricPoint]

    public init(keyLabels: [String] = [], aggregationStatistic: String? = nil, aggregateValue: Double? = nil, approximateUniqueCount: Int? = nil,
                contributors: [DynamoDBInsightContributor] = [], points: [DynamoDBMetricPoint] = []) {
        self.keyLabels = keyLabels
        self.aggregationStatistic = aggregationStatistic
        self.aggregateValue = aggregateValue
        self.approximateUniqueCount = approximateUniqueCount
        self.contributors = contributors
        self.points = points
    }
}

// MARK: Requests

/// DescribeContributorInsights: whether Contributor Insights is on for a table or one of its indexes.
public struct DynamoDBDescribeContributorInsightsRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "DescribeContributorInsights"

    public var tableName: String
    public var indexName: String?

    public init(tableName: String, indexName: String? = nil) {
        self.tableName = tableName
        self.indexName = indexName
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        object.set("IndexName", indexName)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBContributorInsights {
        DynamoDBContributorInsights(try DynamoDBWire.object(data, operation: operation))
    }
}

/// ListContributorInsights: Contributor Insights on a table and its indexes (or on every table), a page at a time.
public struct DynamoDBListContributorInsightsRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "ListContributorInsights"

    public var tableName: String?
    public var nextToken: String?
    /// At most 100.
    public var maxResults: Int?

    public init(tableName: String? = nil, nextToken: String? = nil, maxResults: Int? = nil) {
        self.tableName = tableName
        self.nextToken = nextToken
        self.maxResults = maxResults
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        object.set("NextToken", nextToken)
        object.set("MaxResults", maxResults)
        return object.data
    }

    public static func response(from data: Data) throws -> (summaries: [DynamoDBContributorInsights], nextToken: String?) {
        let json = try DynamoDBWire.object(data, operation: operation)
        return (json.wireObjects("ContributorInsightsSummaries").map(DynamoDBContributorInsights.init), json.wireMember("NextToken")?.wireString)
    }
}

/// UpdateContributorInsights: turns Contributor Insights on (in a mode) or off for a table or one of its global
/// secondary indexes. It's ENABLING or DISABLING after the reply, until DescribeContributorInsights says otherwise.
public struct DynamoDBUpdateContributorInsightsRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "UpdateContributorInsights"

    public var tableName: String
    public var indexName: String?
    public var enable: Bool
    public var mode: DynamoDBContributorInsightsMode?

    public init(tableName: String, indexName: String? = nil, enable: Bool, mode: DynamoDBContributorInsightsMode? = nil) {
        self.tableName = tableName
        self.indexName = indexName
        self.enable = enable
        self.mode = mode
    }

    public var isWrite: Bool { true }

    public var isIdempotent: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        object.set("IndexName", indexName)
        object.set("ContributorInsightsAction", enable ? "ENABLE" : "DISABLE")
        if enable { object.set("ContributorInsightsMode", mode?.rawValue) }
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBContributorInsights {
        DynamoDBContributorInsights(try DynamoDBWire.object(data, operation: operation))
    }
}

/// CloudWatch's GetInsightRuleReport: a Contributor Insights rule's top contributors over a time range.
public struct DynamoDBGetInsightRuleReportRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.cloudWatch
    public static let operation = "GetInsightRuleReport"

    public var ruleName: String
    public var start: Date
    public var end: Date
    /// Seconds: 60, 300, 3600…
    public var period: Int
    /// At most 100.
    public var maxContributorCount: Int

    public init(ruleName: String, start: Date, end: Date, period: Int, maxContributorCount: Int = 10) {
        self.ruleName = ruleName
        self.start = start
        self.end = end
        self.period = period
        self.maxContributorCount = maxContributorCount
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("RuleName", ruleName)
        object.set("StartTime", RelationalJSONValue.epochSeconds(start))
        object.set("EndTime", RelationalJSONValue.epochSeconds(end))
        object.set("Period", period)
        object.set("MaxContributorCount", min(max(maxContributorCount, 1), 100))
        object.set("OrderBy", "Sum")
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBInsightReport {
        let json = try DynamoDBWire.object(data, operation: operation, service: service)
        let contributors = json.wireObjects("Contributors").map { contributor in
            DynamoDBInsightContributor(keys: contributor.wireMember("Keys")?.wireStrings ?? [],
                                       total: contributor.wireMember("ApproximateAggregateValue")?.wireDouble ?? 0,
                                       points: contributor.wireObjects("Datapoints").compactMap { point in
                                           guard let time = point.wireMember("Timestamp")?.wireDate else { return nil }
                                           return DynamoDBMetricPoint(time: time, value: point.wireMember("ApproximateValue")?.wireDouble ?? 0)
                                       })
        }
        let points = json.wireObjects("MetricDatapoints").compactMap { point -> DynamoDBMetricPoint? in
            guard let time = point.wireMember("Timestamp")?.wireDate else { return nil }
            return DynamoDBMetricPoint(time: time, value: point.wireMember("Sum")?.wireDouble ?? 0)
        }
        return DynamoDBInsightReport(keyLabels: json.wireMember("KeyLabels")?.wireStrings ?? [],
                                     aggregationStatistic: json.wireMember("AggregationStatistic")?.wireString,
                                     aggregateValue: json.wireMember("AggregateValue")?.wireDouble,
                                     approximateUniqueCount: json.wireMember("ApproximateUniqueCount")?.wireInt,
                                     contributors: contributors.sorted { $0.total > $1.total },
                                     points: points.sorted { $0.time < $1.time })
    }
}

// MARK: Reading

/// Contributor Insights for a table and its global secondary indexes: reading whether it's on, its rules' reports,
/// and the words the tab needs (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/contributorinsights_HowItWorks.html).
public enum DynamoDBContributorInsightsReading {
    /// What turning it on means, before it's turned on.
    public static let plaintextWarning = "Contributor Insights reports the partition and sort key values of the busiest items to CloudWatch, "
        + "where anyone allowed to read the account’s Contributor Insights rules sees them as plain text. Don’t turn it on for keys that hold "
        + "sensitive data."

    /// What it costs, in AWS's terms.
    public static let costNote = "CloudWatch charges for each event a rule matches: every read and write with accessed keys, every throttled "
        + "request with throttled keys only."

    /// Why Contributor Insights can't be used on this connection; nil when it can.
    public static func connectionRefusal(_ profile: DynamoDBProfile) -> String? {
        switch profile.deployment {
        case .local: "DynamoDB local has no CloudWatch, so it has no Contributor Insights."
        case .aws, .customEndpoint, .dax: nil
        }
    }

    /// Contributor Insights on the table and every global secondary index named, each by DescribeContributorInsights
    /// (which, unlike ListContributorInsights, names the rules). An index DynamoDB says isn't found yet is left out.
    public static func read(table: String, indexes: [String], client: DynamoDBClient) async throws -> [DynamoDBContributorInsights] {
        var found: [DynamoDBContributorInsights] = []
        for index in [nil] + indexes.map(Optional.some) {
            do {
                var insights = try await client.send(DynamoDBDescribeContributorInsightsRequest(tableName: table, indexName: index))
                if insights.tableName.isEmpty { insights.tableName = table }
                if insights.indexName == nil { insights.indexName = index }
                found.append(insights)
            } catch let error as DynamoDBError where index != nil && error.isNotFound {
                continue
            }
        }
        return found
    }

    /// Each rule's report over the window ending now, by rule name. A rule CloudWatch can't report on (one still being
    /// made) is in `problems` with CloudWatch's words.
    public static func reports(_ rules: [DynamoDBContributorInsightsRule], window: DynamoDBMetricWindow, top: Int = 10, now: Date = Date(),
                               client: DynamoDBClient) async throws -> (reports: [String: DynamoDBInsightReport], problems: [String: String]) {
        let range = window.range(endingAt: now)
        var reports: [String: DynamoDBInsightReport] = [:]
        var problems: [String: String] = [:]
        for rule in rules {
            do {
                reports[rule.name] = try await client.send(DynamoDBGetInsightRuleReportRequest(ruleName: rule.name, start: range.start, end: range.end,
                                                                                               period: window.period, maxContributorCount: top))
            } catch let error as DynamoDBError where error.isNotFound || error.code == "InvalidParameterInput" || error.code == "InvalidParameterValue" {
                problems[rule.name] = error.message.isEmpty ? error.code : error.message
            }
        }
        return (reports, problems)
    }

    /// Reads it again until it's no longer turning on or off, at most `timeout` seconds.
    public static func waitUntilSettled(table: String, index: String?, client: DynamoDBClient, timeout: TimeInterval = 300) async throws
        -> DynamoDBContributorInsights {
        let deadline = Date().addingTimeInterval(timeout)
        var wait: Duration = .milliseconds(500)
        while true {
            try Task.checkCancellation()
            let insights = try await client.send(DynamoDBDescribeContributorInsightsRequest(tableName: table, indexName: index))
            if !insights.isChanging || Date() > deadline { return insights }
            try await client.sleep(wait)
            wait = min(wait * 2, .seconds(5))
        }
    }
}
