import AppKit
import Observation
import PuggleDBKit

/// A DynamoDB window's contents: the connections it has (the explorer) and its open tabs. Each DynamoDB window has its
/// own (`DynamoDBWindowController.workspace`).
///
/// Every area opens its tabs with `open(identity:in:make:)`, which brings forward a tab already showing the same thing on
/// the same connection (a table's items open once per connection), or opens a new one when the identity is nil (a
/// console opens anew each time).
@Observable
final class DynamoDBWorkspaceModel {
    weak var app: AppModel!
    /// The window, for the tabs' sheets.
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// Connections, in the order they were connected, as the explorer lists them.
    private(set) var connections: [DynamoDBOpenConnection] = []
    private(set) var tabs: [DynamoDBTab] = []
    var selectedTabID: UUID?
    /// What the explorer has selected, so the toolbar and menus act on it: the row selected, or with several selected, the
    /// one clicked last. Set to a row that isn't one of several selected, it's selected alone.
    var treeSelection: DynamoDBTreeSelection? {
        didSet {
            if !treeSelections.isEmpty, treeSelection.map({ !treeSelections.contains($0) }) ?? true { treeSelections = [] }
        }
    }
    /// Every row the explorer has selected, in its order, when several are (Shift-click, ⌘-click); empty when one or none
    /// is, and `treeSelection` says it all.
    var treeSelections: [DynamoDBTreeSelection] = []
    /// Bumped when the explorer must reload (a connection opened or closed, the tables listed, a table described).
    private(set) var treeRevision = 0

    init(app: AppModel) {
        self.app = app
    }

    var selectedTab: DynamoDBTab? { tabs.first { $0.id == selectedTabID } }

    /// The rows the explorer has selected: several, or the one.
    var selectedTreeRows: [DynamoDBTreeSelection] {
        treeSelections.isEmpty ? treeSelection.map { [$0] } ?? [] : treeSelections
    }

    func connection(_ id: ConnectionProfile.ID) -> DynamoDBOpenConnection? {
        connections.first { $0.id == id }
    }

    /// The connection in front: the selected tab's, else the explorer's, else the window's only one. The window's status
    /// line follows it. (Commands act on the explorer's selection first: see `DynamoDBWindowController.selectedConnection`.)
    var frontConnection: DynamoDBOpenConnection? {
        if let tab = selectedTab { return tab.connection }
        if let id = treeSelection?.connectionID { return connection(id) }
        return connections.count == 1 ? connections.first : nil
    }

    // MARK: Connecting

    /// Connects to a saved connection, or brings it forward if it's already here; one that's here but isn't connected tries
    /// the settings given. The explorer shows it straight away, connecting; it lists its tables once connected, or says why
    /// it couldn't. `connector` replaces the app's (the self-test's made-up account).
    @discardableResult
    func connect(_ saved: SavedConnection, using connector: (any DynamoDBConnecting)? = nil) -> DynamoDBOpenConnection {
        if let open = connection(saved.id) {
            open.start(with: saved)
            treeSelection = .connection(open.id)
            return open
        }
        let open = DynamoDBOpenConnection(saved: saved, workspace: self, connector: connector)
        connections.append(open)
        treeSelection = .connection(open.id)
        treeChanged()
        open.start()
        return open
    }

    /// Disconnects and removes the connection from the explorer, closing its tabs (without asking: the window asked
    /// already, see `DynamoDBWindowController.askBeforeDisconnecting`).
    func disconnect(_ id: ConnectionProfile.ID) {
        guard let open = connection(id) else { return }
        for tab in tabs where tab.connection.id == id { removeTab(tab.id) }
        open.disconnect()
        connections.removeAll { $0.id == id }
        let others = treeSelections.filter { $0.connectionID != id }
        treeSelections = others.count > 1 ? others : []
        if treeSelection?.connectionID == id { treeSelection = others.last }
        treeChanged()
    }

    func treeChanged() { treeRevision &+= 1 }

    // MARK: Opening tabs

    /// Opens a tab, or brings forward the one already showing the same thing on the same connection: `identity` is what it
    /// shows (`RelationalTabIdentity.make("items", "orders")`), or nil for a tab that opens anew each time. `make` builds
    /// the model when a new tab opens. Returns the tab's model (the one already open, when there was one).
    @discardableResult
    func open<Model: DynamoDBTabModel>(identity: String?, in connection: DynamoDBOpenConnection, make: () -> Model) -> Model {
        if let identity, let tab = tab(identity: identity, in: connection), let model = tab.model as? Model {
            selectedTabID = tab.id
            return model
        }
        let model = make()
        add(DynamoDBTab(model: model, identity: identity))
        return model
    }

    /// The tab showing what `identity` names on a connection, without selecting it.
    func tab(identity: String, in connection: DynamoDBOpenConnection) -> DynamoDBTab? {
        tabs.first { $0.identity == identity && $0.connection === connection }
    }

    /// The tab whose model this is.
    func tab(of model: any DynamoDBTabModel) -> DynamoDBTab? {
        tabs.first { $0.model === model }
    }

    /// The tabs on a connection whose models are of a kind, in the strip's order.
    func models<Model: DynamoDBTabModel>(_ kind: Model.Type, in connection: DynamoDBOpenConnection? = nil) -> [Model] {
        tabs.filter { connection == nil || $0.connection === connection }.compactMap { $0.model as? Model }
    }

    @discardableResult
    private func add(_ tab: DynamoDBTab) -> DynamoDBTab {
        tab.model.hostWindow = hostWindow
        tabs.append(tab)
        selectedTabID = tab.id
        return tab
    }

    // MARK: Closing tabs

    /// Closes a tab once it may go: a tab with something to lose asks first (`DynamoDBTabModel.askBeforeClosing`).
    func closeTab(_ id: UUID) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        tab.model.askBeforeClosing(over: hostWindow) { [weak self] in self?.removeTab(id) }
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

    func closeTabs(where shouldClose: (DynamoDBTab) -> Bool) {
        for tab in tabs where shouldClose(tab) { closeTab(tab.id) }
    }

    /// The tabs with something to lose (`DynamoDBTabModel.pendingWork`): the whole window's, or one connection's.
    func tabsWithPendingWork(on connection: DynamoDBOpenConnection? = nil) -> [DynamoDBTab] {
        tabs.filter { (connection == nil || $0.connection === connection) && $0.model.pendingWork != nil }
    }

    #if DEBUG
    /// Whether automated runs ask before closing and disconnecting as people's do: the self-test turns it on to see the
    /// questions come up.
    static var asksInAutomatedRuns = false
    #endif

    // MARK: Saved queries

    /// Opens a saved DynamoDB query: PartiQL (`.dynamoDBPartiQL`) in a console, a request built in a table's tab
    /// (`.dynamoDBRequest`) in its table's tab, on the query's connection (connected here by `AppModel.load`), or without a
    /// target on the connection in front. The Console and Items areas open them (`loadConsoleQuery`, `loadItemsQuery`).
    /// Returns what went wrong.
    func load(_ query: SavedQuery) -> String? {
        switch query.body {
        case .dynamoDBPartiQL, .dynamoDBRequest: break
        default: return "It isn’t an Amazon DynamoDB query."
        }
        let connection: DynamoDBOpenConnection?
        if let target = query.target {
            guard let id = target.connectionID, let saved = app.library[id] else {
                return "Its connection, “\(target.connectionName)”, isn’t in the Connection Manager any more."
            }
            connection = self.connection(id) ?? connect(saved)
        } else {
            connection = frontConnection ?? connections.first
        }
        guard let connection else { return "Connect to Amazon DynamoDB first: the query has no connection of its own." }
        if let opened = loadConsoleQuery(query, in: connection) ?? loadItemsQuery(query, in: connection) {
            if let tab = tab(of: opened) { tab.savedQueryID = query.id }
            return nil
        }
        return "The query couldn’t be opened."
    }
}

extension DynamoDBWorkspaceModel: TabStripModel {
    func connectionColor(of tab: DynamoDBTab) -> ConnectionColor? {
        connection(tab.connection.id)?.color
    }
}

/// What's selected in the DynamoDB explorer.
enum DynamoDBTreeSelection: Hashable {
    case connection(ConnectionProfile.ID)
    case table(ConnectionProfile.ID, table: String)
    /// A table's global or local secondary index.
    case index(ConnectionProfile.ID, table: String, index: String)
    /// A row an area adds under a connection or a table (`DynamoDBExplorerRow`): the area's name and the row's ID within it.
    case areaRow(ConnectionProfile.ID, table: String?, area: String, id: String)

    var connectionID: ConnectionProfile.ID {
        switch self {
        case .connection(let id), .table(let id, _), .index(let id, _, _), .areaRow(let id, _, _, _): id
        }
    }

    /// The table, for a table, an index or a row under a table.
    var table: String? {
        switch self {
        case .connection: nil
        case .table(_, let table), .index(_, let table, _): table
        case .areaRow(_, let table, _, _): table
        }
    }

    /// The index selected.
    var index: String? {
        if case .index(_, _, let index) = self { index } else { nil }
    }
}
