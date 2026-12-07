import Foundation

/// What PuggleDB read of one statement's plan, as a plan file keeps it: the statement, and either EXPLAIN's lines or
/// what Redshift recorded of its run (SYS_QUERY_HISTORY's row, SYS_QUERY_EXPLAIN's and SYS_QUERY_DETAIL's rows, the
/// child queries' text, and on a provisioned cluster SVL_QUERY_SUMMARY's steps and STL_ALERT_EVENT_LOG's alerts), each
/// row by its column names in lower case, NULLs left out.
struct RedshiftPlanRun: Codable, Hashable, Sendable {
    typealias Row = [String: String]

    var sql: String
    /// The statement's query ID in the SYS views (`last_user_query_id()`).
    var queryID: Int64?
    /// The run's time as PuggleDB measured it, in milliseconds.
    var elapsedMs: Double?
    /// EXPLAIN's lines: the estimated plan, or an actual plan's stand-in when Redshift kept none of the run.
    var explain: [String]?
    var history: Row?
    var nodes: [Row]
    var steps: [Row]
    var childTexts: [Row]
    var summary: [Row]
    var alerts: [Row]
    /// Sentences about how the plan was read, shown with it.
    var notes: [String]

    init(sql: String, queryID: Int64? = nil, elapsedMs: Double? = nil, explain: [String]? = nil, history: Row? = nil, nodes: [Row] = [], steps: [Row] = [],
         childTexts: [Row] = [], summary: [Row] = [], alerts: [Row] = [], notes: [String] = []) {
        self.sql = sql
        self.queryID = queryID
        self.elapsedMs = elapsedMs
        self.explain = explain
        self.history = history
        self.nodes = nodes
        self.steps = steps
        self.childTexts = childTexts
        self.summary = summary
        self.alerts = alerts
        self.notes = notes
    }

    private enum CodingKeys: String, CodingKey {
        case sql, queryID = "queryId", elapsedMs, explain, history, nodes, steps, childTexts, summary, alerts, notes
    }

    /// Every part but the statement may be missing.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sql = try container.decodeIfPresent(String.self, forKey: .sql) ?? ""
        queryID = try container.decodeIfPresent(Int64.self, forKey: .queryID)
        elapsedMs = try container.decodeIfPresent(Double.self, forKey: .elapsedMs)
        explain = try container.decodeIfPresent([String].self, forKey: .explain)
        history = try container.decodeIfPresent(Row.self, forKey: .history)
        nodes = try container.decodeIfPresent([Row].self, forKey: .nodes) ?? []
        steps = try container.decodeIfPresent([Row].self, forKey: .steps) ?? []
        childTexts = try container.decodeIfPresent([Row].self, forKey: .childTexts) ?? []
        summary = try container.decodeIfPresent([Row].self, forKey: .summary) ?? []
        alerts = try container.decodeIfPresent([Row].self, forKey: .alerts) ?? []
        notes = try container.decodeIfPresent([String].self, forKey: .notes) ?? []
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sql, forKey: .sql)
        try container.encodeIfPresent(queryID, forKey: .queryID)
        try container.encodeIfPresent(elapsedMs, forKey: .elapsedMs)
        try container.encodeIfPresent(explain, forKey: .explain)
        try container.encodeIfPresent(history, forKey: .history)
        if !nodes.isEmpty { try container.encode(nodes, forKey: .nodes) }
        if !steps.isEmpty { try container.encode(steps, forKey: .steps) }
        if !childTexts.isEmpty { try container.encode(childTexts, forKey: .childTexts) }
        if !summary.isEmpty { try container.encode(summary, forKey: .summary) }
        if !alerts.isEmpty { try container.encode(alerts, forKey: .alerts) }
        if !notes.isEmpty { try container.encode(notes, forKey: .notes) }
    }

    /// A result's rows by their columns' names in lower case, NULLs left out.
    static func rows(_ result: RelationalResult) -> [Row] {
        let names = result.columns.map { $0.name.lowercased() }
        return result.rows.map { row in
            var object: Row = [:]
            for (index, name) in names.enumerated() where index < row.count {
                if let value = row[index] { object[name] = value }
            }
            return object
        }
    }
}

/// How long an actual plan waits for Redshift to record a run before each read of its system views. The reads stop at
/// the first that finds the run whole; on Serverless, where every query is billed, there are only two.
public struct RedshiftPlanWaits: Hashable, Sendable {
    public var delays: [Duration]

    public init(delays: [Duration]) {
        self.delays = delays
    }

    /// Six reads over about ten seconds.
    public static let provisioned = RedshiftPlanWaits(delays: [.zero, .milliseconds(500), .seconds(1), .seconds(2), .seconds(3), .seconds(4)])
    /// Two reads over about three seconds.
    public static let serverless = RedshiftPlanWaits(delays: [.milliseconds(750), .seconds(2)])
    /// One read, at once (tests and plans read again).
    public static let once = RedshiftPlanWaits(delays: [.zero])

    public static func standard(for deployment: RedshiftDeployment) -> RedshiftPlanWaits {
        deployment == .serverless ? .serverless : .provisioned
    }

    /// The seconds the reads may take in all, for a sentence.
    var totalSeconds: Int {
        let total = delays.reduce(Duration.zero, +)
        return max(1, Int((Double(total.components.seconds) + Double(total.components.attoseconds) / 1e18).rounded()))
    }
}

/// The SQL that reads what Redshift recorded of a run, and the plan statements built from it.
///
/// - SYS_QUERY_HISTORY gives the run's status and times (planning, queuing, compiling, locking, running), on both
///   deployments.
/// - SYS_QUERY_EXPLAIN gives the plan Redshift ran, one tree per child query: Redshift may rewrite a statement into
///   several, each with its own plan.
/// - SYS_QUERY_DETAIL gives each step's rows, bytes, blocks, spills to disk, skew and alerts, by plan node. A node's
///   actual rows are its last step's output. Times are kept per segment, which several nodes share, so they're shown
///   with each node's segments rather than as the node's own.
/// - On a provisioned cluster, SVL_QUERY_SUMMARY (through STL_EXPLAIN and STL_PLAN_INFO) adds each step's working
///   memory, whether it ran on disk and the rows a scan read before filtering, and STL_ALERT_EVENT_LOG the alerts with
///   AWS's solutions.
enum RedshiftActualPlan {
    // MARK: Reading

    /// The run's history, plan nodes and steps, in one request; `queryID` is the SYS views' query ID.
    static func readSQL(queryID: Int64) -> String {
        """
        SELECT query_id, TRIM(status) AS status, result_cache_hit, result_cache_query_id, elapsed_time, queue_time, planning_time, compile_time, \
        lock_wait_time, execution_time, returned_rows, returned_bytes, TRIM(error_message) AS error_message FROM sys_query_history \
        WHERE query_id = \(queryID);
        SELECT child_query_sequence, plan_node_id, plan_parent_id, RTRIM(plan_node) AS plan_node, RTRIM(plan_info) AS plan_info FROM sys_query_explain \
        WHERE query_id = \(queryID) ORDER BY child_query_sequence, plan_node_id;
        SELECT child_query_sequence, plan_node_id, plan_parent_id, stream_id, segment_id, step_id, TRIM(step_name) AS step_name, \
        TRIM(table_name) AS table_name, duration, input_rows, output_rows, input_bytes, output_bytes, blocks_read, blocks_write, \
        spilled_block_local_disk, spilled_block_remote_disk, data_skewness, time_skewness, is_active, is_rrscan, TRIM(alert) AS alert \
        FROM sys_query_detail WHERE query_id = \(queryID) ORDER BY child_query_sequence, stream_id, segment_id, step_id
        """
    }

    /// The child queries' text, 200 characters to a row. Each row is CHAR(200), so only the last one is padded: the
    /// padding is trimmed from the joined text (`childText`), never from a row, which may end in one of the text's spaces.
    static func childTextSQL(queryID: Int64) -> String {
        "SELECT child_query_sequence, sequence, text FROM sys_child_query_text WHERE query_id = \(queryID) ORDER BY child_query_sequence, sequence"
    }

    /// A provisioned cluster's step summaries and alerts for the run's child queries.
    static func provisionedSQL(queryID: Int64) -> String {
        """
        SELECT e.child_query_sequence, e.nodeid, s.seg, s.step, TRIM(s.label) AS label, s.rows, s.bytes, s.maxtime, s.avgtime, s.is_diskbased, \
        s.workmem, s.rows_pre_filter FROM stl_explain e JOIN stl_plan_info p ON p.query = e.query AND p.nodeid = e.nodeid \
        JOIN svl_query_summary s ON s.query = p.query AND s.seg = p.segment AND s.step = p.step WHERE e.user_query_id = \(queryID) \
        ORDER BY e.child_query_sequence, e.nodeid, s.seg, s.step;
        SELECT DISTINCT e.child_query_sequence, TRIM(a.event) AS event, TRIM(a.solution) AS solution FROM stl_alert_event_log a \
        JOIN (SELECT DISTINCT query, child_query_sequence FROM stl_explain WHERE user_query_id = \(queryID)) e ON e.query = a.query ORDER BY 1, 2
        """
    }

    /// Takes the three results of `readSQL` into the run.
    static func take(_ results: [RelationalResult], into run: inout RedshiftPlanRun) {
        let sets = results.filter(\.hasResultSet)
        guard sets.count >= 3 else { return }
        run.history = RedshiftPlanRun.rows(sets[0]).first
        run.nodes = RedshiftPlanRun.rows(sets[1])
        run.steps = RedshiftPlanRun.rows(sets[2])
    }

    /// Whether the run is recorded whole: it finished, and its plan and steps are there (or it was answered from the
    /// result cache, which keeps neither).
    static func isComplete(_ run: RedshiftPlanRun) -> Bool {
        guard let history = run.history else { return false }
        let status = (history["status"] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        guard ["success", "failed", "canceled", "cancelled", "aborted"].contains(status) else { return false }
        if isTrue(history["result_cache_hit"]) { return true }
        return !run.nodes.isEmpty && run.steps.contains { int($0["step_id"]) != -1 } && !run.steps.contains { isTrue($0["is_active"]) }
    }

    // MARK: Statements

    /// The run's plan statements: one per child query from the SYS views, or EXPLAIN's estimated plan with the run's
    /// figures when Redshift kept no plan of it.
    static func statements(_ run: RedshiftPlanRun, firstID: Int) -> [RelationalPlanStatement] {
        let notes = run.notes.map { RelationalPlanWarning(kind: "note", message: $0) }
        let history = historyProperties(run)
        let children = Array(Set(run.nodes.map(child))).sorted()
        guard !children.isEmpty else {
            var statements = RedshiftPlanText.statements(fromLines: run.explain ?? [], sql: run.sql, firstID: firstID, warnings: [], properties: [])
            if statements.isEmpty { statements = [RelationalPlanStatement(id: firstID, text: run.sql, kind: "Actual")] }
            statements[0].warnings = notes + statements[0].warnings + alertWarnings(run, child: nil)
            statements[0].properties = history + statements[0].properties
            applyTimes(run, to: &statements[0])
            return statements
        }
        return children.enumerated().map { index, child in
            var statement = Self.statement(run, child: child, id: firstID + index, isOnly: children.count == 1)
            if index == 0 {
                statement.warnings = notes + statement.warnings
                statement.properties = history + statement.properties
                applyTimes(run, to: &statement)
                if children.count > 1 {
                    statement.properties.insert(RelationalPlanProperty(name: "Child queries", value: "Redshift ran the statement as \(children.count) "
                        + "queries, each with its own plan."), at: 0)
                    statement.executionTime = childDuration(run, child: child) ?? statement.executionTime
                }
            } else {
                statement.executionTime = childDuration(run, child: child)
            }
            return statement
        }
    }

    /// One child query's plan.
    static func statement(_ run: RedshiftPlanRun, child: Int, id: Int, isOnly: Bool) -> RelationalPlanStatement {
        var order: [Int] = []
        var texts: [Int: String] = [:]
        var parents: [Int: Int] = [:]
        var details: [Int: [RelationalPlanProperty]] = [:]
        var warnings: [RelationalPlanWarning] = []
        for row in run.nodes where Self.child(row) == child {
            let nodeID = int(row["plan_node_id"]) ?? (order.last ?? 0) + 1
            let text = row["plan_node"] ?? ""
            if let warning = RedshiftPlanText.warning(text) {
                warnings.append(RelationalPlanWarning(kind: RedshiftPlanText.warningKind(warning), message: warning))
                continue
            }
            if texts[nodeID] == nil, !text.trimmingCharacters(in: .whitespaces).isEmpty {
                order.append(nodeID)
                texts[nodeID] = text
                parents[nodeID] = int(row["plan_parent_id"])
            }
            for line in (row["plan_info"] ?? "").components(separatedBy: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                if let warning = RedshiftPlanText.warning(line) {
                    warnings.append(RelationalPlanWarning(kind: RedshiftPlanText.warningKind(warning), message: warning))
                } else {
                    details[nodeID, default: []].append(RedshiftPlanText.detail(line))
                }
            }
        }
        let steps = run.steps.filter { Self.child($0) == child && (int($0["step_id"]) ?? -1) != -1 }
        let segments = segmentDurations(run, child: child)
        var matched = Set<Int>()
        let nodes = order.map { nodeID -> (id: Int, parent: Int?, node: RelationalPlanNode) in
            var node = RedshiftPlanText.node(id: nodeID, RedshiftPlanText.nodeText(texts[nodeID] ?? ""), details: details[nodeID] ?? [])
            let own = steps.filter { int($0["plan_node_id"]) == nodeID }
            if !own.isEmpty { matched.insert(nodeID) }
            addActuals(own, segments: segments, to: &node)
            addSummary(run.summary.filter { Self.child($0) == child && int($0["nodeid"]) == nodeID }, to: &node)
            let parent = parents[nodeID].flatMap { $0 > 0 ? $0 : nil }
            return (nodeID, parent, node)
        }
        var properties: [RelationalPlanProperty] = []
        let unmatched = steps.filter { step in !matched.contains(int(step["plan_node_id"]) ?? Int.min) }
        if !unmatched.isEmpty {
            properties.append(RelationalPlanProperty(name: "Steps without a plan node", children: unmatched.map(stepProperty)))
            for alert in Set(unmatched.compactMap { nonEmpty($0["alert"]) }).sorted() {
                warnings.append(RelationalPlanWarning(kind: "alert", message: alertMessage(alert)))
            }
        }
        if !isOnly, let duration = childDuration(run, child: child) {
            properties.append(RelationalPlanProperty(name: "Child query time", value: RedshiftPlanFormat.microseconds(duration * 1000)))
        }
        let text = isOnly ? run.sql : (childText(run, child: child) ?? (child == 1 ? run.sql : ""))
        let root = RedshiftPlanText.tree(nodes)
        return RelationalPlanStatement(id: id, text: text, kind: isOnly ? "Actual" : "Child query \(child)", root: root, estimatedCost: root?.estimatedCost,
                                       warnings: warnings + alertWarnings(run, child: child), properties: properties)
    }

    /// A node's steps' figures: its actual rows (its last step's output), the rows its first step read, its segments'
    /// times, spills, skew and alerts.
    static func addActuals(_ steps: [RedshiftPlanRun.Row], segments: [Int: Double], to node: inout RelationalPlanNode) {
        guard !steps.isEmpty else { return }
        let ordered = steps.sorted { order($0).lexicographicallyPrecedes(order($1)) }
        node.actualRows = ordered.last.flatMap { double($0["output_rows"]) }
        if let read = ordered.compactMap({ double($0["input_rows"]) }).max(), read > 0 { node.actualRowsRead = read }
        if node.object == nil, let table = ordered.compactMap({ nonEmpty($0["table_name"]) }).first { node.object = table }
        var summary: [RelationalPlanProperty] = []
        if let rows = node.actualRows { summary.append(RelationalPlanProperty(name: "Actual rows", value: RedshiftPlanFormat.number(rows))) }
        let nodeSegments = Array(Set(ordered.compactMap { int($0["segment_id"]) })).sorted()
        let times = nodeSegments.compactMap { segment in segments[segment].map { "segment \(segment): " + RedshiftPlanFormat.microseconds($0) } }
        if !times.isEmpty {
            let value = times.joined(separator: ", ")
            summary.append(RelationalPlanProperty(name: "Segment time", value: value.prefix(1).uppercased() + value.dropFirst()))
        }
        if ordered.contains(where: { isTrue($0["is_rrscan"]) }) {
            summary.append(RelationalPlanProperty(name: "Range-restricted scan", value: "Yes: the sort key let it skip blocks."))
        }
        node.summary.insert(contentsOf: summary, at: 0)
        node.properties.insert(RelationalPlanProperty(name: "Steps", children: ordered.map(stepProperty)), at: 0)
        node.properties.insert(contentsOf: summary, at: 0)
        let local = ordered.compactMap { double($0["spilled_block_local_disk"]) }.reduce(0, +)
        let remote = ordered.compactMap { double($0["spilled_block_remote_disk"]) }.reduce(0, +)
        if local + remote > 0 {
            var places: [String] = []
            if local > 0 { places.append(RedshiftPlanFormat.number(local) + " MB to local disk") }
            if remote > 0 { places.append(RedshiftPlanFormat.number(remote) + " MB to remote storage") }
            node.warnings.append(RelationalPlanWarning(kind: "spill", message: "It spilled " + places.joined(separator: " and ")
                + ": the memory the query had couldn’t hold what it worked on."))
        }
        let dataSkew = ordered.compactMap { double($0["data_skewness"]) }.max() ?? 0
        let timeSkew = ordered.compactMap { double($0["time_skewness"]) }.max() ?? 0
        if max(dataSkew, timeSkew) >= 50 {
            let which = dataSkew >= timeSkew ? "rows (\(Int(dataSkew))% skew)" : "time (\(Int(timeSkew))% skew)"
            node.warnings.append(RelationalPlanWarning(kind: "skew", message: "Its \(which) were spread unevenly across the slices, so some did more of "
                + "the work than others. Review the distribution key of the tables it reads."))
        }
        for alert in Set(ordered.compactMap { nonEmpty($0["alert"]) }).sorted() {
            node.warnings.append(RelationalPlanWarning(kind: "alert", message: alertMessage(alert)))
        }
    }

    /// A provisioned cluster's figures for a node's steps: working memory, steps that ran on disk, and the rows a scan
    /// read before filtering.
    static func addSummary(_ rows: [RedshiftPlanRun.Row], to node: inout RelationalPlanNode) {
        guard !rows.isEmpty else { return }
        if let memory = rows.compactMap({ double($0["workmem"]) }).max(), memory > 0 {
            node.properties.append(RelationalPlanProperty(name: "Working memory", value: RedshiftPlanFormat.bytes(memory)))
        }
        if let read = rows.compactMap({ double($0["rows_pre_filter"]) }).max(), read > 0 {
            node.properties.append(RelationalPlanProperty(name: "Rows before filtering", value: RedshiftPlanFormat.number(read)))
        }
        let labels = rows.compactMap { nonEmpty($0["label"]) }
        if !labels.isEmpty { node.properties.append(RelationalPlanProperty(name: "Step labels", value: labels.joined(separator: ", "))) }
        let disk = rows.filter { isTrue($0["is_diskbased"]) }.compactMap { nonEmpty($0["label"]) }
        if !disk.isEmpty || rows.contains(where: { isTrue($0["is_diskbased"]) }) {
            let steps = disk.isEmpty ? "" : " (" + disk.joined(separator: ", ") + ")"
            node.warnings.append(RelationalPlanWarning(kind: "diskBased", message: "It ran on disk\(steps): its working memory wasn’t enough."))
        }
    }

    /// A step as a property: "Segment 2, step 0: scan", its rows out ("1 row", "8798 rows"), and its rows, bytes and
    /// blocks.
    static func stepProperty(_ step: RedshiftPlanRun.Row) -> RelationalPlanProperty {
        let name = "Segment \(step["segment_id"] ?? "?"), step \(step["step_id"] ?? "?")" + (nonEmpty(step["step_name"]).map { ": " + $0 } ?? "")
        let fields: [(String, String, Bool)] = [("input_rows", "Rows in", false), ("output_rows", "Rows out", false), ("input_bytes", "Bytes in", true),
                                                ("output_bytes", "Bytes out", true), ("blocks_read", "Blocks read", false),
                                                ("blocks_write", "Blocks written", false), ("spilled_block_local_disk", "Spilled to local disk (MB)", false),
                                                ("spilled_block_remote_disk", "Spilled to remote storage (MB)", false),
                                                ("data_skewness", "Data skew (%)", false), ("time_skewness", "Time skew (%)", false)]
        var children = fields.compactMap { key, label, isBytes -> RelationalPlanProperty? in
            guard let value = double(step[key]) else { return nil }
            return RelationalPlanProperty(name: label, value: isBytes ? RedshiftPlanFormat.bytes(value) : RedshiftPlanFormat.number(value))
        }
        if let table = nonEmpty(step["table_name"]) { children.insert(RelationalPlanProperty(name: "Table", value: table), at: 0) }
        if let duration = double(step["duration"]) {
            children.append(RelationalPlanProperty(name: "Segment time", value: RedshiftPlanFormat.microseconds(duration)))
        }
        if let alert = nonEmpty(step["alert"]) { children.append(RelationalPlanProperty(name: "Alert", value: alert)) }
        let rows = double(step["output_rows"]).map { RedshiftPlanFormat.number($0) + ($0 == 1 ? " row" : " rows") }
        return RelationalPlanProperty(name: name, value: rows ?? "", children: children)
    }

    // MARK: The run

    /// The history's figures: the query, its status, where its time went, its rows, and whether the result cache answered.
    static func historyProperties(_ run: RedshiftPlanRun) -> [RelationalPlanProperty] {
        var properties: [RelationalPlanProperty] = []
        if let queryID = run.queryID, queryID > 0 { properties.append(RelationalPlanProperty(name: "Query ID", value: String(queryID))) }
        if let history = run.history {
            if let status = nonEmpty(history["status"]) { properties.append(RelationalPlanProperty(name: "Status", value: status)) }
            if let error = nonEmpty(history["error_message"]) { properties.append(RelationalPlanProperty(name: "Error", value: error)) }
            let times = [("elapsed_time", "Elapsed"), ("queue_time", "Queued"), ("planning_time", "Planning"), ("compile_time", "Compiling"),
                         ("lock_wait_time", "Waiting for locks"), ("execution_time", "Running")]
            for (key, name) in times {
                if let value = double(history[key]) { properties.append(RelationalPlanProperty(name: name, value: RedshiftPlanFormat.microseconds(value))) }
            }
            if let rows = double(history["returned_rows"]) { properties.append(RelationalPlanProperty(name: "Rows returned", value: RedshiftPlanFormat.number(rows))) }
            if isTrue(history["result_cache_hit"]) {
                let source = int(history["result_cache_query_id"]).map { " of query \($0)" } ?? ""
                properties.append(RelationalPlanProperty(name: "Result cache", value: "Used: the result\(source) was reused, so the statement didn’t run."))
            }
        }
        if let elapsed = run.elapsedMs {
            properties.append(RelationalPlanProperty(name: "Time measured by PuggleDB", value: RedshiftPlanFormat.microseconds(elapsed * 1000)))
        }
        return properties
    }

    /// The history's planning, compiling and running times on the statement, in milliseconds.
    static func applyTimes(_ run: RedshiftPlanRun, to statement: inout RelationalPlanStatement) {
        guard let history = run.history else {
            statement.executionTime = statement.executionTime ?? run.elapsedMs
            return
        }
        statement.executionTime = double(history["execution_time"]).map { $0 / 1000 } ?? run.elapsedMs
        statement.planningTime = double(history["planning_time"]).map { $0 / 1000 }
        statement.compileTime = double(history["compile_time"]).map { $0 / 1000 }
    }

    /// A child query's own time, in milliseconds: its child-query row's duration.
    static func childDuration(_ run: RedshiftPlanRun, child: Int) -> Double? {
        run.steps.first { Self.child($0) == child && int($0["stream_id"]) == -1 && int($0["segment_id"]) == -1 && int($0["step_id"]) == -1 }
            .flatMap { double($0["duration"]) }.map { $0 / 1000 }
    }

    /// Each segment's time, in microseconds, from its segment row (or its steps', which carry the segment's).
    static func segmentDurations(_ run: RedshiftPlanRun, child: Int) -> [Int: Double] {
        var durations: [Int: Double] = [:]
        for row in run.steps where Self.child(row) == child {
            guard let segment = int(row["segment_id"]), segment >= 0, let duration = double(row["duration"]) else { continue }
            if int(row["step_id"]) == -1 || durations[segment] == nil { durations[segment] = duration }
        }
        return durations
    }

    /// A child query's text, its rows joined in order.
    static func childText(_ run: RedshiftPlanRun, child: Int) -> String? {
        let parts = run.childTexts.filter { Self.child($0) == child }.sorted { (int($0["sequence"]) ?? 0) < (int($1["sequence"]) ?? 0) }.compactMap { $0["text"] }
        let text = parts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// The provisioned alerts of a child query (or of every one, for nil), each with AWS's solution.
    static func alertWarnings(_ run: RedshiftPlanRun, child: Int?) -> [RelationalPlanWarning] {
        var seen: Set<String> = []
        return run.alerts.filter { child == nil || Self.child($0) == child }.compactMap { row in
            guard let event = nonEmpty(row["event"]), seen.insert(event).inserted else { return nil }
            let solution = nonEmpty(row["solution"])
            return RelationalPlanWarning(kind: "alert", message: sentence(event) + (solution.map { " " + sentence($0) } ?? ""))
        }
    }

    /// An alert with AWS's solution for it, as STL_ALERT_EVENT_LOG pairs them.
    static func alertMessage(_ alert: String) -> String {
        let lower = alert.lowercased()
        guard let solution = alertSolutions.first(where: { lower.hasPrefix($0.event.lowercased()) })?.solution else { return sentence(alert) }
        return sentence(alert) + " " + sentence(solution)
    }

    /// AWS's alert events and their solutions.
    static let alertSolutions: [(event: String, solution: String)] = [
        ("Missing query planner statistics", "Run the ANALYZE command"),
        ("Nested Loop Join in the query plan", "Review the join predicates to avoid Cartesian products"),
        ("Scanned a large number of deleted rows", "Run the VACUUM command to reclaim deleted space"),
        ("Distributed a large number of rows across the network", "Review the choice of distribution key to collocate the join or aggregation"),
        ("Broadcasted a large number of rows across the network", "Review the choice of distribution key to collocate the join and consider using "
            + "distributed tables"),
        ("DS_DIST_ALL_INNER for Hash Join in the query plan", "Review the choice of distribution strategy to distribute the inner, rather than outer, "
            + "table"),
        ("Very selective query filter", "Review the choice of sort key to enable range restricted scans"),
    ]

    // MARK: Values

    static func child(_ row: RedshiftPlanRun.Row) -> Int {
        int(row["child_query_sequence"]) ?? 1
    }

    static func order(_ row: RedshiftPlanRun.Row) -> [Int] {
        [int(row["stream_id"]) ?? 0, int(row["segment_id"]) ?? 0, int(row["step_id"]) ?? 0]
    }

    static func int(_ text: String?) -> Int? {
        text.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    static func double(_ text: String?) -> Double? {
        text.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    }

    static func isTrue(_ text: String?) -> Bool {
        ["t", "true", "1", "yes", "y", "on"].contains((text ?? "").trimmingCharacters(in: .whitespaces).lowercased())
    }

    static func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// Text ending in a full stop.
    static func sentence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return trimmed }
        return ".!?".contains(last) ? trimmed : trimmed + "."
    }
}
