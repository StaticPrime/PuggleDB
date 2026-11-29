import Foundation

// MARK: Details

/// A cluster at a glance: `CLUSTER INFO`’s summary, every node from `CLUSTER SHARDS` (Redis 7.0 and later) and
/// `CLUSTER NODES`, each node’s own numbers from its `INFO`, and replicas grouped under their primaries.
public struct RedisClusterDetails: Hashable, Sendable {
    /// `CLUSTER INFO`: the cluster’s state as the node asked sees it.
    public struct Info: Hashable, Sendable {
        /// "ok", or "fail" when some slots aren’t served.
        public var state: String
        /// Slots a primary serves.
        public var slotsAssigned: Int
        /// Slots served by nodes that are up.
        public var slotsOK: Int
        /// Slots served by nodes some other node can’t reach (`cluster_slots_pfail`).
        public var slotsPossiblyFailing: Int
        /// Slots served by nodes the cluster agrees have failed (`cluster_slots_fail`).
        public var slotsFailing: Int
        /// Nodes the node asked knows of, itself included.
        public var knownNodes: Int
        /// Primaries serving at least one slot.
        public var size: Int
        /// The cluster’s newest configuration epoch.
        public var currentEpoch: Int64
        /// The configuration epoch of the node asked.
        public var myEpoch: Int64
        /// Cluster bus messages the node asked has sent.
        public var messagesSent: Int64
        /// Cluster bus messages the node asked has received.
        public var messagesReceived: Int64
        /// Every line, in the server’s order.
        public var fields: [RedisInfo.Field]

        /// Reads `CLUSTER INFO`’s text.
        public init(parsing text: String) {
            let info = RedisInfo(parsing: text)
            fields = info.sections.flatMap(\.fields)
            func int(_ name: String) -> Int { Int(info[name] ?? "") ?? 0 }
            func int64(_ name: String) -> Int64 { Int64(info[name] ?? "") ?? 0 }
            state = info["cluster_state"] ?? "unknown"
            slotsAssigned = int("cluster_slots_assigned")
            slotsOK = int("cluster_slots_ok")
            slotsPossiblyFailing = int("cluster_slots_pfail")
            slotsFailing = int("cluster_slots_fail")
            knownNodes = int("cluster_known_nodes")
            size = int("cluster_size")
            currentEpoch = int64("cluster_current_epoch")
            myEpoch = int64("cluster_my_epoch")
            messagesSent = int64("cluster_stats_messages_sent")
            messagesReceived = int64("cluster_stats_messages_received")
        }

        /// Whether every slot is served.
        public var isOK: Bool { state == "ok" }
        /// Slots no primary serves.
        public var slotsUnassigned: Int { RedisSlots.count - slotsAssigned }
    }

    /// How a node is doing.
    public enum Health: String, Hashable, Sendable {
        case online
        /// Another node can’t reach it, and the cluster hasn’t agreed yet that it failed (`fail?`).
        case possiblyFailing
        /// The cluster agrees it failed (`fail`).
        case failed
        /// It’s loading its data after a restart.
        case loading
        /// It’s still joining (`handshake`) or has no known address (`noaddr`).
        case unknown
    }

    /// A slot on its way from one node to another.
    public struct SlotMove: Hashable, Sendable {
        /// The slot’s number.
        public var slot: Int
        /// The other node: where the slot is going, or where it’s coming from.
        public var nodeID: String

        public init(slot: Int, nodeID: String) {
            self.slot = slot
            self.nodeID = nodeID
        }
    }

    /// A node of the cluster.
    public struct Node: Hashable, Sendable, Identifiable {
        /// The node’s ID.
        public var id: String
        /// Its address for clients: the IP, or the endpoint the cluster prefers (`cluster-preferred-endpoint-type`).
        public var host: String
        /// Its port for clients.
        public var port: Int
        /// Its cluster bus port.
        public var busPort: Int?
        /// The host name it announces (Redis 7.0 and later).
        public var hostname: String?
        /// Its TLS port, when it has one.
        public var tlsPort: Int?
        /// A primary, or a replica of `primaryID`.
        public var role: RedisNode.Role
        /// A replica’s primary.
        public var primaryID: String?
        /// The flags `CLUSTER NODES` gives it: "myself", "master", "slave", "fail?", "fail", "handshake", "noaddr",
        /// "nofailover"…
        public var flags: [String]
        /// When the node asked last pinged it; nil for never (or for itself).
        public var pingSent: Date?
        /// When the node asked last heard back from it; nil for never (or for itself).
        public var pongReceived: Date?
        /// Its configuration epoch.
        public var configEpoch: Int64?
        /// Whether the node asked has a working cluster bus link to it.
        public var isLinkConnected: Bool?
        /// The slots it serves, as ranges.
        public var slots: [ClosedRange<Int>]
        /// Slots it’s handing over to other nodes.
        public var migrating: [SlotMove]
        /// Slots it’s taking over from other nodes.
        public var importing: [SlotMove]
        /// How it’s doing.
        public var health: Health
        /// Its replication offset as `CLUSTER SHARDS` reports it.
        public var replicationOffset: Int64?
        /// Its own numbers, from its INFO; nil when they couldn’t be read.
        public var stats: RedisClusterNodeStats?
        /// Why its numbers couldn’t be read.
        public var statsProblem: String?
        /// For a replica: how many bytes of its primary’s replication stream it hasn’t applied yet.
        public var replicationLag: Int64?

        public init(id: String, host: String, port: Int, busPort: Int? = nil, hostname: String? = nil, tlsPort: Int? = nil, role: RedisNode.Role = .primary,
                    primaryID: String? = nil, flags: [String] = [], pingSent: Date? = nil, pongReceived: Date? = nil, configEpoch: Int64? = nil,
                    isLinkConnected: Bool? = nil, slots: [ClosedRange<Int>] = [], migrating: [SlotMove] = [], importing: [SlotMove] = [],
                    health: Health = .online, replicationOffset: Int64? = nil) {
            self.id = id
            self.host = host
            self.port = port
            self.busPort = busPort
            self.hostname = hostname
            self.tlsPort = tlsPort
            self.role = role
            self.primaryID = primaryID
            self.flags = flags
            self.pingSent = pingSent
            self.pongReceived = pongReceived
            self.configEpoch = configEpoch
            self.isLinkConnected = isLinkConnected
            self.slots = slots
            self.migrating = migrating
            self.importing = importing
            self.health = health
            self.replicationOffset = replicationOffset
        }

        /// "172.18.0.6:6379", with brackets for an IPv6 address.
        public var address: String { (host.contains(":") ? "[\(host)]" : host) + ":\(port)" }
        /// The node answering `CLUSTER NODES`.
        public var isMyself: Bool { flags.contains("myself") }
        /// How many slots it serves.
        public var slotCount: Int { slots.reduce(0) { $0 + $1.count } }
    }

    /// A primary and its replicas.
    public struct Shard: Hashable, Sendable, Identifiable {
        /// The primary, which serves the shard’s slots.
        public var primary: Node
        /// Its replicas, in address order.
        public var replicas: [Node]

        public var id: String { primary.id }

        public init(primary: Node, replicas: [Node] = []) {
            self.primary = primary
            self.replicas = replicas
        }
    }

    /// `CLUSTER INFO` from the node asked.
    public var info: Info
    /// Primaries in slot order (those without slots last), each with its replicas in address order.
    public var shards: [Shard]
    /// Replicas whose primary isn’t among the nodes listed.
    public var otherNodes: [Node]
    /// The first primary’s version.
    public var version: RedisVersion?
    /// How long the node that has run longest has run, in seconds.
    public var uptimeSeconds: Int64?
    /// The ACL user PuggleDB signed in as ("default" for none).
    public var user: String
    /// When the details were read.
    public var date: Date

    public init(info: Info, shards: [Shard], otherNodes: [Node] = [], version: RedisVersion? = nil, uptimeSeconds: Int64? = nil, user: String = "default",
                date: Date = Date()) {
        self.info = info
        self.shards = shards
        self.otherNodes = otherNodes
        self.version = version
        self.uptimeSeconds = uptimeSeconds
        self.user = user
        self.date = date
    }

    /// Every node: each primary followed by its replicas, then the others.
    public var nodes: [Node] { shards.flatMap { [$0.primary] + $0.replicas } + otherNodes }

    /// Reads the cluster’s details. Nodes PuggleDB isn’t connected to (an address that isn’t reachable from this Mac)
    /// are listed without numbers. Throws `RedisClusterDetailsError.notACluster` for a connection to a single server.
    public static func fetch(session: any RedisSession) async throws -> RedisClusterDetails {
        guard await session.topology.isCluster else { throw RedisClusterDetailsError.notACluster }
        let info = Info(parsing: RedisMonitorSupport.text(try await session.send(RedisCommand("CLUSTER", "INFO"), database: 0)) ?? "")
        var nodes = try await listNodes(session: session)

        var known = await session.topology.nodes
        if nodes.contains(where: { match($0, in: known) == nil && $0.health != .failed }) {
            try? await session.refreshTopology()
            known = await session.topology.nodes
        }
        let targets = nodes.map { match($0, in: known) }
        let outcomes = await RedisMonitorSupport.eachNode(targets.compactMap { $0 }) { node in
            RedisClusterNodeStats(info: RedisInfo(parsing: RedisMonitorSupport.text(try await session.send(RedisCommand("INFO"), database: 0, on: node)) ?? ""))
        }
        var stats: [String: Result<RedisClusterNodeStats, any Error>] = [:]
        for (node, result) in outcomes { stats[node.address] = result }
        for index in nodes.indices {
            guard let target = targets[index], let result = stats[target.address] else {
                nodes[index].statsProblem = "PuggleDB isn’t connected to this node, so its numbers aren’t shown."
                continue
            }
            switch result {
            case .success(let value): nodes[index].stats = value
            case .failure(let error):
                if error is CancellationError { throw error }
                nodes[index].statsProblem = RedisMonitorSupport.describe(error)
            }
        }
        return assemble(info: info, nodes: nodes, server: session.server, user: session.profile.username, date: Date())
    }

    // MARK: Reading replies

    /// `CLUSTER NODES`’ text, a node per line:
    /// `<id> <ip:port@cport[,hostname]> <flags> <primary> <ping-sent> <pong-received> <epoch> <link-state> <slot>…`, where a
    /// slot is `0-5460`, `5461`, `[100->-<node>]` (migrating) or `[100-<-<node>]` (importing).
    public static func parseNodes(_ text: String) -> [Node] {
        text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }).compactMap { line in
            let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard parts.count >= 8 else { return nil }
            var node = Node(id: parts[0], host: "", port: 0)
            parseAddress(parts[1], into: &node)
            node.flags = parts[2].split(separator: ",").map(String.init)
            node.primaryID = parts[3] == "-" ? nil : parts[3]
            node.pingSent = date(milliseconds: parts[4])
            node.pongReceived = date(milliseconds: parts[5])
            node.configEpoch = Int64(parts[6])
            node.isLinkConnected = parts[7] == "connected"
            if node.flags.contains("master") {
                node.role = .primary
            } else if node.flags.contains("slave") || node.primaryID != nil {
                node.role = .replica
            }
            node.health = health(flags: node.flags)
            for slot in parts.dropFirst(8) { parseSlot(slot, into: &node) }
            return node
        }
    }

    /// `CLUSTER SHARDS`’ reply: each shard’s slots (start and end, pairwise) and its nodes, whose slots are the
    /// primary’s.
    static func parseShards(_ reply: RedisValue) -> [Node] {
        guard let shards = reply.elements else { return [] }
        var nodes: [Node] = []
        for shard in shards {
            let bounds = (shard.field("slots")?.elements ?? []).compactMap { $0.int }.map { Int($0) }
            let ranges = stride(from: 0, to: bounds.count - 1, by: 2).compactMap { index in
                bounds[index] <= bounds[index + 1] ? bounds[index]...bounds[index + 1] : nil
            }
            let members = (shard.field("nodes")?.elements ?? []).compactMap { member -> Node? in
                guard let id = member.field("id")?.string else { return nil }
                let ip = member.field("ip")?.string ?? ""
                let endpoint = member.field("endpoint")?.string.flatMap { $0.isEmpty || $0 == "?" ? nil : $0 }
                let port = member.field("port")?.int ?? member.field("tls-port")?.int ?? 0
                var node = Node(id: id, host: endpoint ?? ip, port: Int(port))
                node.hostname = member.field("hostname")?.string.flatMap { $0.isEmpty ? nil : $0 }
                node.tlsPort = member.field("tls-port")?.int.map { Int($0) }
                node.role = member.field("role")?.string == "master" ? .primary : .replica
                node.replicationOffset = member.field("replication-offset")?.int
                switch member.field("health")?.string {
                case "online": node.health = .online
                case "failed": node.health = .failed
                case "loading": node.health = .loading
                default: node.health = .unknown
                }
                return node
            }
            let primaryID = members.first { $0.role == .primary }?.id
            for var node in members {
                if node.role == .primary { node.slots = ranges } else { node.primaryID = primaryID }
                nodes.append(node)
            }
        }
        return nodes
    }

    /// `CLUSTER SHARDS` nodes with what only `CLUSTER NODES` says (flags, ping times, epochs, the link, slots on the
    /// move), matched by ID; nodes only one of them lists are kept as that one has them.
    static func merge(shards: [Node], listing: [Node]) -> [Node] {
        let listed = Dictionary(listing.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var merged = shards.map { shardNode -> Node in
            guard let node = listed[shardNode.id] else { return shardNode }
            var result = shardNode
            result.busPort = node.busPort
            result.hostname = result.hostname ?? node.hostname
            result.flags = node.flags
            result.pingSent = node.pingSent
            result.pongReceived = node.pongReceived
            result.configEpoch = node.configEpoch
            result.isLinkConnected = node.isLinkConnected
            result.migrating = node.migrating
            result.importing = node.importing
            if result.slots.isEmpty { result.slots = node.slots }
            if result.primaryID == nil { result.primaryID = node.primaryID }
            if node.health == .failed || node.health == .possiblyFailing { result.health = node.health }
            return result
        }
        let shardIDs = Set(shards.map(\.id))
        merged += listing.filter { !shardIDs.contains($0.id) }
        return merged
    }

    // MARK: Internals

    static func listNodes(session: any RedisSession) async throws -> [Node] {
        let listingCommand = RedisCommand("CLUSTER", "NODES")
        guard session.server.version >= RedisVersion(7) else {
            return parseNodes(RedisMonitorSupport.text(try await session.send(listingCommand, database: 0)) ?? "")
        }
        async let shardsReply = try? session.send(RedisCommand("CLUSTER", "SHARDS"), database: 0)
        async let listingReply = try? session.send(listingCommand, database: 0)
        let shards = await shardsReply.map(parseShards) ?? []
        let listing = await listingReply.flatMap { RedisMonitorSupport.text($0) }.map(parseNodes) ?? []
        if shards.isEmpty, listing.isEmpty {
            return parseNodes(RedisMonitorSupport.text(try await session.send(listingCommand, database: 0)) ?? "")
        }
        return merge(shards: shards, listing: listing)
    }

    /// The session’s node for a cluster node: by ID, else by address (its IP, endpoint or host name, with its port).
    static func match(_ node: Node, in known: [RedisNode]) -> RedisNode? {
        if let byID = known.first(where: { $0.nodeID == node.id }) { return byID }
        let hosts = Set([node.host, node.hostname].compactMap { $0?.lowercased() })
        return known.first { hosts.contains($0.host.lowercased()) && ($0.port == node.port || $0.port == node.tlsPort) }
    }

    /// Groups nodes into shards, works out replicas’ lag, and sums up.
    static func assemble(info: Info, nodes: [Node], server: RedisServerInfo, user: String, date: Date) -> RedisClusterDetails {
        var primaries = nodes.filter { $0.role == .primary }
        let replicas = nodes.filter { $0.role == .replica }
        primaries.sort { lhs, rhs in
            switch (lhs.slots.first?.lowerBound, rhs.slots.first?.lowerBound) {
            case let (left?, right?): left < right
            case (.some, nil): true
            case (nil, .some): false
            case (nil, nil): lhs.address < rhs.address
            }
        }
        let primaryIDs = Set(primaries.map(\.id))
        let shards = primaries.map { primary in
            let members = replicas.filter { $0.primaryID == primary.id }.map { replica -> Node in
                var replica = replica
                if let primaryOffset = primary.stats?.replicationOffset ?? primary.replicationOffset,
                   let offset = replica.stats?.replicationOffset ?? replica.replicationOffset {
                    replica.replicationLag = max(0, primaryOffset - offset)
                }
                return replica
            }
            return Shard(primary: primary, replicas: members.sorted { $0.address < $1.address })
        }
        let orphans = replicas.filter { $0.primaryID.map { !primaryIDs.contains($0) } ?? true }
        let version = primaries.lazy.compactMap { $0.stats?.version }.first.flatMap { RedisVersion($0) } ?? server.version
        return RedisClusterDetails(info: info, shards: shards, otherNodes: orphans, version: version,
                                   uptimeSeconds: nodes.compactMap { $0.stats?.uptimeSeconds }.max(), user: user.isEmpty ? "default" : user, date: date)
    }

    /// `ip:port@cport[,hostname[,name=value…]]`. An IPv6 address comes without brackets, so the port is after the last
    /// colon.
    static func parseAddress(_ text: String, into node: inout Node) {
        let pieces = text.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        var address = pieces.first ?? ""
        if let at = address.firstIndex(of: "@") {
            let bus = address[address.index(after: at)...]
            node.busPort = Int(bus)
            address = String(address[..<at])
        }
        if let colon = address.lastIndex(of: ":") {
            node.port = Int(address[address.index(after: colon)...]) ?? 0
            node.host = String(address[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        } else {
            node.host = address
        }
        for (index, piece) in pieces.dropFirst().enumerated() {
            if let equals = piece.firstIndex(of: "=") {
                let name = piece[..<equals]
                let value = String(piece[piece.index(after: equals)...])
                if name == "tls-port" { node.tlsPort = Int(value) }
                if name == "hostname", !value.isEmpty { node.hostname = value }
            } else if index == 0, !piece.isEmpty {
                node.hostname = piece
            }
        }
    }

    static func parseSlot(_ text: String, into node: inout Node) {
        if text.hasPrefix("["), text.hasSuffix("]") {
            let inner = text.dropFirst().dropLast()
            if let arrow = inner.range(of: "->-"), let slot = Int(inner[..<arrow.lowerBound]) {
                node.migrating.append(SlotMove(slot: slot, nodeID: String(inner[arrow.upperBound...])))
            } else if let arrow = inner.range(of: "-<-"), let slot = Int(inner[..<arrow.lowerBound]) {
                node.importing.append(SlotMove(slot: slot, nodeID: String(inner[arrow.upperBound...])))
            }
            return
        }
        let bounds = text.split(separator: "-").compactMap { Int($0) }
        if bounds.count == 2, bounds[0] <= bounds[1] {
            node.slots.append(bounds[0]...bounds[1])
        } else if bounds.count == 1 {
            node.slots.append(bounds[0]...bounds[0])
        }
    }

    static func health(flags: [String]) -> Health {
        if flags.contains("fail") { return .failed }
        if flags.contains("fail?") { return .possiblyFailing }
        if flags.contains("handshake") || flags.contains("noaddr") { return .unknown }
        return .online
    }

    static func date(milliseconds text: String) -> Date? {
        guard let value = Int64(text), value > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(value) / 1000)
    }
}

/// Why Cluster Details can’t be read.
public enum RedisClusterDetailsError: Error, Hashable, Sendable, LocalizedError {
    case notACluster

    public var errorDescription: String? {
        switch self {
        case .notACluster: "Cluster Details are for cluster connections, and this connection is to a single server."
        }
    }
}

// MARK: Node numbers

/// A cluster node’s own numbers, from its INFO.
public struct RedisClusterNodeStats: Hashable, Sendable {
    /// The node’s role, as its INFO gives it.
    public var role: RedisNode.Role?
    /// Keys in all its logical databases.
    public var keys: Int64
    /// Bytes of memory it uses (`used_memory`).
    public var usedMemory: Int64?
    /// Commands per second (`instantaneous_ops_per_sec`).
    public var commandsPerSecond: Double?
    /// Clients connected to it (`connected_clients`).
    public var connectedClients: Int?
    /// Network traffic in, in kilobits per second.
    public var networkInputKbps: Double?
    /// Network traffic out, in kilobits per second.
    public var networkOutputKbps: Double?
    /// Its version (`redis_version`).
    public var version: String?
    /// Seconds since it started.
    public var uptimeSeconds: Int64?
    /// How far it is through the replication stream: a primary’s `master_repl_offset`, a replica’s
    /// `slave_repl_offset`.
    public var replicationOffset: Int64?
    /// For a replica: whether its link to its primary is up (`master_link_status`).
    public var primaryLinkUp: Bool?
    /// For a replica: seconds since it last heard from its primary (`master_last_io_seconds_ago`).
    public var secondsSincePrimaryIO: Int64?
    /// Connections it has accepted since it started (`total_connections_received`).
    public var connectionsReceived: Int64?
    /// Commands it has run since it started (`total_commands_processed`).
    public var commandsProcessed: Int64?
    /// Key lookups that found their key, as a share of all lookups (0…1); nil before any.
    public var cacheHitRatio: Double?

    /// Reads a node’s INFO.
    public init(info: RedisInfo) {
        role = info["role"].flatMap(RedisOverviewSampler.role)
        keys = Int64(info.keyspace.reduce(0) { $0 + $1.keys })
        usedMemory = info.int("used_memory")
        commandsPerSecond = info.double("instantaneous_ops_per_sec")
        connectedClients = info.int("connected_clients").map { Int($0) }
        networkInputKbps = info.double("instantaneous_input_kbps")
        networkOutputKbps = info.double("instantaneous_output_kbps")
        version = info["redis_version"]
        uptimeSeconds = info.int("uptime_in_seconds")
        replicationOffset = role == .replica ? info.int("slave_repl_offset") ?? info.int("master_repl_offset") : info.int("master_repl_offset")
        primaryLinkUp = info["master_link_status"].map { $0 == "up" }
        secondsSincePrimaryIO = info.int("master_last_io_seconds_ago")
        connectionsReceived = info.int("total_connections_received")
        commandsProcessed = info.int("total_commands_processed")
        if let hits = info.double("keyspace_hits"), let misses = info.double("keyspace_misses"), hits + misses > 0 {
            cacheHitRatio = hits / (hits + misses)
        }
    }
}

// MARK: Polling

/// One poll’s outcome.
public struct RedisClusterDetailsUpdate: Hashable, Sendable {
    /// The newest details read, kept through failed polls.
    public var details: RedisClusterDetails?
    /// Why the latest poll failed; nil when it worked.
    public var problem: String?
    /// Polls that have failed in a row.
    public var consecutiveFailures: Int
    /// How long until the next poll.
    public var nextPoll: Duration

    public init(details: RedisClusterDetails?, problem: String? = nil, consecutiveFailures: Int = 0, nextPoll: Duration) {
        self.details = details
        self.problem = problem
        self.consecutiveFailures = consecutiveFailures
        self.nextPoll = nextPoll
    }

    /// Whether this is the first failure after polls that worked: the one worth telling the user about, rather than
    /// every failure while the cluster stays out of reach.
    public var isNewProblem: Bool { consecutiveFailures == 1 }
}

/// Reads Cluster Details over and over: at once, then every 5 seconds. After two failures in a row it waits longer
/// each time (10, 20, 40 seconds, then a minute), keeping the last details it read, and goes back to every 5 seconds
/// when a poll works again.
public final class RedisClusterDetailsPoller: Sendable {
    /// Polls come every 5 seconds while they work.
    public static let defaultInterval: Duration = .seconds(5)
    /// The longest wait between polls while they fail.
    public static let longestInterval: Duration = .seconds(60)

    private let interval: Duration
    private let fetch: @Sendable () async throws -> RedisClusterDetails

    /// A poller for `session`’s cluster.
    public convenience init(session: any RedisSession, interval: Duration = RedisClusterDetailsPoller.defaultInterval) {
        self.init(interval: interval) { try await RedisClusterDetails.fetch(session: session) }
    }

    init(interval: Duration, fetch: @escaping @Sendable () async throws -> RedisClusterDetails) {
        self.interval = interval
        self.fetch = fetch
    }

    /// The wait before the next poll after `failures` polls failed in a row: the interval for none or one, then
    /// doubling, up to a minute (or the interval, when that’s longer).
    public static func delay(afterFailures failures: Int, interval: Duration) -> Duration {
        guard failures > 1 else { return interval }
        let longest = max(longestInterval, interval)
        let factor = 1 << min(failures - 1, 16)
        return min(interval * factor, longest)
    }

    /// Polls until the stream is dropped or its task cancelled, yielding each outcome.
    public func updates() -> AsyncStream<RedisClusterDetailsUpdate> {
        let (stream, continuation) = AsyncStream<RedisClusterDetailsUpdate>.makeStream(bufferingPolicy: .bufferingNewest(8))
        let interval = interval
        let fetch = fetch
        let task = Task {
            var latest: RedisClusterDetails?
            var failures = 0
            while !Task.isCancelled {
                let update: RedisClusterDetailsUpdate
                do {
                    latest = try await fetch()
                    failures = 0
                    update = RedisClusterDetailsUpdate(details: latest, nextPoll: interval)
                } catch {
                    if Task.isCancelled { break }
                    failures += 1
                    update = RedisClusterDetailsUpdate(details: latest, problem: RedisMonitorSupport.describe(error), consecutiveFailures: failures,
                                                       nextPoll: Self.delay(afterFailures: failures, interval: interval))
                }
                continuation.yield(update)
                do { try await Task.sleep(for: update.nextPoll) } catch { break }
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
}
