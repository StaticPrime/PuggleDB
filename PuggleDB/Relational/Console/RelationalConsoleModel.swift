import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A SQL console: a script typed and run on a connection of the console's own, so its transaction, temporary tables and
/// SET options stay with it until the tab closes (Console area). The window opens it (`RelationalWorkspaceModel.openConsole`)
/// and sends it the commands consoles answer (`RelationalWindowController+Console`).
///
/// - **Running.** ⌘↩ runs the selection, else the statement at the cursor; Run Batch (⌃⌘↩) the batch the cursor is in;
///   Run All (⇧⌘↩) every batch, a `GO 3` batch three times, stopping at the first batch that fails unless the console
///   keeps going. The kind reads the script (`RelationalConsoleSupport.readScript`): its batches, script variables and
///   included files, and the lines its errors point at.
/// - **Output.** Messages in the kind's own form, with the script's line of each error to click; each result set in the
///   shared grid ("Batch 1 · Result 2"), or everything as text. Rows stream in; past `RelationalConsolePreferences.rowCap`
///   the console asks whether to fetch them all or stop.
/// - **Transactions.** Auto-commit, or a transaction the console begins before the first batch, with Commit and Roll
///   Back; the badge follows the server's transaction events, and closing, disconnecting or quitting asks about an
///   open one.
/// - **The session.** Its SET options (Session Options…), client statistics, script variables and the values given for
///   parameters stay with the console.
@Observable
final class RelationalConsoleModel: RelationalDatabaseTabModel {
    /// The console's own connection.
    enum ConnectionState: Equatable {
        case connecting
        case ready
        /// It couldn't be opened, or it was lost: why. The next run opens it again.
        case failed(String)
    }

    /// What the console is busy with: one thing at a time.
    enum Activity: Equatable {
        case running
        /// Check Syntax.
        case checking
        /// A plan being made.
        case explaining
        /// Committing, rolling back, switching databases, sending options.
        case working
    }

    /// The panes under the editor.
    enum Pane: Hashable {
        case messages
        case result(UUID)
        /// Results as Text: messages and results together.
        case text
        /// The console's plan (Show Estimated Plan, Show Actual Plan, a run's actual plan).
        case plan
        case statistics
        case queryCode
    }

    /// How results show: each in the grid, or everything as text.
    enum ResultsLayout: String {
        case grid, text
    }

    /// What closing a console (or a window, or PuggleDB) does with a transaction left open.
    enum TransactionChoice {
        case commit, rollBack, cancel
    }

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?

    /// The database the console works in: the header's chooser and `USE` in a script change it.
    private(set) var database: String {
        get { databaseName.text }
        set { databaseName = ScalarName(newValue) }
    }
    /// `database` by its name's scalars, so that a move to the other of two names that differ only in how an accent is
    /// written (MySQL keeps both) is a change those watching it see.
    private var databaseName: ScalarName
    /// The script in the editor.
    var script = "" {
        didSet {
            guard script != oldValue else { return }
            hasChanges = true
            scriptRevision &+= 1
        }
    }
    /// The saved query it was opened from or saved as, so Save Query updates it.
    var savedQueryID: UUID?
    /// The script changed since it was opened, saved or last written to its file.
    private(set) var hasChanges = false
    @ObservationIgnored private(set) var scriptRevision = 0
    /// The file the script was opened from or saved to (File ▸ Open Script…, Save Script As…).
    var fileURL: URL?

    // MARK: The editor

    /// Where the caret or the selection is.
    var editorSelection = NSRange(location: 0, length: 0) {
        didSet { if editorSelection != oldValue { scheduleSignatureHelp() } }
    }
    /// Where the last run went wrong in the script, underlined.
    var editorProblemRange: NSRange?
    /// The editor's text view while it's on screen.
    @ObservationIgnored weak var editor: RelationalSQLTextView?
    /// The editor's own Undo and Redo.
    @ObservationIgnored let editorUndoManager = UndoManager()
    @ObservationIgnored var onCompletionsReady: ((Int) -> Void)?
    /// Parameter Info for the call the caret is in.
    var signatureHelp: RelationalSignatureHelp?
    /// Where the caret's line is in the editor, from its top-left corner: Parameter Info shows under it (or over it).
    var signatureAnchor: (x: CGFloat, top: CGFloat, bottom: CGFloat)?
    @ObservationIgnored var signatureTask: Task<Void, Never>?
    /// A snippet's replacement points being typed over (Tab moves between them).
    @ObservationIgnored var snippetSession: RelationalConsoleSnippetSession?

    // MARK: The connection

    private(set) var connectionState: ConnectionState = .connecting
    /// The server's number for the console's connection (SQL Server's session ID).
    private(set) var processID: Int?
    /// Why the header shows no number for the console's connection, whose number may not be the server's.
    private(set) var processNote: String?
    @ObservationIgnored private(set) var serverConnection: (any RelationalConnection)?
    @ObservationIgnored private var connectTask: Task<(any RelationalConnection)?, Never>?
    @ObservationIgnored private var connectGeneration = 0
    @ObservationIgnored private(set) var isClosed = false

    // MARK: Running

    var activity: Activity?
    /// Stop was asked for: the server is stopping the run (and rolling back what it must).
    private(set) var isStopping = false
    @ObservationIgnored var runTask: Task<Void, Never>?
    /// When the run in progress started, for the status bar's clock.
    private(set) var runStartedAt: Date?
    /// How the last run went.
    var lastRun: RelationalConsoleRunSummary?
    /// The rows of a result waiting for Fetch All or Stop.
    var fetchPause: RelationalConsoleFetchPause?
    @ObservationIgnored var fetchContinuation: CheckedContinuation<Bool, Never>?
    /// The result whose rows are all fetched, whatever the cap, once the person chose Fetch All.
    @ObservationIgnored var fetchesAll: Set<UUID> = []
    /// Rows a result keeps before asking, in place of Settings' (the self-test's smaller cap).
    @ObservationIgnored var rowCapOverride: Int?

    // MARK: Output

    private(set) var messages: [RelationalConsoleMessage] = []
    private(set) var results: [RelationalConsoleResult] = []
    /// The last run's messages and results in the order they came.
    private(set) var transcript: [RelationalConsoleEntry] = []
    /// Bumped as messages and results come, so the views follow a run.
    private(set) var outputRevision = 0
    var pane: Pane = .messages
    var layout: ResultsLayout
    /// The panes under the editor are shown (View ▸ Hide Results hides them).
    var showsResults = true
    /// What went wrong before anything was sent, over the panes.
    var problem: String?
    /// The error last shown by Go to Next Error.
    @ObservationIgnored var shownErrorIndex: Int?

    // MARK: Transactions

    /// Auto-commit (each batch commits by itself) or manual (a transaction begun before the first batch, until Commit
    /// or Roll Back).
    private(set) var isAutoCommit = true
    /// Where the console's transaction stands, as the server last said.
    var transactionStatus: RelationalTransactionStatus = .idle

    // MARK: The session

    /// The kind's client commands run (Query ▸ Script Commands).
    var usesScriptCommands = true
    /// Run All goes on after a batch fails (the batches after it still run), rather than stopping there.
    var keepsGoingAfterErrors: Bool
    /// Each run's client statistics are kept as a trial (Query ▸ Include Client Statistics).
    var includesClientStatistics = false
    /// The last ten trials, oldest first.
    private(set) var trials: [RelationalConsoleTrial] = []
    @ObservationIgnored var trialNumber = 0
    /// The session's options, as the console sends them when its connection opens and when they change.
    var sessionOptions: [RelationalSessionOption] = []
    /// The options' values in effect on the connection, as last read.
    var sessionOptionsInEffect: [String: RelationalSessionOption.Value] = [:]
    /// Values given for script variables the script uses without setting them.
    @ObservationIgnored var scriptVariables: [String: String] = [:]
    /// The values last given for parameters, by name (nil for NULL), to start from next time.
    @ObservationIgnored var parameterValues: [String: String?] = [:]
    /// Included files the person chose, by the name the script gives them.
    @ObservationIgnored var grantedFiles: [String: URL] = [:]
    /// The session has made temporary tables, so connecting anew (Azure SQL Database's database switch) loses them.
    @ObservationIgnored var madeTemporaryTables = false
    /// While the session holds table locks that beginning a transaction would release (MySQL's LOCK TABLES), what a
    /// manual commit's run says when it sends no begin because of them; nil when it holds none
    /// (`RelationalConsoleSupport.tableLocks(after:)`). A new, lost or dropped connection holds none.
    @ObservationIgnored var tableLocksNote: String?
    /// The language Query Code writes in.
    var queryCodeLanguage: String
    /// Settings' choices were taken (when the console opened, or once its connection knew its kind).
    @ObservationIgnored private var adoptedPreferences = false

    // MARK: Completions

    /// What completions read: the database's schemas, objects and routines, and columns as they're needed.
    @ObservationIgnored var completionCatalog = RelationalCompletionCatalog()
    @ObservationIgnored var loadingColumnSchemas: Set<String> = []
    @ObservationIgnored var loadedColumnSchemas: Set<String> = []
    @ObservationIgnored var catalogTask: Task<Void, Never>?
    /// The schemas a bare name is looked for in, as the console's connection resolves them.
    @ObservationIgnored var defaultSchemas: [String] = []
    /// Completions' catalog is being read.
    var isLoadingCompletions = false

    // MARK: Answers the self-test gives

    /// Asks for parameters' values (the sheet); the self-test answers instead. Nil means cancelled.
    @ObservationIgnored var parameterPrompt: (([String], [String: String?]) async -> [String: String?]?)?
    /// Asks for script variables' values; nil means cancelled.
    @ObservationIgnored var variablePrompt: (([String]) async -> [String: String]?)?
    /// Asks a yes-or-no question (title, message, action); the self-test answers instead.
    @ObservationIgnored var confirmPrompt: ((String, String, String) async -> Bool)?
    /// Asks for an included file the script names (its name, and the script's line); nil means cancelled.
    @ObservationIgnored var filePrompt: ((String, Int) async -> URL?)?
    /// Answers what to do with an open transaction instead of the alert.
    @ObservationIgnored var transactionPrompt: (() async -> TransactionChoice)?
    /// Answers Specify Values instead of the sheet: a value for each template parameter, by name; nil means cancelled.
    @ObservationIgnored var templatePrompt: (([RelationalTemplateParameter]) async -> [String: String]?)?

    /// The most trials Client Statistics keeps.
    static let trialLimit = 10
    /// The most messages a run keeps; the oldest go first.
    static let messageLimit = 5_000
    /// The most result sets a run keeps; later ones are counted in the messages only.
    static let resultLimit = 100

    init(connection: RelationalOpenConnection, database: String) {
        self.connection = connection
        databaseName = ScalarName(database)
        let preferences = Self.preferences(for: connection)
        layout = preferences.resultsAsText ? .text : .grid
        keepsGoingAfterErrors = preferences.continuesAfterError
        queryCodeLanguage = preferences.queryCodeLanguage
        adoptedPreferences = connection.consoleSupport != nil
        connect()
    }

    /// What Settings says about the kind's consoles (its defaults until the connection knows its kind), read as it's
    /// needed, so a change in Settings counts from the next run.
    var preferences: RelationalConsolePreferences { Self.preferences(for: connection) }

    static func preferences(for connection: RelationalOpenConnection) -> RelationalConsolePreferences {
        guard let support = connection.consoleSupport, let settings = connection.workspace?.app?.settings else { return RelationalConsolePreferences() }
        return support.consolePreferences(in: settings)
    }

    /// A console opened before its connection knew its kind (still connecting) takes Settings' choices once it does,
    /// unless it has run something already.
    private func adoptPreferences() {
        adoptedPreferences = true
        guard lastRun == nil, messages.isEmpty else { return }
        let preferences = preferences
        layout = preferences.resultsAsText ? .text : .grid
        keepsGoingAfterErrors = preferences.continuesAfterError
        if queryCodeLanguage.isEmpty { queryCodeLanguage = preferences.queryCodeLanguage }
    }

    /// The kind's own part, once connected.
    var support: (any RelationalConsoleSupport)? { connection.consoleSupport }

    /// Whether the console's kind of window offers one of the shared console commands, as its menu bar does, connected
    /// or not: the console's “…” menu leaves out what the menu bar hides (Run Batch, Check Syntax, Script Commands and
    /// Client Statistics in a MySQL window).
    func offers(_ action: Selector) -> Bool { Self.offers(action, in: connection.kind) }

    /// Whether consoles of a kind of database offer one of the shared console commands, as their window's menu bar does.
    static func offers(_ action: Selector, in kind: DatabaseKind) -> Bool {
        MenuBuilder.owners(of: action).contains(kind.windowKind)
    }

    /// The kind's SQL, once connected.
    var dialect: (any RelationalDialect)? { connection.dialect }

    var target: QueryTarget {
        QueryTarget(connectionID: connection.id, connectionName: connection.name, database: database)
    }

    var isBusy: Bool { activity != nil }
    var isRunning: Bool { activity == .running || activity == .checking }

    /// A transaction is open (or failed): closing the console would end it.
    var hasOpenTransaction: Bool { transactionStatus != .idle }

    // MARK: RelationalTabModel

    var tabArea: RelationalTabArea { .console }

    var tabTitle: String { fileURL.map { $0.deletingPathExtension().lastPathComponent } ?? "Console" }

    var tabSymbol: String { "terminal" }

    var switchesDatabases: Bool { true }

    func refresh() {
        loadCatalog()
    }

    func makeView(app: AppModel) -> AnyView {
        AnyView(RelationalConsoleView(model: self, app: app))
    }

    /// Closing a console with a transaction open asks whether to commit or roll it back first.
    func askBeforeClosing(over window: NSWindow?, then close: @escaping () -> Void) {
        guard hasOpenTransaction else { return close() }
        Task { [weak self] in
            guard let self else { return }
            let choice = await Self.askAboutTransactions(of: [self], ending: "Closing the tab", over: window)
            guard await Self.settle([self], choice) else { return }
            close()
        }
    }

    // MARK: The connection

    /// Opens the console's connection (again).
    func connect() {
        guard connectTask == nil, serverConnection == nil, !isClosed else { return }
        connectGeneration &+= 1
        let generation = connectGeneration
        connectionState = .connecting
        connectTask = Task { [weak self] in
            guard let self else { return nil }
            let opened = await self.open(generation: generation)
            if self.connectGeneration == generation { self.connectTask = nil }
            return opened
        }
    }

    /// The console's connection, opened first when it isn't (or was lost).
    func readyConnection() async -> (any RelationalConnection)? {
        if let serverConnection { return serverConnection }
        if connectTask == nil { connect() }
        return await connectTask?.value
    }

    private func open(generation: Int) async -> (any RelationalConnection)? {
        // A connection still connecting (a saved query opened on it) is waited for.
        for _ in 0..<600 {
            guard case .connecting = connection.state, !isClosed else { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let session = connection.session else {
            connectionState = .failed("“\(connection.name)” isn’t connected. Connect to it in the explorer, then run again.")
            return nil
        }
        if !adoptedPreferences { adoptPreferences() }
        let database = database
        do {
            let opened = try await session.openConnection(to: database)
            guard !isClosed, generation == connectGeneration else {
                await opened.close()
                return nil
            }
            serverConnection = opened
            tableLocksNote = nil
            processID = support?.processID(of: opened)
            processNote = support?.processNote(of: opened)
            if sessionOptions.isEmpty { sessionOptions = preferences.sessionOptions }
            if let support, !sessionOptions.isEmpty {
                do {
                    try await support.applySessionOptions(sessionOptions, on: opened)
                } catch {
                    note("The console’s session options couldn’t be set: \(OpenConnection.message(error))", isError: true)
                }
            }
            transactionStatus = await opened.transactionStatus
            defaultSchemas = await support?.defaultSchemas(on: opened) ?? []
            connectionState = .ready
            // A database chosen while the connection opened is moved to now.
            if !ScalarName.same(self.database, database) { await moveSession(to: self.database, from: database) }
            loadCatalog()
            return opened
        } catch {
            guard !isClosed, generation == connectGeneration else { return nil }
            let message = support?.connectionFailure(error) ?? OpenConnection.message(error)
            connectionState = .failed(message)
            if connection.noteFailure(error) { return nil }
            note("The console couldn’t connect to \(database): \(message)", isError: true)
            return nil
        }
    }

    /// Reconnect: the console's session starts over on a new connection, its options sent again, its temporary tables
    /// gone (a transaction open is committed or rolled back first, as asked).
    func reconnect() {
        guard !isBusy, !isClosed else { return }
        Task { [weak self] in
            guard let self else { return }
            if self.hasOpenTransaction {
                let choice = await Self.askAboutTransactions(of: [self], ending: "Reconnecting", over: self.hostWindow)
                guard await Self.settle([self], choice) else { return }
            }
            guard !self.isClosed, !self.isBusy else { return }
            await self.dropConnection()
            self.connect()
        }
    }

    /// Lets the connection go (closing it), so the next run opens another.
    private func dropConnection() async {
        let old = serverConnection
        serverConnection = nil
        connectTask?.cancel()
        connectTask = nil
        connectGeneration &+= 1
        processID = nil
        processNote = nil
        transactionStatus = .idle
        madeTemporaryTables = false
        tableLocksNote = nil
        if let old { await old.close() }
    }

    /// The connection went away (the server ended it, the network dropped): the next run opens another.
    func connectionLost(_ message: String) {
        serverConnection = nil
        tableLocksNote = nil
        processID = nil
        processNote = nil
        connectionState = .failed(message)
        if transactionStatus != .idle {
            note("The connection was lost, and its transaction with it: nothing in it was committed.", isError: true)
        }
        transactionStatus = .idle
    }

    // MARK: The database

    /// Moves the console to another database: on a server that switches databases, `USE` on the console's own session
    /// (its temporary tables, options and transaction stay); otherwise (Azure SQL Database) a new connection to it,
    /// after a warning when a transaction or temporary tables would be lost. The header follows at once.
    func switchDatabase(to name: String) {
        guard !ScalarName.same(name, database), !isClosed else { return }
        let previous = database
        database = name
        problem = nil
        resetCompletions()
        guard connectionState == .ready, serverConnection != nil else { return }
        Task { [weak self] in await self?.moveSession(to: name, from: previous) }
    }

    /// Moves the session from one database to another (the console's `database` already says the new one).
    private func moveSession(to name: String, from previous: String) async {
        while isBusy, !isClosed { try? await Task.sleep(for: .milliseconds(50)) }
        guard !isClosed, ScalarName.same(database, name) else { return }
        if let statement = support?.useDatabaseStatement(name, server: connection.session) {
            guard let serverConnection else { return }
            activity = .working
            let moved = await runControl(statement, on: serverConnection)
            activity = nil
            if !moved, ScalarName.same(database, name) {
                database = previous
                resetCompletions()
                loadCatalog()
            } else {
                loadCatalog()
            }
            return
        }
        // Without USE, a connection to the other database replaces this one.
        if hasOpenTransaction || madeTemporaryTables {
            let lost = [hasOpenTransaction ? "its open transaction" : nil, madeTemporaryTables ? "its temporary tables" : nil].compactMap { $0 }
            let goOn = await confirm("Switch to “\(name)”?",
                                     "Switching connects anew to “\(name)”, so the console’s session loses \(lost.joined(separator: " and ")): "
                                        + "nothing in an open transaction is committed.",
                                     action: "Switch")
            guard goOn, !isClosed else {
                if ScalarName.same(database, name) {
                    database = previous
                    resetCompletions()
                    loadCatalog()
                }
                return
            }
        }
        await dropConnection()
        connect()
    }

    /// The run moved the session to another database (`USE` in the script).
    func followDatabase(_ name: String) {
        guard !ScalarName.same(name, database) else { return }
        database = name
        resetCompletions()
        loadCatalog()
    }

    // MARK: Transactions

    /// Auto-commit on or off. Turning it on with a transaction open asks whether to commit or roll it back first.
    func setAutoCommit(_ on: Bool) {
        guard on != isAutoCommit else { return }
        guard on, hasOpenTransaction else {
            isAutoCommit = on
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let choice = await Self.askAboutTransactions(of: [self], ending: "Turning auto-commit on", over: self.hostWindow)
            guard await Self.settle([self], choice) else { return }
            self.isAutoCommit = true
        }
    }

    /// Commit (⌥⌘↩).
    func commit() {
        guard let verbs = dialect?.transactionVerbs else { return }
        endTransaction(verbs.commit)
    }

    /// Roll Back (⌥⌘.).
    func rollBack() {
        guard let verbs = dialect?.transactionVerbs else { return }
        endTransaction(verbs.rollback)
    }

    private func endTransaction(_ sql: String) {
        guard !isBusy, let serverConnection else { return }
        activity = .working
        runTask = Task { [weak self] in
            guard let self else { return }
            await self.runControl(sql, on: serverConnection)
            self.activity = nil
        }
    }

    /// Commits or rolls back now, for closing; false when it didn't end the transaction (a commit failed). A nested
    /// transaction is committed level by level.
    func finishTransaction(committing: Bool) async -> Bool {
        guard hasOpenTransaction, let serverConnection, let verbs = dialect?.transactionVerbs else { return true }
        if isBusy {
            stop()
            await runTask?.value
        }
        activity = .working
        defer { activity = nil }
        if committing, transactionStatus == .inTransaction {
            for _ in 0..<32 where transactionStatus == .inTransaction {
                guard await runControl(verbs.commit, on: serverConnection) else { return false }
            }
            return transactionStatus == .idle
        }
        await runControl(verbs.rollback, on: serverConnection)
        return transactionStatus == .idle
    }

    /// Runs a statement of PuggleDB's own (BEGIN, COMMIT, ROLLBACK, USE): the transaction's state follows it, and its
    /// errors go to the messages. False when it failed.
    @discardableResult
    func runControl(_ sql: String, on serverConnection: any RelationalConnection) async -> Bool {
        var failed = false
        do {
            // Not to be stopped by Stop: a rollback must finish.
            let events = serverConnection.run(sql, parameters: [], options: RelationalExecuteOptions())
            for try await event in events {
                switch event {
                case .message(let message) where message.isError:
                    failed = true
                    addServerMessage(message, place: RelationalConsoleMessagePlace(batchStartLine: 1))
                case .transactionStatus(let status):
                    transactionStatus = status
                case .databaseChanged(let name):
                    followDatabase(name)
                default:
                    break
                }
            }
        } catch {
            failed = true
            note(OpenConnection.message(error), isError: true)
            if case DatabaseError.connection(let message) = error { connectionLost(message) }
        }
        if self.serverConnection === serverConnection { transactionStatus = await serverConnection.transactionStatus }
        if failed { pane = layout == .text ? .text : .messages }
        return !failed
    }

    // MARK: Closing

    /// Stops what's running and ends the console's connection, as its tab closes. The server rolls back a transaction
    /// left open.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        let wasBusy = isBusy
        resumeFetch(fetchingAll: false)
        endSnippetSession()
        signatureTask?.cancel()
        runTask?.cancel()
        catalogTask?.cancel()
        connectTask?.cancel()
        for result in results { result.grid.forgetUndo() }
        let serverConnection = serverConnection
        self.serverConnection = nil
        tableLocksNote = nil
        guard let serverConnection else { return }
        Task {
            if wasBusy { await serverConnection.cancel() }
            await serverConnection.close()
        }
    }

    /// Asks what to do with the transactions these consoles have open before `ending` ("Closing the tab") ends them.
    static func askAboutTransactions(of consoles: [RelationalConsoleModel], ending: String, over window: NSWindow?) async -> TransactionChoice {
        let open = consoles.filter(\.hasOpenTransaction)
        guard !open.isEmpty else { return .rollBack }
        if let prompt = open.first?.transactionPrompt { return await prompt() }
        let failed = open.allSatisfy { $0.transactionStatus == .failed }
        let alert = NSAlert()
        if open.count == 1, let console = open.first {
            alert.messageText = failed ? "The console’s transaction on \(console.database) failed, and can only be rolled back."
                : "The console on \(console.database) has a transaction open."
            alert.informativeText = failed
                ? "\(ending) rolls it back, which is all a failed transaction can do."
                : "\(ending) rolls it back, and its changes are lost. Commit them first to keep them."
        } else {
            alert.messageText = "\(open.count) consoles have transactions open."
            alert.informativeText = failed
                ? "\(ending) rolls them back, which is all a failed transaction can do."
                : "\(ending) rolls them back, and their changes are lost. Commit them first to keep them. A transaction that failed is rolled back either way."
        }
        alert.alertStyle = .warning
        var choices: [TransactionChoice] = []
        if !failed {
            alert.addButton(withTitle: "Commit")
            choices.append(.commit)
        }
        let rollBack = alert.addButton(withTitle: "Roll Back")
        rollBack.hasDestructiveAction = true
        choices.append(.rollBack)
        alert.addButton(withTitle: "Cancel")
        choices.append(.cancel)
        let response: NSApplication.ModalResponse
        if let window {
            response = await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            }
        } else {
            response = alert.runModal()
        }
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return choices.indices.contains(index) ? choices[index] : .cancel
    }

    /// Carries out the choice on each console with a transaction open; false when it was Cancel, or a commit failed
    /// (its console says why, and nothing closes).
    static func settle(_ consoles: [RelationalConsoleModel], _ choice: TransactionChoice) async -> Bool {
        guard choice != .cancel else { return false }
        for console in consoles where console.hasOpenTransaction {
            guard await console.finishTransaction(committing: choice == .commit) else {
                console.pane = console.layout == .text ? .text : .messages
                return false
            }
        }
        return true
    }

    // MARK: Output

    /// Empties the messages and results for a new run.
    func clearOutput() {
        for result in results { result.grid.forgetUndo() }
        messages = []
        results = []
        transcript = []
        fetchesAll = []
        shownErrorIndex = nil
        outputRevision &+= 1
        if case .result = pane { pane = .messages }
    }

    /// Adds a message to the messages (and the transcript), the oldest going past `messageLimit`.
    func add(_ message: RelationalConsoleMessage) {
        messages.append(message)
        transcript.append(.message(message.id))
        if messages.count > Self.messageLimit {
            let dropped = messages.prefix(messages.count - Self.messageLimit).map(\.id)
            messages.removeFirst(dropped.count)
            let gone = Set(dropped)
            transcript.removeAll { if case .message(let id) = $0 { gone.contains(id) } else { false } }
        }
        outputRevision &+= 1
    }

    /// A note from PuggleDB (in red for an error).
    func note(_ text: String, isError: Bool = false) {
        add(RelationalConsoleMessage(kind: isError ? .error : .note, text: text))
    }

    /// A server's message, in the kind's own form; false when the kind leaves it out.
    @discardableResult
    func addServerMessage(_ message: RelationalMessage, place: RelationalConsoleMessagePlace) -> Bool {
        let described: (header: String?, text: String)?
        if let support {
            described = support.describe(message, place: place)
        } else {
            described = (message.isError ? "Error \(message.code)" : nil, message.message)
        }
        guard let described else { return false }
        let kind: RelationalConsoleMessage.Kind = message.isError ? .error : .text
        add(RelationalConsoleMessage(kind: kind, header: described.header, text: described.text, line: described.header == nil ? nil : place.scriptLine))
        return true
    }

    /// Adds a result set, which the transcript places where it came.
    func add(_ result: RelationalConsoleResult) {
        results.append(result)
        transcript.append(.result(result.id))
        outputRevision &+= 1
    }

    /// Notes that output changed (rows came), so the views follow.
    func outputChanged() {
        outputRevision &+= 1
    }

    /// Sets when the run started and how it went.
    func runStarted() {
        runStartedAt = Date()
        lastRun = nil
    }

    func runFinished(_ summary: RelationalConsoleRunSummary) {
        runStartedAt = nil
        lastRun = summary
    }

    /// Keeps a trial of client statistics, dropping the oldest past `trialLimit`.
    func addTrial(_ counters: RelationalClientCounters) {
        trialNumber += 1
        trials.append(RelationalConsoleTrial(number: trialNumber, time: Date(), counters: counters))
        if trials.count > Self.trialLimit { trials.removeFirst(trials.count - Self.trialLimit) }
    }

    /// Query ▸ Reset Client Statistics: the trials and their average start over.
    func resetClientStatistics() {
        trials = []
        trialNumber = 0
    }

    // MARK: Stopping

    /// Stop (⌘.): the server is asked to stop the batch (an attention); the run ends once it has, saying it was
    /// canceled, and no batch after it runs. What the batch changed in a transaction is rolled back by the server first,
    /// which can take a while.
    func stop() {
        guard isBusy, !isStopping else { return }
        isStopping = true
        resumeFetch(fetchingAll: false)
        if let serverConnection {
            Task { await serverConnection.cancel() }
        }
    }

    /// The run ended: Stop no longer applies.
    func stopFinished() {
        isStopping = false
    }

    /// Answers the Fetch All / Stop question: fetch every row, or stop the run.
    func resumeFetch(fetchingAll: Bool) {
        guard let continuation = fetchContinuation else { return }
        fetchContinuation = nil
        if fetchingAll, let pause = fetchPause { fetchesAll.insert(pause.result) }
        fetchPause = nil
        continuation.resume(returning: fetchingAll)
    }

    // MARK: Saving

    func markSaved(as id: UUID) {
        savedQueryID = id
        hasChanges = false
    }

    /// Notes that the script was written to (or read from) its file.
    func markWritten(to url: URL) {
        fileURL = url
        hasChanges = false
    }

    // MARK: Asking

    /// Asks a question over the window (the self-test answers instead).
    func confirm(_ title: String, _ message: String, action: String, destructive: Bool = false) async -> Bool {
        if let confirmPrompt { return await confirmPrompt(title, message, action) }
        return await ask(title, message, action: action, destructive: destructive, over: hostWindow)
    }
}

extension RelationalConsoleModel: Hashable {
    nonisolated static func == (lhs: RelationalConsoleModel, rhs: RelationalConsoleModel) -> Bool { lhs === rhs }

    nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }
}

extension RelationalConsoleModel: RelationalEditorModel {
    var editorSyntax: any RelationalSyntax { dialect ?? RelationalConsolePlainSyntax.shared }
}
