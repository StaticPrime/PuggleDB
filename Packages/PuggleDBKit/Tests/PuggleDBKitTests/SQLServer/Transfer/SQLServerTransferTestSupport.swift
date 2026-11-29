import Foundation
@testable import PuggleDBKit

// Shared by the SQL Server transfer suites; add to it rather than writing another.

/// A SQL Server connection with no server behind it, for the bulk loader: bulk loads are recorded (and refused when
/// asked), and runs answer with nothing.
final class RecordingSQLServerConnection: SQLServerConnection, @unchecked Sendable {
    // Unchecked: `loads` is only touched under `lock`.

    /// One bulk load, as it was sent.
    struct Load: Hashable {
        var table: RelationalObjectRef
        var columns: [SQLServerBulkColumn]
        var rows: [RelationalRow]
        var options: SQLServerBulkLoadOptions
    }

    let database: String
    let processID = 52
    private let failure: (any Error & Sendable)?
    private let lock = NSLock()
    private var log: [Load] = []

    init(database: String = "shop", failing failure: (any Error & Sendable)? = nil) {
        self.database = database
        self.failure = failure
    }

    var loads: [Load] { lock.withLock { log } }

    var transactionStatus: RelationalTransactionStatus { get async { .idle } }
    var currentDatabase: String { get async { database } }

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func callProcedure(_ name: String, parameters: [SQLServerParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func bulkLoad(into table: RelationalObjectRef, columns: [SQLServerBulkColumn], rows: AsyncThrowingStream<[RelationalRow], any Error>,
                  options: SQLServerBulkLoadOptions) async throws -> Int {
        var all: [RelationalRow] = []
        for try await batch in rows { all += batch }
        if let failure { throw failure }
        let load = Load(table: table, columns: columns, rows: all, options: options)
        lock.withLock { log.append(load) }
        return all.count
    }

    func apply(_ options: SQLServerSessionOptions) async throws {}
    func reset() async throws {}
    func cancel() async {}
    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async {}
    func close() async {}
}
