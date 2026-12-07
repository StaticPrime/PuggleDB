import Foundation
import Observation
import PuggleDBKit

/// A server PuggleDB is connected to (or connecting to), with what the connection tree shows under it: its
/// databases, and each database's collections once it's opened. Each time it connects it goes by the settings as saved
/// then, which Edit Connection may have changed (`saved` follows them).
@Observable
final class OpenConnection: Identifiable {
    enum State {
        case connecting
        case connected(any MongoSession)
        case failed(String)
    }

    /// The settings it last tried to connect with.
    private(set) var saved: SavedConnection
    private(set) var state: State = .connecting
    /// The databases, in the server's order; nil until they're listed.
    private(set) var databases: [DatabaseNode]?
    private(set) var databaseError: String?
    private(set) var isLoadingDatabases = false
    private(set) weak var workspace: WorkspaceModel?
    private var task: Task<Void, Never>?
    /// Which of the library's saves of the connection it last tried (`LibraryModel.revisions`).
    @ObservationIgnored private var triedRevision = 0

    init(saved: SavedConnection, workspace: WorkspaceModel) {
        self.saved = saved
        self.workspace = workspace
    }

    var id: ConnectionProfile.ID { saved.id }
    var name: String { saved.displayName }
    /// The MongoDB settings: a workspace only ever opens MongoDB connections (PostgreSQL ones open in a window of
    /// their own).
    var profile: ConnectionProfile { saved.mongoDB ?? ConnectionProfile(id: saved.id, name: saved.name) }

    var session: (any MongoSession)? {
        if case .connected(let session) = state { session } else { nil }
    }

    var isReadOnly: Bool { saved.isReadOnly }

    // MARK: Connecting

    /// Connects (again, after a failure) with the settings and secrets as saved now, then lists the databases.
    func start() {
        task?.cancel()
        if let now = workspace?.app?.library[id] { saved = now }
        triedRevision = workspace?.app?.library.revisions[id] ?? 0
        state = .connecting
        workspace?.treeChanged()
        guard let app = workspace?.app else { return }
        let saved = saved
        task = Task { [weak self] in
            do {
                // The settings are read with the secrets, so a password just saved goes only where it was saved for.
                let now = try await app.library.settingsAndSecrets(for: saved.id)
                try Task.checkCancellation()
                let settings = now.saved ?? saved
                self?.saved = settings
                self?.triedRevision = now.revision
                guard let profile = settings.mongoDB else { throw DatabaseError.configuration(message: "This isn’t a MongoDB connection.") }
                let session = try await app.connector.connect(ConnectionRequest(profile: profile, secrets: now.secrets))
                guard let self, !Task.isCancelled else {
                    await session.disconnect()
                    return
                }
                state = .connected(session)
                app.library.markConnected(saved.id)
                workspace?.treeChanged()
                await loadDatabases()
            } catch {
                // An attempt that was stopped, for another to take its place, says nothing.
                guard let self, !(error is CancellationError), !Task.isCancelled else { return }
                state = .failed(Self.message(error))
                workspace?.treeChanged()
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
        saved = settings
        start()
    }

    func disconnect() {
        task?.cancel()
        task = nil
        if let session {
            Task { await session.disconnect() }
        }
        state = .failed("Disconnected.")
    }

    // MARK: Databases and collections

    /// Lists the databases again (Refresh), keeping the collections of those already opened.
    func loadDatabases() async {
        guard let session else { return }
        isLoadingDatabases = true
        workspace?.treeChanged()
        defer {
            isLoadingDatabases = false
            workspace?.treeChanged()
        }
        do {
            let infos = try await session.databases()
            let old = Dictionary((databases ?? []).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            databases = infos.map { info in
                let node = old[info.name] ?? DatabaseNode(name: info.name, connection: self)
                node.info = info
                return node
            }
            databaseError = nil
        } catch {
            databaseError = Self.message(error)
        }
    }

    /// The database of that name, scalar by scalar: `é` and `e` with U+0301 are two databases.
    func database(_ name: String) -> DatabaseNode? {
        databases?.first { ScalarName.same($0.name, name) }
    }

    /// Adds a database the server doesn't list yet (one made in PuggleDB holds nothing until a collection is added).
    @discardableResult
    func addDatabaseNode(_ name: String) -> DatabaseNode {
        if let node = database(name) { return node }
        let node = DatabaseNode(name: name, connection: self)
        databases = (databases ?? []) + [node]
        workspace?.treeChanged()
        return node
    }

    func removeDatabaseNode(_ name: String) {
        databases?.removeAll { $0.name == name }
        workspace?.treeChanged()
    }

    func treeChanged() { workspace?.treeChanged() }

    /// A readable sentence for an error from the server or the network.
    static func message(_ error: any Error) -> String {
        // Snowflake's "No active warehouse" (000606) says what to do.
        if SnowflakeWords.isNoWarehouse(error) { return SnowflakeWords.noWarehouse }
        if let error = error as? LocalizedError, let description = error.errorDescription { return description }
        return error.localizedDescription
    }
}

/// A database in the connection tree, and its collections once it's been opened.
@Observable
final class DatabaseNode: Identifiable {
    let name: String
    var info: DatabaseInfo?
    /// Collections, views and buckets, sorted by name; nil until they're listed.
    private(set) var collections: [CollectionInfo]?
    private(set) var error: String?
    private(set) var isLoading = false
    /// Each collection's indexes, once its Indexes folder in the tree has been opened (or the Index Manager listed
    /// them), by collection name.
    private(set) var indexes: [String: [IndexInfo]] = [:]
    /// Why a collection's indexes couldn't be listed.
    private(set) var indexErrors: [String: String] = [:]
    private weak var connection: OpenConnection?

    init(name: String, connection: OpenConnection) {
        self.name = name
        self.connection = connection
    }

    var id: String { name }

    /// Lists the collections (again).
    func loadCollections() async {
        guard let session = connection?.session else { return }
        isLoading = true
        connection?.treeChanged()
        defer {
            isLoading = false
            connection?.treeChanged()
        }
        do {
            collections = try await session.collections(in: name)
            error = nil
        } catch {
            self.error = OpenConnection.message(error)
        }
    }

    /// Lists a collection's indexes (again), for its Indexes folder in the tree.
    func loadIndexes(_ collection: String) async {
        guard let session = connection?.session else { return }
        do {
            setIndexes(try await session.indexes(of: CollectionNamespace(database: name, collection: collection)), for: collection)
        } catch {
            indexErrors[collection] = OpenConnection.message(error)
            connection?.treeChanged()
        }
    }

    /// Keeps a collection's indexes as just listed, so the tree shows them.
    func setIndexes(_ list: [IndexInfo], for collection: String) {
        indexes[collection] = list
        indexErrors[collection] = nil
        connection?.treeChanged()
    }

    /// Ordinary collections, time-series collections and views, without the system ones or GridFS buckets' files
    /// and chunks.
    var userCollections: [CollectionInfo] {
        let buckets = Set(gridFSBuckets)
        return (collections ?? []).filter { info in
            !info.isSystem && !(info.gridFSBucket.map(buckets.contains) ?? false)
        }
    }

    var systemCollections: [CollectionInfo] {
        (collections ?? []).filter(\.isSystem)
    }

    /// GridFS buckets, by name, each with its `.files` and `.chunks` collections.
    var gridFSBuckets: [String] {
        let files = Set((collections ?? []).filter { $0.name.hasSuffix(".files") }.compactMap(\.gridFSBucket))
        let chunks = Set((collections ?? []).filter { $0.name.hasSuffix(".chunks") }.compactMap(\.gridFSBucket))
        return files.intersection(chunks).sorted()
    }
}
