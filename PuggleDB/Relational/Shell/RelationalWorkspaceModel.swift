import AppKit
import Observation
import PuggleDBKit

/// A SQL window's contents: the servers it's connected to (the explorer), its open tabs, and the window-wide panels
/// (the right inspector and the bottom drawer). Each SQL window has its own (`RelationalWindowController.workspace`).
///
/// Tabs open through the `open…` methods, which bring forward a tab that shows the same thing (`tabIdentity`): one
/// table, structure or definition tab per object, one of each tool per connection (or database), and any number of
/// consoles.
@Observable
final class RelationalWorkspaceModel {
    weak var app: AppModel!
    /// The kind of window: `.sqlServer` for SQL Server and Azure SQL Database connections, `.mySQL` for Amazon Aurora
    /// MySQL and MySQL ones.
    let kind: DatabaseKind
    /// The window, for the tabs' sheets.
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// Connected servers, in the order they were connected, as the explorer lists them.
    private(set) var connections: [RelationalOpenConnection] = []
    private(set) var tabs: [RelationalTab] = []
    var selectedTabID: UUID?
    /// What the explorer has selected, so the toolbar and menus act on it.
    var treeSelection: RelationalTreeSelection?
    /// Every row the explorer has selected when it has several (Generate Scripts, Copy Table on many); empty with one
    /// or none, when `treeSelection` says it all.
    var treeSelections: [RelationalTreeSelection] = []
    /// Bumped when the explorer must reload (a connection opened or closed, databases or a node's children read).
    private(set) var treeRevision = 0
    /// The right inspector.
    let inspector: RelationalInspectorModel
    /// The bottom drawer.
    let drawer: RelationalDrawerModel
    /// What areas keep per window (`areaState(_:make:)`).
    @ObservationIgnored private var areaStates: [String: AnyObject] = [:]
    /// A line about something that happened to a connection, by connection, which the window shows over its tabs while
    /// it's in front (a kind's own news: Aurora's failover that PuggleDB followed, a paused database waking up). Set and
    /// cleared by the kind's window; the person can dismiss the dismissible ones.
    var notices: [ConnectionProfile.ID: RelationalConnectionNotice] = [:]

    init(app: AppModel, kind: DatabaseKind) {
        self.app = app
        self.kind = kind
        inspector = RelationalInspectorModel()
        drawer = RelationalDrawerModel()
        inspector.workspace = self
        drawer.workspace = self
    }

    var selectedTab: RelationalTab? { tabs.first { $0.id == selectedTabID } }

    func connection(_ id: ConnectionProfile.ID) -> RelationalOpenConnection? {
        connections.first { $0.id == id }
    }

    /// The connection in front: the selected tab's, else the explorer's, else the window's only one. The inspector and
    /// the drawer follow it. (Commands act on the explorer's selection first: see
    /// `RelationalWindowController.selectedConnection`.)
    var frontConnection: RelationalOpenConnection? {
        if let tab = selectedTab { return tab.connection }
        if let id = treeSelection?.connectionID { return connection(id) }
        return connections.count == 1 ? connections.first : nil
    }

    /// The database in front: the selected tab's, when it works in one; else the explorer's selection's (on the front
    /// connection); else the front connection's own.
    var frontDatabase: String? {
        guard let connection = frontConnection else { return nil }
        if let tab = selectedTab, let database = tab.database { return database }
        if let selection = treeSelection, selection.connectionID == connection.id, let database = selection.database { return database }
        let own = connection.initialDatabase
        return own.isEmpty ? nil : own
    }

    // MARK: Connecting

    /// Connects to a saved connection, or brings it forward if it's already connected; one that's here but isn't
    /// connected tries the settings given. The explorer shows it straight away, connecting; it lists its databases once
    /// connected, or says why it couldn't. `connector` replaces the app's (a self-test's made-up server).
    @discardableResult
    func connect(_ saved: SavedConnection, using connector: (any RelationalConnecting)? = nil) -> RelationalOpenConnection {
        if let open = connection(saved.id) {
            open.start(with: saved)
            treeSelection = .connection(open.id)
            return open
        }
        let open = RelationalOpenConnection(saved: saved, workspace: self, connector: connector)
        connections.append(open)
        treeSelection = .connection(open.id)
        treeChanged()
        open.start()
        return open
    }

    /// Disconnects and removes the connection from the explorer, closing its tabs; what areas keep for the window lets
    /// go of it too.
    func disconnect(_ id: ConnectionProfile.ID) {
        guard let open = connection(id) else { return }
        for tab in tabs where tab.connection.id == id { removeTab(tab.id) }
        for state in areaStates.values { (state as? any RelationalAreaState)?.disconnected(open) }
        open.disconnect()
        connections.removeAll { $0.id == id }
        if treeSelection?.connectionID == id { treeSelection = nil }
        treeSelections.removeAll { $0.connectionID == id }
        treeChanged()
    }

    /// Stops what areas keep for the window: it's closing.
    func closeAreaStates() {
        for state in areaStates.values { (state as? any RelationalAreaState)?.close() }
        areaStates = [:]
    }

    func treeChanged() { treeRevision &+= 1 }

    // MARK: Opening tabs

    /// Opens a new console on a database (the connection's own when none is given), with SQL ready to run (not run).
    @discardableResult
    func openConsole(in connection: RelationalOpenConnection, database: String? = nil, script: String = "") -> RelationalConsoleModel {
        let model = RelationalConsoleModel(connection: connection, database: database ?? connection.initialDatabase)
        if !script.isEmpty { model.script = script }
        add(model)
        return model
    }

    /// Opens a table's (or a view's) rows, or brings forward the tab already showing them. `whereClause` filters them
    /// from the start (a foreign key's row, the rows pointing at one), always in a new tab.
    @discardableResult
    func openTable(_ object: RelationalObjectRef, in connection: RelationalOpenConnection, whereClause: String = "") -> RelationalTableModel {
        if whereClause.isEmpty, let model = existingTab(RelationalTableModel.identity(for: object), in: connection)?.table { return model }
        let model = RelationalTableModel(connection: connection, object: object, whereClause: whereClause)
        add(model)
        return model
    }

    /// Opens a table's (or a view's) structure, or brings forward the tab already showing it.
    @discardableResult
    func openStructure(_ object: RelationalObjectRef, in connection: RelationalOpenConnection) -> RelationalStructureModel {
        if let model = existingTab(RelationalStructureModel.identity(for: object), in: connection)?.structure { return model }
        let model = RelationalStructureModel(connection: connection, object: object)
        add(model)
        return model
    }

    /// Opens what an object's SQL looks like (Show DDL, Script As ▸ …), or brings forward the tab already showing that
    /// script of it.
    @discardableResult
    func openDDL(_ target: RelationalDefinitionTarget, kind: RelationalScriptKind = .create, in connection: RelationalOpenConnection) -> RelationalDDLModel {
        if let model = existingTab(RelationalDDLModel.identity(for: target, kind: kind), in: connection)?.ddl { return model }
        let model = RelationalDDLModel(connection: connection, target: target, kind: kind)
        add(model)
        return model
    }

    /// Opens a database's diagram (of one schema, when one is given), or brings forward the tab already showing it.
    @discardableResult
    func openDiagram(database: String, schema: String? = nil, in connection: RelationalOpenConnection) -> RelationalDiagramModel {
        let identity = RelationalDiagramModel.identity(database: database, schema: schema)
        if let model = existingTab(identity, in: connection)?.model as? RelationalDiagramModel { return model }
        let model = RelationalDiagramModel(connection: connection, database: database, schema: schema)
        add(model)
        return model
    }

    /// Opens a plan in a tab of its own, always a new one (Plans area). `rolledBack` says an actual plan's batch ran in a
    /// transaction that was rolled back (the Kit's `Explanation.wasRolledBack`); with the `batch` and `database` it was
    /// made from, the tab can make it again (Show Estimated Plan, Show Actual Plan, Refresh).
    @discardableResult
    func openPlan(_ plan: RelationalPlan, title: String, in connection: RelationalOpenConnection, rolledBack: Bool = false, batch: String? = nil,
                  database: String? = nil) -> RelationalPlanTabModel {
        let model = RelationalPlanTabModel(connection: connection, plan: plan, title: title, rolledBack: rolledBack, batch: batch, database: database)
        add(model)
        return model
    }

    /// Opens one of the kind's own tools (SQL Server's Server Status, Agent, Query Store…), or brings forward the tab
    /// already showing it: the one on the same connection whose `tabIdentity` is `identity` ("sqlserver.status", or
    /// with a database "sqlserver.querystore:pugshop"). `make` makes the model when there's none; its `tabIdentity`
    /// must be `identity`.
    @discardableResult
    func openTool<Model: RelationalTabModel>(_ identity: String, in connection: RelationalOpenConnection, make: () -> Model) -> Model {
        if let model = existingTab(identity, in: connection)?.model as? Model { return model }
        let model = make()
        add(model)
        return model
    }

    /// The tab on a connection showing `identity`, selected; nil when there's none.
    @discardableResult
    func existingTab(_ identity: String, in connection: RelationalOpenConnection) -> RelationalTab? {
        guard let tab = tab(identity, in: connection) else { return nil }
        selectedTabID = tab.id
        return tab
    }

    /// The tab on a connection showing `identity`, without selecting it. Identities are compared scalar by scalar, as
    /// names are: two tables whose names differ only in how an accent is written have a tab each.
    func tab(_ identity: String, in connection: RelationalOpenConnection) -> RelationalTab? {
        tabs.first { $0.connection === connection && $0.identity.map { ScalarName.same($0, identity) } == true }
    }

    /// The tab whose model this is.
    func tab(of model: any RelationalTabModel) -> RelationalTab? {
        tabs.first { $0.model === model }
    }

    /// Adds a tab for a model, selected.
    @discardableResult
    func add(_ model: any RelationalTabModel) -> RelationalTab {
        model.hostWindow = hostWindow
        let tab = RelationalTab(model: model)
        tabs.append(tab)
        selectedTabID = tab.id
        return tab
    }

    // MARK: Switching databases

    /// Moves a tab to another database (the console header's database menu): one that can't switch stays as it is. The
    /// names are compared scalar by scalar: MySQL keeps `é` and `e` with U+0301 as two databases.
    func switchDatabase(of tab: RelationalTab, to database: String) {
        guard let model = tab.model as? any RelationalDatabaseTabModel, model.switchesDatabases, !ScalarName.same(model.database, database) else { return }
        model.switchDatabase(to: database)
    }

    // MARK: Closing tabs

    /// Closes a tab once its model may go (`RelationalTabModel.askBeforeClosing`: unsubmitted changes, an open
    /// transaction), stopping what it's doing.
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

    func closeTabs(where shouldClose: (RelationalTab) -> Bool) {
        for tab in tabs where shouldClose(tab) { closeTab(tab.id) }
    }

    // MARK: Saved queries

    /// Opens a saved query of the window's kind (SQL Server's in a SQL Server window, MySQL's in a MySQL window) in a new
    /// console, on the query's connection (connected here by `AppModel.load`) and database, or without a target on the
    /// connection and database in front. Returns what went wrong.
    func load(_ query: SavedQuery) -> String? {
        let sql: String
        switch (query.body, kind.windowKind) {
        case (.sqlServer(let text), .sqlServer), (.mySQL(let text), .mySQL), (.sqlite(let text), .sqlite), (.snowflake(let text), .snowflake),
             (.redshift(let text), .redshift):
            sql = text
        case (_, .snowflake):
            return "It isn’t a Snowflake query."
        case (_, .redshift):
            return "It isn’t an Amazon Redshift query."
        case (_, .mySQL):
            return "It isn’t a MySQL query."
        case (_, .sqlite):
            return "It isn’t a SQLite query."
        default:
            return "It isn’t a SQL Server query."
        }
        let connection: RelationalOpenConnection?
        if let target = query.target {
            guard let id = target.connectionID, let saved = app.library[id] else {
                return "Its connection, “\(target.connectionName)”, isn’t in the Connection Manager any more."
            }
            connection = self.connection(id) ?? connect(saved)
        } else {
            connection = frontConnection ?? connections.first
        }
        guard let connection else {
            switch kind.windowKind {
            case .mySQL: return "Connect to a MySQL server first: the query has no connection of its own."
            case .sqlite: return "Open a SQLite database first: the query has no connection of its own."
            case .snowflake: return "Connect to a Snowflake account first: the query has no connection of its own."
            case .redshift: return "Connect to an Amazon Redshift cluster or workgroup first: the query has no connection of its own."
            default: return "Connect to a SQL Server first: the query has no connection of its own."
            }
        }
        let database = query.target.map(\.database).flatMap { $0.isEmpty ? nil : $0 } ?? frontDatabase
        let model = openConsole(in: connection, database: database, script: sql)
        model.savedQueryID = query.id
        tab(of: model)?.savedQueryID = query.id
        return nil
    }

    // MARK: What areas keep

    /// Something an area keeps for this window (a panel's state, a list it shares between its tabs), made the first
    /// time it's asked for and kept until the window closes; one that is a `RelationalAreaState` hears about
    /// disconnected connections and the window closing. Keys start with the area's name: "console.templates".
    func areaState<State: AnyObject>(_ key: String, make: () -> State) -> State {
        if let state = areaStates[key] as? State { return state }
        let state = make()
        areaStates[key] = state
        return state
    }
}

extension RelationalWorkspaceModel: TabStripModel {
    func connectionColor(of tab: RelationalTab) -> ConnectionColor? {
        connection(tab.connection.id)?.color
    }
}

/// What's selected in a SQL window's explorer: a connection, or a node of its tree (a database, a folder, a table, a
/// login…; see `RelationalExplorerNode`).
enum RelationalTreeSelection: Hashable {
    case connection(ConnectionProfile.ID)
    case node(ConnectionProfile.ID, RelationalExplorerNode)

    var connectionID: ConnectionProfile.ID {
        switch self {
        case .connection(let id), .node(let id, _): id
        }
    }

    /// The node selected, unless it's the connection.
    var node: RelationalExplorerNode? {
        if case .node(_, let node) = self { node } else { nil }
    }

    /// The database the node is in (or is); nil for the connection and server-level nodes.
    var database: String? { node?.database }

    /// The table-like object the node is, or belongs to.
    var object: RelationalObjectRef? { node?.object }

    /// What the node stands for, when its definition can be written out or it can be acted on by name.
    var target: RelationalDefinitionTarget? { node?.target }

    /// The node's kind ("database", "table", "login"…); "connection" for the connection.
    var kind: String { node?.kind ?? "connection" }
}

/// A line a SQL window shows over a connection's tabs (`RelationalWorkspaceModel.notices`): what happened to the
/// connection, in a sentence or two.
struct RelationalConnectionNotice: Equatable {
    enum Style: Equatable {
        /// Something worth knowing, now done (PuggleDB reconnected after a failover).
        case info
        /// Something to act on (a write that was refused, a transaction that was rolled back).
        case warning
        /// Something going on (a reconnect, a database waking up): a spinner, and no dismiss button.
        case progress
    }

    var text: String
    var style: Style = .info
    /// When it was posted, so a later one replaces it and a view can say how long ago.
    var date = Date()

    var isDismissible: Bool { style != .progress }
}
