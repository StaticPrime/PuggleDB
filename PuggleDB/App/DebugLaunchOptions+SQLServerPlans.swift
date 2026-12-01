#if DEBUG
import AppKit
import PuggleDBKit

/// The Plans area's launch options for SQL Server windows: `-DBSQLServerPlan…` options that show a plan, a comparison or Live Query Statistics for a screenshot. They run after `-DBConnect` has connected the window's first
/// sample connection (`connectSampleSQLServer`), with the database `-DBSQLServerDatabase` names (else the connection's
/// own). Prefix new options `-DBSQLServer`, and list them here:
/// - `-DBSQLServerPlan estimated|actual|parallel|batch|failed|live|compare|sheet`: a plan tab with the sample's join
///   (estimated, or actual), its parallel aggregate (actual, with a spill and parallelism), its batch of three
///   statements, an estimated plan that fails on a temporary table, a session's plan watched live, a comparison of
///   Query Store's two plans of the join, or the Compare Plans sheet;
/// - `-DBSQLServerPlanMode diagram|tree|xml`: how the plan shows;
/// - `-DBSQLServerPlanNode <id>`: the operator chosen (the first plan's, in a comparison); with `-DBSQLServerInspector
///   properties` the inspector shows its properties;
/// - `-DBSQLServerPlanStatement <n>`: the statement shown, from 1.
extension DebugLaunchOptions {
    static func applySQLServerPlansOptions(in controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) async {
        guard let screen = defaults.string(forKey: "DBSQLServerPlan"), let session = connection.session, let support = connection.planSupport else { return }
        let workspace = controller.workspace
        var document: RelationalPlanDocument?
        switch screen.lowercased() {
        case "estimated", "actual", "batch", "failed", "parallel":
            let sql = switch screen.lowercased() {
            case "batch": SampleSQLServerPlans.batchSQL
            case "failed": SampleSQLServerPlans.tempTableSQL
            case "parallel": SampleSQLServerPlans.parallelSQL
            default: SampleSQLServerPlans.joinSQL
            }
            let analyze = ["actual", "parallel"].contains(screen.lowercased())
            let made = RelationalPlanDocument(title: analyze ? "Actual Plan" : "Estimated Plan", support: support, connection: connection, database: database)
            workspace.add(RelationalPlanTabModel(connection: connection, document: made))
            if let own = try? await session.openConnection(to: database) {
                await made.make(sql, analyze: analyze, on: own)
            }
            document = made
        case "live":
            document = controller.watchLivePlan(sessionID: SampleSQLServerPlans.screenshotSessionID, database: database, title: "Live Query Statistics",
                                                in: connection)?.document
            for _ in 0..<80 where document?.plan == nil { try? await Task.sleep(for: .milliseconds(25)) }
        case "compare":
            controller.compareStoredPlans(SampleSQLServerPlans.storedPlanIDs.first, SampleSQLServerPlans.storedPlanIDs.second, in: database, connection: connection)
            for _ in 0..<80 where !(workspace.selectedTab?.model is RelationalPlanComparisonTabModel) { try? await Task.sleep(for: .milliseconds(25)) }
            document = (workspace.selectedTab?.model as? RelationalPlanComparisonTabModel)?.comparison.left
        case "sheet":
            controller.comparePlans(nil)
        default:
            break
        }
        guard let document else { return }
        switch defaults.string(forKey: "DBSQLServerPlanMode")?.lowercased() {
        case "tree": document.mode = .tree
        case "xml", "source": document.mode = .source
        default: break
        }
        if let statement = defaults.string(forKey: "DBSQLServerPlanStatement").flatMap(Int.init) {
            document.choose(statement: statement - 1)
        }
        if let node = defaults.string(forKey: "DBSQLServerPlanNode").flatMap(Int.init) {
            document.selectedNodeID = node
        }
        if let pane = defaults.string(forKey: "DBSQLServerInspector"), RelationalPlansArea.propertiesPaneID.hasSuffix(pane) {
            workspace.inspector.show(RelationalPlansArea.propertiesPaneID)
        }
    }
}
#endif
