import Foundation

/// Reads MariaDB’s plans into a plan: `EXPLAIN FORMAT=JSON`, estimated, and `ANALYZE FORMAT=JSON`, actual (the statement
/// ran, and each step says what happened in its `r_` fields).
///
/// MariaDB’s JSON looks like MySQL’s first version but says other things. A block’s sort is a `filesort` (with its sort
/// key) around a `temporary_table`; a table read through a join buffer sits in a `block-nl-join` that names the join;
/// derived tables and semi-join subqueries are `materialized`; a block’s subqueries are in `subqueries`; a table’s `rows`
/// are per read, with the share its condition keeps as `filtered`. MariaDB 11 adds each step’s cost and how many times a
/// table is read (`loops`). ANALYZE adds how many times each step ran (`r_loops`), the rows a table read each time
/// (`r_rows`) and the share it kept (`r_filtered`), the time spent (`r_table_time_ms` and `r_other_time_ms` for a table,
/// `r_total_time_ms` for a block or a sort), and the time spent planning (`query_optimization`). A step’s actual time is
/// its own: a block’s is what its tables and sorts don’t account for.
enum MariaDBPlanJSON {
    typealias Steps = MySQLPlanSteps

    // MARK: Telling it apart

    /// Keys only MariaDB’s plans have; MySQL’s say `using_filesort`, `using_temporary_table`, `using_join_buffer`,
    /// `materialized_from_subquery` and `attached_subqueries`, and measure nothing in JSON.
    static let markers: Set<String> = [
        "r_loops", "r_total_time_ms", "query_optimization", "filesort", "temporary_table", "block-nl-join", "materialized", "subqueries",
        "expression_cache", "read_sorted_file", "window_functions_computation", "range-checked-for-each-record", "rowid_filter", "loops",
    ]

    /// Whether a JSON plan is MariaDB’s: a query block that says anything only MariaDB says, a table’s `rows` (MySQL’s are
    /// `rows_examined_per_scan`), or a step’s `cost` as a number (MySQL’s is in `cost_info`).
    static func isMariaDB(_ value: RelationalJSONValue) -> Bool {
        guard value.planMember("query_block")?.planIsObject ?? false else { return false }
        return saysMariaDB(value)
    }

    private static func saysMariaDB(_ value: RelationalJSONValue) -> Bool {
        switch value {
        case .object(let members):
            for member in members {
                if markers.contains(member.key) { return true }
                if member.key == "cost", case .number = member.value { return true }
                if member.key == "table", member.value.planMember("rows") != nil { return true }
                if saysMariaDB(member.value) { return true }
            }
            return false
        case .array(let items):
            return items.contains(where: saysMariaDB)
        default:
            return false
        }
    }

    /// Keys only MySQL’s first JSON version has: a MySQL plan opened on a MariaDB connection still reads as MySQL’s.
    static let mySQLMarkers: Set<String> = [
        "cost_info", "rows_examined_per_scan", "rows_produced_per_join", "ordering_operation", "grouping_operation", "using_filesort",
        "using_temporary_table", "using_join_buffer", "materialized_from_subquery", "attached_subqueries", "insert",
    ]

    /// Whether a JSON plan says anything only MySQL’s say.
    static func saysMySQL(_ value: RelationalJSONValue) -> Bool {
        switch value {
        case .object(let members): members.contains { mySQLMarkers.contains($0.key) || saysMySQL($0.value) }
        case .array(let items): items.contains(where: saysMySQL)
        default: false
        }
    }

    /// Whether the plan says what happened: ANALYZE’s.
    static func isMeasured(_ value: RelationalJSONValue) -> Bool {
        value.planMember("query_optimization") != nil || contains("r_loops", in: value)
    }

    private static func contains(_ key: String, in value: RelationalJSONValue) -> Bool {
        switch value {
        case .object(let members): members.contains { $0.key == key || contains(key, in: $0.value) }
        case .array(let items): items.contains { contains(key, in: $0) }
        default: false
        }
    }

    // MARK: Reading

    /// The plan the JSON says, as one statement: actual when ANALYZE measured it, with the time spent planning and
    /// running it.
    static func plan(from value: RelationalJSONValue, source: String, statement: String, kind: String) throws -> RelationalPlan {
        guard let block = value.planMember("query_block"), block.planIsObject else { throw MySQLPlanError("This isn’t a MariaDB plan: it has no query block.") }
        let isActual = isMeasured(value)
        var root = queryBlock(block)
        var next = 1
        root = MySQLPlanJSON.numbered(root, next: &next)
        let planning = number(value.planMember("query_optimization")?.planMember("r_total_time_ms"))
        let planStatement = RelationalPlanStatement(id: 1, text: statement, kind: kind, root: root, estimatedCost: number(block.planMember("cost")) ?? root.estimatedCost,
                                                    costShare: 1, planningTime: isActual ? planning : nil, executionTime: isActual ? totalTime(root) : nil)
        return RelationalPlan(statements: [planStatement], isActual: isActual, source: source, sourceFormat: .json)
    }

    /// The keys that hold a block’s top operation, in the order MariaDB nests them.
    static let operationKeys = ["union_result", "read_sorted_file", "filesort", "window_functions_computation", "temporary_table", "duplicates_removal",
                                "nested_loop", "table", "message"]

    /// The keys that are steps of their own, left out of a step’s properties.
    static let stepKeys: Set<String> = Set(operationKeys + ["subqueries", "materialized", "query_block", "query_specifications", "block-nl-join"])

    /// A query block: its top operation and its subqueries, under a step with its cost and what ANALYZE measured.
    static func queryBlock(_ block: RelationalJSONValue, runsAs: String? = nil) -> RelationalPlanNode {
        let id = block.planMember("select_id")?.columnText ?? ""
        var children: [RelationalPlanNode] = []
        if let main = mainOperation(in: block) { children.append(main) }
        children += subqueries(in: block)
        children += otherPlans(in: block)
        var summary: [RelationalPlanProperty] = []
        if let runsAs { summary.append(RelationalPlanProperty(name: "Runs as", value: runsAs)) }
        for (key, name) in [("having_condition", "Having"), ("outer_ref_condition", "Outer reference condition"), ("const_condition", "Constant condition")] {
            if let text = block.planMember(key)?.columnText { summary.append(RelationalPlanProperty(name: name, value: text)) }
        }
        var node = RelationalPlanNode(id: 0, operation: id.isEmpty ? "Query block" : "Select #" + id, symbol: "select", summary: summary,
                                      properties: summary + MySQLPlanJSON.properties(of: block, leaving: stepKeys),
                                      estimatedCost: number(block.planMember("cost")) ?? children.first?.estimatedCost, children: children)
        node.actualExecutions = number(block.planMember("r_loops"))
        node.actualRows = children.first?.actualRows
        if let total = number(block.planMember("r_total_time_ms")) {
            node.actualTimeMs = max(total - children.map(totalTime).reduce(0, +), 0)
        }
        return node
    }

    /// The block’s top operation.
    static func mainOperation(in object: RelationalJSONValue) -> RelationalPlanNode? {
        for key in operationKeys {
            guard let value = object.planMember(key) else { continue }
            switch key {
            case "union_result": return union(value)
            case "read_sorted_file": return mainOperation(in: value)
            case "filesort": return sort(value)
            case "window_functions_computation": return window(value)
            case "temporary_table": return wrapper("Temporary table", value, warnings: [temporaryTableWarning])
            case "duplicates_removal": return duplicatesRemoval(value)
            case "nested_loop": return nestedLoop(value.planItems)
            case "table": return table(value)
            default: return MySQLPlanJSON.message(value.columnText ?? "")
            }
        }
        return nil
    }

    /// A step around the operation inside it.
    static func wrapper(_ operation: String, _ value: RelationalJSONValue, summary: [RelationalPlanProperty] = [],
                        warnings: [RelationalPlanWarning] = []) -> RelationalPlanNode {
        var children: [RelationalPlanNode] = []
        if let inner = mainOperation(in: value) { children.append(inner) }
        children += subqueries(in: value)
        return RelationalPlanNode(id: 0, operation: operation, symbol: Steps.symbol(operation), summary: summary,
                                  properties: summary + MySQLPlanJSON.properties(of: value, leaving: stepKeys), estimatedCost: children.first?.estimatedCost,
                                  warnings: warnings, children: children)
    }

    /// A filesort: its sort key, and as measured, its rows out and its own time.
    static func sort(_ value: RelationalJSONValue) -> RelationalPlanNode {
        var summary: [RelationalPlanProperty] = []
        if let key = value.planMember("sort_key")?.columnText { summary.append(RelationalPlanProperty(name: "Sort key", value: key)) }
        if let limit = value.planMember("r_limit")?.columnText { summary.append(RelationalPlanProperty(name: "Limit", value: limit)) }
        var node = wrapper("Sort", value, summary: summary, warnings: [filesortWarning])
        let loops = number(value.planMember("r_loops"))
        node.actualExecutions = loops
        node.actualRows = number(value.planMember("r_output_rows")).map { $0 / max(loops ?? 1, 1) }
        node.actualTimeMs = number(value.planMember("r_total_time_ms"))
        return node
    }

    /// Window functions: the sorts they need, over the temporary table they’re computed in.
    static func window(_ value: RelationalJSONValue) -> RelationalPlanNode {
        let keys = (value.planMember("sorts")?.planItems ?? []).compactMap { $0.planMember("filesort")?.planMember("sort_key")?.columnText }
        let summary = keys.isEmpty ? [] : [RelationalPlanProperty(name: "Sort keys", value: keys.joined(separator: "; "))]
        return wrapper("Window", value, summary: summary, warnings: keys.isEmpty ? [] : [filesortWarning])
    }

    /// Tables whose duplicate rows are removed (a semi-join’s weedout).
    static func duplicatesRemoval(_ value: RelationalJSONValue) -> RelationalPlanNode {
        let items = value.planIsArray ? value.planItems : (value.planMember("nested_loop")?.planItems ?? [value])
        let inner = nestedLoop(items)
        return RelationalPlanNode(id: 0, operation: "Remove duplicates", symbol: Steps.symbol("Remove duplicates"),
                                  properties: value.planIsArray ? [] : MySQLPlanJSON.properties(of: value, leaving: stepKeys),
                                  estimatedRows: inner?.estimatedRows, estimatedCost: inner?.estimatedCost, actualRows: inner?.actualRows,
                                  actualExecutions: inner?.actualExecutions, children: inner.map { [$0] } ?? [])
    }

    /// A UNION: each of its blocks, and the temporary table that collects them.
    static func union(_ value: RelationalJSONValue) -> RelationalPlanNode {
        let blocks = (value.planMember("query_specifications")?.planItems ?? []).map { queryBlock($0.planMember("query_block") ?? $0) }
        let all = (value.planMember("query_specifications")?.planItems ?? []).contains {
            ($0.planMember("query_block") ?? $0).planMember("operation")?.columnText?.uppercased() == "UNION ALL"
        }
        let costs = blocks.compactMap(\.estimatedCost)
        return RelationalPlanNode(id: 0, operation: all ? "Union all" : "Union", symbol: "union", object: value.planMember("table_name")?.columnText,
                                  properties: MySQLPlanJSON.properties(of: value, leaving: stepKeys), estimatedCost: costs.isEmpty ? nil : costs.reduce(0, +),
                                  actualRows: number(value.planMember("r_rows")), actualExecutions: number(value.planMember("r_loops")), children: blocks)
    }

    /// A block’s or table’s subqueries, each a block of its own (through MariaDB’s cache of their results, when it keeps one).
    static func subqueries(in object: RelationalJSONValue) -> [RelationalPlanNode] {
        (object.planMember("subqueries")?.planItems ?? []).map { item in
            if let cache = item.planMember("expression_cache") {
                var node = queryBlock(cache.planMember("query_block") ?? cache, runsAs: "subquery, its results cached")
                if let ratio = cache.planMember("r_hit_ratio")?.columnText {
                    node.summary.append(RelationalPlanProperty(name: "Cache hits", value: ratio + "%"))
                }
                node.properties += MySQLPlanJSON.properties(of: cache, leaving: stepKeys).map { RelationalPlanProperty(name: "cache " + $0.name, value: $0.value, children: $0.children) }
                return node
            }
            return queryBlock(item.planMember("query_block") ?? item, runsAs: "subquery")
        }
    }

    /// Blocks under keys this reader doesn’t know (a later version’s additions).
    static func otherPlans(in object: RelationalJSONValue) -> [RelationalPlanNode] {
        guard case .object(let members) = object else { return [] }
        var nodes: [RelationalPlanNode] = []
        for member in members where !stepKeys.contains(member.key) {
            if let block = member.value.planMember("query_block") {
                nodes.append(queryBlock(block, runsAs: member.key.replacingOccurrences(of: "_", with: " ")))
            } else {
                for item in member.value.planItems {
                    if let block = item.planMember("query_block") { nodes.append(queryBlock(block, runsAs: member.key.replacingOccurrences(of: "_", with: " "))) }
                }
            }
        }
        return nodes
    }

    // MARK: Tables and joins

    /// A block’s tables in join order, as a left-deep tree of joins: each table after the first is read once for each row
    /// before it (MariaDB 11 says how often, as `loops`), or once per join buffer.
    static func nestedLoop(_ items: [RelationalJSONValue]) -> RelationalPlanNode? {
        var current: RelationalPlanNode?
        var rowsSoFar: Double?
        var actualRowsSoFar: Double?
        var firstRuns: Double?
        for item in items {
            let buffer = item.planMember("block-nl-join")
            let checked = item.planMember("range-checked-for-each-record") ?? buffer?.planMember("range-checked-for-each-record")
            let info = buffer?.planMember("table") ?? checked?.planMember("table") ?? item.planMember("table")
            var node: RelationalPlanNode
            if let info {
                node = table(info, buffer: buffer, rangeChecked: checked != nil, executions: current == nil ? nil : (buffer == nil ? rowsSoFar : 1))
            } else if let duplicates = item.planMember("duplicates_removal") {
                node = duplicatesRemoval(duplicates)
            } else if let inner = mainOperation(in: item) {
                node = inner
            } else {
                continue
            }
            let produced = node.estimatedRows.map { $0 * (current == nil ? 1 : rowsSoFar ?? 1) }
            let actualProduced = node.actualRows.map { $0 * (node.actualExecutions ?? 1) }
            guard let left = current else {
                current = node
                rowsSoFar = produced
                actualRowsSoFar = actualProduced
                firstRuns = node.actualExecutions
                continue
            }
            let operation = joinOperation(buffer?.planMember("join_type")?.columnText)
            var summary: [RelationalPlanProperty] = []
            for (key, name) in [("first_match", "First match"), ("loose_scan", "Loose scan"), ("not_exists", "Not exists")] {
                if let value = info?.planMember(key) { summary.append(RelationalPlanProperty(name: name, value: value.columnText ?? "")) }
            }
            let costs = [left.estimatedCost, node.estimatedCost].compactMap { $0 }
            var join = RelationalPlanNode(id: 0, operation: operation, symbol: Steps.symbol(operation), summary: summary, properties: summary,
                                          estimatedRows: produced, estimatedCost: costs.isEmpty ? nil : costs.reduce(0, +), children: [left, node])
            if let actualProduced {
                join.actualExecutions = firstRuns
                join.actualRows = actualProduced / max(firstRuns ?? 1, 1)
            }
            current = join
            rowsSoFar = produced
            actualRowsSoFar = actualProduced ?? actualRowsSoFar
        }
        return current
    }

    /// The join a block-nl-join’s type names: BNL, BNLH (hashed), BKA and BKAH (batched key access).
    static func joinOperation(_ type: String?) -> String {
        switch type?.uppercased() {
        case "BNL"?: "Block nested loop join"
        case "BNLH"?: "Hash join"
        case "BKA"?: "Batched key access join"
        case "BKAH"?: "Batched key access hash join"
        default: "Nested loop join"
        }
    }

    /// A table: how it’s read, with its materialized block and subqueries under it; a changed table is an Update or
    /// Delete step over that. Measured, its rows are per read (`r_rows`, less what its condition dropped) and its time is
    /// all its reads’.
    static func table(_ info: RelationalJSONValue, buffer: RelationalJSONValue? = nil, rangeChecked: Bool = false, executions: Double? = nil) -> RelationalPlanNode {
        if let text = info.planMember("message")?.columnText, info.planMember("access_type") == nil { return MySQLPlanJSON.message(text) }
        let name = info.planMember("table_name")?.columnText
        let access = info.planMember("access_type")?.columnText ?? ""
        let operation = MySQLPlanJSON.accessOperation(access, covering: flag(info.planMember("using_index")))
        let read = number(info.planMember("rows"))
        let filtered = number(info.planMember("filtered"))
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
        if let filter = info.planMember("rowid_filter")?.planMember("range")?.planMember("key")?.columnText {
            summary.append(RelationalPlanProperty(name: "Rowid filter", value: filter))
        }
        if let condition = info.planMember("index_condition")?.columnText { summary.append(RelationalPlanProperty(name: "Index condition", value: condition)) }
        if let condition = info.planMember("attached_condition")?.columnText ?? buffer?.planMember("attached_condition")?.columnText {
            summary.append(RelationalPlanProperty(name: "Condition", value: condition))
        }
        if let filtered, filtered < 100 { summary.append(RelationalPlanProperty(name: "Filtered", value: Steps.number(filtered) + "%")) }
        let materialized = info.planMember("materialized")
        var warnings: [RelationalPlanWarning] = []
        if access == "ALL", Steps.isBaseTable(name), materialized == nil {
            warnings.append(mariaDB(Steps.fullScanWarning(name ?? "", possibleKeys: info.planMember("possible_keys")?.planItems.compactMap(\.columnText) ?? [])))
        }
        if let buffer {
            let method = joinOperation(buffer.planMember("join_type")?.columnText).lowercased().replacingOccurrences(of: " join", with: "")
            warnings.append(Steps.joinBufferWarning(name ?? "", method: method == "hash" ? "hash join" : method))
        }
        if rangeChecked { warnings.append(mariaDB(Steps.rangeCheckedWarning(name ?? ""))) }
        var children: [RelationalPlanNode] = []
        if let materialized {
            let block = queryBlock(materialized.planMember("query_block") ?? materialized,
                                   runsAs: flag(materialized.planMember("unique")) ? "subquery, materialized without duplicates" : nil)
            children.append(RelationalPlanNode(id: 0, operation: "Materialize", symbol: "materialize",
                                               properties: MySQLPlanJSON.properties(of: materialized, leaving: stepKeys), estimatedCost: block.estimatedCost,
                                               actualRows: block.actualRows, actualExecutions: block.actualExecutions, warnings: [temporaryTableWarning],
                                               children: [block]))
        }
        children += subqueries(in: info)
        let loops = number(info.planMember("r_loops"))
        let actualRead = number(info.planMember("r_rows"))
        let actualKept = number(info.planMember("r_total_filtered")) ?? number(info.planMember("r_filtered"))
        let tableTime = number(info.planMember("r_table_time_ms"))
        let otherTime = number(info.planMember("r_other_time_ms"))
        let properties = MySQLPlanJSON.properties(of: info, leaving: stepKeys)
            + (buffer.map { MySQLPlanJSON.properties(of: $0, leaving: stepKeys.union(["table"])) } ?? [])
        let node = RelationalPlanNode(id: 0, operation: operation, symbol: Steps.symbol(operation, object: name), object: name,
                                      index: info.planMember("key")?.columnText, summary: summary, properties: properties,
                                      estimatedRows: read.map { $0 * (filtered ?? 100) / 100 }, estimatedRowsRead: read,
                                      estimatedCost: number(info.planMember("cost")), estimatedExecutions: number(info.planMember("loops")) ?? executions,
                                      actualRows: actualRead.map { $0 * (actualKept ?? 100) / 100 }, actualRowsRead: actualRead, actualExecutions: loops,
                                      actualTimeMs: tableTime.map { $0 + (otherTime ?? 0) } ?? otherTime, warnings: warnings, children: children)
        guard flag(info.planMember("update")) || flag(info.planMember("delete")) else { return node }
        let word = flag(info.planMember("update")) ? "Update" : "Delete"
        return RelationalPlanNode(id: 0, operation: word, symbol: word.lowercased(), object: name, estimatedRows: node.estimatedRows,
                                  estimatedCost: node.estimatedCost, actualRows: node.actualRows, actualExecutions: node.actualExecutions, children: [node])
    }

    // MARK: Values

    /// A number in the plan: `29`, `0.35072016`.
    static func number(_ value: RelationalJSONValue?) -> Double? {
        Steps.double(value?.columnText)
    }

    /// A flag MariaDB writes as `true` or `1`.
    static func flag(_ value: RelationalJSONValue?) -> Bool {
        switch value {
        case .bool(let flag)?: flag
        case .number(let text)?: (Double(text) ?? 0) != 0
        case .string(let text)?: text == "true" || text == "1"
        default: false
        }
    }

    /// The time a step and everything under it took, as measured.
    static func totalTime(_ node: RelationalPlanNode) -> Double {
        (node.actualTimeMs ?? 0) + node.children.map(totalTime).reduce(0, +)
    }

    /// What a step does, as `MySQLExplain.description(ofSymbol:)` says it, about MariaDB.
    static func description(ofSymbol symbol: String) -> String? {
        Steps.descriptions[symbol]?.replacingOccurrences(of: "MySQL", with: "MariaDB")
    }

    /// MySQL’s sentence, about MariaDB.
    static func mariaDB(_ warning: RelationalPlanWarning) -> RelationalPlanWarning {
        RelationalPlanWarning(kind: warning.kind, message: warning.message.replacingOccurrences(of: "MySQL", with: "MariaDB"))
    }

    static let filesortWarning = mariaDB(Steps.filesortWarning)
    static let temporaryTableWarning = mariaDB(Steps.temporaryTableWarning)
}

// MARK: Asking for plans

/// How PuggleDB asks MariaDB for plans: `EXPLAIN FORMAT=JSON` for an estimated one, `ANALYZE FORMAT=JSON` for an actual
/// one (which runs the statement, inside the same transaction or savepoint MySQL’s EXPLAIN ANALYZE gets). A typed
/// `ANALYZE [FORMAT=JSON]` before a statement asks for an actual plan, as `EXPLAIN ANALYZE` does on MySQL.
enum MariaDBExplain {
    /// The request for `sql`, which throws a sentence for a statement MariaDB doesn’t explain.
    static func request(_ sql: String) throws -> MySQLExplain.Request {
        var text = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(";") { text = String(text.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        let list = MySQLBuilderTokens.List(text)
        if list.word(0) == "analyze", let second = list.word(1), !["table", "tables", "local", "no_write_to_binlog"].contains(second) {
            var position = 1
            if list.isWord(position, "format"), list.isMark(position + 1, "=") { position += 3 }
            guard let start = list.token(position) else { throw MySQLPlanError("There’s nothing to explain.") }
            var request = try request(list.source.text(NSRange(location: start.range.location, length: list.source.text.length - start.range.location)))
            request.analyze = true
            return request
        }
        do {
            return try MySQLExplain.Request(text)
        } catch let error as MySQLPlanError where error.message.hasPrefix("MySQL explains") {
            let kind = MySQLExplain.kind(of: text)
            throw MySQLPlanError("MariaDB explains SELECT, INSERT, REPLACE, UPDATE and DELETE statements, so \(kind.isEmpty ? "this statement" : kind) has no plan.")
        }
    }

    /// Reads a plan as text on a MariaDB connection: JSON with a query block as MariaDB’s, even without anything only
    /// MariaDB says (a plan without tables, or an INSERT’s), unless it says what only MySQL’s plans say (a MySQL plan opened
    /// here); anything else as `MySQLExplain.plan(fromText:)` reads it, with MariaDB in the sentence for text that isn’t a
    /// plan.
    static func plan(fromText text: String, statement: String) throws -> RelationalPlan {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"), let value = try? RelationalJSONParser.parse(trimmed), value.planMember("query_block")?.planIsObject ?? false,
           !MariaDBPlanJSON.saysMySQL(value) {
            return try MariaDBPlanJSON.plan(from: value, source: text, statement: statement, kind: MySQLExplain.kind(of: statement))
        }
        do {
            return try MySQLExplain.plan(fromText: text, statement: statement)
        } catch let error as MySQLPlanError where error.message.hasPrefix("This JSON isn’t a MySQL plan") {
            throw MySQLPlanError("This JSON isn’t a MariaDB plan: it has no query block.")
        } catch let error as MySQLPlanError where error.message.hasPrefix("This isn’t a MySQL plan") {
            throw MySQLPlanError("This isn’t a MariaDB plan: it isn’t the JSON that EXPLAIN FORMAT=JSON and ANALYZE FORMAT=JSON print, or EXPLAIN’s table.")
        }
    }

    /// The statement that makes the plan.
    static func statement(_ statement: String, analyze: Bool) -> String {
        (analyze ? "ANALYZE FORMAT=JSON " : "EXPLAIN FORMAT=JSON ") + statement
    }

    /// Whether a result is ANALYZE’s: one column named ANALYZE holding MariaDB’s JSON.
    static func isAnalyzeResult(_ result: RelationalResult) -> Bool {
        guard result.columns.count == 1, result.columns[0].name.caseInsensitiveCompare("ANALYZE") == .orderedSame,
              let text = result.rows.first?.first ?? nil else { return false }
        let head = text.prefix(65_536)
        return head.hasPrefix("{") && head.contains("\"query_block\"")
    }

    /// A sentence for a failure explaining is known for: a missing privilege. Nil for others, whose message the server’s
    /// says.
    static func problem(with message: RelationalMessage) -> String? {
        switch message.number {
        case 1142, 1143, 1227: "Explaining a statement needs the privileges running it needs: " + message.message
        default: nil
        }
    }
}
