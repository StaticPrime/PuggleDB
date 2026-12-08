import Foundation
import Testing
@testable import PuggleDBKit

@Suite("DynamoDB Streams")
struct DynamoDBStreamTests {
    static let arn = "arn:aws:dynamodb:us-east-1:123456789012:table/events/stream/2026-06-01T09:00:00.000"

    private static func shard(_ id: String, parent: String? = nil, start: String, end: String? = nil) -> String {
        var range = #"{"StartingSequenceNumber":""# + start + "\""
        if let end { range += #","EndingSequenceNumber":""# + end + "\"" }
        range += "}"
        return #"{"ShardId":""# + id + "\"" + (parent.map { #","ParentShardId":""# + $0 + "\"" } ?? "") + #","SequenceNumberRange":"# + range + "}"
    }

    private static func record(_ name: String, _ sequence: String, key: String, ttl: Bool = false) -> String {
        let identity = ttl ? #","userIdentity":{"type":"Service","principalId":"dynamodb.amazonaws.com"}"# : ""
        return #"{"eventID":"e"# + sequence + #"","eventName":""# + name + #"","eventVersion":"1.1","eventSource":"aws:dynamodb","awsRegion":"us-east-1","#
            + #""dynamodb":{"ApproximateCreationDateTime":1796601600,"Keys":{"deviceId":{"S":""# + key + #""}},"#
            + #""NewImage":{"deviceId":{"S":""# + key + #""},"kind":{"S":"fed"}},"OldImage":{"deviceId":{"S":""# + key + #""},"kind":{"S":"walk"}},"#
            + #""SequenceNumber":""# + sequence + #"","SizeBytes":40,"StreamViewType":"NEW_AND_OLD_IMAGES"}"# + identity + "}"
    }

    private static func description(_ shards: [String], last: String? = nil) -> String {
        #"{"StreamDescription":{"StreamArn":""# + arn + #"","StreamLabel":"2026-06-01T09:00:00.000","StreamStatus":"ENABLED","#
            + #""StreamViewType":"NEW_AND_OLD_IMAGES","TableName":"events","Shards":["# + shards.joined(separator: ",") + "]"
            + (last.map { #","LastEvaluatedShardId":""# + $0 + "\"" } ?? "") + "}}"
    }

    @Test("Streams requests go to DynamoDB Streams' own host and target, signed for dynamodb: catches a stream read sent to DynamoDB's endpoint")
    func streamsEndpoint() async throws {
        try await AWSTestHooks.exclusive {
            let (client, exchange) = DynamoDBOpsTest.client { _ in .json(#"{"Streams":[{"StreamArn":"a","TableName":"events","StreamLabel":"2026-06-01T09:00:00.000"}]}"#) }
            let streams = try await DynamoDBStreams.streams(of: "events", client: client)
            #expect(streams.map(\.label) == ["2026-06-01T09:00:00.000"])
            let request = try #require(exchange.requests.first)
            #expect(request.url.host == "streams.dynamodb.us-east-1.amazonaws.com")
            #expect(request.target == "DynamoDBStreams_20120810.ListStreams")
            #expect(request.headers["authorization"]?.contains("/us-east-1/dynamodb/aws4_request") == true)
            #expect(DynamoDBOpsTest.body(request) == DynamoDBUnitTest.object(#"{"TableName":"events"}"#))
        }
    }

    @Test("A stream is described with every page of its shards, and a shard's children asked for with ShardFilter CHILD_SHARDS")
    func describePages() async throws {
        let (client, exchange) = DynamoDBOpsTest.client { request in
            if DynamoDBOpsTest.body(request)["ExclusiveStartShardId"] == nil {
                return .json(Self.description([Self.shard("s1", start: "100", end: "199")], last: "s1"))
            }
            return .json(Self.description([Self.shard("s2", parent: "s1", start: "200")]))
        }
        let stream = try await DynamoDBStreams.describe(Self.arn, client: client)
        #expect(stream.shards.map(\.id) == ["s1", "s2"])
        #expect(stream.lastEvaluatedShardID == nil)
        #expect(exchange.operations == ["DescribeStream", "DescribeStream"])
        let children = try DynamoDBDescribeStreamRequest(streamARN: Self.arn, childrenOf: "s1").body()
        #expect(DynamoDBUnitTest.object(children) == DynamoDBUnitTest.object(#"{"StreamArn":""# + Self.arn + #"","ShardFilter":{"Type":"CHILD_SHARDS","ShardId":"s1"}}"#))
    }

    @Test("The shard tree puts each shard after its parent, and a shard whose parent was trimmed at the root; sequence numbers compare as numbers: catches 99 read after 100")
    func treeAndSequences() {
        let tree = DynamoDBShardTree([
            DynamoDBStreamShard(id: "c2", parentID: "b", startingSequenceNumber: "300"),
            DynamoDBStreamShard(id: "b", parentID: "a", startingSequenceNumber: "200", endingSequenceNumber: "299"),
            DynamoDBStreamShard(id: "c1", parentID: "b", startingSequenceNumber: "250"),
            DynamoDBStreamShard(id: "x", parentID: "gone", startingSequenceNumber: "99"),
        ])
        #expect(tree.roots.map(\.id) == ["x", "b"])
        #expect(tree.rows.map(\.id) == ["x", "b", "c1", "c2"])
        #expect(tree.rows.map(\.depth) == [0, 0, 1, 1])
        #expect(tree.openCount == 3)
        #expect(DynamoDBSequenceNumber.precedes("99", "100"))
        #expect(!DynamoDBSequenceNumber.precedes("100", "099"))
        #expect(DynamoDBSequenceNumber.precedes("000000000000000000001", "2"))
        #expect(DynamoDBSequenceNumber.isValid("49668049417"))
        #expect(!DynamoDBSequenceNumber.isValid("12a"))
    }

    @Test("A record gives its event, keys, images, sequence number and size; a REMOVE by DynamoDB's service (userIdentity type Service) is deleted by TTL; the attributes a change touched are named")
    func records() throws {
        let page = try DynamoDBGetStreamRecordsRequest.response(from: Data((#"{"Records":["# + Self.record("MODIFY", "101", key: "feeder-1") + ","
            + Self.record("REMOVE", "102", key: "door-2", ttl: true) + #"],"NextShardIterator":"next"}"#).utf8))
        #expect(page.nextShardIterator == "next")
        let modify = page.records[0]
        #expect(modify.eventName == "MODIFY")
        #expect(modify.keys == ["deviceId": "feeder-1"])
        #expect(modify.newImage?["kind"] == "fed")
        #expect(modify.oldImage?["kind"] == "walk")
        #expect(modify.changedAttributes == ["kind"])
        #expect(modify.sizeBytes == 40)
        #expect(modify.approximateCreation == Date(timeIntervalSince1970: 1_796_601_600))
        #expect(!modify.isTimeToLiveDeletion)
        #expect(page.records[1].isTimeToLiveDeletion)
        #expect(page.records[1].eventWords == "Deleted by TTL")
    }

    @Test("Iterators are asked for at a position: TRIM_HORIZON, LATEST, or at or after a sequence number")
    func iteratorBodies() throws {
        let after = DynamoDBGetShardIteratorRequest(streamARN: Self.arn, shardID: "s1", position: .afterSequenceNumber("105"))
        #expect(DynamoDBUnitTest.object(try after.body()) == DynamoDBUnitTest.object(
            #"{"StreamArn":""# + Self.arn + #"","ShardId":"s1","ShardIteratorType":"AFTER_SEQUENCE_NUMBER","SequenceNumber":"105"}"#))
        let horizon = DynamoDBGetShardIteratorRequest(streamARN: Self.arn, shardID: "s1", position: .trimHorizon)
        #expect(DynamoDBUnitTest.object(try horizon.body()) == DynamoDBUnitTest.object(
            #"{"StreamArn":""# + Self.arn + #"","ShardId":"s1","ShardIteratorType":"TRIM_HORIZON"}"#))
        #expect(DynamoDBUnitTest.object(try DynamoDBGetStreamRecordsRequest(shardIterator: "it", limit: 5000).body()) == DynamoDBUnitTest.object(#"{"ShardIterator":"it","Limit":1000}"#))
    }

    /// A made-up stream of a closed parent shard (records 101, 102) and its open child (records 201, then 202 later),
    /// found only by asking for the parent's children.
    private final class Stream: Sendable {
        let childRecords = LockedValue(["201"])
        let log = LockedValue<[String]>([])
        let expireOnce = LockedValue(false)

        func answer(_ request: DynamoDBExchangeRequest) -> DynamoDBExchangeReply {
            let body = DynamoDBOpsTest.body(request)
            switch request.operation {
            case "DescribeStream":
                let parent = (body["ShardFilter"] as? NSDictionary)?["ShardId"] as? String ?? "?"
                log.withLock { $0.append("children of " + parent) }
                return .json(DynamoDBStreamTests.description([DynamoDBStreamTests.shard("child", parent: "parent", start: "200")]))
            case "GetShardIterator":
                let shard = body["ShardId"] as? String ?? ""
                let type = body["ShardIteratorType"] as? String ?? ""
                let sequence = body["SequenceNumber"] as? String
                log.withLock { $0.append("iterator \(shard) \(type)" + (sequence.map { " " + $0 } ?? "")) }
                return .json(#"{"ShardIterator":""# + shard + "|" + (sequence ?? type) + #""}"#)
            default:
                let iterator = body["ShardIterator"] as? String ?? ""
                if iterator.hasPrefix("child"), expireOnce.withLock({ value -> Bool in defer { value = false }; return value }) {
                    return .error("ExpiredIteratorException", "Iterator expired")
                }
                log.withLock { $0.append("records " + iterator) }
                if iterator.hasPrefix("parent") {
                    if iterator.hasSuffix("TRIM_HORIZON") {
                        return .json(#"{"Records":["# + DynamoDBStreamTests.record("INSERT", "101", key: "a") + "," + DynamoDBStreamTests.record("MODIFY", "102", key: "a")
                            + #"],"NextShardIterator":"parent|end"}"#)
                    }
                    return .json(#"{"Records":[]}"#)
                }
                let after = iterator.split(separator: "|").last.map(String.init) ?? ""
                let all = childRecords.value
                let records = after == "TRIM_HORIZON" ? all : after == "LATEST" ? [] : all.filter { DynamoDBSequenceNumber.precedes(after, $0) }
                let last = records.last ?? after
                return .json(#"{"Records":["# + records.map { DynamoDBStreamTests.record("INSERT", $0, key: "b") }.joined(separator: ",")
                    + #"],"NextShardIterator":"child|"# + last + #""}"#)
            }
        }
    }

    @Test("Reading the whole stream reads a closed parent to its end before its child, found by CHILD_SHARDS, then follows the open child; an expired iterator picks up after the last record read: catches a child read before its parent, or records read twice")
    func readerFollowsLineage() async throws {
        let stream = Stream()
        let (client, _) = DynamoDBOpsTest.client { stream.answer($0) }
        let description = DynamoDBStreamDescription(arn: Self.arn, label: "l", status: "ENABLED", viewType: "NEW_AND_OLD_IMAGES", tableName: "events",
                                                    shards: [DynamoDBStreamShard(id: "parent", startingSequenceNumber: "100", endingSequenceNumber: "199")])
        let reader = DynamoDBStreamReader(client: client, stream: description)
        let first = try await reader.read()
        #expect(first.records.map(\.sequenceNumber) == ["101", "102", "201"])
        #expect(first.records.map(\.shardID) == ["parent", "parent", "child"])
        #expect(first.closedShards == ["parent"])
        #expect(first.isCaughtUp)
        #expect(!first.isFinished)
        #expect(first.tree.shards.map(\.id) == ["parent", "child"])
        #expect(Array(stream.log.value.prefix(5)) == ["iterator parent TRIM_HORIZON", "records parent|TRIM_HORIZON", "records parent|end", "children of parent",
                                                      "iterator child TRIM_HORIZON"])

        stream.childRecords.withLock { $0.append("202") }
        stream.expireOnce.withLock { $0 = true }
        let second = try await reader.read()
        #expect(second.records.map(\.sequenceNumber) == ["202"])
        #expect(stream.log.value.contains("iterator child AFTER_SEQUENCE_NUMBER 201"))
    }

    @Test("Reading from now on passes over closed shards and asks open ones for LATEST; one shard alone reads from a sequence number")
    func readerStarts() async throws {
        let stream = Stream()
        let (client, _) = DynamoDBOpsTest.client { stream.answer($0) }
        let description = DynamoDBStreamDescription(arn: Self.arn, label: "l", status: "ENABLED", viewType: "NEW_AND_OLD_IMAGES", tableName: "events", shards: [
            DynamoDBStreamShard(id: "parent", startingSequenceNumber: "100", endingSequenceNumber: "199"),
            DynamoDBStreamShard(id: "child", parentID: "parent", startingSequenceNumber: "200"),
        ])
        let latest = DynamoDBStreamReader(client: client, stream: description, start: .latest)
        _ = try await latest.read()
        #expect(stream.log.value.first == "iterator child LATEST")
        #expect(!stream.log.value.contains { $0.hasPrefix("iterator parent") })

        let single = DynamoDBStreamReader(client: client, stream: description, scope: .shard("parent"), start: .atSequenceNumber("102"))
        let batch = try await single.read()
        #expect(stream.log.value.contains("iterator parent AT_SEQUENCE_NUMBER 102"))
        #expect(batch.records.isEmpty)
        #expect(batch.isFinished)
        await #expect(throws: DynamoDBError.self) {
            try await DynamoDBStreamReader(client: client, stream: description, scope: .shard("nope")).read()
        }
    }
}
