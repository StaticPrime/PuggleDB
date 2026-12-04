import Foundation
import os

/// The pooled connections to one database: at most `maxSize` at once, each lent to one caller at a time. Idle ones are
/// reused, or closed by the session's sweep once they've sat for `idleLimit`; broken ones, and ones given back in a
/// transaction, are closed instead of reused. When every connection is lent, callers wait in line; when the server has no
/// room for another, a caller waits up to `waitLimit` for one another caller has to come back, never for one it holds
/// itself.
actor PGPool {
    let database: String
    let maxSize: Int
    /// How long a caller waits for a connection to come back when the server has no room for another.
    let waitLimit: Duration
    private let open: @Sendable () async throws -> PGClientConnection
    private let clock = ContinuousClock()
    private var idle: [(connection: PGClientConnection, since: ContinuousClock.Instant)] = []
    private var lent: [Int: PGClientConnection] = [:]
    private var opening = 0
    private var waiters: [(id: Int, continuation: CheckedContinuation<PGClientConnection?, any Error>)] = []
    private var nextWaiter = 0
    private var isClosed = false

    init(database: String, maxSize: Int, waitLimit: Duration = .seconds(15), open: @escaping @Sendable () async throws -> PGClientConnection) {
        self.database = database
        self.maxSize = max(maxSize, 1)
        self.waitLimit = waitLimit
        self.open = open
    }

    /// A connection for one caller; hand it back with `checkIn`.
    func checkOut() async throws -> PGClientConnection {
        var deadline: ContinuousClock.Instant?
        while true {
            guard !isClosed else { throw CancellationError() }
            try Task.checkCancellation()
            while let entry = idle.popLast() {
                if entry.connection.isReusable {
                    lent[entry.connection.id] = entry.connection
                    return entry.connection
                }
                entry.connection.closeNow()
            }
            // A caller holding every lent connection (a use inside its own) would wait for itself: it gets one more.
            if lent.count + opening < maxSize || (opening == 0 && !anotherCallerHoldsOne) {
                opening += 1
                let connection: PGClientConnection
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

    /// Takes a connection back: kept for the next caller when it's idle and healthy, closed otherwise.
    func checkIn(_ connection: PGClientConnection) async {
        guard lent.removeValue(forKey: connection.id) != nil else { return }
        await connection.setNoticeHandler(nil)
        await connection.setNotificationHandler(nil)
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

    /// Takes a connection opened outside the pool (the session's first) as an idle one, or closes it when there's no
    /// room.
    func adopt(_ connection: PGClientConnection) async {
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

    /// Whether one of its connections, lent or idle, is open to the server at `place`.
    func hasOpenConnection(to place: String) -> Bool {
        (idle.map(\.connection) + Array(lent.values)).contains { $0.isUsable && $0.place == place }
    }

    // MARK: Waiting

    /// Waits for a connection someone gives back (returned), or for room to open one (nil), until `deadline` when there is
    /// one, after which it throws `failure`.
    private func waitInLine(until deadline: ContinuousClock.Instant? = nil, failure: any Error = CancellationError()) async throws -> PGClientConnection? {
        nextWaiter += 1
        let id = nextWaiter
        var timer: Task<Void, Never>?
        defer { timer?.cancel() }
        let handed = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<PGClientConnection?, any Error>) in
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

    private func popWaiter() -> CheckedContinuation<PGClientConnection?, any Error>? {
        waiters.isEmpty ? nil : waiters.removeFirst().continuation
    }

    /// Room came free: the first in line may open a connection.
    private func wakeWaiter() {
        popWaiter()?.resume(returning: nil)
    }
}

/// A connected PostgreSQL server: pools per database, dedicated connections, the session's server and its tunnel.
final class PGClientSession: PostgresSession {
    /// Pooled connections per database.
    static let poolSize = 4
    /// Idle pooled connections are closed after this long.
    static let idleLimit = Duration.seconds(120)
    /// How often idle connections are looked for.
    static let sweepInterval = Duration.seconds(30)

    let profile: PostgresProfile
    let serverVersion: PGServerVersion
    let user: String
    /// The server the session settled on.
    let host: PostgresHost
    let tlsVersion: String?
    let tunnel: SSHTunnel?
    private let factory: PGConnectionFactory
    private let selector: PGHostSelector
    private let poolSize: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        /// By database name, scalar by scalar: two databases whose names differ only in how an accent is written are two
        /// to PostgreSQL, which a `String` key takes for one.
        var pools: [ScalarName: PGPool] = [:]
        var dedicated: [Int: WeakConnection] = [:]
        var isDisconnected = false
        var sweeper: Task<Void, Never>?
    }

    private struct WeakConnection: @unchecked Sendable {
        weak var connection: PGClientConnection?
    }

    init(profile: PostgresProfile, serverVersion: PGServerVersion, first: PGClientConnection, host: PostgresHost, factory: PGConnectionFactory,
         selector: PGHostSelector, tunnel: SSHTunnel?, poolSize: Int = PGClientSession.poolSize, idleLimit: Duration = PGClientSession.idleLimit,
         sweepInterval: Duration = PGClientSession.sweepInterval) {
        self.profile = profile
        self.serverVersion = serverVersion
        user = first.user
        self.host = host
        tlsVersion = first.tlsVersion
        self.factory = factory
        self.selector = selector
        self.tunnel = tunnel
        self.poolSize = poolSize
        let sweeper = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: sweepInterval)
                guard let self else { return }
                for pool in self.state.withLock({ Array($0.pools.values) }) {
                    await pool.closeIdle(olderThan: idleLimit)
                }
            }
        }
        state.withLock { $0.sweeper = sweeper }
    }

    deinit {
        state.withLock { $0.sweeper }?.cancel()
    }

    /// Puts the session's first connection in its database's pool.
    func adopt(_ connection: PGClientConnection) async {
        guard let pool = try? pool(for: connection.database) else {
            await connection.close()
            return
        }
        await pool.adopt(connection)
    }

    private func makePool(_ database: String) -> PGPool {
        PGPool(database: database, maxSize: poolSize, waitLimit: factory.connectTimeout ?? .seconds(15)) { [weak self] in
            guard let self else { throw CancellationError() }
            var full = false
            do {
                return try await selector.open(database: database, hasOpen: hasOpenConnection, full: { full = true })
            } catch where full {
                throw PoolRoomRefusal(error: error)
            }
        }
    }

    /// Whether any of the session's connections, pooled or of its own, is open to `host`, as far as the client knows (it
    /// hears when the server or the network ends one).
    private func hasOpenConnection(to host: PostgresHost) async -> Bool {
        let (pools, dedicated) = state.withLock { state in (Array(state.pools.values), state.dedicated.values.compactMap(\.connection)) }
        let place = host.displayString
        if dedicated.contains(where: { $0.isUsable && $0.place == place }) { return true }
        for pool in pools where await pool.hasOpenConnection(to: place) { return true }
        return false
    }

    /// The pool for `database`, made on first use.
    private func pool(for database: String) throws -> PGPool {
        let made = makePool(database)
        let pool = state.withLock { state -> PGPool? in
            guard !state.isDisconnected else { return nil }
            if let pool = state.pools[ScalarName(database)] { return pool }
            state.pools[ScalarName(database)] = made
            return made
        }
        guard let pool else { throw CancellationError() }
        return pool
    }

    func databases() async throws -> [PGDatabase] {
        let result = try await query(PGClientSession.databasesSQL, in: profile.initialDatabase)
        return result.rows.compactMap { row in
            guard row.count >= 7, let name = row[0] else { return nil }
            return PGDatabase(
                name: name, owner: row[1] ?? "", encoding: row[2] ?? "", isTemplate: row[3] == "t", allowsConnections: row[4] == "t",
                size: row[5].flatMap { Int64($0) }, comment: row[6]
            )
        }
    }

    /// Every database with its owner, encoding, flags, size (where the user may read it: CONNECT, or
    /// pg_read_all_stats) and comment.
    static let databasesSQL = """
        SELECT d.datname, pg_catalog.pg_get_userbyid(d.datdba), pg_catalog.pg_encoding_to_char(d.encoding), d.datistemplate, d.datallowconn,
               CASE WHEN pg_catalog.has_database_privilege(d.oid, 'CONNECT') OR pg_catalog.pg_has_role('pg_read_all_stats', 'USAGE')
                    THEN pg_catalog.pg_database_size(d.oid) END,
               pg_catalog.shobj_description(d.oid, 'pg_database')
        FROM pg_catalog.pg_database d
        ORDER BY d.datname
        """

    func execute(_ sql: String, parameters: [String?], in database: String, options: PGExecuteOptions) async throws -> [PGResult] {
        try await withConnection(to: database) { connection in
            try await connection.execute(sql, parameters: parameters, options: options)
        }
    }

    func withConnection<T: Sendable>(to database: String, _ body: @Sendable (any PostgresConnection) async throws -> T) async throws -> T {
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

    func openConnection(to database: String) async throws -> any PostgresConnection {
        guard !state.withLock({ $0.isDisconnected }) else { throw CancellationError() }
        let connection = try await selector.open(database: database, hasOpen: hasOpenConnection)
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
        let (pools, dedicated, sweeper) = state.withLock { state -> ([PGPool], [PGClientConnection], Task<Void, Never>?) in
            state.isDisconnected = true
            defer {
                state.pools = [:]
                state.dedicated = [:]
                state.sweeper = nil
            }
            return (Array(state.pools.values), state.dedicated.values.compactMap(\.connection), state.sweeper)
        }
        sweeper?.cancel()
        for pool in pools { await pool.close() }
        for connection in dedicated { await connection.close() }
        await tunnel?.close()
    }

    /// The pools, for tests.
    var pools: [ScalarName: PGPool] { state.withLock { $0.pools } }
}
