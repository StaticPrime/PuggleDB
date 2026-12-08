import Foundation

/// The metrics DynamoDB sends Amazon CloudWatch in the AWS/DynamoDB namespace, recorded from the requests the front
/// answers, by the minute, for the CloudWatch API to read back.
///
/// From each answered request: the read and write capacity it consumed, by table and global secondary index (from the
/// `INDEXES` capacity the front asks DynamoDB local for); its latency; the items a Query or Scan returned; the records
/// and bytes a Streams GetRecords returned; and its throttling, conditional check failures, user errors (account-wide)
/// and system errors. Provisioned capacity is read from the table's description when it's asked for.
package enum DynamoDBStandInMetrics {
    /// One dimension of a metric.
    package struct Dimension: Sendable, Hashable, Comparable {
        package var name: String
        package var value: String

        package init(_ name: String, _ value: String) {
            self.name = name
            self.value = value
        }

        package static func < (lhs: Dimension, rhs: Dimension) -> Bool {
            (lhs.name, lhs.value) < (rhs.name, rhs.value)
        }
    }

    /// One metric of one account in one region: its namespace, name and dimensions (in name order).
    package struct Key: Sendable, Hashable {
        package var account: String
        package var region: String
        package var namespace = "AWS/DynamoDB"
        package var name: String
        package var dimensions: [Dimension]

        package init(account: String, region: String, name: String, dimensions: [Dimension]) {
            self.account = account
            self.region = region
            self.name = name
            self.dimensions = dimensions.sorted()
        }
    }

    /// The values a metric got in one stretch of time.
    package struct Stats: Sendable, Equatable {
        package var sum: Double = 0
        package var count: Double = 0
        package var minimum = Double.infinity
        package var maximum = -Double.infinity
        /// The values themselves, for percentiles: the first 4,096.
        package var samples: [Double] = []

        package init() {}

        package mutating func add(_ value: Double) {
            sum += value
            count += 1
            minimum = min(minimum, value)
            maximum = max(maximum, value)
            if samples.count < 4096 { samples.append(value) }
        }

        package mutating func merge(_ other: Stats) {
            sum += other.sum
            count += other.count
            minimum = min(minimum, other.minimum)
            maximum = max(maximum, other.maximum)
            samples += other.samples.prefix(max(0, 4096 - samples.count))
        }

        /// Whether `stat` is a statistic the stand-in computes: Sum, Average, Minimum, Maximum, SampleCount, or pNN.
        package static func isKnown(_ stat: String) -> Bool {
            if ["Sum", "Average", "Minimum", "Maximum", "SampleCount"].contains(stat) { return true }
            guard stat.hasPrefix("p"), let rank = Double(stat.dropFirst()) else { return false }
            return (0...100).contains(rank)
        }

        /// The statistic CloudWatch names `stat`: Sum, Average, Minimum, Maximum, SampleCount, or a percentile pNN
        /// (pNN.NN); nil for one the stand-in doesn't compute.
        package func value(of stat: String) -> Double? {
            switch stat {
            case "Sum": return sum
            case "Average": return count > 0 ? sum / count : nil
            case "Minimum": return minimum
            case "Maximum": return maximum
            case "SampleCount": return count
            default:
                guard stat.hasPrefix("p"), let rank = Double(stat.dropFirst()), (0...100).contains(rank), !samples.isEmpty else { return nil }
                let sorted = samples.sorted()
                let index = Int((rank / 100 * Double(sorted.count)).rounded(.up)) - 1
                return sorted[min(max(index, 0), sorted.count - 1)]
            }
        }
    }

    /// Each metric's unit, as the metrics page gives it.
    package static let units: [String: String] = [
        "ConsumedReadCapacityUnits": "Count", "ConsumedWriteCapacityUnits": "Count", "ProvisionedReadCapacityUnits": "Count",
        "ProvisionedWriteCapacityUnits": "Count", "SuccessfulRequestLatency": "Milliseconds", "ReturnedItemCount": "Count",
        "ReturnedRecordsCount": "Count", "ReturnedBytes": "Bytes", "ThrottledRequests": "Count", "ReadThrottleEvents": "Count",
        "WriteThrottleEvents": "Count", "ConditionalCheckFailedRequests": "Count", "UserErrors": "Count", "SystemErrors": "Count",
        "ReplicationLatency": "Milliseconds",
    ]

    /// The operations whose requests make metrics, and whether each reads (true) or writes (false).
    static let reads: [String: Bool] = [
        "GetItem": true, "Query": true, "Scan": true, "BatchGetItem": true, "TransactGetItems": true, "GetRecords": true,
        "PutItem": false, "UpdateItem": false, "DeleteItem": false, "BatchWriteItem": false, "TransactWriteItems": false,
    ]
    /// The PartiQL operations, whose reads and writes follow their statements.
    static let partiQL: Set<String> = ["ExecuteStatement", "BatchExecuteStatement", "ExecuteTransaction"]

    // MARK: Recording

    /// Notes when a request reached the front.
    static func started(_ call: DynamoDBStandInCall) {
        let instant = ContinuousClock.now
        call.front.replication.withStorage { storage in
            // A request whose answer never reached the observers leaves its start behind; keep the table small.
            if storage.started.count >= 10_000 { storage.started.removeAll() }
            storage.started[call.requestID] = instant
        }
    }

    /// Adds `value` to a metric at the area's time now.
    package static func add(_ value: Double, _ name: String, _ dimensions: [Dimension], account: String, region: String, front: DynamoDBStandInFront) {
        let state = front.replication
        let minute = Int64((state.now.timeIntervalSince1970 / 60).rounded(.down)) * 60
        let key = Key(account: account, region: region, name: name, dimensions: dimensions)
        state.withStorage { storage in
            storage.metrics[key, default: [:]][minute, default: Stats()].add(value)
        }
    }

    /// Records what an answered request tells CloudWatch.
    static func record(_ call: DynamoDBStandInCall, status: Int, body: Data) async {
        let front = call.front
        let began = front.replication.withStorage { $0.started.removeValue(forKey: call.requestID) }
        let operation = call.operation
        let verb = partiQL.contains(operation) ? Self.verb(call.body) : nil
        let isDataPlane = reads[operation] != nil || verb != nil
        let isRead = reads[operation] ?? (verb == "PartiQLSelect")
        let reply = DynamoDBStandInJSON(data: body) ?? [:]
        let stream = operation == "GetRecords" ? call.body["ShardIterator"]?.string.flatMap(Self.stream(inIterator:)) : nil
        let tables = stream.map { [$0.table] } ?? Self.tables(call, verb: verb)
        func add(_ value: Double, _ name: String, _ dimensions: [Dimension]) {
            Self.add(value, name, dimensions, account: call.account, region: call.region, front: front)
        }
        func perOperation(_ table: String) -> [Dimension] {
            var dimensions = [Dimension("TableName", table), Dimension("Operation", operation)]
            if let verb { dimensions.append(Dimension("Verb", verb)) }
            return dimensions
        }
        guard status == 200 else {
            let code = reply["__type"]?.string.map { String($0.split(separator: "#").last ?? "") } ?? ""
            if isDataPlane, ["ProvisionedThroughputExceededException", "ThrottlingException", "RequestLimitExceeded"].contains(code) {
                for table in tables {
                    add(1, "ThrottledRequests", perOperation(table))
                    add(1, isRead ? "ReadThrottleEvents" : "WriteThrottleEvents", [Dimension("TableName", table)])
                }
            } else if isDataPlane, code == "ConditionalCheckFailedException" {
                for table in tables {
                    add(1, "ConditionalCheckFailedRequests", [Dimension("TableName", table)])
                }
            } else if status >= 500 {
                for table in tables {
                    add(1, "SystemErrors", perOperation(table))
                }
            } else {
                add(1, "UserErrors", [])
            }
            return
        }
        guard isDataPlane else { return }
        if let began {
            let elapsed = (ContinuousClock.now - began).components
            let milliseconds = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
            for table in tables {
                add(milliseconds, "SuccessfulRequestLatency", perOperation(table))
            }
        }
        consumed(reply["ConsumedCapacity"], isRead: isRead) { value, name, dimensions in add(value, name, dimensions) }
        if operation == "Query" || operation == "Scan", let table = tables.first {
            add(Double(reply["Count"]?.int ?? 0), "ReturnedItemCount", perOperation(table))
        }
        if let stream {
            let dimensions = [Dimension("TableName", stream.table), Dimension("Operation", "GetRecords"), Dimension("StreamLabel", stream.label)]
            add(Double(reply["Records"]?.array?.count ?? 0), "ReturnedRecordsCount", dimensions)
            add(Double(body.count), "ReturnedBytes", dimensions)
        }
    }

    /// The table and stream label a shard iterator is for: DynamoDB local's iterators carry the stream's ARN.
    static func stream(inIterator iterator: String) -> (table: String, label: String)? {
        guard let match = iterator.firstMatch(of: /table\/([A-Za-z0-9_.\-]+)\/stream\/([0-9T:.\-]+)/) else { return nil }
        return (String(match.output.1), String(match.output.2))
    }

    /// Hands `add` each table's and global secondary index's share of `capacity` (one ConsumedCapacity or a list):
    /// a table's local secondary indexes count toward it, and each global secondary index has its own.
    static func consumed(_ capacity: DynamoDBStandInJSON?, isRead: Bool, _ add: (Double, String, [Dimension]) -> Void) {
        let entries = capacity?.array ?? capacity.map { [$0] } ?? []
        for entry in entries {
            guard let text = entry["TableName"]?.string else { continue }
            let table = DynamoDBStandInRewrite.ARN(text)?.table ?? text
            func split(_ units: DynamoDBStandInJSON?) -> (read: Double, write: Double) {
                let total = number(units?["CapacityUnits"]) ?? 0
                let read = number(units?["ReadCapacityUnits"])
                let write = number(units?["WriteCapacityUnits"])
                if read == nil, write == nil { return isRead ? (total, 0) : (0, total) }
                return (read ?? 0, write ?? 0)
            }
            var own = split(entry["Table"] ?? entry)
            for (_, index) in entry["LocalSecondaryIndexes"]?.object ?? [:] {
                let share = split(index)
                own.read += share.read
                own.write += share.write
            }
            if own.read > 0 { add(own.read, "ConsumedReadCapacityUnits", [Dimension("TableName", table)]) }
            if own.write > 0 { add(own.write, "ConsumedWriteCapacityUnits", [Dimension("TableName", table)]) }
            for (name, index) in entry["GlobalSecondaryIndexes"]?.object ?? [:] {
                let share = split(index)
                let dimensions = [Dimension("TableName", table), Dimension("GlobalSecondaryIndexName", name)]
                if share.read > 0 { add(share.read, "ConsumedReadCapacityUnits", dimensions) }
                if share.write > 0 { add(share.write, "ConsumedWriteCapacityUnits", dimensions) }
            }
        }
    }

    /// The tables a request names: in RequestItems, TransactItems, a PartiQL statement, or TableName.
    static func tables(_ call: DynamoDBStandInCall, verb: String?) -> [String] {
        let body = call.body
        func name(_ text: String) -> String { DynamoDBStandInRewrite.ARN(text)?.table ?? text }
        if let items = body["RequestItems"]?.object { return items.keys.sorted().map(name) }
        if let actions = body["TransactItems"]?.array {
            let names = actions.flatMap { action in (action.object ?? [:]).values.compactMap { $0["TableName"]?.string } }
            return Array(Set(names.map(name))).sorted()
        }
        if verb != nil {
            let statements = [body["Statement"]?.string] + (body["Statements"]?.array ?? body["TransactStatements"]?.array ?? []).map { $0["Statement"]?.string }
            return Array(Set(statements.compactMap { $0.flatMap(table(inStatement:)) })).sorted()
        }
        if let table = DynamoDBStandInRewrite.table(in: body) { return [table] }
        return []
    }

    /// The `Verb` dimension of a PartiQL request: its first statement's kind.
    static func verb(_ body: DynamoDBStandInJSON) -> String? {
        let statement = body["Statement"]?.string ?? (body["Statements"]?.array ?? body["TransactStatements"]?.array)?.first?["Statement"]?.string
        guard let word = statement?.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").first?.uppercased() else { return nil }
        return ["SELECT": "PartiQLSelect", "INSERT": "PartiQLInsert", "UPDATE": "PartiQLUpdate", "DELETE": "PartiQLDelete"][word]
    }

    /// The table a PartiQL statement reads or writes: the name after FROM, INTO or UPDATE, quoted or not.
    static func table(inStatement statement: String) -> String? {
        let words = statement.split(whereSeparator: \.isWhitespace).map(String.init)
        for (index, word) in words.enumerated() where ["FROM", "INTO", "UPDATE"].contains(word.uppercased()) && index + 1 < words.count {
            let name = words[index + 1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'`;"))
            return String(name.split(separator: ".").first ?? Substring(name)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        return nil
    }

    /// A number member as a Double.
    static func number(_ value: DynamoDBStandInJSON?) -> Double? {
        switch value {
        case .number(let text)?, .string(let text)?: Double(text)
        default: nil
        }
    }

    // MARK: Rules

    /// This file's rules.
    static let rules: [DynamoDBStandInRule] = [recorded, capacity, errors]

    static let metricsPage = DynamoDBStandInRules.guidePage("metrics-dimensions")

    /// What's recorded.
    static let recorded = DynamoDBStandInRule(
        "metrics.recorded", sources: [metricsPage],
        summary: "Requests the front answers record AWS/DynamoDB metrics by the minute: ConsumedRead/WriteCapacityUnits (TableName, and "
            + "GlobalSecondaryIndexName), SuccessfulRequestLatency, ThrottledRequests and SystemErrors (TableName, Operation, and Verb for "
            + "PartiQL), ReturnedItemCount (Query, Scan), ReturnedRecordsCount and ReturnedBytes (GetRecords, with StreamLabel), "
            + "Read/WriteThrottleEvents and ConditionalCheckFailedRequests (TableName), and UserErrors (no dimensions). Provisioned"
            + "Read/WriteCapacityUnits are read from the table's description when asked for, the same for every minute since it was made. "
            + "AWS sends metrics a minute or more late; the stand-in has them at once.", runSheet: "q27")

    /// Capacity as DynamoDB local reports it.
    static let capacity = DynamoDBStandInRule(
        "metrics.capacity", sources: [metricsPage, DynamoDBStandInRules.guidePage("read-write-operations")],
        summary: "Consumed capacity is what DynamoDB local reports with ReturnConsumedCapacity INDEXES, which the front asks for on every "
            + "request that reports capacity: a table's local secondary indexes count toward the table, and each global secondary index "
            + "DynamoDB local reports gets its own metric with GlobalSecondaryIndexName. DynamoDB local leaves global secondary indexes "
            + "out of ConsumedCapacity, so against it those metrics stay empty, where AWS records an index's writes and reads.",
        runSheet: "q27")

    /// Which errors count where.
    static let errors = DynamoDBStandInRule(
        "metrics.errors", sources: [metricsPage],
        summary: "A throttled read or write counts in ThrottledRequests and Read/WriteThrottleEvents, a failed condition in "
            + "ConditionalCheckFailedRequests, any other DynamoDB or DynamoDB Streams 400 in UserErrors (no dimensions) and a 500 in "
            + "SystemErrors. GetRecords' metrics are found from the stream ARN in DynamoDB local's shard iterator.", runSheet: "q27")
}
