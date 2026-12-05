import Foundation
import PuggleDBKit
import UniformTypeIdentifiers

/// SQLite's part of the shared plan views (`RelationalPlanSupport`), through the Kit's `SQLiteExplain` and
/// `SQLitePlanComparison`: estimated plans (EXPLAIN QUERY PLAN, with the planner's estimate of the rows each loop gives)
/// and actual ones (the statement runs behind a savepoint that's rolled back to, inside the console's transaction when
/// it has one open, and each step says how many times it ran and the rows it visited), plan files (PuggleDB's own JSON),
/// a console's own EXPLAIN QUERY PLAN, the steps' warnings (an automatic index, a sort or grouping no index spares, a
/// subquery run again for each row), and two plans compared by their shape. Its steps' icons are SF Symbols, by the
/// plan's icon keys.
///
/// SQLite keeps no plans by number, suggests no missing indexes and has no live statistics, so those parts of the shared
/// views stay empty (and Include Actual Plan and Live Query Statistics are hidden in SQLite windows).
nonisolated extension SQLiteDialect: RelationalPlanSupport {
    // MARK: Files and documents

    var planFileExtension: String { SQLiteExplain.fileExtension }

    var planFileKind: String { "SQLite plan" }

    var planSourceName: String { "Text" }

    /// SQLite's plan files are JSON of PuggleDB's own.
    var planFileTypes: [UTType]? { [.json] }

    var planFileSaveNote: String? { "PuggleDB opens it again in any SQLite window, with File ▸ Open Plan File…" }

    func plan(fromFile data: Data) throws -> RelationalPlan {
        try SQLiteExplain.plan(fromFile: data)
    }

    func plan(fromText text: String) throws -> RelationalPlan {
        try SQLiteExplain.plan(fromText: text)
    }

    func isPlanText(_ text: String) -> Bool {
        SQLiteExplain.isPlanText(text)
    }

    func fileData(of plan: RelationalPlan) -> Data {
        SQLiteExplain.fileData(of: plan)
    }

    func readableSource(of plan: RelationalPlan) -> String {
        SQLiteExplain.readableSource(of: plan)
    }

    // MARK: Runs

    /// A console's own EXPLAIN QUERY PLAN (its columns id, parent, notused and detail) opens as the console's plan.
    func isPlanColumns(_ columns: [RelationalColumn]) -> Bool {
        SQLiteExplain.isPlanColumns(columns)
    }

    /// EXPLAIN QUERY PLAN's results hold the estimated plan alone, whichever was asked for.
    func plan(fromResults results: [RelationalResult], isActual: Bool) throws -> RelationalPlan {
        try SQLiteExplain.plan(fromResults: results)
    }

    /// SQLite has no setting that sends a plan with each run.
    func batchesAroundRun(actualPlan: Bool, liveStatistics: Bool, session: any RelationalSession) -> (before: [String], after: [String]) { ([], []) }

    // MARK: Explaining

    func explain(_ batch: String, analyze: Bool, on connection: any RelationalConnection) async throws -> RelationalPlanExplanation {
        let explanation = try await SQLiteExplain.explain(batch, analyze: analyze, on: connection)
        return RelationalPlanExplanation(plan: explanation.plan, results: explanation.results, messages: explanation.messages,
                                         wasRolledBack: explanation.wasRolledBack)
    }

    /// In an open transaction the statement runs behind a savepoint that's rolled back to and released.
    var explainsInsideTransactions: Bool { true }

    /// A statement SQLite can't prepare can't run either.
    func offersActualPlan(after error: any Error) -> Bool { false }

    var rolledBackNote: String { SQLiteExplain.rolledBackNote }

    // MARK: Steps

    func operatorDescription(of node: RelationalPlanNode) -> String? {
        SQLiteExplain.description(ofSymbol: node.symbol)
    }

    func iconName(of node: RelationalPlanNode) -> String? {
        Self.planIcons[node.symbol]
    }

    /// An SF Symbol for each step's icon key: reading tables and indexes, subqueries and views, sorting, grouping and
    /// temporary b-trees, and combining rows.
    static let planIcons: [String: String] = [
        "queryPlan": "square.stack.3d.up", "tableScan": "tablecells", "indexScan": "list.bullet", "coveringIndexScan": "list.bullet.rectangle",
        "indexSearch": "magnifyingglass", "coveringIndexSearch": "magnifyingglass.circle", "rowidSearch": "key", "primaryKeySearch": "key.horizontal",
        "automaticIndex": "plus.magnifyingglass", "virtualTable": "puzzlepiece.extension", "constantRow": "c.square", "valuesScan": "list.number",
        "subqueryScan": "square.stack", "sort": "arrow.up.arrow.down", "groupBy": "sum", "distinct": "rectangle.compress.vertical",
        "temporaryBTree": "tablecells.badge.ellipsis", "subquery": "square.stack", "correlatedSubquery": "arrow.triangle.2.circlepath",
        "coroutine": "arrow.left.arrow.right", "materialize": "tray.full", "compound": "square.on.square", "multiIndexOr": "arrow.triangle.merge",
        "bloomFilter": "line.3.horizontal.decrease.circle", "inOperator": "list.bullet.indent", "recursive": "arrow.clockwise",
        "rightJoin": "arrow.right.to.line", "step": "circle",
    ]

    /// SQLite's plans don't suggest indexes.
    func missingIndexScript(_ index: RelationalMissingIndex) -> String { "" }

    // MARK: Comparing

    func compare(_ left: RelationalPlanStatement, _ right: RelationalPlanStatement, ignoringDatabase: Bool) -> [RelationalPlanMatch] {
        SQLitePlanComparison.compare(left, right, ignoringDatabase: ignoringDatabase).matches.map { match in
            RelationalPlanMatch(group: match.group, left: match.left, right: match.right)
        }
    }

    func differences(between left: RelationalPlanNode, and right: RelationalPlanNode) -> Set<String> {
        SQLitePlanComparison.differences(between: left, and: right)
    }

    // MARK: Plans the server keeps

    var storedPlansName: String? { nil }

    func storedQueries(matching text: String, in database: String, session: any RelationalSession) async throws -> [RelationalStoredQuery] { [] }

    func storedPlans(of query: Int, in database: String, session: any RelationalSession) async throws -> [RelationalStoredPlan] { [] }

    func storedPlan(_ id: Int, in database: String, session: any RelationalSession) async throws -> RelationalPlan {
        throw SQLitePlanError("SQLite doesn’t keep plans. Show the statement’s plan in a console instead.")
    }

    // MARK: Live statistics

    func supportsLiveStatistics(session: any RelationalSession) -> Bool { false }

    func liveStatisticsNote(session: any RelationalSession) -> String? { nil }

    func sessionID(of connection: any RelationalConnection) -> Int? { nil }

    func liveReadings(of sessionID: Int, in database: String, session: any RelationalSession, every interval: Duration)
        -> AsyncThrowingStream<RelationalLivePlanReading, any Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
