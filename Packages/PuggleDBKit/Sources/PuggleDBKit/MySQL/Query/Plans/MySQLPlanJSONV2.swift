import Foundation

/// Reads `EXPLAIN FORMAT=JSON` in its second version (MySQL 8.3 and later, with `explain_json_format_version = 2`) into
/// a plan. The version-2 JSON is the same tree of steps `EXPLAIN FORMAT=TREE` prints, one object a step: its `operation`
/// (the tree’s words, read the same way), its `inputs`, and fields of its own (`table_name`, `alias`, `index_name`,
/// `access_type`, `condition`, `estimated_rows`, `estimated_total_cost`…, and from EXPLAIN ANALYZE `actual_rows`,
/// `actual_loops`, `actual_first_row_ms` and `actual_last_row_ms`). The top object also holds the query as the optimizer
/// rewrote it (`query`), its kind (`query_type`) and the JSON’s version (`json_schema_version`): on MySQL 8.3 and 8.4
/// beside the first step’s fields, from 9.0 with the steps under `query_plan`. Every field is kept in the step’s
/// properties.
enum MySQLPlanJSONV2 {
    /// The fields that become the node’s own numbers and names rather than plain properties.
    private static let structural: Set<String> = ["inputs", "operation"]

    /// Whether a JSON plan is this version: no `query_block`, and a step at its top (an `operation`), or under its
    /// `query_plan`.
    static func isVersion2(_ value: RelationalJSONValue) -> Bool {
        value.planMember("query_block") == nil && firstStep(of: value) != nil
    }

    /// The plan’s first step: the top object itself (MySQL 8.3 and 8.4), or its `query_plan` (9.0 and later).
    static func firstStep(of value: RelationalJSONValue) -> RelationalJSONValue? {
        if value.planMember("operation") != nil { return value }
        if let plan = value.planMember("query_plan"), plan.planIsObject, plan.planMember("operation") != nil { return plan }
        return nil
    }

    /// The plan the JSON says, as one statement.
    static func plan(from value: RelationalJSONValue, source: String, statement: String, kind: String) throws -> RelationalPlan {
        guard value.planMember("query_block") == nil, let first = firstStep(of: value) else {
            throw MySQLPlanError("This isn’t a MySQL plan: its top has no operation.")
        }
        let isActual = containsActuals(first)
        var root = node(first, isActual: isActual)
        var next = 1
        root = MySQLPlanJSON.numbered(root, next: &next)
        let rewritten = value.planMember("query")?.columnText
        let queryKind = value.planMember("query_type")?.columnText?.uppercased()
        var properties: [RelationalPlanProperty] = []
        if let rewritten { properties.append(RelationalPlanProperty(name: "Rewritten query", value: rewritten)) }
        if let version = value.planMember("json_schema_version")?.columnText { properties.append(RelationalPlanProperty(name: "JSON version", value: version)) }
        let executionTime = isActual ? MySQLPlanSteps.double(first.planMember("actual_last_row_ms")?.columnText)
            .map { $0 * max(MySQLPlanSteps.double(first.planMember("actual_loops")?.columnText) ?? 1, 1) } : nil
        let planStatement = RelationalPlanStatement(id: 1, text: statement.isEmpty ? (rewritten ?? "") : statement, kind: kind.isEmpty ? (queryKind ?? "") : kind,
                                                    root: root, estimatedCost: root.estimatedCost, costShare: 1, executionTime: executionTime,
                                                    properties: properties)
        return RelationalPlan(statements: [planStatement], isActual: isActual, source: source, sourceFormat: .json)
    }

    /// Whether any step says what happened (EXPLAIN ANALYZE’s JSON).
    private static func containsActuals(_ value: RelationalJSONValue) -> Bool {
        if value.planMember("actual_rows") != nil || value.planMember("actual_loops") != nil { return true }
        return children(of: value).contains(where: containsActuals)
    }

    /// A step’s inputs: its `inputs`, and the steps in any other list it holds.
    private static func children(of value: RelationalJSONValue) -> [RelationalJSONValue] {
        guard case .object(let members) = value else { return [] }
        var children = value.planMember("inputs")?.planItems.filter(\.planIsObject) ?? []
        for member in members where member.key != "inputs" {
            if member.value.planIsObject, member.value.planMember("operation") != nil { children.append(member.value) }
            if case .array(let items) = member.value { children += items.filter { $0.planIsObject && $0.planMember("operation") != nil } }
        }
        return children
    }

    /// A step and everything under it.
    static func node(_ value: RelationalJSONValue, isActual: Bool) -> RelationalPlanNode {
        let children = children(of: value).map { node($0, isActual: isActual) }
        let words = value.planMember("operation")?.columnText ?? ""
        let step = MySQLPlanSteps.step(words)
        func text(_ key: String) -> String? { value.planMember(key)?.columnText }
        func number(_ key: String) -> Double? { MySQLPlanSteps.double(text(key)) }
        let object = text("alias") ?? text("table_name") ?? step.object
        let index = text("index_name") ?? step.index
        var summary = step.details.map { RelationalPlanProperty(name: $0.name, value: $0.value) }
        if let condition = text("condition"), !summary.contains(where: { $0.name == "Condition" }) {
            summary.append(RelationalPlanProperty(name: "Condition", value: condition))
        }
        if value.planMember("subquery")?.planBool ?? false {
            var place = ["subquery", text("subquery_location").map { "in " + $0.replacingOccurrences(of: "_", with: " ") }].compactMap { $0 }.joined(separator: " ")
            if let dependent = value.planMember("dependent")?.planBool { place += dependent ? "; dependent" : "" }
            summary.insert(RelationalPlanProperty(name: "Runs as", value: place), at: 0)
        }
        let loops = number("actual_loops")
        var actualTime: Double?
        if let last = number("actual_last_row_ms") {
            let inputs = children.compactMap { child -> Double? in
                guard let childLast = child.properties.first(where: { $0.name == "actual_last_row_ms" }).flatMap({ Double($0.value) }) else { return nil }
                return childLast * max(child.actualExecutions ?? 1, 1)
            }.reduce(0, +)
            actualTime = max(last * max(loops ?? 1, 1) - inputs, 0)
        }
        var warnings = MySQLPlanSteps.warnings(for: MySQLPlanSteps.Step(operation: step.operation, object: object, index: index, details: step.details),
                                               children: children)
        if text("access_type") == "table", MySQLPlanSteps.isBaseTable(object), !children.contains(where: { $0.symbol == "materialize" }),
           !warnings.contains(where: { $0.kind == MySQLPlanSteps.WarningKind.fullTableScan }) {
            warnings.append(MySQLPlanSteps.fullScanWarning(object ?? ""))
        }
        let properties = [RelationalPlanProperty(name: "Step", value: words)]
            + MySQLPlanJSON.properties(of: value, leaving: structural.union(["query", "query_type", "json_schema_version"]))
        return RelationalPlanNode(id: 0, operation: step.operation.isEmpty ? (text("access_type") ?? "Step") : step.operation,
                                  symbol: MySQLPlanSteps.symbol(step.operation, object: object), object: object, index: index, summary: summary,
                                  properties: properties, estimatedRows: number("estimated_rows"), estimatedCost: number("estimated_total_cost"),
                                  actualRows: isActual ? number("actual_rows") : nil, actualExecutions: isActual ? loops : nil, actualTimeMs: actualTime,
                                  warnings: warnings, children: children)
    }
}
