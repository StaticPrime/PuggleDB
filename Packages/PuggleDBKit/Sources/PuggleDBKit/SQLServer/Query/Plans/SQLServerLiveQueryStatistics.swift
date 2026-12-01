import Foundation

// MARK: Snapshots

/// How far one operator of a running query has got.
public struct SQLServerLiveOperatorProgress: Hashable, Sendable {
    /// Where the operator stands.
    public enum State: String, Hashable, Sendable {
        /// No row has gone through it yet.
        case notStarted
        /// Rows are going through it.
        case running
        /// It’s done: every thread closed it, or the query finished.
        case finished
    }

    /// The operator’s ID (`RelationalPlanNode.id`).
    public var nodeID: Int
    /// Rows it has returned so far, over all its threads and executions.
    public var actualRows: Double
    /// Rows the optimizer expected over all its executions, when the plan says.
    public var estimatedRows: Double?
    /// Its rows as a share of the estimate: 0.5 halfway, above 1 when it returns more than expected; nil without an
    /// estimate.
    public var fraction: Double?
    /// Milliseconds it has run on its own (its longest thread’s, without its inputs’ in row mode), and its CPU time,
    /// when the server says.
    public var elapsedMs: Double?
    public var cpuMs: Double?
    /// Pages it has read from memory, when the server says.
    public var logicalReads: Double?
    /// Where it stands.
    public var state: State

    /// An operator’s progress as one reading found it.
    public init(nodeID: Int, actualRows: Double, estimatedRows: Double? = nil, fraction: Double? = nil, elapsedMs: Double? = nil, cpuMs: Double? = nil,
                logicalReads: Double? = nil, state: State) {
        self.nodeID = nodeID
        self.actualRows = actualRows
        self.estimatedRows = estimatedRows
        self.fraction = fraction
        self.elapsedMs = elapsedMs
        self.cpuMs = cpuMs
        self.logicalReads = logicalReads
        self.state = state
    }
}

/// One reading of a running query: its plan with what each operator has done so far.
public struct SQLServerLivePlanSnapshot: Hashable, Sendable {
    /// Where the query stands.
    public enum State: String, Hashable, Sendable {
        /// The session is running something whose plan the server hasn’t made available yet.
        case waiting
        /// The query is running, and `plan` shows how far it’s got.
        case running
        /// The session runs nothing: the query ended (or hasn’t started).
        case finished
    }

    /// Where the query stands.
    public var state: State
    /// The running batch’s plan, its operators’ actuals being their counters so far; nil before there is one.
    public var plan: RelationalPlan?
    /// The statement of `plan` that’s running.
    public var statementIndex: Int?
    /// Each operator of the running statement, by its ID.
    public var progress: [Int: SQLServerLiveOperatorProgress]
    /// How far the statement has got, from 0 to 1: its operators’ progress weighted by their estimated costs. An
    /// estimate, never above 1; nil without a plan.
    public var overallProgress: Double?
    /// How long the request has run, when the server says.
    public var elapsed: Duration?
    /// Where the counters came from.
    public var source: SQLServerLiveQueryStatistics.Source

    /// A reading as it was taken.
    public init(state: State, plan: RelationalPlan? = nil, statementIndex: Int? = nil, progress: [Int: SQLServerLiveOperatorProgress] = [:],
                overallProgress: Double? = nil, elapsed: Duration? = nil, source: SQLServerLiveQueryStatistics.Source) {
        self.state = state
        self.plan = plan
        self.statementIndex = statementIndex
        self.progress = progress
        self.overallProgress = overallProgress
        self.elapsed = elapsed
        self.source = source
    }
}

// MARK: Polling

/// Live Query Statistics: a running query’s plan with how far each operator has got, read again and again on a pooled
/// connection while the query runs on its own (a console’s), found by that connection’s session ID.
///
/// SQL Server 2019 and later, Azure SQL Database and Managed Instance profile every query lightly by default, so the
/// in-flight plan with its counters is read from `sys.dm_exec_query_statistics_xml`. SQL Server 2017 doesn’t, so the
/// query’s own connection runs `statementsBeforeRun` first (standard profiling, which slows the query a little and adds
/// an actual plan after each statement’s results), and the counters come from `sys.dm_exec_query_profiles`, laid over
/// the cached plan by operator. Reading them needs VIEW SERVER STATE (VIEW SERVER PERFORMANCE STATE on SQL Server 2022
/// and later, VIEW DATABASE STATE on Azure SQL Database).
public final class SQLServerLiveQueryStatistics: @unchecked Sendable {
    // Unchecked: `plans` is only touched under `lock`.

    /// Where the counters come from.
    public enum Source: String, Hashable, Sendable, Codable {
        /// `sys.dm_exec_query_statistics_xml`: the in-flight showplan with its run-time counters.
        case queryStatisticsXML
        /// `sys.dm_exec_query_profiles`, laid over the cached plan by operator.
        case queryProfiles
    }

    /// The session the polling runs on, on its pooled connections.
    public let session: any RelationalSession
    /// The database the polling runs in: the query’s own on Azure SQL Database, where the views see one database.
    public let database: String
    /// The running query’s session ID (`SQLServerConnection.processID`).
    public let processID: Int
    /// Where the counters come from.
    public let source: Source
    private let lock = NSLock()
    private var plans: [String: RelationalPlan] = [:]

    /// Polls `processID`’s query through `session`, reading from the source that suits the server (or `source`).
    public init(session: any RelationalSession, database: String, processID: Int, server: SQLServerServerInfo?, source: Source? = nil) {
        self.session = session
        self.database = database
        self.processID = processID
        self.source = source ?? Self.source(for: server)
    }

    /// The source that suits a server: the in-flight plan from SQL Server 2019 and Azure on, the profiles before.
    public static func source(for server: SQLServerServerInfo?) -> Source {
        guard let server else { return .queryStatisticsXML }
        return server.engineEdition.isCloud || server.majorVersion >= 15 ? .queryStatisticsXML : .queryProfiles
    }

    /// What the query’s own connection runs, each a batch of its own, before the query, so the server profiles it:
    /// standard profiling on SQL Server 2017, nothing where profiling is on by default. With it, the query’s results
    /// hold an actual plan after each statement’s (`SQLServerShowplan.isShowplanResult` finds them).
    public static func statementsBeforeRun(server: SQLServerServerInfo?) -> [String] {
        source(for: server) == .queryProfiles ? ["SET STATISTICS XML ON"] : []
    }

    /// What the query’s own connection runs after the query, turning `statementsBeforeRun` off again.
    public static func statementsAfterRun(server: SQLServerServerInfo?) -> [String] {
        source(for: server) == .queryProfiles ? ["SET STATISTICS XML OFF"] : []
    }

    /// What live statistics cost the server, in a sentence, where it’s worth saying; nil where they’re light.
    public static func note(server: SQLServerServerInfo?) -> String? {
        guard source(for: server) == .queryProfiles else { return nil }
        return "SQL Server 2017 profiles a query only when asked, which slows it down a little while it’s watched."
    }

    // MARK: Reading

    /// One reading of the session’s query: finished when the session runs nothing. Throws a sentence when the login may
    /// not read the views.
    public func snapshot() async throws -> SQLServerLivePlanSnapshot {
        do {
            switch source {
            case .queryStatisticsXML: return try await statisticsXMLSnapshot()
            case .queryProfiles: return try await profilesSnapshot()
            }
        } catch let error as RelationalServerError where [297, 300, 262, 229].contains(error.serverMessage.number ?? 0) {
            throw SQLServerPlanError("Live Query Statistics needs the VIEW SERVER STATE permission (VIEW SERVER PERFORMANCE STATE on SQL Server 2022 and "
                + "later, VIEW DATABASE STATE on Azure SQL Database). Ask the server’s administrator to grant it.")
        }
    }

    /// Readings every `interval`, from the first that finds the query running (or waiting for its plan) until the one
    /// that finds it finished, which ends the stream; cancelling the iterating task stops it. A reading taken before the
    /// query starts is skipped, so polling can start just before the query does.
    public func snapshots(every interval: Duration = .seconds(1)) -> AsyncThrowingStream<SQLServerLivePlanSnapshot, any Error> {
        let (stream, continuation) = AsyncThrowingStream<SQLServerLivePlanSnapshot, any Error>.makeStream()
        let task = Task {
            var started = false
            var last: SQLServerLivePlanSnapshot?
            do {
                while !Task.isCancelled {
                    var reading = try await snapshot()
                    if reading.state == .finished {
                        if started {
                            // The last reading again, every operator done.
                            if var final = last {
                                final.state = .finished
                                final.progress = final.progress.mapValues { progress in
                                    var done = progress
                                    done.state = .finished
                                    return done
                                }
                                reading = final
                            }
                            continuation.yield(reading)
                            break
                        }
                    } else {
                        started = true
                        last = reading
                        continuation.yield(reading)
                    }
                    try await Task.sleep(for: interval)
                }
                continuation.finish()
            } catch is CancellationError {
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    // MARK: The in-flight plan

    /// The SQL that reads the session’s in-flight plan and how long its request has run.
    var statisticsXMLSQL: String {
        """
        SELECT r.total_elapsed_time, CONVERT(nvarchar(max), x.query_plan) AS query_plan
        FROM sys.dm_exec_requests AS r
        OUTER APPLY sys.dm_exec_query_statistics_xml(r.session_id) AS x
        WHERE r.session_id = \(processID)
        """
    }

    private func statisticsXMLSnapshot() async throws -> SQLServerLivePlanSnapshot {
        let result = try await session.query(statisticsXMLSQL, in: database)
        guard let row = result.rows.first else { return SQLServerLivePlanSnapshot(state: .finished, source: source) }
        let elapsed = result.value("total_elapsed_time", in: row).flatMap(Double.init).map { Duration.milliseconds($0) }
        guard let xml = result.value("query_plan", in: row), SQLServerShowplan.isShowplan(xml) else {
            return SQLServerLivePlanSnapshot(state: .waiting, elapsed: elapsed, source: source)
        }
        let plan = try SQLServerShowplan.plan(fromXML: xml)
        // The running statement is the one with counters; else the first with a plan.
        let index = plan.statements.firstIndex { $0.nodes.contains { $0.actualRows != nil } } ?? plan.statements.firstIndex { $0.root != nil }
        guard let index else { return SQLServerLivePlanSnapshot(state: .waiting, plan: plan, elapsed: elapsed, source: source) }
        let progress = Dictionary(plan.statements[index].nodes.map { ($0.id, Self.progress(of: $0, counters: nil)) }, uniquingKeysWith: { first, _ in first })
        return SQLServerLivePlanSnapshot(state: .running, plan: plan, statementIndex: index, progress: progress,
                                         overallProgress: Self.overallProgress(plan.statements[index], progress), elapsed: elapsed, source: source)
    }

    // MARK: Profiles

    /// The SQL that reads the session’s operator counters, one row per operator and thread. The running statement’s
    /// place in its batch comes from the request, since the profiles don’t say.
    var profilesSQL: String {
        """
        SELECT p.node_id, p.thread_id, p.row_count, p.estimate_row_count, p.elapsed_time_ms, p.cpu_time_ms, p.logical_read_count,
            p.physical_read_count, p.rebind_count, p.rewind_count, p.end_of_scan_count, p.open_time, p.first_row_time, p.close_time,
            CONVERT(varchar(130), p.plan_handle, 1) AS plan_handle, r.statement_start_offset, r.statement_end_offset, r.total_elapsed_time
        FROM sys.dm_exec_query_profiles AS p
        LEFT JOIN sys.dm_exec_requests AS r ON r.session_id = p.session_id AND r.request_id = p.request_id
        WHERE p.session_id = \(processID)
        ORDER BY p.node_id, p.thread_id
        """
    }

    /// The SQL that reads the cached plan of one statement.
    static func cachedPlanSQL(handle: String, start: Int, end: Int) -> String {
        "SELECT query_plan FROM sys.dm_exec_text_query_plan(\(handle), \(start), \(end))"
    }

    private func profilesSnapshot() async throws -> SQLServerLivePlanSnapshot {
        let result = try await session.query(profilesSQL, in: database)
        guard let first = result.rows.first else { return SQLServerLivePlanSnapshot(state: .finished, source: source) }
        func value(_ name: String, _ row: RelationalRow) -> Double? { result.value(name, in: row).flatMap(Double.init) }
        let elapsed = value("total_elapsed_time", first).map { Duration.milliseconds($0) }
        guard let handle = result.value("plan_handle", in: first), SQLServerQueryText.isBinaryLiteral(handle), handle.count > 2,
              let start = value("statement_start_offset", first).map(Int.init), let end = value("statement_end_offset", first).map(Int.init) else {
            return SQLServerLivePlanSnapshot(state: .waiting, elapsed: elapsed, source: source)
        }
        let key = "\(handle)/\(start)/\(end)"
        var plan = lock.withLock { plans[key] }
        if plan == nil {
            let text = try await session.query(Self.cachedPlanSQL(handle: handle, start: start, end: end), in: database).rows.first.flatMap { $0.first ?? nil }
            guard let text, SQLServerShowplan.isShowplan(text) else { return SQLServerLivePlanSnapshot(state: .waiting, elapsed: elapsed, source: source) }
            let read = try SQLServerShowplan.plan(fromXML: text)
            lock.withLock { plans[key] = read }
            plan = read
        }
        guard var plan, let index = plan.statements.firstIndex(where: { $0.root != nil }), let root = plan.statements[index].root else {
            return SQLServerLivePlanSnapshot(state: .waiting, elapsed: elapsed, source: source)
        }
        // Each operator’s counters added up over its threads.
        var counters: [Int: Counters] = [:]
        for row in result.rows {
            guard let node = value("node_id", row).map(Int.init) else { continue }
            var counter = counters[node] ?? Counters()
            counter.rows += value("row_count", row) ?? 0
            counter.elapsed = max(counter.elapsed ?? 0, value("elapsed_time_ms", row) ?? 0)
            counter.cpu = (counter.cpu ?? 0) + (value("cpu_time_ms", row) ?? 0)
            counter.logicalReads = (counter.logicalReads ?? 0) + (value("logical_read_count", row) ?? 0)
            counter.physicalReads = (counter.physicalReads ?? 0) + (value("physical_read_count", row) ?? 0)
            counter.threads += 1
            let opened = (value("open_time", row) ?? 0) > 0 || (value("first_row_time", row) ?? 0) > 0
            let closed = (value("close_time", row) ?? 0) > 0
            if opened { counter.opened += 1 }
            if closed { counter.closed += 1 }
            // A thread’s executions: each one that ended, and one still going; or its rebinds and rewinds when more.
            let ended = (value("end_of_scan_count", row) ?? 0) + (opened && !closed ? 1 : 0)
            counter.executions += max(ended, (value("rebind_count", row) ?? 0) + (value("rewind_count", row) ?? 0), opened ? 1 : 0)
            counters[node] = counter
        }
        let laidOver = Self.layingOver(counters, on: root).node
        plan.statements[index].root = laidOver
        plan.isActual = true
        let progress = Dictionary(plan.statements[index].nodes.map { ($0.id, Self.progress(of: $0, counters: counters[$0.id])) },
                                  uniquingKeysWith: { first, _ in first })
        return SQLServerLivePlanSnapshot(state: .running, plan: plan, statementIndex: index, progress: progress,
                                         overallProgress: Self.overallProgress(plan.statements[index], progress), elapsed: elapsed, source: source)
    }

    /// One operator’s counters, added up over its threads.
    struct Counters: Hashable {
        var rows: Double = 0
        var executions: Double = 0
        var elapsed: Double?
        var cpu: Double?
        var logicalReads: Double?
        var physicalReads: Double?
        var threads = 0
        var opened = 0
        var closed = 0
    }

    /// The plan with each operator’s counters as its actuals, read the way plans are: rows per execution, and time and
    /// CPU of its own (in row mode the counters hold its inputs’ too, which are taken off); with its inclusive time and
    /// CPU, for its parent to take off.
    static func layingOver(_ counters: [Int: Counters], on node: RelationalPlanNode) -> (node: RelationalPlanNode, elapsed: Double?, cpu: Double?) {
        var node = node
        var childElapsed: Double?
        var childCPU: Double?
        node.children = node.children.map { child in
            let laid = layingOver(counters, on: child)
            if let elapsed = laid.elapsed { childElapsed = (childElapsed ?? 0) + elapsed }
            if let cpu = laid.cpu { childCPU = (childCPU ?? 0) + cpu }
            return laid.node
        }
        var elapsed = childElapsed
        var cpu = childCPU
        if let counter = counters[node.id] {
            let executions = max(counter.executions, 1)
            node.actualExecutions = counter.executions
            node.actualRows = counter.rows / executions
            node.actualLogicalReads = counter.logicalReads
            let batch = node.executionMode == "Batch"
            if let reported = counter.elapsed {
                node.actualTimeMs = batch ? reported : max(0, reported - (childElapsed ?? 0))
                elapsed = batch ? reported + (childElapsed ?? 0) : reported
            }
            if let reported = counter.cpu {
                node.actualCPUms = batch ? reported : max(0, reported - (childCPU ?? 0))
                cpu = batch ? reported + (childCPU ?? 0) : reported
            }
            if let logical = counter.logicalReads, logical + (counter.physicalReads ?? 0) > 0 {
                node.properties.removeAll { $0.name == "Buffers" }
                node.properties.insert(RelationalPlanProperty(name: "Buffers", value: "\(Int64(logical).formatted()) logical, "
                                                              + "\(Int64(counter.physicalReads ?? 0).formatted()) physical"), at: 0)
            }
        }
        return (node, elapsed, cpu)
    }

    // MARK: Progress

    /// An operator’s progress: its rows over all executions against its estimate over all executions, and its state from
    /// its threads (or, from the in-flight plan, from whether rows went through it).
    static func progress(of node: RelationalPlanNode, counters: Counters?) -> SQLServerLiveOperatorProgress {
        let actual = (node.actualRows ?? 0) * max(node.actualExecutions ?? 1, 1)
        let estimated = node.estimatedRows.map { $0 * (node.estimatedExecutions ?? 1) }
        let fraction = estimated.flatMap { $0 > 0 ? actual / $0 : nil }
        var state = SQLServerLiveOperatorProgress.State.notStarted
        if let counters {
            if counters.threads > 0, counters.closed == counters.threads {
                state = .finished
            } else if counters.opened > 0 || counters.rows > 0 {
                state = .running
            }
        } else if actual > 0 || (node.actualExecutions ?? 0) > 0 {
            state = .running
        }
        return SQLServerLiveOperatorProgress(nodeID: node.id, actualRows: actual, estimatedRows: estimated, fraction: fraction, elapsedMs: node.actualTimeMs,
                                             cpuMs: node.actualCPUms, logicalReads: node.actualLogicalReads, state: state)
    }

    /// The statement’s operators’ progress (a finished one counts whole, the rest by their rows against the estimate,
    /// at most whole), weighted by their estimated costs; nil when no operator has a cost.
    static func overallProgress(_ statement: RelationalPlanStatement, _ progress: [Int: SQLServerLiveOperatorProgress]) -> Double? {
        var total = 0.0
        var done = 0.0
        for node in statement.nodes {
            let weight = node.operatorCost ?? 0
            guard weight > 0, let state = progress[node.id] else { continue }
            total += weight
            switch state.state {
            case .finished: done += weight
            case .running: done += weight * min(state.fraction ?? 0, 1)
            case .notStarted: break
            }
        }
        guard total > 0 else { return nil }
        return min(max(done / total, 0), 1)
    }
}
