import Foundation

/// Keeps a job to a number of capacity units a second: after each request it waits for as long as the units the
/// request used are ahead of the pace. With no pace, it never waits.
public struct DynamoDBCapacityPacer: Sendable {
    /// Units a second; nil for as fast as DynamoDB takes them.
    public var unitsPerSecond: Double?
    private let clock = ContinuousClock()
    private var start: ContinuousClock.Instant?
    private var used: Double = 0
    /// Waits; tests skip them.
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    public init(unitsPerSecond: Double? = nil) {
        self.unitsPerSecond = unitsPerSecond.flatMap { $0 > 0 ? $0 : nil }
    }

    /// The pace for a share of a table's provisioned units (read or write); nil for an on-demand table or no share.
    public static func share(_ share: Double?, of units: Int?) -> Double? {
        guard let share, share > 0, let units, units > 0 else { return nil }
        return max(1, Double(units) * min(share, 1))
    }

    /// Counts units a request used and waits if they're ahead of the pace.
    mutating func spend(_ units: Double) async throws {
        guard let rate = unitsPerSecond, units > 0 else { return }
        let now = clock.now
        if start == nil { start = now }
        used += units
        let elapsed = start.map { $0.duration(to: now) } ?? .zero
        let ahead = Duration.seconds(used / rate) - elapsed
        if ahead > .milliseconds(5) { try await sleep(ahead) }
    }

    /// The units a request used, from its consumed capacity; an estimate from the bytes when DynamoDB didn't say.
    static func units(_ capacity: [DynamoDBConsumedCapacity], estimate: Double) -> Double {
        let reported = capacity.reduce(0.0) { $0 + ($1.total.capacityUnits ?? ($1.total.readCapacityUnits ?? 0) + ($1.total.writeCapacityUnits ?? 0)) }
        return reported > 0 ? reported : estimate
    }
}

/// What an import does with an item whose key is already in the table.
public enum DynamoDBImportMode: String, Hashable, Sendable, Codable, CaseIterable {
    /// The new item replaces it (BatchWriteItem's put).
    case replace
    /// The item in the table stays, and the new one is skipped (a conditional PutItem per item, which is slower).
    case skipExisting

    public var displayName: String {
        switch self {
        case .replace: "Replace Items with the Same Key"
        case .skipExisting: "Skip Items Already There"
        }
    }
}

/// Writes items into a table in BatchWriteItem's batches of 25, which never hold two items of the same key (DynamoDB
/// refuses such a batch), sending again what DynamoDB didn't get to after a growing wait, at the pace given. A batch
/// DynamoDB refuses as a whole (one bad item) is sent again an item at a time, so only the bad items fail. Items over
/// 400 KB fail before they're sent.
struct DynamoDBItemWriter {
    let tableName: String
    /// The table's key attributes, which say when two items are the same.
    let keyNames: [String]
    let dataPlane: any DynamoDBDataPlane
    var mode: DynamoDBImportMode = .replace
    var pacer = DynamoDBCapacityPacer()
    var policy = DynamoDBBatchPolicy()
    /// Ends the job at the first item that fails.
    var stopsAtFirstError = false

    private var pending: [(item: DynamoDBItem, location: String)] = []
    private var pendingKeys: Set<DynamoDBItem> = []

    init(tableName: String, keyNames: [String], dataPlane: any DynamoDBDataPlane) {
        self.tableName = tableName
        self.keyNames = keyNames
        self.dataPlane = dataPlane
    }

    /// Adds an item, sending the batch once it's full or when the item's key is already in it.
    mutating func add(_ item: DynamoDBItem, location: String, report: inout TransferReport) async throws {
        if item.storedSize > DynamoDBItem.maxStoredSize {
            try fail(location: location, message: "The item is \(TransferText.megabytes(item.storedSize)) (\(item.storedSize) bytes), over DynamoDB’s 400 KB.",
                     report: &report)
            return
        }
        let missing = keyNames.filter { item[$0] == nil }
        if !missing.isEmpty {
            try fail(location: location, message: "The item has no " + TransferText.list(missing.map { TransferText.quoted($0) })
                + (missing.count == 1 ? ", which is part of the table’s key." : ", which are part of the table’s key."), report: &report)
            return
        }
        let key = item.only(keyNames)
        if pendingKeys.contains(key) { try await flush(report: &report) }
        pending.append((item, location))
        pendingKeys.insert(key)
        if pending.count == DynamoDBBatchWriteItemRequest.maxWrites { try await flush(report: &report) }
    }

    /// Sends what's waiting.
    mutating func flush(report: inout TransferReport) async throws {
        guard !pending.isEmpty else { return }
        let batch = pending
        pending = []
        pendingKeys = []
        if mode == .skipExisting {
            for entry in batch { try await putIfAbsent(entry.item, location: entry.location, report: &report) }
            return
        }
        do {
            let reply = try await DynamoDBBatches.writeAll([tableName: batch.map { .put(item: $0.item) }], on: dataPlane, returnConsumedCapacity: .total,
                                                           policy: policy)
            report.documents += batch.count
            try await pacer.spend(DynamoDBCapacityPacer.units(reply.consumedCapacity, estimate: Self.writeUnits(batch.map(\.item))))
        } catch let error as DynamoDBError where error.code == "ValidationException" && batch.count > 1 {
            // One bad item fails the whole batch: find it by sending them one at a time.
            for entry in batch { try await put(entry.item, location: entry.location, report: &report) }
        } catch let error as DynamoDBError where error.code == "ValidationException" {
            try fail(location: batch[0].location, message: error.errorDescription ?? error.message, report: &report)
        }
    }

    private mutating func put(_ item: DynamoDBItem, location: String, report: inout TransferReport) async throws {
        do {
            let reply = try await dataPlane.putItem(DynamoDBPutItemRequest(tableName: tableName, item: item,
                                                                            options: DynamoDBWriteOptions(returnConsumedCapacity: .total)))
            report.documents += 1
            try await pacer.spend(DynamoDBCapacityPacer.units(reply.consumedCapacity.map { [$0] } ?? [], estimate: Self.writeUnits([item])))
        } catch let error as DynamoDBError where !error.isRetryable && !error.isCredentialFailure && error.code != "AccessDeniedException"
            && error.code != "ResourceNotFoundException" {
            try fail(location: location, message: error.errorDescription ?? error.message, report: &report)
        }
    }

    private mutating func putIfAbsent(_ item: DynamoDBItem, location: String, report: inout TransferReport) async throws {
        var names: [String: String] = [:]
        for (index, name) in keyNames.enumerated() { names["#k\(index)"] = name }
        let condition = names.keys.sorted().map { "attribute_not_exists(\($0))" }.joined(separator: " AND ")
        do {
            let reply = try await dataPlane.putItem(DynamoDBPutItemRequest(
                tableName: tableName, item: item,
                options: DynamoDBWriteOptions(conditionExpression: condition, expressionAttributes: DynamoDBExpressionAttributes(names: names),
                                              returnConsumedCapacity: .total)))
            report.documents += 1
            try await pacer.spend(DynamoDBCapacityPacer.units(reply.consumedCapacity.map { [$0] } ?? [], estimate: Self.writeUnits([item])))
        } catch let error as DynamoDBError where error.isConditionFailure {
            report.skipped += 1
        } catch let error as DynamoDBError where !error.isRetryable && !error.isCredentialFailure && error.code != "AccessDeniedException"
            && error.code != "ResourceNotFoundException" {
            try fail(location: location, message: error.errorDescription ?? error.message, report: &report)
        }
    }

    private func fail(location: String, message: String, report: inout TransferReport) throws {
        report.failed += 1
        report.record(TransferIssue(location: location, message: message))
        if stopsAtFirstError { throw TransferError("\(location.prefix(1).uppercased() + location.dropFirst()): \(message)") }
    }

    /// Write units for items, a unit per KB each (rounded up), for a pace when DynamoDB doesn't say.
    static func writeUnits(_ items: [DynamoDBItem]) -> Double {
        items.reduce(0.0) { $0 + max(1, (Double($1.storedSize) / 1024).rounded(.up)) }
    }
}
