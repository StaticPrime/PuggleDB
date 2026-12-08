import Foundation
import Observation
import PuggleDBKit

/// A server a SQL window is connected to (or connecting to), with what the explorer shows under it as far as it's been
/// read: the server's databases, and its explorer tree (the kind's `RelationalExplorerTree`), node by node.
///
/// Every tab on the connection shares its session (`session`): short work runs on its pooled connections. A tab that
/// needs a connection of its own (a console, a restore) opens one with `session.openConnection(to:)` and closes it as
/// it closes.
///
/// When a statement fails because the connection was lost, whoever ran it calls `noteFailure(_:)`: the connection is
/// marked failed, the explorer and the tabs on it say so, and Retry (`start()`) connects again with a new session,
/// keeping the tabs. So read `session` when it's needed rather than keeping it. Each time it connects it goes by the
/// settings as saved then, which Edit Connection may have changed (`saved` follows them).
@Observable
final class RelationalOpenConnection: Identifiable {
    enum State {
        case connecting
        case connected(any RelationalSession)
        case failed(String)
    }

    /// The settings it last tried to connect with.
    private(set) var saved: SavedConnection
    private(set) var state: State = .connecting
    /// The server's databases (the system's too, marked `isSystem`), in name order; only the profile's own when it
    /// doesn't show every database. Nil until they're listed.
    private(set) var databases: [RelationalDatabase]?
    /// Why the databases couldn't be listed.
    private(set) var databasesError: String?
    private(set) var isLoadingDatabases = false
    /// The explorer tree's top nodes; nil until they're read (`loadExplorerRoots`).
    private(set) var explorerRoots: [RelationalExplorerNode]?
    /// Each node's children that have been read, by the node's ID.
    private(set) var explorerChildren: [String: [RelationalExplorerNode]] = [:]
    /// Why a node's children (or, under "", the top nodes) couldn't be read, by the node's ID.
    private(set) var explorerErrors: [String: String] = [:]
    /// The nodes whose children are being read ("" for the top nodes).
    private(set) var loadingNodes: Set<String> = []
    /// Whether it was connected and then lost (rather than never connected): the tabs on it offer to reconnect.
    private(set) var wasLost = false
    private(set) weak var workspace: RelationalWorkspaceModel?
    /// The connector it connects with, when it isn't the app's (a self-test's made-up server).
    @ObservationIgnored private let connectorOverride: (any RelationalConnecting)?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Which of the library's saves of the connection it last tried (`LibraryModel.revisions`).
    @ObservationIgnored private var triedRevision = 0
    /// What areas keep per connection (`areaState(_:make:)`).
    @ObservationIgnored private var areaStates: [String: AnyObject] = [:]

    init(saved: SavedConnection, workspace: RelationalWorkspaceModel, connector: (any RelationalConnecting)? = nil) {
        self.saved = saved
        self.workspace = workspace
        connectorOverride = connector
    }

    var id: ConnectionProfile.ID { saved.id }
    var name: String { saved.displayName }
    /// `.sqlServer` or `.azureSQL`: what the saved connection says it is (its window kind is `kind.windowKind`).
    var kind: DatabaseKind { saved.kind }
    var color: ConnectionColor { saved.color }
    /// PuggleDB changes nothing on it: the client refuses writes before they're sent, and editing is off.
    var isReadOnly: Bool { saved.isReadOnly }
    /// A production connection: every change is confirmed, and bulk or destructive ones are typed to confirm (see
    /// `RelationalWindowController.confirm`).
    var isProduction: Bool { saved.relationalSettings.isProduction }
    /// A development connection: only bulk changes ask first.
    var isDevelopment: Bool { saved.relationalSettings.isDevelopment }

    var session: (any RelationalSession)? {
        if case .connected(let session) = state { session } else { nil }
    }

    /// The kind's SQL and server facts, once connected.
    var dialect: (any RelationalDialect)? { session?.dialect }

    /// The explorer tree a session's nodes are read from: the dialect's.
    func explorerTree(for session: any RelationalSession) -> any RelationalExplorerTree {
        session.dialect.explorer
    }

    /// The database a new console or table opens in: the profile's own, else (once connected) the login's default.
    var initialDatabase: String {
        let own = saved.relationalSettings.database
        return own.isEmpty ? (session?.defaultDatabase ?? "") : own
    }

    /// The server in a line once connected ("SQL Server 2022 (16.0.4135.4), Developer Edition (64-bit)"), else where it
    /// is ("db.example.com,1500").
    var serverDescription: String { session?.serverDescription ?? address }

    /// Where the server is: "db.example.com,1500"; for an Amazon Redshift connection that AWS finds by its cluster or
    /// workgroup (it has no host), that and its Region, "examplecluster in us-west-2".
    var address: String { redshiftProfile?.listedServer ?? saved.serverDescription }

    /// A database by name, once the databases are listed: the one the server takes the name for
    /// (`RelationalDatabaseNames.areSame`), so each of two whose names differ only in how an accent is written, which
    /// MySQL and a binary collation of SQL Server keep apart, is found by its own.
    func database(_ name: String) -> RelationalDatabase? {
        databases?.first { RelationalDatabaseNames.areSame($0.name, name, kind: kind, dialect: dialect) }
    }

    // MARK: Connecting

    /// Connects (again, after a failure or a lost connection) with the settings and secrets as saved now, then lists the
    /// databases. The explorer tree is read when the explorer asks (`loadExplorerRoots`).
    func start() {
        task?.cancel()
        if let now = workspace?.app?.library[id] { adopt(now) }
        triedRevision = workspace?.app?.library.revisions[id] ?? 0
        state = .connecting
        databases = nil
        databasesError = nil
        explorerRoots = nil
        explorerChildren = [:]
        explorerErrors = [:]
        treeChanged()
        guard let app = workspace?.app else { return }
        let saved = saved
        guard let connector = connectorOverride ?? app.relationalConnector(for: saved.kind) else {
            state = .failed("This version of PuggleDB can’t connect to \(saved.kind.displayName).")
            treeChanged()
            return
        }
        task = Task { [weak self] in
            do {
                // The settings are read with the secrets, so a password just saved goes only where it was saved for.
                let now = try await app.library.settingsAndSecrets(for: saved.id)
                try Task.checkCancellation()
                if let settings = now.saved { self?.adopt(settings) }
                self?.triedRevision = now.revision
                let session = try await connector.connect(now.saved ?? saved, secrets: now.secrets)
                guard let self, !Task.isCancelled else {
                    await session.disconnect()
                    return
                }
                state = .connected(session)
                wasLost = false
                app.library.markConnected(saved.id)
                treeChanged()
                await refreshDatabases()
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

    /// Goes by settings from now on. When they changed, what areas kept for the connection (what the account may not do,
    /// the server's clock) is let go of: it was about the server and the account as the old ones reached them.
    private func adopt(_ settings: SavedConnection) {
        var before = saved
        before.lastConnectedAt = settings.lastConnectedAt
        if settings.settings != before.settings { closeAreaStates() }
        saved = settings
    }

    private func closeAreaStates() {
        for state in areaStates.values { (state as? any RelationalAreaState)?.close() }
        areaStates = [:]
    }

    /// Closes the session, and lets go of what areas kept for it. The tabs on it are closed by the workspace first.
    func disconnect() {
        task?.cancel()
        task = nil
        closeAreaStates()
        if let session {
            Task { await session.disconnect() }
        }
        state = .failed("Disconnected.")
    }

    /// Says whether a statement's error means the connection was lost (`DatabaseError.isConnectionFailure`: the server
    /// gone, or a reply that didn't come in time); if so, the connection is marked failed, the explorer and the tabs
    /// say why and offer Retry (which connects again), and its session is closed. Call it with every error a statement
    /// on the connection throws, after letting `CancellationError` through as "stopped":
    /// `if connection.noteFailure(error) { return }`.
    @discardableResult
    func noteFailure(_ error: any Error) -> Bool {
        guard let databaseError = error as? DatabaseError, databaseError.isConnectionFailure, let session else { return false }
        state = .failed(OpenConnection.message(error))
        wasLost = true
        Task { await session.disconnect() }
        treeChanged()
        return true
    }

    // MARK: Databases and the explorer tree

    /// Lists the server's databases again. Areas that make or drop databases call it so the explorer follows.
    func refreshDatabases() async {
        guard let session else { return }
        isLoadingDatabases = true
        treeChanged()
        defer {
            isLoadingDatabases = false
            treeChanged()
        }
        do {
            let all = try await session.databases()
            let settings = saved.relationalSettings
            // The connection's own database as the server compares names: not another whose name differs only in how an
            // accent is written, where the server keeps them apart.
            databases = settings.showsAllDatabases || settings.database.isEmpty
                ? all : all.filter { RelationalDatabaseNames.areSame($0.name, settings.database, kind: kind, dialect: session.dialect) }
            databasesError = nil
        } catch is CancellationError {
            // The session was closed meanwhile (disconnected, or lost and connected again).
            return
        } catch {
            if noteFailure(error) { return }
            databasesError = OpenConnection.message(error)
        }
    }

    /// Reads the explorer tree's top nodes (the kind's `RelationalExplorerTree.roots`).
    func loadExplorerRoots() async {
        guard let session else { return }
        loadingNodes.insert("")
        treeChanged()
        defer {
            loadingNodes.remove("")
            treeChanged()
        }
        do {
            explorerRoots = try await explorerTree(for: session).roots(session: session)
            explorerErrors[""] = nil
        } catch is CancellationError {
            return
        } catch {
            if noteFailure(error) { return }
            explorerErrors[""] = OpenConnection.message(error)
        }
    }

    /// Reads a node's children (again, when they were read before), as it's expanded or refreshed.
    func loadChildren(of node: RelationalExplorerNode) async {
        guard let session else { return }
        loadingNodes.insert(node.id)
        treeChanged()
        defer {
            loadingNodes.remove(node.id)
            treeChanged()
        }
        do {
            explorerChildren[node.id] = try await explorerTree(for: session).children(of: node, session: session)
            explorerErrors[node.id] = nil
        } catch is CancellationError {
            return
        } catch {
            if noteFailure(error) { return }
            explorerErrors[node.id] = OpenConnection.message(error)
        }
    }

    /// Forgets a node's children (and those of the nodes whose IDs continue its path, "db:shop/…" under "db:shop"), so
    /// the explorer reads them again when it shows them.
    func forgetChildren(of nodeID: String) {
        let prefix = nodeID + "/"
        for key in explorerChildren.keys where key == nodeID || key.hasPrefix(prefix) { explorerChildren[key] = nil }
        for key in explorerErrors.keys where key == nodeID || key.hasPrefix(prefix) { explorerErrors[key] = nil }
        treeChanged()
    }

    func treeChanged() { workspace?.treeChanged() }

    // MARK: What areas keep

    /// Something an area keeps for this connection while it's open (a sampler, a cache of what it read), made the first
    /// time it's asked for and let go of when the connection disconnects; one that is a `RelationalAreaState` is told
    /// to close first. Keys start with the area's name: "adminServer.status".
    func areaState<State: AnyObject>(_ key: String, make: () -> State) -> State {
        if let state = areaStates[key] as? State { return state }
        let state = make()
        areaStates[key] = state
        return state
    }
}

/// Something an area keeps for a window or a connection (`areaState(_:make:)`), told when a connection goes and when it
/// must stop.
protocol RelationalAreaState: AnyObject {
    /// A connection in the window was disconnected: let go of what was open on it.
    func disconnected(_ connection: RelationalOpenConnection)
    /// The window is closing, or the connection it was kept for disconnected: stop, and close what's open.
    func close()
}

extension RelationalAreaState {
    func disconnected(_ connection: RelationalOpenConnection) {}

    func close() {}
}

/// What a SQL window needs from a saved connection's settings, whatever its kind.
struct RelationalConnectionSettings {
    /// The database a connection opens first; empty for the login's default.
    var database = ""
    /// Whether the explorer lists every database, or only `database`.
    var showsAllDatabases = true
    /// Whether the explorer leaves out the system's databases and objects.
    var hidesSystemObjects = true
    var isProduction = false
    var isDevelopment = false
}

extension SavedConnection {
    /// The settings a SQL window reads, from the kind's profile.
    var relationalSettings: RelationalConnectionSettings {
        switch settings {
        case .sqlServer(let profile):
            RelationalConnectionSettings(database: profile.database, showsAllDatabases: profile.showsAllDatabases,
                                         hidesSystemObjects: profile.hidesSystemObjects, isProduction: profile.environment == .production,
                                         isDevelopment: profile.environment == .development)
        case .mySQL(let profile):
            RelationalConnectionSettings(database: profile.database, showsAllDatabases: profile.showsAllDatabases,
                                         hidesSystemObjects: !profile.showsSystemDatabases, isProduction: profile.environment == .production,
                                         isDevelopment: profile.environment == .development)
        // A Snowflake profile keeps no environment or database filters: the explorer shows every database, system ones apart.
        case .snowflake(let profile):
            RelationalConnectionSettings(database: profile.database)
        // A Redshift connection reaches one database (`dev` unless it says another); the explorer lists the others it
        // can read across.
        case .redshift(let profile):
            RelationalConnectionSettings(database: profile.effectiveDatabase)
        case .mongoDB, .postgreSQL, .redis, .sqlite, .dynamoDB:
            RelationalConnectionSettings()
        }
    }
}
