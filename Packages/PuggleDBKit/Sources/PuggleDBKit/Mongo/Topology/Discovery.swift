/// How discovery treats the seeds.
enum DiscoveryMode: Hashable, Sendable {
    /// The one seed alone, whatever it is.
    case single
    /// The one seed is a load balancer.
    case loadBalanced
    /// Follow the replica set's members, or use the routers.
    case discover
}

/// Finds the deployment behind the seeds: `hello` to every seed in parallel, then to the members
/// they name, round after round, until nothing new turns up. A pure state machine; `run` drives it.
///
/// Rules, simplified from MongoDB's discovery spec for an app without background monitoring:
/// routers (`msg: "isdbgrid"`) make a sharded cluster, and any of them will do; replica set
/// members must share the set name (the profile's, or the first one seen); a member that calls
/// itself by another name (`me`) is reached under that name instead; once a primary answers, its
/// member list is the truth; arbiters and hidden members never take operations.
struct Discovery {
    let mode: DiscoveryMode
    let seeds: [ServerAddress]
    let requiredSetName: String?

    private(set) var setName: String?
    private(set) var kind: TopologyKind?
    /// Servers that answered and belong to the topology.
    private(set) var servers: [ServerAddress: ServerDescription] = [:]
    /// Servers that couldn't be reached, and why.
    private(set) var failures: [ServerAddress: DatabaseError] = [:]
    /// Servers that answered but don't belong: standalones, another replica set, aliases.
    private(set) var excluded: [ServerAddress: String] = [:]
    /// The TLS version of the first connection that answered, for Test Connection.
    private(set) var firstTLSVersion: String?
    private(set) var firstAnswered: ServerAddress?
    private var standalones: [ServerDescription] = []
    private var contacted: Set<ServerAddress> = []
    private var pending: [ServerAddress]

    init(mode: DiscoveryMode, seeds: [ServerAddress], requiredSetName: String?) {
        self.mode = mode
        self.seeds = seeds
        self.requiredSetName = requiredSetName
        setName = requiredSetName
        pending = seeds
    }

    /// The most servers one discovery contacts, so a damaged member list can't make it go on and on.
    static let maxServers = 100

    /// The servers to contact next, never one already contacted.
    mutating func nextRound() -> [ServerAddress] {
        var round: [ServerAddress] = []
        for address in pending where !contacted.contains(address) && !round.contains(address) {
            guard contacted.count + round.count < Self.maxServers else { break }
            round.append(address)
        }
        pending = []
        contacted.formUnion(round)
        return round
    }

    mutating func absorb(_ address: ServerAddress, failure: DatabaseError) {
        failures[address] = failure
    }

    mutating func absorb(_ server: ServerDescription, tlsVersion: String?) {
        let address = server.address
        if firstAnswered == nil {
            firstAnswered = address
            firstTLSVersion = tlsVersion
        }
        switch mode {
        case .single:
            servers[address] = server
            kind = .single
        case .loadBalanced:
            servers[address] = server
            kind = .loadBalanced
        case .discover:
            absorbDiscovered(server)
        }
    }

    private mutating func absorbDiscovered(_ server: ServerDescription) {
        let address = server.address
        switch server.type {
        case .mongos:
            guard kind == nil || kind == .sharded else {
                excluded[address] = "it’s a router, not a member of replica set \(setName ?? "")"
                return
            }
            kind = .sharded
            servers[address] = server
        case .standalone, .loadBalancer:
            standalones.append(server)
            excluded[address] = "it’s a standalone server, not part of a replica set or sharded cluster"
        case .rsGhost:
            excluded[address] = "its replica set isn’t initiated yet"
        case .rsPrimary, .rsSecondary, .rsArbiter, .rsOther:
            guard kind != .sharded else {
                excluded[address] = "it’s a replica set member, but the other servers are routers"
                return
            }
            guard let name = server.setName else { return }
            if setName == nil { setName = name }
            guard name == setName else {
                excluded[address] = "it belongs to replica set \(name), not \(setName ?? "")"
                return
            }
            kind = .replicaSet
            if let me = server.me, me != address {
                // Reached under another name than the one the replica set uses: use that one.
                excluded[address] = "the replica set calls it \(me)"
                pending.append(me)
                pending.append(contentsOf: server.dataMembers)
                return
            }
            servers[address] = server
            pending.append(contentsOf: server.dataMembers)
        }
    }

    /// Whether another round has servers to contact.
    var hasPending: Bool {
        contacted.count < Self.maxServers && pending.contains { !contacted.contains($0) }
    }

    /// The server to sign in on before discovery finishes: the one operations most likely use.
    /// Arbiters and members without data hold no users.
    var authenticationTarget: ServerDescription? {
        let candidates = Array(servers.values) + (seeds.count == 1 ? standalones : [])
        func rank(_ type: ServerType) -> Int? {
            switch type {
            case .rsPrimary: 0
            case .mongos, .standalone, .loadBalancer: 1
            case .rsSecondary: 2
            case .rsOther: 3
            case .rsArbiter, .rsGhost: nil
            }
        }
        return candidates
            .compactMap { server in rank(server.type).map { (server, $0) } }
            .min { ($0.1, $0.0.roundTripTime) < ($1.1, $1.0.roundTripTime) }?.0
    }

    // MARK: Running

    /// What contacting one server gave.
    enum Probe: Sendable {
        case answered(ServerDescription, tlsVersion: String?)
        case failed(ServerAddress, DatabaseError)
    }

    /// Contacts the next round's servers in parallel and takes in their answers.
    mutating func runRound(with opener: ConnectionOpener) async throws {
        let round = nextRound()
        guard !round.isEmpty else { return }
        let probes = await withTaskGroup(of: Probe.self) { group in
            for address in round {
                group.addTask { await Self.probe(address, with: opener) }
            }
            var probes: [Probe] = []
            for await probe in group { probes.append(probe) }
            return probes
        }
        try Task.checkCancellation()
        // In the round's order, so the outcome doesn't depend on which server answered first.
        for address in round {
            for probe in probes {
                switch probe {
                case .answered(let server, let tlsVersion) where server.address == address: absorb(server, tlsVersion: tlsVersion)
                case .failed(let failed, let error) where failed == address: absorb(address, failure: error)
                default: continue
                }
            }
        }
    }

    /// Rounds until nothing new turns up.
    mutating func runToEnd(with opener: ConnectionOpener) async throws {
        while hasPending {
            try await runRound(with: opener)
        }
    }

    private static func probe(_ address: ServerAddress, with opener: ConnectionOpener) async -> Probe {
        do {
            let connection = try await opener.probe(address)
            let probe = Probe.answered(connection.server, tlsVersion: connection.tlsVersion)
            connection.close()
            return probe
        } catch {
            let mapped = ErrorMapping.databaseError(error) as? DatabaseError
            return .failed(address, mapped ?? .connection(message: "Couldn’t reach \(address): the attempt was stopped."))
        }
    }

    /// The deployment found, or why there's none to use.
    func topology() throws(DatabaseError) -> Topology {
        switch mode {
        case .single, .loadBalanced:
            guard let server = servers.values.first else { throw noServerError() }
            if let requiredSetName, mode == .single, server.setName != requiredSetName {
                let actual = server.setName.map { "replica set \($0)" } ?? server.type.displayName
                throw .configuration(message: "\(server.address) isn’t a member of replica set \(requiredSetName): it’s \(actual).")
            }
            return Topology(kind: kind ?? .single, setName: server.setName, servers: servers, members: [server.address])
        case .discover:
            switch kind {
            case .sharded?:
                let routers = seeds.filter { servers[$0] != nil } + servers.keys.filter { !seeds.contains($0) }.sorted()
                return Topology(kind: .sharded, setName: nil, servers: servers, members: routers)
            case .replicaSet?:
                // Members answered under names the set doesn't use, and its own names failed.
                guard !servers.isEmpty else { throw noServerError() }
                return replicaSetTopology()
            default:
                // A single seed that turns out to be a standalone is used alone, unless a replica
                // set was asked for.
                if requiredSetName == nil, seeds.count == 1, let standalone = standalones.first {
                    return Topology(kind: .single, setName: nil, servers: [standalone.address: standalone], members: [standalone.address])
                }
                throw noServerError()
            }
        }
    }

    private func replicaSetTopology() -> Topology {
        var servers = servers
        let primaries = servers.values.filter { $0.type == .rsPrimary }
        let members: [ServerAddress]
        if let primary = primaries.max(by: { Self.isOlderPrimary($0, than: $1) }) {
            // The primary's list is the truth: members it doesn't list are gone. A second
            // primary is a stale one that hasn't heard of the election yet.
            members = primary.allMembers
            let listed = Set(members)
            servers = servers.filter { listed.contains($0.key) && ($0.value.type != .rsPrimary || $0.key == primary.address) }
        } else {
            var seen: [ServerAddress] = []
            for server in self.servers.values.sorted(by: { $0.address < $1.address }) {
                for member in server.allMembers where !seen.contains(member) { seen.append(member) }
            }
            members = seen
        }
        return Topology(kind: .replicaSet, setName: setName, servers: servers, members: members)
    }

    /// The newer primary has the higher election ID, then the higher config version.
    private static func isOlderPrimary(_ lhs: ServerDescription, than rhs: ServerDescription) -> Bool {
        switch (lhs.electionID, rhs.electionID) {
        case let (left?, right?) where left != right: return left < right
        default: return (lhs.setVersion ?? 0) < (rhs.setVersion ?? 0)
        }
    }

    /// Why no server can be used: the reachable servers that don't belong, else the failures.
    private func noServerError() -> DatabaseError {
        if !excluded.isEmpty {
            let reasons = excluded.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "; ")
            let unreachable = failures.keys.sorted().map(\.description)
            var message = requiredSetName.map { "No server is a usable member of replica set \($0). " } ?? "No server can be used. "
            message += reasons + "."
            if !unreachable.isEmpty {
                message += " Couldn’t reach " + unreachable.joined(separator: ", ") + "."
                if excluded.values.contains(where: { $0.hasPrefix("the replica set calls it") }) {
                    message += " If those names only work inside the servers’ own network, connect to one host with directConnection=true."
                }
            }
            return .connection(message: message)
        }
        return Self.combined(failures, seeds: seeds)
    }

    /// One failure as it is; several as one sentence, preferring a certificate problem, which the
    /// person can fix, over plain unreachability.
    static func combined(_ failures: [ServerAddress: DatabaseError], seeds: [ServerAddress]) -> DatabaseError {
        let ordered = seeds.compactMap { address in failures[address].map { (address, $0) } }
            + failures.filter { !seeds.contains($0.key) }.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        if let configuration = ordered.first(where: { if case .configuration = $0.1 { true } else { false } }) {
            return configuration.1
        }
        guard ordered.count > 1 else { return ordered.first?.1 ?? .connection(message: "There’s no server to connect to.") }
        let reasons = ordered.map { $0.1.errorDescription ?? "\($0.0) failed." }.joined(separator: " ")
        return .connection(message: "Couldn’t reach any of the \(ordered.count) servers. \(reasons)")
    }
}
