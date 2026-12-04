import Foundation
import os

/// The pooled connections to one database (or to none, for the "" pool): at most `maxSize` at once, each lent to one
/// caller at a time. Every connection signs in to the pool’s database itself. Idle ones are reused (put back in the
/// pool’s database first when a caller left them in another), or closed by the session’s sweep once they’ve sat for its
/// idle limit; broken ones, ones given back in a transaction or still busy, and ones that can’t go back to the pool’s
/// database are closed. When the server has no room for another connection, a caller waits up to `waitLimit` for one
/// another caller has to come back; it never waits for one it holds itself.
actor MySQLPool {
    let database: String
    let maxSize: Int
    /// How long a caller waits for a connection to come back when the server has no room for another.
    let waitLimit: Duration
    private let open: @Sendable () async throws -> MySQLClientConnection
    private let clock = ContinuousClock()
    private var idle: [(connection: MySQLClientConnection, since: ContinuousClock.Instant)] = []
    private var lent: [Int: MySQLClientConnection] = [:]
    private var opening = 0
    private var waiters: [(id: Int, continuation: CheckedContinuation<MySQLClientConnection?, any Error>)] = []
    private var nextWaiter = 0
    private var isClosed = false

    init(database: String, maxSize: Int, waitLimit: Duration = .seconds(MySQLProfile.defaultConnectTimeoutSeconds),
         open: @escaping @Sendable () async throws -> MySQLClientConnection) {
        self.database = database
        self.maxSize = max(maxSize, 1)
        self.waitLimit = waitLimit
        self.open = open
    }

    /// A connection for one caller; hand it back with `checkIn`.
    func checkOut() async throws -> MySQLClientConnection {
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
                // Scalar by scalar: `é` and `e` with U+0301 are two databases to MySQL, one to Swift’s `!=`.
                if !ScalarName.same(entry.connection.currentDatabaseNow, database) {
                    do {
                        guard !database.isEmpty else { throw CancellationError() }
                        try await entry.connection.selectDatabase(database)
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
                let connection: MySQLClientConnection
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
    func checkIn(_ connection: MySQLClientConnection) async {
        guard lent.removeValue(forKey: connection.id) != nil else { return }
        await connection.setMessageHandler(nil)
        await connection.setLocalFileProvider(nil)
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

    /// Takes back a connection whose borrower was cancelled, which couldn’t run the statements that put the session back as
    /// it was: it’s reset first, without the borrower waiting for it.
    func checkInAfterReset(_ connection: MySQLClientConnection) {
        Task {
            if connection.isReusable {
                do { try await connection.reset() } catch { connection.closeNow() }
            }
            await checkIn(connection)
        }
    }

    /// Takes a connection opened outside the pool (the session’s first) as an idle one, or closes it when there’s no
    /// room.
    func adopt(_ connection: MySQLClientConnection) async {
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

    /// Closes every idle connection and keeps lent ones from coming back: after a failover they may reach the old
    /// writer, so new ones are opened (with fresh DNS) as they’re needed.
    func drop() async {
        let stale = idle.map(\.connection)
        idle = []
        for connection in lent.values { connection.retire() }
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
        // All at once: each stops what it runs on the server first.
        await withTaskGroup(of: Void.self) { group in
            for connection in connections { group.addTask { await connection.close() } }
        }
    }

    /// Whether a lent connection runs a statement.
    var isRunning: Bool { lent.values.contains(where: \.isRunning) }

    /// Connections lent and idle, for tests.
    var counts: (lent: Int, idle: Int) { (lent.count, idle.count) }

    /// The server’s IDs of the connections it has open, lent or idle.
    var connectionIDs: [UInt32] { (idle.map(\.connection) + Array(lent.values)).filter(\.isUsable).map(\.connectionID) }

    // MARK: Waiting

    /// Waits for a connection given back (or nil: room to open one), until `deadline` when there is one, after which it
    /// throws `failure`.
    private func waitInLine(until deadline: ContinuousClock.Instant? = nil, failure: any Error = CancellationError()) async throws -> MySQLClientConnection? {
        nextWaiter += 1
        let id = nextWaiter
        var timer: Task<Void, Never>?
        defer { timer?.cancel() }
        let handed = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MySQLClientConnection?, any Error>) in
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

    private func popWaiter() -> CheckedContinuation<MySQLClientConnection?, any Error>? {
        waiters.isEmpty ? nil : waiters.removeFirst().continuation
    }

    private func wakeWaiter() {
        popWaiter()?.resume(returning: nil)
    }
}

/// A connected MySQL or Amazon Aurora MySQL server: pools per database, dedicated connections, the server’s facts,
/// Aurora’s instance and topology, and the session’s tunnel.
///
/// After a failover (a lost connection, or a write refused as read-only on a connection meant for the writer) the
/// pools are dropped, so the next use opens new connections through the endpoint, which then reaches the new writer.
final class MySQLClientSession: MySQLSession {
    /// Pooled connections per database.
    static let poolSize = 4
    /// Idle pooled connections are closed after this long.
    static let idleLimit = Duration.seconds(120)
    /// How often idle connections are looked for.
    static let sweepInterval = Duration.seconds(30)

    let profile: MySQLProfile
    let server: MySQLServerInfo
    let dialect: any RelationalDialect
    /// "TLS 1.3", or nil without TLS.
    let tlsVersion: String?
    let tunnel: SSHTunnel?
    let defaultDatabase: String
    let user: String
    /// Whether a read-only refusal on this session’s connections means a failover: it reached a writer when it
    /// connected, through an endpoint meant for the writer.
    let expectsWriter: Bool
    private let factory: MySQLConnectionFactory
    private let poolSize: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        /// By database name, scalar by scalar: two databases whose names differ only in how an accent is written are two
        /// to MySQL, which a `String` key takes for one.
        var pools: [ScalarName: MySQLPool] = [:]
        var dedicated: [Int: WeakConnection] = [:]
        var isDisconnected = false
        /// The disconnect, once it has been asked for: everyone who asks again waits for it too.
        var disconnecting: Task<Void, Never>?
        var sweeper: Task<Void, Never>?
        var aurora: AuroraInstanceInfo?
        var auroraRead = false
        var failovers = 0
        /// Who hears the session’s events (`setEventHandler`).
        var events: (@Sendable (MySQLSessionEvent) -> Void)?
        /// The later connections opened so far, numbering their events.
        var openings = 0
    }

    private struct WeakConnection: @unchecked Sendable {
        weak var connection: MySQLClientConnection?
    }

    init(profile: MySQLProfile, server: MySQLServerInfo, user: String, first: MySQLClientConnection, factory: MySQLConnectionFactory, tunnel: SSHTunnel?,
         aurora: AuroraInstanceInfo?, poolSize: Int = MySQLClientSession.poolSize, idleLimit: Duration = MySQLClientSession.idleLimit,
         sweepInterval: Duration = MySQLClientSession.sweepInterval) {
        self.profile = profile
        self.server = server
        self.user = user
        dialect = MySQLDialect(server: server)
        tlsVersion = first.tlsVersion
        self.tunnel = tunnel
        defaultDatabase = profile.database.trimmingCharacters(in: .whitespaces)
        self.factory = factory
        self.poolSize = poolSize
        expectsWriter = Self.expectsWriter(profile: profile, server: server)
        state.withLock { state in
            state.aurora = aurora
            state.auroraRead = aurora != nil
        }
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
        MySQLLiveSessions.add(self)
        let expectsWriter = expectsWriter
        let watchesFailovers = server.isAurora || profile.kind == .auroraMySQL
        factory.watch.set(MySQLFailoverWatch(sign: { [weak self] sign in
            guard watchesFailovers else { return }
            self?.noteFailover(sign)
        }, expectsWriter: expectsWriter))
    }

    deinit {
        state.withLock { $0.sweeper }?.cancel()
    }

    /// A read-only refusal is a failover’s sign when the session reached a writer through the cluster endpoint, an
    /// instance’s, or a host typed in; through the reader or a custom endpoint it only means a reader answered.
    static func expectsWriter(profile: MySQLProfile, server: MySQLServerInfo) -> Bool {
        guard !server.innoDBReadOnly, !server.readOnly else { return false }
        switch profile.aws?.endpoint ?? .manual {
        case .writer, .instance, .manual: return true
        case .reader, .custom: return false
        }
    }

    var kind: DatabaseKind { profile.kind }
    var serverDescription: String { server.serverDescription }
    var serverVersion: String { server.version.description }
    var isReadOnly: Bool { profile.isReadOnly }

    /// How many times the session dropped its pools after a failover’s sign, for tests and the status line.
    var failoverCount: Int { state.withLock { $0.failovers } }

    // MARK: Aurora

    var aurora: AuroraInstanceInfo? {
        get async {
            guard server.isAurora else { return nil }
            if state.withLock({ $0.auroraRead }) { return state.withLock { $0.aurora } }
            try? await refreshAurora()
            return state.withLock { $0.aurora }
        }
    }

    func refreshAurora() async throws {
        guard server.isAurora else { return }
        let info = try await withClientConnection(to: defaultDatabase) { connection in
            try await AuroraTopologyReader().info(on: connection)
        }
        state.withLock { state in
            state.aurora = info
            state.auroraRead = true
        }
    }

    /// Drops the pools after a failover’s sign, and tells the event handler; new connections then go through the
    /// endpoint again.
    private func noteFailover(_ sign: MySQLFailoverSign) {
        let (pools, events) = state.withLock { state -> ([MySQLPool], (@Sendable (MySQLSessionEvent) -> Void)?) in
            guard !state.isDisconnected else { return ([], nil) }
            state.failovers += 1
            state.auroraRead = false
            return (Array(state.pools.values), state.events)
        }
        events?(.failoverSign(readOnly: sign == .readOnlyWriter))
        guard !pools.isEmpty else { return }
        Task {
            for pool in pools { await pool.drop() }
        }
    }

    // MARK: Pools

    /// Puts the session’s first connection in its database’s pool.
    func adopt(_ connection: MySQLClientConnection) async {
        guard let pool = try? pool(for: connection.database) else {
            await connection.close()
            return
        }
        await pool.adopt(connection)
    }

    // MARK: Signing in

    func usePassword(_ password: String) {
        factory.signIn.usePassword(password)
    }

    // MARK: Events

    func setEventHandler(_ handler: (@Sendable (MySQLSessionEvent) -> Void)?) {
        state.withLock { $0.events = handler }
    }

    /// Opens one of the session’s later connections, telling the event handler (when there is one) how it goes. When the
    /// password has expired since the session connected, its sentence says to connect again, which asks for a new one.
    /// `refused` hears the server’s error when it refuses the connection.
    private static func openTelling(_ factory: MySQLConnectionFactory, database: String?, state: OSAllocatedUnfairLock<State>,
                                    refused: (MySQLServerError) -> Void = { _ in }) async throws -> MySQLClientConnection {
        let (id, events) = state.withLock { state -> (Int, (@Sendable (MySQLSessionEvent) -> Void)?) in
            state.openings += 1
            return (state.openings, state.events)
        }
        defer { events?(.opened(id: id)) }
        var progress: (@Sendable (MySQLConnectProgress) -> Void)?
        if let events { progress = { events(.opening(id: id, $0)) } }
        do {
            return try await factory.open(database: database, progress: progress, refused: refused)
        } catch let expired as MySQLPasswordExpired where expired.canChange {
            throw DatabaseError.configuration(message: "The password for \(expired.user) on \(expired.server) has expired. Disconnect, then connect again to choose a new one.")
        }
    }

    /// Opens one more connection. One that can’t be opened while others of the session’s are open isn’t a lost connection
    /// (the server takes no more, or the account may have no more): what’s open goes on. For a pool, one the server has no
    /// room for is a `PoolRoomRefusal`, so the pool can wait for one of its own to come back.
    private func openOneMore(in database: String, forPool: Bool = false) async throws -> MySQLClientConnection {
        var noRoom = false
        do {
            return try await Self.openTelling(factory, database: database, state: state, refused: { noRoom = MySQLSignInWords.isNoRoom($0) })
        } catch let error as DatabaseError where error.isConnectionFailure {
            guard await !openConnectionIDs.isEmpty else { throw error }
            let refusal = DatabaseError.configuration(message: error.errorDescription ?? "")
            if forPool, noRoom { throw PoolRoomRefusal(error: refusal) }
            throw refusal
        }
    }

    /// The pool for `database` ("" for none), made on first use.
    private func pool(for database: String) throws -> MySQLPool {
        let made = MySQLPool(database: database, maxSize: poolSize,
                             waitLimit: factory.connectTimeout ?? .seconds(MySQLProfile.defaultConnectTimeoutSeconds)) { [weak self] in
            guard let self else { throw CancellationError() }
            return try await openOneMore(in: database, forPool: true)
        }
        let pool = state.withLock { state -> MySQLPool? in
            guard !state.isDisconnected else { return nil }
            if let pool = state.pools[ScalarName(database)] { return pool }
            state.pools[ScalarName(database)] = made
            return made
        }
        guard let pool else { throw CancellationError() }
        return pool
    }

    func withConnection<T: Sendable>(to database: String, _ body: @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
        try await withClientConnection(to: database, body)
    }

    private func withClientConnection<T: Sendable>(to database: String, _ body: @Sendable (MySQLClientConnection) async throws -> T) async throws -> T {
        let pool = try pool(for: database.trimmingCharacters(in: .whitespaces))
        let connection = try await pool.checkOut()
        do {
            let value = try await PooledConnections.holding(connection) { try await body(connection) }
            await Self.giveBack(connection, to: pool)
            return value
        } catch {
            await Self.giveBack(connection, to: pool)
            throw error
        }
    }

    private static func giveBack(_ connection: MySQLClientConnection, to pool: MySQLPool) async {
        if Task.isCancelled { await pool.checkInAfterReset(connection) } else { await pool.checkIn(connection) }
    }

    func openConnection(to database: String) async throws -> any RelationalConnection {
        try await openConnection(database: database)
    }

    func openConnection(database: String?) async throws -> any MySQLConnection {
        guard !state.withLock({ $0.isDisconnected }) else { throw CancellationError() }
        let name = (database ?? defaultDatabase).trimmingCharacters(in: .whitespaces)
        let connection = try await openOneMore(in: name)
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

    var openConnectionIDs: Set<UInt32> {
        get async {
            let (pools, dedicated) = state.withLock { state in (Array(state.pools.values), state.dedicated.values.compactMap(\.connection)) }
            var ids = Set(dedicated.filter(\.isUsable).map(\.connectionID))
            for pool in pools { ids.formUnion(await pool.connectionIDs) }
            return ids
        }
    }

    func disconnect() async {
        let disconnecting = state.withLock { state -> Task<Void, Never> in
            if let disconnecting = state.disconnecting { return disconnecting }
            state.isDisconnected = true
            let pools = Array(state.pools.values)
            let dedicated = state.dedicated.values.compactMap(\.connection)
            state.sweeper?.cancel()
            state.pools = [:]
            state.dedicated = [:]
            state.sweeper = nil
            let tunnel = tunnel
            let disconnecting = Task {
                // All at once: each stops what it runs on the server first, which goes through the tunnel too.
                await withTaskGroup(of: Void.self) { group in
                    for pool in pools { group.addTask { await pool.close() } }
                    for connection in dedicated { group.addTask { await connection.close() } }
                }
                await tunnel?.close()
            }
            state.disconnecting = disconnecting
            return disconnecting
        }
        await disconnecting.value
    }

    /// Whether one of its connections runs a statement, or a disconnect is stopping one.
    var isRunning: Bool {
        get async {
            let (pools, dedicated, isDisconnecting) = state.withLock { state in
                (Array(state.pools.values), state.dedicated.values.compactMap(\.connection), state.disconnecting != nil)
            }
            if isDisconnecting || dedicated.contains(where: \.isRunning) { return true }
            for pool in pools where await pool.isRunning { return true }
            return false
        }
    }

    /// The pools, for tests.
    var pools: [ScalarName: MySQLPool] { state.withLock { $0.pools } }

    // MARK: Databases

    func databases() async throws -> [RelationalDatabase] {
        let result = try await withClientConnection(to: defaultDatabase) { connection in
            try await connection.runInternal(Self.databasesSQL).last(where: \.hasResultSet) ?? RelationalResult()
        }
        return result.rows.compactMap { row in
            guard let name = row.first ?? nil else { return nil }
            return RelationalDatabase(name: name, isSystem: Self.systemDatabases.contains(name.lowercased()),
                                      sizeBytes: row.count > 1 ? row[1].flatMap { Int64($0) } : nil)
        }
    }

    /// The databases MySQL keeps for itself.
    static let systemDatabases: Set<String> = ["information_schema", "mysql", "performance_schema", "sys"]

    /// Every database the account can see, with the bytes its tables take (from the statistics MySQL keeps), by name.
    static let databasesSQL = """
        SELECT s.SCHEMA_NAME, t.size_bytes
        FROM information_schema.SCHEMATA AS s
        LEFT JOIN (SELECT TABLE_SCHEMA, SUM(DATA_LENGTH + INDEX_LENGTH) AS size_bytes FROM information_schema.TABLES GROUP BY TABLE_SCHEMA) AS t
            ON t.TABLE_SCHEMA = s.SCHEMA_NAME
        ORDER BY s.SCHEMA_NAME
        """
}

// MARK: Quitting

/// The process’s live sessions, held weakly, so the app can stop what they run as it quits.
enum MySQLLiveSessions {
    private struct WeakSession: @unchecked Sendable {
        weak var session: MySQLClientSession?
    }

    private static let sessions = OSAllocatedUnfairLock<[WeakSession]>(initialState: [])

    static func add(_ session: MySQLClientSession) {
        sessions.withLock { sessions in
            sessions.removeAll { $0.session == nil }
            sessions.append(WeakSession(session: session))
        }
    }

    static var all: [MySQLClientSession] { sessions.withLock { $0.compactMap(\.session) } }
}

extension MySQLConnector {
    /// Stops what MySQL sessions still run on their servers, as the app quits: disconnects the ones with a statement running,
    /// which stops it first (it would otherwise run on there, and commit), and waits for that, at most `limit`. Returns at
    /// once when nothing runs. It blocks the calling thread, and needs nothing of the main thread.
    public static func stopRunningStatements(within limit: Duration) {
        stopRunningStatements(of: MySQLLiveSessions.all, within: limit)
    }

    static func stopRunningStatements(of sessions: [MySQLClientSession], within limit: Duration) {
        guard !sessions.isEmpty else { return }
        let stopped = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await withTaskGroup(of: Void.self) { group in
                for session in sessions {
                    group.addTask { if await session.isRunning { await session.disconnect() } }
                }
            }
            stopped.signal()
        }
        _ = stopped.wait(timeout: .now() + limit.inSeconds)
    }
}

// MARK: The server’s facts

/// Reads what a server says about itself, once per session, on its first connection.
enum MySQLServerFacts {
    /// The variables `MySQLServerInfo` needs, in one query.
    static let factsSQL = """
        SELECT @@version, @@version_comment, @@hostname, @@sql_mode, @@lower_case_table_names, @@time_zone, @@system_time_zone, CURRENT_USER(), \
        @@character_set_connection, @@collation_connection, @@read_only, @@super_read_only, @@innodb_read_only, @@require_secure_transport, \
        @@local_infile, @@performance_schema, @@basedir, @@datadir
        """

    /// The same facts from servers that lack some of those variables (MariaDB, old versions): `SHOW VARIABLES` leaves
    /// out the ones a server doesn’t have.
    static let fallbackSQL = """
        SHOW SESSION VARIABLES WHERE Variable_name IN ('version', 'version_comment', 'hostname', 'sql_mode', 'lower_case_table_names', 'time_zone', \
        'system_time_zone', 'character_set_connection', 'collation_connection', 'read_only', 'super_read_only', 'innodb_read_only', \
        'require_secure_transport', 'local_infile', 'performance_schema', 'basedir', 'datadir')
        """

    /// Aurora’s version; a server that isn’t Aurora has no such variable, so it answers with no rows. (Selecting it would
    /// fail there, and show among the connection’s statements as an error.)
    static let auroraSQL = "SHOW VARIABLES LIKE 'aurora_version'"

    /// The server’s facts, from the connection’s greeting and two queries, each within `timeout`.
    static func read(on connection: MySQLClientConnection, timeout: Duration? = nil) async throws -> MySQLServerInfo {
        var values: [String: String] = [:]
        var currentUser = ""
        let options = RelationalExecuteOptions(timeout: timeout)
        do {
            let result = try await connection.runInternal(factsSQL, options: options).last(where: \.hasResultSet)
            let names = ["version", "version_comment", "hostname", "sql_mode", "lower_case_table_names", "time_zone", "system_time_zone", "current_user",
                         "character_set_connection", "collation_connection", "read_only", "super_read_only", "innodb_read_only",
                         "require_secure_transport", "local_infile", "performance_schema", "basedir", "datadir"]
            if let row = result?.rows.first {
                for (index, name) in names.enumerated() where index < row.count {
                    if let value = row[index] { values[name] = value }
                }
            }
            currentUser = values["current_user"] ?? ""
        } catch let error as MySQLServerError where error.code == 1193 {
            let result = try await connection.runInternal(fallbackSQL, options: options).last(where: \.hasResultSet)
            for row in result?.rows ?? [] where row.count >= 2 {
                if let name = row[0], let value = row[1] { values[name.lowercased()] = value }
            }
            currentUser = (try? await connection.runInternal("SELECT CURRENT_USER()", options: options).last?.rows.first?.first ?? nil) ?? ""
        }
        let auroraVersion = try await connection.runInternal(auroraSQL, options: options).last(where: \.hasResultSet)?.rows.first?.last ?? nil
        return info(values: values, currentUser: currentUser, auroraVersion: auroraVersion, connection: connection)
    }

    /// The facts from the values read.
    static func info(values: [String: String], currentUser: String, auroraVersion: String?, connection: MySQLClientConnection) -> MySQLServerInfo {
        func flag(_ name: String) -> Bool {
            guard let value = values[name]?.uppercased() else { return false }
            return value == "1" || value == "ON" || value == "YES" || value == "TRUE"
        }
        let greeting = connection.greeting
        let versionString = values["version"] ?? greeting.serverVersion
        let flavor: MySQLFlavor
        if let auroraVersion, !auroraVersion.isEmpty {
            flavor = .auroraMySQL(auroraVersion: auroraVersion)
        } else if greeting.isMariaDB || versionString.localizedCaseInsensitiveContains("mariadb")
                    || (values["version_comment"] ?? "").localizedCaseInsensitiveContains("mariadb") {
            flavor = .mariaDB
        } else {
            flavor = .mysql
        }
        let tls = connection.tlsVersion.map { $0.replacingOccurrences(of: "TLS ", with: "TLSv") }
        return MySQLServerInfo(
            versionString: versionString, flavor: flavor, connectionID: connection.connectionID,
            characterSet: values["character_set_connection"] ?? "utf8mb4", collation: values["collation_connection"] ?? "utf8mb4_0900_ai_ci",
            capabilities: greeting.capabilities.rawValue, defaultAuthPlugin: greeting.authPlugin, hostName: values["hostname"] ?? "",
            sqlMode: values["sql_mode"] ?? "", lowerCaseTableNames: Int(values["lower_case_table_names"] ?? "") ?? 0,
            timeZone: values["time_zone"] ?? "SYSTEM", systemTimeZone: values["system_time_zone"] ?? "", currentUser: currentUser, tlsVersion: tls,
            tlsCipher: connection.tlsCipher, readOnly: flag("read_only"), superReadOnly: flag("super_read_only"), innoDBReadOnly: flag("innodb_read_only"),
            requiresSecureTransport: flag("require_secure_transport"), localInfile: flag("local_infile"),
            performanceSchema: values["performance_schema"] == nil ? false : flag("performance_schema"),
            // Amazon RDS for MySQL and Amazon RDS for MariaDB keep their files in the same places.
            isAmazonRDS: (flavor == .mysql || flavor == .mariaDB) && MySQLAmazonRDS.reportsItself(dataDirectory: values["datadir"], baseDirectory: values["basedir"])
        )
    }
}
