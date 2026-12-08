import Foundation

/// Point-in-time recovery: UpdateContinuousBackups, DescribeContinuousBackups and RestoreTableToPointInTime, which
/// DynamoDB local lacks, and the SYSTEM backup a table with point-in-time recovery leaves when it's deleted.
///
/// Turning recovery on takes a snapshot of the table, as a backup does. After that, each successful write to the table
/// (an item written or deleted, a transaction, a PartiQL statement that isn't a SELECT, a change to the table or its
/// time to live) marks it changed as of that moment. The changed table's next snapshot is taken before the first write
/// of a later second reaches DynamoDB local, a second after the change at the latest, and before a restore or export
/// reads the snapshots, and it holds the table as of the change: so a restore to any second picks the newest snapshot
/// at or before it and gets the table as it was then.
///
/// Hooks it fills, one line each in the front's files: `DynamoDBStandInFront.requestFilters` (`beforeWrite`) and
/// `DynamoDBStandInFront.observers` (`afterWrite`).
package enum DynamoDBStandInPointInTime {
    /// A table's point-in-time recovery while it's on.
    package struct Recovery: Sendable {
        /// `RecoveryPeriodInDays`, 1 to 35.
        package var period: Int
        package var enabledAt: Date
        /// The earliest restorable time: the time recovery was turned on, moving forward as the period passes, and at
        /// once when the period is shortened; never back.
        package var windowStart: Date
        /// The table's snapshots, oldest first, each as of its `taken` time.
        package var snapshots: [DynamoDBStandInTableSnapshot]
        /// When the table first changed since its newest snapshot; nil when it hasn't.
        package var changedSince: Date?

        /// Moves the window's start forward to `now` less the period, and drops the snapshots before it but the one the
        /// table was as of at the start.
        mutating func advance(to now: Date) {
            let floor = now.addingTimeInterval(-Double(period) * DynamoDBStandInPointInTime.day)
            if floor > windowStart { windowStart = floor }
            if let index = snapshots.lastIndex(where: { $0.taken <= windowStart }), index > 0 { snapshots.removeFirst(index) }
        }

        /// Keeps at most `maximumSnapshots`: past that, the snapshot taken closest after the one before it is dropped,
        /// again and again, so the window keeps its ends and the busiest stretches lose detail first.
        mutating func thin() {
            while snapshots.count > DynamoDBStandInPointInTime.maximumSnapshots {
                var dropped = 1
                var narrowest = Double.infinity
                for index in 1..<(snapshots.count - 1) {
                    let gap = snapshots[index + 1].taken.timeIntervalSince(snapshots[index - 1].taken)
                    if gap < narrowest {
                        narrowest = gap
                        dropped = index
                    }
                }
                snapshots.remove(at: dropped)
            }
        }

        /// The earliest and latest restorable times at `now`, the latest `lag` seconds back but never before the
        /// earliest.
        func window(at now: Date, lag: Double) -> (earliest: Date, latest: Date) {
            (windowStart, max(windowStart, now.addingTimeInterval(-lag)))
        }
    }

    /// A day in seconds.
    static let day: Double = 86_400
    /// `RecoveryPeriodInDays` when the request leaves it out [model].
    package static let defaultPeriod = 35
    /// How long the SYSTEM backup of a deleted table is kept [pitr-how].
    package static let deletedTableBackupDays = 35
    /// The most snapshots a table keeps.
    package static let maximumSnapshots = 256

    /// The operations this file answers.
    static let operations: [String: DynamoDBStandInOperation] = [
        DynamoDBStandInRouter.dynamoDBPrefix + ".UpdateContinuousBackups": { call in try await updateContinuousBackups(call) },
        DynamoDBStandInRouter.dynamoDBPrefix + ".DescribeContinuousBackups": { call in try await describeContinuousBackups(call) },
        DynamoDBStandInRouter.dynamoDBPrefix + ".RestoreTableToPointInTime": { call in try await restoreToPointInTime(call) },
    ]

    // MARK: Operations

    /// UpdateContinuousBackups: point-in-time recovery on (with its period) or off [ucb].
    static func updateContinuousBackups(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let tableText = try DynamoDBStandInProtection.required("TableName", in: call.body, as: "tableName")
        guard let specification = call.body["PointInTimeRecoverySpecification"] else {
            throw DynamoDBStandInRules.protectionValidation.error(["value": "null", "member": "pointInTimeRecoverySpecification",
                                                                   "constraint": "Member must not be null"])
        }
        guard let enabled = specification["PointInTimeRecoveryEnabled"]?.bool else {
            throw DynamoDBStandInRules.protectionValidation.error(["value": "null", "member": "pointInTimeRecoverySpecification.pointInTimeRecoveryEnabled",
                                                                   "constraint": "Member must not be null"])
        }
        let period = specification["RecoveryPeriodInDays"]?.int ?? defaultPeriod
        if !(1...35).contains(period) {
            throw DynamoDBStandInRules.protectionValidation.error(["value": String(period), "member": "pointInTimeRecoverySpecification.recoveryPeriodInDays",
                                                                   "constraint": period < 1 ? "Member must have value greater than or equal to 1"
                                                                       : "Member must have value less than or equal to 35"])
        }
        let key = try DynamoDBStandInProtection.table(tableText, call: call)
        let front = call.front
        let table = try await DynamoDBStandInProtection.describe(key, front: front)
        if table["TableStatus"]?.string == "CREATING" { throw unavailable.error() }
        let state = front.protection
        if enabled {
            let now = state.now
            let isOn = state.withStorage { storage -> Bool in
                guard storage.pointInTime[key] != nil else { return false }
                storage.pointInTime[key]?.period = period
                storage.pointInTime[key]?.advance(to: now)
                return true
            }
            if !isOn {
                let snapshot = try await DynamoDBStandInTableSnapshot.take(key, front: front, at: now)
                state.withStorage { $0.pointInTime[key] = Recovery(period: period, enabledAt: now, windowStart: now, snapshots: [snapshot]) }
                front.events.record(.protection("point-in-time", resource: key.arn, status: "ENABLED"))
            }
        } else if state.withStorage({ $0.pointInTime.removeValue(forKey: key) }) != nil {
            front.events.record(.protection("point-in-time", resource: key.arn, status: "DISABLED"))
        }
        return .json(["ContinuousBackupsDescription": continuousBackups(of: key, front: front)])
    }

    /// DescribeContinuousBackups: whether point-in-time recovery is on, and its window [dcb].
    static func describeContinuousBackups(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let tableText = try DynamoDBStandInProtection.required("TableName", in: call.body, as: "tableName")
        let key = try DynamoDBStandInProtection.table(tableText, call: call)
        guard try await DynamoDBStandInProtection.exists(key, front: call.front) else {
            throw DynamoDBStandInRules.protectionTableNotFound.error(["table": tableText])
        }
        return .json(["ContinuousBackupsDescription": continuousBackups(of: key, front: call.front)])
    }

    /// `ContinuousBackupsDescription` for `key`'s table: `ContinuousBackupsStatus` always ENABLED, and the
    /// point-in-time recovery status, with the period and window while it's on.
    package static func continuousBackups(of key: DynamoDBStandInProtection.TableKey, front: DynamoDBStandInFront) -> DynamoDBStandInJSON {
        let state = front.protection
        let now = state.now
        let recovery = state.withStorage { storage -> Recovery? in
            storage.pointInTime[key]?.advance(to: now)
            return storage.pointInTime[key]
        }
        guard let recovery else {
            return ["ContinuousBackupsStatus": "ENABLED", "PointInTimeRecoveryDescription": ["PointInTimeRecoveryStatus": "DISABLED"]]
        }
        let (earliest, latest) = recovery.window(at: now, lag: front.configuration.pitrLagSeconds)
        return ["ContinuousBackupsStatus": "ENABLED",
                "PointInTimeRecoveryDescription": ["PointInTimeRecoveryStatus": "ENABLED", "RecoveryPeriodInDays": .number(String(recovery.period)),
                                                   "EarliestRestorableDateTime": DynamoDBStandInProtection.epoch(earliest),
                                                   "LatestRestorableDateTime": DynamoDBStandInProtection.epoch(latest)]]
    }

    /// RestoreTableToPointInTime: a new table as the source table was at a time in its window, in the request's region;
    /// a source in another region needs `SSESpecificationOverride` [rtpit].
    static func restoreToPointInTime(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let body = call.body
        let target = try DynamoDBStandInProtection.required("TargetTableName", in: body, as: "targetTableName")
        try DynamoDBStandInProtection.checkName(target, member: "targetTableName")
        guard let sourceText = body["SourceTableArn"]?.string ?? body["SourceTableName"]?.string else { throw sourceMissing.error() }
        let useLatest = body["UseLatestRestorableTime"]?.bool == true
        let asked = DynamoDBStandInProtection.date(body["RestoreDateTime"])
        if useLatest == (asked != nil) { throw timeMissing.error() }
        let front = call.front
        let source = try DynamoDBStandInProtection.table(sourceText, call: call, otherRegions: true)
        guard try await DynamoDBStandInProtection.exists(source, front: front) else {
            throw DynamoDBStandInRules.protectionTableNotFound.error(["table": sourceText])
        }
        let state = front.protection
        guard state.withStorage({ $0.pointInTime[source] != nil }) else { throw notEnabled.error() }
        if source.region != call.region, body["SSESpecificationOverride"] == nil { throw DynamoDBStandInRestore.crossRegionEncryption.error() }
        await flush(source, front: front)
        let now = state.now
        guard let recovery = state.withStorage({ storage -> Recovery? in
            storage.pointInTime[source]?.advance(to: now)
            return storage.pointInTime[source]
        }) else { throw notEnabled.error() }
        let (earliest, latest) = recovery.window(at: now, lag: front.configuration.pitrLagSeconds)
        let time = asked ?? latest
        guard time >= earliest, time <= latest, let snapshot = recovery.snapshots.last(where: { $0.taken <= time }) ?? recovery.snapshots.first else {
            throw invalidTime.error()
        }
        let description = try await DynamoDBStandInRestore.restore(
            into: DynamoDBStandInProtection.TableKey(account: call.account, region: call.region, table: target),
            from: DynamoDBStandInRestore.Source(snapshot: snapshot, backupArn: nil, tableArn: source.arn, time: time), overrides: body, front: front)
        return .json(["TableDescription": description])
    }

    // MARK: Following writes

    /// The request filter: before a write reaches DynamoDB local, a table it changes that last changed in an earlier
    /// second has its snapshot taken, so the snapshot holds the table as it was before this write; and before a
    /// DeleteTable, a table with recovery on has the snapshot its SYSTEM backup will hold taken.
    package static let beforeWrite: DynamoDBStandInRequestFilter = { call in
        guard call.prefix == DynamoDBStandInRouter.dynamoDBPrefix else { return nil }
        let front = call.front
        let state = front.protection
        if call.operation == "DeleteTable" {
            guard let text = call.body["TableName"]?.string, let key = try? DynamoDBStandInProtection.table(text, call: call),
                  state.withStorage({ $0.pointInTime[key] != nil }) else { return nil }
            if let snapshot = try? await DynamoDBStandInTableSnapshot.take(key, front: front, at: state.now) {
                state.withStorage { $0.deletions[key] = snapshot }
            }
            return nil
        }
        let written = writtenTables(call)
        if written?.isEmpty == true { return nil }
        let second = state.now.timeIntervalSince1970.rounded(.down)
        let request = call
        for key in state.withStorage({ keys(written, call: request, in: $0) }) {
            await flush(key, front: front, changedBefore: second)
        }
        return nil
    }

    /// The observer: a successful write marks the tables it changed, each to have a snapshot taken a second later at the
    /// latest; a successful DeleteTable turns the table's recovery into its SYSTEM backup, and ends what the area kept
    /// about the table.
    package static let afterWrite: DynamoDBStandInObserver = { call, status, _ in
        guard call.prefix == DynamoDBStandInRouter.dynamoDBPrefix else { return }
        if call.operation == "DeleteTable" {
            await deleted(call, succeeded: status == 200)
            return
        }
        let written = writtenTables(call)
        guard status == 200, written?.isEmpty != true else { return }
        let front = call.front
        let state = front.protection
        let now = state.now
        let marked = state.withStorage { storage in
            keys(written, call: call, in: storage).filter { key in
                guard storage.pointInTime[key] != nil, storage.pointInTime[key]?.changedSince == nil else { return false }
                storage.pointInTime[key]?.changedSince = now
                return true
            }
        }
        for key in marked {
            Task { [weak front] in
                try? await Task.sleep(for: .seconds(1))
                if let front { await flush(key, front: front) }
            }
        }
    }

    /// The tables a write names: by name or ARN, and nil for every table of the caller's region (a PartiQL write, whose
    /// table is in its statement). Empty for a request that writes nothing.
    static func writtenTables(_ call: DynamoDBStandInCall) -> [String]? {
        let body = call.body
        switch call.operation {
        case "PutItem", "UpdateItem", "DeleteItem", "UpdateTable", "UpdateTimeToLive":
            return body["TableName"]?.string.map { [$0] } ?? []
        case "BatchWriteItem":
            return Array((body["RequestItems"]?.object ?? [:]).keys)
        case "TransactWriteItems":
            return (body["TransactItems"]?.array ?? []).flatMap { action in
                ["Put", "Update", "Delete"].compactMap { action[$0]?["TableName"]?.string }
            }
        case "ExecuteStatement":
            return isWrite(body["Statement"]?.string) ? nil : []
        case "BatchExecuteStatement":
            return (body["Statements"]?.array ?? []).contains { isWrite($0["Statement"]?.string) } ? nil : []
        case "ExecuteTransaction":
            return (body["TransactStatements"]?.array ?? []).contains { isWrite($0["Statement"]?.string) } ? nil : []
        default:
            return []
        }
    }

    /// Whether a PartiQL statement may write: anything but a SELECT.
    static func isWrite(_ statement: String?) -> Bool {
        guard let statement else { return false }
        return !statement.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().hasPrefix("SELECT")
    }

    /// The tables with recovery on among `names` (every one of the caller's region for nil).
    static func keys(_ names: [String]?, call: DynamoDBStandInCall, in storage: DynamoDBStandInProtectionState.Storage) -> [DynamoDBStandInProtection.TableKey] {
        guard let names else {
            return storage.pointInTime.keys.filter { $0.account == call.account && $0.region == call.region }
        }
        return Set(names).map { name in
            DynamoDBStandInProtection.TableKey(account: call.account, region: call.region, table: DynamoDBStandInRewrite.ARN(name)?.table ?? name)
        }.filter { storage.pointInTime[$0] != nil }
    }

    /// Takes the snapshot of a changed table, as of the time it changed, one table's snapshots at a time; with
    /// `changedBefore`, only when the change was in an earlier second than it (and otherwise waits for a snapshot
    /// already being taken).
    package static func flush(_ key: DynamoDBStandInProtection.TableKey, front: DynamoDBStandInFront, changedBefore second: Double? = nil) async {
        let state = front.protection
        await state.snapshotQueue.run(key) {
            guard let since = state.withStorage({ storage -> Date? in
                guard let since = storage.pointInTime[key]?.changedSince else { return nil }
                if let second, since.timeIntervalSince1970.rounded(.down) >= second { return nil }
                storage.pointInTime[key]?.changedSince = nil
                return since
            }) else { return }
            guard let snapshot = try? await DynamoDBStandInTableSnapshot.take(key, front: front, at: since) else { return }
            let now = state.now
            state.withStorage { storage in
                guard storage.pointInTime[key] != nil else { return }
                storage.pointInTime[key]?.snapshots.append(snapshot)
                storage.pointInTime[key]?.snapshots.sort { $0.taken < $1.taken }
                storage.pointInTime[key]?.thin()
                storage.pointInTime[key]?.advance(to: now)
            }
        }
    }

    /// Takes the snapshot of every changed table `scope` names now, for a settle.
    package static func flushAll(_ front: DynamoDBStandInFront, scope: DynamoDBStandInScope = .everything) async {
        let changed = front.protection.withStorage { storage in storage.pointInTime.filter { $0.value.changedSince != nil }.map(\.key) }
        for key in changed where scope.contains(account: key.account, table: key.table) {
            await flush(key, front: front)
        }
    }

    /// A DeleteTable done (or refused): the table's SYSTEM backup is kept from the snapshot taken before it, and its
    /// recovery, restore summary and table ID are let go.
    static func deleted(_ call: DynamoDBStandInCall, succeeded: Bool) async {
        guard let text = call.body["TableName"]?.string, let key = try? DynamoDBStandInProtection.table(text, call: call) else { return }
        let front = call.front
        let state = front.protection
        let snapshot = state.withStorage { storage -> DynamoDBStandInTableSnapshot? in
            let snapshot = storage.deletions.removeValue(forKey: key)
            guard succeeded else { return nil }
            storage.pointInTime[key] = nil
            storage.restores[key] = nil
            storage.tableIDs[key] = nil
            return snapshot
        }
        guard let snapshot else { return }
        let now = state.now
        _ = try? await DynamoDBStandInBackups.make(key, name: key.table + "$DeletedTableBackup", type: "SYSTEM",
                                                   expires: now.addingTimeInterval(Double(deletedTableBackupDays) * day), front: front, at: now,
                                                   snapshot: snapshot)
    }

    // MARK: Rules

    /// This file's rules.
    static let rules: [DynamoDBStandInRule] = [status, window, snapshots, deletedTableBackup, unavailable, notEnabled, invalidTime, sourceMissing, timeMissing]

    /// ENABLED and DISABLED.
    static let status = DynamoDBStandInRule(
        "point-in-time.status", sources: [DynamoDBStandInRules.guidePage("PointInTimeRecovery_Howitworks"),
                                          DynamoDBStandInRules.apiPage("ContinuousBackupsDescription")],
        summary: "ContinuousBackupsStatus is always ENABLED, as the guide says; PointInTimeRecoveryStatus is ENABLED or DISABLED (no ENABLING), "
            + "and only while it's ENABLED does the description carry RecoveryPeriodInDays and the window. Turning it on takes effect at once.",
        runSheet: "q19")

    /// The restorable window.
    static let window = DynamoDBStandInRule(
        "point-in-time.window", sources: [DynamoDBStandInRules.apiPage("UpdateContinuousBackups"),
                                          DynamoDBStandInRules.guidePage("PointInTimeRecovery_Howitworks"),
                                          DynamoDBStandInRules.guidePage("Point-in-time-recovery")],
        summary: "EarliestRestorableDateTime is when recovery was turned on, moving forward as RecoveryPeriodInDays (1 to 35, 35 when left out) "
            + "passes and at once when the period is shortened, never back when it's raised; LatestRestorableDateTime is the configuration's "
            + "pitrLagSeconds (--pitr-lag, 300) before now (\"typically 5 minutes\"), never before the earliest. Turning recovery off drops the "
            + "window; turning it on again starts a new one.", runSheet: "q19")

    /// How the stand-in follows a table's changes.
    static let snapshots = DynamoDBStandInRule(
        "point-in-time.snapshots", sources: [DynamoDBStandInRules.guidePage("pointintimerecovery_restores"),
                                             DynamoDBStandInRules.guidePage("PointInTimeRecovery.Tutorial")],
        summary: "A restore is to the second, as on AWS: the stand-in snapshots a table when recovery is turned on and once for each second "
            + "in which it was written to (items, transactions, PartiQL other than SELECT, UpdateTable, UpdateTimeToLive). Deviations: items that "
            + "time to live deletes inside DynamoDB local are missed until the table's next write; a table keeps at most 256 snapshots, past "
            + "which the most closely spaced are dropped first; and a restore gets the table's capacity and indexes as they were at the time, "
            + "with the restore's overrides.", runSheet: "q19")

    /// The SYSTEM backup of a deleted table.
    static let deletedTableBackup = DynamoDBStandInRule(
        "point-in-time.deleted-table-backup", sources: [DynamoDBStandInRules.guidePage("PointInTimeRecovery_Howitworks"),
                                                        DynamoDBStandInRules.apiPage("BackupDetails")],
        summary: "Deleting a table with point-in-time recovery on makes a SYSTEM backup named <table>$DeletedTableBackup of the table just "
            + "before it was deleted, kept for 35 days, as the guide says; ListBackups shows it for BackupType SYSTEM or ALL, and "
            + "RestoreTableFromBackup restores it. A DeleteTable that fails leaves no backup.", isDocumentedText: true)

    /// Recovery can't be changed yet.
    static let unavailable = DynamoDBStandInRule(
        "point-in-time.unavailable", sources: [DynamoDBStandInRules.apiPage("UpdateContinuousBackups")],
        summary: "UpdateContinuousBackups on a table that's still CREATING is refused with ContinuousBackupsUnavailableException; the words "
            + "are the page's description of the error.",
        code: "ContinuousBackupsUnavailableException", message: "Backups have not yet been enabled for this table", runSheet: "q19")

    /// Recovery isn't on for the source table.
    static let notEnabled = DynamoDBStandInRule(
        "point-in-time.not-enabled", sources: [DynamoDBStandInRules.apiPage("RestoreTableToPointInTime")],
        summary: "RestoreTableToPointInTime from a table without point-in-time recovery is refused with "
            + "PointInTimeRecoveryUnavailableException; the words are the page's description of the error.",
        code: "PointInTimeRecoveryUnavailableException", message: "Point in time recovery has not yet been enabled for this source table.",
        runSheet: "q19")

    /// A time outside the window.
    static let invalidTime = DynamoDBStandInRule(
        "point-in-time.invalid-time", sources: [DynamoDBStandInRules.apiPage("RestoreTableToPointInTime")],
        summary: "A RestoreDateTime before EarliestRestorableDateTime or after LatestRestorableDateTime is refused with "
            + "InvalidRestoreTimeException; the words are the page's description of the error.",
        code: "InvalidRestoreTimeException",
        message: "An invalid restore time was specified. RestoreDateTime must be between EarliestRestorableDateTime and LatestRestorableDateTime.",
        runSheet: "q19")

    /// No source table.
    static let sourceMissing = DynamoDBStandInRule(
        "point-in-time.source-missing", sources: [DynamoDBStandInRules.apiPage("RestoreTableToPointInTime")],
        summary: "RestoreTableToPointInTime needs SourceTableArn or SourceTableName (the ARN is used when both are given); without either it's "
            + "refused with ValidationException in the stand-in's words.",
        code: "ValidationException", message: "Either SourceTableArn or SourceTableName must be given.", runSheet: "q19")

    /// No time, or two.
    static let timeMissing = DynamoDBStandInRule(
        "point-in-time.time-missing", sources: [DynamoDBStandInRules.apiPage("RestoreTableToPointInTime")],
        summary: "RestoreTableToPointInTime needs exactly one of RestoreDateTime and UseLatestRestorableTime true; neither or both is refused "
            + "with ValidationException in the stand-in's words.",
        code: "ValidationException", message: "Give either RestoreDateTime or UseLatestRestorableTime, not both.", runSheet: "q19")
}

/// Runs one table's snapshot work at a time, in the order asked: a snapshot taken for a write waits for one already
/// being taken.
package actor DynamoDBStandInSnapshotQueue {
    private var running: [DynamoDBStandInProtection.TableKey: Task<Void, Never>] = [:]

    package init() {}

    /// Runs `work` for `key` after the work already asked for it.
    package func run(_ key: DynamoDBStandInProtection.TableKey, _ work: @escaping @Sendable () async -> Void) async {
        let previous = running[key]
        let task = Task {
            await previous?.value
            await work()
        }
        running[key] = task
        await task.value
        if running[key] == task { running[key] = nil }
    }
}
