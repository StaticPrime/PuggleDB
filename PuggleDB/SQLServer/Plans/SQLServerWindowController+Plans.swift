import AppKit
import PuggleDBKit

/// SQL Server's own ways into the Plans area, for its other areas: a cached plan by its plan handle (Server Status'
/// expensive queries), on top of the shared ones (`openPlan(text:…)`, `openStoredPlan`, `compareStoredPlans`,
/// `watchLivePlan`).
extension SQLServerWindowController {
    /// Opens the plan cache's plan of a statement (its plan handle and offsets, as `sys.dm_exec_query_stats` gives them;
    /// 0 and -1 for the whole batch) in a tab of its own; says what went wrong in an alert.
    func openCachedPlan(handle: String, statementStart: Int = 0, statementEnd: Int = -1, title: String = "Cached Plan", database: String,
                        in connection: RelationalOpenConnection) {
        guard let session = connection.session, let support = connection.planSupport else { return }
        Task { [weak self] in
            do {
                let plan = try await SQLServerPlanSources.cachedPlan(handle: handle, statementStart: statementStart, statementEnd: statementEnd,
                                                                     in: database, session: session)
                guard let self else { return }
                let document = RelationalPlanDocument(title: title, plan: plan, support: support, connection: connection, database: database)
                self.workspace.add(RelationalPlanTabModel(connection: connection, document: document))
            } catch {
                if connection.noteFailure(error) { return }
                tell("The Plan Couldn’t Be Opened", error.localizedDescription, over: self?.window)
            }
        }
    }
}
