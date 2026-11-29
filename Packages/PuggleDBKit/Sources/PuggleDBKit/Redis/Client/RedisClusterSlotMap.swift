import Foundation

/// A cluster's nodes, primaries and replicas, and which primary serves each of its 16,384 hash slots.
///
/// Nodes are known by the address they announce (`host:port`). A node that announces no host of its own (an empty
/// or unknown endpoint, `?`) is known by the host of the node that described it.
struct RedisClusterSlotMap: Sendable {
    /// Primaries first, by their first slot, then replicas after their primaries.
    private(set) var nodes: [RedisNode]
    /// For each slot, the index in `nodes` of its primary, or -1.
    private var owners: [Int16]

    /// A map of `nodes`, the primaries' slots deciding the owners.
    init(nodes: [RedisNode]) {
        self.nodes = Self.ordered(nodes)
        owners = Array(repeating: -1, count: RedisSlots.count)
        for (index, node) in self.nodes.enumerated() where node.role == .primary {
            for range in node.slots where range.lowerBound >= 0 && range.upperBound < RedisSlots.count {
                for slot in range { owners[slot] = Int16(index) }
            }
        }
    }

    /// The primary that serves `slot`, if any does.
    func primary(forSlot slot: Int) -> RedisNode? {
        guard (0..<RedisSlots.count).contains(slot) else { return nil }
        let index = Int(owners[slot])
        return index >= 0 ? nodes[index] : nil
    }

    /// The primaries, by their first slot.
    var primaries: [RedisNode] { nodes.filter { $0.role == .primary } }
    /// The replicas, after their primaries.
    var replicas: [RedisNode] { nodes.filter { $0.role == .replica } }

    /// The node known at `address` ("10.0.0.5:7001").
    func node(at address: String) -> RedisNode? {
        nodes.first { $0.address == address }
    }

    /// The slots no primary serves, as ranges.
    var missingSlots: [ClosedRange<Int>] {
        Self.ranges((0..<RedisSlots.count).filter { owners[$0] < 0 })
    }

    /// Records that `slot` lives on the node at `host:port` now (what `MOVED` says), adding the node as a primary when
    /// it's new. Returns the node.
    @discardableResult
    mutating func assign(slot: Int, host: String, port: Int) -> RedisNode {
        let address = RedisNode(host: host, port: port).address
        let index: Int
        if let known = nodes.firstIndex(where: { $0.address == address }) {
            index = known
            if nodes[known].role != .primary {
                // A replica that took over its primary's slots.
                nodes[known].role = .primary
                nodes[known].primaryID = nil
            }
        } else {
            nodes.append(RedisNode(host: host, port: port, role: .primary))
            index = nodes.count - 1
        }
        guard (0..<RedisSlots.count).contains(slot) else { return nodes[index] }
        owners[slot] = Int16(index)
        // Each primary's slots follow the owners again.
        var slots = Array(repeating: [Int](), count: nodes.count)
        for (slot, owner) in owners.enumerated() where owner >= 0 { slots[Int(owner)].append(slot) }
        for position in nodes.indices where nodes[position].role == .primary {
            nodes[position].slots = Self.ranges(slots[position])
        }
        return nodes[index]
    }

    // MARK: Reading the cluster's replies

    /// The nodes in a `CLUSTER SHARDS` reply (Redis 7 and later): each shard a map of its `slots` (start and end
    /// pairs) and its `nodes` (maps of `id`, `endpoint`, `ip`, `port`, `tls-port`, `role` and `health`). Nodes that
    /// failed are left out; `prefersTLSPort` picks a node's TLS port when it has one.
    static func nodes(fromShards reply: RedisValue, defaultHost: String, prefersTLSPort: Bool) -> [RedisNode] {
        var nodes: [RedisNode] = []
        for shard in reply.elements ?? [] {
            let bounds = (shard.field("slots")?.elements ?? []).compactMap { $0.int.map { Int($0) } }
            let ranges = stride(from: 0, to: bounds.count - 1, by: 2).compactMap { index -> ClosedRange<Int>? in
                bounds[index] <= bounds[index + 1] ? bounds[index]...bounds[index + 1] : nil
            }
            let members = (shard.field("nodes")?.elements ?? []).compactMap { member -> (RedisNode, health: String)? in
                let plain = member.field("port")?.int.map { Int($0) } ?? 0
                let tls = member.field("tls-port")?.int.map { Int($0) } ?? 0
                let port = prefersTLSPort && tls > 0 ? tls : plain > 0 ? plain : tls
                guard port > 0 else { return nil }
                let host = [member.field("endpoint")?.string, member.field("ip")?.string]
                    .compactMap { $0 }.first { !$0.isEmpty && $0 != "?" } ?? defaultHost
                let role: RedisNode.Role = member.field("role")?.string == "master" ? .primary : .replica
                let node = RedisNode(host: host, port: port, role: role, nodeID: member.field("id")?.string)
                return (node, member.field("health")?.string ?? "online")
            }
            .filter { $0.health != "fail" && $0.health != "failed" }
            .map(\.0)
            let primaryID = members.first { $0.role == .primary }?.nodeID
            for var member in members {
                if member.role == .primary {
                    member.slots = ranges
                } else {
                    member.primaryID = primaryID
                }
                nodes.append(member)
            }
        }
        return nodes
    }

    /// The nodes in a `CLUSTER SLOTS` reply: each entry a slot range, its primary, then its replicas, each as `[host,
    /// port, id, …]`. A primary serving several ranges is listed once with all of them.
    static func nodes(fromSlots reply: RedisValue, defaultHost: String) -> [RedisNode] {
        var nodes: [RedisNode] = []
        func host(_ value: RedisValue) -> String {
            guard let text = value.string, !text.isEmpty, text != "?" else { return defaultHost }
            return text
        }
        for entry in reply.elements ?? [] {
            guard let parts = entry.elements, parts.count >= 3, let start = parts[0].int, let end = parts[1].int, start <= end else { continue }
            var primaryID: String?
            for (offset, member) in parts.dropFirst(2).enumerated() {
                guard let fields = member.elements, fields.count >= 2, let port = fields[1].int else { continue }
                let id = fields.count > 2 ? fields[2].string : nil
                let node = RedisNode(host: host(fields[0]), port: Int(port), role: offset == 0 ? .primary : .replica, nodeID: id)
                let existing = nodes.firstIndex { ($0.nodeID != nil && $0.nodeID == id) || $0.address == node.address }
                if offset == 0 {
                    primaryID = id ?? node.address
                    if let existing {
                        nodes[existing].slots.append(Int(start)...Int(end))
                    } else {
                        var primary = node
                        primary.slots = [Int(start)...Int(end)]
                        nodes.append(primary)
                    }
                } else if existing == nil {
                    var replica = node
                    replica.primaryID = primaryID
                    nodes.append(replica)
                }
            }
        }
        return nodes.map { node in
            var merged = node
            merged.slots = ranges(node.slots.flatMap { Array($0) })
            return merged
        }
    }

    /// Slots as the fewest ranges: [0, 1, 2, 5] is 0…2 and 5…5.
    static func ranges(_ slots: [Int]) -> [ClosedRange<Int>] {
        var ranges: [ClosedRange<Int>] = []
        for slot in slots.sorted() {
            if let last = ranges.last, last.upperBound + 1 == slot {
                ranges[ranges.count - 1] = last.lowerBound...slot
            } else if ranges.last?.contains(slot) != true {
                ranges.append(slot...slot)
            }
        }
        return ranges
    }

    /// Primaries by their first slot (slotless ones last), each followed by its replicas; replicas of unknown
    /// primaries at the end.
    private static func ordered(_ nodes: [RedisNode]) -> [RedisNode] {
        let primaries = nodes.filter { $0.role == .primary }.sorted { ($0.slots.first?.lowerBound ?? Int.max, $0.address) < ($1.slots.first?.lowerBound ?? Int.max, $1.address) }
        var ordered: [RedisNode] = []
        var placed = Set<String>()
        for primary in primaries {
            ordered.append(primary)
            placed.insert(primary.address)
            for replica in nodes where replica.role == .replica && replica.primaryID != nil && (replica.primaryID == primary.nodeID || replica.primaryID == primary.address) {
                if placed.insert(replica.address).inserted { ordered.append(replica) }
            }
        }
        for node in nodes where placed.insert(node.address).inserted {
            ordered.append(node)
        }
        return ordered
    }
}
