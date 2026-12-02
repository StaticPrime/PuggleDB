import Foundation

/// Reads `EXPLAIN FORMAT=JSON` in its first version (MySQL’s classic one, and the default) into a plan.
///
/// Each query block is a step (“Select #1”) with its total estimated cost, holding the block’s top operation: a sort,
/// group, duplicate removal, window or buffered result around its tables; a UNION of other blocks; or its tables, which
/// MySQL lists in join order and are drawn as a left-deep tree of joins (“Nested loop join”, or “Hash join” when a table
/// uses a join buffer). A join’s rows and cost are its last table’s `rows_produced_per_join` and `prefix_cost`; a table
/// read inside a join runs once for each row before it, so its rows are per execution and its cost is its own (read and
/// evaluation). Derived tables are materialized from their own blocks, and subqueries hang from the table or block they
/// belong to, saying where they run. Every field MySQL gives is kept in the step’s properties, nested as it nests them,
/// so nothing is lost; the warnings are a full table scan, a filesort, a temporary table, a join buffer and an index
/// chosen again for each row.
enum MySQLPlanJSON {
    /// The keys that hold a query block’s top operation, in the order MySQL nests them.
    static let operationKeys = ["union_result", "ordering_operation", "grouping_operation", "duplicates_removal", "windowing", "buffer_result",
                                "nested_loop", "table", "message"]

    /// The keys that hold subqueries, and where each list’s subqueries run.
    static let subqueryKeys: [(key: String, place: String)] = [
        ("attached_subqueries", "in a condition"), ("select_list_subqueries", "in the SELECT list"), ("having_subqueries", "in HAVING"),
        ("order_by_subqueries", "in ORDER BY"), ("group_by_subqueries", "in GROUP BY"), ("optimized_away_subqueries", "optimized away"),
        ("update_value_subqueries", "in an updated value"),
    ]

    /// Whether a JSON plan is this version: its top holds a `query_block`.
    static func isVersion1(_ value: RelationalJSONValue) -> Bool {
        value.planMember("query_block")?.planIsObject ?? false
    }

    /// The plan the JSON says, as one statement.
    static func plan(from value: RelationalJSONValue, source: String, statement: String, kind: String) throws -> RelationalPlan {
        guard let block = value.planMember("query_block"), block.planIsObject else { throw MySQLPlanError("This isn’t a MySQL plan: it has no query block.") }
        var root = queryBlock(block)
        var next = 1
        root = numbered(root, next: &next)
        let cost = MySQLPlanSteps.double(block.planMember("cost_info")?.planMember("query_cost")?.columnText)
        let planStatement = RelationalPlanStatement(id: 1, text: statement, kind: kind, root: root, estimatedCost: cost ?? root.estimatedCost, costShare: 1)
        return RelationalPlan(statements: [planStatement], isActual: false, source: source, sourceFormat: .json)
    }

    /// The node and everything under it numbered depth first, from `next`.
    static func numbered(_ node: RelationalPlanNode, next: inout Int) -> RelationalPlanNode {
        var node = node
        node.id = next
        next += 1
        node.children = node.children.map { numbered($0, next: &next) }
        return node
    }

    // MARK: Query blocks

    /// A query block: its top operation and its subqueries, under a step that carries its cost.
    static func queryBlock(_ block: RelationalJSONValue, runsAs: String? = nil) -> RelationalPlanNode {
        let id = block.planMember("select_id")?.columnText ?? ""
        var children: [RelationalPlanNode] = []
        if let main = mainOperation(in: block) { children.append(main) }
        children += subqueries(in: block)
        children += otherPlans(in: block, handled: Set(operationKeys + subqueryKeys.map(\.key) + ["select_id", "cost_info"]))
        let cost = MySQLPlanSteps.double(block.planMember("cost_info")?.planMember("query_cost")?.columnText)
        var summary: [RelationalPlanProperty] = []
        if let runsAs { summary.append(RelationalPlanProperty(name: "Runs as", value: runsAs)) }
        let operation = id.isEmpty ? "Query block" : "Select #" + id
        return RelationalPlanNode(id: 0, operation: operation, symbol: "select", summary: summary,
                                  properties: summary + properties(of: block, leaving: Set(operationKeys + subqueryKeys.map(\.key))),
                                  estimatedCost: cost ?? children.first?.estimatedCost, children: children)
    }

    /// The block’s top operation: a sort, group, duplicate removal, window, buffered result, UNION, its tables, or a
    /// message saying it reads none.
    static func mainOperation(in object: RelationalJSONValue) -> RelationalPlanNode? {
        for key in operationKeys {
            guard let value = object.planMember(key) else { continue }
            switch key {
            case "union_result": return union(value)
            case "nested_loop": return nestedLoop(value.planItems)
            case "table": return table(value)
            case "message": return message(value.columnText ?? "")
            default: return wrapper(key, value)
            }
        }
        return nil
    }

    /// A sort, group, duplicate removal, window or buffered result around the operation inside it.
    static func wrapper(_ key: String, _ value: RelationalJSONValue) -> RelationalPlanNode {
        let filesort = value.planMember("using_filesort")?.planBool ?? false
        let temporary = value.planMember("using_temporary_table")?.planBool ?? false
        var operation: String
        switch key {
        case "ordering_operation": operation = filesort ? "Sort" : "Order by index"
        case "grouping_operation": operation = temporary ? "Group using temporary table" : "Group"
        case "duplicates_removal": operation = "Remove duplicates"
        case "windowing": operation = "Window"
        default: operation = "Buffer result"
        }
        var warnings: [RelationalPlanWarning] = []
        if filesort || (value.planMember("windows")?.planItems.contains { $0.planMember("using_filesort")?.planBool ?? false } ?? false) {
            warnings.append(MySQLPlanSteps.filesortWarning)
            if key == "grouping_operation" { operation += " and filesort" }
        }
        if temporary { warnings.append(MySQLPlanSteps.temporaryTableWarning) }
        var children: [RelationalPlanNode] = []
        if let inner = mainOperation(in: value) { children.append(inner) }
        children += subqueries(in: value)
        children += otherPlans(in: value, handled: Set(operationKeys + subqueryKeys.map(\.key) + ["cost_info", "windows"]))
        let sortCost = MySQLPlanSteps.double(value.planMember("cost_info")?.planMember("sort_cost")?.columnText)
        let inner = children.first?.estimatedCost
        let cost: Double? = inner.map { $0 + (sortCost ?? 0) } ?? sortCost
        var summary: [RelationalPlanProperty] = []
        if let windows = value.planMember("windows")?.planItems, !windows.isEmpty {
            let names = windows.compactMap { $0.planMember("name")?.columnText }
            if !names.isEmpty { summary.append(RelationalPlanProperty(name: "Windows", value: names.joined(separator: ", "))) }
            let functions = windows.flatMap { $0.planMember("functions")?.planItems.compactMap(\.columnText) ?? [] }
            if !functions.isEmpty { summary.append(RelationalPlanProperty(name: "Functions", value: functions.joined(separator: ", "))) }
        }
        return RelationalPlanNode(id: 0, operation: operation, symbol: MySQLPlanSteps.symbol(operation), summary: summary,
                                  properties: properties(of: value, leaving: Set(operationKeys + subqueryKeys.map(\.key))), estimatedCost: cost,
                                  operatorCost: sortCost, warnings: warnings, children: children)
    }

    /// A UNION: each of its query blocks, and the temporary table that removes duplicates, when there is one.
    static func union(_ value: RelationalJSONValue) -> RelationalPlanNode {
        let temporary = value.planMember("using_temporary_table")?.planBool ?? false
        let blocks = (value.planMember("query_specifications")?.planItems ?? []).map { specification -> RelationalPlanNode in
            let block = specification.planMember("query_block") ?? specification
            return queryBlock(block, runsAs: runsAs(specification, place: nil))
        }
        let operation = temporary ? "Union with deduplication" : "Union all"
        let cost = blocks.compactMap(\.estimatedCost).reduce(0, +)
        return RelationalPlanNode(id: 0, operation: operation, symbol: "union", object: value.planMember("table_name")?.columnText,
                                  properties: properties(of: value, leaving: ["query_specifications"]), estimatedCost: blocks.isEmpty ? nil : cost,
                                  warnings: temporary ? [MySQLPlanSteps.temporaryTableWarning] : [], children: blocks)
    }

    /// A message in place of tables: “No tables used”, “Impossible WHERE”.
    static func message(_ text: String) -> RelationalPlanNode {
        RelationalPlanNode(id: 0, operation: text, symbol: MySQLPlanSteps.symbol(text), properties: [RelationalPlanProperty(name: "Message", value: text)])
    }

    /// Subqueries a block, operation or table holds, each a query block that says where it runs.
    static func subqueries(in object: RelationalJSONValue) -> [RelationalPlanNode] {
        subqueryKeys.flatMap { key, place in
            (object.planMember(key)?.planItems ?? []).map { item in
                queryBlock(item.planMember("query_block") ?? item, runsAs: runsAs(item, place: place))
            }
        }
    }

    /// Where and how a subquery runs: “subquery in a condition; dependent, not cacheable”.
    static func runsAs(_ item: RelationalJSONValue, place: String?) -> String? {
        var words: [String] = []
        if let dependent = item.planMember("dependent")?.planBool { words.append(dependent ? "dependent" : "independent") }
        if let cacheable = item.planMember("cacheable")?.planBool { words.append(cacheable ? "cacheable" : "not cacheable") }
        let head = place.map { "subquery " + $0 }
        guard head != nil || !words.isEmpty else { return nil }
        return [head, words.isEmpty ? nil : words.joined(separator: ", ")].compactMap { $0 }.joined(separator: "; ")
    }

    /// Plans under keys this reader doesn’t know (an INSERT … SELECT’s source, a later version’s additions): each object
    /// that holds an operation, and each query block in a list.
    static func otherPlans(in object: RelationalJSONValue, handled: Set<String>) -> [RelationalPlanNode] {
        guard case .object(let members) = object else { return [] }
        var nodes: [RelationalPlanNode] = []
        for member in members where !handled.contains(member.key) {
            switch member.value {
            case .object:
                if member.value.planMember("query_block") != nil {
                    nodes.append(queryBlock(member.value.planMember("query_block")!, runsAs: member.key.replacingOccurrences(of: "_", with: " ")))
                } else if let inner = mainOperation(in: member.value) {
                    nodes.append(inner)
                }
            case .array(let items):
                for item in items where item.planMember("query_block") != nil {
                    nodes.append(queryBlock(item.planMember("query_block")!, runsAs: member.key.replacingOccurrences(of: "_", with: " ")))
                }
            default:
                break
            }
        }
        return nodes
    }

    // MARK: Tables and joins

    /// The tables of a block in join order, as a left-deep tree of joins.
    static func nestedLoop(_ items: [RelationalJSONValue]) -> RelationalPlanNode? {
        let tables = items.map { $0.planMember("table") ?? $0 }
        guard var current = tables.first.map({ table($0) }) else { return nil }
        for position in tables.indices.dropFirst() {
            let info = tables[position]
            var inner = table(info)
            let previousRows = MySQLPlanSteps.double(tables[position - 1].planMember("rows_produced_per_join")?.columnText)
            let buffer = info.planMember("using_join_buffer")?.columnText
            // A table read through a join buffer is read once; otherwise once for each row before it.
            inner = withExecutions(inner, buffer == nil ? previousRows : 1)
            let operation: String
            switch buffer?.lowercased() {
            case "hash join": operation = "Hash join"
            case "block nested loop": operation = "Block nested loop join"
            case "batched key access", "batched key access (unique)": operation = "Batched key access join"
            default: operation = "Nested loop join"
            }
            var summary: [RelationalPlanProperty] = []
            for (key, name) in [("first_match", "First match"), ("loosescan", "Loose scan"), ("start_temporary", "Starts duplicate weedout"),
                                ("end_temporary", "Ends duplicate weedout"), ("not_exists", "Not exists")] {
                if let value = info.planMember(key) { summary.append(RelationalPlanProperty(name: name, value: value.columnText ?? "")) }
            }
            let cost = MySQLPlanSteps.double(info.planMember("cost_info")?.planMember("prefix_cost")?.columnText)
            let rows = MySQLPlanSteps.double(info.planMember("rows_produced_per_join")?.columnText)
            current = RelationalPlanNode(id: 0, operation: operation, symbol: MySQLPlanSteps.symbol(operation), summary: summary,
                                         properties: summary + [RelationalPlanProperty(name: "Rows produced per join", value: rows.map(MySQLPlanSteps.number) ?? ""),
                                                                RelationalPlanProperty(name: "Prefix cost", value: cost.map(MySQLPlanSteps.number) ?? "")].filter { !$0.value.isEmpty },
                                         estimatedRows: rows, estimatedCost: cost, children: [current, inner])
        }
        return current
    }

    /// A table read inside a join, run `executions` times: its rows stay per execution.
    private static func withExecutions(_ node: RelationalPlanNode, _ executions: Double?) -> RelationalPlanNode {
        var node = node
        // A changed table’s access is its only input.
        if ["update", "delete"].contains(node.symbol), node.children.count == 1 {
            node.children[0].estimatedExecutions = executions
        } else {
            node.estimatedExecutions = executions
        }
        return node
    }

    /// A table: how it’s read (scan, index lookup, range…), with its derived table’s and subqueries’ blocks under it;
    /// a changed table is an Update, Delete or Insert step over that.
    static func table(_ info: RelationalJSONValue) -> RelationalPlanNode {
        if let text = info.planMember("message")?.columnText, info.planMember("access_type") == nil { return message(text) }
        let name = info.planMember("table_name")?.columnText
        let access = info.planMember("access_type")?.columnText ?? ""
        let covering = info.planMember("using_index")?.planBool ?? false
        let operation = accessOperation(access, covering: covering)
        let examined = MySQLPlanSteps.double(info.planMember("rows_examined_per_scan")?.columnText)
        let filtered = MySQLPlanSteps.double(info.planMember("filtered")?.columnText)
        let rows = examined.map { $0 * (filtered ?? 100) / 100 }
        let costInfo = info.planMember("cost_info")
        let read = MySQLPlanSteps.double(costInfo?.planMember("read_cost")?.columnText)
        let evaluate = MySQLPlanSteps.double(costInfo?.planMember("eval_cost")?.columnText)
        let ownCost = read.map { $0 + (evaluate ?? 0) } ?? MySQLPlanSteps.double(costInfo?.planMember("prefix_cost")?.columnText)
        var summary: [RelationalPlanProperty] = []
        let keyParts = info.planMember("used_key_parts")?.planItems.compactMap(\.columnText) ?? []
        let references = info.planMember("ref")?.planItems.compactMap(\.columnText) ?? []
        if !references.isEmpty {
            let lookup = zip(keyParts + Array(repeating: "", count: max(references.count - keyParts.count, 0)), references)
                .map { $0.0.isEmpty ? $0.1 : $0.0 + "=" + $0.1 }
            summary.append(RelationalPlanProperty(name: "Lookup", value: lookup.joined(separator: ", ")))
        } else if access == "range", !keyParts.isEmpty {
            summary.append(RelationalPlanProperty(name: "Key parts", value: keyParts.joined(separator: ", ")))
        }
        if let condition = info.planMember("index_condition")?.columnText { summary.append(RelationalPlanProperty(name: "Index condition", value: condition)) }
        if let condition = info.planMember("attached_condition")?.columnText { summary.append(RelationalPlanProperty(name: "Condition", value: condition)) }
        if let filtered, filtered < 100 { summary.append(RelationalPlanProperty(name: "Filtered", value: MySQLPlanSteps.number(filtered) + "%")) }
        var warnings: [RelationalPlanWarning] = []
        let possibleKeys = info.planMember("possible_keys")?.planItems.compactMap(\.columnText) ?? []
        let isWrite = ["update", "delete", "insert", "replace"].contains { info.planMember($0)?.planBool ?? false }
        let isDerived = info.planMember("materialized_from_subquery") != nil
        if access == "ALL", MySQLPlanSteps.isBaseTable(name), !isDerived, !(info.planMember("insert")?.planBool ?? false) {
            warnings.append(MySQLPlanSteps.fullScanWarning(name ?? "", possibleKeys: possibleKeys))
        }
        if let buffer = info.planMember("using_join_buffer")?.columnText { warnings.append(MySQLPlanSteps.joinBufferWarning(name ?? "", method: buffer.lowercased())) }
        if info.planMember("range_checked_for_each_record") != nil { warnings.append(MySQLPlanSteps.rangeCheckedWarning(name ?? "")) }
        if info.planMember("using_filesort")?.planBool ?? false { warnings.append(MySQLPlanSteps.filesortWarning) }
        if info.planMember("using_temporary_table")?.planBool ?? false { warnings.append(MySQLPlanSteps.temporaryTableWarning) }
        var children: [RelationalPlanNode] = []
        if let materialized = info.planMember("materialized_from_subquery") {
            let temporary = materialized.planMember("using_temporary_table")?.planBool ?? true
            let block = queryBlock(materialized.planMember("query_block") ?? materialized, runsAs: runsAs(materialized, place: nil))
            children.append(RelationalPlanNode(id: 0, operation: "Materialize", symbol: "materialize",
                                               properties: properties(of: materialized, leaving: ["query_block"]), estimatedCost: block.estimatedCost,
                                               warnings: temporary ? [MySQLPlanSteps.temporaryTableWarning] : [], children: [block]))
        }
        children += subqueries(in: info)
        let handled: Set<String> = Set(["materialized_from_subquery"] + subqueryKeys.map(\.key))
        let node = RelationalPlanNode(id: 0, operation: operation, symbol: MySQLPlanSteps.symbol(operation, object: name), object: name,
                                      index: info.planMember("key")?.columnText, summary: summary, properties: properties(of: info, leaving: handled),
                                      estimatedRows: rows, estimatedRowsRead: examined, estimatedCost: ownCost, warnings: warnings, children: children)
        guard isWrite else { return node }
        if info.planMember("insert")?.planBool ?? false || info.planMember("replace")?.planBool ?? false {
            let word = info.planMember("replace")?.planBool ?? false ? "Replace" : "Insert"
            return RelationalPlanNode(id: 0, operation: word, symbol: "insert", object: name, properties: node.properties, estimatedCost: ownCost,
                                      children: children)
        }
        let word = info.planMember("update")?.planBool ?? false ? "Update" : "Delete"
        return RelationalPlanNode(id: 0, operation: word, symbol: word.lowercased(), object: name, estimatedRows: rows, estimatedCost: ownCost,
                                  children: [node])
    }

    /// The step a table’s access type names: “Table scan” for ALL, “Index lookup” for ref…
    static func accessOperation(_ access: String, covering: Bool) -> String {
        switch access {
        case "ALL": "Table scan"
        case "index": covering ? "Covering index scan" : "Index scan"
        case "range": covering ? "Covering index range scan" : "Index range scan"
        case "ref": covering ? "Covering index lookup" : "Index lookup"
        case "eq_ref": covering ? "Single-row covering index lookup" : "Single-row index lookup"
        case "const", "system": "Constant row lookup"
        case "ref_or_null": "Index lookup with NULLs"
        case "fulltext": "Full-text index search"
        case "index_merge": "Index merge"
        case "unique_subquery": "Single-row index lookup (subquery)"
        case "index_subquery": "Index lookup (subquery)"
        case "": "Table"
        default: access
        }
    }

    // MARK: Properties

    /// Every field of an object as properties, nested as the JSON nests them, leaving out the keys that are steps of
    /// their own (blocks are their nodes): lists of plain values joined with commas.
    static func properties(of object: RelationalJSONValue, leaving: Set<String>) -> [RelationalPlanProperty] {
        guard case .object(let members) = object else { return [] }
        var properties: [RelationalPlanProperty] = []
        for member in members where !leaving.contains(member.key) && member.key != "query_block" {
            properties.append(property(member.key, member.value))
        }
        return properties
    }

    /// One field as a property.
    private static func property(_ name: String, _ value: RelationalJSONValue) -> RelationalPlanProperty {
        switch value {
        case .object(let members):
            return RelationalPlanProperty(name: name, children: members.map { property($0.key, $0.value) })
        case .array(let items):
            if items.allSatisfy({ !$0.planIsObject && !$0.planIsArray }) {
                return RelationalPlanProperty(name: name, value: items.compactMap(\.columnText).joined(separator: ", "))
            }
            return RelationalPlanProperty(name: name, children: items.enumerated().map { property(String($0.offset + 1), $0.element) })
        default:
            return RelationalPlanProperty(name: name, value: value.columnText ?? "null")
        }
    }
}

// MARK: Reading JSON

extension RelationalJSONValue {
    /// The value of an object’s member; nil for a missing key or a value that isn’t an object.
    func planMember(_ key: String) -> RelationalJSONValue? {
        guard case .object(let members) = self else { return nil }
        return members.first { $0.key == key }?.value
    }

    /// An array’s items; empty for anything else.
    var planItems: [RelationalJSONValue] {
        if case .array(let items) = self { items } else { [] }
    }

    /// Whether it’s an object.
    var planIsObject: Bool {
        if case .object = self { true } else { false }
    }

    /// Whether it’s an array.
    var planIsArray: Bool {
        if case .array = self { true } else { false }
    }

    /// A boolean’s value, or the text `true` or `false`; nil for anything else.
    var planBool: Bool? {
        switch self {
        case .bool(let value): value
        case .string(let text): text == "true" ? true : text == "false" ? false : nil
        default: nil
        }
    }
}
