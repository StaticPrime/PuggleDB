import Foundation

/// Two plans of SQLite statements compared by their shape: the regions of steps that do the same work in both, each a
/// group to color alike, and which properties of two steps differ.
///
/// Two steps match when they do the same kind of work on the same table: any way of reading a table counts as the same
/// (a scan, a search by any index or by rowid, an automatic index), since the plans read the same data either way;
/// other steps match by their kind (a sort, a co-routine, a compound query). Two subtrees match when their tops match and
/// their inputs match one for one, in order. Matching goes breadth first through the left plan: each step's subtree is
/// matched with every subtree of the right plan that does the same, and a matched subtree's steps aren't matched again.
public struct SQLitePlanComparison: Hashable, Sendable {
    /// Steps that do the same work in both plans.
    public struct Match: Hashable, Sendable {
        /// The group's number, from 0: which color it's drawn in.
        public var group: Int
        /// The IDs (`RelationalPlanNode.id`) of its steps in the left statement's plan, and in the right one's, top first.
        public var left: [Int]
        public var right: [Int]

        public init(group: Int, left: [Int], right: [Int]) {
            self.group = group
            self.left = left
            self.right = right
        }
    }

    /// The matches, in the order they were found.
    public var matches: [Match]

    public init(matches: [Match] = []) {
        self.matches = matches
    }

    /// Two statements' plans compared. `ignoringDatabase` matches tables of the same name in different databases.
    public static func compare(_ left: RelationalPlanStatement, _ right: RelationalPlanStatement, ignoringDatabase: Bool = true) -> SQLitePlanComparison {
        guard let leftRoot = left.root.map(Shape.init), let rightRoot = right.root.map(Shape.init) else { return SQLitePlanComparison() }
        let candidates = rightRoot.breadthFirst
        var takenRight: Set<Int> = []
        var matches: [Match] = []
        var queue = [leftRoot]
        while !queue.isEmpty {
            let shape = queue.removeFirst()
            let found = candidates.filter { candidate in
                !candidate.ids.contains(where: takenRight.contains) && shape.isEquivalent(to: candidate, ignoringDatabase: ignoringDatabase)
            }
            guard !found.isEmpty else {
                queue += shape.children
                continue
            }
            var right: [Int] = []
            for candidate in found where !candidate.ids.contains(where: takenRight.contains) {
                right += candidate.ids
                takenRight.formUnion(candidate.ids)
            }
            matches.append(Match(group: matches.count, left: shape.ids, right: right))
        }
        return SQLitePlanComparison(matches: matches)
    }

    /// The names of the top-level properties whose values differ between two steps: a property only one of them has
    /// counts as different.
    public static func differences(between left: RelationalPlanNode, and right: RelationalPlanNode) -> Set<String> {
        let leftProperties = Dictionary(left.properties.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let rightProperties = Dictionary(right.properties.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        return Set(Set(leftProperties.keys).union(rightProperties.keys).filter { leftProperties[$0] != rightProperties[$0] })
    }

    /// A step and the steps under it.
    private struct Shape {
        let node: RelationalPlanNode
        let children: [Shape]

        /// Icon keys of the ways of reading a table, which count as the same work.
        static let access: Set<String> = Set([SQLitePlanStep.Kind.tableScan, .indexScan, .coveringIndexScan, .indexSearch, .coveringIndexSearch, .rowidSearch,
                                              .primaryKeySearch, .automaticIndex, .virtualTable].map(\.rawValue))

        init(_ node: RelationalPlanNode) {
            self.node = node
            children = node.children.map(Shape.init)
        }

        var ids: [Int] { [node.id] + children.flatMap(\.ids) }

        var breadthFirst: [Shape] {
            var result: [Shape] = []
            var queue = [self]
            while !queue.isEmpty {
                let item = queue.removeFirst()
                result.append(item)
                queue += item.children
            }
            return result
        }

        static func work(_ node: RelationalPlanNode) -> String {
            Self.access.contains(node.symbol) ? "access" : node.symbol
        }

        static func object(_ node: RelationalPlanNode, ignoringDatabase: Bool) -> String? {
            guard let object = node.object?.lowercased() else { return nil }
            guard ignoringDatabase else { return object }
            return object.split(separator: ".").last.map(String.init) ?? object
        }

        func isEquivalent(to other: Shape, ignoringDatabase: Bool) -> Bool {
            guard Self.work(node) == Self.work(other.node),
                  Self.object(node, ignoringDatabase: ignoringDatabase) == Self.object(other.node, ignoringDatabase: ignoringDatabase),
                  children.count == other.children.count else { return false }
            return zip(children, other.children).allSatisfy { $0.isEquivalent(to: $1, ignoringDatabase: ignoringDatabase) }
        }
    }
}
