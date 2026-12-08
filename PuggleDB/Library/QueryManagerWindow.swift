import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// The Query Manager (File ▸ Saved Queries…, ⌘O): every saved query in its folders, with search and a preview.
/// Load opens a query where it runs: a find in a collection tab, an aggregation in the aggregation editor, a script
/// in a shell. Drag queries onto folders to move them.
@MainActor
final class QueryManagerWindowController: NSWindowController {
    private static var shared: QueryManagerWindowController?

    static func show(_ app: AppModel) {
        if shared == nil {
            let state = QueryManagerState(app: app)
            let host = NSHostingController(rootView: QueryManagerView(state: state))
            let window = NSWindow(contentViewController: host)
            window.title = "Saved Queries"
            window.identifier = NSUserInterfaceItemIdentifier("PuggleDBSavedQueries")
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            window.setContentSize(NSSize(width: 900, height: 560))
            window.setFrameAutosaveName("PuggleDBSavedQueries")
            let controller = QueryManagerWindowController(window: window)
            state.window = window
            shared = controller
            window.center()
        }
        shared?.showWindow(nil)
        shared?.window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
@Observable
final class QueryManagerState {
    let app: AppModel
    /// The folder shown (nil: every query).
    var folderID: UUID?
    var selection: Set<UUID> = []
    var search = ""
    var kind: QueryBody.Kind?
    var renaming: UUID?
    var renameText = ""
    @ObservationIgnored weak var window: NSWindow?

    init(app: AppModel) {
        self.app = app
    }

    var library: QueryLibrary { app.queries.library }

    var shown: [SavedQuery] {
        library.search(search, within: folderID, kind: kind)
    }

    var selected: SavedQuery? {
        selection.count == 1 ? selection.first.flatMap { library[$0] } : nil
    }

    func load(_ query: SavedQuery) {
        if let problem = app.load(query) {
            let alert = NSAlert()
            alert.messageText = "“\(query.name)” couldn’t be opened."
            alert.informativeText = problem
            if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
        }
    }

    func newFolder() {
        var folder: QueryFolder?
        app.queries.edit { folder = $0.addFolder(named: "New Folder", in: folderID) }
        if let folder {
            folderID = folder.id
            renaming = folder.id
            renameText = folder.name
        }
    }

    func duplicate() {
        var copies: [UUID] = []
        app.queries.edit { library in
            for id in selection { if let copy = library.duplicate(id) { copies.append(copy.id) } }
        }
        selection = Set(copies)
    }

    func delete() {
        guard !selection.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = selection.count == 1 ? "Delete “\(selected?.name ?? "")”?" : "Delete \(selection.count) saved queries?"
        alert.informativeText = "This can’t be undone."
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        let ids = selection
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.app.queries.edit { $0.remove(ids) }
            self?.selection = []
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
    }

    func deleteFolder(_ id: UUID) {
        app.queries.edit { $0.removeFolder(id) }
        if folderID == id { folderID = nil }
    }

    func commitRename() {
        guard let id = renaming else { return }
        let name = renameText.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty {
            if library.folders.contains(where: { $0.id == id }) {
                app.queries.edit { $0.renameFolder(id, to: name) }
            } else if var query = library[id] {
                query.name = name
                app.queries.save(query)
            }
        }
        renaming = nil
    }

    func move(_ ids: [UUID], to folderID: UUID?) {
        app.queries.edit { $0.move(Set(ids), to: folderID) }
    }
}

private struct QueryManagerView: View {
    @Bindable var state: QueryManagerState

    var body: some View {
        HSplitView {
            FolderList(state: state)
                .frame(minWidth: 180, idealWidth: 210, maxWidth: 300)
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    TextField("Search", text: $state.search)
                        .help("Searches names, the queries themselves, and where they run")
                        .textFieldStyle(.roundedBorder)
                    Picker("Kind", selection: $state.kind) {
                        Text("All Kinds").tag(QueryBody.Kind?.none)
                        ForEach(QueryBody.Kind.allCases, id: \.self) { kind in Text(kind.displayName).tag(Optional(kind)) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                .padding(10)
                Divider()
                QueryList(state: state)
                Divider()
                HStack(spacing: 8) {
                    Button("New Folder") { state.newFolder() }
                    Spacer()
                    Button("Duplicate") { state.duplicate() }.disabled(state.selection.isEmpty)
                    Button("Delete") { state.delete() }.disabled(state.selection.isEmpty)
                    Button("Load") { if let query = state.selected { state.load(query) } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(state.selected == nil)
                }
                .padding(10)
            }
            .frame(minWidth: 380)
            QueryPreview(query: state.selected)
                .frame(minWidth: 240, idealWidth: 300)
        }
        .frame(minWidth: 820, minHeight: 420)
    }
}

/// "All Queries" and the folders (folders in folders indented). Queries dragged onto a folder move into it.
private struct FolderList: View {
    @Bindable var state: QueryManagerState

    private var rows: [(QueryFolder, Int)] {
        var result: [(QueryFolder, Int)] = []
        func add(_ parent: UUID?, depth: Int) {
            for folder in state.library.contents(of: parent).folders {
                result.append((folder, depth))
                add(folder.id, depth: depth + 1)
            }
        }
        add(nil, depth: 0)
        return result
    }

    var body: some View {
        List(selection: $state.folderID) {
            Label("All Queries", systemImage: "tray.full")
                .tag(UUID?.none)
                .dropDestination(for: String.self) { items, _ in
                    state.move(items.compactMap(UUID.init(uuidString:)), to: nil)
                    return true
                }
            ForEach(rows, id: \.0.id) { folder, depth in
                Group {
                    if state.renaming == folder.id {
                        TextField("Folder", text: $state.renameText).onSubmit { state.commitRename() }
                    } else {
                        Label(folder.name, systemImage: "folder")
                    }
                }
                .padding(.leading, CGFloat(depth) * 14)
                .tag(Optional(folder.id))
                .dropDestination(for: String.self) { items, _ in
                    state.move(items.compactMap(UUID.init(uuidString:)), to: folder.id)
                    return true
                }
                .contextMenu {
                    Button("Rename") { state.renaming = folder.id; state.renameText = folder.name }
                    Button("Delete Folder") { state.deleteFolder(folder.id) }
                }
            }
        }
        .listStyle(.sidebar)
    }
}

private struct QueryList: View {
    @Bindable var state: QueryManagerState

    var body: some View {
        let shown = state.shown
        if shown.isEmpty {
            EmptyStateView(symbol: "bookmark", title: state.search.isEmpty ? "No Saved Queries" : "No Match",
                           message: state.search.isEmpty ? "Save a query, an aggregation or a shell script with File ▸ Save Query (⌘S)." : nil)
        } else {
            List(selection: $state.selection) {
                ForEach(shown) { query in
                    HStack(spacing: 8) {
                        Image(systemName: Self.symbol(query.body.kind)).foregroundStyle(Theme.accent).frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            if state.renaming == query.id {
                                TextField("Name", text: $state.renameText).onSubmit { state.commitRename() }
                            } else {
                                Text(query.name).font(.db(12.5, .medium))
                            }
                            Text(query.target?.description ?? "Runs where it’s opened")
                                .font(.db(10.5)).foregroundStyle(Theme.textTertiary)
                        }
                        Spacer()
                        Text(query.modified.formatted(date: .abbreviated, time: .omitted)).font(.db(10.5)).foregroundStyle(Theme.textTertiary)
                    }
                    .tag(query.id)
                    .draggable(query.id.uuidString)
                    .contextMenu {
                        Button("Load") { state.load(query) }
                        Button("Rename") { state.renaming = query.id; state.renameText = query.name }
                        Button("Duplicate") { state.selection = [query.id]; state.duplicate() }
                        Divider()
                        Button("Delete") { state.selection = [query.id]; state.delete() }
                    }
                    .onTapGesture(count: 2) { state.load(query) }
                }
            }
            .listStyle(.inset)
        }
    }

    static func symbol(_ kind: QueryBody.Kind) -> String {
        switch kind {
        case .find: "line.3.horizontal.decrease.circle"
        case .aggregation: "square.stack.3d.up"
        case .script: "terminal"
        case .sql: "text.word.spacing"
        case .postgreSQL: "tablecells"
        case .redis: "chevron.left.forwardslash.chevron.right"
        case .redisSearch: "text.magnifyingglass"
        case .sqlServer: "cylinder"
        case .mySQL: "cylinder.split.1x2"
        case .sqlite: "internaldrive"
        case .snowflake: "snowflake"
        case .redshift: "chart.bar.xaxis"
        case .dynamoDBPartiQL: "text.word.spacing"
        case .dynamoDBRequest: "magnifyingglass"
        }
    }
}

private struct QueryPreview: View {
    let query: SavedQuery?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Preview").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary).padding(10)
            Divider()
            if let query {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(query.name).font(.db(14, .bold))
                        Text(query.body.kind.displayName).font(.db(11)).foregroundStyle(Theme.textTertiary)
                        Text(query.body.text).font(.code(11.5)).textSelection(.enabled)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Spacer()
                Text("Select a query to see it.").font(.db(12)).foregroundStyle(Theme.textTertiary).frame(maxWidth: .infinity)
                Spacer()
            }
        }
        .background(Theme.surface)
    }
}
