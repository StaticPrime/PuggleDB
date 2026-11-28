import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// The Connection Manager: every saved connection, in folders, as a sheet on the main window. Connect, make, edit,
/// duplicate and delete connections, arrange them in folders (drag a connection onto a folder), and bring one in from
/// a connection string.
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
            if let parent = panel.sheetParent { parent.endSheet(panel) } else { panel.close() }
            sheet = nil
        }
        if let window {
            window.beginSheet(panel)
        } else {
            panel.center()
            panel.makeKeyAndOrderFront(nil)
        }
    }

    static func closeIfOpen() {
        guard let sheet else { return }
        if let parent = sheet.sheetParent { parent.endSheet(sheet) } else { sheet.close() }
        self.sheet = nil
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
    }

    let app: AppModel
    var page: Page = .list
    var selection: Set<ConnectionProfile.ID> = []
    var filter = ""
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
        }
    }

    /// A new connection's editor, filled in from a connection string: PostgreSQL's for a PostgreSQL string, MongoDB's
    /// otherwise. A string that can't be read leaves the editor blank.
    private func editorPage(forConnectionString text: String) -> Page {
        if Self.kind(ofConnectionString: text) == .postgreSQL {
            let draft = (try? PostgresConnectionDraft(parsing: text, library: library)) ?? PostgresConnectionDraft()
            return .postgresEditor(PostgresConnectionEditorState(app: app, draft: draft, isNew: true))
        }
        let draft = ConnectionDraft(connectionString: text, library: library) ?? ConnectionDraft(library: library)
        return .editor(ConnectionEditorState(app: app, draft: draft, isNew: true))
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

    /// Connections whose name or server has the filter text.
    func matches(_ connection: SavedConnection) -> Bool {
        let text = filter.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return true }
        return connection.name.localizedCaseInsensitiveContains(text)
            || connection.serverDescription.localizedCaseInsensitiveContains(text)
    }

    var matchCount: Int { library.connections.filter(matches).count }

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
            for connection in doomed { app.disconnect(connection.id) }
            await library.delete(doomed.map(\.id))
            selection = []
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

    /// Copies the selected connections' strings (without passwords) to the clipboard.
    func copyConnectionStrings() {
        let strings = library.connections.filter { selection.contains($0.id) }.map { connection in
            switch connection.settings {
            case .mongoDB(let profile): ConnectionString.format(profile)
            case .postgreSQL(let profile): PostgresConnectionString.format(profile)
            }
        }
        guard !strings.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(strings.joined(separator: "\n"), forType: .string)
    }

    /// The kind of database a connection string is for, or nil when it isn't one: MongoDB's (`mongodb://`,
    /// `mongodb+srv://`) or PostgreSQL's (a URI or key=value pairs).
    static func kind(ofConnectionString text: String) -> DatabaseKind? {
        if text.hasPrefix("mongodb://") || text.hasPrefix("mongodb+srv://") { return .mongoDB }
        if !text.isEmpty, PostgresConnectionString.looksLikeConnectionString(text) { return .postgreSQL }
        return nil
    }

    /// A connection string from the clipboard, of either kind, when there's one.
    static var clipboardConnectionString: String? { clipboardConnection?.text }

    /// The clipboard's connection string and the kind of database it's for, when it holds one.
    static var clipboardConnection: (text: String, kind: DatabaseKind)? {
        let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return kind(ofConnectionString: text).map { (text, $0) }
    }

    func importFromClipboard() {
        guard let text = Self.clipboardConnectionString else { return }
        page = editorPage(forConnectionString: text)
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

    /// The pasted string (or a blank connection) in the editor for its kind of database.
    func continueFromPaste(_ kind: DatabaseKind) {
        let text = pastedString.trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case .postgreSQL:
            guard usesPastedString else {
                page = .postgresEditor(PostgresConnectionEditorState(app: app, draft: PostgresConnectionDraft(), isNew: true))
                return
            }
            do {
                let draft = try PostgresConnectionDraft(parsing: text, library: library)
                page = .postgresEditor(PostgresConnectionEditorState(app: app, draft: draft, isNew: true))
            } catch {
                pasteProblem = Self.kind(ofConnectionString: text) == .mongoDB
                    ? "That’s a MongoDB connection string. To use it, go Back and choose MongoDB."
                    : (error as? LocalizedError)?.errorDescription ?? "That isn’t a connection string PuggleDB can read."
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
                pasteProblem = Self.kind(ofConnectionString: text) == .postgreSQL
                    ? "That’s a PostgreSQL connection string. To use it, go Back and choose PostgreSQL."
                    : (error as? LocalizedError)?.errorDescription ?? "That isn’t a connection string PuggleDB can read."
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
            }
        }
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
                problemBar(problem) { state.library.loadProblem = nil }
            }
            if let problem = state.library.saveProblem {
                problemBar(problem) { state.library.saveProblem = nil }
            }
            if state.library.connections.isEmpty && state.library.folders.isEmpty {
                EmptyStateView(symbol: "powerplug", title: "No Connections Yet",
                               message: "Make a connection to a MongoDB or PostgreSQL server: paste its connection string, or fill in its settings.",
                               buttonTitle: "New Connection…") { state.page = .chooseKind }
            } else {
                ConnectionTable(state: state)
            }
            Divider()
            footer
        }
        .frame(minWidth: 780, idealWidth: 860, minHeight: 420, idealHeight: 500)
        .background(WindowReader(window: $window))
    }

    private var toolbar: some View {
        HStack(spacing: 6) {
            Group {
                Button {
                    state.page = .chooseKind
                } label: {
                    Label("New Connection", systemImage: "plus")
                }
                Button {
                    state.newFolder(over: window)
                } label: {
                    Label("New Folder", systemImage: "folder.badge.plus")
                }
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
            }
            .fixedSize()
            Spacer(minLength: 8)
            TextField("Filter connections", text: $state.filter)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 120, maxWidth: 200)
            if !state.filter.isEmpty {
                Text("\(state.matchCount) \(state.matchCount == 1 ? "match" : "matches")")
                    .font(.db(11)).foregroundStyle(Theme.textSecondary)
                    .fixedSize()
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .frame(height: 42)
    }

    private func problemBar(_ text: String, dismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
            Text(text).font(.db(12)).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("OK", action: dismiss).controlSize(.small)
        }
        .padding(10)
        .background(Theme.warning.opacity(0.1))
    }

    private var footer: some View {
        HStack {
            Toggle("Show on Launch", isOn: Binding(get: { state.app.settings.showsConnectionManagerAtLaunch },
                                                   set: { state.app.settings.showsConnectionManagerAtLaunch = $0 }))
                .toggleStyle(.checkbox)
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

/// The folders and connections, with Name, Server, Security and Last Connected columns.
private struct ConnectionTable: View {
    @Bindable var state: ConnectionManagerState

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
        ForEach(contents.folders) { folder in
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
                if connection.isReadOnly {
                    Image(systemName: "lock.fill").font(.system(size: 9)).foregroundStyle(Theme.textTertiary)
                        .accessibilityLabel("read-only")
                }
                if state.app.isConnected(connection.id) {
                    Text("Connected").font(.db(10, .medium)).foregroundStyle(Theme.success)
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

    /// The servers, short: "cluster0.example.net", "db.example.com:5432".
    static func hosts(_ connection: SavedConnection) -> String {
        switch connection.settings {
        case .mongoDB(let profile): profile.endpoint.hostsDescription
        case .postgreSQL(let profile): profile.serverDescription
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
        }
        return parts.joined(separator: " ")
    }

    static func relative(_ date: Date) -> String {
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
                    KindTile(kind: kind, isDefault: kind == DatabaseKind.offered.first) { choose(kind) }
                }
            }
            HStack {
                Button("Cancel") { state.page = .list }
                    .keyboardShortcut(.cancelAction)
                Spacer()
            }
        }
        .padding(24)
        .frame(width: 4 * KindTile.width + 3 * 12 + 48)
    }

    private func choose(_ kind: DatabaseKind) {
        guard kind.isSupported else { return }
        switch kind {
        case .mongoDB, .postgreSQL: state.choosePasteOrManual(kind)
        case .mySQL, .sqlite, .sqlServer, .azureSQL, .auroraMySQL, .redis: break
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
/// URI or key=value pairs.
private struct PasteOrManualPage: View {
    @Bindable var state: ConnectionManagerState
    let kind: DatabaseKind

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New \(kind.displayName) Connection").font(.db(17, .bold))
            Text(explanation)
                .font(.db(12.5))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Picker("", selection: $state.usesPastedString) {
                Text("Paste a connection string:").tag(true)
                Text("Configure the connection by hand").tag(false)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            TextField(placeholder, text: $state.pastedString, axis: .vertical)
                .font(.code(12))
                .lineLimit(3...6)
                .textFieldStyle(.roundedBorder)
                .disabled(!state.usesPastedString)
                .onChange(of: state.pastedString) { _, _ in state.pasteProblem = nil }
            if let problem = state.pasteProblem {
                Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger)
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
        .onAppear {
            // A string of this kind on the clipboard fills the field.
            if state.pastedString.isEmpty, let clipboard = ConnectionManagerState.clipboardConnection, clipboard.kind == kind {
                state.pastedString = clipboard.text
            }
        }
    }

    private var explanation: String {
        let forms = kind == .postgreSQL ? "a postgresql:// URI or key=value pairs" : "standard or SRV"
        return "If you have a connection string (\(forms)), paste it here and PuggleDB fills in the connection’s settings for you."
    }

    private var placeholder: String {
        kind == .postgreSQL ? "postgresql://user@db.example.com:5432/postgres" : "mongodb+srv://user@cluster0.example.net/"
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
