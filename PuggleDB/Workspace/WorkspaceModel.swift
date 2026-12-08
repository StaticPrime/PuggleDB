import AppKit
import Observation
import PuggleDBKit

/// A MongoDB window's contents: the servers it's connected to (the connection tree) and its open tabs. Each window
/// has its own (`MainWindowController.workspace`).
@Observable
final class WorkspaceModel {
    weak var app: AppModel!
    /// The window, for the tabs' sheets.
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// Connected servers, in the order they were connected, as the connection tree lists them.
    private(set) var connections: [OpenConnection] = []
    private(set) var tabs: [WorkspaceTab] = []
    var selectedTabID: UUID?
    /// What the connection tree has selected, so the toolbar and menus act on it: the row selected, or with several
    /// selected, the one clicked last. Set to a row that isn't one of several selected, it's selected alone.
    var treeSelection: TreeSelection? {
        didSet {
            if !treeSelections.isEmpty, treeSelection.map({ !treeSelections.contains($0) }) ?? true { treeSelections = [] }
        }
    }
    /// Every row the connection tree has selected, in its order, when several are (Shift-click, ⌘-click); empty when
    /// one or none is, and `treeSelection` says it all.
    var treeSelections: [TreeSelection] = []
    /// Bumped when the tree must reload (a connection opened or closed, a database or collection listed).
    private(set) var treeRevision = 0

    init(app: AppModel) {
        self.app = app
    }

    var selectedTab: WorkspaceTab? { tabs.first { $0.id == selectedTabID } }

    /// The rows the tree has selected: several, or the one.
    var selectedTreeRows: [TreeSelection] {
        treeSelections.isEmpty ? treeSelection.map { [$0] } ?? [] : treeSelections
    }

    func connection(_ id: ConnectionProfile.ID) -> OpenConnection? {
        connections.first { $0.id == id }
    }

    // MARK: Connecting

    /// Connects to a saved connection, or brings it forward if it's already connected; one that's here but isn't
    /// connected tries the settings given. The tree shows it straight away, connecting; it lists its databases once
    /// connected, or says why it couldn't.
    @discardableResult
    func connect(_ saved: SavedConnection) -> OpenConnection {
        if let open = connection(saved.id) {
            open.start(with: saved)
            treeSelection = .connection(open.id)
            return open
        }
        let open = OpenConnection(saved: saved, workspace: self)
        connections.append(open)
        treeSelection = .connection(open.id)
        treeChanged()
        open.start()
        return open
    }

    /// Disconnects and removes the connection from the tree, closing its tabs.
    func disconnect(_ id: ConnectionProfile.ID) {
        guard let open = connection(id) else { return }
        for tab in tabs where tab.connectionID == id { closeTab(tab.id) }
        open.disconnect()
        connections.removeAll { $0.id == id }
        let others = treeSelections.filter { $0.connectionID != id }
        treeSelections = others.count > 1 ? others : []
        if treeSelection?.connectionID == id { treeSelection = others.last }
        treeChanged()
    }

    func treeChanged() { treeRevision &+= 1 }

    // MARK: Tabs

    /// Opens a collection in a new tab (or selects the tab already showing it, when `reuse` is set).
    @discardableResult
    func openCollection(_ namespace: CollectionNamespace, in connection: OpenConnection, reuse: Bool = false) -> CollectionTabModel? {
        if reuse, let tab = tabs.first(where: { $0.collection?.namespace == namespace && $0.connectionID == connection.id }) {
            selectedTabID = tab.id
            return tab.collection
        }
        guard let session = connection.session else { return nil }
        let model = CollectionTabModel(namespace: namespace, connection: connection, session: session, settings: app.settings, queries: app.queries)
        model.hostWindow = hostWindow
        let tab = WorkspaceTab(kind: .collection(model))
        tabs.append(tab)
        selectedTabID = tab.id
        if app.settings.runsQueryOnOpen { model.run() }
        return model
    }

    /// Opens the aggregation editor on a collection, with a pipeline or a first `$match` stage.
    @discardableResult
    func openAggregation(_ namespace: CollectionNamespace, in connection: OpenConnection, query: AggregationQuery? = nil) -> AggregationTabModel? {
        guard let session = connection.session else { return nil }
        let model = AggregationTabModel(namespace: namespace, connection: connection, session: session, settings: app.settings, queries: app.queries, query: query)
        model.hostWindow = hostWindow
        let tab = WorkspaceTab(kind: .aggregation(model))
        tabs.append(tab)
        selectedTabID = tab.id
        return model
    }

    /// Opens a shell on a connection, its `db` the database given, with a script ready to run (not run).
    @discardableResult
    func openShell(in connection: OpenConnection, database: String, script: String = "") -> ShellTabModel? {
        guard let session = connection.session else { return nil }
        let model = ShellTabModel(connection: connection, session: session, database: database, script: script, settings: app.settings, queries: app.queries)
        model.hostWindow = hostWindow
        let tab = WorkspaceTab(kind: .shell(model))
        tabs.append(tab)
        selectedTabID = tab.id
        return model
    }

    /// Opens a SQL tab on a database, with statements ready to run (not run).
    @discardableResult
    func openSQL(in connection: OpenConnection, database: String, script: String = "") -> SQLTabModel? {
        guard let session = connection.session else { return nil }
        let model = SQLTabModel(connection: connection, session: session, database: database, script: script, settings: app.settings, queries: app.queries)
        model.hostWindow = hostWindow
        add(WorkspaceTab(kind: .sql(model)))
        return model
    }

    /// Opens the Schema Explorer on a collection.
    @discardableResult
    func openSchema(_ namespace: CollectionNamespace, in connection: OpenConnection) -> SchemaExplorerModel? {
        if let tab = tabs.first(where: { $0.schema?.namespace == namespace && $0.connectionID == connection.id }) {
            selectedTabID = tab.id
            return tab.schema
        }
        guard let session = connection.session else { return nil }
        let model = SchemaExplorerModel(namespace: namespace, connection: connection, session: session, app: app)
        model.hostWindow = hostWindow
        add(WorkspaceTab(kind: .schema(model)))
        return model
    }

    /// Opens Compare with a source (and a target, when one's given).
    @discardableResult
    func openCompare(_ source: CompareModel.Side, target: CompareModel.Side? = nil) -> CompareModel? {
        guard let connection = connection(source.connectionID), connection.session != nil else { return nil }
        let model = CompareModel(app: app, source: source, target: target)
        model.hostWindow = hostWindow
        add(WorkspaceTab(kind: .compare(model, connection)))
        return model
    }

    /// Opens the Query Profiler on a database (one per database), on a collection's operations when one's given.
    @discardableResult
    func openProfiler(_ database: String, in connection: OpenConnection, collection: String? = nil) -> ProfilerModel? {
        if let tab = tabs.first(where: { $0.profiler?.database == database && $0.connectionID == connection.id }), let model = tab.profiler {
            selectedTabID = tab.id
            model.collection = collection
            model.load()
            return model
        }
        guard let session = connection.session else { return nil }
        let model = ProfilerModel(database: database, connection: connection, session: session, app: app, collection: collection)
        model.hostWindow = hostWindow
        add(WorkspaceTab(kind: .profiler(model)))
        return model
    }

    /// Opens the Index Manager on a collection (or brings forward the one already open).
    @discardableResult
    func openIndexes(_ namespace: CollectionNamespace, in connection: OpenConnection) -> IndexManagerModel? {
        if let tab = tabs.first(where: { $0.indexes?.namespace == namespace && $0.connectionID == connection.id }) {
            selectedTabID = tab.id
            tab.indexes?.load()
            return tab.indexes
        }
        guard let session = connection.session else { return nil }
        let model = IndexManagerModel(namespace: namespace, connection: connection, session: session)
        model.hostWindow = hostWindow
        add(WorkspaceTab(kind: .indexes(model)))
        return model
    }

    /// Opens Manage Users on a database.
    @discardableResult
    func openUsers(_ database: String, in connection: OpenConnection) -> UsersTabModel? {
        if let tab = tabs.first(where: { $0.users?.database == database && $0.connectionID == connection.id }) {
            selectedTabID = tab.id
            return tab.users
        }
        guard let session = connection.session else { return nil }
        let model = UsersTabModel(database: database, connection: connection, session: session)
        model.hostWindow = hostWindow
        add(WorkspaceTab(kind: .users(model)))
        return model
    }

    /// Opens Manage Roles on a database.
    @discardableResult
    func openRoles(_ database: String, in connection: OpenConnection) -> RolesTabModel? {
        if let tab = tabs.first(where: { $0.roles?.database == database && $0.connectionID == connection.id }) {
            selectedTabID = tab.id
            return tab.roles
        }
        guard let session = connection.session else { return nil }
        let model = RolesTabModel(database: database, connection: connection, session: session)
        model.hostWindow = hostWindow
        add(WorkspaceTab(kind: .roles(model)))
        return model
    }

    /// Opens the Server Status tab on a connection (one per connection), on a pane; Current Operations may be limited
    /// to a database or collection.
    @discardableResult
    func openServerStatus(in connection: OpenConnection, pane: ServerStatusModel.Pane = .charts, namespace: String? = nil) -> ServerStatusModel? {
        if let tab = tabs.first(where: { $0.serverStatus != nil && $0.connectionID == connection.id }), let model = tab.serverStatus {
            selectedTabID = tab.id
            model.pane = pane
            if pane == .operations {
                model.filter.namespace = namespace
                model.refreshOperations()
            }
            return model
        }
        guard let session = connection.session else { return nil }
        let model = ServerStatusModel(connection: connection, session: session, pane: pane, namespace: namespace)
        model.hostWindow = hostWindow
        add(WorkspaceTab(kind: .serverStatus(model)))
        return model
    }

    /// Opens a GridFS bucket's files.
    @discardableResult
    func openGridFS(_ bucket: String, database: String, in connection: OpenConnection) -> GridFSTabModel? {
        if let tab = tabs.first(where: { $0.gridFS.map { $0.bucket.name == bucket && $0.bucket.database == database } == true && $0.connectionID == connection.id }) {
            selectedTabID = tab.id
            return tab.gridFS
        }
        guard let session = connection.session else { return nil }
        let model = GridFSTabModel(bucket: GridFSBucket(session: session, database: database, name: bucket), connection: connection, operations: app.operations)
        model.hostWindow = hostWindow
        add(WorkspaceTab(kind: .gridFS(model)))
        return model
    }

    private func add(_ tab: WorkspaceTab) {
        tabs.append(tab)
        selectedTabID = tab.id
    }

    /// Opens a saved query where it runs: a find in a collection tab, an aggregation in the aggregation editor, a
    /// script in a shell, on its target (connecting first if need be) or, without one, on the selected tab's
    /// collection or connection. Returns what went wrong, if anything. (`AppModel.load` picks the window.)
    func load(_ query: SavedQuery) -> String? {
        let selected = selectedTab
        let connection: OpenConnection?
        if let target = query.target, let id = target.connectionID, let saved = app.library.connections.first(where: { $0.id == id }) {
            connection = self.connection(id) ?? connect(saved)
        } else if query.target != nil {
            return "Its connection, “\(query.target?.connectionName ?? "")”, isn’t in the Connection Manager any more."
        } else {
            connection = selected.flatMap { self.connection($0.connectionID) }
        }
        guard let connection else { return "Open a collection first: the query has no target of its own." }
        let namespace = query.target.flatMap { target in target.collection.map { CollectionNamespace(database: target.database, collection: $0) } }
            ?? selected?.namespace
        let database = query.target?.database ?? selected?.namespace?.database ?? connection.profile.defaultDatabase ?? "test"
        Task { @MainActor [weak self] in
            // A connection that's still connecting gets a few seconds.
            for _ in 0..<100 where connection.session == nil {
                if case .failed = connection.state { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard let self, connection.session != nil else { return }
            switch query.body {
            case .find(let text):
                guard let namespace else { return }
                let model = (query.target == nil ? selected?.collection.flatMap { $0.namespace == namespace ? $0 : nil } : nil)
                    ?? openCollection(namespace, in: connection, reuse: true)
                model?.query = text
                model?.savedQueryID = query.id
                model?.run()
            case .aggregation(let aggregation):
                guard let namespace else { return }
                openAggregation(namespace, in: connection, query: aggregation)?.markSaved(as: query.id)
            case .script(let script):
                openShell(in: connection, database: database, script: script)?.markSaved(as: query.id)
            case .sql(let sql):
                openSQL(in: connection, database: database, script: sql)?.markSaved(as: query.id)
            case .postgreSQL, .redis, .redisSearch, .sqlServer, .mySQL, .sqlite, .snowflake, .redshift, .dynamoDBPartiQL, .dynamoDBRequest:
                // PostgreSQL, Redis, SQL Server, MySQL, SQLite, Snowflake, Amazon Redshift and Amazon DynamoDB queries open in
                // windows of their own kind (`AppModel.load` sends them there).
                break
            }
        }
        return nil
    }

    func closeTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[index].close()
        tabs.remove(at: index)
        if selectedTabID == id {
            selectedTabID = tabs.indices.contains(index) ? tabs[index].id : tabs.last?.id
        }
    }

    func moveTab(_ id: UUID, to index: Int) {
        guard let from = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs.remove(at: from)
        tabs.insert(tab, at: min(max(0, index > from ? index - 1 : index), tabs.count))
    }

    func selectTab(offset: Int) {
        guard !tabs.isEmpty else { return }
        let current = tabs.firstIndex { $0.id == selectedTabID } ?? 0
        selectedTabID = tabs[(current + offset + tabs.count) % tabs.count].id
    }

    /// Tabs on a collection that was dropped or renamed away close; a database dropped closes all of its tabs.
    func closeTabs(where shouldClose: (WorkspaceTab) -> Bool) {
        for tab in tabs where shouldClose(tab) { closeTab(tab.id) }
    }
}

extension WorkspaceModel: TabStripModel {
    func connectionColor(of tab: WorkspaceTab) -> ConnectionColor? {
        connection(tab.connectionID)?.profile.color
    }
}

/// What's selected in the connection tree.
enum TreeSelection: Hashable {
    case connection(ConnectionProfile.ID)
    case database(ConnectionProfile.ID, String)
    case collection(ConnectionProfile.ID, CollectionNamespace)
    /// A GridFS bucket: its database and its name ("fs").
    case bucket(ConnectionProfile.ID, String, String)

    var connectionID: ConnectionProfile.ID {
        switch self {
        case .connection(let id), .database(let id, _), .collection(let id, _), .bucket(let id, _, _): id
        }
    }

    var database: String? {
        switch self {
        case .connection: nil
        case .database(_, let name), .bucket(_, let name, _): name
        case .collection(_, let namespace): namespace.database
        }
    }

    /// The collection selected, for the commands that change collections (a bucket's aren't changed one by one).
    var namespace: CollectionNamespace? {
        if case .collection(_, let namespace) = self { namespace } else { nil }
    }

    /// What opens in a tab: the collection, or a bucket's `.files` collection.
    var openableNamespace: CollectionNamespace? {
        switch self {
        case .collection(_, let namespace): namespace
        case .bucket(_, let database, let bucket): CollectionNamespace(database: database, collection: bucket + ".files")
        default: nil
        }
    }

    /// A collection, view or GridFS bucket: what several rows selected together are copied, exported and dropped as.
    var isCollectionLevel: Bool {
        switch self {
        case .collection, .bucket: true
        case .connection, .database: false
        }
    }

    /// The collections it stands for: a collection's (or view's) own, a bucket's two; none for a database or connection.
    var collectionNamespaces: [CollectionNamespace] {
        switch self {
        case .collection(_, let namespace): [namespace]
        case .bucket(_, let database, let bucket): [".files", ".chunks"].map { CollectionNamespace(database: database, collection: bucket + $0) }
        case .connection, .database: []
        }
    }
}

/// One tab in a MongoDB window.
@Observable
final class WorkspaceTab: Identifiable, TabStripTab {
    enum Kind {
        case collection(CollectionTabModel)
        case aggregation(AggregationTabModel)
        case shell(ShellTabModel)
        case sql(SQLTabModel)
        case indexes(IndexManagerModel)
        case schema(SchemaExplorerModel)
        /// A comparison, shown under its source's connection.
        case compare(CompareModel, OpenConnection)
        case profiler(ProfilerModel)
        case users(UsersTabModel)
        case roles(RolesTabModel)
        case serverStatus(ServerStatusModel)
        case gridFS(GridFSTabModel)
    }

    let id = UUID()
    let kind: Kind

    init(kind: Kind) {
        self.kind = kind
    }

    var collection: CollectionTabModel? {
        if case .collection(let model) = kind { model } else { nil }
    }

    var aggregation: AggregationTabModel? {
        if case .aggregation(let model) = kind { model } else { nil }
    }

    var shell: ShellTabModel? {
        if case .shell(let model) = kind { model } else { nil }
    }

    var sql: SQLTabModel? {
        if case .sql(let model) = kind { model } else { nil }
    }

    var indexes: IndexManagerModel? {
        if case .indexes(let model) = kind { model } else { nil }
    }

    var users: UsersTabModel? {
        if case .users(let model) = kind { model } else { nil }
    }

    var schema: SchemaExplorerModel? {
        if case .schema(let model) = kind { model } else { nil }
    }

    var compare: CompareModel? {
        if case .compare(let model, _) = kind { model } else { nil }
    }

    var profiler: ProfilerModel? {
        if case .profiler(let model) = kind { model } else { nil }
    }

    var roles: RolesTabModel? {
        if case .roles(let model) = kind { model } else { nil }
    }

    var serverStatus: ServerStatusModel? {
        if case .serverStatus(let model) = kind { model } else { nil }
    }

    var gridFS: GridFSTabModel? {
        if case .gridFS(let model) = kind { model } else { nil }
    }

    var connectionID: ConnectionProfile.ID {
        switch kind {
        case .collection(let model): model.connection.id
        case .aggregation(let model): model.connection.id
        case .shell(let model): model.connection.id
        case .sql(let model): model.connection.id
        case .indexes(let model): model.connection.id
        case .schema(let model): model.connection.id
        case .compare(_, let connection): connection.id
        case .profiler(let model): model.connection.id
        case .users(let model): model.connection.id
        case .roles(let model): model.connection.id
        case .serverStatus(let model): model.connection.id
        case .gridFS(let model): model.connection.id
        }
    }

    /// The collection the tab works on (none for a shell or a database's tools).
    var namespace: CollectionNamespace? {
        switch kind {
        case .collection(let model): model.namespace
        case .aggregation(let model): model.namespace
        case .indexes(let model): model.namespace
        case .schema(let model): model.namespace
        case .shell, .sql, .compare, .profiler, .users, .roles, .serverStatus, .gridFS: nil
        }
    }

    /// The database the tab works on, for closing tabs when it's dropped.
    var database: String? {
        switch kind {
        case .shell(let model): model.database
        case .sql(let model): model.database
        case .profiler(let model): model.database
        case .users(let model): model.database
        case .roles(let model): model.database
        case .gridFS(let model): model.bucket.database
        default: namespace?.database
        }
    }

    /// "orders", with the database and connection shown under it.
    var title: String {
        switch kind {
        case .collection(let model): model.namespace.collection
        case .aggregation(let model): model.namespace.collection
        case .shell: "Shell"
        case .sql(let model): model.translation?.collection ?? "SQL"
        case .indexes(let model): model.namespace.collection
        case .schema(let model): model.namespace.collection
        case .compare(let model, _): model.source.map { $0.namespace.collection } ?? "Compare"
        case .profiler: "Query Profiler"
        case .users: "Users"
        case .roles: "Roles"
        case .serverStatus: "Server Status"
        case .gridFS(let model): model.bucket.name
        }
    }

    var subtitle: String {
        switch kind {
        case .collection(let model): "\(model.namespace.database) · \(model.connection.name)"
        case .aggregation(let model): "Aggregation · \(model.namespace.database)"
        case .shell(let model): "\(model.database) · \(model.connection.name)"
        case .sql(let model): "SQL · \(model.database)"
        case .indexes(let model): "Indexes · \(model.namespace.database)"
        case .schema(let model): "Schema · \(model.namespace.database)"
        case .compare(let model, _): "Compare · " + (model.target.map { $0.namespace.description } ?? "choose a target")
        case .profiler(let model): "\(model.database) · \(model.connection.name)"
        case .users(let model): "\(model.database) · \(model.connection.name)"
        case .roles(let model): "\(model.database) · \(model.connection.name)"
        case .serverStatus(let model): model.connection.name
        case .gridFS(let model): "GridFS · \(model.bucket.database)"
        }
    }

    var symbol: String {
        switch kind {
        case .collection: "tablecells"
        case .aggregation: "square.stack.3d.up"
        case .shell: "terminal"
        case .sql: "text.word.spacing"
        case .indexes: "list.number"
        case .schema: "chart.bar.doc.horizontal"
        case .compare: "arrow.left.arrow.right"
        case .profiler: "stopwatch"
        case .users: "person.2"
        case .roles: "person.badge.key"
        case .serverStatus: "gauge.with.dots.needle.33percent"
        case .gridFS: "doc.on.doc"
        }
    }

    func close() {
        switch kind {
        case .collection(let model): model.close()
        case .aggregation(let model): model.close()
        case .shell(let model): model.close()
        case .sql(let model): model.close()
        case .serverStatus(let model): model.close()
        case .gridFS(let model): model.close()
        case .compare(let model, _): model.stop()
        case .schema(let model): model.stop()
        case .indexes, .profiler, .users, .roles: break
        }
    }
}
