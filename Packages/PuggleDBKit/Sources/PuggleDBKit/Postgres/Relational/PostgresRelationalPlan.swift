import Foundation

extension PGExplainPlan {
    /// The plan as the shared layer describes it, for the shared plan view: one statement whose operators are the
    /// plan’s nodes, numbered depth first from 1.
    ///
    /// Each node’s rows are per loop (`estimatedRows`, `actualRows`) with its loops as `actualExecutions`; its own time
    /// with ANALYZE (`exclusiveTime`) is `actualTimeMs`, its own cost (its total less its children’s) `operatorCost`, and
    /// its total cost `estimatedCost`. Its `summary` is what reads well under the step (its conditions, sort keys and
    /// the like, and how a subplan runs); `properties` hold every number too, and three the shared view reads by name:
    /// “Alias”, “Subplan Name” and, with ANALYZE, “Buffers” (“12 hit, 3 read”). The statement’s properties hold a
    /// “Summary” group (Buffers with ANALYZE, else Row width) and a “Notes” group (the triggers that fired, compiling),
    /// which the shared view shows as they are.
    public var relational: RelationalPlan {
        let isActual = root.actualTotalTime != nil
        var next = 1
        let tree = Self.node(root, isActual: isActual, next: &next)
        var summary: [RelationalPlanProperty] = []
        if isActual {
            if let hit = root.sharedHitBlocks, let read = root.sharedReadBlocks {
                summary.append(RelationalPlanProperty(name: "Buffers", value: "\(hit.formatted()) hit · \(read.formatted()) read"))
            }
        } else {
            summary.append(RelationalPlanProperty(name: "Row width", value: "\(root.planWidth) bytes"))
        }
        var notes: [RelationalPlanProperty] = triggers.map { trigger in
            RelationalPlanProperty(name: "Trigger", value: "Trigger \(trigger.name)" + (trigger.relation.map { " on \($0)" } ?? "")
                                   + ": \(trigger.calls.formatted()) \(trigger.calls == 1 ? "call" : "calls"), \(Self.milliseconds(trigger.time))")
        }
        if let jit {
            notes.append(RelationalPlanProperty(name: "JIT", value: "JIT compiled \(jit.functions.formatted()) \(jit.functions == 1 ? "function" : "functions")"
                                                + (jit.totalTime.map { " in \(Self.milliseconds($0))" } ?? "") + ", which the execution time includes."))
        }
        var properties = [RelationalPlanProperty(name: "Summary", children: summary)]
        if !notes.isEmpty { properties.append(RelationalPlanProperty(name: "Notes", children: notes)) }
        let statement = RelationalPlanStatement(id: 1, kind: root.nodeType, root: tree, estimatedCost: root.totalCost, costShare: 1, planningTime: planningTime,
                                                executionTime: executionTime, properties: properties)
        return RelationalPlan(statements: [statement], isActual: isActual, source: json, sourceFormat: .json)
    }

    /// A node and its children, numbered depth first.
    private static func node(_ node: PGPlanNode, isActual: Bool, next: inout Int) -> RelationalPlanNode {
        let id = next
        next += 1
        let children = node.children.map { self.node($0, isActual: isActual, next: &next) }
        var properties: [RelationalPlanProperty] = []
        func add(_ name: String, _ value: String?) {
            if let value { properties.append(RelationalPlanProperty(name: name, value: value)) }
        }
        add("Alias", node.alias)
        add("Subplan Name", node.subplanName)
        add("Parent Relationship", node.parentRelationship)
        add("Startup Cost", number(node.startupCost))
        add("Total Cost", number(node.totalCost))
        add("Plan Rows", number(node.planRows))
        add("Plan Width", String(node.planWidth))
        add("Actual Startup Time", node.actualStartupTime.map(number))
        add("Actual Total Time", node.actualTotalTime.map(number))
        add("Actual Rows", node.actualRows.map(number))
        add("Actual Loops", node.loops.map(number))
        add("Exclusive Time", node.exclusiveTime.map(number))
        add("Shared Hit Blocks", node.sharedHitBlocks.map(String.init))
        add("Shared Read Blocks", node.sharedReadBlocks.map(String.init))
        if isActual, let hit = node.sharedHitBlocks, let read = node.sharedReadBlocks, hit + read > 0 {
            add("Buffers", "\(hit.formatted()) hit, \(read.formatted()) read")
        }
        properties += node.details.map { RelationalPlanProperty(name: $0.0, value: $0.1) }
        let ownCost = max(node.totalCost - node.children.map(\.totalCost).reduce(0, +), 0)
        return RelationalPlanNode(id: id, operation: node.nodeType, symbol: symbol(node.nodeType), object: node.relation, index: node.index,
                                  summary: summary(node).map { RelationalPlanProperty(name: $0.0, value: $0.1) }, properties: properties,
                                  estimatedRows: node.planRows, estimatedCost: node.totalCost, operatorCost: ownCost, actualRows: node.actualRows,
                                  actualExecutions: node.loops, actualTimeMs: node.exclusiveTime, actualLogicalReads: node.sharedHitBlocks.map(Double.init),
                                  isParallel: node.nodeType.hasPrefix("Parallel "), children: children)
    }

    /// The details worth reading under a step, and how it hangs from its parent when that says something.
    static func summary(_ node: PGPlanNode) -> [(String, String)] {
        var details = node.details.filter { $0.0 != "Subplan" }
        if let relationship = node.parentRelationship, ["InitPlan", "SubPlan", "Subquery"].contains(relationship), node.subplanName == nil {
            details.insert(("Runs as", relationship), at: 0)
        } else if let name = node.subplanName, node.relation != nil || node.index != nil {
            details.insert(("Runs as", name), at: 0)
        }
        return details
    }

    /// The node type as a key: “Seq Scan” → “seqScan”, “Hash Left Join” → “hashLeftJoin”.
    static func symbol(_ nodeType: String) -> String {
        let words = nodeType.split { !$0.isLetter && !$0.isNumber }
        guard let first = words.first else { return "" }
        return first.lowercased() + words.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }.joined()
    }

    /// A number as EXPLAIN writes it: whole numbers without a fraction.
    private static func number(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : String(value)
    }

    /// Milliseconds as the plan view words them: “0.420 ms”, “12.0 ms”, “1.80 s”.
    static func milliseconds(_ value: Double) -> String {
        if value >= 1000 { return String(format: "%.2f s", value / 1000) }
        if value >= 100 { return String(format: "%.0f ms", value) }
        if value >= 10 { return String(format: "%.1f ms", value) }
        if value >= 1 { return String(format: "%.2f ms", value) }
        return String(format: "%.3f ms", value)
    }
}
