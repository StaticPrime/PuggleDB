import AppKit
import PuggleDBKit
import SwiftUI

/// A query plan as a tree of its steps, for any SQL kind (`RelationalPlan`): each step with the table it reads, the
/// rows it expected and, in an actual plan, the rows it found and how many times it ran, and a bar for its own share
/// of the time (or of the estimated cost). Full table scans are flagged, steps whose estimates were far off are
/// marked, and the statement’s summary, warnings and missing indexes sit on top. A batch with several statements has
/// a chooser for them.
///
/// It reads the plan’s fields this way: rows are per execution (`estimatedRows`, `actualRows`), with the executions
/// (`actualExecutions`, PostgreSQL’s loops) multiplying them for the totals; `actualTimeMs` is the time spent in the
/// step alone and `operatorCost` its own cost, which the bars show. A few properties are read by name: a node’s
/// “Alias” (after its table), “Subplan Name” (when it reads no table) and “Buffers” (under its time); a statement’s
/// “Summary” group (more cards on top) and “Notes” group (lines under the tree).
struct RelationalPlanView: View {
    /// The words that differ between kinds: what plans the statement, what a step’s repeated runs are called, and
    /// what the notes advise.
    struct Words {
        /// “the optimizer”, “the planner”.
        var optimizer = "the optimizer"
        /// A step’s run and its runs: “execution”/“executions”, “loop”/“loops”.
        var execution = "execution"
        var executions = "executions"
        /// The note shown when an actual plan’s statement was rolled back.
        var rolledBack = "The statement changes data, so it ran in a transaction that was then rolled back: nothing was changed."
        /// What the note on far-off estimates advises.
        var misestimateAdvice = "Updating the tables’ statistics may give it better estimates."
        /// A step the plan gives no estimate for says it expected 0 rows (SQL Server’s cursors), rather than nothing about it
        /// (MySQL’s sorts and limits).
        var countsNoEstimateAsZero = true
    }

    let plan: RelationalPlan
    /// Measured while running: the bars show time rather than cost, and the rows found.
    let analyzed: Bool
    /// The statement changed data and was rolled back.
    var rolledBack = false
    var words = Words()
    @State private var chosen = 0

    private var statement: RelationalPlanStatement? {
        plan.statements.indices.contains(chosen) ? plan.statements[chosen] : plan.statements.first
    }

    var body: some View {
        if let statement, let root = statement.root {
            RelationalPlanTree(statement: statement, root: root, analyzed: analyzed, rolledBack: rolledBack, words: words) {
                if plan.statements.count > 1 { chooser }
            }
        } else {
            VStack(spacing: 0) {
                if plan.statements.count > 1 {
                    chooser.padding(16)
                    Divider()
                }
                EmptyStateView(symbol: "point.3.connected.trianglepath.dotted", title: "No Plan",
                               message: "This statement has no plan of its own: it sets something or declares a variable, which the server does without a plan.")
            }
            .background(Theme.canvas)
        }
    }

    /// The batch’s statements, each with its share of the cost.
    private var chooser: some View {
        Picker("Statement", selection: $chosen) {
            ForEach(Array(plan.statements.enumerated()), id: \.offset) { index, statement in
                Text(RelationalPlanText.title(of: statement)).tag(index)
            }
        }
        .fixedSize()
        .help("The batch’s statements: choose one to see its plan")
    }
}

/// One statement’s summary, what’s worth knowing about it, and its steps as a tree.
private struct RelationalPlanTree<Header: View>: View {
    let statement: RelationalPlanStatement
    let root: RelationalPlanNode
    let analyzed: Bool
    let rolledBack: Bool
    let words: RelationalPlanView.Words
    @ViewBuilder let header: () -> Header

    /// A step and how deep it is.
    private struct Step: Identifiable {
        let node: RelationalPlanNode
        let depth: Int
        var id: Int { node.id }
    }

    /// Each step with how deep it is, depth first: the order a text plan lists them.
    private var steps: [Step] {
        var steps: [Step] = []
        func visit(_ node: RelationalPlanNode, _ depth: Int) {
            steps.append(Step(node: node, depth: depth))
            for child in node.children { visit(child, depth + 1) }
        }
        visit(root, 0)
        return steps
    }

    /// What 100% of a bar is: the execution time in an actual plan, else the plan’s total cost.
    private var whole: Double {
        if analyzed {
            return max(statement.executionTime ?? steps.compactMap(\.node.actualTimeMs).reduce(0, +), 0.000_001)
        }
        return max(root.estimatedCost ?? statement.estimatedCost ?? 0, 0.000_001)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header()
                // The cards scroll sideways in a narrow tab rather than widening the whole plan past it.
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        if analyzed {
                            summary("Execution", statement.executionTime.map(RelationalPlanText.milliseconds))
                            if let compile = statement.compileTime {
                                summary("Compile", RelationalPlanText.milliseconds(compile))
                            } else {
                                summary("Planning", statement.planningTime.map(RelationalPlanText.milliseconds))
                            }
                            summary("Rows", root.actualRows.map { RelationalPlanText.rows($0 * max(root.actualExecutions ?? 1, 1)) })
                        } else {
                            summary("Total cost", (statement.estimatedCost ?? root.estimatedCost).map(RelationalPlanText.cost))
                            summary("Rows (estimated)", root.estimatedRows.map(RelationalPlanText.rows))
                        }
                        if let threads = statement.degreeOfParallelism, threads > 1 {
                            summary("Threads", threads.formatted())
                        }
                        if let grant = statement.memoryGrantKB {
                            summary("Memory grant", Int64(grant * 1024).formatted(.byteCount(style: .memory)))
                        }
                        ForEach(Array(RelationalPlanText.group("Summary", in: statement.properties).enumerated()), id: \.offset) { _, card in
                            summary(card.name, card.value)
                        }
                    }
                }
                notes
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(steps) { step in
                        RelationalPlanStepRow(node: step.node, depth: step.depth, analyzed: analyzed, whole: whole, words: words)
                        Divider()
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surface))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.divider))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                let extras = RelationalPlanText.group("Notes", in: statement.properties)
                if !extras.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(extras.enumerated()), id: \.offset) { _, line in
                            Text(line.value)
                                .font(.db(12))
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.canvas)
    }

    /// Rolled back, full scans, estimates far off, then what the server flagged: warnings, missing indexes, an early
    /// end to optimizing.
    @ViewBuilder private var notes: some View {
        if rolledBack {
            Label(words.rolledBack, systemImage: "arrow.uturn.backward.circle.fill")
                .font(.db(12.5))
                .foregroundStyle(Theme.accentText)
        }
        let scans = steps.map(\.node).filter(RelationalPlanText.isFullScan)
        if !scans.isEmpty {
            let tables = Array(Set(scans.compactMap(\.object))).sorted()
            let operations = "(" + RelationalPlanText.list(Array(Set(scans.map { RelationalPlanText.baseName($0.operation) })).sorted()) + ")"
            Label(tables.isEmpty ? "The plan reads whole tables \(operations)."
                  : "The plan reads every row of \(RelationalPlanText.list(tables)) \(operations). On a large table, an index on the columns its filter uses could help.",
                  systemImage: "exclamationmark.triangle.fill")
                .font(.db(12.5))
                .foregroundStyle(Theme.warning)
        } else {
            Label("No step reads a whole table.", systemImage: "checkmark.circle.fill")
                .font(.db(12.5))
                .foregroundStyle(Theme.success)
        }
        let misestimated = analyzed ? steps.filter { RelationalPlanText.misestimate($0.node) != nil }.count : 0
        if misestimated > 0 {
            Label("\(misestimated) \(misestimated == 1 ? "step" : "steps") found 10 times more or fewer rows than \(words.optimizer) expected: \(words.misestimateAdvice)",
                  systemImage: "chart.bar.xaxis")
                .font(.db(12.5))
                .foregroundStyle(Theme.textSecondary)
        }
        ForEach(Array(statement.warnings.enumerated()), id: \.offset) { _, warning in
            Label(warning.message, systemImage: "exclamationmark.triangle.fill")
                .font(.db(12.5))
                .foregroundStyle(Theme.warning)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let reason = statement.earlyAbortReason {
            Label("The optimizer stopped looking for a better plan early (\(reason)), so this one may not be the best.", systemImage: "hourglass")
                .font(.db(12.5))
                .foregroundStyle(Theme.textSecondary)
        }
        ForEach(Array(statement.missingIndexes.enumerated()), id: \.offset) { _, index in
            RelationalMissingIndexRow(index: index)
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

/// An index the optimizer would have liked: its table, columns and expected gain, and its CREATE INDEX to copy.
private struct RelationalMissingIndexRow: View {
    let index: RelationalMissingIndex

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "lightbulb.fill").foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 3) {
                Text("An index on \(index.table) could make this statement about \(Int(index.impact.rounded()))% cheaper.")
                    .font(.db(12.5))
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if !index.createStatement.isEmpty {
                    Text(index.createStatement)
                        .font(.code(11))
                        .foregroundStyle(Theme.textSecondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if !index.createStatement.isEmpty {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(index.createStatement, forType: .string)
                }
                .controlSize(.small)
                .help("Copy the CREATE INDEX statement")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.accent.opacity(0.08)))
    }
}

/// One step: its kind and what it reads on the left, indented under its parent, with its details under it; its rows
/// and its time (or cost) on the right.
private struct RelationalPlanStepRow: View {
    let node: RelationalPlanNode
    let depth: Int
    let analyzed: Bool
    let whole: Double
    let words: RelationalPlanView.Words

    private var isFullScan: Bool { RelationalPlanText.isFullScan(node) }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            HStack(alignment: .top, spacing: 6) {
                if depth > 0 {
                    Image(systemName: "arrow.turn.down.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.top, 3)
                }
                Image(systemName: RelationalPlanText.symbol(node.operation))
                    .font(.system(size: 12))
                    .foregroundStyle(isFullScan ? Theme.warning : Theme.accent)
                    .frame(width: 16)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(node.operation).font(.db(12.5, .semibold)).foregroundStyle(isFullScan ? Theme.warning : Theme.textPrimary)
                        if let target = RelationalPlanText.target(node) {
                            Text(target).font(.code(11.5)).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                        }
                        if isFullScan {
                            Text("Full scan")
                                .font(.db(10, .semibold))
                                .foregroundStyle(Theme.warning)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Theme.warning.opacity(0.14)))
                        }
                    }
                    ForEach(Array(node.summary.enumerated()), id: \.offset) { _, detail in
                        (Text(detail.name + ": ").foregroundStyle(Theme.textTertiary) + Text(detail.value).foregroundStyle(Theme.textSecondary))
                            .font(.code(11))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(Array(node.warnings.enumerated()), id: \.offset) { _, warning in
                        Label(warning.message, systemImage: "exclamationmark.triangle.fill")
                            .font(.db(11))
                            .foregroundStyle(Theme.warning)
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

    private var executions: Double { max(node.actualExecutions ?? 1, 1) }

    /// The rows expected of one execution; nil where the kind's words leave out a step without an estimate.
    private var expected: Double? { node.estimatedRows ?? (words.countsNoEstimateAsZero ? 0 : nil) }

    /// Rows found (per execution, and the executions), and what the optimizer expected.
    private var rowsColumn: some View {
        VStack(alignment: .trailing, spacing: 2) {
            if analyzed, let actual = node.actualRows {
                HStack(spacing: 4) {
                    if let factor = RelationalPlanText.misestimate(node) {
                        Text(factor)
                            .font(.db(10, .semibold))
                            .foregroundStyle(Theme.warning)
                            .help(RelationalPlanText.capitalized(words.optimizer)
                                  + " expected \(RelationalPlanText.rows(node.estimatedRows ?? 0)) rows a \(words.execution), and found \(RelationalPlanText.rows(actual)).")
                    }
                    Text(RelationalPlanText.rowCount(actual * executions)).font(.db(12, .medium)).monospacedDigit()
                }
                if let expected {
                    Text("expected \(RelationalPlanText.rows(expected * executions))")
                        .font(.db(10.5)).monospacedDigit().foregroundStyle(Theme.textTertiary)
                }
                if let loops = node.actualExecutions, loops > 1 {
                    Text("\(RelationalPlanText.rows(loops)) \(words.executions)").font(.db(10.5)).monospacedDigit().foregroundStyle(Theme.textTertiary)
                }
            } else if let expected {
                Text(RelationalPlanText.rowCount(expected)).font(.db(12, .medium)).monospacedDigit()
                Text("expected").font(.db(10.5)).foregroundStyle(Theme.textTertiary)
            }
        }
    }

    /// A bar for the step’s own share: its time in an actual plan, else its own cost.
    private var timeColumn: some View {
        let own = analyzed ? (node.actualTimeMs ?? 0) : RelationalPlanText.ownCost(node)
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
                Text(analyzed ? RelationalPlanText.milliseconds(own) : "cost " + RelationalPlanText.cost(own)).font(.db(11.5, .medium)).monospacedDigit()
                Text("\(Int((share * 100).rounded()))%").font(.db(10.5)).monospacedDigit().foregroundStyle(Theme.textTertiary)
            }
            if analyzed, let buffers = RelationalPlanText.property("Buffers", of: node) {
                Text("buffers " + buffers).font(.db(10.5)).monospacedDigit().foregroundStyle(Theme.textTertiary)
            }
        }
        .help(analyzed ? "Time spent in this step alone, of the statement’s execution time" : "This step’s own share of the plan’s estimated cost")
    }
}

/// How plans are worded, and the plan facts the view works out.
enum RelationalPlanText {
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

    /// “1 row”, “1,204 rows”.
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

    /// The text with its first letter in capitals.
    static func capitalized(_ text: String) -> String {
        text.prefix(1).uppercased() + text.dropFirst()
    }

    /// “Statement 2: SELECT (64%)”.
    static func title(of statement: RelationalPlanStatement) -> String {
        var title = "Statement \(statement.id)"
        if !statement.kind.isEmpty { title += ": " + statement.kind }
        if let share = statement.costShare { title += " (\(Int((share * 100).rounded()))%)" }
        return title
    }

    /// A step’s own cost: what the plan says, else its subtree’s less its children’s.
    static func ownCost(_ node: RelationalPlanNode) -> Double {
        if let own = node.operatorCost { return own }
        return max((node.estimatedCost ?? 0) - node.children.compactMap(\.estimatedCost).reduce(0, +), 0)
    }

    /// A step that reads every row of a table: PostgreSQL’s Seq Scan, SQL Server’s Table Scan and Clustered Index Scan
    /// (and a nonclustered Index Scan, by its physical operator).
    static func isFullScan(_ node: RelationalPlanNode) -> Bool {
        if let physical = node.physicalOperation, ["Table Scan", "Clustered Index Scan", "Index Scan"].contains(physical) { return true }
        return ["Seq Scan", "Parallel Seq Scan", "Table Scan", "Clustered Index Scan"].contains(node.operation)
    }

    /// An operator’s name without “Parallel”, for naming scans.
    static func baseName(_ operation: String) -> String {
        operation.hasPrefix("Parallel ") ? String(operation.dropFirst("Parallel ".count)) : operation
    }

    /// “↑×12” when a step found 10 times more or fewer rows an execution than expected (counting at least one row each
    /// way); nil for one without an estimate.
    static func misestimate(_ node: RelationalPlanNode) -> String? {
        guard let actual = node.actualRows, let estimate = node.estimatedRows else { return nil }
        let found = max(actual, 1)
        let expected = max(estimate, 1)
        let factor = max(found, expected) / min(found, expected)
        guard factor >= 10 else { return nil }
        return (found > expected ? "↑" : "↓") + "×" + (factor >= 1000 ? Int(factor).formatted() : String(Int(factor.rounded())))
    }

    /// A node’s property by name, at its top level.
    static func property(_ name: String, of node: RelationalPlanNode) -> String? {
        node.properties.first { $0.name == name }?.value
    }

    /// The children of a statement’s property group.
    static func group(_ name: String, in properties: [RelationalPlanProperty]) -> [RelationalPlanProperty] {
        properties.first { $0.name == name }?.children ?? []
    }

    /// “on orders o”, “using orders_pkey on orders”, “InitPlan 1”.
    static func target(_ node: RelationalPlanNode) -> String? {
        var parts: [String] = []
        if let index = node.index { parts.append("using " + index) }
        if let object = node.object {
            parts.append("on " + object + (property("Alias", of: node).map { $0 != object ? " " + $0 : "" } ?? ""))
        }
        if parts.isEmpty, let name = property("Subplan Name", of: node) { parts.append(name) }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// An SF Symbol for an operator, from its name: PostgreSQL’s node types and SQL Server’s operators.
    static func symbol(_ operation: String) -> String {
        let name = operation.lowercased()
        if name.contains("table scan") { return "tablecells" }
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
        if name.contains("lookup") { return "list.number" }
        if name.contains("parallelism") || name.contains("concatenation") { return "arrow.triangle.branch" }
        if name == "top" || name.hasPrefix("top ") || name.contains("filter") { return "line.3.horizontal.decrease" }
        if name.contains("spool") { return "shippingbox" }
        return "gearshape"
    }
}
