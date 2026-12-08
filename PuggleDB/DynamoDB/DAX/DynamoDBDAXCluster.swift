import AppKit
import Observation
import PuggleDBKit

/// What a DynamoDB window knows about one DAX connection's cluster: the nodes the connection found through the cluster
/// endpoint (`DAXDataPlane.status()`: their addresses and roles, or the endpoint alone when the nodes can't be reached),
/// and what DAX's management API says (`DescribeClusters`: the cluster's status, its nodes and settings; its parameter
/// group's TTLs; its subnet group; its last two weeks of events; its tags). The explorer's DAX Cluster row and the DAX
/// Cluster tab both show it.
///
/// The nodes come over the cluster's own protocol; the rest from AWS with the connection's keys, which may be allowed
/// one and not the other, so each part says why it's missing. Adding, removing and restarting nodes go through the
/// management API too, then the cluster is asked again every few seconds while it's "modifying".
@Observable
final class DynamoDBDAXCluster {
    let connection: DynamoDBOpenConnection

    /// The nodes the connection found, with when.
    private(set) var discovery: DAXClusterStatus?
    /// The cluster as DescribeClusters describes it.
    private(set) var managed: DAXClusterDescription?
    /// The parameter group's settings.
    private(set) var parameters: [DAXClusterParameter] = []
    private(set) var subnetGroup: DAXSubnetGroup?
    private(set) var events: [DAXClusterEvent] = []
    private(set) var tags: [DAXTagPage.Tag] = []
    /// Why AWS's management API didn't describe the cluster (no permission, no such cluster…).
    private(set) var managementProblem: String?
    /// Why a part besides the description couldn't be read, by part ("Events").
    private(set) var partProblems: [String: String] = [:]
    private(set) var isLoading = false
    private(set) var loadedAt: Date?
    /// What the last change did, or why it failed.
    var note: (text: String, isFailure: Bool)?
    /// The change under way, followed until the cluster is available again.
    private(set) var following: String?

    /// The session it was read from: when the connection connects again, the nodes are found again.
    @ObservationIgnored private weak var readSession: DynamoDBSession?
    /// Which reading is the latest: one replaced by another leaves the spinner to it.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var followTask: Task<Void, Never>?

    init(connection: DynamoDBOpenConnection) {
        self.connection = connection
    }

    /// The cluster's name: the connection's setting, else the endpoint's first label.
    var name: String {
        let own = connection.profile.dax?.effectiveClusterName ?? ""
        return own.isEmpty ? (managed?.name ?? "DAX") : own
    }

    /// The data plane, when the connection is connected through DAX.
    var dataPlane: DAXDataPlane? { connection.session?.dataPlane as? DAXDataPlane }

    /// A few words for the explorer's row: the cluster's status and its nodes.
    var summary: String {
        if let managed {
            let nodes = managed.totalNodes.map { "\($0) node" + ($0 == 1 ? "" : "s") }
            return [managed.status, nodes].compactMap { $0 }.joined(separator: " · ")
        }
        if let discovery {
            if discovery.isSingleEndpoint { return "endpoint only" }
            return "\(discovery.nodes.count) node" + (discovery.nodes.count == 1 ? "" : "s")
        }
        return ""
    }

    // MARK: Reading

    /// Reads what's missing, once per session: the explorer and the tab call it as they show the cluster.
    func loadIfNeeded() {
        guard let session = connection.session else { return }
        if readSession !== session || (loadedAt == nil && !isLoading) { load() }
    }

    /// Reads it all again: the nodes the connection knows, then the management API's parts.
    func load(findingNodesAgain: Bool = false) {
        loadTask?.cancel()
        guard let session = connection.session else { return }
        readSession = session
        generation += 1
        let reading = generation
        isLoading = true
        connection.treeChanged()
        loadTask = Task { [weak self] in
            await self?.read(session, findingNodesAgain: findingNodesAgain, reading: reading)
        }
    }

    private func read(_ session: DynamoDBSession, findingNodesAgain: Bool, reading: Int) async {
        defer {
            if generation == reading {
                isLoading = false
                loadedAt = Date()
                connection.treeChanged()
            }
        }
        if let plane = session.dataPlane as? DAXDataPlane {
            if findingNodesAgain { await plane.refreshNodes() }
            discovery = await plane.status()
        }
        guard !Task.isCancelled else { return }
        let client = session.client
        do {
            let cluster = try await DAXManagement.cluster(named: name, client: client)
            managed = cluster
            managementProblem = nil
        } catch is CancellationError {
            return
        } catch {
            if connection.noteFailure(error) { return }
            managed = nil
            managementProblem = Self.problem(error)
            return
        }
        partProblems = [:]
        guard let cluster = managed else { return }
        await readPart("Settings") {
            if let group = cluster.parameterGroup { parameters = try await DAXManagement.parameters(group: group, client: client) }
        }
        await readPart("Subnet group") {
            if let group = cluster.subnetGroup { subnetGroup = try await client.send(DAXDescribeSubnetGroupsRequest(subnetGroupNames: [group])).first }
        }
        await readPart("Events") { events = try await DAXManagement.events(cluster: cluster.name, client: client) }
        await readPart("Tags") {
            if let arn = cluster.arn { tags = try await DAXManagement.tags(arn: arn, client: client) }
        }
    }

    private func readPart(_ part: String, _ body: () async throws -> Void) async {
        do {
            try await body()
        } catch is CancellationError {
            return
        } catch {
            partProblems[part] = Self.problem(error)
        }
    }

    /// An error from the management API in words: AWS's own, and for a refused permission which one is needed.
    static func problem(_ error: any Error) -> String {
        if let error = error as? DynamoDBError {
            if error.code == "AccessDeniedException" || error.code.hasSuffix("AccessDenied") {
                return "The connection’s AWS identity may not use DAX’s management API (\(error.service.actionPrefix):\(error.operation)): "
                    + error.message + " The nodes and their items work without it."
            }
            if error.code == "ClusterNotFoundFault" {
                return "DAX has no cluster of that name in this region: " + error.message
                    + " Set the cluster’s name in the connection’s settings when its endpoint doesn’t start with it."
            }
        }
        return DynamoDBOpenConnection.message(error)
    }

    // MARK: Changes

    /// Why a change can't be made now; nil when it can.
    func refusal(of change: DynamoDBDAXChange.Kind) -> String? {
        if connection.isReadOnly { return "The connection is read-only." }
        guard connection.session != nil else { return "Connect first." }
        guard let managed else { return "PuggleDB hasn’t read the cluster from AWS yet." }
        if !managed.isAvailable { return "DAX changes a cluster only while it’s available; it’s \(managed.status ?? "busy") now." }
        let total = managed.totalNodes ?? managed.nodes.count
        switch change {
        case .addNodes where total >= DAXManagement.maximumNodes:
            return "The cluster has \(DAXManagement.maximumNodes) nodes, the most DAX allows."
        case .removeNodes where total <= 1:
            return "The cluster has one node, the fewest it can have."
        default:
            return nil
        }
    }

    /// Sends a change, then follows the cluster until it's available again.
    func perform(_ request: some DynamoDBRequest, describing words: String) async {
        guard let session = connection.session else { return }
        do {
            _ = try await session.client.send(request)
            note = (words + " DAX is making the change; the cluster is “modifying” until it’s done.", false)
            follow(words)
        } catch is CancellationError {
            return
        } catch {
            if connection.noteFailure(error) { return }
            note = (Self.problem(error), true)
        }
        load()
    }

    /// Asks again every few seconds while the cluster isn't available, for up to half an hour, then finds the nodes
    /// again.
    private func follow(_ words: String) {
        followTask?.cancel()
        following = words
        followTask = Task { [weak self] in
            for _ in 0..<360 {
                try? await Task.sleep(for: DynamoDBDAXCluster.followInterval)
                guard let self, !Task.isCancelled else { return }
                guard let session = connection.session else { break }
                if let cluster = try? await DAXManagement.cluster(named: name, client: session.client) {
                    managed = cluster
                    connection.treeChanged()
                    if cluster.isAvailable { break }
                }
            }
            guard let self, !Task.isCancelled else { return }
            following = nil
            load(findingNodesAgain: true)
        }
    }

    /// How often a change is followed; the self-test shortens it.
    static var followInterval: Duration = .seconds(5)

    /// Stops reading and following (the tab closed, or the connection went away).
    func stop() {
        loadTask?.cancel()
        followTask?.cancel()
        following = nil
    }

    // MARK: Nodes

    /// The management API's node for a node the connection found: the one whose endpoint's host is its host name, or
    /// whose ID is its host name's first label.
    func managedNode(for endpoint: DAXEndpoint) -> DAXManagedNode? {
        guard let nodes = managed?.nodes else { return nil }
        let host = endpoint.hostname ?? ""
        let firstLabel = host.split(separator: ".").first.map(String.init) ?? ""
        return nodes.first { $0.endpoint?.address == host || $0.endpoint?.address == endpoint.address || (!firstLabel.isEmpty && $0.nodeID == firstLabel) }
    }

    /// The node the connection found for a management API node.
    func discovered(_ node: DAXManagedNode) -> DAXEndpoint? {
        discovery?.nodes.first { managedNode(for: $0)?.nodeID == node.nodeID }
    }

    /// Each found node's role in words: "primary" or "replica".
    static func role(_ endpoint: DAXEndpoint) -> String {
        switch endpoint.role {
        case .leader: "primary"
        case .replica: "replica"
        case .clusterEndpoint: "cluster endpoint"
        case .unknown(let value): "role \(value)"
        }
    }
}

/// Each DAX connection's cluster, kept while the connection is in a window: one that's gone (disconnected, its window
/// closed) is let go of, and its reading stopped, the next time a cluster is asked for.
enum DynamoDBDAXClusters {
    private static var clusters: [ObjectIdentifier: DynamoDBDAXCluster] = [:]

    /// The cluster of a DAX connection; nil for one that isn't.
    static func cluster(for connection: DynamoDBOpenConnection) -> DynamoDBDAXCluster? {
        for (key, cluster) in clusters where !isOpen(cluster.connection) {
            cluster.stop()
            clusters[key] = nil
        }
        guard connection.profile.deployment == .dax else { return nil }
        if let known = clusters[ObjectIdentifier(connection)] { return known }
        let made = DynamoDBDAXCluster(connection: connection)
        clusters[ObjectIdentifier(connection)] = made
        return made
    }

    /// Whether a connection is still in its window.
    private static func isOpen(_ connection: DynamoDBOpenConnection) -> Bool {
        connection.workspace?.connection(connection.id) === connection
    }
}
