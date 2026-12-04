import Foundation
import os

/// The pooled connections to one database: at most `maxSize` at once, each lent to one caller at a time. Every
/// connection signs in to the pool’s database itself, so pools never switch databases (Azure SQL Database can’t). Idle
/// ones are reused (reset first when a caller left them in another database), or closed by the session’s sweep once
/// they’ve sat for its idle limit; broken ones, and ones given back in a transaction or still busy, are closed. When the
/// server has no room for another connection, a caller waits up to `waitLimit` for one another caller has to come back;
/// it never waits for one it holds itself.
actor TDSPool {
    /// The database every connection of the pool signs in to, as the session was first asked for it.
    nonisolated let database: String
    let maxSize: Int
    /// How long a caller waits for a connection to come back when the server has no room for another.
    let waitLimit: Duration
    private let open: @Sendable () async throws -> TDSClientConnection
    private let clock = ContinuousClock()
    private var idle: [(connection: TDSClientConnection, since: ContinuousClock.Instant)] = []
    private var lent: [Int: TDSClientConnection] = [:]
    private var opening = 0
    private var waiters: [(id: Int, continuation: CheckedContinuation<TDSClientConnection?, any Error>)] = []
    private var nextWaiter = 0
    private var isClosed = false

    init(database: String, maxSize: Int, waitLimit: Duration = .seconds(15), open: @escaping @Sendable () async throws -> TDSClientConnection) {
        self.database = database
        self.maxSize = max(maxSize, 1)
        self.waitLimit = waitLimit
        self.open = open
    }

    /// A connection for one caller; hand it back with `checkIn`.
    func checkOut() async throws -> TDSClientConnection {
        var deadline: ContinuousClock.Instant?
        while true {
            guard !isClosed else { throw CancellationError() }
            try Task.checkCancellation()
            while let entry = idle.popLast() {
                guard entry.connection.isReusable else {
                    entry.connection.closeNow()
                    continue
                }
                lent[entry.connection.id] = entry.connection
                if entry.connection.needsReset {
                    do {
                        try await entry.connection.reset()
                    } catch {
                        lent[entry.connection.id] = nil
                        entry.connection.closeNow()
                        continue
                    }
                }
                return entry.connection
            }
            // A caller holding every lent connection (a use inside its own) would wait for itself: it gets one more.
            if lent.count + opening < maxSize || (opening == 0 && !anotherCallerHoldsOne) {
                opening += 1
                let connection: TDSClientConnection
                do {
                    connection = try await open()
                } catch let refusal as PoolRoomRefusal {
                    opening -= 1
                    let limit = deadline ?? clock.now + waitLimit
                    deadline = limit
                    if !idle.isEmpty { continue }
                    guard anotherCallerHoldsOne || opening > 0, clock.now < limit else {
                        wakeWaiter()
                        throw refusal.error
                    }
                    if let handed = try await waitInLine(until: limit, failure: refusal.error) { return handed }
                    continue
                } catch {
                    opening -= 1
                    wakeWaiter()
                    throw error
                }
                opening -= 1
                guard !isClosed, !Task.isCancelled else {
                    await connection.close()
                    wakeWaiter()
                    throw CancellationError()
                }
                lent[connection.id] = connection
                return connection
            }
            if let handed = try await waitInLine() { return handed }
        }
    }

    /// Whether a connection is lent to a caller other than the running task: one that will come back without it.
    private var anotherCallerHoldsOne: Bool {
        lent.values.contains { !PooledConnections.isHeld($0) }
    }

    /// Takes a connection back: kept for the next caller when it’s idle and healthy, closed otherwise.
    func checkIn(_ connection: TDSClientConnection) async {
        guard lent.removeValue(forKey: connection.id) != nil else { return }
        await connection.setMessageHandler(nil)
        guard !isClosed, connection.isReusable else {
            await connection.close()
            wakeWaiter()
            return
        }
        if let waiter = popWaiter() {
            lent[connection.id] = connection
            waiter.resume(returning: connection)
        } else if lent.count + idle.count + opening >= maxSize {
            // One more than the pool holds, opened for a use inside another.
            await connection.close()
        } else {
            idle.append((connection, clock.now))
        }
    }

    /// Takes a connection opened outside the pool (the session’s first) as an idle one, or closes it when there’s no
    /// room.
    func adopt(_ connection: TDSClientConnection) async {
        guard !isClosed, connection.isReusable, lent.count + idle.count + opening < maxSize else {
            await connection.close()
            return
        }
        if let waiter = popWaiter() {
            lent[connection.id] = connection
            waiter.resume(returning: connection)
        } else {
            idle.append((connection, clock.now))
        }
    }

    /// Closes connections idle for longer than `limit`.
    func closeIdle(olderThan limit: Duration) async {
        let now = clock.now
        let stale = idle.filter { $0.since.duration(to: now) > limit }.map(\.connection)
        idle.removeAll { $0.since.duration(to: now) > limit }
        for connection in stale { await connection.close() }
    }

    /// Closes every connection, the lent ones too, and turns away everyone waiting.
    func close() async {
        guard !isClosed else { return }
        isClosed = true
        let connections = idle.map(\.connection) + Array(lent.values)
        idle = []
        lent = [:]
        let line = waiters
        waiters = []
        for waiter in line { waiter.continuation.resume(throwing: CancellationError()) }
        for connection in connections { await connection.close() }
    }

    /// Connections lent and idle, for tests.
    var counts: (lent: Int, idle: Int) { (lent.count, idle.count) }

    /// Whether one of its connections, lent or idle, is open.
    var hasOpenConnection: Bool { lent.values.contains(where: \.isUsable) || idle.contains { $0.connection.isUsable } }

    // MARK: Waiting

    /// Waits for a connection given back (or nil: room to open one), until `deadline` when there is one, after which it
    /// throws `failure`.
    private func waitInLine(until deadline: ContinuousClock.Instant? = nil, failure: any Error = CancellationError()) async throws -> TDSClientConnection? {
        nextWaiter += 1
        let id = nextWaiter
        var timer: Task<Void, Never>?
        defer { timer?.cancel() }
        let handed = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<TDSClientConnection?, any Error>) in
                waiters.append((id, continuation))
                timer = deadline.map { deadline in
                    Task.detached { [weak self] in
                        try? await Task.sleep(until: deadline, clock: .continuous)
                        guard !Task.isCancelled else { return }
                        await self?.leaveLine(id, throwing: failure)
                    }
                }
            }
        } onCancel: {
            Task { await self.leaveLine(id) }
        }
        if Task.isCancelled, let handed {
            await checkIn(handed)
            throw CancellationError()
        }
        return handed
    }

    private func leaveLine(_ id: Int, throwing error: any Error = CancellationError()) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: error)
    }

    private func popWaiter() -> CheckedContinuation<TDSClientConnection?, any Error>? {
        waiters.isEmpty ? nil : waiters.removeFirst().continuation
    }

    private func wakeWaiter() {
        popWaiter()?.resume(returning: nil)
    }
}

/// A connected SQL Server or Azure SQL Database: pools per database, dedicated connections, the server’s facts and the
/// session’s tunnel.
final class TDSClientSession: SQLServerSession {
    /// Pooled connections per database.
    static let poolSize = 4
    /// Idle pooled connections are closed after this long.
    static let idleLimit = Duration.seconds(120)
    /// How often idle connections are looked for.
    static let sweepInterval = Duration.seconds(30)

    let profile: SQLServerProfile
    let server: SQLServerServerInfo
    let dialect: any RelationalDialect
    let tlsVersion: String?
    let tunnel: SSHTunnel?
    let defaultDatabase: String
    private let factory: TDSConnectionFactory
    private let poolSize: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        /// A pool a database, found by its name as the server compares database names (`isSameDatabase`): under a
        /// binary collation two databases whose names differ only in how an accent is written have a pool each, which a
        /// `String` key would take for one.
        var pools: [TDSPool] = []
        var dedicated: [Int: WeakConnection] = [:]
        var isDisconnected = false
        var sweeper: Task<Void, Never>?
    }

    private struct WeakConnection: @unchecked Sendable {
        weak var connection: TDSClientConnection?
    }

    init(profile: SQLServerProfile, server: SQLServerServerInfo, first: TDSClientConnection, factory: TDSConnectionFactory, tunnel: SSHTunnel?,
         poolSize: Int = TDSClientSession.poolSize, idleLimit: Duration = TDSClientSession.idleLimit, sweepInterval: Duration = TDSClientSession.sweepInterval) {
        self.profile = profile
        self.server = server
        dialect = SQLServerDialect(server: server)
        tlsVersion = first.tlsVersion
        self.tunnel = tunnel
        defaultDatabase = first.database
        self.factory = factory
        self.poolSize = poolSize
        let sweeper = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: sweepInterval)
                guard let self else { return }
                for pool in self.state.withLock({ $0.pools }) {
                    await pool.closeIdle(olderThan: idleLimit)
                }
            }
        }
        state.withLock { $0.sweeper = sweeper }
    }

    deinit {
        state.withLock { $0.sweeper }?.cancel()
    }

    var kind: DatabaseKind { profile.kind }
    var serverDescription: String { server.serverDescription }
    var serverVersion: String { server.productVersion }
    var user: String { server.login }
    var isReadOnly: Bool { profile.isReadOnly }

    /// Puts the session’s first connection in its database’s pool.
    func adopt(_ connection: TDSClientConnection) async {
        guard let pool = try? pool(for: connection.database) else {
            await connection.close()
            return
        }
        await pool.adopt(connection)
    }

    /// Opens one more connection. One that can’t be opened while others of the session’s are open isn’t a lost connection
    /// (the server, a logon trigger or the database’s limit of sessions takes no more): what’s open goes on. For a pool,
    /// one the server has no room for is a `PoolRoomRefusal`, so the pool can wait for one of its own to come back.
    private func openOneMore(in database: String?, forPool: Bool = false) async throws -> TDSClientConnection {
        var noRoom = false
        do {
            return try await factory.open(database: database, full: { noRoom = true })
        } catch let error as DatabaseError where error.isConnectionFailure {
            guard await hasOpenConnection else { throw error }
            let refusal = DatabaseError.configuration(message: error.errorDescription ?? "")
            if forPool, noRoom { throw PoolRoomRefusal(error: refusal) }
            throw refusal
        } catch where forPool && noRoom {
            throw PoolRoomRefusal(error: error)
        }
    }

    /// Whether any of the session’s connections, pooled or of its own, is open as far as the client knows (it hears when
    /// the server or the network ends one).
    private var hasOpenConnection: Bool {
        get async {
            let (pools, dedicated) = state.withLock { state in (state.pools, state.dedicated.values.compactMap(\.connection)) }
            if dedicated.contains(where: \.isUsable) { return true }
            for pool in pools where await pool.hasOpenConnection { return true }
            return false
        }
    }

    /// The pool for `database`, made on first use: the one for a name the server takes for the same database.
    private func pool(for database: String) throws -> TDSPool {
        let made = TDSPool(database: database, maxSize: poolSize, waitLimit: factory.connectTimeout ?? .seconds(15)) { [weak self] in
            guard let self else { throw CancellationError() }
            return try await openOneMore(in: database, forPool: true)
        }
        let kind = self.kind, dialect = self.dialect
        let pool = state.withLock { state -> TDSPool? in
            guard !state.isDisconnected else { return nil }
            if let pool = state.pools.first(where: { Self.isSameDatabase($0.database, database, kind: kind, dialect: dialect) }) { return pool }
            state.pools.append(made)
            return made
        }
        guard let pool else { throw CancellationError() }
        return pool
    }

    /// Whether two names are one database to the server, by its collation (`RelationalDatabaseNames.areSame`), never
    /// taking two it keeps apart for one: spaces at the end ignored, and capitals and small letters, kana and widths
    /// alike unless its flags or its family’s sort tell them apart (Czech’s “cH” and “ch”), accents too under `_AI`
    /// but only in Latin1_General’s family; under a binary one (`_BIN`, `_BIN2`), only names written alike scalar by
    /// scalar.
    static func isSameDatabase(_ one: String, _ other: String, kind: DatabaseKind, dialect: any RelationalDialect) -> Bool {
        RelationalDatabaseNames.areSame(one, other, kind: kind, dialect: dialect)
    }

    func withConnection<T: Sendable>(to database: String, _ body: @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
        try await withClientConnection(to: database, body)
    }

    /// Runs SQL on a pooled connection to `database` and gathers what it returned. A batch the server chose as a
    /// deadlock’s victim runs again when that can’t do anything twice (`SQLServerDeadlockRetry`), as SQL Server advises.
    func execute(_ sql: String, parameters: [RelationalParameter], in database: String, options: RelationalExecuteOptions) async throws -> [RelationalResult] {
        try await SQLServerDeadlockRetry.retrying(sql) {
            try await withConnection(to: database) { connection in
                try await connection.execute(sql, parameters: parameters, options: options)
            }
        }
    }

    private func withClientConnection<T: Sendable>(to database: String, _ body: @Sendable (TDSClientConnection) async throws -> T) async throws -> T {
        let pool = try pool(for: database)
        let connection = try await pool.checkOut()
        do {
            let value = try await PooledConnections.holding(connection) { try await body(connection) }
            await pool.checkIn(connection)
            return value
        } catch {
            await pool.checkIn(connection)
            throw error
        }
    }

    func openConnection(to database: String) async throws -> any RelationalConnection {
        try await openConnection(database: database)
    }

    func openConnection(database: String?) async throws -> any SQLServerConnection {
        guard !state.withLock({ $0.isDisconnected }) else { throw CancellationError() }
        let connection = try await openOneMore(in: database.flatMap { $0.isEmpty ? nil : $0 })
        let kept = state.withLock { state -> Bool in
            guard !state.isDisconnected else { return false }
            state.dedicated = state.dedicated.filter { $0.value.connection != nil }
            state.dedicated[connection.id] = WeakConnection(connection: connection)
            return true
        }
        guard kept else {
            await connection.close()
            throw CancellationError()
        }
        return connection
    }

    func disconnect() async {
        let (pools, dedicated, sweeper) = state.withLock { state -> ([TDSPool], [TDSClientConnection], Task<Void, Never>?) in
            state.isDisconnected = true
            defer {
                state.pools = []
                state.dedicated = [:]
                state.sweeper = nil
            }
            return (state.pools, state.dedicated.values.compactMap(\.connection), state.sweeper)
        }
        sweeper?.cancel()
        for pool in pools { await pool.close() }
        for connection in dedicated { await connection.close() }
        await tunnel?.close()
    }

    /// The pools, for tests.
    var pools: [TDSPool] { state.withLock { $0.pools } }

    // MARK: Databases

    func databases() async throws -> [RelationalDatabase] {
        let result: RelationalResult
        if server.isAzureSQLDatabase {
            // master lists every database on the logical server; a login without access to it sees its own.
            do {
                result = try await internalQuery(Self.azureDatabasesSQL, in: "master")
            } catch {
                result = try await internalQuery(Self.azureDatabasesSQL, in: defaultDatabase)
            }
        } else {
            result = try await internalQuery(Self.databasesSQL, in: defaultDatabase)
        }
        return result.rows.compactMap { row in
            guard let name = result.value("name", in: row) else { return nil }
            return RelationalDatabase(
                name: name, owner: result.value("owner", in: row) ?? "", isSystem: result.value("is_system", in: row) == "1",
                allowsConnections: result.value("allows_connections", in: row) == "1", state: result.value("state", in: row) ?? "",
                sizeBytes: result.value("size_bytes", in: row).flatMap { Int64($0) }
            )
        }
    }

    /// PuggleDB’s own query on a pooled connection, never refused on a read-only connection. A read chosen as a
    /// deadlock’s victim (catalog views take locks that a database being created or dropped holds) is tried again.
    private func internalQuery(_ sql: String, in database: String) async throws -> RelationalResult {
        var attempt = 1
        while true {
            do {
                return try await withClientConnection(to: database) { connection in
                    try await connection.runInternal(sql).last(where: \.hasResultSet) ?? RelationalResult()
                }
            } catch let error as SQLServerError where error.number == Self.deadlockVictim && attempt < Self.deadlockAttempts {
                attempt += 1
                try await Task.sleep(for: .milliseconds(100 * attempt))
            }
        }
    }

    /// SQL Server’s error for a statement chosen as a deadlock’s victim, and how many times a read is tried.
    static let deadlockVictim = 1205
    static let deadlockAttempts = 4

    /// Every database with its owner, state, whether the login may open it, and its size where the login may see its
    /// files.
    static let databasesSQL = """
        SELECT d.name, SUSER_SNAME(d.owner_sid) AS owner,
               CASE WHEN d.database_id <= 4 THEN 1 ELSE 0 END AS is_system,
               CASE WHEN d.state = 0 AND HAS_DBACCESS(d.name) = 1 THEN 1 ELSE 0 END AS allows_connections,
               d.state_desc AS state,
               f.pages * 8192 AS size_bytes
        FROM sys.databases AS d
        LEFT JOIN (SELECT database_id, SUM(CAST(size AS bigint)) AS pages FROM sys.master_files GROUP BY database_id) AS f
            ON f.database_id = d.database_id
        ORDER BY d.name
        """

    /// Azure SQL Database’s list: no files to size, and only master is the system’s.
    static let azureDatabasesSQL = """
        SELECT d.name, SUSER_SNAME(d.owner_sid) AS owner,
               CASE WHEN d.name = N'master' THEN 1 ELSE 0 END AS is_system,
               CASE WHEN d.state = 0 THEN 1 ELSE 0 END AS allows_connections,
               d.state_desc AS state,
               CAST(NULL AS bigint) AS size_bytes
        FROM sys.databases AS d
        ORDER BY d.name
        """

    // MARK: The server

    /// What the server says about itself, asked on a connection that has just signed in.
    static func serverInfo(_ connection: TDSClientConnection, profile: SQLServerProfile) async throws -> SQLServerServerInfo {
        let result = try await connection.runInternal(serverInfoSQL).last(where: \.hasResultSet)
        let row = result?.rows.first ?? []
        func value(_ name: String) -> String? { result?.value(name, in: row).flatMap { $0.isEmpty ? nil : $0 } }
        let ack = connection.login.loginAck
        let version = value("product_version") ?? ack.map { "\($0.majorVersion).\($0.minorVersion).\($0.build)" } ?? ""
        let major = Int(version.split(separator: ".").first ?? "") ?? ack?.majorVersion ?? 0
        let user: String = if case .sqlLogin(let name) = profile.authentication { name } else { "" }
        return SQLServerServerInfo(
            serverName: value("server_name") ?? profile.host, instanceName: value("instance_name"), productVersion: version, majorVersion: major,
            productLevel: value("product_level") ?? "", updateLevel: value("update_level"), edition: value("edition") ?? "",
            engineEdition: SQLServerEngineEdition(rawValue: Int(value("engine_edition") ?? "") ?? 3), collation: value("collation") ?? "",
            login: value("login") ?? user,
            defaultDatabase: profile.database.isEmpty ? connection.database : value("default_database") ?? connection.database,
            tdsVersion: connection.tdsVersion, isEncrypted: connection.tlsVersion != nil, hostPlatform: value("host_platform") ?? "Windows"
        )
    }

    /// The server’s identity, version and edition, the login, and the login’s default database (asked through
    /// sys.server_principals everywhere but Azure SQL Database, Synapse and Fabric, which have no such login).
    static let serverInfoSQL = """
        DECLARE @default sysname = NULL;
        IF CAST(SERVERPROPERTY('EngineEdition') AS int) NOT IN (5, 6, 11, 12)
            EXEC sys.sp_executesql N'SELECT @d = default_database_name FROM sys.server_principals WHERE sid = SUSER_SID()', N'@d sysname OUTPUT', @d = @default OUTPUT;
        SELECT CAST(SERVERPROPERTY('ServerName') AS nvarchar(256)) AS server_name,
               CAST(SERVERPROPERTY('InstanceName') AS nvarchar(256)) AS instance_name,
               CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(128)) AS product_version,
               CAST(SERVERPROPERTY('ProductLevel') AS nvarchar(128)) AS product_level,
               CAST(SERVERPROPERTY('ProductUpdateLevel') AS nvarchar(128)) AS update_level,
               CAST(SERVERPROPERTY('Edition') AS nvarchar(128)) AS edition,
               CAST(SERVERPROPERTY('EngineEdition') AS int) AS engine_edition,
               CAST(SERVERPROPERTY('Collation') AS nvarchar(128)) AS collation,
               SUSER_SNAME() AS login,
               @default AS default_database,
               CASE WHEN @@VERSION LIKE N'%Linux%' THEN N'Linux' ELSE N'Windows' END AS host_platform;
        """
}
