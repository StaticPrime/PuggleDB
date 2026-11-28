import Foundation

/// Reads `EXPLAIN (FORMAT JSON …)` output into a plan, and writes the EXPLAIN statement.
enum PGExplainReader {
    static func explainSQL(for statement: String, analyze: Bool, buffers: Bool, verbose: Bool) -> String {
        var options = ["FORMAT JSON"]
        if analyze {
            options.append("ANALYZE")
            // BUFFERS without ANALYZE came with PostgreSQL 13; with it, every version takes it.
            if buffers { options.append("BUFFERS") }
        }
        if verbose { options.append("VERBOSE") }
        return "EXPLAIN (" + options.joined(separator: ", ") + ") " + withoutFinalSemicolons(statement)
    }

    /// The statement up to its last token: without the semicolons at its end, or comments after it.
    static func withoutFinalSemicolons(_ statement: String) -> String {
        let source = PGSource(statement)
        let last = source.tokens.last { $0.kind != .comment && !source.isMark($0, ";") }
        let end = last?.end ?? 0
        return source.text(NSRange(location: 0, length: end)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func parse(json: String) throws -> PGExplainPlan {
        guard let data = json.data(using: .utf8), let value = try? JSONSerialization.jsonObject(with: data) else {
            throw DatabaseError.invalidReply(InvalidReplyError(field: "Plan"))
        }
        let top = (value as? [Any])?.first as? [String: Any] ?? value as? [String: Any]
        guard let top, let planObject = top["Plan"] as? [String: Any] else {
            throw DatabaseError.invalidReply(InvalidReplyError(field: "Plan"))
        }
        var root = node(planObject, processes: 1)
        exclusiveTimes(&root)
        let triggers = (top["Triggers"] as? [[String: Any]] ?? []).map { trigger in
            PGPlanTrigger(name: trigger["Trigger Name"] as? String ?? "", relation: trigger["Relation"] as? String,
                          time: number(trigger["Time"]) ?? 0, calls: Int(number(trigger["Calls"]) ?? 0))
        }
        var jit: PGPlanJIT?
        if let object = top["JIT"] as? [String: Any] {
            let timing = object["Timing"] as? [String: Any] ?? [:]
            // PostgreSQL 17 gives Generation's total and how much of it went to deforming; earlier ones a number.
            let generation = number(timing["Generation"]) ?? number((timing["Generation"] as? [String: Any])?["Total"])
            jit = PGPlanJIT(functions: Int(number(object["Functions"]) ?? 0), generationTime: generation,
                            inliningTime: number(timing["Inlining"]), optimizationTime: number(timing["Optimization"]),
                            emissionTime: number(timing["Emission"]), totalTime: number(timing["Total"]))
        }
        return PGExplainPlan(root: root, planningTime: number(top["Planning Time"]), executionTime: number(top["Execution Time"]), json: json,
                             triggers: triggers, jit: jit)
    }

    // MARK: Nodes

    /// A node and those under it. `processes` is how many run it at once: the workers and the leader under a Gather.
    private static func node(_ object: [String: Any], processes: Double) -> PGPlanNode {
        let type = nodeType(object)
        var childProcesses = processes
        if type == "Gather" || type == "Gather Merge" {
            let workers = number(object["Workers Launched"]) ?? number(object["Workers Planned"]) ?? 0
            childProcesses = workers + 1
        }
        let children = (object["Plans"] as? [[String: Any]] ?? []).map { node($0, processes: childProcesses) }
        var node = PGPlanNode(nodeType: type, relation: object["Relation Name"] as? String, alias: object["Alias"] as? String,
                              index: object["Index Name"] as? String, details: details(object), startupCost: number(object["Startup Cost"]) ?? 0,
                              totalCost: number(object["Total Cost"]) ?? 0, planRows: number(object["Plan Rows"]) ?? 0,
                              planWidth: Int(number(object["Plan Width"]) ?? 0), actualStartupTime: number(object["Actual Startup Time"]),
                              actualTotalTime: number(object["Actual Total Time"]), actualRows: number(object["Actual Rows"]),
                              loops: number(object["Actual Loops"]), sharedHitBlocks: number(object["Shared Hit Blocks"]).map { Int($0) },
                              sharedReadBlocks: number(object["Shared Read Blocks"]).map { Int($0) }, children: children)
        node.processes = processes
        node.parentRelationship = object["Parent Relationship"] as? String
        node.subplanName = object["Subplan Name"] as? String
        node.cteName = object["CTE Name"] as? String
        return node
    }

    /// The node's name as PostgreSQL's text plans write it: "Parallel Seq Scan", "HashAggregate", "Hash Left Join",
    /// "Finalize GroupAggregate", "Update".
    static func nodeType(_ object: [String: Any]) -> String {
        var name = object["Node Type"] as? String ?? "?"
        let strategy = object["Strategy"] as? String
        switch name {
        case "Aggregate":
            switch strategy {
            case "Sorted": name = "GroupAggregate"
            case "Hashed": name = "HashAggregate"
            case "Mixed": name = "MixedAggregate"
            default: break
            }
        case "SetOp":
            if strategy == "Hashed" { name = "HashSetOp" }
        case "ModifyTable":
            if let operation = object["Operation"] as? String { name = operation }
        case "Foreign Scan":
            if let operation = object["Operation"] as? String, operation != "Select" { name = "Foreign " + operation }
        default:
            break
        }
        if let join = object["Join Type"] as? String, join != "Inner" {
            switch name {
            case "Nested Loop": name = "Nested Loop \(join) Join"
            case "Hash Join": name = "Hash \(join) Join"
            case "Merge Join": name = "Merge \(join) Join"
            default: break
            }
        }
        if let mode = object["Partial Mode"] as? String, mode != "Simple" { name = mode + " " + name }
        if object["Parallel Aware"] as? Bool == true { name = "Parallel " + name }
        if object["Async Capable"] as? Bool == true { name = "Async " + name }
        return name
    }

    /// The details worth showing, in a steady order.
    private static func details(_ object: [String: Any]) -> [(String, String)] {
        var details: [(String, String)] = []
        var used: Set<String> = []
        func add(_ key: String, _ label: String? = nil, unit: String = "") {
            used.insert(key)
            guard let value = object[key], let text = format(value) else { return }
            // A count of nothing says nothing, but for how many workers ran and how often the heap was visited.
            if number(value) == 0, !["Workers Planned", "Workers Launched", "Heap Fetches"].contains(key) { return }
            details.append((label ?? key, text + unit))
        }
        add("Subplan Name", "Subplan")
        if object["Scan Direction"] as? String == "Backward" { add("Scan Direction") }
        used.insert("Scan Direction")
        for key in ["Index Cond", "Recheck Cond", "Rows Removed by Index Recheck", "Hash Cond", "Merge Cond", "Join Filter",
                    "Rows Removed by Join Filter", "Filter", "Rows Removed by Filter", "TID Cond", "One-Time Filter", "Run Condition",
                    "Sort Key", "Presorted Key", "Sort Method"] {
            add(key)
        }
        if let space = object["Sort Space Used"], let text = format(space) {
            details.append(("Sort Space", text + " kB" + ((object["Sort Space Type"] as? String).map { " (\($0))" } ?? "")))
        }
        used.formUnion(["Sort Space Used", "Sort Space Type"])
        for key in ["Group Key", "Hash Key", "Cache Key", "Cache Mode", "Cache Hits", "Cache Misses", "Cache Evictions", "Cache Overflows",
                    "Hash Buckets", "Original Hash Buckets", "Hash Batches", "Original Hash Batches", "Planned Partitions", "HashAgg Batches"] {
            add(key)
        }
        add("Peak Memory Usage", unit: " kB")
        add("Disk Usage", unit: " kB")
        for key in ["Heap Fetches", "Exact Heap Blocks", "Lossy Heap Blocks", "Workers Planned", "Workers Launched", "CTE Name", "Function Name",
                    "Table Function Name", "Command", "Conflict Resolution", "Conflict Arbiter Indexes", "Conflict Filter", "Tuples Inserted",
                    "Conflicting Tuples", "Schema", "Output"] {
            add(key)
        }
        for key in ["Inner Unique", "Single Copy"] where object[key] as? Bool == true {
            details.append((key, "true"))
        }
        for key in ["Shared Dirtied Blocks", "Shared Written Blocks", "Local Hit Blocks", "Local Read Blocks", "Local Dirtied Blocks",
                    "Local Written Blocks", "Temp Read Blocks", "Temp Written Blocks", "Shared I/O Read Time", "Shared I/O Write Time",
                    "Local I/O Read Time", "Local I/O Write Time", "Temp I/O Read Time", "Temp I/O Write Time", "I/O Read Time",
                    "I/O Write Time"] {
            used.insert(key)
            if let value = number(object[key]), value != 0, let text = format(value) { details.append((key, text)) }
        }
        for worker in object["Workers"] as? [[String: Any]] ?? [] {
            guard let number = worker["Worker Number"].flatMap(format) else { continue }
            var parts: [String] = []
            if let time = worker["Actual Total Time"].flatMap(format) { parts.append(time + " ms") }
            if let rows = worker["Actual Rows"].flatMap(format) { parts.append(rows + " rows") }
            if let loops = self.number(worker["Actual Loops"]), loops != 1, let text = format(loops) { parts.append(text + " loops") }
            if !parts.isEmpty { details.append(("Worker \(number)", parts.joined(separator: ", "))) }
        }
        // Whatever else a newer server says, as long as it says something.
        let shown: Set<String> = [
            "Node Type", "Strategy", "Partial Mode", "Operation", "Join Type", "Parent Relationship", "Parallel Aware", "Async Capable",
            "Relation Name", "Alias", "Index Name", "Startup Cost", "Total Cost", "Plan Rows", "Plan Width", "Actual Startup Time",
            "Actual Total Time", "Actual Rows", "Actual Loops", "Shared Hit Blocks", "Shared Read Blocks", "Plans", "Workers",
            "Inner Unique", "Single Copy", "Custom Plan Provider",
        ]
        for key in object.keys.sorted() where !shown.contains(key) && !used.contains(key) {
            switch object[key] {
            case let text as String where !text.isEmpty: details.append((key, text))
            case let flag as Bool where flag: details.append((key, "true"))
            case let list as [Any] where !list.isEmpty: if let text = format(list) { details.append((key, text)) }
            case let value as NSNumber where value.doubleValue != 0: if let text = format(value) { details.append((key, text)) }
            default: break
            }
        }
        if let provider = object["Custom Plan Provider"] as? String { details.insert(("Custom Plan Provider", provider), at: 0) }
        return details
    }

    private static func format(_ value: Any) -> String? {
        switch value {
        case let text as String: return text
        case let list as [Any]: return list.compactMap(format).joined(separator: ", ")
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            let double = number.doubleValue
            if double == double.rounded(), abs(double) < 1e15 { return String(Int64(double)) }
            return String(double)
        default: return nil
        }
    }

    static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }

    // MARK: Time

    /// Fills in each node's time of its own: its total (a loop's time by its loops, shared by the processes running
    /// it under a Gather) less its children's. A CTE's plan runs as its CTE Scans read it, so its time comes off
    /// those scans (shared by how long each took) rather than off the node it hangs from.
    private static func exclusiveTimes(_ root: inout PGPlanNode) {
        var cteTimes: [String: Double] = [:]
        var cteScanTimes: [String: Double] = [:]
        collect(root, cteTimes: &cteTimes, cteScanTimes: &cteScanTimes)
        assign(&root, cteTimes: cteTimes, cteScanTimes: cteScanTimes)
    }

    /// A node's whole time, nil without ANALYZE.
    static func inclusiveTime(_ node: PGPlanNode) -> Double? {
        guard let total = node.actualTotalTime else { return nil }
        let loops = node.loops ?? 1
        return total * max(1, loops / max(node.processes, 1))
    }

    private static func collect(_ node: PGPlanNode, cteTimes: inout [String: Double], cteScanTimes: inout [String: Double]) {
        if let name = node.subplanName, name.hasPrefix("CTE "), let time = inclusiveTime(node) {
            cteTimes[String(name.dropFirst(4)), default: 0] += time
        }
        if let name = node.cteName, node.nodeType.hasSuffix("CTE Scan"), let time = inclusiveTime(node) {
            cteScanTimes[name, default: 0] += time
        }
        for child in node.children { collect(child, cteTimes: &cteTimes, cteScanTimes: &cteScanTimes) }
    }

    private static func assign(_ node: inout PGPlanNode, cteTimes: [String: Double], cteScanTimes: [String: Double]) {
        for index in node.children.indices {
            assign(&node.children[index], cteTimes: cteTimes, cteScanTimes: cteScanTimes)
        }
        guard let total = inclusiveTime(node) else { return }
        var own = total
        for child in node.children where !(child.subplanName?.hasPrefix("CTE ") ?? false) {
            own -= inclusiveTime(child) ?? 0
        }
        if let name = node.cteName, node.nodeType.hasSuffix("CTE Scan"), let cteTime = cteTimes[name], let scans = cteScanTimes[name], scans > 0 {
            own -= min(cteTime * total / scans, total)
        }
        node.exclusiveTime = max(own, 0)
    }
}

/// A trigger that fired while an ANALYZEd statement ran.
public struct PGPlanTrigger: Hashable, Sendable {
    public var name: String
    public var relation: String?
    /// In ms, all its calls together.
    public var time: Double
    public var calls: Int

    public init(name: String, relation: String? = nil, time: Double, calls: Int) {
        self.name = name
        self.relation = relation
        self.time = time
        self.calls = calls
    }
}

/// Compiling the plan's expressions (JIT): how many functions, and how long each step took, in ms.
public struct PGPlanJIT: Hashable, Sendable {
    public var functions: Int
    public var generationTime: Double?
    public var inliningTime: Double?
    public var optimizationTime: Double?
    public var emissionTime: Double?
    public var totalTime: Double?

    public init(functions: Int, generationTime: Double? = nil, inliningTime: Double? = nil, optimizationTime: Double? = nil, emissionTime: Double? = nil,
                totalTime: Double? = nil) {
        self.functions = functions
        self.generationTime = generationTime
        self.inliningTime = inliningTime
        self.optimizationTime = optimizationTime
        self.emissionTime = emissionTime
        self.totalTime = totalTime
    }
}
