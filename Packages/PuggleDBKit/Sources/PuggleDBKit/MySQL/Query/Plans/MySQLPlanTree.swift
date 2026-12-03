import Foundation

/// Reads the tree `EXPLAIN FORMAT=TREE` and `EXPLAIN ANALYZE` print into a plan: one step a line, `-> ` and its words,
/// indented four spaces deeper than the step that reads from it, then the estimates in parentheses
/// (`(cost=4.70 rows=10)`, or `(cost=0.35..1.25 rows=10)` with the first row’s cost first) and, from EXPLAIN ANALYZE, what
/// happened (`(actual time=0.052..0.084 rows=10 loops=1)`, or `(never executed)`).
///
/// MySQL’s times are milliseconds, each loop’s average, to the first row and to the last, and they include the steps
/// under it; its rows are each loop’s average too. So `actualRows` is per loop with the loops as `actualExecutions`, and
/// `actualTimeMs` is the step’s own time over every loop: its last-row time times its loops, less its inputs’.
/// `estimatedCost` is the step’s cost with everything under it, and the shared views work out its own. MySQL estimates
/// the rows of one loop, and nothing for some steps (sorts, limits, temporary tables); a step that never ran has nothing
/// to compare its estimate with, which stays among its properties.
enum MySQLPlanTree {
    /// Whether text is a plan tree: its first line starts with `-> `.
    static func isTree(_ text: String) -> Bool {
        text.drop { $0 == " " || $0 == "\n" || $0 == "\r" || $0 == "\t" }.hasPrefix("-> ")
    }

    /// One line read: its depth, words, estimates and what happened.
    struct Line {
        var depth: Int
        var description: String
        var cost: Double?
        var firstRowCost: Double?
        var rows: Double?
        var actualFirstRowMs: Double?
        var actualLastRowMs: Double?
        var actualRows: Double?
        var loops: Double?
        var neverExecuted = false
    }

    /// The plan the tree says, as one statement. Throws a sentence for text that isn’t a tree.
    static func plan(fromText text: String, statement: String = "", kind: String = "") throws -> RelationalPlan {
        let lines = Self.lines(text)
        guard !lines.isEmpty else { throw MySQLPlanError("This isn’t a MySQL plan: it has no steps.") }
        let isActual = lines.contains { $0.actualRows != nil || $0.neverExecuted }
        var next = 1
        var index = 0
        var roots: [RelationalPlanNode] = []
        while index < lines.count {
            roots.append(node(lines, at: &index, next: &next, isActual: isActual))
        }
        var root = roots[0]
        if roots.count > 1 {
            // Several top steps (a statement whose parts print one after another) hang from one.
            root = RelationalPlanNode(id: next, operation: "Statement", symbol: "select", children: roots)
        }
        let total = root.estimatedCost
        let executionTime = isActual ? root.properties.first(where: { $0.name == "Actual last row time" }).flatMap { Double($0.value) }
            .map { $0 * max(root.actualExecutions ?? 1, 1) } : nil
        let planStatement = RelationalPlanStatement(id: 1, text: statement, kind: kind, root: root, estimatedCost: total, costShare: 1,
                                                    executionTime: executionTime)
        return RelationalPlan(statements: [planStatement], isActual: isActual, source: text, sourceFormat: .text)
    }

    /// The tree’s lines, a step each; a line that doesn’t start with `-> ` continues the step before it.
    static func lines(_ text: String) -> [Line] {
        var lines: [Line] = []
        for raw in text.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let spaces = raw.prefix { $0 == " " }.count
            let body = raw.dropFirst(spaces)
            guard body.hasPrefix("->") else {
                if !lines.isEmpty { lines[lines.count - 1].description += "\n" + body }
                continue
            }
            var line = Line(depth: spaces / 4, description: "")
            var words = String(body.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            // What happened, then the estimates, from the end of the line.
            if words.hasSuffix("(never executed)") {
                line.neverExecuted = true
                words = String(words.dropLast("(never executed)".count)).trimmingCharacters(in: .whitespaces)
            } else if let (head, inside) = trailingGroup(words, prefixes: ["actual time=", "actual rows="]) {
                read(actual: inside, into: &line)
                words = head
            }
            if let (head, inside) = trailingGroup(words, prefixes: ["cost=", "rows="]) {
                read(estimate: inside, into: &line)
                words = head
            }
            line.description = words
            lines.append(line)
        }
        return lines
    }

    /// The last `(…)` group of a line when it starts with one of the prefixes, and the line before it.
    private static func trailingGroup(_ text: String, prefixes: [String]) -> (head: String, inside: String)? {
        let (head, inside) = MySQLPlanSteps.splitTrailingParentheses(text)
        guard let inside, prefixes.contains(where: inside.hasPrefix) else { return nil }
        return (head, inside)
    }

    /// `cost=4.70 rows=10`, `cost=0.35..1.25 rows=10`.
    private static func read(estimate: String, into line: inout Line) {
        for part in estimate.split(separator: " ") {
            let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { continue }
            switch pair[0] {
            case "cost":
                let costs = pair[1].components(separatedBy: "..")
                if costs.count == 2 {
                    line.firstRowCost = Double(costs[0])
                    line.cost = Double(costs[1])
                } else {
                    line.cost = Double(pair[1])
                }
            case "rows": line.rows = MySQLPlanSteps.double(pair[1])
            default: break
            }
        }
    }

    /// `actual time=0.052..0.084 rows=10 loops=1`, `actual rows=10 loops=1`.
    private static func read(actual: String, into line: inout Line) {
        for part in actual.dropFirst("actual ".count).split(separator: " ") {
            let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { continue }
            switch pair[0] {
            case "time":
                let times = pair[1].components(separatedBy: "..")
                line.actualFirstRowMs = Double(times[0])
                line.actualLastRowMs = Double(times.count == 2 ? times[1] : times[0])
            case "rows": line.actualRows = MySQLPlanSteps.double(pair[1])
            case "loops": line.loops = MySQLPlanSteps.double(pair[1])
            default: break
            }
        }
    }

    /// The node for the line at `index` with every deeper line after it as its inputs, numbered depth first.
    private static func node(_ lines: [Line], at index: inout Int, next: inout Int, isActual: Bool) -> RelationalPlanNode {
        let line = lines[index]
        let id = next
        next += 1
        index += 1
        var children: [RelationalPlanNode] = []
        while index < lines.count, lines[index].depth > line.depth {
            children.append(node(lines, at: &index, next: &next, isActual: isActual))
        }
        return makeNode(line, id: id, children: children, isActual: isActual)
    }

    /// A node for a line and its inputs.
    static func makeNode(_ line: Line, id: Int, children: [RelationalPlanNode], isActual: Bool) -> RelationalPlanNode {
        let step = MySQLPlanSteps.step(line.description)
        var properties: [RelationalPlanProperty] = [RelationalPlanProperty(name: "Step", value: line.description)]
        func add(_ name: String, _ value: Double?) {
            if let value { properties.append(RelationalPlanProperty(name: name, value: MySQLPlanSteps.number(value))) }
        }
        add("Estimated cost", line.cost)
        add("Estimated first row cost", line.firstRowCost)
        add("Estimated rows", line.rows)
        add("Actual first row time", line.actualFirstRowMs)
        add("Actual last row time", line.actualLastRowMs)
        add("Actual rows", line.actualRows)
        add("Loops", line.loops)
        if line.neverExecuted { properties.append(RelationalPlanProperty(name: "Never executed", value: "Yes")) }
        properties += step.details.map { RelationalPlanProperty(name: $0.name, value: $0.value) }
        var actualTime: Double?
        if let last = line.actualLastRowMs {
            let total = last * max(line.loops ?? 1, 1)
            let inputs = children.compactMap { child -> Double? in
                guard let childLast = child.properties.first(where: { $0.name == "Actual last row time" }).flatMap({ Double($0.value) }) else { return nil }
                return childLast * max(child.actualExecutions ?? 1, 1)
            }.reduce(0, +)
            actualTime = max(total - inputs, 0)
        }
        return RelationalPlanNode(id: id, operation: step.operation, symbol: MySQLPlanSteps.symbol(step.operation, object: step.object), object: step.object,
                                  index: step.index, summary: step.details.map { RelationalPlanProperty(name: $0.name, value: $0.value) },
                                  properties: properties, estimatedRows: line.neverExecuted ? nil : line.rows, estimatedCost: line.cost,
                                  actualRows: isActual ? (line.actualRows ?? (line.neverExecuted ? 0 : nil)) : nil,
                                  actualExecutions: isActual ? (line.loops ?? (line.neverExecuted ? 0 : nil)) : nil, actualTimeMs: actualTime,
                                  warnings: MySQLPlanSteps.warnings(for: step, children: children), children: children)
    }
}
