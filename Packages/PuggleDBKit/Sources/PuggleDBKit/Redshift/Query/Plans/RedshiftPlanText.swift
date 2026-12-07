import Foundation

/// Redshift's EXPLAIN text read into the shared plan model.
///
/// EXPLAIN answers with one text column, one row per line:
///
/// ```
/// XN Hash Join DS_BCAST_INNER  (cost=0.14..6600286.07 rows=8798 width=84)
///   Hash Cond: ("outer".catid = "inner".catid)
///   ->  XN Seq Scan on event  (cost=0.00..87.98 rows=8798 width=35)
///   ->  XN Hash  (cost=0.11..0.11 rows=11 width=49)
///         ->  XN Seq Scan on category  (cost=0.00..0.11 rows=11 width=49)
/// ----- Tables missing statistics: event -----
/// ```
///
/// - A node line is `[->] [XN |LD ]operation [object] [DS_…]  (cost=first..total rows=n width=n)`: `XN` runs on the
///   compute nodes, `LD` on the leader node alone, and an operation starting `S3 ` without either in the Redshift
///   Spectrum layer (`XN S3 Query Scan` is where the compute nodes take Spectrum's rows). Costs
///   are relative, cumulative up the tree, and can reach 10^16 (sorts, merges and network steps add about 10^12).
/// - A node's parent is the nearest node above it whose `->` stands further left (tabs count to the next multiple of 8).
///   A line with `->` is never a top: where a copy lost its indentation, it goes under the plan's top.
/// - Other lines under a node are its details (`Hash Cond:`, `Filter:`, `Sort Key:`, `Send to leader`).
/// - `----- … -----` lines are the plan's warnings, wherever they stand.
/// - EXPLAIN VERBOSE's node dump (`{HASHJOIN :startup_cost …}`) comes before the plan, which starts at its first node line.
/// - Join nodes say how rows move between nodes (`DS_DIST_NONE`, `DS_BCAST_INNER`…), and each such word gets AWS's
///   meaning and, for the costly ones, advice; a nested loop and a hashed input larger than the other get advice too.
enum RedshiftPlanText {
    /// A node line's parts.
    struct NodeLine: Hashable {
        /// The column of its `->`, or of its first character (tabs expanded).
        var indent: Int
        var hasArrow: Bool
        /// "XN", "LD", or nil.
        var location: String?
        /// The operation and its object, as written: "Seq Scan on event", "Hash Join".
        var body: String
        /// The join's data movement: "DS_BCAST_INNER".
        var distribution: String?
        var startupCost: Double?
        var totalCost: Double?
        var rows: Double?
        var width: Double?
    }

    private static let number = #"-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?"#

    /// `[->] [XN |LD ]body [DS_…] (cost=a..b rows=n width=n)`.
    private static let nodePattern = try? NSRegularExpression(pattern:
        #"^(?:->\s*)?(?:(XN|LD)\s+)?(.*?)(?:\s+(DS_[A-Z_]+))?\s*\(cost=("# + number + #")\.\.("# + number + #")\s+rows=("# + number
            + #")\s+width=("# + number + #")\)\s*$"#)

    /// `----- text -----`: five or more hyphens on each side, or the en or em dashes some copies of the text have.
    private static let warningPattern = try? NSRegularExpression(pattern: #"^\s*[-\x{2013}\x{2014}]{5,}\s+(.*?)\s+[-\x{2013}\x{2014}]{5,}\s*$"#)

    // MARK: Lines

    /// The node a line of EXPLAIN text holds, when it holds one (its costs, rows and width are there).
    static func nodeLine(_ line: String) -> NodeLine? {
        let expanded = expandingTabs(line)
        let indent = expanded.prefix { $0 == " " }.count
        let text = String(expanded.dropFirst(indent))
        guard let pattern = nodePattern, let match = pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        func group(_ index: Int) -> String? {
            Range(match.range(at: index), in: text).map { String(text[$0]) }
        }
        let body = (group(2) ?? "").trimmingCharacters(in: .whitespaces)
        guard !body.isEmpty else { return nil }
        return NodeLine(indent: indent, hasArrow: text.hasPrefix("->"), location: group(1), body: body, distribution: group(3),
                        startupCost: group(4).flatMap(Double.init), totalCost: group(5).flatMap(Double.init), rows: group(6).flatMap(Double.init),
                        width: group(7).flatMap(Double.init))
    }

    /// A node's text as a plan view keeps it (SYS_QUERY_EXPLAIN's `plan_node`), which may be cut short before its
    /// costs: read as a node line when it is one, else its operation as written.
    static func nodeText(_ text: String) -> NodeLine {
        if let line = nodeLine(text) { return line }
        let expanded = expandingTabs(text)
        let indent = expanded.prefix { $0 == " " }.count
        var rest = Substring(expanded.dropFirst(indent))
        let hasArrow = rest.hasPrefix("->")
        if hasArrow { rest = rest.dropFirst(2).drop { $0 == " " } }
        var location: String?
        for prefix in ["XN ", "LD "] where rest.hasPrefix(prefix) {
            location = String(prefix.dropLast())
            rest = rest.dropFirst(3).drop { $0 == " " }
        }
        return NodeLine(indent: indent, hasArrow: hasArrow, location: location, body: rest.trimmingCharacters(in: .whitespaces))
    }

    /// The text of a `----- … -----` line, when the line is one.
    static func warning(_ line: String) -> String? {
        guard let pattern = warningPattern, let match = pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range(at: 1), in: line) else { return nil }
        let text = line[range].trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    /// A detail line as a property: `Hash Cond: (…)` by its name, `Send to leader` as it is.
    static func detail(_ line: String) -> RelationalPlanProperty {
        let text = line.trimmingCharacters(in: .whitespaces)
        if let colon = text.firstIndex(of: ":") {
            let name = text[..<colon]
            if !name.isEmpty, name.count <= 40, name.allSatisfy({ $0.isLetter || $0 == " " || $0 == "-" }), name.first?.isUppercase == true {
                return RelationalPlanProperty(name: String(name), value: text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces))
            }
        }
        return RelationalPlanProperty(name: text)
    }

    /// Tabs as spaces, to the next multiple of 8.
    static func expandingTabs(_ line: String) -> String {
        guard line.contains("\t") else { return line }
        var result = ""
        for character in line {
            if character == "\t" {
                result += String(repeating: " ", count: 8 - result.count % 8)
            } else {
                result.append(character)
            }
        }
        return result
    }

    // MARK: Plans

    /// The statements EXPLAIN text holds: usually one, and one more for each node line without `->` after the first.
    /// `warnings` and `properties` go to each.
    static func statements(fromLines lines: [String], sql: String, kind: String = "Estimated", firstID: Int = 1,
                           warnings extraWarnings: [RelationalPlanWarning] = [], properties: [RelationalPlanProperty] = []) -> [RelationalPlanStatement] {
        var plans: [[(line: NodeLine, details: [RelationalPlanProperty])]] = []
        var planWarnings: [[RelationalPlanWarning]] = []
        var leading: [RelationalPlanWarning] = []
        for line in lines.flatMap({ $0.components(separatedBy: "\n") }) {
            if let text = warning(line) {
                let warning = RelationalPlanWarning(kind: warningKind(text), message: text)
                if planWarnings.isEmpty { leading.append(warning) } else { planWarnings[planWarnings.count - 1].append(warning) }
                continue
            }
            if let node = nodeLine(line) {
                if plans.isEmpty || !node.hasArrow {
                    plans.append([])
                    planWarnings.append([])
                }
                plans[plans.count - 1].append((node, []))
                continue
            }
            guard !plans.isEmpty, !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let last = plans[plans.count - 1].count - 1
            plans[plans.count - 1][last].details.append(detail(line))
        }
        if !leading.isEmpty {
            if planWarnings.isEmpty { planWarnings.append([]) }
            planWarnings[0].insert(contentsOf: leading, at: 0)
        }
        if plans.isEmpty {
            guard !planWarnings.isEmpty else { return [] }
            plans.append([])
        }
        return plans.enumerated().map { index, nodes in
            let root = tree(nodes.enumerated().map { (id: $0.offset + 1, line: $0.element.line, details: $0.element.details) })
            return RelationalPlanStatement(id: firstID + index, text: index == 0 ? sql : "", kind: kind, root: root, estimatedCost: root?.estimatedCost,
                                           warnings: planWarnings[index] + extraWarnings, properties: properties)
        }
    }

    /// Node lines in order made into a tree by their indentation, with advice.
    static func tree(_ nodes: [(id: Int, line: NodeLine, details: [RelationalPlanProperty])]) -> RelationalPlanNode? {
        guard let first = nodes.first else { return nil }
        var parents: [Int: Int] = [:]
        var stack: [(indent: Int, id: Int)] = [(-1, first.id)]
        for node in nodes.dropFirst() {
            while stack.count > 1, let top = stack.last, top.indent >= node.line.indent { stack.removeLast() }
            parents[node.id] = stack.last?.id
            stack.append((node.line.indent, node.id))
        }
        return tree(nodes.map { (id: $0.id, parent: $0.id == first.id ? nil : parents[$0.id], node: node(id: $0.id, $0.line, details: $0.details)) })
    }

    /// Nodes made into a tree by their parents' IDs (a node whose parent isn't there goes under the first), with advice.
    static func tree(_ nodes: [(id: Int, parent: Int?, node: RelationalPlanNode)]) -> RelationalPlanNode? {
        guard let first = nodes.first else { return nil }
        let ids = Set(nodes.map(\.id))
        var children: [Int: [Int]] = [:]
        for item in nodes.dropFirst() {
            let parent = item.parent.flatMap { ids.contains($0) && $0 != item.id ? $0 : nil } ?? first.id
            children[parent, default: []].append(item.id)
        }
        let byID = Dictionary(nodes.map { ($0.id, $0.node) }, uniquingKeysWith: { first, _ in first })
        var visited: Set<Int> = []
        func built(_ id: Int) -> RelationalPlanNode? {
            guard visited.insert(id).inserted, var node = byID[id] else { return nil }
            node.children = (children[id] ?? []).compactMap(built)
            advise(&node)
            return node
        }
        return built(first.id)
    }

    // MARK: Nodes

    /// A node from its line and details: its operation, the object it reads, its estimates, where it runs, and how a
    /// join moves rows.
    static func node(id: Int, _ line: NodeLine, details: [RelationalPlanProperty]) -> RelationalPlanNode {
        let parts = operationParts(line.body)
        var summary: [RelationalPlanProperty] = []
        var properties: [RelationalPlanProperty] = []
        if let alias = parts.alias { summary.append(RelationalPlanProperty(name: "Alias", value: alias)) }
        let place = line.location == "XN" ? "Compute nodes" : line.location == "LD" ? "Leader node" : parts.operation.hasPrefix("S3 ") ? "Redshift Spectrum" : nil
        if let place { properties.append(RelationalPlanProperty(name: "Runs on", value: place)) }
        if let distribution = line.distribution {
            let meaning = distributionMeanings[distribution].map { distribution + ": " + $0 } ?? distribution
            summary.append(RelationalPlanProperty(name: "Distribution", value: meaning))
            properties.append(RelationalPlanProperty(name: "Distribution", value: meaning))
        }
        for detail in details {
            summary.append(detail)
            properties.append(detail)
        }
        properties += parts.properties
        if let startup = line.startupCost { properties.append(RelationalPlanProperty(name: "Startup cost", value: RedshiftPlanFormat.number(startup))) }
        if let total = line.totalCost { properties.append(RelationalPlanProperty(name: "Total cost", value: RedshiftPlanFormat.number(total))) }
        if let rows = line.rows { properties.append(RelationalPlanProperty(name: "Estimated rows", value: RedshiftPlanFormat.number(rows))) }
        if let width = line.width { properties.append(RelationalPlanProperty(name: "Estimated row width", value: RedshiftPlanFormat.number(width) + " bytes")) }
        return RelationalPlanNode(id: id, operation: parts.operation, symbol: symbol(parts.operation), object: parts.object, summary: summary,
                                  properties: properties, estimatedRows: line.rows, estimatedCost: line.totalCost)
    }

    /// An operation's name, the object it reads and its alias, and a Spectrum scan's location and format: "Seq Scan on
    /// listing b" is a Seq Scan of `listing` as `b`; `S3 Seq Scan spectrum.sales location:"s3://…" format:TEXT` reads
    /// `spectrum.sales`.
    static func operationParts(_ body: String) -> (operation: String, object: String?, alias: String?, properties: [RelationalPlanProperty]) {
        if let on = body.range(of: " on ") {
            let words = names(String(body[on.upperBound...]))
            return (String(body[..<on.lowerBound]), words.first, words.count > 1 ? words.dropFirst().joined(separator: " ") : nil, [])
        }
        if let of = body.range(of: "PartitionInfo of ") {
            return (String(body[..<of.lowerBound]) + "PartitionInfo", names(String(body[of.upperBound...])).first, nil, [])
        }
        for operation in ["S3 Seq Scan", "S3 Query Scan", "Subquery Scan", "RLS SecureScan", "LF SecureScan", "PG Query Scan"]
        where body.hasPrefix(operation + " ") {
            var words = names(String(body.dropFirst(operation.count + 1)))
            var properties: [RelationalPlanProperty] = []
            words.removeAll { word in
                for key in ["location", "format"] where word.hasPrefix(key + ":") {
                    var value = String(word.dropFirst(key.count + 1))
                    if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 { value = String(value.dropFirst().dropLast()) }
                    properties.append(RelationalPlanProperty(name: key == "location" ? "Location" : "Format", value: value))
                    return true
                }
                return false
            }
            return (operation, words.first, words.count > 1 ? words.dropFirst().joined(separator: " ") : nil, properties)
        }
        return (body, nil, nil, [])
    }

    /// The words of an object's text, a quoted name (`"*SELECT* 1"`) or a quoted value (`location:"s3://a b"`) kept
    /// whole and its quotes taken off a name.
    static func names(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quoted = false
        for character in text {
            if character == "\"" {
                quoted.toggle()
                current.append(character)
            } else if character == " ", !quoted {
                if !current.isEmpty { words.append(current) }
                current = ""
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { words.append(current) }
        return words.map { word in
            word.hasPrefix("\"") && word.hasSuffix("\"") && word.count >= 2 ? String(word.dropFirst().dropLast()) : word
        }
    }

    /// An operation's icon key: "Seq Scan" → "seqScan", "Hash Right Join" → "hashJoin", "S3 Seq Scan" → "s3Scan",
    /// "HashAggregate" → "hashAggregate".
    static func symbol(_ operation: String) -> String {
        let name = operation.lowercased()
        if name.hasPrefix("s3 seq scan") { return "s3Scan" }
        if name.hasPrefix("s3 query scan") { return "s3QueryScan" }
        if name.hasPrefix("s3 ") { return "s3Aggregate" }
        if name.hasPrefix("seq scan partitioninfo") { return "partitionInfo" }
        if name.hasPrefix("partition loop") { return "partitionLoop" }
        if name.contains("securescan") { return "secureScan" }
        if name.hasPrefix("subquery scan") { return "subqueryScan" }
        if name.hasSuffix("query scan") { return "federatedScan" }
        if name.hasPrefix("seq scan") { return "seqScan" }
        if name.hasPrefix("hash intersect") || name.hasPrefix("setop") { return "setOperation" }
        if name.hasPrefix("hash") && name.hasSuffix("join") { return "hashJoin" }
        if name.hasPrefix("merge") && name.hasSuffix("join") { return "mergeJoin" }
        if name.hasPrefix("nested loop") { return "nestedLoop" }
        if name.hasPrefix("spatial join") { return "spatialJoin" }
        let words = operation.split { !$0.isLetter && !$0.isNumber }
        guard let first = words.first else { return "operation" }
        return first.prefix(1).lowercased() + first.dropFirst() + words.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
    }

    /// AWS's words for each way a join moves rows.
    static let distributionMeanings: [String: String] = [
        "DS_DIST_NONE": "No table is redistributed: the slices join the rows they hold.",
        "DS_DIST_ALL_NONE": "No table is redistributed: the inner table is already on every node (DISTSTYLE ALL).",
        "DS_DIST_INNER": "The inner table is redistributed.",
        "DS_DIST_OUTER": "The outer table is redistributed.",
        "DS_DIST_ALL_INNER": "The whole inner table goes to a single slice, because the outer table uses DISTSTYLE ALL.",
        "DS_DIST_BOTH": "Both tables are redistributed.",
        "DS_BCAST_INNER": "A copy of the whole inner table is broadcast to every compute node.",
        "DS_DIST_ERR": "The table has no distribution style.",
    ]

    /// The plan's warning lines by what they're about.
    static func warningKind(_ text: String) -> String {
        let lower = text.lowercased()
        if lower.contains("statistics") || lower.contains("analyze") { return "statistics" }
        if lower.contains("nested loop") { return "nestedLoop" }
        return "plan"
    }

    // MARK: Advice

    /// Advice a node's own figures give: costly data movement, a nested loop (usually a join without a condition), and
    /// a hash join whose hashed input is expected to be larger than the other (Redshift hashes the smaller one, so the
    /// tables' statistics are likely out of date).
    static func advise(_ node: inout RelationalPlanNode) {
        if let distribution = node.properties.first(where: { $0.name == "Distribution" })?.value.prefix(while: { $0 != ":" }) {
            switch distribution {
            case "DS_DIST_ALL_INNER":
                node.warnings.append(RelationalPlanWarning(kind: "distribution", message: "The join runs on a single slice, because the whole inner table "
                    + "is sent to it. Review the choice of distribution strategy to distribute the inner, rather than outer, table."))
            case "DS_DIST_BOTH":
                node.warnings.append(RelationalPlanWarning(kind: "distribution", message: "Both tables are redistributed for the join, which moves a lot of "
                    + "data between nodes. Review the choice of distribution keys to collocate the join."))
            case "DS_BCAST_INNER":
                node.warnings.append(RelationalPlanWarning(kind: "distribution", message: "The whole inner table is broadcast to every compute node: fine "
                    + "for a small table, costly for a large one. Review the choice of distribution key to collocate the join."))
            case "DS_DIST_INNER":
                node.warnings.append(RelationalPlanWarning(kind: "distribution", message: "The inner table is redistributed for the join, which can cost "
                    + "a lot. A distribution key on the join columns would collocate it."))
            case "DS_DIST_ERR":
                node.warnings.append(RelationalPlanWarning(kind: "distribution", message: "A table of the join has no distribution style."))
            default:
                break
            }
        }
        if node.symbol == "nestedLoop" {
            let conditioned = node.properties.contains { ["Join Filter", "Hash Cond", "Merge Cond"].contains($0.name) }
            node.warnings.append(RelationalPlanWarning(kind: conditioned ? "nestedLoop" : "NoJoinPredicate", message: conditioned
                ? "A nested loop joins every row of one input with every row of the other, the slowest way to join."
                : "A nested loop join usually means a join condition was left out. Review the join predicates to avoid Cartesian products."))
        }
        if node.symbol == "hashJoin", node.children.count == 2, let outer = node.children[0].estimatedRows,
           let inner = (node.children[1].symbol == "hash" ? node.children[1].children.first ?? node.children[1] : node.children[1]).estimatedRows,
           inner > outer, inner > 1000 {
            node.warnings.append(RelationalPlanWarning(kind: "statistics", message: "The hashed (inner) input is expected to be larger than the outer one, "
                + "though Redshift hashes the smaller input: the tables' statistics are likely out of date. Run ANALYZE on them."))
        }
    }
}

/// Numbers and times in plans as people read them.
enum RedshiftPlanFormat {
    /// "87.98", "8798", "1.0e+12" for the very large.
    static func number(_ value: Double) -> String {
        if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
        if abs(value) >= 1e15 { return String(format: "%.3g", value) }
        return String(format: "%.2f", value)
    }

    /// Microseconds as milliseconds or seconds: "0.27 ms", "12.4 ms", "3.20 s".
    static func microseconds(_ value: Double) -> String {
        let ms = value / 1000
        if ms >= 1000 { return String(format: "%.2f s", ms / 1000) }
        if ms >= 10 { return String(format: "%.1f ms", ms) }
        return String(format: "%.2f ms", ms)
    }

    /// Bytes as people read them: "1.2 MB".
    static func bytes(_ value: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .binary)
    }
}
