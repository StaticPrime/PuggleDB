import Foundation
import Observation
import PuggleDBKit

/// A Redis server a window is connected to (or connecting to), with what the explorer shows under it: its logical
/// databases and how many keys each holds (INFO's keyspace section), and each database's search indexes once they're
/// listed.
///
/// Every tab on the connection shares its session (`session`): commands run on its pooled connections. A tab that needs
/// a connection of its own (a Workbench, the CLI, Pub/Sub, the Profiler) opens one with
/// `session.openConnection(database:on:name:)` and closes it as it closes.
///
/// When a command fails because the connection was lost, whoever ran it calls `noteFailure(_:)`: the connection is marked
/// failed, the explorer and the tabs on it say so, and Retry (`start()`) connects again with a new session, keeping the
/// tabs. So read `session` when it's needed rather than keeping it. Each time it connects it goes by the settings as
/// saved then, which Edit Connection may have changed (`saved` follows them).
@Observable
final class RedisOpenConnection: Identifiable {
    enum State {
        case connecting
        case connected(any RedisSession)
        case failed(String)
    }

    /// The settings it last tried to connect with.
    private(set) var saved: SavedConnection
    private(set) var state: State = .connecting
    /// Keys in each logical database that has any, in database order (summed over a cluster's primaries); nil until
    /// INFO has been read.
    private(set) var keyspace: [RedisKeyspaceEntry]?
    /// Why the keyspace couldn't be read.
    private(set) var keyspaceError: String?
    private(set) var isLoadingKeyspace = false
    /// The search indexes (`FT._LIST` on every primary) in each logical database whose Search Indexes folder was opened,
    /// by database, sorted as people read names.
    private(set) var searchIndexes: [Int: [String]] = [:]
    /// Why a database's search indexes couldn't be listed.
    private(set) var searchIndexErrors: [Int: String] = [:]
    private(set) var loadingSearchIndexes: Set<Int> = []
    /// Whether the explorer lists every logical database the server has, not only those with keys and the
    /// connection's own (the explorer's Show All Databases).
    var showsAllDatabases = false {
        didSet { treeChanged() }
    }
    /// Whether it was connected and then lost (rather than never connected): the tabs on it offer to reconnect.
    private(set) var wasLost = false
    private(set) weak var workspace: RedisWorkspaceModel?
    /// The connector it connects with, when it isn't the app's (the self-test's made-up server).
    @ObservationIgnored private let connectorOverride: (any RedisConnector)?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Which of the library's saves of the connection it last tried (`LibraryModel.revisions`).
    @ObservationIgnored private var triedRevision = 0

    init(saved: SavedConnection, workspace: RedisWorkspaceModel, connector: (any RedisConnector)? = nil) {
        self.saved = saved
        self.workspace = workspace
        connectorOverride = connector
    }

    var id: ConnectionProfile.ID { saved.id }
    var name: String { saved.displayName }
    /// The Redis settings: a Redis window only ever opens Redis connections.
    var profile: RedisProfile { saved.redis ?? RedisProfile(id: saved.id, name: saved.name) }
    var color: ConnectionColor { saved.color }
    /// PuggleDB changes nothing on it: the client refuses commands that write (`DatabaseError.readOnly`), and editing
    /// is disabled.
    var isReadOnly: Bool { saved.isReadOnly }
    /// A production connection: every change is confirmed, bulk deletes by typing (see `RedisWindowController.confirm`).
    var isProduction: Bool { profile.environment == .production }

    var session: (any RedisSession)? {
        if case .connected(let session) = state { session } else { nil }
    }

    /// What the server told the session as it connected: its version, mode, modules and capabilities.
    var server: RedisServerInfo? { session?.server }

    /// What the server can do; nothing until connected.
    var capabilities: RedisCapabilities { server?.capabilities ?? RedisCapabilities() }

    var isCluster: Bool { server?.mode == .cluster }

    /// How many logical databases the server has (1 in a cluster); 16, Redis's default, until connected.
    var databaseCount: Int { max(server?.databaseCount ?? 16, 1) }

    /// The logical databases the explorer lists, in order: those with keys and the connection's own, or every one with
    /// Show All Databases. A cluster has only database 0.
    var listedDatabases: [Int] {
        if isCluster { return [0] }
        if showsAllDatabases { return Array(0..<databaseCount) }
        var databases = Set((keyspace ?? []).map(\.database))
        databases.insert(profile.database)
        return databases.sorted()
    }

    /// How many keys a logical database holds: 0 for one INFO doesn't list, nil until INFO has been read.
    func keys(in database: Int) -> Int? {
        guard let keyspace else { return nil }
        return keyspace.first { $0.database == database }?.keys ?? 0
    }

    /// The keyspace line for a logical database, when it has keys.
    func keyspaceEntry(for database: Int) -> RedisKeyspaceEntry? {
        keyspace?.first { $0.database == database }
    }

    // MARK: Connecting

    /// Connects (again, after a failure or a lost connection) with the settings and secrets as saved now, then reads the
    /// keyspace.
    func start() {
        task?.cancel()
        if let now = workspace?.app?.library[id] { adopt(now) }
        triedRevision = workspace?.app?.library.revisions[id] ?? 0
        state = .connecting
        treeChanged()
        guard let app = workspace?.app else { return }
        let saved = saved
        let connector = connectorOverride ?? app.redisConnector
        task = Task { [weak self] in
            do {
                // The settings are read with the secrets, so a password just saved goes only where it was saved for.
                let now = try await app.library.settingsAndSecrets(for: saved.id)
                try Task.checkCancellation()
                let settings = now.saved ?? saved
                self?.adopt(settings)
                self?.triedRevision = now.revision
                guard let profile = settings.redis else {
                    throw DatabaseError.configuration(message: "This isn’t a Redis connection.")
                }
                let session = try await connector.connect(RedisConnectionRequest(profile: profile, secrets: now.secrets))
                guard let self, !Task.isCancelled else {
                    await session.disconnect()
                    return
                }
                state = .connected(session)
                wasLost = false
                app.library.markConnected(saved.id)
                treeChanged()
                await refreshKeyspace()
            } catch {
                // An attempt that was stopped, for another to take its place, says nothing.
                guard let self, !(error is CancellationError), !Task.isCancelled else { return }
                state = .failed(OpenConnection.message(error))
                treeChanged()
            }
        }
    }

    /// Connects with settings given (Save & Connect, or Connect in the Connection Manager) when it isn't connected: again
    /// after a failure, and in place of an attempt that's still trying what was saved before. A connection that's
    /// connected keeps its session, and the settings it connected with.
    func start(with settings: SavedConnection) {
        switch state {
        case .connected:
            return
        case .connecting:
            guard triedRevision != workspace?.app?.library.revisions[id] ?? 0 else { return }
        case .failed:
            break
        }
        adopt(settings)
        start()
    }

    /// Goes by settings from now on. When they changed, what was read of the server (its keys' counts and its search
    /// indexes) is let go of: they may lead to another.
    private func adopt(_ settings: SavedConnection) {
        var before = saved
        before.lastConnectedAt = settings.lastConnectedAt
        if settings.settings != before.settings {
            keyspace = nil
            keyspaceError = nil
            searchIndexes = [:]
            searchIndexErrors = [:]
        }
        saved = settings
    }

    /// Closes the session. The tabs on it are closed by the workspace first.
    func disconnect() {
        task?.cancel()
        task = nil
        if let session {
            Task { await session.disconnect() }
        }
        state = .failed("Disconnected.")
    }

    /// Says whether a command's error means the connection was lost (`DatabaseError.isConnectionFailure`: the server
    /// gone, or a reply that didn't come in time); if so, the connection is marked failed, the explorer and the tabs say
    /// why and offer Retry (which connects again), and its session is closed. Call it with every error a command on the
    /// connection throws, after letting `CancellationError` through as "stopped" (commands on a closed session throw
    /// it): `if connection.noteFailure(error) { return }`.
    @discardableResult
    func noteFailure(_ error: any Error) -> Bool {
        guard let databaseError = error as? DatabaseError, databaseError.isConnectionFailure, let session else { return false }
        state = .failed(OpenConnection.message(error))
        wasLost = true
        Task { await session.disconnect() }
        treeChanged()
        return true
    }

    // MARK: Keyspace and search indexes

    /// Reads INFO's keyspace section again: how many keys each logical database holds (added up over a cluster's
    /// primaries). Areas that add or delete keys call it so the explorer's counts follow.
    func refreshKeyspace() async {
        guard let session else { return }
        isLoadingKeyspace = true
        treeChanged()
        defer {
            isLoadingKeyspace = false
            treeChanged()
        }
        do {
            keyspace = try await Self.readKeyspace(session, database: profile.database)
            keyspaceError = nil
        } catch is CancellationError {
            // The session was closed meanwhile (disconnected, or lost and connected again).
            return
        } catch {
            if noteFailure(error) { return }
            keyspaceError = OpenConnection.message(error)
        }
    }

    /// Lists a logical database's search indexes, when the server has search, as Search lists them
    /// (`RedisIndexes.names`): `FT._LIST` on every primary, so in a cluster an index some shards hold and others don't is
    /// listed too. Indexes live in database 0 only; another database has none. The explorer and the Workbench's
    /// completions read the list.
    func loadSearchIndexes(in database: Int) async {
        guard let session, capabilities.search else { return }
        guard RedisIndexes.supports(database: database) else {
            searchIndexes[database] = []
            treeChanged()
            return
        }
        loadingSearchIndexes.insert(database)
        treeChanged()
        defer {
            loadingSearchIndexes.remove(database)
            treeChanged()
        }
        do {
            searchIndexes[database] = try await RedisIndexes.names(session: session)
            searchIndexErrors[database] = nil
        } catch is CancellationError {
            return
        } catch {
            if noteFailure(error) { return }
            searchIndexErrors[database] = OpenConnection.message(error)
        }
    }

    /// INFO's keyspace section: from the server, or added up over a cluster's primaries.
    nonisolated private static func readKeyspace(_ session: any RedisSession, database: Int) async throws -> [RedisKeyspaceEntry] {
        let command = RedisCommand("INFO", "keyspace")
        guard session.server.mode == .cluster else {
            let reply = try await session.send(command, database: database)
            return RedisInfo(parsing: reply.string ?? "").keyspace
        }
        var totals: [Int: RedisKeyspaceEntry] = [:]
        for node in await session.primaries {
            let reply = try await session.send(command, database: 0, on: node)
            for entry in RedisInfo(parsing: reply.string ?? "").keyspace {
                var total = totals[entry.database] ?? RedisKeyspaceEntry(database: entry.database, keys: 0)
                total.keys += entry.keys
                total.expires += entry.expires
                totals[entry.database] = total
            }
        }
        return totals.values.sorted { $0.database < $1.database }
    }

    func treeChanged() { workspace?.treeChanged() }
}
