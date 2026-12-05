import AppKit
import Observation
import PuggleDBKit

/// A Redis window's contents: the servers it's connected to (the explorer), its open tabs, and the window-wide panels
/// (the bottom drawer, the right inspector and the toolbar's overview). Each Redis window has its own
/// (`RedisWindowController.workspace`).
///
/// Tabs open through the `open…` methods, which bring forward a tab that shows the same thing: one Browser, one Search
/// and one Database Analysis per connection and logical database, one of each server tool per connection, and any
/// number of Workbenches.
@Observable
final class RedisWorkspaceModel {
    weak var app: AppModel!
    /// The window, for the tabs' sheets.
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// Connected servers, in the order they were connected, as the explorer lists them.
    private(set) var connections: [RedisOpenConnection] = []
    private(set) var tabs: [RedisTab] = []
    var selectedTabID: UUID?
    /// What the explorer has selected, so the toolbar and menus act on it: the row selected, or with several selected,
    /// the one clicked last. Set to a row that isn't one of several selected, it's selected alone.
    var treeSelection: RedisTreeSelection? {
        didSet {
            if !treeSelections.isEmpty, treeSelection.map({ !treeSelections.contains($0) }) ?? true { treeSelections = [] }
        }
    }
    /// Every row the explorer has selected, in its order, when several are (Shift-click, ⌘-click); empty when one or
    /// none is, and `treeSelection` says it all.
    var treeSelections: [RedisTreeSelection] = []
    /// Bumped when the explorer must reload (a connection opened or closed, the keyspace or an index list read).
    private(set) var treeRevision = 0
    /// The bottom drawer: the CLI, the Command Helper and the Profiler.
    let drawer: RedisDrawerModel
    /// The right inspector: Tips and Tutorials.
    let inspector: RedisInspectorModel
    /// The toolbar's overview of the connection in front.
    let overview: RedisOverviewModel
    /// The format the window's Browsers show values in (Value ▸ Format): one choice for the whole window, starting as
    /// the one chosen last (`AppSettings.redisValueFormat`).
    var valueFormat: RedisValueFormat = .unicode

    init(app: AppModel) {
        self.app = app
        valueFormat = app.settings.redisValueFormat
        drawer = RedisDrawerModel()
        inspector = RedisInspectorModel()
        overview = RedisOverviewModel()
        drawer.workspace = self
        inspector.workspace = self
        overview.workspace = self
    }

    var selectedTab: RedisTab? { tabs.first { $0.id == selectedTabID } }

    /// The rows the explorer has selected: several, or the one.
    var selectedTreeRows: [RedisTreeSelection] {
        treeSelections.isEmpty ? treeSelection.map { [$0] } ?? [] : treeSelections
    }

    func connection(_ id: ConnectionProfile.ID) -> RedisOpenConnection? {
        connections.first { $0.id == id }
    }

    /// The connection in front: the selected tab's, else the explorer's, else the window's only one. The toolbar's
    /// database picker and overview, the drawer's panels and the inspector follow it. (Commands act on the explorer's
    /// selection first: see `RedisWindowController.selectedConnection`.)
    var frontConnection: RedisOpenConnection? {
        if let tab = selectedTab { return tab.connection }
        if let id = treeSelection?.connectionID { return connection(id) }
        return connections.count == 1 ? connections.first : nil
    }

    /// The logical database in front: the selected tab's, when it works in one; else the explorer's selection's (on the
    /// front connection); else the front connection's own.
    var frontDatabase: Int? {
        guard let connection = frontConnection else { return nil }
        if let tab = selectedTab, let database = tab.database { return database }
        if let selection = treeSelection, selection.connectionID == connection.id, let database = selection.database { return database }
        return connection.profile.database
    }

    // MARK: Connecting

    /// Connects to a saved connection, or brings it forward if it's already connected; one that's here but isn't
    /// connected tries the settings given. The explorer shows it straight away, connecting; it lists its databases once
    /// connected, or says why it couldn't. `connector` replaces the app's (the self-test's made-up server).
    @discardableResult
    func connect(_ saved: SavedConnection, using connector: (any RedisConnector)? = nil) -> RedisOpenConnection {
        if let open = connection(saved.id) {
            open.start(with: saved)
            treeSelection = .connection(open.id)
            return open
        }
        let open = RedisOpenConnection(saved: saved, workspace: self, connector: connector)
        connections.append(open)
        treeSelection = .connection(open.id)
        treeChanged()
        open.start()
        return open
    }

    /// Disconnects and removes the connection from the explorer, closing its tabs; the drawer's panels and the inspector
    /// let go of it too.
    func disconnect(_ id: ConnectionProfile.ID) {
        guard let open = connection(id) else { return }
        for tab in tabs where tab.connection.id == id { removeTab(tab.id) }
        drawer.disconnected(open)
        inspector.disconnected(open)
        overview.disconnected(open)
        open.disconnect()
        connections.removeAll { $0.id == id }
        let others = treeSelections.filter { $0.connectionID != id }
        treeSelections = others.count > 1 ? others : []
        if treeSelection?.connectionID == id { treeSelection = others.last }
        treeChanged()
    }

    /// Closes the window-wide panels' connections and stops their polling: the window is closing.
    func closePanels() {
        drawer.close()
        inspector.close()
        overview.close()
    }

    func treeChanged() { treeRevision &+= 1 }

    // MARK: Opening tabs

    /// Opens a logical database's Browser, or brings forward the one already showing it.
    @discardableResult
    func openBrowser(in connection: RedisOpenConnection, database: Int) -> RedisBrowserModel {
        if let model = existingTab(.browser, in: connection, database: database)?.browser {
            return model
        }
        let model = RedisBrowserModel(connection: connection, database: database)
        add(RedisTab(kind: .browser(model), connection: connection))
        return model
    }

    /// Opens a new Workbench on a logical database, with commands ready to run (not run).
    @discardableResult
    func openWorkbench(in connection: RedisOpenConnection, database: Int, script: String = "") -> RedisWorkbenchModel {
        let model = RedisWorkbenchModel(connection: connection, database: database)
        if !script.isEmpty { model.script = script }
        add(RedisTab(kind: .workbench(model), connection: connection))
        return model
    }

    /// Opens a logical database's Search, or brings forward the one already showing it.
    @discardableResult
    func openSearch(in connection: RedisOpenConnection, database: Int) -> RedisSearchModel {
        if let model = existingTab(.search, in: connection, database: database)?.search {
            return model
        }
        let model = RedisSearchModel(connection: connection, database: database)
        add(RedisTab(kind: .search(model), connection: connection))
        return model
    }

    /// Opens a logical database's Database Analysis, or brings forward the one already showing it.
    @discardableResult
    func openAnalysis(in connection: RedisOpenConnection, database: Int) -> RedisAnalysisModel {
        if let tab = existingTab(.analysis, in: connection, database: database), case .analysis(let model) = tab.kind {
            return model
        }
        let model = RedisAnalysisModel(connection: connection, database: database)
        add(RedisTab(kind: .analysis(model), connection: connection))
        return model
    }

    /// Opens the server's Slow Log, or brings forward the one already open on the connection.
    @discardableResult
    func openSlowLog(in connection: RedisOpenConnection) -> RedisSlowLogModel {
        if let tab = existingTab(.slowLog, in: connection), case .slowLog(let model) = tab.kind { return model }
        let model = RedisSlowLogModel(connection: connection)
        add(RedisTab(kind: .slowLog(model), connection: connection))
        return model
    }

    /// Opens Pub/Sub on the connection, or brings forward the one already open.
    @discardableResult
    func openPubSub(in connection: RedisOpenConnection) -> RedisPubSubModel {
        if let tab = existingTab(.pubSub, in: connection), case .pubSub(let model) = tab.kind { return model }
        let model = RedisPubSubModel(connection: connection)
        add(RedisTab(kind: .pubSub(model), connection: connection))
        return model
    }

    /// Opens Cluster Details on the connection, or brings forward the one already open.
    @discardableResult
    func openCluster(in connection: RedisOpenConnection) -> RedisClusterModel {
        if let tab = existingTab(.cluster, in: connection), case .cluster(let model) = tab.kind { return model }
        let model = RedisClusterModel(connection: connection)
        add(RedisTab(kind: .cluster(model), connection: connection))
        return model
    }

    /// Opens the server's Clients, or brings forward the one already open on the connection.
    @discardableResult
    func openClients(in connection: RedisOpenConnection) -> RedisClientsModel {
        if let tab = existingTab(.clients, in: connection), case .clients(let model) = tab.kind { return model }
        let model = RedisClientsModel(connection: connection)
        add(RedisTab(kind: .clients(model), connection: connection))
        return model
    }

    /// Opens the server's configuration, or brings forward the one already open on the connection.
    @discardableResult
    func openServerConfig(in connection: RedisOpenConnection) -> RedisServerConfigModel {
        if let tab = existingTab(.serverConfig, in: connection), case .serverConfig(let model) = tab.kind { return model }
        let model = RedisServerConfigModel(connection: connection)
        add(RedisTab(kind: .serverConfig(model), connection: connection))
        return model
    }

    /// The tab of a kind already showing a connection (and, for one that works in a logical database, that database),
    /// selected; nil when there's none.
    @discardableResult
    func existingTab(_ category: RedisTab.Category, in connection: RedisOpenConnection, database: Int? = nil) -> RedisTab? {
        guard let tab = tab(category, in: connection, database: database) else { return nil }
        selectedTabID = tab.id
        return tab
    }

    /// The tab of a kind showing a connection (and database), without selecting it.
    func tab(_ category: RedisTab.Category, in connection: RedisOpenConnection, database: Int? = nil) -> RedisTab? {
        tabs.first { $0.category == category && $0.connection === connection && (database == nil || $0.database == database) }
    }

    /// The tab whose model this is.
    func tab(of model: any RedisTabModel) -> RedisTab? {
        tabs.first { $0.model === model }
    }

    @discardableResult
    private func add(_ tab: RedisTab) -> RedisTab {
        tab.model.hostWindow = hostWindow
        tabs.append(tab)
        selectedTabID = tab.id
        return tab
    }

    // MARK: Switching databases

    /// Shows another logical database in a tab (the toolbar's database picker, Connection ▸ Switch Database): a
    /// Browser, Search or Database Analysis already open on that database is brought forward; otherwise the tab moves
    /// to it. A Workbench always moves. A tool about the whole server stays as it is.
    func switchDatabase(of tab: RedisTab, to database: Int) {
        guard let model = tab.model as? any RedisDatabaseTabModel, model.database != database else { return }
        if tab.category != .workbench, existingTab(tab.category, in: tab.connection, database: database) != nil { return }
        model.switchDatabase(to: database)
    }

    // MARK: Closing tabs

    /// Closes a tab, stopping what it's doing (`RedisTabModel.close`). A Pub/Sub tab with subscriptions asks first
    /// (`toolsAllowClosingTab`); the others close at once.
    func closeTab(_ id: UUID) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        toolsAllowClosingTab(tab) { [weak self] in self?.removeTab(id) }
    }

    /// Closes a tab without asking: its connection is going away, or the question was answered.
    func removeTab(_ id: UUID) {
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

    func closeTabs(where shouldClose: (RedisTab) -> Bool) {
        for tab in tabs where shouldClose(tab) { closeTab(tab.id) }
    }

    // MARK: Saved queries

    /// Opens a saved Redis query: commands (`.redis`) in a new Workbench, a search (`.redisSearch`) in its database's
    /// Search, on the query's connection (connected here by `AppModel.load`) and logical database, or without a target
    /// on the connection and database in front. Returns what went wrong.
    func load(_ query: SavedQuery) -> String? {
        switch query.body {
        case .redis, .redisSearch: break
        default: return "It isn’t a Redis query."
        }
        let connection: RedisOpenConnection?
        if let target = query.target {
            guard let id = target.connectionID, let saved = app.library[id] else {
                return "Its connection, “\(target.connectionName)”, isn’t in the Connection Manager any more."
            }
            connection = self.connection(id) ?? connect(saved)
        } else {
            connection = frontConnection ?? connections.first
        }
        guard let connection else { return "Connect to a Redis server first: the query has no connection of its own." }
        let database = query.target.flatMap { Self.databaseIndex($0.database) } ?? frontDatabase ?? connection.profile.database
        switch query.body {
        case .redis(let script):
            let model = openWorkbench(in: connection, database: database, script: script)
            model.savedQueryID = query.id
            tab(of: model)?.savedQueryID = query.id
        case .redisSearch(let search):
            let model = openSearch(in: connection, database: database)
            model.load(search, savedQueryID: query.id)
            tab(of: model)?.savedQueryID = query.id
        default:
            break
        }
        return nil
    }

    /// A saved query's logical database, as its target keeps it: "3" (or "db3").
    static func databaseIndex(_ text: String) -> Int? {
        let digits = text.lowercased().hasPrefix("db") ? String(text.dropFirst(2)) : text
        return Int(digits).flatMap { $0 >= 0 ? $0 : nil }
    }
}

extension RedisWorkspaceModel: TabStripModel {
    func connectionColor(of tab: RedisTab) -> ConnectionColor? {
        connection(tab.connection.id)?.color
    }
}

/// What's selected in the Redis explorer.
enum RedisTreeSelection: Hashable {
    case connection(ConnectionProfile.ID)
    case database(ConnectionProfile.ID, Int)
    /// A logical database's Search Indexes folder.
    case searchIndexes(ConnectionProfile.ID, database: Int)
    case searchIndex(ConnectionProfile.ID, database: Int, name: String)

    var connectionID: ConnectionProfile.ID {
        switch self {
        case .connection(let id), .database(let id, _), .searchIndexes(let id, _), .searchIndex(let id, _, _): id
        }
    }

    /// The logical database, for anything but a connection.
    var database: Int? {
        switch self {
        case .connection: nil
        case .database(_, let database), .searchIndexes(_, let database), .searchIndex(_, let database, _): database
        }
    }

    /// The search index selected.
    var indexName: String? {
        if case .searchIndex(_, _, let name) = self { name } else { nil }
    }
}
