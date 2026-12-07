import Foundation
import os

/// A signed-in Amazon Redshift cluster or Serverless workgroup as a `RedshiftSession`: pooled connections per database
/// for short work, each lent to one caller at a time, and connections of their own for consoles and long work, all
/// signed in by one `RedshiftConnectionFactory`.
///
/// A pooled connection that broke (the cluster rebooted or resized, an idle connection was closed) is closed instead of
/// lent again, and the next caller gets a new one, so the session reconnects by itself. One that sat unused for
/// `checkAfterIdle` or longer is asked first whether the server still answers, with a Sync and no SQL: Redshift may
/// have ended it meanwhile (an idle limit, a terminated session) with its FATAL not read yet, or it may have gone
/// silent (a Mac that slept, a network that changed). One that doesn't answer is closed and the next one taken, before
/// anything of the caller's is sent, so the caller never sees it. Idle pooled connections are closed after a while
/// without sending anything: nothing here sends SQL nobody asked for, which Serverless would bill.
///
/// A database named "" is the session's own, `defaultDatabase`, wherever a database is named: runs, queries, streams,
/// pooled connections and connections of their own.
final class RedshiftClientSession: RedshiftSession {
    /// Pooled connections per database.
    static let poolSize = 4
    /// Idle pooled connections are closed after this long.
    static let idleLimit = Duration.seconds(120)
    /// How often idle connections are looked for.
    static let sweepInterval = Duration.seconds(30)
    /// A pooled connection unused this long or longer is asked whether the server still answers before it's lent. A
    /// burst of work doesn't pay that round trip, and a connection Redshift ended for sitting idle always does, since
    /// Redshift's shortest idle limit is a minute.
    static let checkAfterIdle = Duration.seconds(1)
    /// How long that question waits for the server's answer.
    static let checkLimit = Duration.seconds(10)

    let profile: RedshiftProfile
    let kind = DatabaseKind.redshift
    let dialect: any RelationalDialect
    /// Redshift's version ("1.0.77467"); empty when `version()` didn't say.
    let serverVersion: String
    /// The user the session signed in as, as Redshift names it (`current_user`).
    let user: String
    let defaultDatabase: String
    /// "TLS 1.3", or nil without TLS.
    let tlsVersion: String?
    let tunnel: SSHTunnel?
    /// Quoted names keep their case (`enable_case_sensitive_identifier` is on for the user or the database).
    let isCaseSensitiveIdentifier: Bool
    var isReadOnly: Bool { profile.isReadOnly }
    var serverDescription: String { Self.describe(version: serverVersion, deployment: profile.deployment) }

    /// SHOW DATABASES as `databases()` last read it, handed once to the catalog's database list, so signing in doesn't
    /// send it twice: once for the connection's databases, once for the explorer's Databases folder.
    let catalogDatabaseHandoff = RedshiftCatalogDatabaseHandoff()

    private let factory: RedshiftConnectionFactory
    private let readOnlyRefusal: (@Sendable (String) -> String?)?
    private let poolSize: Int
    private let checkAfterIdle: Duration
    private let checkLimit: Duration
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        /// By database name, scalar by scalar.
        var pools: [ScalarName: PGPool] = [:]
        var dedicated: [ObjectIdentifier: WeakConnection] = [:]
        var isDisconnected = false
        var sweeper: Task<Void, Never>?
    }

    private struct WeakConnection: @unchecked Sendable {
        weak var connection: RedshiftClientConnection?
    }

    /// A session whose first connection, `first`, has signed in and told `facts`.
    init(profile: RedshiftProfile, facts: RedshiftServerFacts, first: PGClientConnection, factory: RedshiftConnectionFactory, tunnel: SSHTunnel?,
         poolSize: Int = RedshiftClientSession.poolSize, idleLimit: Duration = RedshiftClientSession.idleLimit,
         sweepInterval: Duration = RedshiftClientSession.sweepInterval, checkAfterIdle: Duration = RedshiftClientSession.checkAfterIdle,
         checkLimit: Duration = RedshiftClientSession.checkLimit) {
        self.profile = profile
        serverVersion = facts.version
        user = facts.user.isEmpty ? first.user : facts.user
        isCaseSensitiveIdentifier = facts.isCaseSensitiveIdentifier
        dialect = RedshiftDialect(serverVersion: facts.version, deployment: profile.deployment, isCaseSensitiveIdentifier: facts.isCaseSensitiveIdentifier)
        defaultDatabase = first.database
        tlsVersion = first.tlsVersion
        self.factory = factory
        self.tunnel = tunnel
        self.poolSize = max(poolSize, 1)
        self.checkAfterIdle = checkAfterIdle
        self.checkLimit = checkLimit
        readOnlyRefusal = profile.isReadOnly ? { @Sendable sql in RedshiftDialect().readOnlyRefusal(sql) } : nil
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

    /// "Amazon Redshift 1.0.77467", "Amazon Redshift Serverless 1.0.77467".
    static func describe(version: String, deployment: RedshiftDeployment) -> String {
        let name = deployment == .serverless ? "Amazon Redshift Serverless" : "Amazon Redshift"
        return version.isEmpty ? name : name + " " + version
    }

    /// Puts the session's first connection in its database's pool.
    func adopt(_ connection: PGClientConnection) async {
        guard let pool = try? pool(for: connection.database) else {
            await connection.close()
            return
        }
        await pool.adopt(connection)
    }

    // MARK: Pools

    private func makePool(_ database: String) -> PGPool {
        PGPool(database: database, maxSize: poolSize, waitLimit: factory.connectTimeout ?? .seconds(15)) { [weak self] in
            guard let self else { throw CancellationError() }
            var isFull = false
            do {
                return try await self.factory.open(database: database, refused: { isFull = RedshiftSignInErrors.isFull($0) })
            } catch where isFull {
                // No room for one more: one this session has open will come back, so wait for it.
                if await self.hasOpenConnection() { throw PoolRoomRefusal(error: error) }
                throw error
            }
        }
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

    /// Whether any of the session's connections, pooled or of its own, is still open, as far as the client knows.
    private func hasOpenConnection() async -> Bool {
        let (pools, dedicated) = state.withLock { state in (Array(state.pools.values), state.dedicated.values.compactMap(\.connection)) }
        if dedicated.contains(where: \.isUsable) { return true }
        let place = factory.place
        for pool in pools where await pool.hasOpenConnection(to: place) { return true }
        return false
    }

    /// The pools, for tests.
    var pools: [ScalarName: PGPool] { state.withLock { $0.pools } }

    /// The database a caller means: "" names none, so it's the session's own (`defaultDatabase`); any other name is
    /// itself.
    func database(named name: String) -> String {
        name.isEmpty ? defaultDatabase : name
    }

    // MARK: RelationalSession

    func databases() async throws -> [RelationalDatabase] {
        try await withClientConnection(to: defaultDatabase) { connection in
            try await RedshiftDatabaseList.read(on: connection, handoff: catalogDatabaseHandoff)
        }
    }

    func withConnection<T: Sendable>(to database: String, _ body: @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
        try await withClientConnection(to: database) { connection in try await body(connection) }
    }

    /// A pooled connection to `database` ("" for the session's own) for `body`, as the client's own type.
    func withClientConnection<T: Sendable>(to database: String, _ body: @Sendable (RedshiftClientConnection) async throws -> T) async throws -> T {
        let pool = try pool(for: self.database(named: database))
        let wire = try await lend(from: pool)
        let connection = RedshiftClientConnection(wire: wire, readOnlyRefusal: readOnlyRefusal)
        await connection.attach()
        do {
            let value = try await PooledConnections.holding(wire) { try await body(connection) }
            await pool.checkIn(wire)
            return value
        } catch {
            await pool.checkIn(wire)
            throw error
        }
    }

    /// A connection from `pool` that the server still answers. One unused for `checkAfterIdle` or longer is asked first
    /// (`PGClientConnection.answers(within:)`); one that doesn't answer goes back to the pool, which closes it, and the
    /// next is taken, a new one once the idle ones are used up. After as many as the pool holds, the next is lent
    /// unasked, so a server that ends every session can't keep the caller here. A caller cancelled meanwhile gives the
    /// connection back unasked: a question it cancelled would close one that may be fine.
    private func lend(from pool: PGPool) async throws -> PGClientConnection {
        for _ in 0..<poolSize {
            let wire = try await pool.checkOut()
            if wire.quietTime < checkAfterIdle { return wire }
            if Task.isCancelled {
                await pool.checkIn(wire)
                throw CancellationError()
            }
            if await wire.answers(within: checkLimit) { return wire }
            await pool.checkIn(wire)
        }
        return try await pool.checkOut()
    }

    func openConnection(to database: String) async throws -> any RelationalConnection {
        try await openClientConnection(to: database)
    }

    func openRedshiftConnection(to database: String) async throws -> any RedshiftConnection {
        try await openClientConnection(to: database)
    }

    /// A connection of its own to `database` ("" for the session's own), closed with the session.
    func openClientConnection(to database: String) async throws -> RedshiftClientConnection {
        guard !state.withLock({ $0.isDisconnected }) else { throw CancellationError() }
        let wire = try await factory.open(database: self.database(named: database))
        let connection = RedshiftClientConnection(wire: wire, readOnlyRefusal: readOnlyRefusal)
        await connection.attach()
        let kept = state.withLock { state -> Bool in
            guard !state.isDisconnected else { return false }
            state.dedicated = state.dedicated.filter { $0.value.connection != nil }
            state.dedicated[ObjectIdentifier(connection)] = WeakConnection(connection: connection)
            return true
        }
        guard kept else {
            await connection.close()
            throw CancellationError()
        }
        return connection
    }

    func disconnect() async {
        let (pools, dedicated, sweeper) = state.withLock { state -> ([PGPool], [RedshiftClientConnection], Task<Void, Never>?) in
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
}

// MARK: What the server says about itself

/// What a session reads once its first connection has signed in, in one request: Redshift's version, the user it
/// signed in as (Redshift names the user a token signs in as), and whether quoted names keep their case.
struct RedshiftServerFacts: Hashable, Sendable {
    /// "1.0.77467"; empty when `version()` doesn't name Redshift's release.
    var version: String
    /// `version()` as Redshift writes it: "PostgreSQL 8.0.2 on i686-pc-linux-gnu, … Redshift 1.0.77467".
    var versionText: String
    /// `current_user`; empty when the server didn't say.
    var user: String
    /// `enable_case_sensitive_identifier` is on.
    var isCaseSensitiveIdentifier: Bool

    /// The request: `version()` and `current_user`, then the setting, which a server that doesn't know it refuses alone.
    static let sql = "SELECT version(), current_user; SHOW enable_case_sensitive_identifier"

    /// Reads the facts on a connection that has just signed in. Throws `DatabaseError` when the server refuses
    /// `version()` itself, or the connection fails.
    static func read(on connection: PGClientConnection) async throws -> RedshiftServerFacts {
        var firstRows: [RelationalRow?] = []
        var refusal: PGNotice?
        _ = try await connection.streamRun(sql, parameters: [], batchSize: 16) { part in
            switch part {
            case .columns: firstRows.append(nil)
            case .rows(let rows):
                if let row = rows.first, let last = firstRows.indices.last, firstRows[last] == nil { firstRows[last] = row }
            case .error(let notice), .timedOut(let notice): refusal = refusal ?? notice
            case .completed: break
            }
        }
        guard let versionRow = firstRows.first ?? nil else {
            let reason = refusal.map { ": \($0.message)" } ?? "."
            throw DatabaseError.connection(message: "Amazon Redshift didn’t say its version\(reason)")
        }
        let text = versionRow.first.flatMap { $0 } ?? ""
        let user = versionRow.count > 1 ? versionRow[1] ?? "" : ""
        let setting = firstRows.count > 1 ? firstRows[1]?.first.flatMap { $0 } : nil
        return RedshiftServerFacts(version: version(from: text), versionText: text, user: user, isCaseSensitiveIdentifier: isOn(setting))
    }

    /// Redshift's release in `version()`'s text: the number after "Redshift ", "1.0.77467"; empty without one.
    static func version(from text: String) -> String {
        guard let range = text.range(of: "Redshift ", options: [.caseInsensitive, .backwards]) else { return "" }
        return String(text[range.upperBound...].prefix { $0.isNumber || $0 == "." })
    }

    /// A boolean setting's text as Redshift shows it: "on", "true".
    static func isOn(_ text: String?) -> Bool {
        guard let text = text?.trimmingCharacters(in: .whitespaces).lowercased() else { return false }
        return ["on", "true", "t", "yes", "1"].contains(text)
    }
}

// MARK: Databases

/// The databases a session lists: SHOW DATABASES, with their owners named from `pg_user`, or `pg_database` where SHOW
/// DATABASES is refused. Only local databases take connections; databases made from datashares and the data catalog
/// Redshift mounts are listed too, read through three-part names.
enum RedshiftDatabaseList {
    /// Redshift's own databases, which no one works in.
    static let systemNames: Set<String> = ["template0", "template1", "padb_harvest", "sys:internal"]

    static let showSQL = "SHOW DATABASES"
    static let usersSQL = "SELECT usesysid, usename FROM pg_catalog.pg_user"
    static let catalogSQL = """
        SELECT d.datname AS database_name, u.usename AS database_owner, d.datallowconn AS allows_connections
        FROM pg_catalog.pg_database d LEFT JOIN pg_catalog.pg_user u ON u.usesysid = d.datdba
        ORDER BY 1
        """

    /// With `handoff`, SHOW DATABASES goes through it, which keeps its answer for the catalog's first read.
    static func read(on connection: RedshiftClientConnection, handoff: RedshiftCatalogDatabaseHandoff? = nil) async throws -> [RelationalDatabase] {
        let databases: [RelationalDatabase]
        do {
            let result: RelationalResult
            if let handoff {
                result = try await handoff.show(on: connection)
            } else {
                result = try await connection.runInternal(showSQL).last(where: \.hasResultSet) ?? RelationalResult()
            }
            let owners = await ownerNames(on: connection)
            databases = fromShow(result, owners: owners)
        } catch let error as RelationalStatementError where !error.isTimeout {
            databases = fromCatalog(try await connection.runInternal(catalogSQL).last(where: \.hasResultSet) ?? RelationalResult())
        }
        return databases.sorted { ScalarName.precedes($0.name, $1.name) }
    }

    /// User names by ID; empty when `pg_user` can't be read.
    static func ownerNames(on connection: RedshiftClientConnection) async -> [String: String] {
        guard let result = try? await connection.runInternal(usersSQL).last(where: \.hasResultSet) else { return [:] }
        var names: [String: String] = [:]
        for row in result.rows where row.count >= 2 {
            if let id = row[0], let name = row[1] { names[id] = name }
        }
        return names
    }

    /// SHOW DATABASES' rows: `database_name`, `database_owner` (a user ID), `database_type` ("local", "shared", "auto
    /// mounted catalog").
    static func fromShow(_ result: RelationalResult, owners: [String: String]) -> [RelationalDatabase] {
        result.rows.compactMap { row -> RelationalDatabase? in
            guard let name = result.value("database_name", in: row), !name.isEmpty else { return nil }
            let ownerID = result.value("database_owner", in: row) ?? ""
            let type = (result.value("database_type", in: row) ?? "local").trimmingCharacters(in: .whitespaces)
            let isLocal = type.isEmpty || type.lowercased() == "local"
            return RelationalDatabase(name: name, owner: owners[ownerID] ?? ownerID, isSystem: systemNames.contains(name),
                                      allowsConnections: isLocal && name != "template0", state: isLocal ? "" : type)
        }
    }

    /// `pg_database`'s rows, as `catalogSQL` reads them.
    static func fromCatalog(_ result: RelationalResult) -> [RelationalDatabase] {
        result.rows.compactMap { row -> RelationalDatabase? in
            guard let name = result.value("database_name", in: row), !name.isEmpty else { return nil }
            return RelationalDatabase(name: name, owner: result.value("database_owner", in: row) ?? "", isSystem: systemNames.contains(name),
                                      allowsConnections: result.value("allows_connections", in: row) != "f")
        }
    }
}
