import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Query Store tab of a database (Connection ▸ Query Store): its state and settings, and the seven reports (top
/// resource consuming, regressed, high variation, overall resource consumption, forced plans, wait statistics and a
/// tracked query) with a metric, a statistic and a time range; for a query, its plans over time in a chart, forcing
/// and unforcing them, its Query Store hints, and removing it. Plans open in the Plans area. Query Store keeps UTC
/// times; they're shown in this Mac's time zone.
@Observable
final class SQLServerQueryStoreTabModel: RelationalDatabaseTabModel {
    enum Report: String, CaseIterable, Identifiable {
        case topConsuming = "Top Resource Consuming Queries"
        case regressed = "Regressed Queries"
        case highVariation = "Queries With High Variation"
        case overall = "Overall Resource Consumption"
        case forcedPlans = "Queries With Forced Plans"
        case waits = "Query Wait Statistics"
        case tracked = "Tracked Queries"
        var id: Self { self }

        /// The report an explorer node names (`values["report"]`).
        init?(explorerKey: String) {
            switch explorerKey {
            case "topResourceConsumingQueries": self = .topConsuming
            case "regressedQueries": self = .regressed
            case "queriesWithHighVariation": self = .highVariation
            case "overallResourceConsumption": self = .overall
            case "queriesWithForcedPlans": self = .forcedPlans
            case "queryWaitStatistics": self = .waits
            case "trackedQueries": self = .tracked
            default: return nil
            }
        }

        /// Whether the report is chosen by metric and statistic.
        var hasMetric: Bool { [.topConsuming, .regressed, .highVariation, .tracked].contains(self) }
    }

    enum RangeChoice: String, CaseIterable, Identifiable {
        case hour = "Last Hour"
        case day = "Last Day"
        case week = "Last Week"
        case month = "Last Month"
        case custom = "Custom"
        var id: Self { self }
    }

    enum Bucket: String, CaseIterable, Identifiable {
        case hour = "By Hour"
        case day = "By Day"
        case week = "By Week"
        var id: Self { self }

        var component: Calendar.Component {
            switch self {
            case .hour: .hour
            case .day: .day
            case .week: .weekOfYear
            }
        }
    }

    static func identity(_ database: String) -> String { "sqlserver.querystore:" + database }

    let connection: RelationalOpenConnection
    let database: String
    @ObservationIgnored weak var hostWindow: NSWindow?
    @ObservationIgnored weak var controller: SQLServerWindowController?
    private(set) var status: SQLServerQueryStoreStatus?
    var report: Report = .topConsuming {
        didSet {
            guard report != oldValue else { return }
            selectedQueryID = nil
            // Overall resource consumption reads best over a month.
            if report == .overall, rangeChoice == .hour { rangeChoice = .month } else { loadReport() }
        }
    }
    var metric: SQLServerQueryStoreMetric = .duration {
        didSet { if metric != oldValue { loadReport() } }
    }
    var statistic: SQLServerQueryStoreStatistic = .total {
        didSet { if statistic != oldValue { loadReport() } }
    }
    var rangeChoice: RangeChoice = .hour {
        didSet { if rangeChoice != oldValue { loadReport() } }
    }
    var customStart = Date().addingTimeInterval(-86_400)
    var customEnd = Date()
    /// Regressed queries: the recent span, against the history.
    var recentChoice: RangeChoice = .hour {
        didSet { if recentChoice != oldValue { loadReport() } }
    }
    var historyChoice: RangeChoice = .week {
        didSet { if historyChoice != oldValue { loadReport() } }
    }
    var limit = 25 {
        didSet { if limit != oldValue { loadReport() } }
    }
    var bucket: Bucket = .day
    private(set) var queries: [SQLServerQueryStoreQueryStats] = []
    private(set) var regressions: [SQLServerQueryStoreRegression] = []
    private(set) var intervals: [SQLServerQueryStoreInterval] = []
    private(set) var forcedPlans: [SQLServerQueryStoreForcedPlan] = []
    private(set) var waitCategories: [SQLServerQueryStoreWaitCategory] = []
    var selectedWaitCategory: Int? {
        didSet { if selectedWaitCategory != oldValue { loadWaitingQueries() } }
    }
    private(set) var waitingQueries: [SQLServerQueryStoreQueryStats] = []
    /// Tracked Queries: what to find (a query's ID, or text it holds).
    var trackedSearch = ""
    private(set) var foundQueries: [SQLServerQueryStoreQueryStats] = []
    var selectedQueryID: Int64? {
        didSet { if selectedQueryID != oldValue { loadQuery() } }
    }
    private(set) var planPoints: [SQLServerQueryStorePlanPoint] = []
    private(set) var plans: [SQLServerQueryStorePlan] = []
    var selectedPlanID: Int64?
    /// The columns the lists are sorted by, the first first; none keeps Query Store's order.
    var queryOrder: [KeyPathComparator<SQLServerQueryStoreQueryStats>] = []
    var regressionOrder: [KeyPathComparator<SQLServerQueryStoreRegression>] = []
    var forcedPlanOrder: [KeyPathComparator<SQLServerQueryStoreForcedPlan>] = []
    var waitCategoryOrder: [KeyPathComparator<SQLServerQueryStoreWaitCategory>] = []
    var planOrder: [KeyPathComparator<SQLServerQueryStorePlan>] = []
    private(set) var queryText: String?
    private(set) var hints: [SQLServerQueryStoreHint] = []
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    var notice: (text: String, isError: Bool)?
    @ObservationIgnored private var loadCount = 0
    @ObservationIgnored private var queryLoadCount = 0

    init(connection: RelationalOpenConnection, database: String, controller: SQLServerWindowController?) {
        self.connection = connection
        self.database = database
        self.controller = controller
    }

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { "Query Store" }
    var tabSymbol: String { "chart.bar.xaxis" }
    var tabIdentity: String? { Self.identity(database) }

    var server: SQLServerServerInfo? { connection.sqlServerInfo }

    var canChange: Bool { !connection.isReadOnly }

    /// Whether Query Store hints can be set here (SQL Server 2022 and later, Azure).
    var offersHints: Bool { server.map { SQLServerQueryStore.hintsUnavailableReason(server: $0) == nil } ?? false }

    func refresh() {
        loadStatus()
        loadReport()
    }

    func close() {}

    func makeView(app: AppModel) -> AnyView { AnyView(SQLServerQueryStoreView(model: self)) }

    // MARK: Loading

    /// Reads Query Store's state and the report.
    func load() {
        loadStatus()
        loadReport()
    }

    func loadStatus() {
        guard let session = connection.sqlServerSession else { return }
        Task {
            do {
                status = try await SQLServerQueryStore.status(in: database, session: session)
            } catch {
                if connection.noteFailure(error) { return }
                notice = (SQLServerDataText.message(error), true)
            }
        }
    }

    static func range(_ choice: RangeChoice, customStart: Date, customEnd: Date) -> SQLServerQueryStoreTimeRange {
        switch choice {
        case .hour: .lastHour
        case .day: .lastDay
        case .week: .lastWeek
        case .month: .lastMonth
        case .custom: .custom(DateInterval(start: min(customStart, customEnd), end: max(customStart, customEnd)))
        }
    }

    var range: SQLServerQueryStoreTimeRange { Self.range(rangeChoice, customStart: customStart, customEnd: customEnd) }

    /// Reads the report showing, with its choices.
    func loadReport() {
        guard let session = connection.sqlServerSession else { return }
        isLoading = true
        loadCount += 1
        let count = loadCount
        let (report, metric, statistic, range, limit, database) = (report, metric, statistic, range, limit, database)
        let recent = Self.range(recentChoice, customStart: customStart, customEnd: customEnd)
        let history = Self.range(historyChoice, customStart: customStart, customEnd: customEnd)
        Task {
            defer {
                if count == loadCount {
                    isLoading = false
                    hasLoaded = true
                }
            }
            do {
                switch report {
                case .topConsuming:
                    let found = try await SQLServerQueryStore.topQueries(in: database, metric: metric, statistic: statistic, range: range, limit: limit, session: session)
                    guard count == loadCount else { return }
                    queries = found
                    selectFirstQuery(found.map(\.queryID))
                case .highVariation:
                    let found = try await SQLServerQueryStore.highVariationQueries(in: database, metric: metric, range: range, limit: limit, session: session)
                    guard count == loadCount else { return }
                    queries = found
                    selectFirstQuery(found.map(\.queryID))
                case .regressed:
                    let found = try await SQLServerQueryStore.regressedQueries(in: database, metric: metric, statistic: statistic, recent: recent, history: history,
                                                                               limit: limit, session: session)
                    guard count == loadCount else { return }
                    regressions = found
                    selectFirstQuery(found.map(\.queryID))
                case .overall:
                    let found = try await SQLServerQueryStore.intervals(in: database, range: range, session: session)
                    guard count == loadCount else { return }
                    intervals = found
                case .forcedPlans:
                    let found = try await SQLServerQueryStore.forcedPlans(in: database, session: session)
                    guard count == loadCount else { return }
                    forcedPlans = found
                    selectFirstQuery(found.map(\.plan.queryID))
                case .waits:
                    let found = try await SQLServerQueryStore.waitCategories(in: database, range: range, session: session)
                    guard count == loadCount else { return }
                    waitCategories = found
                    if selectedWaitCategory == nil || !found.contains(where: { $0.category == selectedWaitCategory }) {
                        selectedWaitCategory = found.first?.category
                    } else {
                        loadWaitingQueries()
                    }
                case .tracked:
                    if selectedQueryID != nil { loadQuery() }
                }
                if offersHints, let found = try? await SQLServerQueryStore.hints(in: database, session: session), count == loadCount { hints = found }
            } catch {
                guard count == loadCount else { return }
                if connection.noteFailure(error) { return }
                notice = (SQLServerDataText.message(error), true)
            }
        }
    }

    private func selectFirstQuery(_ ids: [Int64]) {
        if let selectedQueryID, ids.contains(selectedQueryID) {
            loadQuery()
        } else {
            selectedQueryID = ids.first
        }
    }

    /// The queries that waited most in the selected category.
    func loadWaitingQueries() {
        guard let category = selectedWaitCategory, let session = connection.sqlServerSession else {
            waitingQueries = []
            return
        }
        let (range, database, limit) = (range, database, limit)
        Task {
            do {
                let found = try await SQLServerQueryStore.queries(waitingIn: category, in: database, range: range, limit: limit, session: session)
                guard category == selectedWaitCategory else { return }
                waitingQueries = found
                selectFirstQuery(found.map(\.queryID))
            } catch {
                if connection.noteFailure(error) { return }
                notice = (SQLServerDataText.message(error), true)
            }
        }
    }

    /// The selected query's plans over the range, its plans and its text.
    func loadQuery() {
        guard let id = selectedQueryID, let session = connection.sqlServerSession else {
            planPoints = []
            plans = []
            queryText = nil
            return
        }
        queryLoadCount += 1
        let count = queryLoadCount
        let (metric, database) = (metric == .waitTime ? SQLServerQueryStoreMetric.duration : metric, database)
        let range: SQLServerQueryStoreTimeRange = report == .tracked || report == .forcedPlans ? .lastWeek : range
        Task {
            do {
                async let points = SQLServerQueryStore.planSummary(of: id, in: database, metric: metric, range: range, session: session)
                async let found = SQLServerQueryStore.plans(of: id, in: database, session: session)
                async let text = SQLServerQueryStore.queryText(id, in: database, session: session)
                let (readPoints, readPlans, readText) = try await (points, found, text)
                guard count == queryLoadCount else { return }
                planPoints = readPoints
                plans = readPlans
                queryText = readText
                if selectedPlanID == nil || !readPlans.contains(where: { $0.planID == selectedPlanID }) {
                    selectedPlanID = readPlans.first(where: \.isForced)?.planID ?? readPlans.last?.planID
                }
            } catch {
                guard count == queryLoadCount else { return }
                if connection.noteFailure(error) { return }
                notice = (SQLServerDataText.message(error), true)
            }
        }
    }

    /// Tracked Queries: finds the query typed (an ID), or the queries whose text holds it.
    func findTracked() {
        let text = trackedSearch.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, let session = connection.sqlServerSession else { return }
        if let id = Int64(text) {
            foundQueries = []
            selectedQueryID = id
            return
        }
        let database = database
        Task {
            do {
                foundQueries = try await SQLServerQueryStore.findQueries(containing: text, in: database, session: session)
                selectedQueryID = foundQueries.first?.queryID
            } catch {
                if connection.noteFailure(error) { return }
                notice = (SQLServerDataText.message(error), true)
            }
        }
    }

    /// Track: the selected query in the Tracked Queries report.
    func trackSelected() {
        guard let id = selectedQueryID else { return }
        trackedSearch = String(id)
        report = .tracked
        selectedQueryID = id
    }

    // MARK: What's selected

    var selectedPlan: SQLServerQueryStorePlan? { plans.first { $0.planID == selectedPlanID } }

    var selectedHints: [SQLServerQueryStoreHint] { hints.filter { $0.queryID == selectedQueryID } }

    /// Whether a Tools menu command can run now.
    func canPerform(_ action: Selector) -> Bool {
        switch action {
        case #selector(SQLServerWindowController.showQueryStoreSettings(_:)): return status != nil
        case #selector(SQLServerWindowController.forceQueryStorePlan(_:)): return canChange && selectedPlan.map { !$0.isForced } == true
        case #selector(SQLServerWindowController.unforceQueryStorePlan(_:)): return canChange && selectedPlan?.isForced == true
        default: return false
        }
    }

    // MARK: Actions

    /// Force Plan: the selected plan, forced for its query.
    func forceSelectedPlan() {
        guard let plan = selectedPlan, !plan.isForced, let session = connection.sqlServerSession else { return }
        let sql = SQLServerQueryStore.forcePlanSQL(query: plan.queryID, plan: plan.planID, server: server)
        let database = database
        SQLServerDataReview.present(title: "Force plan \(plan.planID) for query \(plan.queryID)?",
                                    message: "SQL Server uses this plan for the query from now on, until it’s unforced (or can’t be used any more).",
                                    action: "Force Plan", connection: connection, database: database, mode: .together, over: hostWindow, build: { _ in [sql] },
                                    perform: { _ in try await SQLServerQueryStore.run(sql, in: database, action: "force the plan", session: session) },
                                    done: { [weak self] in
                                        self?.notice = ("Plan \(plan.planID) is forced for query \(plan.queryID).", false)
                                        self?.loadQuery()
                                        if self?.report == .forcedPlans { self?.loadReport() }
                                    })
    }

    /// Unforce Plan.
    func unforceSelectedPlan() {
        guard let plan = selectedPlan, plan.isForced, let session = connection.sqlServerSession else { return }
        let sql = SQLServerQueryStore.unforcePlanSQL(query: plan.queryID, plan: plan.planID)
        let database = database
        SQLServerDataReview.present(title: "Unforce plan \(plan.planID) for query \(plan.queryID)?", message: "SQL Server chooses the query’s plan itself again.",
                                    action: "Unforce Plan", connection: connection, database: database, mode: .together, over: hostWindow, build: { _ in [sql] },
                                    perform: { _ in try await SQLServerQueryStore.run(sql, in: database, action: "unforce the plan", session: session) },
                                    done: { [weak self] in
                                        self?.loadQuery()
                                        if self?.report == .forcedPlans { self?.loadReport() }
                                    })
    }

    /// Remove Query…: forgets the query with its plans and statistics.
    func removeSelectedQuery() {
        guard let id = selectedQueryID, let session = connection.sqlServerSession else { return }
        let sql = SQLServerQueryStore.removeQuerySQL(id)
        let database = database
        SQLServerDataReview.present(title: "Remove query \(id) from Query Store?", message: "Its plans and statistics go too; it’s captured again when it runs.",
                                    action: "Remove Query", destructive: true, connection: connection, database: database, mode: .together, risk: .delete,
                                    over: hostWindow, build: { _ in [sql] },
                                    perform: { _ in try await SQLServerQueryStore.run(sql, in: database, action: "remove the query", session: session) },
                                    done: { [weak self] in
                                        self?.selectedQueryID = nil
                                        self?.loadReport()
                                    })
    }

    /// Set Hints…: replaces the selected query's Query Store hints with an OPTION clause typed (checked first).
    func setHints() {
        guard offersHints, let id = selectedQueryID, let session = connection.sqlServerSession else { return }
        let current = selectedHints.first?.hints ?? "OPTION(RECOMPILE)"
        Task { [weak self] in
            guard let self else { return }
            guard let typed = await askForText("Query Store hints for query \(id)",
                                               "An OPTION clause, such as OPTION(RECOMPILE, MAXDOP 1). It replaces any hints set before.",
                                               value: current, action: "Continue", over: hostWindow) else { return }
            if let problem = SQLServerQueryStore.hintsProblem(typed) {
                notice = (problem, true)
                return
            }
            let sql = SQLServerQueryStore.setHintsSQL(query: id, hints: typed)
            let database = database
            SQLServerDataReview.present(title: "Set query \(id)’s hints?", message: "SQL Server adds them to the query each time it compiles it.",
                                        action: "Set Hints", connection: connection, database: database, mode: .together, over: hostWindow, build: { _ in [sql] },
                                        perform: { _ in try await SQLServerQueryStore.run(sql, in: database, action: "set the hints", session: session) },
                                        done: { [weak self] in self?.loadReport() })
        }
    }

    /// Clear Hints….
    func clearHints() {
        guard offersHints, let id = selectedQueryID, let session = connection.sqlServerSession else { return }
        let sql = SQLServerQueryStore.clearHintsSQL(query: id)
        let database = database
        SQLServerDataReview.present(title: "Clear query \(id)’s hints?", message: "", action: "Clear Hints", connection: connection, database: database,
                                    mode: .together, over: hostWindow, build: { _ in [sql] },
                                    perform: { _ in try await SQLServerQueryStore.run(sql, in: database, action: "clear the hints", session: session) },
                                    done: { [weak self] in self?.loadReport() })
    }

    /// Open Plan: the plan in a plan tab of its own (the Plans area's).
    func openPlan(_ planID: Int64) {
        guard let controller = controller ?? connection.dataWindowController else { return }
        controller.openStoredPlan(Int(planID), in: database, connection: connection)
    }

    /// The two plans Compare Plans compares: the selected one and the query's forced plan (or, when the selected one is
    /// forced or none is, the plan before it, else after it). Nil when the query has one plan.
    var comparisonPair: (Int64, Int64)? {
        guard plans.count > 1, let selected = selectedPlan ?? plans.last else { return nil }
        if let forced = plans.first(where: \.isForced), forced.planID != selected.planID { return (forced.planID, selected.planID) }
        guard let index = plans.firstIndex(where: { $0.planID == selected.planID }) else { return nil }
        let other = index > 0 ? plans[index - 1] : plans[index + 1]
        return (other.planID, selected.planID)
    }

    /// Compare Plans: two of the query's plans side by side, their matching parts lined up (the Plans area's).
    func comparePlans() {
        guard let pair = comparisonPair, let controller = controller ?? connection.dataWindowController else { return }
        controller.compareStoredPlans(Int(pair.0), Int(pair.1), in: database, connection: connection)
    }

    /// Opens the selected query's text in a console on the database.
    func openQueryInConsole() {
        guard let text = queryText, let workspace = connection.workspace else { return }
        workspace.openConsole(in: connection, database: database, script: text)
    }

    func copyQueryText() {
        if let queryText { SQLServerDataText.copy(queryText) }
    }

    /// Query Store Settings…: the settings sheet, which reads the state again once applied.
    func editSettings() {
        guard let status else { return }
        SQLServerQueryStoreSettingsModel.present(connection: connection, database: database, status: status, over: hostWindow) { [weak self] read in
            self?.status = read
            self?.loadReport()
        }
    }

    /// Purge…: everything Query Store collected in the database, deleted.
    func purge() {
        guard let server, let session = connection.sqlServerSession else { return }
        let sql = SQLServerQueryStore.purgeSQL(database: database, server: server)
        let database = database
        SQLServerDataReview.present(title: "Purge “\(database)”’s Query Store?", message: "Every query, plan and statistic it collected is deleted. This can’t be undone.",
                                    action: "Purge", destructive: true, connection: connection, database: database, risk: .bulk, over: hostWindow,
                                    build: { _ in [sql] }, perform: { _ in try await SQLServerQueryStore.purge(database: database, session: session) },
                                    done: { [weak self] in
                                        self?.notice = ("Query Store was purged.", false)
                                        self?.refresh()
                                    })
    }

    // MARK: Words

    /// A metric's value in its unit: "12.4 ms", "1,024 KB", "35".
    func valueText(_ value: Double, metric: SQLServerQueryStoreMetric? = nil) -> String {
        let metric = metric ?? self.metric
        switch metric.unit {
        case "ms": return SQLServerDataTime.milliseconds(value)
        case "KB": return value.formatted(.number.precision(.fractionLength(0...1))) + " KB"
        default: return value.formatted(.number.precision(.fractionLength(0...1)))
        }
    }

    /// What the status line says.
    var statusText: String {
        guard let status else { return "" }
        let actual = status.actualState.replacingOccurrences(of: "_", with: "-").lowercased()
        return "Query Store is \(actual): \(status.currentSizeMB.formatted()) of \(status.settings.maxSizeMB.formatted()) MB used."
    }
}
