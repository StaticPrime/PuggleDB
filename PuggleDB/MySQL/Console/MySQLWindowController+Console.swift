import AppKit
import PuggleDBKit

/// What MySQL adds to the shared consoles (Console area): a console is the shared `RelationalConsoleModel`, which reaches
/// MySQL through the dialect's console support (`MySQLConsoleSupport.swift`: statements read with `DELIMITER`, MySQL's
/// messages and warnings, read-only refusals, `USE`, session settings, templates, snippets, Execute Procedure, Query
/// Code), and its commands (Run Statement ⌘↩, Run All ⇧⌘↩, Stop, Explain, Explain Analyze, Format SQL, Commit, Roll
/// Back, Session Options…) are the shared ones. The commands MySQL alone needs go here, checked by
/// `canPerformMySQLConsoleCommand`; the shared ones MySQL has no use for are listed in `mySQLConsoleUnusedCommands`.
extension MySQLWindowController {
    /// Whether one of MySQL's own console commands can run now; nil for a command that isn't the area's.
    func canPerformMySQLConsoleCommand(_ action: Selector) -> Bool? { nil }

    /// Sets one of the area's items' titles just before it shows. The title starts as the menu bar's
    /// (`MenuBuilder.followedTitle`).
    func updateMySQLConsoleItem(_ menuItem: NSMenuItem) {}

    /// The shared console commands a MySQL window has no use for, hidden from its menu bar and its consoles' “…” menus
    /// (`RelationalConsoleModel.offers`): SQL Server's batches (Run Batch, `GO`: MySQL sends every statement on its own),
    /// its script commands (`:setvar`: `DELIMITER` always works), its client statistics, and Check Syntax (MySQL can't
    /// check a statement without running it, so a console refuses it too: `syntaxCheckRefusal`).
    static var mySQLConsoleUnusedCommands: Set<Selector> {
        [#selector(runBatch(_:)), #selector(toggleScriptCommands(_:)), #selector(toggleClientStatistics(_:)), #selector(resetClientStatistics(_:)),
         #selector(checkSyntax(_:))]
    }

    /// The inspector panes and drawer panels the area adds to a MySQL window.
    var mySQLConsolePanels: [RelationalPanel] { [] }

    /// Menu items the area adds beyond the menu bar's own (at the end of their menus).
    static var mySQLConsoleMenuItems: [MenuBuilder.Extra] { [] }

    /// Toolbar buttons the area adds.
    var mySQLConsoleToolbarButtons: [RelationalToolbarButton] { [] }
}
