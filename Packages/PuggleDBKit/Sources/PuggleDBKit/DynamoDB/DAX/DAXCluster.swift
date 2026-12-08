import Foundation

/// What a DAX connection's cluster looks like right now, for its status.
public struct DAXClusterStatus: Hashable, Sendable {
    /// The cluster endpoint, "my-cluster.abc123.dax-clusters.us-east-1.amazonaws.com:8111".
    public var clusterEndpoint: String
    public var usesTLS: Bool
    /// The nodes requests go to: the cluster's, or the cluster endpoint alone in single-endpoint mode.
    public var nodes: [DAXEndpoint]
    /// Every request goes to the cluster endpoint, because the nodes' own addresses can't be reached from this Mac (a
    /// local forward of the cluster endpoint only, say). Writes may then land on a replica.
    public var isSingleEndpoint: Bool
    /// When the nodes were last listed.
    public var listedAt: Date

    public init(clusterEndpoint: String, usesTLS: Bool, nodes: [DAXEndpoint], isSingleEndpoint: Bool, listedAt: Date) {
        self.clusterEndpoint = clusterEndpoint
        self.usesTLS = usesTLS
        self.nodes = nodes
        self.isSingleEndpoint = isSingleEndpoint
        self.listedAt = listedAt
    }
}

/// A DAX cluster's nodes: found through the cluster endpoint, listed again every 30 seconds while in use and at once
/// after a node fails or the cluster says it's recovering; writes go to the primary node, reads to any node, and a
/// request tried again goes to another node than the last try's.
///
/// Connections go to each node's own address, as `endpoints` lists it. When those can't be reached but the cluster
/// endpoint can (a forward of the cluster endpoint alone), every request goes to the cluster endpoint instead: single-
/// endpoint mode, shown in the connection's status.
actor DAXCluster {
    /// How often the nodes are listed again while the cluster is in use.
    static let refreshInterval: Duration = .seconds(30)

    let seed: DAXNode
    private let settings: DAXNodeSettings
    private let usesTLS: Bool
    private var nodes: [DAXNode] = []
    private var isSingleEndpoint = false
    private var listedAt = Date()
    private var listedClock = ContinuousClock.now
    private var failures: [String: Int] = [:]
    private var refreshTask: Task<Void, Never>?
    private var isClosed = false

    private init(seed: DAXNode, settings: DAXNodeSettings, usesTLS: Bool) {
        self.seed = seed
        self.settings = settings
        self.usesTLS = usesTLS
    }

    /// Finds the cluster's nodes through the cluster endpoint, and checks that the primary node can be reached on its
    /// own address; when it can't, the cluster is used in single-endpoint mode. Throws `DAXServerError`,
    /// `DAXTransportError` and the keys' errors when the cluster endpoint can't be used.
    static func discover(host: String, port: Int, usesTLS: Bool, settings: DAXNodeSettings) async throws -> DAXCluster {
        let seed = DAXNode(endpoint: DAXEndpoint(hostname: host, address: host, port: port, role: .clusterEndpoint), settings: settings)
        let cluster = DAXCluster(seed: seed, settings: settings, usesTLS: usesTLS)
        let endpoints = try await seed.endpoints()
        await cluster.adopt(endpoints, probe: true)
        return cluster
    }

    /// The node for a request: the primary for a write, any node for a read, not `avoiding` when there's another.
    func node(forWrite isWrite: Bool, avoiding: DAXNode?) -> DAXNode {
        refreshIfDue()
        guard !isSingleEndpoint, !nodes.isEmpty else { return seed }
        let healthy = nodes.filter { (failures[$0.endpoint.place] ?? 0) < 2 }
        guard !healthy.isEmpty else { return seed }
        var candidates = healthy
        if isWrite {
            let leaders = healthy.filter { $0.endpoint.role == .leader }
            if !leaders.isEmpty { candidates = leaders }
        }
        if let avoiding, candidates.count > 1 {
            candidates.removeAll { $0 === avoiding }
        } else if let avoiding, candidates.count == 1, candidates[0] === avoiding, healthy.count > 1 {
            candidates = healthy.filter { $0 !== avoiding }
        }
        return candidates.randomElement() ?? seed
    }

    /// A request on `node` couldn't reach it: list the nodes again soon.
    func failed(_ node: DAXNode) {
        failures[node.endpoint.place, default: 0] += 1
        refreshSoon()
    }

    /// A request on `node` got its reply.
    func succeeded(_ node: DAXNode) {
        if failures[node.endpoint.place] != nil { failures[node.endpoint.place] = nil }
    }

    /// The cluster said it's recovering: list the nodes again.
    func refreshSoon() {
        guard refreshTask == nil, !isClosed else { return }
        refreshTask = Task { [weak self] in
            await self?.refresh()
        }
    }

    private func refreshIfDue() {
        if ContinuousClock.now - listedClock >= Self.refreshInterval { refreshSoon() }
    }

    /// Lists the nodes again through any node that answers, the cluster endpoint last (first in single-endpoint mode,
    /// when the nodes' own addresses don't answer).
    func refresh() async {
        defer { refreshTask = nil }
        for node in isSingleEndpoint ? [seed] + nodes : nodes + [seed] {
            if let endpoints = try? await node.endpoints() {
                await adopt(endpoints, probe: isSingleEndpoint)
                return
            }
        }
    }

    /// Takes a new list of nodes: keeps the nodes still listed (and their connections), adds new ones and closes
    /// those gone. With `probe`, checks first that the nodes can be reached on their own addresses.
    private func adopt(_ endpoints: [DAXEndpoint], probe: Bool) async {
        listedAt = Date()
        listedClock = ContinuousClock.now
        guard !endpoints.isEmpty else {
            isSingleEndpoint = true
            return
        }
        var kept: [DAXNode] = []
        var known: [String: DAXNode] = [:]
        for node in nodes { known[node.endpoint.place] = node }
        for endpoint in endpoints {
            if let node = known.removeValue(forKey: endpoint.place), node.endpoint.role == endpoint.role {
                kept.append(node)
            } else {
                if let replaced = known.removeValue(forKey: endpoint.place) { await replaced.close() }
                kept.append(DAXNode(endpoint: endpoint, settings: settings))
            }
        }
        for gone in known.values { await gone.close() }
        nodes = kept
        failures = failures.filter { place, _ in kept.contains { $0.endpoint.place == place } }
        guard probe else { return }
        // A node's own address answers when the Mac is in the cluster's network (or the tunnel's SSH server is).
        let first = kept.first { $0.endpoint.role == .leader } ?? kept[0]
        do {
            _ = try await first.endpoints()
            isSingleEndpoint = false
        } catch {
            isSingleEndpoint = true
        }
    }

    /// The nodes as they are now.
    func status(clusterEndpoint: String) -> DAXClusterStatus {
        DAXClusterStatus(clusterEndpoint: clusterEndpoint, usesTLS: usesTLS, nodes: isSingleEndpoint || nodes.isEmpty ? [seed.endpoint] : nodes.map(\.endpoint),
                         isSingleEndpoint: isSingleEndpoint || nodes.isEmpty, listedAt: listedAt)
    }

    /// Closes every node's connections.
    func close() async {
        isClosed = true
        refreshTask?.cancel()
        for node in nodes { await node.close() }
        await seed.close()
    }
}
