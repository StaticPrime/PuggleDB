#if DEBUG
import Foundation
import os
import PuggleDBKit

/// What the made-up account answers for the Query area: EXPLAIN's plans of reads and changes of the made-up tables,
/// `last_user_query_id()`, and what an actual plan reads of a run: SYS_QUERY_HISTORY's row, SYS_QUERY_EXPLAIN's and
/// SYS_QUERY_DETAIL's rows, SYS_CHILD_QUERY_TEXT's, and on the provisioned cluster the steps' summaries (STL_EXPLAIN,
/// STL_PLAN_INFO and SVL_QUERY_SUMMARY) and STL_ALERT_EVENT_LOG's alerts. Table tabs' pages, counts and row changes are
/// the base answers' (`select` and `change`, SampleRedshiftAnswers.swift), which the made-up tables' reads and changes
/// go on to.
///
/// A read or change of a made-up table runs on the compute nodes, so it gets a query ID (`queryRuns`), which
/// `last_user_query_id()` gives until the connection's next one; a statement the leader node runs alone (one without a
/// table, or one of the catalog's) gets none, as on Redshift. Each run keeps its plan as EXPLAIN gives it, with the rows
/// each step gave; a WITH query runs as two child queries, its WITH query saved in a temporary table first, as Redshift
/// may rewrite a statement. Runs are recorded at once (Redshift records them a moment later) and never from the result
/// cache.
nonisolated extension SampleRedshiftData {
    /// The answer to one of the area's statements; nil for any other. A read or change of a made-up table gets its
    /// query ID here, and its answer from the base answers.
    static func queryAnswer(to text: String, upper: String, parameters: [RelationalParameter], state: inout SampleRedshiftSessionState)
        -> [RelationalEvent]? {
        if upper.hasPrefix("SELECT LAST_USER_QUERY_ID()") {
            let processID = state.processID
            let id = queryRuns.withLock { $0.last[processID] } ?? -1
            return rows([("last_user_query_id", "bigint")], [[String(id)]])
        }
        if upper.hasPrefix("EXPLAIN ") || upper.hasPrefix("EXPLAIN\n") {
            return explainAnswer(text, upper: upper, parameters: parameters, state: state)
        }
        if upper.contains(" FROM SYS_QUERY_HISTORY "), upper.contains(" FROM SYS_QUERY_EXPLAIN "), upper.contains(" FROM SYS_QUERY_DETAIL "),
           let queryID = askedQueryID(after: "WHERE QUERY_ID = ", in: upper) {
            return recordedRun(queryID)
        }
        if upper.contains(" FROM SYS_CHILD_QUERY_TEXT "), let queryID = askedQueryID(after: "WHERE QUERY_ID = ", in: upper) {
            return childTexts(queryID)
        }
        if upper.contains(" FROM STL_EXPLAIN E JOIN STL_PLAN_INFO "), upper.contains(" FROM STL_ALERT_EVENT_LOG "),
           let queryID = askedQueryID(after: "E.USER_QUERY_ID = ", in: upper) {
            guard state.deployment == .provisioned else { return [.message(error("42P01", "relation \"stl_explain\" does not exist"))] }
            return stepSummaries(queryID)
        }
        recordRun(text, upper: upper, parameters: parameters, state: state)
        return nil
    }

    /// The query ID a read of what Redshift recorded asks about: the digits after the marker, a semicolon or a space
    /// after them.
    private static func askedQueryID(after marker: String, in upper: String) -> Int64? {
        guard let range = upper.range(of: marker) else { return nil }
        return Int64(upper[range.upperBound...].prefix { $0.isASCII && $0.isNumber })
    }

    // MARK: Runs

    /// One step of a made-up plan: its operation as EXPLAIN writes it, its estimates (which the made-up statistics get
    /// right, so they're the rows it gives too), its lines of detail, what SYS_QUERY_DETAIL calls its steps, and the
    /// table a scan reads with the rows it read before filtering.
    struct QueryPlanStep: Sendable {
        /// "XN Seq Scan on customers c", "XN Hash Join DS_DIST_NONE".
        var operation: String
        var rows: Int
        var width: Int
        var startCost: Double
        var totalCost: Double
        /// "Filter: (…)", "Sort Key: …", "Send to leader".
        var details: [String] = []
        /// "scan", "project", "sort", "hjoin"…
        var stepNames: [String]
        var table: String?
        var rowsRead: Int?
        /// Whether its scan's filter is on the table's first sort key column, so it skips blocks.
        var isRangeRestricted = false
        var children: [QueryPlanStep] = []
    }

    /// A child query of a run: its text and plan.
    struct QueryChild: Sendable {
        var text: String
        var plan: QueryPlanStep
    }

    /// A statement's made-up plan: the tree EXPLAIN shows, the child queries a run of it is recorded as, and the rows a
    /// read returns.
    struct QueryPlanned: Sendable {
        var explained: QueryPlanStep
        var children: [QueryChild]
        var returnedRows: Int
    }

    /// One statement the made-up compute nodes ran.
    struct QueryRun: Sendable {
        let id: Int64
        let processID: Int32
        let deployment: RedshiftDeployment
        let planned: QueryPlanned
    }

    /// Every run, by its query ID, and each connection's last, by its process ID.
    struct QueryRuns: Sendable {
        var next: Int64 = 1_204_811
        var runs: [Int64: QueryRun] = [:]
        var last: [Int32: Int64] = [:]
    }

    static let queryRuns = OSAllocatedUnfairLock(initialState: QueryRuns())

    /// Gives a read or change of a made-up table a query ID, with its plan, as the compute nodes would run it; leaves a
    /// statement the base answers refuse without one.
    private static func recordRun(_ text: String, upper: String, parameters: [RelationalParameter], state: SampleRedshiftSessionState) {
        let first = upper.split(whereSeparator: { $0.isWhitespace || $0 == "(" }).first.map(String.init) ?? ""
        guard ["SELECT", "WITH", "INSERT", "UPDATE", "DELETE"].contains(first), leaderOnlyFunctions(in: upper).isEmpty else { return }
        if ["INSERT", "UPDATE", "DELETE"].contains(first) {
            // The base answers refuse changes to views and to a shared database's tables.
            guard let table = changedTable(text, upper: upper, verb: first, state: state), table.kind == .table,
                  database(table.database)?.type != "shared" else { return }
        }
        guard let planned = plan(of: text, upper: upper, parameters: parameters, state: state) else { return }
        queryRuns.withLock { runs in
            let id = runs.next
            runs.next += 1
            runs.runs[id] = QueryRun(id: id, processID: state.processID, deployment: state.deployment, planned: planned)
            runs.last[state.processID] = id
        }
    }

    /// The made-up table an INSERT, UPDATE or DELETE changes; nil when it names none.
    private static func changedTable(_ text: String, upper: String, verb: String, state: SampleRedshiftSessionState) -> Table? {
        let marker = verb == "INSERT" ? " INTO " : verb == "DELETE" ? " FROM " : "UPDATE "
        guard let range = keywordRange(marker, in: upper) else { return nil }
        return table(named: relation(after: range, in: text).name, state: state)
    }

    /// SYS_QUERY_HISTORY's, SYS_QUERY_EXPLAIN's and SYS_QUERY_DETAIL's rows for a run, as three results; empty ones for a
    /// query the made-up account didn't run.
    private static func recordedRun(_ queryID: Int64) -> [RelationalEvent] {
        let run = queryRuns.withLock { $0.runs[queryID] }
        var history: [RelationalRow] = []
        var explained: [RelationalRow] = []
        var details: [RelationalRow] = []
        if let run {
            var total = 0
            for (index, child) in run.planned.children.enumerated() {
                let sequence = String(index + 1)
                let numbered = numbered(child.plan)
                explained += numbered.map { [sequence, String($0.id), String($0.parent), nodeLine($0.step, depth: $0.depth), $0.step.details.joined(separator: "\n")] }
                let steps = detailRows(numbered, sequence: sequence)
                details += steps.rows
                total += steps.duration
            }
            let width = run.planned.children.last?.plan.width ?? 0
            history = [[String(run.id), "success", "f", nil, String(total + 640), "0", "210", "0", "0", String(total), String(run.planned.returnedRows),
                        String(run.planned.returnedRows * width), ""]]
        }
        let historyColumns: [(name: String, type: String)] = [
            ("query_id", "bigint"), ("status", "character varying"), ("result_cache_hit", "boolean"), ("result_cache_query_id", "bigint"),
            ("elapsed_time", "bigint"), ("queue_time", "bigint"), ("planning_time", "bigint"), ("compile_time", "bigint"), ("lock_wait_time", "bigint"),
            ("execution_time", "bigint"), ("returned_rows", "bigint"), ("returned_bytes", "bigint"), ("error_message", "character varying"),
        ]
        let explainColumns: [(name: String, type: String)] = [
            ("child_query_sequence", "integer"), ("plan_node_id", "integer"), ("plan_parent_id", "integer"), ("plan_node", "character varying"),
            ("plan_info", "character varying"),
        ]
        let detailColumns: [(name: String, type: String)] = [
            ("child_query_sequence", "integer"), ("plan_node_id", "integer"), ("plan_parent_id", "integer"), ("stream_id", "integer"),
            ("segment_id", "integer"), ("step_id", "integer"), ("step_name", "character varying"), ("table_name", "character varying"),
            ("duration", "bigint"), ("input_rows", "bigint"), ("output_rows", "bigint"), ("input_bytes", "bigint"), ("output_bytes", "bigint"),
            ("blocks_read", "bigint"), ("blocks_write", "bigint"), ("spilled_block_local_disk", "bigint"), ("spilled_block_remote_disk", "bigint"),
            ("data_skewness", "bigint"), ("time_skewness", "bigint"), ("is_active", "boolean"), ("is_rrscan", "boolean"), ("alert", "character varying"),
        ]
        return rows(historyColumns, history) + rows(explainColumns, explained) + rows(detailColumns, details)
    }

    /// SYS_CHILD_QUERY_TEXT's rows for a run: each child query's text, 200 characters to a row.
    private static func childTexts(_ queryID: Int64) -> [RelationalEvent] {
        let children = queryRuns.withLock { $0.runs[queryID] }?.planned.children ?? []
        var found: [RelationalRow] = []
        for (index, child) in children.enumerated() {
            var rest = Substring(child.text)
            var sequence = 0
            while !rest.isEmpty {
                found.append([String(index + 1), String(sequence), String(rest.prefix(200))])
                rest = rest.dropFirst(200)
                sequence += 1
            }
        }
        return rows([("child_query_sequence", "integer"), ("sequence", "integer"), ("text", "character varying")], found)
    }

    /// The provisioned cluster's step summaries and alerts for a run's child queries, as two results.
    private static func stepSummaries(_ queryID: Int64) -> [RelationalEvent] {
        let children = queryRuns.withLock { $0.runs[queryID] }?.planned.children ?? []
        var summaries: [RelationalRow] = []
        var alerts: [RelationalRow] = []
        for (index, child) in children.enumerated() {
            let sequence = String(index + 1)
            let numbered = numbered(child.plan)
            for row in detailRows(numbered, sequence: sequence).rows {
                // child_query_sequence, plan_node_id, …, segment_id, step_id, step_name, table_name, duration, input_rows, output_rows, …
                let label = (row[6] ?? "") + ((row[7] ?? "").isEmpty ? "" : "   tbl=\(106_000 + (row[1].flatMap { Int($0) } ?? 0)) name=\(row[7] ?? "")")
                let isBig = ["sort", "hash", "aggr", "hjoin"].contains(row[6] ?? "")
                summaries.append([sequence, row[1], row[4], row[5], label, row[10], row[12], row[8], row[8], "f", isBig ? "41943040" : "0",
                                  row[6] == "scan" ? row[9] : "0"])
            }
            for entry in numbered {
                guard let read = entry.step.rowsRead, read >= 3, entry.step.rows * 2 < read, entry.step.details.contains(where: { $0.hasPrefix("Filter:") })
                else { continue }
                alerts.append([sequence, "Very selective query filter:ratio=rows(\(entry.step.rows))/rows_pre_user_filter(\(read))",
                               "Review the choice of sort key to enable range restricted scans"])
            }
        }
        let summaryColumns: [(name: String, type: String)] = [
            ("child_query_sequence", "integer"), ("nodeid", "integer"), ("seg", "integer"), ("step", "integer"), ("label", "character varying"),
            ("rows", "bigint"), ("bytes", "bigint"), ("maxtime", "bigint"), ("avgtime", "bigint"), ("is_diskbased", "character"), ("workmem", "bigint"),
            ("rows_pre_filter", "bigint"),
        ]
        return rows(summaryColumns, summaries)
            + rows([("child_query_sequence", "integer"), ("event", "character varying"), ("solution", "character varying")], alerts)
    }

    /// The plan's steps in EXPLAIN's order, each with its ID (from 1), its parent's (0 for the top) and its depth.
    private static func numbered(_ root: QueryPlanStep) -> [(id: Int, parent: Int, depth: Int, step: QueryPlanStep)] {
        var found: [(id: Int, parent: Int, depth: Int, step: QueryPlanStep)] = []
        func add(_ step: QueryPlanStep, parent: Int, depth: Int) {
            let id = found.count + 1
            found.append((id, parent, depth, step))
            for child in step.children { add(child, parent: id, depth: depth + 1) }
        }
        add(root, parent: 0, depth: 0)
        return found
    }

    /// SYS_QUERY_DETAIL's rows for a child query: each step of each plan step, the deepest steps in the first segment;
    /// each segment's own row; and the child query's row. Returns its time too, in microseconds.
    private static func detailRows(_ numbered: [(id: Int, parent: Int, depth: Int, step: QueryPlanStep)], sequence: String)
        -> (rows: [RelationalRow], duration: Int) {
        let deepest = numbered.map(\.depth).max() ?? 0
        var rows: [RelationalRow] = []
        var segmentTimes: [Int: Int] = [:]
        var stepIDs: [Int: Int] = [:]
        for entry in numbered.sorted(by: { ($0.depth, $0.id) > ($1.depth, $1.id) }) {
            let segment = deepest - entry.depth
            let step = entry.step
            let input = step.rowsRead ?? step.children.map(\.rows).reduce(0, +)
            for name in step.stepNames {
                let stepID = stepIDs[segment, default: 0]
                stepIDs[segment] = stepID + 1
                let time = stepDurations[name] ?? 20
                segmentTimes[segment, default: 0] += time
                let isScan = name == "scan"
                rows.append([sequence, String(entry.id), String(entry.parent), "0", String(segment), String(stepID), name, isScan ? (step.table ?? "") : "",
                             String(time), String(isScan ? input : step.rows), String(step.rows), String(input * step.width), String(step.rows * step.width),
                             isScan ? "1" : "0", "0", "0", "0", "0", "0", "f", isScan && step.isRangeRestricted ? "t" : "f", ""])
            }
        }
        for (segment, time) in segmentTimes.sorted(by: { $0.key < $1.key }) {
            rows.append([sequence, "0", "0", "0", String(segment), "-1", "", "", String(time), nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, "f", "f", ""])
        }
        let total = segmentTimes.values.reduce(0, +)
        rows.append([sequence, "0", "0", "-1", "-1", "-1", "", "", String(total), nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, "f", "f", ""])
        return (rows, total)
    }

    /// The made-up time of each kind of step, in microseconds.
    private static let stepDurations: [String: Int] = [
        "scan": 180, "project": 12, "sort": 45, "merge": 30, "limit": 4, "return": 25, "aggr": 22, "hash": 30, "hjoin": 75, "save": 40, "insert": 60,
        "delete": 50,
    ]

    // MARK: EXPLAIN

    /// EXPLAIN [VERBOSE]'s plan of a read or change of the made-up tables, one line to a row; a statement the leader
    /// node runs alone gets its plan there. A statement EXPLAIN doesn't take gets a syntax error, and one naming a table
    /// that isn't there gets 42P01.
    private static func explainAnswer(_ text: String, upper: String, parameters: [RelationalParameter], state: SampleRedshiftSessionState)
        -> [RelationalEvent] {
        var statement = String(text.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        if upperCase(statement).hasPrefix("VERBOSE") {
            statement = String(statement.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let statementUpper = upperCase(statement)
        let word = statementUpper.split(whereSeparator: { $0.isWhitespace || $0 == "(" }).first.map(String.init) ?? ""
        guard ["SELECT", "WITH", "INSERT", "UPDATE", "DELETE", "CREATE"].contains(word) else { return [.message(syntaxError(statement))] }
        let lines: [String]
        if let planned = plan(of: statement, upper: statementUpper, parameters: parameters, state: state) {
            lines = explainLines(planned.explained)
        } else if let range = keywordRange(word == "INSERT" ? " INTO " : word == "UPDATE" ? "UPDATE " : " FROM ", in: statementUpper) {
            let named = relation(after: range, in: statement).name
            let parts = nameParts(named)
            guard let last = parts.last, parts.count <= 2, last.hasPrefix("pg_") || parts.first == "information_schema" else {
                return [.message(error("42P01", "relation \"\(relationName(named))\" does not exist"))]
            }
            lines = ["LD Seq Scan on \(last)  (cost=0.00..1.00 rows=100 width=64)"]
        } else {
            lines = ["LD Result  (cost=0.00..0.01 rows=1 width=0)"]
        }
        return rows([("QUERY PLAN", "character varying")], lines.map { [$0] })
    }

    /// The plan's lines as EXPLAIN writes them: each step indented under its parent after `->`, its details under it.
    private static func explainLines(_ root: QueryPlanStep) -> [String] {
        var lines: [String] = []
        func add(_ step: QueryPlanStep, depth: Int) {
            lines.append(nodeLine(step, depth: depth))
            let indent = String(repeating: " ", count: depth == 0 ? 2 : 6 * depth + 2)
            lines += step.details.map { indent + $0 }
            for child in step.children { add(child, depth: depth + 1) }
        }
        add(root, depth: 0)
        return lines
    }

    /// A step's line: `XN Seq Scan on customers  (cost=0.00..0.03 rows=3 width=37)`, after `->` and its indent below the
    /// top.
    private static func nodeLine(_ step: QueryPlanStep, depth: Int) -> String {
        let estimates = "  (cost=" + String(format: "%.2f", step.startCost) + ".." + String(format: "%.2f", step.totalCost) + " rows=\(step.rows) width=\(step.width))"
        return depth == 0 ? step.operation + estimates : String(repeating: " ", count: 6 * depth - 4) + "->  " + step.operation + estimates
    }

    // MARK: Plans

    /// The made-up plan of a read or change of the made-up tables; nil for any other statement, or one naming a table
    /// that isn't there.
    private static func plan(of text: String, upper: String, parameters: [RelationalParameter], state: SampleRedshiftSessionState) -> QueryPlanned? {
        let first = upper.split(whereSeparator: { $0.isWhitespace || $0 == "(" }).first.map(String.init) ?? ""
        switch first {
        case "SELECT":
            guard let read = readPlan(text, upper: upper, parameters: parameters, state: state) else { return nil }
            return QueryPlanned(explained: read, children: [QueryChild(text: text, plan: read)], returnedRows: read.rows)
        case "WITH":
            return withPlan(text, upper: upper, parameters: parameters, state: state)
        case "INSERT":
            guard let into = keywordRange(" INTO ", in: upper), let table = table(named: relation(after: into, in: text).name, state: state) else { return nil }
            if let select = keywordRange(" SELECT ", in: upper) {
                let query = String(text[text.index(after: select.lowerBound)...])
                guard var read = readPlan(query, upper: upperCase(query), parameters: parameters, state: state) else { return nil }
                read.stepNames.append("insert")
                return QueryPlanned(explained: read, children: [QueryChild(text: text, plan: read)], returnedRows: 0)
            }
            let width = table.columns.map { width(of: $0.type) }.reduce(0, +)
            let values = QueryPlanStep(operation: "XN Result", rows: 1, width: width, startCost: 0, totalCost: 0.01, stepNames: ["project", "insert"])
            return QueryPlanned(explained: values, children: [QueryChild(text: text, plan: values)], returnedRows: 0)
        case "UPDATE", "DELETE":
            let marker = first == "UPDATE" ? "UPDATE " : " FROM "
            guard let range = keywordRange(marker, in: upper) else { return nil }
            let named = relation(after: range, in: text)
            guard let table = table(named: named.name, state: state) else { return nil }
            var change = scan(table, alias: named.alias, condition: clause("WHERE", in: text, upper: upper), parameters: parameters).step
            change.stepNames += first == "UPDATE" ? ["delete", "insert"] : ["delete"]
            return QueryPlanned(explained: change, children: [QueryChild(text: text, plan: change)], returnedRows: 0)
        default:
            return nil
        }
    }

    /// A read's plan: the scan of its table (with the WHERE's filter), a hash join of a second table, then COUNT's
    /// aggregate, or ORDER BY's sort merged on the leader node, and LIMIT and OFFSET.
    private static func readPlan(_ text: String, upper: String, parameters: [RelationalParameter], state: SampleRedshiftSessionState) -> QueryPlanStep? {
        guard let from = keywordRange(" FROM ", in: upper) else { return nil }
        let outerName = relation(after: from, in: text)
        guard let outerTable = table(named: outerName.name, state: state) else { return nil }
        let condition = clause("WHERE", in: text, upper: upper)
        var outer = scan(outerTable, alias: outerName.alias, condition: condition, parameters: parameters)
        if let join = keywordRange(" JOIN ", in: upper) {
            let innerName = relation(after: join, in: text)
            guard let innerTable = table(named: innerName.name, state: state) else { return nil }
            let inner = scan(innerTable, alias: innerName.alias, condition: nil, parameters: parameters)
            outer = hashJoin(outer, outerTable, inner, innerTable, on: onClause(text, upper: upper) ?? "")
        }
        let order = clause("ORDER BY", in: text, upper: upper)
        return finish(outer.step, counting: upper.hasPrefix("SELECT COUNT(*)"), order: order, limit: number(after: " LIMIT ", in: upper),
                      offset: number(after: " OFFSET ", in: upper) ?? 0)
    }

    /// `WITH name AS (SELECT … FROM table …) SELECT … FROM name …`: EXPLAIN shows one tree, the WITH query read as a
    /// subquery; the run is two child queries, the first saving the WITH query's rows in a temporary table, the second
    /// reading them.
    private static func withPlan(_ text: String, upper: String, parameters: [RelationalParameter], state: SampleRedshiftSessionState) -> QueryPlanned? {
        let words = text.split(whereSeparator: \.isWhitespace)
        guard words.count > 2, let open = text.firstIndex(of: "(") else { return nil }
        let name = unquote(String(words[1])).lowercased()
        var depth = 0
        var close: String.Index?
        for index in text[open...].indices {
            if text[index] == "(" { depth += 1 }
            if text[index] == ")" {
                depth -= 1
                if depth == 0 {
                    close = index
                    break
                }
            }
        }
        guard let close else { return nil }
        let body = String(text[text.index(after: open)..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
        let rest = String(text[text.index(after: close)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        let restUpper = upperCase(rest)
        guard let saved = readPlan(body, upper: upperCase(body), parameters: parameters, state: state) else { return nil }
        let order = clause("ORDER BY", in: rest, upper: restUpper)
        let limit = number(after: " LIMIT ", in: restUpper)
        let offset = number(after: " OFFSET ", in: restUpper) ?? 0
        let counting = restUpper.hasPrefix("SELECT COUNT(*)")
        let subquery = QueryPlanStep(operation: "XN Subquery Scan \(name)", rows: saved.rows, width: saved.width, startCost: saved.startCost,
                                     totalCost: saved.totalCost + 0.01 * Double(saved.rows), stepNames: ["project"], children: [saved])
        let explained = finish(subquery, counting: counting, order: order, limit: limit, offset: offset)

        let temporary = "volt_tt_" + String(queryRuns.withLock { $0.next }, radix: 16)
        var save = saved
        save.stepNames.append("save")
        let read = QueryPlanStep(operation: "XN Seq Scan on \(temporary)", rows: saved.rows, width: saved.width, startCost: 0, totalCost: 0.01 * Double(saved.rows),
                                 stepNames: ["scan", "project"], table: temporary, rowsRead: saved.rows)
        let second = finish(read, counting: counting, order: order, limit: limit, offset: offset)
        let renamed = rest.replacingOccurrences(of: #"\b\#(NSRegularExpression.escapedPattern(for: name))\b"#, with: temporary,
                                                options: [.regularExpression, .caseInsensitive])
        return QueryPlanned(explained: explained,
                            children: [QueryChild(text: "CREATE TEMP TABLE \(temporary) AS " + body, plan: save), QueryChild(text: renamed, plan: second)],
                            returnedRows: second.rows)
    }

    /// A scan of a made-up table, with the rows its filter keeps; an external table's is Redshift Spectrum's, under the
    /// compute nodes' S3 Query Scan.
    private static func scan(_ table: Table, alias: String?, condition: String?, parameters: [RelationalParameter])
        -> (step: QueryPlanStep, kept: [RelationalRow], table: Table) {
        let kept = condition.map { condition in table.rows.filter { matches($0, condition, table: table, parameters: parameters) } } ?? table.rows
        let width = table.columns.map { width(of: $0.type) }.reduce(0, +)
        let cost = 0.01 * Double(table.rows.count)
        let filter = condition.map { ["Filter: (\($0))"] } ?? []
        let sortKey = table.columns.first { $0.sortKey == 1 }?.name
        let ranged = condition.map { condition in sortKey.map { upperCase(condition).contains(upperCase($0)) } ?? false } ?? false
        if table.kind == .externalTable {
            let files = QueryPlanStep(operation: "S3 Seq Scan \(table.schema).\(table.name) location:\"\(table.location ?? "")\" format:\(table.format ?? "TEXT")",
                                      rows: table.rows.count, width: width, startCost: 0, totalCost: cost, stepNames: ["scan"], table: table.name,
                                      rowsRead: table.rows.count)
            let step = QueryPlanStep(operation: "XN S3 Query Scan \(alias ?? table.name)", rows: kept.count, width: width, startCost: 0, totalCost: cost * 2,
                                     details: filter, stepNames: ["project"], children: [files])
            return (step, kept, table)
        }
        let step = QueryPlanStep(operation: "XN Seq Scan on \(table.name)" + (alias.map { " " + $0 } ?? ""), rows: kept.count, width: width, startCost: 0,
                                 totalCost: cost, details: filter, stepNames: ["scan", "project"], table: table.name, rowsRead: table.rows.count,
                                 isRangeRestricted: ranged)
        return (step, kept, table)
    }

    /// A hash join of a read's table with a second, the second hashed: no rows move when both are distributed on the
    /// join's columns, or the second is on every node (DISTSTYLE ALL); otherwise the second is broadcast.
    private static func hashJoin(_ outer: (step: QueryPlanStep, kept: [RelationalRow], table: Table), _ outerTable: Table,
                                 _ inner: (step: QueryPlanStep, kept: [RelationalRow], table: Table), _ innerTable: Table, on condition: String)
        -> (step: QueryPlanStep, kept: [RelationalRow], table: Table) {
        let sides = condition.split(separator: "=", maxSplits: 1).map { side in
            unquote(String(side.split(separator: ".").last ?? side)).lowercased()
        }
        var outerColumn = sides.first ?? ""
        var innerColumn = sides.count > 1 ? sides[1] : ""
        if !outerTable.columns.contains(where: { $0.name == outerColumn }) { swap(&outerColumn, &innerColumn) }
        let outerKey = outerTable.columns.first { $0.distKey }?.name
        let innerKey = innerTable.columns.first { $0.distKey }?.name
        let movement = innerTable.distStyle == "ALL" ? "DS_DIST_ALL_NONE"
            : outerKey != nil && outerKey == outerColumn && innerKey == innerColumn ? "DS_DIST_NONE" : "DS_BCAST_INNER"
        let outerIndex = outerTable.columns.firstIndex { $0.name == outerColumn }
        let innerIndex = innerTable.columns.firstIndex { $0.name == innerColumn }
        let joined = outer.kept.filter { row in
            guard let outerIndex, let innerIndex, let value = row[outerIndex] else { return false }
            return inner.kept.contains { $0[innerIndex] == value }
        }
        let hash = QueryPlanStep(operation: "XN Hash", rows: inner.step.rows, width: inner.step.width, startCost: inner.step.totalCost,
                                 totalCost: inner.step.totalCost, stepNames: ["hash"], children: [inner.step])
        let step = QueryPlanStep(operation: "XN Hash Join \(movement)", rows: joined.count, width: outer.step.width + inner.step.width,
                                 startCost: hash.totalCost, totalCost: outer.step.totalCost + hash.totalCost + 0.01 * Double(outer.step.rows),
                                 details: ["Hash Cond: (\"outer\".\(outerColumn) = \"inner\".\(innerColumn))"], stepNames: ["hjoin", "project"],
                                 children: [outer.step, hash])
        return (step, joined, outerTable)
    }

    /// What a read does above its scan: COUNT's aggregate; or ORDER BY's sort on each slice, sent to the leader node and
    /// merged there; then LIMIT and OFFSET's cut.
    private static func finish(_ input: QueryPlanStep, counting: Bool, order: String?, limit: Int?, offset: Int) -> QueryPlanStep {
        if counting {
            return QueryPlanStep(operation: "XN Aggregate", rows: 1, width: 8, startCost: input.totalCost + 0.01, totalCost: input.totalCost + 0.01,
                                 stepNames: ["aggr", "return"], children: [input])
        }
        var step = input
        if let order, !order.isEmpty {
            let start = 1_000_000_000_000 + input.totalCost
            let sort = QueryPlanStep(operation: "XN Sort", rows: input.rows, width: input.width, startCost: start, totalCost: start + 0.01,
                                     details: ["Sort Key: \(order)"], stepNames: ["sort"], children: [input])
            let network = QueryPlanStep(operation: "XN Network", rows: input.rows, width: input.width, startCost: start, totalCost: start + 0.01,
                                        details: ["Send to leader"], stepNames: ["return"], children: [sort])
            step = QueryPlanStep(operation: "XN Merge", rows: input.rows, width: input.width, startCost: start, totalCost: start + 0.01,
                                 details: ["Merge Key: \(order)"], stepNames: ["merge"], children: [network])
        }
        if limit != nil || offset > 0 {
            let kept = max(0, min(limit ?? Int.max, step.rows - offset))
            step = QueryPlanStep(operation: "XN Limit", rows: kept, width: step.width, startCost: step.startCost, totalCost: step.totalCost,
                                 stepNames: ["limit"], children: [step])
        }
        return step
    }

    // MARK: Reading statements

    /// The relation named after a keyword ("public.orders"), and its alias when one follows ("o", or "AS o").
    private static func relation(after range: Range<String.Index>, in text: String) -> (name: String, alias: String?) {
        let rest = text[range.upperBound...].drop { $0.isWhitespace }
        let name = String(rest.prefix { !$0.isWhitespace && $0 != ")" && $0 != "," && $0 != "(" })
        var words = rest.dropFirst(name.count).split(whereSeparator: \.isWhitespace).prefix(2).map(String.init)
        if words.first?.uppercased() == "AS" { words.removeFirst() }
        guard let word = words.first, word.first?.isLetter == true, !clauseWords.contains(word.uppercased()) else { return (name, nil) }
        return (name, String(word.prefix { $0.isLetter || $0.isNumber || $0 == "_" }))
    }

    /// Words that end a relation's name rather than being its alias.
    private static let clauseWords: Set<String> = [
        "WHERE", "JOIN", "INNER", "LEFT", "RIGHT", "FULL", "CROSS", "NATURAL", "ON", "USING", "ORDER", "GROUP", "HAVING", "LIMIT", "OFFSET", "UNION",
        "INTERSECT", "EXCEPT", "SET", "VALUES", "SELECT", "DEFAULT",
    ]

    /// A join's ON condition, up to the clause after it.
    private static func onClause(_ text: String, upper: String) -> String? {
        guard let on = keywordRange(" ON ", in: upper) else { return nil }
        let rest = upper[on.upperBound...]
        let end = [" WHERE ", " ORDER BY ", " LIMIT ", " OFFSET ", " GROUP BY "].compactMap { rest.range(of: $0)?.lowerBound }.min() ?? upper.endIndex
        return String(text[on.upperBound..<end]).trimmingCharacters(in: .whitespaces)
    }

    /// The bytes a value of a made-up column's type takes, for EXPLAIN's widths.
    private static func width(of type: String) -> Int {
        let lower = type.lowercased()
        switch category(of: type) {
        case .integer: return lower.hasPrefix("bigint") ? 8 : lower.hasPrefix("smallint") ? 2 : 4
        case .decimal, .floatingPoint, .timestamp, .timestampWithTimeZone, .time: return 8
        case .date: return 4
        case .boolean: return 1
        case .json: return 32
        case .text: return max(4, (Int(lower.drop { $0 != "(" }.dropFirst().prefix { $0.isNumber }) ?? 256) / 4)
        default: return 8
        }
    }
}
#endif
