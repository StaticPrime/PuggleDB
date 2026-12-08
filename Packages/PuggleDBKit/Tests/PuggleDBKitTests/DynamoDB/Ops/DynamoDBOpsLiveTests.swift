@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// What the Ops area's live suites share: a client on the run's account through the stand-in's front, tables with a
/// stream, and skipping what the stand-in doesn't play yet.
enum DynamoDBOpsLive {
    /// A client on the run's account in the run's region, through the stand-in's front, signing for the real hosts.
    static func client() throws -> DynamoDBClient {
        try DynamoDBStandInClientLiveTests.client(DynamoDBProfile(deployment: .aws, region: DynamoDBLive.region), keys: try #require(DynamoDBLive.credentials))
    }

    /// The CreateTable body of an on-demand table keyed by the string `pk`, with a stream of new and old images.
    static func streamTableBody(_ table: String) -> DynamoDBStandInJSON {
        [
            "TableName": .string(table), "BillingMode": "PAY_PER_REQUEST",
            "AttributeDefinitions": [["AttributeName": "pk", "AttributeType": "S"]], "KeySchema": [["AttributeName": "pk", "KeyType": "HASH"]],
            "StreamSpecification": ["StreamEnabled": true, "StreamViewType": "NEW_AND_OLD_IMAGES"],
        ]
    }

    /// Makes a table with a stream through the front and waits until it's ACTIVE.
    static func makeStreamTable(_ label: String) async throws -> String {
        let table = DynamoDBLive.tableName(label)
        try await DynamoDBLive.createTable(streamTableBody(table))
        return table
    }

    static func deleteTable(_ table: String) async {
        guard let keys = DynamoDBLive.credentials else { return }
        try? await DynamoDBStandInClientLiveTests.deleteTable(table, keys: keys)
    }

    /// Three inserts, a change to the second item and the third deleted: five records, in that order.
    static func writeChanges(_ table: String, client: DynamoDBClient) async throws {
        for (index, name) in ["Biscuit", "Noodle", "Pickle"].enumerated() {
            _ = try await client.send(DynamoDBPutItemRequest(tableName: table, item: ["pk": .string("pup#\(index)"), "name": .string(name)]))
        }
        _ = try await client.send(DynamoDBPutItemRequest(tableName: table, item: ["pk": .string("pup#1"), "name": .string("Noodle"), "age": .number(DynamoDBNumber(3))]))
        _ = try await client.send(DynamoDBDeleteItemRequest(tableName: table, key: ["pk": .string("pup#2")]))
    }

    /// Reads the whole stream from its oldest record until `count` records came or the reader caught up twice.
    static func readAll(_ reader: DynamoDBStreamReader, count: Int) async throws -> [DynamoDBStreamRecord] {
        var records: [DynamoDBStreamRecord] = []
        var caughtUp = 0
        for _ in 0..<40 {
            let batch = try await reader.read(limit: 100)
            records += batch.records
            if records.count >= count || batch.isFinished { break }
            if batch.isCaughtUp {
                caughtUp += 1
                if caughtUp > 2, records.count >= count { break }
                try await Task.sleep(for: .milliseconds(250))
            }
        }
        return records
    }

    /// Whether an error is the stand-in saying it doesn't play an operation or a service yet.
    static func gap(_ error: any Error) -> String? {
        guard let error = error as? DynamoDBError, error.code == "UnknownOperationException", error.message.contains("stand-in") else { return nil }
        return error.message
    }

    /// Runs `body`; when the stand-in doesn't play what it sends yet, cancels the test with the gap's own sentence.
    static func unlessGap<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch {
            if let gap = gap(error) { try Test.cancel("Stand-in gap: \(gap)") }
            throw error
        }
    }
}

// MARK: DynamoDB Streams

@Suite("Live: the Ops area's DynamoDB Streams reader through the stand-in's front", .enabled(if: DynamoDBLive.isAvailable), .serialized,
       .timeLimit(.minutes(2)))
struct DynamoDBOpsStreamsLiveTests {
    @Test("A table's stream is listed and described, and reading the whole stream from its oldest record gives the inserts, the change and the deletion in order, with new and old images: catches the reader and DynamoDB Streams disagreeing about iterators or shards")
    func wholeStream() async throws {
        let client = try DynamoDBOpsLive.client()
        let table = try await DynamoDBOpsLive.makeStreamTable("ops-stream")
        defer { Task { await DynamoDBOpsLive.deleteTable(table) } }
        try await DynamoDBOpsLive.writeChanges(table, client: client)

        let streams = try await DynamoDBStreams.streams(of: table, client: client)
        let summary = try #require(streams.first)
        #expect(streams.count == 1 && summary.tableName == table)
        let stream = try await DynamoDBStreams.describe(summary.arn, client: client)
        #expect(stream.viewType == "NEW_AND_OLD_IMAGES" && stream.status == "ENABLED" && !stream.shards.isEmpty)
        #expect(DynamoDBShardTree(stream.shards).openCount >= 1)

        let reader = DynamoDBStreamReader(client: client, stream: stream)
        let records = try await DynamoDBOpsLive.readAll(reader, count: 5)
        try #require(records.map(\.eventName) == ["INSERT", "INSERT", "INSERT", "MODIFY", "REMOVE"])
        #expect(records.map { $0.keys["pk"] } == ["pup#0", "pup#1", "pup#2", "pup#1", "pup#2"].map { Optional(DynamoDBValue.string($0)) })
        #expect(records[3].oldImage?["age"] == nil && records[3].newImage?["age"] == .number(DynamoDBNumber(3)) && records[3].changedAttributes == ["age"])
        #expect(records[4].newImage == nil && records[4].oldImage?["name"] == .string("Pickle") && !records[4].isTimeToLiveDeletion)
        #expect(zip(records, records.dropFirst()).allSatisfy { DynamoDBSequenceNumber.precedes($0.sequenceNumber, $1.sequenceNumber) || $0.shardID != $1.shardID })
    }

    @Test("An item Time to Live deleted comes as a REMOVE by the service, which the viewer calls Deleted by TTL, while an item deleted by a caller doesn't: catches the stream's userIdentity read wrongly")
    func timeToLiveDeletion() async throws {
        let client = try DynamoDBOpsLive.client()
        let keys = try #require(DynamoDBLive.credentials)
        let url = try #require(DynamoDBLive.awsURL)
        let table = try await DynamoDBOpsLive.makeStreamTable("ops-ttl")
        defer { Task { await DynamoDBOpsLive.deleteTable(table) } }
        let enabled = try await DynamoDBStandInTestSupport.send(url, "UpdateTimeToLive", [
            "TableName": .string(table), "TimeToLiveSpecification": ["Enabled": true, "AttributeName": "expires"],
        ], credentials: keys, region: DynamoDBLive.region)
        #expect(enabled.status == 200, "\(enabled.text)")
        let past = DynamoDBNumber(Int(Date().timeIntervalSince1970) - 3600)
        _ = try await client.send(DynamoDBPutItemRequest(tableName: table, item: ["pk": .string("expired"), "expires": .number(past)]))
        _ = try await client.send(DynamoDBPutItemRequest(tableName: table, item: ["pk": .string("deleted")]))
        _ = try await client.send(DynamoDBDeleteItemRequest(tableName: table, key: ["pk": .string("deleted")]))

        let arn = try #require(try await DynamoDBStreams.streams(of: table, client: client).first?.arn)
        let reader = DynamoDBStreamReader(client: client, stream: try await DynamoDBStreams.describe(arn, client: client))
        var records: [DynamoDBStreamRecord] = []
        let deadline = Date().addingTimeInterval(60)
        while !records.contains(where: \.isTimeToLiveDeletion), Date() < deadline {
            records += try await reader.read(limit: 100).records
            if !records.contains(where: \.isTimeToLiveDeletion) { try await Task.sleep(for: .seconds(1)) }
        }
        if !records.contains(where: \.isTimeToLiveDeletion) {
            try Test.cancel("DynamoDB local hadn't deleted the expired item by Time to Live within 60 seconds: \(records.map(\.eventName))")
        }
        let byTTL = try #require(records.first { $0.isTimeToLiveDeletion })
        #expect(byTTL.eventName == "REMOVE" && byTTL.keys["pk"] == .string("expired") && byTTL.eventWords == "Deleted by TTL")
        #expect(byTTL.principalType == "Service" && byTTL.principalID == "dynamodb.amazonaws.com")
        let byCaller = try #require(records.first { $0.eventName == "REMOVE" && $0.keys["pk"] == .string("deleted") })
        #expect(!byCaller.isTimeToLiveDeletion && byCaller.eventWords != "Deleted by TTL")
    }

    @Test("Reading from now on gives nothing until the table changes, then that change; one shard from a sequence number gives the records from there: catches LATEST and AT_SEQUENCE_NUMBER positioned wrongly")
    func positions() async throws {
        let client = try DynamoDBOpsLive.client()
        let table = try await DynamoDBOpsLive.makeStreamTable("ops-latest")
        defer { Task { await DynamoDBOpsLive.deleteTable(table) } }
        _ = try await client.send(DynamoDBPutItemRequest(tableName: table, item: ["pk": .string("before")]))
        let arn = try #require(try await DynamoDBStreams.streams(of: table, client: client).first?.arn)
        let stream = try await DynamoDBStreams.describe(arn, client: client)

        let latest = DynamoDBStreamReader(client: client, stream: stream, start: .latest)
        let first = try await latest.read(limit: 100)
        #expect(first.records.isEmpty && first.isCaughtUp)
        _ = try await client.send(DynamoDBPutItemRequest(tableName: table, item: ["pk": .string("after")]))
        let later = try await DynamoDBOpsLive.readAll(latest, count: 1)
        #expect(later.map { $0.keys["pk"] } == [.string("after")])

        let all = try await DynamoDBOpsLive.readAll(DynamoDBStreamReader(client: client, stream: stream), count: 2)
        let second = try #require(all.last)
        let shard = DynamoDBStreamReader(client: client, stream: stream, scope: .shard(second.shardID), start: .atSequenceNumber(second.sequenceNumber))
        let fromThere = try await DynamoDBOpsLive.readAll(shard, count: 1)
        #expect(fromThere.first?.sequenceNumber == second.sequenceNumber && fromThere.first?.keys["pk"] == .string("after"))
        let after = DynamoDBStreamReader(client: client, stream: stream, scope: .shard(second.shardID), start: .afterSequenceNumber(second.sequenceNumber))
        #expect(try await after.read(limit: 100).records.isEmpty)
    }
}

/// The reader on DynamoDB local itself, as a DynamoDB local connection reads a stream.
@Suite("Live: the Ops area's DynamoDB Streams reader on DynamoDB local", .enabled(if: DynamoDBLive.hasLocal), .serialized, .timeLimit(.minutes(2)))
struct DynamoDBOpsLocalStreamsLiveTests {
    @Test("A DynamoDB local table's stream reads from its oldest record in order, through the streams endpoint a local connection uses: catches the local streams endpoint or its replies read wrongly")
    func localStream() async throws {
        let session = try await DynamoDBLocalTables.session()
        let client = session.client
        let table = DynamoDBLive.tableName("ops-local-stream")
        try await DynamoDBLocalTables.create(DynamoDBOpsTestStreamTableRequest(tableName: table), table: table, client: client)
        do {
            try await DynamoDBOpsLive.writeChanges(table, client: client)
            let arn = try #require(try await DynamoDBStreams.streams(of: table, client: client).first?.arn)
            let stream = try await DynamoDBStreams.describe(arn, client: client)
            let records = try await DynamoDBOpsLive.readAll(DynamoDBStreamReader(client: client, stream: stream), count: 5)
            try #require(records.map(\.eventName) == ["INSERT", "INSERT", "INSERT", "MODIFY", "REMOVE"])
            #expect(records[3].changedAttributes == ["age"])
        } catch {
            _ = try? await client.send(DynamoDBTestDeleteTableRequest(tableName: table))
            await session.close()
            throw error
        }
        _ = try await client.send(DynamoDBTestDeleteTableRequest(tableName: table))
        await session.close()
    }
}

/// CreateTable on DynamoDB local for a table keyed by the string `pk` with a stream of new and old images.
struct DynamoDBOpsTestStreamTableRequest: DynamoDBRequest {
    static let service = DynamoDBService.dynamoDB
    static let operation = "CreateTable"
    var tableName: String
    var isWrite: Bool { true }

    func body() throws -> Data {
        Data(#"""
        {"TableName":"\#(tableName)","BillingMode":"PAY_PER_REQUEST",
         "KeySchema":[{"AttributeName":"pk","KeyType":"HASH"}],"AttributeDefinitions":[{"AttributeName":"pk","AttributeType":"S"}],
         "StreamSpecification":{"StreamEnabled":true,"StreamViewType":"NEW_AND_OLD_IMAGES"}}
        """#.utf8)
    }

    static func response(from data: Data) throws -> Data { data }
}

// MARK: CloudWatch metrics

@Suite("Live: the Ops area's metric charts through the stand-in's CloudWatch", .enabled(if: DynamoDBLive.isAvailable), .serialized,
       .timeLimit(.minutes(2)))
struct DynamoDBOpsMetricsLiveTests {
    @Test("After writes, reads and queries, a table's charts show the capacity it consumed and its latency by operation, as ListMetrics and GetMetricData give them: catches the charts' queries, periods or dimensions not matching what CloudWatch keeps")
    func tableCharts() async throws {
        let client = try DynamoDBOpsLive.client()
        let table = try await DynamoDBLive.makeTable("ops-metrics")
        defer { Task { await DynamoDBOpsLive.deleteTable(table) } }
        for index in 0..<5 {
            _ = try await client.send(DynamoDBPutItemRequest(tableName: table, item: ["pk": .string("pup#\(index)"), "name": .string("Pup \(index)")]))
            _ = try await client.send(DynamoDBGetItemRequest(tableName: table, key: ["pk": .string("pup#\(index)")], consistentRead: true))
        }
        let description = DynamoDBOpsTable(try await client.send(DynamoDBDescribeTableRequest(tableName: table)), connectionRegion: DynamoDBLive.region)

        let reading = try await DynamoDBOpsLive.unlessGap {
            try await DynamoDBMetrics.read(.table(table), table: description, window: .hour, client: client)
        }
        #expect(reading.listed.contains { $0.name == "ConsumedWriteCapacityUnits" && $0.dimensions.count == 1 })
        let ids = reading.drawings.map(\.id)
        #expect(ids.starts(with: ["read", "write", "throttles"]) && ids.contains("latency") && ids.contains("conditions"))
        let write = try #require(reading.drawings.first { $0.id == "write" })
        let read = try #require(reading.drawings.first { $0.id == "read" })
        #expect(write.problems.isEmpty && read.problems.isEmpty)
        // Five 1-unit writes and five strongly consistent 1-unit reads, per second over one-minute points.
        let written = (write.lines.first?.points ?? []).map(\.value).reduce(0, +) * 60
        let readUnits = (read.lines.first?.points ?? []).map(\.value).reduce(0, +) * 60
        #expect(abs(written - 5) < 0.01 && abs(readUnits - 5) < 0.01, "\(written) \(readUnits)")
        let latency = try #require(reading.drawings.first { $0.id == "latency" })
        #expect(Set(latency.lines.map(\.label)).isSuperset(of: ["GetItem", "PutItem"]) && latency.lines.allSatisfy { !$0.points.isEmpty })

        let p99 = try await DynamoDBMetrics.read(.table(table), table: description, window: .hour, latencyStat: "p99", listed: reading.listed, client: client)
        #expect(p99.drawings.first { $0.id == "latency" }?.problems.isEmpty == true)
    }
}

// MARK: Contributor Insights

@Suite("Live: the Ops area's Contributor Insights through the stand-in", .enabled(if: DynamoDBLive.isAvailable), .serialized,
       .timeLimit(.minutes(2)))
struct DynamoDBOpsInsightsLiveTests {
    @Test("Contributor Insights turns on for a table, is followed until ENABLED with its rules, reports the most accessed key first, and turns off: catches the requests, the rules' names or the report read wrongly")
    func tableInsights() async throws {
        let client = try DynamoDBOpsLive.client()
        let table = try await DynamoDBLive.makeTable("ops-insights")
        defer { Task { await DynamoDBOpsLive.deleteTable(table) } }
        let before = try await DynamoDBContributorInsightsReading.read(table: table, indexes: [], client: client)
        #expect(before.map(\.status) == ["DISABLED"] && before.first?.isEnabled == false)

        let turning = try await DynamoDBOpsLive.unlessGap {
            try await client.send(DynamoDBUpdateContributorInsightsRequest(tableName: table, enable: true, mode: .accessedAndThrottledKeys))
        }
        #expect(turning.status == "ENABLING")
        let on = try await DynamoDBContributorInsightsReading.waitUntilSettled(table: table, index: nil, client: client, timeout: 30)
        #expect(on.status == "ENABLED" && on.mode == .accessedAndThrottledKeys)
        #expect(on.rules.map(\.kind) == [.accessedPartitionKeys, .throttledPartitionKeys], "\(on.ruleNames)")

        for (key, times) in [("pup#1", 4), ("pup#2", 1)] {
            for _ in 0..<times { _ = try await client.send(DynamoDBPutItemRequest(tableName: table, item: ["pk": .string(key)])) }
        }
        let found = try await DynamoDBContributorInsightsReading.reports(on.rules, window: .hour, client: client)
        #expect(found.problems.isEmpty, "\(found.problems)")
        let accessed = try #require(on.rules.first { $0.kind == .accessedPartitionKeys })
        let report = try #require(found.reports[accessed.name])
        #expect(report.contributors.map(\.keys) == [["pup#1"], ["pup#2"]], "\(report.contributors)")
        #expect((report.contributors.first?.total ?? 0) > (report.contributors.last?.total ?? 0))

        _ = try await client.send(DynamoDBUpdateContributorInsightsRequest(tableName: table, enable: false))
        let off = try await DynamoDBContributorInsightsReading.waitUntilSettled(table: table, index: nil, client: client, timeout: 30)
        #expect(off.status == "DISABLED")
    }

    @Test("Contributor Insights on a global secondary index in throttled keys mode makes only its throttled rule, named for the index: catches the index's rules mixed up with the table's")
    func indexInsights() async throws {
        let client = try DynamoDBOpsLive.client()
        let table = DynamoDBLive.tableName("ops-insights-index")
        try await DynamoDBLive.createTable([
            "TableName": .string(table), "BillingMode": "PAY_PER_REQUEST",
            "AttributeDefinitions": [["AttributeName": "pk", "AttributeType": "S"], ["AttributeName": "status", "AttributeType": "S"]],
            "KeySchema": [["AttributeName": "pk", "KeyType": "HASH"]],
            "GlobalSecondaryIndexes": [["IndexName": "by-status", "KeySchema": [["AttributeName": "status", "KeyType": "HASH"]],
                                        "Projection": ["ProjectionType": "ALL"]]],
        ])
        defer { Task { await DynamoDBOpsLive.deleteTable(table) } }
        _ = try await DynamoDBOpsLive.unlessGap {
            try await client.send(DynamoDBUpdateContributorInsightsRequest(tableName: table, indexName: "by-status", enable: true, mode: .throttledKeys))
        }
        let on = try await DynamoDBContributorInsightsReading.waitUntilSettled(table: table, index: "by-status", client: client, timeout: 30)
        #expect(on.status == "ENABLED" && on.mode == .throttledKeys && on.rules.map(\.kind) == [.throttledPartitionKeys], "\(on.ruleNames)")
        #expect(on.ruleNames.allSatisfy { $0.contains("\(table)-by-status") })
        let all = try await DynamoDBContributorInsightsReading.read(table: table, indexes: ["by-status"], client: client)
        #expect(all.map(\.indexName) == [nil, "by-status"] && all.map(\.status) == ["DISABLED", "ENABLED"])
        _ = try await client.send(DynamoDBUpdateContributorInsightsRequest(tableName: table, indexName: "by-status", enable: false))
        _ = try await DynamoDBContributorInsightsReading.waitUntilSettled(table: table, index: "by-status", client: client, timeout: 30)
    }
}

// MARK: Kinesis Data Streams destinations

@Suite("Live: the Ops area's Kinesis destinations through the stand-in", .enabled(if: DynamoDBLive.isAvailable), .serialized, .timeLimit(.minutes(2)))
struct DynamoDBOpsKinesisLiveTests {
    @Test("The region's data streams are listed; a destination is turned on, followed until ACTIVE, its change times made precise to the microsecond, and turned off: catches the requests or the settling read wrongly")
    func destination() async throws {
        let client = try DynamoDBOpsLive.client()
        let table = try await DynamoDBLive.makeTable("ops-kinesis")
        defer { Task { await DynamoDBOpsLive.deleteTable(table) } }
        let streams = try await DynamoDBOpsLive.unlessGap { try await DynamoDBKinesisDestinations.streams(client: client) }
        let stream = try #require(streams.first { $0.name == "puggledb-changes" }, "\(streams.map(\.name))")
        #expect(stream.arn.hasPrefix("arn:aws:kinesis:\(DynamoDBLive.region):") && stream.status == "ACTIVE")
        #expect(try await client.send(DynamoDBDescribeKinesisDestinationsRequest(tableName: table)).isEmpty)

        _ = try await DynamoDBOpsLive.unlessGap {
            try await client.send(DynamoDBEnableKinesisDestinationRequest(tableName: table, streamARN: stream.arn, precision: .millisecond))
        }
        let on = try await DynamoDBKinesisDestinations.waitUntilSettled(table: table, client: client, timeout: 30)
        let active = try #require(on.first { $0.streamARN == stream.arn })
        #expect(active.status == "ACTIVE" && active.precision == .millisecond && active.streamName == "puggledb-changes")

        _ = try await client.send(DynamoDBUpdateKinesisDestinationRequest(tableName: table, streamARN: stream.arn, precision: .microsecond))
        let precise = try await DynamoDBKinesisDestinations.waitUntilSettled(table: table, client: client, timeout: 30)
        #expect(precise.first { $0.streamARN == stream.arn }.map { $0.status == "ACTIVE" && $0.precision == .microsecond } == true, "\(precise)")

        _ = try await client.send(DynamoDBDisableKinesisDestinationRequest(tableName: table, streamARN: stream.arn))
        let off = try await DynamoDBKinesisDestinations.waitUntilSettled(table: table, client: client, timeout: 30)
        #expect(off.first { $0.streamARN == stream.arn }.map { $0.status == "DISABLED" && !$0.isOn } == true, "\(off)")
    }
}

// MARK: Global table replicas

@Suite("Live: the Ops area's global table replicas through the stand-in", .enabled(if: DynamoDBLive.isAvailable), .serialized, .timeLimit(.minutes(3)))
struct DynamoDBOpsReplicasLiveTests {
    @Test("A regional table gets a replica in another region with its own read limit, followed until ACTIVE; the replica's region describes the same global table; its table class changes; deleting it leaves a table of one region: catches ReplicaUpdates or the settling read wrongly")
    func eventualReplica() async throws {
        let client = try DynamoDBOpsLive.client()
        let other = try #require(DynamoDBLive.replicaRegions.first, "The run names no replica regions.")
        let table = try await DynamoDBOpsLive.makeStreamTable("ops-replica")
        defer { Task { await DynamoDBOpsLive.deleteTable(table) } }
        let regional = DynamoDBOpsTable(try await client.send(DynamoDBDescribeTableRequest(tableName: table)), connectionRegion: DynamoDBLive.region)
        let shape = try await DynamoDBGlobalTables.shape(of: regional, client: client)
        #expect(shape.shape == .regional)
        #expect(DynamoDBGlobalTables.addRefusal(regional, shape: shape.shape, profile: client.profile) == nil)

        let sent = try await client.send(DynamoDBReplicaUpdatesRequest(tableName: table, changes: [
            .create(DynamoDBReplicaSettings(regionName: other, maxReadRequestUnits: 50)),
        ]))
        let changing = DynamoDBOpsTable(sent, connectionRegion: DynamoDBLive.region)
        #expect(!changing.isSettled)
        let added = try await DynamoDBGlobalTables.waitUntilSettled(table, client: client, timeout: 60)
        let replica = try #require(added.globalTable.replicas.first { $0.regionName == other })
        #expect(replica.isActive && added.globalTable.version == DynamoDBGlobalTables.currentVersion && added.isSettled)
        #expect(replica.maxReadRequestUnitsOverride == 50, "\(replica)")
        let there = DynamoDBOpsTable(try await client.inRegion(other).send(DynamoDBDescribeTableRequest(tableName: table)), connectionRegion: other)
        #expect(there.region == other && there.globalTable.replicasWithOwn(region: other, status: there.status).map(\.regionName).sorted()
            == [DynamoDBLive.region, other].sorted())

        var settings = DynamoDBReplicaSettings(replica)
        settings.tableClass = "STANDARD_INFREQUENT_ACCESS"
        _ = try await client.send(DynamoDBReplicaUpdatesRequest(tableName: table, changes: [.update(settings)]))
        let changed = try await DynamoDBGlobalTables.waitUntilSettled(table, client: client, timeout: 60)
        #expect(changed.globalTable.replicas.first { $0.regionName == other }?.tableClass == "STANDARD_INFREQUENT_ACCESS")
        #expect(DynamoDBGlobalTables.deleteRefusal(changed, region: DynamoDBLive.region, shape: .current(changed.globalTable), profile: client.profile) != nil)

        _ = try await client.send(DynamoDBReplicaUpdatesRequest(tableName: table, changes: [.delete(region: other)]))
        let removed = try await DynamoDBGlobalTables.waitUntilSettled(table, client: client, timeout: 60)
        #expect(!removed.globalTable.isGlobal)
    }

    @Test("A multi-Region strong consistency global table is made in one request with a replica and a witness, refuses another replica in DynamoDB's words, and goes back to one region by deleting both: catches the consistency or the witness sent or read wrongly")
    func strongConsistency() async throws {
        let client = try DynamoDBOpsLive.client()
        let regions = DynamoDBLive.replicaRegions
        try #require(regions.count >= 2, "The run names fewer than two replica regions.")
        let (replicaRegion, witnessRegion) = (regions[0], regions[1])
        let table = try await DynamoDBOpsLive.makeStreamTable("ops-strong")
        defer { Task { await DynamoDBOpsLive.deleteTable(table) } }
        _ = try await client.send(DynamoDBReplicaUpdatesRequest(tableName: table, changes: [.create(DynamoDBReplicaSettings(regionName: replicaRegion))],
                                                                consistency: .strong, witness: .create(region: witnessRegion)))
        let strong = try await DynamoDBGlobalTables.waitUntilSettled(table, client: client, timeout: 60)
        #expect(strong.globalTable.consistency == .strong)
        #expect(strong.globalTable.witnesses.map(\.regionName) == [witnessRegion] && strong.globalTable.witnesses.allSatisfy { $0.status == "ACTIVE" })
        let shape = DynamoDBGlobalTableShape.current(strong.globalTable)
        #expect(DynamoDBGlobalTables.addRefusal(strong, shape: shape, profile: client.profile)?.contains("strong consistency") == true)
        #expect(DynamoDBGlobalTables.deleteRefusal(strong, region: replicaRegion, shape: shape, profile: client.profile) != nil)

        // DynamoDB itself refuses one replica alone, whatever PuggleDB would allow.
        await #expect(throws: DynamoDBError.self) {
            _ = try await client.send(DynamoDBReplicaUpdatesRequest(tableName: table, changes: [.delete(region: replicaRegion)]))
        }
        _ = try await client.send(DynamoDBReplicaUpdatesRequest(tableName: table, changes: [.delete(region: replicaRegion)],
                                                                witness: .delete(region: witnessRegion)))
        let back = try await DynamoDBGlobalTables.waitUntilSettled(table, client: client, timeout: 60)
        #expect(!back.globalTable.isGlobal && back.globalTable.witnesses.isEmpty)
    }
}
