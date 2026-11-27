import AppKit
import Observation
import PuggleDBKit

/// A shell tab: a script bound to a connection and a database, the shell that runs it, and what came back: the raw
/// output, and a result tab for each find, aggregation or set of documents a statement gave.
@Observable
final class ShellTabModel {
    /// One line of the raw output.
    struct OutputLine: Identifiable, Equatable {
        enum Kind: Equatable {
            /// What the script printed, and statements' values.
            case output
            /// What PuggleDB says about the run: "Running line 3", "Done in 12 ms".
            case info
            case error
        }

        let id = UUID()
        var text: String
        var kind: Kind
    }

    /// A statement's result, in its own tab under the editor.
    struct ResultTab: Identifiable {
        let id = UUID()
        var title: String
        let model: CollectionTabModel
    }

    enum Pane: Hashable {
        case output
        case result(UUID)
    }

    let connection: OpenConnection
    let session: any MongoSession
    private let settings: AppSettings
    @ObservationIgnored private let queries: QueryLibraryModel
    /// The database `db` is: where the tab opened, until a `use` changes it.
    private(set) var database: String
    var script: String {
        didSet { if script != oldValue { hasChanges = true } }
    }
    private(set) var output: [OutputLine] = []
    private(set) var results: [ResultTab] = []
    var pane: Pane = .output
    /// Where the editor's caret or selection is, for Run (the statement there, or the selection).
    @ObservationIgnored var editorSelection = NSRange(location: 0, length: 0)
    private(set) var isRunning = false
    /// The saved query this script was loaded from or saved as, so Save updates it.
    var savedQueryID: UUID?
    private(set) var hasChanges = false
    /// Collection names in the current database, for completions (refreshed as the tab opens and after each run).
    @ObservationIgnored private(set) var collectionNames: [String] = []
    /// Field names by collection, sampled for completions.
    @ObservationIgnored private let fieldCache = FieldNameCache()

    @ObservationIgnored private var shell: MongoShell
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// The longest the raw output gets, in lines; the oldest go first.
    private static let outputLimit = 5_000

    init(connection: OpenConnection, session: any MongoSession, database: String, script: String, settings: AppSettings, queries: QueryLibraryModel) {
        self.connection = connection
        self.session = session
        self.database = database
        self.script = script
        self.settings = settings
        self.queries = queries
        shell = MongoShell(session: session, database: database, options: Self.options(settings: settings, confirmsWrites: settings.confirmsDeletes))
        refreshCollectionNames()
    }

    private static func options(settings: AppSettings, confirmsWrites: Bool) -> MongoShell.Options {
        let maxTimeMS = max(settings.queryTimeoutSeconds, 0) * 1000
        guard confirmsWrites else { return MongoShell.Options(maxTimeMS: maxTimeMS) }
        return MongoShell.Options(maxTimeMS: maxTimeMS, confirm: { confirmation in
            await MainActor.run {
                let alert = NSAlert()
                alert.messageText = confirmation.title
                alert.informativeText = confirmation.detail + "\n\nThis can’t be undone."
                alert.addButton(withTitle: "Continue").hasDestructiveAction = true
                alert.addButton(withTitle: "Cancel")
                return alert.runModal() == .alertFirstButtonReturn
            }
        })
    }

    var target: QueryTarget {
        QueryTarget(connectionID: connection.id, connectionName: connection.name, database: database)
    }

    // MARK: Running

    /// Runs the whole script.
    func runScript() {
        run(script, lineOffset: 0)
    }

    /// Runs the selection, or (with nothing selected) the statement the cursor is in.
    func runStatement(selection: NSRange) {
        let text = script as NSString
        if selection.length > 0, NSMaxRange(selection) <= text.length {
            let before = text.substring(to: selection.location)
            return run(text.substring(with: selection), lineOffset: before.filter { $0 == "\n" }.count)
        }
        let statements = MongoShell.statements(in: script)
        let caret = selection.location
        // The statement the caret is in, or the one just before it (the caret after a statement's last character).
        let statement = statements.first { NSLocationInRange(caret, $0.range) || NSMaxRange($0.range) == caret }
            ?? statements.last { $0.range.location <= caret }
            ?? statements.first
        guard let statement else { return }
        run(statement.text, lineOffset: statement.line - 1)
    }

    private func run(_ text: String, lineOffset: Int) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !isRunning else { return }
        // A new run's results replace the last run's.
        for result in results { result.model.close() }
        results = []
        pane = .output
        isRunning = true
        queries.record(.script(text), target: target)
        let shell = shell
        runTask = Task { [weak self] in
            for await event in shell.run(text) {
                guard let self else { return }
                handle(event, lineOffset: lineOffset)
            }
            guard let self else { return }
            isRunning = false
            refreshCollectionNames()
        }
    }

    private func handle(_ event: ShellEvent, lineOffset: Int) {
        switch event {
        case .started:
            break
        case .output(let text):
            append(text, .output)
        case .result(let result, let statement):
            show(result, statement: statement, lineOffset: lineOffset)
        case .databaseChanged(let name):
            database = name
            fieldCache.clear()
        case .failed(let error, let statement):
            let line = error.line.map { $0 + lineOffset } ?? statement.map { $0.line + lineOffset }
            append((line.map { "Line \($0): " } ?? "") + error.message, .error)
        case .finished(let elapsed, let interrupted):
            append(interrupted ? "Stopped." : "Done in \(CollectionTabModel.elapsedText(elapsed)).", .info)
        }
    }

    private func show(_ result: ShellResult, statement: ShellStatement, lineOffset: Int) {
        let line = statement.line + lineOffset
        switch result {
        case .value(let text):
            append(text, .output)
        case .find(let namespace, let spec):
            let model = resultModel(namespace)
            model.run(find: spec)
            addResult(title: "\(namespace.collection).find · line \(line)", model: model)
        case .aggregate(let namespace, let pipeline, let options):
            let model = resultModel(namespace)
            model.run(pipeline: pipeline, options: options)
            addResult(title: "\(namespace.collection).aggregate · line \(line)", model: model)
        case .documents(let documents) where documents.isEmpty:
            append("[]", .output)
        case .documents(let documents):
            let model = resultModel(CollectionNamespace(database: database, collection: "line \(line)"))
            model.show(documents: documents)
            addResult(title: documents.count == 1 ? "Document · line \(line)" : "\(documents.count) documents · line \(line)", model: model)
        }
    }

    private func resultModel(_ namespace: CollectionNamespace) -> CollectionTabModel {
        let model = CollectionTabModel(namespace: namespace, connection: connection, session: session, settings: settings)
        model.hostWindow = hostWindow
        return model
    }

    private func addResult(title: String, model: CollectionTabModel) {
        let tab = ResultTab(title: title, model: model)
        results.append(tab)
        append("→ \(title)", .info)
        // The first result shows itself; later ones wait in their tabs.
        if results.count == 1 { pane = .result(tab.id) }
    }

    private func append(_ text: String, _ kind: OutputLine.Kind) {
        output.append(OutputLine(text: text, kind: kind))
        if output.count > Self.outputLimit { output.removeFirst(output.count - Self.outputLimit) }
    }

    /// Stops the run: the database call in flight is cancelled, and JavaScript stops.
    func stop() {
        shell.interrupt()
    }

    /// Starts the shell again: its variables are forgotten, and `db` is the tab's database again.
    func restartShell() {
        shell.interrupt()
        shell.restart()
        append("The shell was restarted: its variables are gone.", .info)
    }

    func clearOutput() {
        output = []
    }

    func closeResult(_ id: UUID) {
        guard let index = results.firstIndex(where: { $0.id == id }) else { return }
        results[index].model.close()
        results.remove(at: index)
        if pane == .result(id) { pane = results.last.map { .result($0.id) } ?? .output }
    }

    func markSaved(as id: UUID) {
        savedQueryID = id
        hasChanges = false
    }

    func close() {
        runTask?.cancel()
        for result in results { result.model.close() }
        let shell = shell
        Task { await shell.close() }
    }

    // MARK: Completions

    func completions(cursor: Int) -> ShellCompletions {
        let cache = fieldCache
        let context = ShellCompletionContext(
            databaseNames: connection.databases?.map(\.name) ?? [],
            collectionNames: collectionNames,
            fieldNames: { cache.names(for: $0) }
        )
        let completions = MongoShell.completions(in: script, cursor: cursor, context: context)
        // Fields of the collection being typed are sampled for next time.
        if let collection = Self.collection(before: cursor, in: script), cache.needsSampling(collection) {
            sampleFields(of: collection)
        }
        return completions
    }

    /// `orders` in `db.orders.find({ ` before the cursor, for its fields.
    private static func collection(before cursor: Int, in script: String) -> String? {
        let prefix = (script as NSString).substring(to: min(cursor, (script as NSString).length))
        guard let regex = try? NSRegularExpression(pattern: #"db\.(?:getCollection\(\s*["']([^"']+)["']\s*\)|([A-Za-z_$][\w$]*))\.\w+\([^;]*$"#),
              let match = regex.matches(in: prefix, range: NSRange(location: 0, length: (prefix as NSString).length)).last else { return nil }
        for group in [1, 2] where match.range(at: group).location != NSNotFound {
            return (prefix as NSString).substring(with: match.range(at: group))
        }
        return nil
    }

    private func sampleFields(of collection: String) {
        let cache = fieldCache
        cache.markSampling(collection)
        let session = session
        let namespace = CollectionNamespace(database: database, collection: collection)
        Task {
            let documents = (try? await session.aggregate(namespace, pipeline: [["$sample": .document(["size": .int32(50)])]], limit: 50)) ?? []
            var names: [String] = []
            func collect(_ document: BSONDocument, prefix: String) {
                for element in document.elements {
                    let path = prefix + element.key
                    if !names.contains(path) { names.append(path) }
                    if case .document(let inner) = element.value, prefix.split(separator: ".").count < 3 { collect(inner, prefix: path + ".") }
                }
            }
            for document in documents { collect(document, prefix: "") }
            cache.set(names, for: collection)
        }
    }

    private func refreshCollectionNames() {
        let session = session
        let database = database
        Task { [weak self] in
            let names = (try? await session.collections(in: database))?.filter { !$0.isSystem }.map(\.name) ?? []
            self?.collectionNames = names
        }
    }
}

/// Field names by collection, for completions: read from any thread (the completion context's closure), written as
/// samples come back.
nonisolated final class FieldNameCache: @unchecked Sendable {
    // Unchecked: every access goes through `lock`.
    private let lock = NSLock()
    private var names: [String: [String]] = [:]
    private var sampling: Set<String> = []

    func names(for collection: String) -> [String] {
        lock.withLock { names[collection] ?? [] }
    }

    func needsSampling(_ collection: String) -> Bool {
        lock.withLock { names[collection] == nil && !sampling.contains(collection) }
    }

    func markSampling(_ collection: String) {
        lock.withLock { _ = sampling.insert(collection) }
    }

    func set(_ fields: [String], for collection: String) {
        lock.withLock {
            names[collection] = fields
            sampling.remove(collection)
        }
    }

    func clear() {
        lock.withLock {
            names = [:]
            sampling = []
        }
    }
}
