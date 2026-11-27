/// What a session needs to find and reach its servers again.
struct ClusterSettings: Sendable {
    var seeds: [ServerAddress]
    var mode: DiscoveryMode
    /// The profile's or the DNS record's replica set name; after the first discovery, the set
    /// found is required too, so a rediscovery never wanders to another set.
    var replicaSetName: String?
    var serverSelectionTimeout: Duration
    var maxPoolSize: Int
}

/// A session's view of the deployment: the topology found by the last discovery, and a pool of
/// connections to each server it uses. Discovery runs again when an operation hits a network or
/// "not primary" error, or when no server suits an operation; concurrent requests share one run.
actor Cluster {
    /// How long to wait between discoveries while no server suits an operation (an election).
    static let rediscoveryInterval = Duration.milliseconds(500)

    let settings: ClusterSettings
    let opener: ConnectionOpener
    private(set) var topology: Topology
    private var pools: [ServerAddress: ConnectionPool] = [:]
    private var rediscovery: Task<Topology, any Error>?
    private var isClosed = false
    private var version = ""
    private let summaryBox: LockedValue<ServerSummary>

    init(settings: ClusterSettings, opener: ConnectionOpener, topology: Topology) {
        self.settings = settings
        self.opener = opener
        self.topology = topology
        summaryBox = LockedValue(topology.summary(version: "", selected: nil))
    }

    /// The summary the session shows, readable without waiting.
    nonisolated var summary: ServerSummary { summaryBox.value }

    func setVersion(_ version: String) {
        self.version = version
        summaryBox.set(topology.summary(version: version, selected: nil))
    }

    /// The pool for a server, made on first use.
    func pool(for address: ServerAddress) -> ConnectionPool {
        if let pool = pools[address] { return pool }
        let opener = opener
        let pool = ConnectionPool(address: address, maxSize: settings.maxPoolSize) {
            try await opener.open(address)
        }
        pools[address] = pool
        return pool
    }

    /// The pool for a server the topology still has, without making one.
    func existingPool(for address: ServerAddress) -> ConnectionPool? {
        pools[address]
    }

    /// Lends a connection opened elsewhere (Test Connection's signed-in one) to its server's pool,
    /// when the topology uses that server; closes it otherwise.
    func adopt(_ connection: WireConnection) async {
        guard !isClosed, topology.servers[connection.address] != nil else {
            connection.close()
            return
        }
        await pool(for: connection.address).adopt(connection)
    }

    /// The server for an operation, and its pool. While no server suits it (a replica set
    /// without a primary, say), discovery runs again every half second until the server
    /// selection timeout passes.
    func select(_ need: SelectionNeed) async throws -> (Selection, ConnectionPool) {
        let clock = ContinuousClock()
        let start = clock.now
        var lastFailure: DatabaseError?
        while true {
            guard !isClosed else { throw CancellationError() }
            try Task.checkCancellation()
            if let selection = topology.select(need) {
                return (selection, pool(for: selection.server.address))
            }
            guard start.duration(to: clock.now) < settings.serverSelectionTimeout else {
                var message = topology.unavailableReason(for: need)
                if let detail = lastFailure?.errorDescription { message += " " + detail }
                throw DatabaseError.connection(message: message)
            }
            try await Task.sleep(for: Self.rediscoveryInterval)
            do {
                try await rediscover()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastFailure = ErrorMapping.databaseError(error) as? DatabaseError
            }
        }
    }

    /// Finds the deployment again from the seeds and every member known so far. Requests that
    /// arrive while one runs wait for it instead of starting another.
    func rediscover() async throws {
        guard !isClosed else { throw CancellationError() }
        let task: Task<Topology, any Error>
        if let running = rediscovery {
            task = running
        } else {
            var seeds = settings.seeds
            for member in topology.members + topology.servers.keys.sorted() where !seeds.contains(member) {
                seeds.append(member)
            }
            let mode = settings.mode
            let setName = settings.replicaSetName ?? topology.setName
            let opener = opener
            task = Task {
                var discovery = Discovery(mode: mode, seeds: seeds, requiredSetName: setName)
                try await discovery.runToEnd(with: opener)
                return try discovery.topology()
            }
            rediscovery = task
        }
        let result = await task.result
        if rediscovery == task { rediscovery = nil }
        apply(try result.get())
    }

    /// After a network error, the server's other connections are suspect too.
    func noteNetworkFailure(at address: ServerAddress) async {
        await pools[address]?.clear()
    }

    /// Closes every pool: operations still running end, and later ones throw `CancellationError`.
    func close() async {
        guard !isClosed else { return }
        isClosed = true
        rediscovery?.cancel()
        let all = Array(pools.values)
        pools = [:]
        for pool in all { await pool.close() }
    }

    private func apply(_ new: Topology) {
        guard !isClosed else { return }
        let kept = Set(new.servers.keys).union(new.members)
        for (address, pool) in pools where !kept.contains(address) {
            pools[address] = nil
            Task { await pool.close() }
        }
        topology = new
        summaryBox.set(new.summary(version: version, selected: nil))
    }
}
