import AppKit
import Observation
import PuggleDBKit

/// One plan as the plan views show it (`RelationalPlanPane`): the plan once it's made, or what's happening (being made,
/// or why it couldn't be), with what's chosen in it (the statement, the operator whose properties the inspector shows),
/// how it shows (diagram, tree or the server's text), and, while a query runs, what live statistics read.
///
/// A console keeps one for its Plan pane (`RelationalPlansArea.plan(for:)`); a plan tab has its own
/// (`RelationalPlanTabModel`), and so does each side of a comparison. The kind's part (`support`) reads, makes and
/// saves its plans; heavy work (reading files, laying out the source) runs off the main thread.
@Observable
final class RelationalPlanDocument {
    /// How the plan shows.
    enum Mode: String, CaseIterable, Identifiable {
        /// The operators as a diagram that reads right to left, the way the data flows.
        case diagram
        /// The operators as an indented tree with cost bars (`RelationalPlanView`).
        case tree
        /// The plan as the server sent it.
        case source

        var id: String { rawValue }
    }

    /// Where making the plan stands.
    enum Phase: Equatable {
        /// Nothing asked for yet (or a live plan waiting for its first reading).
        case empty
        /// The server is being asked for it.
        case making(analyze: Bool)
        case made
        /// It couldn't be made: why, and whether an actual plan would work where the estimated one didn't.
        case failed(String, offersActualPlan: Bool)
    }

    /// What live statistics last read about a running query.
    struct Live: Equatable {
        var state: RelationalLivePlanReading.State = .waiting
        /// Each operator of the running statement, by its ID.
        var operators: [Int: RelationalLiveOperator] = [:]
        /// How far the statement has got, from 0 to 1.
        var overallProgress: Double?
        var elapsed: Duration?
        /// Readings are still being taken.
        var isWatching = true
        /// What watching costs the server, where it's worth saying.
        var note: String?
        /// Why the readings stopped, when they failed.
        var error: String?
    }

    /// The node ID the diagram gives the statement itself (its leftmost node); selecting it selects the statement.
    static let statementNodeID = RelationalPlanLayout.statementNodeID

    private(set) var phase: Phase = .empty
    private(set) var plan: RelationalPlan? {
        didSet { reindex() }
    }
    /// What the plan is called: a tab's title, a compared side's name.
    var title: String
    /// The plan's batch ran inside a transaction that was rolled back.
    private(set) var rolledBack = false
    /// The batch the plan was made from, so it can be made again; nil for a plan from a file or one the server kept.
    private(set) var batch: String?
    /// The database the plan was made in.
    var database: String?
    var mode: Mode = .diagram
    /// The statement shown (its index in the plan).
    private(set) var statementIndex = 0 {
        didSet { reindex() }
    }
    /// The operator chosen in the diagram (`statementNodeID` for the statement's own node); nil for none, when the
    /// inspector shows the statement.
    var selectedNodeID: Int?
    /// What live statistics read, while a query is watched (and its last reading after).
    private(set) var live: Live?
    /// The file the plan was opened from or saved to.
    var fileURL: URL?
    /// The diagram's magnification.
    var zoom: CGFloat = 1
    /// The diagram has zoomed to fit the plan once, the first time it showed.
    @ObservationIgnored var hasFitted = false
    /// When compared: each operator's region (node ID → group), which the diagram colors.
    var matchGroups: [Int: Int] = [:]
    /// The plan as the server sent it, laid out for reading, once asked for (`prepareSource`).
    private(set) var readableSource: String?
    /// The kind's part: reading, making and saving its plans.
    let support: (any RelationalPlanSupport)?
    /// The connection the plan belongs to: Open in Console and making the plan again use it.
    @ObservationIgnored weak var connection: RelationalOpenConnection?
    /// The diagram showing the plan, for zooming from buttons and menus.
    @ObservationIgnored weak var diagram: RelationalPlanDiagramHandle?
    /// The connection the plan was last made on (a console's own), while it's open.
    @ObservationIgnored private weak var madeOn: (any RelationalConnection)?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var liveTask: Task<Void, Never>?
    @ObservationIgnored private var sourceTask: Task<Void, Never>?
    /// The shown statement's operators by ID, kept as the plan or the statement changes.
    @ObservationIgnored private var nodeIndex: [Int: RelationalPlanNode] = [:]

    init(title: String, plan: RelationalPlan? = nil, rolledBack: Bool = false, support: (any RelationalPlanSupport)?,
         connection: RelationalOpenConnection?, database: String? = nil) {
        self.title = title
        self.support = support
        self.connection = connection
        self.database = database
        if let plan { show(plan, rolledBack: rolledBack) }
    }

    // MARK: What's shown

    /// The statement shown.
    var statement: RelationalPlanStatement? {
        guard let plan, plan.statements.indices.contains(statementIndex) else { return plan?.statements.first }
        return plan.statements[statementIndex]
    }

    /// Whether the plan was measured while running (an actual plan, or a live one), rather than estimated.
    var isActual: Bool { plan?.isActual ?? false || live != nil }

    /// The operator chosen, unless it's the statement.
    var selectedNode: RelationalPlanNode? {
        guard let id = selectedNodeID, id != Self.statementNodeID else { return nil }
        return node(id)
    }

    /// An operator of the shown statement, by its ID.
    func node(_ id: Int) -> RelationalPlanNode? {
        _ = plan
        _ = statementIndex
        return nodeIndex[id]
    }

    private func reindex() {
        nodeIndex = Dictionary((statement?.nodes ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// What the plan's kind runs at a time: "batch", "statement".
    var unit: String { RelationalConsoleWords.words(for: connection?.kind ?? .sqlServer).unit }

    /// The words the tree view uses, with the kind's note about a rolled-back run, and nothing expected of MySQL's or
    /// SQLite's steps without an estimate.
    var words: RelationalPlanView.Words {
        let kind = connection?.kind.windowKind
        return RelationalPlanView.Words(rolledBack: support?.rolledBackNote ?? RelationalPlanView.Words().rolledBack,
                                        countsNoEstimateAsZero: kind != .mySQL && kind != .sqlite)
    }

    /// Shows another statement of the batch, with nothing chosen in it.
    func choose(statement index: Int) {
        guard let plan, plan.statements.indices.contains(index), index != statementIndex else { return }
        statementIndex = index
        selectedNodeID = nil
    }

    // MARK: Making the plan

    /// Shows a plan that's made, on the first statement that has one, with nothing chosen.
    func show(_ plan: RelationalPlan, rolledBack: Bool = false) {
        live = nil
        self.plan = plan
        self.rolledBack = rolledBack
        statementIndex = plan.statements.firstIndex { $0.root != nil } ?? 0
        selectedNodeID = nil
        readableSource = nil
        sourceTask?.cancel()
        phase = .made
    }

    /// Says why the plan couldn't be made.
    func fail(_ message: String, offersActualPlan: Bool = false) {
        phase = .failed(message, offersActualPlan: offersActualPlan)
    }

    /// Makes the plan of one batch (no GO lines) on a connection the caller keeps, such as a console's own: estimated,
    /// or actual (it runs, inside a transaction that's rolled back, so not in one the connection has open unless the kind
    /// can leave that as it was). What goes wrong is shown, and an estimated plan that fails for a temporary table the batch
    /// makes offers the actual plan instead.
    func make(_ batch: String, analyze: Bool, on connection: any RelationalConnection) async {
        guard let support else {
            fail("This kind of server doesn’t show plans.")
            return
        }
        stopWatching()
        live = nil
        self.batch = batch
        madeOn = connection
        if analyze, !support.explainsInsideTransactions, await connection.transactionStatus != .idle {
            fail("A transaction is open on this connection, and an actual plan runs the \(unit) in a transaction of its own that’s then rolled back, "
                + "which would roll back yours too. Commit or roll back first, then show the actual plan.")
            return
        }
        phase = .making(analyze: analyze)
        do {
            let explanation = try await support.explain(batch, analyze: analyze, on: connection)
            show(explanation.plan, rolledBack: explanation.wasRolledBack)
        } catch is CancellationError {
            fail("Making the plan was stopped.")
        } catch {
            if self.connection?.noteFailure(error) == true {
                fail("The connection was lost while the plan was made. Reconnect, then try again.")
                return
            }
            fail(error.localizedDescription, offersActualPlan: !analyze && support.offersActualPlan(after: error))
        }
    }

    /// Makes the plan of its batch again, estimated or actual (Show Estimated Plan and Show Actual Plan in a plan tab,
    /// Refresh, the failure's Show Actual Plan button): on the connection it was made on while that's open (a
    /// console's own, with its temporary tables and options), else on one of the connection's pooled connections.
    func makeAgain(analyze: Bool) {
        guard let batch, let support, let connection, let session = connection.session else { return }
        if let madeOn {
            task?.cancel()
            task = Task { [weak self] in await self?.make(batch, analyze: analyze, on: madeOn) }
            return
        }
        let database = database ?? connection.initialDatabase
        task?.cancel()
        stopWatching()
        phase = .making(analyze: analyze)
        task = Task { [weak self] in
            do {
                let explanation = try await session.withConnection(to: database) { connection in
                    try await support.explain(batch, analyze: analyze, on: connection)
                }
                guard let self, !Task.isCancelled else { return }
                self.show(explanation.plan, rolledBack: explanation.wasRolledBack)
            } catch is CancellationError {
                return
            } catch {
                guard let self else { return }
                if self.connection?.noteFailure(error) == true {
                    self.fail("The connection was lost while the plan was made. Reconnect, then try again.")
                    return
                }
                self.fail(error.localizedDescription, offersActualPlan: !analyze && support.offersActualPlan(after: error))
            }
        }
    }

    /// Whether the plan can be made again: it knows its batch and its connection is connected.
    var canMakeAgain: Bool {
        guard batch != nil, support != nil, connection?.session != nil else { return false }
        if case .making = phase { return false }
        return true
    }

    /// Notes the batch a plan came from (a console's run with its actual plan included), so it can be made again.
    func remember(batch: String?) {
        self.batch = batch
    }

    // MARK: Live statistics

    /// Watches a session's running query (`sessionID`, the server's number for it): readings every `interval`, each
    /// showing the plan with what its operators have done so far, until the query ends or `stopWatching` is called.
    func watch(sessionID: Int, database: String, session: any RelationalSession, interval: Duration) {
        guard let support else { return }
        stopWatching()
        task?.cancel()
        plan = nil
        rolledBack = false
        readableSource = nil
        selectedNodeID = nil
        phase = .empty
        live = Live(note: support.liveStatisticsNote(session: session))
        let readings = support.liveReadings(of: sessionID, in: database, session: session, every: interval)
        liveTask = Task { [weak self] in
            do {
                for try await reading in readings {
                    guard let self, !Task.isCancelled else { return }
                    self.apply(reading)
                    if reading.state == .finished { break }
                }
                self?.liveEnded(error: nil)
            } catch is CancellationError {
                self?.liveEnded(error: nil)
            } catch {
                self?.liveEnded(error: error.localizedDescription)
            }
        }
    }

    /// Shows one reading: its plan (the same operators as before, with their counters so far) and how far each
    /// operator and the statement have got.
    func apply(_ reading: RelationalLivePlanReading) {
        if let plan = reading.plan {
            let keepsSelection = selectedNodeID
            self.plan = plan
            if let index = reading.statementIndex, plan.statements.indices.contains(index) {
                statementIndex = index
            } else if !plan.statements.indices.contains(statementIndex) {
                statementIndex = 0
            }
            selectedNodeID = keepsSelection
            phase = .made
        }
        if live == nil { live = Live() }
        live?.state = reading.state
        live?.operators = reading.operators
        live?.overallProgress = reading.overallProgress
        live?.elapsed = reading.elapsed ?? live?.elapsed
    }

    /// Stops taking readings, keeping the last one.
    func stopWatching() {
        liveTask?.cancel()
        liveTask = nil
        if live?.isWatching == true { live?.isWatching = false }
    }

    private func liveEnded(error: String?) {
        liveTask = nil
        live?.isWatching = false
        if let error { live?.error = error }
    }

    /// Ends a live plan with the run's own actual plan, which has every operator's final counters.
    func finish(with plan: RelationalPlan) {
        stopWatching()
        live = nil
        show(plan)
    }

    // MARK: The source

    /// Lays out the plan's text for the source view, off the main thread, once.
    func prepareSource() {
        guard readableSource == nil, sourceTask == nil, let plan, let support else { return }
        sourceTask = Task { [weak self] in
            let text = await Self.readable(plan, support: support)
            guard let self, !Task.isCancelled else { return }
            self.readableSource = text
            self.sourceTask = nil
        }
    }

    @concurrent
    nonisolated private static func readable(_ plan: RelationalPlan, support: any RelationalPlanSupport) async -> String {
        support.readableSource(of: plan)
    }

    // MARK: Files

    /// Whether the plan can be saved as a file: it has the server's text, and its kind has files.
    var canSave: Bool {
        guard let plan else { return false }
        return support != nil && !plan.source.isEmpty
    }

    /// The plan as a file of the kind's own; nil without a plan.
    var fileData: Data? {
        guard let plan, !plan.source.isEmpty else { return nil }
        return support?.fileData(of: plan)
    }

    /// Reads a plan file off the main thread.
    @concurrent
    nonisolated static func read(_ url: URL, support: any RelationalPlanSupport) async throws -> RelationalPlan {
        let data = try Data(contentsOf: url)
        return try support.plan(fromFile: data)
    }

    /// Reads a plan's text off the main thread.
    @concurrent
    nonisolated static func read(text: String, support: any RelationalPlanSupport) async throws -> RelationalPlan {
        try support.plan(fromText: text)
    }

    /// Reads the plans among a run's results off the main thread.
    @concurrent
    nonisolated static func read(results: [RelationalResult], support: any RelationalPlanSupport) async throws -> RelationalPlan {
        try support.plan(fromResults: results, isActual: true)
    }

    // MARK: Closing

    /// Stops everything it's doing: making the plan, live readings, laying out the source.
    func stop() {
        task?.cancel()
        task = nil
        stopWatching()
        sourceTask?.cancel()
        sourceTask = nil
    }
}

/// The diagram that shows a document's plan, for its zoom buttons and menu items.
@MainActor
protocol RelationalPlanDiagramHandle: AnyObject {
    func zoomIn()
    func zoomOut()
    func zoomToFit()
    func zoomToActualSize()
}
