import CoreGraphics
import Foundation
import PuggleDBKit

/// A statement's operators laid out for the diagram, reading right to left as the data flows: the statement's own node
/// on the far left, its top operator to its right, and each operator's inputs to the right of it, the first input on
/// the same row and the others stacked below, each below everything the one before it needs. Arrows run from each
/// input to the operator it feeds; several arriving at one operator meet it spread over its icon's height.
///
/// Every cell is the same size, so the layout needs no text measuring (labels are cut to fit when drawn), and only the
/// plan's shape decides it: live readings and compared colors redraw the same layout. Laying out a thousand operators
/// takes a moment's arithmetic.
nonisolated struct RelationalPlanLayout: Sendable {
    /// One node's place.
    struct Node: Sendable {
        /// The operator's ID, or `statementNodeID` for the statement's own node.
        let id: Int
        /// Its cell: the icon at the top, its labels under it.
        let frame: CGRect
        let iconFrame: CGRect
        /// The node it feeds (to its left), and its inputs (to its right), by ID.
        let parent: Int?
        let children: [Int]
        let depth: Int
    }

    /// An arrow from an input to the node it feeds.
    struct Edge: Sendable {
        /// The input's ID and the fed node's.
        let from: Int
        let to: Int
        /// The arrow's path: from the input's icon, across to the gap between the columns, up or down, and into the fed
        /// node's icon, where its head is.
        let points: [CGPoint]
    }

    /// The ID the statement's own node has (operators have their plan's IDs).
    static let statementNodeID = Int.min

    static let cellWidth: CGFloat = 156
    static let iconSize: CGFloat = 40
    static let lineHeight: CGFloat = 14
    static let gapX: CGFloat = 52
    static let gapY: CGFloat = 20
    static let margin: CGFloat = 24

    let nodes: [Node]
    let edges: [Edge]
    /// Each node's index in `nodes`, by ID.
    let index: [Int: Int]
    /// The whole diagram's size.
    let size: CGSize
    /// The label lines under each icon.
    let lines: Int
    /// The plan's shape, to tell whether another plan of the statement needs a new layout.
    let shape: [Int]

    /// The layout of a statement, with `lines` lines of labels under each icon.
    init(statement: RelationalPlanStatement?, lines: Int) {
        self.lines = lines
        shape = Self.shape(of: statement?.root) + [lines]
        let cellHeight = Self.iconSize + 6 + CGFloat(lines) * Self.lineHeight
        var placed: [(id: Int, depth: Int, row: Int, parent: Int?, children: [Int])] = []
        var nextRow = 0
        // Each node's row: its first input's, and each later input below everything the one before needs.
        func place(_ node: RelationalPlanNode, depth: Int, parent: Int?) -> Int {
            let index = placed.count
            placed.append((node.id, depth, 0, parent, node.children.map(\.id)))
            var row = nextRow
            for (offset, child) in node.children.enumerated() {
                if offset > 0 { nextRow += 1 }
                let childRow = place(child, depth: depth + 1, parent: node.id)
                if offset == 0 { row = childRow }
            }
            placed[index].row = row
            return row
        }
        let statementID = Self.statementNodeID
        placed.append((statementID, 0, 0, nil, statement?.root.map { [$0.id] } ?? []))
        if let root = statement?.root { _ = place(root, depth: 1, parent: statementID) }
        let rows = nextRow + 1
        let depth = placed.map(\.depth).max() ?? 0
        var nodes: [Node] = []
        var index: [Int: Int] = [:]
        for item in placed {
            let x = Self.margin + CGFloat(item.depth) * (Self.cellWidth + Self.gapX)
            let y = Self.margin + CGFloat(item.row) * (cellHeight + Self.gapY)
            let frame = CGRect(x: x, y: y, width: Self.cellWidth, height: cellHeight)
            let icon = CGRect(x: frame.midX - Self.iconSize / 2, y: frame.minY, width: Self.iconSize, height: Self.iconSize)
            index[item.id] = nodes.count
            nodes.append(Node(id: item.id, frame: frame, iconFrame: icon, parent: item.parent, children: item.children, depth: item.depth))
        }
        var edges: [Edge] = []
        for parent in nodes where !parent.children.isEmpty {
            let count = parent.children.count
            let spread = count > 1 ? min(7, (Self.iconSize - 12) / CGFloat(count - 1)) : 0
            for (offset, childID) in parent.children.enumerated() {
                guard let child = index[childID].map({ nodes[$0] }) else { continue }
                let start = CGPoint(x: child.iconFrame.minX, y: child.iconFrame.midY)
                let endY = parent.iconFrame.midY + (CGFloat(offset) - CGFloat(count - 1) / 2) * spread
                let end = CGPoint(x: parent.iconFrame.maxX + 1, y: endY)
                let middle = parent.frame.maxX + Self.gapX / 2
                let points = abs(start.y - end.y) < 0.5 ? [start, end] : [start, CGPoint(x: middle, y: start.y), CGPoint(x: middle, y: end.y), end]
                edges.append(Edge(from: childID, to: parent.id, points: points))
            }
        }
        self.nodes = nodes
        self.edges = edges
        self.index = index
        size = CGSize(width: Self.margin * 2 + CGFloat(depth + 1) * Self.cellWidth + CGFloat(depth) * Self.gapX,
                      height: Self.margin * 2 + CGFloat(rows) * cellHeight + CGFloat(max(rows - 1, 0)) * Self.gapY)
    }

    /// A node's place, by ID.
    func node(_ id: Int) -> Node? {
        index[id].map { nodes[$0] }
    }

    /// The node whose cell holds a point.
    func node(at point: CGPoint) -> Node? {
        nodes.first { $0.frame.contains(point) }
    }

    /// A plan's shape: each operator's ID and how many inputs it has, depth first.
    static func shape(of root: RelationalPlanNode?) -> [Int] {
        var shape: [Int] = []
        func visit(_ node: RelationalPlanNode) {
            shape.append(node.id)
            shape.append(node.children.count)
            node.children.forEach(visit)
        }
        root.map(visit)
        return shape
    }
}

/// What the diagram writes under an operator's icon, and the figures it works out for its arrows and tooltips.
enum RelationalPlanNodeText {
    /// The operator's name: its physical operation ("Hash Match"), else what the plan calls it.
    static func title(_ node: RelationalPlanNode) -> String {
        node.physicalOperation ?? node.operation
    }

    /// What it reads (`Orders.PK_Orders`), else its logical operation in parentheses when that says more
    /// ("(Inner Join)").
    static func subtitle(_ node: RelationalPlanNode) -> String? {
        if let object = node.object {
            let table = object.split(separator: ".").last.map(String.init) ?? object
            return node.index.map { "\(table).\($0)" } ?? table
        }
        guard let logical = node.logicalOperation, !logical.isEmpty, logical != title(node) else { return nil }
        return "(\(logical))"
    }

    /// The operator's own estimated cost as a share of the statement's.
    static func costShare(_ node: RelationalPlanNode, of statementCost: Double?) -> Double? {
        guard let total = statementCost, total > 0 else { return nil }
        return min(max(ownCost(node) / total, 0), 1)
    }

    /// "Cost: 12%", "Cost: 0%".
    static func cost(_ share: Double?) -> String {
        guard let share else { return "Cost: —" }
        return "Cost: \(Int((share * 100).rounded()))%"
    }

    /// An operator's own estimated cost: what the plan says, else its subtree's less its inputs'.
    static func ownCost(_ node: RelationalPlanNode) -> Double {
        if let own = node.operatorCost { return own }
        return max((node.estimatedCost ?? 0) - node.children.compactMap(\.estimatedCost).reduce(0, +), 0)
    }

    /// Rows expected over all executions: those the plan estimated, or, where it estimates only the rows of each (MySQL’s
    /// loops), those that ran.
    static func estimatedRows(_ node: RelationalPlanNode) -> Double {
        (node.estimatedRows ?? 0) * max(node.estimatedExecutions ?? node.actualExecutions ?? 1, 1)
    }

    /// Rows returned over all executions, in an actual plan.
    static func actualRows(_ node: RelationalPlanNode) -> Double? {
        node.actualRows.map { $0 * max(node.actualExecutions ?? 1, 1) }
    }

    /// The rows an arrow carries, which set its width: rows returned or read (whichever is more) in an actual plan,
    /// what live statistics counted so far, else the rows expected, over all executions.
    static func arrowRows(_ node: RelationalPlanNode, live: RelationalLiveOperator?) -> Double {
        if let live { return live.actualRows }
        if let actual = actualRows(node) {
            let read = node.actualRowsRead.map { $0 * max(node.actualExecutions ?? 1, 1) } ?? 0
            return max(actual, read)
        }
        return estimatedRows(node)
    }

    /// An arrow's width for the rows it carries: from 1 point, wider by the order of magnitude, at most 9.
    static func arrowWidth(rows: Double) -> CGFloat {
        CGFloat(min(9, max(1, 0.8 + 0.95 * log10(max(rows, 0) + 1))))
    }

    /// "96 of 120 (80%)": rows found against those expected, over all executions; nil in an estimated plan. A step that
    /// expected no rows shows no percentage, "31 of 0", and one without an estimate (MySQL's sorts and limits) only the rows
    /// it found, "31 rows" (live statistics, which MySQL hasn't, count it as none: "0 of 0").
    static func actualOfEstimated(_ node: RelationalPlanNode, live: RelationalLiveOperator?) -> String? {
        let actual: Double
        if let live { actual = live.actualRows } else if let rows = actualRows(node) { actual = rows } else { return nil }
        guard live != nil || node.estimatedRows != nil else { return RelationalPlanText.rowCount(actual) }
        let estimated = estimatedRows(node)
        guard estimated.rounded() > 0 else { return "\(RelationalPlanText.rows(actual)) of 0" }
        let percent = Int((100 * actual / estimated.rounded()).rounded(.down))
        return "\(RelationalPlanText.rows(actual)) of \(RelationalPlanText.rows(estimated.rounded())) (\(percent.formatted())%)"
    }

    /// The operator's own time, in an actual plan or a live one: "2.10 ms", "00:00:12".
    static func time(_ node: RelationalPlanNode, live: RelationalLiveOperator?) -> String? {
        if let live {
            guard let elapsed = live.elapsedMs else { return nil }
            return clock(elapsed)
        }
        return node.actualTimeMs.map(RelationalPlanText.milliseconds)
    }

    /// Milliseconds as a clock: "00:00:12".
    static func clock(_ milliseconds: Double) -> String {
        let seconds = Int((milliseconds / 1000).rounded(.down))
        return String(format: "%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
    }

    /// Whether an operator found 10 times more or fewer rows than expected.
    static func isMisestimated(_ node: RelationalPlanNode) -> Bool {
        RelationalPlanText.misestimate(node) != nil
    }

    /// An operator's warnings include one that's worse than a warning: a join without a join predicate.
    static func hasCriticalWarning(_ node: RelationalPlanNode) -> Bool {
        node.warnings.contains { $0.kind == "NoJoinPredicate" }
    }
}
