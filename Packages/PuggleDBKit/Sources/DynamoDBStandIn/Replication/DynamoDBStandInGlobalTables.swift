import Foundation

/// Global tables, version 2019.11.21: replicas of a table in other regions, made, changed and deleted with UpdateTable's
/// `ReplicaUpdates`, each a real table in DynamoDB local's partition for its region, kept in step by the replicator.
///
/// A new replica is made at once in DynamoDB local, with the source's key schema, indexes, capacity (or the
/// overrides) and every item, then stays CREATING for the configuration's `replicaSeconds` while the source table is
/// UPDATING; a deleted one is DELETING for as long, then dropped. DescribeTable in any replica's region shows the
/// other replicas in `Replicas` and `GlobalTableVersion` "2019.11.21". Changes to the table's indexes, write capacity,
/// billing mode and Time to Live in one region are made in the others; deleting the table in one region removes that
/// replica. Multi-Region strong consistency (`MultiRegionConsistency` STRONG) takes three regions, or two and a
/// witness, on an empty table, and replicates each write before it's answered.
package enum DynamoDBStandInGlobalTables {
    /// `GlobalTableVersion` of every global table the stand-in makes.
    package static let version = "2019.11.21"

    /// A global table: an account's table name, the same in every region.
    package struct Key: Sendable, Hashable {
        package var account: String
        package var table: String

        package init(account: String, table: String) {
            self.account = account
            self.table = table
        }
    }

    /// One replica: its region, its status until `until`, its overrides, and where the replicator has read its stream to.
    package struct Replica: Sendable {
        package var region: String
        package var status: String
        package var until: Date
        package var overrides: [String: DynamoDBStandInJSON] = [:]
        /// The last sequence number the replicator read from each shard of the replica's stream.
        package var positions: [String: String] = [:]
        package var streamARN: String?
    }

    /// A witness of a strongly consistent global table.
    package struct Witness: Sendable {
        package var region: String
        package var status: String
        package var until: Date
    }

    /// A global table's replicas, witnesses and consistency.
    package struct Global: Sendable {
        package var consistency: String
        package var replicas: [String: Replica]
        package var witnesses: [String: Witness] = [:]

        var isStrong: Bool { consistency == "STRONG" }
    }

    /// The members UpdateTable may send with `ReplicaUpdates`.
    static let replicaMembers: Set<String> = ["TableName", "ReplicaUpdates", "MultiRegionConsistency", "GlobalTableWitnessUpdates"]
    /// The operations that write items, after which the replicator runs.
    static let writes: Set<String> = ["PutItem", "UpdateItem", "DeleteItem", "BatchWriteItem", "TransactWriteItems", "ExecuteStatement",
                                      "BatchExecuteStatement", "ExecuteTransaction"]

    // MARK: Hooks

    /// The request filter's part: UpdateTable with `ReplicaUpdates`, `MultiRegionConsistency` or
    /// `GlobalTableWitnessUpdates` is answered here.
    static func filter(_ call: inout DynamoDBStandInCall) async throws -> DynamoDBStandInReply? {
        guard call.prefix == DynamoDBStandInRouter.dynamoDBPrefix, call.operation == "UpdateTable",
              call.body["ReplicaUpdates"] != nil || call.body["MultiRegionConsistency"] != nil || call.body["GlobalTableWitnessUpdates"] != nil
        else { return nil }
        return try await update(call)
    }

    /// The observer's part: after a write to a replicated table, runs the replicator before the reply on a strongly
    /// consistent one, and leaves an eventually consistent one's changes for the account's next request
    /// (`catchUp`); carries changes to the table's settings to its other replicas.
    static func observe(_ call: DynamoDBStandInCall, status: Int) async {
        guard status == 200, call.prefix == DynamoDBStandInRouter.dynamoDBPrefix else { return }
        let state = call.front.replication
        let names = writes.contains(call.operation) ? DynamoDBStandInMetrics.tables(call, verb: DynamoDBStandInMetrics.partiQL.contains(call.operation)
            ? DynamoDBStandInMetrics.verb(call.body) : nil) : DynamoDBStandInRewrite.table(in: call.body).map { [$0] } ?? []
        for name in names {
            let key = Key(account: call.account, table: name)
            guard let global = state.withStorage({ $0.globals[key] }), global.replicas[call.region] != nil else { continue }
            switch call.operation {
            case "UpdateTable":
                await mirror(call, key: key, global: global)
            case "UpdateTimeToLive":
                for region in global.replicas.keys where region != call.region {
                    _ = try? await call.front.local("UpdateTimeToLive", call.body, account: call.account, region: region)
                }
            case "DeleteTable":
                state.withStorage { storage in
                    storage.globals[key]?.replicas[call.region] = nil
                    if (storage.globals[key]?.replicas.count ?? 0) + (storage.globals[key]?.witnesses.count ?? 0) <= 1 { storage.globals[key] = nil }
                }
            default:
                if global.isStrong {
                    await state.replicator.drain(key, front: call.front)
                } else {
                    state.withStorage { _ = $0.pending.insert(key) }
                }
            }
        }
    }

    /// The request filter's other part: before a request of an account reaches DynamoDB local, the changes its
    /// eventually consistent global tables still have to carry are carried, so no replication runs after the stand-in
    /// has answered (or stopped).
    static func catchUp(_ call: DynamoDBStandInCall) async {
        guard call.prefix == DynamoDBStandInRouter.dynamoDBPrefix || call.prefix == DynamoDBStandInRouter.streamsPrefix else { return }
        let state = call.front.replication
        let account = call.account
        let keys = state.withStorage { storage in storage.pending.filter { $0.account == account } }
        for key in keys.sorted(by: { $0.table < $1.table }) {
            await state.replicator.drain(key, front: call.front)
        }
    }

    /// The decorator: in every replica's region, the other replicas, the version, the consistency and the witnesses;
    /// a replica being deleted is DELETING.
    package static let decorate: DynamoDBStandInDecorator = { front, account, region, table, description in
        let key = Key(account: account, table: table)
        await advance(key, front: front)
        guard let global = front.replication.withStorage({ $0.globals[key] }), let own = global.replicas[region] else { return }
        description["GlobalTableVersion"] = .string(version)
        description["MultiRegionConsistency"] = .string(global.consistency)
        let partition = DynamoDBStandInHosts.partition(ofRegion: region)
        description["Replicas"] = .array(global.replicas.values.filter { $0.region != region }.sorted { $0.region < $1.region }.map { replica in
            var entry: [String: DynamoDBStandInJSON] = ["RegionName": .string(replica.region), "ReplicaStatus": .string(replica.status),
                                                         "ReplicaArn": .string("arn:\(partition):dynamodb:\(replica.region):\(account):table/\(table)")]
            if replica.status != "ACTIVE" { entry["ReplicaStatusPercentProgress"] = "0" }
            for member in ["KMSMasterKeyId", "ProvisionedThroughputOverride", "OnDemandThroughputOverride", "GlobalSecondaryIndexes"] {
                entry[member] = replica.overrides[member]
            }
            if let tableClass = replica.overrides["TableClassOverride"] { entry["ReplicaTableClassSummary"] = ["TableClass": tableClass] }
            return .object(entry)
        })
        if !global.witnesses.isEmpty {
            description["GlobalTableWitnesses"] = .array(global.witnesses.values.sorted { $0.region < $1.region }.map { witness in
                ["RegionName": .string(witness.region), "WitnessStatus": .string(witness.status)]
            })
        }
        if own.status == "DELETING" { description["TableStatus"] = "DELETING" }
    }

    /// The settler: every replica and witness change of the global tables `scope` names ends now, and the replicator
    /// catches their replicas up.
    static func settle(_ front: DynamoDBStandInFront, scope: DynamoDBStandInScope = .everything) async {
        let date = front.replication.now
        let keys = front.replication.withStorage { storage in
            for (key, global) in storage.globals where scope.contains(account: key.account, table: key.table) {
                var settled = global
                for (region, replica) in global.replicas where replica.until > date { settled.replicas[region]?.until = date }
                for (region, witness) in global.witnesses where witness.until > date { settled.witnesses[region]?.until = date }
                storage.globals[key] = settled
            }
            return storage.globals.keys.filter { scope.contains(account: $0.account, table: $0.table) }
        }
        for key in keys {
            await advance(key, front: front)
        }
        await front.replication.replicator.drainAll(front: front, scope: scope)
    }

    // MARK: Replica updates

    /// UpdateTable with replica updates: every one checked, then made; the reply describes the table UPDATING.
    static func update(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let body = call.body
        let table = DynamoDBStandInRewrite.ARN(body["TableName"]?.string ?? "")?.table ?? body["TableName"]?.string ?? ""
        let others = Set((body.object ?? [:]).keys).subtracting(replicaMembers)
        guard others.isEmpty else {
            throw invalid("UpdateTable can't change \(others.sorted().joined(separator: ", ")) together with replicas; send them on their own.")
        }
        let front = call.front
        let key = Key(account: call.account, table: table)
        let source = try await front.local("DescribeTable", ["TableName": .string(table)], account: call.account, region: call.region)["Table"] ?? [:]
        await advance(key, front: front)
        let existing = front.replication.withStorage { $0.globals[key] }
        if let existing, existing.replicas[call.region] == nil {
            throw invalid("The table \(table) in \(call.region) isn't a replica of the global table.")
        }
        if let busy = existing?.replicas.values.first(where: { $0.status != "ACTIVE" }) {
            throw invalid("The replica in \(busy.region) is \(busy.status); wait until every replica is ACTIVE.")
        }
        // Read every update before making any.
        var creates: [(region: String, action: DynamoDBStandInJSON)] = []
        var deletes: [String] = []
        var updates: [(region: String, action: DynamoDBStandInJSON)] = []
        for update in body["ReplicaUpdates"]?.array ?? [] {
            let actions = (update.object ?? [:]).filter { $0.value != .null }
            guard actions.count == 1, let only = actions.first else {
                throw invalid("Each element of ReplicaUpdates holds exactly one of Create, Update, Delete or Disassociate.")
            }
            let action = only.value
            guard let region = action["RegionName"]?.string else { throw invalid("\(only.key) needs RegionName.") }
            switch only.key {
            case "Create": creates.append((region, action))
            case "Delete": deletes.append(region)
            case "Update": updates.append((region, action))
            case "Disassociate": throw DynamoDBStandInRules.gap("disassociating a replica from its global table")
            default: throw invalid("Each element of ReplicaUpdates holds exactly one of Create, Update, Delete or Disassociate.")
            }
        }
        let witnessUpdates = body["GlobalTableWitnessUpdates"]?.array ?? []
        guard witnessUpdates.count <= 1 else { throw invalid("GlobalTableWitnessUpdates takes one witness change at a time.") }
        let witnessCreate = witnessUpdates.first?["Create"]?["RegionName"]?.string
        let witnessDelete = witnessUpdates.first?["Delete"]?["RegionName"]?.string
        let consistency = body["MultiRegionConsistency"]?.string ?? existing?.consistency ?? "EVENTUAL"
        guard ["EVENTUAL", "STRONG"].contains(consistency) else { throw invalid("MultiRegionConsistency is EVENTUAL or STRONG, not \(consistency).") }
        if let existing, body["MultiRegionConsistency"] != nil, consistency != existing.consistency {
            throw invalid("A global table's MultiRegionConsistency can't change once it has replicas.")
        }
        let allowed = Set(front.configuration.replicaRegions + [front.configuration.region])
        let current = Set(existing?.replicas.keys.map { $0 } ?? [call.region])
        var seen: Set<String> = []
        for (region, _) in creates {
            guard allowed.contains(region) else { throw refusal(regionRule, ["region": region, "regions": allowed.sorted().joined(separator: ", ")]) }
            guard !current.contains(region) else { throw invalid("The table \(table) already has a replica in \(region).") }
            guard seen.insert(region).inserted else { throw invalid("ReplicaUpdates creates a replica in \(region) twice.") }
            if (try? await front.local("DescribeTable", ["TableName": .string(table)], account: call.account, region: region)) != nil {
                throw invalid("A table named \(table) already exists in \(region); delete it before making a replica there.")
            }
        }
        for region in deletes {
            guard current.contains(region), region != call.region else {
                throw invalid(region == call.region ? "Delete the replica in \(region) from another replica's region, or with DeleteTable."
                    : "The table \(table) has no replica in \(region).")
            }
        }
        for (region, _) in updates where !current.contains(region) {
            throw invalid("The table \(table) has no replica in \(region).")
        }
        if let witnessCreate, !allowed.contains(witnessCreate) || current.contains(witnessCreate) || seen.contains(witnessCreate) {
            throw invalid("A witness can't be made in \(witnessCreate).")
        }
        if let witnessDelete, existing?.witnesses[witnessDelete] == nil { throw invalid("The table \(table) has no witness in \(witnessDelete).") }
        if consistency == "STRONG" {
            try await checkStrong(call, table: table, source: source, existing: existing, creates: creates.count, deletes: deletes.count,
                                  witnessCreate: witnessCreate != nil, witnessDelete: witnessDelete != nil)
        } else if witnessCreate != nil || witnessDelete != nil {
            throw invalid("Only a global table with MultiRegionConsistency STRONG has a witness.")
        }
        if !creates.isEmpty, source["BillingModeSummary"]?["BillingMode"]?.string != "PAY_PER_REQUEST" {
            let target = DynamoDBStandInAutoScaling.TargetKey(account: call.account, region: call.region, resourceID: "table/" + table,
                                                               dimension: "dynamodb:table:WriteCapacityUnits")
            if front.replication.withStorage({ $0.targets[target] }) == nil { throw autoScaled.error() }
        }
        let stream = source["StreamSpecification"]
        if !creates.isEmpty, stream?["StreamEnabled"]?.bool == true, stream?["StreamViewType"]?.string != "NEW_AND_OLD_IMAGES" {
            throw invalid("Replicas need the table's stream to show NEW_AND_OLD_IMAGES; it shows \(stream?["StreamViewType"]?.string ?? "nothing").")
        }

        // Make them.
        let now = front.replication.now
        let until = now.addingTimeInterval(front.configuration.replicaSeconds)
        if !creates.isEmpty, stream?["StreamEnabled"]?.bool != true {
            _ = try await front.local("UpdateTable", ["TableName": .string(table), "StreamSpecification": ["StreamEnabled": true, "StreamViewType": "NEW_AND_OLD_IMAGES"]],
                                      account: call.account, region: call.region)
        }
        if existing == nil, !creates.isEmpty {
            let positions = await DynamoDBStandInReplicator.read(table: table, account: call.account, region: call.region, from: [:], front: front)
            let replica = Replica(region: call.region, status: "ACTIVE", until: now, positions: positions.positions, streamARN: positions.streamARN)
            front.replication.withStorage { $0.globals[key] = Global(consistency: consistency, replicas: [call.region: replica]) }
        }
        for (region, action) in creates {
            try await createReplica(table: table, in: region, action: action, source: source, call: call, until: until)
        }
        for (region, action) in updates {
            try await updateReplica(table: table, in: region, action: action, source: source, call: call)
        }
        let deleted = deletes
        let updated = updates.map(\.region)
        front.replication.withStorage { storage in
            for region in deleted {
                storage.globals[key]?.replicas[region]?.status = "DELETING"
                storage.globals[key]?.replicas[region]?.until = until
            }
            for region in updated {
                storage.globals[key]?.replicas[region]?.status = "UPDATING"
                storage.globals[key]?.replicas[region]?.until = until
            }
            if let witnessCreate { storage.globals[key]?.witnesses[witnessCreate] = Witness(region: witnessCreate, status: "CREATING", until: until) }
            if let witnessDelete {
                storage.globals[key]?.witnesses[witnessDelete]?.status = "DELETING"
                storage.globals[key]?.witnesses[witnessDelete]?.until = until
            }
        }
        DynamoDBStandInProtection.mark(DynamoDBStandInProtection.TableKey(account: call.account, region: call.region, table: table),
                                       status: DynamoDBStandInRegistry.updating, until: until, front: front)
        for region in deletes {
            DynamoDBStandInProtection.mark(DynamoDBStandInProtection.TableKey(account: call.account, region: region, table: table),
                                           status: DynamoDBStandInRegistry.deleting, until: until, front: front)
        }
        let described = try await front.local("DescribeTable", ["TableName": .string(table)], account: call.account, region: call.region)["Table"] ?? [:]
        let reply = DynamoDBStandInJSON.object(["TableDescription": described]).data
        return DynamoDBStandInReply(body: await DynamoDBStandInOverlay.decorate(reply, operation: "UpdateTable", account: call.account, region: call.region,
                                                                                front: front))
    }

    /// The rules of a strongly consistent global table: made in one request with three regions (or two and a witness)
    /// from an empty table without local secondary indexes; afterwards replicas can't be added, and deleting leaves one
    /// region or none.
    static func checkStrong(_ call: DynamoDBStandInCall, table: String, source: DynamoDBStandInJSON, existing: Global?, creates: Int, deletes: Int,
                            witnessCreate: Bool, witnessDelete: Bool) async throws {
        if let existing {
            guard creates == 0, !witnessCreate else { throw strong.error(["reason": "replicas and witnesses can't be added to it"]) }
            let left = existing.replicas.count + existing.witnesses.count - deletes - (witnessDelete ? 1 : 0)
            guard left == 1 else { throw strong.error(["reason": "deleting leaves it one region, so delete two replicas, or a replica and the witness"]) }
            return
        }
        guard 1 + creates + (witnessCreate ? 1 : 0) == 3, creates >= 1 else {
            throw strong.error(["reason": "it's made in one request with three regions: two more replicas, or one and a witness"])
        }
        guard source["LocalSecondaryIndexes"] == nil else { throw strong.error(["reason": "its table can't have local secondary indexes"]) }
        let scanned = try await call.front.local("Scan", ["TableName": .string(table), "Limit": 1], account: call.account, region: call.region)
        guard (scanned["Count"]?.int ?? 0) == 0 else { throw strong.error(["reason": "its table must be empty"]) }
    }

    /// Makes a replica: the table in `region` with the source's schema, indexes and capacity (or the overrides) and a
    /// NEW_AND_OLD_IMAGES stream, every item copied, the region's auto scaling copied, CREATING until `until`.
    static func createReplica(table: String, in region: String, action: DynamoDBStandInJSON, source: DynamoDBStandInJSON, call: DynamoDBStandInCall,
                              until: Date) async throws {
        let front = call.front
        var create: [String: DynamoDBStandInJSON] = ["TableName": .string(table), "StreamSpecification": ["StreamEnabled": true, "StreamViewType": "NEW_AND_OLD_IMAGES"]]
        for member in ["KeySchema", "AttributeDefinitions"] { create[member] = source[member] }
        let billing = source["BillingModeSummary"]?["BillingMode"]?.string ?? "PROVISIONED"
        create["BillingMode"] = .string(billing)
        func throughput(_ base: DynamoDBStandInJSON?, override: DynamoDBStandInJSON?) -> DynamoDBStandInJSON {
            ["ReadCapacityUnits": override?["ReadCapacityUnits"] ?? base?["ReadCapacityUnits"] ?? 1, "WriteCapacityUnits": base?["WriteCapacityUnits"] ?? 1]
        }
        if billing == "PROVISIONED" { create["ProvisionedThroughput"] = throughput(source["ProvisionedThroughput"], override: action["ProvisionedThroughputOverride"]) }
        if let onDemand = source["OnDemandThroughput"] { create["OnDemandThroughput"] = onDemand }
        let indexOverrides = action["GlobalSecondaryIndexes"]?.array ?? []
        if let indexes = source["GlobalSecondaryIndexes"]?.array {
            create["GlobalSecondaryIndexes"] = .array(indexes.map { index in
                var entry: [String: DynamoDBStandInJSON] = ["IndexName": index["IndexName"] ?? "", "KeySchema": index["KeySchema"] ?? [],
                                                             "Projection": index["Projection"] ?? ["ProjectionType": "ALL"]]
                let override = indexOverrides.first { $0["IndexName"] == index["IndexName"] }?["ProvisionedThroughputOverride"]
                if billing == "PROVISIONED" { entry["ProvisionedThroughput"] = throughput(index["ProvisionedThroughput"], override: override) }
                return .object(entry)
            })
        }
        if let indexes = source["LocalSecondaryIndexes"]?.array {
            create["LocalSecondaryIndexes"] = .array(indexes.map { ["IndexName": $0["IndexName"] ?? "", "KeySchema": $0["KeySchema"] ?? [],
                                                                    "Projection": $0["Projection"] ?? ["ProjectionType": "ALL"]] })
        }
        if let tableClass = action["TableClassOverride"] ?? source["TableClassSummary"]?["TableClass"] { create["TableClass"] = tableClass }
        let created = try await front.local("CreateTable", .object(create), account: call.account, region: region)
        DynamoDBStandInProtection.mark(DynamoDBStandInProtection.TableKey(account: call.account, region: region, table: table),
                                       status: DynamoDBStandInRegistry.creating, until: until, description: created["TableDescription"], front: front)
        try await copyItems(table: table, account: call.account, from: call.region, to: region, front: front)
        let positions = await DynamoDBStandInReplicator.read(table: table, account: call.account, region: region, from: [:], front: front)
        var overrides: [String: DynamoDBStandInJSON] = [:]
        for member in ["KMSMasterKeyId", "ProvisionedThroughputOverride", "OnDemandThroughputOverride", "GlobalSecondaryIndexes", "TableClassOverride"] {
            overrides[member] = action[member]
        }
        let replica = Replica(region: region, status: "CREATING", until: until, overrides: overrides, positions: positions.positions,
                              streamARN: positions.streamARN)
        front.replication.withStorage { $0.globals[Key(account: call.account, table: table)]?.replicas[region] = replica }
        DynamoDBStandInAutoScaling.copyTargets(table: table, account: call.account, from: call.region, to: region, front: front)
    }

    /// Changes a replica's overrides: its read capacity, on-demand read limit and table class are set in its region.
    static func updateReplica(table: String, in region: String, action: DynamoDBStandInJSON, source: DynamoDBStandInJSON,
                              call: DynamoDBStandInCall) async throws {
        let front = call.front
        if let read = action["ProvisionedThroughputOverride"]?["ReadCapacityUnits"] {
            let described = try await front.local("DescribeTable", ["TableName": .string(table)], account: call.account, region: region)["Table"]
            let write = described?["ProvisionedThroughput"]?["WriteCapacityUnits"] ?? 1
            _ = try? await front.local("UpdateTable", ["TableName": .string(table), "ProvisionedThroughput": ["ReadCapacityUnits": read, "WriteCapacityUnits": write]],
                                       account: call.account, region: region)
        }
        front.replication.withStorage { storage in
            for member in ["KMSMasterKeyId", "ProvisionedThroughputOverride", "OnDemandThroughputOverride", "GlobalSecondaryIndexes", "TableClassOverride"] {
                if let value = action[member] { storage.globals[Key(account: call.account, table: table)]?.replicas[region]?.overrides[member] = value }
            }
        }
    }

    /// Copies every item of `table` from one region to another, 25 at a time.
    static func copyItems(table: String, account: String, from source: String, to target: String, front: DynamoDBStandInFront) async throws {
        var start: DynamoDBStandInJSON?
        repeat {
            var scan: [String: DynamoDBStandInJSON] = ["TableName": .string(table), "ConsistentRead": true]
            scan["ExclusiveStartKey"] = start
            let page = try await front.local("Scan", .object(scan), account: account, region: source)
            let items = page["Items"]?.array ?? []
            var offset = 0
            while offset < items.count {
                let chunk: [DynamoDBStandInJSON] = items[offset..<min(offset + 25, items.count)].map { ["PutRequest": ["Item": $0]] }
                var pending = DynamoDBStandInJSON.object([table: .array(chunk)])
                var tries = 0
                while pending.object?.isEmpty == false, tries < 10 {
                    let written = try await front.local("BatchWriteItem", ["RequestItems": pending], account: account, region: target)
                    pending = written["UnprocessedItems"] ?? [:]
                    tries += 1
                }
                offset += 25
            }
            start = page["LastEvaluatedKey"]
        } while start != nil
    }

    // MARK: Statuses

    /// Moves `key`'s replicas and witnesses on to now: CREATING and UPDATING ones that are due become ACTIVE, DELETING
    /// ones are dropped (the table in their region is deleted); a global table left with one region is a table again.
    static func advance(_ key: Key, front: DynamoDBStandInFront) async {
        let date = front.replication.now
        let dropped: [String] = front.replication.withStorage { storage in
            guard var global = storage.globals[key] else { return [] }
            var dropped: [String] = []
            for (region, replica) in global.replicas where replica.until <= date && replica.status != "ACTIVE" {
                if replica.status == "DELETING" {
                    global.replicas[region] = nil
                    dropped.append(region)
                } else {
                    global.replicas[region]?.status = "ACTIVE"
                }
            }
            for (region, witness) in global.witnesses where witness.until <= date && witness.status != "ACTIVE" {
                global.witnesses[region] = witness.status == "DELETING" ? nil : Witness(region: region, status: "ACTIVE", until: date)
            }
            storage.globals[key] = global.replicas.count + global.witnesses.count <= 1 && !global.replicas.isEmpty ? nil : global
            return dropped
        }
        for region in dropped {
            _ = try? await front.local("DeleteTable", ["TableName": .string(key.table)], account: key.account, region: region)
            front.registry.withEntries { $0[DynamoDBStandInRegistry.Key(account: key.account, region: region, table: key.table)] = nil }
        }
    }

    // MARK: Settings

    /// Makes the settings an UpdateTable changed in one replica's region in the others: index creations and deletions,
    /// the billing mode and the write capacity (each replica keeps its read capacity).
    static func mirror(_ call: DynamoDBStandInCall, key: Key, global: Global) async {
        var body: [String: DynamoDBStandInJSON] = ["TableName": .string(key.table)]
        if let attributes = call.body["AttributeDefinitions"] { body["AttributeDefinitions"] = attributes }
        if let billing = call.body["BillingMode"] { body["BillingMode"] = billing }
        let indexes = (call.body["GlobalSecondaryIndexUpdates"]?.array ?? []).filter { $0["Create"] != nil || $0["Delete"] != nil }
        if !indexes.isEmpty { body["GlobalSecondaryIndexUpdates"] = .array(indexes) }
        let write = call.body["ProvisionedThroughput"]?["WriteCapacityUnits"]
        guard body.count > 1 || write != nil else { return }
        for region in global.replicas.keys.sorted() where region != call.region {
            var sent = body
            if let write {
                let described = try? await call.front.local("DescribeTable", ["TableName": .string(key.table)], account: key.account, region: region)
                sent["ProvisionedThroughput"] = ["ReadCapacityUnits": described?["Table"]?["ProvisionedThroughput"]?["ReadCapacityUnits"] ?? 1, "WriteCapacityUnits": write]
            }
            _ = try? await call.front.local("UpdateTable", .object(sent), account: key.account, region: region)
        }
    }

    /// The regions of `table`'s replicas with their statuses, the caller's first; just the caller's when it has none.
    static func replicas(of table: String, call: DynamoDBStandInCall) -> [(region: String, status: String)] {
        guard let global = call.front.replication.withStorage({ $0.globals[Key(account: call.account, table: table)] }),
              global.replicas[call.region] != nil else { return [(call.region, "ACTIVE")] }
        let others = global.replicas.values.filter { $0.region != call.region }.sorted { $0.region < $1.region }.map { ($0.region, $0.status) }
        return [(call.region, global.replicas[call.region]?.status ?? "ACTIVE")] + others
    }

    // MARK: Errors and rules

    static func invalid(_ reason: String) -> DynamoDBStandInError {
        validation.error(["reason": reason])
    }

    static func refusal(_ rule: DynamoDBStandInRule, _ values: [String: String]) -> DynamoDBStandInError {
        rule.error(values)
    }

    /// This file's rules.
    static let rules: [DynamoDBStandInRule] = [lifecycle, description, settings, validation, regionRule, autoScaled, strong]

    static let globalPage = DynamoDBStandInRules.guidePage("V2globaltables_HowItWorks")

    /// Making, changing and deleting replicas.
    static let lifecycle = DynamoDBStandInRule(
        "globaltables.lifecycle", sources: [DynamoDBStandInRules.apiPage("UpdateTable"), DynamoDBStandInRules.apiPage("ReplicationGroupUpdate"), globalPage],
        summary: "UpdateTable's ReplicaUpdates Create makes the table in the region at once (key schema, indexes, billing mode, the source's "
            + "capacity or the read overrides, a NEW_AND_OLD_IMAGES stream) and copies every item, then the replica is CREATING and the source "
            + "table UPDATING for replicaSeconds; the source's stream is turned on with NEW_AND_OLD_IMAGES if it's off, and the region's auto "
            + "scaling targets and policies are copied. Update sets a replica's overrides (UPDATING as long); Delete leaves the replica "
            + "DELETING as long, then drops its table. Every check runs before anything is made; Disassociate is a gap.", runSheet: "q14")

    /// What DescribeTable shows.
    static let description = DynamoDBStandInRule(
        "globaltables.description", sources: [DynamoDBStandInRules.apiPage("DescribeTable"), DynamoDBStandInRules.apiPage("ReplicaDescription")],
        summary: "In every replica's region, DescribeTable (and CreateTable's, UpdateTable's and DeleteTable's replies) show GlobalTableVersion "
            + "2019.11.21, MultiRegionConsistency, the other replicas in Replicas (RegionName, ReplicaStatus, ReplicaArn, "
            + "ReplicaStatusPercentProgress while not ACTIVE, and the overrides) and GlobalTableWitnesses; a table left with one region "
            + "shows none of them.", runSheet: "q14")

    /// Settings kept the same in every region.
    static let settings = DynamoDBStandInRule(
        "globaltables.settings", sources: [globalPage, DynamoDBStandInRules.apiPage("UpdateTimeToLive")],
        summary: "Index creations and deletions, the billing mode and the write capacity UpdateTable changes in one replica's region are made "
            + "in the others (each keeps its read capacity), and so is UpdateTimeToLive; DeleteTable in a replica's region removes that "
            + "replica from the global table.", runSheet: "q14")

    /// Replica updates the stand-in refuses, in its own words.
    static let validation = DynamoDBStandInRule(
        "globaltables.validation", sources: [DynamoDBStandInRules.apiPage("UpdateTable")],
        summary: "Replica updates with other table changes, an element without exactly one action, a region that already has the table or "
            + "a replica or has none, a replica update while another replica isn't ACTIVE, a changed MultiRegionConsistency, a stream "
            + "that isn't NEW_AND_OLD_IMAGES, or a witness on an eventually consistent table are refused with ValidationException in the "
            + "stand-in's words.", code: "ValidationException", message: "{reason}", runSheet: "q14")

    /// Regions the stand-in makes replicas in.
    static let regionRule = DynamoDBStandInRule(
        "globaltables.regions", sources: [globalPage],
        summary: "Replicas are made only in the stand-in's region and its replica regions (--replica-regions); another region is refused.",
        code: "ValidationException", message: "The local DynamoDB stand-in doesn't make replicas in {region}; it makes them in {regions}.",
        runSheet: "q14")

    /// Provisioned tables need write auto scaling.
    static let autoScaled = DynamoDBStandInRule(
        "globaltables.autoscaled", sources: [DynamoDBStandInRules.guidePage("globaltables-security")],
        summary: "A provisioned table gets a replica only when Application Auto Scaling has a target for its write capacity.",
        code: "ValidationException", message: "Table write capacity should either be Pay-Per-Request or AutoScaled.", runSheet: "q14")

    /// Strong consistency's rules.
    static let strong = DynamoDBStandInRule(
        "globaltables.strong", sources: [globalPage],
        summary: "MultiRegionConsistency STRONG is taken when the global table is made in one request with three regions (two more replicas, "
            + "or one and a witness) from an empty table without local secondary indexes; replicas and witnesses can't be added later, and "
            + "deleting must leave one region. Each write is replicated before it's answered, and no ReplicationLatency is recorded.",
        code: "ValidationException", message: "A global table with MultiRegionConsistency STRONG can't be changed so: {reason}.", runSheet: "q14")
}
