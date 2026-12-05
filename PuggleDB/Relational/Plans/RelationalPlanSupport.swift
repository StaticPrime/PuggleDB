import Foundation
import PuggleDBKit
import UniformTypeIdentifiers

/// What a SQL kind adds to the shared plan views: its plan files and documents, asking its server for a plan, finding
/// plans in a run's results, comparing two plans, saying what an operator does and which icon it has, scripts for the
/// indexes a plan misses, plans its server keeps, and live statistics of a running query.
///
/// A kind's dialect conforms (SQL Server's in `SQLServer/Plans/SQLServerPlanSupport.swift`), and the Plans area finds
/// it through a connection's dialect (`RelationalOpenConnection.planSupport`), so the shared views never name a kind.
/// Every member is safe to call off the main actor: reading and laying out big plans runs there.
nonisolated protocol RelationalPlanSupport: Sendable {
    // MARK: Files and documents

    /// The extension the kind's plan files have ("sqlplan").
    var planFileExtension: String { get }
    /// What its plan files are called in open and save panels ("SQL Server plan").
    var planFileKind: String { get }
    /// What a plan's text is, as the source view names it ("XML").
    var planSourceName: String { get }
    /// Reads a plan file's bytes, in any encoding the kind's files come in; throws a sentence.
    func plan(fromFile data: Data) throws -> RelationalPlan
    /// Reads a plan document as text (a result's cell, a plan the server keeps); throws a sentence.
    func plan(fromText text: String) throws -> RelationalPlan
    /// Whether text is one of the kind's plan documents.
    func isPlanText(_ text: String) -> Bool
    /// A plan as a file of the kind's own (`planFileExtension`).
    func fileData(of plan: RelationalPlan) -> Data
    /// The plan as the server sent it, laid out for reading.
    func readableSource(of plan: RelationalPlan) -> String
    /// The file types the kind's plan files open as, the first what they're saved as; nil for files with its extension
    /// that are XML, and XML files.
    var planFileTypes: [UTType]? { get }
    /// What the save panel says about the kind's plan files; nil for "Other tools open … files too."
    var planFileSaveNote: String? { get }

    // MARK: Runs

    /// Whether a result set with these columns holds plans rather than rows (what a run that includes its actual plan
    /// sends after each statement's results).
    func isPlanColumns(_ columns: [RelationalColumn]) -> Bool
    /// The plans among a run's results, read into one plan with every statement; throws a sentence when there's none.
    func plan(fromResults results: [RelationalResult], isActual: Bool) throws -> RelationalPlan
    /// What a console's connection runs, each a batch of its own, before and after a run that includes its actual plan,
    /// or whose live statistics are watched (where the server profiles a query only when asked).
    func batchesAroundRun(actualPlan: Bool, liveStatistics: Bool, session: any RelationalSession) -> (before: [String], after: [String])

    // MARK: Explaining

    /// Asks for the plan of one batch on a connection the caller keeps (a console's own): estimated, or actual (the batch
    /// runs, inside a transaction that's rolled back). Throws a sentence that says why it couldn't.
    func explain(_ batch: String, analyze: Bool, on connection: any RelationalConnection) async throws -> RelationalPlanExplanation
    /// Whether an actual plan can be made on a connection with a transaction open, leaving it as it was (behind a savepoint);
    /// otherwise it's refused there.
    var explainsInsideTransactions: Bool { get }
    /// Whether an estimated plan's failure would go away in an actual plan: the batch uses a temporary table it makes
    /// itself, which an estimated plan doesn't run.
    func offersActualPlan(after error: any Error) -> Bool
    /// What an actual plan's views say about its run being rolled back.
    var rolledBackNote: String { get }

    // MARK: Operators

    /// What an operator does, in a sentence; nil when the kind doesn't say.
    func operatorDescription(of node: RelationalPlanNode) -> String?
    /// The SF Symbol the diagram draws for an operator; nil to let the shared views choose by its name.
    func iconName(of node: RelationalPlanNode) -> String?
    /// A script that makes an index the plan misses, to open in a console: what the plan expects of it, then its
    /// CREATE INDEX.
    func missingIndexScript(_ index: RelationalMissingIndex) -> String

    // MARK: Comparing

    /// Two statements' plans compared by their shape: the regions of operators that do the same work in both.
    func compare(_ left: RelationalPlanStatement, _ right: RelationalPlanStatement, ignoringDatabase: Bool) -> [RelationalPlanMatch]
    /// The names of the top-level properties whose values differ between two operators.
    func differences(between left: RelationalPlanNode, and right: RelationalPlanNode) -> Set<String>

    // MARK: Plans the server keeps

    /// What the place is called where the server keeps plans by number ("Query Store"); nil when it has none.
    var storedPlansName: String? { get }
    /// The queries whose plans a database keeps, the most recently run first (those whose text holds `text`, when it
    /// isn't empty), for choosing a plan.
    func storedQueries(matching text: String, in database: String, session: any RelationalSession) async throws -> [RelationalStoredQuery]
    /// The plans a database keeps for one query, in plan order.
    func storedPlans(of query: Int, in database: String, session: any RelationalSession) async throws -> [RelationalStoredPlan]
    /// One kept plan, by its number.
    func storedPlan(_ id: Int, in database: String, session: any RelationalSession) async throws -> RelationalPlan

    // MARK: Live statistics

    /// Whether the server can show a running query's plan as it goes.
    func supportsLiveStatistics(session: any RelationalSession) -> Bool
    /// What watching a query costs the server, in a sentence, where it's worth saying.
    func liveStatisticsNote(session: any RelationalSession) -> String?
    /// The server's number for the session a connection runs on, which live statistics watch.
    func sessionID(of connection: any RelationalConnection) -> Int?
    /// Readings of what a session is running, every `interval`, read on the session's pooled connections (a second
    /// connection), from the first that finds it running until the one that finds it finished; cancelling the
    /// iterating task stops them.
    func liveReadings(of sessionID: Int, in database: String, session: any RelationalSession, every interval: Duration)
        -> AsyncThrowingStream<RelationalLivePlanReading, any Error>
}

/// What asking for a batch's plan gave: the plan, and for an actual plan the batch's own results and messages.
nonisolated struct RelationalPlanExplanation: Sendable {
    var plan: RelationalPlan
    /// The batch's result sets and counts, without the plans.
    var results: [RelationalResult]
    /// Everything the server said, errors included.
    var messages: [RelationalMessage]
    /// The batch ran inside a transaction that was rolled back.
    var wasRolledBack: Bool
}

/// Operators that do the same work in two compared plans: one region, drawn in its group's color in both.
nonisolated struct RelationalPlanMatch: Hashable, Sendable {
    /// The region's number, from 0: which color it's drawn in.
    var group: Int
    /// Its operators' IDs in the left statement's plan, and in the right one's, top first in the same order (an
    /// operator's match is the one at its place in the other list).
    var left: [Int]
    var right: [Int]
}

/// A query whose plans the server keeps (Query Store's), for choosing a plan of it.
nonisolated struct RelationalStoredQuery: Hashable, Sendable, Identifiable {
    /// The query's number.
    var id: Int
    var text: String
    /// How many plans are kept for it.
    var planCount: Int
    /// When it last ran.
    var lastRun: Date?
}

/// A plan the server keeps (Query Store's), for choosing one to open or compare.
nonisolated struct RelationalStoredPlan: Hashable, Sendable, Identifiable {
    /// The plan's number.
    var id: Int
    /// The query it's a plan of.
    var queryID: Int
    /// When it last ran.
    var lastRun: Date?
    /// The plan is forced on its query.
    var isForced: Bool
    /// It runs on several threads.
    var isParallel: Bool
}

/// How far one operator of a running query has got, as live statistics read it.
nonisolated struct RelationalLiveOperator: Hashable, Sendable {
    /// Where the operator stands.
    enum State: Hashable, Sendable {
        case notStarted
        case running
        case finished
    }

    /// Rows it has returned so far, over all its executions, and what was expected over all of them.
    var actualRows: Double
    var estimatedRows: Double?
    /// Its rows as a share of the estimate (above 1 when it returns more than expected); nil without an estimate.
    var fraction: Double?
    /// Milliseconds it has run on its own, when the server says.
    var elapsedMs: Double?
    var state: State
}

/// One reading of a running query: its plan, with what each operator has done so far.
nonisolated struct RelationalLivePlanReading: Sendable {
    /// Where the query stands.
    enum State: Hashable, Sendable {
        /// It runs, but the server hasn't made its plan available yet.
        case waiting
        case running
        /// It ended (or the session runs nothing).
        case finished
    }

    var state: State
    /// The running batch's plan with its operators' counters so far; nil before there is one.
    var plan: RelationalPlan?
    /// The statement of `plan` that's running.
    var statementIndex: Int?
    /// Each operator of the running statement, by its ID.
    var operators: [Int: RelationalLiveOperator]
    /// How far the statement has got, from 0 to 1 (an estimate); nil without one.
    var overallProgress: Double?
    /// How long it has run, when the server says.
    var elapsed: Duration?
}

extension RelationalPlanSupport {
    nonisolated var explainsInsideTransactions: Bool { false }
    nonisolated var planFileTypes: [UTType]? { nil }
    nonisolated var planFileSaveNote: String? { nil }
}

extension RelationalOpenConnection {
    /// What the connection's kind adds to plans, found through its dialect; nil until it's connected, and for a kind
    /// without plans of its own.
    var planSupport: (any RelationalPlanSupport)? { dialect as? any RelationalPlanSupport }
}
