import AppKit
import PuggleDBKit
import UniformTypeIdentifiers

/// The console's tools: its session options, client statistics, Execute Procedure, Query Code, script files, the cells
/// of its results (a cut value read whole, a plan opened) and what Export… offers.
extension RelationalConsoleModel {
    // MARK: Session options

    /// Query ▸ Session Options…: the kind's sheet for the session's options, showing what's in effect on its connection;
    /// the options chosen are sent at once and stay with the console.
    func showSessionOptions() {
        guard !isBusy, let support else { return }
        Task { [weak self] in
            guard let self, let serverConnection = await self.readyConnection() else { return }
            if self.sessionOptions.isEmpty { self.sessionOptions = self.preferences.sessionOptions }
            self.sessionOptionsInEffect = (try? await support.sessionOptionsInEffect(on: serverConnection)) ?? [:]
            guard let chosen = await support.editSessionOptions(self.sessionOptions, inEffect: self.sessionOptionsInEffect, over: self.hostWindow)
            else { return }
            await self.apply(chosen)
        }
    }

    /// Sends options on the console's connection, keeps them, and reads what's in effect again.
    func apply(_ options: [RelationalSessionOption]) async {
        guard let support, let serverConnection = await readyConnection() else { return }
        activity = .working
        defer { activity = nil }
        do {
            try await support.applySessionOptions(options, on: serverConnection)
            sessionOptions = options
            sessionOptionsInEffect = (try? await support.sessionOptionsInEffect(on: serverConnection)) ?? [:]
            problem = nil
        } catch {
            problem = "The session options couldn’t be set: \(OpenConnection.message(error))"
        }
    }

    // MARK: Client statistics

    /// Query ▸ Include Client Statistics: each run's figures are kept as a trial, the last ten side by side with their
    /// average.
    func toggleClientStatistics() {
        includesClientStatistics.toggle()
        if includesClientStatistics {
            showsResults = true
            pane = .statistics
        } else if pane == .statistics, trials.isEmpty {
            pane = layout == .text ? .text : .messages
        }
    }

    /// Whether the kind counts what its connections send and receive.
    var countsClientStatistics: Bool { support != nil }

    // MARK: Results as grid or text

    /// View ▸ Show Results as Grid or as Text: how this console's results show from now on (the last run's too).
    func setLayout(_ layout: ResultsLayout) {
        guard layout != self.layout else { return }
        self.layout = layout
        showsResults = true
        switch (layout, pane) {
        case (.text, .messages), (.text, .result):
            pane = .text
        case (.grid, .text):
            pane = results.first.map { .result($0.id) } ?? .messages
        default:
            break
        }
    }

    /// The last run's messages and results as Results as Text writes them, in the order they came.
    var transcriptText: String {
        let preferences = preferences
        let width = preferences.textColumnWidth
        let separator = preferences.textSeparator
        let values = dialect?.values ?? RelationalPlainValues()
        let messagesByID = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
        let resultsByID = Dictionary(uniqueKeysWithValues: results.map { ($0.id, $0) })
        var parts: [String] = []
        for entry in transcript {
            switch entry {
            case .message(let id):
                guard let message = messagesByID[id] else { continue }
                parts.append([message.header, message.text].compactMap { $0 }.joined(separator: "\n"))
            case .result(let id):
                guard let result = resultsByID[id] else { continue }
                parts.append(RelationalConsoleText.table(result, width: width, separator: separator, values: values) + "\n")
            }
        }
        return parts.joined(separator: "\n")
    }

    // MARK: Result cells

    /// Gets a result's grid ready: the window for its value viewer, whether ⌘C puts the column names first, and the
    /// console's own items in a cell's menu.
    func prepareGrid(of result: RelationalConsoleResult) {
        result.grid.hostWindow = hostWindow
        result.grid.copiesHeaders = preferences.copiesHeaders
        result.grid.cellMenuItems = { [weak self, weak result] in
            guard let self, let result else { return [] }
            return self.cellMenuItems(for: result)
        }
    }

    /// A cell's items: Open Plan for a cell holding a plan, Load Whole Value for a cut value the console can read again
    /// (else a line saying it's cut).
    func cellMenuItems(for result: RelationalConsoleResult) -> [NSMenuItem] {
        guard let row = result.grid.selectedRow, let column = result.grid.focusedColumn ?? (result.columns.count == 1 ? 0 : nil) else { return [] }
        var items: [NSMenuItem] = []
        if let text = result.grid.value(row: row, column: column), connection.planSupport?.isPlanText(text) == true {
            items.append(RelationalConsoleMenuAction.item("Open Plan") { [weak self] in self?.openPlan(inCellOf: result, row: row, column: column) })
        }
        if result.grid.isTruncated(row: row, column: column) {
            if canLoadWholeValue(in: result, column: column) {
                items.append(RelationalConsoleMenuAction.item("Load Whole Value") { [weak self] in self?.loadWholeValue(in: result, row: row, column: column) })
            } else {
                let item = NSMenuItem(title: "Cut at \((preferences.maxValueLength ?? 0).formatted()) Characters", action: nil, keyEquivalent: "")
                item.isEnabled = false
                item.toolTip = support?.wholeValueRefusal
                    ?? "Only the first characters were read. The whole value can be read again when the result is a table’s rows with its key."
                items.append(item)
            }
        }
        return items
    }

    /// Opens a cell's plan (a showplan a query returned) in a plan tab.
    func openPlan(inCellOf result: RelationalConsoleResult, row: Int, column: Int) {
        guard let text = result.grid.value(row: row, column: column),
              let controller = hostWindow?.windowController as? RelationalWindowController else { return }
        controller.openPlan(text: text, title: "Plan from \(result.title)", in: connection, database: database)
    }

    /// Whether a cut value can be read again: the result is the batch's first (so the server can say where its columns
    /// come from), or its columns already say.
    func canLoadWholeValue(in result: RelationalConsoleResult, column: Int) -> Bool {
        guard result.columns.indices.contains(column), connection.session != nil, support?.wholeValueRefusal == nil else { return false }
        return result.columns[column].origin != nil || result.number == 1
    }

    /// Load Whole Value: the cut value read again by its row's key (the table's primary key, whose columns the result
    /// must have), and put whole in the cell, then shown in the value viewer (unless `opensViewer` is false).
    func loadWholeValue(in result: RelationalConsoleResult, row: Int, column: Int, opensViewer: Bool = true) {
        guard let session = connection.session, let dialect, let support else { return }
        let serverConnection = isBusy ? nil : serverConnection
        Task { [weak self] in
            do {
                var origins = result.columns.map(\.origin)
                if origins[column] == nil {
                    let batch = result.batchText
                    let found: [RelationalColumnOrigin?]?
                    if let serverConnection {
                        found = await support.columnOrigins(ofFirstResultOf: batch, on: serverConnection)
                    } else {
                        found = try await session.withConnection(to: result.columnsDatabase(default: self?.database ?? "")) { connection in
                            await support.columnOrigins(ofFirstResultOf: batch, on: connection)
                        }
                    }
                    if let found { origins = result.columns.indices.map { found.indices.contains($0) ? found[$0] : nil } }
                }
                guard let origin = origins[column] else { throw RelationalConsoleProblem("PuggleDB can’t tell which table the value comes from, so it can’t read it again.") }
                let details = try await dialect.catalog.details(of: origin.object, session: session)
                let keys = details.columns.filter(\.isPrimaryKey).map(\.name)
                guard !keys.isEmpty else { throw RelationalConsoleProblem("\(origin.object.displayName) has no primary key, so its row can’t be found again.") }
                var conditions: [String] = []
                for key in keys {
                    guard let index = origins.firstIndex(where: { $0?.object == origin.object && $0?.column.caseInsensitiveCompare(key) == .orderedSame }),
                          let value = result.grid.value(row: row, column: index) else {
                        throw RelationalConsoleProblem("The result doesn’t have \(origin.object.displayName)’s key (\(keys.joined(separator: ", "))), so the row can’t be found again.")
                    }
                    conditions.append(dialect.quoteIdentifier(key) + " = " + dialect.typedLiteral(value, type: result.columns[index].type))
                }
                let sql = "SELECT " + dialect.quoteIdentifier(origin.column) + " FROM " + dialect.qualifiedName(origin.object) + " WHERE "
                    + conditions.joined(separator: " AND ")
                let options = RelationalExecuteOptions(exactNumbers: dialect.asksForExactNumbers([result.columns[column].type]))
                let read = try await session.execute(sql, parameters: [], in: origin.object.database, options: options).last ?? RelationalResult()
                guard let first = read.rows.first else { throw RelationalConsoleProblem("The row isn’t there any more: it was changed or deleted since the query ran.") }
                if let index = result.replace(row: row, column: column, value: first.first ?? nil), opensViewer {
                    result.grid.openValueEditor(row: index, column: column)
                }
            } catch {
                guard let self else { return }
                if self.connection.noteFailure(error) { return }
                tell("The Whole Value Couldn’t Be Read", OpenConnection.message(error), over: self.hostWindow)
            }
        }
    }

    // MARK: Execute Procedure

    /// Table ▸ Execute Procedure…: the procedure's parameters in a sheet that writes its EXEC (with the T-SQL shown), then
    /// a new console on its database that runs it.
    static func executeProcedure(_ routine: RelationalRoutine, connection: RelationalOpenConnection, workspace: RelationalWorkspaceModel,
                                 over window: NSWindow?) {
        guard let session = connection.session, let support = connection.consoleSupport else { return }
        Task {
            do {
                let parameters = try await support.procedureParameters(of: routine, session: session)
                guard let arguments = await RelationalConsoleSheets.executeProcedure(routine, parameters: parameters, support: support,
                                                                                        words: RelationalConsoleWords.words(for: connection.kind), over: window) else {
                    return
                }
                runProcedure(routine, parameters: parameters, arguments: arguments, connection: connection, workspace: workspace)
            } catch {
                if connection.noteFailure(error) { return }
                tell("\(name(of: routine))’s parameters couldn’t be read.", OpenConnection.message(error), over: window)
            }
        }
    }

    /// A routine's name with its schema, where it has one ("sales.usp_Place"; "top_products" in MySQL).
    static func name(of routine: RelationalRoutine) -> String {
        RelationalObjectRef(database: routine.database, schema: routine.schema, name: routine.name).displayName
    }

    /// Runs a procedure in a new console on its database, with the EXEC the sheet wrote.
    @discardableResult
    static func runProcedure(_ routine: RelationalRoutine, parameters: [RelationalProcedureParameter], arguments: [String: RelationalProcedureArgument],
                             connection: RelationalOpenConnection, workspace: RelationalWorkspaceModel) -> RelationalConsoleModel? {
        guard let support = connection.consoleSupport else { return nil }
        let script = support.executeScript(for: routine, parameters: parameters, arguments: arguments)
        let console = workspace.openConsole(in: connection, database: routine.database, script: script)
        console.runAll()
        return console
    }

    // MARK: Query Code

    /// The statement Query Code writes out: the selection's (else the statement at the cursor's) first batch, as it's
    /// sent, with the values last given for its parameters.
    var queryCodeStatement: (sql: String, parameters: [RelationalParameter])? {
        guard let support, let dialect else { return nil }
        let text = script as NSString
        let selection = editorSelection
        let options = RelationalConsoleScriptOptions(variables: scriptVariables, runsScriptCommands: usesScriptCommands)
        let range: NSRange
        if selection.length > 0, NSMaxRange(selection) <= text.length {
            range = selection
        } else if let statement = dialect.statement(at: min(selection.location, text.length), in: script) {
            range = statement.range
        } else {
            return nil
        }
        guard let batch = (try? support.readScript(script, range: range, options: options))?.batches.first else { return nil }
        var values: [String: String?] = [:]
        for name in dialect.parameterNames(in: batch.text) { values[name] = parameterValues[name] ?? nil }
        return dialect.prepare(batch.text, values: values)
    }

    /// The statement as a program in the language chosen.
    var queryCode: String? {
        guard let support, let statement = queryCodeStatement else { return nil }
        let language = queryCodeLanguage.isEmpty ? (support.queryCodeLanguages.first?.id ?? "") : queryCodeLanguage
        return support.queryCode(sql: statement.sql, parameters: statement.parameters, connection: connection.saved, database: database, language: language)
    }

    /// Chooses Query Code's language, for this console and (kept in Settings) new ones.
    func setQueryCodeLanguage(_ id: String) {
        queryCodeLanguage = id
        if let support, let settings = connection.workspace?.app?.settings { support.keepQueryCodeLanguage(id, in: settings) }
    }

    // MARK: Script files

    /// File ▸ Save Script As…: the script to a file of its own (UTF-8); the tab takes the file's name.
    func saveScriptAs() {
        let panel = NSSavePanel()
        panel.title = "Save Script"
        panel.nameFieldStringValue = (fileURL?.deletingPathExtension().lastPathComponent ?? "\(database) script") + ".sql"
        panel.allowedContentTypes = [UTType(filenameExtension: "sql") ?? .plainText]
        panel.canCreateDirectories = true
        let save: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            self.write(to: url)
        }
        if let hostWindow { panel.beginSheetModal(for: hostWindow, completionHandler: save) } else { save(panel.runModal()) }
    }

    /// Writes the script to a file; says what went wrong in an alert.
    func write(to url: URL) {
        do {
            try Data(script.utf8).write(to: url, options: .atomic)
            markWritten(to: url)
        } catch {
            tell("The Script Couldn’t Be Saved", OpenConnection.message(error), over: hostWindow)
        }
    }

    /// File ▸ Open Script… (⇧⌘O): a script file in a new console, on a database of the connection.
    static func openScript(in workspace: RelationalWorkspaceModel, connection: RelationalOpenConnection, database: String?, over window: NSWindow?) {
        let panel = NSOpenPanel()
        panel.title = "Open Script"
        panel.message = "Choose a SQL script to open in a new console."
        panel.allowedContentTypes = [UTType(filenameExtension: "sql") ?? .plainText, .plainText]
        panel.allowsOtherFileTypes = true
        panel.canChooseDirectories = false
        let open: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            openScript(at: url, in: workspace, connection: connection, database: database, over: window)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: open) } else { open(panel.runModal()) }
    }

    /// Opens a script file in a new console.
    @discardableResult
    static func openScript(at url: URL, in workspace: RelationalWorkspaceModel, connection: RelationalOpenConnection, database: String?,
                           over window: NSWindow?) -> RelationalConsoleModel? {
        do {
            let text = try RelationalConsoleFiles.read(url)
            let console = workspace.openConsole(in: connection, database: database, script: text)
            console.markWritten(to: url)
            return console
        } catch {
            tell("The Script Couldn’t Be Opened", OpenConnection.message(error), over: window)
            return nil
        }
    }

    /// Save as Task…: the script as a saved task that runs it on the console's database.
    func saveAsTask() {
        guard let app = connection.workspace?.app else { return }
        let task = RelationalScriptTask(connectionID: connection.id, database: database, script: .text(script), stopsOnError: !keepsGoingAfterErrors)
        app.tasks.saveNew(.relationalScript(task), suggestedName: "\(database) script", over: hostWindow)
    }
}

// MARK: - Export

extension RelationalConsoleModel: RelationalExportOffering {
    /// The result in front (else the run's first): its selected rows, its rows, and, for a batch's first result that
    /// only reads, every row the batch returns (run again for the export).
    func exportChoices() -> [RelationalExportChoice] {
        guard let result = frontResult, !result.columns.isEmpty else { return [] }
        var choices: [RelationalExportChoice] = []
        let selected = result.grid.selectedRows
        if !selected.isEmpty, selected.count < result.rows.count {
            let values = result.grid.shownValues(rows: selected)
            choices.append(RelationalExportChoice(selected.count == 1 ? "The selected row" : "The \(selected.count.formatted()) selected rows",
                                                  .rows(columns: values.columns, rows: values.rows, name: exportName)))
        }
        let all = result.grid.shownValues(rows: IndexSet(result.rows.indices))
        choices.append(RelationalExportChoice(result.isCut ? "The \(result.rows.count.formatted()) rows kept of \(result.title)"
                                                  : "The \(RelationalConsoleText.rows(result.rows.count)) of \(result.title)",
                                              .rows(columns: all.columns, rows: all.rows, name: exportName)))
        if result.number == 1, let dialect, !dialect.changesData(result.batchText) {
            choices.append(RelationalExportChoice("Every row the \(words.unit) returns (it runs again)", .query(sql: result.batchText, database: database)))
        }
        return choices
    }

    var exportName: String { fileURL?.deletingPathExtension().lastPathComponent ?? "query" }

    /// The result whose grid is in front, else the run's first.
    var frontResult: RelationalConsoleResult? {
        if case .result(let id) = pane, let result = results.first(where: { $0.id == id }) { return result }
        return results.first
    }
}

// MARK: - Support

extension RelationalConsoleResult {
    /// The database a result's columns come from: its first column's table's, else `default`.
    func columnsDatabase(default database: String) -> String {
        columns.lazy.compactMap { $0.origin?.object.database }.first ?? database
    }
}

/// A sentence saying why something can't be done.
struct RelationalConsoleProblem: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

/// A menu item that runs a closure: a cell's items in a result's grid.
final class RelationalConsoleMenuAction: NSObject {
    private let action: () -> Void

    private init(_ action: @escaping () -> Void) {
        self.action = action
    }

    @objc func perform(_ sender: Any?) {
        action()
    }

    /// An item titled `title` that runs `action`.
    static func item(_ title: String, action: @escaping () -> Void) -> NSMenuItem {
        let target = RelationalConsoleMenuAction(action)
        let item = NSMenuItem(title: title, action: #selector(perform(_:)), keyEquivalent: "")
        item.target = target
        item.representedObject = target
        return item
    }
}
