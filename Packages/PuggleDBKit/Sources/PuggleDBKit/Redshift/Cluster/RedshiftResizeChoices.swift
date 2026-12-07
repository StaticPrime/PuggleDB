import Foundation

/// What the Resize sheet offers for a provisioned cluster: the node types and counts AWS says it can be resized to
/// (`DescribeNodeConfigurationOptions`), the cluster's own type first, without its own size; and whether an elastic
/// resize can make each change, from the counts AWS says an elastic resize allows (`ElasticResizeNumberOfNodeOptions`).
/// A classic resize can make any change AWS offers.
public struct RedshiftResizeChoices: Hashable, Sendable {
    /// Whether an elastic resize can make a change.
    public enum Elastic: Hashable, Sendable {
        /// AWS lists the count for the cluster's own node type.
        case offered
        /// A change of node type: AWS decides when it's asked, and says so if it can't.
        case askAWS(String)
        /// AWS doesn't list the count: only a classic resize can make it.
        case unavailable(String)

        public var isPossible: Bool {
            if case .unavailable = self { return false }
            return true
        }

        /// What the sheet says about it; nil when it's offered.
        public var sentence: String? {
            switch self {
            case .offered: nil
            case .askAWS(let sentence), .unavailable(let sentence): sentence
            }
        }
    }

    public let cluster: RedshiftAWSCluster
    /// AWS's options, the cluster's own size left out.
    public let options: [RedshiftAWSNodeOption]

    public init(cluster: RedshiftAWSCluster, options: [RedshiftAWSNodeOption]) {
        self.cluster = cluster
        var seen = Set<String>()
        self.options = options.filter { option in
            !(option.nodeType == cluster.nodeType && option.numberOfNodes == cluster.numberOfNodes)
                && seen.insert(option.nodeType + "/" + String(option.numberOfNodes)).inserted
        }
    }

    /// The node types offered: the cluster's own first, then the rest in the order AWS gave them.
    public var nodeTypes: [String] {
        var types: [String] = []
        for option in options where !types.contains(option.nodeType) { types.append(option.nodeType) }
        if let own = types.firstIndex(of: cluster.nodeType), own > 0 { types.insert(types.remove(at: own), at: 0) }
        return types
    }

    /// The sizes offered of a node type, fewest nodes first.
    public func options(for nodeType: String) -> [RedshiftAWSNodeOption] {
        options.filter { $0.nodeType == nodeType }.sorted { $0.numberOfNodes < $1.numberOfNodes }
    }

    /// Whether an elastic resize can change the cluster to `count` nodes of `nodeType`.
    public func elastic(nodeType: String, count: Int) -> Elastic {
        if nodeType != cluster.nodeType {
            return .askAWS("An elastic resize can change the node type only in some cases; if AWS can’t make this one, it says so and nothing "
                + "changes. A classic resize can.")
        }
        if cluster.elasticResizeNodeCounts.contains(count) { return .offered }
        let allowed = cluster.elasticResizeNodeCounts.sorted()
        let list = allowed.isEmpty ? "AWS lists no sizes an elastic resize can make for it"
            : "an elastic resize can make it " + Self.list(allowed.map(String.init)) + " nodes"
        return .unavailable("Only a classic resize can make “\(cluster.identifier)” \(RedshiftClusterReview.nodes(count, nodeType)): \(list).")
    }

    /// The choice the sheet starts with: the smallest elastic growth of the cluster's own node type, else the first
    /// size of its own type, else the first option.
    public var suggested: RedshiftAWSNodeOption? {
        let own = options(for: cluster.nodeType)
        return own.first { $0.numberOfNodes > cluster.numberOfNodes && cluster.elasticResizeNodeCounts.contains($0.numberOfNodes) }
            ?? own.first { $0.numberOfNodes > cluster.numberOfNodes } ?? own.first ?? options.first
    }

    /// "1, 3 or 4".
    static func list(_ items: [String]) -> String {
        guard items.count > 1, let last = items.last else { return items.first ?? "" }
        return items.dropLast().joined(separator: ", ") + " or " + last
    }
}
