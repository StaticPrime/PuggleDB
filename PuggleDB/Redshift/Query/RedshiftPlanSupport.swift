import Foundation
import PuggleDBKit
import UniformTypeIdentifiers

/// Redshift's part of the shared plan views (`RelationalPlanSupport`), through the Kit's `RedshiftExplain` and
/// `RedshiftPlanComparison`: estimated plans (EXPLAIN's text: each operation with where it runs, its cost, rows and width,
/// how a join moves rows between the slices, and the warnings Redshift adds) and actual ones (the statement runs with the
/// result cache off, an INSERT, UPDATE, DELETE, MERGE or CREATE TABLE AS inside a transaction that's rolled back, and
/// what Redshift recorded of the run is read from its SYS views: each child query's plan, each step's rows, bytes,
/// spills and skew, and on a provisioned cluster its memory, disk use and alerts), plan files (PuggleDB's own JSON, and
/// EXPLAIN's text), and two plans compared by their shape. Operations' icons are SF Symbols, by the plan's icon keys.
///
/// An actual plan runs on the connection it's asked on, in the transaction that connection has open: Redshift has no
/// savepoints, so a statement that changes data is refused there (`RedshiftExplain` says why), while a query runs inside
/// it, changing nothing. Redshift keeps no plans by number for PuggleDB to open, has no indexes to suggest, and has no
/// live statistics or plans sent with each run, so those parts of the shared views stay empty (and Include Actual Plan
/// and Live Query Statistics are hidden in Redshift windows).
nonisolated extension RedshiftDialect: RelationalPlanSupport {
    // MARK: Files and documents

    var planFileExtension: String { RedshiftExplain.fileExtension }

    var planFileKind: String { "Redshift plan" }

    var planSourceName: String { "Text" }

    /// Saved as PuggleDB's JSON; EXPLAIN's text saved as a text file opens too.
    var planFileTypes: [UTType]? { [.json, .plainText] }

    var planFileSaveNote: String? { "PuggleDB opens it again in any Redshift window, with File ▸ Open Plan File…" }

    func plan(fromFile data: Data) throws -> RelationalPlan {
        try RedshiftExplain.plan(fromFile: data)
    }

    func plan(fromText text: String) throws -> RelationalPlan {
        try RedshiftExplain.plan(fromText: text)
    }

    /// A plan PuggleDB saved, or EXPLAIN's text of more than one line. One line alone is left out: a console shows
    /// EXPLAIN's plan a line to a row, and a row's line opened by itself would be a plan missing every other step.
    func isPlanText(_ text: String) -> Bool {
        guard RedshiftExplain.isPlanText(text) else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("{") || trimmed.contains(where: \.isNewline)
    }

    func fileData(of plan: RelationalPlan) -> Data {
        RedshiftExplain.fileData(of: plan)
    }

    func readableSource(of plan: RelationalPlan) -> String {
        RedshiftExplain.readableSource(of: plan)
    }

    // MARK: Runs

    /// A console's own EXPLAIN stays in its results as rows: Redshift sends no plan with a run.
    func isPlanColumns(_ columns: [RelationalColumn]) -> Bool { false }

    func plan(fromResults results: [RelationalResult], isActual: Bool) throws -> RelationalPlan {
        try RedshiftExplain.plan(fromResults: results)
    }

    /// Redshift sends no plan with a run.
    func batchesAroundRun(actualPlan: Bool, liveStatistics: Bool, session: any RelationalSession) -> (before: [String], after: [String]) { ([], []) }

    // MARK: Explaining

    /// The plan of one statement on the caller's connection, waiting for an actual plan's run to be recorded as the
    /// deployment allows (twice on Serverless, where every query is billed).
    func explain(_ batch: String, analyze: Bool, on connection: any RelationalConnection) async throws -> RelationalPlanExplanation {
        let explanation = try await RedshiftExplain.explain(batch, analyze: analyze, deployment: deployment, on: connection)
        return RelationalPlanExplanation(plan: explanation.plan, results: explanation.results, messages: explanation.messages,
                                         wasRolledBack: explanation.wasRolledBack)
    }

    /// A query's actual plan runs inside the connection's open transaction; one that would change data is refused there.
    var explainsInsideTransactions: Bool { true }

    /// A statement Redshift can't plan can't run either.
    func offersActualPlan(after error: any Error) -> Bool { false }

    var rolledBackNote: String { RedshiftExplain.rolledBackNote }

    // MARK: Operations

    func operatorDescription(of node: RelationalPlanNode) -> String? {
        RedshiftExplain.description(ofSymbol: node.symbol)
    }

    func iconName(of node: RelationalPlanNode) -> String? {
        Self.planIcons[node.symbol] ?? (node.symbol.lowercased().hasSuffix("join") ? "arrow.triangle.merge" : nil)
    }

    /// An SF Symbol for each operation's icon key: reading tables (Spectrum's files in S3, other databases' through
    /// federated queries, tables behind security policies), joining, hashing, grouping and sorting, moving rows between
    /// the nodes, and the rest.
    static let planIcons: [String: String] = [
        "seqScan": "tablecells", "s3Scan": "externaldrive", "s3QueryScan": "externaldrive.connected.to.line.below", "s3Aggregate": "sum",
        "partitionInfo": "square.split.2x2", "partitionLoop": "repeat", "secureScan": "lock.rectangle", "federatedScan": "network",
        "subqueryScan": "rectangle.on.rectangle", "hashJoin": "arrow.triangle.merge", "mergeJoin": "arrow.triangle.merge",
        "nestedLoop": "square.grid.3x3", "spatialJoin": "map", "hash": "number.square", "aggregate": "sum", "hashAggregate": "sum",
        "groupAggregate": "sum", "sort": "arrow.up.arrow.down", "merge": "arrow.down.right.and.arrow.up.left",
        "network": "point.3.connected.trianglepath.dotted", "limit": "number", "unique": "line.3.horizontal.decrease", "append": "square.on.square",
        "setOperation": "circle.lefthalf.filled", "window": "function", "result": "checkmark.rectangle", "materialize": "tray.full",
        "subplan": "curlybraces",
    ]

    /// Redshift has no indexes.
    func missingIndexScript(_ index: RelationalMissingIndex) -> String { "" }

    // MARK: Comparing

    func compare(_ left: RelationalPlanStatement, _ right: RelationalPlanStatement, ignoringDatabase: Bool) -> [RelationalPlanMatch] {
        RedshiftPlanComparison.compare(left, right, ignoringDatabase: ignoringDatabase).matches.map { match in
            RelationalPlanMatch(group: match.group, left: match.left, right: match.right)
        }
    }

    func differences(between left: RelationalPlanNode, and right: RelationalPlanNode) -> Set<String> {
        RedshiftPlanComparison.differences(between: left, and: right)
    }

    // MARK: Plans the server keeps

    var storedPlansName: String? { nil }

    func storedQueries(matching text: String, in database: String, session: any RelationalSession) async throws -> [RelationalStoredQuery] { [] }

    func storedPlans(of query: Int, in database: String, session: any RelationalSession) async throws -> [RelationalStoredPlan] { [] }

    func storedPlan(_ id: Int, in database: String, session: any RelationalSession) async throws -> RelationalPlan {
        throw RedshiftPlanError("Redshift doesn’t keep plans by number for PuggleDB to open.")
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
