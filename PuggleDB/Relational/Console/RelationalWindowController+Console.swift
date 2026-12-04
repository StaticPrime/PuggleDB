import AppKit
import PuggleDBKit
import SwiftUI

/// The SQL window's commands for consoles (Console area). The ones other windows have too (Run, Run All, Stop, Explain,
/// Save Query, Query History, Show Query Code, Format SQL, Comment, Commit, Roll Back) share their selectors, so one
/// menu item works in every window; the shared ones come here through `performConsoleCommand` when a console is the
/// selected tab. Run Batch, Check Syntax, Specify Values and the rest are the SQL windows' own.
extension RelationalWindowController {
    /// The selected tab's console, if it's one.
    var selectedConsole: RelationalConsoleModel? { workspace.selectedTab?.console }

    /// Whether a console command can run now; nil for a command that isn't the area's. The shared commands are asked
    /// only while a console is the selected tab.
    func canPerformConsoleCommand(_ action: Selector) -> Bool? {
        let console = selectedConsole
        let isIdle = console.map { !$0.isBusy } ?? false
        switch action {
        case #selector(runQuery(_:)), #selector(runScript(_:)), #selector(explainQuery(_:)), #selector(explainAnalyze(_:)):
            return isIdle
        case #selector(stopQuery(_:)):
            return console.map { $0.isBusy && $0.activity != .working && !$0.isStopping } ?? false
        case #selector(saveQuery(_:)), #selector(showQueryHistory(_:)), #selector(showQueryCode(_:)):
            return console != nil
        case #selector(runBatch(_:)), #selector(checkSyntax(_:)):
            return isIdle
        case #selector(formatSQL(_:)), #selector(toggleComment(_:)), #selector(specifyTemplateValues(_:)), #selector(insertSnippet(_:)),
             #selector(toggleScriptCommands(_:)), #selector(toggleClientStatistics(_:)), #selector(showResultsAsGrid(_:)),
             #selector(showResultsAsText(_:)), #selector(toggleResultsPane(_:)), #selector(saveScriptFile(_:)):
            return console != nil
        case #selector(showSessionOptions(_:)):
            return isIdle && console?.support != nil
        case #selector(refreshCompletions(_:)):
            return console?.connection.session != nil
        case #selector(commitTransaction(_:)):
            return console.map { $0.transactionStatus == .inTransaction && !$0.isBusy } ?? false
        case #selector(rollbackTransaction(_:)):
            return console.map { $0.hasOpenTransaction && !$0.isBusy } ?? false
        case #selector(openScriptFile(_:)):
            return selectedConnection?.session != nil
        case #selector(executeProcedure(_:)):
            return selectedProcedure != nil
        case #selector(newConsoleFromTemplate(_:)):
            return selectedConnection?.consoleSupport != nil
        case #selector(resetClientStatistics(_:)):
            return console.map { !$0.trials.isEmpty } ?? false
        case #selector(goToNextError(_:)):
            return console?.hasErrorLines ?? false
        default:
            return nil
        }
    }

    /// Sets a console command's item's title and checkmark just before it shows: Run Statement or Run Selection, Script
    /// Commands' and Include Client Statistics' checkmarks, how results show. The title starts as the menu bar's
    /// (`MenuBuilder.followedTitle`).
    func updateConsoleItem(_ menuItem: NSMenuItem) {
        let console = selectedConsole
        switch menuItem.action {
        case #selector(runQuery(_:)):
            guard let console else { return }
            menuItem.title = console.editorSelection.length > 0 ? "Run Selection" : "Run Statement"
        case #selector(runScript(_:)):
            if console != nil { menuItem.title = "Run All" }
        case #selector(toggleScriptCommands(_:)):
            menuItem.state = console?.usesScriptCommands == true ? .on : .off
        case #selector(toggleClientStatistics(_:)):
            menuItem.state = console?.includesClientStatistics == true ? .on : .off
        case #selector(showResultsAsGrid(_:)):
            menuItem.state = console?.layout == .grid ? .on : .off
        case #selector(showResultsAsText(_:)):
            menuItem.state = console?.layout == .text ? .on : .off
        case #selector(toggleResultsPane(_:)):
            menuItem.title = console?.showsResults == false ? "Show Results" : "Hide Results"
        default:
            break
        }
    }

    /// A shared command (`RelationalWindowController.sharedCommands`) for the selected console.
    func performConsoleCommand(_ action: Selector, sender: Any?) {
        guard let console = selectedConsole else { return }
        switch action {
        case #selector(runQuery(_:)): console.runAtCursor()
        case #selector(runScript(_:)): console.runAll()
        case #selector(stopQuery(_:)): console.stop()
        case #selector(explainQuery(_:)): console.explain(analyze: false)
        case #selector(explainAnalyze(_:)): console.explain(analyze: true)
        case #selector(showQueryCode(_:)):
            console.showsResults = true
            console.pane = .queryCode
        case #selector(saveQuery(_:)): saveQuery(of: console)
        case #selector(showQueryHistory(_:)): showHistory(of: console)
        default: break
        }
    }

    // MARK: Running

    /// Query ▸ Run Batch (⌃⌘↩): the batch the cursor is in, its `GO 3` included.
    @objc func runBatch(_ sender: Any?) { selectedConsole?.runBatchAtCursor() }

    /// Query ▸ Check Syntax (⌥⌘K): the selection or the script, checked by the server without running it.
    @objc func checkSyntax(_ sender: Any?) { selectedConsole?.checkSyntax() }

    /// Query ▸ Include Client Statistics: each run's packets, bytes, round trips and times, kept for comparison.
    @objc func toggleClientStatistics(_ sender: Any?) { selectedConsole?.toggleClientStatistics() }

    /// Query ▸ Reset Client Statistics: the console's trials start over.
    @objc func resetClientStatistics(_ sender: Any?) { selectedConsole?.resetClientStatistics() }

    /// Query ▸ Go to Next Error: the next error's line in the script.
    @objc func goToNextError(_ sender: Any?) { selectedConsole?.goToNextError() }

    /// Table ▸ Execute Procedure…: the selected procedure's parameters in a sheet, which writes and runs its EXEC.
    @objc func executeProcedure(_ sender: Any?) {
        guard let (connection, routine) = selectedProcedure else { return }
        RelationalConsoleModel.executeProcedure(routine, connection: connection, workspace: workspace, over: window)
    }

    /// The procedure the explorer has selected, with its connection.
    var selectedProcedure: (RelationalOpenConnection, RelationalRoutine)? {
        guard case .routine(let routine)? = workspace.treeSelection?.target, routine.kind == .procedure, let connection = selectedConnection,
              connection.session != nil, connection.consoleSupport != nil else { return nil }
        return (connection, routine)
    }

    // MARK: Editing

    @objc func formatSQL(_ sender: Any?) { selectedConsole?.formatSQL() }

    @objc func toggleComment(_ sender: Any?) { selectedConsole?.toggleComment() }

    /// Query ▸ Specify Values… (⇧⌘M): the template's `<name, type, value>` parameters in a sheet, then replaced.
    @objc func specifyTemplateValues(_ sender: Any?) { selectedConsole?.specifyTemplateValues() }

    /// Query ▸ Insert Snippet…: a snippet chosen from a list, put in at the cursor.
    @objc func insertSnippet(_ sender: Any?) { selectedConsole?.chooseSnippet() }

    /// Query ▸ Script Commands: the script's `:setvar`, `$(variables)`, `:r` and `:on error` lines, which PuggleDB handles
    /// before it sends the batches; off, a script that has one is refused.
    @objc func toggleScriptCommands(_ sender: Any?) { selectedConsole?.usesScriptCommands.toggle() }

    /// Query ▸ Session Options…: the console's SET options, sent when they change.
    @objc func showSessionOptions(_ sender: Any?) { selectedConsole?.showSessionOptions() }

    /// Query ▸ Refresh Completions: completions read the database's objects again.
    @objc func refreshCompletions(_ sender: Any?) { selectedConsole?.refreshCompletions() }

    /// File ▸ New Console from Template…: a template chosen from a list, in a new console on the selected database.
    @objc func newConsoleFromTemplate(_ sender: Any?) {
        guard let connection = selectedConnection, let support = connection.consoleSupport else { return }
        let database = selectedDatabase
        let templates = support.templates(for: connection.session)
        let syntax: any RelationalSyntax = connection.dialect ?? RelationalConsolePlainSyntax.shared
        Task { [weak self] in
            guard let self, let template = await RelationalConsoleSheets.chooseTemplate(templates, syntax: syntax, over: self.window) else { return }
            RelationalConsoleModel.open(template, in: self.workspace, connection: connection, database: database)
        }
    }

    // MARK: Results

    /// View ▸ Show Results as Grid (⌃⌘1).
    @objc func showResultsAsGrid(_ sender: Any?) { selectedConsole?.setLayout(.grid) }

    /// View ▸ Show Results as Text (⌃⌘2).
    @objc func showResultsAsText(_ sender: Any?) { selectedConsole?.setLayout(.text) }

    /// View ▸ Show or Hide Results (⇧⌘R).
    @objc func toggleResultsPane(_ sender: Any?) { selectedConsole?.showsResults.toggle() }

    // MARK: Transactions

    @objc func commitTransaction(_ sender: Any?) { selectedConsole?.commit() }

    @objc func rollbackTransaction(_ sender: Any?) { selectedConsole?.rollBack() }

    // MARK: Files

    /// File ▸ Open Script… (⇧⌘O): a .sql file in a new console on the selected database.
    @objc func openScriptFile(_ sender: Any?) {
        guard let connection = selectedConnection, connection.session != nil else { return }
        RelationalConsoleModel.openScript(in: workspace, connection: connection, database: selectedDatabase, over: window)
    }

    /// File ▸ Save Script As…: the console's script to a .sql file.
    @objc func saveScriptFile(_ sender: Any?) { selectedConsole?.saveScriptAs() }

    // MARK: Saved queries and history

    /// Save Query… (⌘S): the console's script as a saved query (the one it came from, when it did).
    func saveQuery(of console: RelationalConsoleModel) {
        guard let support = console.support else { return }
        SaveQuerySheet.show(body: support.queryBody(console.script), target: console.target, existing: console.savedQueryID,
                            suggestedName: "\(console.database) query", queries: app.queries, over: window) { id in console.markSaved(as: id) }
    }

    /// Query History… (⌘Y): the history of the console's kind of query, in a sheet; click an entry to put it in the
    /// editor.
    func showHistory(of console: RelationalConsoleModel) {
        guard let support = console.support else { return }
        let closer = SheetCloser()
        let list = QueryHistoryList(queries: app.queries, kind: support.queryBodyKind, database: console.database, collection: nil, hostWindow: window) { entry in
            if let text = support.scriptText(of: entry.body) { console.script = text }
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
        sheet.title = "\(support.queryBodyKind.displayName) History"
        sheet.styleMask = [.titled, .closable]
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }

    // MARK: Closing and quitting

    /// Before the window closes: consoles with transactions open ask whether to commit or roll them back. False when it
    /// asked (it closes the window itself once answered).
    func consolesAllowClose(_ sender: NSWindow) -> Bool {
        let open = workspace.tabs.compactMap(\.console).filter(\.hasOpenTransaction)
        guard !open.isEmpty else { return true }
        Task { [weak self] in
            let choice = await RelationalConsoleModel.askAboutTransactions(of: open, ending: "Closing the window", over: self?.window)
            guard await RelationalConsoleModel.settle(open, choice) else { return }
            self?.window?.performClose(nil)
        }
        return false
    }

    /// Before a connection disconnects: its consoles' open transactions are settled as asked, then `disconnect` goes
    /// ahead.
    func settleConsoles(of connection: RelationalOpenConnection, then disconnect: @escaping () -> Void) {
        let open = workspace.tabs.compactMap(\.console).filter { $0.connection === connection && $0.hasOpenTransaction }
        guard !open.isEmpty else { return disconnect() }
        Task { [weak self] in
            let choice = await RelationalConsoleModel.askAboutTransactions(of: open, ending: "Disconnecting", over: self?.presentingWindow)
            guard await RelationalConsoleModel.settle(open, choice) else { return }
            disconnect()
        }
    }

    // MARK: What the area adds to the window

    /// The inspector panes and drawer panels consoles offer.
    var consolePanels: [RelationalPanel] { [] }

    /// Menu items consoles add beyond the menu bar's own (they go at the end of their menus).
    static var consoleMenuItems: [MenuBuilder.Extra] {
        [
            MenuBuilder.Extra(menu: .file, item: MenuBuilder.item("New Console from Template…", #selector(newConsoleFromTemplate(_:)))),
            MenuBuilder.Extra(menu: .query, item: MenuBuilder.item("Go to Next Error", #selector(goToNextError(_:)))),
            MenuBuilder.Extra(menu: .query, item: MenuBuilder.item("Reset Client Statistics", #selector(resetClientStatistics(_:)))),
        ]
    }

    /// Toolbar buttons consoles add.
    var consoleToolbarButtons: [RelationalToolbarButton] { [] }
}

extension RelationalConsoleModel {
    /// Asks before PuggleDB quits with transactions open in consoles: quitting rolls them back. Nil when none is.
    static func confirmQuitting(_ app: AppModel) -> NSApplication.TerminateReply? {
        let open = app.relationalWindows.flatMap { $0.workspace.tabs.compactMap(\.console) }.filter(\.hasOpenTransaction)
        guard !open.isEmpty else { return nil }
        let alert = NSAlert()
        alert.messageText = open.count == 1 ? "A console has a transaction open." : "\(open.count) consoles have transactions open."
        alert.informativeText = open.count == 1
            ? "Quitting rolls it back, and its changes are lost. To keep them, cancel and commit first."
            : "Quitting rolls them back, and their changes are lost. To keep them, cancel and commit first."
        alert.addButton(withTitle: "Quit").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }
}
