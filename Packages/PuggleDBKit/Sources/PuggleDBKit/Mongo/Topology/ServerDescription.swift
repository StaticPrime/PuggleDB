/// A server's address as topology compares them: the host in lowercase without a trailing dot,
/// and the port always given.
struct ServerAddress: Hashable, Sendable, Comparable, CustomStringConvertible {
    let host: String
    let port: Int

    init(host: String, port: Int) {
        let lowered = host.lowercased()
        self.host = lowered.hasSuffix(".") ? String(lowered.dropLast()) : lowered
        self.port = port
    }

    init(_ address: HostAddress) {
        self.init(host: address.host, port: address.effectivePort)
    }

    /// Reads `host:port` as servers write it in `hello` (`hosts`, `primary`, `me`).
    init?(hostPort text: String) {
        guard let address = HostAddress(hostPort: text) else { return nil }
        self.init(address)
    }

    var hostAddress: HostAddress { HostAddress(host: host, port: port) }

    /// "host:port", with IPv6 literals bracketed.
    var description: String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    static func < (lhs: ServerAddress, rhs: ServerAddress) -> Bool {
        (lhs.host, lhs.port) < (rhs.host, rhs.port)
    }
}

/// What kind of server answered `hello`.
enum ServerType: Hashable, Sendable {
    case standalone
    /// A router in front of a sharded cluster.
    case mongos
    case rsPrimary
    case rsSecondary
    /// Votes in elections; holds no data.
    case rsArbiter
    /// A member that can't serve operations: hidden, starting up, recovering, …
    case rsOther
    /// A member of a replica set that isn't initiated yet.
    case rsGhost
    /// A server behind a load balancer.
    case loadBalancer

    var isReplicaSetMember: Bool {
        switch self {
        case .rsPrimary, .rsSecondary, .rsArbiter, .rsOther, .rsGhost: true
        default: false
        }
    }

    /// Holds data and answers queries.
    var isDataBearing: Bool {
        switch self {
        case .standalone, .mongos, .rsPrimary, .rsSecondary, .loadBalancer: true
        case .rsArbiter, .rsOther, .rsGhost: false
        }
    }

    var displayName: String {
        switch self {
        case .standalone: "a standalone server"
        case .mongos: "a router (mongos)"
        case .rsPrimary: "the primary"
        case .rsSecondary: "a secondary"
        case .rsArbiter: "an arbiter"
        case .rsOther: "a member that can’t take operations"
        case .rsGhost: "a replica set member that isn’t initiated"
        case .loadBalancer: "a load balancer"
        }
    }
}

/// The server's limits on what one message may hold, from its `hello`.
struct WireLimits: Hashable, Sendable {
    var maxBSONObjectSize: Int
    var maxMessageSize: Int
    var maxWriteBatchSize: Int

    static let standard = WireLimits(maxBSONObjectSize: 16 * 1024 * 1024, maxMessageSize: 48_000_000, maxWriteBatchSize: 100_000)

    var writeLimits: WriteLimits {
        WriteLimits(maxBSONObjectSize: maxBSONObjectSize, maxWriteBatchSize: maxWriteBatchSize, maxMessageSize: maxMessageSize)
    }

    /// The largest command body: a document plus 16 KiB for the command around it.
    var maxCommandSize: Int { maxBSONObjectSize + 16 * 1024 }
}

/// One server's answer to `hello`, and how long it took.
struct ServerDescription: Hashable, Sendable {
    /// MongoDB 3.6 speaks wire version 6, the first with OP_MSG.
    static let minimumWireVersion = 6
    /// MongoDB 4.4 speaks wire version 9; servers before it refuse `comment` on most commands.
    static let commentWireVersion = 9
    /// MongoDB 4.2 speaks wire version 8; servers before it drop one index per `dropIndexes`.
    static let multipleIndexDropWireVersion = 8

    let address: ServerAddress
    let type: ServerType
    let setName: String?
    let hosts: [ServerAddress]
    let passives: [ServerAddress]
    let arbiters: [ServerAddress]
    let primary: ServerAddress?
    let me: ServerAddress?
    let isHidden: Bool
    let minWireVersion: Int
    let maxWireVersion: Int
    let limits: WireLimits
    let roundTripTime: Duration
    /// The SASL mechanisms the user has, when the handshake asked for them.
    let saslSupportedMechanisms: [String]?
    /// A primary's election ID and the replica set's configuration version, which tell a new
    /// primary from a stale one.
    let electionID: ObjectId?
    let setVersion: Int?

    init(address: ServerAddress, hello reply: BSONDocument, roundTripTime: Duration, loadBalanced: Bool = false) {
        self.address = address
        self.roundTripTime = roundTripTime
        let isWritablePrimary = (reply["isWritablePrimary"] ?? reply["ismaster"])?.flag ?? false
        let isSecondary = reply["secondary"]?.flag ?? false
        isHidden = reply["hidden"]?.flag ?? false
        setName = reply["setName"]?.stringValue
        if loadBalanced || reply["serviceId"] != nil {
            type = .loadBalancer
        } else if reply["msg"]?.stringValue == "isdbgrid" {
            type = .mongos
        } else if reply["isreplicaset"]?.flag == true {
            type = .rsGhost
        } else if setName != nil {
            if isHidden {
                type = .rsOther
            } else if isWritablePrimary {
                type = .rsPrimary
            } else if isSecondary {
                type = .rsSecondary
            } else if reply["arbiterOnly"]?.flag == true {
                type = .rsArbiter
            } else {
                type = .rsOther
            }
        } else {
            type = .standalone
        }
        func addresses(_ key: String) -> [ServerAddress] {
            reply[key]?.arrayValue?.compactMap { $0.stringValue.flatMap(ServerAddress.init(hostPort:)) } ?? []
        }
        hosts = addresses("hosts")
        passives = addresses("passives")
        arbiters = addresses("arbiters")
        primary = reply["primary"]?.stringValue.flatMap(ServerAddress.init(hostPort:))
        me = reply["me"]?.stringValue.flatMap(ServerAddress.init(hostPort:))
        minWireVersion = reply["minWireVersion"]?.exactInteger ?? 0
        maxWireVersion = reply["maxWireVersion"]?.exactInteger ?? 0
        limits = WireLimits(
            maxBSONObjectSize: reply["maxBsonObjectSize"]?.exactInteger ?? WireLimits.standard.maxBSONObjectSize,
            maxMessageSize: reply["maxMessageSizeBytes"]?.exactInteger ?? WireLimits.standard.maxMessageSize,
            maxWriteBatchSize: reply["maxWriteBatchSize"]?.exactInteger ?? WireLimits.standard.maxWriteBatchSize
        )
        saslSupportedMechanisms = reply["saslSupportedMechs"]?.arrayValue?.compactMap(\.stringValue)
        if case .objectId(let id)? = reply["electionId"] { electionID = id } else { electionID = nil }
        setVersion = reply["setVersion"]?.exactInteger
    }

    /// The members this server lists that hold data: `hosts` and `passives`. Arbiters and hidden
    /// members aren't among them.
    var dataMembers: [ServerAddress] { hosts + passives }

    /// Every member this server lists.
    var allMembers: [ServerAddress] { hosts + passives + arbiters }

    /// Takes `comment` on commands besides find and aggregate.
    var acceptsComment: Bool { maxWireVersion >= Self.commentWireVersion }
}
