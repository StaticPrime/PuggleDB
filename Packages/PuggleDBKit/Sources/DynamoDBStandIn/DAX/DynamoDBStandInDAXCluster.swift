import Foundation
import os
import PuggleDBKit

/// One of the DAX front's clusters: a discovery endpoint and a node for each of its nodes, each a listener on
/// 127.0.0.1, all serving one `DAXServer`, which reaches DynamoDB local through the front as the caller who signed in.
///
/// Its node count changes as DAX's does: IncreaseReplicationFactor and DecreaseReplicationFactor make it "modifying",
/// and after the configuration's `updateSeconds` the new nodes listen (or the removed ones stop), and the nodes DAX's
/// `endpoints` lists change with them. RebootNode closes the node's connections and refuses new ones for as long; when
/// it's the primary, the next node takes over, as DAX fails over. The nodes' host names are `<node ID>.localhost`, the
/// same in the management API's node endpoints and in what `endpoints` lists, so a client can tell which is which.
final class DynamoDBStandInDAXCluster: Sendable {
    /// The most nodes a cluster may have.
    static let maximumNodes = 11
    /// Node IDs end in a letter: "-a" to "-k".
    static let letters = Array("abcdefghijk").map(String.init)

    let name: String
    let account: String
    let region: String
    let createdAt: Date
    let server: DAXServer
    private let identity: DynamoDBStandInDAXIdentity?
    private let events: DynamoDBStandInEvents
    private let changeSeconds: Double
    private let state: OSAllocatedUnfairLock<State>

    /// One node.
    struct Node: Sendable {
        var id: String
        /// Its letter's place: DAX's node ID in `endpoints`.
        var index: Int
        var zone: String
        var createdAt: Date
        /// "available", "creating" or "rebooting".
        var status: String
        var listener: DynamoDBStandInDAXListener?
    }

    /// Something that happened to the cluster, as DescribeEvents gives it.
    struct Event: Sendable {
        var date: Date
        var message: String
    }

    private struct State: Sendable {
        var discovery: DynamoDBStandInDAXListener?
        var nodes: [Node] = []
        /// The primary's node ID.
        var primary = ""
        var leaderSession = 1
        var status = "available"
        /// The node count a change is taking the cluster to.
        var target: Int?
        var toRemove: [String] = []
        var events: [Event] = []
        var tags: [String: String] = [:]
        var changes: [Task<Void, Never>] = []
        var isStopped = false
    }

    /// Whether clients connect with TLS.
    var usesTLS: Bool { identity != nil }

    /// "arn:aws:dax:us-east-1:123456789012:cache/puggledb-dax".
    var arn: String { "arn:aws:dax:\(region):\(account):cache/\(name)" }

    /// The discovery endpoint's port.
    var port: Int { Int(state.withLock { $0.discovery?.port ?? 0 }) }

    /// The discovery endpoint as a client gives it: "dax://127.0.0.1:P", or "daxs://…" with TLS.
    var endpoint: String { (usesTLS ? "daxs://" : "dax://") + "127.0.0.1:\(port)" }

    private init(name: String, account: String, region: String, server: DAXServer, identity: DynamoDBStandInDAXIdentity?, events: DynamoDBStandInEvents,
                 changeSeconds: Double) {
        self.name = name
        self.account = account
        self.region = region
        self.server = server
        self.identity = identity
        self.events = events
        self.changeSeconds = max(0, changeSeconds)
        createdAt = Date()
        state = OSAllocatedUnfairLock(initialState: State())
    }

    /// Starts a cluster of `nodeCount` nodes in `account` and `region`: their listeners and the discovery endpoint's.
    static func start(name: String, nodeCount: Int, account: String, region: String, identity: DynamoDBStandInDAXIdentity?, server: DAXServer,
                      events: DynamoDBStandInEvents, changeSeconds: Double) async throws -> DynamoDBStandInDAXCluster {
        let cluster = DynamoDBStandInDAXCluster(name: name, account: account, region: region, server: server, identity: identity, events: events,
                                                changeSeconds: changeSeconds)
        cluster.state.withLock { state in
            state.primary = name + "-" + letters[0]
            state.events = [Event(date: cluster.createdAt, message: "Cluster created")]
        }
        do {
            for index in 0..<max(1, min(nodeCount, maximumNodes)) {
                var node = Node(id: name + "-" + letters[index], index: index, zone: region + ["a", "b", "c"][index % 3], createdAt: cluster.createdAt,
                                status: "available")
                node.listener = try await cluster.listen(node.id)
                let made = node
                cluster.state.withLock { $0.nodes.append(made) }
            }
            let discovery = try await DynamoDBStandInDAXListener.start(identity: identity, label: "dax-standin.\(name)") { [weak cluster] in
                guard let cluster else { return nil }
                return (cluster.server, cluster.server.nodes.first ?? DAXEndpoint(address: "127.0.0.1", port: cluster.port, role: .clusterEndpoint))
            }
            cluster.state.withLock { $0.discovery = discovery }
        } catch {
            cluster.stop()
            throw error
        }
        cluster.publishNodes()
        return cluster
    }

    /// A node's listener: each connection served by the cluster's server as that node (as it is then).
    private func listen(_ nodeID: String) async throws -> DynamoDBStandInDAXListener {
        try await DynamoDBStandInDAXListener.start(identity: identity, label: "dax-standin.\(nodeID)") { [weak self] in
            guard let self, let node = server.nodes.first(where: { $0.hostname == Self.hostname(nodeID) }) else { return nil }
            return (server, node)
        }
    }

    /// A node's host name: "puggledb-dax-a.localhost".
    static func hostname(_ nodeID: String) -> String {
        nodeID + ".localhost"
    }

    /// Stops every listener and change.
    func stop() {
        let (listeners, changes) = state.withLock { state in
            state.isStopped = true
            let listeners = [state.discovery].compactMap { $0 } + state.nodes.compactMap(\.listener)
            let changes = state.changes
            state.changes = []
            return (listeners, changes)
        }
        for change in changes { change.cancel() }
        for listener in listeners { listener.stop() }
    }

    // MARK: What it is now

    /// What the management API says of it.
    struct Description: Sendable {
        var status: String
        var nodes: [(node: Node, port: Int?)]
        var target: Int?
        var toRemove: [String]
        var primary: String
    }

    var description: Description {
        state.withLock { state in
            Description(status: state.status, nodes: state.nodes.map { ($0, $0.listener.map { Int($0.port) }) }, target: state.target,
                        toRemove: state.toRemove, primary: state.primary)
        }
    }

    var recordedEvents: [Event] { state.withLock { $0.events } }

    var tags: [String: String] { state.withLock { $0.tags } }

    func setTags(_ change: @Sendable (inout [String: String]) -> Void) {
        state.withLock { change(&$0.tags) }
    }

    /// Tells the server the nodes as `endpoints` lists them: the available ones, the primary first.
    private func publishNodes() {
        let endpoints = state.withLock { state -> [DAXEndpoint] in
            let available = state.nodes.filter { $0.status == "available" && $0.listener != nil }
            let ordered = available.filter { $0.id == state.primary } + available.filter { $0.id != state.primary }
            return ordered.map { node in
                DAXEndpoint(nodeID: node.index, hostname: Self.hostname(node.id), address: "127.0.0.1", port: Int(node.listener?.port ?? 0),
                            role: node.id == state.primary ? .leader : .replica, availabilityZone: node.zone, leaderSessionID: state.leaderSession)
            }
        }
        server.setNodes(endpoints)
    }

    private func note(_ message: String) {
        state.withLock { $0.events.append(Event(date: Date(), message: message)) }
    }

    private func recordState(from: String, to: String) {
        events.record(.state(resource: "dax:" + name, from: from, to: to))
    }

    // MARK: Changes

    /// IncreaseReplicationFactor: `count` nodes in all, the new ones in `zones` when given.
    func increase(to count: Int, zones: [String]) throws {
        let added = try state.withLock { state -> Result<[String], DynamoDBStandInServiceRefusal> in
            guard state.status == "available" else { return .failure(Self.notAvailable(name)) }
            let current = state.nodes.count
            guard count > current else {
                return .failure(DynamoDBStandInServiceRefusal(
                    code: "InvalidParameterValueException",
                    message: "The new replication factor \(count) must be greater than the current replication factor \(current)."))
            }
            guard count <= Self.maximumNodes else {
                return .failure(DynamoDBStandInServiceRefusal(code: "NodeQuotaForClusterExceededFault",
                                                              message: "A DAX cluster can have at most \(Self.maximumNodes) nodes."))
            }
            var added: [String] = []
            for _ in current..<count {
                guard let index = Self.letters.indices.first(where: { index in !state.nodes.contains { $0.index == index } }) else { break }
                let zone = added.count < zones.count ? zones[added.count] : region + ["a", "b", "c"][index % 3]
                let node = Node(id: name + "-" + Self.letters[index], index: index, zone: zone, createdAt: Date(), status: "creating")
                state.nodes.append(node)
                added.append(node.id)
            }
            state.status = "modifying"
            state.target = count
            state.events.append(Event(date: Date(), message: "Adding \(added.count) node(s) to the cluster"))
            return .success(added)
        }.get()
        recordState(from: "available", to: "modifying")
        schedule { cluster in await cluster.finishAdding(added) }
    }

    /// DecreaseReplicationFactor: `count` nodes in all, taking out `removing` when given (else the newest replicas).
    func decrease(to count: Int, removing: [String]) throws {
        try state.withLock { state -> Result<Void, DynamoDBStandInServiceRefusal> in
            guard state.status == "available" else { return .failure(Self.notAvailable(name)) }
            let current = state.nodes.count
            guard count < current, count >= 1 else {
                return .failure(DynamoDBStandInServiceRefusal(
                    code: "InvalidParameterValueException",
                    message: "The new replication factor \(count) must be less than the current replication factor \(current) and at least 1."))
            }
            var chosen = removing
            if let unknown = chosen.first(where: { id in !state.nodes.contains { $0.id == id } }) {
                return .failure(DynamoDBStandInServiceRefusal(code: "NodeNotFoundFault", message: "Node \(unknown) not found in cluster \(name)."))
            }
            if chosen.isEmpty {
                let primary = state.primary
                chosen = state.nodes.filter { $0.id != primary }.sorted { $0.index > $1.index }.prefix(current - count).map(\.id)
            } else if Set(chosen).count != current - count {
                return .failure(DynamoDBStandInServiceRefusal(
                    code: "InvalidParameterValueException",
                    message: "NodeIdsToRemove names \(Set(chosen).count) node(s), but going from \(current) to \(count) removes \(current - count)."))
            }
            state.status = "modifying"
            state.target = count
            state.toRemove = Array(Set(chosen)).sorted()
            state.events.append(Event(date: Date(), message: "Removing \(current - count) node(s) from the cluster"))
            return .success(())
        }.get()
        recordState(from: "available", to: "modifying")
        schedule { cluster in cluster.finishRemoving() }
    }

    /// RebootNode: the node's connections end, it takes none for a while, and a primary hands over to the next node.
    func reboot(_ nodeID: String) throws {
        let listener = try state.withLock { state -> Result<DynamoDBStandInDAXListener?, DynamoDBStandInServiceRefusal> in
            guard let index = state.nodes.firstIndex(where: { $0.id == nodeID }) else {
                return .failure(DynamoDBStandInServiceRefusal(code: "NodeNotFoundFault", message: "Node \(nodeID) not found in cluster \(name)."))
            }
            guard state.nodes[index].status != "creating" else { return .failure(Self.notAvailable(name)) }
            state.nodes[index].status = "rebooting"
            if state.primary == nodeID, let next = state.nodes.first(where: { $0.id != nodeID && $0.status == "available" }) {
                state.primary = next.id
                state.leaderSession += 1
                state.events.append(Event(date: Date(), message: "Node \(next.id) is now the primary"))
            }
            state.events.append(Event(date: Date(), message: "Rebooting node \(nodeID)"))
            return .success(state.nodes[index].listener)
        }.get()
        listener?.setAccepting(false)
        listener?.closeConnections()
        publishNodes()
        events.record(.state(resource: "dax:" + nodeID, from: "available", to: "rebooting"))
        schedule { cluster in cluster.finishRebooting(nodeID) }
    }

    private static func notAvailable(_ name: String) -> DynamoDBStandInServiceRefusal {
        DynamoDBStandInServiceRefusal(code: "InvalidClusterStateFault", message: "Cluster \(name) is not in available state.")
    }

    /// Runs `finish` once the change's time is up, unless the cluster stops first.
    private func schedule(_ finish: @escaping @Sendable (DynamoDBStandInDAXCluster) async -> Void) {
        let seconds = changeSeconds
        let task = Task { [weak self] in
            if seconds > 0 { try? await Task.sleep(for: .milliseconds(Int(seconds * 1000))) }
            guard !Task.isCancelled, let self, !state.withLock({ $0.isStopped }) else { return }
            await finish(self)
        }
        state.withLock { state in
            state.changes.removeAll { $0.isCancelled }
            state.changes.append(task)
        }
    }

    private func finishAdding(_ added: [String]) async {
        var listening: [String: DynamoDBStandInDAXListener] = [:]
        for id in added {
            if let listener = try? await listen(id) { listening[id] = listener }
        }
        let opened = listening
        let leftover = state.withLock { state -> [DynamoDBStandInDAXListener] in
            guard !state.isStopped else { return Array(opened.values) }
            for index in state.nodes.indices where added.contains(state.nodes[index].id) {
                if let listener = opened[state.nodes[index].id] {
                    state.nodes[index].listener = listener
                    state.nodes[index].status = "available"
                    state.events.append(Event(date: Date(), message: "Node \(state.nodes[index].id) added"))
                } else {
                    state.events.append(Event(date: Date(), message: "Node \(state.nodes[index].id) couldn't start"))
                }
            }
            state.nodes.removeAll { $0.listener == nil && added.contains($0.id) }
            state.status = "available"
            state.target = nil
            return []
        }
        for listener in leftover { listener.stop() }
        publishNodes()
        recordState(from: "modifying", to: "available")
    }

    private func finishRemoving() {
        let stopping = state.withLock { state -> [DynamoDBStandInDAXListener] in
            let toRemove = state.toRemove
            let removed = state.nodes.filter { toRemove.contains($0.id) }
            state.nodes.removeAll { toRemove.contains($0.id) }
            let primary = state.primary
            if !state.nodes.contains(where: { $0.id == primary }), let next = state.nodes.first(where: { $0.status == "available" }) ?? state.nodes.first {
                state.primary = next.id
                state.leaderSession += 1
                state.events.append(Event(date: Date(), message: "Node \(next.id) is now the primary"))
            }
            for node in removed { state.events.append(Event(date: Date(), message: "Node \(node.id) removed")) }
            state.toRemove = []
            state.status = "available"
            state.target = nil
            return removed.compactMap(\.listener)
        }
        for listener in stopping { listener.stop() }
        publishNodes()
        recordState(from: "modifying", to: "available")
    }

    private func finishRebooting(_ nodeID: String) {
        let listener = state.withLock { state -> DynamoDBStandInDAXListener? in
            guard let index = state.nodes.firstIndex(where: { $0.id == nodeID }), state.nodes[index].status == "rebooting" else { return nil }
            state.nodes[index].status = "available"
            state.events.append(Event(date: Date(), message: "Node \(nodeID) rebooted"))
            return state.nodes[index].listener
        }
        guard let listener else { return }
        listener.setAccepting(true)
        publishNodes()
        events.record(.state(resource: "dax:" + nodeID, from: "rebooting", to: "available"))
    }
}
