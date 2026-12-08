import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A PartiQL console on a DynamoDB connection: a script in an editor, run a statement (or all of them, or several as one
/// batch or one transaction) at a time. Output logs what ran, in order; each SELECT (and each statement that returned
/// items) gets a result tab, shown as a grid or as JSON; Query Code writes the statement at the cursor as a program.
///
/// - A SELECT reads a page of items (Settings' page size); Load More sends the same statement and parameters with the
///   page's NextToken for the next one. A SELECT that reads a whole table or index says so before it runs and in Output.
/// - `?` parameters are asked for before anything is sent, and sent apart from the statement.
/// - Statements that change data are reviewed first, in a sheet that shows exactly what runs; a read-only connection's
///   console refuses them before they're sent.
/// - PartiQL always goes to DynamoDB's own endpoint, even on a DAX connection: DAX doesn't run it.
@Observable
final class DynamoDBConsoleModel: DynamoDBTabModel, RelationalEditorModel {
    /// What the console is busy with: one thing at a time.
    enum Activity: Equatable {
        case running
        case loadingMore
    }

    /// The panes under the editor.
    enum Pane: Hashable {
        case output
        case result(UUID)
        case queryCode
    }

    /// How a run's statements are sent: each with ExecuteStatement, all together with BatchExecuteStatement, or as one
    /// transaction with ExecuteTransaction.
    enum RunMode: Equatable {
        case each
        case batch
        case transaction
    }

    /// Where the last statement went wrong: the message, and the place in the script to underline.
    struct Problem: Equatable {
        var message: String
        var range: NSRange?
    }

    let connection: DynamoDBOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    @ObservationIgnored private(set) weak var workspace: DynamoDBWorkspaceModel?
    @ObservationIgnored let settings: AppSettings
    @ObservationIgnored let queries: QueryLibraryModel
    /// The table the console was opened on, if any: the tab names it, and a new console starts with a SELECT from it.
    let table: String?

    var script: String {
        didSet {
            guard script != oldValue else { return }
            hasChanges = true
            scriptRevision &+= 1
        }
    }
    /// Where the editor's caret or selection is: Run runs the statement there (or the selection's statements), and Query
    /// Code writes it out.
    var editorSelection = NSRange(location: 0, length: 0)
    var editorProblemRange: NSRange?
    @ObservationIgnored weak var editor: RelationalSQLTextView?
    @ObservationIgnored let editorUndoManager = UndoManager()
    @ObservationIgnored var onCompletionsReady: ((Int) -> Void)?
    @ObservationIgnored private(set) var scriptRevision = 0

    var activity: Activity?
    private(set) var log: [DynamoDBConsoleLogEntry] = []
    /// The last run's results, a tab each.
    var results: [DynamoDBConsoleResult] = []
    var pane: Pane = .output
    var problem: Problem? {
        didSet { editorProblemRange = problem?.range }
    }
    /// The saved query the script was opened from or saved as, so Save updates it.
    var savedQueryID: UUID?
    private(set) var hasChanges = false
    /// The values last given for parameters, by `DynamoDBParameterSlot.key` (nil for NULL), to start from next time.
    @ObservationIgnored var parameterValues: [String: String?] = [:]
    /// Asks for parameters' values (the sheet); the self-test answers instead. Nil means cancelled.
    @ObservationIgnored var parameterPrompt: (([DynamoDBParameterSlot], [String: String?]) async -> [String: String?]?)?
    /// Attribute names seen in each table's items, in the order first seen, for completions.
    @ObservationIgnored private(set) var seenAttributes: [String: [String]] = [:]
    @ObservationIgnored var runTask: Task<Void, Never>?
    /// Run was chosen and its parameters or review are on their way, so a second Run waits.
    @ObservationIgnored var isStarting = false
    @ObservationIgnored private var describeTask: Task<Void, Never>?
    @ObservationIgnored private(set) var isClosed = false

    let syntax = DynamoDBPartiQLSyntax()
    /// The longest Output gets, in entries; the oldest go first.
    static let logLimit = 2_000
    /// The most result tabs a run opens; later statements' items are left out (Output still logs them).
    static let resultLimit = 50
    /// The most requests a SELECT sends for one page while DynamoDB's pages come back empty with a NextToken (a filter
    /// that matched nothing in the items read so far).
    static let emptyPageLimit = 10

    init(connection: DynamoDBOpenConnection, workspace: DynamoDBWorkspaceModel, table: String?, script: String) {
        self.connection = connection
        self.workspace = workspace
        self.table = table
        self.script = script
        settings = workspace.app.settings
        queries = workspace.app.queries
    }

    // MARK: The tab

    var tabTitle: String { "PartiQL" }
    var tabSymbol: String { "text.word.spacing" }
    var tableName: String? { table }

    var isBusy: Bool { activity != nil }
    var isRunning: Bool { activity == .running }

    /// Rows a SELECT reads at first, and Load More after: Settings' page size.
    var pageSize: Int { max(settings.pageSize, 1) }

    /// Where history and saved queries say it ran: the connection, where it reaches, and the table it starts on.
    var target: QueryTarget {
        QueryTarget(connectionID: connection.id, connectionName: connection.name, database: connection.place, collection: table)
    }

    func makeView(app: AppModel) -> AnyView {
        AnyView(DynamoDBConsoleView(model: self, app: app))
    }

    /// Refresh (⌘R): the tables the script names are described again, for completions and the scan warning.
    func refresh() {
        let tables = Set(syntax.statements(in: script).compactMap { DynamoDBPartiQLStatement($0.text).table })
        Task { [connection] in
            for table in tables.sorted() { await connection.describe(table) }
        }
    }

    func close() {
        isClosed = true
        runTask?.cancel()
        describeTask?.cancel()
    }

    // MARK: Shared commands

    func canPerformSharedCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(DynamoDBWindowController.runQuery(_:)), #selector(DynamoDBWindowController.runScript(_:)):
            return !isBusy
        case #selector(DynamoDBWindowController.stopQuery(_:)):
            return isBusy
        case #selector(DynamoDBWindowController.saveQuery(_:)), #selector(DynamoDBWindowController.showQueryHistory(_:)),
             #selector(DynamoDBWindowController.showQueryCode(_:)):
            return true
        default:
            return nil
        }
    }

    func performSharedCommand(_ action: Selector, sender: Any?) {
        switch action {
        case #selector(DynamoDBWindowController.runQuery(_:)): runAtCursor()
        case #selector(DynamoDBWindowController.runScript(_:)): runAll()
        case #selector(DynamoDBWindowController.stopQuery(_:)): stop()
        case #selector(DynamoDBWindowController.saveQuery(_:)): save()
        case #selector(DynamoDBWindowController.showQueryHistory(_:)): showHistory()
        case #selector(DynamoDBWindowController.showQueryCode(_:)): pane = .queryCode
        default: break
        }
    }

    func updateSharedItem(_ menuItem: NSMenuItem) {
        switch menuItem.action {
        case #selector(DynamoDBWindowController.runQuery(_:)):
            menuItem.title = editorSelection.length > 0 ? "Run Selection" : "Run Statement"
        case #selector(DynamoDBWindowController.runScript(_:)):
            menuItem.title = "Run All"
        default:
            break
        }
    }

    // MARK: Editing

    var editorSyntax: any RelationalSyntax { syntax }

    /// Format (⌥⇧⌘F): the selection's statements, or the whole script, laid out; undoable.
    func formatPartiQL() {
        if let editor {
            editor.formatSQL()
        } else {
            script = syntax.format(script)
        }
    }

    /// Comments or uncomments the selected lines (⌥⌘/); undoable.
    func toggleComment() {
        editor?.toggleComment()
    }

    // MARK: Completions

    /// What completions offer: the connection's tables, each described table's indexes, and the attributes known for
    /// each table (its key attributes and those seen in items the console read).
    var catalog: DynamoDBPartiQLCatalog {
        var indexes: [String: [String]] = [:]
        var attributes: [String: [String]] = [:]
        for (table, description) in connection.descriptions {
            indexes[table] = (description.globalSecondaryIndexes + description.localSecondaryIndexes).map(\.indexName)
            var names = description.keyAttributeNames
            for definition in description.attributeDefinitions where !names.contains(definition.attributeName) { names.append(definition.attributeName) }
            attributes[table] = names
        }
        for (table, names) in seenAttributes {
            var known = attributes[table] ?? []
            for name in names where !known.contains(name) { known.append(name) }
            attributes[table] = known
        }
        return DynamoDBPartiQLCatalog(tables: connection.tables ?? [], indexes: indexes, attributes: attributes)
    }

    func completions(cursor: Int) -> ShellCompletions {
        describeTablesNamed(near: cursor)
        return syntax.completions(in: script, cursor: cursor, catalog: catalog)
    }

    /// Describes the table the statement at the cursor names, when it hasn't been, then asks for completions again.
    private func describeTablesNamed(near cursor: Int) {
        guard describeTask == nil, let text = syntax.statement(at: cursor, in: script)?.text,
              let table = DynamoDBPartiQLStatement(text).table, connection.descriptions[table] == nil,
              connection.tables?.contains(table) == true else { return }
        describeTask = Task { [weak self, connection] in
            _ = await connection.description(of: table)
            guard let self, !self.isClosed else { return }
            self.describeTask = nil
            if connection.descriptions[table] != nil { self.onCompletionsReady?(cursor) }
        }
    }

    /// Remembers the attributes of items read from a table, for completions.
    func noteAttributes(of items: [DynamoDBItem], in table: String?) {
        guard let table, !items.isEmpty else { return }
        var known = seenAttributes[table] ?? []
        var seen = Set(known)
        for item in items.prefix(500) {
            for name in item.names where seen.insert(name).inserted { known.append(name) }
        }
        seenAttributes[table] = known
    }

    // MARK: What a SELECT reads

    /// The statement Run would run now: the first of the selection's, else the one at the cursor.
    var statementAtCursor: SQLStatement? {
        if editorSelection.length > 0, let first = statements(in: editorSelection).first { return first }
        return syntax.statement(at: editorSelection.location, in: script)
    }

    /// Why the SELECT at the cursor reads every item of its table or index, when it does and its table is described.
    var scanWarningAtCursor: String? {
        guard let text = statementAtCursor?.text else { return nil }
        let statement = DynamoDBPartiQLStatement(DynamoDBPartiQLSyntax.sentText(text))
        return scanWarning(for: statement)
    }

    /// Why a SELECT reads a whole table or index, from what's known of its keys; nil for one that queries, for a
    /// statement that isn't a SELECT, and when its table isn't described yet.
    func scanWarning(for statement: DynamoDBPartiQLStatement) -> String? {
        guard statement.kind == .select, let keys = keys(of: statement), let partitionKey = keys.first else { return nil }
        if case .scan(let reason) = statement.readPlan(partitionKey: partitionKey) { return reason }
        return nil
    }

    /// The key attributes, partition key first, of the table or index a statement reads; nil when its table isn't
    /// described (or the index isn't one of its).
    func keys(of statement: DynamoDBPartiQLStatement) -> [String]? {
        guard let table = statement.table, let description = connection.descriptions[table] else { return nil }
        guard let index = statement.index else { return description.keyAttributeNames }
        guard let found = (description.globalSecondaryIndexes + description.localSecondaryIndexes).first(where: { $0.indexName == index }) else {
            return nil
        }
        return [found.partitionKey, found.sortKey].compactMap(\.self)
    }

    /// Whether a statement reads a global secondary index, which can't be read consistently.
    func readsGlobalIndex(_ statement: DynamoDBPartiQLStatement) -> Bool {
        guard let table = statement.table, let index = statement.index, let description = connection.descriptions[table] else { return false }
        return description.globalSecondaryIndexes.contains { $0.indexName == index }
    }

    /// The statements in a range of the script, with their places in the whole script.
    func statements(in range: NSRange) -> [SQLStatement] {
        let text = script as NSString
        guard range.location != NSNotFound, NSMaxRange(range) <= text.length else { return [] }
        let selected = text.substring(with: range)
        let linesBefore = text.substring(to: range.location).reduce(0) { $1.isNewline ? $0 + 1 : $0 }
        return syntax.statements(in: selected).map { statement in
            SQLStatement(range: NSRange(location: statement.range.location + range.location, length: statement.range.length),
                         text: statement.text, line: statement.line + linesBefore)
        }
    }

    // MARK: Output

    /// Adds a statement's entry, running, and returns its ID.
    func beginEntry(_ statement: String, line: Int?) -> UUID {
        let entry = DynamoDBConsoleLogEntry(time: Date(), text: DynamoDBConsoleText.firstLine(of: statement), line: line, status: .running)
        append(entry)
        return entry.id
    }

    /// Sets how a statement ended.
    func finishEntry(_ id: UUID, _ status: DynamoDBConsoleLogEntry.Status, duration: Duration?, resultTitles: [String] = []) {
        updateEntry(id) { entry in
            entry.status = status
            entry.duration = duration
            entry.resultTitles = resultTitles
        }
    }

    /// Adds a line under a statement's entry: what it used, or (`warning`) why it read a whole table.
    func addDetail(_ id: UUID, _ text: String, warning: Bool = false) {
        updateEntry(id) { entry in
            if warning { entry.warnings.insert(entry.details.count) }
            entry.details.append(text)
        }
    }

    /// A note from PuggleDB (in red for an error), unless it's the one just before it again.
    func appendNote(_ text: String, isError: Bool = false) {
        let status: DynamoDBConsoleLogEntry.Status = isError ? .failed(text, code: nil) : .note
        let entry = DynamoDBConsoleLogEntry(time: Date(), text: isError ? "" : text, status: status)
        if let last = log.last, last.line == nil, last.text == entry.text, last.status == entry.status { return }
        append(entry)
    }

    private func append(_ entry: DynamoDBConsoleLogEntry) {
        log.append(entry)
        if log.count > Self.logLimit { log.removeFirst(log.count - Self.logLimit) }
    }

    func updateEntry(_ id: UUID, _ change: (inout DynamoDBConsoleLogEntry) -> Void) {
        guard let index = log.lastIndex(where: { $0.id == id }) else { return }
        change(&log[index])
        log[index].revision &+= 1
    }

    func clearOutput() {
        log.removeAll { $0.status == .running }
    }

    /// Closes a result's tab.
    func closeResult(_ id: UUID) {
        results.removeAll { $0.id == id }
        if pane == .result(id) { pane = results.last.map { .result($0.id) } ?? .output }
    }

    // MARK: Saving and history

    func markSaved(as id: UUID) {
        savedQueryID = id
        hasChanges = false
    }

    /// Save Query (⌘S): the script, to the saved queries (updating the one it came from).
    func save() {
        SaveQuerySheet.show(body: .dynamoDBPartiQL(script), target: target, existing: savedQueryID,
                            suggestedName: (table ?? connection.name) + " PartiQL", queries: queries, over: hostWindow) { [weak self] id in
            self?.markSaved(as: id)
        }
    }

    /// Save as Task…: the script as a saved task that runs its statements on the console's connection, from the Tasks
    /// window: allowed to change items when the script has statements that do (the Tasks window can take that back), and
    /// going on after a failure as Run All does. A task can't ask for `?` parameters' values, so a script with any isn't
    /// saved, and the console says why.
    func saveAsTask() {
        guard let app = workspace?.app else { return }
        let statements = syntax.statements(in: script).map { DynamoDBConsoleStatement($0, syntax: syntax) }
        if let first = statements.first(where: { $0.parameterCount > 0 }) {
            problem = Problem(message: "A task can’t ask for the values of ? parameters. Write the values into the statements, then save it as a task.",
                              range: first.range)
            return
        }
        problem = nil
        let task = DynamoDBPartiQLTask(connectionID: connection.id, statements: script, allowsChanges: statements.contains { $0.parsed.changesData },
                                       stopsAtFirstError: !settings.dynamoDB.continuesAfterError)
        app.tasks.saveNew(.dynamoDBPartiQL(task), suggestedName: (table ?? connection.name) + " PartiQL", over: hostWindow)
    }

    /// The PartiQL history (⌘Y), in a sheet: click an entry to put it in the editor.
    func showHistory() {
        let closer = SheetCloser()
        let list = QueryHistoryList(queries: queries, kind: .dynamoDBPartiQL, database: connection.place, collection: nil, hostWindow: hostWindow) {
            [weak self] entry in
            if case .dynamoDBPartiQL(let text) = entry.body { self?.script = text }
            closer.close()
        }
        let host = NSHostingController(rootView: VStack(spacing: 0) {
            list
            Divider()
            HStack {
                Spacer()
                Button("Done") { closer.close() }.keyboardShortcut(.cancelAction)
            }
            .padding(10)
        })
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "\(QueryBody.Kind.dynamoDBPartiQL.displayName) History"
        sheet.styleMask = [.titled, .closable]
        closer.window = sheet
        if let hostWindow { hostWindow.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }
}
