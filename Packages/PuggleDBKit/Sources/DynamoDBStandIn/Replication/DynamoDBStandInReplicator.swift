import AuroraStandIn
import Foundation

/// Keeps a global table's replicas in step, as DynamoDB's replication does: it reads each replica's DynamoDB Streams
/// records from where it left off and writes each changed item to the other replicas, the latest change of an item
/// winning when several regions changed it.
///
/// It runs before the reply to every write of a strongly consistent table; an eventually consistent table's writes
/// are carried before the account's next request reaches DynamoDB local, at settle, and on the control endpoint's
/// `POST replicate`, so nothing runs after the stand-in has answered. The writes it makes are remembered for 30 seconds, so their own stream records aren't sent back.
/// Each item it carries records ReplicationLatency in the region it came from, by ReceivingRegion.
package actor DynamoDBStandInReplicator {
    /// A write the replicator made: the item's key and image (or "REMOVE") in a region, so its stream record is passed
    /// over.
    package struct Echo: Sendable, Hashable {
        package var account: String
        package var table: String
        package var region: String
        package var key: String
        package var image: String
    }

    /// One change read from a replica's stream.
    struct Change: Sendable {
        var region: String
        var keys: DynamoDBStandInJSON
        var image: DynamoDBStandInJSON?
        var time: Double
        var sequence: String

        var keyText: String { DynamoDBStandInReplicator.canonical(keys).text }
        var imageText: String { image.map { DynamoDBStandInReplicator.canonical($0).text } ?? "REMOVE" }
    }

    /// Whether a drain is running, and the drains waiting for it: the actor alone doesn't keep two drains apart, as
    /// each waits on DynamoDB local.
    private var isBusy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    package init() {}

    private func acquire() async {
        guard isBusy else {
            isBusy = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func release() {
        if waiting.isEmpty {
            isBusy = false
        } else {
            waiting.removeFirst().resume()
        }
    }

    /// Catches every global table up.
    @discardableResult
    package func drainAll(front: DynamoDBStandInFront, scope: DynamoDBStandInScope = .everything) async -> Int {
        var carried = 0
        for key in front.replication.withStorage({ Array($0.globals.keys) }) where scope.contains(account: key.account, table: key.table) {
            carried += await drain(key, front: front)
        }
        return carried
    }

    /// Catches `key`'s replicas up with each other; returns how many changes it carried.
    @discardableResult
    package func drain(_ key: DynamoDBStandInGlobalTables.Key, front: DynamoDBStandInFront) async -> Int {
        await acquire()
        defer { release() }
        let state = front.replication
        state.withStorage { _ = $0.pending.remove(key) }
        guard let global = state.withStorage({ $0.globals[key] }) else { return 0 }
        let regions = global.replicas.values.filter { $0.status != "DELETING" }.map(\.region).sorted()
        guard regions.count > 1 else { return 0 }
        var changes: [Change] = []
        for region in regions {
            let replica = global.replicas[region]
            let read = await Self.read(table: key.table, account: key.account, region: region, from: replica?.positions ?? [:], front: front,
                                       streamARN: replica?.streamARN)
            state.withStorage { storage in
                storage.globals[key]?.replicas[region]?.positions = read.positions
                storage.globals[key]?.replicas[region]?.streamARN = read.streamARN
            }
            changes += read.records.compactMap { Self.change($0, region: region) }
        }
        let now = state.now
        let gathered = changes
        let fresh = state.withStorage { storage -> [Change] in
            storage.echoes = storage.echoes.filter { now.timeIntervalSince($0.value) < 30 }
            return gathered.filter { change in
                storage.echoes.removeValue(forKey: Echo(account: key.account, table: key.table, region: change.region, key: change.keyText,
                                                        image: change.imageText)) == nil
            }
        }
        var latest: [String: Change] = [:]
        for change in fresh {
            if let known = latest[change.keyText], Self.isEarlier(change, than: known) { continue }
            latest[change.keyText] = change
        }
        for change in latest.values.sorted(by: { Self.isEarlier($0, than: $1) }) {
            for target in regions where target != change.region {
                if let image = change.image {
                    _ = try? await front.local("PutItem", ["TableName": .string(key.table), "Item": image], account: key.account, region: target)
                } else {
                    _ = try? await front.local("DeleteItem", ["TableName": .string(key.table), "Key": change.keys], account: key.account, region: target)
                }
                let echo = Echo(account: key.account, table: key.table, region: target, key: change.keyText, image: change.imageText)
                state.withStorage { $0.echoes[echo] = now }
                if !global.isStrong {
                    let milliseconds = max(0, (Date().timeIntervalSince1970 - change.time) * 1000)
                    DynamoDBStandInMetrics.add(milliseconds, "ReplicationLatency", [DynamoDBStandInMetrics.Dimension("TableName", key.table),
                                                                                     DynamoDBStandInMetrics.Dimension("ReceivingRegion", target)],
                                               account: key.account, region: change.region, front: front)
                }
            }
        }
        return latest.count
    }

    /// An item with its sets' members in order, so the same item reads the same however DynamoDB local ordered them.
    static func canonical(_ value: DynamoDBStandInJSON) -> DynamoDBStandInJSON {
        switch value {
        case .object(let members):
            var ordered: [String: DynamoDBStandInJSON] = [:]
            for (name, member) in members {
                if ["SS", "NS", "BS"].contains(name), let elements = member.array {
                    ordered[name] = .array(elements.sorted { $0.text < $1.text })
                } else {
                    ordered[name] = canonical(member)
                }
            }
            return .object(ordered)
        case .array(let elements):
            return .array(elements.map(canonical))
        default:
            return value
        }
    }

    /// Whether `lhs` happened before `rhs`: by the time DynamoDB local gave the record, then by sequence number.
    static func isEarlier(_ lhs: Change, than rhs: Change) -> Bool {
        if lhs.time != rhs.time { return lhs.time < rhs.time }
        let width = max(lhs.sequence.count, rhs.sequence.count)
        func padded(_ text: String) -> String { String(repeating: "0", count: width - text.count) + text }
        return padded(lhs.sequence) < padded(rhs.sequence)
    }

    /// A stream record as a change: its keys, its new image (none for a removal), its time and sequence number.
    static func change(_ record: DynamoDBStandInJSON, region: String) -> Change? {
        guard let data = record["dynamodb"], let keys = data["Keys"] else { return nil }
        let removed = record["eventName"]?.string != "INSERT" && record["eventName"]?.string != "MODIFY"
        return Change(region: region, keys: keys, image: removed ? nil : data["NewImage"],
                      time: DynamoDBStandInMetrics.number(data["ApproximateCreationDateTime"]) ?? 0, sequence: data["SequenceNumber"]?.string ?? "")
    }

    // MARK: Streams

    /// Every record of `table`'s stream in `region` after `positions` (the last sequence number read from each shard;
    /// from the start of a shard not in it), oldest first, and the positions after them.
    package static func read(table: String, account: String, region: String, from positions: [String: String], front: DynamoDBStandInFront,
                             streamARN known: String? = nil) async -> (records: [DynamoDBStandInJSON], positions: [String: String], streamARN: String?) {
        var streamARN = known
        if streamARN == nil {
            let described = try? await front.local("DescribeTable", ["TableName": .string(table)], account: account, region: region)
            streamARN = described?["Table"]?["LatestStreamArn"]?.string
        }
        guard let arn = streamARN else { return ([], positions, nil) }
        let streams = DynamoDBStandInRouter.streamsPrefix
        var shards: [DynamoDBStandInJSON] = []
        var start: DynamoDBStandInJSON?
        repeat {
            var body: [String: DynamoDBStandInJSON] = ["StreamArn": .string(arn)]
            body["ExclusiveStartShardId"] = start
            guard let page = try? await front.local("DescribeStream", .object(body), account: account, region: region, prefix: streams) else {
                return ([], positions, arn)
            }
            shards += page["StreamDescription"]?["Shards"]?.array ?? []
            start = page["StreamDescription"]?["LastEvaluatedShardId"]
        } while start != nil
        var records: [DynamoDBStandInJSON] = []
        var moved = positions
        for shard in shards {
            guard let id = shard["ShardId"]?.string else { continue }
            var request: [String: DynamoDBStandInJSON] = ["StreamArn": .string(arn), "ShardId": .string(id), "ShardIteratorType": "TRIM_HORIZON"]
            if let after = moved[id] {
                request["ShardIteratorType"] = "AFTER_SEQUENCE_NUMBER"
                request["SequenceNumber"] = .string(after)
            }
            var iterator = (try? await front.local("GetShardIterator", .object(request), account: account, region: region, prefix: streams))?["ShardIterator"]
            var pages = 0
            while let current = iterator, current != .null, pages < 1000 {
                guard let page = try? await front.local("GetRecords", ["ShardIterator": current, "Limit": 1000], account: account, region: region,
                                                        prefix: streams) else { break }
                let found = page["Records"]?.array ?? []
                if let last = found.last?["dynamodb"]?["SequenceNumber"]?.string { moved[id] = last }
                records += found
                pages += 1
                if found.isEmpty { break }
                iterator = page["NextShardIterator"]
            }
        }
        return (records, moved, arn)
    }

    // MARK: Control

    /// `POST /_puggledb/replicate`: every global table the URL's scope names (every one when it names none) is caught up
    /// now; replies with how many changes were carried.
    static func control(_ front: DynamoDBStandInFront, _ request: StandInHTTPServer.Request) async -> StandInHTTPServer.Response {
        let scope = DynamoDBStandInScope(request: request)
        let carried = await front.replication.replicator.drainAll(front: front, scope: scope)
        return DynamoDBStandInFront.controlReply(["replicated": .number(String(carried)), "scope": scope.json])
    }

    // MARK: Rules

    /// This file's rules.
    static let rules: [DynamoDBStandInRule] = [replication]

    /// How replication runs.
    static let replication = DynamoDBStandInRule(
        "globaltables.replication", sources: [DynamoDBStandInRules.guidePage("V2globaltables_HowItWorks"), DynamoDBStandInRules.guidePage("metrics-dimensions")],
        summary: "The replicator reads each replica's stream before the reply to each write of a STRONG table, and for an EVENTUAL one "
            + "before the account's next request reaches DynamoDB local, at settle and on POST replicate, and puts each changed item (or deletes a removed "
            + "one, Time to Live's included) in the other replicas; when several regions changed an item since the last run, the latest "
            + "record wins. Its own writes aren't sent back. ReplicationLatency (TableName, ReceivingRegion) is recorded in the region the "
            + "change came from, for EVENTUAL tables.", runSheet: "q14")
}
