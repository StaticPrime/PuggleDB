import Foundation

/// Waits out what takes DynamoDB a while: a table being made, restored or imported until it and its indexes are
/// ACTIVE, a backup being made until it's AVAILABLE, an export or an import until it's done, point-in-time recovery
/// being turned on. It reads the status at a pace that slows as the wait goes on (1 s at first, then every 10 s), hands
/// each reading to `progress`, and stops when the status is reached, when a read fails, or when its task is cancelled
/// (which stops only the waiting: DynamoDB carries on).
public struct DynamoDBStatusWaiter: Sendable {
    public let client: DynamoDBClient
    /// The waits between reads, the last one repeated.
    public var intervals: [Duration] = [.seconds(1), .seconds(1), .seconds(2), .seconds(2), .seconds(3), .seconds(5), .seconds(10)]
    /// How long a table just made may be missing from DescribeTable (its metadata is eventually consistent).
    public var appearanceGrace: TimeInterval = 30
    /// Waits between reads; tests skip them.
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    /// The time; tests set it.
    var now: @Sendable () -> Date = { Date() }

    public init(client: DynamoDBClient) {
        self.client = client
    }

    /// What a table still waits for: what `DynamoDBTableWaiter` waits for (its status, its indexes being made or
    /// filled, warm throughput, the encryption key, replicas), and a restore still running. Empty once it's ready for
    /// items.
    public static func waitingFor(_ table: DynamoDBTableDescription) -> [String] {
        var waiting = DynamoDBTableWaiter.waitingFor(table)
        if DynamoDBRestoreSummary(table)?.isInProgress == true { waiting.append("the restore is still running") }
        return waiting
    }

    /// The Tables area's waiter, waiting at this one's pace.
    var tableWaiter: DynamoDBTableWaiter {
        var waiter = DynamoDBTableWaiter(client: client)
        waiter.intervals = intervals
        waiter.appearanceGrace = appearanceGrace
        waiter.sleep = sleep
        waiter.now = now
        return waiter
    }

    /// Waits until the table and its indexes are ACTIVE (`DynamoDBTableWaiter`), and any restore into it is done.
    /// Returns the table as last read. Throws `DynamoDBError` for a table that's gone or won't become ACTIVE, and
    /// `CancellationError`.
    @discardableResult
    public func tableReady(_ tableName: String, progress: @escaping @Sendable (String) async -> Void = { _ in }) async throws -> DynamoDBTableDescription {
        while true {
            let table = try await tableWaiter.wait(for: tableName, until: .active) { reading in
                await progress("“\(tableName)”: " + (reading.isDone ? "ACTIVE" : reading.waitingFor.joined(separator: ", ")))
            }
            if let table, DynamoDBRestoreSummary(table)?.isInProgress != true { return table }
            await progress("“\(tableName)”: the restore is still running")
            try await sleep(intervals.last ?? .seconds(1))
        }
    }

    /// Waits until a backup is AVAILABLE. Throws `DynamoDBError` for one that's DELETED.
    @discardableResult
    public func backupAvailable(_ backupARN: String, progress: @escaping @Sendable (String) async -> Void = { _ in }) async throws -> DynamoDBBackupDescription {
        try await poll(progress: progress) {
            let description = try await client.send(DynamoDBDescribeBackupRequest(backupARN: backupARN))
            if description.backup.backupStatus == "DELETED" {
                throw DynamoDBError(code: DynamoDBError.ownPrefix + "BackupDeleted", message: "The backup was deleted before it was ready.",
                                    operation: DynamoDBDescribeBackupRequest.operation)
            }
            return (description.backup.isAvailable ? description : nil, "Backup “\(description.backup.backupName)”: \(description.backup.backupStatus)")
        }
    }

    /// Waits until an export is COMPLETED or FAILED, and returns it as it ended.
    @discardableResult
    public func exportDone(_ exportARN: String, progress: @escaping @Sendable (String) async -> Void = { _ in }) async throws -> DynamoDBExportDescription {
        try await poll(progress: progress) {
            let export = try await client.send(DynamoDBDescribeExportRequest(exportARN: exportARN))
            return (export.isInProgress ? nil : export, "Export \(export.exportID): \(export.exportStatus)")
        }
    }

    /// Waits until an import is COMPLETED, FAILED or CANCELLED, and returns it as it ended.
    @discardableResult
    public func importDone(_ importARN: String, progress: @escaping @Sendable (String) async -> Void = { _ in }) async throws -> DynamoDBImportDescription {
        try await poll(progress: progress) {
            let description = try await client.send(DynamoDBDescribeImportRequest(importARN: importARN))
            let counted = description.processedItemCount.map { ", \(TransferText.number($0)) items read" } ?? ""
            return (description.isInProgress ? nil : description, "Import: \(description.importStatus)\(counted)")
        }
    }

    /// Waits until point-in-time recovery is ENABLED (or DISABLED, after it's turned off).
    @discardableResult
    public func pointInTimeRecovery(of tableName: String, enabled: Bool,
                                    progress: @escaping @Sendable (String) async -> Void = { _ in }) async throws -> DynamoDBContinuousBackups {
        try await poll(progress: progress) {
            let backups = try await client.send(DynamoDBDescribeContinuousBackupsRequest(tableName: tableName))
            let done = enabled ? backups.isEnabled : backups.pointInTimeRecoveryStatus == "DISABLED"
            return (done ? backups : nil, "Point-in-time recovery of “\(tableName)”: \(backups.pointInTimeRecoveryStatus)")
        }
    }

    /// Reads until `read` gives a result, waiting between reads.
    private func poll<Result>(progress: @escaping @Sendable (String) async -> Void,
                              _ read: () async throws -> (Result?, String)) async throws -> Result {
        var reads = 0
        while true {
            try Task.checkCancellation()
            reads += 1
            let (result, status) = try await read()
            await progress(status)
            if let result { return result }
            try await sleep(intervals[min(reads - 1, intervals.count - 1)])
        }
    }
}
