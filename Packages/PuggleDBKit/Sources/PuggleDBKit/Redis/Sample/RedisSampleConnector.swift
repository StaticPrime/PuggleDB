import Foundation

/// Connects to a `RedisSampleServer` instead of the network, for the self-test, screenshots and sample data mode:
/// sessions and connections behave as a real standalone Redis 8.2's do, with JSON documents and without search.
///
/// Sessions from one connector share its server, so what one writes, publishes or runs, another sees (and MONITOR
/// shows). A read-only profile's commands that would change something are refused with `DatabaseError.readOnly`
/// before they reach the server.
public struct RedisSampleConnector: RedisConnector {
    /// The server every session from this connector talks to.
    public let server: RedisSampleServer

    /// A connector to `server`; by default a new server holding the sample data.
    public init(server: RedisSampleServer = RedisSampleData.makeServer()) {
        self.server = server
    }

    /// What sessions report about the server: its version, RESP3 when the profile allows it, the JSON module, and
    /// capabilities matching what the sample server runs (JSON, field expiry, `COMMAND DOCS`; no search, time series,
    /// probabilistic types or vector sets).
    public func serverInfo(for profile: RedisProfile) -> RedisServerInfo {
        let version = server.configuration.version
        var capabilities = RedisCapabilities(version: version)
        capabilities.json = true
        capabilities.jsonVersion = RedisVersion(moduleVersion: Int(RedisSampleServer.jsonModuleVersion))
        capabilities.search = false
        capabilities.timeSeries = false
        capabilities.probabilistic = false
        capabilities.vectorSets = false
        capabilities.graph = false
        return RedisServerInfo(version: version, serverName: "redis", mode: .standalone,
                               protocolVersion: profile.protocolPreference == .resp2 ? .resp2 : .resp3,
                               modules: [RedisModule(name: "ReJSON", version: capabilities.jsonVersion)],
                               capabilities: capabilities, databaseCount: server.configuration.databaseCount)
    }

    /// The node sessions report: the profile's first host, or the server's own address.
    func node(for profile: RedisProfile) -> RedisNode {
        let host = profile.hosts.first
        return RedisNode(host: host?.host ?? server.configuration.host, port: host?.port ?? server.configuration.port)
    }

    /// Refuses what a real server would: users other than the default one, and databases it doesn't have, worded as
    /// PuggleDB's client words them.
    private func checkSignIn(_ request: RedisConnectionRequest) throws {
        let user = request.profile.username
        if !user.isEmpty, user != "default" {
            throw DatabaseError.configuration(message: "The server refused the user name or password for \(user): one of them is wrong, or the user is turned off.")
        }
        try Self.checkDatabase(request.profile.database, count: server.configuration.databaseCount, place: node(for: request.profile).address)
    }

    /// Refuses a database the server doesn't have, as the client words it.
    static func checkDatabase(_ database: Int, count: Int, place: String) throws {
        guard database >= 0, database < count else {
            throw DatabaseError.configuration(message: "\(place) has no database \(database). Choose a database the server has (they’re numbered from 0) in the connection’s settings.")
        }
    }

    /// The name connections give themselves: printable ASCII without spaces, "PuggleDB" when empty, as the client does.
    static func clientName(_ text: String?) -> String {
        let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "PuggleDB" }
        return String(trimmed.unicodeScalars.map { (0x21...0x7E).contains($0.value) ? Character($0) : "-" })
    }

    /// Reports the steps a real Test Connection takes (no tunnel or address lookup is needed) and the keys in each database.
    public func test(_ request: RedisConnectionRequest, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws -> RedisTestResult {
        let steps = StepReporter(progress)
        let node = node(for: request.profile)
        steps.skipped(.tunneling, "Not needed: the sample server is part of PuggleDB.")
        steps.skipped(.resolving, "Not needed: the sample server has no address to look up.")
        steps.running(.connecting, "Connecting to the sample server…")
        steps.succeeded(.connecting, "Connected to the sample server as \(node.address).")
        steps.running(.authenticating, "Signing in…")
        do {
            try checkSignIn(request)
        } catch {
            steps.failCurrent(error)
            throw error
        }
        let user = request.profile.username.isEmpty ? "default" : request.profile.username
        steps.succeeded(.authenticating, "Signed in as \(user).")
        steps.running(.discovering, "Finding out how the server is set up…")
        steps.succeeded(.discovering, "A standalone server.")
        let info = serverInfo(for: request.profile)
        steps.running(.serverVersion, "Asking for the server’s version…")
        steps.succeeded(.serverVersion, "Redis \(info.version), with JSON documents.")
        steps.running(.listingDatabases, "Counting keys…")
        let text = server.run(RedisCommand("INFO", "keyspace")).string ?? ""
        let keyspace = RedisInfo(parsing: text).keyspace
        let databases = keyspace.count == 1 ? "1 database" : "\(keyspace.count) databases"
        steps.succeeded(.listingDatabases, keyspace.isEmpty ? "No keys yet." : "Found keys in \(databases).")
        return RedisTestResult(server: info, topology: .standalone(node), keyspace: keyspace)
    }

    /// A session with the server, or the client's refusal for an unknown user or a database the server doesn't have.
    public func connect(_ request: RedisConnectionRequest) async throws -> any RedisSession {
        try checkSignIn(request)
        return RedisSampleSession(connector: self, profile: request.profile)
    }

    /// The sample server isn't a sentinel, so it answers as a plain server does.
    public func sentinelGroups(_ request: RedisConnectionRequest) async throws -> [RedisSentinelGroup] {
        throw RedisError(message: "ERR unknown command 'SENTINEL', with args beginning with: 'MASTERS' ")
    }
}

/// A session with the sample server, following the same rules as PuggleDB's client's sessions: commands that change a
/// connection's own state (`SELECT`, `HELLO`, `AUTH`, `RESET`, `QUIT`, a `MULTI` or `WATCH` left open, subscriptions,
/// `MONITOR`) are refused with `DatabaseError.invalidWrite`, since they belong on `openConnection`; a read-only
/// profile's writes are refused with `DatabaseError.readOnly`; and after `disconnect` every call throws
/// `CancellationError`.
public final class RedisSampleSession: RedisSession, @unchecked Sendable {
    // Unchecked: `connections` and `closed` are only touched under `lock`.
    public let profile: RedisProfile
    /// What the server reports: its version, protocol, the JSON module and the capabilities the sample backs.
    public let server: RedisServerInfo
    /// The sample server behind the session.
    public let sample: RedisSampleServer
    private let node: RedisNode
    private let clientID: Int64
    private let lock = NSLock()
    private var connections: [RedisSampleConnection] = []
    private var closed = false

    /// Opens the session's own client on the server, named as the profile says.
    init(connector: RedisSampleConnector, profile: RedisProfile) {
        self.profile = profile
        sample = connector.server
        server = connector.serverInfo(for: profile)
        node = connector.node(for: profile)
        clientID = connector.server.openClient(name: RedisSampleConnector.clientName(profile.clientName), database: profile.database,
                                               protocolVersion: server.protocolVersion)
    }

    /// One standalone server.
    public var topology: RedisTopology {
        get async { .standalone(node) }
    }

    /// The one server.
    public var primaries: [RedisNode] {
        get async { [node] }
    }

    /// Throws the reason the connection ended, once it has.
    private func checkOpen() throws {
        if lock.withLock({ closed }) { throw CancellationError() }
    }

    /// Refuses what the client's shared connections refuse, a read-only profile's writes, and databases the server doesn't have.
    private func check(_ commands: [RedisCommand], database: Int) throws {
        try checkOpen()
        if let refusal = RedisClientRules.refusal(forReplying: commands) ?? RedisClientRules.refusal(forPooled: commands) { throw refusal }
        if profile.isReadOnly, commands.contains(where: RedisSampleCommandTable.changesData) { throw DatabaseError.readOnly }
        try RedisSampleConnector.checkDatabase(database, count: server.databaseCount, place: node.address)
    }

    /// Runs a command in a database; an error reply throws `RedisError`.
    public func send(_ command: RedisCommand, database: Int) async throws -> RedisValue {
        try check([command], database: database)
        let reply = sample.run([command], client: clientID, database: database).first ?? .null
        return try reply.unwrapped()
    }

    /// Runs commands in order in a database; error replies come back as values.
    public func pipeline(_ commands: [RedisCommand], database: Int) async throws -> [RedisValue] {
        guard !commands.isEmpty else { return [] }
        try check(commands, database: database)
        return sample.run(commands, client: clientID, database: database)
    }

    /// Runs a command on the session's server, the only node it has.
    public func send(_ command: RedisCommand, database: Int, on node: RedisNode) async throws -> RedisValue {
        try checkNode(node)
        return try await send(command, database: database)
    }

    /// Runs commands on the session's server, the only node it has.
    public func pipeline(_ commands: [RedisCommand], database: Int, on node: RedisNode) async throws -> [RedisValue] {
        try checkNode(node)
        return try await pipeline(commands, database: database)
    }

    /// Refuses a node that isn't the session's server, as the client does.
    private func checkNode(_ node: RedisNode) throws {
        try checkOpen()
        guard node.address == self.node.address else {
            throw DatabaseError.configuration(message: "\(node.address) isn’t one of this connection’s servers.")
        }
    }

    /// A connection of its own in a database, named for `CLIENT LIST` (the profile's client name when `name` is empty).
    public func openConnection(database: Int, on node: RedisNode?, name: String) async throws -> any RedisConnection {
        try checkOpen()
        if let node { try checkNode(node) }
        try RedisSampleConnector.checkDatabase(database, count: server.databaseCount, place: self.node.address)
        let connection = RedisSampleConnection(server: sample, node: self.node, database: database,
                                               name: RedisSampleConnector.clientName(name.isEmpty ? profile.clientName : name),
                                               protocolVersion: server.protocolVersion, isReadOnly: profile.isReadOnly)
        let kept = lock.withLock { () -> Bool in
            guard !closed else { return false }
            connections.append(connection)
            return true
        }
        guard kept else {
            await connection.close()
            throw CancellationError()
        }
        return connection
    }

    /// Nothing to refresh: the server is standalone.
    public func refreshTopology() async throws {
        try checkOpen()
    }

    /// Closes the session's connections and its own client; later calls throw `CancellationError`.
    public func disconnect() async {
        let open = lock.withLock { () -> [RedisSampleConnection]? in
            guard !closed else { return nil }
            closed = true
            defer { connections = [] }
            return connections
        }
        guard let open else { return }
        for connection in open { await connection.close() }
        sample.closeClient(clientID)
    }
}

/// A connection of its own to the sample server, following the same rules as PuggleDB's client's: its database,
/// protocol, transaction and subscriptions are its own; `sendWithoutReply` takes only the subscription commands and
/// `MONITOR`, whose confirmations, messages and lines arrive in `messages()`; a MONITOR connection runs nothing else.
/// `close()` and `QUIT` finish `messages()`; a connection the server closes (`CLIENT KILL`) finishes it with
/// `DatabaseError.connection`.
public final class RedisSampleConnection: RedisConnection, @unchecked Sendable {
    // Unchecked: `failure` is only touched under `lock`; the stream's continuation is thread-safe.
    public let node: RedisNode
    /// The server's ID for the connection (`CLIENT ID`).
    public let clientID: Int64?
    private let server: RedisSampleServer
    private let id: Int64
    private let isReadOnly: Bool
    private let lock = NSLock()
    /// Why the connection ended, once it has; later calls throw it.
    private var failure: DatabaseError?
    private var quitting = false
    private let stream: AsyncThrowingStream<RedisValue, any Error>
    private let continuation: AsyncThrowingStream<RedisValue, any Error>.Continuation

    /// Opens a client on the server whose unasked replies feed `messages()`.
    init(server: RedisSampleServer, node: RedisNode, database: Int, name: String?, protocolVersion: RedisProtocolVersion, isReadOnly: Bool) {
        self.server = server
        self.node = node
        self.isReadOnly = isReadOnly
        let (stream, continuation) = AsyncThrowingStream<RedisValue, any Error>.makeStream(bufferingPolicy: .unbounded)
        self.stream = stream
        self.continuation = continuation
        let events = RedisSampleConnectionEvents()
        id = server.openClient(name: name, database: database, protocolVersion: protocolVersion,
                               messages: { value in continuation.yield(value) },
                               closed: { events.closed?() })
        clientID = id
        events.closed = { [weak self] in self?.serverClosed() }
    }

    /// The protocol the connection speaks now (`HELLO` changes it).
    public var protocolVersion: RedisProtocolVersion { server.protocolVersion(of: id) }

    /// The database the connection is using now (`SELECT` changes it).
    public var database: Int {
        get async { server.database(of: id) }
    }

    /// Whether it was closed, by `close()`, `QUIT` or the server.
    public var isClosed: Bool { lock.withLock { failure != nil } }

    private static let monitorRefusal = DatabaseError.invalidWrite(
        message: "This connection is running MONITOR, so it can’t run other commands. Close it, or use another connection."
    )

    /// Ends the connection; the first reason wins. A close or QUIT finishes `messages()`, anything else fails it.
    private func end(_ reason: DatabaseError, finishing cleanly: Bool) {
        let isFirst = lock.withLock { () -> Bool in
            guard failure == nil else { return false }
            failure = reason
            return true
        }
        guard isFirst else { return }
        if cleanly { continuation.finish() } else { continuation.finish(throwing: reason) }
    }

    /// Ends the connection when the server closes it: cleanly after `QUIT`, with an error otherwise.
    private func serverClosed() {
        if lock.withLock({ quitting }) {
            end(.connection(message: "The connection to \(node.address) was closed with QUIT."), finishing: true)
        } else {
            end(.connection(message: "\(node.address) closed the connection."), finishing: false)
        }
    }

    /// Throws the reason the connection ended, once it has.
    private func checkOpen() throws {
        if let failure = lock.withLock({ failure }) { throw failure }
    }

    /// Refuses what the client's connections refuse: commands whose replies come as messages, anything on a MONITOR connection, a read-only profile's writes, and anything once closed.
    private func check(_ commands: [RedisCommand]) throws {
        if let refusal = RedisClientRules.refusal(forReplying: commands) { throw refusal }
        if server.isMonitoring(id) { throw Self.monitorRefusal }
        if isReadOnly, commands.contains(where: RedisSampleCommandTable.changesData) { throw DatabaseError.readOnly }
        try checkOpen()
        if commands.contains(where: { $0.name == "QUIT" }) { lock.withLock { quitting = true } }
    }

    /// Runs a command; an error reply throws `RedisError`.
    public func send(_ command: RedisCommand) async throws -> RedisValue {
        try check([command])
        let replies = server.run(command, client: id)
        return try (replies.first ?? .null).unwrapped()
    }

    /// Runs commands in order; error replies come back as values.
    public func pipeline(_ commands: [RedisCommand]) async throws -> [RedisValue] {
        guard !commands.isEmpty else { return [] }
        try check(commands)
        return server.pipeline(commands, client: id)
    }

    /// Sends a subscription command or `MONITOR`, whose replies arrive in `messages()`.
    public func sendWithoutReply(_ command: RedisCommand) async throws {
        guard RedisClientRules.withoutReply(command) != nil else {
            throw DatabaseError.invalidWrite(
                message: "Only SUBSCRIBE, PSUBSCRIBE, SSUBSCRIBE, their UNSUBSCRIBEs and MONITOR are sent without waiting for a reply; \(command.name) has a reply of its own."
            )
        }
        if isReadOnly, RedisSampleCommandTable.changesData(command) { throw DatabaseError.readOnly }
        try checkOpen()
        if server.isMonitoring(id) { throw Self.monitorRefusal }
        for reply in server.run(command, client: id) { continuation.yield(reply) }
    }

    /// Confirmations, published messages, MONITOR lines and RESP3 pushes, in order.
    public func messages() -> AsyncThrowingStream<RedisValue, any Error> { stream }

    /// Closes the connection and finishes `messages()`.
    public func close() async {
        end(.connection(message: "The connection to \(node.address) was closed."), finishing: true)
        server.closeClient(id)
    }
}

/// Lets the server's "closed" callback reach a connection created after the callback was handed over.
private final class RedisSampleConnectionEvents: @unchecked Sendable {
    // Unchecked: set once during the connection's initializer, before the server can call it.
    var closed: (@Sendable () -> Void)?
}
