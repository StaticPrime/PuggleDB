import AppKit
import Observation
import PuggleDBKit

/// A PostgreSQL window's contents: the servers it's connected to (the explorer) and its open tabs. Each PostgreSQL
/// window has its own (`PostgresWindowController.workspace`).
@Observable
final class PostgresWorkspaceModel {
    weak var app: AppModel!
    /// The window, for the tabs' sheets.
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// Connected servers, in the order they were connected, as the explorer lists them.
    private(set) var connections: [PostgresOpenConnection] = []
    private(set) var tabs: [PostgresTab] = []
    var selectedTabID: UUID?
    /// What the explorer has selected, so the toolbar and menus act on it: the row selected, or with several selected,
    /// the one clicked last. Set to a row that isn't one of several selected, it's selected alone.
    var treeSelection: PostgresTreeSelection? {
        didSet {
            if !treeSelections.isEmpty, treeSelection.map({ !treeSelections.contains($0) }) ?? true { treeSelections = [] }
        }
    }
    /// Every row the explorer has selected, in its order, when several are (Shift-click, ⌘-click); empty when one or
    /// none is, and `treeSelection` says it all.
    var treeSelections: [PostgresTreeSelection] = []
    /// Bumped when the explorer must reload (a connection opened or closed, a database or schema listed).
    private(set) var treeRevision = 0

    init(app: AppModel) {
        self.app = app
    }

    var selectedTab: PostgresTab? { tabs.first { $0.id == selectedTabID } }

    /// The rows the explorer has selected: several, or the one.
    var selectedTreeRows: [PostgresTreeSelection] {
        treeSelections.isEmpty ? treeSelection.map { [$0] } ?? [] : treeSelections
    }

    func connection(_ id: ConnectionProfile.ID) -> PostgresOpenConnection? {
        connections.first { $0.id == id }
    }

    // MARK: Connecting

    /// Connects to a saved connection, or brings it forward if it's already connected; one that's here but isn't
    /// connected tries the settings given. The explorer shows it straight away, connecting; it lists its databases once
    /// connected, or says why it couldn't.
    @discardableResult
    func connect(_ saved: SavedConnection) -> PostgresOpenConnection {
        if let open = connection(saved.id) {
            open.start(with: saved)
            treeSelection = .connection(open.id)
            return open
        }
        let open = PostgresOpenConnection(saved: saved, workspace: self)
        connections.append(open)
        treeSelection = .connection(open.id)
        treeChanged()
        open.start()
        return open
    }

    /// Disconnects and removes the connection from the explorer, closing its tabs.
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

    // MARK: Tabs

    /// Opens a SQL console on a database, with statements ready to run (not run).
    @discardableResult
    func openConsole(in connection: PostgresOpenConnection, database: String, script: String = "") -> PostgresTab {
        add(PostgresTab(kind: .console(PostgresConsoleModel(connection: connection, workspace: self, database: database, script: script)),
                        connection: connection))
    }

    /// Opens a table's (or a view's) rows in a new tab, or selects the tab already showing them when `reuse` is set.
    /// `whereClause` filters them from the start (a foreign key's row, the rows pointing at one).
    @discardableResult
    func openTable(_ relation: PGRelationRef, in connection: PostgresOpenConnection, reuse: Bool = false, whereClause: String = "") -> PostgresTab {
        if reuse, whereClause.isEmpty,
           let tab = tabs.first(where: { $0.table?.relation == relation && $0.connection.id == connection.id }) {
            selectedTabID = tab.id
            return tab
        }
        let table = PostgresTableModel(relation: relation, connection: connection, settings: app.settings, workspace: self, whereClause: whereClause)
        let tab = add(PostgresTab(kind: .table(table), connection: connection))
        table.start()
        return tab
    }

    /// Opens a table's (or a view's) structure, or brings forward the tab already showing it.
    @discardableResult
    func openStructure(_ relation: PGRelationRef, in connection: PostgresOpenConnection) -> PostgresTab {
        if let tab = tabs.first(where: { $0.structure?.relation == relation && $0.connection.id == connection.id }) {
            selectedTabID = tab.id
            return tab
        }
        return add(PostgresTab(kind: .structure(PostgresStructureModel(relation: relation, connection: connection, workspace: self)),
                               connection: connection))
    }

    /// Opens the SQL that creates an object (`name`, in `schema` when it's in one), or brings forward the tab already
    /// showing it.
    @discardableResult
    func openDDL(_ object: PGObjectRef, named name: String, schema: String?, in connection: PostgresOpenConnection) -> PostgresTab {
        if let tab = tabs.first(where: { $0.ddl?.object == object && $0.connection.id == connection.id }) {
            selectedTabID = tab.id
            return tab
        }
        return add(PostgresTab(kind: .ddl(PostgresDDLModel(object: object, name: name, schema: schema, connection: connection, workspace: self)),
                               connection: connection))
    }

    /// Opens an administration tool (`PostgresAdminTool`), or brings forward the tab already showing the one with the
    /// same `key` on this connection (each tool has its own `open…` method, in Postgres/Admin/PostgresAdminTool.swift).
    /// Keys are compared scalar by scalar, as the names in them are: two databases (or tables, or roles) whose names
    /// differ only in how an accent is written each have their own tab.
    @discardableResult
    func openAdmin(key: String, in connection: PostgresOpenConnection, make: () -> PostgresAdminTool?) -> PostgresAdminTool? {
        if let tab = tabs.first(where: { $0.connection.id == connection.id && $0.adminTool.map { ScalarName.same($0.key, key) } == true }) {
            selectedTabID = tab.id
            return tab.adminTool
        }
        guard let tool = make() else { return nil }
        tool.hostWindow = hostWindow
        add(PostgresTab(kind: .admin(tool), connection: connection))
        return tool
    }

    @discardableResult
    private func add(_ tab: PostgresTab) -> PostgresTab {
        tabs.append(tab)
        selectedTabID = tab.id
        return tab
    }

    /// Closes a tab. A console with a transaction open asks first whether to commit it or roll it back; a table tab
    /// with changes that haven't been submitted asks before they're lost.
    func closeTab(_ id: UUID) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        if let console = tab.console, console.hasOpenTransaction {
            Task {
                let choice = await PostgresConsoleModel.ask(about: [console], ending: "Closing the console", over: hostWindow)
                guard await PostgresConsoleModel.settle([console], choice) else { return }
                removeTab(id)
            }
            return
        }
        if let table = tab.table, table.hasChanges {
            table.confirmClosing { [weak self] in self?.removeTab(id) }
            return
        }
        removeTab(id)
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

    func closeTabs(where shouldClose: (PostgresTab) -> Bool) {
        for tab in tabs where shouldClose(tab) { closeTab(tab.id) }
    }

    // MARK: Saved queries

    /// Opens a saved PostgreSQL query in a console: on its connection (connected here by `AppModel.load`) and
    /// database, or, without a target, on the selected tab's or the explorer's connection. Returns what went wrong.
    func load(_ query: SavedQuery) -> String? {
        guard case .postgreSQL(let sql) = query.body else { return "It isn’t a PostgreSQL query." }
        let connection: PostgresOpenConnection?
        if let target = query.target {
            guard let id = target.connectionID, let saved = app.library[id] else {
                return "Its connection, “\(target.connectionName)”, isn’t in the Connection Manager any more."
            }
            connection = self.connection(id) ?? connect(saved)
        } else {
            connection = selectedTab?.connection ?? treeSelection.flatMap { self.connection($0.connectionID) } ?? connections.first
        }
        guard let connection else { return "Connect to a PostgreSQL server first: the query has no connection of its own." }
        let database = query.target?.database ?? selectedTab?.database ?? treeSelection?.database ?? connection.profile.initialDatabase
        let tab = openConsole(in: connection, database: database, script: sql)
        tab.savedQueryID = query.id
        tab.console?.savedQueryID = query.id
        return nil
    }
}

extension PostgresWorkspaceModel: TabStripModel {
    func connectionColor(of tab: PostgresTab) -> ConnectionColor? {
        connection(tab.connection.id)?.saved.color
    }
}

/// What's selected in the PostgreSQL explorer. Names are compared scalar by scalar, as PostgreSQL compares them: of two
/// databases (or schemas) whose names differ only in how an accent is written, choosing the other is a change.
enum PostgresTreeSelection: Hashable {
    case connection(ConnectionProfile.ID)
    case database(ConnectionProfile.ID, String)
    case schema(ConnectionProfile.ID, database: String, schema: String)
    /// One of a schema's folders: Tables, Views, Materialized Views, Functions or Sequences.
    case folder(ConnectionProfile.ID, database: String, schema: String, PostgresObjectFolder)
    case relation(ConnectionProfile.ID, PGRelationRef)
    case function(ConnectionProfile.ID, database: String, schema: String, oid: UInt32)

    static func == (lhs: PostgresTreeSelection, rhs: PostgresTreeSelection) -> Bool {
        let same = ScalarName.same
        return switch (lhs, rhs) {
        case (.connection(let a), .connection(let b)): a == b
        case (.database(let a, let x), .database(let b, let y)): a == b && same(x, y)
        case (.schema(let a, let x, let xs), .schema(let b, let y, let ys)): a == b && same(x, y) && same(xs, ys)
        case (.folder(let a, let x, let xs, let xf), .folder(let b, let y, let ys, let yf)): a == b && same(x, y) && same(xs, ys) && xf == yf
        case (.relation(let a, let x), .relation(let b, let y)): a == b && x == y
        case (.function(let a, let x, let xs, let xo), .function(let b, let y, let ys, let yo)): a == b && same(x, y) && same(xs, ys) && xo == yo
        default: false
        }
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(connectionID)
        switch self {
        case .connection:
            hasher.combine(0)
        case .database(_, let name):
            hasher.combine(1)
            ScalarName.hash(name, into: &hasher)
        case .schema(_, let database, let schema):
            hasher.combine(2)
            ScalarName.hash(database, into: &hasher)
            ScalarName.hash(schema, into: &hasher)
        case .folder(_, let database, let schema, let folder):
            hasher.combine(3)
            ScalarName.hash(database, into: &hasher)
            ScalarName.hash(schema, into: &hasher)
            hasher.combine(folder)
        case .relation(_, let relation):
            hasher.combine(4)
            hasher.combine(relation)
        case .function(_, let database, let schema, let oid):
            hasher.combine(5)
            ScalarName.hash(database, into: &hasher)
            ScalarName.hash(schema, into: &hasher)
            hasher.combine(oid)
        }
    }

    var connectionID: ConnectionProfile.ID {
        switch self {
        case .connection(let id), .database(let id, _), .schema(let id, _, _), .folder(let id, _, _, _), .relation(let id, _),
             .function(let id, _, _, _): id
        }
    }

    var database: String? {
        switch self {
        case .connection: nil
        case .database(_, let name): name
        case .schema(_, let database, _), .folder(_, let database, _, _), .function(_, let database, _, _): database
        case .relation(_, let relation): relation.database
        }
    }

    var schema: String? {
        switch self {
        case .connection, .database: nil
        case .schema(_, _, let schema), .folder(_, _, let schema, _), .function(_, _, let schema, _): schema
        case .relation(_, let relation): relation.schema
        }
    }

    /// The table, view, materialized view or sequence selected.
    var relation: PGRelationRef? {
        if case .relation(_, let relation) = self { relation } else { nil }
    }
}

/// One tab in a PostgreSQL window. Each kind of tab has its own view (see `PostgresWorkspaceView.tabContent`).
@Observable
final class PostgresTab: Identifiable, TabStripTab {
    enum Kind: Hashable {
        /// A SQL console: its script, connection, transaction and results.
        case console(PostgresConsoleModel)
        /// A table's (or a view's) rows.
        case table(PostgresTableModel)
        /// A table's structure: its columns, keys, indexes and the rest.
        case structure(PostgresStructureModel)
        /// The SQL that creates an object.
        case ddl(PostgresDDLModel)
        /// An administration tool: roles, privileges, the server's status and activity, table health, the query
        /// profiler (see `PostgresAdminTool`).
        case admin(PostgresAdminTool)
    }

    let id = UUID()
    let kind: Kind
    let connection: PostgresOpenConnection
    /// The saved query it was opened from, if any.
    var savedQueryID: UUID?

    init(kind: Kind, connection: PostgresOpenConnection) {
        self.kind = kind
        self.connection = connection
    }

    /// The console, for a console tab.
    var console: PostgresConsoleModel? {
        if case .console(let model) = kind { model } else { nil }
    }

    /// The database it works in.
    var database: String {
        switch kind {
        case .console(let model): model.database
        case .table(let table): table.relation.database
        case .structure(let model): model.relation.database
        case .ddl(let model): model.database
        case .admin(let tool): tool.database ?? connection.profile.initialDatabase
        }
    }

    /// The table it shows, if any.
    var relation: PGRelationRef? {
        switch kind {
        case .console: nil
        case .table(let table): table.relation
        case .structure(let model): model.relation
        case .ddl(let model): model.relation
        case .admin(let tool): tool.relation
        }
    }

    /// A table tab's rows and query.
    var table: PostgresTableModel? {
        if case .table(let table) = kind { table } else { nil }
    }

    /// "orders", with what it's in shown under it.
    var title: String {
        switch kind {
        case .console: "Console"
        case .table(let table): table.relation.name
        case .structure(let model): model.relation.name
        case .ddl(let model): model.name
        case .admin(let tool): tool.title
        }
    }

    var subtitle: String {
        switch kind {
        case .console(let model): "\(model.database) · \(connection.name)"
        case .table(let table): "\(table.relation.schema) · \(table.relation.database)"
        case .structure(let model): "Structure · \(model.relation.schema)"
        case .ddl(let model): "DDL · \(model.schema ?? model.database)"
        case .admin(let tool): tool.subtitle
        }
    }

    /// Where it is, for the window's subtitle: "shop", "shop · public.orders".
    var location: String {
        relation.map { "\($0.database) · \($0.qualifiedName)" } ?? database
    }

    var symbol: String {
        switch kind {
        case .console: "terminal"
        case .table: "tablecells"
        case .structure: "list.bullet.rectangle"
        case .ddl: "chevron.left.forwardslash.chevron.right"
        case .admin(let tool): tool.symbol
        }
    }

    /// Stops what the tab is doing, as it closes.
    func close() {
        switch kind {
        case .console(let model): model.close()
        case .table(let model): model.close()
        case .structure(let model): model.close()
        case .ddl(let model): model.close()
        case .admin(let tool): tool.close()
        }
    }
}
