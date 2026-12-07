#if DEBUG
import AppKit
import PuggleDBKit

/// The Console area's self-test checks: `checkSQLServerConsole` against a real server (the SQL Server self-test, see
/// SelfTest+SQLServer.swift) and `checkSQLServerConsoleOnSample` against the made-up `SampleSQLServer` (the main self-test,
/// from `checkSQLServerShell`). Check names start with "sqlserver console: ". Each leaves the window as it found it: its
/// tabs closed, the explorer's selection back on the connection, and on a real server nothing left but what it found
/// (objects it makes are named `puggledb_t_…`).
extension SelfTest {
    // MARK: On the sample server

    static func checkSQLServerConsoleOnSample(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        let workspace = controller.workspace
        let console = workspace.openConsole(in: connection, database: "pugshop")
        answerQuietly(console)
        let ready = await waitFor(10) { console.connectionState == .ready && console.processID != nil }
        check("sqlserver console: a console opens a connection of its own, on its database, and names its session", ready && console.database == "pugshop",
              "\(console.connectionState)")
        let session = console.processID ?? -1
        func sent() -> [String] { SampleSQLServer.recorder.requests.filter { $0.processID == session }.map(\.sql) }
        check("sqlserver console: its session runs with SQL Server's options for interactive work, ARITHABORT on",
              sent().contains { $0.contains("SET ARITHABORT ON") && $0.contains("SET TRANSACTION ISOLATION LEVEL READ COMMITTED") })

        await checkConsoleRuns(console, sent: sent)
        await checkConsoleScriptCommands(console, sent: sent)
        await checkConsoleOutput(console, controller: controller, sent: sent)
        await checkConsoleTransactions(console, controller: controller, sent: sent)
        await checkConsoleTools(console, app: app, controller: controller, sent: sent)
        await checkConsoleEditing(console)
        await checkConsoleSafety(app: app, controller: controller, connection: connection)
        await checkConsoleProcedures(controller: controller, connection: connection)
        await checkConsoleOnAzure(controller: controller)

        workspace.closeTabs { _ in true }
        _ = await waitFor { workspace.tabs.isEmpty }
        workspace.treeSelection = .connection(connection.id)
    }

    /// Answers every question a console can ask without showing a sheet: no parameters, no variables, nothing chosen.
    private static func answerQuietly(_ console: RelationalConsoleModel) {
        console.parameterPrompt = { _, _ in nil }
        console.variablePrompt = { _ in nil }
        console.confirmPrompt = { _, _, _ in false }
        console.filePrompt = { _, _ in nil }
        console.transactionPrompt = { .cancel }
        console.templatePrompt = { _ in nil }
    }

    /// Puts a script in the console with the caret (or a selection) where a run will use it.
    private static func setScript(_ console: RelationalConsoleModel, _ script: String, selection: NSRange = NSRange(location: 0, length: 0)) async {
        console.script = script
        // The editor takes a new script with the caret at its start: the selection goes after it has.
        _ = await waitFor(3) { console.editor.map { $0.string == script } ?? true }
        try? await Task.sleep(for: .milliseconds(40))
        console.editor?.setSelectedRange(selection)
        console.editorSelection = selection
    }

    /// Runs and waits for the run to end; false when it didn't in time.
    @discardableResult
    private static func run(_ console: RelationalConsoleModel, _ start: (RelationalConsoleModel) -> Void, seconds: Double = 10) async -> Bool {
        start(console)
        try? await Task.sleep(for: .milliseconds(30))
        return await waitFor(seconds) { !console.isBusy }
    }

    private static func texts(_ console: RelationalConsoleModel) -> [String] {
        console.messages.map { [$0.header, $0.text].compactMap { $0 }.joined(separator: "\n") }
    }

    // MARK: Running

    private static func checkConsoleRuns(_ console: RelationalConsoleModel, sent: () -> [String]) async {
        // Run All: four batches, the third failing on its last line, the fourth (GO 2) left out.
        await setScript(console, DebugLaunchOptions.sampleConsoleScript)
        SampleSQLServer.recorder.clear()
        await run(console) { $0.runAll() }
        check("sqlserver console: Run All sends the script batch by batch, without its GO lines",
              sent().map(SampleSQLServerData.key) == [SampleSQLServerConsole.twoResultsSQL, SampleSQLServerConsole.updateSQL,
                                                      SampleSQLServerConsole.errorOnLineThreeSQL].map(SampleSQLServerData.key),
              sent().joined(separator: " | "))
        check("sqlserver console: each result set gets a pane, named by its batch and its place in it",
              console.results.map(\.title) == ["Batch 1 · Result 1", "Batch 1 · Result 2", "Batch 3 · Result 1", "Batch 3 · Result 2"]
                  && console.results.first?.rows.count == 4,
              console.results.map(\.title).joined(separator: ", "))
        let error = console.messages.first { $0.kind == .error && $0.header != nil }
        check("sqlserver console: an error reads as SQL Server writes it, with the script's line, not the batch's",
              error?.header == "Msg 208, Level 16, State 1, Line 8" && error?.text == "Invalid object name 'dbo.Nope'." && error?.line == 8,
              error.map { ($0.header ?? "") + " / " + $0.text } ?? "no error")
        check("sqlserver console: counts read “(4 rows affected)” and “(1 row affected)”",
              texts(console).contains("(4 rows affected)") && texts(console).contains("(1 row affected)"), texts(console).joined(separator: " | "))
        check("sqlserver console: Run All stops at the batch that failed, says so, and the status bar says the run had errors",
              texts(console).contains { $0.hasPrefix("Batch 3 failed, so the batch after it didn’t run") } && console.lastRun?.outcome == .failed
                  && console.lastRun?.sentence == "Query completed with errors.",
              texts(console).joined(separator: " | "))
        check("sqlserver console: the error's line is underlined in the script, and Go to Next Error goes there",
              console.editorProblemRange == console.lineRange(8) && { console.goToNextError(); return console.editorSelection == console.lineRange(8) }())
        check("sqlserver console: the run ends with its completion time, and errors bring Messages to the front",
              texts(console).last?.hasPrefix("Completion time: ") == true && console.pane == .messages)
        let finished = Date(timeIntervalSince1970: 1_796_233_376.899)
        check("sqlserver console: the completion time is written as this Mac writes a date and a time, in its own time zone, as MySQL’s consoles write it too",
              RelationalConsoleText.completionTime(finished) == "Completion time: " + finished.formatted(date: .abbreviated, time: .standard),
              RelationalConsoleText.completionTime(finished))

        // Keep going: the last batch runs, twice.
        console.keepsGoingAfterErrors = true
        await run(console) { $0.runAll() }
        let ticks = console.messages.filter { $0.text == "tick" }.count
        check("sqlserver console: kept going, the batches after a failure run, and GO 2 runs its batch twice, saying so",
              ticks == 2 && texts(console).contains { $0.hasPrefix("Beginning execution loop") } && texts(console).contains("Batch execution completed 2 times."),
              texts(console).joined(separator: " | "))
        console.keepsGoingAfterErrors = false

        // ⌘↩: the statement at the cursor, then a selection.
        let two = "SELECT 1\nSELECT @@VERSION"
        await setScript(console, two, selection: NSRange(location: 12, length: 0))
        SampleSQLServer.recorder.clear()
        await run(console) { $0.runAtCursor() }
        check("sqlserver console: ⌘↩ runs the statement the cursor is in",
              sent().map(SampleSQLServerData.key) == ["select @@version"] && console.results.count == 1 && console.lastRun?.outcome == .succeeded,
              sent().joined(separator: " | "))
        await setScript(console, two, selection: NSRange(location: 0, length: 8))
        SampleSQLServer.recorder.clear()
        await run(console) { $0.runAtCursor() }
        check("sqlserver console: …or the selection", sent().map(SampleSQLServerData.key) == ["select 1"], sent().joined(separator: " | "))

        // Run Batch: the batch the cursor is in, its error at the script's line.
        await setScript(console, "SELECT 1\nGO\nSELECT 1/0\nGO", selection: NSRange(location: 14, length: 0))
        SampleSQLServer.recorder.clear()
        await run(console) { $0.runBatchAtCursor() }
        let divide = console.messages.first { $0.kind == .error }
        check("sqlserver console: Run Batch runs the batch the cursor is in, its error on the script's line",
              sent().map(SampleSQLServerData.key) == ["select 1/0"] && divide?.header == "Msg 8134, Level 16, State 1, Line 3",
              sent().joined(separator: " | ") + " / " + (divide?.header ?? "no error"))

        // A GO line that's wrong: nothing is sent, and the line is shown.
        await setScript(console, "SELECT 1\nGO;")
        SampleSQLServer.recorder.clear()
        await run(console) { $0.runAll() }
        check("sqlserver console: a script that can't be split sends nothing, and says what's wrong where",
              sent().isEmpty && console.problem?.contains("GO can’t be followed by a semicolon") == true && console.editorProblemRange != nil,
              console.problem ?? "no problem")
        console.problem = nil

        // Stop: an attention, then “canceled”.
        await setScript(console, "WAITFOR DELAY '00:00:30'")
        console.runAll()
        _ = await waitFor { console.isBusy && sent().contains("WAITFOR DELAY '00:00:30'") }
        try? await Task.sleep(for: .milliseconds(150))
        console.stop()
        let stopped = await waitFor(8) { !console.isBusy }
        check("sqlserver console: Stop asks the server to stop the batch, and the run says it was canceled",
              stopped && console.lastRun?.outcome == .stopped && texts(console).contains { $0.hasPrefix("Query was canceled") } && !console.isStopping,
              "\(console.lastRun?.outcome as Any) · " + texts(console).joined(separator: " | "))

        // The cap: the run waits at the cap, then fetches all, or stops.
        console.rowCapOverride = 50
        await setScript(console, SampleSQLServerConsole.manyRowsSQL)
        console.runAll()
        let paused = await waitFor { console.fetchPause != nil }
        check("sqlserver console: a result's rows past the cap wait for Fetch All or Stop", paused && console.fetchPause?.kept == 50 && console.isBusy,
              "\(console.fetchPause as Any)")
        console.resumeFetch(fetchingAll: true)
        _ = await waitFor { !console.isBusy }
        check("sqlserver console: Fetch All brings every row", console.results.first?.rows.count == 120 && console.results.first?.isCut == false,
              "\(console.results.first?.rows.count ?? -1)")
        console.runAll()
        _ = await waitFor { console.fetchPause != nil }
        console.resumeFetch(fetchingAll: false)
        _ = await waitFor { !console.isBusy }
        check("sqlserver console: Stop keeps the rows so far and stops the run",
              console.results.first?.rows.count == 50 && console.results.first?.isCut == true && console.lastRun?.outcome == .stopped,
              "\(console.results.first?.rows.count ?? -1) · \(console.lastRun?.outcome as Any)")
        console.rowCapOverride = nil
    }

    // MARK: Script commands, variables, files and parameters

    private static func checkConsoleScriptCommands(_ console: RelationalConsoleModel, sent: () -> [String]) async {
        await setScript(console, ":setvar ProductID 2\nSELECT Name FROM dbo.Products WHERE ProductID = $(ProductID)")
        SampleSQLServer.recorder.clear()
        await run(console) { $0.runAll() }
        check("sqlserver console: script commands set script variables, which go into the batch before it's sent",
              sent().map(SampleSQLServerData.key) == [SampleSQLServerData.key(SampleSQLServerConsole.variableSQL)]
                  && console.results.first?.rows.first?.first == "Squeaky Bone",
              sent().joined(separator: " | "))
        var asked: [String] = []
        console.variablePrompt = { names in
            asked = names
            return ["PID": "2"]
        }
        await setScript(console, "SELECT Name FROM dbo.Products WHERE ProductID = $(PID)")
        await run(console) { $0.runAll() }
        check("sqlserver console: a script variable without a value is asked for, then kept", asked == ["PID"] && console.results.first?.rows.first?.first == "Squeaky Bone"
              && console.scriptVariables["PID"] == "2", asked.joined(separator: ", "))
        console.variablePrompt = { _ in nil }
        console.usesScriptCommands = false
        await setScript(console, ":setvar ProductID 2\nSELECT 1")
        SampleSQLServer.recorder.clear()
        await run(console) { $0.runAll() }
        check("sqlserver console: with Script Commands off, a script command is refused before anything is sent",
              sent().isEmpty && console.problem?.contains("script commands are off") == true, console.problem ?? "")
        console.usesScriptCommands = true
        console.problem = nil

        // :r: the file is asked for once, then read.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("puggledb-selftest-include.sql")
        try? Data("SELECT 1".utf8).write(to: file)
        var requested: [String] = []
        console.filePrompt = { path, _ in
            requested.append(path)
            return file
        }
        await setScript(console, ":r included.sql\nGO\nSELECT @@VERSION")
        SampleSQLServer.recorder.clear()
        await run(console) { $0.runAll() }
        await run(console) { $0.runAll() }
        check("sqlserver console: :r asks for the file it includes once, then sends its text as a batch of its own",
              requested == ["included.sql"] && sent().filter { $0 == "SELECT 1" }.count == 2 && console.results.count == 2,
              requested.joined(separator: ", ") + " / " + sent().joined(separator: " | "))
        console.filePrompt = { _, _ in nil }
        try? FileManager.default.removeItem(at: file)

        // Parameters: asked for, sent apart from the SQL.
        var names: [String] = []
        console.parameterPrompt = { asked, _ in
            names = asked
            return ["@id": "2"]
        }
        await setScript(console, SampleSQLServerConsole.parameterSQL)
        SampleSQLServer.recorder.clear()
        await run(console) { $0.runAll() }
        let request = SampleSQLServer.recorder.requests.last { $0.sql == SampleSQLServerConsole.parameterSQL }
        check("sqlserver console: undeclared @names are asked for and sent as parameters, apart from the SQL",
              names == ["@id"] && request?.parameters.first?.name == "@id" && request?.parameters.first?.value == "2"
                  && console.results.first?.rows.first?.first == "Sam Ortiz",
              names.joined(separator: ", "))
        console.parameterPrompt = { _, _ in nil }
    }

    // MARK: Output

    private static func checkConsoleOutput(_ console: RelationalConsoleModel, controller: SQLServerWindowController, sent: () -> [String]) async {
        await setScript(console, SampleSQLServerConsole.procedureErrorSQL)
        await run(console) { $0.runAll() }
        check("sqlserver console: an error inside a procedure names it, its own line, and the batch that called it",
              console.messages.first?.header == "Msg 50000, Level 16, State 1, Procedure dbo.usp_PlaceOrder, Line 4 (called from the batch on line 1)",
              console.messages.first?.header ?? "")
        await setScript(console, "PRINT 'Hello from the sample server'")
        await run(console) { $0.runAll() }
        check("sqlserver console: PRINT shows its text alone, and a run that says nothing else is followed by its completion time",
              console.messages.first?.text == "Hello from the sample server" && console.messages.first?.header == nil)
        await setScript(console, "SELECT 1")
        await run(console) { $0.runAll() }
        check("sqlserver console: the first result comes to the front", console.pane == .result(console.results.first?.id ?? UUID()))
        await setScript(console, "USE analytics")
        await run(console) { $0.runAll() }
        check("sqlserver console: USE in a script moves the console to the database, without the server's note about it",
              console.database == "analytics" && !texts(console).contains { $0.contains("Changed database context") }
                  && texts(console).first == "Commands completed successfully.",
              texts(console).joined(separator: " | "))
        SampleSQLServer.recorder.clear()
        console.switchDatabase(to: "pugshop")
        _ = await waitFor { sent().contains("USE [pugshop]") && !console.isBusy }
        check("sqlserver console: the database chooser moves the console's session with USE", console.database == "pugshop" && sent() == ["USE [pugshop]"],
              sent().joined(separator: " | "))

        // Results as text.
        await setScript(console, SampleSQLServerConsole.twoResultsSQL)
        await run(console) { $0.runAll() }
        controller.showResultsAsText(nil)
        let text = console.transcriptText
        check("sqlserver console: Show Results as Text lays each result out in columns, with its count and the messages where they came",
              console.layout == .text && console.pane == .text && text.contains("Name") && text.contains("-----------") && text.contains("Pug Harness")
                  && text.contains("(4 rows affected)") && text.contains("Orders"),
              text)
        controller.showResultsAsGrid(nil)
        check("sqlserver console: …and Show Results as Grid puts the grids back", console.layout == .grid && console.pane == .result(console.results.first?.id ?? UUID()))
        controller.toggleResultsPane(nil)
        check("sqlserver console: Hide Results hides the panes, and the menu says Show Results",
              !console.showsResults && { let item = NSMenuItem(title: "Hide Results", action: #selector(RelationalWindowController.toggleResultsPane(_:)), keyEquivalent: "")
                  controller.updateConsoleItem(item); return item.title == "Show Results" }())
        controller.toggleResultsPane(nil)

        // Export and a cut value.
        let choices = console.exportChoices()
        check("sqlserver console: Export… offers the result in front, and the batch again when it only reads",
              choices.first?.title == "The 4 rows of Batch 1 · Result 1" && choices.contains { if case .query = $0.source { true } else { false } },
              choices.map(\.title).joined(separator: ", "))
        await setScript(console, SampleSQLServerConsole.cutValueSQL)
        await run(console) { $0.runAll() }
        if let result = console.results.first {
            check("sqlserver console: a value cut as it was read is marked, and can be read whole by its row's key",
                  result.grid.isTruncated(row: 0, column: 1) && console.canLoadWholeValue(in: result, column: 1))
            console.loadWholeValue(in: result, row: 0, column: 1, opensViewer: false)
            let whole = await waitFor { result.grid.value(row: 0, column: 1) == "Leave it with the neighbor." }
            check("sqlserver console: Load Whole Value puts the whole value in the cell", whole && !result.grid.isTruncated(row: 0, column: 1),
                  result.grid.value(row: 0, column: 1) ?? "nil")
        } else {
            check("sqlserver console: a value cut as it was read is marked, and can be read whole by its row's key", false)
        }
    }

    // MARK: Transactions

    private static func checkConsoleTransactions(_ console: RelationalConsoleModel, controller: SQLServerWindowController, sent: () -> [String]) async {
        console.setAutoCommit(false)
        await setScript(console, SampleSQLServerConsole.updateSQL)
        SampleSQLServer.recorder.clear()
        await run(console) { $0.runAll() }
        check("sqlserver console: with auto-commit off, a transaction begins before the first batch, and the badge says it's open",
              sent().first == "BEGIN TRANSACTION" && console.transactionStatus == .inTransaction && controller.canPerform(#selector(RelationalWindowController.commitTransaction(_:))),
              sent().joined(separator: " | "))
        SampleSQLServer.recorder.clear()
        controller.commitTransaction(nil)
        _ = await waitFor { !console.isBusy && console.transactionStatus == .idle }
        check("sqlserver console: Commit ends it", sent() == ["COMMIT TRANSACTION"] && console.transactionStatus == .idle, sent().joined(separator: " | "))
        await run(console) { $0.runAll() }
        SampleSQLServer.recorder.clear()
        controller.rollbackTransaction(nil)
        _ = await waitFor { !console.isBusy && console.transactionStatus == .idle }
        check("sqlserver console: Roll Back ends it too, even when the server rolled it back already",
              sent() == ["IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION"] && console.transactionStatus == .idle, sent().joined(separator: " | "))
        await setScript(console, "BEGIN TRANSACTION")
        SampleSQLServer.recorder.clear()
        await run(console) { $0.runAll() }
        check("sqlserver console: …but no transaction is begun before a batch that begins its own",
              sent() == ["BEGIN TRANSACTION"] && console.transactionStatus == .inTransaction, sent().joined(separator: " | "))
        console.rollBack()
        _ = await waitFor { !console.isBusy && console.transactionStatus == .idle }
        let update = SampleSQLServerConsole.updateSQL
        await setScript(console, update + "\nGO 3")
        SampleSQLServer.recorder.clear()
        await run(console) { $0.runAll() }
        check("sqlserver console: …a batch run three times (GO 3) runs each time in the transaction begun before its first run, as before",
              sent().map(SampleSQLServerData.key) == ["BEGIN TRANSACTION", update, update, update].map(SampleSQLServerData.key)
                  && console.transactionStatus == .inTransaction,
              sent().joined(separator: " | "))
        await setScript(console, "COMMIT TRANSACTION\nGO\n" + update)
        SampleSQLServer.recorder.clear()
        await run(console) { $0.runAll() }
        check("sqlserver console: …and once a batch ends the transaction, as the server says, the next batch begins another",
              sent().map(SampleSQLServerData.key) == ["COMMIT TRANSACTION", "BEGIN TRANSACTION", update].map(SampleSQLServerData.key)
                  && console.transactionStatus == .inTransaction,
              sent().joined(separator: " | "))
        console.rollBack()
        _ = await waitFor { !console.isBusy && console.transactionStatus == .idle }
        await setScript(console, SampleSQLServerConsole.doomedSQL)
        await run(console) { $0.runAll() }
        check("sqlserver console: a transaction an error doomed can only be rolled back",
              console.transactionStatus == .failed && !controller.canPerform(#selector(RelationalWindowController.commitTransaction(_:)))
                  && controller.canPerform(#selector(RelationalWindowController.rollbackTransaction(_:))),
              "\(console.transactionStatus)")
        console.rollBack()
        _ = await waitFor { !console.isBusy }

        // Closing with a transaction open asks first.
        await setScript(console, SampleSQLServerConsole.updateSQL)
        await run(console) { $0.runAll() }
        let workspace = controller.workspace
        guard let tab = workspace.tab(of: console) else { return }
        console.transactionPrompt = { .cancel }
        workspace.closeTab(tab.id)
        try? await Task.sleep(for: .milliseconds(200))
        check("sqlserver console: closing a console with a transaction open asks, and Cancel keeps it open",
              workspace.tab(of: console) != nil && console.transactionStatus == .inTransaction)
        let choice = await RelationalConsoleModel.askAboutTransactions(of: [console], ending: "Closing the tab", over: nil)
        SampleSQLServer.recorder.clear()
        console.transactionPrompt = { .commit }
        let settled = await RelationalConsoleModel.settle([console], .commit)
        check("sqlserver console: …Commit commits it first", choice == .cancel && settled && sent() == ["COMMIT TRANSACTION"] && console.transactionStatus == .idle,
              sent().joined(separator: " | "))
        console.transactionPrompt = { .cancel }
        console.setAutoCommit(true)
        _ = await waitFor { console.isAutoCommit }
    }

    // MARK: Tools

    private static func checkConsoleTools(_ console: RelationalConsoleModel, app: AppModel, controller: SQLServerWindowController, sent: () -> [String]) async {
        // Check Syntax: PARSEONLY around the batches.
        await setScript(console, "SELECT 1")
        SampleSQLServer.recorder.clear()
        await run(console) { $0.checkSyntax() }
        check("sqlserver console: Check Syntax sends PARSEONLY on, the batches, then off", sent() == ["SET PARSEONLY ON", "SELECT 1", "SET PARSEONLY OFF"],
              sent().joined(separator: " | "))

        // Session options: what's in effect, and sending a change.
        guard let support = console.support else { return }
        var options = SQLServerConsoleOptions.options(from: SQLServerSessionOptions())
        for index in options.indices where options[index].id == "ARITHABORT" { options[index].value = .flag(false) }
        for index in options.indices where options[index].id == "NOEXEC" { options[index].value = .flag(true) }
        SampleSQLServer.recorder.clear()
        await console.apply(options)
        check("sqlserver console: Session Options sends the SET options and reads what's in effect",
              sent().contains { $0.contains("SET ARITHABORT OFF") } && console.sessionOptionsInEffect["ANSI_NULLS"] == .flag(true)
                  && console.sessionOptionsInEffect["TRANSACTION ISOLATION LEVEL"] == .choice("READ COMMITTED"),
              sent().joined(separator: " | "))
        SampleSQLServer.recorder.clear()
        await run(console) { $0.runAll() }
        check("sqlserver console: an option sent around each run (NOEXEC) goes on before the run and off after it",
              sent() == ["SET NOEXEC ON", "SELECT 1", "SET NOEXEC OFF"], sent().joined(separator: " | "))
        var inEffect = console.sessionOptionsInEffect
        inEffect["NOCOUNT"] = .flag(true)
        let shown = SQLServerConsoleOptions.session(options, inEffect: inEffect)
        check("sqlserver console: Session Options starts from what's in effect on the session (a script's own SET), the rest being the console's own",
              shown.noCount && shown.noExec && shown.rowCount == 0 && shown.isolationLevel == .readCommitted)
        await console.apply(SQLServerConsoleOptions.options(from: SQLServerSessionOptions()))

        // Client statistics: a trial a run.
        controller.toggleClientStatistics(nil)
        await run(console) { $0.runAll() }
        await run(console) { $0.runAll() }
        check("sqlserver console: Include Client Statistics keeps each run as a trial", console.includesClientStatistics && console.trials.map(\.number) == [1, 2],
              "\(console.trials.count)")
        controller.resetClientStatistics(nil)
        controller.toggleClientStatistics(nil)
        check("sqlserver console: Reset Client Statistics starts the trials over", console.trials.isEmpty && !console.includesClientStatistics)

        // The history.
        let recorded = app.queries.history.entries(matching: "", kind: .sqlServer, database: "pugshop", collection: nil).first
        check("sqlserver console: each run goes in the history as a SQL Server query on its database",
              recorded.map { support.scriptText(of: $0.body) == "SELECT 1" } == true, recorded.map { "\($0.body)" } ?? "none")

        // Query Code.
        console.setQueryCodeLanguage("python")
        let code = console.queryCode ?? ""
        check("sqlserver console: Query Code writes the statement at the cursor as a program, with no password in it",
              code.contains("SELECT 1") && code.contains("MSSQL_PASSWORD") && code.contains("pyodbc"), code)

        await checkConsoleSettings(console, support: support, app: app)

        // Script files.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("puggledb-selftest-console.sql")
        console.write(to: file)
        let written = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        let opened = RelationalConsoleModel.openScript(at: file, in: controller.workspace, connection: console.connection, database: "pugshop", over: nil)
        check("sqlserver console: Save Script As… writes the script, and Open Script… opens a file in a new console named after it",
              written == "SELECT 1" && opened?.script == "SELECT 1" && opened?.tabTitle == "puggledb-selftest-console" && opened?.hasChanges == false,
              written)
        if let opened, let tab = controller.workspace.tab(of: opened) { controller.workspace.removeTab(tab.id) }
        try? FileManager.default.removeItem(at: file)
        if let tab = controller.workspace.tab(of: console) { controller.workspace.selectedTabID = tab.id }

        // Plans: an estimated plan in the console's Plan pane, an actual one during a run.
        await setScript(console, SampleSQLServerPlans.joinSQL)
        controller.explainQuery(nil)
        let planned = await waitFor { !console.isBusy && console.plan?.plan != nil }
        check("sqlserver console: Show Estimated Plan asks the Plans area for the statement's plan, in the console's Plan pane",
              planned && console.pane == .plan && console.plan?.isActual == false, "\(console.plan?.phase as Any)")
        controller.workspace.plans.setIncludesActualPlan(true, for: console)
        await run(console) { $0.runAll() }
        check("sqlserver console: with Include Actual Plan on, a run's plans go to the Plan pane, not the results",
              console.plan?.isActual == true && console.results.count == 1 && console.results.first?.columns.count == 4,
              "\(console.results.map(\.columns.count)) · \(console.plan?.phase as Any)")
        controller.workspace.plans.setIncludesActualPlan(false, for: console)
        console.setAutoCommit(false)
        await setScript(console, SampleSQLServerConsole.updateSQL)
        await run(console) { $0.runAll() }
        await setScript(console, SampleSQLServerPlans.joinSQL)
        controller.explainAnalyze(nil)
        _ = await waitFor { !console.isBusy }
        var problem = ""
        if case .failed(let message, _)? = console.plan?.phase { problem = message }
        check("sqlserver console: an actual plan while the console has a transaction open runs behind a savepoint, and the transaction stays open",
              console.plan?.isActual == true && console.plan?.rolledBack == true && console.transactionStatus == .inTransaction,
              problem + " · \(console.transactionStatus)")
        console.rollBack()
        _ = await waitFor { !console.isBusy }
        console.setAutoCommit(true)
    }

    // MARK: Editing help

    private static func checkConsoleEditing(_ console: RelationalConsoleModel) async {
        await setScript(console, "CREATE TABLE <schema_name, sysname, dbo>.<table_name, sysname, Pets> (id int);")
        var parameters: [RelationalTemplateParameter] = []
        console.templatePrompt = { asked in
            parameters = asked
            return ["schema_name": "dbo", "table_name": "Dogs"]
        }
        console.specifyTemplateValues()
        let filled = await waitFor { console.script == "CREATE TABLE dbo.Dogs (id int);" }
        check("sqlserver console: Specify Values asks for each template parameter, then puts the values in",
              filled && parameters.map(\.name) == ["schema_name", "table_name"] && parameters.last?.defaultValue == "Pets", console.script)
        console.templatePrompt = { _ in nil }

        await setScript(console, "")
        if let snippet = console.support?.snippets.first(where: { $0.id == "select" }) {
            console.insert(snippet)
            check("sqlserver console: Insert Snippet puts the snippet in with its first replacement point selected",
                  console.script.hasPrefix("SELECT TOP (100) *") && (console.script as NSString).substring(with: console.editorSelection) == "dbo.table_name",
                  console.script)
            console.endSnippetSession()
        } else {
            check("sqlserver console: Insert Snippet puts the snippet in with its first replacement point selected", false, "no select snippet")
        }

        let call = "SELECT DATEADD(day, "
        await setScript(console, call, selection: NSRange(location: (call as NSString).length, length: 0))
        console.scheduleSignatureHelp()
        let shown = await waitFor { console.signatureHelp != nil }
        check("sqlserver console: Parameter Info shows the call being typed, the parameter the cursor is on",
              shown && console.signatureHelp?.label.hasPrefix("DATEADD(") == true && console.signatureHelp?.activeParameter == 1,
              console.signatureHelp?.label ?? "none")

        _ = await waitFor { !console.isLoadingCompletions && !console.completionCatalog.objects.isEmpty }
        let dotted = "SELECT * FROM dbo."
        await setScript(console, dotted, selection: NSRange(location: (dotted as NSString).length, length: 0))
        let items = console.completions(cursor: (dotted as NSString).length).items.map(\.text)
        check("sqlserver console: completions offer the database's tables", items.contains("Customers") && items.contains("Orders"), items.joined(separator: ", "))

        await setScript(console, "select name from dbo.Customers")
        console.formatSQL()
        check("sqlserver console: Format SQL lays the statement out, keywords in capitals", console.script.hasPrefix("SELECT") && console.script.contains("FROM"),
              console.script)
    }

    // MARK: Read-only and production connections

    private static func checkConsoleSafety(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        let readOnly = SampleSQLServer.connection("Self-Test Console Read-Only", color: .green, isReadOnly: true)
        let production = SampleSQLServer.connection("Self-Test Console Production", color: .red, environment: .production)
        for saved in [readOnly, production] { try? await app.library.save(saved, secrets: ConnectionSecrets()) }
        let workspace = controller.workspace
        let readOnlyOpen = workspace.connect(readOnly)
        let productionOpen = workspace.connect(production)
        _ = await waitFor(10) { readOnlyOpen.session != nil && productionOpen.session != nil }

        let refusing = workspace.openConsole(in: readOnlyOpen, database: "pugshop", script: SampleSQLServerConsole.updateSQL)
        answerQuietly(refusing)
        _ = await waitFor { refusing.connectionState == .ready }
        let refusingSession = refusing.processID ?? -1
        SampleSQLServer.recorder.clear()
        await run(refusing) { $0.runAll() }
        let sentThere = SampleSQLServer.recorder.requests.filter { $0.processID == refusingSession }
        check("sqlserver console: a read-only connection's console refuses a change before anything is sent, saying why",
              sentThere.isEmpty && refusing.problem == "This connection is read-only, so it can’t run UPDATE." && refusing.editorProblemRange != nil,
              refusing.problem ?? "")

        let asking = workspace.openConsole(in: productionOpen, database: "pugshop", script: SampleSQLServerConsole.updateSQL)
        answerQuietly(asking)
        _ = await waitFor { asking.connectionState == .ready }
        var question = ""
        asking.confirmPrompt = { title, _, _ in
            question = title
            return false
        }
        let askingSession = asking.processID ?? -1
        SampleSQLServer.recorder.clear()
        await run(asking) { $0.runAll() }
        check("sqlserver console: a production connection's console asks before a run that changes data, and sends nothing when told no",
              question.contains("production") && SampleSQLServer.recorder.requests.filter { $0.processID == askingSession }.isEmpty, question)
        asking.confirmPrompt = { _, _, _ in true }
        await run(asking) { $0.runAll() }
        check("sqlserver console: …and runs it when told yes", asking.messages.contains { $0.text == "(1 row affected)" })
        for model in [refusing, asking] { if let tab = workspace.tab(of: model) { workspace.removeTab(tab.id) } }
        workspace.disconnect(readOnly.id)
        workspace.disconnect(production.id)
        workspace.treeSelection = .connection(connection.id)
        await app.library.delete([readOnly.id, production.id])
    }

    // MARK: Settings

    /// What consoles take from SQL Server's Settings (Results and Queries): read from settings of their own, then from
    /// the app's as a run uses them (put back after).
    private static func checkConsoleSettings(_ console: RelationalConsoleModel, support: any RelationalConsoleSupport, app: AppModel) async {
        let suite = "com.pugglesoft.PuggleDB.SelfTest.SQLServerConsoleSettings"
        if let defaults = UserDefaults(suiteName: suite) {
            defaults.removePersistentDomain(forName: suite)
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = AppSettings(defaults: defaults)
            let fresh = support.consolePreferences(in: settings)
            settings.sqlServer.resultsStyle = .text
            settings.sqlServer.textLayout = .commas
            settings.sqlServer.copiesHeaders = true
            settings.sqlServer.valueLimit = 0
            settings.sqlServer.showsCompletionTime = false
            settings.sqlServer.continuesAfterError = true
            settings.sqlServer.warnsAboutParameterLimit = false
            var options = SQLServerSessionOptions()
            options.noCount = true
            settings.sqlServer.sessionOptions = options
            support.keepQueryCodeLanguage(SQLServerQueryCode.Language.go.rawValue, in: settings)
            let changed = support.consolePreferences(in: settings)
            check("sqlserver console: consoles start as SQL Server's settings do: grids, aligned text, values cut at 65,535 characters, the completion time, "
                  + "the 2,100-parameter warning, SQL Server's session options",
                  !fresh.resultsAsText && fresh.textSeparator == nil && fresh.textColumnWidth == 256 && !fresh.copiesHeaders && fresh.maxValueLength == 65_535
                      && fresh.showsCompletionTime && !fresh.continuesAfterError && fresh.parameterLimit == 2_100
                      && fresh.sessionOptions == SQLServerConsoleOptions.options(from: SQLServerSessionOptions()))
            check("sqlserver console: …and follow them when they change: text with commas, headers copied, values whole, no completion time, Run All going on, "
                  + "no warning, NOCOUNT on, Query Code in Go",
                  changed.resultsAsText && changed.textSeparator == "," && changed.copiesHeaders && changed.maxValueLength == nil && !changed.showsCompletionTime
                      && changed.continuesAfterError && changed.parameterLimit == nil && SQLServerConsoleOptions.sessionOptions(from: changed.sessionOptions).noCount
                      && changed.queryCodeLanguage == SQLServerQueryCode.Language.go.rawValue)
        }

        // The app's own settings, as a run uses them.
        let sqlServer = app.settings.sqlServer
        let kept = (layout: sqlServer.textLayout, headers: sqlServer.copiesHeaders, time: sqlServer.showsCompletionTime, language: sqlServer.queryCodeLanguage)
        defer {
            sqlServer.textLayout = kept.layout
            sqlServer.copiesHeaders = kept.headers
            sqlServer.showsCompletionTime = kept.time
            sqlServer.queryCodeLanguage = kept.language
        }
        sqlServer.textLayout = .commas
        sqlServer.copiesHeaders = true
        sqlServer.showsCompletionTime = false
        await setScript(console, SampleSQLServerConsole.twoResultsSQL)
        await run(console) { $0.runAll() }
        let grid = console.results.first?.grid
        grid?.select(rows: IndexSet(integersIn: 0..<(grid?.rows.count ?? 0)))
        let copied = grid?.copyText() ?? ""
        check("sqlserver console: a run follows Settings: text results separated by commas, rows copied with their column names, no completion time",
              console.transcriptText.contains("Name,Price") && copied.hasPrefix("Name\tPrice") && !console.messages.contains { $0.kind == .completion }, copied)
        console.setQueryCodeLanguage(SQLServerQueryCode.Language.go.rawValue)
        check("sqlserver console: the language Query Code was shown in is kept in Settings for new consoles", sqlServer.queryCodeLanguage == .go)

        // More parameters than SQL Server takes in one request: asked first.
        var asked = ""
        console.confirmPrompt = { title, _, _ in
            asked = title
            return false
        }
        await setScript(console, "SELECT " + (1...2_101).map { "@p\($0)" }.joined(separator: ", "))
        SampleSQLServer.recorder.clear()
        await run(console) { $0.runAll() }
        let session = console.processID
        check("sqlserver console: a batch with more than 2,100 parameters asks first, and doesn't run when told not to",
              asked == "A batch uses 2,101 parameters" && !SampleSQLServer.recorder.requests.contains { $0.processID == session }, asked)
        console.confirmPrompt = { _, _, _ in false }
        await setScript(console, "SELECT 1")
    }

    // MARK: Execute Procedure

    private static func checkConsoleProcedures(controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        let workspace = controller.workspace
        guard let routine = SampleSQLServerData.merged.routines.first(where: { $0.kind == .procedure }), let support = connection.consoleSupport,
              let session = connection.session else { return }
        workspace.treeSelection = .node(connection.id, RelationalExplorerNode(id: "db:pugshop/routine:dbo.usp_PlaceOrder", kind: "procedure",
                                                                              title: "dbo.usp_PlaceOrder", symbol: "gearshape", database: "pugshop",
                                                                              target: .routine(routine)))
        check("sqlserver console: Execute Procedure… is there for a procedure the explorer has selected",
              controller.canPerform(#selector(RelationalWindowController.executeProcedure(_:))))
        let parameters = (try? await support.procedureParameters(of: routine, session: session)) ?? []
        check("sqlserver console: …with its parameters and their defaults",
              parameters.map(\.name) == ["@CustomerID", "@ProductID", "@Quantity"] && parameters.last?.hasDefault == true,
              parameters.map(\.name).joined(separator: ", "))
        let sheet = RelationalExecuteProcedureState(routine: routine, parameters: parameters, support: support)
        let waiting = sheet.waitingFor
        sheet.rows[0].text = "1"
        sheet.rows[1].isNull = true
        check("sqlserver console: Execute Procedure waits for a value or NULL where an empty one isn’t a number, but not where the default applies",
              waiting == ["@CustomerID", "@ProductID"] && sheet.waitingFor.isEmpty && sheet.script.contains("@CustomerID = 1")
                  && sheet.script.contains("@ProductID = NULL") && !sheet.script.contains("@Quantity"),
              "\(waiting) → \(sheet.waitingFor); \(sheet.script)")
        let console = RelationalConsoleModel.runProcedure(routine, parameters: parameters, arguments: ["@CustomerID": .value("1"), "@ProductID": .value("2")],
                                                          connection: connection, workspace: workspace)
        let ran = await waitFor(10) { console?.lastRun != nil }
        check("sqlserver console: Execute Procedure runs its EXEC in a new console, and shows the return value",
              ran && console?.script.contains("EXEC @return_value = [dbo].[usp_PlaceOrder]") == true && console?.script.contains("@CustomerID = 1") == true
                  && console?.results.first?.columns.first?.name == "Return Value",
              console?.script ?? "")
        if let console, let tab = workspace.tab(of: console) { workspace.removeTab(tab.id) }
        workspace.treeSelection = .connection(connection.id)
    }

    // MARK: Azure SQL Database

    private static func checkConsoleOnAzure(controller: SQLServerWindowController) async {
        let workspace = controller.workspace
        guard let azure = workspace.connections.first(where: { $0.isAzureSQLDatabase && $0.session != nil }) else { return }
        let console = workspace.openConsole(in: azure, database: "pugshop")
        answerQuietly(console)
        _ = await waitFor { console.connectionState == .ready }
        let first = console.processID
        console.switchDatabase(to: "analytics")
        let reconnected = await waitFor { console.connectionState == .ready && console.processID != first && console.processID != nil }
        check("sqlserver console: on Azure SQL Database, another database connects anew rather than USE", reconnected && console.database == "analytics",
              "\(first as Any) → \(console.processID as Any)")
        console.madeTemporaryTables = true
        var question = ""
        console.confirmPrompt = { title, message, _ in
            question = title + " " + message
            return false
        }
        console.switchDatabase(to: "pugshop")
        _ = await waitFor { !question.isEmpty }
        _ = await waitFor { console.database == "analytics" }
        check("sqlserver console: …warning first when the session has temporary tables, and staying when told no",
              question.contains("temporary tables") && console.database == "analytics", question)
        if let tab = workspace.tab(of: console) { workspace.removeTab(tab.id) }
    }

    // MARK: On a real server

    static func checkSQLServerConsole(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        let workspace = controller.workspace
        let console = workspace.openConsole(in: connection, database: "tempdb")
        answerQuietly(console)
        let ready = await waitFor(20) { console.connectionState == .ready && console.processID != nil }
        check("sqlserver console: a console on the real server opens its own session", ready, "\(console.connectionState)")
        guard ready else { return }
        await setScript(console, "SELECT @@SPID AS spid, (@@OPTIONS & 64) AS arithabort")
        await run(console) { $0.runAll() }
        let row = console.results.first?.rows.first
        check("sqlserver console: the session is the console's, with ARITHABORT on as interactive work has it",
              row?.first == console.processID.map(String.init) && row?.last == "64", row.map { $0.map { $0 ?? "NULL" }.joined(separator: ", ") } ?? "no row")

        let script = """
            CREATE TABLE #puggledb_t_console (id int PRIMARY KEY, note nvarchar(max));
            INSERT INTO #puggledb_t_console VALUES (1, REPLICATE(CAST(N'x' AS nvarchar(max)), 70000));
            GO
            PRINT 'tick';
            GO 2
            SELECT id, note FROM #puggledb_t_console;
            SELECT * FROM dbo.puggledb_t_missing;
            GO
            DROP TABLE #puggledb_t_console;
            """
        console.keepsGoingAfterErrors = true
        await setScript(console, script)
        await run(console, { $0.runAll() }, seconds: 30)
        let error = console.messages.first { $0.kind == .error }
        check("sqlserver console: the real server's error names the script's line", error?.header == "Msg 208, Level 16, State 1, Line 7",
              error.map { ($0.header ?? "") + " / " + $0.text } ?? "no error")
        check("sqlserver console: GO 2 runs PRINT twice, and counts read as SQL Server writes them",
              console.messages.filter { $0.text == "tick" }.count == 2 && texts(console).contains("(1 row affected)"), texts(console).joined(separator: " | "))
        check("sqlserver console: a value past the console's limit is cut and marked", console.results.first?.grid.isTruncated(row: 0, column: 1) == true)
        console.keepsGoingAfterErrors = false

        console.setAutoCommit(false)
        await setScript(console, "SELECT 1")
        await run(console) { $0.runAll() }
        check("sqlserver console: with auto-commit off, the real server's transaction events drive the badge", console.transactionStatus == .inTransaction)
        console.rollBack()
        _ = await waitFor { !console.isBusy && console.transactionStatus == .idle }
        check("sqlserver console: Roll Back ends it", console.transactionStatus == .idle)
        console.setAutoCommit(true)

        await setScript(console, "SELECT 1")
        await run(console) { $0.checkSyntax() }
        check("sqlserver console: Check Syntax passes a statement that's right", texts(console).first == "Commands completed successfully.",
              texts(console).joined(separator: " | "))

        controller.toggleClientStatistics(nil)
        await run(console) { $0.runAll() }
        check("sqlserver console: client statistics count the real run's round trips and bytes",
              (console.trials.last?.counters.roundTrips ?? 0) > 0 && (console.trials.last?.counters.bytesReceived ?? 0) > 0)
        controller.toggleClientStatistics(nil)

        await setScript(console, "WAITFOR DELAY '00:00:20'")
        console.runAll()
        try? await Task.sleep(for: .milliseconds(600))
        console.stop()
        let stopped = await waitFor(10) { !console.isBusy }
        check("sqlserver console: Stop ends a real WAITFOR at once", stopped && console.lastRun?.outcome == .stopped, "\(console.lastRun?.outcome as Any)")

        if let tab = workspace.tab(of: console) { workspace.removeTab(tab.id) }
        workspace.treeSelection = .connection(connection.id)
    }
}
#endif
