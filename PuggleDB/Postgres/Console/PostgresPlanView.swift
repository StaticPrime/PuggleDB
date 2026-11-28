import AppKit
import PuggleDBKit
import SwiftUI

/// The Plan pane: how PostgreSQL runs the statement at the caret. EXPLAIN's plan as a tree of its steps, each with
/// the table it reads, the rows it expected and (with ANALYZE) the rows it found, its loops and buffers, and a bar for
/// the time it took of its own; full table scans are flagged. Planning and execution time sit on top, and the plan as
/// the server sent it is a switch away (View JSON).
struct PostgresPlanView: View {
    let model: PostgresConsoleModel
    @State private var showsJSON = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    model.explain(analyze: false)
                } label: {
                    Label("Explain", systemImage: "list.bullet.indent")
                }
                .controlSize(.small)
                .help("Plan the statement at the cursor without running it (⇧⌘E)")
                Button("Explain Analyze") { model.explain(analyze: true) }
                    .controlSize(.small)
                    .help("Run the statement and show what each step found and took (⌥⇧⌘E). A statement that changes data is rolled back.")
                if model.activity == .explaining {
                    ProgressView().controlSize(.small)
                    Button("Stop") { model.stop() }.controlSize(.small)
                }
                if let statement = model.plan?.statement, !statement.isEmpty {
                    Text(statement)
                        .font(.code(11))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.leading, 4)
                }
                Spacer(minLength: 8)
                Toggle("View JSON", isOn: $showsJSON)
                    .toggleStyle(.button)
                    .controlSize(.small)
                    .disabled(model.plan?.plan == nil)
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            Divider()
            if let state = model.plan, let error = state.error {
                EmptyStateView(symbol: "xmark.octagon", title: state.analyze ? "Explain Analyze Failed" : "Explain Failed", message: error)
            } else if let state = model.plan, let plan = state.plan {
                if showsJSON {
                    CodeEditor(text: .constant(PGValues.prettyJSON(plan.json)), isEditable: false, wraps: false)
                } else {
                    PlanTree(state: state, plan: plan)
                }
            } else {
                EmptyStateView(symbol: "point.3.connected.trianglepath.dotted", title: "Explain a Statement",
                               message: "See how PostgreSQL runs the statement at the cursor: the steps of its plan and the rows each expects. Explain Analyze runs it too, and shows what each step found and took.",
                               buttonTitle: "Explain") { model.explain(analyze: false) }
            }
        }
        .background(Theme.surface)
    }
}

/// The plan's summary, what's worth knowing about it, and its steps as a tree.
private struct PlanTree: View {
    let state: PostgresPlanState
    let plan: PGExplainPlan

    /// A step and how deep it is.
    private struct Step: Identifiable {
        let node: PGPlanNode
        let depth: Int
        var id: UUID { node.id }
    }

    /// Each step with how deep it is, depth first: the order a text plan lists them.
    private var steps: [Step] {
        var steps: [Step] = []
        func visit(_ node: PGPlanNode, _ depth: Int) {
            steps.append(Step(node: node, depth: depth))
            for child in node.children { visit(child, depth + 1) }
        }
        visit(plan.root, 0)
        return steps
    }

    /// What 100% of a bar is: the execution time with ANALYZE, else the plan's total cost.
    private var whole: Double {
        if state.analyze { return max(plan.executionTime ?? PlanText.inclusiveTime(plan.root) ?? 0, 0.000_001) }
        return max(plan.root.totalCost, 0.000_001)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    if state.analyze {
                        summary("Execution", plan.executionTime.map(PlanText.milliseconds))
                        summary("Planning", plan.planningTime.map(PlanText.milliseconds))
                        summary("Rows", plan.root.actualRows.map { PlanText.rows($0 * max(plan.root.loops ?? 1, 1)) })
                        if let hit = plan.root.sharedHitBlocks, let read = plan.root.sharedReadBlocks {
                            summary("Buffers", "\(hit.formatted()) hit · \(read.formatted()) read")
                        }
                    } else {
                        summary("Total cost", PlanText.cost(plan.root.totalCost))
                        summary("Rows (estimated)", PlanText.rows(plan.root.planRows))
                        summary("Row width", "\(plan.root.planWidth) bytes")
                    }
                }
                notes
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(steps) { step in
                        PlanStepRow(node: step.node, depth: step.depth, analyzed: state.analyze, whole: whole)
                        Divider()
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surface))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.divider))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                if !plan.triggers.isEmpty || plan.jit != nil { extras }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.canvas)
    }

    /// Rolled back, full scans, estimates far off.
    @ViewBuilder private var notes: some View {
        if state.rolledBack {
            Label("The statement changes data, so Explain Analyze ran it in a transaction that was then rolled back: nothing was changed.",
                  systemImage: "arrow.uturn.backward.circle.fill")
                .font(.db(12.5))
                .foregroundStyle(Theme.accent)
        }
        let scans = steps.map(\.node).filter(\.isFullScan)
        if !scans.isEmpty {
            let tables = Array(Set(scans.compactMap(\.relation))).sorted()
            Label(tables.isEmpty ? "The plan reads whole tables (Seq Scan)."
                  : "The plan reads every row of \(PlanText.list(tables)) (Seq Scan). On a large table, an index on the columns its filter uses could help.",
                  systemImage: "exclamationmark.triangle.fill")
                .font(.db(12.5))
                .foregroundStyle(Theme.warning)
        } else {
            Label("No step reads a whole table.", systemImage: "checkmark.circle.fill")
                .font(.db(12.5))
                .foregroundStyle(Theme.success)
        }
        let misestimated = state.analyze ? steps.filter { PlanText.misestimate($0.node) != nil }.count : 0
        if misestimated > 0 {
            Label("\(misestimated) \(misestimated == 1 ? "step" : "steps") found 10 times more or fewer rows than the planner expected: ANALYZE on the tables may give it better statistics.",
                  systemImage: "chart.bar.xaxis")
                .font(.db(12.5))
                .foregroundStyle(Theme.textSecondary)
        }
    }

    /// Triggers that fired, and compiling (JIT).
    private var extras: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(plan.triggers.enumerated()), id: \.offset) { _, trigger in
                Text("Trigger \(trigger.name)" + (trigger.relation.map { " on \($0)" } ?? "")
                     + ": \(trigger.calls.formatted()) \(trigger.calls == 1 ? "call" : "calls"), \(PlanText.milliseconds(trigger.time))")
                    .font(.db(12))
                    .foregroundStyle(Theme.textSecondary)
            }
            if let jit = plan.jit {
                Text("JIT compiled \(jit.functions.formatted()) \(jit.functions == 1 ? "function" : "functions")"
                     + (jit.totalTime.map { " in \(PlanText.milliseconds($0))" } ?? "") + ", which the execution time includes.")
                    .font(.db(12))
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private func summary(_ title: String, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value ?? "—").font(.db(17, .semibold)).monospacedDigit().foregroundStyle(Theme.textPrimary).lineLimit(1)
            Text(title).font(.db(11)).foregroundStyle(Theme.textSecondary)
        }
        .padding(10)
        .frame(minWidth: 110, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.divider))
    }
}

/// One step: its kind and what it reads on the left, indented under its parent, with its conditions under it; its
/// rows and its time (or cost) on the right.
private struct PlanStepRow: View {
    let node: PGPlanNode
    let depth: Int
    let analyzed: Bool
    let whole: Double

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            HStack(alignment: .top, spacing: 6) {
                if depth > 0 {
                    Image(systemName: "arrow.turn.down.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.top, 3)
                }
                Image(systemName: PlanText.symbol(node.nodeType))
                    .font(.system(size: 12))
                    .foregroundStyle(node.isFullScan ? Theme.warning : Theme.accent)
                    .frame(width: 16)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(node.nodeType).font(.db(12.5, .semibold)).foregroundStyle(node.isFullScan ? Theme.warning : Theme.textPrimary)
                        if let target = PlanText.target(node) {
                            Text(target).font(.code(11.5)).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                        }
                        if node.isFullScan {
                            Text("Full scan")
                                .font(.db(10, .semibold))
                                .foregroundStyle(Theme.warning)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Theme.warning.opacity(0.14)))
                        }
                    }
                    ForEach(Array(PlanText.details(node).enumerated()), id: \.offset) { _, detail in
                        (Text(detail.0 + ": ").foregroundStyle(Theme.textTertiary) + Text(detail.1).foregroundStyle(Theme.textSecondary))
                            .font(.code(11))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.leading, CGFloat(depth) * 18)
            Spacer(minLength: 8)
            rowsColumn
                .frame(width: 150, alignment: .trailing)
            timeColumn
                .frame(width: 190, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    /// Rows found (per loop, and the loops), and what the planner expected.
    private var rowsColumn: some View {
        VStack(alignment: .trailing, spacing: 2) {
            if analyzed, let actual = node.actualRows {
                HStack(spacing: 4) {
                    if let factor = PlanText.misestimate(node) {
                        Text(factor)
                            .font(.db(10, .semibold))
                            .foregroundStyle(Theme.warning)
                            .help("The planner expected \(PlanText.rows(node.planRows)) rows a loop, and found \(PlanText.rows(actual)).")
                    }
                    Text(PlanText.rowCount(actual * max(node.loops ?? 1, 1))).font(.db(12, .medium)).monospacedDigit()
                }
                Text("expected \(PlanText.rows(node.planRows * max(node.loops ?? 1, 1)))")
                    .font(.db(10.5)).monospacedDigit().foregroundStyle(Theme.textTertiary)
                if let loops = node.loops, loops > 1 {
                    Text("\(PlanText.rows(loops)) loops").font(.db(10.5)).monospacedDigit().foregroundStyle(Theme.textTertiary)
                }
            } else {
                Text(PlanText.rowCount(node.planRows)).font(.db(12, .medium)).monospacedDigit()
                Text("expected").font(.db(10.5)).foregroundStyle(Theme.textTertiary)
            }
        }
    }

    /// A bar for the step's own share: its time with ANALYZE (`exclusiveTime`), else its own cost.
    private var timeColumn: some View {
        let own = analyzed ? (node.exclusiveTime ?? 0) : PlanText.ownCost(node)
        let share = min(max(own / whole, 0), 1)
        return VStack(alignment: .leading, spacing: 3) {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.divider)
                    Capsule().fill(share >= 0.5 ? Theme.warning : Theme.accent).frame(width: max(geometry.size.width * share, share > 0 ? 3 : 0))
                }
            }
            .frame(height: 6)
            HStack(spacing: 4) {
                Text(analyzed ? PlanText.milliseconds(own) : "cost " + PlanText.cost(own)).font(.db(11.5, .medium)).monospacedDigit()
                Text("\(Int((share * 100).rounded()))%").font(.db(10.5)).monospacedDigit().foregroundStyle(Theme.textTertiary)
            }
            if analyzed, let hit = node.sharedHitBlocks, let read = node.sharedReadBlocks, hit + read > 0 {
                Text("buffers \(hit.formatted()) hit, \(read.formatted()) read").font(.db(10.5)).monospacedDigit().foregroundStyle(Theme.textTertiary)
            }
        }
        .help(analyzed ? "Time spent in this step alone, of the statement’s execution time" : "This step’s own share of the plan’s estimated cost")
    }
}

/// How the plan is worded.
enum PlanText {
    static func milliseconds(_ value: Double) -> String {
        if value >= 1000 { return String(format: "%.2f s", value / 1000) }
        if value >= 100 { return String(format: "%.0f ms", value) }
        if value >= 10 { return String(format: "%.1f ms", value) }
        if value >= 1 { return String(format: "%.2f ms", value) }
        return String(format: "%.3f ms", value)
    }

    static func rows(_ value: Double) -> String {
        value == value.rounded() || value >= 100 ? Int(value.rounded()).formatted() : String(format: "%.2f", value)
    }

    /// "1 row", "1,204 rows".
    static func rowCount(_ value: Double) -> String {
        rows(value) + (value == 1 ? " row" : " rows")
    }

    static func cost(_ value: Double) -> String {
        value >= 100 ? Int(value.rounded()).formatted() : String(format: "%.2f", value)
    }

    static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: ""
        case 1: names[0]
        default: names.dropLast().joined(separator: ", ") + " and " + (names.last ?? "")
        }
    }

    /// A step's whole time: a loop's time by its loops.
    static func inclusiveTime(_ node: PGPlanNode) -> Double? {
        node.actualTotalTime.map { $0 * max(node.loops ?? 1, 1) }
    }

    /// The cost of a step alone: its total less its children's.
    static func ownCost(_ node: PGPlanNode) -> Double {
        max(node.totalCost - node.children.map(\.totalCost).reduce(0, +), 0)
    }

    /// "×12" when a step found 10 times more or fewer rows a loop than expected (counting at least one row each way).
    static func misestimate(_ node: PGPlanNode) -> String? {
        guard let actual = node.actualRows else { return nil }
        let found = max(actual, 1)
        let expected = max(node.planRows, 1)
        let factor = max(found, expected) / min(found, expected)
        guard factor >= 10 else { return nil }
        return (found > expected ? "↑" : "↓") + "×" + (factor >= 1000 ? Int(factor).formatted() : String(Int(factor.rounded())))
    }

    /// "on orders o", "using orders_pkey on orders", "CTE recent".
    static func target(_ node: PGPlanNode) -> String? {
        var parts: [String] = []
        if let index = node.index { parts.append("using " + index) }
        if let relation = node.relation {
            parts.append("on " + relation + (node.alias.map { $0 != relation ? " " + $0 : "" } ?? ""))
        }
        if parts.isEmpty, let name = node.subplanName { parts.append(name) }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// The details worth reading under a step, and how it hangs from its parent when that says something.
    static func details(_ node: PGPlanNode) -> [(String, String)] {
        var details = node.details.filter { $0.0 != "Subplan" }
        if let relationship = node.parentRelationship, ["InitPlan", "SubPlan", "Subquery"].contains(relationship), node.subplanName == nil {
            details.insert(("Runs as", relationship), at: 0)
        } else if let name = node.subplanName, node.relation != nil || node.index != nil {
            details.insert(("Runs as", name), at: 0)
        }
        return details
    }

    static func symbol(_ type: String) -> String {
        let name = type.lowercased()
        if name.contains("seq scan") { return "tablecells" }
        if name.contains("bitmap heap") { return "square.grid.3x3" }
        if name.contains("index") { return "list.number" }
        if name.contains("join") || name.contains("nested loop") { return "arrow.triangle.merge" }
        if name.contains("sort") { return "arrow.up.arrow.down" }
        if name.contains("aggregate") || name.contains("group") || name.contains("windowagg") { return "sum" }
        if name.contains("limit") { return "line.3.horizontal.decrease" }
        if name.contains("gather") || name.contains("append") { return "arrow.triangle.branch" }
        if name.contains("hash") { return "number" }
        if name.contains("cte") || name.contains("subquery") { return "rectangle.stack" }
        if name.contains("materialize") || name.contains("memoize") { return "shippingbox" }
        if name.contains("function") { return "function" }
        if ["insert", "update", "delete", "merge"].contains(where: name.hasSuffix) { return "square.and.pencil" }
        if name.contains("result") { return "checkmark.seal" }
        return "gearshape"
    }
}
