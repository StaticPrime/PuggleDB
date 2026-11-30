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

/// A live SQL Server session seen through another dialect: the transfer jobs run over the real client and the real
/// bulk loader, with the test dialect’s plain T-SQL writing their statements, so they’re checked against a real server
/// whatever SQL Server’s own dialect has built so far.
final class SwappedDialectSession: RelationalSession, RelationalBulkLoading, @unchecked Sendable {
    // Unchecked: both properties are constants of Sendable types.
    let base: any SQLServerSession
    let dialect: any RelationalDialect

    init(_ base: any SQLServerSession, dialect: any RelationalDialect) {
        self.base = base
        self.dialect = dialect
    }

    var kind: DatabaseKind { base.kind }
    var serverDescription: String { base.serverDescription }
    var serverVersion: String { base.serverVersion }
    var user: String { base.user }
    var isReadOnly: Bool { base.isReadOnly }
    var defaultDatabase: String { base.defaultDatabase }

    func databases() async throws -> [RelationalDatabase] { try await base.databases() }

    func execute(_ sql: String, parameters: [RelationalParameter], in database: String, options: RelationalExecuteOptions) async throws -> [RelationalResult] {
        try await base.execute(sql, parameters: parameters, in: database, options: options)
    }

    func run(_ sql: String, parameters: [RelationalParameter], in database: String, options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        base.run(sql, parameters: parameters, in: database, options: options)
    }

    func withConnection<T: Sendable>(to database: String, _ body: @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
        try await base.withConnection(to: database, body)
    }

    func openConnection(to database: String) async throws -> any RelationalConnection { try await base.openConnection(to: database) }
    func disconnect() async { await base.disconnect() }

    func load(_ rows: AsyncThrowingStream<[RelationalRow], any Error>, into table: RelationalObjectRef, columns: [RelationalColumnInfo],
              on connection: any RelationalConnection) async throws -> Int {
        try await SQLServerBulkLoader().load(rows, into: table, columns: columns, on: connection)
    }
}

/// Live checks’ shared steps.
enum SQLServerTransferLive {
    /// The test dialect for a live server: plain T-SQL, with bulk loads.
    static func dialect() -> TransferTestDialect {
        var dialect = TransferTestDialect()
        dialect.capabilities.insert(.bulkLoad)
        return dialect
    }

    /// The first value of a query’s first row.
    static func value(_ sql: String, in database: String, session: any RelationalSession) async throws -> String? {
        try await session.query(sql, in: database).rows.first?.first ?? nil
    }

    /// Rows one query has that the other hasn’t, both ways: zero when they hold the same rows.
    static func difference(_ left: String, _ right: String, in database: String, session: any RelationalSession) async throws -> Int {
        let sql = "SELECT (SELECT COUNT(*) FROM (\(left) EXCEPT \(right)) AS a) + (SELECT COUNT(*) FROM (\(right) EXCEPT \(left)) AS b)"
        return Int(try await value(sql, in: database, session: session) ?? "-1") ?? -1
    }
}
