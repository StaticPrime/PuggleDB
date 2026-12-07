import AppKit
import PuggleDBKit

/// A Snowflake window, for Snowflake accounts (`DatabaseKind.snowflake`): the shared SQL window (`RelationalWindowController`:
/// explorer, consoles, tables, structures, inspector and drawer) with Snowflake's own parts added, each area in an
/// extension of its own: `+Session` (the toolbar's warehouse, role, database and schema pickers, and Connection ▸ Use
/// Warehouse…, Use Role…, Use Database… and Use Schema…) and `+Explorer` (what Snowflake adds to the explorer's menus,
/// and DROP and rename in Snowflake's words). Their commands, toolbar items and menu items join the shared areas' through
/// the overrides here.
///
/// Every connection in it is a signed-in Snowflake account (`SnowflakeSession`): browsing reads with SHOW and DESCRIBE,
/// which wake no warehouse; each console has a Snowflake session of its own.
final class SnowflakeWindowController: RelationalWindowController {
    init(app: AppModel) {
        super.init(app: app, kind: .snowflake, name: "Snowflake")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The session pickers' model (`+Session`).
    private(set) lazy var sessionModel = SnowflakeSessionModel(workspace: workspace)

    // MARK: What Snowflake's areas add

    override class var kindMenuItems: [MenuBuilder.Extra] {
        snowflakeSessionMenuItems
            + snowflakeStagesMenuItems
            + snowflakeOpsMenuItems
            + snowflakeAccessMenuItems
    }

    /// The shared commands Snowflake has no use for: batches and script commands (a run is one statement at a time, a
    /// Snowflake Scripting block's included), client statistics, Check Syntax and session options (ALTER SESSION in a
    /// console sets those), and plans sent with a run (Show Actual Plan runs a statement for its plan). Hidden in
    /// Snowflake windows' menu bar, and disabled.
    override class var unusedSharedCommands: Set<Selector> {
        [#selector(runBatch(_:)), #selector(toggleScriptCommands(_:)), #selector(toggleClientStatistics(_:)), #selector(resetClientStatistics(_:)),
         #selector(checkSyntax(_:)), #selector(showSessionOptions(_:)), #selector(toggleLiveQueryStatistics(_:)), #selector(toggleActualPlan(_:))]
    }

    /// Snowflake has no statistics objects, synonyms, types or triggers, and indexes only on hybrid tables (made with the
    /// table); procedures and functions start from templates, and sequences from a console's template (Create Sequence).
    override class var unusedNewObjectKinds: Set<String> {
        ["statistics", "synonym", "type", "trigger", "index", "sequence"]
    }

    override func canPerformAreaCommand(_ action: Selector) -> Bool? {
        canPerformSnowflakeSessionCommand(action) ?? canPerformSnowflakeExplorerCommand(action)
            ?? canPerformSnowflakeStagesCommand(action)
            ?? canPerformSnowflakeOpsCommand(action)
            ?? canPerformSnowflakeAccessCommand(action)
            ?? super.canPerformAreaCommand(action)
    }

    override var kindLeadingToolbarItems: [NSToolbarItem.Identifier] {
        [SnowflakeToolbarItem.session]
    }

    override func makeKindToolbarItem(_ identifier: NSToolbarItem.Identifier, willBeInserted: Bool) -> NSToolbarItem? {
        makeSnowflakeToolbarItem(identifier)
    }

    // MARK: Connecting

    /// What the explorer says under a connection while it signs in.
    override func connectingMessage(for connection: RelationalOpenConnection) -> String { "Signing in…" }

    /// A dynamic or Iceberg table is dropped and renamed as one (`DROP DYNAMIC TABLE`), though it opens like a table.
    override func ddlTarget(of node: RelationalExplorerNode) -> RelationalDefinitionTarget? {
        SnowflakeExplorerTree.ddlTarget(of: node)
    }
}
