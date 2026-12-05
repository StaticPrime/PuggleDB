import Foundation

/// SQLite's plans as files and as text: PuggleDB's JSON (SQLite has no plan file of its own), and EXPLAIN QUERY PLAN's
/// tree as SQLite prints it.
///
/// A file is `{"sqlitePlan": 1, "sqliteVersion": "3.54.1", "isActual": true, "statements": [{"sql": …, "elapsedMs": …,
/// "ticks": …, "rowsReturned": …, "rowsChanged": …, "steps": [{"id": 2, "parent": 0, "detail": "SCAN orders", "name":
/// "orders", "loops": 1, "rowsVisited": 1000, "estimatedRows": 1048576, "ticks": 1200}]}]}`: each statement's steps as
/// SQLite gave them, so a plan read back is built the way it was made.
enum SQLitePlanFile {
    // MARK: JSON

    private struct File: Codable {
        var sqlitePlan = 1
        var sqliteVersion: String?
        var isActual: Bool?
        var statements: [Statement]
    }

    private struct Statement: Codable {
        var sql: String?
        var elapsedMs: Double?
        var ticks: Int64?
        var rowsReturned: Int?
        var rowsChanged: Int?
        var steps: [Step]
    }

    private struct Step: Codable {
        var id: Int
        var parent: Int?
        var detail: String
        var name: String?
        var table: String?
        var loops: Int64?
        var rowsVisited: Int64?
        var estimatedRows: Double?
        var ticks: Int64?
    }

    /// A plan's JSON, made from its tree: each step's SQLite ID, parent and words, with what it counted.
    static func json(of plan: RelationalPlan) -> Data {
        let statements = plan.statements.map { statement -> Statement in
            var steps: [Step] = []
            func visit(_ node: RelationalPlanNode, parent: Int) {
                guard node.symbol != SQLitePlanStep.Kind.queryPlan.rawValue else {
                    node.children.forEach { visit($0, parent: 0) }
                    return
                }
                let id = property(node, "SQLite ID").flatMap { Int($0) } ?? node.id
                let ticks = property(node, "Ticks").flatMap { Int64($0.filter(\.isNumber)) }
                let loops = node.actualExecutions.map { Int64($0) }
                let visited = property(node, "Rows visited").flatMap { Int64($0.filter(\.isNumber)) }
                steps.append(Step(id: id, parent: parent, detail: node.operation, name: node.index ?? node.object, table: node.object, loops: loops,
                                  rowsVisited: visited, estimatedRows: node.estimatedRows, ticks: ticks))
                node.children.forEach { visit($0, parent: id) }
            }
            statement.root.map { visit($0, parent: 0) }
            let root = statement.root
            let returned = root.flatMap { property($0, "Rows returned") }.flatMap { Int($0.filter(\.isNumber)) }
            let changed = root.flatMap { property($0, "Rows changed") }.flatMap { Int($0.filter(\.isNumber)) }
            let ticks = root.flatMap { property($0, "Ticks") }.flatMap { Int64($0.filter(\.isNumber)) }
            return Statement(sql: statement.text.isEmpty ? nil : statement.text, elapsedMs: statement.executionTime, ticks: ticks, rowsReturned: returned,
                             rowsChanged: changed, steps: steps)
        }
        let file = File(sqliteVersion: SQLiteLibrary.version, isActual: plan.isActual, statements: statements)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(file)) ?? Data("{\"sqlitePlan\": 1, \"statements\": []}".utf8)
    }

    /// A plan read from its JSON; throws a sentence for JSON that isn't a SQLite plan.
    static func plan(fromJSON data: Data) throws -> RelationalPlan {
        guard let file = try? JSONDecoder().decode(File.self, from: data) else {
            throw SQLitePlanError("This JSON isn’t a SQLite plan PuggleDB saved.")
        }
        let isActual = file.isActual ?? false
        var tables: [String: String] = [:]
        let statements = file.statements.map { statement in
            SQLiteMeasuredStatement(sql: statement.sql ?? "", steps: statement.steps.map { step in
                if let name = step.name, let table = step.table, name != table { tables[name] = table }
                return SQLiteScanStep(id: step.id, parent: step.parent ?? 0, detail: step.detail, name: step.name, loops: step.loops,
                                      rowsVisited: step.rowsVisited, estimatedRows: step.estimatedRows, cycles: step.ticks)
            }, ran: isActual, cycles: statement.ticks, elapsed: statement.elapsedMs.map { .microseconds(Int64(($0 * 1000).rounded())) },
               rowsReturned: statement.rowsReturned, rowsChanged: statement.rowsChanged)
        }
        var plan = SQLiteExplain.plan(statements, isActual: isActual, indexTables: tables)
        plan.source = String(decoding: data, as: UTF8.self)
        return plan
    }

    private static func property(_ node: RelationalPlanNode, _ name: String) -> String? {
        node.properties.first { $0.name == name }?.value
    }

    // MARK: The tree as text

    /// The steps of EXPLAIN QUERY PLAN's tree as SQLite prints it: "QUERY PLAN", then a line for each step, "|--" or
    /// "`--" after "|  " or three spaces for each level above it. Numbers are given in order, as SQLite's would be.
    static func steps(fromTree text: String) -> [SQLiteScanStep] {
        var steps: [SQLiteScanStep] = []
        var parents: [Int] = []
        for line in text.split(whereSeparator: \.isNewline).map(String.init) {
            guard let marker = line.range(of: "|--") ?? line.range(of: "`--") else { continue }
            let depth = line.distance(from: line.startIndex, to: marker.lowerBound) / 3
            var detail = String(line[marker.upperBound...]).trimmingCharacters(in: .whitespaces)
            // What SQLite's tools add after a step's words when they count ("(cycles=… loops=… rows=…)") is left out.
            if let counts = detail.range(of: #" \((?:cycles|loops|rows)=[^)]*\)$"#, options: .regularExpression) { detail.removeSubrange(counts) }
            let id = steps.count + 1
            parents = Array(parents.prefix(depth))
            steps.append(SQLiteScanStep(id: id, parent: parents.last ?? 0, detail: detail))
            parents.append(id)
        }
        return steps
    }

    /// A plan as SQLite prints EXPLAIN QUERY PLAN's tree, each statement's under its text when there are several; an
    /// actual plan's loops with what they counted.
    static func tree(of plan: RelationalPlan) -> String {
        var lines: [String] = []
        for statement in plan.statements {
            if plan.statements.count > 1 {
                if !lines.isEmpty { lines.append("") }
                lines.append("-- " + statement.text.split(whereSeparator: \.isNewline).joined(separator: " "))
            }
            guard let root = statement.root else { continue }
            var head = "QUERY PLAN"
            if plan.isActual, let time = statement.executionTime { head += String(format: " (%.3f ms)", time) }
            lines.append(head)
            func visit(_ nodes: [RelationalPlanNode], prefix: String) {
                for (index, node) in nodes.enumerated() {
                    let last = index == nodes.count - 1
                    var line = prefix + (last ? "`--" : "|--") + node.operation
                    if plan.isActual, let loops = node.actualExecutions {
                        let visited = node.properties.first { $0.name == "Rows visited" }?.value ?? ""
                        line += " (loops=\(Int64(loops))" + (visited.isEmpty ? "" : " rows=" + visited.filter(\.isNumber)) + ")"
                    }
                    lines.append(line)
                    visit(node.children, prefix: prefix + (last ? "   " : "|  "))
                }
            }
            visit(root.children, prefix: "")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
