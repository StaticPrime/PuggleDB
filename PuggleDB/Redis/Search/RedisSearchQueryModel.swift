import AppKit
import Observation
import PuggleDBKit

/// The query page's editor and results: the commands typed (one per line, an indented line continuing the one
/// above) in the command editor the Workbench uses (`RedisCommandEditor`), run on the connection in database 0 where
/// indexes live, each run's result as a card (newest first), and Explain and Profile of the search at the caret.
/// Searches that ran are kept in the query history.
@Observable
final class RedisSearchQueryModel {
    let connection: RedisOpenConnection
    /// The tab, for its index and its window.
    @ObservationIgnored weak var search: RedisSearchModel?
    /// The editor's text.
    var script = ""
    /// The editor's selection, as it last was.
    var editorSelection = NSRange(location: 0, length: 0)
    /// The editor, while it's shown (for inserting text as typing would).
    @ObservationIgnored weak var editor: RedisCommandTextView?
    /// The editor keeps its own Undo, apart from the window's.
    @ObservationIgnored let editorUndoManager = UndoManager()
    /// The command the editor underlines: one that couldn't be read, or the first that failed.
    var problem: RedisCommandProblem?
    /// Each run's result, newest first.
    private(set) var cards: [RedisSearchCard] = []
    private(set) var isRunning = false
    /// Replies shown as the server sent them (UTF-8 text as it is) rather than escaped.
    var rawOutput = false
    @ObservationIgnored private var task: Task<Void, Never>?

    init(connection: RedisOpenConnection) {
        self.connection = connection
    }

    // MARK: The text

    /// The editor's text read into commands.
    var parsed: RedisScript { RedisScript(script) }

    /// Whether there's a command to run.
    var hasCommands: Bool { !parsed.commands.isEmpty }

    /// The command at the caret, or the selection's first.
    var commandAtCaret: RedisScriptCommand? {
        parsed.commands(in: editorSelection).first ?? parsed.commands.first
    }

    /// The text of the command at the caret, for the builder to read.
    var commandTextAtCaret: String? {
        guard let command = commandAtCaret, command.problem == nil else { return nil }
        return command.text
    }

    /// The search Explain and Profile work on: the `FT.SEARCH` or `FT.AGGREGATE` at the caret (or the first one).
    var explainableCommand: RedisCommand? {
        let candidates = parsed.commands(in: editorSelection) + parsed.commands
        return candidates.first { $0.problem == nil && ["FT.SEARCH", "FT.AGGREGATE"].contains($0.name) && $0.arguments.count >= 3 }?.command
    }

    /// Replaces the editor's text as one change Undo takes back (or sets it, without an editor).
    func replaceText(_ newText: String) {
        if let editor {
            editor.replaceAll(with: newText)
            return
        }
        script = newText
        editorSelection = NSRange(location: (newText as NSString).length, length: 0)
    }

    /// The query page now shows another index (or none): an empty editor, or one still holding the search of everything
    /// it was given, gets a search of everything in the new index; what was typed stays.
    func indexChanged(to index: String?) {
        stop()
        guard let index else { return }
        let trimmed = script.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty || trimmed == startingText else { return }
        let text = "FT.SEARCH \(RedisSearchSyntax.quoteIndexName(index)) \"*\""
        replaceText(text)
        startingText = text
        problem = nil
    }

    /// The search of everything the editor was last given, to know whether it's been changed since.
    @ObservationIgnored private var startingText: String?

    // MARK: Running

    /// Run (⌘↩): the selected commands, else the command at the caret.
    func runSelection() {
        let commands = parsed.commands(in: editorSelection)
        run(commands.isEmpty ? parsed.commands : commands, fromEditor: true)
    }

    /// Run All (⇧⌘↩): every command in the editor.
    func runAll() {
        run(parsed.commands, fromEditor: true)
    }

    /// Runs commands read from the editor (or a saved search), one after another, each with a card of its own. A run
    /// from the editor underlines the first command that failed.
    func run(_ commands: [RedisScriptCommand], fromEditor: Bool = false) {
        if fromEditor { problem = nil }
        let entries = commands.map { command -> RedisSearchRunEntry in
            if let problem = command.problem {
                return RedisSearchRunEntry(command: nil, title: command.text, kind: .run, problem: problem.localizedDescription,
                                           range: fromEditor ? command.range : nil)
            }
            return RedisSearchRunEntry(command: command.command, title: command.text, kind: .run, range: fromEditor ? command.range : nil)
        }
        start(entries)
    }

    /// Runs the visual query builder's command (with its vectors as raw bytes), titled as the preview writes it.
    func run(_ builder: RedisQueryBuilder) {
        start([RedisSearchRunEntry(command: builder.command, title: builder.formattedLines().joined(separator: " "), kind: .run, builder: builder)])
    }

    /// Runs a saved search's command line(s) without touching the editor (the Query Library's Run).
    func run(text: String, builder: RedisQueryBuilder? = nil) {
        if let builder {
            run(builder)
            return
        }
        run(RedisScript(text).commands)
    }

    /// Explain (⇧⌘E): the server's plan for the search at the caret, as a tree.
    func explain() {
        guard let command = explainableCommand, let explain = RedisSearch.explainCommand(for: command) else { return }
        start([RedisSearchRunEntry(command: explain, title: explain.description, kind: .explain)])
    }

    /// Profile (⌥⇧⌘E): runs the search at the caret and shows where the server spent its time.
    func profile() {
        guard let command = explainableCommand, let profile = RedisSearch.profileCommand(for: command) else { return }
        start([RedisSearchRunEntry(command: profile, title: profile.description, kind: .profile)])
    }

    /// Runs a card's command again, as a new card.
    func rerun(_ card: RedisSearchCard) {
        start([RedisSearchRunEntry(command: card.command, title: card.title, kind: card.kind, builder: card.builder)])
    }

    /// Stop (⌘.): the command running is abandoned (its connection is closed), and the rest aren't run.
    func stop() {
        task?.cancel()
        task = nil
        if isRunning {
            for card in cards where card.isRunning { card.finish(error: "Stopped.") }
            isRunning = false
        }
    }

    func clearResults() {
        stop()
        cards = []
    }

    func remove(_ card: RedisSearchCard) {
        cards.removeAll { $0 === card }
    }

    func close() {
        stop()
    }

    private func start(_ entries: [RedisSearchRunEntry]) {
        guard !entries.isEmpty, !isRunning else { return }
        isRunning = true
        let connection = connection
        let window = search?.hostWindow
        task = Task { [weak self] in
            defer { if let self, !Task.isCancelled { self.isRunning = false } }
            for entry in entries {
                guard let self, !Task.isCancelled else { return }
                let card = RedisSearchCard(command: entry.command ?? RedisCommand(arguments: []), title: entry.title, kind: entry.kind, builder: entry.builder)
                cards.insert(card, at: 0)
                if let problem = entry.problem {
                    card.finish(error: problem)
                    markProblem(problem, at: entry.range)
                    continue
                }
                guard let command = entry.command else { continue }
                if let question = await RedisProductionGuard.question(for: [command], on: connection) {
                    guard await RedisProductionGuard.ask(question, on: connection, over: window) else {
                        card.finish(error: "Not run: the production connection’s question was cancelled.")
                        continue
                    }
                }
                await execute(command, card: card)
                if let error = card.error { markProblem(error, at: entry.range) }
                if entry.kind == .run { record(command, builder: entry.builder) }
            }
        }
    }

    /// Underlines the first command of a run from the editor that failed.
    private func markProblem(_ message: String, at range: NSRange?) {
        guard let range, problem == nil else { return }
        let line = parsed.line(atOffset: range.location)
        problem = RedisCommandProblem(range: range, message: "Line \(line): " + (message.components(separatedBy: "\n").first ?? message))
    }

    /// Sends one command in database 0 and shows its reply. An `FT.AGGREGATE … WITHCURSOR` in a cluster runs on the
    /// first primary, so its cursor can be read there.
    private func execute(_ command: RedisCommand, card: RedisSearchCard) async {
        guard let session = connection.session else {
            card.finish(error: "Not connected. Reconnect, then run it again.")
            return
        }
        let started = Date()
        do {
            var node: RedisNode?
            if command.name == "FT.AGGREGATE", Self.hasCursor(command), await session.topology.isCluster {
                node = await session.primaries.first
            }
            let reply = if let node {
                try await session.send(command, database: RedisIndexes.database, on: node)
            } else {
                try await session.send(command, database: RedisIndexes.database)
            }
            let shown = await Self.interpret(reply, for: command)
            guard !Task.isCancelled else { return }
            card.finish(reply: reply, shown: shown, duration: Date().timeIntervalSince(started))
            if case .aggregate(let result)? = shown, result.hasMore, let id = result.cursorID {
                let index = command.arguments.count > 1 ? String(decoding: command.arguments[1], as: UTF8.self) : ""
                card.cursor = RedisSearchCursor(index: index, id: id, node: node)
            }
            if ["FT.CREATE", "FT.DROPINDEX", "FT.ALTER", "FT.ALIASADD", "FT.ALIASDEL", "FT.ALIASUPDATE"].contains(command.name) {
                search?.listIndexes()
                await connection.loadSearchIndexes(in: RedisIndexes.database)
            }
        } catch is CancellationError {
            card.finish(error: "Stopped.")
        } catch {
            if connection.noteFailure(error) {
                card.finish(error: error.localizedDescription)
                return
            }
            let wrapped = RedisSearchError.wrapping(error, command: command)
            card.finish(error: wrapped.localizedDescription, duration: Date().timeIntervalSince(started))
        }
    }

    /// Reads an aggregation's next rows (`FT.CURSOR READ`) into its card.
    func readMore(_ card: RedisSearchCard) {
        guard let cursor = card.cursor, let session = connection.session, !card.isReadingMore else { return }
        card.isReadingMore = true
        Task { [weak self] in
            defer { card.isReadingMore = false }
            do {
                let page = try await RedisSearch.readCursor(cursor, session: session)
                card.appendRows(page.result.rows)
                card.cursor = page.cursor
            } catch is CancellationError {
                return
            } catch {
                if self?.connection.noteFailure(error) == true { return }
                card.cursor = nil
                card.moreError = error.localizedDescription
            }
        }
    }

    /// Whether an aggregation reads its rows with a cursor.
    nonisolated static func hasCursor(_ command: RedisCommand) -> Bool {
        command.arguments.dropFirst(3).contains { String(decoding: $0, as: UTF8.self).uppercased() == "WITHCURSOR" }
    }

    /// Reads a reply for showing, off the main thread (a page of documents can be big).
    @concurrent nonisolated static func interpret(_ reply: RedisValue, for command: RedisCommand) async -> RedisSearchReply? {
        RedisSearch.interpret(reply, for: command)
    }

    /// Keeps a search that ran in the query history (searches and aggregations only).
    private func record(_ command: RedisCommand, builder: RedisQueryBuilder?) {
        guard ["FT.SEARCH", "FT.AGGREGATE", "FT.HYBRID"].contains(command.name), command.arguments.count > 1,
              let app = connection.workspace?.app, let search else { return }
        let index = String(decoding: command.arguments[1], as: UTF8.self)
        let saved = builder.flatMap { try? $0.savedSearch() } ?? RedisSavedSearch(index: index, command: command.description)
        app.queries.record(.redisSearch(saved), target: search.target(for: index))
    }

    // MARK: The editor

    /// The server's commands, once read.
    var catalog: RedisCommandCatalog? { RedisCommandKnowledge.shared.catalog(for: connection) }

    /// What completions know: the server's commands, the search indexes (the explorer's and the tab's), and the fields
    /// of those read so far (the query page's own index's fields at once).
    func completionContext() -> RedisCompletionContext? {
        guard let catalog else { return nil }
        let knowledge = RedisCommandKnowledge.shared
        var names = knowledge.indexNames(for: connection)
        for name in search?.allNames ?? [] where !names.contains(name) { names.append(name) }
        var fields = Dictionary(names.map { ($0, knowledge.indexFields($0, for: connection) ?? []) }, uniquingKeysWith: { first, _ in first })
        if let index = search?.selectedIndex, let info = search?.info(named: index), fields[index]?.isEmpty ?? true {
            fields[index] = info.fields.map { RedisCompletionField(name: $0.alias ?? $0.identifier, type: $0.type.rawValue) }
        }
        let indexNames = names, indexFields = fields
        return RedisCompletionContext(catalog: catalog, keyNames: { _ in [] }, indexNames: { indexNames }, indexFields: { indexFields[$0] ?? [] })
    }

    /// The Command Helper follows the command at the caret.
    func followCommand(named name: String) {
        connection.workspace?.drawer.commandHelper.follow(name)
    }

    /// The editor took the keyboard: the Command Helper's Insert writes there.
    func commandTargetChanged(to target: any RedisCommandTarget) {
        connection.workspace?.drawer.commandHelper.target = target
    }
}

extension RedisSearchQueryModel: RedisCommandEditorModel {}

/// One command a run sends, or why it can’t.
struct RedisSearchRunEntry {
    var command: RedisCommand?
    var title: String
    var kind: RedisSearchCard.Kind
    var builder: RedisQueryBuilder?
    var problem: String?
    /// Where the command is in the editor, for a run from the editor.
    var range: NSRange?
}

/// One result on the query page: the command, how it went, and its reply read for showing (a table, a plan, a
/// profile…), with the views it can be shown in.
@Observable
final class RedisSearchCard: Identifiable {
    /// What ran.
    enum Kind: Hashable {
        case run
        case explain
        case profile
    }

    /// How the reply is shown.
    enum View: String, Hashable, CaseIterable {
        case table = "Table"
        case json = "JSON"
        case plan = "Plan"
        case profile = "Profile"
        case details = "Details"
        case list = "List"
        case text = "Text"
    }

    let id = UUID()
    let command: RedisCommand
    /// The command as shown (vectors collapsed for the builder's).
    let title: String
    let kind: Kind
    /// The builder it came from, for Run Again.
    let builder: RedisQueryBuilder?
    let ranAt = Date()
    private(set) var isRunning = true
    private(set) var reply: RedisValue?
    private(set) var shown: RedisSearchReply?
    private(set) var error: String?
    private(set) var duration: TimeInterval?
    /// The view chosen; the first of `views` until one is.
    var chosenView: View?
    var isCollapsed = false
    /// An aggregation's open cursor, for Read More.
    var cursor: RedisSearchCursor?
    var isReadingMore = false
    var moreError: String?
    /// Rows Read More brought, added to the first batch's.
    private(set) var extraRows: [[RedisSearchField]] = []

    init(command: RedisCommand, title: String, kind: Kind, builder: RedisQueryBuilder? = nil) {
        self.command = command
        self.title = title
        self.kind = kind
        self.builder = builder
    }

    func finish(reply: RedisValue, shown: RedisSearchReply?, duration: TimeInterval) {
        self.reply = reply
        self.shown = shown
        self.duration = duration
        isRunning = false
    }

    func finish(error: String, duration: TimeInterval? = nil) {
        self.error = error
        self.duration = duration
        isRunning = false
    }

    func appendRows(_ rows: [[RedisSearchField]]) {
        extraRows += rows
    }

    /// The views the reply can be shown in, the best first.
    var views: [View] {
        switch shown {
        case .search?, .aggregate?, .hybrid?, .geo?: [.table, .json, .text]
        case .plan?: [.plan, .text]
        case .profile?: [.profile, .table, .text]
        case .info?: [.details, .text]
        case .indexNames?, .tagValues?: [.list, .text]
        case nil: [.text]
        }
    }

    var view: View { chosenView.flatMap { views.contains($0) ? $0 : nil } ?? views.first ?? .text }

    /// The results as a table, when the reply has rows.
    var table: RedisSearchTable? {
        switch shown {
        case .search(let result)?: return result.table
        case .aggregate(let result)?:
            guard !extraRows.isEmpty else { return result.table }
            return RedisSearchTable(rows: result.rows + extraRows, total: result.total, cursor: cursor?.id)
        case .hybrid(let result)?: return result.table
        case .profile(let profile)?:
            switch profile.results {
            case .search(let result): return result.table
            case .aggregate(let result): return result.table
            case .hybrid(let result): return result.table
            case .none: return nil
            }
        case .geo(let points)?: return RedisSearchCard.table(points)
        default: return nil
        }
    }

    /// A one-line summary: "20 matches · 10 shown", "3 rows", "Plan", "OK".
    var summary: String {
        if let error { return error.components(separatedBy: "\n").first ?? error }
        switch shown {
        case .search(let result)?:
            let total = result.total == 1 ? "1 match" : "\(result.total.formatted()) matches"
            return result.documents.count == Int(result.total) ? total : "\(total) · \(result.documents.count.formatted()) shown"
        case .aggregate(let result)?:
            let count = result.rows.count + extraRows.count
            return (count == 1 ? "1 row" : "\(count.formatted()) rows") + (cursor != nil ? " · more to read" : "")
        case .hybrid(let result)?: return result.rows.count == 1 ? "1 row" : "\(result.rows.count.formatted()) rows"
        case .plan?: return "The server’s plan"
        case .profile(let profile)?:
            let time = profile.shards.first?.totalTime.map { RedisSearchFormat.milliseconds($0) }
            return "Profile" + (time.map { " · \($0) in all" } ?? "")
        case .info(let info)?: return "\(info.documentCount.formatted()) documents, \(info.fields.count) fields"
        case .indexNames(let names)?: return names.count == 1 ? "1 index" : "\(names.count) indexes"
        case .tagValues(let values)?: return values.count == 1 ? "1 value" : "\(values.count.formatted()) values"
        case .geo(let points)?: return points.count == 1 ? "1 place" : "\(points.count) places"
        case nil:
            guard let reply else { return "Running…" }
            return RedisReplyText.format(reply).components(separatedBy: "\n").first ?? ""
        }
    }

    /// The reply as text, escaped or raw.
    func text(raw: Bool) -> String {
        guard let reply else { return error ?? "" }
        return RedisReplyText.format(reply, for: command, mode: raw ? .raw : .escaped)
    }

    /// GEO places as a table.
    static func table(_ points: [RedisGeoPoint]) -> RedisSearchTable {
        let columns = ["Member", "Longitude", "Latitude", "Distance"].map {
            RedisSearchTable.Column(name: Data($0.utf8), title: $0, role: $0 == "Member" ? .key : .field)
        }
        let rows: [[RedisValue?]] = points.map { point in
            [.bulk(point.member), point.longitude.map { .bulk(RedisArgument.text($0)) }, point.latitude.map { .bulk(RedisArgument.text($0)) },
             point.distance.map { .bulk(RedisArgument.text($0)) }]
        }
        return RedisSearchTable(columns: columns, rows: rows, total: Int64(points.count))
    }
}

/// Numbers written for people.
enum RedisSearchFormat {
    /// "0.42 ms", "12 ms", "1.3 s".
    static func milliseconds(_ value: Double) -> String {
        if value >= 1000 { return String(format: "%.1f s", value / 1000) }
        if value >= 10 { return String(format: "%.0f ms", value) }
        if value >= 1 { return String(format: "%.1f ms", value) }
        return String(format: "%.2f ms", value)
    }

    /// "12 ms" or "1.3 s" for a run's duration.
    static func duration(_ seconds: TimeInterval) -> String {
        milliseconds(seconds * 1000)
    }

    /// "1.25 MB", "340 KB" for megabytes as the server reports them.
    static func megabytes(_ value: Double) -> String {
        Int64(value * 1_048_576).fileSize
    }
}
