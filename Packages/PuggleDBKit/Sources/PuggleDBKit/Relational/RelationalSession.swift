import Foundation

// MARK: Databases

/// A database on the server, as the explorer lists it.
public struct RelationalDatabase: Hashable, Sendable, Identifiable, Codable {
    public var name: String
    public var owner: String
    /// The system’s own (`master`, `msdb`, a template database).
    public var isSystem: Bool
    /// Whether new connections to it are allowed.
    public var allowsConnections: Bool
    /// Its state in the server’s words: "ONLINE", "OFFLINE", "RESTORING"; empty when the kind has none.
    public var state: String
    /// Bytes on disk, when the user may read it.
    public var sizeBytes: Int64?

    public var id: String { name }

    public init(name: String, owner: String = "", isSystem: Bool = false, allowsConnections: Bool = true, state: String = "", sizeBytes: Int64? = nil) {
        self.name = name
        self.owner = owner
        self.isSystem = isSystem
        self.allowsConnections = allowsConnections
        self.state = state
        self.sizeBytes = sizeBytes
    }
}

// MARK: Connections

/// One connection to one database, kept by whoever opened it: a console (its transaction and SET options stay with
/// it), an import, a restore. Calls on one connection run one at a time, in order.
public protocol RelationalConnection: AnyObject, Sendable {
    /// The database it was opened to. A batch can switch databases (`USE`), which its run reports as
    /// `.databaseChanged`.
    var database: String { get }
    /// Where its transaction stands after the last call.
    var transactionStatus: RelationalTransactionStatus { get async }

    /// Runs SQL (a whole T-SQL batch, or PostgreSQL statements) and streams what the server sends, in order. See
    /// `RelationalEvent` for how the stream ends. Cancelling the iterating task, or ending the iteration early, cancels
    /// what’s left on the server, and the connection goes on.
    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error>

    /// Runs SQL and gathers what it returned: a result for each result set and each count, in order. The server’s first
    /// error message is thrown, once the run has ended, as a `RelationalServerError`; every message also goes to the
    /// message handler. A default implementation gathers `run`.
    func execute(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) async throws -> [RelationalResult]

    /// Runs one query and hands its rows over a batch at a time (about `batchSize` rows), as they arrive, without keeping
    /// them: exports, copies, a result’s later pages. `columns` comes first. Returns what the server said the query did.
    /// Only the first result set’s rows are handed over. An error message the server sends is thrown, and a throw from
    /// `columns` or `rows` stops the query; the connection goes on either way. A default implementation streams `run`.
    func stream(_ sql: String, parameters: [RelationalParameter], batchSize: Int, columns: @Sendable ([RelationalColumn]) async throws -> Void,
                rows: @Sendable ([RelationalRow]) async throws -> Void) async throws -> String

    /// Asks the server to stop what this connection is running; the run then ends as cancelled.
    func cancel() async

    /// Where every message the server sends goes as it arrives (PRINT output, information, warnings and errors),
    /// whatever is running; a run’s stream has them as `.message` events too. Nil drops them.
    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async

    /// Closes the connection; a transaction left open is rolled back by the server.
    func close() async
}

extension RelationalConnection {
    /// Runs SQL without parameters, with the default options.
    public func run(_ sql: String) -> AsyncThrowingStream<RelationalEvent, any Error> {
        run(sql, parameters: [], options: RelationalExecuteOptions())
    }

    /// Runs SQL and gathers what it returned, with the default options.
    public func execute(_ sql: String, parameters: [RelationalParameter] = []) async throws -> [RelationalResult] {
        try await execute(sql, parameters: parameters, options: RelationalExecuteOptions())
    }

    /// The last result of running SQL: what a single query returns.
    public func query(_ sql: String, parameters: [RelationalParameter] = []) async throws -> RelationalResult {
        try await execute(sql, parameters: parameters, options: RelationalExecuteOptions()).last ?? RelationalResult()
    }

    public func execute(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) async throws -> [RelationalResult] {
        try await RelationalRuns.gather(run(sql, parameters: parameters, options: options))
    }

    public func stream(_ sql: String, parameters: [RelationalParameter], batchSize: Int, columns: @Sendable ([RelationalColumn]) async throws -> Void,
                       rows: @Sendable ([RelationalRow]) async throws -> Void) async throws -> String {
        try await RelationalRuns.stream(run(sql, parameters: parameters, options: RelationalExecuteOptions()), batchSize: batchSize, columns: columns, rows: rows)
    }

    /// Hands a query’s rows over a batch at a time, as `stream` does, with options of its own: the kind’s own `stream`
    /// with the default ones.
    public func stream(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions, batchSize: Int,
                       columns: @Sendable ([RelationalColumn]) async throws -> Void, rows: @Sendable ([RelationalRow]) async throws -> Void) async throws -> String {
        guard options != RelationalExecuteOptions() else {
            return try await stream(sql, parameters: parameters, batchSize: batchSize, columns: columns, rows: rows)
        }
        return try await RelationalRuns.stream(run(sql, parameters: parameters, options: options), batchSize: batchSize, columns: columns, rows: rows)
    }
}

// MARK: Sessions

/// A connected server of any SQL kind: connections to any of its databases, pooled for short work (the explorer, a
/// table’s pages, catalog reads), and dedicated ones on request (consoles, transactions, SET options).
public protocol RelationalSession: AnyObject, Sendable {
    var kind: DatabaseKind { get }
    /// The kind’s SQL and server facts.
    var dialect: any RelationalDialect { get }
    /// The server in a line: "SQL Server 2022 (16.0.4135.4), Developer Edition".
    var serverDescription: String { get }
    /// The server’s version number as text: "16.0.4135.4", "17.2".
    var serverVersion: String { get }
    /// The user the session signed in as.
    var user: String { get }
    /// The connection is read-only: PuggleDB refuses writes before they’re sent.
    var isReadOnly: Bool { get }
    /// The database a connection opens when none is named: the profile’s, else the login’s default.
    var defaultDatabase: String { get }

    /// The databases the user can see, the system’s included (`isSystem`), in name order.
    func databases() async throws -> [RelationalDatabase]

    /// Runs SQL on a pooled connection to `database` and gathers what it returned (see `RelationalConnection.execute`).
    /// SQL that changes a connection’s state (SET, BEGIN without COMMIT, temporary tables) belongs on a dedicated
    /// connection. A default implementation borrows a pooled connection.
    func execute(_ sql: String, parameters: [RelationalParameter], in database: String, options: RelationalExecuteOptions) async throws -> [RelationalResult]

    /// Runs SQL on a pooled connection to `database` and streams what the server sends (see `RelationalConnection.run`);
    /// the connection goes back to the pool when the stream ends. A default implementation borrows a pooled connection.
    func run(_ sql: String, parameters: [RelationalParameter], in database: String, options: RelationalExecuteOptions)
        -> AsyncThrowingStream<RelationalEvent, any Error>

    /// A pooled connection to `database` for `body`, given back to the pool afterwards (closed instead when it’s left in
    /// a transaction).
    func withConnection<T: Sendable>(to database: String, _ body: @Sendable (any RelationalConnection) async throws -> T) async throws -> T

    /// A connection of its own, outside the pool, for the caller to keep and close: a console, an import, a restore.
    func openConnection(to database: String) async throws -> any RelationalConnection

    /// Closes every connection, pooled and dedicated, and the SSH tunnel.
    func disconnect() async
}

extension RelationalSession {
    /// Runs SQL on a pooled connection to `database`, with the default options.
    public func execute(_ sql: String, parameters: [RelationalParameter] = [], in database: String) async throws -> [RelationalResult] {
        try await execute(sql, parameters: parameters, in: database, options: RelationalExecuteOptions())
    }

    /// The last result of running SQL on a pooled connection to `database`.
    public func query(_ sql: String, parameters: [RelationalParameter] = [], in database: String) async throws -> RelationalResult {
        try await execute(sql, parameters: parameters, in: database, options: RelationalExecuteOptions()).last ?? RelationalResult()
    }

    public func execute(_ sql: String, parameters: [RelationalParameter], in database: String, options: RelationalExecuteOptions) async throws
        -> [RelationalResult] {
        try await withConnection(to: database) { connection in
            try await connection.execute(sql, parameters: parameters, options: options)
        }
    }

    public func run(_ sql: String, parameters: [RelationalParameter], in database: String, options: RelationalExecuteOptions)
        -> AsyncThrowingStream<RelationalEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream<RelationalEvent, any Error>.makeStream()
        let task = Task {
            do {
                try await self.withConnection(to: database) { connection in
                    for try await event in connection.run(sql, parameters: parameters, options: options) {
                        continuation.yield(event)
                    }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
}

/// Gathering and streaming a run’s events, as the conveniences do.
enum RelationalRuns {
    /// The results of a run; its first error message is thrown once the run has ended. A run whose task is cancelled
    /// between its events ends there without an error, perhaps before it was sent, so that’s thrown then.
    static func gather(_ events: AsyncThrowingStream<RelationalEvent, any Error>) async throws -> [RelationalResult] {
        var collector = RelationalResultCollector()
        for try await event in events {
            collector.add(event)
        }
        if let error = collector.firstError { throw RelationalStatementError(error) }
        try Task.checkCancellation()
        return collector.finish()
    }

    /// Hands a run’s first result set over a batch at a time; returns its summary. A run whose task is cancelled between
    /// its events ends there without an error, perhaps before its last rows, so that’s thrown then.
    static func stream(_ events: AsyncThrowingStream<RelationalEvent, any Error>, batchSize: Int,
                       columns: @Sendable ([RelationalColumn]) async throws -> Void, rows: @Sendable ([RelationalRow]) async throws -> Void) async throws -> String {
        let size = max(batchSize, 1)
        var pending: [RelationalRow] = []
        var resultSets = 0
        var summary = ""
        for try await event in events {
            switch event {
            case .columns(let list):
                resultSets += 1
                if resultSets == 1 { try await columns(list) }
            case .rows(let batch) where resultSets == 1:
                pending += batch.rows
                while pending.count >= size {
                    try await rows(Array(pending.prefix(size)))
                    pending.removeFirst(size)
                }
            case .resultEnded(_, let text) where resultSets == 1 && summary.isEmpty:
                summary = text
            case .rowsAffected(_, let text) where resultSets == 0 && summary.isEmpty:
                summary = text
            case .message(let message) where message.isError:
                throw RelationalStatementError(message)
            default:
                break
            }
        }
        try Task.checkCancellation()
        if !pending.isEmpty { try await rows(pending) }
        return summary
    }
}

// MARK: Bulk loading

/// A faster way to load rows than INSERTs: SQL Server’s bulk load, later PostgreSQL’s COPY. Optional: the transfer jobs
/// use it when a session’s dialect or client has it.
public protocol RelationalBulkLoading: Sendable {
    /// Loads rows (canonical text, nil for NULL, in `columns`' order) into a table on a connection, and returns how many
    /// went in. A throw from `rows` stops the load.
    func load(_ rows: AsyncThrowingStream<[RelationalRow], any Error>, into table: RelationalObjectRef, columns: [RelationalColumnInfo],
              on connection: any RelationalConnection) async throws -> Int
}

// MARK: Connecting

/// What Test Connection found, besides its steps.
public struct RelationalTestResult: Hashable, Sendable {
    /// The server in a line: "SQL Server 2022 (16.0.4135.4), Developer Edition".
    public var serverDescription: String
    /// "TLS 1.2", or nil without TLS.
    public var tlsVersion: String?
    public var databases: [String]

    public init(serverDescription: String, tlsVersion: String? = nil, databases: [String] = []) {
        self.serverDescription = serverDescription
        self.tlsVersion = tlsVersion
        self.databases = databases
    }
}

/// Connects to one kind of SQL database: the app keeps one for each kind it supports, and the shared windows, tasks and
/// tests reach every kind through it.
public protocol RelationalConnecting: Sendable {
    /// Connects with settings that may not be saved yet, reporting each step as it goes (`tunneling`, `resolving`,
    /// `connecting` with TLS, `authenticating`, `serverVersion`, `listingDatabases`; steps that don’t apply are
    /// skipped), and disconnects. Throws the failing step’s error after reporting it; cancelling the task stops it.
    func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult

    /// A live session for a saved connection. Throws `DatabaseError` (or the kind’s own error) with a sentence when the
    /// server can’t be reached or refuses the sign-in; cancelling the task stops it.
    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession
}
