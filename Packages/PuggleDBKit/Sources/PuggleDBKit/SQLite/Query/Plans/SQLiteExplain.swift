import Foundation

/// SQLite's plans: asking for them, finding them in a run's results, reading them into `RelationalPlan`s, and opening
/// and saving plan files.
///
/// An estimated plan prepares each statement without running it and reads its steps as EXPLAIN QUERY PLAN lists them,
/// with the planner's estimate of the rows each loop gives (from SQLite's scan status). An actual plan runs the
/// statements behind a savepoint that's rolled back to, so they change nothing, and each step says what SQLite counted:
/// how many times each loop ran and the rows it visited, and its share of the statement's time by the processor ticks
/// spent in it. SQLite's words for each step are kept as they are (`operation`), and each step is classified by its icon
/// key (`symbol`, see `SQLitePlanStep.Kind`).
///
/// A plan's tree is SQLite's: a "QUERY PLAN" step at the top, with the statement's steps under it in SQLite's order,
/// where each loop runs inside the one listed before it at the same level.
public enum SQLiteExplain {
    /// The file extension plans are saved with: JSON of PuggleDB's own (`fileData(of:)`).
    public static let fileExtension = "json"

    /// The key a plan file's JSON starts with, which marks it as a SQLite plan.
    static let fileMarker = "sqlitePlan"

    /// EXPLAIN QUERY PLAN's columns, in order.
    public static let resultColumns = ["id", "parent", "notused", "detail"]

    /// What an actual plan's views say about its run.
    public static let rolledBackNote = "The statement ran behind a savepoint that was rolled back to (inside the console’s transaction when it had one "
        + "open), so it changed nothing."

    // MARK: Finding plans

    /// Whether a result set with these columns is EXPLAIN QUERY PLAN's: id, parent, notused and detail.
    public static func isPlanColumns(_ columns: [RelationalColumn]) -> Bool {
        columns.map { $0.name.lowercased() } == resultColumns
    }

    /// Whether a result is a plan: EXPLAIN QUERY PLAN's columns and at least one row.
    public static func isPlanResult(_ result: RelationalResult) -> Bool {
        isPlanColumns(result.columns) && !result.rows.isEmpty
    }

    /// Whether text is a SQLite plan: a plan file's JSON, or EXPLAIN QUERY PLAN's tree ("QUERY PLAN" and lines that
    /// start with "|--" or "`--").
    public static func isPlanText(_ text: String) -> Bool {
        let head = text.prefix(4096).trimmingCharacters(in: .whitespacesAndNewlines)
        if head.hasPrefix("{") { return head.contains("\"" + fileMarker + "\"") }
        return head.hasPrefix("QUERY PLAN") && (head.contains("|--") || head.contains("`--"))
    }

    // MARK: Reading plans

    /// The plan in EXPLAIN QUERY PLAN's results (a console's own EXPLAIN QUERY PLAN): one statement for each such result.
    /// Throws a sentence when there's none.
    public static func plan(fromResults results: [RelationalResult], statement: String = "") throws -> RelationalPlan {
        let plans = results.filter(isPlanResult)
        guard !plans.isEmpty else { throw SQLitePlanError("The results hold no plan: EXPLAIN QUERY PLAN gives the columns id, parent, notused and detail.") }
        let statements = plans.map { result in
            let index = Dictionary(uniqueKeysWithValues: result.columns.enumerated().map { ($0.element.name.lowercased(), $0.offset) })
            let steps = result.rows.compactMap { row -> SQLiteScanStep? in
                func value(_ name: String) -> String? { index[name].flatMap { $0 < row.count ? row[$0] : nil } }
                guard let id = value("id").flatMap({ Int($0) }), let detail = value("detail") else { return nil }
                return SQLiteScanStep(id: id, parent: value("parent").flatMap { Int($0) } ?? 0, detail: detail)
            }
            return SQLiteMeasuredStatement(sql: plans.count == 1 ? statement : "", steps: steps)
        }
        return plan(statements, isActual: false)
    }

    /// Reads a plan as text: a plan file's JSON, or EXPLAIN QUERY PLAN's tree as SQLite prints it. Throws a sentence for
    /// text that isn't a SQLite plan.
    public static func plan(fromText text: String) throws -> RelationalPlan {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") { return try SQLitePlanFile.plan(fromJSON: Data(trimmed.utf8)) }
        guard isPlanText(trimmed) else {
            throw SQLitePlanError("This isn’t a SQLite plan: it’s neither a plan file PuggleDB saved nor EXPLAIN QUERY PLAN’s tree.")
        }
        return plan([SQLiteMeasuredStatement(sql: "", steps: SQLitePlanFile.steps(fromTree: trimmed))], isActual: false)
    }

    /// Reads a plan file's bytes (UTF-8, or UTF-16 with its byte order mark). Throws a sentence for a file that isn't
    /// a SQLite plan.
    public static func plan(fromFile data: Data) throws -> RelationalPlan {
        let text: String?
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            text = String(data: data, encoding: .utf16)
        } else {
            text = String(data: data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data, encoding: .utf8)
        }
        guard let text else { throw SQLitePlanError("This file isn’t text, so it isn’t a SQLite plan.") }
        return try plan(fromText: text)
    }

    /// A plan's file: its JSON as it was made, or made again from its steps.
    public static func fileData(of plan: RelationalPlan) -> Data {
        if plan.sourceFormat == .json, isPlanText(plan.source) { return Data(plan.source.utf8) }
        return SQLitePlanFile.json(of: plan)
    }

    /// A plan as SQLite prints EXPLAIN QUERY PLAN's tree, each statement's under its text, with what each step counted
    /// in an actual plan ("loops=1 rows=1000").
    public static func readableSource(of plan: RelationalPlan) -> String {
        SQLitePlanFile.tree(of: plan)
    }

    /// What a step does, in a sentence, by its icon key (`RelationalPlanNode.symbol`).
    public static func description(ofSymbol symbol: String) -> String? {
        SQLitePlanStep.descriptions[symbol]
    }

    // MARK: Explaining

    /// What explaining a statement returned: its plan and everything the run said.
    public struct Explanation: Hashable, Sendable {
        public var plan: RelationalPlan
        /// The statements' own results, for an actual plan: their result sets (rows kept up to `maxRows`) and counts.
        public var results: [RelationalResult]
        /// Everything SQLite said, and what PuggleDB noticed.
        public var messages: [RelationalMessage]
        /// The statements ran behind a savepoint that was rolled back to: every actual plan whose rollback worked.
        public var wasRolledBack: Bool

        public init(plan: RelationalPlan, results: [RelationalResult] = [], messages: [RelationalMessage] = [], wasRolledBack: Bool = false) {
            self.plan = plan
            self.results = results
            self.messages = messages
            self.wasRolledBack = wasRolledBack
        }
    }

    /// Explains SQL (one statement or several) on a SQLite connection the caller keeps, such as a console's: estimated,
    /// or actual (`analyze`: the statements run behind a savepoint that's rolled back to, inside the connection's
    /// transaction when it has one open, so nothing they change stays). An EXPLAIN or EXPLAIN QUERY PLAN typed before the
    /// first statement is left out. Throws a sentence for a statement SQLite refuses (with its position), for a
    /// statement that begins or ends a transaction in an actual plan, and `CancellationError` when stopped.
    public static func explain(_ sql: String, analyze: Bool, parameters: [RelationalParameter] = [], on connection: any RelationalConnection,
                               options: RelationalExecuteOptions = RelationalExecuteOptions()) async throws -> Explanation {
        guard let sqlite = connection as? any SQLiteConnection else { throw SQLitePlanError("SQLite’s plans need a SQLite connection.") }
        let statement = withoutExplain(sql)
        guard !statement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SQLitePlanError("There’s no statement to explain.") }
        let measurement = try await sqlite.measure(statement, parameters: parameters, running: analyze, options: options)
        var collector = RelationalResultCollector()
        for event in measurement.events { collector.add(event) }
        let results = collector.finish()
        var messages = collector.messages
        if let error = collector.firstError { throw RelationalStatementError(error) }
        let tables = await indexTables(on: connection)
        var plan = plan(measurement.statements, isActual: analyze, indexTables: tables)
        if let problem = measurement.rollbackProblem {
            messages.append(RelationalMessage(severity: .warning, message: problem))
            for index in plan.statements.indices { plan.statements[index].warnings.append(RelationalPlanWarning(kind: "RolledBack", message: problem)) }
        }
        return Explanation(plan: plan, results: analyze ? results.filter { $0.hasResultSet || $0.rowsAffected != nil } : [], messages: messages,
                           wasRolledBack: measurement.wasRolledBack)
    }

    /// SQL without an EXPLAIN or EXPLAIN QUERY PLAN (and the comments and spaces before it) at its start.
    static func withoutExplain(_ sql: String) -> String {
        let pattern = #"^(?:\s+|--[^\n]*(?:\n|$)|/\*[\s\S]*?\*/)*EXPLAIN(?:\s+QUERY\s+PLAN)?\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: sql, range: NSRange(sql.startIndex..., in: sql)),
              let range = Range(match.range, in: sql) else { return sql }
        return String(sql[range.upperBound...])
    }

    /// Each index's table, in every database of the connection, so a step that names only its index (and its table's
    /// alias) names its table too. Empty when they can't be read.
    static func indexTables(on connection: any RelationalConnection) async -> [String: String] {
        guard let databases = try? await connection.execute("SELECT name FROM pragma_database_list ORDER BY seq").last?.rows else { return [:] }
        var tables: [String: String] = [:]
        for case let name?? in databases.map(\.first) {
            let schema = SQLiteNames.alwaysQuoted(name)
            guard let rows = try? await connection.execute("SELECT name, tbl_name FROM \(schema).sqlite_schema WHERE type = 'index'").last?.rows else { continue }
            for row in rows where row.count == 2 {
                if let index = row[0], let table = row[1], tables[index] == nil { tables[index] = table }
            }
        }
        return tables
    }

    // MARK: Building plans

    /// The plan of measured (or listed) statements: one `RelationalPlanStatement` each, numbered from 1.
    static func plan(_ statements: [SQLiteMeasuredStatement], isActual: Bool, indexTables: [String: String] = [:]) -> RelationalPlan {
        var plan = RelationalPlan(statements: statements.enumerated().map { offset, statement in
            SQLitePlanBuilder(statement: statement, isActual: isActual, indexTables: indexTables).statement(id: offset + 1)
        }, isActual: isActual, sourceFormat: .json)
        plan.source = String(decoding: SQLitePlanFile.json(of: plan), as: UTF8.self)
        return plan
    }
}

/// Why a SQLite plan couldn't be made or read, in a sentence.
public struct SQLitePlanError: LocalizedError, Hashable, Sendable {
    public var message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

// MARK: The tree

/// Builds one statement's plan from its steps: a "QUERY PLAN" step at the top, every step under its parent in SQLite's
/// order, numbered depth first from 1.
struct SQLitePlanBuilder {
    let statement: SQLiteMeasuredStatement
    let isActual: Bool
    let indexTables: [String: String]

    /// The names of the co-routines and materialized views the plan makes, which its loops then read.
    private var subplans: Set<String> {
        Set(statement.steps.compactMap { step in
            let parsed = SQLitePlanStep(step.detail)
            return parsed.kind == .coroutine || parsed.kind == .materialize ? parsed.subplan : nil
        })
    }

    func statement(id: Int) -> RelationalPlanStatement {
        let children = Dictionary(grouping: statement.steps, by: \.parent)
        let known = Set(statement.steps.map(\.id))
        // Steps whose parent isn't listed hang from the top, as SQLite prints them.
        let top = statement.steps.filter { $0.parent == 0 || !known.contains($0.parent) || $0.parent == $0.id }
        let elapsed = statement.elapsed.map(Self.milliseconds)
        let total = statement.cycles.map(Double.init)
        let names = subplans
        var next = 1

        func cycles(_ step: SQLiteScanStep) -> Int64? { step.cycles }

        func node(_ step: SQLiteScanStep, depth: Int) -> RelationalPlanNode {
            var parsed = SQLitePlanStep(step.detail)
            if parsed.kind == .tableScan, let object = parsed.object, names.contains(object) { parsed.kind = .subqueryScan }
            let nodeID = next
            next += 1
            let below = depth < 64 ? (children[step.id] ?? []).filter { $0.id != step.id }.map { node($0, depth: depth + 1) } : []
            // A loop's ticks are its own; a step that runs others (a subquery, a sort) counts theirs too.
            var own = step.cycles
            if let mine = step.cycles, !parsed.isLoop {
                let theirs = (children[step.id] ?? []).compactMap(\.cycles).reduce(0, +)
                own = max(mine - theirs, 0)
            }
            return makeNode(nodeID, step: step, parsed: parsed, ownCycles: own, total: total, elapsed: elapsed, children: below)
        }

        let rootID = next
        next += 1
        let nodes = top.map { node($0, depth: 0) }
        var root = RelationalPlanNode(id: rootID, operation: "QUERY PLAN", logicalOperation: SQLitePlanStep.names[.queryPlan], symbol: SQLitePlanStep.Kind.queryPlan.rawValue,
                                      children: nodes)
        var summary: [RelationalPlanProperty] = []
        if isActual {
            let rows = statement.rowsReturned ?? statement.rowsChanged
            root.actualRows = rows.map(Double.init)
            root.actualExecutions = statement.ran ? 1 : nil
            if let elapsed, let total, total > 0 {
                let topCycles = top.compactMap(\.cycles).reduce(0, +)
                root.actualTimeMs = elapsed * max(total - Double(topCycles), 0) / total
            }
            if let returned = statement.rowsReturned { summary.append(RelationalPlanProperty(name: "Rows returned", value: returned.formatted())) }
            if let changed = statement.rowsChanged { summary.append(RelationalPlanProperty(name: "Rows changed", value: changed.formatted())) }
            if let cycles = statement.cycles { summary.append(RelationalPlanProperty(name: "Ticks", value: cycles.formatted())) }
        }
        root.properties = summary
        var properties: [RelationalPlanProperty] = []
        if !summary.isEmpty { properties.append(RelationalPlanProperty(name: "Summary", children: summary)) }
        if isActual, statement.cycles != nil {
            properties.append(RelationalPlanProperty(name: "Notes", children: [RelationalPlanProperty(name: "Times", value:
                "Each step’s time is its share of the statement’s, by the processor’s time-stamp ticks SQLite counted in it.")]))
        }
        return RelationalPlanStatement(id: id, text: statement.sql, kind: Self.kind(of: statement.sql), root: root, executionTime: isActual ? elapsed : nil,
                                       properties: properties)
    }

    private func makeNode(_ id: Int, step: SQLiteScanStep, parsed: SQLitePlanStep, ownCycles: Int64?, total: Double?, elapsed: Double?,
                          children: [RelationalPlanNode]) -> RelationalPlanNode {
        // The loop's scan-status name is its index's, or else its table's own name (the words show the alias).
        var object = parsed.object
        var alias: String?
        var index = parsed.index
        if parsed.isLoop, parsed.kind != .subqueryScan, let name = step.name {
            if let table = indexTables[name] {
                index = index ?? name
                if object != table { alias = object }
                object = table
            } else if parsed.index == nil || parsed.kind == .automaticIndex || parsed.kind == .rowidSearch {
                if let shown = object, shown != name, !shown.hasPrefix("(") { alias = shown }
                object = name
            }
        } else if let shownIndex = parsed.index, let table = indexTables[shownIndex] {
            if let shown = object, shown != table { alias = shown }
            object = table
        }
        var properties: [RelationalPlanProperty] = []
        func add(_ name: String, _ value: String?) {
            if let value, !value.isEmpty { properties.append(RelationalPlanProperty(name: name, value: value)) }
        }
        add("Alias", alias)
        if parsed.kind == .subqueryScan || parsed.subplan != nil { add("Subplan Name", parsed.subplan ?? parsed.object) }
        add("Kind", parsed.kindName)
        add("Index", index)
        add("Condition", parsed.condition)
        if parsed.isLeftJoin { add("Join", "LEFT JOIN") }
        if parsed.isExists { add("Join", "EXISTS") }
        add("SQLite ID", String(step.id))
        add("Rows per loop (estimated)", step.estimatedRows.map(Self.number))
        var actualRows: Double?
        var timeMs: Double?
        if isActual {
            add("Loops", step.loops.map { $0.formatted() })
            add("Rows visited", step.rowsVisited.map { $0.formatted() })
            add("Ticks", step.cycles.map { $0.formatted() })
            if let loops = step.loops, let visited = step.rowsVisited { actualRows = loops > 0 ? Double(visited) / Double(loops) : 0 }
            if let own = ownCycles, let total, total > 0, let elapsed { timeMs = elapsed * Double(own) / total }
        }
        var summary: [RelationalPlanProperty] = []
        if let condition = parsed.condition { summary.append(RelationalPlanProperty(name: parsed.kind == .virtualTable ? "Index plan" : "Condition", value: condition)) }
        if let alias { summary.append(RelationalPlanProperty(name: "Alias", value: alias)) }
        if parsed.isLeftJoin { summary.append(RelationalPlanProperty(name: "Join", value: "LEFT JOIN")) }
        let subject = parsed.kind == .subqueryScan ? nil : object
        return RelationalPlanNode(id: id, operation: step.detail, physicalOperation: parsed.physicalOperation, logicalOperation: parsed.kindName,
                                  symbol: parsed.kind.rawValue, object: subject, index: index, summary: summary, properties: properties,
                                  estimatedRows: step.estimatedRows, actualRows: actualRows, actualExecutions: isActual ? step.loops.map(Double.init) : nil,
                                  actualTimeMs: timeMs, warnings: Self.warnings(parsed, object: object), children: children)
    }

    /// What's worth knowing about a step: an index SQLite builds for each run, a sort or grouping no index spares, and a
    /// subquery that runs again for each row.
    static func warnings(_ step: SQLitePlanStep, object: String?) -> [RelationalPlanWarning] {
        let table = object.map { "“\($0)”" } ?? "the table"
        switch step.kind {
        case .automaticIndex:
            let columns = step.condition.map { " on " + $0 } ?? ""
            return [RelationalPlanWarning(kind: "AutomaticIndex", message: "SQLite builds a temporary index on \(table) each time this statement runs. "
                + "A lasting index\(columns) would spare it.")]
        case .sort:
            return [RelationalPlanWarning(kind: "TempBTree", message: "SQLite sorts the rows in a temporary b-tree. An index that gives them in the "
                + "ORDER BY’s order would spare it.")]
        case .groupBy:
            return [RelationalPlanWarning(kind: "TempBTree", message: "SQLite groups the rows in a temporary b-tree. An index on the GROUP BY’s columns "
                + "would spare it.")]
        case .correlatedSubquery:
            return [RelationalPlanWarning(kind: "CorrelatedSubquery", message: "The subquery runs again for each row of the query around it.")]
        default:
            return []
        }
    }

    /// What kind of statement it is, by its first word ("SELECT", "INSERT"); a WITH's statement after its tables.
    static func kind(of sql: String) -> String {
        var scanner = SQLiteWordScanner(sql)
        guard let word = scanner.nextWord() else { return "" }
        guard word == "WITH" else { return word }
        while let next = scanner.nextWord(atDepthZero: true) {
            if ["SELECT", "INSERT", "REPLACE", "UPDATE", "DELETE", "VALUES"].contains(next) { return next }
        }
        return word
    }

    static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    /// A number without a fraction when it's whole: "1048576", "2.5".
    static func number(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : String(format: "%.1f", value)
    }
}
