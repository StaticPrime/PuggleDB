import Foundation

/// Signs in Snowflake sessions for one account with the same sign-in: the first when it connects, then one for each
/// pooled or dedicated connection.
struct SnowflakeSessionOpener: Sendable {
    let signIn: SnowflakeSignIn
    let http: SnowflakeHTTPClient
    /// What a read-only profile's connections refuse, before it's sent; nil for a profile that may write.
    var readOnlyRefusal: (@Sendable (String) -> String?)?
    /// How a console's PUT and GET ask the person for files.
    var files: SnowflakeBoundFileAccess?

    /// A new session, started in the profile's context (as the person typed it, which the first sign-in proved works).
    func signInSession() async throws -> (link: SnowflakeSessionLink, login: SnowflakeLoginResult) {
        let profile = signIn.profile
        let start = SnowflakeSessionContext(database: profile.database, schema: profile.schema, warehouse: profile.warehouse, role: profile.role)
        let login = try await signIn.signIn(over: http, start: start)
        return (SnowflakeSessionLink(http: http, login: login), login)
    }

    /// A connection on a new session; one whose sign-in needs nobody signs in again by itself when its session ends.
    func open() async throws -> SnowflakeClientConnection {
        let (link, login) = try await signInSession()
        let opener = self
        let again: SnowflakeClientConnection.SignInAgain? = signIn.isSilent ? { @Sendable in try await opener.signInSession() } : nil
        return SnowflakeClientConnection(link: link, login: login, signInAgain: again, readOnlyRefusal: readOnlyRefusal, files: files)
    }
}

/// A signed-in Snowflake account as a `SnowflakeSession`: a pool of sessions for short work, lent one at a time and put
/// in the session's context as they're lent, and sessions of their own for consoles and long work.
final class SnowflakeClientSession: SnowflakeSession {
    let profile: SnowflakeProfile
    let kind = DatabaseKind.snowflake
    let dialect: any RelationalDialect
    let serverVersion: String
    let user: String
    let accountName: String
    let defaultDatabase: String
    var isReadOnly: Bool { profile.isReadOnly }
    var serverDescription: String { serverVersion.isEmpty ? "Snowflake" : "Snowflake " + serverVersion }
    /// The TLS version requests go over ("TLS 1.3"); nil before any, or over plain HTTP.
    var tlsVersion: String? { opener.http.lastTLSVersion.value }

    private let opener: SnowflakeSessionOpener
    private let pool: SnowflakeConnectionPool
    /// The context pooled connections are put in, with Snowflake's names for it.
    private let desired: LockedValue<SnowflakeSessionContext>
    /// Connections opened outside the pool, closed with the session.
    private let dedicated = LockedValue<[SnowflakeWeakConnection]>([])
    /// How often idle sessions tell Snowflake they're still wanted, when the profile keeps them alive.
    static let heartbeatInterval: Duration = .seconds(20 * 60)
    private let heartbeatTask = LockedValue<Task<Void, Never>?>(nil)

    /// A session whose first connection, `first`, signed in already.
    init(profile: SnowflakeProfile, opener: SnowflakeSessionOpener, first: SnowflakeClientConnection, serverVersion: String) {
        self.profile = profile
        self.opener = opener
        self.serverVersion = serverVersion
        dialect = SnowflakeDialect(serverVersion: serverVersion)
        user = profile.user
        accountName = profile.accountName
        let context = first.currentContext
        defaultDatabase = context.database.isEmpty ? profile.database : context.database
        desired = LockedValue(context)
        pool = SnowflakeConnectionPool(first: first, limit: opener.signIn.isSilent ? 4 : 1) { try await opener.open() }
        if profile.keepsSessionAlive { startHeartbeat() }
    }

    private func startHeartbeat() {
        let task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.heartbeatInterval)
                guard !Task.isCancelled, let self else { return }
                await self.beat(idleFor: Self.heartbeatInterval / 2)
            }
        }
        heartbeatTask.set(task)
    }

    /// Sends a heartbeat on every open session idle for at least `idle`, pooled and dedicated.
    func beat(idleFor idle: Duration) async {
        let connections = await pool.connections() + dedicated.value.compactMap(\.connection)
        await withTaskGroup(of: Void.self) { group in
            for connection in connections where !connection.isClosed {
                group.addTask {
                    if await ContinuousClock.now - connection.link.lastUsed >= idle { await connection.heartbeat() }
                }
            }
        }
    }

    var context: SnowflakeSessionContext {
        get async { desired.value }
    }

    func setContext(_ context: SnowflakeSessionContext) async throws {
        try await pool.lend { connection in
            try await Self.align(connection, to: context, database: context.database)
            desired.set(connection.currentContext)
        }
    }

    // MARK: Connections

    func databases() async throws -> [RelationalDatabase] {
        let rows = try await pool.lend { connection in
            try await SnowflakeShowCommands.pagedRows("SHOW DATABASES", on: connection)
        }
        return rows.compactMap { row -> RelationalDatabase? in
            guard !row.name.isEmpty else { return nil }
            return RelationalDatabase(name: row.name, owner: row["owner"] ?? "", isSystem: SnowflakeCatalogRows.isSystemDatabase(row), state: row["kind"] ?? "")
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func withConnection<T: Sendable>(to database: String, _ body: @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
        try await pool.lend { connection in
            try await Self.align(connection, to: desired.value, database: database)
            return try await body(connection)
        }
    }

    func openConnection(to database: String) async throws -> any RelationalConnection {
        try await openClientConnection(to: database)
    }

    func openSnowflakeConnection(to database: String) async throws -> any SnowflakeConnection {
        try await openClientConnection(to: database)
    }

    private func openClientConnection(to database: String) async throws -> SnowflakeClientConnection {
        let connection = try await opener.open()
        dedicated.withLock { connections in
            connections.removeAll { $0.connection == nil }
            connections.append(SnowflakeWeakConnection(connection: connection))
        }
        do {
            try await Self.align(connection, to: desired.value, database: database)
        } catch {
            await connection.close()
            throw error
        }
        return connection
    }

    func disconnect() async {
        heartbeatTask.value?.cancel()
        let connections = dedicated.withLock { connections in
            defer { connections = [] }
            return connections.compactMap(\.connection)
        }
        await withTaskGroup(of: Void.self) { group in
            for connection in connections { group.addTask { await connection.close() } }
            group.addTask { await self.pool.close() }
        }
        opener.http.invalidate()
    }

    // MARK: Context

    /// Puts a connection in a context with USE (role, warehouse, database, schema, in that order), changing only what
    /// differs. Names are as Snowflake keeps them. `database`, when it isn't empty, stands in for the context's, and the
    /// context's schema then applies only when it's the context's database. Empty parts are left as they are.
    static func align(_ connection: SnowflakeClientConnection, to context: SnowflakeSessionContext, database: String) async throws {
        if !context.role.isEmpty, context.role != connection.currentContext.role {
            try await connection.use(.role(context.role))
        }
        if !context.warehouse.isEmpty, context.warehouse != connection.currentContext.warehouse {
            try await connection.use(.warehouse(context.warehouse))
        }
        let target = database.isEmpty ? context.database : database
        if !target.isEmpty, target != connection.currentContext.database {
            try await connection.use(.database(target))
        }
        if target == context.database, !context.schema.isEmpty, context.schema != connection.currentContext.schema {
            try await connection.use(.schema(context.schema, database: nil))
        }
    }
}

/// A dedicated connection, held without keeping it open.
struct SnowflakeWeakConnection: Sendable {
    weak var connection: SnowflakeClientConnection?
}

/// Pooled Snowflake sessions: each lent to one caller at a time. It starts with the session that signed in and signs in
/// another only when work waits and there are fewer than `limit`; one given back in a transaction, or closed, is closed
/// and let go (which rolls the transaction back).
actor SnowflakeConnectionPool {
    private var idle: [SnowflakeClientConnection]
    private var lent: [ObjectIdentifier: SnowflakeClientConnection] = [:]
    /// Connections idle, lent or being opened.
    private var count: Int
    private let limit: Int
    private let open: @Sendable () async throws -> SnowflakeClientConnection
    private var waiters: [(id: Int, continuation: CheckedContinuation<SnowflakeClientConnection?, any Error>)] = []
    private var nextWaiter = 0
    private var isClosed = false

    init(first: SnowflakeClientConnection, limit: Int, open: @escaping @Sendable () async throws -> SnowflakeClientConnection) {
        idle = [first]
        count = 1
        self.limit = max(limit, 1)
        self.open = open
    }

    /// Lends a connection to `body` and takes it back afterwards, whatever `body` did.
    func lend<T: Sendable>(_ body: @Sendable (SnowflakeClientConnection) async throws -> T) async throws -> T {
        let connection = try await borrow()
        do {
            let result = try await body(connection)
            giveBack(connection)
            return result
        } catch {
            giveBack(connection)
            throw error
        }
    }

    private func borrow() async throws -> SnowflakeClientConnection {
        guard !isClosed else { throw SnowflakeSessionLink.closedError }
        while let connection = idle.popLast() {
            if connection.isClosed {
                count -= 1
                continue
            }
            lent[ObjectIdentifier(connection)] = connection
            return connection
        }
        if count < limit {
            count += 1
            return try await openOne()
        }
        if let connection = try await wait() {
            lent[ObjectIdentifier(connection)] = connection
            return connection
        }
        // A place came free without a connection: open one in it.
        return try await openOne()
    }

    /// Opens a connection in a place already counted.
    private func openOne() async throws -> SnowflakeClientConnection {
        do {
            let connection = try await open()
            guard !isClosed else {
                await connection.close()
                throw SnowflakeSessionLink.closedError
            }
            lent[ObjectIdentifier(connection)] = connection
            return connection
        } catch {
            freePlace()
            throw error
        }
    }

    /// Waits for a connection given back (nil: a place came free to open one in). Throws `CancellationError` when the
    /// task is cancelled while it waits.
    private func wait() async throws -> SnowflakeClientConnection? {
        nextWaiter += 1
        let id = nextWaiter
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append((id, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: Int) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func giveBack(_ connection: SnowflakeClientConnection) {
        lent[ObjectIdentifier(connection)] = nil
        if isClosed || connection.isClosed || connection.currentTransactionStatus != .idle {
            Task { await connection.close() }
            freePlace()
            return
        }
        if !waiters.isEmpty {
            waiters.removeFirst().continuation.resume(returning: connection)
            lent[ObjectIdentifier(connection)] = connection
        } else {
            idle.append(connection)
        }
    }

    /// A connection's place is free: a waiter opens one in it, else it's uncounted.
    private func freePlace() {
        if !isClosed, !waiters.isEmpty {
            waiters.removeFirst().continuation.resume(returning: nil)
        } else {
            count -= 1
        }
    }

    /// The connections open now, idle and lent.
    func connections() -> [SnowflakeClientConnection] {
        idle + Array(lent.values)
    }

    /// Closes every connection, idle and lent; waiters get the closed session's error.
    func close() async {
        isClosed = true
        let all = idle + Array(lent.values)
        idle = []
        lent = [:]
        for waiter in waiters { waiter.continuation.resume(throwing: SnowflakeSessionLink.closedError) }
        waiters = []
        await withTaskGroup(of: Void.self) { group in
            for connection in all { group.addTask { await connection.close() } }
        }
    }
}
