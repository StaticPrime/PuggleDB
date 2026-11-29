import Foundation
import os

/// A cluster's router.
///
/// - Keyed commands go to the primary that serves their keys' slot, found from the server's key specs
///   (`RedisClientKeys`); commands without keys go to the first primary. Nothing is sent to replicas unless a caller
///   names one.
/// - `DEL`, `UNLINK`, `EXISTS`, `TOUCH` and `MGET` with keys in several slots are split into one command per slot,
///   whose replies are added up (or for `MGET`, put back in the order of the keys). Any other command or transaction
///   whose keys are in several slots is refused with a sentence about hash tags, before anything is sent.
/// - `MOVED` updates the slot map at once and reads it again in the background; `ASK` sends the command to the node it
///   names once, after `ASKING`; `TRYAGAIN` sends it again in a moment.
/// - The map is read again when asked (`refresh`), after a `MOVED`, and when a node can't be reached, from any node
///   that answers (the nodes known, then the profile's hosts): `CLUSTER SHARDS` on Redis 7 and later, else
///   `CLUSTER SLOTS`.
final class RedisClusterRouter: RedisClientRouting {
    /// Reads the cluster's nodes from the first of `candidates` that answers. Throws when none does.
    typealias Reader = @Sendable (_ candidates: [RedisNode]) async throws -> [RedisNode]

    /// The profile's hosts, asked when no known node answers.
    let seeds: [RedisNode]
    /// Where commands' keys are.
    let table: RedisClientCommandTable
    private let reader = LockedValue<Reader?>(nil)
    private let state: OSAllocatedUnfairLock<State>
    private let clock = ContinuousClock()

    private struct State: Sendable {
        var map: RedisClusterSlotMap
        var refreshing: Task<Void, any Error>?
        var background: Task<Void, Never>?
        var lastRefresh: ContinuousClock.Instant
        var isStopped = false
    }

    /// A router for a cluster of `nodes`, found from `seeds`.
    init(nodes: [RedisNode], seeds: [RedisNode], table: RedisClientCommandTable) {
        self.seeds = seeds
        self.table = table
        state = OSAllocatedUnfairLock(initialState: State(map: RedisClusterSlotMap(nodes: nodes), lastRefresh: ContinuousClock().now))
    }

    /// Sets how the cluster is read (the session does, once it exists).
    func setReader(_ reader: @escaping Reader) {
        self.reader.set(reader)
    }

    /// The slot map as known now.
    var map: RedisClusterSlotMap { state.withLock { $0.map } }

    // MARK: RedisClientRouting

    var topology: RedisTopology {
        get async { .cluster(state.withLock { $0.map.nodes }) }
    }

    var followsTopology: Bool { true }

    func route(_ unit: [RedisCommand]) async throws -> RedisClientRouted {
        // When the server can't be asked, PuggleDB's own rules find the keys; a node that doesn't hold them says where.
        let info = (try? await table.info(for: unit)) ?? [:]
        func keys(_ command: RedisCommand) -> [Data] {
            RedisClientKeys.keys(command, info: info[RedisClientCommandTable.lookup(command)])
        }
        if unit.count == 1, let command = unit.first {
            let keys = keys(command)
            let slots = keys.map { RedisSlots.slot(for: $0) }
            if Set(slots).count <= 1 {
                let node = try await node(forSlot: slots.first)
                return RedisClientRouted(parts: [RedisClientPart(node: node, commands: unit)], combine: .whole)
            }
            switch command.name {
            case "DEL", "UNLINK", "EXISTS", "TOUCH", "MGET":
                // One command per slot, its keys in the order given.
                var order: [Int] = []
                var bySlot: [Int: [Int]] = [:]
                for (index, slot) in slots.enumerated() {
                    if bySlot[slot] == nil { order.append(slot) }
                    bySlot[slot, default: []].append(index)
                }
                var parts: [RedisClientPart] = []
                for slot in order {
                    let node = try await node(forSlot: slot)
                    let arguments = [command.arguments[0]] + (bySlot[slot] ?? []).map { keys[$0] }
                    parts.append(RedisClientPart(node: node, commands: [RedisCommand(arguments: arguments)]))
                }
                let combine: RedisClientCombine = command.name == "MGET"
                    ? .gather(positions: order.map { bySlot[$0] ?? [] }, count: keys.count) : .sum
                return RedisClientRouted(parts: parts, combine: combine)
            default:
                throw DatabaseError.invalidWrite(
                    message: "\(command.name)’s keys are in different hash slots, and a cluster runs a command only when all its keys are in one slot (CROSSSLOT). Give keys that belong together a hash tag, the same text in braces, like {user:1}:cart and {user:1}:orders, or send one command per key."
                )
            }
        }
        // A transaction: every key of every command in one slot.
        let slots = Set(unit.flatMap { keys($0) }.map { RedisSlots.slot(for: $0) })
        guard slots.count <= 1 else {
            throw DatabaseError.invalidWrite(
                message: "The transaction’s keys are in different hash slots, and a cluster runs a transaction only when all its keys are in one slot (CROSSSLOT). Give keys that belong together a hash tag, the same text in braces, like {user:1}:cart and {user:1}:orders."
            )
        }
        let node = try await node(forSlot: slots.first)
        return RedisClientRouted(parts: [RedisClientPart(node: node, commands: unit)], combine: .whole)
    }

    func redirect(for error: RedisError, from node: RedisNode) async -> RedisClientRedirect? {
        switch error.code {
        case "MOVED":
            guard let target = RedisClientRedirects.target(of: error, from: node) else { return nil }
            let moved = state.withLock { $0.map.assign(slot: target.slot, host: target.host, port: target.port) }
            refreshSoon()
            return .moved(moved)
        case "ASK":
            guard let target = RedisClientRedirects.target(of: error, from: node) else { return nil }
            let address = RedisNode(host: target.host, port: target.port).address
            return .ask(map.node(at: address) ?? RedisNode(host: target.host, port: target.port))
        case "TRYAGAIN":
            return .again(node)
        default:
            return nil
        }
    }

    func refresh() async throws {
        let task = state.withLock { state -> Task<Void, any Error> in
            if let running = state.refreshing { return running }
            let task = Task { try await self.readNodes() }
            state.refreshing = task
            return task
        }
        try await task.value
    }

    func lost(_ node: RedisNode) async {
        // Several connections failing at once share one reading.
        try? await refresh()
    }

    func member(_ node: RedisNode) async -> RedisNode? {
        map.node(at: node.address)
    }

    var defaultNode: RedisNode? {
        get async { map.primaries.first { !$0.slots.isEmpty } ?? map.primaries.first }
    }

    func stop() {
        let (refreshing, background) = state.withLock { state in
            state.isStopped = true
            return (state.refreshing, state.background)
        }
        refreshing?.cancel()
        background?.cancel()
    }

    // MARK: Reading the cluster

    /// Reads the map again in the background, at most once a second.
    func refreshSoon() {
        let start = state.withLock { state -> Bool in
            guard !state.isStopped, state.refreshing == nil, state.background == nil,
                  state.lastRefresh.duration(to: clock.now) > .seconds(1) else { return false }
            return true
        }
        guard start else { return }
        let task = Task { [weak self] in
            try? await self?.refresh()
            self?.state.withLock { $0.background = nil }
        }
        state.withLock { $0.background = task }
    }

    private func readNodes() async throws {
        defer { state.withLock { $0.refreshing = nil } }
        guard let reader = reader.value else { return }
        let known = state.withLock { $0.map.primaries + $0.map.replicas }
        var seen = Set<String>()
        let candidates = (known + seeds).filter { seen.insert($0.address).inserted }
        let nodes = try await reader(candidates)
        guard nodes.contains(where: { $0.role == .primary }) else {
            throw DatabaseError.connection(message: "The cluster described no primaries. It may still be forming; try again in a moment.")
        }
        state.withLock { state in
            state.map = RedisClusterSlotMap(nodes: nodes)
            state.lastRefresh = clock.now
        }
    }

    /// The primary for `slot` (the first primary for none), reading the map again once when no primary serves it.
    private func node(forSlot slot: Int?) async throws -> RedisNode {
        guard let slot else {
            if let node = await defaultNode { return node }
            throw DatabaseError.connection(message: "The cluster has no primary to send commands to. It may still be forming, or its nodes are down.")
        }
        if let node = map.primary(forSlot: slot) { return node }
        try? await refresh()
        if let node = map.primary(forSlot: slot) { return node }
        throw DatabaseError.connection(
            message: "No node of the cluster serves hash slot \(slot.formatted()). The cluster may be resharding or partly down; try again, or look at its nodes."
        )
    }
}
