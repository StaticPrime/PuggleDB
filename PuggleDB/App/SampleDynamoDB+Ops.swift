#if DEBUG
import Foundation
import PuggleDBKit

/// What the made-up account answers for the Ops area:
/// - CloudWatch: ListMetrics names each table's metrics (capacity, throttles, latency, items returned and failed
///   conditions by operation, provisioned capacity for `customers`, each global index's, and replication latency to each
///   replica's region); GetMetricData draws them from the time (a throttle now and then, published only when there is
///   one); GetInsightRuleReport gives each rule's top keys.
/// - Contributor Insights (DescribeContributorInsights, ListContributorInsights, UpdateContributorInsights): on for
///   `orders` from the start (accessed and throttled keys), off elsewhere; a change is ENABLING or DISABLING for half a
///   second.
/// - Global tables: UpdateTable with ReplicaUpdates adds (CREATING, then ACTIVE after a moment), changes and deletes
///   replicas in the table's description, refusing a provisioned table's first replica as AWS does without auto
///   scaling; DescribeGlobalTable says GlobalTableNotFoundException, unless `areaState["ops.legacy.<table>"]` makes the
///   table a legacy (2017.11.29) global table.
/// - DynamoDB Streams for `events`: a closed parent shard holding the five items' INSERTs and its open child shard
///   holding a MODIFY and a deletion by time to live; `areaState["ops.stream.more"]` adds records to the child, as
///   changes made while following would.
/// - Kinesis: two data streams in the region; each table's destinations (DescribeKinesisStreamingDestination, Enable,
///   Disable and Update), ENABLING or DISABLING for half a second.
nonisolated extension SampleDynamoDB {
    /// The answer to one of the area's requests (see `SampleDynamoDB.answer`), or nil for a request that isn't its.
    static func opsAnswer(service: DynamoDBService, target: String, body: Data, state: inout SampleDynamoDBState) -> Data? {
        let request = json(body)
        switch service {
        case .cloudWatch: return cloudWatchAnswer(operation(target), request, state: &state)
        case .streams: return streamsAnswer(operation(target), request, state: state)
        case .kinesis: return kinesisStreamsAnswer(operation(target), request)
        case .dynamoDB: return opsDynamoDBAnswer(operation(target), request, state: &state)
        default: return nil
        }
    }

    // MARK: DynamoDB

    private static func opsDynamoDBAnswer(_ operation: String, _ request: [String: Any], state: inout SampleDynamoDBState) -> Data? {
        let table = request["TableName"] as? String ?? ""
        switch operation {
        case "DescribeContributorInsights":
            guard let found = state.tables[table] else { return notFound(table) }
            let index = request["IndexName"] as? String
            if let index, !indexNames(found).contains(index) { return error("ResourceNotFoundException", "Requested resource not found: Index: \(index)") }
            return reply(insights(table, index: index, state: state, withRules: true))
        case "ListContributorInsights":
            let tables = table.isEmpty ? state.tableNames : [table]
            var summaries: [[String: Any]] = []
            for name in tables {
                guard let found = state.tables[name] else { continue }
                for index in [nil] + indexNames(found).map(Optional.some) {
                    let entry = insights(name, index: index, state: state, withRules: false)
                    if entry["ContributorInsightsStatus"] as? String != "DISABLED" { summaries.append(entry) }
                }
            }
            return reply(["ContributorInsightsSummaries": summaries])
        case "UpdateContributorInsights":
            guard state.tables[table] != nil else { return notFound(table) }
            let index = request["IndexName"] as? String
            let enable = request["ContributorInsightsAction"] as? String == "ENABLE"
            let mode = request["ContributorInsightsMode"] as? String ?? "ACCESSED_AND_THROTTLED_KEYS"
            let key = insightsKey(table, index)
            state.areaState[key] = (enable ? "ENABLING|" : "DISABLING|") + mode
            settle(after: 0.5) { state in state.areaState[key] = (enable ? "ENABLED|" : "DISABLED|") + mode }
            var answer: [String: Any] = ["TableName": table, "ContributorInsightsStatus": enable ? "ENABLING" : "DISABLING", "ContributorInsightsMode": mode]
            if let index { answer["IndexName"] = index }
            return reply(answer)
        case "DescribeGlobalTable":
            let name = request["GlobalTableName"] as? String ?? ""
            guard state.areaState["ops.legacy.\(name)"] == "1" else {
                return error("GlobalTableNotFoundException", "Global table not found: Global table with name: '\(name)' does not exist.")
            }
            return reply(["GlobalTableDescription": [
                "GlobalTableName": name, "GlobalTableArn": "arn:aws:dynamodb::\(accountID):global-table/\(name)", "GlobalTableStatus": "ACTIVE",
                "CreationDateTime": SampleDynamoDBTables.created,
                "ReplicationGroup": [["RegionName": region], ["RegionName": "us-east-1"]],
            ]])
        case "UpdateTable":
            guard let updates = request["ReplicaUpdates"] as? [[String: Any]] else { return nil }
            return replicaUpdates(table, updates, state: &state)
        case "DescribeKinesisStreamingDestination":
            guard state.tables[table] != nil else { return notFound(table) }
            return reply(["TableName": table, "KinesisDataStreamDestinations": destinations(table, state)])
        case "EnableKinesisStreamingDestination", "DisableKinesisStreamingDestination", "UpdateKinesisStreamingDestination":
            return kinesisDestinationChange(operation, table, request, state: &state)
        default:
            return nil
        }
    }

    private static func notFound(_ table: String) -> Data {
        error("ResourceNotFoundException", "Requested resource not found: Table: \(table) not found")
    }

    private static func indexNames(_ table: SampleDynamoDBTable) -> [String] {
        (table.description["GlobalSecondaryIndexes"] as? [[String: Any]] ?? []).compactMap { $0["IndexName"] as? String }
    }

    /// Changes the account's state after `seconds`, as AWS finishes a change after its reply.
    private static func settle(after seconds: Double, _ change: @escaping @Sendable (inout SampleDynamoDBState) -> Void) {
        Task.detached {
            try? await Task.sleep(for: .seconds(seconds))
            account.withState { change(&$0) }
        }
    }

    // MARK: Contributor Insights

    private static func insightsKey(_ table: String, _ index: String?) -> String {
        "ops.insights.\(table)" + (index.map { ".\($0)" } ?? "")
    }

    /// "STATUS|MODE": `orders` is on from the start.
    private static func insightsState(_ table: String, _ index: String?, _ state: SampleDynamoDBState) -> (status: String, mode: String) {
        let text = state.areaState[insightsKey(table, index)] ?? (table == "orders" && index == nil ? "ENABLED|ACCESSED_AND_THROTTLED_KEYS" : "DISABLED|")
        let parts = text.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        return (parts[0], parts.count > 1 ? parts[1] : "")
    }

    private static func insights(_ table: String, index: String?, state: SampleDynamoDBState, withRules: Bool) -> [String: Any] {
        let (status, mode) = insightsState(table, index, state)
        var entry: [String: Any] = ["TableName": table, "ContributorInsightsStatus": status]
        if let index { entry["IndexName"] = index }
        if !mode.isEmpty, status != "DISABLED" { entry["ContributorInsightsMode"] = mode }
        if withRules {
            entry["LastUpdateDateTime"] = SampleDynamoDBTables.created
            if status == "ENABLED" {
                let hasSort = ((state.tables[table]?.description["KeySchema"] as? [[String: Any]]) ?? []).count > 1
                var kinds = mode == "THROTTLED_KEYS" ? ["PKT"] : ["PKC", "PKT"]
                if hasSort { kinds += mode == "THROTTLED_KEYS" ? ["SKT"] : ["SKC", "SKT"] }
                let name = table + (index.map { "-\($0)" } ?? "")
                entry["ContributorInsightsRuleList"] = kinds.map { "DynamoDBContributorInsights-\($0)-\(name)-1780304400000" }
            } else {
                entry["ContributorInsightsRuleList"] = [String]()
            }
        }
        return entry
    }

    // MARK: Global tables

    private static func replicaUpdates(_ table: String, _ updates: [[String: Any]], state: inout SampleDynamoDBState) -> Data {
        guard var found = state.tables[table] else { return notFound(table) }
        var description = found.description
        guard description["TableStatus"] as? String == "ACTIVE" else {
            return error("ResourceInUseException", "Attempt to change a resource which is still in use: Table is being updated: \(table)")
        }
        var replicas = description["Replicas"] as? [[String: Any]] ?? []
        if replicas.contains(where: { ($0["ReplicaStatus"] as? String) != "ACTIVE" }) {
            return error("ResourceInUseException", "Attempt to change a resource which is still in use: Replica is being updated: \(table)")
        }
        for update in updates {
            if let create = update["Create"] as? [String: Any] {
                let region = create["RegionName"] as? String ?? ""
                if (description["BillingModeSummary"] as? [String: Any])?["BillingMode"] as? String == "PROVISIONED" {
                    return validation("Table write capacity should either be Pay-Per-Request or AutoScaled.")
                }
                if region == SampleDynamoDB.region || replicas.contains(where: { $0["RegionName"] as? String == region }) {
                    return validation("Failed to create a the new replica of table with name: '\(table)' because one or more replicas already existed as tables.")
                }
                if replicas.isEmpty { replicas.append(["RegionName": SampleDynamoDB.region, "ReplicaStatus": "ACTIVE"]) }
                var replica = replicaSettings(create, region: region)
                replica["ReplicaStatus"] = "CREATING"
                replica["ReplicaStatusPercentProgress"] = "0"
                replicas.append(replica)
            } else if let change = update["Update"] as? [String: Any] {
                let region = change["RegionName"] as? String ?? ""
                guard let place = replicas.firstIndex(where: { $0["RegionName"] as? String == region }) else {
                    return validation("Update global table operation failed: Replica in region \(region) does not exist.")
                }
                var replica = replicaSettings(change, region: region)
                replica["ReplicaStatus"] = "UPDATING"
                replicas[place] = replica
            } else if let delete = update["Delete"] as? [String: Any] {
                let region = delete["RegionName"] as? String ?? ""
                guard let place = replicas.firstIndex(where: { $0["RegionName"] as? String == region }), region != SampleDynamoDB.region else {
                    return validation("Update global table operation failed: Replica in region \(region) does not exist.")
                }
                replicas[place]["ReplicaStatus"] = "DELETING"
            }
        }
        description["Replicas"] = replicas
        description["GlobalTableVersion"] = "2019.11.21"
        description["TableStatus"] = "UPDATING"
        found.description = description
        state.tables[table] = found
        settle(after: 0.6) { state in
            guard var settled = state.tables[table] else { return }
            var replicas = (settled.description["Replicas"] as? [[String: Any]] ?? []).filter { $0["ReplicaStatus"] as? String != "DELETING" }
            for place in replicas.indices {
                replicas[place]["ReplicaStatus"] = "ACTIVE"
                replicas[place]["ReplicaStatusPercentProgress"] = nil
            }
            if replicas.count <= 1 {
                settled.description["Replicas"] = nil
                settled.description["GlobalTableVersion"] = nil
            } else {
                settled.description["Replicas"] = replicas
            }
            settled.description["TableStatus"] = "ACTIVE"
            state.tables[table] = settled
        }
        return reply(["TableDescription": found.describe()])
    }

    /// A replica's description from a Create or Update: its region and the settings it overrides.
    private static func replicaSettings(_ change: [String: Any], region: String) -> [String: Any] {
        var replica: [String: Any] = ["RegionName": region]
        if let key = change["KMSMasterKeyId"] as? String { replica["KMSMasterKeyId"] = key }
        if let read = change["ProvisionedThroughputOverride"] { replica["ProvisionedThroughputOverride"] = read }
        if let read = change["OnDemandThroughputOverride"] { replica["OnDemandThroughputOverride"] = read }
        if let indexes = change["GlobalSecondaryIndexes"] { replica["GlobalSecondaryIndexes"] = indexes }
        if let tableClass = change["TableClassOverride"] as? String { replica["ReplicaTableClassSummary"] = ["TableClass": tableClass] }
        return replica
    }

    // MARK: CloudWatch

    private static func cloudWatchAnswer(_ operation: String, _ request: [String: Any], state: inout SampleDynamoDBState) -> Data? {
        switch operation {
        case "ListMetrics":
            let filters = request["Dimensions"] as? [[String: Any]] ?? []
            let table = filters.first { $0["Name"] as? String == "TableName" }?["Value"] as? String
            let tables = table.map { [$0] } ?? state.tableNames
            return reply(["Metrics": tables.flatMap { metrics(of: $0, state: state) }])
        case "GetMetricData":
            let queries = request["MetricDataQueries"] as? [[String: Any]] ?? []
            let start = (request["StartTime"] as? Double) ?? 0
            let end = (request["EndTime"] as? Double) ?? 0
            state.areaState["ops.metricsAsked", default: "0"] = String((Int(state.areaState["ops.metricsAsked"] ?? "0") ?? 0) + 1)
            return reply(["MetricDataResults": queries.map { metricResult($0, start: start, end: end) }, "Messages": [Any]()])
        case "GetInsightRuleReport":
            return reply(insightReport(request["RuleName"] as? String ?? "", start: request["StartTime"] as? Double ?? 0, end: request["EndTime"] as? Double ?? 0,
                                       period: request["Period"] as? Double ?? 60))
        default:
            return nil
        }
    }

    private static func metric(_ name: String, _ dimensions: [(String, String)]) -> [String: Any] {
        ["Namespace": "AWS/DynamoDB", "MetricName": name, "Dimensions": dimensions.map { ["Name": $0.0, "Value": $0.1] }]
    }

    /// The metrics a table had data for: what any table publishes, by operation, and its indexes', provisioned
    /// capacity's and replicas' own.
    private static func metrics(of table: String, state: SampleDynamoDBState) -> [[String: Any]] {
        guard let found = state.tables[table] else { return [] }
        let base = [("TableName", table)]
        var list = ["ConsumedReadCapacityUnits", "ConsumedWriteCapacityUnits", "ReadThrottleEvents", "ConditionalCheckFailedRequests"].map { metric($0, base) }
        for operation in ["GetItem", "Query", "Scan", "PutItem"] {
            list.append(metric("SuccessfulRequestLatency", base + [("Operation", operation)]))
        }
        for operation in ["Query", "Scan"] { list.append(metric("ReturnedItemCount", base + [("Operation", operation)])) }
        if (found.description["BillingModeSummary"] as? [String: Any])?["BillingMode"] as? String == "PROVISIONED" {
            list += ["ProvisionedReadCapacityUnits", "ProvisionedWriteCapacityUnits"].map { metric($0, base) }
        }
        for index in indexNames(found) {
            list += ["ConsumedReadCapacityUnits", "ConsumedWriteCapacityUnits"].map { metric($0, base + [("GlobalSecondaryIndexName", index)]) }
        }
        for replica in found.description["Replicas"] as? [[String: Any]] ?? [] {
            guard let region = replica["RegionName"] as? String, region != SampleDynamoDB.region else { continue }
            list.append(metric("ReplicationLatency", base + [("ReceivingRegion", region)]))
        }
        return list
    }

    /// One query's points from the time: smooth for capacity and latency, a throttle in one period of 37 (and none
    /// published otherwise, as CloudWatch does), nothing for metrics the account never had.
    private static func metricResult(_ query: [String: Any], start: Double, end: Double) -> [String: Any] {
        let id = query["Id"] as? String ?? ""
        let stat = query["MetricStat"] as? [String: Any] ?? [:]
        let name = (stat["Metric"] as? [String: Any])?["MetricName"] as? String ?? ""
        let statistic = stat["Stat"] as? String ?? "Sum"
        let period = max((stat["Period"] as? Double) ?? 60, 60)
        var times: [Double] = []
        var values: [Double] = []
        var time = (start / period).rounded(.down) * period
        while time < end {
            let wave = sin(time / 1800)
            let minute = Int(time / 60)
            let value: Double? = switch name {
            case "ConsumedReadCapacityUnits": (2.5 + wave) * period
            case "ConsumedWriteCapacityUnits": (1.2 + wave * 0.5) * period
            case "ProvisionedReadCapacityUnits", "ProvisionedWriteCapacityUnits": 5
            case "ReadThrottleEvents": minute % 37 == 0 ? 3 : nil
            case "ConditionalCheckFailedRequests": minute % 23 == 0 ? 1 : nil
            case "SuccessfulRequestLatency": (statistic == "p99" || statistic == "Maximum" ? 14 : 4) + wave * 1.5
            case "ReturnedItemCount": (6 + wave * 3) * period / 60
            case "ReplicationLatency": 720 + wave * 120
            default: nil
            }
            if let value {
                times.append(time)
                values.append(value)
            }
            time += period
        }
        return ["Id": id, "Label": query["Label"] as? String ?? name, "Timestamps": times, "Values": values, "StatusCode": "Complete"]
    }

    private static func insightReport(_ rule: String, start: Double, end: Double, period: Double) -> [String: Any] {
        let kind = rule.split(separator: "-").dropFirst().first.map(String.init) ?? "PKC"
        let keys: [([String], Double)] = switch kind {
        case "PKC": [(["c-100"], 420), (["c-101"], 260), (["c-103"], 95)]
        case "SKC": [(["c-100", "2026-05-20T08:01:00Z"], 300), (["c-101", "2026-04-11T16:40:00Z"], 140)]
        case "PKT": [(["c-100"], 4)]
        default: [(["c-100", "2026-05-20T08:01:00Z"], 3)]
        }
        let labels = kind.hasPrefix("S") ? ["PartitionKey", "SortKey"] : ["PartitionKey"]
        let last = (end / period).rounded(.down) * period - period
        return [
            "KeyLabels": labels, "AggregationStatistic": "Sum", "AggregateValue": keys.map(\.1).reduce(0, +), "ApproximateUniqueCount": keys.count,
            "Contributors": keys.map { key in
                ["Keys": key.0, "ApproximateAggregateValue": key.1, "Datapoints": [["Timestamp": max(last, start), "ApproximateValue": key.1]]]
            },
            "MetricDatapoints": [["Timestamp": max(last, start), "Sum": keys.map(\.1).reduce(0, +)]],
        ]
    }

    // MARK: DynamoDB Streams

    /// The `events` stream's shards: the parent, closed, and its open child.
    static let parentShard = "shardId-00000001780304400000-5d0c2b1e"
    static let childShard = "shardId-00000001780318800000-7a43f001"

    private static var eventsStreamARN: String { tableARN("events") + "/stream/2026-06-01T09:00:00.000" }

    private static func streamsAnswer(_ operation: String, _ request: [String: Any], state: SampleDynamoDBState) -> Data? {
        switch operation {
        case "ListStreams":
            let table = request["TableName"] as? String
            guard table == nil || table == "events" else { return reply(["Streams": [Any]()]) }
            return reply(["Streams": [["StreamArn": eventsStreamARN, "TableName": "events", "StreamLabel": "2026-06-01T09:00:00.000"]]])
        case "DescribeStream":
            guard request["StreamArn"] as? String == eventsStreamARN else { return streamNotFound(request["StreamArn"] as? String ?? "") }
            let parent: [String: Any] = ["ShardId": parentShard, "SequenceNumberRange": ["StartingSequenceNumber": "100000000000000000001",
                                                                                         "EndingSequenceNumber": "100000000000000000099"]]
            let child: [String: Any] = ["ShardId": childShard, "ParentShardId": parentShard,
                                        "SequenceNumberRange": ["StartingSequenceNumber": "200000000000000000001"]]
            var shards = [parent, child]
            if let filter = request["ShardFilter"] as? [String: Any], filter["Type"] as? String == "CHILD_SHARDS" {
                shards = filter["ShardId"] as? String == parentShard ? [child] : []
            }
            return reply(["StreamDescription": [
                "StreamArn": eventsStreamARN, "StreamLabel": "2026-06-01T09:00:00.000", "StreamStatus": "ENABLED", "StreamViewType": "NEW_AND_OLD_IMAGES",
                "CreationRequestDateTime": SampleDynamoDBTables.created, "TableName": "events",
                "KeySchema": [["AttributeName": "deviceId", "KeyType": "HASH"], ["AttributeName": "ts", "KeyType": "RANGE"]], "Shards": shards,
            ]])
        case "GetShardIterator":
            guard request["StreamArn"] as? String == eventsStreamARN else { return streamNotFound(request["StreamArn"] as? String ?? "") }
            let shard = request["ShardId"] as? String ?? ""
            guard shard == parentShard || shard == childShard else {
                return error("ResourceNotFoundException", "Requested resource not found: Shard does not exist")
            }
            let records = streamRecords(shard, state)
            let type = request["ShardIteratorType"] as? String ?? "TRIM_HORIZON"
            let sequence = request["SequenceNumber"] as? String ?? ""
            let position: Int = switch type {
            case "LATEST": records.count
            case "AT_SEQUENCE_NUMBER": records.firstIndex { $0.sequence == sequence } ?? records.count
            case "AFTER_SEQUENCE_NUMBER": (records.firstIndex { $0.sequence == sequence } ?? records.count - 1) + 1
            default: 0
            }
            return reply(["ShardIterator": "sample|\(shard)|\(position)"])
        case "GetRecords":
            let parts = (request["ShardIterator"] as? String ?? "").split(separator: "|").map(String.init)
            guard parts.count == 3, parts[0] == "sample", let position = Int(parts[2]) else {
                return error("ValidationException", "Invalid ShardIterator")
            }
            let shard = parts[1]
            let records = streamRecords(shard, state)
            let limit = request["Limit"] as? Int ?? 1000
            let page = Array(records.dropFirst(position).prefix(limit))
            let next = position + page.count
            var answer: [String: Any] = ["Records": page.map(\.json)]
            // The parent is closed: once read to its end, it gives no next iterator.
            if shard == childShard || next < records.count { answer["NextShardIterator"] = "sample|\(shard)|\(next)" }
            return reply(answer)
        default:
            return nil
        }
    }

    private static func streamNotFound(_ arn: String) -> Data {
        error("ResourceNotFoundException", "Requested resource not found: Stream: \(arn) not found")
    }

    struct StreamRecord {
        var sequence: String
        var json: [String: Any]
    }

    /// The parent shard's INSERTs of the five events, then the child's MODIFY and deletion by time to live, and any
    /// `ops.stream.more` adds (a count of further MODIFYs).
    static func streamRecords(_ shard: String, _ state: SampleDynamoDBState) -> [StreamRecord] {
        func record(_ name: String, _ sequence: String, _ keys: [String: Any], new: [String: Any]?, old: [String: Any]?, ttl: Bool = false,
                    at time: Double) -> StreamRecord {
            var change: [String: Any] = ["ApproximateCreationDateTime": time, "Keys": keys, "SequenceNumber": sequence, "SizeBytes": 64,
                                         "StreamViewType": "NEW_AND_OLD_IMAGES"]
            if let new { change["NewImage"] = new }
            if let old { change["OldImage"] = old }
            var json: [String: Any] = ["eventID": "e" + sequence.suffix(6), "eventName": name, "eventVersion": "1.1", "eventSource": "aws:dynamodb",
                                       "awsRegion": region, "dynamodb": change]
            if ttl { json["userIdentity"] = ["type": "Service", "principalId": "dynamodb.amazonaws.com"] }
            return StreamRecord(sequence: sequence, json: json)
        }
        func keys(_ item: [String: Any]) -> [String: Any] { ["deviceId": item["deviceId"] as Any, "ts": item["ts"] as Any] }
        let items = SampleDynamoDBTables.events.items
        if shard == parentShard {
            return items.enumerated().map { place, item in
                record("INSERT", String(format: "1000000000000000000%02d", place + 1), keys(item), new: item, old: nil,
                       at: SampleDynamoDBTables.created + Double(place * 60))
            }
        }
        var fed = items[1]
        fed["kind"] = ["S": "refilled"]
        var records = [
            record("MODIFY", "200000000000000000001", keys(items[1]), new: fed, old: items[1], at: SampleDynamoDBTables.created + 3600),
            record("REMOVE", "200000000000000000002", keys(items[2]), new: nil, old: items[2], ttl: true, at: SampleDynamoDBTables.created + 7200),
        ]
        let more = Int(state.areaState["ops.stream.more"] ?? "0") ?? 0
        for extra in 0..<more {
            var item = items[4]
            item["kind"] = ["S": "walk \(extra + 2)"]
            records.append(record("MODIFY", String(format: "2000000000000000000%02d", extra + 3), keys(item), new: item, old: items[4],
                                  at: SampleDynamoDBTables.created + 10800 + Double(extra * 60)))
        }
        return records
    }

    // MARK: Kinesis

    private static func kinesisStreamsAnswer(_ operation: String, _ request: [String: Any]) -> Data? {
        let streams: [[String: Any]] = [
            ["StreamName": "orders-changes", "StreamARN": "arn:aws:kinesis:\(region):\(accountID):stream/orders-changes", "StreamStatus": "ACTIVE",
             "StreamModeDetails": ["StreamMode": "ON_DEMAND"], "StreamCreationTimestamp": SampleDynamoDBTables.created],
            ["StreamName": "audit-trail", "StreamARN": "arn:aws:kinesis:\(region):\(accountID):stream/audit-trail", "StreamStatus": "ACTIVE",
             "StreamModeDetails": ["StreamMode": "PROVISIONED"], "StreamCreationTimestamp": SampleDynamoDBTables.created],
        ]
        switch operation {
        case "ListStreams":
            return reply(["StreamNames": streams.map { $0["StreamName"] as Any }, "HasMoreStreams": false, "StreamSummaries": streams])
        case "DescribeStreamSummary":
            guard let stream = streams.first(where: { $0["StreamARN"] as? String == request["StreamARN"] as? String }) else {
                return reply(["__type": "ResourceNotFoundException", "message": "Stream not found"])
            }
            var summary = stream
            summary["RetentionPeriodHours"] = 24
            summary["OpenShardCount"] = 2
            summary["ConsumerCount"] = 0
            summary["EncryptionType"] = "NONE"
            return reply(["StreamDescriptionSummary": summary])
        default:
            return nil
        }
    }

    /// A table's destinations, kept as "arn|status|precision" lines.
    private static func destinations(_ table: String, _ state: SampleDynamoDBState) -> [[String: Any]] {
        (state.areaState["ops.kinesis.\(table)"] ?? "").split(separator: "\n").map { line in
            let parts = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            return ["StreamArn": parts[0], "DestinationStatus": parts[1], "ApproximateCreationDateTimePrecision": parts.count > 2 ? parts[2] : "MILLISECOND"]
        }
    }

    private static func setDestination(_ table: String, _ arn: String, status: String, precision: String, in state: inout SampleDynamoDBState) {
        var lines = (state.areaState["ops.kinesis.\(table)"] ?? "").split(separator: "\n").map(String.init).filter { !$0.hasPrefix(arn + "|") }
        lines.append("\(arn)|\(status)|\(precision)")
        state.areaState["ops.kinesis.\(table)"] = lines.joined(separator: "\n")
    }

    private static func kinesisDestinationChange(_ operation: String, _ table: String, _ request: [String: Any], state: inout SampleDynamoDBState) -> Data {
        guard state.tables[table] != nil else { return notFound(table) }
        let arn = request["StreamArn"] as? String ?? ""
        let current = destinations(table, state).first { $0["StreamArn"] as? String == arn }
        let status = current?["DestinationStatus"] as? String
        let precision = current?["ApproximateCreationDateTimePrecision"] as? String ?? "MILLISECOND"
        switch operation {
        case "EnableKinesisStreamingDestination":
            guard arn.hasPrefix("arn:aws:kinesis:\(region):\(accountID):stream/") else {
                return validation("Kinesis stream \(arn) does not exist or is not in the same account and region as the table.")
            }
            if status == "ACTIVE" || status == "ENABLING" { return validation("Table is already streaming to the destination: \(arn)") }
            let chosen = ((request["EnableKinesisStreamingConfiguration"] as? [String: Any])?["ApproximateCreationDateTimePrecision"] as? String) ?? "MILLISECOND"
            setDestination(table, arn, status: "ENABLING", precision: chosen, in: &state)
            settle(after: 0.5) { setDestination(table, arn, status: "ACTIVE", precision: chosen, in: &$0) }
            return reply(["TableName": table, "StreamArn": arn, "DestinationStatus": "ENABLING"])
        case "DisableKinesisStreamingDestination":
            guard status == "ACTIVE" else { return validation("Table is not streaming to the destination: \(arn)") }
            setDestination(table, arn, status: "DISABLING", precision: precision, in: &state)
            settle(after: 0.5) { setDestination(table, arn, status: "DISABLED", precision: precision, in: &$0) }
            return reply(["TableName": table, "StreamArn": arn, "DestinationStatus": "DISABLING"])
        default:
            guard status == "ACTIVE" else { return validation("Table is not streaming to the destination: \(arn)") }
            let chosen = ((request["UpdateKinesisStreamingConfiguration"] as? [String: Any])?["ApproximateCreationDateTimePrecision"] as? String) ?? precision
            setDestination(table, arn, status: "UPDATING", precision: chosen, in: &state)
            settle(after: 0.5) { setDestination(table, arn, status: "ACTIVE", precision: chosen, in: &$0) }
            return reply(["TableName": table, "StreamArn": arn, "DestinationStatus": "UPDATING"])
        }
    }
}
#endif
