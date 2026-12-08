@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// Rule areas A2 and A3 over a real DynamoDB local, as a live run runs them: a restore that's CREATING in the registry
/// and then has every item, a replica kept in step through DynamoDB local's own streams, a Kinesis destination's
/// records, Contributor Insights' report and CloudWatch's metrics after real traffic.
@Suite("Live: DynamoDB stand-in protection and replication", .enabled(if: DynamoDBLive.isAvailable), .serialized, .timeLimit(.minutes(3)))
struct DynamoDBStandInAreaLiveTests {
    typealias Support = DynamoDBStandInTestSupport

    /// The front's address and the account's test keys.
    static var front: (url: String, keys: AWSCredentials) {
        (DynamoDBLive.awsURL ?? "", DynamoDBLive.credentials ?? AWSCredentials(accessKeyID: "", secretAccessKey: ""))
    }

    /// Sends `operation` through the front in `region`.
    static func send(_ operation: String, _ body: DynamoDBStandInJSON, region: String = DynamoDBLive.region) async throws -> Support.Reply {
        try await Support.send(front.url, operation, body, credentials: front.keys, region: region)
    }

    /// Sends an action of another service through the front: CloudWatch (JSON 1.0) or Kinesis (JSON 1.1).
    static func service(_ name: String, target: String, _ body: DynamoDBStandInJSON) async throws -> Support.Reply {
        try await Support.send(front.url, target: target, body: body.data, credentials: front.keys, region: DynamoDBLive.region, service: name,
                               signedHost: "\(name).\(DynamoDBLive.region).amazonaws.com")
    }

    /// Waits until `done` holds for what `read` gives, at most `seconds`; returns the last thing read.
    static func poll<T: Sendable>(seconds: Double = 10, _ read: () async throws -> T, until done: (T) -> Bool) async throws -> T {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            let value = try await read()
            if done(value) || Date() > deadline { return value }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    static func item(_ key: String, _ value: Int) -> DynamoDBStandInJSON {
        ["pk": .object(["S": .string(key)]), "plays": .object(["N": .string(String(value))])]
    }

    @Test("A table restored from a backup is CREATING in the registry, so reads are refused, then ACTIVE with every item: catches restores PuggleDB could read before they're done")
    func restore() async throws {
        let table = try await DynamoDBLive.makeTable("backup")
        for index in 0..<3 { _ = try await Self.send("PutItem", ["TableName": .string(table), "Item": Self.item("k\(index)", index)]) }
        let backup = try await Self.send("CreateBackup", ["TableName": .string(table), "BackupName": "puggledb-live"])
        let arn = try #require(backup.json["BackupDetails"]?["BackupArn"]?.string, "\(backup.text)")
        _ = try await DynamoDBLive.control("POST settle", tables: [table])
        let target = DynamoDBLive.tableName("restored")
        let restored = try await Self.send("RestoreTableFromBackup", ["BackupArn": .string(arn), "TargetTableName": .string(target)])
        #expect(restored.json["TableDescription"]?["TableStatus"] == "CREATING", "\(restored.text)")
        let early = try await Self.send("GetItem", ["TableName": .string(target), "Key": ["pk": ["S": "k0"]]])
        #expect(early.code == "ResourceNotFoundException", "\(early.text)")
        _ = try await DynamoDBLive.control("POST settle", tables: [table, target])
        try await DynamoDBLive.waitUntilActive(table: target)
        let scanned = try await Self.send("Scan", ["TableName": .string(target), "ConsistentRead": true])
        #expect(scanned.json["Count"] == 3, "\(scanned.text)")
        _ = try await Self.send("DeleteTable", ["TableName": .string(target)])
        _ = try await Self.send("DeleteTable", ["TableName": .string(table)])
        _ = try await Self.send("DeleteBackup", ["BackupArn": .string(arn)])
    }

    @Test("A replica made with UpdateTable is a table in the other region with every item, DescribeTable in each region shows the other, and writes in either region reach the other through DynamoDB local's streams; a deleted replica's table is gone: catches replication that only works against the test's mini DynamoDB local")
    func replica() async throws {
        let other = try #require(DynamoDBLive.replicaRegions.first)
        let table = try await DynamoDBLive.makeTable("global")
        _ = try await Self.send("PutItem", ["TableName": .string(table), "Item": Self.item("before", 1)])
        let created = try await Self.send("UpdateTable", ["TableName": .string(table), "ReplicaUpdates": [["Create": .object(["RegionName": .string(other)])]]])
        #expect(created.status == 200 && created.json["TableDescription"]?["TableStatus"] == "UPDATING", "\(created.text)")
        _ = try await DynamoDBLive.control("POST settle", tables: [table])
        try await DynamoDBLive.waitUntilActive(table: table, region: other)
        let described = try await Self.send("DescribeTable", ["TableName": .string(table)], region: other)
        #expect(described.json["Table"]?["Replicas"]?.array?.first?["RegionName"]?.string == DynamoDBLive.region, "\(described.text)")
        #expect(described.json["Table"]?["GlobalTableVersion"] == "2019.11.21")
        let copied = try await Self.send("GetItem", ["TableName": .string(table), "Key": ["pk": ["S": "before"]], "ConsistentRead": true], region: other)
        #expect(copied.json["Item"]?["plays"] == ["N": "1"], "\(copied.text)")

        _ = try await Self.send("PutItem", ["TableName": .string(table), "Item": Self.item("east", 2)])
        let east = try await Self.poll({
            try await Self.send("GetItem", ["TableName": .string(table), "Key": ["pk": ["S": "east"]], "ConsistentRead": true], region: other)
        }, until: { $0.json["Item"] != nil })
        #expect(east.json["Item"]?["plays"] == ["N": "2"], "\(east.text)")
        _ = try await Self.send("PutItem", ["TableName": .string(table), "Item": Self.item("west", 3)], region: other)
        _ = try await DynamoDBLive.control("POST replicate", tables: [table])
        let west = try await Self.send("GetItem", ["TableName": .string(table), "Key": ["pk": ["S": "west"]], "ConsistentRead": true])
        #expect(west.json["Item"]?["plays"] == ["N": "3"], "\(west.text)")

        let removed = try await Self.send("UpdateTable", ["TableName": .string(table), "ReplicaUpdates": [["Delete": .object(["RegionName": .string(other)])]]])
        #expect(removed.status == 200, "\(removed.text)")
        _ = try await DynamoDBLive.control("POST settle", tables: [table])
        try await DynamoDBLive.waitUntilGone(table: table, region: other)
        let regional = try await Self.send("DescribeTable", ["TableName": .string(table)])
        #expect(regional.json["Table"]?["Replicas"] == nil)
        _ = try await Self.send("DeleteTable", ["TableName": .string(table)])
    }

    @Test("A Kinesis destination writes DynamoDB local's changes to puggledb-changes, Contributor Insights reports the key read most, and CloudWatch has the table's consumed write capacity: catches the A3 services working only against the mini DynamoDB local")
    func streamingAndMetrics() async throws {
        let account = try #require(DynamoDBLive.account)
        let table = try await DynamoDBLive.makeTable("kinesis")
        let stream = "arn:aws:kinesis:\(DynamoDBLive.region):\(account):stream/puggledb-changes"
        let enabled = try await Self.send("EnableKinesisStreamingDestination", ["TableName": .string(table), "StreamArn": .string(stream)])
        #expect(enabled.json["DestinationStatus"] == "ENABLING", "\(enabled.text)")
        let insights = try await Self.send("UpdateContributorInsights", ["TableName": .string(table), "ContributorInsightsAction": "ENABLE"])
        #expect(insights.json["ContributorInsightsStatus"] == "ENABLING", "\(insights.text)")
        _ = try await DynamoDBLive.control("POST settle", tables: [table])
        let start = Date().addingTimeInterval(-120)
        _ = try await Self.send("PutItem", ["TableName": .string(table), "Item": Self.item("hot", 1)])
        _ = try await Self.send("PutItem", ["TableName": .string(table), "Item": Self.item("hot", 2)])
        for _ in 0..<3 { _ = try await Self.send("GetItem", ["TableName": .string(table), "Key": ["pk": ["S": "hot"]]]) }
        _ = try await Self.send("PutItem", ["TableName": .string(table), "Item": Self.item("cold", 1)])

        let iterator = try await Self.service("kinesis", target: "Kinesis_20131202.GetShardIterator", [
            "StreamARN": .string(stream), "ShardId": "shardId-000000000000", "ShardIteratorType": "TRIM_HORIZON",
        ])
        let page = try await Self.service("kinesis", target: "Kinesis_20131202.GetRecords", ["ShardIterator": iterator.json["ShardIterator"] ?? .null])
        let records = (page.json["Records"]?.array ?? []).compactMap { record in
            record["Data"]?.string.flatMap { Data(base64Encoded: $0) }.flatMap { DynamoDBStandInJSON(data: $0) }
        }.filter { $0["tableName"]?.string == table }
        #expect(records.map { $0["eventName"]?.string ?? "" } == ["INSERT", "MODIFY", "INSERT"], "\(page.text)")
        #expect(records.dropFirst().first?["dynamodb"]?["OldImage"]?["plays"] == ["N": "1"])

        let described = try await Self.send("DescribeContributorInsights", ["TableName": .string(table)])
        let rule = try #require(described.json["ContributorInsightsRuleList"]?.array?.first?.string, "\(described.text)")
        let now = Date().timeIntervalSince1970
        let report = try await Self.service("monitoring", target: "GraniteServiceVersion20100801.GetInsightRuleReport", [
            "RuleName": .string(rule), "StartTime": .number(String(Int(now) - 600)), "EndTime": .number(String(Int(now) + 60)), "Period": 60,
        ])
        #expect(report.json["Contributors"]?.array?.first?["Keys"] == ["hot"], "\(report.text)")

        let metrics = try await Self.service("monitoring", target: "GraniteServiceVersion20100801.GetMetricData", [
            "StartTime": .number(String(Int(start.timeIntervalSince1970))), "EndTime": .number(String(Int(now) + 60)),
            "MetricDataQueries": [["Id": "writes", "MetricStat": [
                "Metric": ["Namespace": "AWS/DynamoDB", "MetricName": "ConsumedWriteCapacityUnits", "Dimensions": [["Name": "TableName", "Value": .string(table)]]],
                "Period": 60, "Stat": "Sum",
            ]]],
        ])
        let values = metrics.json["MetricDataResults"]?.array?.first?["Values"]?.array ?? []
        #expect(values.compactMap { DynamoDBStandInMetrics.number($0) }.reduce(0, +) == 3, "\(metrics.text)")
        _ = try await Self.send("DeleteTable", ["TableName": .string(table)])
    }

    /// The change records puggledb-changes has for `table`, read from the start.
    static func changes(of table: String, stream: String) async throws -> [DynamoDBStandInJSON] {
        let iterator = try await service("kinesis", target: "Kinesis_20131202.GetShardIterator", [
            "StreamARN": .string(stream), "ShardId": "shardId-000000000000", "ShardIteratorType": "TRIM_HORIZON",
        ])
        let page = try await service("kinesis", target: "Kinesis_20131202.GetRecords", ["ShardIterator": iterator.json["ShardIterator"] ?? .null])
        return (page.json["Records"]?.array ?? []).compactMap { record in
            record["Data"]?.string.flatMap { Data(base64Encoded: $0) }.flatMap { DynamoDBStandInJSON(data: $0) }
        }.filter { $0["tableName"]?.string == table }
    }

    @Test("PartiQL's INSERT, UPDATE and DELETE run by DynamoDB local, alone, in a batch and in a transaction, reach a Kinesis destination as the items they change, and an item DynamoDB local's Time to Live deletes is a REMOVE by DynamoDB itself: catches destinations that see only the item operations")
    func partiQLAndTimeToLive() async throws {
        let account = try #require(DynamoDBLive.account)
        let table = try await DynamoDBLive.makeTable("partiql")
        let stream = "arn:aws:kinesis:\(DynamoDBLive.region):\(account):stream/puggledb-changes"
        let ttl = try await Self.send("UpdateTimeToLive", ["TableName": .string(table), "TimeToLiveSpecification": ["Enabled": true, "AttributeName": "expires"]])
        #expect(ttl.status == 200, "\(ttl.text)")
        _ = try await Self.send("EnableKinesisStreamingDestination", ["TableName": .string(table), "StreamArn": .string(stream)])
        _ = try await DynamoDBLive.control("POST settle", tables: [table])
        func statement(_ text: String, _ parameters: [DynamoDBStandInJSON] = []) -> DynamoDBStandInJSON {
            ["Statement": .string(text), "Parameters": .array(parameters)]
        }
        let one = try await Self.send("ExecuteStatement", statement("INSERT INTO \"\(table)\" VALUE {'pk': 'a', 'plays': 1}"))
        #expect(one.status == 200, "\(one.text)")
        let batch = try await Self.send("BatchExecuteStatement", ["Statements": [
            statement("INSERT INTO \"\(table)\" VALUE {'pk': 'b', 'plays': 1}"), statement("UPDATE \"\(table)\" SET plays = ? WHERE pk = 'a'", [["N": "2"]]),
        ]])
        #expect(batch.status == 200 && batch.json["Responses"]?.array?.allSatisfy { $0["Error"] == nil } == true, "\(batch.text)")
        let transaction = try await Self.send("ExecuteTransaction", ["TransactStatements": [statement("DELETE FROM \"\(table)\" WHERE pk = 'b'")]])
        #expect(transaction.status == 200, "\(transaction.text)")
        _ = try await Self.send("ExecuteStatement", statement("SELECT * FROM \"\(table)\""))
        let written = try await Self.changes(of: table, stream: stream)
        #expect(written.map { "\($0["eventName"]?.string ?? "") \($0["dynamodb"]?["Keys"]?["pk"]?["S"]?.string ?? "")" }
            == ["INSERT a", "MODIFY a", "INSERT b", "REMOVE b"], "\(written)")

        let expired = Int(Date().timeIntervalSince1970) - 60
        let put = try await Self.send("PutItem", ["TableName": .string(table),
                                                  "Item": ["pk": ["S": "old"], "expires": .object(["N": .string(String(expired))])]])
        #expect(put.status == 200, "\(put.text)")
        let records = try await Self.poll(seconds: 20, { try await Self.changes(of: table, stream: stream) }, until: { records in
            records.contains { $0["eventName"] == "REMOVE" && $0["dynamodb"]?["Keys"]?["pk"]?["S"] == "old" }
        })
        let removed = records.first { $0["eventName"] == "REMOVE" && $0["dynamodb"]?["Keys"]?["pk"]?["S"] == "old" }
        #expect(removed?["userIdentity"] == ["type": "Service", "principalId": "dynamodb.amazonaws.com"], "\(records)")
        #expect(removed?["dynamodb"]?["OldImage"]?["expires"] == .object(["N": .string(String(expired))]))
        _ = try await Self.send("DeleteTable", ["TableName": .string(table)])
    }
}
