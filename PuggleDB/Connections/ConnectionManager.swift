import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// The Connection Manager: every saved connection, in folders, as a sheet on the main window. Connect, make, edit,
/// duplicate and delete connections, arrange them in folders (drag a connection onto a folder), find them by name,
/// server or tag, bring one in from a connection string, and import and export Redis connections. SQL Server and Azure
/// SQL Database connections have an editor of their own (`SQLServerConnectionEditorView`), and so do MySQL and Amazon
/// Aurora MySQL ones (`MySQLConnectionEditorView`).
@MainActor
enum ConnectionManager {
    /// What the Connection Manager opens with.
    enum Start {
        case list
        case newConnection
        case connectionString(String)
        case edit(ConnectionProfile.ID)
    }

    private static var sheet: NSWindow?
    /// The Connection Manager showing now, if any.
    private(set) static weak var shownState: ConnectionManagerState?

    /// Shows the Connection Manager, on the page asked for. If it's already open, it goes to that page there (a
    /// link that arrives while it's showing opens its connection), asking first if that would lose changes.
    static func show(app: AppModel, over window: NSWindow?, startingWith start: Start = .list) {
        if let sheet, sheet.isVisible {
            sheet.makeKeyAndOrderFront(nil)
            shownState?.open(start, askingIn: sheet)
            return
        }
        let state = ConnectionManagerState(app: app)
        state.sourceWindow = window
        if let window { fit(state, to: window, with: nil) }
        state.open(start, askingIn: nil)
        shownState = state
        let host = NSHostingController(rootView: ConnectionManagerView(state: state))
        host.sizingOptions = .preferredContentSize
        let panel = NSWindow(contentViewController: host)
        panel.title = "Connection Manager"
        panel.styleMask = [.titled, .closable, .resizable]
        sheet = panel
        state.close = { [weak panel] in
            guard let panel else { return }
            stopFollowingWindow()
            if let parent = panel.sheetParent { parent.endSheet(panel) } else { panel.close() }
            sheet = nil
        }
        if let window {
            window.beginSheet(panel)
            follow(window, with: panel, for: state)
        } else {
            panel.center()
            panel.makeKeyAndOrderFront(nil)
        }
    }

    static func closeIfOpen() {
        guard let sheet else { return }
        stopFollowingWindow()
        if let parent = sheet.sheetParent { parent.endSheet(sheet) } else { sheet.close() }
        self.sheet = nil
    }

    /// How much of the window the Connection Manager shows over stays in sight below it, at the least: the Connection
    /// Manager, and the sheets that open over it, are never taller than the window's content less this.
    static let marginBelow: CGFloat = 20
    /// How much of the window stays in sight on each side of the Connection Manager, at the least.
    static let marginBeside: CGFloat = 20
    /// Watches the window the Connection Manager shows over for a new size.
    private static var windowResizes: (any NSObjectProtocol)?

    /// Sets the most the Connection Manager may take of `window`: its width less `marginBeside` on each side, and its
    /// content under its toolbar less `marginBelow`, each less whatever of the sheet's own frame isn't content.
    private static func fit(_ state: ConnectionManagerState, to window: NSWindow, with panel: NSWindow?) {
        let frame = panel.map { CGSize(width: $0.frame.width - $0.contentLayoutRect.width, height: $0.frame.height - $0.contentLayoutRect.height) } ?? .zero
        state.widthLimit = max(0, window.frame.width - 2 * marginBeside - frame.width)
        state.heightLimit = max(0, window.contentLayoutRect.height - marginBelow - frame.height)
    }

    /// Keeps the Connection Manager, and the sheets over it, to `window`'s size as the window is resized.
    private static func follow(_ window: NSWindow, with panel: NSWindow, for state: ConnectionManagerState) {
        fit(state, to: window, with: panel)
        stopFollowingWindow()
        windowResizes = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak window, weak panel, weak state] _ in
            MainActor.assumeIsolated {
                guard let window, let state else { return }
                fit(state, to: window, with: panel)
            }
        }
    }

    private static func stopFollowingWindow() {
        if let windowResizes { NotificationCenter.default.removeObserver(windowResizes) }
        windowResizes = nil
    }
}

@MainActor
@Observable
final class ConnectionManagerState {
    enum Page {
        case list
        case chooseKind
        /// A new connection's string, or setting it up by hand, for a kind of database.
        case pasteOrManual(DatabaseKind)
        case editor(ConnectionEditorState)
        case postgresEditor(PostgresConnectionEditorState)
        case redisEditor(RedisConnectionEditorState)
        /// A SQL Server or Azure SQL Database connection's editor.
        case sqlServerEditor(SQLServerConnectionEditorState)
        /// A MySQL or Amazon Aurora MySQL connection's editor.
        case mySQLEditor(MySQLConnectionEditorState)
        /// A SQLite connection's editor.
        case sqliteEditor(SQLiteConnectionEditorState)
        /// A Snowflake connection's editor.
        case snowflakeEditor(SnowflakeConnectionEditorState)
        /// An Amazon Redshift connection's editor.
        case redshiftEditor(RedshiftConnectionEditorState)
        /// An Amazon DynamoDB connection's editor.
        case dynamoDBEditor(DynamoDBConnectionEditorState)
    }

    let app: AppModel
    var page: Page = .list
    var selection: Set<ConnectionProfile.ID> = []
    /// The search field's text: a connection matches when its name, its servers or one of its tags has it
    /// ("env:production", "production").
    var filter = ""
    /// The tags the list is narrowed to: a connection passes when, for each key chosen, it has one of the values chosen
    /// for that key. The filter and the search both apply.
    var tagFilter: Set<ConnectionTag> = []
    var pastedString = ""
    var usesPastedString = true
    var pasteProblem: String?
    /// The kind of database `pastedString` was pasted for.
    private var pastedKind: DatabaseKind?
    /// "Open in a new window": the connections made here get a window of their own. Off each time the Connection
    /// Manager opens.
    var opensInNewWindow = false
    /// The window the Connection Manager shows over, which connections are made from (see `AppModel.connect`).
    @ObservationIgnored weak var sourceWindow: NSWindow?
    var close: () -> Void = {}
    /// The tallest the Connection Manager, and each sheet that opens over it, may be: its window's content less
    /// `ConnectionManager.marginBelow`, so their buttons stay in the window; nil when it shows on its own.
    var heightLimit: CGFloat?
    /// The widest the Connection Manager may be: its window's width less `ConnectionManager.marginBeside` on each side;
    /// nil when it shows on its own.
    var widthLimit: CGFloat?

    /// Goes to the page a request asked for. Leaving a connection whose changes aren't saved asks first, in `window`.
    func open(_ start: ConnectionManager.Start, askingIn window: NSWindow?) {
        let next: Page
        switch start {
        case .list:
            return
        case .newConnection:
            next = .chooseKind
        case .connectionString(let text):
            next = editorPage(forConnectionString: text)
        case .edit(let id):
            guard let saved = app.library[id] else { return }
            next = editorPage(for: saved)
        }
        guard let editing = openEditor, editing.hasChanges, let window else {
            page = next
            return
        }
        let name = editing.name.trimmingCharacters(in: .whitespaces)
        let alert = NSAlert()
        alert.messageText = name.isEmpty ? "Discard the new connection’s settings?" : "Discard your changes to “\(name)”?"
        alert.informativeText = "Another connection was asked for while you were editing this one, and its changes aren’t saved."
        alert.addButton(withTitle: "Discard Changes")
        alert.addButton(withTitle: "Keep Editing")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.page = next }
        }
    }

    init(app: AppModel) {
        self.app = app
    }

    /// The editor showing, if one is: whether its settings changed, and the connection's name.
    private var openEditor: (hasChanges: Bool, name: String)? {
        switch page {
        case .editor(let editor): (editor.hasChanges, editor.draft.profile.name)
        case .postgresEditor(let editor): (editor.hasChanges, editor.draft.profile.name)
        case .redisEditor(let editor): (editor.hasChanges, editor.draft.profile.name)
        case .sqlServerEditor(let editor): (editor.hasChanges, editor.draft.profile.name)
        case .mySQLEditor(let editor): (editor.hasChanges, editor.draft.profile.name)
        case .sqliteEditor(let editor): (editor.hasChanges, editor.draft.profile.name)
        case .snowflakeEditor(let editor): (editor.hasChanges, editor.draft.profile.name)
        case .redshiftEditor(let editor): (editor.hasChanges, editor.draft.profile.name)
        case .dynamoDBEditor(let editor): (editor.hasChanges, editor.draft.profile.name)
        case .list, .chooseKind, .pasteOrManual: nil
        }
    }

    /// The editor for a saved connection: the one for its kind of database.
    private func editorPage(for saved: SavedConnection) -> Page {
        switch saved.settings {
        case .mongoDB:
            .editor(ConnectionEditorState(app: app, draft: ConnectionDraft(saved: saved), isNew: false))
        case .postgreSQL:
            .postgresEditor(PostgresConnectionEditorState(app: app, draft: PostgresConnectionDraft(saved: saved), isNew: false))
        case .redis:
            .redisEditor(RedisConnectionEditorState(app: app, draft: RedisConnectionDraft(saved: saved), isNew: false))
        case .sqlServer:
            .sqlServerEditor(SQLServerConnectionEditorState(app: app, draft: SQLServerConnectionDraft(saved: saved), isNew: false))
        case .mySQL:
            .mySQLEditor(MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(saved: saved), isNew: false))
        case .sqlite:
            .sqliteEditor(SQLiteConnectionEditorState(app: app, saved: saved))
        case .snowflake:
            .snowflakeEditor(SnowflakeConnectionEditorState(app: app, draft: SnowflakeConnectionDraft(saved: saved), isNew: false))
        case .redshift:
            .redshiftEditor(RedshiftConnectionEditorState(app: app, draft: RedshiftConnectionDraft(saved: saved), isNew: false))
        case .dynamoDB:
            .dynamoDBEditor(DynamoDBConnectionEditorState(app: app, draft: DynamoDBConnectionDraft(saved: saved), isNew: false))
        }
    }

    /// A new connection's editor, filled in from a connection string: PostgreSQL's for a PostgreSQL string, Redis's for
    /// a Redis one, SQL Server's for a SQL Server one (`sqlserver://` and `mssql://` links too), MySQL's for a MySQL
    /// string (`mysql://` and `jdbc:mysql://` links too), Amazon Aurora MySQL's for an Aurora endpoint's host name or a
    /// MySQL string to one, MongoDB's otherwise. A string that can't be read leaves the editor blank. Nothing connects,
    /// and nothing is saved, until the person says.
    private func editorPage(forConnectionString text: String) -> Page {
        switch Self.kind(ofConnectionString: text) {
        case let kind? where kind.windowKind == .mySQL:
            return mySQLEditorPage(for: text, kind: kind)
        case .sqlite?:
            return sqliteEditorPage(for: text)
        case .snowflake?:
            return snowflakeEditorPage(for: text)
        case .redshift?:
            return redshiftEditorPage(for: text)
        case .dynamoDB?:
            return dynamoDBEditorPage(for: text)
        case .sqlServer?, .azureSQL?:
            do {
                let draft = try SQLServerConnectionDraft(parsing: text, library: library)
                return .sqlServerEditor(SQLServerConnectionEditorState(app: app, draft: draft, isNew: true))
            } catch {
                // The editor opens blank, saying why the string couldn't be read.
                let editor = SQLServerConnectionEditorState(app: app, draft: SQLServerConnectionDraft(), isNew: true)
                editor.problem = "That connection string couldn’t be read. " + OpenConnection.message(error)
                return .sqlServerEditor(editor)
            }
        case .postgreSQL?:
            let draft = (try? PostgresConnectionDraft(parsing: text, library: library)) ?? PostgresConnectionDraft()
            return .postgresEditor(PostgresConnectionEditorState(app: app, draft: draft, isNew: true))
        case .redis?:
            let draft = (try? RedisConnectionDraft(parsing: text, library: library)) ?? RedisConnectionDraft()
            return .redisEditor(RedisConnectionEditorState(app: app, draft: draft, isNew: true))
        default:
            let draft = ConnectionDraft(connectionString: text, library: library) ?? ConnectionDraft(library: library)
            return .editor(ConnectionEditorState(app: app, draft: draft, isNew: true))
        }
    }

    /// A Snowflake connection string in Snowflake's editor, filled in; one that can't be read leaves the editor blank,
    /// saying why.
    private func snowflakeEditorPage(for text: String) -> Page {
        do {
            return .snowflakeEditor(SnowflakeConnectionEditorState(app: app, draft: try SnowflakeConnectionDraft(parsing: text, library: library), isNew: true))
        } catch {
            let editor = SnowflakeConnectionEditorState(app: app, draft: SnowflakeConnectionDraft(), isNew: true)
            editor.problem = "That connection string couldn’t be read. " + OpenConnection.message(error)
            return .snowflakeEditor(editor)
        }
    }

    /// An Amazon Redshift connection string in Redshift's editor, filled in; one that can't be read leaves the editor
    /// blank, saying why.
    private func redshiftEditorPage(for text: String) -> Page {
        do {
            return .redshiftEditor(RedshiftConnectionEditorState(app: app, draft: try RedshiftConnectionDraft(parsing: text, library: library), isNew: true))
        } catch {
            let editor = RedshiftConnectionEditorState(app: app, draft: RedshiftConnectionDraft(), isNew: true)
            editor.problem = "That connection string couldn’t be read. " + OpenConnection.message(error)
            return .redshiftEditor(editor)
        }
    }

    /// An Amazon DynamoDB connection string in DynamoDB's editor, filled in; one that can't be read leaves the editor
    /// blank, saying why.
    private func dynamoDBEditorPage(for text: String) -> Page {
        do {
            return .dynamoDBEditor(DynamoDBConnectionEditorState(app: app, draft: try DynamoDBConnectionDraft(parsing: text, library: library), isNew: true))
        } catch {
            let editor = DynamoDBConnectionEditorState(app: app, draft: DynamoDBConnectionDraft(), isNew: true)
            editor.problem = "That connection string couldn’t be read. " + OpenConnection.message(error)
            return .dynamoDBEditor(editor)
        }
    }

    /// A SQLite connection string in SQLite's editor: the file it names, which the person then picks in an open panel
    /// that starts there (a path gives the sandbox no access). One that can't be read leaves the editor blank, saying why.
    private func sqliteEditorPage(for text: String) -> Page {
        do {
            return .sqliteEditor(try SQLiteConnectionEditorState(app: app, connectionString: text))
        } catch {
            let editor = SQLiteConnectionEditorState(newIn: app)
            editor.problem = "That connection string couldn’t be read. " + OpenConnection.message(error)
            return .sqliteEditor(editor)
        }
    }

    /// A link's or the clipboard's text in the editor of a kind (MySQL or Amazon Aurora MySQL). One that can't be read
    /// leaves the editor blank, saying why.
    private func mySQLEditorPage(for text: String, kind: DatabaseKind) -> Page {
        do {
            return .mySQLEditor(try mySQLEditor(for: text, kind: kind))
        } catch {
            let editor = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(kind: kind), isNew: true)
            editor.problem = "That connection string couldn’t be read. " + OpenConnection.message(error)
            return .mySQLEditor(editor)
        }
    }

    /// The editor of a kind (MySQL, Amazon Aurora MySQL or MariaDB) for text: an Aurora endpoint's host name fills in the
    /// host and region, a connection string the settings it has (read by the Kit). Throws why it can't be read.
    private func mySQLEditor(for text: String, kind: DatabaseKind) throws -> MySQLConnectionEditorState {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if MySQLConnectionDraft.isRDSHost(trimmed) {
            guard kind == .mySQL || kind == .mariaDB else {
                return MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(host: trimmed, library: library), isNew: true)
            }
            // An Amazon RDS endpoint on MySQL's tile: a MySQL connection to it, with no AWS settings; on MariaDB's, an
            // Amazon RDS for MariaDB instance's, a MariaDB one.
            var draft = MySQLConnectionDraft(kind: kind)
            draft.typeHost(trimmed)
            draft.profile.name = library.library.unusedName(draft.profile.suggestedName)
            return MySQLConnectionEditorState(app: app, draft: draft, isNew: true)
        }
        return MySQLConnectionEditorState(app: app, draft: try MySQLConnectionDraft(parsing: trimmed, kind: kind, library: library), isNew: true)
    }

    /// After the editor: the saved connection selected in the list, or connected to (Save & Connect).
    func finishEditing(_ saved: SavedConnection?, connect: Bool) {
        if let saved {
            selection = [saved.id]
            if connect {
                self.connect(saved.id)
                return
            }
        }
        page = .list
    }

    var library: LibraryModel { app.library }

    /// Whether a connection shows in the list: it matches the search and the tag filter.
    func matches(_ connection: SavedConnection) -> Bool {
        Self.matches(connection, search: filter) && Self.matches(connection, tagFilter: tagFilter)
    }

    /// Whether a connection's name, servers or tags have the search's text. A tag matches as "key:value" (the search may
    /// have spaces around its colon), so "env:production", "env: production" and "prod" all find env: production.
    static func matches(_ connection: SavedConnection, search: String) -> Bool {
        let text = search.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return true }
        if connection.displayName.localizedCaseInsensitiveContains(text) || connection.serverDescription.localizedCaseInsensitiveContains(text) {
            return true
        }
        let compact = text.lowercased().replacingOccurrences(of: #"\s*:\s*"#, with: ":", options: .regularExpression)
        return connection.tags.contains { ($0.key + ":" + $0.value).contains(compact) }
    }

    /// Whether a connection passes a tag filter: for each key chosen, it has one of the values chosen (values of one key
    /// combine with OR, keys with AND).
    static func matches(_ connection: SavedConnection, tagFilter: Set<ConnectionTag>) -> Bool {
        let wanted = Dictionary(grouping: tagFilter, by: \.key)
        return wanted.allSatisfy { key, tags in connection.tags.contains { $0.key == key && tags.contains($0) } }
    }

    /// Whether the list is narrowed: by the search or by tags.
    var isFiltering: Bool { !filter.trimmingCharacters(in: .whitespaces).isEmpty || !tagFilter.isEmpty }

    var matchCount: Int { library.connections.filter(matches).count }

    /// Every tag the saved connections have, by key, each key's values in order: the tag filter's choices.
    var tagChoices: [(key: String, values: [String])] {
        Dictionary(grouping: Set(library.connections.flatMap(\.tags)), by: \.key)
            .map { (key: $0.key, values: $0.value.map(\.value).sorted()) }
            .sorted { $0.key < $1.key }
    }

    /// Whether a folder shows: always, unless the list is narrowed and nothing in it (or in its folders) matches.
    func showsFolder(_ id: UUID) -> Bool {
        guard isFiltering else { return true }
        let contents = library.library.contents(of: id)
        return contents.connections.contains(where: matches) || contents.folders.contains { showsFolder($0.id) }
    }

    /// The tag filter's button: "Tags", the one tag chosen, or how many are.
    var tagFilterTitle: String {
        switch tagFilter.count {
        case 0: "Tags"
        case 1: tagFilter.first?.description ?? "Tags"
        default: "\(tagFilter.count) Tags"
        }
    }

    // MARK: Importing and exporting Redis connections

    /// Import Redis Connections…: a file of them, read and saved, with what happened; the list shows, with the
    /// connections imported selected.
    func importRedisConnections(over window: NSWindow?) {
        RedisConnectionTransfer.chooseAndImport(app: app, over: window, finished: { [weak self] report in
            guard let self, !report.savedIDs.isEmpty else { return }
            filter = ""
            tagFilter = []
            selection = Set(report.savedIDs)
            page = .list
        })
    }

    /// Export Redis Connections…: the selected Redis connections checked to export (all of them when none is selected).
    func exportRedisConnections(over window: NSWindow?) {
        let selected = library.connections.filter { selection.contains($0.id) && $0.kind == .redis }.map(\.id)
        RedisConnectionExportSheet.show(app: app, preselecting: selected, over: window)
    }

    var hasRedisConnections: Bool { library.connections.contains { $0.kind == .redis } }

    func connectSelected() {
        let selected = library.connections.filter { selection.contains($0.id) }
        guard !selected.isEmpty else { return }
        connect(selected)
    }

    /// Connects to one connection: Connect on a row, and the editor's Save & Connect.
    func connect(_ id: ConnectionProfile.ID) {
        guard let connection = library[id] else { return }
        connect([connection])
    }

    /// Closes the Connection Manager, then opens the connections in the windows the app picks for them: a window of
    /// their kind, a new one when "Open in a new window" is checked (see `WindowRouting`).
    private func connect(_ connections: [SavedConnection]) {
        let source = sourceWindow
        let inNewWindow = opensInNewWindow
        close()
        app.connect(connections, from: source, inNewWindow: inNewWindow)
    }

    func edit(_ id: ConnectionProfile.ID?) {
        guard let id = id ?? selection.first, let saved = library[id] else { return }
        page = editorPage(for: saved)
    }

    func duplicateSelected() {
        Task {
            for id in selection {
                if let copy = try? await library.duplicate(id) { selection = [copy.id] }
            }
        }
    }

    func deleteSelected(over window: NSWindow?) {
        let doomed = library.connections.filter { selection.contains($0.id) }
        guard !doomed.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = doomed.count == 1 ? "Delete “\(doomed[0].name)”?" : "Delete \(doomed.count) connections?"
        alert.informativeText = "This removes the connection’s settings and the password saved for it in your keychain. Its databases on the server aren’t touched. This can’t be undone."
        alert.addButton(withTitle: "Delete Connection").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        Task {
            guard await CollectionTabModel.confirm(alert, over: window) else { return }
            // A window that has one of them open asks what its Disconnect asks first; Cancel there keeps them all.
            app.askBeforeDisconnecting(doomed.map(\.id)) { [self] in
                Task {
                    for connection in doomed { app.disconnect(connection.id) }
                    await library.delete(doomed.map(\.id))
                    // A Redis connection's Workbench runs, CLI lines, analysis reports and tips go with it.
                    for connection in doomed where connection.kind == .redis {
                        RedisCommandHistories.deleteHistory(of: connection.id)
                        RedisToolsStorage.deleteData(of: connection.id)
                    }
                    selection = []
                }
            }
        }
    }

    func newFolder(over window: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = "New Folder"
        alert.informativeText = "Name the folder:"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "Folder name"
        alert.accessoryView = field
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        Task {
            guard await CollectionTabModel.confirm(alert, over: window) else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return }
            let parent = selection.first.flatMap { library[$0]?.folderID }
            library.addFolder(named: name, in: parent)
        }
    }

    /// Copies the selected connections' strings (without passwords) to the clipboard, or to another pasteboard when one is
    /// given (the self-test's own, which other apps don't change).
    func copyConnectionStrings(to pasteboard: NSPasteboard = .general) {
        let strings = library.connections.filter { selection.contains($0.id) }.compactMap { connection -> String? in
            switch connection.settings {
            case .mongoDB(let profile): ConnectionString.format(profile)
            case .postgreSQL(let profile): PostgresConnectionString.format(profile)
            case .redis(let profile): RedisConnectionString.format(profile)
            case .sqlServer(let profile): SQLServerConnectionString.format(profile)
            // A MySQL or Amazon Aurora MySQL connection's `mysql://` link: its settings, never its password or other
            // secrets (nor Aurora's AWS settings, which no link holds).
            case .mySQL(let profile): MySQLConnectionString.format(profile)
            // A SQLite connection's `file:` URI.
            case .sqlite(let profile): SQLiteConnectionString.format(profile)
            // A Snowflake connection's `snowflake://` link, without secrets.
            case .snowflake(let profile): SnowflakeConnectionString.format(profile)
            // An Amazon Redshift connection's `redshift://` link, without secrets.
            case .redshift(let profile): RedshiftConnectionString.format(profile)
            // An Amazon DynamoDB connection's `dynamodb://` or `dax://` link, without secrets.
            case .dynamoDB(let profile): DynamoDBConnectionString.format(profile)
            }
        }
        guard !strings.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(strings.joined(separator: "\n"), forType: .string)
    }

    /// The kind of database a connection string is for, or nil when it isn't one: MongoDB's (`mongodb://`,
    /// `mongodb+srv://`), Redis's (`redis://`, `rediss://`), Snowflake's (`snowflake://`, `jdbc:snowflake://`, an account's
    /// `https://….snowflakecomputing.com` address), Amazon Redshift's (`redshift://`, `jdbc:redshift://`,
    /// `jdbc:redshift:iam://`, ODBC settings for Redshift's driver or an endpoint, a `postgresql://` URI to an endpoint, an
    /// endpoint's host), Amazon DynamoDB's (`dynamodb://`, `dax://` and `daxs://` links, a DynamoDB or DAX endpoint's
    /// address, a table's ARN, `export AWS_ACCESS_KEY_ID=…` lines), MySQL's (`mysql://`, `jdbc:mysql://`, or `Server=…;Port=…`
    /// settings with MySQL's keywords), MariaDB's (`mariadb://`, `jdbc:mariadb://`), Amazon Aurora MySQL's (an Amazon RDS
    /// endpoint's host name, or a MySQL string to one), SQLite's (a database file's path, a `file:` URI, `sqlite:` and
    /// `jdbc:sqlite:` strings, `Data Source=` naming a file), SQL Server's (`Server=…;…` settings, `jdbc:sqlserver://`, `sqlserver://`, `mssql://`) or PostgreSQL's (a URI
    /// or key=value pairs). Redis's, MySQL's and SQL Server's are recognized before PostgreSQL's, whose key=value form
    /// they could look like, MySQL's before SQL Server's, which takes any `Server=` string, and SQLite's before SQL
    /// Server's, which takes any `Data Source=` one. Redshift's come before MySQL's, SQL Server's and PostgreSQL's, whose
    /// forms its strings share: a PostgreSQL URI is Redshift's only when its host is a Redshift endpoint.
    static func kind(ofConnectionString text: String) -> DatabaseKind? {
        if text.hasPrefix("mongodb://") || text.hasPrefix("mongodb+srv://") { return .mongoDB }
        if RedisConnectionString.looksLikeConnectionString(text) { return .redis }
        if !text.isEmpty, SnowflakeConnectionString.looksLikeConnectionString(text) { return .snowflake }
        if !text.isEmpty, RedshiftConnectionString.looksLikeConnectionString(text) { return .redshift }
        if !text.isEmpty, DynamoDBConnectionString.looksLikeConnectionString(text) { return .dynamoDB }
        if let kind = MySQLConnectionDraft.kind(ofConnectionString: text) {
            // A kind still to come never gets a connection from a paste or the clipboard.
            return kind.isSupported ? kind : nil
        }
        if !text.isEmpty, SQLiteConnectionString.looksLikeConnectionString(text) { return .sqlite }
        if SQLServerConnectionDraft.looksLikeConnectionString(text) { return .sqlServer }
        if !text.isEmpty, PostgresConnectionString.looksLikeConnectionString(text) { return .postgreSQL }
        return nil
    }

    /// A connection string from the clipboard, of any kind, when there's one.
    static var clipboardConnectionString: String? { clipboardConnection?.text }

    /// The clipboard's connection string and the kind of database it's for, when it holds one.
    static var clipboardConnection: (text: String, kind: DatabaseKind)? { connection(on: .general) }

    /// A pasteboard's connection string and the kind of database it's for, when it holds one: the clipboard's, or the
    /// self-test's own pasteboard's, which other apps don't change.
    static func connection(on pasteboard: NSPasteboard) -> (text: String, kind: DatabaseKind)? {
        let text = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return kind(ofConnectionString: text).map { (text, $0) }
    }

    /// The clipboard's connection string for a tile's paste page, when it holds one the tile takes: one of the tile's
    /// kind, or on either MySQL tile any MySQL string, since the MySQL and Amazon Aurora MySQL tiles each take the
    /// other's. Another pasteboard is read instead when one is given.
    static func clipboardString(for kind: DatabaseKind, on pasteboard: NSPasteboard = .general) -> String? {
        guard let clipboard = connection(on: pasteboard) else { return nil }
        // A mariadb:// link is MariaDB's alone; MariaDB's tile takes MySQL's strings too.
        if clipboard.kind == .mariaDB, kind != .mariaDB { return nil }
        let bothMySQL = clipboard.kind.windowKind == .mySQL && kind.windowKind == .mySQL
        return clipboard.kind == kind || bothMySQL ? clipboard.text : nil
    }

    /// Paste URI: the editor for the clipboard's connection string (another pasteboard's when one is given), filled in.
    func importFromClipboard(_ pasteboard: NSPasteboard = .general) {
        guard let text = Self.connection(on: pasteboard)?.text else { return }
        page = editorPage(forConnectionString: text)
    }

    /// The strings a tile's paste page takes, in a few words, for its explanation: Amazon Aurora MySQL's takes MySQL's
    /// (`mysql://` and `jdbc:mysql://` links, `Server=…` settings) and an endpoint's host name.
    static func pasteForms(for kind: DatabaseKind) -> String {
        switch kind {
        case .postgreSQL: "a postgresql:// URI or key=value pairs"
        case .redis: "a redis:// or rediss:// URI"
        case .sqlServer, .azureSQL: "Server=… settings, or a sqlserver:// or jdbc:sqlserver:// URL"
        case .mySQL: "a mysql:// or jdbc:mysql:// link, or Server=… settings"
        case .auroraMySQL: "a mysql:// or jdbc:mysql:// link, Server=… settings, or an endpoint’s host name from the cluster’s page in AWS"
        case .mariaDB: "a mariadb://, jdbc:mariadb:// or mysql:// link, or Server=… settings"
        case .sqlite: "a database file’s path, a file: URI, or a sqlite:, jdbc:sqlite: or Data Source= string"
        case .snowflake: "a snowflake:// or jdbc:snowflake:// link, or the account’s https://….snowflakecomputing.com address"
        case .redshift: "a redshift://, jdbc:redshift:// or postgresql:// link, ODBC settings, or the endpoint from the Amazon Redshift console"
        case .dynamoDB: "a dynamodb:// or dax:// link, an endpoint’s address, a table’s ARN, or export AWS_ACCESS_KEY_ID=… lines"
        default: "standard or SRV"
        }
    }

    /// The page for pasting a new connection's string, or setting it up by hand. What was pasted for another kind of
    /// database is cleared.
    func choosePasteOrManual(_ kind: DatabaseKind) {
        if pastedKind != kind {
            pastedString = ""
            usesPastedString = true
            pasteProblem = nil
            pastedKind = kind
        }
        page = .pasteOrManual(kind)
    }

    /// What the paste page says about a string of another kind: "That’s a Redis connection string. To use it, go Back
    /// and choose Redis."
    static func otherKindProblem(_ kind: DatabaseKind) -> String {
        let name = kind.displayName
        let article = name.first.map { "AEIOU".contains($0) } == true ? "an" : "a"
        return "That’s \(article) \(name) connection string. To use it, go Back and choose \(name)."
    }

    /// The pasted string (or a blank connection) in the editor for its kind of database. A string of another kind
    /// says which kind it is. The MySQL and Amazon Aurora MySQL tiles read the same strings, so each takes the other's
    /// and the tile chosen decides the kind, as the Azure SQL Database tile does with SQL Server's: an Aurora cluster
    /// behind a name of its own on Aurora's tile, an Amazon RDS for MySQL instance on MySQL's.
    func continueFromPaste(_ kind: DatabaseKind) {
        let text = pastedString.trimmingCharacters(in: .whitespacesAndNewlines)
        let pastedKind = Self.kind(ofConnectionString: text)
        func problem(_ error: any Error) -> String {
            if let pastedKind, pastedKind != kind { return Self.otherKindProblem(pastedKind) }
            return (error as? LocalizedError)?.errorDescription ?? "That isn’t a connection string PuggleDB can read."
        }
        switch kind {
        case .postgreSQL:
            guard usesPastedString else {
                page = .postgresEditor(PostgresConnectionEditorState(app: app, draft: PostgresConnectionDraft(), isNew: true))
                return
            }
            // A Redis URI with options passes for key=value pairs: it's never read as PostgreSQL's.
            guard pastedKind != .redis else {
                pasteProblem = problem(ConnectionStringError.notPostgres)
                return
            }
            do {
                let draft = try PostgresConnectionDraft(parsing: text, library: library)
                page = .postgresEditor(PostgresConnectionEditorState(app: app, draft: draft, isNew: true))
            } catch {
                pasteProblem = problem(error)
            }
        case .sqlServer, .azureSQL:
            guard usesPastedString else {
                page = .sqlServerEditor(SQLServerConnectionEditorState(app: app, draft: SQLServerConnectionDraft(kind: kind), isNew: true))
                return
            }
            guard pastedKind == .sqlServer else {
                pasteProblem = pastedKind.map(Self.otherKindProblem)
                    ?? "That isn’t a SQL Server connection string: it has Server= or Data Source=, or starts with sqlserver://, mssql:// or jdbc:sqlserver://."
                return
            }
            do {
                var draft = try SQLServerConnectionDraft(parsing: text, library: library)
                // The Azure SQL Database tile makes an Azure SQL Database connection, whatever the string's server.
                if kind == .azureSQL { draft.profile.kind = .azureSQL }
                page = .sqlServerEditor(SQLServerConnectionEditorState(app: app, draft: draft, isNew: true))
            } catch {
                pasteProblem = problem(error)
            }
        case .auroraMySQL, .mySQL, .mariaDB:
            guard usesPastedString else {
                page = .mySQLEditor(MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(kind: kind), isNew: true))
                return
            }
            // Server=… settings without a port, which could be SQL Server's too, are MySQL's on its tiles.
            let takesSettings = (pastedKind == .sqlServer || pastedKind == nil) && MySQLConnectionDraft.takes(text)
            // MariaDB's tile takes its own links and every MySQL string (an Amazon RDS host is an RDS for MariaDB one's).
            if kind == .mariaDB {
                guard pastedKind?.windowKind == .mySQL || takesSettings else {
                    pasteProblem = pastedKind.map(Self.otherKindProblem)
                        ?? "That isn’t a MariaDB connection string: it starts with mariadb://, jdbc:mariadb:// or mysql://, or has Server=… settings."
                    return
                }
            }
            guard pastedKind == .mySQL || pastedKind == .auroraMySQL || takesSettings || kind == .mariaDB else {
                pasteProblem = pastedKind.map(Self.otherKindProblem) ?? (kind != .auroraMySQL
                    ? "That isn’t a MySQL connection string: it starts with mysql:// or jdbc:mysql://, or has Server=… settings."
                    : "That isn’t an Amazon Aurora MySQL connection string: it’s a mysql:// or jdbc:mysql:// link, Server=… settings, "
                        + "or an endpoint’s host name ending in .rds.amazonaws.com.")
                return
            }
            do {
                page = .mySQLEditor(try mySQLEditor(for: text, kind: kind))
            } catch {
                pasteProblem = OpenConnection.message(error)
            }
        case .sqlite:
            guard usesPastedString else {
                page = .sqliteEditor(SQLiteConnectionEditorState(newIn: app))
                return
            }
            guard pastedKind == .sqlite else {
                pasteProblem = pastedKind.map(Self.otherKindProblem)
                    ?? "That isn’t a SQLite connection string: it’s a database file’s path, a file: URI, or a sqlite:, jdbc:sqlite: or Data Source= string."
                return
            }
            page = sqliteEditorPage(for: text)
        case .snowflake:
            guard usesPastedString else {
                page = .snowflakeEditor(SnowflakeConnectionEditorState(app: app, draft: SnowflakeConnectionDraft(), isNew: true))
                return
            }
            guard pastedKind == .snowflake else {
                pasteProblem = pastedKind.map(Self.otherKindProblem)
                    ?? "That isn’t a Snowflake connection string: it starts with snowflake:// or jdbc:snowflake://, or it’s the account’s https://….snowflakecomputing.com address."
                return
            }
            do {
                page = .snowflakeEditor(SnowflakeConnectionEditorState(app: app, draft: try SnowflakeConnectionDraft(parsing: text, library: library), isNew: true))
            } catch {
                pasteProblem = problem(error)
            }
        case .redshift:
            guard usesPastedString else {
                page = .redshiftEditor(RedshiftConnectionEditorState(app: app, draft: RedshiftConnectionDraft(), isNew: true))
                return
            }
            // Redshift's tile takes the forms its strings share with others' (a postgresql:// URI or key=value settings to a
            // custom domain, ODBC settings without Redshift's driver): what Redshift reads is Redshift's here.
            do {
                page = .redshiftEditor(RedshiftConnectionEditorState(app: app, draft: try RedshiftConnectionDraft(parsing: text, library: library), isNew: true))
            } catch {
                pasteProblem = problem(error)
            }
        case .dynamoDB:
            guard usesPastedString else {
                page = .dynamoDBEditor(DynamoDBConnectionEditorState(app: app, draft: DynamoDBConnectionDraft(), isNew: true))
                return
            }
            // DynamoDB's tile also takes the plain addresses no kind claims, such as DynamoDB local's http://localhost:8000.
            if let pastedKind, pastedKind != .dynamoDB {
                pasteProblem = Self.otherKindProblem(pastedKind)
                return
            }
            do {
                page = .dynamoDBEditor(DynamoDBConnectionEditorState(app: app, draft: try DynamoDBConnectionDraft(parsing: text, library: library), isNew: true))
            } catch {
                pasteProblem = problem(error)
            }
        case .redis:
            guard usesPastedString else {
                page = .redisEditor(RedisConnectionEditorState(app: app, draft: RedisConnectionDraft(), isNew: true))
                return
            }
            guard pastedKind == .redis else {
                pasteProblem = pastedKind.map(Self.otherKindProblem)
                    ?? "That isn’t a Redis connection string: it starts with redis:// or rediss://."
                return
            }
            do {
                let draft = try RedisConnectionDraft(parsing: text, library: library)
                page = .redisEditor(RedisConnectionEditorState(app: app, draft: draft, isNew: true))
            } catch {
                pasteProblem = problem(error)
            }
        default:
            guard usesPastedString else {
                page = .editor(ConnectionEditorState(app: app, draft: ConnectionDraft(library: library), isNew: true))
                return
            }
            do {
                let draft = try ConnectionDraft(parsing: text, library: library)
                page = .editor(ConnectionEditorState(app: app, draft: draft, isNew: true))
            } catch {
                pasteProblem = problem(error)
            }
        }
    }

}

/// The Connection Manager's pages: the list, then (for a new connection) the kind of database, the string or by hand,
/// and the editor.
private struct ConnectionManagerView: View {
    @Bindable var state: ConnectionManagerState

    var body: some View {
        Group {
            switch state.page {
            case .list:
                ConnectionListPage(state: state)
            case .chooseKind:
                ChooseKindPage(state: state)
            case .pasteOrManual(let kind):
                PasteOrManualPage(state: state, kind: kind)
            case .editor(let editor):
                ConnectionEditorView(editor: editor) { saved, connect in state.finishEditing(saved, connect: connect) }
            case .postgresEditor(let editor):
                PostgresConnectionEditorView(editor: editor) { saved, connect in state.finishEditing(saved, connect: connect) }
            case .redisEditor(let editor):
                RedisConnectionEditorView(editor: editor) { saved, connect in state.finishEditing(saved, connect: connect) }
            case .sqlServerEditor(let editor):
                SQLServerConnectionEditorView(editor: editor) { saved, connect in state.finishEditing(saved, connect: connect) }
            case .mySQLEditor(let editor):
                MySQLConnectionEditorView(editor: editor) { saved, connect in state.finishEditing(saved, connect: connect) }
            case .sqliteEditor(let editor):
                SQLiteConnectionEditorView(editor: editor) { saved, connect in state.finishEditing(saved, connect: connect) }
            case .snowflakeEditor(let editor):
                SnowflakeConnectionEditorView(editor: editor) { saved, connect in state.finishEditing(saved, connect: connect) }
            case .redshiftEditor(let editor):
                RedshiftConnectionEditorView(editor: editor) { saved, connect in state.finishEditing(saved, connect: connect) }
            case .dynamoDBEditor(let editor):
                DynamoDBConnectionEditorView(editor: editor) { saved, connect in state.finishEditing(saved, connect: connect) }
            }
        }
        .frame(maxWidth: state.widthLimit, maxHeight: state.heightLimit, alignment: .top)
        .environment(\.sheetHeightLimit, state.heightLimit)
    }
}

// MARK: - The list

private struct ConnectionListPage: View {
    @Bindable var state: ConnectionManagerState
    @State private var window: NSWindow?

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if let problem = state.library.loadProblem {
                problemBar(problem, closing: "Close the warning about reading your connections") { state.library.loadProblem = nil }
            }
            if let problem = state.library.saveProblem {
                problemBar(problem, closing: "Close the warning about saving your connections") { state.library.saveProblem = nil }
            }
            if state.library.connections.isEmpty && state.library.folders.isEmpty {
                EmptyStateView(symbol: "powerplug", title: "No Connections Yet",
                               message: "Make a connection to a database server: paste its connection string, or fill in its settings.",
                               buttonTitle: "New Connection…") { state.page = .chooseKind }
            } else {
                ConnectionTable(state: state, window: window)
            }
            Divider()
            footer
        }
        .frame(minWidth: 800, idealWidth: 920, minHeight: 420, idealHeight: 500)
        .background(WindowReader(window: $window))
    }

    /// The toolbar's buttons, each as wide as it needs.
    private var toolbarButtons: some View {
        HStack(spacing: 6) {
            Group {
                Button {
                    state.page = .chooseKind
                } label: {
                    Label("New Connection", systemImage: "plus")
                }
                .help("Make a new connection")
                Button {
                    state.newFolder(over: window)
                } label: {
                    Label("New Folder", systemImage: "folder.badge.plus")
                }
                .help("Make a folder to keep connections in")
                Divider().frame(height: 18)
                Button("Edit…") { state.edit(nil) }
                    .disabled(state.selection.count != 1)
                Button("Duplicate") { state.duplicateSelected() }
                    .disabled(state.selection.isEmpty)
                Button("Delete…") { state.deleteSelected(over: window) }
                    .disabled(state.selection.isEmpty)
                Divider().frame(height: 18)
                Button {
                    state.importFromClipboard()
                } label: {
                    Label("Paste URI", systemImage: "doc.on.clipboard")
                }
                .disabled(ConnectionManagerState.clipboardConnectionString == nil)
                .help("Make a connection from the connection string on the clipboard")
                Button {
                    state.copyConnectionStrings()
                } label: {
                    Label("Copy URI", systemImage: "link")
                }
                .disabled(state.selection.isEmpty)
                .help("Copy the selected connections’ strings, without passwords")
                Menu {
                    Button("Import Redis Connections…") { state.importRedisConnections(over: window) }
                    Button("Export Redis Connections…") { state.exportRedisConnections(over: window) }
                        .disabled(!state.hasRedisConnections)
                } label: {
                    Image(systemName: "square.and.arrow.up.on.square", describedAs: "Import or export Redis connections")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.visible)
                .help("Import or export Redis connections")
                .accessibilityLabel("Import or export Redis connections")
            }
            .fixedSize()
        }
    }

    private var toolbar: some View {
        HStack(spacing: 6) {
            // On a narrow window the buttons with icons show only their icons (VoiceOver still reads their names).
            ViewThatFits(in: .horizontal) {
                toolbarButtons.labelStyle(.titleAndIcon)
                toolbarButtons.labelStyle(.iconOnly)
            }
            // Offered the toolbar's room before the filter field, so the names show whenever they fit.
            .layoutPriority(1)
            Spacer(minLength: 8)
            tagFilterMenu
            TextField("Filter connections", text: $state.filter)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 120, maxWidth: 200)
                .accessibilityLabel("Filter connections")
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .frame(height: 42)
    }

    /// The tag filter: each key with its values to check, values of one key combining with OR.
    private var tagFilterMenu: some View {
        Menu {
            ForEach(state.tagChoices, id: \.key) { choice in
                Section(choice.key) {
                    ForEach(choice.values, id: \.self) { value in
                        Toggle(value, isOn: tagBinding(ConnectionTag(key: choice.key, value: value)))
                    }
                }
            }
            if !state.tagFilter.isEmpty {
                Divider()
                Button("Show Every Tag") { state.tagFilter = [] }
            }
        } label: {
            // The icon, and how many tags are chosen: the rows show which.
            if state.tagFilter.isEmpty {
                Image(systemName: "tag", describedAs: tagFilterName)
            } else {
                Label { Text("\(state.tagFilter.count)") } icon: { Image(systemName: "tag.fill", describedAs: tagFilterName) }
                    .labelStyle(.titleAndIcon)
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(state.tagChoices.isEmpty)
        .help(state.tagChoices.isEmpty ? "Tag connections in their settings to filter by tag"
              : state.tagFilter.isEmpty ? "Show only connections with these tags" : "Showing connections tagged \(state.tagFilter.sorted().map(\.description).joined(separator: ", "))")
        .accessibilityLabel(tagFilterName)
    }

    /// What VoiceOver calls the tag filter, with the tags chosen when there are some.
    private var tagFilterName: String {
        state.tagFilter.isEmpty ? "Filter by tag" : "Filter by tag: \(state.tagFilterTitle)"
    }

    private func tagBinding(_ tag: ConnectionTag) -> Binding<Bool> {
        Binding(get: { state.tagFilter.contains(tag) }, set: { on in
            if on { state.tagFilter.insert(tag) } else { state.tagFilter.remove(tag) }
        })
    }

    /// A warning about the library, with OK to close it; `name` is what VoiceOver calls its OK, saying which warning it
    /// closes, as both can show at once. VoiceOver skips the icon, as on the app's other warning bars: the text says
    /// what's wrong.
    private func problemBar(_ text: String, closing name: String, dismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning).accessibilityHidden(true)
            Text(text).font(.db(12)).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("OK", action: dismiss).controlSize(.small)
                .accessibilityLabel(name)
        }
        .padding(10)
        .background(Theme.warning.opacity(0.1))
    }

    private var footer: some View {
        HStack {
            Toggle("Show on Launch", isOn: Binding(get: { state.app.settings.showsConnectionManagerAtLaunch },
                                                   set: { state.app.settings.showsConnectionManagerAtLaunch = $0 }))
                .toggleStyle(.checkbox)
            if state.isFiltering {
                Text("\(state.matchCount) of \(state.library.connections.count) connections match")
                    .font(.db(11)).foregroundStyle(Theme.textSecondary)
                    .padding(.leading, 8)
            }
            Spacer()
            Toggle("Open in a new window", isOn: $state.opensInNewWindow)
                .toggleStyle(.checkbox)
                .help("Open the connection in a window of its own, rather than in this one")
                .padding(.trailing, 6)
            Button("Close") { state.close() }
                .keyboardShortcut(.cancelAction)
            Button("Connect") { state.connectSelected() }
                .keyboardShortcut(.defaultAction)
                .disabled(state.selection.isEmpty)
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
    }
}

/// The folders and connections, with Name (and tags), Server, Security and Last Connected columns.
private struct ConnectionTable: View {
    @Bindable var state: ConnectionManagerState
    /// The Connection Manager's window, for the sheets its context menu opens.
    var window: NSWindow?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                header("Name").frame(minWidth: 220, maxWidth: .infinity, alignment: .leading)
                header("Server").frame(width: 230, alignment: .leading)
                header("Security").frame(width: 170, alignment: .leading)
                header("Last Connected").frame(width: 130, alignment: .leading)
            }
            .padding(.horizontal, 16)
            .frame(height: 24)
            .background(Theme.bar)
            Divider()
            List(selection: $state.selection) {
                FolderContents(folderID: nil, state: state)
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            .dropDestination(for: String.self) { items, _ in
                state.library.move(items.compactMap { UUID(uuidString: $0).map(ConnectionProfile.ID.init) }, to: nil)
                return true
            }
            .contextMenu(forSelectionType: ConnectionProfile.ID.self) { ids in
                if !ids.isEmpty {
                    Button("Connect") {
                        state.selection = ids
                        state.connectSelected()
                    }
                    Divider()
                    Button("Edit…") { state.edit(ids.first) }.disabled(ids.count != 1)
                    Button("Duplicate") {
                        state.selection = ids
                        state.duplicateSelected()
                    }
                    Button("Delete…") {
                        state.selection = ids
                        state.deleteSelected(over: nil)
                    }
                    Divider()
                    Button("Copy Connection String") {
                        state.selection = ids
                        state.copyConnectionStrings()
                    }
                    if ids.contains(where: { state.library[$0]?.kind == .redis }) {
                        Button("Export Redis Connections…") {
                            state.selection = ids
                            state.exportRedisConnections(over: window)
                        }
                    }
                    Divider()
                    Menu("Color") {
                        ForEach(ConnectionColor.allCases) { color in
                            Button(color.displayName) { setColor(color, of: ids) }
                        }
                    }
                    Menu("Move to Folder") {
                        Button("Top Level") { state.library.move(Array(ids), to: nil) }
                        ForEach(state.library.folders) { folder in
                            Button(folder.name) { state.library.move(Array(ids), to: folder.id) }
                        }
                    }
                }
            } primaryAction: { ids in
                guard let id = ids.first else { return }
                state.connect(id)
            }
        }
    }

    private func header(_ title: String) -> some View {
        Text(title).font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
    }

    private func setColor(_ color: ConnectionColor, of ids: Set<ConnectionProfile.ID>) {
        Task {
            for id in ids {
                guard var saved = state.library[id] else { continue }
                saved.color = color
                try? await state.library.save(saved, secrets: nil)
            }
        }
    }
}

/// A folder's folders (each opening into its own contents) and connections.
private struct FolderContents: View {
    let folderID: UUID?
    @Bindable var state: ConnectionManagerState

    var body: some View {
        let contents = state.library.library.contents(of: folderID)
        ForEach(contents.folders.filter { state.showsFolder($0.id) }) { folder in
            DisclosureGroup {
                FolderContents(folderID: folder.id, state: state)
            } label: {
                FolderRow(folder: folder, state: state)
            }
        }
        ForEach(contents.connections.filter(state.matches)) { connection in
            ConnectionRow(connection: connection, state: state)
                .tag(connection.id)
                .draggable(connection.id.description)
        }
    }
}

private struct FolderRow: View {
    let folder: ConnectionFolder
    @Bindable var state: ConnectionManagerState
    @State private var isTargeted = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder.fill").foregroundStyle(Theme.accent)
            Text(folder.name).font(.db(13, .medium))
            Spacer()
        }
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 4).fill(isTargeted ? Theme.dropTarget : .clear))
        .dropDestination(for: String.self) { items, _ in
            state.library.move(items.compactMap { UUID(uuidString: $0).map(ConnectionProfile.ID.init) }, to: folder.id)
            return true
        } isTargeted: { isTargeted = $0 }
        .contextMenu {
            Button("Rename Folder…") { rename() }
            Button("Delete Folder") { state.library.removeFolder(folder.id) }
        }
    }

    private func rename() {
        let alert = NSAlert()
        alert.messageText = "Rename Folder"
        let field = NSTextField(string: folder.name)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            let name = field.stringValue.trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { state.library.renameFolder(folder.id, to: name) }
        }
    }
}

private struct ConnectionRow: View {
    let connection: SavedConnection
    let state: ConnectionManagerState

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 7) {
                ColorDot(color: Theme.connectionColor(connection.color), size: 9)
                DatabaseLogo(kind: connection.kind, size: 18)
                    .help(connection.kind.displayName)
                Text(connection.displayName)
                    .font(.db(13))
                    .lineLimit(1)
                    .layoutPriority(1)
                if connection.isReadOnly {
                    Image(systemName: "lock.fill").font(.system(size: 9)).foregroundStyle(Theme.textTertiary)
                        .accessibilityLabel("read-only")
                }
                if state.app.isConnected(connection.id) {
                    Text("Connected").font(.db(10, .medium)).foregroundStyle(Theme.success)
                }
                if !connection.tags.isEmpty {
                    tags
                }
            }
            .frame(minWidth: 220, maxWidth: .infinity, alignment: .leading)
            Text(Self.hosts(connection))
                .font(.code(11.5))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .frame(width: 230, alignment: .leading)
                .help(connection.serverDescription)
            Text(Self.security(connection))
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .frame(width: 170, alignment: .leading)
            Text(connection.lastConnectedAt.map { Self.relative($0) } ?? "Never")
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 130, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    /// The tags as small capsules, as many as fit after the name, then "+2" for the rest; all of them in the help tag.
    private var tags: some View {
        let sorted = connection.tags.sorted()
        return ViewThatFits(in: .horizontal) {
            capsules(sorted, shown: 3)
            capsules(sorted, shown: 2)
            capsules(sorted, shown: 1)
            capsules(sorted, shown: 0)
        }
        .help(sorted.map(\.description).joined(separator: ", "))
    }

    private func capsules(_ tags: [ConnectionTag], shown: Int) -> some View {
        HStack(spacing: 4) {
            ForEach(tags.prefix(shown), id: \.self) { tag in
                TagCapsule(tag: tag, fontSize: 10)
            }
            if tags.count > shown {
                Text("+\(tags.count - shown)")
                    .font(.db(10, .medium))
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Theme.hover))
                    .accessibilityLabel("\(tags.count - shown) more \(tags.count - shown == 1 ? "tag" : "tags")")
            }
        }
        .fixedSize()
    }

    /// The servers, short: "cluster0.example.net", "db.example.com:5432".
    static func hosts(_ connection: SavedConnection) -> String {
        switch connection.settings {
        case .mongoDB(let profile): profile.endpoint.hostsDescription
        case .postgreSQL(let profile): profile.serverDescription
        case .redis(let profile): profile.serverDescription
        case .sqlServer(let profile): profile.serverDescription
        case .mySQL(let profile): profile.serverDescription
        case .sqlite(let profile): profile.serverDescription
        case .snowflake(let profile): profile.serverDescription
        case .redshift(let profile): profile.listedServer
        case .dynamoDB(let profile): profile.serverDescription
        }
    }

    /// "[TLS] root @ admin", "None"; for PostgreSQL, "[TLS] postgres @ shop".
    static func security(_ connection: SavedConnection) -> String {
        var parts: [String] = []
        switch connection.settings {
        case .mongoDB(let profile):
            if profile.usesTLS { parts.append("[TLS]") }
            if profile.auth.requiresCredentials {
                let user = profile.auth.username.isEmpty ? "certificate" : profile.auth.username
                parts.append("\(user) @ \(profile.auth.resolvedSource(defaultDatabase: profile.defaultDatabase))")
            } else {
                parts.append("None")
            }
        case .postgreSQL(let profile):
            if profile.sslMode.requiresTLS { parts.append("[TLS]") }
            parts.append((profile.username.isEmpty ? "(no user)" : profile.username) + " @ " + profile.initialDatabase)
        case .redis(let profile):
            if profile.usesTLS { parts.append("[TLS]") }
            parts.append((profile.username.isEmpty ? "default" : profile.username) + " @ db\(profile.database)")
        case .sqlServer(let profile):
            if profile.encryption != .optional { parts.append("[TLS]") }
            let user = profile.authentication.userName.flatMap { $0.isEmpty ? nil : $0 } ?? profile.authentication.displayName
            parts.append(user + " @ " + (profile.database.isEmpty ? "default" : profile.database))
        case .mySQL(let profile):
            if profile.tlsMode.requiresTLS { parts.append("[TLS]") }
            let user = profile.authentication.userName.flatMap { $0.isEmpty ? nil : $0 } ?? profile.authentication.displayName
            parts.append(user + " @ " + (profile.database.isEmpty ? "no database" : profile.database))
        case .sqlite:
            // A file on this Mac: nobody signs in.
            parts.append("None")
        case .snowflake(let profile):
            if profile.usesTLS { parts.append("[TLS]") }
            parts.append((profile.user.isEmpty ? profile.authentication.displayName : profile.user) + " @ "
                         + (profile.database.isEmpty ? "default" : profile.database))
        case .redshift(let profile):
            if profile.sslMode.requiresTLS { parts.append("[TLS]") }
            parts.append((profile.user.isEmpty ? profile.authentication.displayName : profile.user) + " @ " + profile.effectiveDatabase)
        case .dynamoDB(let profile):
            if profile.effectiveEndpointURL?.scheme != "http" { parts.append("[TLS]") }
            parts.append(profile.aws.keys.displayName)
        }
        return parts.joined(separator: " ")
    }

    static func relative(_ date: Date) -> String {
        // A connection made a moment ago would read "in 0 seconds".
        if abs(date.timeIntervalSinceNow) < 60 { return "Just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - New connection: the kind, then the string or by hand

/// "What kind of database do you want to connect to?": every database with its logo, the ones PuggleDB connects to
/// first and the ones still to come after them, faded and marked Coming Soon (`DatabaseKind.offered`).
private struct ChooseKindPage: View {
    @Bindable var state: ConnectionManagerState

    private let columns = Array(repeating: GridItem(.fixed(KindTile.width), spacing: 12), count: 4)

    var body: some View {
        VStack(spacing: 18) {
            Text("New Connection").font(.db(17, .bold))
            Text("What kind of database do you want to connect to?")
                .font(.db(13))
                .foregroundStyle(Theme.textSecondary)
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(DatabaseKind.offered, id: \.self) { kind in
                    KindTile(kind: kind, isDefault: kind == DatabaseKind.offered.first) { state.choose(kind) }
                }
            }
            .scrollsWhenShort()
            HStack {
                Button("Cancel") { state.page = .list }
                    .keyboardShortcut(.cancelAction)
                Spacer()
            }
        }
        .padding(24)
        .frame(width: 4 * KindTile.width + 3 * 12 + 48)
    }

}

extension ConnectionManagerState {
    /// A tile chosen in New Connection: the page for pasting its kind's string or setting it up by hand; SQLite's editor
    /// for SQLite, whose database file is chosen there (a pasted path's too, since a path gives no access to the file).
    func choose(_ kind: DatabaseKind) {
        guard kind.isSupported else { return }
        switch kind {
        case .mongoDB, .postgreSQL, .redis, .sqlServer, .azureSQL, .auroraMySQL, .mySQL, .mariaDB, .snowflake, .redshift, .dynamoDB: choosePasteOrManual(kind)
        case .sqlite: page = .sqliteEditor(SQLiteConnectionEditorState(newIn: app))
        }
    }
}

/// One database in the New Connection grid: its logo and name. One PuggleDB doesn't connect to yet is faded, can't be
/// chosen, and says Coming Soon.
private struct KindTile: View {
    static let width: CGFloat = 140

    let kind: DatabaseKind
    /// Return chooses it.
    let isDefault: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        if kind.isSupported {
            Button(action: action) { tile }
                .buttonStyle(.plain)
                .keyboardShortcut(isDefault ? .defaultAction : nil)
                .onHover { hovering = $0 }
                .help("Connect to \(kind.displayName)")
                .accessibilityLabel(kind.displayName)
        } else {
            // Not a disabled button: its dimming would come on top of the tile's own fading.
            tile
                .help("\(kind.displayName) is coming in a later version of PuggleDB")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(kind.displayName), coming soon")
        }
    }

    private var tile: some View {
        let isEnabled = kind.isSupported
        let highlighted = hovering && isEnabled
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return VStack(spacing: 8) {
            DatabaseLogo(kind: kind, size: 64)
                .opacity(isEnabled ? 1 : 0.6)
                .saturation(isEnabled ? 1 : 0.75)
            Text(kind.displayName)
                .font(.db(12.5, .semibold))
                .foregroundStyle(isEnabled ? Theme.textPrimary : Theme.textSecondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxHeight: .infinity, alignment: .top)
            if !isEnabled {
                Text("Coming Soon")
                    .font(.db(10, .semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Theme.hover))
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .padding(.top, 16)
        .padding(.bottom, 12)
        .padding(.horizontal, 10)
        .frame(width: Self.width, height: 156)
        .background(shape.fill(highlighted ? Theme.hover : Theme.surface))
        .overlay(shape.strokeBorder(highlighted ? Theme.accent : Theme.divider, lineWidth: highlighted ? 2 : 1))
        .contentShape(shape)
    }
}

/// Paste a connection string, or set the connection up by hand: for MongoDB a standard or SRV string, for PostgreSQL a
/// URI or key=value pairs, for Redis a redis:// or rediss:// URI, for SQL Server and Azure SQL Database `Server=…`
/// settings or a URL, for MySQL a mysql:// or jdbc:mysql:// link or `Server=…` settings, for Amazon Aurora MySQL the same or
/// an endpoint's host name, for MariaDB a mariadb:// or jdbc:mariadb:// link or MySQL's (`ConnectionManagerState.pasteForms(for:)`).
private struct PasteOrManualPage: View {
    @Bindable var state: ConnectionManagerState
    let kind: DatabaseKind
    @State private var window: NSWindow?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New \(kind.displayName) Connection").font(.db(17, .bold))
            Text(explanation)
                .font(.db(12.5))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Picker("New connection", selection: $state.usesPastedString) {
                Text("Paste a connection string:").tag(true)
                Text("Configure the connection by hand").tag(false)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            TextField(placeholder, text: $state.pastedString, axis: .vertical)
                .font(.code(12))
                .lineLimit(3...6)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Connection string")
                .disabled(!state.usesPastedString)
                .onChange(of: state.pastedString) { _, _ in state.pasteProblem = nil }
            if let problem = state.pasteProblem {
                Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger)
            }
            if kind == .redis {
                Button("Import Redis Connections from a File…") { state.importRedisConnections(over: window) }
                    .buttonStyle(.link)
                    .help("Import the connections PuggleDB, or other Redis apps, exported to a file")
            }
            HStack {
                Button("Back") { state.page = .chooseKind }
                Spacer()
                Button("Cancel") { state.page = .list }
                    .keyboardShortcut(.cancelAction)
                Button("Next") { state.continueFromPaste(kind) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(state.usesPastedString && state.pastedString.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 560)
        .background(WindowReader(window: $window))
        .onAppear {
            // A string the tile takes on the clipboard fills the field.
            if state.pastedString.isEmpty, let text = ConnectionManagerState.clipboardString(for: kind) {
                state.pastedString = text
            }
        }
    }

    private var explanation: String {
        "If you have a connection string (\(ConnectionManagerState.pasteForms(for: kind))), paste it here and PuggleDB fills in the connection’s settings for you."
    }

    private var placeholder: String {
        switch kind {
        case .postgreSQL: "postgresql://user@db.example.com:5432/postgres"
        case .redis: "rediss://user@cache.example.com:6379/0"
        case .sqlServer: "Server=db.example.com,1433;Database=shop;User Id=user;Encrypt=True"
        case .azureSQL: "Server=tcp:shop.database.windows.net,1433;Database=shop;Encrypt=True"
        case .mySQL: "mysql://root@db.example.com:3306/shop"
        case .auroraMySQL: "puggledb.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com"
        case .mariaDB: "mariadb://root@db.example.com:3306/shop"
        case .sqlite: "~/Data/shop.sqlite"
        case .snowflake: "snowflake://jane@myorg-myaccount/SALES/PUBLIC?warehouse=COMPUTE_WH"
        case .redshift: "jdbc:redshift://examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com:5439/dev"
        case .dynamoDB: "dynamodb://us-east-1?profile=default"
        default: "mongodb+srv://user@cluster0.example.net/"
        }
    }
}

/// Finds the window a SwiftUI view is in, for sheets and alerts.
struct WindowReader: NSViewRepresentable {
    @Binding var window: NSWindow?

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { window = view.window }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        if window !== view.window { DispatchQueue.main.async { window = view.window } }
    }
}
