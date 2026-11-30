import Foundation

/// Two plans of SQL Server statements compared by their shape: the regions of operators that do the same work in both,
/// each a group to color alike, and which properties of two operators differ.
///
/// Only operators that shape a plan count. One with a single input that only passes rows along, computes or reorders
/// them (Compute Scalar, Sort, Top, spools, Parallelism, Segment, Bitmap…) is looked through, and so is one without a
/// logical operation. Two operators match when they do the same logical work (a seek and a scan of the same object
/// count as the same, since the plans read the same data either way) on the same object, compared without its
/// database unless asked; two subtrees match when their tops match and their inputs match one for one, in order.
/// Matching goes breadth first through the left plan: each operator’s subtree is matched with every subtree of the
/// right plan that does the same, and a matched subtree’s operators aren’t matched again.
public struct SQLServerPlanComparison: Hashable, Sendable {
    /// Operators that do the same work in both plans.
    public struct Match: Hashable, Sendable {
        /// The group’s number, from 0: which color it’s drawn in.
        public var group: Int
        /// The IDs (`RelationalPlanNode.id`) of its operators in the left statement’s plan, and in the right one’s.
        public var left: [Int]
        public var right: [Int]

        /// A match of these operators, drawn in the group’s color.
        public init(group: Int, left: [Int], right: [Int]) {
            self.group = group
            self.left = left
            self.right = right
        }
    }

    /// The matches, in the order they were found.
    public var matches: [Match]

    /// A comparison that found these matches.
    public init(matches: [Match] = []) {
        self.matches = matches
    }

    /// The group of each operator of the left plan that’s in one, by its ID.
    public var leftGroups: [Int: Int] {
        Dictionary(matches.flatMap { match in match.left.map { ($0, match.group) } }, uniquingKeysWith: { first, _ in first })
    }

    /// The group of each operator of the right plan that’s in one, by its ID.
    public var rightGroups: [Int: Int] {
        Dictionary(matches.flatMap { match in match.right.map { ($0, match.group) } }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: Comparing

    /// Two statements’ plans compared. `ignoringDatabase` matches objects of the same name in different databases (the
    /// same table in a test and a production copy).
    public static func compare(_ left: RelationalPlanStatement, _ right: RelationalPlanStatement, ignoringDatabase: Bool = true) -> SQLServerPlanComparison {
        guard let leftRoot = left.root.map(Skeleton.init), let rightRoot = right.root.map(Skeleton.init) else {
            return SQLServerPlanComparison()
        }
        let candidates = rightRoot.breadthFirst
        var takenRight: Set<Int> = []
        var matches: [Match] = []
        var queue = [leftRoot]
        while !queue.isEmpty {
            let node = queue.removeFirst()
            let found = candidates.filter { candidate in
                !candidate.ids.contains(where: takenRight.contains) && node.isEquivalent(to: candidate, ignoringDatabase: ignoringDatabase)
            }
            guard !found.isEmpty else {
                queue += node.children
                continue
            }
            // A subtree found twice in the right plan (inside another that matched) is kept once.
            var right: [Int] = []
            for candidate in found where !candidate.ids.contains(where: takenRight.contains) {
                right += candidate.ids
                takenRight.formUnion(candidate.ids)
            }
            matches.append(Match(group: matches.count, left: node.ids, right: right))
        }
        return SQLServerPlanComparison(matches: matches)
    }

    /// Two plans’ statements paired in order (the first with the first…), each pair compared; statements without a
    /// partner are left out.
    public static func compare(_ left: RelationalPlan, _ right: RelationalPlan, ignoringDatabase: Bool = true) -> [SQLServerPlanComparison] {
        zip(left.statements, right.statements).map { compare($0, $1, ignoringDatabase: ignoringDatabase) }
    }

    /// The names of the top-level properties whose values differ between two operators, for marking them side by side:
    /// a property only one of them has counts as different.
    public static func differences(between left: RelationalPlanNode, and right: RelationalPlanNode) -> Set<String> {
        let leftProperties = Dictionary(left.properties.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let rightProperties = Dictionary(right.properties.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        return Set(Set(leftProperties.keys).union(rightProperties.keys).filter { leftProperties[$0] != rightProperties[$0] })
    }

    // MARK: Skeletons

    /// The operators that shape a plan, with what’s looked through left out.
    private struct Skeleton {
        let node: RelationalPlanNode
        let children: [Skeleton]

        /// Operators looked through when they have one input.
        static let lookedThrough: Set<String> = [
            "Assert", "Batch Hash Table Build", "Bitmap", "Bitmap Create", "Collapse", "Repartition Streams", "Compute Scalar", "Merge Interval",
            "Parallelism", "Print", "Row Count Spool", "Lazy Spool", "Eager Spool", "Table Spool", "Index Spool", "Segment", "Sequence Project",
            "Split", "Spool", "Window Spool", "Sort", "Distinct Sort", "Top", "Top N Sort",
        ]

        /// Logical operations that read an object, and count as the same one.
        static let access: Set<String> = ["Index Seek", "Index Scan", "Table Scan", "Clustered Index Seek", "Clustered Index Scan",
                                          "Columnstore Index Scan", "Key Lookup", "RID Lookup"]

        /// The skeleton of a node, looking through operators that don’t shape the plan.
        init(_ node: RelationalPlanNode) {
            var top = node
            while top.children.count == 1, Self.isLookedThrough(top) { top = top.children[0] }
            self.node = top
            children = top.children.map(Skeleton.init)
        }

        /// Whether an operator doesn’t shape the plan: it only passes rows along, or has no logical operation.
        static func isLookedThrough(_ node: RelationalPlanNode) -> Bool {
            guard let logical = node.logicalOperation, !logical.isEmpty else { return true }
            return lookedThrough.contains(logical) || lookedThrough.contains(node.physicalOperation ?? node.operation)
        }

        /// The IDs of its operators, top first.
        var ids: [Int] {
            [node.id] + children.flatMap(\.ids)
        }

        /// It and everything under it, breadth first.
        var breadthFirst: [Skeleton] {
            var all: [Skeleton] = []
            var queue = [self]
            while !queue.isEmpty {
                let next = queue.removeFirst()
                all.append(next)
                queue += next.children
            }
            return all
        }

        /// Whether the two subtrees do the same work.
        func isEquivalent(to other: Skeleton, ignoringDatabase: Bool) -> Bool {
            guard isSameOperator(as: other, ignoringDatabase: ignoringDatabase), children.count == other.children.count else { return false }
            return zip(children, other.children).allSatisfy { $0.isEquivalent(to: $1, ignoringDatabase: ignoringDatabase) }
        }

        private func isSameOperator(as other: Skeleton, ignoringDatabase: Bool) -> Bool {
            let mine = node.logicalOperation ?? node.operation
            let theirs = other.node.logicalOperation ?? other.node.operation
            let sameWork = mine == theirs || (Self.access.contains(mine) && Self.access.contains(theirs))
            return sameWork && objectKey(ignoringDatabase: ignoringDatabase) == other.objectKey(ignoringDatabase: ignoringDatabase)
        }

        /// The object an operator works on, as plans name it: server, schema, table and alias (and the database unless
        /// it’s ignored), plus the clone it reads when it says.
        private func objectKey(ignoringDatabase: Bool) -> String {
            guard let object = node.properties.first(where: { $0.name == "Object" }) else { return node.object ?? "" }
            var parts: [String] = []
            for name in ["Server", "Database", "Schema", "Table", "Alias", "Clone Access Scope"] where !(ignoringDatabase && name == "Database") {
                parts.append(object.children.first(where: { $0.name == name })?.value.lowercased() ?? "")
            }
            return parts.joined(separator: "\u{0}")
        }
    }
}
