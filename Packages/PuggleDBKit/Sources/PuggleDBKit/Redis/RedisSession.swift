import Foundation

/// RESP2, which every server speaks, or RESP3 (Redis 6 and later, chosen with `HELLO 3`).
public enum RedisProtocolVersion: Int, Hashable, Sendable, Codable {
    case resp2 = 2
    case resp3 = 3
}

/// A server the client talks to: its address and, in a cluster or behind sentinels, its role, node ID and slots.
public struct RedisNode: Hashable, Sendable, Identifiable, CustomStringConvertible {
    public enum Role: String, Hashable, Sendable {
        case primary
        case replica
    }

    public var host: String
    public var port: Int
    public var role: Role
    /// A cluster node's ID; nil outside a cluster.
    public var nodeID: String?
    /// A replica's primary: its node ID in a cluster, else its address.
    public var primaryID: String?
    /// The hash slots a cluster primary serves (empty outside a cluster).
    public var slots: [ClosedRange<Int>]

    public init(host: String, port: Int, role: Role = .primary, nodeID: String? = nil, primaryID: String? = nil, slots: [ClosedRange<Int>] = []) {
        self.host = host
        self.port = port
        self.role = role
        self.nodeID = nodeID
        self.primaryID = primaryID
        self.slots = slots
    }

    /// "10.0.0.5:6379", or "[::1]:6379" for an IPv6 address.
    public var address: String { (host.contains(":") ? "[\(host)]" : host) + ":\(port)" }
    public var id: String { address }
    public var description: String { address }
}

/// How the servers behind a session are arranged.
public enum RedisTopology: Hashable, Sendable {
    /// One server.
    case standalone(RedisNode)
    /// A cluster's nodes, primaries and replicas, with their slots.
    case cluster([RedisNode])
    /// A primary found through sentinels, its replicas, and the sentinels themselves.
    case sentinel(group: String, primary: RedisNode, replicas: [RedisNode], sentinels: [RedisNode])

    /// The servers keys live on: the server itself, the cluster's primaries, or the sentinels' primary.
    public var primaries: [RedisNode] {
        switch self {
        case .standalone(let node): [node]
        case .cluster(let nodes): nodes.filter { $0.role == .primary }
        case .sentinel(_, let primary, _, _): [primary]
        }
    }

    /// Every data server (not the sentinels).
    public var nodes: [RedisNode] {
        switch self {
        case .standalone(let node): [node]
        case .cluster(let nodes): nodes
        case .sentinel(_, let primary, let replicas, _): [primary] + replicas
        }
    }

    public var isCluster: Bool {
        if case .cluster = self { true } else { false }
    }
}

/// A Redis version: "7.2.4" (a suffix such as "-rc1" is dropped).
public struct RedisVersion: Hashable, Sendable, Comparable, CustomStringConvertible {
    public var major: Int
    public var minor: Int
    public var patch: Int

    public init(_ major: Int, _ minor: Int = 0, _ patch: Int = 0) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public init?(_ text: String) {
        let numbers = text.split(separator: ".", maxSplits: 2).map { part in Int(part.prefix { $0.isNumber }) }
        guard let major = numbers.first ?? nil else { return nil }
        self.init(major, numbers.count > 1 ? numbers[1] ?? 0 : 0, numbers.count > 2 ? numbers[2] ?? 0 : 0)
    }

    /// A module's version as `MODULE LIST` gives it (20810 is 2.8.10).
    public init(moduleVersion: Int) {
        self.init(moduleVersion / 10000, moduleVersion / 100 % 100, moduleVersion % 100)
    }

    public static func < (lhs: RedisVersion, rhs: RedisVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    public var description: String { "\(major).\(minor).\(patch)" }
}

/// A module the server has loaded, as `MODULE LIST` names it ("search", "ReJSON", "timeseries", "bf"…), or a
/// capability a Redis 8 build has built in, detected by its commands.
public struct RedisModule: Hashable, Sendable {
    public var name: String
    public var version: RedisVersion?

    public init(name: String, version: RedisVersion? = nil) {
        self.name = name
        self.version = version
    }
}

/// What the server can do, as found when connecting (from its version, `MODULE LIST`, and where those don't tell,
/// `COMMAND INFO` on a module's commands).
public struct RedisCapabilities: Hashable, Sendable {
    /// Search and query (`FT.*`), version 2.0 or later.
    public var search = false
    public var searchVersion: RedisVersion?
    /// JSON documents (`JSON.*`).
    public var json = false
    /// JSON's version: before 2.0 it only reads legacy paths (`.a.b`), not JSONPath (`$.a.b`).
    public var jsonVersion: RedisVersion?
    /// Time series (`TS.*`).
    public var timeSeries = false
    /// Bloom and cuckoo filters, count-min sketches, top-k and t-digests (`BF.*`, `CF.*`, `CMS.*`, `TOPK.*`, `TDIGEST.*`).
    public var probabilistic = false
    /// Vector sets (`VADD`, `VSIM`…, Redis 8.0 and later).
    public var vectorSets = false
    /// Graphs (`GRAPH.*`).
    public var graph = false
    /// ACL users and `HELLO` (Redis 6.0 and later).
    public var acl = false
    /// `COMMAND DOCS` (Redis 7.0 and later).
    public var commandDocs = false
    /// Expiry on single hash fields (`HEXPIRE`, `HTTL`, `HPERSIST`; Redis 7.4 and later).
    public var hashFieldExpiration = false
    /// `SCAN … TYPE` (Redis 6.0 and later).
    public var scanType = false
    /// `UNLINK` (Redis 4.0 and later; else `DEL`).
    public var unlink = false
    /// `MEMORY USAGE` (Redis 4.0 and later).
    public var memoryUsage = false
    /// `LPOP` and `RPOP` with a count (Redis 6.2 and later).
    public var popCount = false
    /// `SET … KEEPTTL` (Redis 6.0 and later).
    public var keepTTL = false
    /// Sharded Pub/Sub (`SSUBSCRIBE`, `SPUBLISH`; Redis 7.0 and later).
    public var shardedPubSub = false

    public init() {}

    /// What a server of this version can do without modules (module capabilities stay off).
    public init(version: RedisVersion) {
        acl = version >= RedisVersion(6)
        commandDocs = version >= RedisVersion(7)
        hashFieldExpiration = version >= RedisVersion(7, 4)
        scanType = version >= RedisVersion(6)
        unlink = version >= RedisVersion(4)
        memoryUsage = version >= RedisVersion(4)
        popCount = version >= RedisVersion(6, 2)
        keepTTL = version >= RedisVersion(6)
        shardedPubSub = version >= RedisVersion(7)
        vectorSets = version >= RedisVersion(8)
    }
}

/// What a session found out about its server when it connected.
public struct RedisServerInfo: Hashable, Sendable {
    public enum Mode: String, Hashable, Sendable {
        case standalone
        case cluster
        case sentinel
    }

    public var version: RedisVersion
    /// The server's name for itself, from `HELLO` or `INFO` ("redis" for Redis; other servers that speak its
    /// protocol give their own).
    public var serverName: String
    public var mode: Mode
    public var protocolVersion: RedisProtocolVersion
    public var modules: [RedisModule]
    public var capabilities: RedisCapabilities
    /// How many logical databases the server has (`CONFIG GET databases`, else 16); 1 in a cluster.
    public var databaseCount: Int

    public init(version: RedisVersion, serverName: String = "redis", mode: Mode = .standalone, protocolVersion: RedisProtocolVersion = .resp2,
                modules: [RedisModule] = [], capabilities: RedisCapabilities? = nil, databaseCount: Int = 16) {
        self.version = version
        self.serverName = serverName
        self.mode = mode
        self.protocolVersion = protocolVersion
        self.modules = modules
        self.capabilities = capabilities ?? RedisCapabilities(version: version)
        self.databaseCount = databaseCount
    }
}

/// A primary group that sentinels watch, as `SENTINEL MASTERS` lists it.
public struct RedisSentinelGroup: Hashable, Sendable, Identifiable {
    /// The group's name (Sentinel calls it the master name).
    public var name: String
    public var primary: RedisNode
    public var replicaCount: Int
    /// How many sentinels watch it, counting the one that answered.
    public var sentinelCount: Int
    /// Sentinel's flags for the primary ("master", "s_down", "o_down"…).
    public var flags: [String]

    public var id: String { name }

    public init(name: String, primary: RedisNode, replicaCount: Int = 0, sentinelCount: Int = 1, flags: [String] = []) {
        self.name = name
        self.primary = primary
        self.replicaCount = replicaCount
        self.sentinelCount = sentinelCount
        self.flags = flags
    }
}

/// A Redis connection's settings plus its secrets, for one connect or test. Never logged.
public struct RedisConnectionRequest: Sendable {
    public var profile: RedisProfile
    public var secrets: ConnectionSecrets

    public init(profile: RedisProfile, secrets: ConnectionSecrets) {
        self.profile = profile
        self.secrets = secrets
    }
}

/// What Test Connection found.
public struct RedisTestResult: Hashable, Sendable {
    public var server: RedisServerInfo
    public var topology: RedisTopology
    /// "TLS 1.3", nil without TLS.
    public var tlsVersion: String?
    /// Keys in each logical database that has any (INFO's keyspace section).
    public var keyspace: [RedisKeyspaceEntry]
    /// The groups a sentinel watches, when the server turned out to be a sentinel (the settings then need one chosen).
    public var sentinelGroups: [RedisSentinelGroup]

    public init(server: RedisServerInfo, topology: RedisTopology, tlsVersion: String? = nil, keyspace: [RedisKeyspaceEntry] = [],
                sentinelGroups: [RedisSentinelGroup] = []) {
        self.server = server
        self.topology = topology
        self.tlsVersion = tlsVersion
        self.keyspace = keyspace
        self.sentinelGroups = sentinelGroups
    }
}

/// Something commands can be sent to: a connection, or a session bound to a database (and perhaps a node).
public protocol RedisCommandRunner: Sendable {
    /// Sends one command and returns its reply. An error reply throws `RedisError`; a lost connection throws
    /// `DatabaseError.connection`; on a read-only connection, a command that writes throws `DatabaseError.readOnly`
    /// before anything is sent.
    func send(_ command: RedisCommand) async throws -> RedisValue

    /// Sends commands in one round trip and returns each reply in order. Error replies come back as `.error` values,
    /// not thrown, so one refused command doesn't lose the others' replies. On a read-only connection the whole
    /// pipeline is refused (`DatabaseError.readOnly`) before anything is sent when any command in it writes.
    func pipeline(_ commands: [RedisCommand]) async throws -> [RedisValue]
}

/// A connection of its own, for the Workbench, the CLI, Pub/Sub or MONITOR: commands on it run in order, and its
/// logical database, transactions and subscriptions are its own.
public protocol RedisConnection: RedisCommandRunner, AnyObject {
    /// The server it's connected to.
    var node: RedisNode { get }
    var protocolVersion: RedisProtocolVersion { get }
    /// The server's ID for the connection (`CLIENT ID`); nil on servers before 5.0.
    var clientID: Int64? { get }
    /// The logical database it's using, after any `SELECT`.
    var database: Int { get async }
    /// Whether it has closed, by `close()` or because the connection was lost.
    var isClosed: Bool { get }

    /// Sends a command whose replies arrive in `messages()` instead: `SUBSCRIBE`, `PSUBSCRIBE`, `SSUBSCRIBE`, their
    /// `UNSUBSCRIBE`s, and `MONITOR`.
    func sendWithoutReply(_ command: RedisCommand) async throws

    /// What the server sends without being asked, in order: Pub/Sub confirmations and messages, MONITOR's lines, and
    /// RESP3 pushes. Ask for it once; it finishes when the connection closes (with the error, when it was lost).
    func messages() -> AsyncThrowingStream<RedisValue, any Error>

    func close() async
}

/// A connected Redis server, or cluster, or primary found through sentinels. Commands run on pooled connections;
/// anything that needs a connection to itself (transactions, subscriptions, MONITOR, `SELECT`) uses
/// `openConnection`.
public protocol RedisSession: AnyObject, Sendable {
    var profile: RedisProfile { get }
    var server: RedisServerInfo { get }
    var topology: RedisTopology { get async }
    /// The servers keys live on: the server itself, or a cluster's primaries. SCAN, DBSIZE and other commands about
    /// one server's keys run on each of them.
    var primaries: [RedisNode] { get async }

    /// Runs a command in a logical database: in a cluster, on the node that holds its keys (following `MOVED` and
    /// `ASK`), or for a command without keys, on any primary.
    func send(_ command: RedisCommand, database: Int) async throws -> RedisValue
    /// A pipeline in a logical database: in a cluster, split by node and put back in order.
    func pipeline(_ commands: [RedisCommand], database: Int) async throws -> [RedisValue]
    /// Runs a command on one server (in a cluster, always database 0).
    func send(_ command: RedisCommand, database: Int, on node: RedisNode) async throws -> RedisValue
    func pipeline(_ commands: [RedisCommand], database: Int, on node: RedisNode) async throws -> [RedisValue]

    /// A connection of its own, named `name` (`CLIENT SETNAME`), in `database`, on `node` (nil: the server, the
    /// sentinels' primary, or a cluster's first primary). The caller closes it; the session closes any left open
    /// when it disconnects.
    func openConnection(database: Int, on node: RedisNode?, name: String) async throws -> any RedisConnection

    /// Reads the cluster's slots and nodes again, or asks the sentinels for the primary again.
    func refreshTopology() async throws

    /// Closes every connection; commands after this throw.
    func disconnect() async
}

extension RedisSession {
    /// The session bound to a logical database, as a runner.
    public func runner(database: Int) -> any RedisCommandRunner {
        RedisDatabaseRunner(session: self, database: database, node: nil)
    }

    /// The session bound to one server (and a database, outside a cluster), as a runner.
    public func runner(database: Int, on node: RedisNode) -> any RedisCommandRunner {
        RedisDatabaseRunner(session: self, database: database, node: node)
    }
}

private struct RedisDatabaseRunner: RedisCommandRunner {
    let session: any RedisSession
    let database: Int
    let node: RedisNode?

    func send(_ command: RedisCommand) async throws -> RedisValue {
        if let node { try await session.send(command, database: database, on: node) } else { try await session.send(command, database: database) }
    }

    func pipeline(_ commands: [RedisCommand]) async throws -> [RedisValue] {
        if let node { try await session.pipeline(commands, database: database, on: node) } else { try await session.pipeline(commands, database: database) }
    }
}

/// Connects to Redis servers.
public protocol RedisConnector: Sendable {
    /// Connects, signs in and looks the server over without keeping the connection, reporting each step as it goes.
    func test(_ request: RedisConnectionRequest, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws -> RedisTestResult
    func connect(_ request: RedisConnectionRequest) async throws -> any RedisSession
    /// The primary groups the profile's sentinels watch (`SENTINEL MASTERS`), for choosing one.
    func sentinelGroups(_ request: RedisConnectionRequest) async throws -> [RedisSentinelGroup]
}
