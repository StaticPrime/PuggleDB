import AppKit
import Observation
import PuggleDBKit

/// A SQL tab: SQL statements in an editor, run one at a time against a database. Each statement is translated into a
/// MongoDB find or aggregation, whose results show below with Explain and Query Code (the translation).
@Observable
final class SQLTabModel {
    let connection: OpenConnection
    let session: any MongoSession
    private let settings: AppSettings
    @ObservationIgnored private let queries: QueryLibraryModel
    var database: String
    var script: String {
        didSet { if script != oldValue { hasChanges = true } }
    }
    /// The editor's selection, for running the statement at the cursor.
    var editorSelection = NSRange(location: 0, length: 0)
    /// The last statement run, and what it became.
    private(set) var lastStatement: String?
    private(set) var translation: SQLTranslation?
    /// Why the last statement couldn't be run, with where in the script.
    private(set) var problem: (message: String, range: NSRange?)?
    /// The results of the last statement (a new one when the collection changes).
    private(set) var results: CollectionTabModel?
    var savedQueryID: UUID?
    private(set) var hasChanges = false
    @ObservationIgnored weak var hostWindow: NSWindow? {
        didSet { results?.hostWindow = hostWindow }
    }
    @ObservationIgnored private let fieldCache = FieldNameCache()

    init(connection: OpenConnection, session: any MongoSession, database: String, script: String, settings: AppSettings, queries: QueryLibraryModel) {
        self.connection = connection
        self.session = session
        self.database = database
        self.script = script
        self.settings = settings
        self.queries = queries
        hasChanges = false
    }

    var target: QueryTarget {
        QueryTarget(connectionID: connection.id, connectionName: connection.name, database: database, collection: translation?.collection)
    }

    var collectionNames: [String] {
        (connection.database(database)?.collections ?? []).filter { !$0.isSystem }.map(\.name)
    }

    var isRunning: Bool { results?.isRunning ?? false }

    // MARK: Running

    /// Runs the selected text, or the statement the cursor is in.
    func runStatement(selection: NSRange? = nil) {
        let selection = selection ?? editorSelection
        let text = script as NSString
        let statement: (text: String, offset: Int)
        if selection.length > 0, NSMaxRange(selection) <= text.length {
            statement = (text.substring(with: selection), selection.location)
        } else {
            let statements = SQLQuery.statements(in: script)
            guard let current = statements.first(where: { NSLocationInRange(selection.location, $0.range) || NSMaxRange($0.range) == selection.location })
                    ?? statements.last(where: { $0.range.location <= selection.location }) ?? statements.first else {
                problem = ("Write a SELECT statement to run.", nil)
                return
            }
            statement = (current.text, current.range.location)
        }
        run(statement.text, offset: statement.offset)
    }

    /// Translates and runs one statement; `offset` is where it starts in the script, to point at a mistake.
    func run(_ statement: String, offset: Int = 0) {
        let trimmed = statement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastStatement = trimmed
        do {
            let translation = try SQLQuery.translate(statement)
            problem = nil
            self.translation = translation
            queries.record(.sql(trimmed), target: target)
            let model = resultsModel(for: translation.collection)
            model.forcesReadOnly = !translation.isEditable
            switch translation.query {
            case .find(let spec):
                model.run(find: spec)
            case .aggregate(let pipeline, let options):
                model.run(pipeline: pipeline, options: options)
            }
        } catch {
            let location = offset + error.range.location
            // The error's line and column count from the statement; a statement taken from the script is placed in it.
            let text = script as NSString
            let length = (statement as NSString).length
            let inScript = offset + length <= text.length && text.substring(with: NSRange(location: offset, length: length)) == statement
            let message = inScript ? Self.positioned(error.message, at: location, in: script) : (error.errorDescription ?? error.message)
            problem = (message, NSRange(location: location, length: error.range.length))
        }
    }

    /// "Line 3, column 7: …" for a mistake at a UTF-16 location in the script. Columns count characters.
    static func positioned(_ message: String, at location: Int, in script: String) -> String {
        let text = script as NSString
        let prefix = text.substring(to: min(max(location, 0), text.length))
        let lines = prefix.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        return "Line \(lines.count), column \((lines.last?.count ?? 0) + 1): \(message)"
    }

    /// The results model for a collection: the same one while the collection stays the same.
    private func resultsModel(for collection: String) -> CollectionTabModel {
        let namespace = CollectionNamespace(database: database, collection: collection)
        if let results, results.namespace == namespace { return results }
        results?.close()
        let model = CollectionTabModel(namespace: namespace, connection: connection, session: session, settings: settings)
        // SQL's results are rows: they read best as a table, with a column for each field asked for.
        model.view = .table
        model.showsEmbeddedFieldsAsColumns = true
        model.hostWindow = hostWindow
        results = model
        return model
    }

    func explain() {
        if results == nil { runStatement() }
        results?.explain()
    }

    func stop() {
        results?.stop()
    }

    // MARK: Completions

    func completions(cursor: Int) -> ShellCompletions {
        let cache = fieldCache
        let completions = SQLQuery.completions(in: script, cursor: cursor, collections: collectionNames, fields: { cache.names(for: $0) })
        for collection in collectionNames where cache.needsSampling(collection) && script.localizedCaseInsensitiveContains(collection) {
            sampleFields(of: collection)
        }
        return completions
    }

    /// Fields of a collection the script names, from a sample of its documents, for the next completions.
    private func sampleFields(of collection: String) {
        let cache = fieldCache
        cache.markSampling(collection)
        let session = session
        let namespace = CollectionNamespace(database: database, collection: collection)
        Task.detached {
            let documents = (try? await session.aggregate(namespace, pipeline: [["$sample": .document(["size": .int32(100)])]], limit: 100)) ?? []
            cache.set(FieldScan.paths(in: documents), for: collection)
        }
    }

    // MARK: Saving

    func markSaved(as id: UUID) {
        savedQueryID = id
        hasChanges = false
    }

    func close() {
        results?.close()
    }
}
