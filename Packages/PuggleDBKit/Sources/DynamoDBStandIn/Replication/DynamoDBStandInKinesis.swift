import AuroraStandIn
import CryptoKit
import Foundation

/// A small Amazon Kinesis Data Streams over AWS JSON 1.1 (`Kinesis_20131202.<Action>`), for the Kinesis streaming
/// destinations of DynamoDB tables: streams with one shard each, `puggledb-changes` already there in every account and
/// region, ON_DEMAND and ACTIVE; records put by the destinations (and by PutRecord) read back with GetShardIterator and
/// GetRecords.
package enum DynamoDBStandInKinesis {
    /// The JSON protocol's X-Amz-Target prefix.
    static let targetPrefix = "Kinesis_20131202"
    /// The stream every account has in every region.
    package static let seededStream = "puggledb-changes"
    /// The one shard of every stream.
    static let shardID = "shardId-000000000000"
    /// The highest hash key: 2^128 - 1.
    static let endingHashKey = "340282366920938463463374607431768211455"

    /// A stream: an account's, by name, in a region.
    package struct Key: Sendable, Hashable, Comparable {
        package var account: String
        package var region: String
        package var name: String

        package static func < (lhs: Key, rhs: Key) -> Bool {
            (lhs.account, lhs.region, lhs.name) < (rhs.account, rhs.region, rhs.name)
        }

        /// The stream's ARN: "arn:aws:kinesis:us-east-1:123456789012:stream/puggledb-changes".
        package var arn: String { "arn:\(DynamoDBStandInHosts.partition(ofRegion: region)):kinesis:\(region):\(account):stream/\(name)" }

        /// The stream an ARN names, when it's a Kinesis stream's.
        package init?(arn: String) {
            let parts = arn.split(separator: ":", maxSplits: 5, omittingEmptySubsequences: false)
            guard parts.count == 6, parts[0] == "arn", parts[2] == "kinesis", parts[5].hasPrefix("stream/") else { return nil }
            self.init(account: String(parts[4]), region: String(parts[3]), name: String(parts[5].dropFirst("stream/".count)))
        }

        package init(account: String, region: String, name: String) {
            self.account = account
            self.region = region
            self.name = name
        }
    }

    /// One record in a stream.
    package struct Record: Sendable {
        package var sequenceNumber: String
        package var arrival: Date
        package var data: Data
        package var partitionKey: String
    }

    /// A stream and its records, oldest first.
    package struct Stream: Sendable {
        package var key: Key
        package var created: Date
        package var mode: String
        package var records: [Record] = []
    }

    // MARK: Answering

    /// The response to a Kinesis request.
    static func answer(_ call: DynamoDBStandInCall) async -> StandInHTTPServer.Response {
        let target = call.request.header("X-Amz-Target")
        do {
            guard call.prefix == targetPrefix else {
                throw DynamoDBStandInServiceRefusal(code: "UnknownOperationException", message: "Unknown operation " + (target ?? ""))
            }
            if ["GetShardIterator", "GetRecords"].contains(call.operation) {
                // Time to Live deletes DynamoDB local made since the last look are written before they're read.
                await DynamoDBStandInKinesisDestinations.sweep(account: call.account, region: call.region, front: call.front)
            }
            let result: DynamoDBStandInJSON
            switch call.operation {
            case "ListStreams": result = listStreams(call)
            case "DescribeStreamSummary": result = try describeSummary(call)
            case "DescribeStream": result = try describe(call)
            case "ListShards": result = try listShards(call)
            case "CreateStream": result = try create(call)
            case "DeleteStream": result = try delete(call)
            case "GetShardIterator": result = try iterator(call)
            case "GetRecords": result = try records(call)
            case "PutRecord": result = try putRecord(call)
            default:
                call.front.events.record(.gap(what: "Kinesis " + call.operation))
                throw DynamoDBStandInServiceRefusal(code: "UnknownOperationException",
                                                    message: DynamoDBStandInRules.gapSentence("Kinesis Data Streams' \(call.operation)"))
            }
            return StandInHTTPServer.Response(status: 200, headers: [("x-amzn-RequestId", call.requestID), ("Content-Type", "application/x-amz-json-1.1")],
                                              body: result.data)
        } catch let refusal as DynamoDBStandInServiceRefusal {
            return DynamoDBStandInFront.serviceError(code: refusal.code, message: refusal.message, status: refusal.status, target: target,
                                                     requestID: call.requestID)
        } catch {
            return DynamoDBStandInFront.serviceError(code: "InternalFailure", message: String(describing: error), status: 500, target: target,
                                                     requestID: call.requestID)
        }
    }

    // MARK: Streams

    /// The account's streams in the region, by name, `puggledb-changes` made the first time they're looked at.
    static func streams(account: String, region: String, front: DynamoDBStandInFront) -> [Key: Stream] {
        let seeded = Key(account: account, region: region, name: seededStream)
        let now = front.replication.now
        return front.replication.withStorage { storage in
            if storage.kinesisSeeded.insert(account + " " + region).inserted, storage.kinesisStreams[seeded] == nil {
                storage.kinesisStreams[seeded] = Stream(key: seeded, created: now, mode: "ON_DEMAND")
            }
            return storage.kinesisStreams.filter { $0.key.account == account && $0.key.region == region }
        }
    }

    /// The stream a request names with StreamName or StreamARN, in the caller's account and region.
    static func named(_ call: DynamoDBStandInCall) throws -> Stream {
        let key = try streamKey(call)
        guard let stream = streams(account: key.account, region: key.region, front: call.front)[key] else { throw notFound(key) }
        return stream
    }

    /// The key of the stream a request names.
    static func streamKey(_ call: DynamoDBStandInCall) throws -> Key {
        if let arn = call.body["StreamARN"]?.string {
            guard let key = Key(arn: arn) else { throw invalid("StreamARN \(arn) isn't a Kinesis stream's ARN.") }
            guard key.account == call.account, key.region == call.region else { throw notFound(key) }
            return key
        }
        guard let name = call.body["StreamName"]?.string, !name.isEmpty else { throw invalid("Either StreamName or StreamARN should be provided.") }
        return Key(account: call.account, region: call.region, name: name)
    }

    /// A stream's StreamModeDetails.
    static func modeDetails(_ stream: Stream) -> DynamoDBStandInJSON {
        ["StreamMode": .string(stream.mode)]
    }

    /// ListStreams: the account's streams in the region, by name, paged.
    static func listStreams(_ call: DynamoDBStandInCall) -> DynamoDBStandInJSON {
        let all = streams(account: call.account, region: call.region, front: call.front).values.sorted { $0.key.name < $1.key.name }
        let limit = max(1, min(call.body["Limit"]?.int ?? 100, 10_000))
        let after = call.body["NextToken"]?.string ?? call.body["ExclusiveStartStreamName"]?.string
        let rest = all.filter { after == nil || $0.key.name > after ?? "" }
        let page = Array(rest.prefix(limit))
        var reply: [String: DynamoDBStandInJSON] = [
            "StreamNames": .array(page.map { .string($0.key.name) }), "HasMoreStreams": .bool(rest.count > page.count),
            "StreamSummaries": .array(page.map { stream in
                ["StreamName": .string(stream.key.name), "StreamARN": .string(stream.key.arn), "StreamStatus": "ACTIVE",
                 "StreamModeDetails": modeDetails(stream), "StreamCreationTimestamp": DynamoDBStandInProtection.epoch(stream.created)]
            }),
        ]
        if rest.count > page.count, let last = page.last { reply["NextToken"] = .string(last.key.name) }
        return .object(reply)
    }

    /// DescribeStreamSummary.
    static func describeSummary(_ call: DynamoDBStandInCall) throws -> DynamoDBStandInJSON {
        let stream = try named(call)
        return ["StreamDescriptionSummary": [
            "StreamName": .string(stream.key.name), "StreamARN": .string(stream.key.arn), "StreamStatus": "ACTIVE",
            "StreamModeDetails": modeDetails(stream), "RetentionPeriodHours": 24, "StreamCreationTimestamp": DynamoDBStandInProtection.epoch(stream.created),
            "EnhancedMonitoring": [["ShardLevelMetrics": []]], "EncryptionType": "NONE", "OpenShardCount": 1, "ConsumerCount": 0,
        ]]
    }

    /// The one shard.
    static let shard: DynamoDBStandInJSON = [
        "ShardId": .string(shardID), "HashKeyRange": ["StartingHashKey": "0", "EndingHashKey": .string(endingHashKey)],
        "SequenceNumberRange": ["StartingSequenceNumber": .string(sequenceNumber(0))],
    ]

    /// DescribeStream.
    static func describe(_ call: DynamoDBStandInCall) throws -> DynamoDBStandInJSON {
        let stream = try named(call)
        let after = call.body["ExclusiveStartShardId"]?.string
        let shards: [DynamoDBStandInJSON] = after.map { $0 < shardID ? [shard] : [] } ?? [shard]
        return ["StreamDescription": [
            "StreamName": .string(stream.key.name), "StreamARN": .string(stream.key.arn), "StreamStatus": "ACTIVE",
            "StreamModeDetails": modeDetails(stream), "Shards": .array(shards), "HasMoreShards": false,
            "RetentionPeriodHours": 24, "StreamCreationTimestamp": DynamoDBStandInProtection.epoch(stream.created),
            "EnhancedMonitoring": [["ShardLevelMetrics": []]], "EncryptionType": "NONE",
        ]]
    }

    /// ListShards.
    static func listShards(_ call: DynamoDBStandInCall) throws -> DynamoDBStandInJSON {
        _ = try named(call)
        return ["Shards": [shard]]
    }

    /// CreateStream: a new stream, ACTIVE at once.
    static func create(_ call: DynamoDBStandInCall) throws -> DynamoDBStandInJSON {
        guard let name = call.body["StreamName"]?.string, name.wholeMatch(of: /[a-zA-Z0-9_.\-]{1,128}/) != nil else {
            throw invalid("StreamName must be 1 to 128 letters, digits, underscores, periods and hyphens.")
        }
        let key = Key(account: call.account, region: call.region, name: name)
        let mode = call.body["StreamModeDetails"]?["StreamMode"]?.string ?? (call.body["ShardCount"] == nil ? "ON_DEMAND" : "PROVISIONED")
        guard ["ON_DEMAND", "PROVISIONED"].contains(mode) else { throw invalid("StreamMode must be ON_DEMAND or PROVISIONED.") }
        _ = streams(account: call.account, region: call.region, front: call.front)
        let now = call.front.replication.now
        let made = call.front.replication.withStorage { storage -> Bool in
            guard storage.kinesisStreams[key] == nil else { return false }
            storage.kinesisStreams[key] = Stream(key: key, created: now, mode: mode)
            return true
        }
        guard made else { throw DynamoDBStandInServiceRefusal(code: "ResourceInUseException", message: "Stream \(name) under account \(call.account) already exists.") }
        return [:]
    }

    /// DeleteStream.
    static func delete(_ call: DynamoDBStandInCall) throws -> DynamoDBStandInJSON {
        let stream = try named(call)
        call.front.replication.withStorage { $0.kinesisStreams[stream.key] = nil }
        return [:]
    }

    // MARK: Records

    /// A 56-digit sequence number, as Kinesis gives: the record's place in the stream, counted from 1.
    static func sequenceNumber(_ place: Int) -> String {
        let digits = String(place)
        return "4959" + String(repeating: "0", count: 52 - digits.count) + digits
    }

    /// An iterator: the stream's ARN and the place of the next record, base64 so callers treat it as opaque.
    static func iteratorText(_ key: Key, place: Int) -> String {
        Data("\(key.arn)|\(place)".utf8).base64EncodedString()
    }

    /// GetShardIterator.
    static func iterator(_ call: DynamoDBStandInCall) throws -> DynamoDBStandInJSON {
        let stream = try named(call)
        guard call.body["ShardId"]?.string == shardID else {
            throw DynamoDBStandInServiceRefusal(code: "ResourceNotFoundException",
                                                message: "Shard \(call.body["ShardId"]?.string ?? "") in stream \(stream.key.name) under account \(call.account) does not exist")
        }
        let records = stream.records
        func index(of sequence: String?) throws -> Int {
            guard let sequence, let index = records.firstIndex(where: { $0.sequenceNumber == sequence }) else {
                throw invalid("StartingSequenceNumber \(sequence ?? "") isn't a record's sequence number in shard \(shardID).")
            }
            return index
        }
        let place: Int
        switch call.body["ShardIteratorType"]?.string {
        case "TRIM_HORIZON": place = 0
        case "LATEST": place = records.count
        case "AT_SEQUENCE_NUMBER": place = try index(of: call.body["StartingSequenceNumber"]?.string)
        case "AFTER_SEQUENCE_NUMBER": place = try index(of: call.body["StartingSequenceNumber"]?.string) + 1
        case "AT_TIMESTAMP":
            let time = DynamoDBStandInProtection.date(call.body["Timestamp"]) ?? .distantFuture
            place = records.firstIndex { $0.arrival >= time } ?? records.count
        default:
            throw invalid("ShardIteratorType must be AT_SEQUENCE_NUMBER, AFTER_SEQUENCE_NUMBER, TRIM_HORIZON, LATEST or AT_TIMESTAMP.")
        }
        return ["ShardIterator": .string(iteratorText(stream.key, place: place))]
    }

    /// GetRecords: up to `Limit` (10,000 at most) records from the iterator's place.
    static func records(_ call: DynamoDBStandInCall) throws -> DynamoDBStandInJSON {
        guard let text = call.body["ShardIterator"]?.string, let data = Data(base64Encoded: text), let decoded = String(data: data, encoding: .utf8),
              let bar = decoded.lastIndex(of: "|"), let place = Int(decoded[decoded.index(after: bar)...]),
              let key = Key(arn: String(decoded[..<bar])) else {
            throw invalid("ShardIterator isn't one GetShardIterator gave.")
        }
        guard key.account == call.account, key.region == call.region,
              let stream = streams(account: key.account, region: key.region, front: call.front)[key] else { throw notFound(key) }
        let limit = call.body["Limit"]?.int ?? 10_000
        guard (1...10_000).contains(limit) else { throw invalid("Limit must be from 1 to 10000.") }
        let page = Array(stream.records.dropFirst(place).prefix(limit))
        let millisecondsBehind = stream.records.count > place + page.count
            ? Int(call.front.replication.now.timeIntervalSince(stream.records[place + page.count].arrival) * 1000) : 0
        return [
            "Records": .array(page.map { record in
                ["SequenceNumber": .string(record.sequenceNumber), "ApproximateArrivalTimestamp": DynamoDBStandInProtection.epoch(record.arrival),
                 "Data": .string(record.data.base64EncodedString()), "PartitionKey": .string(record.partitionKey)]
            }),
            "NextShardIterator": .string(iteratorText(key, place: place + page.count)), "MillisBehindLatest": .number(String(max(0, millisecondsBehind))),
        ]
    }

    /// PutRecord.
    static func putRecord(_ call: DynamoDBStandInCall) throws -> DynamoDBStandInJSON {
        let stream = try named(call)
        guard let text = call.body["Data"]?.string, let data = Data(base64Encoded: text) else { throw invalid("Data must be base64.") }
        guard let partitionKey = call.body["PartitionKey"]?.string, (1...256).contains(partitionKey.count) else {
            throw invalid("PartitionKey must be 1 to 256 characters.")
        }
        let sequence = append(data, partitionKey: partitionKey, to: stream.key, front: call.front)
        return ["ShardId": .string(shardID), "SequenceNumber": .string(sequence ?? "")]
    }

    /// Adds a record to `key`'s stream, when it's there; returns its sequence number.
    @discardableResult
    package static func append(_ data: Data, partitionKey: String, to key: Key, front: DynamoDBStandInFront) -> String? {
        _ = streams(account: key.account, region: key.region, front: front)
        let now = front.replication.now
        return front.replication.withStorage { storage -> String? in
            guard let count = storage.kinesisStreams[key]?.records.count else { return nil }
            let sequence = sequenceNumber(count + 1)
            storage.kinesisStreams[key]?.records.append(Record(sequenceNumber: sequence, arrival: now, data: data, partitionKey: partitionKey))
            return sequence
        }
    }

    /// Whether `key`'s stream is there.
    package static func exists(_ key: Key, front: DynamoDBStandInFront) -> Bool {
        streams(account: key.account, region: key.region, front: front)[key] != nil
    }

    /// The partition key a DynamoDB change goes under: the MD5 of the table's name and the item's key, in hex.
    static func partitionKey(table: String, keyText: String) -> String {
        Insecure.MD5.hash(data: Data((table + keyText).utf8)).map { String(format: "%02X", $0) }.joined()
    }

    // MARK: Errors and rules

    static func notFound(_ key: Key) -> DynamoDBStandInServiceRefusal {
        DynamoDBStandInServiceRefusal(code: "ResourceNotFoundException", message: "Stream \(key.name) under account \(key.account) not found.")
    }

    static func invalid(_ message: String) -> DynamoDBStandInServiceRefusal {
        DynamoDBStandInServiceRefusal(code: "InvalidArgumentException", message: message)
    }

    /// This file's rules.
    static let rules: [DynamoDBStandInRule] = [service]

    /// The fake Kinesis.
    static let service = DynamoDBStandInRule(
        "kinesis.service", sources: ["https://docs.aws.amazon.com/kinesis/latest/APIReference/API_GetRecords.html",
                                     "https://docs.aws.amazon.com/kinesis/latest/APIReference/API_ListStreams.html"],
        summary: "Kinesis Data Streams answers ListStreams, DescribeStreamSummary, DescribeStream, ListShards, CreateStream, DeleteStream, "
            + "GetShardIterator, GetRecords and PutRecord over AWS JSON 1.1 (Kinesis_20131202.<Action>); other actions are gaps. Every account "
            + "has puggledb-changes in every region; streams are ACTIVE at once with one shard and 24 hours' retention, and keep every record. "
            + "Sequence numbers are 56 digits, iterators base64 and opaque. A missing stream is ResourceNotFoundException \"Stream <name> under "
            + "account <account> not found.\"; bad input is InvalidArgumentException in the stand-in's words.", runSheet: "q15")
}
