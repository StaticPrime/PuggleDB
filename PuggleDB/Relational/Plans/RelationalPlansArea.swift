import AppKit
import Observation
import PuggleDBKit

/// What the Plans area keeps for a SQL window (`RelationalWorkspaceModel.plans`): each console's plan (what its Plan
/// pane shows) and whether its runs include their actual plan (Query ▸ Include Actual Plan) and live statistics (Query
/// ▸ Include Live Query Statistics).
///
/// **For consoles.** ⇧⌘E and ⌥⇧⌘E are the Console area's; it asks here for the plan and shows the console's plan
/// document (`plan(for:)`) in its Plan pane with `RelationalPlanPane`:
/// - `explain(_:analyze:for:on:)` makes the plan of one batch on the console's own connection;
/// - around a run, `batchesAroundRun(for:)` says what to run before and after it, `runStarted(for:on:)` starts live
///   statistics, `isPlanResult(_:for:)` tells the plans among the results from rows, and `runFinished(for:results:)`
///   takes those plans as the console's plan and gives back the rest.
@Observable
final class RelationalPlansArea: RelationalAreaState {
    /// The inspector pane with the chosen operator's properties.
    static let propertiesPaneID = "plans.properties"

    @ObservationIgnored weak var workspace: RelationalWorkspaceModel?
    /// The consoles (by their tabs' IDs) whose runs include their actual plan, and those whose runs are watched live.
    private(set) var actualPlanConsoles: Set<UUID> = []
    private(set) var liveStatisticsConsoles: Set<UUID> = []
    /// Each console's plan, by its tab's ID.
    private(set) var consolePlans: [UUID: RelationalPlanDocument] = [:]
    /// The plan results a console's run has sent so far (a run of several batches sends some after each).
    @ObservationIgnored private var runPlanResults: [UUID: [RelationalResult]] = [:]
    @ObservationIgnored private var runBatches: [UUID: [String]] = [:]
    /// How often live statistics read a running query.
    @ObservationIgnored var liveInterval: Duration = .seconds(1)

    init(workspace: RelationalWorkspaceModel) {
        self.workspace = workspace
    }

    // MARK: What's in front

    /// The plan of what's in front: the selected plan tab's (a compared side's, the one chosen last), else the selected
    /// console's plan. The inspector's Properties pane and the plans commands act on it.
    var frontDocument: RelationalPlanDocument? {
        guard let tab = workspace?.selectedTab else { return nil }
        if let model = tab.model as? RelationalPlanTabModel { return model.document }
        if let model = tab.model as? RelationalPlanComparisonTabModel { return model.comparison.focusedDocument }
        if tab.area == .console { return consolePlans[tab.id] }
        return nil
    }

    /// The comparison in front, when a comparison tab is the selected tab.
    var frontComparison: RelationalPlanComparisonModel? {
        (workspace?.selectedTab?.model as? RelationalPlanComparisonTabModel)?.comparison
    }

    /// Every plan the window shows, for choosing one to compare: plan tabs and consoles' plans that have one.
    var openDocuments: [RelationalPlanDocument] {
        guard let workspace else { return [] }
        return workspace.tabs.compactMap { tab -> RelationalPlanDocument? in
            if let model = tab.model as? RelationalPlanTabModel { return model.document }
            if tab.area == .console { return consolePlans[tab.id] }
            return nil
        }
        .filter { $0.plan != nil }
    }

    // MARK: Consoles' choices

    private func tabID(of console: RelationalConsoleModel) -> UUID? {
        workspace?.tab(of: console)?.id
    }

    /// Whether the console's runs include their actual plan (Query ▸ Include Actual Plan).
    func includesActualPlan(_ console: RelationalConsoleModel) -> Bool {
        tabID(of: console).map(actualPlanConsoles.contains) ?? false
    }

    /// Whether the console's runs are watched with live statistics (Query ▸ Include Live Query Statistics).
    func includesLiveStatistics(_ console: RelationalConsoleModel) -> Bool {
        tabID(of: console).map(liveStatisticsConsoles.contains) ?? false
    }

    /// Turns the console's Include Actual Plan on or off.
    func setIncludesActualPlan(_ on: Bool, for console: RelationalConsoleModel) {
        guard let id = tabID(of: console) else { return }
        forgetClosedConsoles()
        if on { actualPlanConsoles.insert(id) } else { actualPlanConsoles.remove(id) }
    }

    /// Turns the console's Include Live Query Statistics on or off.
    func setIncludesLiveStatistics(_ on: Bool, for console: RelationalConsoleModel) {
        guard let id = tabID(of: console) else { return }
        forgetClosedConsoles()
        if on { liveStatisticsConsoles.insert(id) } else { liveStatisticsConsoles.remove(id) }
    }

    /// Whether the console's server can watch its runs live.
    func canWatchLive(_ console: RelationalConsoleModel) -> Bool {
        guard let session = console.connection.session, let support = console.connection.planSupport else { return false }
        return support.supportsLiveStatistics(session: session)
    }

    // MARK: Consoles' plans

    /// The plan the console's Plan pane shows; nil before it has one.
    func plan(for console: RelationalConsoleModel) -> RelationalPlanDocument? {
        tabID(of: console).flatMap { consolePlans[$0] }
    }

    /// The console's plan document, made the first time it's needed.
    private func document(for console: RelationalConsoleModel, title: String) -> RelationalPlanDocument {
        guard let id = tabID(of: console) else {
            return RelationalPlanDocument(title: title, support: console.connection.planSupport, connection: console.connection, database: console.database)
        }
        if let document = consolePlans[id] {
            document.title = title
            document.database = console.database
            return document
        }
        forgetClosedConsoles()
        let document = RelationalPlanDocument(title: title, support: console.connection.planSupport, connection: console.connection, database: console.database)
        consolePlans[id] = document
        return document
    }

    /// ⇧⌘E and ⌥⇧⌘E in a console: makes the plan of one batch (no GO lines) on the console's own connection, so its
    /// temporary tables and SET options count, and shows it as the console's plan. Estimated (`analyze` false), or
    /// actual: the batch runs inside a transaction that's rolled back. Returns the document, which says how it went (an
    /// estimated plan that fails for a temporary table the batch makes offers the actual plan instead).
    @discardableResult
    func explain(_ batch: String, analyze: Bool, for console: RelationalConsoleModel, on connection: any RelationalConnection) async
        -> RelationalPlanDocument {
        let document = document(for: console, title: analyze ? console.words.actualPlan : console.words.estimatedPlan)
        await document.make(batch, analyze: analyze, on: connection)
        return document
    }

    /// ⇧⌘E and ⌥⇧⌘E in one call: makes the plan of one batch on the console's own connection (as `explain` does) and
    /// shows it in the console's plan tab, opened the first time and brought forward after, which says what's happening
    /// while the plan is made. Returns the tab.
    @discardableResult
    func showPlan(of batch: String, analyze: Bool, for console: RelationalConsoleModel, on connection: any RelationalConnection) async
        -> RelationalPlanTabModel? {
        guard let workspace else { return nil }
        let document = document(for: console, title: analyze ? console.words.actualPlan : console.words.estimatedPlan)
        let identity = tabID(of: console).map { "plan:console:" + $0.uuidString }
        let tab: RelationalPlanTabModel
        if let identity, let existing = workspace.existingTab(identity, in: console.connection)?.model as? RelationalPlanTabModel,
           existing.document === document {
            tab = existing
        } else {
            tab = RelationalPlanTabModel(connection: console.connection, document: document, identity: identity)
            workspace.add(tab)
        }
        await document.make(batch, analyze: analyze, on: connection)
        return tab
    }

    /// What the console runs before and after a run, each a batch of its own on its own connection: SET STATISTICS XML
    /// ON and OFF on SQL Server when the run includes its actual plan (or, on SQL Server 2017, when it's watched live).
    func batchesAroundRun(for console: RelationalConsoleModel) -> (before: [String], after: [String]) {
        guard let support = console.connection.planSupport, let session = console.connection.session else { return ([], []) }
        let live = includesLiveStatistics(console) && support.supportsLiveStatistics(session: session)
        return support.batchesAroundRun(actualPlan: includesActualPlan(console), liveStatistics: live, session: session)
    }

    /// Whether a result set (by its columns, as they arrive) is a plan rather than rows: the console leaves it out of
    /// its results and hands it over in `runFinished`. In a MySQL window only while the console includes its actual plan
    /// or watches live statistics, which `runFinished` shows: a plan an EXPLAIN returns otherwise stays in the results,
    /// where its cell's Open Plan opens it. Other kinds take every plan result, as before.
    func isPlanResult(_ columns: [RelationalColumn], for console: RelationalConsoleModel) -> Bool {
        if console.connection.dialect?.kind.windowKind == .mySQL, !(includesActualPlan(console) || includesLiveStatistics(console)) {
            return false
        }
        return console.connection.planSupport?.isPlanColumns(columns) ?? false
    }

    /// A run of the console is about to start on its own connection: with Include Live Query Statistics on, its plan
    /// starts updating live (a second connection reads it every second). `firstBatch` is false for the later batches of
    /// a run of several, whose plans join the first's.
    func runStarted(for console: RelationalConsoleModel, on connection: any RelationalConnection, batch: String = "", firstBatch: Bool = true) {
        guard let id = tabID(of: console) else { return }
        if firstBatch {
            runPlanResults[id] = []
            runBatches[id] = []
        }
        if !batch.isEmpty { runBatches[id, default: []].append(batch) }
        guard includesLiveStatistics(console), let support = console.connection.planSupport, let session = console.connection.session,
              support.supportsLiveStatistics(session: session), let sessionID = support.sessionID(of: connection) else { return }
        let document = document(for: console, title: "Live Query Statistics")
        document.watch(sessionID: sessionID, database: console.database, session: session, interval: liveInterval)
    }

    /// A run of the console (or one batch of it) ended: the plans among its results (Include Actual Plan) become the
    /// console's plan, with every statement the run's batches planned so far; a live plan ends with them, or keeps its
    /// last reading. In a SQLite window, which has no Include Actual Plan, a console's own EXPLAIN QUERY PLAN becomes its
    /// estimated plan, and the Plan pane shows it when the run gave nothing else. Returns the results without the plans,
    /// for the console's grids.
    @discardableResult
    func runFinished(for console: RelationalConsoleModel, results: [RelationalResult]) async -> [RelationalResult] {
        guard let support = console.connection.planSupport else { return results }
        let plans = results.filter { support.isPlanColumns($0.columns) }
        let rest = results.filter { !support.isPlanColumns($0.columns) }
        guard let id = tabID(of: console) else { return rest }
        let watched = consolePlans[id]?.live != nil
        consolePlans[id]?.stopWatching()
        let ownPlan = console.connection.dialect?.kind.windowKind == .sqlite
        guard !plans.isEmpty, includesActualPlan(console) || watched || ownPlan else { return rest }
        runPlanResults[id, default: []] += plans
        let all = runPlanResults[id] ?? plans
        let document = document(for: console, title: ownPlan ? console.words.estimatedPlan : "Actual Plan")
        do {
            let plan = try await RelationalPlanDocument.read(results: all, support: support)
            document.finish(with: plan)
            document.remember(batch: runBatches[id].map { $0.count == 1 ? $0[0] : nil } ?? nil)
        } catch {
            document.fail(error.localizedDescription)
        }
        if ownPlan, console.results.isEmpty {
            console.showsResults = true
            console.pane = .plan
        }
        return rest
    }

    /// Lets go of what's kept for consoles whose tabs have closed.
    private func forgetClosedConsoles() {
        guard let workspace else { return }
        let open = Set(workspace.tabs.map(\.id))
        for (id, document) in consolePlans where !open.contains(id) {
            document.stop()
            consolePlans[id] = nil
        }
        actualPlanConsoles.formIntersection(open)
        liveStatisticsConsoles.formIntersection(open)
        runPlanResults = runPlanResults.filter { open.contains($0.key) }
        runBatches = runBatches.filter { open.contains($0.key) }
    }

    // MARK: RelationalAreaState

    func disconnected(_ connection: RelationalOpenConnection) {
        for document in consolePlans.values where document.connection === connection { document.stop() }
    }

    func close() {
        for document in consolePlans.values { document.stop() }
    }
}

extension RelationalWorkspaceModel {
    /// What the Plans area keeps for the window: consoles' plans and their Include Actual Plan and Live Query
    /// Statistics choices.
    var plans: RelationalPlansArea {
        areaState("plans.area") { RelationalPlansArea(workspace: self) }
    }
}
