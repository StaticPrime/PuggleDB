import Foundation
import Observation
import PuggleDBKit

/// A PostgreSQL server a window is connected to (or connecting to), with what the explorer shows under it: its
/// databases, each database's schemas once it's opened, and each schema's tables, views, functions and sequences once
/// that's opened. Each time it connects it goes by the settings as saved then, which Edit Connection may have changed
/// (`saved` follows them).
@Observable
final class PostgresOpenConnection: Identifiable {
    enum State {
        case connecting
        case connected(any PostgresSession)
        case failed(String)
    }

    /// The settings it last tried to connect with.
    private(set) var saved: SavedConnection
    private(set) var state: State = .connecting
    /// The databases the explorer lists, in name order; nil until they're listed.
    private(set) var databases: [PostgresDatabaseNode]?
    private(set) var databaseError: String?
    private(set) var isLoadingDatabases = false
    private(set) weak var workspace: PostgresWorkspaceModel?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Which of the library's saves of the connection it last tried (`LibraryModel.revisions`).
    @ObservationIgnored private var triedRevision = 0

    init(saved: SavedConnection, workspace: PostgresWorkspaceModel) {
        self.saved = saved
        self.workspace = workspace
    }

    var id: ConnectionProfile.ID { saved.id }
    var name: String { saved.displayName }
    /// The PostgreSQL settings: a PostgreSQL window only ever opens PostgreSQL connections.
    var profile: PostgresProfile { saved.postgreSQL ?? PostgresProfile(id: saved.id, name: saved.name) }
    var isReadOnly: Bool { saved.isReadOnly }

    var session: (any PostgresSession)? {
        if case .connected(let session) = state { session } else { nil }
    }

    /// Where the explorer reads what's in a database.
    var catalog: PostgresExplorerCatalog? { workspace?.app?.postgresCatalog }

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
                guard let profile = settings.postgreSQL else {
                    throw DatabaseError.configuration(message: "This isn’t a PostgreSQL connection.")
                }
                let session = try await app.postgresConnector.connect(PostgresConnectionRequest(profile: profile, secrets: now.secrets))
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
                state = .failed(OpenConnection.message(error))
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

    // MARK: Databases

    /// Lists the databases again (Refresh), keeping the schemas of those already opened. Without "show all
    /// databases", only the connection's own database is listed.
    func loadDatabases() async {
        guard let session else { return }
        isLoadingDatabases = true
        treeChanged()
        defer {
            isLoadingDatabases = false
            treeChanged()
        }
        let profile = profile
        do {
            var infos = try await session.databases()
            if !profile.showsAllDatabases {
                let own = infos.first { ScalarName.same($0.name, profile.initialDatabase) } ?? PGDatabase(name: profile.initialDatabase)
                infos = [own]
            } else if profile.hidesSystemObjects {
                infos.removeAll(where: \.isTemplate)
            }
            setDatabases(infos)
            databaseError = nil
        } catch where !profile.showsAllDatabases {
            // The connection's own database is there whatever the list says.
            setDatabases([PGDatabase(name: profile.initialDatabase)])
            databaseError = nil
        } catch {
            databaseError = OpenConnection.message(error)
        }
    }

    /// Keeps the node of each database still listed, scalar by scalar: of two databases whose names differ only in how an
    /// accent is written, each keeps its own.
    private func setDatabases(_ infos: [PGDatabase]) {
        let old = Dictionary((databases ?? []).map { (ScalarName($0.name), $0) }, uniquingKeysWith: { first, _ in first })
        databases = infos.map { info in
            let node = old[ScalarName(info.name)] ?? PostgresDatabaseNode(name: info.name, connection: self)
            node.info = info
            return node
        }
    }

    /// The database of that name, scalar by scalar: `é` and `e` with U+0301 are two databases.
    func database(_ name: String) -> PostgresDatabaseNode? {
        databases?.first { ScalarName.same($0.name, name) }
    }

    func treeChanged() { workspace?.treeChanged() }
}

/// A database in the explorer, and its schemas once it's been opened.
@Observable
final class PostgresDatabaseNode: Identifiable {
    let name: String
    var info: PGDatabase?
    /// The schemas the explorer lists, in name order; nil until they're listed.
    private(set) var schemas: [PostgresSchemaNode]?
    private(set) var error: String?
    private(set) var isLoading = false
    private weak var connection: PostgresOpenConnection?

    init(name: String, connection: PostgresOpenConnection) {
        self.name = name
        self.connection = connection
    }

    var id: String { name }

    /// Lists the schemas (again), keeping the objects of those already opened. The system schemas are left out when
    /// the connection hides system objects.
    func loadSchemas() async {
        guard let connection, let session = connection.session, let catalog = connection.catalog else { return }
        isLoading = true
        connection.treeChanged()
        defer {
            isLoading = false
            connection.treeChanged()
        }
        do {
            var infos = try await catalog.schemas(name, session)
            if connection.profile.hidesSystemObjects { infos.removeAll(where: \.isSystem) }
            let old = Dictionary((schemas ?? []).map { (ScalarName($0.name), $0) }, uniquingKeysWith: { first, _ in first })
            schemas = infos.map { info in
                let node = old[ScalarName(info.name)] ?? PostgresSchemaNode(info: info, database: name, connection: connection)
                node.info = info
                return node
            }
            error = nil
        } catch {
            self.error = OpenConnection.message(error)
        }
    }

    /// The schema of that name, scalar by scalar.
    func schema(_ name: String) -> PostgresSchemaNode? {
        schemas?.first { ScalarName.same($0.name, name) }
    }
}

/// A schema in the explorer, and what's in it once it's been opened: its tables, views, materialized views and
/// sequences (relations), and its functions.
@Observable
final class PostgresSchemaNode: Identifiable {
    var info: PGSchema
    let database: String
    private(set) var relations: [PGRelation]?
    private(set) var functions: [PGFunction]?
    private(set) var error: String?
    private(set) var isLoading = false
    private weak var connection: PostgresOpenConnection?

    init(info: PGSchema, database: String, connection: PostgresOpenConnection) {
        self.info = info
        self.database = database
        self.connection = connection
    }

    var name: String { info.name }
    var id: String { name }
    var isLoaded: Bool { relations != nil && functions != nil }

    /// Lists what's in the schema (again). The tables whose columns, keys, indexes and triggers the explorer has shown
    /// read those again too, unless `reloadingDetails` is false.
    func loadObjects(reloadingDetails: Bool = true) async {
        guard let connection, let session = connection.session, let catalog = connection.catalog else { return }
        isLoading = true
        connection.treeChanged()
        defer {
            isLoading = false
            connection.treeChanged()
        }
        let schema = name
        let database = database
        do {
            async let relations = catalog.relations(schema, database, session)
            async let functions = catalog.functions(schema, database, session)
            (self.relations, self.functions) = try await (relations, functions)
            error = nil
        } catch {
            self.error = OpenConnection.message(error)
            return
        }
        let names = Set((relations ?? []).map { ScalarName($0.ref.name) })
        details = details.filter { names.contains($0.key) }
        detailErrors = detailErrors.filter { names.contains($0.key) }
        guard reloadingDetails else { return }
        detailErrors = [:]
        for name in details.keys.map(\.text).sorted() { await loadDetails(of: name) }
    }

    /// The relation of that name (scalar by scalar), as the schema last listed it.
    func relation(_ name: String) -> PGRelation? {
        relations?.first { ScalarName.same($0.ref.name, name) }
    }

    // MARK: A relation's columns, keys, indexes and triggers

    /// What the explorer shows under a table or view once it's opened, by the relation's name, scalar by scalar (two
    /// tables whose names differ only in how an accent is written each have their own).
    private(set) var details: [ScalarName: PGTableDetails] = [:]
    /// Why a relation's details couldn't be read, by its name.
    private(set) var detailErrors: [ScalarName: String] = [:]
    private(set) var loadingDetails: Set<ScalarName> = []

    /// Reads a relation's columns, constraints, indexes and triggers (again).
    func loadDetails(of relation: String) async {
        let key = ScalarName(relation)
        guard let connection, let session = connection.session, let catalog = connection.catalog, !loadingDetails.contains(key) else { return }
        loadingDetails.insert(key)
        connection.treeChanged()
        defer {
            loadingDetails.remove(key)
            connection.treeChanged()
        }
        do {
            details[key] = try await catalog.details(PGRelationRef(database: database, schema: name, name: relation), session)
            detailErrors[key] = nil
        } catch {
            detailErrors[key] = OpenConnection.message(error)
        }
    }

    /// Details read elsewhere (a structure tab), so the explorer shows the same.
    func setDetails(_ new: PGTableDetails) {
        details[ScalarName(new.relation.ref.name)] = new
        detailErrors[ScalarName(new.relation.ref.name)] = nil
        connection?.treeChanged()
    }

    /// The relations a folder of the explorer holds: tables (partitioned and foreign ones too), views, materialized
    /// views or sequences.
    func relations(in folder: PostgresObjectFolder) -> [PGRelation] {
        (relations ?? []).filter { folder.holds($0.kind) }
    }
}

/// The folders under a schema in the explorer.
enum PostgresObjectFolder: String, CaseIterable, Hashable {
    case tables = "Tables"
    case views = "Views"
    case materializedViews = "Materialized Views"
    case functions = "Functions"
    case sequences = "Sequences"

    /// Whether relations of this kind go in the folder.
    func holds(_ kind: PGRelationKind) -> Bool {
        switch self {
        case .tables: kind == .table || kind == .partitionedTable || kind == .foreignTable
        case .views: kind == .view
        case .materializedViews: kind == .materializedView
        case .sequences: kind == .sequence
        case .functions: false
        }
    }

    /// A short name for the explorer's row keys.
    var key: String {
        switch self {
        case .tables: "tables"
        case .views: "views"
        case .materializedViews: "matviews"
        case .functions: "functions"
        case .sequences: "sequences"
        }
    }
}

/// What the PostgreSQL explorer reads from a server's catalog: `PostgresCatalog`'s schemas, relations and functions
/// (`live`), or, in debug runs, a sample's. A relation's details and an object's definition come from the server
/// unless a sample gives its own.
nonisolated struct PostgresExplorerCatalog: Sendable {
    var schemas: @Sendable (_ database: String, _ session: any PostgresSession) async throws -> [PGSchema]
    var relations: @Sendable (_ schema: String, _ database: String, _ session: any PostgresSession) async throws -> [PGRelation]
    var functions: @Sendable (_ schema: String, _ database: String, _ session: any PostgresSession) async throws -> [PGFunction]
    /// A table's or view's columns, constraints, indexes and triggers (the explorer's rows under it, and its structure).
    var details: @Sendable (_ relation: PGRelationRef, _ session: any PostgresSession) async throws -> PGTableDetails = { relation, session in
        try await PostgresCatalog.details(of: relation, session: session)
    }
    /// The SQL that creates an object (the DDL tab).
    var definition: @Sendable (_ object: PGObjectRef, _ session: any PostgresSession) async throws -> String = { object, session in
        try await PostgresDDL.definition(of: object, session: session)
    }

    static var live: PostgresExplorerCatalog {
        PostgresExplorerCatalog(
            schemas: { database, session in try await PostgresCatalog.schemas(in: database, session: session) },
            relations: { schema, database, session in try await PostgresCatalog.relations(in: schema, database: database, session: session) },
            functions: { schema, database, session in try await PostgresCatalog.functions(in: schema, database: database, session: session) }
        )
    }
}
