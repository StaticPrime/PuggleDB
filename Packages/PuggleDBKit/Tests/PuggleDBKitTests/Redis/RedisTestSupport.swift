import Foundation
@testable import PuggleDBKit

// Shared by the Redis suites; add to it rather than writing another.

/// A Redis session with no server behind it: each command is answered by `respond`, and everything sent is recorded.
/// Error values that `respond` returns are thrown by `send`, and come back as values from `pipeline`, as a real
/// session's do.
final class ScriptedRedisSession: RedisSession, @unchecked Sendable {
    // Unchecked: `log` and `connections` are only touched under `lock`.
    struct Sent: Hashable {
        var command: RedisCommand
        var database: Int
        /// The node it was sent to, when it was sent to one.
        var node: RedisNode?
    }

    typealias Responder = @Sendable (_ command: RedisCommand, _ database: Int, _ node: RedisNode?) -> RedisValue

    let profile: RedisProfile
    let server: RedisServerInfo
    let nodes: [RedisNode]
    private let respond: Responder
    private let lock = NSLock()
    private var log: [Sent] = []
    private var connections: [ScriptedRedisConnection] = []

    init(profile: RedisProfile = RedisProfile(), server: RedisServerInfo = .scripted(),
         nodes: [RedisNode] = [RedisNode(host: "127.0.0.1", port: 6379)], respond: @escaping Responder) {
        self.profile = profile
        self.server = server
        self.nodes = nodes
        self.respond = respond
    }

    /// A session that answers from a table of command lines ("GET a" → reply); anything else gets an error reply.
    convenience init(server: RedisServerInfo = .scripted(), replies: [String: RedisValue]) {
        self.init(server: server) { command, _, _ in
            replies[command.description] ?? .error(RedisError(message: "ERR not scripted: \(command.description)"))
        }
    }

    /// Everything sent, in order.
    var sent: [Sent] { lock.withLock { log } }
    /// The command lines sent, in order: "SCAN 0 MATCH * COUNT 500".
    var sentLines: [String] { sent.map(\.command.description) }
    /// The connections `openConnection` made.
    var openedConnections: [ScriptedRedisConnection] { lock.withLock { connections } }

    var topology: RedisTopology {
        get async { nodes.count == 1 && nodes[0].slots.isEmpty ? .standalone(nodes[0]) : .cluster(nodes) }
    }

    var primaries: [RedisNode] {
        get async { nodes.filter { $0.role == .primary } }
    }

    private func answer(_ command: RedisCommand, database: Int, node: RedisNode?) -> RedisValue {
        lock.withLock { log.append(Sent(command: command, database: database, node: node)) }
        return respond(command, database, node)
    }

    func send(_ command: RedisCommand, database: Int) async throws -> RedisValue {
        try answer(command, database: database, node: nil).unwrapped()
    }

    func pipeline(_ commands: [RedisCommand], database: Int) async throws -> [RedisValue] {
        commands.map { answer($0, database: database, node: nil) }
    }

    func send(_ command: RedisCommand, database: Int, on node: RedisNode) async throws -> RedisValue {
        try answer(command, database: database, node: node).unwrapped()
    }

    func pipeline(_ commands: [RedisCommand], database: Int, on node: RedisNode) async throws -> [RedisValue] {
        commands.map { answer($0, database: database, node: node) }
    }

    func openConnection(database: Int, on node: RedisNode?, name: String) async throws -> any RedisConnection {
        let connection = ScriptedRedisConnection(node: node ?? nodes[0], database: database, name: name) { [weak self] command, database in
            self?.answer(command, database: database, node: node) ?? .error(RedisError(message: "ERR session closed"))
        }
        lock.withLock { connections.append(connection) }
        return connection
    }

    func refreshTopology() async throws {}

    func disconnect() async {
        for connection in openedConnections { await connection.close() }
    }
}

/// A connection of its own from a `ScriptedRedisSession`: commands go to the session's responder; `deliver` feeds
/// what the server would send unasked (Pub/Sub messages, MONITOR lines) to `messages()`.
final class ScriptedRedisConnection: RedisConnection, @unchecked Sendable {
    // Unchecked: mutable state is only touched under `lock`.
    let node: RedisNode
    let protocolVersion: RedisProtocolVersion = .resp2
    let clientID: Int64? = 7
    let name: String
    private let respond: @Sendable (RedisCommand, Int) -> RedisValue
    private let lock = NSLock()
    private var currentDatabase: Int
    private var closed = false
    private var continuation: AsyncThrowingStream<RedisValue, any Error>.Continuation?
    private var withoutReply: [RedisCommand] = []

    init(node: RedisNode, database: Int, name: String, respond: @escaping @Sendable (RedisCommand, Int) -> RedisValue) {
        self.node = node
        self.name = name
        self.respond = respond
        currentDatabase = database
    }

    var database: Int {
        get async { lock.withLock { currentDatabase } }
    }

    var isClosed: Bool { lock.withLock { closed } }

    /// The commands sent with `sendWithoutReply`, in order.
    var sentWithoutReply: [RedisCommand] { lock.withLock { withoutReply } }

    func send(_ command: RedisCommand) async throws -> RedisValue {
        guard !isClosed else { throw DatabaseError.connection(message: "The connection is closed.") }
        let reply = respond(command, await database)
        if command.name == "SELECT", reply.error == nil, let index = command.arguments.dropFirst().first.flatMap({ Int(String(decoding: $0, as: UTF8.self)) }) {
            lock.withLock { currentDatabase = index }
        }
        return try reply.unwrapped()
    }

    func pipeline(_ commands: [RedisCommand]) async throws -> [RedisValue] {
        var replies: [RedisValue] = []
        for command in commands {
            do { replies.append(try await send(command)) } catch let error as RedisError { replies.append(.error(error)) }
        }
        return replies
    }

    func sendWithoutReply(_ command: RedisCommand) async throws {
        guard !isClosed else { throw DatabaseError.connection(message: "The connection is closed.") }
        lock.withLock { withoutReply.append(command) }
    }

    func messages() -> AsyncThrowingStream<RedisValue, any Error> {
        AsyncThrowingStream { continuation in
            lock.withLock { self.continuation = continuation }
        }
    }

    /// Sends a message to `messages()`, as if the server had.
    func deliver(_ value: RedisValue) {
        _ = lock.withLock { continuation }?.yield(value)
    }

    /// Ends `messages()` as if the connection had been lost.
    func fail(_ error: any Error) {
        lock.withLock { continuation }?.finish(throwing: error)
    }

    func close() async {
        let continuation = lock.withLock {
            closed = true
            return self.continuation
        }
        continuation?.finish()
    }
}

extension RedisServerInfo {
    /// A server for scripted sessions: Redis 8.2 by default, with what that version can do and the modules given.
    static func scripted(version: RedisVersion = RedisVersion(8, 2, 0), mode: Mode = .standalone, protocolVersion: RedisProtocolVersion = .resp2,
                         modules: [RedisModule] = [], configure: (inout RedisCapabilities) -> Void = { _ in }) -> RedisServerInfo {
        var capabilities = RedisCapabilities(version: version)
        configure(&capabilities)
        return RedisServerInfo(version: version, mode: mode, protocolVersion: protocolVersion, modules: modules, capabilities: capabilities,
                               databaseCount: mode == .cluster ? 1 : 16)
    }
}

extension RedisValue {
    /// An array of bulk strings: `.strings("a", "b")`.
    static func strings(_ values: String...) -> RedisValue { .array(values.map { .bulk($0) }) }
    static let ok = RedisValue.simple("OK")
}

/// Live tests against a real server, gated by environment variables (each suite: `.enabled(if: RedisLive.isAvailable)`).
///
/// `PUGGLEDB_LIVE_REDIS_URI` is a standalone Redis 8 (which has search, JSON, time series and the probabilistic types
/// built in), for example `docker run -d --rm --name puggledb-test-redis -p 127.0.0.1:56379:6379 redis:8` and
/// `PUGGLEDB_LIVE_REDIS_URI=redis://127.0.0.1:56379`. Suites that write use a database of their own (`withScratchDatabase`)
/// and leave it empty. More variables (TLS, ACL users, clusters, sentinels, SSH, proxies, older servers) are
/// documented where they're used.
enum RedisLive {
    static var uri: String? { ProcessInfo.processInfo.environment["PUGGLEDB_LIVE_REDIS_URI"] }
    static var isAvailable: Bool { uri != nil }

    /// A session to the live server (in `database`, when given).
    static func session(database: Int? = nil) async throws -> any RedisSession {
        guard let uri else { throw DatabaseError.configuration(message: "PUGGLEDB_LIVE_REDIS_URI isn't set.") }
        var (profile, password) = try RedisConnectionString.parse(uri)
        if let database { profile.database = database }
        return try await RedisClientConnector(appVersion: "test").connect(RedisConnectionRequest(profile: profile, secrets: ConnectionSecrets(password: password)))
    }

    /// Runs `body` with an empty logical database of its own (one of 1–15, never two suites' at once in this
    /// process; each agent or developer runs its own server), emptied before and after.
    static func withScratchDatabase(_ body: (any RedisSession, Int) async throws -> Void) async throws {
        let database = await RedisScratchDatabases.shared.take()
        do {
            let session = try await session(database: database)
            try await emptyDatabase(database, of: session)
            do {
                try await body(session, database)
            } catch {
                try? await emptyDatabase(database, of: session)
                await session.disconnect()
                throw error
            }
            try await emptyDatabase(database, of: session)
            await session.disconnect()
        } catch {
            await RedisScratchDatabases.shared.give(database)
            throw error
        }
        await RedisScratchDatabases.shared.give(database)
    }
}

extension RedisLive {
    /// Deletes every key in a logical database, with SCAN and UNLINK on each primary rather than FLUSHDB: Redis 8 drops
    /// every search index on the server when any database is flushed, which would take indexes other suites keep in
    /// database 0 with it.
    static func emptyDatabase(_ database: Int, of session: any RedisSession) async throws {
        for node in await session.primaries {
            var cursor = "0"
            repeat {
                let reply = try await session.send(RedisCommand("SCAN", RedisArgument(cursor), "COUNT", 1000), database: database, on: node)
                guard let parts = reply.elements, parts.count == 2 else { break }
                cursor = parts[0].string ?? "0"
                let keys = parts[1].elements?.compactMap(\.data) ?? []
                if !keys.isEmpty {
                    _ = try await session.send(RedisCommand(arguments: [Data("UNLINK".utf8)] + keys), database: database)
                }
            } while cursor != "0"
        }
    }
}

/// Hands out logical databases 1–15 to live suites one at a time; a suite waits when all are taken.
actor RedisScratchDatabases {
    static let shared = RedisScratchDatabases()
    private var free = Array(1...15)
    private var waiting: [CheckedContinuation<Int, Never>] = []

    func take() async -> Int {
        if !free.isEmpty { return free.removeFirst() }
        return await withCheckedContinuation { waiting.append($0) }
    }

    func give(_ database: Int) {
        if waiting.isEmpty { free.append(database) } else { waiting.removeFirst().resume(returning: database) }
    }
}
