import AppKit
import PuggleDBKit
import SwiftUI

/// The PostgreSQL window's commands for the selected console. Those a MongoDB window has too (Run, Run All, Stop,
/// Explain, Save Query, Query History, Show Query Code) share its selectors, so one menu item works in either window;
/// Explain Analyze, Format, Comment, Commit and Roll Back are PostgreSQL's own.
extension PostgresWindowController {
    var selectedConsole: PostgresConsoleModel? { workspace.selectedTab?.console }

    /// Whether a console command is possible now, or nil for other commands.
    func canPerformConsoleCommand(_ action: Selector) -> Bool? {
        let console = selectedConsole
        switch action {
        case #selector(runQuery(_:)), #selector(runScript(_:)), #selector(explainQuery(_:)), #selector(explainAnalyze(_:)),
             #selector(formatSQL(_:)), #selector(toggleComment(_:)):
            return console.map { !$0.isBusy } ?? false
        case #selector(stopQuery(_:)):
            return console.map { $0.isBusy && $0.activity != .working } ?? false
        case #selector(saveQuery(_:)), #selector(showQueryHistory(_:)), #selector(showQueryCode(_:)):
            return console != nil
        case #selector(commitTransaction(_:)):
            return console.map { $0.transactionStatus == .inTransaction && !$0.isBusy } ?? false
        case #selector(rollbackTransaction(_:)):
            return console.map { $0.hasOpenTransaction && !$0.isBusy } ?? false
        default:
            return nil
        }
    }

    /// The shared items' titles as a console has them.
    func titleConsoleItem(_ menuItem: NSMenuItem) {
        switch menuItem.action {
        case #selector(runQuery(_:)):
            menuItem.title = (selectedConsole?.editorSelection.length ?? 0) > 0 ? "Run Selection" : "Run Statement"
        case #selector(runScript(_:)):
            menuItem.title = "Run All"
        default:
            break
        }
    }

    // MARK: Running

    /// Run All (⇧⌘↩): every statement, stopping at the first that fails.
    @objc func runScript(_ sender: Any?) { selectedConsole?.runAll() }

    @objc func explainQuery(_ sender: Any?) { selectedConsole?.explain(analyze: false) }

    @objc func explainAnalyze(_ sender: Any?) { selectedConsole?.explain(analyze: true) }

    @objc func showQueryCode(_ sender: Any?) { selectedConsole?.pane = .queryCode }

    // MARK: Editing

    @objc func formatSQL(_ sender: Any?) { selectedConsole?.formatSQL() }

    @objc func toggleComment(_ sender: Any?) { selectedConsole?.toggleComment() }

    // MARK: Transactions

    @objc func commitTransaction(_ sender: Any?) { selectedConsole?.commit() }

    @objc func rollbackTransaction(_ sender: Any?) { selectedConsole?.rollBack() }

    /// Before the window closes: consoles with transactions open ask whether to commit or roll them back.
    func shouldCloseWithConsoles() -> Bool {
        let open = workspace.tabs.compactMap(\.console).filter(\.hasOpenTransaction)
        guard !open.isEmpty else { return true }
        Task { [weak self] in
            let choice = await PostgresConsoleModel.ask(about: open, ending: "Closing the window", over: self?.window)
            guard await PostgresConsoleModel.settle(open, choice) else { return }
            self?.window?.performClose(nil)
        }
        return false
    }

    /// Before a connection disconnects: its consoles' open transactions are committed or rolled back as asked, then
    /// `disconnect` goes ahead.
    func settleConsoles(of connection: PostgresOpenConnection, then disconnect: @escaping () -> Void) {
        let open = workspace.tabs.compactMap(\.console).filter { $0.connection.id == connection.id && $0.hasOpenTransaction }
        guard !open.isEmpty else { return disconnect() }
        Task { [weak self] in
            let choice = await PostgresConsoleModel.ask(about: open, ending: "Disconnecting", over: self?.presentingWindow)
            guard await PostgresConsoleModel.settle(open, choice) else { return }
            disconnect()
        }
    }

    // MARK: Saved queries and history

    @objc func saveQuery(_ sender: Any?) {
        guard let console = selectedConsole else { return }
        SaveQuerySheet.show(body: .postgreSQL(console.script), target: console.target, existing: console.savedQueryID,
                            suggestedName: "\(console.database) query", queries: app.queries, over: window) { id in console.markSaved(as: id) }
    }

    /// The console's history, in a sheet: click an entry to put it in the editor.
    @objc func showQueryHistory(_ sender: Any?) {
        guard let console = selectedConsole else { return }
        let closer = SheetCloser()
        let list = QueryHistoryList(queries: app.queries, kind: .postgreSQL, database: console.database, collection: nil, hostWindow: window) { entry in
            if case .postgreSQL(let sql) = entry.body { console.script = sql }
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
        sheet.title = "\(QueryBody.Kind.postgreSQL.displayName) History"
        sheet.styleMask = [.titled, .closable]
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }
}

extension PostgresConsoleModel {
    /// Asks before PuggleDB quits with transactions open in consoles: quitting rolls them back. Nil when none is.
    static func confirmQuitting(_ app: AppModel) -> NSApplication.TerminateReply? {
        let open = app.postgresWindows.flatMap { $0.workspace.tabs.compactMap(\.console) }.filter(\.hasOpenTransaction)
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

    /// The table every column of a result comes from, when the catalog knows it: copied INSERTs name it.
    func relation(of result: PostgresConsoleResult) -> PGRelationRef? {
        let tables = Set(result.columns.map(\.tableOID))
        guard tables.count == 1, let oid = tables.first, oid != 0 else { return nil }
        return completionCatalog.relations.first { $0.oid == oid }?.ref
    }
}
