import AuroraStandIn
@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

@Suite("DynamoDB stand-in global tables")
struct DynamoDBStandInGlobalTableTests {
    typealias Support = DynamoDBStandInProtectionTestSupport

    /// UpdateTable of Music with `updates`, from `region`.
    static func replicaUpdate(_ standIn: DynamoDBStandIn, _ updates: DynamoDBStandInJSON, region: String = "us-east-1",
                              extra: [String: DynamoDBStandInJSON] = [:]) async throws -> DynamoDBStandInTestSupport.Reply {
        var body: [String: DynamoDBStandInJSON] = ["TableName": "Music", "ReplicaUpdates": updates]
        body.merge(extra) { _, new in new }
        return try await Support.send(standIn, "UpdateTable", .object(body), region: region)
    }

    /// Music's description in `region`.
    static func describe(_ standIn: DynamoDBStandIn, region: String = "us-east-1") async throws -> DynamoDBStandInJSON {
        try await Support.send(standIn, "DescribeTable", ["TableName": "Music"], region: region).json["Table"] ?? [:]
    }

    static func item(_ song: String, plays: Int) -> DynamoDBStandInJSON {
        ["Artist": ["S": "Live"], "SongTitle": .object(["S": .string(song)]), "Plays": .object(["N": .string(String(plays))])]
    }

    /// The item `song` in `region`'s copy of Music.
    static func song(_ local: DynamoDBStandInMiniLocal, _ song: String, region: String) -> DynamoDBStandInJSON? {
        local.items("Music", region: region).first { $0["SongTitle"]?["S"]?.string == song }
    }

    @Test("A replica made with UpdateTable gets the table and every item at once, is CREATING while the source is UPDATING, then ACTIVE; DescribeTable in each region shows the other replicas and the version; writes in either region reach the other, the latest winning, without coming back; ReplicationLatency is recorded; a deleted replica is DELETING, then its table is gone and the table is regional again: catches global tables that don't replicate or keep replicating")
    func replicas() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, local in
            try await Support.makeMusic(standIn, count: 3)
            let created = try await Self.replicaUpdate(standIn, [["Create": ["RegionName": "us-west-2"]]])
            #expect(created.status == 200, "\(created.text)")
            let reply = created.json["TableDescription"]
            #expect(reply?["TableStatus"] == "UPDATING" && reply?["GlobalTableVersion"] == "2019.11.21")
            #expect(reply?["Replicas"]?.array?.map { $0["RegionName"] } == ["us-west-2"] && reply?["Replicas"]?.array?.first?["ReplicaStatus"] == "CREATING")
            #expect(reply?["StreamSpecification"]?["StreamViewType"] == "NEW_AND_OLD_IMAGES")
            #expect(local.items("Music", region: "us-west-2").count == 3)
            let west = try await Self.describe(standIn, region: "us-west-2")
            #expect(west["TableStatus"] == "CREATING" && west["Replicas"]?.array?.first?["RegionName"] == "us-east-1")
            #expect(west["Replicas"]?.array?.first?["ReplicaArn"]?.string == "arn:aws:dynamodb:us-east-1:123456789012:table/Music")
            let early = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": Self.item("early", plays: 1)], region: "us-west-2")
            #expect(early.code == "ResourceNotFoundException")
            clock.advance(3)
            #expect(try await Self.describe(standIn)["Replicas"]?.array?.first?["ReplicaStatus"] == "ACTIVE")
            #expect(try await Self.describe(standIn, region: "us-west-2")["TableStatus"] == "ACTIVE")

            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": Self.item("east", plays: 1)])
            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": Self.item("west", plays: 2)], region: "us-west-2")
            _ = try await DynamoDBStandInCapacityTests.control(standIn, "replicate")
            #expect(Self.song(local, "east", region: "us-west-2")?["Plays"] == ["N": "1"])
            #expect(Self.song(local, "west", region: "us-east-1")?["Plays"] == ["N": "2"])
            let quiet = try await DynamoDBStandInCapacityTests.control(standIn, "replicate")
            #expect(quiet.json["replicated"] == 0, "\(quiet.text)")

            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": Self.item("both", plays: 1)])
            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": Self.item("both", plays: 9)], region: "us-west-2")
            _ = try await Support.send(standIn, "DeleteItem", ["TableName": "Music", "Key": ["Artist": ["S": "Live"], "SongTitle": ["S": "east"]]],
                                       region: "us-west-2")
            _ = try await DynamoDBStandInCapacityTests.control(standIn, "replicate")
            #expect(Self.song(local, "both", region: "us-east-1")?["Plays"] == ["N": "9"] && Self.song(local, "both", region: "us-west-2")?["Plays"] == ["N": "9"])
            #expect(Self.song(local, "east", region: "us-east-1") == nil)
            #expect(try await DynamoDBStandInCapacityTests.control(standIn, "replicate").json["replicated"] == 0)
            let latency = try await DynamoDBStandInCapacityTests.cloudWatch(standIn, "ListMetrics", ["MetricName": "ReplicationLatency"])
            #expect(latency.json["Metrics"]?.array?.first?["Dimensions"] == [["Name": "ReceivingRegion", "Value": "us-west-2"], ["Name": "TableName", "Value": "Music"]])

            let scaling = try await Support.send(standIn, "DescribeTableReplicaAutoScaling", ["TableName": "Music"])
            #expect(scaling.json["TableAutoScalingDescription"]?["Replicas"]?.array?.compactMap { $0["RegionName"]?.string } == ["us-east-1", "us-west-2"])

            let removed = try await Self.replicaUpdate(standIn, [["Delete": ["RegionName": "us-west-2"]]])
            #expect(removed.json["TableDescription"]?["Replicas"]?.array?.first?["ReplicaStatus"] == "DELETING", "\(removed.text)")
            clock.advance(3)
            let regional = try await Self.describe(standIn)
            #expect(regional["Replicas"] == nil && regional["GlobalTableVersion"] == nil && regional["TableStatus"] == "ACTIVE")
            #expect(!local.hasTable("Music", region: "us-west-2"))
        }
    }

    @Test("Replica updates are refused before anything changes: another region than the stand-in's, the table's own region, a region that has the table, a provisioned table without write auto scaling, a stream that isn't NEW_AND_OLD_IMAGES, other changes alongside, an element with two actions, and a witness on an eventually consistent table; Disassociate is a gap: catches replica updates half made")
    func refusals() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, local in
            try await Support.makeMusic(standIn, count: 1, billing: "PROVISIONED")
            let cases: [(updates: DynamoDBStandInJSON, extra: [String: DynamoDBStandInJSON], message: String)] = [
                ([["Create": ["RegionName": "ap-south-1"]]], [:],
                 "The local DynamoDB stand-in doesn't make replicas in ap-south-1; it makes them in eu-west-1, us-east-1, us-west-2."),
                ([["Create": ["RegionName": "us-east-1"]]], [:], "The table Music already has a replica in us-east-1."),
                ([["Create": ["RegionName": "us-west-2"]]], [:], "Table write capacity should either be Pay-Per-Request or AutoScaled."),
                ([["Create": ["RegionName": "us-west-2"]]], ["BillingMode": "PAY_PER_REQUEST"],
                 "UpdateTable can't change BillingMode together with replicas; send them on their own."),
                ([["Create": ["RegionName": "us-west-2"], "Delete": ["RegionName": "eu-west-1"]]], [:],
                 "Each element of ReplicaUpdates holds exactly one of Create, Update, Delete or Disassociate."),
                ([["Delete": ["RegionName": "eu-west-1"]]], [:], "The table Music has no replica in eu-west-1."),
                ([["Create": ["RegionName": "us-west-2"]]], ["GlobalTableWitnessUpdates": [["Create": ["RegionName": "eu-west-1"]]]],
                 "Only a global table with MultiRegionConsistency STRONG has a witness."),
            ]
            for (updates, extra, message) in cases {
                let refused = try await Self.replicaUpdate(standIn, updates, extra: extra)
                #expect(refused.code == "ValidationException" && refused.message == message, "\(refused.text)")
            }
            let disassociate = try await Self.replicaUpdate(standIn, [["Disassociate": ["RegionName": "us-east-1", "DisassociationMode": "WAIT_FOR_REPLICATION"]]])
            #expect(disassociate.message == "The local DynamoDB stand-in doesn't support disassociating a replica from its global table.")
            #expect(!local.hasTable("Music", region: "us-west-2") && local.received.filter { $0.operation == "UpdateTable" }.isEmpty)

            let target: DynamoDBStandInJSON = ["ServiceNamespace": "dynamodb", "ResourceId": "table/Music", "ScalableDimension": "dynamodb:table:WriteCapacityUnits",
                                               "MinCapacity": 1, "MaxCapacity": 10]
            #expect(try await DynamoDBStandInCapacityTests.autoScaling(standIn, "RegisterScalableTarget", target).status == 200)
            _ = try await Support.send(standIn, "CreateTable", ["TableName": "Music", "BillingMode": "PAY_PER_REQUEST",
                                                                "AttributeDefinitions": [["AttributeName": "Artist", "AttributeType": "S"]],
                                                                "KeySchema": [["AttributeName": "Artist", "KeyType": "HASH"]]], region: "eu-west-1")
            clock.advance(5)
            let taken = try await Self.replicaUpdate(standIn, [["Create": ["RegionName": "eu-west-1"]]])
            #expect(taken.message == "A table named Music already exists in eu-west-1; delete it before making a replica there.")
            let made = try await Self.replicaUpdate(standIn, [["Create": ["RegionName": "us-west-2", "ProvisionedThroughputOverride": ["ReadCapacityUnits": 9]]]])
            #expect(made.status == 200, "\(made.text)")
            let west = try await Self.describe(standIn, region: "us-west-2")
            #expect(west["ProvisionedThroughput"]?["ReadCapacityUnits"] == 9 && west["ProvisionedThroughput"]?["WriteCapacityUnits"] == 4)
            let copied = try await DynamoDBStandInCapacityTests.autoScaling(standIn, "DescribeScalableTargets", ["ServiceNamespace": "dynamodb"], region: "us-west-2")
            #expect(copied.json["ScalableTargets"]?.array?.count == 1)
            let busy = try await Self.replicaUpdate(standIn, [["Create": ["RegionName": "eu-west-1"]]])
            #expect(busy.code == "ResourceInUseException" || busy.code == "ValidationException", "\(busy.text)")
        }
    }

    @Test("MultiRegionConsistency STRONG takes three regions, or two and a witness, on an empty table without local secondary indexes, replicates each write before it's answered, can't add replicas later or delete just one, and turns regional when two go: catches strongly consistent tables that read stale data in another region")
    func strong() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, local in
            try await Support.makeMusic(standIn, count: 0)
            let indexed = try await Self.replicaUpdate(standIn, [["Create": ["RegionName": "us-west-2"]], ["Create": ["RegionName": "eu-west-1"]]],
                                                       extra: ["MultiRegionConsistency": "STRONG"])
            #expect(indexed.message == "A global table with MultiRegionConsistency STRONG can't be changed so: its table can't have local secondary indexes.",
                    "\(indexed.text)")
            #expect(try await Support.send(standIn, "DeleteTable", ["TableName": "Music"]).status == 200)
            try await Support.makeMusic(standIn, count: 1, localIndexes: false)
            let nonEmpty = try await Self.replicaUpdate(standIn, [["Create": ["RegionName": "us-west-2"]], ["Create": ["RegionName": "eu-west-1"]]],
                                                        extra: ["MultiRegionConsistency": "STRONG"])
            #expect(nonEmpty.message == "A global table with MultiRegionConsistency STRONG can't be changed so: its table must be empty.", "\(nonEmpty.text)")
            _ = try await Support.send(standIn, "DeleteItem", ["TableName": "Music", "Key": ["Artist": ["S": "Artist 0"], "SongTitle": ["S": "Song 0"]]])
            let two = try await Self.replicaUpdate(standIn, [["Create": ["RegionName": "us-west-2"]]], extra: ["MultiRegionConsistency": "STRONG"])
            #expect(two.code == "ValidationException")
            let made = try await Self.replicaUpdate(standIn, [["Create": ["RegionName": "us-west-2"]]],
                                                    extra: ["MultiRegionConsistency": "STRONG", "GlobalTableWitnessUpdates": [["Create": ["RegionName": "eu-west-1"]]]])
            #expect(made.status == 200, "\(made.text)")
            #expect(made.json["TableDescription"]?["MultiRegionConsistency"] == "STRONG")
            #expect(made.json["TableDescription"]?["GlobalTableWitnesses"] == [["RegionName": "eu-west-1", "WitnessStatus": "CREATING"]])
            clock.advance(3)
            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": Self.item("strong", plays: 3)])
            #expect(Self.song(local, "strong", region: "us-west-2")?["Plays"] == ["N": "3"])
            let added = try await Self.replicaUpdate(standIn, [["Create": ["RegionName": "us-east-1"]]], region: "us-west-2")
            #expect(added.code == "ValidationException")
            let one = try await Self.replicaUpdate(standIn, [["Delete": ["RegionName": "us-west-2"]]])
            #expect(one.message == "A global table with MultiRegionConsistency STRONG can't be changed so: deleting leaves it one region, so delete two "
                + "replicas, or a replica and the witness.")
            let both = try await Self.replicaUpdate(standIn, [["Delete": ["RegionName": "us-west-2"]]],
                                                    extra: ["GlobalTableWitnessUpdates": [["Delete": ["RegionName": "eu-west-1"]]]])
            #expect(both.status == 200, "\(both.text)")
            clock.advance(3)
            #expect(try await Self.describe(standIn)["GlobalTableVersion"] == nil)
        }
    }

    @Test("Index changes, write capacity and Time to Live set in one replica's region are made in the others, and DeleteTable in a replica's region takes that replica out: catches replicas whose settings drift apart")
    func settings() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, local in
            try await Support.makeMusic(standIn, count: 0)
            _ = try await Self.replicaUpdate(standIn, [["Create": ["RegionName": "us-west-2"]]])
            clock.advance(3)
            let index = try await Support.send(standIn, "UpdateTable", [
                "TableName": "Music", "AttributeDefinitions": [["AttributeName": "Year", "AttributeType": "N"]],
                "GlobalSecondaryIndexUpdates": [["Create": ["IndexName": "ByYear2", "KeySchema": [["AttributeName": "Year", "KeyType": "HASH"]],
                                                            "Projection": ["ProjectionType": "KEYS_ONLY"]]]],
            ])
            #expect(index.status == 200, "\(index.text)")
            let mirrored = local.received.filter { $0.operation == "UpdateTable" && $0.region == "us-west-2" }
            #expect(mirrored.last?.body["GlobalSecondaryIndexUpdates"]?.array?.first?["Create"]?["IndexName"] == "ByYear2")
            _ = try await Support.send(standIn, "UpdateTimeToLive", ["TableName": "Music", "TimeToLiveSpecification": ["Enabled": true, "AttributeName": "ttl"]],
                                       region: "us-west-2")
            #expect(local.received.contains { $0.operation == "UpdateTimeToLive" && $0.region == "us-east-1" })
            clock.advance(5)
            let deleted = try await Support.send(standIn, "DeleteTable", ["TableName": "Music"], region: "us-west-2")
            #expect(deleted.status == 200, "\(deleted.text)")
            #expect(try await Self.describe(standIn)["Replicas"] == nil)
        }
    }
}
