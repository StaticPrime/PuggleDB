import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A tab whose loaded keys completion can offer: the Browser, once it conforms. Completion asks only for keys the tab
/// listed already, so it never scans for them.
protocol RedisKeyNameSource: AnyObject {
    /// The keys the tab has listed, in any order.
    var loadedKeyNames: [RedisKey] { get }
}

/// A Workbench tab's state: the commands typed in its editor, run on a connection of its own in a logical database
/// (`RedisWorkbenchRunner`), and the cards of their results, newest first, which the connection's Workbench history
/// keeps (the newest 30) so they come back when a Workbench opens on it again (Workbench area).
@Observable
final class RedisWorkbenchModel: RedisDatabaseTabModel {
    let connection: RedisOpenConnection
    /// The logical database: the one the tab was opened in, moved by the database picker, or by a SELECT it ran.
    var database: Int
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// The editor's text: one command per line (an indented line continues the one above).
    var script = ""
    /// The saved query it was opened from (or last saved as), if any.
    var savedQueryID: UUID?

    // MARK: The editor

    /// The editor's selection (the caret, when empty): Run runs the selected commands, or the one at the caret.
    var editorSelection = NSRange(location: 0, length: 0)
    /// The editor's own Undo, apart from the window's.
    @ObservationIgnored let editorUndoManager = UndoManager()
    /// The editor, while it's on screen: for inserting commands as typing would.
    @ObservationIgnored weak var editor: RedisCommandTextView?

    /// What's wrong with the command the editor underlines: one that couldn't be read, or the first that failed.
    typealias Problem = RedisCommandProblem

    var problem: Problem?

    // MARK: Options

    /// Replies' strings shown as raw UTF-8 rather than escaped (Query ▸ Raw Output); every card follows it.
    var rawOutput: Bool {
        didSet {
            UserDefaults.standard.set(rawOutput, forKey: Self.rawOutputKey)
            for card in cards { card.replyMode = rawOutput ? .raw : .escaped }
        }
    }

    /// A run's results in one card rather than a card each (Query ▸ Group Results).
    var groupResults: Bool {
        didSet { UserDefaults.standard.set(groupResults, forKey: Self.groupResultsKey) }
    }

    /// In a cluster, commands about the whole server run on every primary, with a reply from each.
    var runsOnEveryPrimary = false

    /// Whether the Search query builder shows beside the editor (⌘B), once the panel exists
    /// (`RedisWorkbenchModel.queryBuilderPanel`).
    var showsQueryBuilder = false

    /// The Search query builder's panel, from the area that builds it (`RedisSearchBuilderHost.panel`): given the
    /// Workbench, the view to dock on the right of the editor. It writes commands with `insertCommand(_:)` or
    /// `replaceScript(with:)`. Without one, ⌘B is disabled.
    static var queryBuilderPanel: ((RedisWorkbenchModel) -> AnyView)? = RedisSearchBuilderHost.panel

    static let rawOutputKey = "RedisWorkbenchRawOutput"
    static let groupResultsKey = "RedisWorkbenchGroupResults"

    // MARK: Results

    /// The result cards, newest run first (a run's cards in the order its commands ran).
    var cards: [RedisWorkbenchCard] = []
    private(set) var isLoadingHistory = false
    /// What the Workbench says above its results: a run that was stopped, a history that couldn't be read.
    var notice: (text: String, isError: Bool)?
    /// The most cards a Workbench keeps on screen; older ones go (the history keeps the newest 30 anyway).
    static let maximumCards = 500

    // MARK: Running

    /// A run in progress: how far it got.
    struct Progress: Equatable {
        var total: Int
        var done: Int
        var current: String
        var startedAt: Date
    }

    var isRunning = false
    var progress: Progress?
    /// The cards a run has made so far, and where its next card goes (its cards stay in the order its commands ran).
    @ObservationIgnored var runCards: [RedisWorkbenchCard] = []
    @ObservationIgnored var runInsertIndex = 0
    @ObservationIgnored var runner: RedisWorkbenchRunner?
    @ObservationIgnored var runnerSession: ObjectIdentifier?
    @ObservationIgnored var runTask: Task<RedisWorkbenchRun?, Never>?
    /// The database changed during a run: the runner moves once it's done.
    @ObservationIgnored var runnerNeedsReset = false
    @ObservationIgnored private var historyTask: Task<Void, Never>?

    init(connection: RedisOpenConnection, database: Int) {
        self.connection = connection
        self.database = database
        rawOutput = UserDefaults.standard.bool(forKey: Self.rawOutputKey)
        groupResults = UserDefaults.standard.bool(forKey: Self.groupResultsKey)
        loadHistory()
    }

    var app: AppModel? { connection.workspace?.app }

    /// The server's commands, once read.
    var catalog: RedisCommandCatalog? { RedisCommandKnowledge.shared.catalog(for: connection) }

    /// Where saved queries and the query history say it runs: the connection, and the database as "3".
    var target: QueryTarget {
        QueryTarget(connectionID: connection.id, connectionName: connection.name, database: String(database))
    }

    // MARK: Tab

    func switchDatabase(to database: Int) {
        guard database != self.database else { return }
        self.database = database
        if isRunning { runnerNeedsReset = true } else { resetRunner() }
    }

    /// The runner's connection closes; the next run opens one in the tab's database.
    func resetRunner() {
        runnerNeedsReset = false
        if let runner { Task { await runner.close() } }
        runner = nil
        runnerSession = nil
    }

    /// Refresh (⌘R): the server's commands and search indexes are read again.
    func refresh() {
        RedisCommandKnowledge.shared.forget(connection.id)
        Task { [weak self] in
            guard let self else { return }
            await RedisCommandKnowledge.shared.loadCatalog(for: self.connection)
            if self.connection.capabilities.search { await self.connection.loadSearchIndexes(in: 0) }
        }
    }

    func close() {
        historyTask?.cancel()
        runTask?.cancel()
        let runner = runner
        self.runner = nil
        Task { await runner?.close() }
        editorUndoManager.removeAllActions()
    }

    // MARK: Writing in the editor

    /// Inserts a command at the caret as typing would (Undo takes it back), or at the end when the editor isn't showing.
    /// The Search query builder and the Command Helper write here.
    func insertCommand(_ text: String) {
        if let editor {
            editor.insertCommandText(text)
        } else {
            script += (script.isEmpty || script.hasSuffix("\n") ? "" : "\n") + text
        }
    }

    /// Replaces the editor's commands with others, as one change Undo takes back.
    func replaceScript(with text: String) {
        if let editor { editor.replaceAll(with: text) } else { script = text }
    }

    /// The commands the editor's selection touches, or the one at the caret: what Run runs.
    var commandsToRun: [RedisScriptCommand] {
        let parsed = RedisScript(script)
        if editorSelection.length > 0 { return parsed.commands(in: editorSelection) }
        return parsed.command(atOffset: editorSelection.location).map { [$0] } ?? []
    }

    // MARK: Completions and the Command Helper

    /// What completions know: the server's commands, the search indexes and the fields read so far, and the keys a
    /// Browser on the same database has listed. Nil until the server's commands are read.
    func completionContext() -> RedisCompletionContext? {
        guard let catalog else { return nil }
        let knowledge = RedisCommandKnowledge.shared
        let names = knowledge.indexNames(for: connection)
        let fields = Dictionary(names.map { ($0, knowledge.indexFields($0, for: connection) ?? []) }, uniquingKeysWith: { first, _ in first })
        let browser = connection.workspace?.tab(.browser, in: connection, database: database)?.model as? any RedisKeyNameSource
        let keys = browser?.loadedKeyNames ?? []
        return RedisCompletionContext(catalog: catalog, keyNames: { prefix in
            Array(keys.lazy.filter { $0.text.hasPrefix(prefix) }.prefix(100))
        }, indexNames: { names }, indexFields: { fields[$0] ?? [] })
    }

    /// The Command Helper shows the command at the editor's caret.
    func followCommand(named name: String) {
        connection.workspace?.drawer.commandHelper.follow(name)
    }

    /// The editor took the keyboard: the Command Helper's Insert writes there now.
    func commandTargetChanged(to target: any RedisCommandTarget) {
        connection.workspace?.drawer.commandHelper.target = target
    }

    // MARK: Cards

    /// Whether time series results open as a chart in a database (the last choice made there), else as text.
    func prefersChart(in database: Int) -> Bool {
        UserDefaults.standard.string(forKey: Self.chartKey(connection: connection.id, database: database)) != "text"
    }

    /// Switches a card's view; a time series card remembers chart or text for its database.
    func show(_ view: RedisVisualization, in card: RedisWorkbenchCard) {
        card.view = view
        guard card.choice.views.contains(.chart), view == .chart || view == .text else { return }
        UserDefaults.standard.set(view == .chart ? "chart" : "text", forKey: Self.chartKey(connection: connection.id, database: card.database))
    }

    static func chartKey(connection: ConnectionProfile.ID, database: Int) -> String {
        "RedisWorkbenchChart." + connection.rawValue.uuidString + "." + String(database)
    }

    /// Deletes a card, and its history entry.
    func delete(_ card: RedisWorkbenchCard) {
        cards.removeAll { $0 === card }
        let id = connection.id
        Task.detached(priority: .utility) { try? RedisCommandHistories.workbench.remove(card.id, for: id) }
    }

    /// Clear Results: every card goes, and the connection's Workbench history with them.
    func clearResults() {
        cards = []
        notice = nil
        let id = connection.id
        Task.detached(priority: .utility) { try? RedisCommandHistories.workbench.clear(id) }
    }

    /// Opens every card, or closes every card.
    func setAllExpanded(_ expanded: Bool) {
        for card in cards { card.isExpanded = expanded }
    }

    // MARK: History

    /// Reads the connection's Workbench history into cards, closed, under any cards made meanwhile.
    func loadHistory() {
        isLoadingHistory = true
        let id = connection.id
        let preferences = (0..<max(connection.databaseCount, 16)).map { prefersChart(in: $0) }
        historyTask = Task { [weak self] in
            let read: Result<[RedisWorkbenchRun], any Error> = await Task.detached(priority: .userInitiated) {
                do {
                    let history = RedisCommandHistories.workbench
                    let entries = try history.entries(for: id)
                    return .success(try entries.map { try history.run($0, for: id) })
                } catch {
                    return .failure(error)
                }
            }.value
            guard let self, !Task.isCancelled else { return }
            self.isLoadingHistory = false
            switch read {
            case .success(let runs):
                let restored = runs.flatMap { RedisWorkbenchCard.cards(from: $0) { database in preferences.indices.contains(database) ? preferences[database] : true } }
                for card in restored { card.replyMode = self.rawOutput ? .raw : .escaped }
                self.cards += restored.filter { card in !self.cards.contains { $0.id == card.id } }
            case .failure(let error):
                self.notice = ("The Workbench history couldn’t be read: \(error.localizedDescription)", true)
            }
        }
    }

    /// Keeps a run's cards in the history (30 at most, which is all it keeps), the first card added last so it's on
    /// top, in the order they show.
    func store(_ newCards: [RedisWorkbenchCard]) {
        let runs = newCards.prefix(RedisWorkbenchHistory.maximumEntries).reversed().map(\.historyRun)
        let id = connection.id
        Task.detached(priority: .utility) {
            let history = RedisCommandHistories.workbench
            for run in runs { _ = try? history.add(run, for: id) }
        }
    }
}
