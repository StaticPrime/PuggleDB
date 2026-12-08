import Foundation

/// The table and index statuses AWS takes a while over, played over DynamoDB local's instant ones, and the counts AWS
/// refreshes only now and then (research §6.6).
///
/// The front records each CreateTable, UpdateTable and DeleteTable DynamoDB local carried out (`record`); then, for the
/// configuration's timings:
/// - a new table is CREATING, with its global secondary indexes, and reads and writes on it are refused as on a table
///   that isn't there; UpdateTable and DeleteTable are refused while it's CREATING or UPDATING;
/// - a changed table is UPDATING; a global secondary index added to it is CREATING, backfilling for the last two
///   thirds of that time, and can't be read; one being deleted is still described, DELETING; one index change runs at a
///   time;
/// - a deleted table is described DELETING (DeleteTable again answers the same, without an error), and can't be made
///   again until it's gone;
/// - ItemCount, TableSizeBytes and each index's counts stay as they were last refreshed, every
///   `itemCountRefreshSeconds` (0 refreshes them on every description, as DynamoDB local does).
///
/// Hooks it fills, one line each in the front's files: `DynamoDBStandInFront.requestFilters` (`filter`),
/// `DynamoDBStandInOverlay.decorators` (`decorate`, first, so later decorators see the status), `.settlers`
/// (`settle`); the front's own control commands `GET state` and `POST refresh-counts` read and refresh the registry.
package enum DynamoDBStandInTableStatus {
    // MARK: Hooks

    /// Refuses what a table's or index's status forbids, and answers DescribeTable and DeleteTable of a table being
    /// deleted from the registry (DynamoDB local dropped it at once).
    package static let filter: DynamoDBStandInRequestFilter = { call in
        guard call.prefix == DynamoDBStandInRouter.dynamoDBPrefix else { return nil }
        return try await check(call)
    }

    /// The decorator: the table's ID, its and its indexes' statuses, and the counts as last refreshed.
    package static let decorate: DynamoDBStandInDecorator = { front, account, region, table, description in
        decorate(&description, key: DynamoDBStandInRegistry.Key(account: account, region: region, table: table), front: front)
    }

    /// The settler: every table and index change ends now.
    package static let settle: DynamoDBStandInSettler = { front, scope in
        front.registry.settle(scope)
    }

    // MARK: Requests

    /// The operations that read or write items, refused on a table that isn't ACTIVE yet.
    static let dataPlane: Set<String> = ["GetItem", "PutItem", "UpdateItem", "DeleteItem", "Query", "Scan", "BatchGetItem", "BatchWriteItem",
                                         "TransactGetItems", "TransactWriteItems"]

    /// The tables a request names, by name, wherever DynamoDB takes them: `TableName` (a name or an ARN), the keys of
    /// `RequestItems`, and each action's `TableName` in `TransactItems`.
    static func tables(in body: DynamoDBStandInJSON) -> [String] {
        var names: [String] = []
        if let name = body["TableName"]?.string { names.append(name) }
        names += (body["RequestItems"]?.object ?? [:]).keys.sorted()
        for action in body["TransactItems"]?.array ?? [] {
            for (_, value) in action.object ?? [:] {
                if let name = value["TableName"]?.string { names.append(name) }
            }
        }
        return names.map { DynamoDBStandInRewrite.ARN($0)?.table ?? $0 }
    }

    /// The filter's work: a reply from the registry, a refusal, or nil to pass the request on.
    static func check(_ call: DynamoDBStandInCall) async throws(DynamoDBStandInError) -> DynamoDBStandInReply? {
        let registry = call.front.registry
        let now = registry.now
        let names = tables(in: call.body)
        func key(_ name: String) -> DynamoDBStandInRegistry.Key {
            DynamoDBStandInRegistry.Key(account: call.account, region: call.region, table: name)
        }
        if dataPlane.contains(call.operation) {
            for name in names where registry.status(of: key(name), at: now) == DynamoDBStandInRegistry.creating {
                throw DynamoDBStandInRules.tableNotActive.error(["table": name])
            }
            if ["Query", "Scan"].contains(call.operation), let table = names.first, let index = call.body["IndexName"]?.string,
               let change = registry.entry(key(table))?.indexes[index], change.isOn(at: now), change.status == DynamoDBStandInRegistry.creating {
                throw DynamoDBStandInRules.indexNotActive.error(["index": index])
            }
            return nil
        }
        guard let table = names.first else { return nil }
        let status = registry.status(of: key(table), at: now)
        switch call.operation {
        case "CreateTable" where status == DynamoDBStandInRegistry.deleting:
            throw DynamoDBStandInRules.tableInUse.error(["table": table, "doing": "deleted"])
        case "DescribeTable" where status == DynamoDBStandInRegistry.deleting, "DeleteTable" where status == DynamoDBStandInRegistry.deleting:
            guard let deleted = registry.entry(key(table))?.deleted else { return nil }
            let member = call.operation == "DescribeTable" ? "Table" : "TableDescription"
            let reply = DynamoDBStandInJSON.object([member: deleted]).data
            return DynamoDBStandInReply(body: await DynamoDBStandInOverlay.decorate(reply, operation: call.operation, account: call.account,
                                                                                    region: call.region, front: call.front))
        case "UpdateTable", "DeleteTable":
            if let status, status != DynamoDBStandInRegistry.deleting {
                throw DynamoDBStandInRules.tableInUse.error(["table": table, "doing": status == DynamoDBStandInRegistry.creating ? "created" : "updated"])
            }
            let changesIndexes = (call.body["GlobalSecondaryIndexUpdates"]?.array ?? []).contains { $0["Create"] != nil || $0["Delete"] != nil }
            if call.operation == "UpdateTable", changesIndexes,
               registry.entry(key(table))?.indexes.values.contains(where: { $0.isOn(at: now) }) == true {
                throw DynamoDBStandInRules.oneIndexChange.error()
            }
            return nil
        default:
            return nil
        }
    }

    // MARK: Recording

    /// Records the change DynamoDB local just carried out for `call` (CreateTable, UpdateTable or DeleteTable), whose
    /// reply (with the caller's ARNs) is `reply`, so the decorators that run next show its status. Returns the reply,
    /// DeleteTable's with the table DELETING, as AWS answers it (DynamoDB local says ACTIVE).
    package static func record(_ call: DynamoDBStandInCall, reply: Data) -> Data {
        guard call.prefix == DynamoDBStandInRouter.dynamoDBPrefix, ["CreateTable", "UpdateTable", "DeleteTable"].contains(call.operation),
              let table = tables(in: call.body).first else { return reply }
        let front = call.front
        let registry = front.registry
        let now = registry.now
        let configuration = front.configuration
        let key = DynamoDBStandInRegistry.Key(account: call.account, region: call.region, table: table)
        func change(_ status: String, seconds: Double, backfills: Bool = false) -> DynamoDBStandInRegistry.Change? {
            seconds > 0 ? DynamoDBStandInRegistry.Change(status: status, started: now, until: now.addingTimeInterval(seconds), backfills: backfills) : nil
        }
        var json = DynamoDBStandInJSON(data: reply)
        let description = json?["TableDescription"]
        func fresh() -> DynamoDBStandInRegistry.Entry {
            var entry = DynamoDBStandInRegistry.Entry(tableID: description?["TableId"]?.string ?? UUID().uuidString.lowercased())
            entry.creationDateTime = description?["CreationDateTime"]
            return entry
        }
        registry.withEntries { entries in
            switch call.operation {
            case "CreateTable":
                var entry = fresh()
                entry.change = change(DynamoDBStandInRegistry.creating, seconds: configuration.createSeconds)
                if let creating = entry.change {
                    for index in call.body["GlobalSecondaryIndexes"]?.array ?? [] {
                        if let name = index["IndexName"]?.string { entry.indexes[name] = creating }
                    }
                }
                entries[key] = entry
            case "UpdateTable":
                var entry = entries[key].flatMap { $0.deleted == nil ? $0 : nil } ?? fresh()
                entry.change = change(DynamoDBStandInRegistry.updating, seconds: configuration.updateSeconds)
                for update in call.body["GlobalSecondaryIndexUpdates"]?.array ?? [] {
                    if let name = update["Create"]?["IndexName"]?.string {
                        entry.indexes[name] = change(DynamoDBStandInRegistry.creating, seconds: configuration.indexSeconds, backfills: true)
                    }
                    if let name = update["Delete"]?["IndexName"]?.string {
                        entry.indexes[name] = change(DynamoDBStandInRegistry.deleting, seconds: configuration.indexSeconds)
                    }
                }
                entries[key] = entry
            default:
                var entry = entries[key] ?? fresh()
                entry.indexes = [:]
                entry.change = change(DynamoDBStandInRegistry.deleting, seconds: configuration.deleteSeconds)
                if var deleted = description?.object {
                    deleted["TableStatus"] = .string(DynamoDBStandInRegistry.deleting)
                    if deleted["TableId"] == nil { deleted["TableId"] = .string(entry.tableID) }
                    entry.deleted = .object(deleted)
                } else {
                    entry.deleted = .object(["TableName": .string(table), "TableStatus": .string(DynamoDBStandInRegistry.deleting)])
                }
                entries[key] = entry
            }
        }
        guard call.operation == "DeleteTable", json?["TableDescription"]?.object != nil else { return reply }
        json?["TableDescription"]?["TableStatus"] = .string(DynamoDBStandInRegistry.deleting)
        return json?.data ?? reply
    }

    // MARK: Descriptions

    /// `description` of `key`'s table with its ID, its and its indexes' statuses and its counts as the registry has
    /// them; the registry learns the table's indexes and counts from it.
    static func decorate(_ description: inout DynamoDBStandInJSON, key: DynamoDBStandInRegistry.Key, front: DynamoDBStandInFront) {
        guard var table = description.object else { return }
        let registry = front.registry
        let now = registry.now
        let refresh = front.configuration.itemCountRefreshSeconds
        registry.withEntries { entries in
            var entry = entries[key] ?? DynamoDBStandInRegistry.Entry(tableID: table["TableId"]?.string ?? UUID().uuidString.lowercased())
            // A description made at another time is of a table made again since (a restore under the same name).
            if let made = entry.creationDateTime, let seen = table["CreationDateTime"], made != seen {
                entry = DynamoDBStandInRegistry.Entry(tableID: table["TableId"]?.string ?? UUID().uuidString.lowercased())
            }
            if entry.creationDateTime == nil { entry.creationDateTime = table["CreationDateTime"] }
            if table["TableId"] == nil { table["TableId"] = .string(entry.tableID) }
            if let change = entry.change, change.isOn(at: now) { table["TableStatus"] = .string(change.status) }
            decorateIndexes(&table, entry: &entry, now: now)
            if refresh > 0 { count(&table, entry: &entry, now: now, refresh: refresh) }
            entries[key] = entry
        }
        description = .object(table)
    }

    /// The table's global secondary indexes with their statuses, and those being deleted added back, DELETING.
    private static func decorateIndexes(_ table: inout [String: DynamoDBStandInJSON], entry: inout DynamoDBStandInRegistry.Entry, now: Date) {
        var indexes = table["GlobalSecondaryIndexes"]?.array ?? []
        var described: Set<String> = []
        for position in indexes.indices {
            guard let name = indexes[position]["IndexName"]?.string else { continue }
            described.insert(name)
            entry.indexDescriptions[name] = indexes[position]
            guard let change = entry.indexes[name], change.isOn(at: now) else { continue }
            indexes[position]["IndexStatus"] = .string(change.status)
            if change.backfills { indexes[position]["Backfilling"] = .bool(change.isBackfilling(at: now)) }
        }
        let deleting = entry.indexes.filter { $0.value.status == DynamoDBStandInRegistry.deleting && $0.value.isOn(at: now) }
        for name in deleting.keys.sorted() where !described.contains(name) {
            var gone = entry.indexDescriptions[name] ?? .object(["IndexName": .string(name)])
            gone["IndexStatus"] = .string(DynamoDBStandInRegistry.deleting)
            indexes.append(gone)
        }
        entry.indexDescriptions = entry.indexDescriptions.filter { described.contains($0.key) || deleting[$0.key] != nil }
        entry.indexes = entry.indexes.filter { $0.value.isOn(at: now) }
        if !indexes.isEmpty { table["GlobalSecondaryIndexes"] = .array(indexes) }
    }

    /// The table's and its indexes' counts: taken afresh when `refresh` seconds have passed since they last were, and
    /// otherwise the ones taken then.
    private static func count(_ table: inout [String: DynamoDBStandInJSON], entry: inout DynamoDBStandInRegistry.Entry, now: Date, refresh: Double) {
        let zero = DynamoDBStandInRegistry.Counts(items: .number("0"), bytes: .number("0"))
        let lists = ["GlobalSecondaryIndexes", "LocalSecondaryIndexes"]
        if entry.countedAt.map({ now.timeIntervalSince($0) >= refresh }) ?? true {
            entry.counts = DynamoDBStandInRegistry.Counts(items: table["ItemCount"] ?? zero.items, bytes: table["TableSizeBytes"] ?? zero.bytes)
            entry.indexCounts = [:]
            for list in lists {
                for index in table[list]?.array ?? [] {
                    guard let name = index["IndexName"]?.string else { continue }
                    entry.indexCounts[name] = DynamoDBStandInRegistry.Counts(items: index["ItemCount"] ?? zero.items, bytes: index["IndexSizeBytes"] ?? zero.bytes)
                }
            }
            entry.countedAt = now
            return
        }
        let counts = entry.counts ?? zero
        table["ItemCount"] = counts.items
        table["TableSizeBytes"] = counts.bytes
        for list in lists {
            guard var indexes = table[list]?.array else { continue }
            for position in indexes.indices {
                guard let name = indexes[position]["IndexName"]?.string else { continue }
                let counted = entry.indexCounts[name] ?? zero
                indexes[position]["ItemCount"] = counted.items
                indexes[position]["IndexSizeBytes"] = counted.bytes
            }
            table[list] = .array(indexes)
        }
    }
}

extension DynamoDBStandInFront {
    /// What the stand-in keeps about each table besides what DynamoDB local keeps.
    package var registry: DynamoDBStandInRegistry { state(DynamoDBStandInRegistry.self) }
}

// MARK: Rules

extension DynamoDBStandInRules {
    /// CreateTable's page: asynchronous, CREATING then ACTIVE, "You can perform read and write operations only on an
    /// ACTIVE table".
    package static let createTablePage = "https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_CreateTable.html"
    /// UpdateTable's page: UPDATING, one global secondary index created or deleted per call.
    package static let updateTablePage = "https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_UpdateTable.html"
    /// DeleteTable's page: DELETING; ResourceInUseException while CREATING or UPDATING; no error when already DELETING.
    package static let deleteTablePage = "https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_DeleteTable.html"
    /// DescribeTable's page: ItemCount and TableSizeBytes are updated about every six hours.
    package static let describeTablePage = "https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_DescribeTable.html"
    /// PutItem's page: ResourceNotFoundException for a table whose "status might not be ACTIVE".
    package static let putItemPage = "https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_PutItem.html"
    /// Adding a global secondary index to a table: CREATING, backfilling, then ACTIVE.
    package static let onlineIndexPage = "https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/GSI.OnlineOps.html"

    /// The table and index status rules.
    package static let statusRules: [DynamoDBStandInRule] = [tableNotActive, tableInUse, indexNotActive, oneIndexChange, deleteWhileDeleting,
                                                             itemCountLag]

    /// Reads and writes on a table that's still CREATING are refused as on a table that isn't there.
    package static let tableNotActive = DynamoDBStandInRule(
        "status.table-not-active", sources: [createTablePage, putItemPage],
        summary: "Reads and writes on a table that's still CREATING are refused with ResourceNotFoundException, as each item operation's page says "
            + "for a table that isn't ACTIVE; the words are AWS's for a table that isn't there.",
        code: "ResourceNotFoundException", message: "Requested resource not found", runSheet: "q8")

    /// UpdateTable and DeleteTable on a table that's CREATING or UPDATING, and CreateTable of a table still DELETING.
    package static let tableInUse = DynamoDBStandInRule(
        "status.table-in-use", sources: [deleteTablePage, updateTablePage],
        summary: "UpdateTable and DeleteTable on a table that's CREATING or UPDATING, and CreateTable of a name still DELETING, are refused with "
            + "ResourceInUseException.",
        code: "ResourceInUseException", message: "Attempt to change a resource which is still in use: Table is being {doing}: {table}", runSheet: "q8")

    /// Query and Scan on a global secondary index that's still being made.
    package static let indexNotActive = DynamoDBStandInRule(
        "status.index-not-active", sources: [onlineIndexPage],
        summary: "Query and Scan on a global secondary index that's still CREATING are refused until it's ACTIVE, and while DynamoDB local "
            + "itself is still building it (it answers 500 InternalFailure then, 3.3.2 observed).",
        code: "ValidationException", namespace: validateNamespace, message: "Cannot read from backfilling global secondary index: {index}",
        runSheet: "q8")

    /// One global secondary index change at a time per table.
    package static let oneIndexChange = DynamoDBStandInRule(
        "status.one-index-change", sources: [updateTablePage],
        summary: "UpdateTable that creates or deletes a global secondary index while another is being created or deleted is refused, in DynamoDB "
            + "local's words for two in one call.",
        code: "LimitExceededException", message: "Subscriber limit exceeded: Only 1 online index can be created or deleted simultaneously per table",
        runSheet: "q8")

    /// DeleteTable of a table already DELETING.
    package static let deleteWhileDeleting = DynamoDBStandInRule(
        "status.delete-while-deleting", sources: [deleteTablePage],
        summary: "DeleteTable of a table that's already DELETING answers its description again, without an error, and DescribeTable describes it "
            + "DELETING until it's gone.", isDocumentedText: true)

    /// ItemCount and the sizes, refreshed about every six hours.
    package static let itemCountLag = DynamoDBStandInRule(
        "status.item-count-lag", sources: [describeTablePage],
        summary: "ItemCount, TableSizeBytes and each index's ItemCount and IndexSizeBytes stay as they were last counted for "
            + "itemCountRefreshSeconds (AWS: about six hours); the control endpoint's refresh-counts counts them now.", runSheet: "q24")
}
