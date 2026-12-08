import AuroraStandIn
@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

@Suite("DynamoDB stand-in Kinesis destinations and Contributor Insights")
struct DynamoDBStandInStreamingTests {
    typealias Support = DynamoDBStandInProtectionTestSupport

    // MARK: Helpers

    /// Sends a Kinesis Data Streams action over AWS JSON 1.1.
    static func kinesis(_ standIn: DynamoDBStandIn, _ action: String, _ body: DynamoDBStandInJSON = [:], region: String = "us-east-1") async throws
        -> DynamoDBStandInTestSupport.Reply {
        try await DynamoDBStandInTestSupport.send(standIn.awsURL, target: "Kinesis_20131202." + action, body: body.data, credentials: DynamoDBStandInTestSupport.keys,
                                                  region: region, service: "kinesis", signedHost: "kinesis.\(region).amazonaws.com")
    }

    /// Every record in a stream from the start, each record's Data read as JSON.
    static func changes(_ standIn: DynamoDBStandIn, stream: String = "puggledb-changes") async throws -> [DynamoDBStandInJSON] {
        let iterator = try await kinesis(standIn, "GetShardIterator", ["StreamName": .string(stream), "ShardId": "shardId-000000000000",
                                                                         "ShardIteratorType": "TRIM_HORIZON"])
        let page = try await kinesis(standIn, "GetRecords", ["ShardIterator": iterator.json["ShardIterator"] ?? .null])
        return (page.json["Records"]?.array ?? []).compactMap { record in
            record["Data"]?.string.flatMap { Data(base64Encoded: $0) }.flatMap { DynamoDBStandInJSON(data: $0) }
        }
    }

    static let streamARN = "arn:aws:kinesis:us-east-1:123456789012:stream/puggledb-changes"

    static func item(_ artist: String, _ song: String, plays: Int) -> DynamoDBStandInJSON {
        ["Artist": .object(["S": .string(artist)]), "SongTitle": .object(["S": .string(song)]), "Genre": ["S": "Jazz"],
         "Plays": .object(["N": .string(String(plays))])]
    }

    static func key(_ artist: String, _ song: String) -> DynamoDBStandInJSON {
        ["Artist": .object(["S": .string(artist)]), "SongTitle": .object(["S": .string(song)])]
    }

    /// A GetInsightRuleReport over JSON for the last ten minutes, by the minute.
    static func report(_ standIn: DynamoDBStandIn, _ rule: String, clock: Support.TestClock, extra: [String: DynamoDBStandInJSON] = [:]) async throws
        -> DynamoDBStandInTestSupport.Reply {
        let now = clock.now.timeIntervalSince1970
        var body: [String: DynamoDBStandInJSON] = ["RuleName": .string(rule), "StartTime": .number(String(Int(now) - 600)),
                                                    "EndTime": .number(String(Int(now) + 60)), "Period": 60]
        body.merge(extra) { _, new in new }
        return try await DynamoDBStandInCapacityTests.cloudWatch(standIn, "GetInsightRuleReport", .object(body))
    }

    // MARK: Kinesis

    @Test("The fake Kinesis has puggledb-changes in every region, lists and describes streams, makes and deletes others, and gives back records put with PutRecord from TRIM_HORIZON, after a sequence number and from LATEST; a missing stream is ResourceNotFoundException in Kinesis's words: catches a fake Kinesis PuggleDB's stream pickers can't read")
    func kinesisService() async throws {
        try await Support.withStandIn { standIn, _ in
            let listed = try await Self.kinesis(standIn, "ListStreams")
            #expect(listed.json["StreamNames"] == ["puggledb-changes"] && listed.json["HasMoreStreams"] == false, "\(listed.text)")
            #expect(listed.json["StreamSummaries"]?.array?.first?["StreamARN"]?.string == Self.streamARN)
            let west = try await Self.kinesis(standIn, "DescribeStreamSummary", ["StreamName": "puggledb-changes"], region: "us-west-2")
            #expect(west.json["StreamDescriptionSummary"]?["StreamARN"]?.string == "arn:aws:kinesis:us-west-2:123456789012:stream/puggledb-changes")
            #expect(west.json["StreamDescriptionSummary"]?["StreamModeDetails"]?["StreamMode"] == "ON_DEMAND"
                && west.json["StreamDescriptionSummary"]?["StreamStatus"] == "ACTIVE")
            #expect(try await Self.kinesis(standIn, "CreateStream", ["StreamName": "orders", "ShardCount": 1]).status == 200)
            let again = try await Self.kinesis(standIn, "CreateStream", ["StreamName": "orders", "ShardCount": 1])
            #expect(again.code == "ResourceInUseException" && again.message == "Stream orders under account 123456789012 already exists.")
            let described = try await Self.kinesis(standIn, "DescribeStream", ["StreamARN": "arn:aws:kinesis:us-east-1:123456789012:stream/orders"])
            #expect(described.json["StreamDescription"]?["Shards"]?.array?.first?["ShardId"] == "shardId-000000000000")
            #expect(described.json["StreamDescription"]?["StreamModeDetails"]?["StreamMode"] == "PROVISIONED")

            let first = try await Self.kinesis(standIn, "PutRecord", ["StreamName": "orders", "Data": .string(Data("one".utf8).base64EncodedString()),
                                                                      "PartitionKey": "a"])
            let sequence = try #require(first.json["SequenceNumber"]?.string)
            #expect(sequence.count == 56 && first.json["ShardId"] == "shardId-000000000000")
            _ = try await Self.kinesis(standIn, "PutRecord", ["StreamName": "orders", "Data": .string(Data("two".utf8).base64EncodedString()), "PartitionKey": "b"])
            let all = try await Self.kinesis(standIn, "GetShardIterator", ["StreamName": "orders", "ShardId": "shardId-000000000000", "ShardIteratorType": "TRIM_HORIZON"])
            let page = try await Self.kinesis(standIn, "GetRecords", ["ShardIterator": all.json["ShardIterator"] ?? .null, "Limit": 1])
            #expect(page.json["Records"]?.array?.first?["Data"]?.string == Data("one".utf8).base64EncodedString())
            #expect(page.json["MillisBehindLatest"] == 0)
            let next = try await Self.kinesis(standIn, "GetRecords", ["ShardIterator": page.json["NextShardIterator"] ?? .null])
            #expect(next.json["Records"]?.array?.first?["PartitionKey"] == "b")
            let after = try await Self.kinesis(standIn, "GetShardIterator", ["StreamName": "orders", "ShardId": "shardId-000000000000",
                                                                             "ShardIteratorType": "AFTER_SEQUENCE_NUMBER", "StartingSequenceNumber": .string(sequence)])
            let rest = try await Self.kinesis(standIn, "GetRecords", ["ShardIterator": after.json["ShardIterator"] ?? .null])
            #expect(rest.json["Records"]?.array?.count == 1)
            let latest = try await Self.kinesis(standIn, "GetShardIterator", ["StreamName": "orders", "ShardId": "shardId-000000000000", "ShardIteratorType": "LATEST"])
            let none = try await Self.kinesis(standIn, "GetRecords", ["ShardIterator": latest.json["ShardIterator"] ?? .null])
            #expect(none.json["Records"] == [])

            #expect(try await Self.kinesis(standIn, "DeleteStream", ["StreamName": "orders"]).status == 200)
            let gone = try await Self.kinesis(standIn, "DescribeStreamSummary", ["StreamName": "orders"])
            #expect(gone.code == "ResourceNotFoundException" && gone.message == "Stream orders under account 123456789012 not found.", "\(gone.text)")
            let unknown = try await Self.kinesis(standIn, "MergeShards", ["StreamName": "puggledb-changes"])
            #expect(unknown.code == "UnknownOperationException" && unknown.message == "The local DynamoDB stand-in doesn't support Kinesis Data Streams' MergeShards.")
        }
    }

    @Test("A Kinesis destination is ENABLING, then ACTIVE, and writes an INSERT, MODIFY or REMOVE record with both images for each item a write changes, in milliseconds or (after an UPDATING update) microseconds, nothing for a write that changes nothing; DISABLING, then DISABLED, it stops; one stream per table, in its own account and Region, that exists: catches destinations that miss changes or keep streaming")
    func destinations() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, _ in
            try await Support.makeMusic(standIn, count: 0)
            func enable(_ arn: String, _ extra: [String: DynamoDBStandInJSON] = [:]) async throws -> DynamoDBStandInTestSupport.Reply {
                var body: [String: DynamoDBStandInJSON] = ["TableName": "Music", "StreamArn": .string(arn)]
                body.merge(extra) { _, new in new }
                return try await Support.send(standIn, "EnableKinesisStreamingDestination", .object(body))
            }
            let refusals: [(arn: String, code: String, message: String)] = [
                ("arn:aws:kinesis:us-west-2:123456789012:stream/puggledb-changes", "ValidationException",
                 "A table streams only to a Kinesis data stream in its own account and Region, not to arn:aws:kinesis:us-west-2:123456789012:stream/puggledb-changes."),
                ("arn:aws:sqs:us-east-1:123456789012:queue/puggledb-changes-1", "ValidationException",
                 "StreamArn arn:aws:sqs:us-east-1:123456789012:queue/puggledb-changes-1 isn't a Kinesis data stream's ARN."),
                ("arn:aws:kinesis:us-east-1:123456789012:stream/missing-stream", "ResourceNotFoundException",
                 "The Kinesis data stream arn:aws:kinesis:us-east-1:123456789012:stream/missing-stream doesn't exist."),
            ]
            for (arn, code, message) in refusals {
                let refused = try await enable(arn)
                #expect(refused.code == code && refused.message == message, "\(refused.text)")
            }
            let badPrecision = try await enable(Self.streamARN, ["EnableKinesisStreamingConfiguration": ["ApproximateCreationDateTimePrecision": "SECOND"]])
            #expect(badPrecision.code == "ValidationException")
            let enabled = try await enable(Self.streamARN)
            #expect(enabled.json == ["TableName": "Music", "StreamArn": .string(Self.streamARN), "DestinationStatus": "ENABLING",
                                     "EnableKinesisStreamingConfiguration": ["ApproximateCreationDateTimePrecision": "MILLISECOND"]], "\(enabled.text)")
            let twice = try await enable(Self.streamARN)
            #expect(twice.code == "ResourceInUseException")
            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": Self.item("A", "early", plays: 0)])
            clock.advance(1)
            let described = try await Support.send(standIn, "DescribeKinesisStreamingDestination", ["TableName": "Music"])
            #expect(described.json["KinesisDataStreamDestinations"] == [["StreamArn": .string(Self.streamARN), "DestinationStatus": "ACTIVE",
                                                                          "ApproximateCreationDateTimePrecision": "MILLISECOND"]], "\(described.text)")

            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": Self.item("A", "One", plays: 1)])
            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": Self.item("A", "One", plays: 2)])
            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": Self.item("A", "One", plays: 2)])
            _ = try await Support.send(standIn, "BatchWriteItem", ["RequestItems": ["Music": [["DeleteRequest": ["Key": Self.key("A", "One")]],
                                                                                            ["PutRequest": ["Item": Self.item("B", "Two", plays: 5)]]]]])
            var records = try await Self.changes(standIn)
            #expect(records.map { $0["eventName"]?.string ?? "" } == ["INSERT", "MODIFY", "REMOVE", "INSERT"])
            let modify = try #require(records.count > 1 ? records[1] : nil)
            #expect(modify["dynamodb"]?["OldImage"]?["Plays"] == ["N": "1"] && modify["dynamodb"]?["NewImage"]?["Plays"] == ["N": "2"])
            #expect(modify["dynamodb"]?["Keys"] == Self.key("A", "One") && modify["tableName"] == "Music" && modify["awsRegion"] == "us-east-1")
            #expect(modify["eventSource"] == "aws:dynamodb" && modify["recordFormat"] == "application/json" && modify["userIdentity"] == .null)
            #expect(modify["dynamodb"]?["ApproximateCreationDateTime"] == .number(String(Int64(clock.now.timeIntervalSince1970 * 1000))))
            #expect(modify["dynamodb"]?["ApproximateCreationDateTimePrecision"] == "MILLISECOND")
            #expect(records.count > 2 && records[2]["dynamodb"]?["NewImage"] == nil && records[2]["dynamodb"]?["OldImage"]?["Plays"] == ["N": "2"])

            let update = try await Support.send(standIn, "UpdateKinesisStreamingDestination", [
                "TableName": "Music", "StreamArn": .string(Self.streamARN), "UpdateKinesisStreamingConfiguration": ["ApproximateCreationDateTimePrecision": "MICROSECOND"],
            ])
            #expect(update.json["DestinationStatus"] == "UPDATING", "\(update.text)")
            clock.advance(1)
            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": Self.item("C", "Three", plays: 1)])
            records = try await Self.changes(standIn)
            #expect(records.last?["dynamodb"]?["ApproximateCreationDateTimePrecision"] == "MICROSECOND")
            #expect(records.last?["dynamodb"]?["ApproximateCreationDateTime"] == .number(String(Int64(clock.now.timeIntervalSince1970 * 1_000_000))))

            let disabled = try await Support.send(standIn, "DisableKinesisStreamingDestination", ["TableName": "Music", "StreamArn": .string(Self.streamARN)])
            #expect(disabled.json["DestinationStatus"] == "DISABLING", "\(disabled.text)")
            clock.advance(1)
            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": Self.item("D", "Four", plays: 1)])
            #expect(try await Self.changes(standIn).count == records.count)
            let after = try await Support.send(standIn, "DescribeKinesisStreamingDestination", ["TableName": "Music"])
            #expect(after.json["KinesisDataStreamDestinations"]?.array?.first?["DestinationStatus"] == "DISABLED")
            let again = try await Support.send(standIn, "DisableKinesisStreamingDestination", ["TableName": "Music", "StreamArn": .string(Self.streamARN)])
            #expect(again.code == "ValidationException" && again.message == "The table Music isn't streaming to \(Self.streamARN); it must be ACTIVE first.")
            #expect(try await enable(Self.streamARN).json["DestinationStatus"] == "ENABLING")
        }
    }

    @Test("PuggleDB's PartiQL writes reach a Kinesis destination as the items they change, from ExecuteStatement, BatchExecuteStatement and ExecuteTransaction, and a SELECT writes nothing; an item Time to Live deletes is a REMOVE by DynamoDB, found before the next request or Kinesis read, while one a request deletes, expired or not, is the request's REMOVE alone: catches destinations that miss writes the item operations don't make")
    func partiQLAndTimeToLive() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, local in
            try await Support.makeMusic(standIn, count: 0)
            let ttl = try await Support.send(standIn, "UpdateTimeToLive", ["TableName": "Music", "TimeToLiveSpecification": ["Enabled": true, "AttributeName": "Expires"]])
            #expect(ttl.status == 200, "\(ttl.text)")
            _ = try await Support.send(standIn, "EnableKinesisStreamingDestination", ["TableName": "Music", "StreamArn": .string(Self.streamARN)])
            clock.advance(1)
            func statement(_ text: String, _ parameters: [DynamoDBStandInJSON]) -> DynamoDBStandInJSON {
                ["Statement": .string(text), "Parameters": .array(parameters)]
            }
            let insert = #"INSERT INTO "Music" VALUE ?"#
            let delete = #"DELETE FROM "Music" WHERE "Artist" = ? AND "SongTitle" = ?"#
            let one = try await Support.send(standIn, "ExecuteStatement", statement(insert, [["M": Self.item("A", "One", plays: 1)]]))
            #expect(one.status == 200, "\(one.text)")
            let batch = try await Support.send(standIn, "BatchExecuteStatement", ["Statements": [
                statement(insert, [["M": Self.item("B", "Two", plays: 2)]]), statement(delete, [["S": "A"], ["S": "One"]]),
            ]])
            #expect(batch.status == 200, "\(batch.text)")
            _ = try await Support.send(standIn, "ExecuteTransaction", ["TransactStatements": [statement(insert, [["M": Self.item("B", "Two", plays: 3)]])]])
            _ = try await Support.send(standIn, "ExecuteStatement", statement(#"SELECT * FROM "Music""#, []))
            var records = try await Self.changes(standIn)
            #expect(records.map { "\($0["eventName"]?.string ?? "") \($0["dynamodb"]?["Keys"]?["Artist"]?["S"]?.string ?? "")" }
                == ["INSERT A", "REMOVE A", "INSERT B", "MODIFY B"], "\(records)")
            #expect(records.last?["dynamodb"]?["OldImage"]?["Plays"] == ["N": "2"] && records.last?["dynamodb"]?["NewImage"]?["Plays"] == ["N": "3"])

            let now = Int(clock.now.timeIntervalSince1970)
            func expiring(_ artist: String, at seconds: Int) -> DynamoDBStandInJSON {
                var item = Self.item(artist, "Song", plays: 1)
                item["Expires"] = .object(["N": .string(String(seconds))])
                return item
            }
            for item in [expiring("Old", at: now - 60), expiring("Kept", at: now + 3600), expiring("Gone", at: now - 30)] {
                _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": item])
            }
            local.expire(Self.key("Old", "Song"), from: "Music")
            _ = try await Support.send(standIn, "DeleteItem", ["TableName": "Music", "Key": Self.key("Gone", "Song")])
            records = try await Self.changes(standIn)
            let removes = records.filter { $0["eventName"] == "REMOVE" }.dropFirst()
            #expect(removes.map { $0["dynamodb"]?["Keys"]?["Artist"]?["S"]?.string ?? "" } == ["Old", "Gone"], "\(records)")
            #expect(removes.first?["userIdentity"] == ["type": "Service", "principalId": "dynamodb.amazonaws.com"])
            #expect(removes.first?["dynamodb"]?["OldImage"]?["Expires"] == .object(["N": .string(String(now - 60))]))
            #expect(removes.last?["userIdentity"] == .null)
            local.expire(Self.key("Kept", "Song"), from: "Music")
            #expect(try await Self.changes(standIn).count == records.count)
        }
    }

    // MARK: Contributor Insights

    @Test("Contributor Insights are ENABLING, then ENABLED with the four rules for a table with a sort key, count ConsumedThroughputUnits per key and throttles per key, and GetInsightRuleReport gives the top contributors with their datapoints over JSON and Query; THROTTLED_KEYS keeps only the throttled rules; an index has its own; DISABLE removes the rules: catches reports with the wrong keys or values")
    func insights() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, _ in
            try await Support.makeMusic(standIn, count: 0)
            let before = try await Support.send(standIn, "DescribeContributorInsights", ["TableName": "Music"])
            #expect(before.json == ["TableName": "Music", "ContributorInsightsStatus": "DISABLED"], "\(before.text)")
            let enabled = try await Support.send(standIn, "UpdateContributorInsights", ["TableName": "Music", "ContributorInsightsAction": "ENABLE"])
            #expect(enabled.json == ["TableName": "Music", "ContributorInsightsStatus": "ENABLING", "ContributorInsightsMode": "ACCESSED_AND_THROTTLED_KEYS"],
                    "\(enabled.text)")
            let busy = try await Support.send(standIn, "UpdateContributorInsights", ["TableName": "Music", "ContributorInsightsAction": "DISABLE"])
            #expect(busy.code == "ResourceInUseException")
            clock.advance(1)
            let described = try await Support.send(standIn, "DescribeContributorInsights", ["TableName": "Music"])
            let stamp = "1765100000000"
            let names = ["PKC", "PKT", "SKC", "SKT"].map { "DynamoDBContributorInsights-\($0)-Music-\(stamp)" }
            #expect(described.json["ContributorInsightsRuleList"] == .array(names.map(DynamoDBStandInJSON.string)), "\(described.text)")
            #expect(described.json["ContributorInsightsStatus"] == "ENABLED" && described.json["LastUpdateDateTime"] != nil)

            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": Self.item("A", "One", plays: 1)])
            _ = try await Support.send(standIn, "GetItem", ["TableName": "Music", "Key": Self.key("A", "One")])
            _ = try await Support.send(standIn, "GetItem", ["TableName": "Music", "Key": Self.key("A", "One")])
            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": Self.item("B", "Two", plays: 1)])
            let partition = try await Self.report(standIn, names[0], clock: clock, extra: ["Metrics": ["UniqueContributors", "MaxContributorValue", "SampleCount", "Sum"]])
            #expect(partition.json["KeyLabels"] == ["Artist"] && partition.json["AggregationStatistic"] == "Sum", "\(partition.text)")
            #expect(partition.json["Contributors"]?.array?.map { $0["Keys"] } == [["A"], ["B"]])
            #expect(partition.json["Contributors"]?.array?.map { $0["ApproximateAggregateValue"] } == [4, 3])
            #expect(partition.json["AggregateValue"] == 7 && partition.json["ApproximateUniqueCount"] == 2)
            let point = partition.json["MetricDatapoints"]?.array?.first
            #expect(point?["UniqueContributors"] == 2 && point?["MaxContributorValue"] == 4 && point?["SampleCount"] == 4 && point?["Sum"] == 7)
            #expect(partition.json["Contributors"]?.array?.first?["Datapoints"]?.array?.count == 1)
            let sorted = try await Self.report(standIn, names[2], clock: clock)
            #expect(sorted.json["KeyLabels"] == ["Artist", "SongTitle"] && sorted.json["Contributors"]?.array?.first?["Keys"] == ["A", "One"])

            // The front's throttle faults are counted as AWS's throttles are.
            standIn.front.faults.replace([DynamoDBStandInFaultRule(id: "throttle", match: .init(operations: ["GetItem"], tables: ["Music"]), count: 2,
                                                                   action: .throttle)])
            for _ in 0..<2 {
                let refused = try await Support.send(standIn, "GetItem", ["TableName": "Music", "Key": Self.key("B", "Two")])
                #expect(DynamoDBStandInContributorInsights.throttles.contains(refused.code ?? ""), "\(refused.text)")
            }
            standIn.front.faults.replace([])
            let throttled = try await Self.report(standIn, names[1], clock: clock)
            #expect(throttled.json["Contributors"]?.array?.map { $0["Keys"] } == [["B"]] && throttled.json["AggregateValue"] == 2, "\(throttled.text)")

            let tooMany = try await Self.report(standIn, names[0], clock: clock, extra: ["MaxContributorCount": 26])
            #expect(tooMany.code == "InvalidParameterValueException" && tooMany.text.contains("at most 25 contributors"), "\(tooMany.text)")
            let unknown = try await Self.report(standIn, "DynamoDBContributorInsights-PKC-Other-1", clock: clock)
            #expect(unknown.status == 404 && unknown.code == "ResourceNotFoundException")
            let start = clock.now.addingTimeInterval(-600).formatted(Date.ISO8601FormatStyle())
            let end = clock.now.addingTimeInterval(60).formatted(Date.ISO8601FormatStyle())
            let form = "Action=GetInsightRuleReport&Version=2010-08-01&RuleName=\(names[0])&StartTime=\(start)&EndTime=\(end)&Period=60"
            let xml = try await DynamoDBStandInCapacityTests.cloudWatchQuery(standIn, form.replacingOccurrences(of: ":", with: "%3A"))
            #expect(xml.text.contains("<KeyLabels><member>Artist</member></KeyLabels>") && xml.text.contains("<Keys><member>A</member></Keys>"), "\(xml.text)")
            #expect(xml.text.contains("<Timestamp>2025-12-07T"))

            let switched = try await Support.send(standIn, "UpdateContributorInsights", ["TableName": "Music", "ContributorInsightsAction": "ENABLE",
                                                                                         "ContributorInsightsMode": "THROTTLED_KEYS"])
            #expect(switched.json["ContributorInsightsStatus"] == "ENABLING")
            clock.advance(1)
            let throttledOnly = try await Support.send(standIn, "DescribeContributorInsights", ["TableName": "Music"])
            #expect(throttledOnly.json["ContributorInsightsRuleList"] == .array([names[1], names[3]].map(DynamoDBStandInJSON.string)), "\(throttledOnly.text)")
            let rules = try await DynamoDBStandInCapacityTests.cloudWatch(standIn, "DescribeInsightRules", [:])
            #expect(rules.json["InsightRules"]?.array?.compactMap { $0["Name"]?.string } == [names[1], names[3]], "\(rules.text)")
            #expect(rules.json["InsightRules"]?.array?.first?["ManagedRule"] == true)

            let missingIndex = try await Support.send(standIn, "UpdateContributorInsights", ["TableName": "Music", "IndexName": "Nope", "ContributorInsightsAction": "ENABLE"])
            #expect(missingIndex.code == "ResourceNotFoundException" && missingIndex.message == "The table Music has no global secondary index Nope.")
            let index = try await Support.send(standIn, "UpdateContributorInsights", ["TableName": "Music", "IndexName": "GenreIndex", "ContributorInsightsAction": "ENABLE"])
            #expect(index.json["IndexName"] == "GenreIndex" && index.json["ContributorInsightsStatus"] == "ENABLING")
            let listed = try await Support.send(standIn, "ListContributorInsights", ["TableName": "Music"])
            #expect(listed.json["ContributorInsightsSummaries"] == [
                ["TableName": "Music", "ContributorInsightsStatus": "ENABLED", "ContributorInsightsMode": "THROTTLED_KEYS"],
                ["TableName": "Music", "IndexName": "GenreIndex", "ContributorInsightsStatus": "ENABLING", "ContributorInsightsMode": "ACCESSED_AND_THROTTLED_KEYS"],
            ], "\(listed.text)")
            clock.advance(1)
            let indexRules = try await Support.send(standIn, "DescribeContributorInsights", ["TableName": "Music", "IndexName": "GenreIndex"])
            #expect(indexRules.json["ContributorInsightsRuleList"]?.array?.first == .string("DynamoDBContributorInsights-PKC-Music-GenreIndex-1765100002000"))

            let disabled = try await Support.send(standIn, "UpdateContributorInsights", ["TableName": "Music", "ContributorInsightsAction": "DISABLE"])
            #expect(disabled.json["ContributorInsightsStatus"] == "DISABLING")
            clock.advance(1)
            let off = try await Support.send(standIn, "DescribeContributorInsights", ["TableName": "Music"])
            #expect(off.json["ContributorInsightsStatus"] == "DISABLED" && off.json["ContributorInsightsRuleList"] == nil)
            #expect(try await Self.report(standIn, names[1], clock: clock).status == 404)
            _ = try await Support.send(standIn, "DeleteTable", ["TableName": "Music"])
            #expect(try await Support.send(standIn, "ListContributorInsights", [:]).json["ContributorInsightsSummaries"] == [])
        }
    }

    @Test("The area's rules cite AWS's pages and name run-sheet items for what the stand-in words itself: catches rules without a source")
    func rules() {
        let rules = DynamoDBStandInKinesis.rules + DynamoDBStandInKinesisDestinations.rules + DynamoDBStandInContributorInsights.rules
        for rule in rules {
            #expect(rule.sources.allSatisfy { $0.hasPrefix("https://docs.aws.amazon.com/") }, "\(rule.id)")
            #expect(rule.runSheet != nil, "\(rule.id)")
        }
        #expect(Set(rules.map(\.id)).count == rules.count)
    }
}
