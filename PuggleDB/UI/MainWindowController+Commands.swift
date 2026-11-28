import AppKit
import PuggleDBKit
import SwiftUI

/// The main window's commands for databases and collections (they act on what the connection tree has selected, or the
/// selected tab's collection), and for the selected tab's query.
extension MainWindowController {
    // MARK: What the commands act on

    /// The connection, database and collection the commands act on: the tree's selection, else the selected tab's.
    var target: (connection: OpenConnection, database: String?, namespace: CollectionNamespace?)? {
        let workspace = app.workspace
        if let selection = workspace.treeSelection, let connection = workspace.connection(selection.connectionID) {
            return (connection, selection.database, selection.namespace)
        }
        if let model = selectedCollection {
            return (model.connection, model.namespace.database, model.namespace)
        }
        return nil
    }

    private func session(_ connection: OpenConnection) -> (any MongoSession)? {
        guard let session = connection.session else {
            alert("“\(connection.name)” isn’t connected.", "Connect to it first, then try again.")
            return nil
        }
        return session
    }

    func canPerformCatalogCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(addDatabase(_:)):
            return target.map { $0.connection.session != nil && !$0.connection.isReadOnly } ?? false
        case #selector(dropDatabase(_:)), #selector(addCollection(_:)), #selector(addView(_:)):
            return target.map { $0.database != nil && $0.connection.session != nil && !$0.connection.isReadOnly } ?? false
        case #selector(renameCollection(_:)), #selector(clearCollection(_:)), #selector(dropCollection(_:)):
            return target.map { $0.namespace != nil && $0.connection.session != nil && !$0.connection.isReadOnly } ?? false
        case #selector(showIndexes(_:)), #selector(showCollectionStatistics(_:)), #selector(insertDocumentIntoSelectedCollection(_:)):
            return target.map { $0.namespace != nil && $0.connection.session != nil } ?? false
        case #selector(showDatabaseStatistics(_:)):
            return target.map { $0.database != nil && $0.connection.session != nil } ?? false
        case #selector(refreshTree(_:)):
            return target != nil
        case #selector(explainQuery(_:)):
            return selectedCollection != nil || selectedAggregation != nil || selectedSQL != nil
        case #selector(clearQuery(_:)), #selector(setPageSize(_:)), #selector(showUpdateDialog(_:)), #selector(showDeleteDialog(_:)):
            return selectedCollection != nil
        default:
            return nil
        }
    }

    // MARK: Databases

    @objc func addDatabase(_ sender: Any?) {
        guard let target, let session = session(target.connection) else { return }
        prompt("Add Database", "A database is made with its first collection: name both.",
               fields: [("Database name", ""), ("First collection", "")], action: "Add Database") { [weak self] values in
            let database = values[0].trimmingCharacters(in: .whitespaces)
            let collection = values[1].trimmingCharacters(in: .whitespaces)
            guard !database.isEmpty, !collection.isEmpty else { return }
            Task {
                do {
                    try await session.createCollection(CollectionNamespace(database: database, collection: collection), options: [:])
                    target.connection.addDatabaseNode(database)
                    await target.connection.loadDatabases()
                    await target.connection.database(database)?.loadCollections()
                    self?.app.workspace.treeSelection = .database(target.connection.id, database)
                } catch {
                    self?.alert("The database couldn’t be added.", OpenConnection.message(error))
                }
            }
        }
    }

    @objc func dropDatabase(_ sender: Any?) {
        guard let target, let database = target.database, let session = session(target.connection) else { return }
        confirmByTyping(title: "Drop the database “\(database)”?",
                        message: "Every collection in it, and every document, is deleted from \(target.connection.name). This can’t be undone. Type the database’s name to drop it.",
                        name: database, action: "Drop Database") { [weak self] in
            Task {
                do {
                    try await session.dropDatabase(database)
                    self?.app.workspace.closeTabs { $0.connectionID == target.connection.id && $0.database == database }
                    target.connection.removeDatabaseNode(database)
                    await target.connection.loadDatabases()
                } catch {
                    self?.alert("The database couldn’t be dropped.", OpenConnection.message(error))
                }
            }
        }
    }

    @objc func refreshTree(_ sender: Any?) {
        guard let target else { return }
        Task {
            if let database = target.database, let node = target.connection.database(database) {
                await node.loadCollections()
            } else {
                await target.connection.loadDatabases()
            }
        }
    }

    // MARK: Collections

    @objc func addCollection(_ sender: Any?) {
        guard let target, let database = target.database, let session = session(target.connection) else { return }
        prompt("Add Collection", "In the database “\(database)”.", fields: [("Collection name", "")], action: "Add Collection") { [weak self] values in
            let name = values[0].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return }
            Task {
                do {
                    let namespace = CollectionNamespace(database: database, collection: name)
                    try await session.createCollection(namespace, options: [:])
                    await target.connection.database(database)?.loadCollections()
                    self?.app.workspace.treeSelection = .collection(target.connection.id, namespace)
                } catch {
                    self?.alert("The collection couldn’t be added.", OpenConnection.message(error))
                }
            }
        }
    }

    @objc func addView(_ sender: Any?) {
        guard let target, let database = target.database, let session = session(target.connection) else { return }
        let source = target.namespace?.collection ?? ""
        prompt("Add View", "A view shows the results of an aggregation pipeline on a collection, and can be queried like one.",
               fields: [("View name", ""), ("On collection", source), ("Pipeline", "[{ $match: {} }]")], action: "Add View") { [weak self] values in
            let name = values[0].trimmingCharacters(in: .whitespaces)
            let viewOn = values[1].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !viewOn.isEmpty else { return }
            guard case .array(let stages)? = try? ShellSyntax.parseValue(values[2]), stages.allSatisfy({ $0.documentValue != nil }) else {
                self?.alert("The pipeline isn’t a list of stages.", "Write it as a list, such as [{ $match: { status: \"A\" } }].")
                return
            }
            Task {
                do {
                    try await session.createCollection(CollectionNamespace(database: database, collection: name),
                                                       options: ["viewOn": .string(viewOn), "pipeline": .array(stages)])
                    await target.connection.database(database)?.loadCollections()
                } catch {
                    self?.alert("The view couldn’t be added.", OpenConnection.message(error))
                }
            }
        }
    }

    @objc func renameCollection(_ sender: Any?) {
        guard let target, let namespace = target.namespace, let session = session(target.connection) else { return }
        prompt("Rename Collection", "Rename “\(namespace.collection)” in \(namespace.database) to:", fields: [("New name", namespace.collection)],
               action: "Rename") { [weak self] values in
            let name = values[0].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name != namespace.collection else { return }
            Task {
                do {
                    try await session.renameCollection(namespace, to: name, dropTarget: false)
                    self?.app.workspace.closeTabs { $0.connectionID == target.connection.id && $0.namespace == namespace }
                    await target.connection.database(namespace.database)?.loadCollections()
                    self?.app.workspace.treeSelection = .collection(target.connection.id, CollectionNamespace(database: namespace.database, collection: name))
                } catch {
                    self?.alert("The collection couldn’t be renamed.", OpenConnection.message(error))
                }
            }
        }
    }

    @objc func clearCollection(_ sender: Any?) {
        guard let target, let namespace = target.namespace, let session = session(target.connection) else { return }
        confirmByTyping(title: "Delete every document in “\(namespace.collection)”?",
                        message: "The collection and its indexes stay, empty. This can’t be undone. Type the collection’s name to clear it.",
                        name: namespace.collection, action: "Clear Collection") { [weak self] in
            Task {
                do {
                    let result = try await session.delete([DeleteStatement(filter: [:], limit: .all)], in: namespace, options: WriteOptions())
                    self?.app.workspace.tabs.compactMap(\.collection).filter { $0.namespace == namespace && $0.connection.id == target.connection.id }
                        .forEach { $0.refresh() }
                    self?.alert("\(result.deleted.formatted()) \(result.deleted == 1 ? "document was" : "documents were") deleted.", nil, style: .informational)
                } catch {
                    self?.alert("The collection couldn’t be cleared.", OpenConnection.message(error))
                }
            }
        }
    }

    @objc func dropCollection(_ sender: Any?) {
        guard let target, let namespace = target.namespace, let session = session(target.connection) else { return }
        confirmByTyping(title: "Drop “\(namespace.collection)”?",
                        message: "The collection, its documents and its indexes are deleted from \(namespace.database). This can’t be undone. Type its name to drop it.",
                        name: namespace.collection, action: "Drop") { [weak self] in
            Task {
                do {
                    try await session.dropCollection(namespace)
                    self?.app.workspace.closeTabs { $0.connectionID == target.connection.id && $0.namespace == namespace }
                    await target.connection.database(namespace.database)?.loadCollections()
                    self?.app.workspace.treeSelection = .database(target.connection.id, namespace.database)
                } catch {
                    self?.alert("The collection couldn’t be dropped.", OpenConnection.message(error))
                }
            }
        }
    }

    @objc func insertDocumentIntoSelectedCollection(_ sender: Any?) {
        guard let target, let namespace = target.namespace else { return }
        let model = app.workspace.openCollection(namespace, in: target.connection, reuse: true)
        model?.requestInsert()
    }

    /// Opens the Index Manager on the collection.
    @objc func showIndexes(_ sender: Any?) {
        guard let target, let namespace = target.namespace, session(target.connection) != nil else { return }
        app.workspace.openIndexes(namespace, in: target.connection)
    }

    @objc func showCollectionStatistics(_ sender: Any?) {
        guard let target, let namespace = target.namespace, let session = session(target.connection) else { return }
        Task {
            do {
                StatisticsSheet.show(try await session.statistics(of: namespace), over: window)
            } catch {
                alert("The statistics couldn’t be read.", OpenConnection.message(error))
            }
        }
    }

    @objc func showDatabaseStatistics(_ sender: Any?) {
        guard let target, let database = target.database, let session = session(target.connection) else { return }
        Task {
            do {
                StatisticsSheet.show(try await session.statistics(ofDatabase: database), over: window)
            } catch {
                alert("The statistics couldn’t be read.", OpenConnection.message(error))
            }
        }
    }

    // MARK: The selected tab's query

    @objc func explainQuery(_ sender: Any?) {
        if let aggregation = selectedAggregation { return aggregation.explain() }
        if let sql = selectedSQL { return sql.explain() }
        selectedCollection?.explain()
    }
    @objc func clearQuery(_ sender: Any?) { selectedCollection?.clearQuery() }

    @objc func setPageSize(_ sender: Any?) {
        guard let size = (sender as? NSMenuItem)?.tag, size > 0 else { return }
        selectedCollection?.setPageSize(size)
    }

    @objc func showUpdateDialog(_ sender: Any?) {
        guard let model = selectedCollection, !model.isReadOnly else { return }
        UpdateDialog.show(.update, model: model, over: window)
    }

    @objc func showDeleteDialog(_ sender: Any?) {
        guard let model = selectedCollection, !model.isReadOnly else { return }
        UpdateDialog.show(.delete, model: model, over: window)
    }

    @objc func showKeyboardShortcuts(_ sender: Any?) {
        KeyboardShortcutsSheet.show(over: window)
    }

    // MARK: Asking

    func alert(_ title: String, _ message: String?, style: NSAlert.Style = .warning) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message ?? ""
        alert.alertStyle = style
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    /// Asks for one or more values in a sheet; `completion` gets them in order when the action button is clicked.
    func prompt(_ title: String, _ message: String, fields: [(String, String)], action: String,
                completion: @escaping ([String]) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        var textFields: [NSTextField] = []
        for (label, value) in fields {
            let caption = NSTextField(labelWithString: label + ":")
            caption.font = .systemFont(ofSize: 11)
            let field = NSTextField(string: value)
            field.placeholderString = label
            field.font = label == "Pipeline" ? Theme.codeFont(12) : .systemFont(ofSize: 13)
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: 300).isActive = true
            stack.addArrangedSubview(caption)
            stack.addArrangedSubview(field)
            textFields.append(field)
        }
        stack.frame = NSRect(x: 0, y: 0, width: 300, height: CGFloat(fields.count) * 46)
        alert.accessoryView = stack
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = textFields.first
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            if response == .alertFirstButtonReturn { completion(textFields.map(\.stringValue)) }
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
    }

    /// Asks before something that can't be undone: the action button only works once the name is typed.
    func confirmByTyping(title: String, message: String, name: String, action: String, perform: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .critical
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = name
        alert.accessoryView = field
        let button = alert.addButton(withTitle: action)
        button.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            guard field.stringValue == name else {
                self?.alert("Nothing was changed.", "The name typed wasn’t “\(name)”.", style: .informational)
                return
            }
            perform()
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
    }
}

// MARK: - Sheets

/// A document shown read-only in a sheet: collection statistics, a reply.
@MainActor
enum JSONSheet {
    static func show(title: String, document: BSONDocument, over window: NSWindow?) {
        let closer = SheetCloser()
        let host = NSHostingController(rootView: JSONSheetView(title: title, text: ShellSyntax.formatPretty(document), closer: closer))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = title
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(NSSize(width: 620, height: 520))
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }
}

private struct JSONSheetView: View {
    let title: String
    let text: String
    let closer: SheetCloser

    var body: some View {
        VStack(spacing: 0) {
            Text(title).font(.db(14, .semibold)).padding(12)
            Divider()
            CodeEditor(text: .constant(text), isEditable: false, wraps: false)
            Divider()
            HStack {
                Spacer()
                Button("Close") { closer.close() }
                .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(minWidth: 460, minHeight: 360)
    }
}

/// The Update Documents and Delete Documents dialogs: a query (the tab's, the selected documents', or everything),
/// and for updates the update document, Upsert and Multi.
@MainActor
enum UpdateDialog {
    enum Kind {
        case update, delete
    }

    static func show(_ kind: Kind, model: CollectionTabModel, over window: NSWindow?) {
        let state = UpdateDialogState(kind: kind, model: model)
        let host = NSHostingController(rootView: UpdateDialogView(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = kind == .update ? "Update Documents" : "Delete Documents"
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(NSSize(width: 620, height: 520))
        state.close = { [weak sheet] in
            guard let sheet else { return }
            if let parent = sheet.sheetParent { parent.endSheet(sheet) } else { sheet.close() }
        }
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }
}

@MainActor
@Observable
final class UpdateDialogState {
    enum Preset: String, CaseIterable, Identifiable {
        case query = "Documents matching the tab’s query"
        case selected = "The selected documents"
        case all = "All documents"
        var id: Self { self }
    }

    let kind: UpdateDialog.Kind
    let model: CollectionTabModel
    var preset: Preset
    var filterText: String
    var updateText: String
    var upsert = false
    var multi = true
    var problem: String?
    var isWorking = false
    var close: () -> Void = {}

    init(kind: UpdateDialog.Kind, model: CollectionTabModel) {
        self.kind = kind
        self.model = model
        preset = model.selectedDocuments.isEmpty ? .query : .selected
        filterText = ""
        updateText = "{\n  $set: {\n    \n  }\n}"
        if let field = model.selectedField, model.documents.indices.contains(field.documentIndex), !field.path.isEmpty,
           let value = model.documents[field.documentIndex].value(at: field.path) {
            updateText = ShellSyntax.formatPretty(["$set": .document(BSONDocument(elements: [BSONElement(key: field.path.dotted, value: value)]))])
        }
        applyPreset()
    }

    func applyPreset() {
        switch preset {
        case .query:
            filterText = model.query.filter.isEmpty ? "{}" : model.query.filter
        case .selected:
            let ids = model.selectedDocuments.compactMap { $0["_id"] }
            filterText = ShellSyntax.format(.document(ids.count == 1 ? ["_id": ids[0]] : ["_id": .document(["$in": .array(ids)])]))
        case .all:
            filterText = "{}"
        }
    }

    func perform() {
        problem = nil
        guard let filter = try? ShellSyntax.parseDocument(filterText) else {
            problem = "The query isn’t valid shell syntax."
            return
        }
        isWorking = true
        Task {
            defer { isWorking = false }
            switch kind {
            case .update:
                let update: UpdateSpec
                if case .array(let stages)? = try? ShellSyntax.parseValue(updateText) {
                    update = .pipeline(stages.compactMap(\.documentValue))
                } else if let document = try? ShellSyntax.parseDocument(updateText) {
                    guard document.keys.allSatisfy({ $0.hasPrefix("$") }) else {
                        problem = "The update needs operators such as $set or $unset; without them each document would be replaced."
                        return
                    }
                    update = .operators(document)
                } else {
                    problem = "The update isn’t valid shell syntax."
                    return
                }
                if await model.update(filter: filter, update: update, multi: multi, upsert: upsert) { close() } else {
                    problem = model.notice?.text
                }
            case .delete:
                let alert = NSAlert()
                alert.messageText = multi ? "Delete every document the query matches?" : "Delete the first document the query matches?"
                alert.informativeText = "This can’t be undone."
                alert.addButton(withTitle: "Delete").hasDestructiveAction = true
                alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                if await model.deleteMatching(filter, many: multi) { close() } else { problem = model.notice?.text }
            }
        }
    }
}

private struct UpdateDialogView: View {
    @Bindable var state: UpdateDialogState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(state.kind == .update ? "Update document(s) matching this query:" : "Delete document(s) matching this query:")
                .font(.db(12.5, .semibold))
            Picker("Use:", selection: $state.preset) {
                ForEach(UpdateDialogState.Preset.allCases) { preset in Text(preset.rawValue).tag(preset) }
            }
            .frame(maxWidth: 420)
            .onChange(of: state.preset) { _, _ in state.applyPreset() }
            CodeEditor(text: $state.filterText)
                .frame(minHeight: 90)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
            if state.kind == .update {
                Text("Update:").font(.db(12.5, .semibold))
                CodeEditor(text: $state.updateText)
                    .frame(minHeight: 140)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                HStack(spacing: 16) {
                    Toggle("Upsert (insert a document when none matches)", isOn: $state.upsert).toggleStyle(.checkbox)
                    Toggle("Multi (every match, not just the first)", isOn: $state.multi).toggleStyle(.checkbox)
                }
            } else {
                Toggle("Delete every match (not just the first)", isOn: $state.multi).toggleStyle(.checkbox)
            }
            if let problem = state.problem {
                Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger)
            }
            HStack {
                Spacer()
                if state.isWorking { ProgressView().controlSize(.small) }
                Button("Cancel") { state.close() }
                    .keyboardShortcut(.cancelAction)
                Button(state.kind == .update ? "Update" : "Delete") { state.perform() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(state.isWorking)
            }
        }
        .padding(18)
        .frame(minWidth: 520, minHeight: 360)
    }
}
