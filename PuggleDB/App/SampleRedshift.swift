#if DEBUG
import Foundation
import os
import PuggleDBKit

/// A made-up Amazon Redshift cluster (or Serverless workgroup), for the self-test and sample Redshift windows
/// (`-DBWindowKind redshift -DBConnect 1`): its sessions answer Redshift's SQL from memory (`SampleRedshiftData`), so the
/// Kit's catalog reader and explorer tree, and every area's tools, run on it as they would on a cluster. Each connection
/// reaches one database, as Redshift's do: the session's pool keeps one per database, and a console that switches
/// databases opens another. A connection to `unreachableHost` can't be reached, and one signing in with `wrongPassword` is
/// refused, as Redshift refuses it.
nonisolated enum SampleRedshift {
    /// The host a connection can't reach.
    static let unreachableHost = "unreachable.example"
    static let unreachableMessage = "Couldn’t reach \(unreachableHost): the server couldn’t be reached."
    /// The password the made-up cluster refuses.
    static let wrongPassword = "wrong"
    /// The made-up provisioned cluster's endpoint: cluster `pugshop` in us-west-2.
    static let clusterHost = "pugshop.c7xq2ve8lmzk.us-west-2.redshift.amazonaws.com"
    /// The made-up Serverless workgroup's endpoint: workgroup `pugshop` of account 123456789012 in us-west-2.
    static let workgroupHost = "pugshop.123456789012.us-west-2.redshift-serverless.amazonaws.com"
    /// The made-up user every sample connection signs in as.
    static let user = "puggle"

    static var connector: any RelationalConnecting { SampleRedshiftConnector() }

    /// What sample sessions were sent, and the connections they opened.
    static let recorder = SampleRedshiftRecorder()

    /// A connection to the made-up cluster (or, with `.serverless`, the workgroup), signing in with a password as
    /// `puggle`, reaching `database`.
    static func connection(_ name: String = "Pug Shop (Redshift)", deployment: RedshiftDeployment = .provisioned, database: String = "dev",
                           host: String? = nil, readOnly: Bool = false) -> SavedConnection {
        SavedConnection(redshift: RedshiftProfile(name: name, color: .red, deployment: deployment,
                                                  host: host ?? (deployment == .serverless ? workgroupHost : clusterHost), database: database,
                                                  user: user, authentication: .password, isReadOnly: readOnly))
    }
}

/// What sample sessions were sent and opened, for checks ("a console that switched databases opened a connection to
/// `analytics`").
nonisolated final class SampleRedshiftRecorder: Sendable {
    /// A statement and the database of the connection it was sent on.
    struct Sent: Hashable, Sendable {
        var database: String
        var sql: String
    }

    private struct State {
        var sent: [Sent] = []
        var opened: [String] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Every statement since the last `clear()`, in order.
    var sentSQL: [String] { state.withLock { $0.sent.map(\.sql) } }

    /// Every statement since the last `clear()`, with the database it was sent to.
    var sent: [Sent] { state.withLock { $0.sent } }

    /// The database of each connection opened since the last `clear()`, in order: pooled ones and those of their own.
    var openedDatabases: [String] { state.withLock { $0.opened } }

    func record(_ sql: String, in database: String) {
        state.withLock { $0.sent.append(Sent(database: database, sql: sql)) }
    }

    func recordOpened(_ database: String) {
        state.withLock { $0.opened.append(database) }
    }

    func clear() {
        state.withLock { $0 = State() }
    }
}

// MARK: Connecting

/// Signs in to the made-up cluster (after a moment, as Redshift would), unless the host is `unreachableHost` or the
/// password `wrongPassword`.
nonisolated private struct SampleRedshiftConnector: RelationalConnecting {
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
        let host = saved.redshift?.host ?? ""
        progress(ConnectionTestStep(kind: .connecting, outcome: .succeeded, detail: "Reached \(host):\(RedshiftProfile.defaultPort)"))
        progress(ConnectionTestStep(kind: .authenticating, outcome: .succeeded, detail: "Signed in as \(session.user)"))
        progress(ConnectionTestStep(kind: .serverVersion, outcome: .succeeded, detail: session.serverDescription))
        let databases = try await session.databases().map(\.name)
        progress(ConnectionTestStep(kind: .listingDatabases, outcome: .succeeded, detail: "Found \(databases.count) databases."))
        await session.disconnect()
        return RelationalTestResult(serverDescription: session.serverDescription, tlsVersion: "TLS 1.3", databases: databases)
    }

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        try await Task.sleep(for: .milliseconds(60))
        guard let profile = saved.redshift else {
            throw DatabaseError.configuration(message: "“\(saved.displayName)” isn’t an Amazon Redshift connection.")
        }
        guard profile.host != SampleRedshift.unreachableHost else { throw DatabaseError.connection(message: SampleRedshift.unreachableMessage) }
        if secrets.password == SampleRedshift.wrongPassword {
            throw RelationalStatementError(RelationalMessage(severity: .error, code: "28000",
                                                             message: "password authentication failed for user \"\(profile.user)\""))
        }
        if let missing = SampleRedshiftData.missingDatabase(profile.effectiveDatabase) { throw missing }
        return SampleRedshiftSession(profile: profile)
    }
}

/// A signed-in session on the made-up cluster: connections that answer from `SampleRedshiftData`, with Redshift's own
/// dialect, so its catalog reader and explorer read them. Each connection reaches one database.
nonisolated final class SampleRedshiftSession: RedshiftSession {
    let profile: RedshiftProfile
    /// SHOW DATABASES as `databases()` last listed them, handed once to the catalog's database list.
    let catalogDatabaseHandoff = RedshiftCatalogDatabaseHandoff()
    /// The next connection's process ID, as `PG_BACKEND_PID()` gives it.
    private let nextProcessID = OSAllocatedUnfairLock(initialState: Int32(1_073_911_000))

    init(profile: RedshiftProfile) {
        self.profile = profile
    }

    var kind: DatabaseKind { .redshift }
    var dialect: any RelationalDialect { RedshiftDialect(serverVersion: SampleRedshiftData.version, deployment: profile.deployment) }
    var serverDescription: String { "Amazon Redshift " + SampleRedshiftData.version }
    var serverVersion: String { SampleRedshiftData.version }
    var user: String { profile.user }
    var isReadOnly: Bool { profile.isReadOnly }
    var defaultDatabase: String { profile.effectiveDatabase }

    func databases() async throws -> [RelationalDatabase] {
        // What the list read is kept for the explorer's Databases folder, as the client's session keeps SHOW DATABASES.
        catalogDatabaseHandoff.hand(SampleRedshiftData.shownDatabases)
        return SampleRedshiftData.databases.map(\.listed)
    }

    func withConnection<T: Sendable>(to database: String, _ body: @concurrent @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
        try await body(try makeConnection(to: database))
    }

    func openConnection(to database: String) async throws -> any RelationalConnection {
        try await openRedshiftConnection(to: database)
    }

    func openRedshiftConnection(to database: String) async throws -> any RedshiftConnection {
        try makeConnection(to: database)
    }

    /// A connection to a database (the session's own when empty); Redshift's error when there's no such database.
    private func makeConnection(to database: String) throws -> SampleRedshiftConnection {
        let name = database.isEmpty ? profile.effectiveDatabase : database
        if let missing = SampleRedshiftData.missingDatabase(name) { throw missing }
        SampleRedshift.recorder.recordOpened(name)
        let processID = nextProcessID.withLock { id in
            id += 1
            return id
        }
        return SampleRedshiftConnection(state: SampleRedshiftSessionState(database: name, user: profile.user, deployment: profile.deployment,
                                                                          processID: processID))
    }

    func disconnect() async {}
}

/// A connection on the made-up cluster: it answers each statement from `SampleRedshiftData`, follows SET and transactions,
/// and records what it was sent.
nonisolated final class SampleRedshiftConnection: RedshiftConnection {
    let database: String
    let processID: Int32

    private struct State {
        var session: SampleRedshiftSessionState
        var messageHandler: (@Sendable (RelationalMessage) -> Void)?
        var running: Task<Void, Never>?
    }

    private let state: OSAllocatedUnfairLock<State>

    init(state session: SampleRedshiftSessionState) {
        database = session.database
        processID = session.processID
        state = OSAllocatedUnfairLock(initialState: State(session: session))
    }

    var transactionStatus: RelationalTransactionStatus {
        get async { state.withLock { $0.session.transactionStatus } }
    }

    /// What the session is set to now: its search path and other settings.
    var sessionState: SampleRedshiftSessionState {
        state.withLock { $0.session }
    }

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        SampleRedshift.recorder.record(sql, in: database)
        let events = state.withLock { state in
            SampleRedshiftData.answer(to: sql, parameters: parameters, state: &state.session)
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
                        state.withLock { $0.session.transactionStatus = status }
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
