import Foundation
import os

/// The pooled connections to one database (or to none, for the "" pool): at most `maxSize` at once, each lent to one
/// caller at a time. Every connection signs in to the pool’s database itself. Idle ones are reused (put back in the
/// pool’s database first when a caller left them in another), or closed by the session’s sweep once they’ve sat for its
/// idle limit; broken ones, ones given back in a transaction or still busy, and ones that can’t go back to the pool’s
/// database are closed.
actor MySQLPool {
    let database: String
    let maxSize: Int
    private let open: @Sendable () async throws -> MySQLClientConnection
    private let clock = ContinuousClock()
    private var idle: [(connection: MySQLClientConnection, since: ContinuousClock.Instant)] = []
    private var lent: [Int: MySQLClientConnection] = [:]
    private var opening = 0
    private var waiters: [(id: Int, continuation: CheckedContinuation<MySQLClientConnection?, any Error>)] = []
    private var nextWaiter = 0
    private var isClosed = false

    init(database: String, maxSize: Int, open: @escaping @Sendable () async throws -> MySQLClientConnection) {
        self.database = database
        self.maxSize = max(maxSize, 1)
        self.open = open
    }

    /// A connection for one caller; hand it back with `checkIn`.
    func checkOut() async throws -> MySQLClientConnection {
        while true {
            guard !isClosed else { throw CancellationError() }
            try Task.checkCancellation()
            while let entry = idle.popLast() {
                guard entry.connection.isReusable else {
                    entry.connection.closeNow()
                    continue
                }
                lent[entry.connection.id] = entry.connection
                if entry.connection.currentDatabaseNow != database {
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
            if lent.count + opening < maxSize {
                opening += 1
                let connection: MySQLClientConnection
                do {
                    connection = try await open()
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
        } else {
            idle.append((connection, clock.now))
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
        for connection in connections { await connection.close() }
    }

    /// Connections lent and idle, for tests.
    var counts: (lent: Int, idle: Int) { (lent.count, idle.count) }

    // MARK: Waiting

    private func waitInLine() async throws -> MySQLClientConnection? {
        nextWaiter += 1
        let id = nextWaiter
        let handed = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MySQLClientConnection?, any Error>) in
                waiters.append((id, continuation))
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

    private func leaveLine(_ id: Int) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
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
        var pools: [String: MySQLPool] = [:]
        var dedicated: [Int: WeakConnection] = [:]
        var isDisconnected = false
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

    // MARK: Events

    func setEventHandler(_ handler: (@Sendable (MySQLSessionEvent) -> Void)?) {
        state.withLock { $0.events = handler }
    }

    /// Opens one of the session’s later connections, telling the event handler (when there is one) how it goes.
    private static func openTelling(_ factory: MySQLConnectionFactory, database: String?,
                                    state: OSAllocatedUnfairLock<State>) async throws -> MySQLClientConnection {
        let (id, events) = state.withLock { state -> (Int, (@Sendable (MySQLSessionEvent) -> Void)?) in
            state.openings += 1
            return (state.openings, state.events)
        }
        guard let events else { return try await factory.open(database: database) }
        defer { events(.opened(id: id)) }
        return try await factory.open(database: database, progress: { events(.opening(id: id, $0)) })
    }

    /// The pool for `database` ("" for none), made on first use.
    private func pool(for database: String) throws -> MySQLPool {
        let factory = factory
        let state = state
        let made = MySQLPool(database: database, maxSize: poolSize) {
            try await Self.openTelling(factory, database: database, state: state)
        }
        let pool = state.withLock { state -> MySQLPool? in
            guard !state.isDisconnected else { return nil }
            if let pool = state.pools[database] { return pool }
            state.pools[database] = made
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
            let value = try await body(connection)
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

    func openConnection(database: String?) async throws -> any MySQLConnection {
        guard !state.withLock({ $0.isDisconnected }) else { throw CancellationError() }
        let name = (database ?? defaultDatabase).trimmingCharacters(in: .whitespaces)
        let connection = try await Self.openTelling(factory, database: name, state: state)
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
        let (pools, dedicated, sweeper) = state.withLock { state -> ([MySQLPool], [MySQLClientConnection], Task<Void, Never>?) in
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
    var pools: [String: MySQLPool] { state.withLock { $0.pools } }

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

// MARK: The server’s facts

/// Reads what a server says about itself, once per session, on its first connection.
enum MySQLServerFacts {
    /// The variables `MySQLServerInfo` needs, in one query.
    static let factsSQL = """
        SELECT @@version, @@version_comment, @@hostname, @@sql_mode, @@lower_case_table_names, @@time_zone, @@system_time_zone, CURRENT_USER(), \
        @@character_set_connection, @@collation_connection, @@read_only, @@super_read_only, @@innodb_read_only, @@require_secure_transport, \
        @@local_infile, @@performance_schema
        """

    /// The same facts from servers that lack some of those variables (MariaDB, old versions): `SHOW VARIABLES` leaves
    /// out the ones a server doesn’t have.
    static let fallbackSQL = """
        SHOW SESSION VARIABLES WHERE Variable_name IN ('version', 'version_comment', 'hostname', 'sql_mode', 'lower_case_table_names', 'time_zone', \
        'system_time_zone', 'character_set_connection', 'collation_connection', 'read_only', 'super_read_only', 'innodb_read_only', \
        'require_secure_transport', 'local_infile', 'performance_schema')
        """

    /// Aurora’s version; a server that isn’t Aurora refuses it as an unknown variable (1193).
    static let auroraSQL = "SELECT @@aurora_version"

    /// The server’s facts, from the connection’s greeting and two queries, each within `timeout`.
    static func read(on connection: MySQLClientConnection, timeout: Duration? = nil) async throws -> MySQLServerInfo {
        var values: [String: String] = [:]
        var currentUser = ""
        let options = RelationalExecuteOptions(timeout: timeout)
        do {
            let result = try await connection.runInternal(factsSQL, options: options).last(where: \.hasResultSet)
            let names = ["version", "version_comment", "hostname", "sql_mode", "lower_case_table_names", "time_zone", "system_time_zone", "current_user",
                         "character_set_connection", "collation_connection", "read_only", "super_read_only", "innodb_read_only",
                         "require_secure_transport", "local_infile", "performance_schema"]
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
        var auroraVersion: String?
        do {
            auroraVersion = try await connection.runInternal(auroraSQL, options: options).last?.rows.first?.first ?? nil
        } catch let error as MySQLServerError where error.code == 1193 {
            auroraVersion = nil
        }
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
        } else if greeting.isMariaDB || versionString.localizedCaseInsensitiveContains("mariadb") {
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
            performanceSchema: values["performance_schema"] == nil ? false : flag("performance_schema")
        )
    }
}
