import Foundation

/// Copies tables' items to tables of another connection, another region of the same connection, or other tables of
/// the same one. A target table that isn't there is made first like the source (`DynamoDBTableDefinition(like:named:)`:
/// its keys, attribute types, global and local secondary indexes, billing or on-demand capacity when asked, stream and
/// class), and the copy waits until it and its indexes are ACTIVE (`DynamoDBTableWaiter`). A target that's there must have the same keys. Items are read with Scan and written with
/// BatchWriteItem, what DynamoDB doesn't get to sent again after a growing wait; on provisioned tables the copy keeps
/// to a share of the source's read capacity and the target's write capacity, so the tables' own traffic isn't
/// throttled.
public struct DynamoDBCopyJob: Sendable {
    /// One table to copy, and the name it gets.
    public struct Table: Hashable, Sendable, Codable {
        public var source: String
        public var target: String

        public init(source: String, target: String? = nil) {
            self.source = source
            self.target = target ?? source
        }
    }

    public var tables: [Table]
    /// The region of the target connection to copy into; nil for its own.
    public var targetRegion: String?
    /// Makes target tables that aren't there; else such a table is a problem.
    public var createsMissingTables: Bool
    /// The billing of tables the copy makes: nil for the source's, "PAY_PER_REQUEST" for on demand.
    public var newTableBillingMode: String?
    /// Copies into a target table that already has items (replacing those of the same keys); else such a table is
    /// left alone.
    public var copiesIntoTablesWithItems: Bool
    /// The share of a provisioned table's read (source) and write (target) capacity the copy uses: 0.5 for half.
    public var capacityShare: Double

    public init(tables: [Table], targetRegion: String? = nil, createsMissingTables: Bool = true, newTableBillingMode: String? = nil,
                copiesIntoTablesWithItems: Bool = true, capacityShare: Double = 0.5) {
        self.tables = tables
        self.targetRegion = targetRegion
        self.createsMissingTables = createsMissingTables
        self.newTableBillingMode = newTableBillingMode
        self.copiesIntoTablesWithItems = copiesIntoTablesWithItems
        self.capacityShare = capacityShare
    }

    /// Runs the copy, a table at a time; a table that can't be copied is a problem in its part, and the rest go on.
    /// Throws `CancellationError`, and `DynamoDBError` or `TransferError` only when nothing can be copied at all.
    public func run(from source: DynamoDBSession, to target: DynamoDBSession, waiter: DynamoDBStatusWaiter? = nil,
                    stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        let clock = ContinuousClock()
        let started = clock.now
        let targetClient = DynamoDBTransferRegions.client(target.client, inRegion: targetRegion ?? "")
        let targetDataPlane: any DynamoDBDataPlane = targetClient.profile.effectiveRegion == target.client.profile.effectiveRegion
            ? target.dataPlane : targetClient
        let waiter = waiter.map { DynamoDBStatusWaiter(copying: $0, client: targetClient) } ?? DynamoDBStatusWaiter(client: targetClient)
        let sameConnection = source.profile.id == target.profile.id && targetClient.profile.effectiveRegion == source.client.profile.effectiveRegion
        var reporter = ProgressReporter(send: progress)
        var report = TransferReport()

        for table in tables {
            try Task.checkCancellation()
            if stop.isStopped {
                report.wasStopped = true
                report.parts.append(TransferReport.Part(name: table.source, problem: "The copy stopped before this table.", wasCancelled: true))
                continue
            }
            var part = TransferReport.Part(name: table.source == table.target ? table.source : "\(table.source) → \(table.target)")
            reporter.progress.item = part.name
            reporter.progress.documents = 0
            reporter.progress.expectedDocuments = nil
            reporter.reportNow()
            if sameConnection, table.source == table.target {
                part.problem = "A table can’t be copied onto itself. Give the copy another name, or copy to another connection or region."
                report.parts.append(part)
                continue
            }
            var tableReport = TransferReport()
            do {
                let described = try await source.client.send(DynamoDBDescribeTableRequest(tableName: table.source))
                reporter.progress.expectedDocuments = described.itemCount
                guard let destination = try await prepareTarget(table.target, like: described, client: targetClient, waiter: waiter,
                                                                keepsKey: sameConnection, problem: &part.problem) else {
                    report.parts.append(part)
                    continue
                }
                var reader = DynamoDBItemReader(scanning: table.source, on: source.dataPlane,
                                                readUnitsPerSecond: Self.readPace(described, share: capacityShare))
                var writer = DynamoDBItemWriter(tableName: table.target, keyNames: destination.keyAttributeNames, dataPlane: targetDataPlane)
                writer.pacer = DynamoDBCapacityPacer(unitsPerSecond: DynamoDBCapacityPacer.share(capacityShare,
                                                                                                 of: Self.provisioned(destination)?.writeCapacityUnits))
                var index = 0
                while let page = try await reader.next() {
                    for item in page {
                        index += 1
                        try await writer.add(item, location: "\(table.source), item \(TransferText.number(index))", report: &tableReport)
                    }
                    try await writer.flush(report: &tableReport)
                    reporter.progress.documents = tableReport.documents + tableReport.failed
                    reporter.report()
                    if stop.isStopped {
                        report.wasStopped = true
                        part.wasCancelled = true
                        part.problem = "The copy stopped part-way; the items copied stay."
                        break
                    }
                }
            } catch let error as CancellationError {
                throw error
            } catch {
                part.problem = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            part.documents = tableReport.documents
            part.skipped = tableReport.skipped
            part.failed = tableReport.failed
            report.documents += tableReport.documents
            report.skipped += tableReport.skipped
            report.failed += tableReport.failed
            for issue in tableReport.issues { report.record(issue) }
            report.parts.append(part)
        }
        report.duration = started.duration(to: clock.now)
        reporter.reportNow()
        return report
    }

    /// The target table, made if need be and ready for items; nil (with the reason in `problem`) when it can't be
    /// copied into.
    private func prepareTarget(_ name: String, like source: DynamoDBTableDescription, client: DynamoDBClient, waiter: DynamoDBStatusWaiter,
                               keepsKey: Bool, problem: inout String?) async throws -> DynamoDBTableDescription? {
        do {
            let existing = try await client.send(DynamoDBDescribeTableRequest(tableName: name))
            if let mismatch = Self.keyMismatch(source: source, target: existing) {
                problem = mismatch
                return nil
            }
            if !copiesIntoTablesWithItems {
                // ItemCount is refreshed only every six hours, so an empty count is checked with a Scan.
                var hasItems = (existing.itemCount ?? 0) > 0
                if !hasItems { hasItems = try await !Self.isEmpty(name, client: client) }
                if hasItems {
                    problem = "“\(name)” already has items, so it was left alone."
                    return nil
                }
            }
            return try await waiter.tableReady(name)
        } catch let error as DynamoDBError where error.isNotFound {
            guard createsMissingTables else {
                problem = "There’s no table “\(name)” to copy into."
                return nil
            }
            guard let definition = newTable(name, like: source, keepsKey: keepsKey) else {
                problem = "DynamoDB didn’t describe “\(source.tableName)”’s partition key, so no table like it can be made."
                return nil
            }
            if !definition.problems.isEmpty {
                problem = "“\(name)” can’t be made like “\(source.tableName)”: " + definition.problems.joined(separator: " ")
                return nil
            }
            _ = try await client.send(DynamoDBCreateTableRequest(definition))
            return try await waiter.tableReady(name)
        }
    }

    /// The table a copy makes: like the source (its keys, indexes, billing and capacity, stream, class), on demand when
    /// asked, with the source's own KMS key only when it stays on the source's connection and region (`keepsKey`: a key
    /// belongs to one account and region), else encrypted by DynamoDB.
    func newTable(_ name: String, like source: DynamoDBTableDescription, keepsKey: Bool) -> DynamoDBTableDefinition? {
        guard var definition = DynamoDBTableDefinition(like: source, named: name) else { return nil }
        if newTableBillingMode == DynamoDBBillingMode.onDemand.rawValue, definition.billingMode != .onDemand {
            definition.billingMode = .onDemand
            definition.capacity = nil
            for index in definition.globalIndexes.indices { definition.globalIndexes[index].capacity = nil }
        }
        if !keepsKey, case .customerManaged = definition.encryption { definition.encryption = .awsOwned }
        return definition
    }

    /// Why a target's keys don't take the source's items, or nil when they're the same names and types.
    public static func keyMismatch(source: DynamoDBTableDescription, target: DynamoDBTableDescription) -> String? {
        func describe(_ table: DynamoDBTableDescription) -> String {
            table.keyAttributeNames.map { "\($0) (\(table.type(ofAttribute: $0)?.rawValue ?? "?"))" }.joined(separator: " + ")
        }
        let same = source.partitionKey == target.partitionKey && source.sortKey == target.sortKey
            && source.keyAttributeNames.allSatisfy { source.type(ofAttribute: $0) == target.type(ofAttribute: $0) }
        return same ? nil : "“\(target.tableName)” has the key \(describe(target)), not \(describe(source)) as “\(source.tableName)” has, so its items can’t go in."
    }

    /// Whether a table has no items, by a Scan of one item.
    private static func isEmpty(_ table: String, client: DynamoDBClient) async throws -> Bool {
        try await client.send(DynamoDBScanRequest(tableName: table, options: DynamoDBReadOptions(limit: 1))).items.isEmpty
    }

    /// A table's provisioned capacity; nil for one on demand.
    static func provisioned(_ table: DynamoDBTableDescription) -> DynamoDBProvisionedThroughput? {
        guard table.billingMode != "PAY_PER_REQUEST", let throughput = table.provisionedThroughput, throughput.readCapacityUnits > 0 else { return nil }
        return throughput
    }

    /// The read pace for a share of a provisioned source's capacity: eventually consistent reads cost half a unit per
    /// 4 KB, so a share of the units a second.
    public static func readPace(_ table: DynamoDBTableDescription, share: Double) -> Double? {
        DynamoDBCapacityPacer.share(share, of: provisioned(table)?.readCapacityUnits)
    }
}

extension DynamoDBStatusWaiter {
    /// The same waits on another client (the target's region).
    init(copying other: DynamoDBStatusWaiter, client: DynamoDBClient) {
        self.init(client: client)
        intervals = other.intervals
        appearanceGrace = other.appearanceGrace
        sleep = other.sleep
        now = other.now
    }
}
