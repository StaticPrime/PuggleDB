import AppKit
import PuggleDBKit

/// An Amazon Redshift window, for provisioned clusters and Serverless workgroups (`DatabaseKind.redshift`): the shared SQL
/// window (`RelationalWindowController`: explorer, consoles, tables, structures, inspector and drawer) with Redshift's own
/// parts added, each area in an extension of its own:
/// - `+Session` (`Session/`): the toolbar's database and schema pickers, and Connection ▸ Use Database… and Use Schema….
/// - `+Explorer` (`Explorer/`): what Redshift adds to the explorer's menus and Details pane, gathered from the areas below.
/// - `+Catalog`, `+DDL`, `+Query`, `+Transfer`, `+Ops`, `+Health`, `+Access`, `+Sharing`, `+Cluster` and `+SignIn`, each
///   in its own folder: the explorer's tree and the facts it shows; the structure tab, scripts and rebuilds; table tabs
///   and plans; moving data, with COPY and UNLOAD; running queries, sessions, locks, history and WLM; table health with
///   VACUUM and ANALYZE; users, groups, roles and grants; external schemas and datashares; the cluster's or workgroup's
///   status and tools; and signing in.
///
/// Each area's menu items, commands and explorer items join the shared areas' through the overrides here and in
/// `+Explorer`: `redshift<Area>MenuItems`, `canPerformRedshift<Area>Command(_:)`, `openRedshift<Area>Node` and
/// `addRedshift<Area>Items`.
///
/// Every connection in it is a signed-in Redshift session (`RedshiftSession`) to one database; a console that switches
/// databases connects again. Nothing here sends SQL the person didn't ask for: on Serverless every query is billed.
final class RedshiftWindowController: RelationalWindowController {
    init(app: AppModel) {
        super.init(app: app, kind: .redshift, name: "Redshift")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The session pickers' model (`+Session`).
    private(set) lazy var sessionModel = RedshiftSessionModel(workspace: workspace)

    // MARK: What Redshift's areas add

    override class var kindMenuItems: [MenuBuilder.Extra] {
        let areas: [[MenuBuilder.Extra]] = [
            redshiftSessionMenuItems,
            redshiftCatalogMenuItems,
            redshiftDDLMenuItems,
            redshiftQueryMenuItems,
            redshiftTransferMenuItems,
            redshiftOpsMenuItems,
            redshiftHealthMenuItems,
            redshiftAccessMenuItems,
            redshiftSharingMenuItems,
            redshiftClusterMenuItems,
            redshiftSignInMenuItems,
        ]
        return areas.flatMap { $0 }
    }

    /// The shared commands Redshift has no use for: batches and script commands (a console runs one statement at a
    /// time), client statistics, Check Syntax (Redshift can't check a statement without running it), and plans sent with
    /// a run. Hidden in Redshift windows' menu bar, and disabled. Query ▸ Session Options… stays: a console's query group
    /// is one of its session's options.
    override class var unusedSharedCommands: Set<Selector> {
        [#selector(runBatch(_:)), #selector(toggleScriptCommands(_:)), #selector(toggleClientStatistics(_:)), #selector(resetClientStatistics(_:)),
         #selector(checkSyntax(_:)), #selector(toggleLiveQueryStatistics(_:)), #selector(toggleActualPlan(_:))]
    }

    /// Redshift has no indexes, statistics objects, sequences, synonyms, types or triggers: a table's IDENTITY column
    /// numbers its rows, and its sort and distribution keys are part of the table.
    override class var unusedNewObjectKinds: Set<String> {
        ["index", "statistics", "sequence", "synonym", "type", "trigger"]
    }

    /// The first area that knows the command answers for it.
    override func canPerformAreaCommand(_ action: Selector) -> Bool? {
        let areas: [(Selector) -> Bool?] = [
            canPerformRedshiftSessionCommand,
            canPerformRedshiftExplorerCommand,
            canPerformRedshiftCatalogCommand,
            canPerformRedshiftDDLCommand,
            canPerformRedshiftQueryCommand,
            canPerformRedshiftTransferCommand,
            canPerformRedshiftOpsCommand,
            canPerformRedshiftHealthCommand,
            canPerformRedshiftAccessCommand,
            canPerformRedshiftSharingCommand,
            canPerformRedshiftClusterCommand,
            canPerformRedshiftSignInCommand,
        ]
        for area in areas {
            if let answer = area(action) { return answer }
        }
        return super.canPerformAreaCommand(action)
    }

    /// The Session area's database and schema pickers, after Disconnect.
    override var kindLeadingToolbarItems: [NSToolbarItem.Identifier] {
        [RedshiftToolbarItem.session]
    }

    override func makeKindToolbarItem(_ identifier: NSToolbarItem.Identifier, willBeInserted: Bool) -> NSToolbarItem? {
        makeRedshiftSessionToolbarItem(identifier)
    }

    // MARK: Connecting

    /// What the explorer says under a connection while it signs in.
    override func connectingMessage(for connection: RelationalOpenConnection) -> String { "Signing in…" }
}
