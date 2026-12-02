import Foundation

/// Two plans of MySQL statements compared by their shape: the regions of steps that do the same work in both, each a group
/// to color alike, and which properties of two steps differ.
///
/// Only steps that shape a plan count. One with a single input that only passes rows along, filters, sorts, limits or
/// keeps them (Filter, Sort, Limit, Stream results, Materialize, a hash join’s Hash, a query block’s step, Remove
/// duplicates) is looked through. Two steps match when they do the same kind of work (any way of reading a table counts as
/// the same, since the plans read the same data either way; any join as a join) on the same table, compared without
/// its database unless asked; two subtrees match when their tops match and their inputs match one for one, in order.
/// Matching goes breadth first through the left plan: each step’s subtree is matched with every subtree of the right plan
/// that does the same, and a matched subtree’s steps aren’t matched again.
public struct MySQLPlanComparison: Hashable, Sendable {
    /// Steps that do the same work in both plans.
    public struct Match: Hashable, Sendable {
        /// The group’s number, from 0: which color it’s drawn in.
        public var group: Int
        /// The IDs (`RelationalPlanNode.id`) of its steps in the left statement’s plan, and in the right one’s, top first.
        public var left: [Int]
        public var right: [Int]

        /// A match of these steps, drawn in the group’s color.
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

    // MARK: Comparing

    /// Two statements’ plans compared. `ignoringDatabase` matches tables of the same name in different databases.
    public static func compare(_ left: RelationalPlanStatement, _ right: RelationalPlanStatement, ignoringDatabase: Bool = true) -> MySQLPlanComparison {
        guard let leftRoot = left.root.map(Skeleton.init), let rightRoot = right.root.map(Skeleton.init) else { return MySQLPlanComparison() }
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
            var right: [Int] = []
            for candidate in found where !candidate.ids.contains(where: takenRight.contains) {
                right += candidate.ids
                takenRight.formUnion(candidate.ids)
            }
            matches.append(Match(group: matches.count, left: node.ids, right: right))
        }
        return MySQLPlanComparison(matches: matches)
    }

    /// Two plans’ statements paired in order, each pair compared; statements without a partner are left out.
    public static func compare(_ left: RelationalPlan, _ right: RelationalPlan, ignoringDatabase: Bool = true) -> [MySQLPlanComparison] {
        zip(left.statements, right.statements).map { compare($0, $1, ignoringDatabase: ignoringDatabase) }
    }

    /// The names of the top-level properties whose values differ between two steps, for marking them side by side: a
    /// property only one of them has counts as different.
    public static func differences(between left: RelationalPlanNode, and right: RelationalPlanNode) -> Set<String> {
        let leftProperties = Dictionary(left.properties.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let rightProperties = Dictionary(right.properties.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        return Set(Set(leftProperties.keys).union(rightProperties.keys).filter { leftProperties[$0] != rightProperties[$0] })
    }

    // MARK: Skeletons

    /// The steps that shape a plan, with what’s looked through left out.
    private struct Skeleton {
        let node: RelationalPlanNode
        let children: [Skeleton]

        /// Icon keys of steps looked through when they have one input.
        static let lookedThrough: Set<String> = ["filter", "sort", "limit", "stream", "materialize", "hash", "select", "subquery", "removeDuplicates",
                                                 "temporaryTableScan"]

        /// Icon keys of the ways of reading a table, which count as the same work.
        static let access: Set<String> = ["tableScan", "indexScan", "indexRangeScan", "indexLookup", "singleRowLookup", "fullTextSearch", "constantRow"]

        /// The skeleton of a node, looking through steps that don’t shape the plan.
        init(_ node: RelationalPlanNode) {
            var top = node
            while top.children.count == 1, Self.lookedThrough.contains(top.symbol) { top = top.children[0] }
            self.node = top
            children = top.children.map(Skeleton.init)
        }

        /// Every step of the subtree that took part (the skeleton’s, not those looked through).
        var ids: [Int] { [node.id] + children.flatMap(\.ids) }

        /// The subtree and every subtree under it, breadth first.
        var breadthFirst: [Skeleton] {
            var result: [Skeleton] = []
            var queue = [self]
            while !queue.isEmpty {
                let item = queue.removeFirst()
                result.append(item)
                queue += item.children
            }
            return result
        }

        /// The kind of work a step does: reading a table, joining, or what its icon key says.
        static func work(_ node: RelationalPlanNode) -> String {
            if access.contains(node.symbol) { return "access" }
            if node.symbol == "nestedLoop" || node.symbol == "hashJoin" { return "join" }
            if node.symbol == "temporaryAggregate" { return "aggregate" }
            return node.symbol.isEmpty ? node.operation.lowercased() : node.symbol
        }

        /// The table a step reads, without its database when that’s ignored.
        static func object(_ node: RelationalPlanNode, ignoringDatabase: Bool) -> String? {
            guard let object = node.object?.lowercased() else { return nil }
            guard ignoringDatabase else { return object }
            return object.split(separator: ".").last.map(String.init) ?? object
        }

        /// Whether two subtrees do the same work: their tops match and their inputs match one for one, in order.
        func isEquivalent(to other: Skeleton, ignoringDatabase: Bool) -> Bool {
            guard Self.work(node) == Self.work(other.node),
                  Self.object(node, ignoringDatabase: ignoringDatabase) == Self.object(other.node, ignoringDatabase: ignoringDatabase),
                  children.count == other.children.count else { return false }
            return zip(children, other.children).allSatisfy { $0.isEquivalent(to: $1, ignoringDatabase: ignoringDatabase) }
        }
    }
}
