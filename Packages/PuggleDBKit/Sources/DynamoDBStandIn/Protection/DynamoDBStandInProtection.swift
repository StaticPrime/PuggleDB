import Foundation
import os

/// Rule area A2, protection: on-demand backups, point-in-time recovery, restores to a new table, and exports to and
/// imports from Amazon S3, none of which DynamoDB local has (it answers each with UnknownOperationException).
///
/// The stand-in keeps what AWS keeps on its side in memory: a backup is the table's description and every item, read
/// from DynamoDB local when it's made; point-in-time recovery keeps a snapshot of the table each time it changes; a
/// restore or an import makes a new table in DynamoDB local and writes the items into it. Each step that takes AWS a
/// while (a backup being made, a restore, an export, an import) stays in its in-between status for the configuration's
/// timing (`backupSeconds`, `restoreSeconds`…), then moves on by itself, so a client has to wait for it as it would on
/// AWS; the control endpoint's settle (and SIGUSR1) moves every one on at once.
///
/// Hooks it fills, one line each in the front's files: `DynamoDBStandInRouter.owned` (`operations`),
/// `DynamoDBStandInOverlay.decorators` (`decorate`), `DynamoDBStandInFront.settlers` (`settle`),
/// `DynamoDBStandInFront.requestFilters` and `.observers` (`DynamoDBStandInPointInTime.beforeWrite` and `.afterWrite`),
/// and the rule table (`DynamoDBStandInRules.protectionRules`).
package enum DynamoDBStandInProtection {
    /// Every operation the area answers, by X-Amz-Target.
    package static let operations: [String: DynamoDBStandInOperation] = {
        var operations: [String: DynamoDBStandInOperation] = [:]
        for table in [DynamoDBStandInBackups.operations, DynamoDBStandInRestore.operations, DynamoDBStandInPointInTime.operations,
                      DynamoDBStandInExports.operations, DynamoDBStandInImports.operations] {
            operations.merge(table) { first, _ in first }
        }
        return operations
    }()

    /// The decorator: a restored table is CREATING while its restore runs, and shows its `RestoreSummary`; an imported
    /// table is CREATING while its import runs.
    package static let decorate: DynamoDBStandInDecorator = { front, account, region, table, description in
        let key = TableKey(account: account, region: region, table: table)
        DynamoDBStandInRestore.decorate(&description, key: key, front: front)
        DynamoDBStandInImports.decorate(&description, key: key, front: front)
    }

    /// The settler: every backup, restore, export and import that's still in between is done now, and every changed
    /// table with point-in-time recovery has its snapshot.
    package static let settle: DynamoDBStandInSettler = { front, scope in
        front.protection.settle(events: front.events, scope: scope)
        DynamoDBStandInExports.completeAll(front, scope: scope)
        await DynamoDBStandInPointInTime.flushAll(front, scope: scope)
    }

    /// One table of one account in one region.
    package struct TableKey: Sendable, Hashable {
        package var account: String
        package var region: String
        package var table: String

        package init(account: String, region: String, table: String) {
            self.account = account
            self.region = region
            self.table = table
        }

        /// The table's ARN: "arn:aws:dynamodb:us-east-1:123456789012:table/Music".
        package var arn: String { DynamoDBStandInRewrite.arnPrefix(region: region, account: account) + "table/" + table }
    }

    // MARK: Identifiers and times

    /// The ID part of a backup's, export's or import's ARN: the time in milliseconds, 14 digits, then 8 hex digits,
    /// as in the pages' examples ("01489173575360-b308cd7d", "01693685827463-2d8752fd").
    package static func resourceID(at date: Date) -> String {
        let milliseconds = Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
        var generator = SystemRandomNumberGenerator()
        let hex = String(format: "%08x", UInt32(truncatingIfNeeded: generator.next()))
        return String(format: "%014lld", milliseconds) + "-" + hex
    }

    /// A time as DynamoDB's JSON 1.0 writes it: seconds since 1970, to the millisecond.
    package static func epoch(_ date: Date) -> DynamoDBStandInJSON {
        .number(String(format: "%.3f", date.timeIntervalSince1970))
    }

    /// A time a request gives as seconds since 1970 (a number, or its text); nil for anything else.
    package static func date(_ value: DynamoDBStandInJSON?) -> Date? {
        switch value {
        case .number(let text), .string(let text): Double(text).map { Date(timeIntervalSince1970: $0) }
        default: nil
        }
    }

    // MARK: Requests

    /// A member the request must have, as text.
    package static func required(_ member: String, in body: DynamoDBStandInJSON, as name: String) throws(DynamoDBStandInError) -> String {
        guard let text = body[member]?.string else {
            throw DynamoDBStandInRules.protectionValidation.error(["value": "null", "member": name, "constraint": "Member must not be null"])
        }
        return text
    }

    /// Checks a table or backup name against DynamoDB's rule: 3 to 255 of letters, digits, `_`, `.` and `-`.
    package static func checkName(_ name: String, member: String) throws(DynamoDBStandInError) {
        if name.count < 3 {
            throw DynamoDBStandInRules.protectionValidation.error(["value": name, "member": member,
                                                                   "constraint": "Member must have length greater than or equal to 3"])
        }
        if name.count > 255 {
            throw DynamoDBStandInRules.protectionValidation.error(["value": name, "member": member,
                                                                   "constraint": "Member must have length less than or equal to 255"])
        }
        let allowed = name.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "_.-".unicodeScalars.contains(scalar))
        }
        if !allowed {
            throw DynamoDBStandInRules.protectionValidation.error(["value": name, "member": member,
                                                                   "constraint": "Member must satisfy regular expression pattern: [a-zA-Z0-9_.-]+"])
        }
    }

    /// The table a request names by its name or ARN, in the caller's account. An ARN of another account is refused as
    /// the front refuses it; one of another region names that region's table only when `otherRegions` allows it (a
    /// cross-region restore), and is otherwise not found.
    package static func table(_ text: String, call: DynamoDBStandInCall, otherRegions: Bool = false,
                              notFound: DynamoDBStandInRule = DynamoDBStandInRules.protectionTableNotFound) throws(DynamoDBStandInError) -> TableKey {
        guard let arn = DynamoDBStandInRewrite.ARN(text) else {
            return TableKey(account: call.account, region: call.region, table: text)
        }
        guard arn.account == call.account else {
            throw DynamoDBStandInRules.otherAccountResource.error(["caller": call.caller.arn, "operation": call.operation, "resource": text])
        }
        guard let name = arn.table, arn.resource == "table/" + name else { throw notFound.error(["table": text]) }
        guard arn.region == call.region || otherRegions else { throw notFound.error(["table": text]) }
        return TableKey(account: arn.account, region: arn.region, table: name)
    }

    /// The table's description as a caller would see it (the `Table` member of DescribeTable from DynamoDB local, run
    /// through the overlay's decorators), or `notFound` when it isn't there.
    package static func describe(_ key: TableKey, front: DynamoDBStandInFront,
                                 notFound: DynamoDBStandInRule = DynamoDBStandInRules.protectionTableNotFound) async throws(DynamoDBStandInError) -> DynamoDBStandInJSON {
        do throws(DynamoDBStandInError) {
            let reply = try await front.local("DescribeTable", ["TableName": .string(key.table)], account: key.account, region: key.region)
            let decorated = await DynamoDBStandInOverlay.decorate(reply.data, operation: "DescribeTable", account: key.account, region: key.region, front: front)
            guard let table = DynamoDBStandInJSON(data: decorated)?["Table"] else { throw notFound.error(["table": key.table]) }
            return table
        } catch where error.code == "ResourceNotFoundException" {
            throw notFound.error(["table": key.table])
        }
    }

    /// Whether DynamoDB local has the table.
    package static func exists(_ key: TableKey, front: DynamoDBStandInFront) async throws(DynamoDBStandInError) -> Bool {
        do throws(DynamoDBStandInError) {
            _ = try await front.local("DescribeTable", ["TableName": .string(key.table)], account: key.account, region: key.region)
            return true
        } catch where error.code == "ResourceNotFoundException" {
            return false
        }
    }

    // MARK: Table statuses

    /// Puts `key`'s table in `status` (CREATING, UPDATING) in the front's table registry until `until`, as the front
    /// does for the tables CreateTable and UpdateTable change, so a restored, imported or replica table is CREATING like
    /// any other, and its global secondary indexes with it. A table made anew (CREATING) gets an entry of its own, with
    /// the ID and creation time of `description` (DynamoDB local's) when it has them.
    package static func mark(_ key: TableKey, status: String, until: Date, description: DynamoDBStandInJSON? = nil, front: DynamoDBStandInFront) {
        let registry = front.registry
        let now = registry.now
        let isCreating = status == DynamoDBStandInRegistry.creating
        guard until > now || isCreating else { return }
        let change = until > now ? DynamoDBStandInRegistry.Change(status: status, started: now, until: until) : nil
        let entryKey = DynamoDBStandInRegistry.Key(account: key.account, region: key.region, table: key.table)
        registry.withEntries { entries in
            var fresh = DynamoDBStandInRegistry.Entry(tableID: description?["TableId"]?.string ?? UUID().uuidString.lowercased())
            fresh.creationDateTime = description?["CreationDateTime"]
            var entry = isCreating ? fresh : entries[entryKey].flatMap { $0.deleted == nil ? $0 : nil } ?? fresh
            entry.change = change
            if isCreating, let change {
                for index in description?["GlobalSecondaryIndexes"]?.array ?? [] {
                    if let name = index["IndexName"]?.string { entry.indexes[name] = change }
                }
            }
            entries[entryKey] = entry
        }
    }
}

/// What rule area A2 keeps for the run: backups, restores, point-in-time recovery, exports and imports, behind one
/// lock, with the announcements of statuses still to come.
package final class DynamoDBStandInProtectionState: DynamoDBStandInAreaState {
    /// Everything the area keeps, changed only under the lock.
    package struct Storage: Sendable {
        /// Backups by ARN.
        package var backups: [String: DynamoDBStandInBackups.Backup] = [:]
        /// Restores by target table: a restored table shows its `RestoreSummary` for as long as it lives.
        package var restores: [DynamoDBStandInProtection.TableKey: DynamoDBStandInRestore.Restore] = [:]
        /// The table IDs the area gave tables whose description had none, so each keeps one ID.
        package var tableIDs: [DynamoDBStandInProtection.TableKey: String] = [:]
        /// Events still to come, by what they're about ("backup arn:…"): each is recorded once, when its time comes or
        /// at a settle.
        package var announcements: [String: DynamoDBStandInEvent] = [:]
        /// Point-in-time recovery by table, while it's on.
        package var pointInTime: [DynamoDBStandInProtection.TableKey: DynamoDBStandInPointInTime.Recovery] = [:]
        /// The snapshots of tables with point-in-time recovery taken as a DeleteTable went to DynamoDB local, for the
        /// SYSTEM backup once it's done.
        package var deletions: [DynamoDBStandInProtection.TableKey: DynamoDBStandInTableSnapshot] = [:]
        /// Exports by ARN.
        package var exports: [String: DynamoDBStandInExports.Export] = [:]
        /// Imports by ARN.
        package var imports: [String: DynamoDBStandInImports.Import] = [:]
    }

    private let storage = OSAllocatedUnfairLock(initialState: Storage())
    /// Takes point-in-time snapshots one table at a time.
    package let snapshotQueue = DynamoDBStandInSnapshotQueue()
    private let clock = OSAllocatedUnfairLock<@Sendable () -> Date>(initialState: { Date() })

    package required init() {}

    /// Reads or changes what the area keeps.
    package func withStorage<Result: Sendable>(_ body: @Sendable (inout Storage) throws -> Result) rethrows -> Result {
        try storage.withLock(body)
    }

    /// The area's clock: the time now, unless a test set another clock.
    package var now: Date { clock.withLock { $0 }() }

    /// Sets the clock tests use instead of the time now.
    package func setClock(_ now: @escaping @Sendable () -> Date) {
        clock.withLock { $0 = now }
    }

    /// Records `event` about `subject` once, `seconds` from now (or at a settle, if that's sooner).
    package func announce(_ event: DynamoDBStandInEvent, about subject: String, in seconds: Double, events: DynamoDBStandInEvents) {
        storage.withLock { $0.announcements[subject] = event }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, seconds)))
            self?.release(subject, events: events)
        }
    }

    /// Records the event waiting about `subject`, if it's still waiting.
    private func release(_ subject: String, events: DynamoDBStandInEvents) {
        if let event = storage.withLock({ $0.announcements.removeValue(forKey: subject) }) { events.record(event) }
    }

    /// Ends every in-between status now: backups being made are AVAILABLE, restored and imported tables ACTIVE, exports
    /// done, and the events that say so are recorded in `events`.
    package func settle(events: DynamoDBStandInEvents, scope: DynamoDBStandInScope = .everything) {
        let date = now
        let waiting = storage.withLock { storage in
            for arn in storage.backups.keys where storage.backups[arn]?.readyAt ?? date > date && scope.contains(arn: arn) {
                storage.backups[arn]?.readyAt = date
            }
            for key in storage.restores.keys where storage.restores[key]?.readyAt ?? date > date
                && scope.contains(account: key.account, table: key.table) {
                storage.restores[key]?.readyAt = date
            }
            for arn in storage.exports.keys where storage.exports[arn]?.readyAt ?? date > date && scope.contains(arn: arn) {
                storage.exports[arn]?.readyAt = date
            }
            for arn in storage.imports.keys where storage.imports[arn]?.readyAt ?? date > date && scope.contains(arn: arn) {
                storage.imports[arn]?.readyAt = date
            }
            // Each announcement is about "<what> <ARN>".
            let subjects = storage.announcements.keys.filter { scope.contains(arn: String($0.split(separator: " ").last ?? "")) }
            return subjects.compactMap { storage.announcements.removeValue(forKey: $0) }
        }
        for event in waiting {
            events.record(event)
        }
    }

    /// The ID of a table whose description `table` is: its own `TableId` when it has one, else one the area gives it
    /// and keeps.
    package func tableID(of key: DynamoDBStandInProtection.TableKey, description table: DynamoDBStandInJSON) -> String {
        if let id = table["TableId"]?.string { return id }
        return storage.withLock { storage in
            if let id = storage.tableIDs[key] { return id }
            let id = UUID().uuidString.lowercased()
            storage.tableIDs[key] = id
            return id
        }
    }
}

extension DynamoDBStandInFront {
    /// Rule area A2's state.
    package var protection: DynamoDBStandInProtectionState {
        state(DynamoDBStandInProtectionState.self)
    }
}

extension DynamoDBStandInEvent {
    /// A backup, restore, export or import changed status: what it is ("backup", "restore"), its ARN or table, and the
    /// new status.
    package static func protection(_ kind: String, resource: String, status: String) -> Self {
        DynamoDBStandInEvent("protection", ["kind": .text(kind), "resource": .text(resource), "status": .text(status)])
    }
}

extension DynamoDBStandInRules {
    /// Rule area A2's rules, file by file.
    package static let protectionRules: [DynamoDBStandInRule] = [protectionValidation, protectionTableNotFound]
        + DynamoDBStandInBackups.rules + DynamoDBStandInRestore.rules + DynamoDBStandInPointInTime.rules + DynamoDBStandInExports.rules
        + DynamoDBStandInImports.rules

    /// The API reference's page of an operation: "https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_CreateBackup.html".
    package static func apiPage(_ operation: String) -> String {
        "https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_\(operation).html"
    }

    /// The developer guide's page `name`: "https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/CreateBackup.html".
    package static func guidePage(_ name: String) -> String {
        "https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/\(name).html"
    }

    /// A member that breaks its constraint, in the words AWS's request validation uses for every DynamoDB member.
    package static let protectionValidation = DynamoDBStandInRule(
        "protection.validation", sources: [errorsPage, apiPage("CreateBackup")],
        summary: "A member that's missing, too short, too long or outside its pattern (a backup or table name of 3 to 255 letters, digits, "
            + "_, . and -) is refused before anything is made, in the words AWS's request validation uses.",
        code: "ValidationException", namespace: validateNamespace,
        message: "1 validation error detected: Value '{value}' at '{member}' failed to satisfy constraint: {constraint}", runSheet: "q1")

    /// A table a backup or point-in-time operation names that doesn't exist.
    package static let protectionTableNotFound = DynamoDBStandInRule(
        "protection.table-not-found", sources: [apiPage("CreateBackup"), apiPage("DescribeContinuousBackups")],
        summary: "A backup or point-in-time recovery operation on a table that doesn't exist (or is named by an ARN of another region) is "
            + "refused with TableNotFoundException, which the pages list; the words are the stand-in's.",
        code: "TableNotFoundException", message: "Table not found: {table}", runSheet: "q18")
}
