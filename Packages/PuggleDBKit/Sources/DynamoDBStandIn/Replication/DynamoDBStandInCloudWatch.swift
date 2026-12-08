import AuroraStandIn
import Foundation

/// Amazon CloudWatch's API for what DynamoDB records: GetMetricData and ListMetrics, over AWS JSON 1.0
/// (`GraniteServiceVersion20100801.<Action>`, as PuggleDB's client sends them) and the Query protocol
/// (`Action=GetMetricData&Version=2010-08-01`, answered in XML).
///
/// GetMetricData answers each `MetricStat` query from the metrics recorder: the minutes in `StartTime` to `EndTime`
/// grouped by `Period` (at least 60 seconds: the recorder keeps minutes), the statistic asked for, newest first unless
/// `ScanBy` says otherwise. Metric math expressions aren't played: their results say so with `InternalError`.
package enum DynamoDBStandInCloudWatch {
    /// The JSON protocol's X-Amz-Target prefix.
    static let targetPrefix = "GraniteServiceVersion20100801."
    /// The Query protocol's XML namespace.
    static let xmlNamespace = "http://monitoring.amazonaws.com/doc/2010-08-01/"

    /// CloudWatch's error codes (the Query protocol's) and the shapes the JSON protocol names them by.
    static let shapes: [String: String] = [
        "InvalidParameterValue": "InvalidParameterValueException", "MissingParameter": "MissingRequiredParameterException",
        "InvalidNextToken": "InvalidNextToken", "InternalServiceError": "InternalServiceFault",
    ]

    /// The response to a CloudWatch request in either protocol.
    static func answer(_ call: DynamoDBStandInCall) async -> StandInHTTPServer.Response {
        let target = call.request.header("X-Amz-Target")
        let isJSON = target != nil
        let action: String
        let request: DynamoDBStandInJSON
        if let target {
            action = target.hasPrefix(targetPrefix) ? String(target.dropFirst(targetPrefix.count)) : target
            request = call.body
        } else {
            let form = DynamoDBStandInQueryForm(String(decoding: call.request.body, as: UTF8.self))
            action = form.value("Action") ?? ""
            request = form.json
        }
        do {
            let result: DynamoDBStandInJSON
            switch action {
            case "GetMetricData": result = try await getMetricData(request, call: call)
            case "ListMetrics": result = await listMetrics(request, call: call)
            case "GetInsightRuleReport": result = try DynamoDBStandInContributorInsights.report(request, call: call)
            case "DescribeInsightRules": result = DynamoDBStandInContributorInsights.describeRules(request, call: call)
            default:
                call.front.events.record(.gap(what: "CloudWatch " + action))
                throw DynamoDBStandInServiceRefusal(code: isJSON ? "UnknownOperationException" : "InvalidAction",
                              message: DynamoDBStandInRules.gapSentence("CloudWatch's \(action.isEmpty ? "requests without an Action" : action)"))
            }
            if isJSON {
                return StandInHTTPServer.Response(status: 200, headers: [("x-amzn-RequestId", call.requestID), ("Content-Type", "application/x-amz-json-1.0")],
                                                  body: result.data)
            }
            let xml = "<\(action)Response xmlns=\"\(xmlNamespace)\"><\(action)Result>" + Self.xml(result, action: action) + "</\(action)Result>"
                + "<ResponseMetadata><RequestId>\(call.requestID)</RequestId></ResponseMetadata></\(action)Response>"
            return StandInHTTPServer.Response(status: 200, headers: [("x-amzn-RequestId", call.requestID), ("Content-Type", "text/xml")], body: Data(xml.utf8))
        } catch let refusal as DynamoDBStandInServiceRefusal {
            return failure(refusal, isJSON: isJSON, requestID: call.requestID)
        } catch {
            return failure(DynamoDBStandInServiceRefusal(code: "InternalServiceError", message: String(describing: error), status: 500), isJSON: isJSON,
                           requestID: call.requestID)
        }
    }

    /// An error reply: over JSON, `__type` names the error's shape and `x-amzn-query-error` its Query code, as a
    /// service that keeps its Query errors does; over Query, `ErrorResponse` XML.
    static func failure(_ refusal: DynamoDBStandInServiceRefusal, isJSON: Bool, requestID: String) -> StandInHTTPServer.Response {
        guard isJSON else {
            return DynamoDBStandInFront.serviceError(code: refusal.code, message: refusal.message, status: refusal.status, target: nil, requestID: requestID)
        }
        let shape = shapes[refusal.code] ?? refusal.code
        let body = DynamoDBStandInJSON.object(["__type": .string("com.amazonaws.cloudwatch#" + shape), "message": .string(refusal.message)]).data
        return StandInHTTPServer.Response(status: refusal.status, headers: [
            ("x-amzn-RequestId", requestID), ("Content-Type", "application/x-amz-json-1.0"),
            ("x-amzn-query-error", refusal.code + (refusal.status >= 500 ? ";Receiver" : ";Sender")),
        ], body: body)
    }

    // MARK: GetMetricData

    /// GetMetricData: each query's datapoints [gmd].
    static func getMetricData(_ request: DynamoDBStandInJSON, call: DynamoDBStandInCall) async throws -> DynamoDBStandInJSON {
        guard let queries = request["MetricDataQueries"]?.array, !queries.isEmpty else { throw missing("MetricDataQueries") }
        if queries.count > 500 { throw invalid("The collection MetricDataQueries must not have a size greater than 500.") }
        guard let start = time(request["StartTime"]) else { throw missing("StartTime") }
        guard let end = time(request["EndTime"]) else { throw missing("EndTime") }
        if end <= start { throw invalid("The parameter StartTime must be less than the parameter EndTime.") }
        let ascending = request["ScanBy"]?.string == "TimestampAscending"
        var ids: Set<String> = []
        var results: [DynamoDBStandInJSON] = []
        for query in queries {
            guard let id = query["Id"]?.string else { throw missing("MetricDataQueries.member.Id") }
            guard id.wholeMatch(of: /[a-z][a-zA-Z0-9_]*/) != nil else {
                throw invalid("The value \(id) for parameter MetricDataQueries.member.Id is not valid: it must start with a lower-case letter and "
                    + "hold only letters, digits and underscores.")
            }
            guard ids.insert(id).inserted else { throw invalid("The values for parameter id in MetricDataQueries are not unique.") }
            let returnData = query["ReturnData"].map { $0.bool ?? ($0.string == "true") } ?? true
            if query["Expression"] != nil {
                call.front.events.record(.gap(what: "CloudWatch metric math"))
                if returnData {
                    results.append(["Id": .string(id), "Label": .string(query["Label"]?.string ?? id), "Timestamps": [], "Values": [],
                                    "StatusCode": "InternalError",
                                    "Messages": [["Code": "InternalError", "Value": .string(DynamoDBStandInRules.gapSentence("CloudWatch metric math"))]]])
                }
                continue
            }
            guard let stat = query["MetricStat"], let metric = stat["Metric"], let name = metric["MetricName"]?.string else {
                throw invalid("Each query in MetricDataQueries needs MetricStat or Expression.")
            }
            guard let statistic = stat["Stat"]?.string else { throw missing("MetricDataQueries.member.MetricStat.Stat") }
            guard DynamoDBStandInMetrics.Stats.isKnown(statistic) else {
                throw invalid("The value \(statistic) for parameter MetricDataQueries.member.MetricStat.Stat is not valid.")
            }
            guard let period = stat["Period"]?.int else { throw missing("MetricDataQueries.member.MetricStat.Period") }
            guard [1, 5, 10, 20, 30].contains(period) || (period >= 60 && period % 60 == 0) else {
                throw invalid("The parameter MetricDataQueries.member.MetricStat.Period must be 1, 5, 10, 20, 30, or a multiple of 60.")
            }
            let dimensions = (metric["Dimensions"]?.array ?? []).compactMap { dimension in
                dimension["Name"]?.string.map { DynamoDBStandInMetrics.Dimension($0, dimension["Value"]?.string ?? "") }
            }
            let namespace = metric["Namespace"]?.string ?? ""
            let points = await datapoints(namespace: namespace, name: name, dimensions: dimensions, statistic: statistic, period: max(period, 60),
                                              start: start, end: end, call: call)
            guard returnData else { continue }
            let ordered = ascending ? points : points.reversed()
            results.append(["Id": .string(id), "Label": .string(query["Label"]?.string ?? name),
                            "Timestamps": .array(ordered.map { .number(String(Int64($0.time.timeIntervalSince1970))) }),
                            "Values": .array(ordered.map { .number(text($0.value)) }), "StatusCode": "Complete"])
        }
        return ["MetricDataResults": .array(results), "Messages": []]
    }

    /// A metric's statistic in each period from `start` to `end` that has data, oldest first.
    static func datapoints(namespace: String, name: String, dimensions: [DynamoDBStandInMetrics.Dimension], statistic: String, period: Int,
                           start: Date, end: Date, call: DynamoDBStandInCall) async -> [(time: Date, value: Double)] {
        guard namespace == "AWS/DynamoDB" else { return [] }
        let key = DynamoDBStandInMetrics.Key(account: call.account, region: call.region, name: name, dimensions: dimensions)
        var minutes = call.front.replication.withStorage { $0.metrics[key] } ?? [:]
        if name == "ProvisionedReadCapacityUnits" || name == "ProvisionedWriteCapacityUnits" {
            minutes = await provisioned(name, dimensions: dimensions, start: start, end: end, call: call)
        }
        var periods: [Int64: DynamoDBStandInMetrics.Stats] = [:]
        let low = start.timeIntervalSince1970
        let high = end.timeIntervalSince1970
        for (minute, stats) in minutes where Double(minute) >= low && Double(minute) < high {
            periods[minute / Int64(period) * Int64(period), default: DynamoDBStandInMetrics.Stats()].merge(stats)
        }
        return periods.keys.sorted().compactMap { time in
            periods[time]?.value(of: statistic).map { (Date(timeIntervalSince1970: Double(time)), $0) }
        }
    }

    /// The provisioned capacity of a table or global secondary index, one value a minute from when the table was made
    /// (or `start`) to now (or `end`); none for an on-demand table.
    static func provisioned(_ name: String, dimensions: [DynamoDBStandInMetrics.Dimension], start: Date, end: Date,
                            call: DynamoDBStandInCall) async -> [Int64: DynamoDBStandInMetrics.Stats] {
        guard dimensions.count <= 2, let table = dimensions.first(where: { $0.name == "TableName" })?.value else { return [:] }
        let index = dimensions.first { $0.name == "GlobalSecondaryIndexName" }?.value
        if dimensions.count == 2, index == nil { return [:] }
        let description: DynamoDBStandInJSON
        do {
            description = try await call.front.local("DescribeTable", ["TableName": .string(table)], account: call.account, region: call.region)["Table"] ?? [:]
        } catch {
            return [:]
        }
        guard description["BillingModeSummary"]?["BillingMode"]?.string != "PAY_PER_REQUEST" else { return [:] }
        let throughput = index.flatMap { index in
            description["GlobalSecondaryIndexes"]?.array?.first { $0["IndexName"]?.string == index }?["ProvisionedThroughput"]
        } ?? (index == nil ? description["ProvisionedThroughput"] : nil)
        guard let units = throughput?[name == "ProvisionedReadCapacityUnits" ? "ReadCapacityUnits" : "WriteCapacityUnits"]?.int else { return [:] }
        let created = DynamoDBStandInProtection.date(description["CreationDateTime"]) ?? start
        let first = Int64((max(start, created).timeIntervalSince1970 / 60).rounded(.up)) * 60
        let last = Int64((min(end, call.front.replication.now).timeIntervalSince1970 / 60).rounded(.down)) * 60
        var minutes: [Int64: DynamoDBStandInMetrics.Stats] = [:]
        var minute = first
        while minute <= last, minutes.count < 100_800 {
            var stats = DynamoDBStandInMetrics.Stats()
            stats.add(Double(units))
            minutes[minute] = stats
            minute += 60
        }
        return minutes
    }

    // MARK: ListMetrics

    /// ListMetrics: the metrics recorded in the region, and the provisioned capacity of its provisioned tables and their
    /// global secondary indexes, filtered by namespace, name and dimensions [lm].
    static func listMetrics(_ request: DynamoDBStandInJSON, call: DynamoDBStandInCall) async -> DynamoDBStandInJSON {
        let namespace = request["Namespace"]?.string
        let name = request["MetricName"]?.string
        let filters: [(name: String, value: String?)] = (request["Dimensions"]?.array ?? []).compactMap { filter in
            filter["Name"]?.string.map { (name: $0, value: filter["Value"]?.string) }
        }
        func matches(_ key: DynamoDBStandInMetrics.Key) -> Bool {
            guard key.account == call.account, key.region == call.region else { return false }
            if let namespace, namespace != key.namespace { return false }
            if let name, name != key.name { return false }
            return filters.allSatisfy { filter in
                key.dimensions.contains { $0.name == filter.name && (filter.value == nil || filter.value == $0.value) }
            }
        }
        var keys = Set(call.front.replication.withStorage { Array($0.metrics.keys) })
        if namespace == nil || namespace == "AWS/DynamoDB", name == nil || name?.hasPrefix("Provisioned") == true {
            keys.formUnion(await provisionedKeys(call: call, table: filters.first { $0.name == "TableName" }?.value))
        }
        let listed = keys.filter(matches).sorted { lhs, rhs in
            (lhs.name, lhs.dimensions.map(\.value).joined(separator: "|")) < (rhs.name, rhs.dimensions.map(\.value).joined(separator: "|"))
        }
        return ["Metrics": .array(listed.map { key in
            ["Namespace": .string(key.namespace), "MetricName": .string(key.name),
             "Dimensions": .array(key.dimensions.map { ["Name": .string($0.name), "Value": .string($0.value)] })]
        })]
    }

    /// The ProvisionedRead/WriteCapacityUnits metrics of `table`, or of the region's first 100 tables, for each
    /// provisioned table and its global secondary indexes.
    static func provisionedKeys(call: DynamoDBStandInCall, table: String?) async -> [DynamoDBStandInMetrics.Key] {
        var names: [String] = table.map { [$0] } ?? []
        if table == nil {
            let listed = try? await call.front.local("ListTables", ["Limit": 100], account: call.account, region: call.region)
            names = listed?["TableNames"]?.array?.compactMap(\.string) ?? []
        }
        var keys: [DynamoDBStandInMetrics.Key] = []
        for name in names {
            guard let description = try? await call.front.local("DescribeTable", ["TableName": .string(name)], account: call.account,
                                                                 region: call.region)["Table"],
                  description["BillingModeSummary"]?["BillingMode"]?.string != "PAY_PER_REQUEST" else { continue }
            var owners: [[DynamoDBStandInMetrics.Dimension]] = [[DynamoDBStandInMetrics.Dimension("TableName", name)]]
            for index in description["GlobalSecondaryIndexes"]?.array ?? [] {
                guard let indexName = index["IndexName"]?.string else { continue }
                owners.append([DynamoDBStandInMetrics.Dimension("TableName", name), DynamoDBStandInMetrics.Dimension("GlobalSecondaryIndexName", indexName)])
            }
            for dimensions in owners {
                for metric in ["ProvisionedReadCapacityUnits", "ProvisionedWriteCapacityUnits"] {
                    keys.append(DynamoDBStandInMetrics.Key(account: call.account, region: call.region, name: metric, dimensions: dimensions))
                }
            }
        }
        return keys
    }

    // MARK: Values

    /// A time a request gives: seconds since 1970 (JSON) or ISO 8601 (Query).
    static func time(_ value: DynamoDBStandInJSON?) -> Date? {
        if let date = DynamoDBStandInProtection.date(value) { return date }
        guard let text = value?.string else { return nil }
        return (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: Date.ISO8601FormatStyle()))
    }

    /// A value as JSON writes a number: no trailing ".0" on whole numbers.
    static func text(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : String(value)
    }

    static func missing(_ parameter: String) -> DynamoDBStandInServiceRefusal {
        DynamoDBStandInServiceRefusal(code: "MissingParameter", message: "The parameter \(parameter) is required.")
    }

    static func invalid(_ message: String) -> DynamoDBStandInServiceRefusal {
        DynamoDBStandInServiceRefusal(code: "InvalidParameterValue", message: message)
    }

    // MARK: XML

    /// A result's members as the Query protocol writes them: lists as `<member>` elements, times in ISO 8601.
    static func xml(_ value: DynamoDBStandInJSON, action: String, member: String? = nil) -> String {
        switch value {
        case .object(let members):
            return members.keys.sorted().map { name in
                "<\(name)>" + xml(members[name] ?? .null, action: action, member: name) + "</\(name)>"
            }.joined()
        case .array(let elements):
            return elements.map { element in
                if member == "Timestamps", case .number(let text) = element, let seconds = Double(text) {
                    return "<member>" + Date(timeIntervalSince1970: seconds).formatted(Date.ISO8601FormatStyle()) + "</member>"
                }
                return "<member>" + xml(element, action: action) + "</member>"
            }.joined()
        case .string(let text):
            return text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        case .number(let text):
            if member == "Timestamp", let seconds = Double(text) { return Date(timeIntervalSince1970: seconds).formatted(Date.ISO8601FormatStyle()) }
            return text
        case .bool(let flag):
            return flag ? "true" : "false"
        default:
            return ""
        }
    }

    // MARK: Rules

    /// This file's rules.
    static let rules: [DynamoDBStandInRule] = [protocols, statistics, refusals]

    static let getMetricDataPage = "https://docs.aws.amazon.com/AmazonCloudWatch/latest/APIReference/API_GetMetricData.html"

    /// The two protocols.
    static let protocols = DynamoDBStandInRule(
        "cloudwatch.protocols", sources: [getMetricDataPage, "https://docs.aws.amazon.com/AmazonCloudWatch/latest/APIReference/API_ListMetrics.html"],
        summary: "CloudWatch's GetMetricData, ListMetrics, GetInsightRuleReport and DescribeInsightRules are answered over AWS JSON 1.0 (X-Amz-Target GraniteServiceVersion20100801.<Action>, "
            + "times in seconds since 1970) and the Query protocol (Action and Version=2010-08-01, answered in XML with ISO 8601 times), for "
            + "the AWS/DynamoDB metrics the stand-in records; other namespaces have no data, and other actions are refused as gaps. "
            + "ListMetrics also lists ProvisionedRead/WriteCapacityUnits for each provisioned table and its global secondary indexes.",
        runSheet: "q27")

    /// Statistics and periods.
    static let statistics = DynamoDBStandInRule(
        "cloudwatch.statistics",
        sources: [getMetricDataPage, "https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/Statistics-definitions.html"],
        summary: "GetMetricData gives Sum, Average, Minimum, Maximum, SampleCount and pNN for each Period (from 60 seconds; shorter periods are "
            + "read as 60, since the recorder keeps minutes) from StartTime up to EndTime that has data, newest first unless ScanBy is "
            + "TimestampAscending, with StatusCode Complete; a metric math Expression gets StatusCode InternalError with the stand-in's gap "
            + "sentence. NextToken and MaxDatapoints aren't played: every datapoint comes in one reply.", runSheet: "q27")

    /// Refusals.
    static let refusals = DynamoDBStandInRule(
        "cloudwatch.refusals", sources: [getMetricDataPage],
        summary: "A missing parameter is refused with MissingParameter, and a bad Id, a repeated Id, more than 500 queries, an EndTime not after "
            + "StartTime, an unknown statistic or a Period that isn't 1, 5, 10, 20, 30 or a multiple of 60 with InvalidParameterValue, in the "
            + "stand-in's words. Over JSON the error's __type is its shape (com.amazonaws.cloudwatch#InvalidParameterValueException, "
            + "#MissingRequiredParameterException) and x-amzn-query-error carries the Query code; over Query it's ErrorResponse XML.",
        code: "InvalidParameterValue", message: "The parameter {parameter} is not valid.", runSheet: "q27")
}

/// A Query-protocol form (`Action=GetMetricData&MetricDataQueries.member.1.Id=m1&…`) read as JSON: `X.member.N` paths
/// become arrays, dotted paths objects, and every value a string.
package struct DynamoDBStandInQueryForm {
    package var pairs: [(name: String, value: String)]

    package init(_ text: String) {
        pairs = text.split(separator: "&").map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            func decode(_ part: Substring) -> String {
                (String(part).replacingOccurrences(of: "+", with: " ").removingPercentEncoding) ?? String(part)
            }
            return (decode(parts[0]), parts.count > 1 ? decode(parts[1]) : "")
        }
    }

    /// The first value of `name`.
    package func value(_ name: String) -> String? {
        pairs.first { $0.name == name }?.value
    }

    /// The form as JSON.
    package var json: DynamoDBStandInJSON {
        var root: DynamoDBStandInJSON = [:]
        for (name, value) in pairs where name != "Action" && name != "Version" {
            Self.set(.string(value), at: name.split(separator: ".").map(String.init)[...], in: &root)
        }
        return Self.listed(root)
    }

    /// Sets `value` at `path` in `node`, objects all the way (the `member.N` levels as objects keyed by N for now).
    static func set(_ value: DynamoDBStandInJSON, at path: ArraySlice<String>, in node: inout DynamoDBStandInJSON) {
        guard let first = path.first else {
            node = value
            return
        }
        var object = node.object ?? [:]
        var child = object[first] ?? [:]
        set(value, at: path.dropFirst(), in: &child)
        object[first] = child
        node = .object(object)
    }

    /// Turns every `{"member": {"1": …, "2": …}}` into a list in number order.
    static func listed(_ node: DynamoDBStandInJSON) -> DynamoDBStandInJSON {
        guard let object = node.object else { return node }
        if object.count == 1, let members = object["member"]?.object {
            return .array(members.keys.compactMap(Int.init).sorted().compactMap { members[String($0)].map(listed) })
        }
        return .object(object.mapValues(listed))
    }
}
