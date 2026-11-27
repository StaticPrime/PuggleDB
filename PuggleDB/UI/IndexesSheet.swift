import AppKit
import PuggleDBKit
import SwiftUI

/// A collection's indexes: each with its keys and options, a way to add one (its keys, and Unique, Sparse, Hidden or an
/// expiry time) and to drop one.
@MainActor
enum IndexesSheet {
    static func show(namespace: CollectionNamespace, session: any MongoSession, isReadOnly: Bool, over window: NSWindow?) {
        let state = IndexesState(namespace: namespace, session: session, isReadOnly: isReadOnly)
        let host = NSHostingController(rootView: IndexesView(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Indexes of \(namespace.collection)"
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(NSSize(width: 680, height: 480))
        state.close = { [weak sheet] in
            guard let sheet else { return }
            if let parent = sheet.sheetParent { parent.endSheet(sheet) } else { sheet.close() }
        }
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
        state.load()
    }
}

@MainActor
@Observable
final class IndexesState {
    let namespace: CollectionNamespace
    let session: any MongoSession
    let isReadOnly: Bool
    var indexes: [IndexInfo] = []
    var isLoading = false
    var problem: String?
    var showsAdd = false
    var newKeys = "{ field: 1 }"
    var newName = ""
    var unique = false
    var sparse = false
    var hidden = false
    var expireAfterSeconds = ""
    var close: () -> Void = {}

    init(namespace: CollectionNamespace, session: any MongoSession, isReadOnly: Bool) {
        self.namespace = namespace
        self.session = session
        self.isReadOnly = isReadOnly
    }

    func load() {
        isLoading = true
        Task {
            do {
                indexes = try await session.indexes(of: namespace)
                problem = nil
            } catch {
                problem = OpenConnection.message(error)
            }
            isLoading = false
        }
    }

    func add() {
        guard let keys = try? ShellSyntax.parseDocument(newKeys), !keys.isEmpty else {
            problem = "Write the keys as a document, such as { lastName: 1, firstName: 1 } or { location: \"2dsphere\" }."
            return
        }
        var index: BSONDocument = ["key": .document(keys)]
        let name = newName.trimmingCharacters(in: .whitespaces)
        index["name"] = .string(name.isEmpty ? keys.map { "\($0.key)_\(ShellSyntax.format($0.value).replacingOccurrences(of: "\"", with: ""))" }.joined(separator: "_") : name)
        if unique { index["unique"] = .bool(true) }
        if sparse { index["sparse"] = .bool(true) }
        if hidden { index["hidden"] = .bool(true) }
        if let seconds = Int(expireAfterSeconds.trimmingCharacters(in: .whitespaces)) { index["expireAfterSeconds"] = .integer(seconds) }
        Task {
            do {
                try await session.createIndexes([index], on: namespace)
                showsAdd = false
                newKeys = "{ field: 1 }"
                newName = ""
                load()
            } catch {
                problem = OpenConnection.message(error)
            }
        }
    }

    func drop(_ index: IndexInfo) {
        let alert = NSAlert()
        alert.messageText = "Drop the index “\(index.name)”?"
        alert.informativeText = "Queries that use it will scan the collection instead. You can make it again later."
        alert.addButton(withTitle: "Drop Index").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            do {
                try await session.dropIndexes([index.name], on: namespace)
                load()
            } catch {
                problem = OpenConnection.message(error)
            }
        }
    }

    /// "unique · sparse · TTL 3600 s · hidden".
    static func options(_ index: IndexInfo) -> String {
        var parts: [String] = []
        if index.document["unique"] == .bool(true) { parts.append("unique") }
        if index.document["sparse"] == .bool(true) { parts.append("sparse") }
        if let seconds = index.document["expireAfterSeconds"]?.exactInteger { parts.append("TTL \(seconds) s") }
        if index.document["partialFilterExpression"] != nil { parts.append("partial") }
        if index.document["hidden"] == .bool(true) { parts.append("hidden") }
        if index.document["collation"] != nil { parts.append("collation") }
        return parts.joined(separator: " · ")
    }
}

private struct IndexesView: View {
    @Bindable var state: IndexesState

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Indexes of \(state.namespace.description)").font(.db(14, .semibold))
                if state.isLoading { ProgressView().controlSize(.small) }
                Spacer()
                Button {
                    state.showsAdd.toggle()
                } label: {
                    Label("Add Index", systemImage: "plus")
                }
                .disabled(state.isReadOnly)
            }
            .padding(12)
            Divider()
            if state.showsAdd {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Keys (1 ascending, -1 descending, or \"text\", \"2dsphere\", \"hashed\"):").font(.db(12))
                    TextField("{ field: 1 }", text: $state.newKeys).textFieldStyle(.roundedBorder).font(.code(12))
                    HStack {
                        TextField("Name (optional)", text: $state.newName).textFieldStyle(.roundedBorder).frame(width: 220)
                        TextField("Expire after seconds (TTL)", text: $state.expireAfterSeconds).textFieldStyle(.roundedBorder).frame(width: 200)
                    }
                    HStack(spacing: 16) {
                        Toggle("Unique", isOn: $state.unique)
                        Toggle("Sparse", isOn: $state.sparse)
                        Toggle("Hidden", isOn: $state.hidden)
                        Spacer()
                        Button("Cancel") { state.showsAdd = false }
                        Button("Create Index") { state.add() }.keyboardShortcut(.defaultAction)
                    }
                    .toggleStyle(.checkbox)
                }
                .padding(12)
                .background(Theme.bar)
                Divider()
            }
            List(state.indexes) { index in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(index.name).font(.code(12.5, .semibold))
                        Text(ShellSyntax.format(.document(index.keys))).font(.code(11.5)).foregroundStyle(Theme.textSecondary)
                        let options = IndexesState.options(index)
                        if !options.isEmpty { Text(options).font(.db(11)).foregroundStyle(Theme.accent) }
                    }
                    Spacer()
                    if index.name != "_id_" && !state.isReadOnly {
                        Button(role: .destructive) {
                            state.drop(index)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("Drop this index")
                    }
                }
                .padding(.vertical, 3)
            }
            if let problem = state.problem {
                Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger).padding(8)
            }
            Divider()
            HStack {
                Spacer()
                Button("Close") { state.close() }.keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(minWidth: 560, minHeight: 360)
    }
}

/// Help ▸ Keyboard Shortcuts: every shortcut, by where it works.
@MainActor
enum KeyboardShortcutsSheet {
    static let groups: [(String, [(String, String)])] = [
        ("Connections", [
            ("Connection Manager", "⌘N"), ("New Connection", "⇧⌘N"), ("Disconnect", "⌃⌥D"), ("Open the selected collection", "Return or ⌘T"),
            ("Open the aggregation editor", "⇧⌘A"), ("Open a shell", "⌘L"),
        ]),
        ("Saved queries", [
            ("Save the tab’s query, aggregation or script", "⌘S"), ("Saved Queries", "⌘O"), ("Query History", "⌘Y"),
        ]),
        ("Shell and aggregation editor", [
            ("Run the statement at the cursor, or the selection / Run the pipeline", "⌘↩"), ("Run the whole script", "⇧⌘↩"),
            ("Completions in the shell", "⌃Space or Esc"), ("Stop", "⌘."),
        ]),
        ("Queries", [
            ("Run Query", "⌘↩, or Return in the query bar"), ("Refresh", "⌘R"), ("Stop", "⌘."), ("Explain", "⇧⌘E"),
            ("Show or hide the Visual Query Builder", "⌘B"), ("Next page / previous page", "⌘] / ⌘["),
            ("First page / last page", "⌥⌘[ / ⌥⌘]"), ("New line in a query field", "⇧↩"),
        ]),
        ("Results", [
            ("Tree View, Table View, JSON View", "⌥⌘1, ⌥⌘2, ⌥⌘3"), ("Copy (value as text)", "⌘C"), ("Copy Value", "⌥⌘C"),
            ("Copy Field Path", "⌥⇧⌘C"), ("Copy Document", "⇧⌘C"), ("Edit a value", "Double-click, or Return in the tree"),
            ("Step into a field (Table View)", "Return or double-click"), ("Step into one document's field", "⇧Return"),
            ("Step out (Table View)", "Delete"), ("Remove a field", "⌦, or Delete in the Tree View"), ("Find (JSON View)", "⌘F, ⌘G, ⇧⌘G"),
            ("Paste documents", "⌘V"),
        ]),
        ("Documents", [
            ("Insert Document", "⌘D"), ("Edit Document (JSON)", "⌘J"), ("Edit Value / Type", "⌘E"), ("Add Field / Value", "⌘K"),
            ("Update Documents", "⌘U"), ("Add, Update, Run or Delete in a document editor or dialog", "⌘↩"),
        ]),
        ("Tabs and windows", [
            ("Close Tab", "⌘W"), ("Close Window", "⇧⌘W"), ("Next tab / previous tab", "⇧⌘] / ⇧⌘["), ("Show or hide the sidebar", "⌃⌘S"),
            ("The main window", "⌘0"), ("Full screen", "⌃⌘F"), ("Settings", "⌘,"), ("Keyboard Shortcuts", "⌘/"),
        ]),
    ]

    static func show(over window: NSWindow?) {
        let closer = SheetCloser()
        let host = NSHostingController(rootView: ShortcutsView(closer: closer))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Keyboard Shortcuts"
        sheet.styleMask = [.titled, .closable]
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }
}

private struct ShortcutsView: View {
    let closer: SheetCloser

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Keyboard Shortcuts").font(.db(16, .bold)).padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(KeyboardShortcutsSheet.groups, id: \.0) { group in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(group.0).font(.db(12, .semibold)).foregroundStyle(Theme.textSecondary)
                            ForEach(group.1, id: \.0) { item in
                                HStack {
                                    Text(item.0).font(.db(12.5))
                                    Spacer()
                                    Text(item.1).font(.db(12.5, .medium)).foregroundStyle(Theme.textSecondary)
                                }
                            }
                        }
                    }
                }
                .padding(16)
            }
            Divider()
            HStack {
                Spacer()
                Button("Done") { closer.close() }
                .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 520, height: 560)
    }
}
