#if DEBUG
import Foundation
import os
import PuggleDBKit

/// A made-up Snowflake account, for the self-test and sample Snowflake windows (`-DBWindowKind snowflake -DBConnect 1`):
/// its sessions answer SHOW and DESCRIBE as Snowflake does (`SampleSnowflakeData`), so the real catalog reader and
/// explorer tree run on it, with database SHOP (schema PUBLIC: CUSTOMERS and ORDERS with primary keys, EVENTS without
/// one, the view OPEN_ORDERS), the SNOWFLAKE app database, two warehouses (COMPUTE_WH suspended, REPORTING_WH started),
/// roles and users. A statement that needs a warehouse, in a session without one, gets Snowflake's error 000606. A
/// connection to `unreachableHost` can't be reached.
nonisolated enum SampleSnowflake {
    /// The host a connection can't reach.
    static let unreachableHost = "unreachable.example"
    static let unreachableMessage = "Couldn’t reach \(unreachableHost): the server couldn’t be reached."
    /// The made-up account's identifier.
    static let account = "puggle-shop"

    static var connector: any RelationalConnecting { SampleSnowflakeConnector() }

    /// What sample sessions were sent.
    static let recorder = SampleSnowflakeRecorder()

    /// A connection to the made-up account, signing in with a password as PUGGLE, starting in SHOP.PUBLIC with
    /// `warehouse` (none when empty).
    static func connection(_ name: String = "Pug Shop (Snowflake)", warehouse: String = "COMPUTE_WH", host: String = "", readOnly: Bool = false)
        -> SavedConnection {
        SavedConnection(snowflake: SnowflakeProfile(name: name, color: .blue, account: account, host: host, user: "PUGGLE", authentication: .password,
                                                    role: "SYSADMIN", warehouse: warehouse, database: "SHOP", schema: "PUBLIC", isReadOnly: readOnly))
    }
}

/// The SQL sample sessions were sent, for checks ("the picker sent USE WAREHOUSE").
nonisolated final class SampleSnowflakeRecorder: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [String]())

    /// Every statement since the last `clear()`, in order.
    var sentSQL: [String] { state.withLock { $0 } }

    func record(_ sql: String) {
        state.withLock { $0.append(sql) }
    }

    func clear() {
        state.withLock { $0.removeAll() }
    }
}

// MARK: Connecting

/// Signs in to the made-up account (after a moment, as Snowflake would), unless the host is `unreachableHost`.
nonisolated private struct SampleSnowflakeConnector: RelationalConnecting {
    func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        progress(ConnectionTestStep(kind: .connecting, outcome: .running, detail: ""))
        let session: any RelationalSession
        do {
            session = try await connect(saved, secrets: secrets)
        } catch {
            progress(ConnectionTestStep(kind: .connecting, outcome: .failed, detail: (error as? LocalizedError)?.errorDescription ?? "\(error)"))
            throw error
        }
        progress(ConnectionTestStep(kind: .connecting, outcome: .succeeded, detail: "Reached \(SampleSnowflake.account).snowflakecomputing.com"))
        progress(ConnectionTestStep(kind: .authenticating, outcome: .succeeded, detail: "Signed in as \(session.user)"))
        progress(ConnectionTestStep(kind: .serverVersion, outcome: .succeeded, detail: session.serverDescription))
        let databases = try await session.databases().map(\.name)
        progress(ConnectionTestStep(kind: .listingDatabases, outcome: .succeeded, detail: "Found \(databases.count) databases."))
        await session.disconnect()
        return RelationalTestResult(serverDescription: session.serverDescription, tlsVersion: "TLS 1.3", databases: databases)
    }

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        try await Task.sleep(for: .milliseconds(60))
        guard let profile = saved.snowflake else {
            throw SnowflakeError(.configuration, message: "“\(saved.displayName)” isn’t a Snowflake connection.")
        }
        guard profile.host != SampleSnowflake.unreachableHost else { throw SnowflakeError(.unreachable, message: SampleSnowflake.unreachableMessage) }
        return SampleSnowflakeSession(profile: profile)
    }
}

/// A signed-in session on the made-up account: connections that answer from `SampleSnowflakeData`, with Snowflake's own
/// dialect, so its catalog reader and explorer read them.
nonisolated final class SampleSnowflakeSession: SnowflakeSession {
    let profile: SnowflakeProfile
    /// The context the window's connections are put in (`setContext`).
    private let desired: OSAllocatedUnfairLock<SnowflakeSessionContext>

    init(profile: SnowflakeProfile) {
        self.profile = profile
        desired = OSAllocatedUnfairLock(initialState: SampleSnowflakeData.startingContext(profile))
    }

    var kind: DatabaseKind { .snowflake }
    var dialect: any RelationalDialect { SnowflakeDialect() }
    var serverDescription: String { "Snowflake " + SampleSnowflakeData.version }
    var serverVersion: String { SampleSnowflakeData.version }
    var user: String { profile.user }
    var isReadOnly: Bool { profile.isReadOnly }
    var defaultDatabase: String { desired.withLock { $0.database } }
    var accountName: String { profile.accountName }

    var context: SnowflakeSessionContext {
        get async { desired.withLock { $0 } }
    }

    func setContext(_ context: SnowflakeSessionContext) async throws {
        var changed = desired.withLock { $0 }
        for statement in SampleSnowflakeData.useStatements(from: changed, to: context) {
            SampleSnowflake.recorder.record(statement)
            if let problem = SampleSnowflakeData.use(statement, context: &changed) { throw problem }
        }
        let result = changed
        desired.withLock { $0 = result }
    }

    func databases() async throws -> [RelationalDatabase] {
        SampleSnowflakeData.databases
    }

    func withConnection<T: Sendable>(to database: String, _ body: @concurrent @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
        var context = desired.withLock { $0 }
        if !database.isEmpty { context.database = database }
        return try await body(SampleSnowflakeConnection(database: database, context: context))
    }

    func openConnection(to database: String) async throws -> any RelationalConnection {
        try await openSnowflakeConnection(to: database)
    }

    /// A connection of its own, as a console's: it starts from the profile's context, as a new session does.
    func openSnowflakeConnection(to database: String) async throws -> any SnowflakeConnection {
        var context = SampleSnowflakeData.startingContext(profile)
        if !database.isEmpty { context.database = database }
        return SampleSnowflakeConnection(database: database, context: context)
    }

    func disconnect() async {}
}

/// A connection on the made-up account: it answers each statement from `SampleSnowflakeData`, follows USE and
/// transactions, and records what it was sent.
nonisolated final class SampleSnowflakeConnection: SnowflakeConnection {
    let database: String

    private struct State {
        var context: SnowflakeSessionContext
        var transactionStatus: RelationalTransactionStatus = .idle
        var messageHandler: (@Sendable (RelationalMessage) -> Void)?
        var running: Task<Void, Never>?
        var queries = 0
    }

    private let state: OSAllocatedUnfairLock<State>

    init(database: String, context: SnowflakeSessionContext) {
        self.database = database
        state = OSAllocatedUnfairLock(initialState: State(context: context))
    }

    var transactionStatus: RelationalTransactionStatus {
        get async { state.withLock { $0.transactionStatus } }
    }

    var context: SnowflakeSessionContext {
        get async { state.withLock { $0.context } }
    }

    var lastQueryID: String? {
        get async { state.withLock { $0.queries == 0 ? nil : SampleSnowflakeData.queryID($0.queries) } }
    }

    func use(_ change: SnowflakeContextChange) async throws {
        let statement = SampleSnowflakeData.useStatement(change)
        SampleSnowflake.recorder.record(statement)
        var context = state.withLock { $0.context }
        if let problem = SampleSnowflakeData.use(statement, context: &context) { throw problem }
        let result = context
        state.withLock { $0.context = result }
    }

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        SampleSnowflake.recorder.record(sql)
        let events = state.withLock { state in
            state.queries += 1
            return SampleSnowflakeData.answer(to: sql, parameters: parameters, context: &state.context)
        }
        let (stream, continuation) = AsyncThrowingStream<RelationalEvent, any Error>.makeStream()
        let task = Task { [state] in
            do {
                try await Task.sleep(for: .milliseconds(15))
                var sentRows = 0
                for event in events {
                    try Task.checkCancellation()
                    var sent = event
                    switch event {
                    case .columns:
                        sentRows = 0
                    case .rows(let batch):
                        guard let maxRows = options.maxRows else { break }
                        let room = max(0, maxRows - sentRows)
                        sent = .rows(RelationalRowBatch(rows: Array(batch.rows.prefix(room)), truncatedCells: batch.truncatedCells))
                        sentRows += min(room, batch.rows.count)
                    case .message(let message):
                        state.withLock { $0.messageHandler }?(message)
                    case .transactionStatus(let status):
                        state.withLock { $0.transactionStatus = status }
                    case .resultEnded, .rowsAffected, .returnStatus, .outputParameters, .databaseChanged:
                        break
                    }
                    continuation.yield(sent)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: CancellationError())
            }
        }
        state.withLock { $0.running = task }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    func executeMany(_ sql: String, types: [RelationalColumnType], rows: [RelationalRow]) async throws -> Int {
        SampleSnowflake.recorder.record(sql)
        return rows.count
    }

    func submit(_ sql: String, parameters: [RelationalParameter]) async throws -> String {
        SampleSnowflake.recorder.record(sql)
        return state.withLock { state in
            state.queries += 1
            return SampleSnowflakeData.queryID(state.queries)
        }
    }

    func result(ofQuery queryID: String, options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func cancel() async {
        let running = state.withLock { $0.running }
        running?.cancel()
    }

    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async {
        state.withLock { $0.messageHandler = handler }
    }

    func close() async {
        let running = state.withLock { $0.running }
        running?.cancel()
    }
}
#endif
