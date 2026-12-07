import Foundation
import PuggleDBKit
import UniformTypeIdentifiers

/// Snowflake's part of the shared plan views (`RelationalPlanSupport`), through the Kit's `SnowflakeExplain` and
/// `SnowflakePlanComparison`: estimated plans (EXPLAIN USING JSON: each step's operations with their objects, expressions
/// and the partitions and bytes a scan is assigned) and actual ones (the statement runs with the result cache off, an
/// INSERT, UPDATE, DELETE or MERGE inside a transaction that's rolled back, and its operator statistics are read: rows in
/// and out, each operator's share of the time, pruning and spilling), plan files (PuggleDB's own JSON, and EXPLAIN USING
/// JSON's object), and two plans compared by their shape. Operators' icons are SF Symbols, by the plan's icon keys.
///
/// Snowflake keeps no plans by number here (a past query's profile is query history's), suggests no indexes, and has no
/// live statistics or plans sent with each run, so those parts of the shared views stay empty (and Include Actual Plan
/// and Live Query Statistics are hidden in Snowflake windows).
nonisolated extension SnowflakeDialect: RelationalPlanSupport {
    // MARK: Files and documents

    var planFileExtension: String { SnowflakeExplain.fileExtension }

    var planFileKind: String { "Snowflake plan" }

    var planSourceName: String { "JSON" }

    var planFileTypes: [UTType]? { [.json] }

    var planFileSaveNote: String? { "PuggleDB opens it again in any Snowflake window, with File ▸ Open Plan File…" }

    func plan(fromFile data: Data) throws -> RelationalPlan {
        try SnowflakeExplain.plan(fromFile: data)
    }

    func plan(fromText text: String) throws -> RelationalPlan {
        try SnowflakeExplain.plan(fromText: text)
    }

    func isPlanText(_ text: String) -> Bool {
        SnowflakeExplain.isPlanText(text)
    }

    func fileData(of plan: RelationalPlan) -> Data {
        SnowflakeExplain.fileData(of: plan)
    }

    func readableSource(of plan: RelationalPlan) -> String {
        SnowflakeExplain.readableSource(of: plan)
    }

    // MARK: Runs

    /// A console's own EXPLAIN or GET_QUERY_OPERATOR_STATS shows as rows.
    func isPlanColumns(_ columns: [RelationalColumn]) -> Bool { false }

    func plan(fromResults results: [RelationalResult], isActual: Bool) throws -> RelationalPlan {
        try SnowflakeExplain.plan(fromResults: results)
    }

    /// Snowflake sends no plan with a run.
    func batchesAroundRun(actualPlan: Bool, liveStatistics: Bool, session: any RelationalSession) -> (before: [String], after: [String]) { ([], []) }

    // MARK: Explaining

    func explain(_ batch: String, analyze: Bool, on connection: any RelationalConnection) async throws -> RelationalPlanExplanation {
        let explanation = try await SnowflakeExplain.explain(batch, analyze: analyze, on: connection)
        return RelationalPlanExplanation(plan: explanation.plan, results: explanation.results, messages: explanation.messages,
                                         wasRolledBack: explanation.wasRolledBack)
    }

    /// A statement Snowflake can't plan can't run either.
    func offersActualPlan(after error: any Error) -> Bool { false }

    var rolledBackNote: String { SnowflakeExplain.rolledBackNote }

    // MARK: Operators

    func operatorDescription(of node: RelationalPlanNode) -> String? {
        SnowflakeExplain.description(ofSymbol: node.symbol) ?? (node.symbol.lowercased().contains("join") ? SnowflakeExplain.description(ofSymbol: "join") : nil)
    }

    func iconName(of node: RelationalPlanNode) -> String? {
        Self.planIcons[node.symbol] ?? (node.symbol.lowercased().contains("join") ? "arrow.triangle.merge" : nil)
    }

    /// An SF Symbol for each operation's icon key: reading tables, stages and reused results, filtering, joining,
    /// grouping and sorting, writing rows, and the query's steps.
    static let planIcons: [String: String] = [
        "tableScan": "tablecells", "indexScan": "list.bullet", "externalScan": "externaldrive", "internalObject": "tray.full", "valuesClause": "list.number",
        "generator": "sparkles", "filter": "line.3.horizontal.decrease", "joinFilter": "line.3.horizontal.decrease.circle", "join": "arrow.triangle.merge",
        "cartesianJoin": "square.grid.3x3", "aggregate": "sum", "groupingSets": "sum", "windowFunction": "function", "sort": "arrow.up.arrow.down",
        "sortWithLimit": "arrow.up.arrow.down.circle", "limit": "number", "flatten": "rectangle.expand.vertical", "unionAll": "square.on.square",
        "withClause": "curlybraces", "withReference": "arrow.uturn.backward", "result": "checkmark.rectangle", "projection": "rectangle.split.3x1",
        "insert": "plus.rectangle", "update": "pencil", "delete": "trash", "merge": "arrow.triangle.branch", "unload": "square.and.arrow.up",
        "steps": "square.stack.3d.up",
    ]

    /// Snowflake's plans don't suggest indexes.
    func missingIndexScript(_ index: RelationalMissingIndex) -> String { "" }

    // MARK: Comparing

    func compare(_ left: RelationalPlanStatement, _ right: RelationalPlanStatement, ignoringDatabase: Bool) -> [RelationalPlanMatch] {
        SnowflakePlanComparison.compare(left, right, ignoringDatabase: ignoringDatabase).matches.map { match in
            RelationalPlanMatch(group: match.group, left: match.left, right: match.right)
        }
    }

    func differences(between left: RelationalPlanNode, and right: RelationalPlanNode) -> Set<String> {
        SnowflakePlanComparison.differences(between: left, and: right)
    }

    // MARK: Plans the server keeps

    var storedPlansName: String? { nil }

    func storedQueries(matching text: String, in database: String, session: any RelationalSession) async throws -> [RelationalStoredQuery] { [] }

    func storedPlans(of query: Int, in database: String, session: any RelationalSession) async throws -> [RelationalStoredPlan] { [] }

    func storedPlan(_ id: Int, in database: String, session: any RelationalSession) async throws -> RelationalPlan {
        throw SnowflakePlanError("Snowflake doesn’t keep plans by number. Open a past query’s profile from query history instead.")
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
