import AppKit
import Observation
import PuggleDBKit

/// The Index Manager tab: a collection's indexes with their type, size, how often each is used and its properties,
/// and the commands to add, edit, hide, copy, paste and drop them.
@Observable
final class IndexManagerModel {
    static let pasteboardType = NSPasteboard.PasteboardType("com.pugglesoft.puggledb.indexes")

    let namespace: CollectionNamespace
    let connection: OpenConnection
    let session: any MongoSession
    private(set) var indexes: [IndexInfo] = []
    private(set) var statistics: [String: IndexStatistics] = [:]
    var selection: Set<String> = []
    private(set) var isLoading = false
    var notice: (text: String, isError: Bool)?
    /// The Add Index or Edit Index sheet, when it's open.
    var editor: IndexEditorState?
    /// Field paths of the collection's first documents, suggested in the editor.
    private(set) var fieldSuggestions: [String] = []
    @ObservationIgnored weak var hostWindow: NSWindow?

    init(namespace: CollectionNamespace, connection: OpenConnection, session: any MongoSession) {
        self.namespace = namespace
        self.connection = connection
        self.session = session
    }

    var isReadOnly: Bool { connection.isReadOnly }

    func definition(_ index: IndexInfo) -> IndexDefinition { IndexDefinition(document: index.document) }

    var selectedIndexes: [IndexInfo] { indexes.filter { selection.contains($0.name) } }

    /// The indexes' total size, when the server said.
    var totalSize: Int64? {
        let sizes = indexes.compactMap { statistics[$0.name]?.size }
        return sizes.isEmpty ? nil : sizes.reduce(0, +)
    }

    // MARK: Loading

    func load() {
        isLoading = true
        let session = session
        let namespace = namespace
        Task {
            defer { isLoading = false }
            do {
                indexes = try await session.indexes(of: namespace)
                selection = selection.intersection(Set(indexes.map(\.name)))
                connection.database(namespace.database)?.setIndexes(indexes, for: namespace.collection)
            } catch {
                notice = (OpenConnection.message(error), true)
                return
            }
            statistics = (try? await session.indexStatistics(of: namespace)) ?? [:]
        }
        if fieldSuggestions.isEmpty {
            Task {
                let documents = (try? await session.page(of: namespace, spec: QuerySpec(), window: PageWindow(skip: 0, limit: 200)).documents) ?? []
                fieldSuggestions = FieldScan.paths(in: documents)
            }
        }
    }

    // MARK: Editing

    /// Selects an index, as the tree's index rows do when they open the Index Manager.
    func select(_ name: String) {
        selection = [name]
    }

    func add() {
        editor = IndexEditorState(model: self, definition: IndexDefinition(fields: [.init(path: "")]), original: nil)
    }

    func edit(_ index: IndexInfo) {
        let definition = definition(index)
        editor = IndexEditorState(model: self, definition: definition, original: definition)
    }

    /// Makes the index, or applies an edit: hiding or a TTL through `collMod`, anything else by dropping the index
    /// and making it again. Returns what went wrong.
    func save(_ definition: IndexDefinition, original: IndexDefinition?) async -> String? {
        do {
            if let original {
                switch IndexDefinition.change(from: original, to: definition) {
                case .none:
                    break
                case .hidden(let hidden):
                    try await session.setIndexHidden(original.effectiveName, hidden: hidden, on: namespace)
                case .expireAfterSeconds(let seconds):
                    try await session.setIndexExpiry(original.effectiveName, seconds: seconds, on: namespace)
                case .rebuild:
                    try await session.dropIndexes([original.effectiveName], on: namespace)
                    do {
                        try await session.createIndexes([definition.document], on: namespace)
                    } catch {
                        // Put the old one back, so a refused edit doesn't lose the index.
                        try? await session.createIndexes([original.document], on: namespace)
                        throw error
                    }
                }
            } else {
                try await session.createIndexes([definition.document], on: namespace)
            }
            notice = (original == nil ? "The index “\(definition.effectiveName)” was created." : "The index “\(definition.effectiveName)” was saved.", false)
            load()
            return nil
        } catch {
            return OpenConnection.message(error)
        }
    }

    func setHidden(_ index: IndexInfo, _ hidden: Bool) {
        Task {
            do {
                try await session.setIndexHidden(index.name, hidden: hidden, on: namespace)
                load()
            } catch {
                notice = (OpenConnection.message(error), true)
            }
        }
    }

    func dropSelected() {
        let names = selectedIndexes.map(\.name).filter { $0 != "_id_" }
        guard !names.isEmpty, !isReadOnly else { return }
        Task {
            let title = names.count == 1 ? "Drop the index “\(names[0])”?" : "Drop \(names.count) indexes?"
            guard await ask(title, "Queries that use \(names.count == 1 ? "it" : "them") will scan the collection instead. You can hide an index first to see what dropping it would do.",
                            action: names.count == 1 ? "Drop Index" : "Drop Indexes", destructive: true, over: hostWindow) else { return }
            do {
                try await session.dropIndexes(names, on: namespace)
                selection = []
                notice = (names.count == 1 ? "The index “\(names[0])” was dropped." : "\(names.count) indexes were dropped.", false)
                load()
            } catch {
                notice = (OpenConnection.message(error), true)
            }
        }
    }

    // MARK: Copy and paste

    /// Copies the selected indexes' definitions, to paste on another collection (any connection), and as shell
    /// syntax for other apps.
    func copySelected() {
        let documents = selectedIndexes.filter { $0.name != "_id_" }.map { definition($0).document }
        guard !documents.isEmpty else { return }
        let item = NSPasteboardItem()
        item.setString(ExtendedJSON.canonicalString(.array(documents.map(BSONValue.document))), forType: Self.pasteboardType)
        item.setString(documents.map { ShellSyntax.format(.document($0)) }.joined(separator: "\n"), forType: .string)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([item])
    }

    var canPaste: Bool { !isReadOnly && NSPasteboard.general.availableType(from: [Self.pasteboardType]) != nil }

    func paste() {
        guard let text = NSPasteboard.general.string(forType: Self.pasteboardType),
              case .array(let values)? = try? ExtendedJSON.parseStoredDocument("{\"i\":\(text)}")["i"] else { return }
        let documents = values.compactMap(\.documentValue)
        guard !documents.isEmpty else { return }
        Task {
            do {
                try await session.createIndexes(documents, on: namespace)
                notice = (documents.count == 1 ? "The index was pasted." : "\(documents.count) indexes were pasted.", false)
                load()
            } catch {
                notice = (OpenConnection.message(error), true)
            }
        }
    }

    func showJSON(_ index: IndexInfo) {
        JSONSheet.show(title: "Index “\(index.name)”", document: index.document, over: hostWindow)
    }
}

/// The Add Index or Edit Index sheet's contents.
@Observable
final class IndexEditorState: Identifiable {
    let id = UUID()
    @ObservationIgnored unowned let model: IndexManagerModel
    var definition: IndexDefinition
    let original: IndexDefinition?
    var usesTTL: Bool
    var ttlSeconds: String
    var usesPartialFilter: Bool
    var partialFilterText: String
    var usesCollation: Bool
    var locale: String
    var strength: Int
    var wildcardProjectionText: String
    var problem: String?
    var isSaving = false

    init(model: IndexManagerModel, definition: IndexDefinition, original: IndexDefinition?) {
        self.model = model
        self.definition = definition
        self.original = original
        usesTTL = definition.expireAfterSeconds != nil
        ttlSeconds = definition.expireAfterSeconds.map(String.init) ?? "3600"
        usesPartialFilter = definition.partialFilterExpression != nil
        partialFilterText = definition.partialFilterExpression.map(ShellSyntax.formatPretty) ?? "{ status: { $exists: true } }"
        usesCollation = definition.collation != nil
        locale = definition.collation?["locale"]?.stringValue ?? "en"
        strength = definition.collation?["strength"]?.exactInteger ?? 2
        wildcardProjectionText = definition.wildcardProjection.map(ShellSyntax.formatPretty) ?? ""
    }

    var isEditing: Bool { original != nil }

    /// The name MongoDB would give the index, shown when the name is left empty.
    var generatedName: String { built().value?.generatedName ?? "" }

    var hasText: Bool { definition.fields.contains { $0.kind == .text } }
    var hasTwoD: Bool { definition.fields.contains { $0.kind == .twoD } }
    var hasWildcard: Bool { definition.fields.contains { $0.kind == .wildcard } }

    /// The definition with the sheet's option fields applied, or why they don't read.
    func built() -> Result<IndexDefinition, Problem> {
        var built = definition
        built.fields = built.fields.map { field in
            var field = field
            field.path = field.path.trimmingCharacters(in: .whitespaces)
            if field.kind == .wildcard, !field.path.hasSuffix("$**") {
                field.path = field.path.isEmpty ? "$**" : field.path + ".$**"
            }
            return field
        }
        built.name = built.name.trimmingCharacters(in: .whitespaces)
        if usesTTL {
            guard let seconds = Int(ttlSeconds.trimmingCharacters(in: .whitespaces)), seconds >= 0 else {
                return .failure("The time to live is a whole number of seconds.")
            }
            built.expireAfterSeconds = seconds
        } else {
            built.expireAfterSeconds = nil
        }
        if usesPartialFilter {
            guard let filter = try? ShellSyntax.parseDocument(partialFilterText) else {
                return .failure("The partial index’s filter isn’t a document in shell syntax.")
            }
            built.partialFilterExpression = filter
        } else {
            built.partialFilterExpression = nil
        }
        if usesCollation {
            var collation = built.collation ?? [:]
            collation["locale"] = .string(locale.trimmingCharacters(in: .whitespaces))
            collation["strength"] = .int32(Int32(strength))
            built.collation = collation
        } else {
            built.collation = nil
        }
        if hasWildcard, !wildcardProjectionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let projection = try? ShellSyntax.parseDocument(wildcardProjectionText) else {
                return .failure("The wildcard projection isn’t a document in shell syntax.")
            }
            built.wildcardProjection = projection
        } else if !hasWildcard {
            built.wildcardProjection = nil
        }
        return .success(built)
    }

    /// What the server would be sent: the shell's `createIndex`.
    var command: String {
        guard case .success(let built) = built() else { return "" }
        var document = built.document
        let key = document["key"] ?? .document([:])
        document["key"] = nil
        let collection = model.namespace.collection
        let target = collection.range(of: "^[A-Za-z_$][A-Za-z0-9_$]*$", options: .regularExpression) != nil
            ? "db.\(collection)" : "db.getCollection(\(ShellSyntax.format(.string(collection))))"
        return "\(target).createIndex(\(ShellSyntax.format(key)), \(ShellSyntax.format(.document(document))))"
    }

    var problems: [String] {
        switch built() {
        case .success(let built): built.problems
        case .failure(let problem): [problem.message]
        }
    }

    /// What saving an edit does.
    var change: IndexDefinition.Change? {
        guard let original, case .success(let built) = built() else { return nil }
        return IndexDefinition.change(from: original, to: built)
    }

    func save() async -> Bool {
        problem = nil
        guard case .success(let built) = built() else {
            if case .failure(let failure) = built() { problem = failure.message }
            return false
        }
        if let first = built.problems.first {
            problem = first
            return false
        }
        isSaving = true
        defer { isSaving = false }
        if let failure = await model.save(built, original: original) {
            problem = failure
            return false
        }
        return true
    }
}
