#if DEBUG
import AppKit
import PuggleDBKit
import os

/// The self-test's checks of what MongoDB, PostgreSQL and Redis connections go by when they connect again (SQL windows'
/// are in SelfTest+RelationalShell.swift): the settings saved since they last tried, with the password saved with them;
/// and of what a task's own connection goes by while they're being saved. On made-up connectors that record what each
/// attempt was given, and without windows, so nothing shows on screen. Check names start with "edited settings: ".
extension SelfTest {
    static func checkEditedConnections(app: AppModel) async {
        let attempts = SelfTestAttempts()
        let secrets = SelfTestHeldSecrets()
        let own = AppModel(store: nil, secrets: secrets, connector: SelfTestRecordingMongoConnector(attempts: attempts, base: app.connector),
                           defaults: DebugLaunchOptions.sampleDefaults, postgresConnector: SelfTestRecordingPostgresConnector(attempts: attempts),
                           postgresCatalog: SamplePostgres.catalog, redisConnector: SelfTestRecordingRedisConnector(attempts: attempts),
                           relationalConnectors: [.mySQL: SelfTestRecordingMySQLConnector(attempts: attempts)])
        let lender = SessionLender(app: own)
        func edits(_ kind: String, saved: @escaping (ConnectionProfile.ID, String, Int) -> SavedConnection) -> SelfTestEdits {
            SelfTestEdits(kind: kind, attempts: attempts, secrets: secrets, library: own.library, saved: saved)
        }
        if checks(.mongoDB) {
            let workspace = WorkspaceModel(app: own)
            let edits = edits("MongoDB") { id, host, port in
                SavedConnection(mongoDB: ConnectionProfile(id: id, name: "Self-Test Edited", endpoint: .hosts([HostAddress(host: host, port: port)])))
            }
            await checkEdited(edits, connections: { workspace.connections.count }, connect: { workspace.connect($0) })
            for connection in workspace.connections { workspace.disconnect(connection.id) }
            await checkTask(edits) { id in _ = try? await lender.session(for: id) }
        }
        if checks(.postgreSQL) {
            let workspace = PostgresWorkspaceModel(app: own)
            let edits = edits("PostgreSQL") { id, host, port in
                SavedConnection(postgreSQL: PostgresProfile(id: id, name: "Self-Test Edited", hosts: [PostgresHost(host: host, port: port)], username: "pug"))
            }
            await checkEdited(edits, connections: { workspace.connections.count }, connect: { workspace.connect($0) })
            for connection in workspace.connections { workspace.disconnect(connection.id) }
            await checkTask(edits) { id in _ = try? await lender.postgresSession(for: id) }
        }
        if checks(.redis) {
            let workspace = RedisWorkspaceModel(app: own)
            let edits = edits("Redis") { id, host, port in
                SavedConnection(redis: RedisProfile(id: id, name: "Self-Test Edited", hosts: [RedisHost(host: host, port: port)]))
            }
            await checkEdited(edits, connections: { workspace.connections.count }, connect: { workspace.connect($0) })
            await checkLostRedisConnection(edits, workspace)
            for connection in workspace.connections { workspace.disconnect(connection.id) }
            await checkTask(edits) { id in _ = try? await lender.redisSession(for: id) }
        }
        if checks(.mySQL) {
            let edits = edits("MySQL") { id, host, port in
                SavedConnection(mySQL: MySQLProfile(id: id, name: "Self-Test Edited", kind: .mySQL, host: host, port: port, authentication: .password(user: "pug")))
            }
            await checkTask(edits) { id in _ = try? await lender.relationalSession(for: id) }
        }
        await lender.closeOpened()
        withExtendedLifetime(own) {}
    }

    // MARK: Settings saved since

    /// Edit Connection… on a connection that failed, or is still connecting: Retry and Save & Connect go by what's saved
    /// now.
    private static func checkEdited(_ edits: SelfTestEdits, connections: () -> Int, connect: (SavedConnection) -> some SelfTestOpenConnection) async {
        let attempts = edits.attempts
        func name(_ check: String) -> String { "edited settings: \(edits.kind), " + check }
        func saveAndConnect(_ connection: SavedConnection, password: String) async {
            await edits.save(connection, password: password)
            if let saved = edits.library[connection.id] { _ = connect(saved) }
        }
        attempts.start(unreachable: ["wrong.example"], silent: ["slow.example"])

        // Retry.
        let retried = ConnectionProfile.ID(UUID())
        await edits.save(edits.saved(retried, "wrong.example", 5001), password: "old")
        let open = connect(edits.saved(retried, "wrong.example", 5001))
        _ = await waitFor { open.hasFailed }
        await edits.save(edits.saved(retried, "right.example", 5002), password: "new")
        open.start()
        _ = await waitFor { open.isConnected }
        check(name("Retry connects with the settings and the password saved since, and the new password never goes to the old host"),
              attempts.all == ["wrong.example:5001 old", "right.example:5002 new"] && open.isConnected
                  && open.saved.serverDescription.contains("right.example"),
              attempts.all.joined(separator: " | ") + " · " + open.saved.serverDescription)

        // Save & Connect on a connection that failed, then on one still connecting, then on a connected one.
        let edited = ConnectionProfile.ID(UUID())
        await edits.save(edits.saved(edited, "wrong.example", 5001), password: "old")
        let second = connect(edits.saved(edited, "wrong.example", 5001))
        _ = await waitFor { second.hasFailed }
        await saveAndConnect(edits.saved(edited, "slow.example", 5003), password: "slow")
        _ = await waitFor { attempts.last.hasPrefix("slow.example") }
        check(name("Save & Connect on a connection that failed connects with what was just saved"),
              attempts.last == "slow.example:5003 slow" && !second.isConnected && !second.hasFailed, attempts.all.joined(separator: " | "))
        await saveAndConnect(edits.saved(edited, "quick.example", 5004), password: "quick")
        _ = await waitFor { second.isConnected }
        check(name("Save & Connect on one still connecting stops that attempt and connects with what was just saved"),
              attempts.last == "quick.example:5004 quick" && second.isConnected && attempts.stopped == 1 && connections() == 2,
              "\(attempts.all.joined(separator: " | ")) · \(attempts.stopped) stopped · \(connections()) connections")
        let connected = attempts.all.count
        await saveAndConnect(edits.saved(edited, "elsewhere.example", 5005), password: "elsewhere")
        check(name("Save & Connect on one that’s connected keeps its session, as Connect does"),
              attempts.all.count == connected && second.isConnected && second.saved.serverDescription.contains("quick.example"),
              attempts.last + " · " + second.saved.serverDescription)

        // A save stores the secrets before the settings: a retry in the middle of one waits for both.
        let moved = ConnectionProfile.ID(UUID())
        await edits.save(edits.saved(moved, "wrong.example", 5001), password: "old")
        let third = connect(edits.saved(moved, "wrong.example", 5001))
        _ = await waitFor { third.hasFailed }
        let before = attempts.all.count
        let saving = await edits.holdingSave(of: edits.saved(moved, "moved.example", 5006), password: "moved")
        third.start()
        try? await Task.sleep(for: .milliseconds(400))
        let meanwhile = Array(attempts.all.dropFirst(before))
        await edits.secrets.release()
        await saving.value
        _ = await waitFor { third.isConnected }
        check(name("a retry while a new host and password are being saved waits for both, so the new password never goes to the old host"),
              meanwhile.isEmpty && attempts.last == "moved.example:5006 moved" && third.isConnected,
              "meanwhile: \(meanwhile.joined(separator: " | ")) · then: \(attempts.last)")

        // A connection that isn't in the library goes on with the settings it was made with.
        let unsaved = connect(edits.saved(ConnectionProfile.ID(UUID()), "unsaved.example", 5007))
        _ = await waitFor { unsaved.isConnected }
        check(name("a connection that isn’t saved connects with the settings it was made with"),
              unsaved.isConnected && attempts.last.hasPrefix("unsaved.example:5007"), attempts.last)
    }

    /// Reconnect after a lost connection, which Redis's windows have as the SQL ones do: what the explorer showed of the
    /// server stays until it's read again, unless the settings lead to another.
    private static func checkLostRedisConnection(_ edits: SelfTestEdits, _ workspace: RedisWorkspaceModel) async {
        let attempts = edits.attempts
        attempts.start(unreachable: [], silent: [])
        let id = ConnectionProfile.ID(UUID())
        await edits.save(edits.saved(id, "first.example", 6001), password: "first")
        let open = workspace.connect(edits.saved(id, "first.example", 6001))
        _ = await waitFor { open.keyspace != nil }
        await open.loadSearchIndexes(in: 0)
        open.noteFailure(DatabaseError.connection(message: "The self-test dropped the connection."))
        attempts.start(unreachable: [], silent: ["first.example"])
        open.start()
        _ = await waitFor { attempts.last.hasPrefix("first.example") }
        check("edited settings: Redis, Reconnect with the same settings keeps what the explorer showed until it’s read again",
              open.keyspace?.isEmpty == false && open.searchIndexes[0] == ["idx:pugs", "idx:toys"], "\(open.searchIndexes)")
        await edits.save(edits.saved(id, "second.example", 6002), password: "second")
        open.start()
        _ = await waitFor { open.isConnected }
        check("edited settings: Redis, Reconnect after a lost connection goes by the settings and password saved since, and lets go of the old server’s search indexes",
              attempts.last == "second.example:6002 second" && open.isConnected && open.searchIndexes.isEmpty, "\(attempts.last) \(open.searchIndexes)")
    }

    /// A task connecting a session of its own while a new host and password are being saved waits for both too.
    private static func checkTask(_ edits: SelfTestEdits, connect: @escaping @Sendable (ConnectionProfile.ID) async -> Void) async {
        let attempts = edits.attempts
        attempts.start(unreachable: [], silent: [])
        let id = ConnectionProfile.ID(UUID())
        await edits.save(edits.saved(id, "before.example", 7001), password: "before")
        let saving = await edits.holdingSave(of: edits.saved(id, "after.example", 7002), password: "after")
        let task = Task { await connect(id) }
        try? await Task.sleep(for: .milliseconds(400))
        let meanwhile = attempts.all
        await edits.secrets.release()
        await saving.value
        await task.value
        check("edited settings: \(edits.kind), a task that connects while a new host and password are being saved waits for both, so the new password never goes to the old host",
              meanwhile.isEmpty && attempts.all == ["after.example:7002 after"],
              "meanwhile: \(meanwhile.joined(separator: " | ")) · then: \(attempts.all.joined(separator: " | "))")
    }
}

// MARK: - What the checks drive

/// A kind's connections, as the checks save them.
private struct SelfTestEdits {
    let kind: String
    let attempts: SelfTestAttempts
    let secrets: SelfTestHeldSecrets
    let library: LibraryModel
    /// A connection's settings with a host and a port.
    let saved: (_ id: ConnectionProfile.ID, _ host: String, _ port: Int) -> SavedConnection

    func save(_ connection: SavedConnection, password: String) async {
        try? await library.save(connection, secrets: ConnectionSecrets(password: password))
    }

    /// A save held part way, its password stored and its settings not yet, until the secrets are released.
    func holdingSave(of connection: SavedConnection, password: String) async -> Task<Void, Never> {
        await secrets.hold()
        let saving = Task { await save(connection, password: password) }
        for _ in 0..<100 where await !secrets.isHolding { try? await Task.sleep(for: .milliseconds(20)) }
        return saving
    }
}

/// An open connection of any kind, as the checks read it.
private protocol SelfTestOpenConnection: AnyObject {
    var saved: SavedConnection { get }
    var isConnected: Bool { get }
    var hasFailed: Bool { get }
    func start()
}

extension OpenConnection: SelfTestOpenConnection {
    fileprivate var isConnected: Bool { session != nil }
    fileprivate var hasFailed: Bool { if case .failed = state { true } else { false } }
}

extension PostgresOpenConnection: SelfTestOpenConnection {
    fileprivate var hasFailed: Bool { if case .failed = state { true } else { false } }
}

extension RedisOpenConnection: SelfTestOpenConnection {
    fileprivate var isConnected: Bool { session != nil }
    fileprivate var hasFailed: Bool { if case .failed = state { true } else { false } }
}

// MARK: - Made-up connectors

/// Each attempt to connect that the made-up connectors were given, as "host:port password".
nonisolated private final class SelfTestAttempts: Sendable {
    private struct State {
        var all: [String] = []
        /// Hosts that can't be reached.
        var unreachable: Set<String> = []
        /// Hosts that never answer: an attempt waits until it's stopped.
        var silent: Set<String> = []
        /// How many attempts were stopped as they waited.
        var stopped = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var all: [String] { state.withLock { $0.all } }
    var last: String { state.withLock { $0.all.last ?? "" } }
    var stopped: Int { state.withLock { $0.stopped } }

    /// Forgets the attempts so far, and sets which hosts can't be reached and which never answer.
    func start(unreachable: Set<String>, silent: Set<String>) {
        state.withLock { $0 = State(unreachable: unreachable, silent: silent) }
    }

    /// Takes an attempt: it throws for a host that can't be reached, and waits for one that never answers.
    func take(host: String, port: Int, password: String?) async throws {
        let (isUnreachable, isSilent) = state.withLock { state in
            state.all.append("\(host):\(port) \(password ?? "")")
            return (state.unreachable.contains(host), state.silent.contains(host))
        }
        if isUnreachable { throw DatabaseError.connection(message: "Couldn’t reach \(host).") }
        guard isSilent else { return }
        do {
            try await Task.sleep(for: .seconds(60))
        } catch {
            state.withLock { $0.stopped += 1 }
            throw error
        }
    }
}

/// Records each attempt, then connects to the in-memory sample server.
nonisolated private struct SelfTestRecordingMongoConnector: MongoConnector {
    let attempts: SelfTestAttempts
    let base: any MongoConnector

    func test(_ request: ConnectionRequest, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws -> ConnectionTestResult {
        try await base.test(request, progress: progress)
    }

    func connect(_ request: ConnectionRequest) async throws -> any MongoSession {
        guard case .hosts(let hosts) = request.profile.endpoint, let host = hosts.first else {
            throw DatabaseError.configuration(message: "The made-up server takes hosts.")
        }
        try await attempts.take(host: host.host, port: host.effectivePort, password: request.secrets.password)
        return try await base.connect(request)
    }
}

/// Records each attempt, then connects to the sample PostgreSQL server.
nonisolated private struct SelfTestRecordingPostgresConnector: PostgresConnector {
    let attempts: SelfTestAttempts

    func test(_ request: PostgresConnectionRequest, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws -> PostgresTestResult {
        try await SamplePostgres.connector.test(request, progress: progress)
    }

    func connect(_ request: PostgresConnectionRequest) async throws -> any PostgresSession {
        let host = request.profile.hosts.first ?? PostgresHost(host: "")
        try await attempts.take(host: host.host, port: host.port, password: request.secrets.password)
        return try await SamplePostgres.connector.connect(request)
    }
}

/// Records each attempt, then connects to the window checks' made-up Redis server.
nonisolated private struct SelfTestRecordingRedisConnector: RedisConnector {
    let attempts: SelfTestAttempts

    func test(_ request: RedisConnectionRequest, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws -> RedisTestResult {
        try await SelfTestRedisConnector().test(request, progress: progress)
    }

    func connect(_ request: RedisConnectionRequest) async throws -> any RedisSession {
        let host = request.profile.hosts.first ?? RedisHost(host: "")
        try await attempts.take(host: host.host, port: host.port, password: request.secrets.password)
        return try await SelfTestRedisConnector().connect(request)
    }

    func sentinelGroups(_ request: RedisConnectionRequest) async throws -> [RedisSentinelGroup] { [] }
}

/// Records each attempt, and refuses it.
nonisolated private struct SelfTestRecordingMySQLConnector: RelationalConnecting {
    let attempts: SelfTestAttempts

    func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        throw DatabaseError.configuration(message: "The made-up server has no Test Connection.")
    }

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        try await attempts.take(host: saved.mySQL?.host ?? "", port: saved.mySQL?.effectivePort ?? 0, password: secrets.password)
        throw DatabaseError.connection(message: "The made-up server only records attempts.")
    }
}
#endif
