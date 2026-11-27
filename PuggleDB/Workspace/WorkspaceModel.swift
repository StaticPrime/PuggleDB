import AppKit
import Observation
import PuggleDBKit

/// The main window's contents: the servers PuggleDB is connected to (the connection tree) and the open tabs.
@Observable
final class WorkspaceModel {
    weak var app: AppModel!
    /// The main window, for the tabs' sheets.
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// Connected servers, in the order they were connected, as the connection tree lists them.
    private(set) var connections: [OpenConnection] = []
    private(set) var tabs: [WorkspaceTab] = []
    var selectedTabID: UUID?
    /// What the connection tree has selected, so the toolbar and menus act on it.
    var treeSelection: TreeSelection?
    /// Bumped when the tree must reload (a connection opened or closed, a database or collection listed).
    private(set) var treeRevision = 0

    var selectedTab: WorkspaceTab? { tabs.first { $0.id == selectedTabID } }

    func connection(_ id: ConnectionProfile.ID) -> OpenConnection? {
        connections.first { $0.id == id }
    }

    // MARK: Connecting

    /// Connects to a saved connection, or brings it forward if it's already connected. The tree shows it straight
    /// away, connecting; it lists its databases once connected, or says why it couldn't.
    @discardableResult
    func connect(_ saved: SavedConnection) -> OpenConnection {
        if let open = connection(saved.id) {
            if case .failed = open.state { open.start() }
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
        if treeSelection?.connectionID == id { treeSelection = nil }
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

    /// Opens a saved query where it runs: a find in a collection tab, an aggregation in the aggregation editor, a
    /// script in a shell, on its target (connecting first if need be) or, without one, on the selected tab's
    /// collection or connection. Returns what went wrong, if anything.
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
}

/// One tab in the main window.
@Observable
final class WorkspaceTab: Identifiable {
    enum Kind {
        case collection(CollectionTabModel)
        case aggregation(AggregationTabModel)
        case shell(ShellTabModel)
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

    var connectionID: ConnectionProfile.ID {
        switch kind {
        case .collection(let model): model.connection.id
        case .aggregation(let model): model.connection.id
        case .shell(let model): model.connection.id
        }
    }

    /// The collection the tab works on (none for a shell).
    var namespace: CollectionNamespace? {
        switch kind {
        case .collection(let model): model.namespace
        case .aggregation(let model): model.namespace
        case .shell: nil
        }
    }

    /// "orders", with the database and connection shown under it.
    var title: String {
        switch kind {
        case .collection(let model): model.namespace.collection
        case .aggregation(let model): model.namespace.collection
        case .shell: "Shell"
        }
    }

    var subtitle: String {
        switch kind {
        case .collection(let model): "\(model.namespace.database) · \(model.connection.name)"
        case .aggregation(let model): "Aggregation · \(model.namespace.database)"
        case .shell(let model): "\(model.database) · \(model.connection.name)"
        }
    }

    var symbol: String {
        switch kind {
        case .collection: "tablecells"
        case .aggregation: "square.stack.3d.up"
        case .shell: "terminal"
        }
    }

    func close() {
        switch kind {
        case .collection(let model): model.close()
        case .aggregation(let model): model.close()
        case .shell(let model): model.close()
        }
    }
}
