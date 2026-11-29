import Foundation

/// A connection to the server, as `CLIENT LIST` or `CLIENT INFO` describes it. Fields a server version doesn’t send
/// are nil; every field, known or not, is also in `fields`, in the server’s order.
public struct RedisClientInfo: Hashable, Sendable, Identifiable {
    /// One of the letters in a client’s `flags`.
    public enum Flag: String, Hashable, Sendable, CaseIterable {
        case closeSoon = "A"
        case blocked = "b"
        case closeAfterReply = "c"
        case watchedKeysChanged = "d"
        case evictionExempt = "e"
        case primary = "M"
        case monitor = "O"
        case subscriber = "P"
        case readOnly = "r"
        case replica = "S"
        case unblocked = "u"
        case unixSocket = "U"
        case transaction = "x"
        case tracking = "t"
        case trackingTargetInvalid = "R"
        case broadcastTracking = "B"
        case noTouch = "T"

        /// What the flag means, in a few words.
        public var displayName: String {
            switch self {
            case .closeSoon: "Closing as soon as possible"
            case .blocked: "Waiting in a blocking command"
            case .closeAfterReply: "Closing after its reply"
            case .watchedKeysChanged: "A watched key changed"
            case .evictionExempt: "Never evicted"
            case .primary: "Its primary"
            case .monitor: "Running MONITOR"
            case .subscriber: "Subscribed to Pub/Sub"
            case .readOnly: "Reading from a cluster replica"
            case .replica: "A replica"
            case .unblocked: "Unblocked"
            case .unixSocket: "Over a Unix socket"
            case .transaction: "In a transaction"
            case .tracking: "Tracking keys for client-side caching"
            case .trackingTargetInvalid: "Its tracking target is gone"
            case .broadcastTracking: "Tracking keys by broadcast"
            case .noTouch: "Leaves keys’ access times alone"
            }
        }
    }

    /// One `name=value` field.
    public struct Field: Hashable, Sendable {
        /// The field’s name: “addr”, “tot-mem”.
        public var name: String
        /// Its value as the server wrote it.
        public var value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    /// The server’s ID for the connection (`id`), unique for the server’s life.
    public var id: Int64
    /// The client’s address (`addr`): "172.17.0.1:59874", or a socket path for a Unix socket.
    public var address: String
    /// The server’s own address the client connected to (`laddr`, Redis 6.2 and later).
    public var localAddress: String?
    /// The connection’s file descriptor (`fd`); -1 for the server’s internal clients.
    public var fileDescriptor: Int?
    /// The name it gave itself (`CLIENT SETNAME`); "" when it has none.
    public var name: String
    /// Seconds since it connected (`age`).
    public var age: Int64?
    /// Seconds since its last command (`idle`).
    public var idle: Int64?
    /// Its flags, decoded; letters PuggleDB doesn’t know are in `rawFlags` only.
    public var flags: Set<Flag>
    /// The flags as the server wrote them ("N" for none, "P", "x"…).
    public var rawFlags: String
    /// The logical database it uses (`db`).
    public var database: Int?
    /// Channels it’s subscribed to (`sub`).
    public var channelSubscriptions: Int?
    /// Patterns it’s subscribed to (`psub`).
    public var patternSubscriptions: Int?
    /// Sharded channels it’s subscribed to (`ssub`, Redis 7.0 and later).
    public var shardChannelSubscriptions: Int?
    /// Commands queued in its transaction (`multi`); -1 outside one.
    public var transactionCommands: Int?
    /// Keys it watches (`watch`, Redis 7.4 and later).
    public var watchedKeys: Int?
    /// Bytes in its query buffer (`qbuf`).
    public var queryBuffer: Int64?
    /// Free bytes in its query buffer (`qbuf-free`).
    public var queryBufferFree: Int64?
    /// Bytes the arguments of the command it’s running take (`argv-mem`).
    public var argumentMemory: Int64?
    /// Bytes its queued transaction takes (`multi-mem`).
    public var transactionMemory: Int64?
    /// Bytes in its fixed output buffer (`obl`).
    public var outputBuffer: Int64?
    /// Replies waiting in its output list (`oll`).
    public var outputListLength: Int64?
    /// Bytes its output list takes (`omem`).
    public var outputMemory: Int64?
    /// All the memory it takes (`tot-mem`).
    public var totalMemory: Int64?
    /// Whether the server waits to read from it, write to it, or both (`events`: "r", "w", "rw").
    public var events: String?
    /// Its last command (`cmd`): "get", or "client|list" for a subcommand.
    public var lastCommand: String?
    /// The ACL user it signed in as (`user`, Redis 6.0 and later).
    public var user: String?
    /// The client its tracking notices go to (`redir`); -1 for none.
    public var redirect: Int64?
    /// The protocol it speaks (`resp`: 2 or 3, Redis 7.0 and later).
    public var protocolVersion: Int?
    /// The client library’s name as it announced it (`lib-name`, Redis 7.2 and later); nil when it announced none.
    public var libraryName: String?
    /// The client library’s version as it announced it (`lib-ver`).
    public var libraryVersion: String?
    /// Bytes it has sent since it connected (`tot-net-in`, Redis 8.0 and later).
    public var networkInput: Int64?
    /// Bytes sent to it since it connected (`tot-net-out`).
    public var networkOutput: Int64?
    /// Commands it has run since it connected (`tot-cmds`).
    public var commandsProcessed: Int64?
    /// The server it’s connected to, for a cluster’s lists.
    public var node: RedisNode?
    /// Every field, in the server’s order.
    public var fields: [Field]

    public init(id: Int64, address: String, name: String = "", flags: Set<Flag> = [], rawFlags: String = "N", node: RedisNode? = nil,
                fields: [Field] = []) {
        self.id = id
        self.address = address
        self.name = name
        self.flags = flags
        self.rawFlags = rawFlags
        self.node = node
        self.fields = fields
    }

    /// Reads one line of `CLIENT LIST` or `CLIENT INFO`: `id=7 addr=… name= …`. Nil without an `id`.
    public init?(line: String, node: RedisNode? = nil) {
        var fields: [Field] = []
        for part in line.split(separator: " ", omittingEmptySubsequences: true) {
            guard let equals = part.firstIndex(of: "=") else { continue }
            fields.append(Field(name: String(part[..<equals]), value: String(part[part.index(after: equals)...])))
        }
        let values = Dictionary(fields.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        guard let id = values["id"].flatMap({ Int64($0) }) else { return nil }
        func int(_ name: String) -> Int? { values[name].flatMap { Int($0) } }
        func int64(_ name: String) -> Int64? { values[name].flatMap { Int64($0) } }
        func text(_ name: String) -> String? { values[name].flatMap { $0.isEmpty ? nil : $0 } }
        let rawFlags = values["flags"] ?? ""
        self.init(id: id, address: values["addr"] ?? "", name: values["name"] ?? "",
                  flags: Set(rawFlags.compactMap { Flag(rawValue: String($0)) }), rawFlags: rawFlags, node: node, fields: fields)
        localAddress = text("laddr")
        fileDescriptor = int("fd")
        age = int64("age")
        idle = int64("idle")
        database = int("db")
        channelSubscriptions = int("sub")
        patternSubscriptions = int("psub")
        shardChannelSubscriptions = int("ssub")
        transactionCommands = int("multi")
        watchedKeys = int("watch")
        queryBuffer = int64("qbuf")
        queryBufferFree = int64("qbuf-free")
        argumentMemory = int64("argv-mem")
        transactionMemory = int64("multi-mem")
        outputBuffer = int64("obl")
        outputListLength = int64("oll")
        outputMemory = int64("omem")
        totalMemory = int64("tot-mem")
        events = text("events")
        lastCommand = text("cmd")
        user = text("user")
        redirect = int64("redir")
        protocolVersion = int("resp")
        libraryName = text("lib-name")
        libraryVersion = text("lib-ver")
        networkInput = int64("tot-net-in")
        networkOutput = int64("tot-net-out")
        commandsProcessed = int64("tot-cmds")
    }

    /// A field’s value as the server sent it.
    public subscript(field: String) -> String? {
        fields.first { $0.name == field }?.value
    }

    /// Whether the connection is one of PuggleDB’s own, judging by its name’s prefix.
    public func isNamed(withPrefix prefix: String) -> Bool {
        !prefix.isEmpty && name.hasPrefix(prefix)
    }

    /// Whether its name starts with any of `prefixes`, ignoring case (an empty prefix never matches). PuggleDB names
    /// its connections after the connection's client name, or "puggledb-…" (the Workbench's, the CLI's), so passing
    /// both finds all of them.
    public func isNamed(withAnyPrefixOf prefixes: [String]) -> Bool {
        let lowered = name.lowercased()
        return prefixes.contains { !$0.isEmpty && lowered.hasPrefix($0.lowercased()) }
    }
}

/// The kinds of connection `CLIENT LIST TYPE` can pick out.
public enum RedisClientListType: String, Hashable, Sendable, CaseIterable {
    case normal
    /// The connection to this server’s primary, on a replica.
    case primary = "master"
    /// Replicas’ connections to this server.
    case replica
    /// Pub/Sub subscribers.
    case pubsub
}

/// Every server’s connections, and the servers that couldn’t be read.
public struct RedisClientListResult: Hashable, Sendable {
    /// Connections in each server’s order, the servers one after another.
    public var clients: [RedisClientInfo]
    /// Nodes that couldn’t be read, and why.
    public var problems: [RedisMonitorNodeProblem]

    public init(clients: [RedisClientInfo], problems: [RedisMonitorNodeProblem] = []) {
        self.clients = clients
        self.problems = problems
    }
}

/// The server’s connections: listing them (every node’s, in a cluster), describing one, and closing one.
public enum RedisClientList {
    /// Every connection to the server, or to each node of a cluster, replicas included (`CLIENT LIST`, with `TYPE`
    /// when given, Redis 5.0 and later). A node that can’t be read is listed in `problems`; when none can, the first
    /// error is thrown.
    public static func clients(type: RedisClientListType? = nil, session: any RedisSession) async throws -> RedisClientListResult {
        let nodes = await RedisMonitorSupport.everyNode(of: session)
        let database = await RedisMonitorSupport.database(session.profile.database, for: session)
        let outcomes = await RedisMonitorSupport.eachNode(nodes) { node in
            try await clients(type: type, database: database, on: node, session: session)
        }
        let (lists, problems) = try RedisMonitorSupport.gather(outcomes)
        return RedisClientListResult(clients: lists.flatMap(\.1), problems: problems)
    }

    /// One node’s connections.
    public static func clients(type: RedisClientListType? = nil, on node: RedisNode, session: any RedisSession) async throws -> [RedisClientInfo] {
        let database = await RedisMonitorSupport.database(session.profile.database, for: session)
        return try await clients(type: type, database: database, on: node, session: session)
    }

    /// The connection commands run on describing itself (`CLIENT INFO`, Redis 6.2 and later): useful on a connection
    /// of its own.
    public static func info(of connection: any RedisCommandRunner, node: RedisNode? = nil) async throws -> RedisClientInfo {
        let reply = try await connection.send(RedisCommand("CLIENT", "INFO"))
        guard let client = parse(RedisMonitorSupport.text(reply) ?? "", node: node).first else {
            throw DatabaseError.invalidReply(InvalidReplyError(field: "CLIENT INFO"))
        }
        return client
    }

    /// Closes a connection by its ID (`CLIENT KILL ID`) on the node that has it (nil: the server, or a cluster’s first
    /// primary). False when no connection had that ID, because it had closed already. Refused on a read-only
    /// connection, before anything is sent.
    @discardableResult
    public static func kill(_ id: Int64, on node: RedisNode? = nil, session: any RedisSession) async throws -> Bool {
        try RedisMonitorSupport.requireWritable(session)
        let target = try await RedisServerConfig.target(node, session: session)
        let database = await RedisMonitorSupport.database(session.profile.database, for: session)
        let reply = try await session.send(RedisCommand("CLIENT", "KILL", "ID", RedisArgument(id)), database: database, on: target)
        return (reply.int ?? 0) > 0
    }

    /// `CLIENT LIST`’s text (or `CLIENT INFO`’s): one connection per line.
    public static func parse(_ text: String, node: RedisNode? = nil) -> [RedisClientInfo] {
        text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }).compactMap { RedisClientInfo(line: String($0), node: node) }
    }

    static func clients(type: RedisClientListType?, database: Int, on node: RedisNode, session: any RedisSession) async throws -> [RedisClientInfo] {
        var command = RedisCommand("CLIENT", "LIST")
        if let type { command.arguments += [Data("TYPE".utf8), Data(type.rawValue.utf8)] }
        let reply = try await session.send(command, database: database, on: node)
        return parse(RedisMonitorSupport.text(reply) ?? "", node: node)
    }
}
