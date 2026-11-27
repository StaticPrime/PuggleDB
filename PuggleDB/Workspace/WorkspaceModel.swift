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
        let model = CollectionTabModel(namespace: namespace, connection: connection, session: session, settings: app.settings)
        model.hostWindow = hostWindow
        let tab = WorkspaceTab(kind: .collection(model))
        tabs.append(tab)
        selectedTabID = tab.id
        if app.settings.runsQueryOnOpen { model.run() }
        return model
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
    }

    let id = UUID()
    let kind: Kind

    init(kind: Kind) {
        self.kind = kind
    }

    var collection: CollectionTabModel? {
        if case .collection(let model) = kind { model } else { nil }
    }

    var connectionID: ConnectionProfile.ID {
        switch kind {
        case .collection(let model): model.connection.id
        }
    }

    /// "orders", with the database and connection shown under it.
    var title: String {
        switch kind {
        case .collection(let model): model.namespace.collection
        }
    }

    var subtitle: String {
        switch kind {
        case .collection(let model): "\(model.namespace.database) · \(model.connection.name)"
        }
    }

    var symbol: String {
        switch kind {
        case .collection: "tablecells"
        }
    }

    func close() {
        switch kind {
        case .collection(let model): model.close()
        }
    }
}
