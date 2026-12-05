import AppKit
import PuggleDBKit
import SwiftUI

/// Collections copied in the connection tree (Copy Collection, Copy Database, or dragged), as the pasteboard holds
/// them: which connection they're on and their names. Pasting copies their documents, and if asked their indexes and
/// options, into a database of any connection.
nonisolated struct CollectionClipboard: Codable, Equatable {
    static let type = NSPasteboard.PasteboardType("com.pugglesoft.puggledb.collections")

    struct Item: Codable, Equatable {
        var database: String
        var collection: String

        var namespace: CollectionNamespace { CollectionNamespace(database: database, collection: collection) }
    }

    var connectionID: ConnectionProfile.ID
    var connectionName: String
    /// The database copied whole (Copy Database), so pasting on a connection makes a database of that name.
    var database: String?
    var items: [Item]

    @MainActor
    init(connection: OpenConnection, namespaces: [CollectionNamespace], database: String? = nil) {
        connectionID = connection.id
        connectionName = connection.name
        self.database = database
        items = namespaces.map { Item(database: $0.database, collection: $0.collection) }
    }

    var namespaces: [CollectionNamespace] { items.map(\.namespace) }

    /// "orders", "3 collections".
    var summary: String {
        items.count == 1 ? "“\(items[0].collection)”" : "\(items.count) collections"
    }

    /// For the pasteboard: this, and the namespaces as text for other apps.
    @MainActor
    var pasteboardItem: NSPasteboardItem {
        let item = NSPasteboardItem()
        if let data = try? JSONEncoder().encode(self) { item.setData(data, forType: Self.type) }
        item.setString(items.map { $0.namespace.description }.joined(separator: "\n"), forType: .string)
        return item
    }

    @MainActor
    func write(to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.writeObjects([pasteboardItem])
    }

    /// What the pasteboard holds. Several rows dragged together are an item each: they're read as one, every collection
    /// of the first one's connection, each once.
    @MainActor
    static func read(from pasteboard: NSPasteboard = .general) -> CollectionClipboard? {
        let all = (pasteboard.pasteboardItems ?? []).compactMap { $0.data(forType: type) }
            .compactMap { try? JSONDecoder().decode(CollectionClipboard.self, from: $0) }
        guard var clipboard = all.first else { return nil }
        guard all.count > 1 else { return clipboard }
        clipboard.database = nil
        for other in all.dropFirst() where other.connectionID == clipboard.connectionID {
            for item in other.items where !clipboard.items.contains(item) { clipboard.items.append(item) }
        }
        return clipboard
    }
}

/// Paste Collections: where each copied collection goes, what happens when one is already there, and whether its
/// indexes and options come too. The copy runs in the background, in Operations.
@MainActor
enum PasteCollectionsSheet {
    /// Asks how to paste `clipboard` into `database` of `target` (or, without a database, into a database named on the
    /// sheet). Says why not, when the source isn't connected.
    static func show(_ clipboard: CollectionClipboard, into target: OpenConnection, database: String?, app: AppModel, over window: NSWindow?) {
        guard let source = app.openConnection(clipboard.connectionID), let sourceSession = source.session else {
            let alert = NSAlert()
            alert.messageText = "“\(clipboard.connectionName)” isn’t connected."
            alert.informativeText = "The collections are copied from it: connect to it, then paste again."
            if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
            return
        }
        guard let targetSession = target.session else { return }
        let closer = SheetCloser()
        let state = PasteCollectionsState(clipboard: clipboard, source: source, sourceSession: sourceSession, target: target,
                                          targetSession: targetSession, database: database, app: app, closer: closer)
        let host = NSHostingController(rootView: PasteCollectionsView(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Paste Collections"
        sheet.styleMask = [.titled, .closable, .resizable]
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
        state.loadTargetCollections()
    }

    /// Duplicate Collection: a copy of a collection beside it, under a new name.
    static func duplicate(_ namespace: CollectionNamespace, in connection: OpenConnection, app: AppModel, over window: NSWindow?) {
        guard let session = connection.session else { return }
        let existing = Set((connection.database(namespace.database)?.collections ?? []).map { ScalarName($0.name) })
        var name = namespace.collection + "_copy"
        var number = 2
        while existing.contains(ScalarName(name)) {
            name = "\(namespace.collection)_copy_\(number)"
            number += 1
        }
        let alert = NSAlert()
        alert.messageText = "Duplicate “\(namespace.collection)”"
        alert.informativeText = "A copy of its documents, indexes and options, in \(namespace.database)."
        let field = NSTextField(string: name)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Duplicate")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            let newName = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard response == .alertFirstButtonReturn, !newName.isEmpty, !ScalarName.same(newName, namespace.collection) else { return }
            let target = CollectionNamespace(database: namespace.database, collection: newName)
            let copy = CollectionCopy(source: .collection(namespace), target: target, existing: .append)
            app.operations.start("Duplicate \(namespace.collection)", detail: "as \(newName)", symbol: "plus.square.on.square",
                                 connections: [connection.id]) { stop, progress in
                try await copy.run(from: session, to: session, stop: stop, progress: progress)
            } finished: { _ in
                ImportSheetState.refresh(databases: [namespace.database], in: connection)
            }
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
    }
}

@MainActor
@Observable
final class PasteCollectionsState {
    struct Row: Identifiable {
        let source: CollectionNamespace
        var name: String
        var id: String { source.description }
    }

    let clipboard: CollectionClipboard
    let source: OpenConnection
    let sourceSession: any MongoSession
    let target: OpenConnection
    let targetSession: any MongoSession
    let app: AppModel
    let closer: SheetCloser
    /// The database pasted into. Editable when pasting onto a connection.
    var database: String
    let asksForDatabase: Bool
    var rows: [Row]
    var existing: ExistingCollectionPolicy = .append
    var copiesIndexes = true
    var copiesOptions = true
    /// The target database's collections, by their names' scalars.
    private(set) var targetCollections: Set<ScalarName> = []
    private(set) var problem: String?

    init(clipboard: CollectionClipboard, source: OpenConnection, sourceSession: any MongoSession, target: OpenConnection, targetSession: any MongoSession,
         database: String?, app: AppModel, closer: SheetCloser) {
        self.clipboard = clipboard
        self.source = source
        self.sourceSession = sourceSession
        self.target = target
        self.targetSession = targetSession
        self.app = app
        self.closer = closer
        asksForDatabase = database == nil
        let pastedDatabase = database ?? clipboard.database ?? clipboard.items.first?.database ?? "copy"
        self.database = pastedDatabase
        // Pasted beside itself, a collection is named as a copy.
        rows = clipboard.namespaces.map { namespace in
            let ontoItself = source.id == target.id && ScalarName.same(namespace.database, pastedDatabase)
            return Row(source: namespace, name: ontoItself ? namespace.collection + "_copy" : namespace.collection)
        }
    }

    func loadTargetCollections() {
        let database = database
        let session = targetSession
        Task {
            let names = (try? await session.collections(in: database))?.map(\.name) ?? []
            targetCollections = Set(names.map(ScalarName.init))
        }
    }

    /// A row pasting onto itself: same connection, same database, same name.
    func pastesOntoItself(_ row: Row) -> Bool {
        source.id == target.id && ScalarName.same(row.source.database, database) && ScalarName.same(row.name, row.source.collection)
    }

    /// A row pasted under the same name as another (collections of one name, copied from two databases).
    func sharesName(_ row: Row) -> Bool {
        let name = ScalarName(row.name.trimmingCharacters(in: .whitespaces))
        return rows.contains { $0.id != row.id && ScalarName($0.name.trimmingCharacters(in: .whitespaces)) == name }
    }

    /// Says so when two rows would be pasted under one name.
    private func checkNamesDiffer() -> Bool {
        guard let row = rows.first(where: sharesName) else { return true }
        problem = "Two collections would be pasted as “\(row.name.trimmingCharacters(in: .whitespaces))”. Give one of them another name."
        return false
    }

    var title: String {
        "Paste \(clipboard.summary) from \(clipboard.connectionName)"
    }

    /// Saves the copy as a task, to run again from Tasks.
    func saveAsTask() {
        problem = nil
        let database = database.trimmingCharacters(in: .whitespaces)
        guard !database.isEmpty else { problem = "Name the database to paste into."; return }
        guard checkNamesDiffer() else { return }
        var renames: [CollectionNamespace: String] = [:]
        for row in rows where !ScalarName.same(row.name, row.source.collection) { renames[row.source] = row.name.trimmingCharacters(in: .whitespaces) }
        let task = CopyTask(sourceConnectionID: source.id, targetConnectionID: target.id, sources: rows.map(\.source), targetDatabase: database,
                            renames: renames, existing: existing, copiesIndexes: copiesIndexes, copiesOptions: copiesOptions)
        let parent = closer.window?.sheetParent
        closer.close()
        app.tasks.saveNew(.copy(task), suggestedName: rows.count == 1 ? "Copy \(rows[0].source.collection)" : "Copy \(rows.count) collections", over: parent)
    }

    func paste() {
        problem = nil
        let database = database.trimmingCharacters(in: .whitespaces)
        guard !database.isEmpty else { problem = "Name the database to paste into."; return }
        if let row = rows.first(where: pastesOntoItself) {
            problem = "“\(row.name)” would be pasted onto itself. Give it another name."
            return
        }
        guard rows.allSatisfy({ !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }) else { problem = "Every collection needs a name."; return }
        guard checkNamesDiffer() else { return }
        var renames: [CollectionNamespace: String] = [:]
        for row in rows where !ScalarName.same(row.name, row.source.collection) { renames[row.source] = row.name.trimmingCharacters(in: .whitespaces) }
        let copy = CollectionsCopy(sources: rows.map(\.source), targetDatabase: database, renames: renames, existing: existing,
                                   copiesIndexes: copiesIndexes, copiesOptions: copiesOptions)
        let sourceSession = sourceSession
        let targetSession = targetSession
        let target = target
        let detail = source.id == target.id ? "into \(database)" : "into \(target.name) · \(database)"
        app.operations.start(rows.count == 1 ? "Copy \(rows[0].source.collection)" : "Copy \(rows.count) collections", detail: detail,
                             symbol: "doc.on.doc", connections: [source.id, target.id]) { stop, progress in
            try await copy.run(from: sourceSession, to: targetSession, stop: stop, progress: progress)
        } finished: { _ in
            ImportSheetState.refresh(databases: [database], in: target)
        }
        closer.close()
    }
}

private struct PasteCollectionsView: View {
    @Bindable var state: PasteCollectionsState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(state.title).font(.db(15, .bold))
            if state.asksForDatabase {
                FieldRow("Into the database", width: 110) {
                    TextField("Database", text: $state.database)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                        .onSubmit { state.loadTargetCollections() }
                }
            } else {
                Text("Into \(state.database) on \(state.target.name)").font(.db(12.5)).foregroundStyle(Theme.textSecondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Collections (click a name to change it)").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                List {
                    ForEach($state.rows) { $row in
                        HStack(spacing: 8) {
                            Text(row.source.description).font(.db(12)).foregroundStyle(Theme.textSecondary).frame(width: 170, alignment: .leading)
                                .lineLimit(1).truncationMode(.middle)
                            Image(systemName: "arrow.right").font(.system(size: 10)).foregroundStyle(Theme.textTertiary)
                            TextField("Name", text: $row.name).textFieldStyle(.plain).font(.db(12, .medium))
                            if state.pastesOntoItself(row) {
                                Label("Itself", systemImage: "exclamationmark.triangle.fill").font(.db(10.5)).foregroundStyle(Theme.danger)
                            } else if state.sharesName(row) {
                                Label("Same name", systemImage: "exclamationmark.triangle.fill").font(.db(10.5)).foregroundStyle(Theme.danger)
                            } else if state.targetCollections.contains(ScalarName(row.name)) {
                                Text("exists").font(.db(10.5)).foregroundStyle(Theme.warning)
                            } else {
                                Text("new").font(.db(10.5)).foregroundStyle(Theme.textTertiary)
                            }
                        }
                    }
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .frame(minHeight: 90, maxHeight: 200)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("When a collection is already there").font(.db(12, .semibold))
                Picker("Existing", selection: $state.existing) {
                    Text("Add the documents, skipping any whose _id is there").tag(ExistingCollectionPolicy.append)
                    Text("Add the documents, replacing any with the same _id").tag(ExistingCollectionPolicy.overwrite)
                    Text("Replace the collection").tag(ExistingCollectionPolicy.replace)
                }
                .labelsHidden()
                .pickerStyle(.radioGroup)
            }
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Copy indexes", isOn: $state.copiesIndexes)
                Toggle("Copy options (validation rules, collation, capped and time-series settings)", isOn: $state.copiesOptions)
                Text("Views are always copied as views.").font(.db(11)).foregroundStyle(Theme.textTertiary).padding(.leading, 20)
            }
            .toggleStyle(.checkbox)
            if let problem = state.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").font(.db(11.5)).foregroundStyle(Theme.danger)
            }
            HStack {
                Button("Save as Task…") { state.saveAsTask() }
                    .help("Save this copy to run again from Tasks, now or on a schedule")
                Spacer()
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button("Paste") { state.paste() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 560)
    }
}
