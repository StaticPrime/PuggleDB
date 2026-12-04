import Foundation
import PuggleDBKit

/// SQL Server's part of the shared plan views (`RelationalPlanSupport`): showplan XML and `.sqlplan` files, estimated
/// plans (SET SHOWPLAN_XML) and actual ones (SET STATISTICS XML, rolled back), skeleton comparison, Query Store's
/// plans, and Live Query Statistics, each through the Kit's `SQLServerShowplan`, `SQLServerPlanComparison` and
/// `SQLServerLiveQueryStatistics`. Its operators' icons are drawn with SF Symbols, by the plan's icon keys.
nonisolated extension SQLServerDialect: RelationalPlanSupport {
    // MARK: Files and documents

    var planFileExtension: String { SQLServerShowplan.fileExtension }

    var planFileKind: String { "SQL Server plan" }

    var planSourceName: String { "XML" }

    func plan(fromFile data: Data) throws -> RelationalPlan {
        try SQLServerShowplan.plan(fromFile: data)
    }

    func plan(fromText text: String) throws -> RelationalPlan {
        try SQLServerShowplan.plan(fromXML: text)
    }

    func isPlanText(_ text: String) -> Bool {
        SQLServerShowplan.isShowplan(text)
    }

    func fileData(of plan: RelationalPlan) -> Data {
        SQLServerShowplan.fileData(of: plan)
    }

    /// The showplan laid out an element a line, as the value editor lays out XML.
    func readableSource(of plan: RelationalPlan) -> String {
        values.editingText(plan.source, type: RelationalColumnType(name: "xml", category: .xml))
    }

    // MARK: Runs

    func isPlanColumns(_ columns: [RelationalColumn]) -> Bool {
        columns.count == 1 && columns[0].name == SQLServerShowplan.resultColumnName
    }

    func plan(fromResults results: [RelationalResult], isActual: Bool) throws -> RelationalPlan {
        try SQLServerShowplan.plan(fromDocuments: SQLServerShowplan.documents(in: results), isActual: isActual)
    }

    /// SET STATISTICS XML ON before and OFF after, for an actual plan, and for live statistics on SQL Server 2017, which
    /// profiles a query only when asked.
    func batchesAroundRun(actualPlan: Bool, liveStatistics: Bool, session: any RelationalSession) -> (before: [String], after: [String]) {
        var before: [String] = []
        var after: [String] = []
        if actualPlan {
            before += SQLServerShowplan.includeActualPlan.before
            after += SQLServerShowplan.includeActualPlan.after
        }
        if liveStatistics {
            before += SQLServerLiveQueryStatistics.statementsBeforeRun(server: server).filter { !before.contains($0) }
            after += SQLServerLiveQueryStatistics.statementsAfterRun(server: server).filter { !after.contains($0) }
        }
        return (before, after)
    }

    // MARK: Explaining

    func explain(_ batch: String, analyze: Bool, on connection: any RelationalConnection) async throws -> RelationalPlanExplanation {
        let explanation = try await SQLServerShowplan.explain(batch, analyze: analyze, dialect: self, on: connection)
        return RelationalPlanExplanation(plan: explanation.plan, results: explanation.results, messages: explanation.messages,
                                         wasRolledBack: explanation.wasRolledBack)
    }

    /// In an open transaction the batch runs behind a savepoint that's rolled back to (`SQLServerShowplan.explain`).
    var explainsInsideTransactions: Bool { true }

    /// The sentence `SQLServerShowplan.problem(with:sql:)` gives for a temporary table the batch makes itself.
    func offersActualPlan(after error: any Error) -> Bool {
        guard let error = error as? SQLServerPlanError else { return false }
        return error.message.hasPrefix("An estimated plan doesn’t run the batch")
    }

    var rolledBackNote: String { SQLServerShowplan.rolledBackNote }

    // MARK: Operators

    func operatorDescription(of node: RelationalPlanNode) -> String? {
        SQLServerShowplan.description(ofSymbol: node.symbol)
    }

    func iconName(of node: RelationalPlanNode) -> String? {
        Self.icons[node.symbol]
    }

    /// An SF Symbol for each operator's icon key, by family: scans, seeks and lookups, joins, aggregates, sorting,
    /// parallelism, spools, changes, remote work, cursors and the rest.
    static let icons: [String: String] = [
        // Reading rows.
        "tableScan": "tablecells", "clusteredIndexScan": "list.bullet.rectangle", "indexScan": "list.bullet",
        "columnstoreIndexScan": "chart.bar.doc.horizontal", "parameterTableScan": "tablecells", "constantScan": "c.square",
        "constantTableGet": "c.square", "deletedScan": "tray.and.arrow.up", "insertedScan": "tray.and.arrow.down", "logRowScan": "doc.text",
        "clusteredIndexSeek": "magnifyingglass.circle", "indexSeek": "magnifyingglass", "vectorIndexSeek": "point.3.connected.trianglepath.dotted",
        "keyLookup": "key", "ridLookup": "bookmark", "tableValuedFunction": "function",
        // Joining and combining.
        "nestedLoops": "repeat", "hashMatch": "number", "mergeJoin": "arrow.triangle.merge", "adaptiveJoin": "arrow.triangle.branch",
        "concatenation": "square.stack", "switch": "arrow.triangle.swap", "sequence": "list.bullet.indent",
        // Aggregating, computing and filtering.
        "streamAggregate": "sum", "windowAggregate": "sum", "computeScalar": "function", "filter": "line.3.horizontal.decrease.circle",
        "assert": "checkmark.shield", "segment": "rectangle.split.3x1", "sequenceProject": "list.number", "rank": "list.number",
        "bitmap": "square.grid.3x3", "batchHashTableBuild": "number.square", "mergeInterval": "arrow.left.and.right", "udx": "chevron.left.forwardslash.chevron.right",
        "predict": "brain", "foreignKeyReferencesCheck": "link", "collapse": "rectangle.compress.vertical", "split": "rectangle.expand.vertical",
        // Sorting and limiting.
        "sort": "arrow.up.arrow.down", "top": "line.3.horizontal.decrease",
        // Parallelism.
        "parallelism": "arrow.down.right.and.arrow.up.left", "parallelismRepartition": "arrow.left.arrow.right",
        "parallelismDistribute": "arrow.up.left.and.arrow.down.right",
        // Spools.
        "tableSpool": "tray.full", "indexSpool": "tray.full", "rowCountSpool": "tray", "windowSpool": "tray.full",
        // Changing rows.
        "tableInsert": "plus.square", "clusteredIndexInsert": "plus.square", "indexInsert": "plus.square", "columnstoreIndexInsert": "plus.square",
        "onlineIndexInsert": "plus.square", "remoteInsert": "plus.square",
        "tableUpdate": "pencil", "clusteredIndexUpdate": "pencil", "clusteredUpdate": "pencil", "indexUpdate": "pencil", "columnstoreIndexUpdate": "pencil",
        "remoteUpdate": "pencil",
        "tableDelete": "minus.square", "clusteredIndexDelete": "minus.square", "indexDelete": "minus.square", "columnstoreIndexDelete": "minus.square",
        "remoteDelete": "minus.square",
        "tableMerge": "square.and.pencil", "clusteredIndexMerge": "square.and.pencil", "columnstoreIndexMerge": "square.and.pencil",
        "put": "square.and.arrow.up", "print": "printer",
        // Other servers.
        "remoteQuery": "network", "remoteScan": "network", "remoteIndexScan": "network", "remoteIndexSeek": "network",
        // Cursors.
        "cursor": "cursorarrow", "dynamic": "cursorarrow", "keyset": "cursorarrow", "snapshot": "cursorarrow", "fastForward": "cursorarrow",
        "cursorCatchAll": "cursorarrow", "fetchQuery": "arrow.down.doc", "populationQuery": "doc.badge.plus", "refreshQuery": "arrow.clockwise",
        // Anything else.
        "iteratorCatchAll": "gearshape",
    ]

    func missingIndexScript(_ index: RelationalMissingIndex) -> String {
        SQLServerShowplan.missingIndexScript(index)
    }

    // MARK: Comparing

    func compare(_ left: RelationalPlanStatement, _ right: RelationalPlanStatement, ignoringDatabase: Bool) -> [RelationalPlanMatch] {
        SQLServerPlanComparison.compare(left, right, ignoringDatabase: ignoringDatabase).matches.map { match in
            RelationalPlanMatch(group: match.group, left: match.left, right: match.right)
        }
    }

    func differences(between left: RelationalPlanNode, and right: RelationalPlanNode) -> Set<String> {
        SQLServerPlanComparison.differences(between: left, and: right)
    }

    // MARK: Query Store

    /// Query Store: SQL Server 2016 and later, and Azure SQL Database.
    var storedPlansName: String? {
        guard let server else { return "Query Store" }
        return server.engineEdition.isCloud || server.majorVersion >= 13 ? "Query Store" : nil
    }

    func storedQueries(matching text: String, in database: String, session: any RelationalSession) async throws -> [RelationalStoredQuery] {
        try await SQLServerPlanSources.storedQueries(matching: text, in: database, session: session)
    }

    func storedPlans(of query: Int, in database: String, session: any RelationalSession) async throws -> [RelationalStoredPlan] {
        try await SQLServerPlanSources.storedPlans(of: query, in: database, session: session)
    }

    func storedPlan(_ id: Int, in database: String, session: any RelationalSession) async throws -> RelationalPlan {
        try await SQLServerPlanSources.storedPlan(id, in: database, session: session)
    }

    // MARK: Live Query Statistics

    func supportsLiveStatistics(session: any RelationalSession) -> Bool {
        capabilities.contains(.liveQueryStatistics)
    }

    func liveStatisticsNote(session: any RelationalSession) -> String? {
        SQLServerLiveQueryStatistics.note(server: server)
    }

    func sessionID(of connection: any RelationalConnection) -> Int? {
        (connection as? any SQLServerConnection)?.processID
    }

    /// `SQLServerLiveQueryStatistics`' snapshots: the in-flight plan from SQL Server 2019 and Azure on, the operator
    /// profiles over the cached plan on 2017.
    func liveReadings(of sessionID: Int, in database: String, session: any RelationalSession, every interval: Duration)
        -> AsyncThrowingStream<RelationalLivePlanReading, any Error> {
        let statistics = SQLServerLiveQueryStatistics(session: session, database: database, processID: sessionID, server: server)
        let (stream, continuation) = AsyncThrowingStream<RelationalLivePlanReading, any Error>.makeStream()
        let task = Task {
            do {
                for try await snapshot in statistics.snapshots(every: interval) {
                    continuation.yield(Self.reading(snapshot))
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    /// A snapshot in the shared views' terms.
    static func reading(_ snapshot: SQLServerLivePlanSnapshot) -> RelationalLivePlanReading {
        let state: RelationalLivePlanReading.State = switch snapshot.state {
        case .waiting: .waiting
        case .running: .running
        case .finished: .finished
        }
        let operators = snapshot.progress.mapValues { progress in
            let state: RelationalLiveOperator.State = switch progress.state {
            case .notStarted: .notStarted
            case .running: .running
            case .finished: .finished
            }
            return RelationalLiveOperator(actualRows: progress.actualRows, estimatedRows: progress.estimatedRows, fraction: progress.fraction,
                                          elapsedMs: progress.elapsedMs, state: state)
        }
        return RelationalLivePlanReading(state: state, plan: snapshot.plan, statementIndex: snapshot.statementIndex, operators: operators,
                                         overallProgress: snapshot.overallProgress, elapsed: snapshot.elapsed)
    }
}
