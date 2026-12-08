import Foundation

/// Restores to a new table: RestoreTableFromBackup here, and the restore itself, which RestoreTableToPointInTime shares.
///
/// A restore makes the target table in DynamoDB local with the snapshot's key schema and the indexes, billing mode and
/// capacity the request's overrides leave or set, then writes every item into it with BatchWriteItem before it
/// answers. The new table then shows CREATING with `RestoreInProgress` true for the configuration's `restoreSeconds`, and ACTIVE
/// after, keeping its `RestoreSummary`. It has no stream, time to live, tags, policies, auto scaling, point-in-time
/// recovery or deletion protection, as the pages say a restore leaves those to be set again.
package enum DynamoDBStandInRestore {
    /// A table made by a restore, for as long as it lives.
    package struct Restore: Sendable {
        package var target: DynamoDBStandInProtection.TableKey
        /// The backup it came from; nil for a point-in-time restore.
        package var sourceBackupArn: String?
        package var sourceTableArn: String
        /// The time the data is from: the backup's time, or the point in time.
        package var restoreDateTime: Date
        package var started: Date
        /// When the table becomes ACTIVE.
        package var readyAt: Date
        /// The encryption the request asked for, for the security area to show.
        package var encryption: DynamoDBStandInJSON?

        /// Whether the restore is still running: the table is CREATING.
        package func isInProgress(at date: Date) -> Bool {
            date < readyAt
        }

        /// `RestoreSummary` [model].
        package func summary(at date: Date) -> DynamoDBStandInJSON {
            var summary: [String: DynamoDBStandInJSON] = ["SourceTableArn": .string(sourceTableArn),
                                                          "RestoreDateTime": DynamoDBStandInProtection.epoch(restoreDateTime),
                                                          "RestoreInProgress": .bool(isInProgress(at: date))]
            if let sourceBackupArn { summary["SourceBackupArn"] = .string(sourceBackupArn) }
            return .object(summary)
        }
    }

    /// Where a restore's data comes from and what to call it.
    package struct Source: Sendable {
        package var snapshot: DynamoDBStandInTableSnapshot
        package var backupArn: String?
        package var tableArn: String
        package var time: Date
    }

    /// How many restores an account may run at once [rtfb].
    package static let concurrentLimit = 50

    /// The operations this file answers.
    static let operations: [String: DynamoDBStandInOperation] = [
        DynamoDBStandInRouter.dynamoDBPrefix + ".RestoreTableFromBackup": { call in try await restoreFromBackup(call) },
    ]

    // MARK: Operations

    /// RestoreTableFromBackup: a new table from an AVAILABLE backup of the caller's account, in the request's region;
    /// a backup of another region needs `SSESpecificationOverride` [rtfb].
    static func restoreFromBackup(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let target = try DynamoDBStandInProtection.required("TargetTableName", in: call.body, as: "targetTableName")
        try DynamoDBStandInProtection.checkName(target, member: "targetTableName")
        let backup = try DynamoDBStandInBackups.find(call, anyRegion: true)
        let now = call.front.protection.now
        if backup.status(at: now) != "AVAILABLE" { throw DynamoDBStandInBackups.inUse.error() }
        if backup.table.region != call.region, call.body["SSESpecificationOverride"] == nil { throw crossRegionEncryption.error() }
        let description = try await restore(into: DynamoDBStandInProtection.TableKey(account: call.account, region: call.region, table: target),
                                            from: Source(snapshot: backup.snapshot, backupArn: backup.arn, tableArn: backup.table.arn, time: backup.created),
                                            overrides: call.body, front: call.front)
        return .json(["TableDescription": description])
    }

    /// Restores `source` into the new table `target` with the request's overrides, and answers the new table's
    /// description: CREATING, with its `RestoreSummary`.
    package static func restore(into target: DynamoDBStandInProtection.TableKey, from source: Source, overrides: DynamoDBStandInJSON,
                                front: DynamoDBStandInFront) async throws(DynamoDBStandInError) -> DynamoDBStandInJSON {
        let state = front.protection
        let now = state.now
        let (running, targetBusy) = state.withStorage { storage in
            (storage.restores.values.filter { $0.target.account == target.account && $0.isInProgress(at: now) }.count,
             storage.restores[target]?.isInProgress(at: now) == true)
        }
        if targetBusy { throw targetInUse.error(["table": target.table]) }
        if running >= concurrentLimit { throw tooMany.error(["limit": String(concurrentLimit)]) }
        if try await DynamoDBStandInProtection.exists(target, front: front) { throw targetExists.error(["table": target.table]) }
        let create = try createRequest(for: target.table, from: source.snapshot.description, overrides: overrides)
        let created: DynamoDBStandInJSON
        do throws(DynamoDBStandInError) {
            created = try await front.local("CreateTable", create, account: target.account, region: target.region)
        } catch where error.code == "ResourceInUseException" {
            throw targetExists.error(["table": target.table])
        }
        let seconds = front.configuration.restoreSeconds
        DynamoDBStandInProtection.mark(target, status: DynamoDBStandInRegistry.creating, until: now.addingTimeInterval(seconds),
                                       description: created["TableDescription"], front: front)
        try await write(source.snapshot.items, into: target, front: front)
        let restore = Restore(target: target, sourceBackupArn: source.backupArn, sourceTableArn: source.tableArn, restoreDateTime: source.time,
                              started: now, readyAt: now.addingTimeInterval(seconds), encryption: overrides["SSESpecificationOverride"])
        state.withStorage { $0.restores[target] = restore }
        front.events.record(.protection("restore", resource: target.arn, status: "CREATING"))
        state.announce(.protection("restore", resource: target.arn, status: "ACTIVE"), about: "restore " + target.arn, in: seconds, events: front.events)
        var reply = created
        reply["TableDescription"]?["ItemCount"] = 0
        reply["TableDescription"]?["TableSizeBytes"] = 0
        let decorated = await DynamoDBStandInOverlay.decorate(reply.data, operation: "CreateTable", account: target.account, region: target.region, front: front)
        var description = DynamoDBStandInJSON(data: decorated)?["TableDescription"] ?? reply["TableDescription"] ?? [:]
        decorate(&description, key: target, front: front)
        if description["TableId"] == nil { description["TableId"] = .string(state.tableID(of: target, description: description)) }
        return description
    }

    /// The CreateTable request for a restore of a table described by `description`: its key schema, the attribute
    /// definitions the kept keys use, the billing mode and capacity the overrides set or the description had, and the
    /// indexes the overrides keep (all of them when there's no override).
    package static func createRequest(for table: String, from description: DynamoDBStandInJSON,
                                      overrides: DynamoDBStandInJSON) throws(DynamoDBStandInError) -> DynamoDBStandInJSON {
        let billing = overrides["BillingModeOverride"]?.string ?? description["BillingModeSummary"]?["BillingMode"]?.string ?? "PROVISIONED"
        let provisioned = billing == "PROVISIONED"
        let tableThroughput = overrides["ProvisionedThroughputOverride"] ?? DynamoDBStandInBackups.throughput(description["ProvisionedThroughput"])
        var request: [String: DynamoDBStandInJSON] = ["TableName": .string(table), "KeySchema": description["KeySchema"] ?? [],
                                                      "BillingMode": .string(billing)]
        if provisioned { request["ProvisionedThroughput"] = tableThroughput }
        if !provisioned, let onDemand = overrides["OnDemandThroughputOverride"] ?? description["OnDemandThroughput"] {
            request["OnDemandThroughput"] = onDemand
        }
        var keyNames = Set(DynamoDBStandInTableSnapshot.keyNames(of: description))
        let local = try kept(description["LocalSecondaryIndexes"], override: overrides["LocalSecondaryIndexOverride"], kind: "local")
        if !local.isEmpty {
            request["LocalSecondaryIndexes"] = .array(local.map { index in
                ["IndexName": index["IndexName"] ?? .null, "KeySchema": index["KeySchema"] ?? [], "Projection": index["Projection"] ?? [:]]
            })
        }
        let global = try kept(description["GlobalSecondaryIndexes"], override: overrides["GlobalSecondaryIndexOverride"], kind: "global")
        if !global.isEmpty {
            request["GlobalSecondaryIndexes"] = .array(global.map { index in
                var entry: [String: DynamoDBStandInJSON] = ["IndexName": index["IndexName"] ?? .null, "KeySchema": index["KeySchema"] ?? [],
                                                            "Projection": index["Projection"] ?? [:]]
                if provisioned {
                    let own = DynamoDBStandInBackups.throughput(index["ProvisionedThroughput"])
                    entry["ProvisionedThroughput"] = own["ReadCapacityUnits"]?.int ?? 0 > 0 ? own : tableThroughput
                } else if let onDemand = index["OnDemandThroughput"] {
                    entry["OnDemandThroughput"] = onDemand
                }
                return .object(entry)
            })
        }
        for index in local + global {
            keyNames.formUnion(DynamoDBStandInTableSnapshot.keyNames(of: index))
        }
        request["AttributeDefinitions"] = .array((description["AttributeDefinitions"]?.array ?? []).filter { definition in
            definition["AttributeName"]?.string.map(keyNames.contains) ?? false
        })
        return .object(request)
    }

    /// The indexes of a description that an override keeps: every one without an override, else those it names, each
    /// taking what the override gives (key schema, projection, capacity) over what the description had. An override
    /// naming an index the table didn't have is refused, since a restore can't add one [rt].
    static func kept(_ indexes: DynamoDBStandInJSON?, override: DynamoDBStandInJSON?, kind: String) throws(DynamoDBStandInError) -> [DynamoDBStandInJSON] {
        let existing = indexes?.array ?? []
        guard let override = override?.array else { return existing }
        var kept: [DynamoDBStandInJSON] = []
        for entry in override {
            let name = entry["IndexName"]?.string ?? ""
            guard var index = existing.first(where: { $0["IndexName"]?.string == name })?.object else {
                throw unknownIndex.error(["kind": kind, "index": name])
            }
            for (member, value) in entry.object ?? [:] {
                index[member] = value
            }
            kept.append(.object(index))
        }
        return kept
    }

    /// Writes `items` into `target` with BatchWriteItem, 25 at a time, sending unprocessed items again.
    package static func write(_ items: [DynamoDBStandInJSON], into target: DynamoDBStandInProtection.TableKey,
                              front: DynamoDBStandInFront) async throws(DynamoDBStandInError) {
        var start = 0
        while start < items.count {
            var requests = items[start..<min(start + 25, items.count)].map { item -> DynamoDBStandInJSON in ["PutRequest": ["Item": item]] }
            var attempts = 0
            while !requests.isEmpty {
                attempts += 1
                if attempts > 20 { throw DynamoDBStandInRules.internalError.error(["reason": "DynamoDB local kept items unprocessed"]) }
                let reply = try await front.local("BatchWriteItem", ["RequestItems": .object([target.table: .array(requests)])],
                                                  account: target.account, region: target.region)
                requests = reply["UnprocessedItems"]?[target.table]?.array ?? []
                if !requests.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
            }
            start += 25
        }
    }

    /// The restore that made `key`'s table, while the table lives.
    package static func restore(of key: DynamoDBStandInProtection.TableKey, front: DynamoDBStandInFront) -> Restore? {
        front.protection.withStorage { $0.restores[key] }
    }

    /// A table description as a restored table shows it: CREATING while the restore runs, and its `RestoreSummary`
    /// always. Other tables' descriptions are left as they are.
    package static func decorate(_ description: inout DynamoDBStandInJSON, key: DynamoDBStandInProtection.TableKey, front: DynamoDBStandInFront) {
        guard let restore = restore(of: key, front: front), var table = description.object else { return }
        let now = front.protection.now
        if restore.isInProgress(at: now) { table["TableStatus"] = "CREATING" }
        table["RestoreSummary"] = restore.summary(at: now)
        description = .object(table)
    }

    // MARK: Rules

    /// This file's rules.
    static let rules: [DynamoDBStandInRule] = [progress, notCarried, targetExists, targetInUse, tooMany, unknownIndex, crossRegionEncryption]

    /// CREATING with `RestoreInProgress`, then ACTIVE.
    static let progress = DynamoDBStandInRule(
        "restore.progress", sources: [DynamoDBStandInRules.guidePage("PointInTimeRecovery.Tutorial"), DynamoDBStandInRules.apiPage("RestoreSummary")],
        summary: "A restore answers the new table's description at once, CREATING with RestoreSummary.RestoreInProgress true; the table stays "
            + "so for the configuration's restoreSeconds (--restore-seconds, 2) after its items are written (before the reply), then is ACTIVE, keeping RestoreSummary with "
            + "RestoreInProgress false. AWS's restore times depend on size and indexes.", runSheet: "q19")

    /// What a restored table doesn't get.
    static let notCarried = DynamoDBStandInRule(
        "restore.not-carried", sources: [DynamoDBStandInRules.guidePage("CreateBackup"), DynamoDBStandInRules.apiPage("RestoreTableFromBackup"),
                                         DynamoDBStandInRules.guidePage("Restore.Tutorial")],
        summary: "A restored table gets the key schema, the kept indexes, the billing mode and capacity (overridden or as backed up), and every "
            + "item; not the stream, time to live, tags, policies, auto scaling, point-in-time recovery, deletion protection or Contributor "
            + "Insights, and its table class is Standard, as the pages say.", isDocumentedText: true)

    /// The target table exists.
    static let targetExists = DynamoDBStandInRule(
        "restore.target-exists", sources: [DynamoDBStandInRules.apiPage("RestoreTableFromBackup")],
        summary: "A restore into a table name that's taken is refused with TableAlreadyExistsException; the words are the stand-in's.",
        code: "TableAlreadyExistsException", message: "Table already exists: {table}", runSheet: "q18")

    /// The target table is still being restored.
    static let targetInUse = DynamoDBStandInRule(
        "restore.target-in-use", sources: [DynamoDBStandInRules.apiPage("RestoreTableFromBackup")],
        summary: "A restore into a table that another restore is still making is refused with TableInUseException; the words are the stand-in's.",
        code: "TableInUseException", message: "Table is being created: {table}", runSheet: "q18")

    /// Too many restores at once.
    static let tooMany = DynamoDBStandInRule(
        "restore.limit", sources: [DynamoDBStandInRules.apiPage("RestoreTableFromBackup"), DynamoDBStandInRules.guidePage("ServiceQuotas")],
        summary: "A 51st restore while 50 of the account's are still CREATING is refused with LimitExceededException; the words are the "
            + "stand-in's.", code: "LimitExceededException", message: "Up to {limit} restores may run at once in an account.", runSheet: "q18")

    /// An index override naming an index the table didn't have.
    static let unknownIndex = DynamoDBStandInRule(
        "restore.unknown-index", sources: [DynamoDBStandInRules.guidePage("Restore.Tutorial")],
        summary: "GlobalSecondaryIndexOverride and LocalSecondaryIndexOverride keep a subset of the table's indexes (an empty list drops them "
            + "all); one naming an index the table didn't have is refused with ValidationException, since a restore can't add an index. The "
            + "words are the stand-in's.",
        code: "ValidationException", message: "The {kind} secondary index {index} isn't in the table being restored; a restore can only keep "
            + "or drop the table's own indexes.", runSheet: "q18")

    /// A cross-region restore needs its encryption said.
    static let crossRegionEncryption = DynamoDBStandInRule(
        "restore.cross-region-encryption", sources: [DynamoDBStandInRules.guidePage("Restore.Tutorial"),
                                                     DynamoDBStandInRules.guidePage("PointInTimeRecovery.Tutorial")],
        summary: "A restore into another region than the backup's or source table's needs SSESpecificationOverride, as the tutorials say; "
            + "without it the request is refused with ValidationException in the stand-in's words.",
        code: "ValidationException", message: "A restore into another region needs SSESpecificationOverride.", runSheet: "q18")
}
