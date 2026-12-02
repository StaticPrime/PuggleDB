import Foundation

/// Reads the traditional EXPLAIN (a row per table: `id`, `select_type`, `table`, `partitions`, `type`, `possible_keys`,
/// `key`, `key_len`, `ref`, `rows`, `filtered`, `Extra`) into a plan, so a plain EXPLAIN run in a console opens as one
/// too. Each `id` is a query block whose tables, in their order, are a left-deep tree of nested loop joins; a derived
/// table (`<derived2>`) or materialized subquery (`<subquery2>`) is materialized from its block, a UNION (`<union1,2>`)
/// gathers its blocks, and the other subqueries hang from the first block. It has no costs, only rows; its warnings come
/// from `type` and `Extra` (full scans, filesorts, temporary tables, join buffers).
enum MySQLPlanTable {
    /// The columns the traditional EXPLAIN has, in lower case.
    static let columnNames = ["id", "select_type", "table", "partitions", "type", "possible_keys", "key", "key_len", "ref", "rows", "filtered", "extra"]

    /// Whether a result is the traditional EXPLAIN: it has the columns `id`, `select_type`, `table`, `type` and `Extra`.
    static func isTable(_ columns: [String]) -> Bool {
        let names = Set(columns.map { $0.lowercased() })
        return ["id", "select_type", "table", "type", "extra"].allSatisfy(names.contains)
    }

    /// One row of the table, by column.
    private struct Row {
        var values: [String: String]

        subscript(_ name: String) -> String? {
            values[name].flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    /// The plan the table says, as one statement. Throws a sentence when it has no rows.
    static func plan(columns: [String], rows: [RelationalRow], statement: String = "") throws -> RelationalPlan {
        let names = columns.map { $0.lowercased() }
        let table = rows.map { row in
            Row(values: Dictionary(names.enumerated().compactMap { index, name in index < row.count ? row[index].map { (name, $0) } : nil },
                                   uniquingKeysWith: { first, _ in first }))
        }
        guard !table.isEmpty else { throw MySQLPlanError("The EXPLAIN has no rows, so there’s no plan in it.") }
        var order: [String] = []
        var blocks: [String: [Row]] = [:]
        var unions: [Row] = []
        for row in table {
            if row["select_type"]?.uppercased() == "UNION RESULT" {
                unions.append(row)
                continue
            }
            let id = row["id"] ?? ""
            if blocks[id] == nil { order.append(id) }
            blocks[id, default: []].append(row)
        }
        var used: Set<String> = []
        func block(_ id: String) -> RelationalPlanNode? {
            guard let rows = blocks[id], used.insert(id).inserted else { return nil }
            var tables = rows.map { tableNode($0, block: block) }
            guard !tables.isEmpty else { return nil }
            var current = tables.removeFirst()
            for inner in tables {
                current = RelationalPlanNode(id: 0, operation: "Nested loop join", symbol: "nestedLoop", children: [current, inner])
            }
            let kind = rows.first?["select_type"] ?? ""
            let summary = ["SIMPLE", "PRIMARY", ""].contains(kind.uppercased()) ? [] : [RelationalPlanProperty(name: "Runs as", value: kind.lowercased())]
            return RelationalPlanNode(id: 0, operation: "Select #" + id, symbol: "select", summary: summary, properties: summary, children: [current])
        }
        func unionNode(_ row: Row) -> RelationalPlanNode {
            let name = row["table"] ?? ""
            let members = name.dropFirst("<union".count).dropLast().split(separator: ",").map(String.init)
            let children = members.compactMap(block)
            let temporary = row["extra"]?.contains("Using temporary") ?? false
            return RelationalPlanNode(id: 0, operation: temporary ? "Union with deduplication" : "Union all", symbol: "union", object: name,
                                      properties: properties(row), warnings: temporary ? [MySQLPlanSteps.temporaryTableWarning] : [], children: children)
        }
        var root: RelationalPlanNode
        if let first = order.first, unions.contains(where: { ($0["table"] ?? "").contains(first) }), let union = unions.first(where: { ($0["table"] ?? "").contains(first) }) {
            root = unionNode(union)
        } else if let first = order.first, let top = block(first) {
            root = top
        } else {
            throw MySQLPlanError("The EXPLAIN has no rows, so there’s no plan in it.")
        }
        // Blocks nothing names yet are subqueries of the first.
        for id in order where !used.contains(id) {
            if let union = unions.first(where: { ($0["table"] ?? "").hasPrefix("<union" + id + ",") }) {
                root.children.append(unionNode(union))
            } else if let node = block(id) {
                root.children.append(node)
            }
        }
        var next = 1
        root = MySQLPlanJSON.numbered(root, next: &next)
        let planStatement = RelationalPlanStatement(id: 1, text: statement, kind: "", root: root, costShare: 1)
        let source = ([columns.joined(separator: "\t")] + rows.map { $0.map { $0 ?? "NULL" }.joined(separator: "\t") }).joined(separator: "\n")
        return RelationalPlan(statements: [planStatement], isActual: false, source: source, sourceFormat: .text)
    }

    /// A table’s row as a step, with the block it’s materialized from under it.
    private static func tableNode(_ row: Row, block: (String) -> RelationalPlanNode?) -> RelationalPlanNode {
        let name = row["table"]
        let access = row["type"] ?? ""
        let extra = row["extra"] ?? ""
        let covering = extra.split(separator: ";").contains { $0.trimmingCharacters(in: .whitespaces) == "Using index" }
        let operation = access.isEmpty ? (extra.isEmpty ? "Table" : extra) : MySQLPlanJSON.accessOperation(access, covering: covering)
        let examined = MySQLPlanSteps.double(row["rows"])
        let filtered = MySQLPlanSteps.double(row["filtered"])
        var summary: [RelationalPlanProperty] = []
        if let reference = row["ref"] { summary.append(RelationalPlanProperty(name: "Lookup", value: reference)) }
        if !extra.isEmpty { summary.append(RelationalPlanProperty(name: "Extra", value: extra)) }
        var warnings: [RelationalPlanWarning] = []
        let possibleKeys = row["possible_keys"].map { $0.split(separator: ",").map(String.init) } ?? []
        if access == "ALL", MySQLPlanSteps.isBaseTable(name) { warnings.append(MySQLPlanSteps.fullScanWarning(name ?? "", possibleKeys: possibleKeys)) }
        if extra.contains("Using filesort") { warnings.append(MySQLPlanSteps.filesortWarning) }
        if extra.contains("Using temporary") { warnings.append(MySQLPlanSteps.temporaryTableWarning) }
        if let range = extra.range(of: "Using join buffer (") {
            let method = extra[range.upperBound...].prefix { $0 != ")" }
            warnings.append(MySQLPlanSteps.joinBufferWarning(name ?? "", method: method.lowercased()))
        }
        if extra.contains("Range checked for each record") { warnings.append(MySQLPlanSteps.rangeCheckedWarning(name ?? "")) }
        var children: [RelationalPlanNode] = []
        for prefix in ["<derived", "<subquery"] {
            guard let name, name.hasPrefix(prefix), name.hasSuffix(">") else { continue }
            let id = String(name.dropFirst(prefix.count).dropLast())
            if let source = block(id) {
                children.append(RelationalPlanNode(id: 0, operation: "Materialize", symbol: "materialize", warnings: [MySQLPlanSteps.temporaryTableWarning],
                                                   children: [source]))
            }
        }
        return RelationalPlanNode(id: 0, operation: operation, symbol: MySQLPlanSteps.symbol(operation, object: name), object: name, index: row["key"],
                                  summary: summary, properties: properties(row), estimatedRows: examined.map { $0 * (filtered ?? 100) / 100 },
                                  estimatedRowsRead: examined, warnings: warnings, children: children)
    }

    /// Every column of a row that has a value, in the table’s order.
    private static func properties(_ row: Row) -> [RelationalPlanProperty] {
        columnNames.compactMap { name in row[name].map { RelationalPlanProperty(name: name == "extra" ? "Extra" : name, value: $0) } }
    }
}
