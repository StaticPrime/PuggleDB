import Foundation
import PuggleDBKit

/// MySQL's part of the shared plan views (`RelationalPlanSupport`), through the Kit's `MySQLExplain` and
/// `MySQLPlanComparison`: estimated plans (`EXPLAIN FORMAT=JSON`, version 2 on 8.3 and later) and actual ones (`EXPLAIN
/// ANALYZE`, run inside a transaction that's rolled back, or after a savepoint when the console has a transaction open),
/// plan files (`.json`), a console's own EXPLAIN results, the steps' warnings (full scans, filesorts, temporary tables,
/// join buffers, joins without a condition), and two plans compared by their shape. Its steps' icons are SF Symbols, by
/// the plan's icon keys.
///
/// MySQL keeps no plans by number, suggests no missing indexes and can't show a running query's plan, so those parts of
/// the shared views stay empty (and Include Actual Plan and Live Query Statistics are hidden in MySQL windows).
nonisolated extension MySQLDialect: RelationalPlanSupport {
    // MARK: Files and documents

    var planFileExtension: String { MySQLExplain.fileExtension }

    var planFileKind: String { "MySQL plan" }

    var planSourceName: String { "JSON" }

    func plan(fromFile data: Data) throws -> RelationalPlan {
        try MySQLExplain.plan(fromFile: data)
    }

    func plan(fromText text: String) throws -> RelationalPlan {
        try MySQLExplain.plan(fromText: text)
    }

    func isPlanText(_ text: String) -> Bool {
        MySQLExplain.isPlanText(text)
    }

    func fileData(of plan: RelationalPlan) -> Data {
        MySQLExplain.fileData(of: plan)
    }

    func readableSource(of plan: RelationalPlan) -> String {
        MySQLExplain.readableSource(of: plan)
    }

    // MARK: Runs

    /// A console's own `EXPLAIN` (one column named EXPLAIN, or the traditional table's columns) opens as a plan.
    func isPlanColumns(_ columns: [RelationalColumn]) -> Bool {
        MySQLExplain.isPlanColumns(columns)
    }

    func plan(fromResults results: [RelationalResult], isActual: Bool) throws -> RelationalPlan {
        try MySQLExplain.plan(fromResults: results, isActual: isActual)
    }

    /// MySQL has no setting that sends a plan with each run.
    func batchesAroundRun(actualPlan: Bool, liveStatistics: Bool, session: any RelationalSession) -> (before: [String], after: [String]) { ([], []) }

    // MARK: Explaining

    func explain(_ batch: String, analyze: Bool, on connection: any RelationalConnection) async throws -> RelationalPlanExplanation {
        let explanation = try await MySQLExplain.explain(batch, analyze: analyze, dialect: self, on: connection)
        return RelationalPlanExplanation(plan: explanation.plan, results: explanation.results, messages: explanation.messages,
                                         wasRolledBack: explanation.wasRolledBack)
    }

    /// In an open transaction the statement runs behind a savepoint that's rolled back to and released.
    var explainsInsideTransactions: Bool { true }

    /// MySQL estimates any statement it can explain, temporary tables included.
    func offersActualPlan(after error: any Error) -> Bool { false }

    var rolledBackNote: String { MySQLExplain.rolledBackNote }

    // MARK: Steps

    func operatorDescription(of node: RelationalPlanNode) -> String? {
        MySQLExplain.description(ofSymbol: node.symbol)
    }

    func iconName(of node: RelationalPlanNode) -> String? {
        Self.planIcons[node.symbol]
    }

    /// An SF Symbol for each step's icon key: reading rows, joining, filtering and grouping, sorting and limiting,
    /// temporary results, and changes.
    static let planIcons: [String: String] = [
        "select": "square.stack.3d.up", "subquery": "square.stack", "union": "square.on.square", "removeDuplicates": "rectangle.compress.vertical",
        "tableScan": "tablecells", "temporaryTableScan": "tablecells.badge.ellipsis", "indexScan": "list.bullet", "indexRangeScan": "list.bullet.indent",
        "indexLookup": "magnifyingglass", "singleRowLookup": "key", "fullTextSearch": "text.magnifyingglass", "constantRow": "c.square",
        "zeroRows": "circle.slash",
        "nestedLoop": "repeat", "hashJoin": "number", "hash": "number.square",
        "filter": "line.3.horizontal.decrease.circle", "aggregate": "sum", "temporaryAggregate": "sum", "window": "rectangle.split.3x1",
        "sort": "arrow.up.arrow.down", "limit": "line.3.horizontal.decrease", "stream": "arrow.right.circle", "materialize": "tray.full",
        "update": "pencil", "delete": "minus.square", "insert": "plus.square",
    ]

    /// MySQL's plans don't suggest indexes.
    func missingIndexScript(_ index: RelationalMissingIndex) -> String { "" }

    // MARK: Comparing

    func compare(_ left: RelationalPlanStatement, _ right: RelationalPlanStatement, ignoringDatabase: Bool) -> [RelationalPlanMatch] {
        MySQLPlanComparison.compare(left, right, ignoringDatabase: ignoringDatabase).matches.map { match in
            RelationalPlanMatch(group: match.group, left: match.left, right: match.right)
        }
    }

    func differences(between left: RelationalPlanNode, and right: RelationalPlanNode) -> Set<String> {
        MySQLPlanComparison.differences(between: left, and: right)
    }

    // MARK: Plans the server keeps

    var storedPlansName: String? { nil }

    func storedQueries(matching text: String, in database: String, session: any RelationalSession) async throws -> [RelationalStoredQuery] { [] }

    func storedPlans(of query: Int, in database: String, session: any RelationalSession) async throws -> [RelationalStoredPlan] { [] }

    func storedPlan(_ id: Int, in database: String, session: any RelationalSession) async throws -> RelationalPlan {
        throw MySQLPlanError("MySQL doesn’t keep plans by number. Explain the statement in a console instead.")
    }

    // MARK: Live statistics

    func supportsLiveStatistics(session: any RelationalSession) -> Bool { false }

    func liveStatisticsNote(session: any RelationalSession) -> String? { nil }

    func sessionID(of connection: any RelationalConnection) -> Int? {
        (connection as? any MySQLConnection).map { Int($0.connectionID) }
    }

    func liveReadings(of sessionID: Int, in database: String, session: any RelationalSession, every interval: Duration)
        -> AsyncThrowingStream<RelationalLivePlanReading, any Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
