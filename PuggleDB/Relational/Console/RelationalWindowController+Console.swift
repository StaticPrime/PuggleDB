import AppKit
import PuggleDBKit
import SwiftUI

/// The SQL window's commands for consoles (Console area). The ones other windows have too (Run, Run All, Stop, Explain,
/// Save Query, Query History, Show Query Code, Format SQL, Comment, Commit, Roll Back) share their selectors, so one
/// menu item works in every window; the shared ones come here through `performConsoleCommand` when a console is the
/// selected tab. Run Batch, Check Syntax, Specify Values and the rest are the SQL windows' own. Until the Console area
/// builds them, they're disabled.
extension RelationalWindowController {
    /// The selected tab's console, if it's one.
    var selectedConsole: RelationalConsoleModel? { workspace.selectedTab?.console }

    /// Whether a console command can run now; nil for a command that isn't the area's. The shared commands are asked
    /// only while a console is the selected tab.
    func canPerformConsoleCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(runQuery(_:)), #selector(runScript(_:)), #selector(stopQuery(_:)), #selector(explainQuery(_:)),
             #selector(explainAnalyze(_:)), #selector(showQueryCode(_:)), #selector(saveQuery(_:)), #selector(showQueryHistory(_:)):
            return false
        case #selector(runBatch(_:)), #selector(formatSQL(_:)), #selector(toggleComment(_:)), #selector(commitTransaction(_:)),
             #selector(rollbackTransaction(_:)), #selector(checkSyntax(_:)), #selector(specifyTemplateValues(_:)), #selector(insertSnippet(_:)),
             #selector(toggleScriptCommands(_:)), #selector(showSessionOptions(_:)), #selector(refreshCompletions(_:)),
             #selector(toggleClientStatistics(_:)), #selector(showResultsAsGrid(_:)), #selector(showResultsAsText(_:)),
             #selector(toggleResultsPane(_:)), #selector(openScriptFile(_:)), #selector(saveScriptFile(_:)), #selector(executeProcedure(_:)):
            return false
        default:
            return nil
        }
    }

    /// Sets a console command's item's title and checkmark just before it shows (Run Statement or Run Selection, Script
    /// Commands' checkmark…). The title starts as the menu bar's (`MenuBuilder.followedTitle`).
    func updateConsoleItem(_ menuItem: NSMenuItem) {}

    /// A shared command (`RelationalWindowController.sharedCommands`) for the selected console.
    func performConsoleCommand(_ action: Selector, sender: Any?) {}

    // MARK: Running

    /// Query ▸ Run Batch (⌃⌘↩): the batch the cursor is in (`RelationalSyntax.batch(at:in:)`).
    @objc func runBatch(_ sender: Any?) {}

    /// Query ▸ Check Syntax (⌥⌘K): the selection or the script, checked by the server without running it.
    @objc func checkSyntax(_ sender: Any?) {}

    /// Query ▸ Include Client Statistics: each run's packets, bytes, round trips and times, kept for comparison.
    @objc func toggleClientStatistics(_ sender: Any?) {}

    /// Table ▸ Execute Procedure…: the selected procedure's parameters in a sheet, which writes and runs its EXEC.
    @objc func executeProcedure(_ sender: Any?) {}

    // MARK: Editing

    @objc func formatSQL(_ sender: Any?) {}

    @objc func toggleComment(_ sender: Any?) {}

    /// Query ▸ Specify Values… (⇧⌘M): the template's `<name, type, value>` parameters in a sheet, then replaced.
    @objc func specifyTemplateValues(_ sender: Any?) {}

    /// Query ▸ Insert Snippet…: a snippet chosen from a list, put in at the cursor.
    @objc func insertSnippet(_ sender: Any?) {}

    /// Query ▸ Script Commands: the script's `:setvar`, `$(variables)`, `:r` and `:on error` lines, which PuggleDB handles
    /// before it sends the batches.
    @objc func toggleScriptCommands(_ sender: Any?) {}

    /// Query ▸ Session Options…: the console's SET options, sent when they change.
    @objc func showSessionOptions(_ sender: Any?) {}

    /// Query ▸ Refresh Completions: completions read the database's objects again.
    @objc func refreshCompletions(_ sender: Any?) {}

    // MARK: Results

    /// View ▸ Show Results as Grid (⌃⌘1).
    @objc func showResultsAsGrid(_ sender: Any?) {}

    /// View ▸ Show Results as Text (⌃⌘2).
    @objc func showResultsAsText(_ sender: Any?) {}

    /// View ▸ Show or Hide Results (⇧⌘R).
    @objc func toggleResultsPane(_ sender: Any?) {}

    // MARK: Transactions

    @objc func commitTransaction(_ sender: Any?) {}

    @objc func rollbackTransaction(_ sender: Any?) {}

    // MARK: Files

    /// File ▸ Open Script… (⇧⌘O): a .sql file in a new console on the selected database.
    @objc func openScriptFile(_ sender: Any?) {}

    /// File ▸ Save Script As…: the console's script to a .sql file.
    @objc func saveScriptFile(_ sender: Any?) {}

    // MARK: Closing and quitting

    /// Before the window closes: consoles with transactions open ask whether to commit or roll them back. False when it
    /// asked (it closes the window itself once answered).
    func consolesAllowClose(_ sender: NSWindow) -> Bool { true }

    /// Before a connection disconnects: its consoles' open transactions are settled as asked, then `disconnect` goes
    /// ahead.
    func settleConsoles(of connection: RelationalOpenConnection, then disconnect: @escaping () -> Void) {
        disconnect()
    }

    // MARK: What the area adds to the window

    /// The inspector panes and drawer panels consoles offer.
    var consolePanels: [RelationalPanel] { [] }

    /// Menu items consoles add beyond the menu bar's own (they go at the end of their menus).
    static var consoleMenuItems: [MenuBuilder.Extra] { [] }

    /// Toolbar buttons consoles add.
    var consoleToolbarButtons: [RelationalToolbarButton] { [] }
}

extension RelationalConsoleModel {
    /// Asks before PuggleDB quits with transactions open in consoles: quitting rolls them back. Nil when none is.
    static func confirmQuitting(_ app: AppModel) -> NSApplication.TerminateReply? { nil }
}
