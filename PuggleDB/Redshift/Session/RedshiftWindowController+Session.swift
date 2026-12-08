import AppKit
import PuggleDBKit
import SwiftUI

/// The toolbar's identifiers for a Redshift window's own items.
enum RedshiftToolbarItem {
    static let session = NSToolbarItem.Identifier("RedshiftSession")
}

/// The Session area of a Redshift window: the toolbar's database and schema pickers, Connection ▸ Use Database… and Use
/// Schema…, and Use Database and Use Schema on the explorer's databases and schemas.
///
/// **A Redshift connection reaches one database.** The console in front moves to another database by connecting to it
/// anew, so its session starts over there (after a warning when an open transaction or temporary tables would be lost).
/// Names in the cluster's other databases still read across, written with three parts (`analytics.public.visits`). A
/// table tab stays in its database. With no tab in front, choosing a database selects it in the explorer, where New
/// Console and the other commands act.
///
/// **The schema is the console's own.** Use Schema sets its session's search path (`SET search_path TO …`), so its
/// unqualified names are looked for there and its new tables made there. The pickers send nothing else, since every query
/// is billed on Serverless: the schemas are the ones the console's completions read when it connected (else the ones the
/// explorer has read), and the schema in use follows from the search path. It's read again (`SELECT current_schema()`)
/// only after a run of a script that mentions `search_path`.
///
/// Its menu items, commands and explorer items join the window's through these hooks: `kindMenuItems` and
/// `canPerformAreaCommand` (RedshiftWindowController.swift), and `openExplorerNode` and `addExplorerItems` (`+Explorer`).
extension RedshiftWindowController {
    /// The menu items the Session area adds: Connection ▸ Use Database… and Use Schema….
    static var redshiftSessionMenuItems: [MenuBuilder.Extra] {
        [
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Use Database…", #selector(useRedshiftDatabase(_:)), symbol: "cylinder")),
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Use Schema…", #selector(useRedshiftSchema(_:)), symbol: "folder")),
        ]
    }

    /// The session pickers' toolbar item; nil for an identifier that isn't the area's.
    func makeRedshiftSessionToolbarItem(_ identifier: NSToolbarItem.Identifier) -> NSToolbarItem? {
        guard identifier == RedshiftToolbarItem.session else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = "Session"
        item.paletteLabel = "Database and Schema"
        item.toolTip = "The Database and Schema of the Console in Front"
        item.view = NSHostingView(rootView: RedshiftSessionToolbarView(workspace: workspace, model: sessionModel))
        return item
    }

    /// Whether one of the area's commands can run now; nil for a command that isn't the area's.
    func canPerformRedshiftSessionCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(useRedshiftDatabase(_:)): sessionModel.canChooseDatabase
        case #selector(useRedshiftSchema(_:)): sessionModel.canChooseSchema
        default: nil
        }
    }

    /// Opens a node the area shows in a tool of its own: none.
    func openRedshiftSessionNode(_ node: RelationalExplorerNode, connection: RelationalOpenConnection) -> Bool { false }

    /// Use Database on a database and Use Schema on a schema, while a console on the same connection is in front: they
    /// move that console, as the toolbar's pickers do.
    func addRedshiftSessionItems(for node: RelationalExplorerNode, connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {
        guard sessionModel.console?.connection === connection, let database = node.database else { return }
        switch node.kind {
        case RelationalExplorerKinds.database:
            menu.command("Use Database", #selector(useRedshiftDatabase(_:)), symbol: "cylinder", in: .manage, representedObject: database)
        case RelationalExplorerKinds.schema:
            let schema = node.values["schema"] ?? node.title
            menu.command("Use Schema", #selector(useRedshiftSchema(_:)), symbol: "folder", in: .manage, representedObject: [database, schema])
        default:
            break
        }
    }

    /// Connection ▸ Use Database…, and the explorer's Use Database on a database (its name the item's `representedObject`).
    @objc func useRedshiftDatabase(_ sender: Any?) {
        let model = sessionModel
        if let name = (sender as? NSMenuItem)?.representedObject as? String {
            model.useDatabase(name)
            return
        }
        guard let connection = workspace.frontConnection else { return }
        let items = model.databaseItems(for: connection)
        guard !items.isEmpty else { return }
        Task {
            let picked = await RelationalConsoleSheets.present("Use Database", over: presentingWindow, resizable: true) { finish in
                RelationalPickerView(title: "Use Database", items: items, action: "Use", syntax: RedshiftDialect()) { finish($0?.id) }
            }
            if let picked { model.useDatabase(picked) }
        }
    }

    /// Connection ▸ Use Schema…, and the explorer's Use Schema on a schema (its database and name the item's
    /// `representedObject`, as `[database, schema]`).
    @objc func useRedshiftSchema(_ sender: Any?) {
        let model = sessionModel
        if let names = (sender as? NSMenuItem)?.representedObject as? [String], names.count == 2 {
            Task { await model.useSchema(names[1], inDatabase: names[0]) }
            return
        }
        Task {
            await model.refresh()
            let items = model.schemaItems()
            guard !items.isEmpty else {
                model.problem = "There are no schemas to choose from yet: they’re listed once the console has read its database’s catalog."
                return
            }
            let picked = await RelationalConsoleSheets.present("Use Schema", over: presentingWindow, resizable: true) { finish in
                RelationalPickerView(title: "Use Schema", items: items, action: "Use", syntax: RedshiftDialect()) { finish($0?.id) }
            }
            if let picked { await model.useSchema(picked) }
        }
    }
}

// MARK: - The model

/// What the session pickers show and change: the database in front (the selected tab's, else the explorer's selection's,
/// else the connection's own) and the schema of the console in front.
@MainActor
@Observable
final class RedshiftSessionModel {
    /// The schemas of the console's database (system ones left out), as its completions read them when it connected, else
    /// as the explorer has read them; empty with no console in front, or until one of them has read them.
    private(set) var schemas: [String] = []
    /// The schema the console in front looks for unqualified names in; empty with no console in front.
    private(set) var schema = ""
    /// The last change's problem, in a sentence; nil when there's none.
    var problem: String?
    private(set) var isChanging = false

    @ObservationIgnored private weak var workspace: RelationalWorkspaceModel?
    /// What each console's session has as its schema, by console: the connection it's known on (a new one, after another
    /// database or Reconnect, starts from Redshift's search path again), and the schema.
    @ObservationIgnored private var known: [ObjectIdentifier: KnownSchema] = [:]
    /// Each console's output when its schema was last worked out, so it's read again only after a run.
    @ObservationIgnored private var readAt: [ObjectIdentifier: Int] = [:]
    /// The read of a console's schema under way.
    @ObservationIgnored private var reading: Task<Void, Never>?

    /// A console's schema and the connection it's known on. The connection is held weakly rather than by its
    /// `ObjectIdentifier`: a connection that closed and went away can leave its address to the next one, which would then
    /// pass for it.
    private struct KnownSchema {
        weak var connection: (any RelationalConnection)?
        var schema: String
    }

    init(workspace: RelationalWorkspaceModel) {
        self.workspace = workspace
    }

    /// The console in front, when it's a Redshift console.
    var console: RelationalConsoleModel? {
        guard let console = workspace?.selectedTab?.console, console.connection.kind == .redshift else { return nil }
        return console
    }

    /// Whether the database in front can be changed: the connection in front is signed in and lists databases, nothing is
    /// changing, and the tab in front (when it works in a database) can move to another and isn't busy.
    var canChooseDatabase: Bool {
        guard !isChanging, let connection = workspace?.frontConnection, connection.redshiftSession != nil,
              !(connection.databases ?? []).isEmpty else { return false }
        guard let tab = workspace?.selectedTab, let model = tab.model as? any RelationalDatabaseTabModel else { return true }
        return model.switchesDatabases && tab.console?.isBusy != true
    }

    /// Whether the schema can be changed: a console is in front, connected and not running, and nothing is changing.
    var canChooseSchema: Bool {
        guard !isChanging, let console, console.connection.redshiftSession != nil else { return false }
        return console.serverConnection != nil && !console.isBusy
    }

    // MARK: Reading

    /// Works out the schemas and the schema of the console in front again. A console's schema is read from its session
    /// (`SELECT current_schema()`) only after a run of a script that mentions `search_path`; otherwise it's the one the
    /// pickers set, or the one Redshift's search path finds first.
    func refresh() async {
        forgetClosedConsoles()
        guard let console else {
            schemas = []
            schema = ""
            return
        }
        schemas = Self.choosable(listedSchemas(of: console))
        let key = ObjectIdentifier(console)
        guard let connection = console.serverConnection else {
            schema = ""
            return
        }
        if known[key]?.connection !== connection {
            known[key] = KnownSchema(connection: connection, schema: startingSchema(of: console))
            readAt[key] = console.outputRevision
        }
        if !console.isBusy, readAt[key] != console.outputRevision {
            readAt[key] = console.outputRevision
            if console.script.range(of: "search_path", options: .caseInsensitive) != nil {
                // On its own, so the toolbar looking again (the console is busy while it reads) doesn't stop it.
                reading = Task { [weak self] in
                    guard let read = await Self.readSchema(of: console, on: connection) else { return }
                    self?.known[key] = KnownSchema(connection: connection, schema: read)
                    if self?.console === console { self?.schema = read }
                }
            }
        }
        schema = known[key]?.schema ?? ""
    }

    /// Waits for a read of the console's schema that's under way.
    func waitForReading() async {
        await reading?.value
    }

    /// The schemas the console's completions read, else the ones the explorer has read for its database.
    private func listedSchemas(of console: RelationalConsoleModel) -> [String] {
        let catalog = console.completionCatalog
        if ScalarName.same(catalog.database, console.database), !catalog.schemas.isEmpty { return catalog.schemas }
        return console.connection.explorerChildren.values.joined()
            .filter { $0.kind == RelationalExplorerKinds.schema && $0.database.map { ScalarName.same($0, console.database) } == true }
            .map { $0.values["schema"] ?? $0.title }
            .uniqueByScalars()
    }

    /// The schemas a person chooses among: Redshift's own (`pg_catalog`, `information_schema`, `pg_automv`,
    /// `pg_internal`, `catalog_history` and the temporary ones: `RedshiftSchemaInfo.isSystem`) left out.
    nonisolated static func choosable(_ names: [String]) -> [String] {
        names.filter { !RedshiftSchemaInfo.isSystem($0) }
    }

    /// The schema a new session of the console looks in first: the first one in the search path its connection starts
    /// with (Redshift's `'$user', public`, unless the connection gives one) that the database has; `public` before its
    /// schemas are read.
    private func startingSchema(of console: RelationalConsoleModel) -> String {
        let user = console.connection.session?.user ?? console.connection.redshiftProfile?.user ?? ""
        let given = console.connection.redshiftProfile?.extraParameters.first { $0.key.lowercased() == "search_path" }?.value
        return Self.firstSchema(in: given ?? "'$user', public", user: user, among: listedSchemas(of: console))
    }

    /// The first schema of a search path (`'$user', public`) that's among `schemas`, `$user` being the user's; with no
    /// schemas read yet, the path's first that isn't `$user` (or `public`).
    nonisolated static func firstSchema(in searchPath: String, user: String, among schemas: [String]) -> String {
        let path = searchPath.split(separator: ",").map { part -> (name: String, isUser: Bool) in
            let word = part.trimmingCharacters(in: .whitespaces)
            let isQuoted = word.count >= 2 && (word.first == "'" || word.first == "\"") && word.last == word.first
            let name = isQuoted ? String(word.dropFirst().dropLast()) : word
            if name == "$user" { return (user, true) }
            // Redshift folds a name to lower case unless it's in double quotes.
            return (word.first == "\"" ? name : name.lowercased(), false)
        }.filter { !$0.name.isEmpty }
        guard !schemas.isEmpty else { return path.first { !$0.isUser }?.name ?? "public" }
        return path.first { schemas.containsByScalars($0.name) }?.name ?? ""
    }

    /// The console's schema as its session says (`SELECT current_schema()`, a statement of its own: it's one of
    /// Redshift's leader-node functions); nil when it couldn't be read (a failed transaction).
    private static func readSchema(of console: RelationalConsoleModel, on connection: any RelationalConnection) async -> String? {
        guard !console.isBusy, console.serverConnection === connection else { return nil }
        console.activity = .working
        defer { console.activity = nil }
        guard let result = try? await connection.query("SELECT current_schema()"), let row = result.rows.first, let value = row.first else { return nil }
        return value ?? ""
    }

    /// Forgets the consoles that were closed.
    private func forgetClosedConsoles() {
        let open = Set((workspace?.tabs ?? []).compactMap(\.console).map(ObjectIdentifier.init))
        known = known.filter { open.contains($0.key) }
        readAt = readAt.filter { open.contains($0.key) }
    }

    // MARK: Choices

    /// The databases Use Database… offers: the user's, then the system's (unless the connection hides them), with the one
    /// in front included even when the list doesn't have it.
    func databaseChoices(for connection: RelationalOpenConnection) -> (user: [String], system: [String]) {
        let databases = (connection.databases ?? []).filter(\.allowsConnections)
        var user = databases.filter { !$0.isSystem }.map(\.name)
        let system = connection.saved.relationalSettings.hidesSystemObjects ? [] : databases.filter(\.isSystem).map(\.name)
        if let current = workspace?.frontDatabase, !current.isEmpty, !user.containsByScalars(current), !system.containsByScalars(current) {
            user.insert(current, at: 0)
        }
        return (user, system)
    }

    /// Use Database…'s choices, each saying what choosing it does.
    func databaseItems(for connection: RelationalOpenConnection) -> [RelationalPickerItem] {
        let choices = databaseChoices(for: connection)
        let owners = Dictionary((connection.databases ?? []).map { ($0.name, $0.owner) }, uniquingKeysWith: { first, _ in first })
        let effect = console == nil ? "The explorer selects it, so New Console and the other commands work in it."
            : "The console connects to it anew: its session starts over there."
        func item(_ name: String, folder: String) -> RelationalPickerItem {
            let owner = owners[name].map { $0.isEmpty ? "" : "Owned by \($0). " } ?? ""
            return RelationalPickerItem(id: name, title: name, folder: folder, summary: owner + effect, preview: "")
        }
        return choices.user.map { item($0, folder: "Databases") } + choices.system.map { item($0, folder: "System Databases") }
    }

    /// Use Schema…'s choices, each with the statement it runs.
    func schemaItems() -> [RelationalPickerItem] {
        let database = console?.database ?? ""
        return schemas.map {
            RelationalPickerItem(id: $0, title: $0, folder: database, summary: "Unqualified names are looked for in it, and new tables made in it.",
                                 preview: Self.searchPathStatement($0) + ";")
        }
    }

    /// The statement that makes a schema the session's: `SET search_path TO sales`, the name in double quotes when it
    /// needs them.
    nonisolated static func searchPathStatement(_ schema: String) -> String {
        "SET search_path TO " + RedshiftDialect().quoteIdentifier(schema)
    }

    // MARK: Changing

    /// Moves the tab in front to another database (the console connects to it anew), or with no tab in front that works
    /// in one, selects the database in the explorer.
    func useDatabase(_ name: String) {
        guard canChooseDatabase, let workspace, let connection = workspace.frontConnection else {
            problem = "Wait for the console in front to finish, then choose again."
            return
        }
        problem = nil
        if let tab = workspace.selectedTab, tab.database != nil {
            workspace.switchDatabase(of: tab, to: name)
            return
        }
        workspace.treeSelection = .node(connection.id, Self.databaseNode(named: name, in: connection))
    }

    /// Makes a schema the console's (`SET search_path TO …` on its session), in another database first when it's given one
    /// (the console connects there anew). What Redshift refuses says why in the console's messages.
    func useSchema(_ name: String, inDatabase database: String? = nil) async {
        guard let console, !isChanging, console.connection.redshiftSession != nil else {
            problem = "Open a console to choose the schema it works in."
            return
        }
        isChanging = true
        problem = nil
        defer { isChanging = false }
        if let database, !ScalarName.same(database, console.database) {
            // Held until the console is ready on another connection, so that one can't take its address and pass for it.
            let before = console.serverConnection
            console.switchDatabase(to: database)
            guard await Self.connected(console, to: database, after: before) else {
                // Kept where it was (the person chose to keep an open transaction), or couldn't connect: the console says why.
                if ScalarName.same(console.database, database) { problem = "The console couldn’t connect to \(database)." }
                return
            }
        }
        guard let connection = console.serverConnection, !console.isBusy else {
            problem = "Wait for the console to finish, then choose again."
            return
        }
        console.activity = .working
        let done = await console.runControl(Self.searchPathStatement(name), on: connection)
        console.activity = nil
        guard done else {
            problem = "Redshift didn’t change the schema: the console’s messages say why."
            return
        }
        known[ObjectIdentifier(console)] = KnownSchema(connection: connection, schema: name)
        readAt[ObjectIdentifier(console)] = console.outputRevision
        schema = name
    }

    /// Waits (a minute at most) for a console that's moving to `database` to connect there on a connection other than
    /// `previous` (which the caller holds while it waits); false when it stayed where it was, or couldn't connect.
    private static func connected(_ console: RelationalConsoleModel, to database: String, after previous: (any RelationalConnection)?) async -> Bool {
        for _ in 0..<1_200 {
            guard ScalarName.same(console.database, database), !console.isClosed else { return false }
            if case .failed = console.connectionState { return false }
            if console.connectionState == .ready, let connection = console.serverConnection, connection !== previous, !console.isBusy {
                return true
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    /// The explorer's node for a database: the one it has read, else one like it (the window's commands act on its
    /// database either way).
    static func databaseNode(named name: String, in connection: RelationalOpenConnection) -> RelationalExplorerNode {
        let read = (connection.explorerRoots ?? []) + connection.explorerChildren.values.joined()
        return read.first { $0.kind == RelationalExplorerKinds.database && $0.database.map { ScalarName.same($0, name) } == true }
            ?? RelationalExplorerNode(id: "db:" + name, kind: RelationalExplorerKinds.database, title: name, symbol: "cylinder", isExpandable: true,
                                      database: name)
    }
}

// MARK: - Temporary tables

/// What Redshift's statements do to a console's session.
nonisolated enum RedshiftSessionScripts {
    /// Whether a statement makes a temporary table, which a console's new session (after a move to another database)
    /// wouldn't have: `CREATE TEMP TABLE`, `CREATE TEMPORARY TABLE` (`LOCAL` too) and `SELECT … INTO TEMP [TABLE] name`.
    /// (A name starting `#` is found by the shared console.)
    static func makesTemporaryTables(_ sql: String) -> Bool {
        let text = sql as NSString
        let tokens = RedshiftDialect().tokens(in: sql).filter { $0.kind != .comment }
        let words = tokens.map { text.substring(with: $0.range).uppercased() }
        for index in words.indices where tokens[index].kind != .string && (words[index] == "TEMP" || words[index] == "TEMPORARY") {
            let before = Array(words[..<index].suffix(2))
            if before.last == "CREATE" || before == ["CREATE", "LOCAL"] { return true }
            // SELECT … INTO TEMP names the new table next; INSERT INTO temp, or SELECT … INTO temp FROM, is a table called temp.
            guard before.last == "INTO", ["SELECT", "WITH"].contains(words.first ?? ""), index + 1 < tokens.count else { continue }
            let next = tokens[index + 1]
            if words[index + 1] == "TABLE" || next.kind == .identifier || next.kind == .quotedIdentifier { return true }
        }
        return false
    }
}

// MARK: - The toolbar

/// The toolbar's session pickers: the database in front, and with a console in front its schema; a warning when the last
/// change failed; then a lock when the connection is read-only.
struct RedshiftSessionToolbarView: View {
    let workspace: RelationalWorkspaceModel
    let model: RedshiftSessionModel

    /// What, changing, means the pickers work out the schema again: the tab in front, its console's connection, runs and
    /// database, the completions it read, what the explorer read, and whether the connection in front is signed in.
    private struct Key: Hashable {
        var tab: UUID?
        var connection: ConnectionProfile.ID?
        var signedIn: Bool
        var database: String
        var consoleState: String
        var busy: Bool
        var loading: Bool
        var revision: Int
        var tree: Int
    }

    var body: some View {
        let connection = workspace.frontConnection
        let console = model.console
        let key = Key(tab: workspace.selectedTabID, connection: connection?.id, signedIn: connection?.redshiftSession != nil,
                      database: console?.database ?? "", consoleState: console.map { "\($0.connectionState)" } ?? "", busy: console?.isBusy ?? false,
                      loading: console?.isLoadingCompletions ?? false, revision: console?.outputRevision ?? 0, tree: workspace.treeRevision)
        HStack(spacing: 4) {
            if let connection, connection.redshiftSession != nil, connection.databases != nil {
                databasePicker(connection)
                if let console { schemaPicker(console) }
            } else {
                Picker("Database", selection: .constant("")) {
                    Text(Self.waitingTitle(connection)).tag("")
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .disabled(true)
                .accessibilityLabel("Database")
            }
            if let problem = model.problem {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.warning)
                    .help(problem)
                    .accessibilityLabel(problem)
            }
            if connection?.isReadOnly == true {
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

    /// What the database picker says before there are databases to choose.
    private static func waitingTitle(_ connection: RelationalOpenConnection?) -> String {
        guard let connection else { return "No Database" }
        switch connection.state {
        case .connecting: return "Signing In…"
        case .failed: return "Not Signed In"
        case .connected: return "Listing Databases…"
        }
    }

    /// The database picker: the database in front, and the connection's others to use instead.
    private func databasePicker(_ connection: RelationalOpenConnection) -> some View {
        let current = workspace.frontDatabase ?? ""
        let choices = model.databaseChoices(for: connection)
        let canChange = model.canChooseDatabase
        let isTable = workspace.selectedTab.map { ($0.model as? any RelationalDatabaseTabModel)?.switchesDatabases == false } ?? false
        return Picker("Database", selection: Binding(get: { current.scalarName }, set: { model.useDatabase($0.text) })) {
            if current.isEmpty { Text("No Database").tag(ScalarName("")) }
            ForEach(choices.user, id: \.scalarName) { name in Text(name).tag(name.scalarName) }
            if !choices.system.isEmpty {
                Divider()
                ForEach(choices.system, id: \.scalarName) { name in Text(name).tag(name.scalarName) }
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize()
        .disabled(!canChange || choices.user.count + choices.system.count == 0)
        .help(isTable ? "The tab in front shows this database’s table: open a console to use another database"
              : "Use another database: the console in front connects to it anew, or the explorer selects it")
        .accessibilityLabel("Database")
    }

    /// The schema picker: the schema the console in front looks for unqualified names in, and its database's others.
    private func schemaPicker(_ console: RelationalConsoleModel) -> some View {
        let current = model.schema
        let choices = model.schemas
        return Picker("Schema", selection: Binding(get: { current }, set: { name in Task { await model.useSchema(name) } })) {
            if current.isEmpty { Text("No Schema").tag("") }
            if !current.isEmpty, !choices.contains(current) { Text(current).tag(current) }
            ForEach(choices, id: \.self) { name in Text(name).tag(name) }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize()
        .disabled(!model.canChooseSchema || choices.isEmpty)
        .help("The schema the console looks for unqualified names in: SET search_path")
        .accessibilityLabel("Schema")
    }
}
