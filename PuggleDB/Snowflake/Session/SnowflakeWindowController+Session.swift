import AppKit
import PuggleDBKit
import SwiftUI

/// The toolbar's identifiers for a Snowflake window's own items.
enum SnowflakeToolbarItem {
    static let session = NSToolbarItem.Identifier("SnowflakeSession")
}

/// The Session area of a Snowflake window: the toolbar's warehouse, role, database and schema pickers, and Connection ▸
/// Use Warehouse…, Use Role…, Use Database… and Use Schema…. They change the console in front with USE on its own
/// session (a new console starts where the window's own sessions are, not where that console is); with another tab or
/// the explorer in front, they change what the window's own sessions use, for table tabs, the explorer and new consoles.
/// Choosing a warehouse never starts one: the picker says whether each is started or suspended, read with SHOW
/// WAREHOUSES, which needs none.
extension SnowflakeWindowController {
    /// The menu items the Session area adds: Connection ▸ Use Warehouse…, Use Role…, Use Database… and Use Schema….
    static var snowflakeSessionMenuItems: [MenuBuilder.Extra] {
        [
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Use Warehouse…", #selector(useSnowflakeWarehouse(_:)), symbol: "cpu")),
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Use Role…", #selector(useSnowflakeRole(_:)), symbol: "person.badge.key")),
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Use Database…", #selector(useSnowflakeDatabase(_:)), symbol: "cylinder")),
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Use Schema…", #selector(useSnowflakeSchema(_:)), symbol: "folder")),
        ]
    }

    /// The session pickers' toolbar item; nil for an identifier that isn't the window's own.
    func makeSnowflakeToolbarItem(_ identifier: NSToolbarItem.Identifier) -> NSToolbarItem? {
        guard identifier == SnowflakeToolbarItem.session else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = "Session"
        item.paletteLabel = "Warehouse, Role, Database and Schema"
        item.toolTip = "The Warehouse, Role, Database and Schema of the Console in Front"
        item.view = NSHostingView(rootView: SnowflakeSessionToolbarView(workspace: workspace, model: sessionModel))
        return item
    }

    /// Whether one of the Session area's commands can run now; nil for a command that isn't the area's.
    func canPerformSnowflakeSessionCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(useSnowflakeWarehouse(_:)), #selector(useSnowflakeRole(_:)), #selector(useSnowflakeDatabase(_:)), #selector(useSnowflakeSchema(_:)):
            sessionModel.canChange
        default:
            nil
        }
    }

    /// Connection ▸ Use Warehouse…, and the explorer's Use Warehouse on a warehouse (its name the item's
    /// `representedObject`).
    @objc func useSnowflakeWarehouse(_ sender: Any?) { choose(.warehouse, sender) }

    /// Connection ▸ Use Role…, and the explorer's Use Role on a role.
    @objc func useSnowflakeRole(_ sender: Any?) { choose(.role, sender) }

    /// Connection ▸ Use Database…, and the explorer's Use Database on a database.
    @objc func useSnowflakeDatabase(_ sender: Any?) { choose(.database, sender) }

    /// Connection ▸ Use Schema…, and the explorer's Use Schema on a schema (its database and name the item's
    /// `representedObject`, as `[database, schema]`).
    @objc func useSnowflakeSchema(_ sender: Any?) { choose(.schema, sender) }

    /// Uses the name an explorer item carries, or asks for one in a sheet listing the choices.
    private func choose(_ part: SnowflakeSessionModel.Part, _ sender: Any?) {
        let model = sessionModel
        if let item = sender as? NSMenuItem {
            if let name = item.representedObject as? String {
                Task { await model.use(part, name) }
                return
            }
            if let names = item.representedObject as? [String], names.count == 2 {
                Task { await model.use(.schema, names[1], inDatabase: names[0]) }
                return
            }
        }
        Task {
            await model.refresh(force: true)
            let items = model.choices(for: part)
            guard !items.isEmpty else {
                model.problem = model.problem ?? "There are no \(part.plural) to choose from."
                return
            }
            let picked = await RelationalConsoleSheets.present("Use \(part.rawValue)", over: presentingWindow, resizable: true) { finish in
                RelationalPickerView(title: "Use \(part.rawValue)", items: items, action: "Use", syntax: SnowflakeDialect()) { finish($0?.id) }
            }
            if let picked { await model.use(part, picked) }
        }
    }
}

// MARK: - The model

/// A warehouse the pickers offer, as SHOW WAREHOUSES lists it.
struct SnowflakeWarehouseChoice: Hashable, Sendable {
    var name: String
    /// "STARTED", "SUSPENDED", "RESIZING"…
    var state: String
    /// "X-Small", "Medium"…
    var size: String

    /// "Started", "Suspended".
    var stateText: String { state.isEmpty ? "" : state.prefix(1).uppercased() + state.dropFirst().lowercased() }

    /// What the picker shows: "COMPUTE_WH (Suspended)".
    var title: String { stateText.isEmpty ? name : "\(name) (\(stateText))" }
}

/// What the session pickers show and change, for the console in front (its own session, by USE) or, with another tab in
/// front, the window's sessions (`SnowflakeSession.setContext`). The lists come from SHOW WAREHOUSES, SHOW ROLES, the
/// connection's databases and SHOW SCHEMAS, none of which needs a warehouse.
@MainActor
@Observable
final class SnowflakeSessionModel {
    enum Part: String, CaseIterable {
        case warehouse = "Warehouse", role = "Role", database = "Database", schema = "Schema"

        var plural: String { rawValue.lowercased() + "s" }
    }

    /// The context in front: the console's session's, or the window's; nil before it's read, or with nothing connected.
    private(set) var context: SnowflakeSessionContext?
    private(set) var warehouses: [SnowflakeWarehouseChoice] = []
    private(set) var roles: [String] = []
    /// The schemas of the context's database.
    private(set) var schemas: [String] = []
    /// The last change's or list's problem, in a sentence; nil when there's none.
    var problem: String?
    private(set) var isChanging = false

    @ObservationIgnored private weak var workspace: RelationalWorkspaceModel?
    /// The connection the lists are of, and the database the schemas are of.
    @ObservationIgnored private var listedConnection: ConnectionProfile.ID?
    @ObservationIgnored private var listedDatabase: String?

    init(workspace: RelationalWorkspaceModel) {
        self.workspace = workspace
    }

    /// What the pickers change: the console in front (with its connection), or the connection in front.
    var target: (connection: RelationalOpenConnection, console: RelationalConsoleModel?)? {
        guard let workspace else { return nil }
        if let console = workspace.selectedTab?.console, console.connection.kind == .snowflake { return (console.connection, console) }
        guard let connection = workspace.frontConnection, connection.kind == .snowflake else { return nil }
        return (connection, nil)
    }

    /// Whether a part can be changed now: something is signed in, nothing is changing, and the console in front (when one
    /// is) is connected and not running.
    var canChange: Bool {
        guard !isChanging, let target, target.connection.snowflakeSession != nil else { return false }
        guard let console = target.console else { return true }
        return console.serverConnection is any SnowflakeConnection && !console.isBusy
    }

    /// The console's own session, when the console in front has one.
    private func consoleConnection(_ console: RelationalConsoleModel?) -> (any SnowflakeConnection)? {
        console?.serverConnection as? any SnowflakeConnection
    }

    /// Reads the context in front again, and the lists when they're of another connection (or `force`).
    func refresh(force: Bool = false) async {
        guard let target, let session = target.connection.snowflakeSession else {
            context = nil
            return
        }
        if let console = target.console, let connection = consoleConnection(console) {
            context = await connection.context
        } else {
            context = await session.context
        }
        if force || listedConnection != target.connection.id {
            listedConnection = target.connection.id
            listedDatabase = nil
            await readLists(session)
        }
        let database = context?.database ?? ""
        if force || listedDatabase != database {
            listedDatabase = database
            schemas = database.isEmpty ? [] : await names("SHOW SCHEMAS IN DATABASE " + SnowflakeDialect().quoteIdentifier(database), session)
        }
    }

    private func readLists(_ session: any SnowflakeSession) async {
        do {
            let result = try await session.withConnection(to: "") { connection in try await connection.query("SHOW WAREHOUSES") }
            let columns = result.columns.map { $0.name.lowercased() }
            func value(_ row: RelationalRow, _ column: String) -> String {
                columns.firstIndex(of: column).flatMap { $0 < row.count ? row[$0] : nil } ?? ""
            }
            warehouses = result.rows.map { SnowflakeWarehouseChoice(name: value($0, "name"), state: value($0, "state"), size: value($0, "size")) }
                .filter { !$0.name.isEmpty }
        } catch {
            warehouses = []
            problem = "The warehouses couldn’t be listed: " + OpenConnection.message(error)
        }
        roles = await names("SHOW ROLES", session)
    }

    /// The `name` column of a SHOW's rows; empty when the SHOW fails.
    private func names(_ sql: String, _ session: any SnowflakeSession) async -> [String] {
        guard let result = try? await session.withConnection(to: "", { connection in try await connection.query(sql) }),
              let index = result.columns.firstIndex(where: { $0.name.lowercased() == "name" }) else { return [] }
        return result.rows.compactMap { index < $0.count ? $0[index] : nil }
    }

    /// The databases the connection lists, the system's last.
    var databases: [String] {
        let all = target?.connection.databases ?? []
        return all.filter { !$0.isSystem }.map(\.name) + all.filter(\.isSystem).map(\.name)
    }

    /// The choices for a part, as Use Warehouse…'s sheet lists them, each with the USE statement it runs.
    func choices(for part: Part) -> [RelationalPickerItem] {
        let dialect = SnowflakeDialect()
        switch part {
        case .warehouse:
            return warehouses.map { warehouse in
                RelationalPickerItem(id: warehouse.name, title: warehouse.name, folder: warehouse.stateText,
                                     summary: [warehouse.stateText, warehouse.size].filter { !$0.isEmpty }.joined(separator: ", "),
                                     preview: "USE WAREHOUSE " + dialect.quoteIdentifier(warehouse.name) + ";")
            }
        case .role:
            return roles.map { RelationalPickerItem(id: $0, title: $0, folder: "Roles", summary: "", preview: "USE ROLE " + dialect.quoteIdentifier($0) + ";") }
        case .database:
            return databases.map {
                RelationalPickerItem(id: $0, title: $0, folder: "Databases", summary: "", preview: "USE DATABASE " + dialect.quoteIdentifier($0) + ";")
            }
        case .schema:
            let database = context?.database ?? ""
            return schemas.map {
                RelationalPickerItem(id: $0, title: $0, folder: database, summary: "",
                                     preview: "USE SCHEMA " + dialect.quoteIdentifier(database) + "." + dialect.quoteIdentifier($0) + ";")
            }
        }
    }

    /// The current value of a part, as Snowflake keeps the name; empty for none.
    func current(_ part: Part) -> String {
        switch part {
        case .warehouse: context?.warehouse ?? ""
        case .role: context?.role ?? ""
        case .database: context?.database ?? ""
        case .schema: context?.schema ?? ""
        }
    }

    /// Changes one part: USE on the console's session, or the window's sessions' context. A schema in another database
    /// moves to that database first. What Snowflake refuses (a warehouse the role may not use) says why in `problem`.
    func use(_ part: Part, _ name: String, inDatabase database: String? = nil) async {
        guard canChange, let target, let session = target.connection.snowflakeSession else {
            problem = "Wait for the console in front to finish, then choose again."
            return
        }
        isChanging = true
        problem = nil
        defer { isChanging = false }
        do {
            if let console = target.console {
                if part == .database || (part == .schema && database.map { $0 != current(.database) } == true) {
                    let moveTo = part == .database ? name : database ?? ""
                    console.switchDatabase(to: moveTo)
                    // The console runs its USE DATABASE on its own session; the schema follows once it's done.
                    try await Task.sleep(for: .milliseconds(100))
                    var waited = 0
                    while console.isBusy, waited < 300 {
                        try await Task.sleep(for: .milliseconds(50))
                        waited += 1
                    }
                }
                if part != .database, let connection = consoleConnection(console) {
                    try await connection.use(Self.change(part, name))
                }
            } else {
                var context = await session.context
                switch part {
                case .warehouse: context.warehouse = name
                case .role: context.role = name
                case .database:
                    context.database = name
                    context.schema = ""
                case .schema:
                    if let database { context.database = database }
                    context.schema = name
                }
                try await session.setContext(context)
            }
        } catch {
            problem = OpenConnection.message(error)
        }
        isChanging = false
        await refresh(force: part == .role)
    }

    /// The USE a part's change is.
    nonisolated static func change(_ part: Part, _ name: String) -> SnowflakeContextChange {
        switch part {
        case .warehouse: .warehouse(name)
        case .role: .role(name)
        case .database: .database(name)
        case .schema: .schema(name, database: nil)
        }
    }
}

extension RelationalPickerItem {
    /// A choice in a Use… sheet: its name, the group it's listed in, a line about it, and the statement it runs.
    init(id: String, title: String, folder: String, summary: String, preview: String) {
        self.id = id
        self.title = title
        self.folder = folder
        self.summary = summary
        self.preview = preview
        detail = nil
    }
}

// MARK: - The toolbar

/// The toolbar's session pickers: the warehouse (with whether it's started or suspended), the role, the database and the
/// schema of the console in front (else of the window's sessions); then a lock when the connection is read-only.
struct SnowflakeSessionToolbarView: View {
    let workspace: RelationalWorkspaceModel
    let model: SnowflakeSessionModel

    /// What, changing, means the pickers read the context again: the tab in front, its console's runs and database,
    /// and whether the connection in front is signed in.
    private struct Key: Hashable {
        var tab: UUID?
        var connection: ConnectionProfile.ID?
        var signedIn: Bool
        var consoleReady: Bool
        var revision: Int
        var database: String
    }

    var body: some View {
        let target = model.target
        let console = target?.console
        let key = Key(tab: workspace.selectedTabID, connection: target?.connection.id, signedIn: target?.connection.snowflakeSession != nil,
                      consoleReady: console?.serverConnection != nil, revision: console?.outputRevision ?? 0, database: console?.database ?? "")
        HStack(spacing: 4) {
            if let target, target.connection.snowflakeSession != nil, let context = model.context {
                warehousePicker(context)
                picker(.role, choices: model.roles, help: "The role statements run as: USE ROLE")
                picker(.database, choices: model.databases, help: "The database unqualified names are looked for in: USE DATABASE")
                picker(.schema, choices: model.schemas, help: "The schema unqualified names are looked for in: USE SCHEMA")
            } else {
                Picker("Session", selection: .constant("")) {
                    Text(target == nil ? "Not Signed In" : (target?.connection.snowflakeSession == nil ? "Signing In…" : "Reading the Session…")).tag("")
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .disabled(true)
                .accessibilityLabel("Session")
            }
            if target?.connection.isReadOnly == true {
                Image(systemName: "lock.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                    .help("A read-only connection: PuggleDB changes nothing on it.")
                    .accessibilityLabel("Read-only connection")
            }
        }
        .padding(.horizontal, 2)
        .task(id: key) { await model.refresh() }
    }

    /// The warehouse picker: each warehouse with its state, and “No Warehouse” in a warning's color when the session has
    /// none (statements that need one then fail until one is chosen).
    private func warehousePicker(_ context: SnowflakeSessionContext) -> some View {
        let current = context.warehouse
        let choices = model.warehouses
        return Picker("Warehouse", selection: Binding(get: { current }, set: { name in Task { await model.use(.warehouse, name) } })) {
            if current.isEmpty { Text("No Warehouse").tag("") }
            if !current.isEmpty, !choices.contains(where: { $0.name == current }) { Text(current).tag(current) }
            ForEach(choices, id: \.name) { warehouse in Text(warehouse.title).tag(warehouse.name) }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize()
        .disabled(!model.canChange || choices.isEmpty)
        .foregroundStyle(current.isEmpty ? Theme.warning : Theme.textPrimary)
        .help(current.isEmpty ? "The session has no warehouse, so statements that need one fail: choose one (USE WAREHOUSE)"
              : "The warehouse statements run on (USE WAREHOUSE). Choosing one doesn’t start it.")
        .accessibilityLabel("Warehouse")
    }

    private func picker(_ part: SnowflakeSessionModel.Part, choices: [String], help: String) -> some View {
        let current = model.current(part)
        return Picker(part.rawValue, selection: Binding(get: { current }, set: { name in Task { await model.use(part, name) } })) {
            if current.isEmpty { Text("No \(part.rawValue)").tag("") }
            if !current.isEmpty, !choices.contains(current) { Text(current).tag(current) }
            ForEach(choices, id: \.self) { name in Text(name).tag(name) }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize()
        .disabled(!model.canChange || choices.isEmpty)
        .help(help)
        .accessibilityLabel(part.rawValue)
    }
}
