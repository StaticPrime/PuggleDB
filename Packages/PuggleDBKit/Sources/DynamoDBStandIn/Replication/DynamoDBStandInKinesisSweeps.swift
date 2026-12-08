import Foundation

/// The change records of what the stand-in can't read item by item: PartiQL writes, whose items are found by reading
/// the table before and after the statement runs, and Time to Live deletes, which DynamoDB local makes on its own and
/// which are found by comparing a streaming table with Time to Live on against what it held the last time it was read.
///
/// A table is read whole, so both work for tables of up to `scanLimit` items; a bigger table's PartiQL writes and Time
/// to Live deletes write no records, and a gap event says so. Time to Live deletes are looked for before every request
/// of the table's account and region, before the fake Kinesis's GetShardIterator and GetRecords, and at a settle: an
/// item that's gone with its Time to Live attribute in the past is a REMOVE by DynamoDB, with the service as
/// `userIdentity`, as AWS writes it [ttl-kinesis].
///
/// [ttl-kinesis] https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/time-to-live-ttl-streams.html
extension DynamoDBStandInKinesisDestinations {
    /// A streaming table's items as last read: its key attributes, its Time to Live attribute (nil when Time to Live is
    /// off) and its items by their key's canonical text.
    package struct Snapshot: Sendable {
        package var table: DynamoDBStandInProtection.TableKey
        package var keyNames: [String]
        package var ttlAttribute: String?
        package var items: [String: DynamoDBStandInJSON]
    }

    /// The most items a table may have for its PartiQL writes and Time to Live deletes to be written.
    static let scanLimit = 1000
    /// The writes that run PartiQL statements.
    static let partiQLWrites: Set<String> = ["ExecuteStatement", "BatchExecuteStatement", "ExecuteTransaction"]

    /// The statements of a PartiQL request that aren't SELECTs.
    static func writingStatements(_ body: DynamoDBStandInJSON, operation: String) -> [String] {
        let statements: [String] = switch operation {
        case "ExecuteStatement": body["Statement"]?.string.map { [$0] } ?? []
        case "BatchExecuteStatement": (body["Statements"]?.array ?? []).compactMap { $0["Statement"]?.string }
        default: (body["TransactStatements"]?.array ?? []).compactMap { $0["Statement"]?.string }
        }
        return statements.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().hasPrefix("SELECT") }
    }

    /// An item's key: its key attributes only.
    static func key(of item: DynamoDBStandInJSON, names: [String]) -> DynamoDBStandInJSON {
        .object(Dictionary(uniqueKeysWithValues: names.compactMap { name in item[name].map { (name, $0) } }))
    }

    /// Every item of a table, by its key's text, with strongly consistent reads; nil when it can't be read or has more
    /// than `scanLimit` items (a gap event says so).
    static func scan(_ table: DynamoDBStandInProtection.TableKey, keyNames: [String], front: DynamoDBStandInFront) async -> [String: DynamoDBStandInJSON]? {
        var items: [String: DynamoDBStandInJSON] = [:]
        var start: DynamoDBStandInJSON?
        repeat {
            var body: [String: DynamoDBStandInJSON] = ["TableName": .string(table.table), "ConsistentRead": true]
            body["ExclusiveStartKey"] = start
            guard let page = try? await front.local("Scan", .object(body), account: table.account, region: table.region) else { return nil }
            for item in page["Items"]?.array ?? [] {
                items[DynamoDBStandInReplicator.canonical(key(of: item, names: keyNames)).text] = item
            }
            guard items.count <= scanLimit else {
                front.events.record(.gap(what: DynamoDBStandInRules.gapSentence(
                    "Kinesis records of PartiQL writes and Time to Live deletes in tables of more than \(scanLimit) items")))
                return nil
            }
            start = page["LastEvaluatedKey"]
        } while start != nil
        return items
    }

    /// A table's key attributes, from DynamoDB local's description.
    static func keyNames(_ table: DynamoDBStandInProtection.TableKey, front: DynamoDBStandInFront) async -> [String] {
        let described = try? await front.local("DescribeTable", ["TableName": .string(table.table)], account: table.account, region: table.region)
        return DynamoDBStandInTableSnapshot.keyNames(of: described?["Table"] ?? [:])
    }

    /// The destination a table streams to now, and its Kinesis stream.
    static func streaming(_ table: DynamoDBStandInProtection.TableKey, front: DynamoDBStandInFront) -> (Destination, DynamoDBStandInKinesis.Key)? {
        guard let destination = destinations(of: table, front: front).first(where: \.isStreaming),
              let stream = DynamoDBStandInKinesis.Key(arn: destination.streamARN) else { return nil }
        return (destination, stream)
    }

    /// Writes one change record to the table's stream.
    static func write(_ event: String, key: DynamoDBStandInJSON, old: DynamoDBStandInJSON?, new: DynamoDBStandInJSON?, table: DynamoDBStandInProtection.TableKey,
                      to destination: (Destination, DynamoDBStandInKinesis.Key), userIdentity: DynamoDBStandInJSON = .null, front: DynamoDBStandInFront) {
        var record = record(event, capture: Capture(table: table, key: key, old: old), new: new, precision: destination.0.precision, front: front)
        record["userIdentity"] = userIdentity
        let keyText = DynamoDBStandInReplicator.canonical(key).text
        DynamoDBStandInKinesis.append(record.data, partitionKey: DynamoDBStandInKinesis.partitionKey(table: table.table, keyText: keyText), to: destination.1,
                                      front: front)
    }

    // MARK: PartiQL writes

    /// The request filter's part for PartiQL: each streaming table a statement writes, read whole before it runs.
    static func capturePartiQL(_ call: DynamoDBStandInCall) async {
        let front = call.front
        var tables: [String] = []
        for statement in writingStatements(call.body, operation: call.operation) {
            if let table = DynamoDBStandInCapacity.statementTarget(statement)?.table, !tables.contains(table) { tables.append(table) }
        }
        var snapshots: [Snapshot] = []
        for name in tables {
            let table = DynamoDBStandInProtection.TableKey(account: call.account, region: call.region, table: name)
            guard streaming(table, front: front) != nil else { continue }
            let names = await keyNames(table, front: front)
            guard !names.isEmpty, let items = await scan(table, keyNames: names, front: front) else { continue }
            snapshots.append(Snapshot(table: table, keyNames: names, ttlAttribute: nil, items: items))
        }
        guard !snapshots.isEmpty else { return }
        let found = snapshots
        front.replication.withStorage { storage in
            if storage.partiQLSnapshots.count >= 1000 { storage.partiQLSnapshots = [:] }
            storage.partiQLSnapshots[call.requestID] = found
        }
    }

    /// The observer's part for PartiQL: each table read again, and a record for each item that changed.
    static func emitPartiQL(_ call: DynamoDBStandInCall, status: Int) async {
        let front = call.front
        guard let snapshots = front.replication.withStorage({ $0.partiQLSnapshots.removeValue(forKey: call.requestID) }), status == 200 else { return }
        for before in snapshots {
            guard let destination = streaming(before.table, front: front),
                  let after = await scan(before.table, keyNames: before.keyNames, front: front) else { continue }
            for keyText in Set(before.items.keys).union(after.keys).sorted() {
                let old = before.items[keyText]
                let new = after[keyText]
                let event: String
                switch (old, new) {
                case (nil, nil): continue
                case (nil, _): event = "INSERT"
                case (_, nil): event = "REMOVE"
                default:
                    if DynamoDBStandInReplicator.canonical(old ?? [:]).text == DynamoDBStandInReplicator.canonical(new ?? [:]).text { continue }
                    event = "MODIFY"
                }
                write(event, key: key(of: new ?? old ?? [:], names: before.keyNames), old: old, new: new, table: before.table, to: destination, front: front)
            }
            noteItems(after, of: before.table, front: front)
        }
    }

    // MARK: Time to Live deletes

    /// Keeps what a write left in a streaming table, so the next look for Time to Live deletes doesn't take it for one.
    static func noteWrite(_ table: DynamoDBStandInProtection.TableKey, keyText: String, item: DynamoDBStandInJSON?, front: DynamoDBStandInFront) {
        front.replication.withStorage { storage in
            guard storage.ttlSnapshots[table]?.ttlAttribute != nil else { return }
            storage.ttlSnapshots[table]?.items[keyText] = item
        }
    }

    /// Keeps a streaming table's items as just read whole.
    static func noteItems(_ items: [String: DynamoDBStandInJSON], of table: DynamoDBStandInProtection.TableKey, front: DynamoDBStandInFront) {
        front.replication.withStorage { storage in
            guard storage.ttlSnapshots[table]?.ttlAttribute != nil else { return }
            storage.ttlSnapshots[table]?.items = items
        }
    }

    /// Forgets what's kept of a table, for a change of its Time to Live or its deletion.
    static func forgetItems(_ table: DynamoDBStandInProtection.TableKey, front: DynamoDBStandInFront) {
        front.replication.withStorage { _ = $0.ttlSnapshots.removeValue(forKey: table) }
    }

    /// Looks for Time to Live deletes in the account's streaming tables in the region (every account's and region's
    /// when both are nil), and writes a REMOVE by DynamoDB for each.
    static func sweep(account: String?, region: String?, front: DynamoDBStandInFront) async {
        let tables = front.replication.withStorage { storage in
            storage.destinations.keys.filter { (account == nil || $0.account == account) && (region == nil || $0.region == region) }
        }
        for table in tables {
            guard let destination = streaming(table, front: front) else {
                forgetItems(table, front: front)
                continue
            }
            let claimed = front.replication.withStorage { storage in storage.sweeping.insert(table).inserted }
            guard claimed else { continue }
            await sweep(table, to: destination, front: front)
            front.replication.withStorage { _ = $0.sweeping.remove(table) }
        }
    }

    private static func sweep(_ table: DynamoDBStandInProtection.TableKey, to destination: (Destination, DynamoDBStandInKinesis.Key),
                              front: DynamoDBStandInFront) async {
        guard let kept = front.replication.withStorage({ $0.ttlSnapshots[table] }) else {
            // First look: whether Time to Live is on, and the items to compare with next time.
            guard let described = try? await front.local("DescribeTimeToLive", ["TableName": .string(table.table)], account: table.account,
                                                         region: table.region) else { return }
            let ttl = described["TimeToLiveDescription"]
            let attribute = ttl?["TimeToLiveStatus"]?.string == "ENABLED" ? ttl?["AttributeName"]?.string : nil
            var snapshot = Snapshot(table: table, keyNames: [], ttlAttribute: attribute, items: [:])
            if attribute != nil {
                snapshot.keyNames = await keyNames(table, front: front)
                guard !snapshot.keyNames.isEmpty, let items = await scan(table, keyNames: snapshot.keyNames, front: front) else { return }
                snapshot.items = items
            }
            let made = snapshot
            front.replication.withStorage { $0.ttlSnapshots[table] = made }
            return
        }
        guard let attribute = kept.ttlAttribute, let items = await scan(table, keyNames: kept.keyNames, front: front) else { return }
        let now = front.replication.now.timeIntervalSince1970
        let identity = DynamoDBStandInJSON(data: Data(DynamoDBStandInRules.ttlUserIdentity.utf8)) ?? .null
        for (keyText, old) in kept.items.sorted(by: { $0.key < $1.key }) where items[keyText] == nil {
            guard let expiry = old[attribute]?["N"]?.string.flatMap(Double.init), expiry <= now else { continue }
            write("REMOVE", key: key(of: old, names: kept.keyNames), old: old, new: nil, table: table, to: destination, userIdentity: identity, front: front)
        }
        noteItems(items, of: table, front: front)
    }
}
