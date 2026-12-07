import Foundation

/// Snowflake's plans: estimated ones from EXPLAIN USING JSON (each step's operations with their objects, expressions and
/// the partitions and bytes a scan is assigned), actual ones from GET_QUERY_OPERATOR_STATS for a query that ran (rows in
/// and out, where its time went, pruning, spilling, network and I/O); and plan files of PuggleDB's (Snowflake has none of
/// its own) holding what Snowflake gave, so a plan read back is built the way it was made.
///
/// A file is `{"snowflakePlan": 1, "isActual": true, "statements": [{"sql": …, "queryId": …, "elapsedMs": …, "explain":
/// {EXPLAIN USING JSON's object}, "operators": [{GET_QUERY_OPERATOR_STATS's row by column: "STEP_ID", "OPERATOR_ID",
/// "PARENT_OPERATORS", "OPERATOR_TYPE", "OPERATOR_STATISTICS", "EXECUTION_TIME_BREAKDOWN", "OPERATOR_ATTRIBUTES"}]}]}`.
/// EXPLAIN USING JSON's own object (`{"GlobalStats": …, "Operations": [[…]]}`) opens as a file too.
public enum SnowflakeExplain {
    /// The columns of GET_QUERY_OPERATOR_STATS a plan reads.
    static let operatorColumns = ["STEP_ID", "OPERATOR_ID", "PARENT_OPERATORS", "OPERATOR_TYPE", "OPERATOR_STATISTICS", "EXECUTION_TIME_BREAKDOWN",
                                  "OPERATOR_ATTRIBUTES"]

    /// Plan files are JSON (PuggleDB's own).
    public static let fileExtension = "json"

    /// What an actual plan's views say about its run.
    public static let rolledBackNote = "The statement ran inside a transaction that was rolled back, so it changed nothing."

    /// The statements whose plans Snowflake shows, by their first word.
    static let explainable: Set<String> = ["SELECT", "WITH", "INSERT", "UPDATE", "DELETE", "MERGE"]

    /// The query reading a query's operator statistics: the one with `queryID`, else the last the session ran.
    public static func operatorStatsSQL(queryID: String? = nil) -> String {
        "SELECT QUERY_ID, " + operatorColumns.joined(separator: ", ") + " FROM TABLE(GET_QUERY_OPERATOR_STATS("
            + (queryID.map(SnowflakeNames.literal) ?? "LAST_QUERY_ID()") + ")) ORDER BY STEP_ID, OPERATOR_ID"
    }

    /// An estimated plan is EXPLAIN USING JSON. An actual one runs the statement with the result cache off for it (a
    /// reused result runs no operators), then reads its operator statistics on the same session.
    public static func script(for sql: String, analyze: Bool) -> [String] {
        let statement = withoutExplain(sql)
        guard analyze else { return ["EXPLAIN USING JSON " + statement] }
        return ["ALTER SESSION SET USE_CACHED_RESULT = FALSE", statement, operatorStatsSQL(), "ALTER SESSION UNSET USE_CACHED_RESULT"]
    }

    /// The statement without a leading EXPLAIN (and its USING) or the semicolons after it.
    static func withoutExplain(_ sql: String) -> String {
        var text = Substring(sql.trimmingCharacters(in: .whitespacesAndNewlines))
        while text.hasSuffix(";") { text = text.dropLast().drop(while: \.isWhitespace) }
        text = Substring(String(text).trimmingCharacters(in: .whitespacesAndNewlines))
        for prefix in ["EXPLAIN USING JSON", "EXPLAIN USING TABULAR", "EXPLAIN USING TEXT", "EXPLAIN"] {
            if text.uppercased().hasPrefix(prefix), let after = text.dropFirst(prefix.count).first, after.isWhitespace {
                return String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return String(text)
    }

    // MARK: Explaining on a connection

    /// What explaining a statement returned: its plan and, for an actual plan, the statement's own results.
    public struct Explanation: Hashable, Sendable {
        public var plan: RelationalPlan
        /// The statement's result sets and counts, for an actual plan.
        public var results: [RelationalResult]
        public var messages: [RelationalMessage]
        /// The statement changed data inside a transaction that was rolled back.
        public var wasRolledBack: Bool

        public init(plan: RelationalPlan, results: [RelationalResult] = [], messages: [RelationalMessage] = [], wasRolledBack: Bool = false) {
            self.plan = plan
            self.results = results
            self.messages = messages
            self.wasRolledBack = wasRolledBack
        }
    }

    /// Explains a statement on a connection the caller keeps, such as a console's: estimated (EXPLAIN USING JSON), or
    /// actual (`analyze`: the statement runs with the result cache off, an INSERT, UPDATE, DELETE or MERGE inside a
    /// transaction that's rolled back, and its operator statistics are read by its query ID). Throws a sentence for a
    /// statement Snowflake shows no plan of, for an actual plan that would change data inside the connection's open
    /// transaction (Snowflake can't take back only the statement), and the server's error for one it refuses.
    public static func explain(_ sql: String, analyze: Bool, parameters: [RelationalParameter] = [], on connection: any RelationalConnection,
                               options: RelationalExecuteOptions = RelationalExecuteOptions()) async throws -> Explanation {
        let statement = withoutExplain(sql)
        guard !statement.isEmpty else { throw SnowflakePlanError("There’s no statement to explain.") }
        let word = firstWord(statement)
        guard explainable.contains(word) else {
            throw SnowflakePlanError("Snowflake shows the plans of queries and of INSERT, UPDATE, DELETE and MERGE statements, not of \(word.isEmpty ? "this statement" : word).")
        }
        guard analyze else {
            let results = try await connection.execute("EXPLAIN USING JSON " + statement, parameters: parameters, options: RelationalExecuteOptions())
            return Explanation(plan: try plan(fromResults: results, statement: statement))
        }
        let changes = !["SELECT", "WITH"].contains(word)
        if changes, await connection.transactionStatus == .inTransaction {
            throw SnowflakePlanError("Commit or roll back the open transaction first: Snowflake can’t take back only the statement an actual plan runs.")
        }
        _ = try await connection.execute("ALTER SESSION SET USE_CACHED_RESULT = FALSE")
        var began = false
        do {
            if changes {
                _ = try await connection.execute("BEGIN")
                began = true
            }
            let clock = ContinuousClock()
            let start = clock.now
            let results = try await connection.execute(statement, parameters: parameters, options: options)
            let elapsed = milliseconds(clock.now - start)
            let queryID = await (connection as? any SnowflakeConnection)?.lastQueryID
            let stats = try await connection.query(operatorStatsSQL(queryID: queryID))
            if began {
                _ = try await connection.execute("ROLLBACK")
                began = false
            }
            _ = try? await connection.execute("ALTER SESSION UNSET USE_CACHED_RESULT")
            let plan = try plan(Source(statements: [.init(sql: statement, queryID: queryID, elapsedMs: elapsed, operators: operatorRows(stats))], isActual: true))
            return Explanation(plan: plan, results: results.filter { $0.hasResultSet || $0.rowsAffected != nil }, wasRolledBack: changes)
        } catch {
            if began { _ = try? await connection.execute("ROLLBACK") }
            _ = try? await connection.execute("ALTER SESSION UNSET USE_CACHED_RESULT")
            throw error
        }
    }

    /// The statement's first word in capitals, after spaces, comments and opening parentheses.
    static func firstWord(_ sql: String) -> String {
        let pattern = #"^(?:\s+|\(|--[^\n]*(?:\n|$)|//[^\n]*(?:\n|$)|/\*[\s\S]*?\*/)*([A-Za-z_]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: sql, range: NSRange(sql.startIndex..., in: sql)),
              let range = Range(match.range(at: 1), in: sql) else { return "" }
        return sql[range].uppercased()
    }

    /// A plan document as text: PuggleDB's file, or EXPLAIN USING JSON's object (a console's EXPLAIN, a result's cell).
    public static func plan(fromText text: String) throws -> RelationalPlan {
        try plan(fromFile: Data(text.utf8))
    }

    /// Whether text is a plan document: EXPLAIN USING JSON's object or PuggleDB's plan file.
    public static func isPlanText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), let object = json(trimmed) as? [String: Any] else { return false }
        return object["Operations"] != nil || object["GlobalStats"] != nil || object["snowflakePlan"] != nil
    }

    // MARK: Reading

    /// The plan in a script's results: an actual plan from the operator statistics (timed by the result before them),
    /// else the estimated plan in EXPLAIN USING JSON's row.
    public static func plan(fromResults results: [RelationalResult], statement: String = "") throws -> RelationalPlan {
        if let index = results.lastIndex(where: isOperatorStats) {
            let elapsed = index > 0 ? milliseconds(results[index - 1].elapsed) : nil
            let operators = operatorRows(results[index])
            let queryID = column("QUERY_ID", in: results[index]).flatMap { results[index].rows.first?[$0] }
            return try plan(Source(statements: [.init(sql: statement, queryID: queryID, elapsedMs: elapsed, operators: operators)], isActual: true))
        }
        for result in results.reversed() {
            for row in result.rows {
                if let text = row.first ?? nil, let explain = json(text) as? [String: Any], explain["Operations"] != nil || explain["GlobalStats"] != nil {
                    return try plan(Source(statements: [.init(sql: statement, explain: explain)], isActual: false))
                }
            }
        }
        throw SnowflakePlanError("Snowflake gave no plan for the statement.")
    }

    /// A query's actual plan from its operator statistics, read on a connection (query history's profiles).
    public static func profile(ofQuery queryID: String, sql: String = "", elapsedMs: Double? = nil, on connection: any RelationalConnection) async throws
        -> RelationalPlan {
        let result = try await connection.query(operatorStatsSQL(queryID: queryID))
        return try plan(Source(statements: [.init(sql: sql, queryID: queryID, elapsedMs: elapsedMs, operators: operatorRows(result))], isActual: true))
    }

    /// Whether a result is GET_QUERY_OPERATOR_STATS's.
    public static func isOperatorStats(_ result: RelationalResult) -> Bool {
        column("OPERATOR_TYPE", in: result) != nil && column("OPERATOR_ID", in: result) != nil
    }

    /// A plan file's plan: PuggleDB's file, or EXPLAIN USING JSON's object.
    public static func plan(fromFile data: Data) throws -> RelationalPlan {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw SnowflakePlanError("The file isn’t a Snowflake plan: it holds no JSON object.")
        }
        if object["Operations"] != nil || object["GlobalStats"] != nil {
            return try plan(Source(statements: [.init(sql: "", explain: object)], isActual: false))
        }
        guard object["snowflakePlan"] != nil, let statements = object["statements"] as? [[String: Any]] else {
            throw SnowflakePlanError("The file isn’t a Snowflake plan: it has neither EXPLAIN USING JSON’s operations nor PuggleDB’s statements.")
        }
        return try plan(Source(statements: statements.map(Source.Statement.init), isActual: object["isActual"] as? Bool ?? false))
    }

    /// The file a plan is saved as: what Snowflake gave for it, as the plan keeps it.
    public static func fileData(of plan: RelationalPlan) -> Data {
        Data(plan.source.utf8)
    }

    /// The plan's JSON, indented, for its Source tab.
    public static func readableSource(of plan: RelationalPlan) -> String {
        plan.source
    }

    /// A line about an operation, by its icon key ("tableScan").
    public static func description(ofSymbol symbol: String) -> String? {
        descriptions[symbol]
    }

    static let descriptions: [String: String] = [
        "tableScan": "Reads a table, skipping the micro-partitions its filters rule out.",
        "externalScan": "Reads the files of a stage or an external table.",
        "internalObject": "Reads an object Snowflake made for the query, such as a result it reuses.",
        "valuesClause": "Rows given in a VALUES clause.",
        "generator": "Makes rows (the GENERATOR table function).",
        "filter": "Keeps the rows that meet a condition.",
        "joinFilter": "Leaves out rows no row of a join's other side can match.",
        "join": "Combines the rows of two inputs on a condition.",
        "cartesianJoin": "Combines every row of one input with every row of the other.",
        "aggregate": "Groups rows and computes aggregates.",
        "groupingSets": "Computes aggregates for several groupings.",
        "windowFunction": "Computes window functions.",
        "sort": "Orders rows.",
        "sortWithLimit": "Orders rows and keeps the first few.",
        "limit": "Keeps the first rows.",
        "flatten": "Turns the elements of VARIANT, OBJECT or ARRAY values into rows.",
        "unionAll": "Puts the rows of its inputs together.",
        "withClause": "A common table expression (WITH).",
        "withReference": "Reads a common table expression's rows.",
        "result": "Returns the query's rows.",
        "insert": "Adds rows to a table.",
        "update": "Changes rows of a table.",
        "delete": "Removes rows from a table.",
        "merge": "Inserts, changes and removes rows of a table by a condition.",
        "unload": "Writes rows to a stage's files.",
        "steps": "The query's steps, run in order.",
    ]

    // MARK: Building

    /// What Snowflake gave for a plan's statements, as a file keeps it.
    struct Source {
        struct Statement {
            var sql: String
            var queryID: String?
            var elapsedMs: Double?
            var explain: [String: Any]?
            var operators: [[String: Any]]?

            init(sql: String, queryID: String? = nil, elapsedMs: Double? = nil, explain: [String: Any]? = nil, operators: [[String: Any]]? = nil) {
                self.sql = sql
                self.queryID = queryID
                self.elapsedMs = elapsedMs
                self.explain = explain
                self.operators = operators
            }

            init(_ object: [String: Any]) {
                self.init(sql: object["sql"] as? String ?? "", queryID: object["queryId"] as? String, elapsedMs: SnowflakePlanValues.double(object["elapsedMs"]),
                          explain: object["explain"] as? [String: Any], operators: object["operators"] as? [[String: Any]])
            }

            var object: [String: Any] {
                var object: [String: Any] = ["sql": sql]
                if let queryID { object["queryId"] = queryID }
                if let elapsedMs { object["elapsedMs"] = elapsedMs }
                if let explain { object["explain"] = explain }
                if let operators { object["operators"] = operators }
                return object
            }
        }

        var statements: [Statement]
        var isActual: Bool

        var json: String {
            let object: [String: Any] = ["snowflakePlan": 1, "isActual": isActual, "statements": statements.map(\.object)]
            let data = (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])) ?? Data()
            return String(decoding: data, as: UTF8.self)
        }
    }

    static func plan(_ source: Source) throws -> RelationalPlan {
        let statements = try source.statements.enumerated().map { index, statement in
            if let operators = statement.operators {
                guard !operators.isEmpty else {
                    throw SnowflakePlanError("Snowflake kept no operator statistics for the query: one answered from a reused result or from metadata alone "
                                             + "runs no operators, and statistics are kept for 14 days.")
                }
                return SnowflakeActualPlan.statement(id: index + 1, statement)
            }
            guard let explain = statement.explain else { throw SnowflakePlanError("Snowflake gave no plan for the statement.") }
            return SnowflakeEstimatedPlan.statement(id: index + 1, sql: statement.sql, explain: explain)
        }
        return RelationalPlan(statements: statements, isActual: source.isActual, source: source.json, sourceFormat: .json)
    }

    /// GET_QUERY_OPERATOR_STATS's rows by column, each value read as JSON where it is (arrays, objects and numbers).
    static func operatorRows(_ result: RelationalResult) -> [[String: Any]] {
        let indexes = operatorColumns.compactMap { name in column(name, in: result).map { (name, $0) } }
        return result.rows.map { row in
            var object: [String: Any] = [:]
            for (name, index) in indexes {
                guard index < row.count, let text = row[index] else { continue }
                object[name] = json(text) ?? text
            }
            return object
        }
    }

    static func column(_ name: String, in result: RelationalResult) -> Int? {
        result.columns.firstIndex { $0.name.uppercased() == name }
    }

    static func json(_ text: String) -> Any? {
        try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)
    }

    static func milliseconds(_ duration: Duration) -> Double? {
        let ms = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        return ms > 0 ? ms : nil
    }
}

/// Why a plan couldn't be read, in a sentence.
public struct SnowflakePlanError: LocalizedError, Hashable, Sendable {
    public var message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// JSON values in plans: numbers, text and nested properties.
enum SnowflakePlanValues {
    static func double(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber where !isBool(number): number.doubleValue
        case let text as String: Double(text)
        default: nil
        }
    }

    static func int(_ value: Any?) -> Int? {
        double(value).map { Int($0) }
    }

    static func isBool(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    /// A value as text: whole numbers without a fraction, scalars of an array joined.
    static func text(_ value: Any) -> String {
        switch value {
        case let number as NSNumber:
            if isBool(number) { return number.boolValue ? "true" : "false" }
            let double = number.doubleValue
            return double == double.rounded() && abs(double) < 1e15 ? String(Int64(double)) : String(double)
        case let text as String: return text
        case let array as [Any]: return array.map(text).joined(separator: ", ")
        case is NSNull: return "NULL"
        default: return String(describing: value)
        }
    }

    /// "bytes_spilled_local_storage" → "Bytes spilled local storage"; "partitionsAssigned" → "Partitions assigned".
    static func label(_ key: String) -> String {
        var words = ""
        for character in key {
            if character == "_" {
                words.append(" ")
            } else if character.isUppercase, let last = words.last, last.isLowercase {
                words.append(" ")
                words.append(contentsOf: character.lowercased())
            } else {
                words.append(character)
            }
        }
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    /// A JSON value as nested properties: an object's keys in order, an array of objects numbered, scalars as text.
    static func properties(_ object: [String: Any]) -> [RelationalPlanProperty] {
        object.keys.sorted().map { key in property(label(key), object[key] as Any) }
    }

    static func property(_ name: String, _ value: Any) -> RelationalPlanProperty {
        switch value {
        case let object as [String: Any]:
            return RelationalPlanProperty(name: name, children: properties(object))
        case let array as [Any] where array.contains(where: { $0 is [String: Any] || $0 is [Any] }):
            return RelationalPlanProperty(name: name, children: array.enumerated().map { property(String($0.offset + 1), $0.element) })
        default:
            return RelationalPlanProperty(name: name, value: text(value))
        }
    }

    /// An operation's icon key: "TableScan" → "tableScan", "Sort with limit" → "sortWithLimit".
    static func symbol(_ operation: String) -> String {
        let words = operation.split { !$0.isLetter && !$0.isNumber }
        guard let first = words.first else { return "operation" }
        return first.prefix(1).lowercased() + first.dropFirst() + words.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
    }

    /// Bytes as people read them: "1.2 MB".
    static func bytes(_ value: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .binary)
    }
}

/// Operations in steps, joined into one tree: each operation under its (first) parent in its step, a step's tops under a
/// "Step N" node when the query has several.
struct SnowflakePlanTree {
    struct Operation {
        var step: Int
        var id: Int
        var parents: [Int]
        var node: RelationalPlanNode
    }

    static func root(_ operations: [Operation]) -> RelationalPlanNode? {
        var nextID = 0
        func numbered(_ node: RelationalPlanNode) -> RelationalPlanNode {
            var node = node
            node.id = nextID
            nextID += 1
            node.children = node.children.map(numbered)
            return node
        }
        func children(of operation: Operation) -> [RelationalPlanNode] {
            operations.filter { $0.step == operation.step && $0.parents.first == operation.id && $0.id != operation.id }.map(built)
        }
        func built(_ operation: Operation) -> RelationalPlanNode {
            var node = operation.node
            node.children = children(of: operation)
            return node
        }
        let ids = Dictionary(grouping: operations, by: \.step).mapValues { Set($0.map(\.id)) }
        let steps = Array(Set(operations.map(\.step))).sorted()
        let tops = steps.map { step in
            operations.filter { $0.step == step && $0.parents.first.map { !(ids[step]?.contains($0) ?? false) } ?? true }.map(built)
        }
        guard steps.count > 1 else {
            guard let only = tops.first else { return nil }
            return numbered(only.count == 1 ? only[0] : RelationalPlanNode(id: 0, operation: "Step 1", symbol: "steps", children: only))
        }
        let stepNodes = zip(steps, tops).map { step, tops in RelationalPlanNode(id: 0, operation: "Step \(step)", symbol: "steps", children: tops) }
        return numbered(RelationalPlanNode(id: 0, operation: "Steps", symbol: "steps", children: stepNodes))
    }

    /// An operation's parents: `parent` (EXPLAIN's) or `parents`/PARENT_OPERATORS (an array).
    static func parents(_ value: Any?) -> [Int] {
        if let array = value as? [Any] { return array.compactMap(SnowflakePlanValues.int) }
        return SnowflakePlanValues.int(value).map { [$0] } ?? []
    }
}

/// EXPLAIN USING JSON's plan: GlobalStats for the statement, Operations' steps for the tree.
enum SnowflakeEstimatedPlan {
    static func statement(id: Int, sql: String, explain: [String: Any]) -> RelationalPlanStatement {
        let steps = (explain["Operations"] as? [Any] ?? []).map { ($0 as? [Any] ?? []).compactMap { $0 as? [String: Any] } }
        var operations: [SnowflakePlanTree.Operation] = []
        for (index, step) in steps.enumerated() {
            for operation in step {
                let id = SnowflakePlanValues.int(operation["id"]) ?? operations.count
                operations.append(.init(step: index + 1, id: id, parents: SnowflakePlanTree.parents(operation["parent"] ?? operation["parents"]),
                                        node: node(operation)))
            }
        }
        let global = explain["GlobalStats"] as? [String: Any] ?? [:]
        var properties = SnowflakePlanValues.properties(global)
        if let assigned = SnowflakePlanValues.double(global["bytesAssigned"]) {
            properties.append(RelationalPlanProperty(name: "Bytes assigned (readable)", value: SnowflakePlanValues.bytes(assigned)))
        }
        return RelationalPlanStatement(id: id, text: sql, kind: "Estimated", root: SnowflakePlanTree.root(operations), properties: properties)
    }

    static func node(_ operation: [String: Any]) -> RelationalPlanNode {
        let name = operation["operation"] as? String ?? "Operation"
        let objects = (operation["objects"] as? [Any])?.map(SnowflakePlanValues.text) ?? []
        let expressions = (operation["expressions"] as? [Any])?.map(SnowflakePlanValues.text) ?? []
        var summary: [RelationalPlanProperty] = []
        if let alias = operation["alias"] as? String { summary.append(RelationalPlanProperty(name: "Alias", value: alias)) }
        if !expressions.isEmpty { summary.append(RelationalPlanProperty(name: "Expressions", value: expressions.joined(separator: ", "))) }
        if let assigned = SnowflakePlanValues.int(operation["partitionsAssigned"]), let total = SnowflakePlanValues.int(operation["partitionsTotal"]) {
            summary.append(RelationalPlanProperty(name: "Partitions", value: "\(assigned) of \(total) assigned"))
        }
        if let bytes = SnowflakePlanValues.double(operation["bytesAssigned"]) {
            summary.append(RelationalPlanProperty(name: "Bytes assigned", value: SnowflakePlanValues.bytes(bytes)))
        }
        let properties = SnowflakePlanValues.properties(operation.filter { !["id", "parent", "parents", "operation"].contains($0.key) })
        return RelationalPlanNode(id: 0, operation: name, symbol: SnowflakePlanValues.symbol(name), object: objects.isEmpty ? nil : objects.joined(separator: ", "),
                                  summary: summary, properties: properties)
    }
}

/// GET_QUERY_OPERATOR_STATS's plan: each operator's statistics, time breakdown and attributes.
enum SnowflakeActualPlan {
    /// Attributes that say most about an operator, in the order a tooltip shows them.
    static let summaryAttributes = ["table_name", "filter_condition", "join_type", "equality_join_condition", "additional_join_condition", "grouping_keys",
                                    "functions", "sort_keys", "rows", "offset", "input_expressions", "expressions", "table_names"]

    static func statement(id: Int, _ statement: SnowflakeExplain.Source.Statement) -> RelationalPlanStatement {
        let rows = statement.operators ?? []
        var scanned = 0.0, total = 0.0, spilledLocal = 0.0, spilledRemote = 0.0
        var operations: [SnowflakePlanTree.Operation] = []
        for row in rows {
            let statistics = row["OPERATOR_STATISTICS"] as? [String: Any] ?? [:]
            let pruning = statistics["pruning"] as? [String: Any] ?? [:]
            scanned += SnowflakePlanValues.double(pruning["partitions_scanned"]) ?? 0
            total += SnowflakePlanValues.double(pruning["partitions_total"]) ?? 0
            let spilling = statistics["spilling"] as? [String: Any] ?? [:]
            spilledLocal += SnowflakePlanValues.double(spilling["bytes_spilled_local_storage"]) ?? 0
            spilledRemote += SnowflakePlanValues.double(spilling["bytes_spilled_remote_storage"]) ?? 0
            operations.append(.init(step: SnowflakePlanValues.int(row["STEP_ID"]) ?? 1, id: SnowflakePlanValues.int(row["OPERATOR_ID"]) ?? operations.count,
                                    parents: SnowflakePlanTree.parents(row["PARENT_OPERATORS"]), node: node(row, elapsedMs: statement.elapsedMs)))
        }
        var properties: [RelationalPlanProperty] = []
        if let queryID = statement.queryID { properties.append(RelationalPlanProperty(name: "Query ID", value: queryID)) }
        if total > 0 { properties.append(RelationalPlanProperty(name: "Partitions scanned", value: "\(Int(scanned)) of \(Int(total))")) }
        if spilledLocal > 0 { properties.append(RelationalPlanProperty(name: "Bytes spilled to local storage", value: SnowflakePlanValues.bytes(spilledLocal))) }
        if spilledRemote > 0 { properties.append(RelationalPlanProperty(name: "Bytes spilled to remote storage", value: SnowflakePlanValues.bytes(spilledRemote))) }
        return RelationalPlanStatement(id: id, text: statement.sql, kind: "Actual", root: SnowflakePlanTree.root(operations), executionTime: statement.elapsedMs,
                                       properties: properties)
    }

    static func node(_ row: [String: Any], elapsedMs: Double?) -> RelationalPlanNode {
        let name = row["OPERATOR_TYPE"].map(SnowflakePlanValues.text) ?? "Operator"
        let statistics = row["OPERATOR_STATISTICS"] as? [String: Any] ?? [:]
        let time = row["EXECUTION_TIME_BREAKDOWN"] as? [String: Any] ?? [:]
        let attributes = row["OPERATOR_ATTRIBUTES"] as? [String: Any] ?? [:]
        var summary = summaryAttributes.compactMap { key in attributes[key].map { RelationalPlanProperty(name: SnowflakePlanValues.label(key), value: SnowflakePlanValues.text($0)) } }
        let share = SnowflakePlanValues.double(time["overall_percentage"])
        if let share { summary.append(RelationalPlanProperty(name: "Time", value: String(format: "%.1f%%", share))) }
        let pruning = statistics["pruning"] as? [String: Any] ?? [:]
        if let scanned = SnowflakePlanValues.int(pruning["partitions_scanned"]), let total = SnowflakePlanValues.int(pruning["partitions_total"]) {
            summary.append(RelationalPlanProperty(name: "Partitions scanned", value: "\(scanned) of \(total)"))
        }
        var warnings: [RelationalPlanWarning] = []
        let spilling = statistics["spilling"] as? [String: Any] ?? [:]
        for (key, place) in [("bytes_spilled_local_storage", "local"), ("bytes_spilled_remote_storage", "remote")] {
            if let bytes = SnowflakePlanValues.double(spilling[key]), bytes > 0 {
                warnings.append(RelationalPlanWarning(kind: "spilling", message: "Spilled \(SnowflakePlanValues.bytes(bytes)) to \(place) storage: "
                                                      + "the warehouse's memory couldn't hold what the operator worked on."))
            }
        }
        var properties: [RelationalPlanProperty] = []
        if !statistics.isEmpty { properties.append(RelationalPlanProperty(name: "Statistics", children: SnowflakePlanValues.properties(statistics))) }
        if !time.isEmpty { properties.append(RelationalPlanProperty(name: "Execution time breakdown", children: SnowflakePlanValues.properties(time))) }
        if !attributes.isEmpty { properties.append(RelationalPlanProperty(name: "Attributes", children: SnowflakePlanValues.properties(attributes))) }
        let object = attributes["table_name"].map(SnowflakePlanValues.text)
        return RelationalPlanNode(id: 0, operation: name, symbol: SnowflakePlanValues.symbol(name), object: object, summary: summary, properties: properties,
                                  actualRows: SnowflakePlanValues.double(statistics["output_rows"]),
                                  actualRowsRead: SnowflakePlanValues.double(statistics["input_rows"]),
                                  actualTimeMs: share.flatMap { share in elapsedMs.map { $0 * share / 100 } }, warnings: warnings)
    }
}
