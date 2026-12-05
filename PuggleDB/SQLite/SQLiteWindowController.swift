import AppKit
import PuggleDBKit

/// A SQLite window, for SQLite database files (`DatabaseKind.sqlite`): the shared SQL window (`RelationalWindowController`:
/// explorer, consoles, tables, structures, plans, transfers, inspector and drawer) with SQLite's own parts added, each
/// area in an extension of its own: `+Console` (what SQLite adds to the shared consoles), `+Tools` (the integrity, quick
/// and foreign key checks, VACUUM and VACUUM INTO, ANALYZE, REINDEX, optimize, the WAL checkpoint, the database's settings
/// and properties) and `+Attach` (attaching other database files, and detaching them). Their commands, inspector panes,
/// drawer panels, toolbar buttons and menu items join the shared areas' through the overrides here.
///
/// A SQLite database is a file on this Mac: there's no server, no accounts and no processes, so the shared commands
/// about those are hidden in its windows (`unusedSharedCommands`). Its databases are SQLite's schema names: `main` (the
/// file), `temp`, and each attached file's name.
final class SQLiteWindowController: RelationalWindowController {
    init(app: AppModel) {
        super.init(app: app, kind: .sqlite, name: "SQLite")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: What SQLite's areas add

    override var panels: [RelationalPanel] {
        super.panels + sqliteToolsPanels
    }

    override var toolbarButtons: [RelationalToolbarButton] {
        super.toolbarButtons + sqliteToolsToolbarButtons
    }

    override class var kindMenuItems: [MenuBuilder.Extra] {
        sqliteAttachMenuItems + sqliteToolsMenuItems
    }

    /// The shared commands a SQLite database has no use for: batches, script commands and client statistics (each
    /// statement runs by itself, on this Mac), Check Syntax, session options and the server's plan options; schemas, and
    /// databases made or dropped with SQL (a database is a file: File ▸ New SQLite Database… makes one, and Attach
    /// Database… adds one to a connection); stored procedures. Hidden in SQLite windows' menu bar, and disabled.
    override class var unusedSharedCommands: Set<Selector> {
        sqliteConsoleUnusedCommands.union([
            #selector(newSchema(_:)), #selector(dropSchema(_:)), #selector(addDatabase(_:)), #selector(dropDatabase(_:)),
            #selector(executeProcedure(_:)), #selector(toggleActualPlan(_:)), #selector(toggleLiveQueryStatistics(_:)),
        ])
    }

    // MARK: SQLite's own objects

    /// SQLite has indexes and triggers, but no statistics objects, sequences, synonyms, schemas, types, stored
    /// procedures or functions of its own.
    override class var unusedNewObjectKinds: Set<String> {
        ["statistics", "sequence", "synonym", "schema", "type", "procedure", "function"]
    }

    override func canPerformAreaCommand(_ action: Selector) -> Bool? {
        canPerformSQLiteAttachCommand(action) ?? canPerformSQLiteExplorerCommand(action) ?? canPerformSQLiteToolsCommand(action)
            ?? super.canPerformAreaCommand(action)
    }

    override func updateAreaItems(_ menuItem: NSMenuItem) {
        super.updateAreaItems(menuItem)
        updateSQLiteToolsItem(menuItem)
    }

    // MARK: Connecting

    /// What the explorer says under a connection while its file opens.
    override func connectingMessage(for connection: RelationalOpenConnection) -> String { "Opening…" }
}
