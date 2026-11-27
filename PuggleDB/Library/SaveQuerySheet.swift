import AppKit
import PuggleDBKit
import SwiftUI

/// Save Query: a name, a folder (or a new one), and whether to keep where the query runs. A query saved before is
/// saved over unless Save as New is chosen.
@MainActor
enum SaveQuerySheet {
    static func show(body: QueryBody, target: QueryTarget, existing: UUID?, suggestedName: String, queries: QueryLibraryModel,
                     over window: NSWindow?, saved: @escaping (UUID) -> Void) {
        let state = SaveQueryState(body: body, target: target, existing: existing.flatMap { queries.library[$0] }, suggestedName: suggestedName, queries: queries)
        let closer = SheetCloser()
        state.close = { closer.close() }
        state.saved = saved
        let host = NSHostingController(rootView: SaveQueryView(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Save Query"
        sheet.styleMask = [.titled, .closable]
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }
}

@MainActor
@Observable
final class SaveQueryState {
    let body: QueryBody
    let target: QueryTarget
    let existing: SavedQuery?
    let queries: QueryLibraryModel
    var name: String
    var folderID: UUID?
    var keepsTarget = true
    var newFolderName = ""
    var close: () -> Void = {}
    var saved: (UUID) -> Void = { _ in }

    init(body: QueryBody, target: QueryTarget, existing: SavedQuery?, suggestedName: String, queries: QueryLibraryModel) {
        self.body = body
        self.target = target
        self.existing = existing
        self.queries = queries
        name = existing?.name ?? queries.library.unusedName(suggestedName, in: nil)
        folderID = existing?.folderID
        keepsTarget = existing.map { $0.target != nil } ?? true
    }

    /// Every folder, indented by depth, for the folder menu.
    var folderChoices: [(QueryFolder, Int)] {
        var result: [(QueryFolder, Int)] = []
        func add(_ parent: UUID?, depth: Int) {
            for folder in queries.library.contents(of: parent).folders {
                result.append((folder, depth))
                add(folder.id, depth: depth + 1)
            }
        }
        add(nil, depth: 0)
        return result
    }

    func addFolder() {
        let name = newFolderName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        var created: QueryFolder?
        queries.edit { created = $0.addFolder(named: name, in: nil) }
        folderID = created?.id
        newFolderName = ""
    }

    func save(asNew: Bool) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        var query = (asNew ? nil : existing) ?? SavedQuery(name: trimmed, body: body)
        query.name = trimmed
        query.folderID = folderID
        query.body = body
        query.target = keepsTarget ? target : nil
        queries.save(query)
        saved(query.id)
        close()
    }
}

private struct SaveQueryView: View {
    @Bindable var state: SaveQueryState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(state.existing == nil ? "Save \(state.body.kind.displayName)" : "Save “\(state.existing?.name ?? "")”")
                .font(.db(15, .bold))
            Form {
                TextField("Name:", text: $state.name)
                Picker("Folder:", selection: $state.folderID) {
                    Text("Saved Queries").tag(UUID?.none)
                    ForEach(state.folderChoices, id: \.0.id) { folder, depth in
                        Text(String(repeating: "    ", count: depth) + folder.name).tag(Optional(folder.id))
                    }
                }
                LabeledContent("New folder:") {
                    HStack {
                        TextField("Folder name", text: $state.newFolderName).labelsHidden().frame(width: 180)
                        Button("Add") { state.addFolder() }.disabled(state.newFolderName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                Toggle("Keep where it runs: \(state.target.description)", isOn: $state.keepsTarget)
                    .toggleStyle(.checkbox)
            }
            .formStyle(.columns)
            Text(state.body.text)
                .font(.code(11))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.hover))
            HStack {
                Spacer()
                Button("Cancel") { state.close() }.keyboardShortcut(.cancelAction)
                if state.existing != nil {
                    Button("Save as New") { state.save(asNew: true) }
                }
                Button("Save") { state.save(asNew: false) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(state.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}

/// A searchable list of the queries that ran here, newest first: click one to load it.
struct QueryHistoryList: View {
    let queries: QueryLibraryModel
    let kind: QueryBody.Kind
    var database: String?
    var collection: String?
    /// The window the Save Query sheet opens over.
    var hostWindow: NSWindow?
    let load: (QueryHistory.Entry) -> Void
    @State private var search = ""
    @State private var everywhere = false

    private var entries: [QueryHistory.Entry] {
        queries.history.entries(matching: search, kind: kind, database: everywhere ? nil : database, collection: everywhere ? nil : collection)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("\(kind.displayName) History").font(.db(13, .bold))
                Spacer()
                if database != nil {
                    Toggle("Everywhere", isOn: $everywhere).toggleStyle(.checkbox).font(.db(11.5))
                        .help("Show what ran on every database and collection, not only this one")
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            TextField("Search", text: $search)
                .textFieldStyle(.roundedBorder)
                .padding(10)
            Divider()
            if entries.isEmpty {
                Text(search.isEmpty ? "Nothing has run here yet." : "No match.")
                    .font(.db(12))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                List(entries) { entry in
                    Button { load(entry) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.body.text.replacingOccurrences(of: "\n", with: "  "))
                                .font(.code(11.5))
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(2)
                            Text("\(entry.ranAt.formatted(date: .abbreviated, time: .shortened)) · \(entry.target.description)")
                                .font(.db(10.5))
                                .foregroundStyle(Theme.textTertiary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Load") { load(entry) }
                        Button("Save as Query…") {
                            SaveQuerySheet.show(body: entry.body, target: entry.target, existing: nil, suggestedName: entry.target.collection ?? entry.target.database,
                                                queries: queries, over: hostWindow) { _ in }
                        }
                        Divider()
                        Button("Remove from History") { queries.editHistory { $0.remove([entry.id]) } }
                    }
                }
                .listStyle(.plain)
            }
            Divider()
            HStack {
                Spacer()
                Button("Clear History") {
                    let alert = NSAlert()
                    alert.messageText = "Clear the query history?"
                    alert.informativeText = "Every query, aggregation and script PuggleDB remembers running is forgotten. Saved queries stay."
                    alert.addButton(withTitle: "Clear History").hasDestructiveAction = true
                    alert.addButton(withTitle: "Cancel")
                    if alert.runModal() == .alertFirstButtonReturn { queries.editHistory { $0.clear() } }
                }
                .disabled(queries.history.entries.isEmpty)
            }
            .padding(8)
        }
        .frame(width: 460, height: 420)
    }
}
