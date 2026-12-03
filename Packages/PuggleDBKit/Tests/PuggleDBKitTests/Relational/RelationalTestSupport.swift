import Foundation
@testable import PuggleDBKit

// Shared by the relational and SQL Server suites; add to it rather than writing another.

/// A relational session with no server behind it: every run is answered by `respond` with the events a server would
/// send, and every call is recorded. Pooled work and dedicated connections both go to the same responder; the
/// session’s `execute` and `run` are the protocol’s own, over `withConnection`.
final class ScriptedRelationalSession: RelationalSession, @unchecked Sendable {
    // Unchecked: `log`, `connections` and `databaseList` are only touched under `lock`.

    /// One run, as it was sent.
    struct Call: Hashable {
        var sql: String
        var parameters: [RelationalParameter]
        var database: String
        var options: RelationalExecuteOptions
        /// Sent on a connection of its own (`openConnection`), rather than a pooled one.
        var isDedicated: Bool
    }

    /// Answers a run: the events the server sends for `sql` in `database`. A throw ends the run’s stream with that
    /// error, as a lost connection or a timeout would.
    typealias Responder = @Sendable (_ sql: String, _ parameters: [RelationalParameter], _ database: String) throws -> [RelationalEvent]

    let kind: DatabaseKind
    let dialect: any RelationalDialect
    let serverDescription: String
    let serverVersion: String
    let user: String
    let isReadOnly: Bool
    let defaultDatabase: String
    private let cancelsAfter: Int?
    private let respond: Responder
    private let lock = NSLock()
    private var log: [Call] = []
    private var connections: [ScriptedRelationalConnection] = []
    private var databaseList: [RelationalDatabase]

    /// `cancelsAfter`: see `ScriptedRelationalConnection`.
    init(kind: DatabaseKind = .sqlServer, dialect: any RelationalDialect = SQLServerDialect(server: nil),
         serverDescription: String = "SQL Server 2022 (16.0.4135.4), Developer Edition (64-bit)", serverVersion: String = "16.0.4135.4",
         user: String = "sa", isReadOnly: Bool = false, defaultDatabase: String = "master",
         databases: [RelationalDatabase] = [RelationalDatabase(name: "master", isSystem: true, state: "ONLINE"), RelationalDatabase(name: "shop", state: "ONLINE")],
         cancelsAfter: Int? = nil, respond: @escaping Responder) {
        self.kind = kind
        self.dialect = dialect
        self.serverDescription = serverDescription
        self.serverVersion = serverVersion
        self.user = user
        self.isReadOnly = isReadOnly
        self.defaultDatabase = defaultDatabase
        databaseList = databases
        self.cancelsAfter = cancelsAfter
        self.respond = respond
    }

    /// A session that answers from a table of SQL texts (exactly as sent) to events; anything else gets an error
    /// message, as a server refusing it would.
    convenience init(replies: [String: [RelationalEvent]]) {
        self.init { sql, _, _ in
            replies[sql] ?? [.message(Scripted.error("Not scripted: \(sql)"))]
        }
    }

    /// Every run, in order.
    var calls: [Call] { lock.withLock { log } }
    /// The SQL of every run, in order.
    var sentSQL: [String] { calls.map(\.sql) }
    /// The connections `openConnection` made, and the pooled ones `withConnection` lent.
    var openedConnections: [ScriptedRelationalConnection] { lock.withLock { connections } }

    /// Changes what `databases()` lists.
    func setDatabases(_ databases: [RelationalDatabase]) {
        lock.withLock { databaseList = databases }
    }

    func databases() async throws -> [RelationalDatabase] {
        lock.withLock { databaseList }
    }

    func withConnection<T: Sendable>(to database: String, _ body: @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
        try await body(connection(to: database, isDedicated: false))
    }

    func openConnection(to database: String) async throws -> any RelationalConnection {
        connection(to: database, isDedicated: true)
    }

    func disconnect() async {
        for connection in openedConnections { await connection.close() }
    }

    private func connection(to database: String, isDedicated: Bool) -> ScriptedRelationalConnection {
        let connection = ScriptedRelationalConnection(database: database, cancelsAfter: cancelsAfter) { [weak self] sql, parameters, options in
            guard let self else { throw DatabaseError.connection(message: "The session is closed.") }
            self.lock.withLock {
                self.log.append(Call(sql: sql, parameters: parameters, database: database, options: options, isDedicated: isDedicated))
            }
            return try self.respond(sql, parameters, database)
        }
        lock.withLock { connections.append(connection) }
        return connection
    }
}

/// A connection from a `ScriptedRelationalSession`, or made on its own: runs go to `respond`, and the stream applies the
/// options as a client does (at most `maxRows` rows of each result set, values cut at `maxValueLength` and marked).
/// Messages go to the message handler as they’re sent, and transaction events update `transactionStatus`.
///
/// With `cancelsAfter`, runs are read an event at a time as they’re iterated, as a client’s are, and the task reading one
/// is cancelled once it has been handed that many events: the stream then ends there, without an error.
final class ScriptedRelationalConnection: RelationalConnection, @unchecked Sendable {
    // Unchecked: mutable state is only touched under `lock`.
    typealias Responder = @Sendable (_ sql: String, _ parameters: [RelationalParameter], _ options: RelationalExecuteOptions) throws -> [RelationalEvent]

    let database: String
    private let cancelsAfter: Int?
    private let respond: Responder
    private let lock = NSLock()
    private var status = RelationalTransactionStatus.idle
    private var closed = false
    private var cancels = 0
    private var handler: (@Sendable (RelationalMessage) -> Void)?

    init(database: String, cancelsAfter: Int? = nil, respond: @escaping Responder) {
        self.database = database
        self.cancelsAfter = cancelsAfter
        self.respond = respond
    }

    var transactionStatus: RelationalTransactionStatus {
        get async { lock.withLock { status } }
    }

    var isClosed: Bool { lock.withLock { closed } }
    /// How many times `cancel()` was called.
    var cancelCount: Int { lock.withLock { cancels } }

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        if let cancelsAfter { return stepped(sql, parameters: parameters, options: options, cancelsAfter: cancelsAfter) }
        return AsyncThrowingStream { continuation in
            guard !isClosed else {
                continuation.finish(throwing: DatabaseError.connection(message: "The connection is closed."))
                return
            }
            do {
                for event in Self.applying(options, to: try respond(sql, parameters, options)) {
                    switch event {
                    case .message(let message): lock.withLock { handler }?(message)
                    case .transactionStatus(let newStatus): lock.withLock { status = newStatus }
                    default: break
                    }
                    continuation.yield(event)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    /// A run read an event at a time, whose task is cancelled once it has been handed `cancelsAfter` of them.
    private func stepped(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions,
                         cancelsAfter: Int) -> AsyncThrowingStream<RelationalEvent, any Error> {
        let events = LockedValue<[RelationalEvent]?>(nil)
        let handed = LockedValue(0)
        let respond = respond
        return AsyncThrowingStream(unfolding: {
            if events.value == nil { events.set(Self.applying(options, to: try respond(sql, parameters, options))) }
            let index = handed.withLock { count -> Int in
                defer { count += 1 }
                return count
            }
            guard let all = events.value, index < all.count else { return nil }
            if index + 1 == cancelsAfter { withUnsafeCurrentTask { $0?.cancel() } }
            return all[index]
        })
    }

    func cancel() async {
        lock.withLock { cancels += 1 }
    }

    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async {
        lock.withLock { self.handler = handler }
    }

    func close() async {
        lock.withLock { closed = true }
    }

    /// The events as a client sends them under `options`: rows past `maxRows` in a result set dropped (its end still
    /// counts them), and values longer than `maxValueLength` characters cut and marked.
    static func applying(_ options: RelationalExecuteOptions, to events: [RelationalEvent]) -> [RelationalEvent] {
        var sent = 0
        return events.compactMap { event in
            switch event {
            case .columns:
                sent = 0
                return event
            case .rows(var batch):
                if let maxRows = options.maxRows {
                    let room = max(maxRows - sent, 0)
                    if batch.rows.count > room {
                        batch.rows = Array(batch.rows.prefix(room))
                        batch.truncatedCells = batch.truncatedCells.filter { $0.row < room }
                    }
                }
                sent += batch.rows.count
                if let limit = options.maxValueLength {
                    for (rowIndex, row) in batch.rows.enumerated() {
                        for (columnIndex, value) in row.enumerated() {
                            guard let value, value.count > limit else { continue }
                            batch.rows[rowIndex][columnIndex] = String(value.prefix(limit))
                            batch.truncatedCells.insert(RelationalCellIndex(row: rowIndex, column: columnIndex))
                        }
                    }
                }
                return batch.rows.isEmpty ? nil : .rows(batch)
            default:
                return event
            }
        }
    }
}

// MARK: Builders

/// Column types for scripted results.
enum RelationalTestTypes {
    static let int = RelationalColumnType(name: "int", category: .integer)
    static let bigint = RelationalColumnType(name: "bigint", category: .integer)
    static let nvarchar = RelationalColumnType(name: "nvarchar(100)", category: .text)
    static let decimal = RelationalColumnType(name: "decimal(10,2)", category: .decimal)
    static let bit = RelationalColumnType(name: "bit", category: .boolean)
    static let datetime2 = RelationalColumnType(name: "datetime2(7)", category: .timestamp)
}

/// What scripted sessions answer with, and what their runs gather into.
enum Scripted {
    /// The events of one result set: its columns (text unless `types` says), its rows in one batch, and its end.
    static func resultSet(_ columns: [String], _ rows: [RelationalRow], types: [RelationalColumnType]? = nil, summary: String? = nil) -> [RelationalEvent] {
        [.columns(columnList(columns, types: types)), .rows(RelationalRowBatch(rows: rows)), .resultEnded(rowCount: rows.count, summary: summary ?? affectedText(rows.count))]
    }

    /// A count for a statement without a result set: "(n rows affected)".
    static func affected(_ count: Int) -> RelationalEvent {
        .rowsAffected(count, summary: affectedText(count))
    }

    /// An error as SQL Server sends one: a number, a state, a class and a line.
    static func error(_ text: String, number: Int = 50000, state: Int = 1, level: Int = 16, line: Int = 1) -> RelationalMessage {
        RelationalMessage(severity: .error, code: String(number), number: number, state: state, level: level, message: text, line: line)
    }

    /// PRINT output or information.
    static func info(_ text: String, number: Int = 0, line: Int = 1) -> RelationalMessage {
        RelationalMessage(severity: .info, code: String(number), number: number, state: 1, level: 0, message: text, line: line)
    }

    /// A result set of text columns (unless `types` says), with its count, as a scripted run gathers it.
    static func result(_ columns: [String], _ rows: [RelationalRow], types: [RelationalColumnType]? = nil) -> RelationalResult {
        RelationalResult(columns: columnList(columns, types: types), rows: rows, rowsAffected: rows.count, summary: affectedText(rows.count))
    }

    /// "(1 row affected)", "(3 rows affected)".
    static func affectedText(_ count: Int) -> String {
        "(\(count) row\(count == 1 ? "" : "s") affected)"
    }

    private static func columnList(_ names: [String], types: [RelationalColumnType]?) -> [RelationalColumn] {
        names.enumerated().map { index, name in RelationalColumn(name: name, type: types?[index] ?? RelationalTestTypes.nvarchar) }
    }
}
