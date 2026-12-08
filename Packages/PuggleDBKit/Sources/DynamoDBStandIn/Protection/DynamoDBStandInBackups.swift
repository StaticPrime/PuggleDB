import Foundation

/// On-demand backups: CreateBackup, DescribeBackup, ListBackups and DeleteBackup, which DynamoDB local lacks.
///
/// A backup is a snapshot of the table (its description, time-to-live setting and every item) read from DynamoDB local
/// when it's asked for. It's CREATING for the configuration's `backupSeconds`, then AVAILABLE, and it outlives its table, as on AWS.
/// Backups live in the region of their table, for the account that made them.
package enum DynamoDBStandInBackups {
    /// One backup as the stand-in keeps it.
    package struct Backup: Sendable {
        package var arn: String
        package var name: String
        /// USER (made by a caller) or SYSTEM (made by DynamoDB, as when a table with point-in-time recovery is deleted).
        package var type: String
        package var created: Date
        /// When it becomes AVAILABLE.
        package var readyAt: Date
        /// When a SYSTEM backup expires; nil for USER backups.
        package var expires: Date?
        /// The ID of the table it was made from.
        package var tableID: String
        package var snapshot: DynamoDBStandInTableSnapshot

        /// The table it was made from, which also says the backup's account and region.
        package var table: DynamoDBStandInProtection.TableKey { snapshot.key }

        /// CREATING until `readyAt`, then AVAILABLE.
        package func status(at date: Date) -> String {
            date < readyAt ? "CREATING" : "AVAILABLE"
        }
    }

    /// The operations this file answers.
    static let operations: [String: DynamoDBStandInOperation] = [
        DynamoDBStandInRouter.dynamoDBPrefix + ".CreateBackup": { call in try await createBackup(call) },
        DynamoDBStandInRouter.dynamoDBPrefix + ".DescribeBackup": { call in try describeBackup(call) },
        DynamoDBStandInRouter.dynamoDBPrefix + ".ListBackups": { call in try listBackups(call) },
        DynamoDBStandInRouter.dynamoDBPrefix + ".DeleteBackup": { call in try deleteBackup(call) },
    ]

    // MARK: Operations

    /// CreateBackup: a snapshot of the table, CREATING for a moment, then AVAILABLE [cb].
    static func createBackup(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let tableText = try DynamoDBStandInProtection.required("TableName", in: call.body, as: "tableName")
        let name = try DynamoDBStandInProtection.required("BackupName", in: call.body, as: "backupName")
        try DynamoDBStandInProtection.checkName(name, member: "backupName")
        let key = try DynamoDBStandInProtection.table(tableText, call: call)
        let state = call.front.protection
        let now = state.now
        let busy = state.withStorage { storage in
            storage.backups.values.contains { $0.table == key && $0.status(at: now) == "CREATING" }
        }
        if busy { throw inUse.error(["table": key.table]) }
        let backup = try await make(key, name: name, type: "USER", front: call.front, at: now)
        return .json(["BackupDetails": details(backup, at: now)])
    }

    /// Makes a backup of `key`'s table now, keeps it, and has it become AVAILABLE after the configuration's `backupSeconds`.
    package static func make(_ key: DynamoDBStandInProtection.TableKey, name: String, type: String, expires: Date? = nil, front: DynamoDBStandInFront,
                             at date: Date, snapshot: DynamoDBStandInTableSnapshot? = nil) async throws(DynamoDBStandInError) -> Backup {
        let snapshot = if let snapshot { snapshot } else { try await DynamoDBStandInTableSnapshot.take(key, front: front, at: date) }
        let state = front.protection
        let seconds = front.configuration.backupSeconds
        let backup = Backup(arn: key.arn + "/backup/" + DynamoDBStandInProtection.resourceID(at: date), name: name, type: type, created: date,
                            readyAt: date.addingTimeInterval(seconds), expires: expires, tableID: state.tableID(of: key, description: snapshot.description),
                            snapshot: snapshot)
        state.withStorage { $0.backups[backup.arn] = backup }
        front.events.record(.protection("backup", resource: backup.arn, status: "CREATING"))
        state.announce(.protection("backup", resource: backup.arn, status: "AVAILABLE"), about: "backup " + backup.arn, in: seconds, events: front.events)
        return backup
    }

    /// DescribeBackup: the backup's details, its table's and the table's features [model].
    static func describeBackup(_ call: DynamoDBStandInCall) throws -> DynamoDBStandInReply {
        let backup = try find(call)
        return .json(["BackupDescription": description(backup, at: call.front.protection.now)])
    }

    /// ListBackups: the account's CREATING and AVAILABLE backups in the region, oldest first, filtered and paged as the
    /// page says [lb].
    static func listBackups(_ call: DynamoDBStandInCall) throws -> DynamoDBStandInReply {
        let body = call.body
        let type = body["BackupType"]?.string ?? "USER"
        guard ["USER", "SYSTEM", "AWS_BACKUP", "ALL"].contains(type) else {
            throw DynamoDBStandInRules.protectionValidation.error(["value": type, "member": "backupType",
                                                                   "constraint": "Member must satisfy enum value set: [USER, SYSTEM, AWS_BACKUP, ALL]"])
        }
        let limit = body["Limit"]?.int
        if let limit, !(1...100).contains(limit) {
            throw DynamoDBStandInRules.protectionValidation.error(["value": String(limit), "member": "limit",
                                                                   "constraint": limit < 1 ? "Member must have value greater than or equal to 1"
                                                                       : "Member must have value less than or equal to 100"])
        }
        var table: String?
        if let text = body["TableName"]?.string { table = try DynamoDBStandInProtection.table(text, call: call).table }
        let lower = DynamoDBStandInProtection.date(body["TimeRangeLowerBound"])
        let upper = DynamoDBStandInProtection.date(body["TimeRangeUpperBound"])
        let start = body["ExclusiveStartBackupArn"]?.string
        let state = call.front.protection
        let now = state.now
        var backups = state.withStorage { Array($0.backups.values) }.filter { backup in
            backup.table.account == call.account && backup.table.region == call.region
                && (type == "ALL" ? ["USER", "SYSTEM"].contains(backup.type) : backup.type == type)
                && table.map { $0 == backup.table.table } ?? true
                && lower.map { backup.created >= $0 } ?? true && upper.map { backup.created < $0 } ?? true
                && backup.expires.map { $0 > now } ?? true
        }.sorted { ($0.created, $0.arn) < ($1.created, $1.arn) }
        if let start, let index = backups.firstIndex(where: { $0.arn == start }) {
            backups.removeFirst(index + 1)
        }
        var reply: [String: DynamoDBStandInJSON] = [:]
        if let limit, backups.count > limit {
            backups = Array(backups.prefix(limit))
            reply["LastEvaluatedBackupArn"] = backups.last.map { .string($0.arn) }
        }
        reply["BackupSummaries"] = .array(backups.map { summary($0, at: now) })
        return .json(.object(reply))
    }

    /// DeleteBackup: gone, and its description once more with BackupStatus DELETED [db]. A backup still being made,
    /// or that a restore still reads, is in use.
    static func deleteBackup(_ call: DynamoDBStandInCall) throws -> DynamoDBStandInReply {
        let backup = try find(call)
        let state = call.front.protection
        let now = state.now
        let restoring = state.withStorage { storage in
            storage.restores.values.contains { $0.sourceBackupArn == backup.arn && $0.isInProgress(at: now) }
        }
        if backup.status(at: now) == "CREATING" || restoring { throw inUse.error(["table": backup.table.table]) }
        state.withStorage { _ = $0.backups.removeValue(forKey: backup.arn) }
        call.front.events.record(.protection("backup", resource: backup.arn, status: "DELETED"))
        var description = description(backup, at: now).object ?? [:]
        var details = description["BackupDetails"]?.object ?? [:]
        details["BackupStatus"] = "DELETED"
        description["BackupDetails"] = .object(details)
        return .json(["BackupDescription": .object(description)])
    }

    /// The backup a request's `BackupArn` names in the caller's account and region; BackupNotFoundException otherwise.
    static func find(_ call: DynamoDBStandInCall, anyRegion: Bool = false) throws(DynamoDBStandInError) -> Backup {
        let arn = try DynamoDBStandInProtection.required("BackupArn", in: call.body, as: "backupArn")
        let backup = call.front.protection.withStorage { $0.backups[arn] }
        guard let backup, backup.table.account == call.account, anyRegion || backup.table.region == call.region,
              backup.expires.map({ $0 > call.front.protection.now }) ?? true else {
            throw notFound.error(["arn": arn])
        }
        return backup
    }

    // MARK: Shapes

    /// `BackupDetails` [bd].
    static func details(_ backup: Backup, at date: Date) -> DynamoDBStandInJSON {
        var details: [String: DynamoDBStandInJSON] = [
            "BackupArn": .string(backup.arn), "BackupName": .string(backup.name), "BackupSizeBytes": .number(String(backup.snapshot.sizeBytes)),
            "BackupStatus": .string(backup.status(at: date)), "BackupType": .string(backup.type),
            "BackupCreationDateTime": DynamoDBStandInProtection.epoch(backup.created),
        ]
        if let expires = backup.expires { details["BackupExpiryDateTime"] = DynamoDBStandInProtection.epoch(expires) }
        return .object(details)
    }

    /// `BackupSummary`: a ListBackups row [model].
    static func summary(_ backup: Backup, at date: Date) -> DynamoDBStandInJSON {
        var summary = details(backup, at: date).object ?? [:]
        summary["TableName"] = .string(backup.table.table)
        summary["TableArn"] = .string(backup.table.arn)
        summary["TableId"] = .string(backup.tableID)
        return .object(summary)
    }

    /// `BackupDescription`: the details, `SourceTableDetails` and `SourceTableFeatureDetails` [model].
    static func description(_ backup: Backup, at date: Date) -> DynamoDBStandInJSON {
        let table = backup.snapshot.description
        let billing = table["BillingModeSummary"]?["BillingMode"]?.string ?? "PROVISIONED"
        var source: [String: DynamoDBStandInJSON] = [
            "TableName": .string(backup.table.table), "TableId": .string(backup.tableID), "TableArn": .string(backup.table.arn),
            "KeySchema": table["KeySchema"] ?? [], "BillingMode": .string(billing),
            "TableSizeBytes": .number(String(backup.snapshot.sizeBytes)), "ItemCount": .number(String(backup.snapshot.items.count)),
            "ProvisionedThroughput": throughput(table["ProvisionedThroughput"]),
        ]
        if let created = table["CreationDateTime"] { source["TableCreationDateTime"] = created }
        if let onDemand = table["OnDemandThroughput"] { source["OnDemandThroughput"] = onDemand }
        var features: [String: DynamoDBStandInJSON] = [:]
        let local = (table["LocalSecondaryIndexes"]?.array ?? []).map { index in
            DynamoDBStandInJSON.object(["IndexName": index["IndexName"] ?? .null, "KeySchema": index["KeySchema"] ?? [], "Projection": index["Projection"] ?? [:]])
        }
        if !local.isEmpty { features["LocalSecondaryIndexes"] = .array(local) }
        let global = (table["GlobalSecondaryIndexes"]?.array ?? []).map { index in
            var entry: [String: DynamoDBStandInJSON] = ["IndexName": index["IndexName"] ?? .null, "KeySchema": index["KeySchema"] ?? [],
                                                        "Projection": index["Projection"] ?? [:], "ProvisionedThroughput": throughput(index["ProvisionedThroughput"])]
            if let onDemand = index["OnDemandThroughput"] { entry["OnDemandThroughput"] = onDemand }
            return DynamoDBStandInJSON.object(entry)
        }
        if !global.isEmpty { features["GlobalSecondaryIndexes"] = .array(global) }
        if let stream = table["StreamSpecification"] { features["StreamDescription"] = stream }
        if let timeToLive = backup.snapshot.timeToLive { features["TimeToLiveDescription"] = timeToLive }
        if let encryption = table["SSEDescription"] { features["SSEDescription"] = encryption }
        return ["BackupDetails": details(backup, at: date), "SourceTableDetails": .object(source), "SourceTableFeatureDetails": .object(features)]
    }

    /// A description's provisioned throughput with only the read and write units (zeros for on-demand).
    static func throughput(_ value: DynamoDBStandInJSON?) -> DynamoDBStandInJSON {
        ["ReadCapacityUnits": value?["ReadCapacityUnits"] ?? 0, "WriteCapacityUnits": value?["WriteCapacityUnits"] ?? 0]
    }

    // MARK: Rules

    /// This file's rules.
    static let rules: [DynamoDBStandInRule] = [contents, lifecycle, arnForm, listing, deletion, notFound, inUse]

    /// What a backup holds.
    static let contents = DynamoDBStandInRule(
        "backup.contents", sources: [DynamoDBStandInRules.apiPage("CreateBackup"), DynamoDBStandInRules.guidePage("CreateBackup")],
        summary: "A backup holds the table's key schema, indexes, capacity, stream and time-to-live settings and every item, read from DynamoDB "
            + "local with consistent reads when the backup is asked for (AWS promises everything committed a minute before); BackupSizeBytes "
            + "is the items' size at once, where AWS updates it about every six hours. Deleting the table keeps its backups.",
        isDocumentedText: true)

    /// CREATING, then AVAILABLE.
    static let lifecycle = DynamoDBStandInRule(
        "backup.lifecycle", sources: [DynamoDBStandInRules.apiPage("BackupDetails"), DynamoDBStandInRules.guidePage("Backup.Tutorial")],
        summary: "A new backup is CREATING for the configuration's backupSeconds (--backup-seconds, 1), then AVAILABLE (the enum's value; the page's prose says ACTIVE); how long "
            + "AWS takes is for the live round.", runSheet: "q18")

    /// The backup's ARN.
    static let arnForm = DynamoDBStandInRule(
        "backup.arn", sources: [DynamoDBStandInRules.guidePage("Backup.Tutorial")],
        summary: "A backup's ARN is the table's ARN, /backup/, its time in milliseconds as 14 digits, - and 8 hex digits, as in the tutorial's "
            + "example (…:table/Music/backup/01489173575360-b308cd7d).", runSheet: "q18")

    /// ListBackups' filters and pages.
    static let listing = DynamoDBStandInRule(
        "backup.list", sources: [DynamoDBStandInRules.apiPage("ListBackups")],
        summary: "ListBackups lists the account's CREATING and AVAILABLE backups in the request's region, oldest first: BackupType USER when "
            + "it's left out, ALL for USER and SYSTEM, none of AWS_BACKUP; TableName, TimeRangeLowerBound (inclusive) and TimeRangeUpperBound "
            + "(exclusive) filter; Limit (1 to 100) pages, with LastEvaluatedBackupArn while more remain. The order AWS lists them in is for the "
            + "live round.", runSheet: "q18")

    /// DeleteBackup.
    static let deletion = DynamoDBStandInRule(
        "backup.delete", sources: [DynamoDBStandInRules.apiPage("DeleteBackup")],
        summary: "DeleteBackup answers the backup's description with BackupStatus DELETED, and the backup is gone from then on.",
        isDocumentedText: true)

    /// A backup that isn't there.
    static let notFound = DynamoDBStandInRule(
        "backup.not-found", sources: [DynamoDBStandInRules.apiPage("DescribeBackup"), DynamoDBStandInRules.apiPage("DeleteBackup")],
        summary: "A BackupArn of no backup of the caller's account in the request's region (or one deleted or expired) is refused with "
            + "BackupNotFoundException; the words are the stand-in's.",
        code: "BackupNotFoundException", message: "Backup not found: {arn}", runSheet: "q18")

    /// Another backup operation on the table or backup is running.
    static let inUse = DynamoDBStandInRule(
        "backup.in-use", sources: [DynamoDBStandInRules.apiPage("CreateBackup"), DynamoDBStandInRules.apiPage("DeleteBackup")],
        summary: "A backup of a table that already has one being made, or deleting or restoring a backup that's still being made or that a "
            + "restore still reads, is refused with BackupInUseException; the words are the page's description of the error.",
        code: "BackupInUseException",
        message: "There is another ongoing conflicting backup control plane operation on the table. The backup is either being created, deleted "
            + "or restored to a table.", runSheet: "q18")
}
