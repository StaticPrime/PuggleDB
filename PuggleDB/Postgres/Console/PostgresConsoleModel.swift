import AppKit
import Observation
import PuggleDBKit

/// A SQL console on a PostgreSQL database: a script in an editor, run a statement (or all of them) at a time on a
/// connection of the console's own, so its transaction, search path and session settings stay with it until the tab
/// closes. Output logs what ran, in order; each statement that returned rows gets a result tab; EXPLAIN's plan and
/// Query Code have panes of their own.
///
/// - Auto-commit is on at first: each statement commits by itself. Switched to manual, BEGIN goes before the first
///   statement, and the transaction stays open until Commit or Roll Back.
/// - A statement brings the first page of its rows (Settings' page size). Load More runs a query again for the next
///   page, skipping the rows already shown; a statement that changes data can't be run again, so it brings every row
///   at once.
/// - `$1` and `:name` parameters are asked for before anything is sent, and sent apart from the SQL; `:"name"` is
///   written in as a quoted name.
/// - A read-only connection's console refuses statements that change data before they're sent.
@Observable
final class PostgresConsoleModel {
    /// The console's own connection to its database.
    enum ConnectionState: Equatable {
        case connecting
        case ready
        /// It couldn't be opened, or it was lost: why. The next run opens it again.
        case failed(String)
    }

    /// What the console is busy with: one thing at a time.
    enum Activity: Equatable {
        case running
        case explaining
        case loadingMore
        /// Committing, rolling back, setting the search path, changing databases.
        case working
    }

    /// The panes under the editor.
    enum Pane: Hashable {
        case output
        case result(UUID)
        case plan
        case queryCode
    }

    /// Where the last statement went wrong: the message, and the place in the script to underline.
    struct Problem: Equatable {
        var message: String
        var range: NSRange?
    }

    /// What closing a console (or a window, or PuggleDB) does with a transaction left open.
    enum TransactionChoice {
        case commit, rollBack, cancel
    }

    let connection: PostgresOpenConnection
    @ObservationIgnored private(set) weak var workspace: PostgresWorkspaceModel?
    @ObservationIgnored let settings: AppSettings
    @ObservationIgnored let queries: QueryLibraryModel

    /// The database the console's connection is to; the header's chooser changes it.
    private(set) var database: String {
        get { databaseName.text }
        set { databaseName = ScalarName(newValue) }
    }
    /// `database` by its name's scalars, so that a move to the other of two names that differ only in how an accent is
    /// written (PostgreSQL keeps both) is a change those watching it see.
    private var databaseName: ScalarName
    var script: String {
        didSet {
            guard script != oldValue else { return }
            hasChanges = true
            scriptRevision &+= 1
        }
    }
    /// Where the editor's caret or selection is: Run runs the statement there (or the selection), and Query Code
    /// writes it out.
    var editorSelection = NSRange(location: 0, length: 0)
    @ObservationIgnored private(set) var scriptRevision = 0
    private(set) var connectionState: ConnectionState = .connecting
    /// The schemas the search path finds, in order (`$user` and schemas that aren't there left out), and the
    /// setting as written.
    private(set) var searchPath: [String] {
        get { searchPathNames.map(\.text) }
        set { searchPathNames = newValue.map { ScalarName($0) } }
    }
    private(set) var searchPathSetting: String {
        get { searchPathSettingText.text }
        set { searchPathSettingText = ScalarName(newValue) }
    }
    /// `searchPath` and `searchPathSetting` by their names' scalars: a SET to a schema whose name differs only in how
    /// an accent is written from the one first in the path is a change, so the header shows the new one.
    private var searchPathNames: [ScalarName] = []
    private var searchPathSettingText = ScalarName("")
    /// The database's schemas, for the schema chooser (system ones left out when the connection hides them).
    var schemas: [String] = []
    /// Auto-commit (each statement commits by itself) or manual (BEGIN first, then Commit or Roll Back).
    private(set) var isAutoCommit = true
    /// Where the console's transaction stands, after the last statement.
    var transactionStatus: PGTransactionStatus = .idle
    var activity: Activity?
    private(set) var log: [PostgresLogEntry] = []
    /// The last run's results, a tab each.
    var results: [PostgresConsoleResult] = []
    var pane: Pane = .output
    var problem: Problem?
    /// The plan Explain last showed.
    var plan: PostgresPlanState?
    /// The saved query the script was opened from or saved as, so Save updates it.
    var savedQueryID: UUID?
    private(set) var hasChanges = false
    /// The values last given for parameters, by "$1", ":name" and ":\"name\"" (nil for NULL), to start from next time.
    @ObservationIgnored var parameterValues: [String: String?] = [:]
    /// Asks for parameters' values (the sheet); the self-test answers instead. Nil means cancelled.
    @ObservationIgnored var parameterPrompt: ((PostgresParameterRequest, [String: String?]) async -> [String: String?]?)?
    /// Called once columns asked for by completions have loaded, with the cursor they were asked for at, to ask again.
    @ObservationIgnored var onCompletionsReady: ((Int) -> Void)?
    /// The editor, for changes that should be undoable (Format, Comment).
    @ObservationIgnored weak var editor: PostgresSQLTextView?
    /// The editor's own Undo and Redo. The editor is made again each time its tab is shown, so its actions are
    /// cleared when it goes (they'd point at the old text view).
    @ObservationIgnored let editorUndoManager = UndoManager()

    @ObservationIgnored var serverConnection: (any PostgresConnection)?
    @ObservationIgnored private var connectTask: Task<(any PostgresConnection)?, Never>?
    @ObservationIgnored private var connectGeneration = 0
    @ObservationIgnored var runTask: Task<Void, Never>?
    @ObservationIgnored let inbox = PostgresNoticeInbox()
    /// The Output entry of the statement running now, which notices go to.
    @ObservationIgnored var runningEntryID: UUID?
    @ObservationIgnored private(set) var isClosed = false
    /// What completions read: the database's schemas, tables, views and functions, and columns as they're needed.
    @ObservationIgnored var completionCatalog = PostgresSQL.CompletionCatalog()
    /// The schemas whose columns are being read or have been read, and those whose columns have been read, scalar by
    /// scalar.
    @ObservationIgnored var loadingColumns: Set<ScalarName> = []
    @ObservationIgnored var loadedColumns: Set<ScalarName> = []
    @ObservationIgnored var catalogTask: Task<Void, Never>?
    /// Output has said this run reached `resultLimit`.
    @ObservationIgnored var isNotingResultLimit = false
    /// The longest Output gets, in entries; the oldest go first.
    static let logLimit = 2_000
    /// The most result tabs a run opens; later statements' rows are left out (Output still logs them).
    static let resultLimit = 50

    init(connection: PostgresOpenConnection, workspace: PostgresWorkspaceModel, database: String, script: String) {
        self.connection = connection
        self.workspace = workspace
        databaseName = ScalarName(database)
        self.script = script
        settings = workspace.app.settings
        queries = workspace.app.queries
        connect()
    }

    var hostWindow: NSWindow? { workspace?.hostWindow }

    var target: QueryTarget {
        QueryTarget(connectionID: connection.id, connectionName: connection.name, database: database)
    }

    var isBusy: Bool { activity != nil }
    var isRunning: Bool { activity == .running }

    /// The first schema of the search path: where unqualified names are made and looked for first.
    var currentSchema: String? { searchPath.first }

    /// Rows a statement brings at first, and Load More after: Settings' page size.
    var pageSize: Int { max(settings.pageSize, 1) }

    /// A transaction is open (or failed): closing the console would end it.
    var hasOpenTransaction: Bool { transactionStatus != .idle }

    // MARK: The connection

    /// Opens the console's connection (again).
    func connect() {
        guard connectTask == nil, serverConnection == nil, !isClosed else { return }
        connectGeneration &+= 1
        let generation = connectGeneration
        connectTask = Task { [weak self] in
            guard let self else { return nil }
            let opened = await self.open()
            // A database change may have started another one meanwhile.
            if self.connectGeneration == generation { self.connectTask = nil }
            return opened
        }
    }

    /// The console's connection, opened first when it isn't (or was lost).
    func readyConnection() async -> (any PostgresConnection)? {
        if let serverConnection { return serverConnection }
        if connectTask == nil { connect() }
        return await connectTask?.value
    }

    private func open() async -> (any PostgresConnection)? {
        guard let session = connection.session else {
            connectionState = .failed("“\(connection.name)” isn’t connected. Connect to it in the sidebar, then run again.")
            return nil
        }
        connectionState = .connecting
        let database = database
        do {
            let opened = try await session.openConnection(to: database)
            guard !isClosed, ScalarName.same(database, self.database) else {
                await opened.close()
                return nil
            }
            await opened.setNoticeHandler(Self.noticeHandler(inbox: inbox) { [weak self] in
                Task { @MainActor in self?.deliverNotices() }
            })
            await opened.setNotificationHandler(Self.notificationHandler(inbox: inbox) { [weak self] in
                Task { @MainActor in self?.deliverNotices() }
            })
            serverConnection = opened
            connectionState = .ready
            transactionStatus = await opened.transactionStatus
            let version = connection.session.map { "PostgreSQL \($0.serverVersion.short), " } ?? ""
            appendNote("Connected to \(database) on “\(connection.name)”: \(version)server process \(opened.processID).")
            await refreshSearchPath()
            loadCatalog()
            return opened
        } catch {
            guard !isClosed, ScalarName.same(database, self.database) else { return nil }
            let message = OpenConnection.message(error)
            connectionState = .failed(message)
            appendNote("The console couldn’t connect to \(database): \(message)", isError: true)
            return nil
        }
    }

    /// The notice handler, made outside the main actor: the connection's reader calls it.
    nonisolated private static func noticeHandler(inbox: PostgresNoticeInbox, wake: @escaping @Sendable () -> Void) -> @Sendable (PGNotice) -> Void {
        { notice in
            inbox.add(notice)
            wake()
        }
    }

    nonisolated private static func notificationHandler(inbox: PostgresNoticeInbox,
                                                        wake: @escaping @Sendable () -> Void) -> @Sendable (PGNotification) -> Void {
        { notification in
            inbox.add(notification)
            wake()
        }
    }

    /// Reconnect: the console's session starts over on a new connection, its settings, temporary tables and prepared
    /// statements gone (a transaction open is committed or rolled back first, as asked).
    func reconnect() {
        guard !isBusy, !isClosed else { return }
        Task { [weak self] in
            guard let self else { return }
            if self.hasOpenTransaction {
                let choice = await Self.ask(about: [self], ending: "Reconnecting", over: self.hostWindow)
                guard await Self.settle([self], choice) else { return }
            }
            guard !self.isClosed, !self.isBusy else { return }
            let old = self.serverConnection
            self.serverConnection = nil
            self.connectTask?.cancel()
            self.connectTask = nil
            self.transactionStatus = .idle
            self.appendNote("Reconnecting: the console’s session starts over.")
            // The old connection gone from the server first, so a role at its connection limit has room for the new one.
            self.connectionState = .connecting
            if let old { await old.closeAndWaitForServer() }
            self.connect()
        }
    }

    /// The connection went away (the server ended it, the network dropped): the next run opens another.
    func connectionLost(_ message: String) {
        serverConnection = nil
        connectionState = .failed(message)
        if transactionStatus != .idle {
            appendNote("The connection was lost, and its transaction with it: nothing in it was committed.", isError: true)
        }
        transactionStatus = .idle
    }

    // MARK: The search path and the database

    /// Reads the search path again: the setting, and the schemas it finds.
    func refreshSearchPath() async {
        guard let serverConnection, transactionStatus != .failed else { return }
        let sql = "SELECT pg_catalog.current_setting('search_path'), pg_catalog.current_schemas(false)::text"
        guard let row = (try? await serverConnection.query(sql))?.rows.first, row.count == 2 else { return }
        searchPathSetting = row[0] ?? ""
        searchPath = row[1].flatMap { PGValues.arrayElements($0) }?.compactMap { $0 } ?? []
        transactionStatus = await serverConnection.transactionStatus
    }

    /// Makes `schema` the first the search path looks in, with `public` after it so what's there is still found; nil
    /// goes back to the connection's own search path.
    func setSchema(_ schema: String?) {
        guard !isBusy else { return }
        let sql: String
        if let schema {
            let others = schema != "public" && schemas.contains("public") ? ", public" : ""
            sql = "SET search_path TO " + PostgresSQL.quoteIdentifier(schema) + others
        } else {
            sql = "RESET search_path"
        }
        activity = .working
        runTask = Task { [weak self] in
            guard let self else { return }
            if let connection = await self.readyConnection() {
                await self.runControl(sql, on: connection)
                await self.refreshSearchPath()
            }
            self.activity = nil
        }
    }

    /// Opens the console on another database: a connection to it replaces this one. A transaction open here is
    /// committed or rolled back first, as asked.
    func switchDatabase(to name: String) {
        guard !ScalarName.same(name, database), !isBusy else { return }
        Task { [weak self] in
            guard let self else { return }
            if self.hasOpenTransaction {
                let choice = await Self.ask(about: [self], ending: "Changing the database", over: self.hostWindow)
                guard await Self.settle([self], choice) else { return }
            }
            guard !self.isClosed, !self.isBusy else { return }
            let old = self.serverConnection
            self.serverConnection = nil
            self.connectTask?.cancel()
            self.connectTask = nil
            // The new database first: a connection still opening to the old one closes itself when it sees it.
            self.database = name
            self.transactionStatus = .idle
            self.searchPath = []
            self.searchPathSetting = ""
            self.schemas = []
            self.catalogTask?.cancel()
            self.completionCatalog = PostgresSQL.CompletionCatalog()
            self.loadingColumns = []
            self.loadedColumns = []
            self.problem = nil
            // The old connection gone from the server first, so a role at its connection limit has room for the new one.
            self.connectionState = .connecting
            if let old { await old.closeAndWaitForServer() }
            self.connect()
        }
    }

    // MARK: Transactions

    /// Auto-commit on or off. Turning it on with a transaction open asks whether to commit or roll it back first.
    func setAutoCommit(_ on: Bool) {
        guard on != isAutoCommit else { return }
        guard on, hasOpenTransaction else {
            isAutoCommit = on
            if !on { appendNote("Manual commit: statements run in a transaction, started before the first one, until Commit or Roll Back.") }
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let choice = await Self.ask(about: [self], ending: "Turning auto-commit on", over: self.hostWindow)
            guard await Self.settle([self], choice) else { return }
            self.isAutoCommit = true
        }
    }

    func commit() {
        endTransaction("COMMIT")
    }

    func rollBack() {
        endTransaction("ROLLBACK")
    }

    private func endTransaction(_ sql: String) {
        guard !isBusy, let serverConnection else { return }
        activity = .working
        runTask = Task { [weak self] in
            guard let self else { return }
            await self.runControl(sql, on: serverConnection)
            await self.afterStatements([sql])
            self.activity = nil
        }
    }

    /// Commits or rolls back now, for closing; false when the commit failed (a deferred constraint, say).
    func finishTransaction(committing: Bool) async -> Bool {
        guard hasOpenTransaction, let serverConnection else { return true }
        if isBusy {
            runTask?.cancel()
            await runTask?.value
        }
        activity = .working
        defer { activity = nil }
        let committed = await runControl(committing && transactionStatus == .inTransaction ? "COMMIT" : "ROLLBACK", on: serverConnection)
        return committed && transactionStatus == .idle
    }

    /// Runs a statement of PuggleDB's own (BEGIN, COMMIT, ROLLBACK, SET search_path), logged like the script's. A
    /// cancelled task doesn't stop it.
    @discardableResult
    func runControl(_ sql: String, on serverConnection: any PostgresConnection) async -> Bool {
        let entryID = beginEntry(sql, line: nil)
        let clock = ContinuousClock()
        let start = clock.now
        let outcome = await Task { () -> Result<[PGResult], any Error> in
            do {
                return .success(try await serverConnection.execute(sql, parameters: []))
            } catch {
                return .failure(error)
            }
        }.value
        let elapsed = start.duration(to: clock.now)
        transactionStatus = await serverConnection.transactionStatus
        switch outcome {
        case .success(let results):
            let tag = results.map(\.commandTag).filter { !$0.isEmpty }.joined(separator: ", ")
            finishEntry(entryID, .succeeded(tag.isEmpty ? "Done" : tag), duration: elapsed)
            if sql == "COMMIT", tag == "ROLLBACK" {
                appendNote("The transaction had failed, so it was rolled back rather than committed.", isError: true)
            }
            return true
        case .failure(let error):
            fail(entryID, error, statement: nil, start: nil, duration: elapsed)
            return false
        }
    }

    // MARK: Closing

    /// Stops what's running and ends the console's connection, as its tab closes. The server rolls back a
    /// transaction left open.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        let wasBusy = isBusy
        runTask?.cancel()
        catalogTask?.cancel()
        connectTask?.cancel()
        let serverConnection = serverConnection
        self.serverConnection = nil
        for result in results { result.isLoadingMore = false }
        guard let serverConnection else { return }
        Task {
            if wasBusy { await serverConnection.cancel() }
            await serverConnection.close()
        }
    }

    /// Asks what to do with the transactions these consoles have open before `ending` ("Closing the tab") ends them.
    static func ask(about consoles: [PostgresConsoleModel], ending: String, over window: NSWindow?) async -> TransactionChoice {
        let open = consoles.filter(\.hasOpenTransaction)
        guard !open.isEmpty else { return .rollBack }
        let failed = open.allSatisfy { $0.transactionStatus == .failed }
        let alert = NSAlert()
        if open.count == 1, let console = open.first {
            alert.messageText = failed ? "The console’s transaction on \(console.database) failed."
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
    static func settle(_ consoles: [PostgresConsoleModel], _ choice: TransactionChoice) async -> Bool {
        guard choice != .cancel else { return false }
        for console in consoles where console.hasOpenTransaction {
            guard await console.finishTransaction(committing: choice == .commit) else {
                console.pane = .output
                return false
            }
        }
        return true
    }

    // MARK: Output

    /// Adds a statement's entry, running, and returns its ID.
    func beginEntry(_ statement: String, line: Int?) -> UUID {
        let entry = PostgresLogEntry(time: Date(), text: PostgresConsoleText.firstLine(of: statement), line: line, status: .running)
        append(entry)
        runningEntryID = entry.id
        return entry.id
    }

    /// Sets how a statement ended, with the notices it raised.
    func finishEntry(_ id: UUID, _ status: PostgresLogEntry.Status, duration: Duration?, resultTitles: [String] = []) {
        deliverNotices()
        if runningEntryID == id { runningEntryID = nil }
        updateEntry(id) { entry in
            entry.status = status
            entry.duration = duration
            entry.resultTitles = resultTitles
        }
    }

    /// Ends a statement's entry with its error: a PostgreSQL error with its place (underlined in the script when the
    /// statement came from it), a lost connection, or Stop.
    func fail(_ id: UUID, _ error: any Error, statement: String?, start: Int?, duration: Duration) {
        if error is CancellationError || Task.isCancelled && (error as? PGError)?.code == "57014" {
            finishEntry(id, .stopped, duration: duration)
            return
        }
        if let error = error as? PGError {
            let worded = PostgresConsoleText.failure(error, statement: statement, statementStart: start, script: start == nil ? nil : script)
            finishEntry(id, .failed(worded.failure), duration: duration)
            var message = worded.failure.message
            if let place = worded.failure.details.first, worded.range != nil { message = place + ": " + message }
            if let hint = error.notice.hint { message += " (Hint: " + hint + ")" }
            problem = Problem(message: message, range: worded.range)
            return
        }
        let message = OpenConnection.message(error)
        finishEntry(id, .failed(PostgresStatementFailure(message: message)), duration: duration)
        if case DatabaseError.connection = error { connectionLost(message) }
    }

    /// A note from PuggleDB (in red for an error), unless it's the one just before it again.
    func appendNote(_ text: String, isError: Bool = false) {
        let status: PostgresLogEntry.Status = isError ? .failed(PostgresStatementFailure(message: text)) : .note
        let entry = PostgresLogEntry(time: Date(), text: isError ? "" : text, status: status)
        if let last = log.last, last.line == nil, last.text == entry.text, last.status == entry.status, last.notices.isEmpty { return }
        append(entry)
    }

    private func append(_ entry: PostgresLogEntry) {
        log.append(entry)
        if log.count > Self.logLimit { log.removeFirst(log.count - Self.logLimit) }
    }

    func updateEntry(_ id: UUID, _ change: (inout PostgresLogEntry) -> Void) {
        guard let index = log.lastIndex(where: { $0.id == id }) else { return }
        change(&log[index])
        log[index].revision &+= 1
    }

    /// Takes the notices and notifications the connection heard: a running statement's go with it, others get
    /// entries of their own.
    func deliverNotices() {
        let (notices, notifications) = inbox.take()
        if !notices.isEmpty {
            if let id = runningEntryID, log.last(where: { $0.id == id }) != nil {
                updateEntry(id) { entry in
                    let room = max(PostgresLogEntry.noticeLimit - entry.notices.count, 0)
                    entry.notices += notices.prefix(room)
                    entry.droppedNotices += max(notices.count - room, 0)
                }
            } else {
                for notice in notices.prefix(PostgresLogEntry.noticeLimit) {
                    append(PostgresLogEntry(time: Date(), text: "", status: .note, notices: [notice]))
                }
            }
        }
        for notification in notifications {
            let payload = notification.payload.isEmpty ? "" : ": “\(notification.payload)”"
            appendNote("Notification on “\(notification.channel)” from server process \(notification.processID)\(payload)")
        }
    }

    func clearOutput() {
        log.removeAll { $0.id != runningEntryID }
    }

    // MARK: Saving

    func markSaved(as id: UUID) {
        savedQueryID = id
        hasChanges = false
    }
}

extension PostgresConsoleModel: Hashable {
    nonisolated static func == (lhs: PostgresConsoleModel, rhs: PostgresConsoleModel) -> Bool { lhs === rhs }

    nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }
}
