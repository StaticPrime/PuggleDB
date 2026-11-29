import AppKit
import Observation
import PuggleDBKit

/// A Cluster Details tab's state (Tools area): the cluster's state and slots (`CLUSTER INFO`), its primaries with
/// their replicas, and each node's numbers, read every 5 seconds while the tab shows and its window is on screen
/// (`RedisClusterDetailsPoller`). When a read fails the last details stay, a quiet notice says so once, and the poller
/// waits longer each time until the cluster answers again.
@Observable
final class RedisClusterModel: RedisTabModel {
    /// What the chart compares between primaries.
    enum Measure: String, CaseIterable, Identifiable {
        case keys, memory, commands
        var id: Self { self }

        var title: String {
            switch self {
            case .keys: "Keys"
            case .memory: "Memory"
            case .commands: "Commands/s"
            }
        }
    }

    let connection: RedisOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?

    /// The newest details read.
    private(set) var details: RedisClusterDetails?
    /// Why the latest read failed; the details shown are then the last ones read.
    private(set) var problem: String?
    /// Reads that failed in a row.
    private(set) var failures = 0
    /// When the next read comes.
    private(set) var nextRead: Date?
    var measure = Measure.keys

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var isVisible = false
    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored private var session: ObjectIdentifier?

    init(connection: RedisOpenConnection) {
        self.connection = connection
        observer = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] note in
            let window = (note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated { self?.windowChanged(window) }
        }
    }

    /// Whether the connection is a cluster's.
    var isCluster: Bool { connection.isCluster }

    /// The primaries, each with its replicas beneath, in slot order.
    var shards: [RedisClusterDetails.Shard] { details?.shards ?? [] }

    // MARK: Polling

    /// Starts reading (at once, then every 5 seconds), unless it already is.
    private func start() {
        guard isCluster, isVisible, RedisWindowVisibility.isVisible(hostWindow), let session = connection.session else { return }
        if task != nil, self.session == ObjectIdentifier(session) { return }
        task?.cancel()
        self.session = ObjectIdentifier(session)
        let updates = RedisClusterDetailsPoller(session: session).updates()
        task = Task { [weak self] in
            for await update in updates {
                guard let self, !Task.isCancelled else { return }
                self.apply(update)
            }
        }
    }

    private func stop() {
        task?.cancel()
        task = nil
        session = nil
    }

    private func apply(_ update: RedisClusterDetailsUpdate) {
        if let details = update.details { self.details = details }
        failures = update.consecutiveFailures
        problem = update.problem
        let seconds = Double(update.nextPoll.components.seconds) + Double(update.nextPoll.components.attoseconds) / 1e18
        nextRead = Date().addingTimeInterval(seconds)
    }

    private func windowChanged(_ id: ObjectIdentifier?) {
        guard let window = hostWindow, id == ObjectIdentifier(window) else { return }
        if RedisWindowVisibility.isVisible(window) { start() } else { stop() }
    }

    // MARK: The tab

    func appear() {
        isVisible = true
        start()
    }

    func disappear() {
        isVisible = false
        stop()
    }

    /// Refresh: reads at once, and every 5 seconds from then on.
    func refresh() {
        stop()
        start()
    }

    func close() {
        stop()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }

    #if DEBUG
    /// Shows made-up details of a three-shard cluster, for screenshots of the tab (the sample server isn't a cluster).
    func showSample() {
        details = RedisClusterModel.sampleDetails()
        problem = nil
    }
    #endif
}

#if DEBUG
extension RedisClusterModel {
    /// A made-up healthy cluster: three primaries, each with a replica.
    static func sampleDetails() -> RedisClusterDetails {
        let nodesText = """
        1a2b3c 10.0.0.11:6379@16379 myself,master - 0 0 1 connected 0-5460
        4d5e6f 10.0.0.12:6379@16379 master - 0 1700000000000 2 connected 5461-10922
        7a8b9c 10.0.0.13:6379@16379 master - 0 1700000000000 3 connected 10923-16383
        aa11bb 10.0.0.21:6379@16379 slave 1a2b3c 0 1700000000000 1 connected
        cc22dd 10.0.0.22:6379@16379 slave 4d5e6f 0 1700000000000 2 connected
        ee33ff 10.0.0.23:6379@16379 slave 7a8b9c 0 1700000000000 3 connected
        """
        var nodes = RedisClusterDetails.parseNodes(nodesText)
        let numbers: [String: (keys: Int, memory: Int64, ops: Double, clients: Int, offset: Int64)] = [
            "1a2b3c": (41_220, 9_812_440, 1_204, 38, 98_412_330), "4d5e6f": (40_870, 9_604_112, 1_166, 35, 97_220_110),
            "7a8b9c": (42_015, 10_022_908, 1_251, 41, 99_004_870), "aa11bb": (41_220, 9_790_000, 12, 3, 98_412_100),
            "cc22dd": (40_870, 9_590_000, 9, 3, 97_219_400), "ee33ff": (42_015, 10_010_000, 14, 3, 99_004_870),
        ]
        for index in nodes.indices {
            guard let number = numbers[nodes[index].id] else { continue }
            let replica = nodes[index].role == .replica
            let info = """
            # Server
            redis_version:8.2.1
            uptime_in_seconds:\(replica ? 1_204_000 : 1_310_400)
            # Clients
            connected_clients:\(number.clients)
            # Memory
            used_memory:\(number.memory)
            # Stats
            instantaneous_ops_per_sec:\(Int(number.ops))
            instantaneous_input_kbps:\(String(format: "%.2f", number.ops / 18))
            instantaneous_output_kbps:\(String(format: "%.2f", number.ops / 9))
            keyspace_hits:91234
            keyspace_misses:4021
            # Replication
            role:\(replica ? "slave" : "master")
            \(replica ? "master_link_status:up\nslave_repl_offset:\(number.offset)" : "master_repl_offset:\(number.offset)")
            # Keyspace
            db0:keys=\(number.keys),expires=1200,avg_ttl=0
            """
            nodes[index].stats = RedisClusterNodeStats(info: RedisInfo(parsing: info))
        }
        let primaries = nodes.filter { $0.role == .primary }
        let shards = primaries.map { primary in
            var replicas = nodes.filter { $0.primaryID == primary.id }
            for index in replicas.indices {
                replicas[index].replicationLag = max(0, (primary.stats?.replicationOffset ?? 0) - (replicas[index].stats?.replicationOffset ?? 0))
            }
            return RedisClusterDetails.Shard(primary: primary, replicas: replicas)
        }
        let info = RedisClusterDetails.Info(parsing: """
        cluster_state:ok
        cluster_slots_assigned:16384
        cluster_slots_ok:16384
        cluster_slots_pfail:0
        cluster_slots_fail:0
        cluster_known_nodes:6
        cluster_size:3
        cluster_current_epoch:6
        cluster_my_epoch:1
        """)
        return RedisClusterDetails(info: info, shards: shards, version: RedisVersion(8, 2, 1), uptimeSeconds: 1_310_400, user: "default")
    }
}
#endif
