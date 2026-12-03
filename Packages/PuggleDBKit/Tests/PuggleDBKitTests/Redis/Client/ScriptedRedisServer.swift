import Foundation
import Network
import Security
import os
@testable import PuggleDBKit

/// A Redis server in the test's process, listening on a port of 127.0.0.1, speaking RESP2 and RESP3 the way Redis
/// does: `HELLO` (or its absence, as before 6.0), `AUTH` with the default user's password or ACL users, `CLIENT
/// SETNAME` and `ID`, `SELECT` with its errors, `INFO`, `CONFIG GET databases`, `MODULE LIST`, `COMMAND INFO`,
/// `SENTINEL MASTERS`, strings in each database, transactions, Pub/Sub with RESP2 subscriber mode and RESP3 pushes,
/// `MONITOR`, and TLS with the RedisTLS fixture's certificate. Each test scripts the replies to its own commands
/// (`respond`), with delays, silence and dropped connections; everything received is recorded.
final class ScriptedRedisServer: Sendable {
    /// An ACL user.
    struct User: Sendable {
        var password: String
        var isEnabled = true
        /// Commands (in capitals) the user may not run: they get `NOPERM`.
        var denied: Set<String> = []
    }

    struct Settings: Sendable {
        var version = "8.2.0"
        /// What `HELLO` names the server, and `INFO`'s `server_name` when it isn't "redis".
        var serverName = "redis"
        /// `standalone`, `cluster` or `sentinel`.
        var mode = "standalone"
        /// Redis 6 and later; without it, `HELLO` is an unknown command and `AUTH` takes no user.
        var knowsHello = true
        /// Without it, `HELLO 3` gets `NOPROTO`, as from a proxy that only speaks RESP2.
        var speaksRESP3 = true
        /// Redis 5 and later.
        var knowsClientID = true
        /// The default user's password (`requirepass`); nil lets everyone in.
        var password: String?
        var users: [String: User] = [:]
        /// Commands (in capitals) nobody may run, as an ACL or a renamed command makes it: they get `NOPERM`.
        var denied: Set<String> = []
        var databases = 16
        /// `MODULE LIST`'s entries: name and version number (81201 is 8.12.1).
        var modules: [(name: String, version: Int)] = []
        /// Commands `COMMAND INFO` knows, by lowercase name (or `name|subcommand`), with their flags. Nil: a table of
        /// common commands.
        var commandFlags: [String: [String]]?
        /// `SENTINEL MASTERS`' entries, for a sentinel.
        var sentinelMasters: [[String: String]] = []
        var offersTLS = false
        /// The newest TLS version it takes; nil for the newest the Mac has. Under TLS 1.2 it hands out sessions, as Redis
        /// does.
        var tlsMaximumVersion: tls_protocol_version_t?
        var requestsClientCertificate = false
        /// Accepts connections and never answers anything, as a server that hangs.
        var hangs = false
        /// Asked at each `HELLO`: an error refuses the connection, as a server at its `maxclients` does.
        var refusal: @Sendable () -> String? = { nil }
        /// Answers commands; nil leaves them to the server's own handling (which ends with "unknown command").
        var respond: @Sendable (_ command: RedisCommand, _ client: ScriptedRedisClient) async -> Reply? = { _, _ in nil }
    }

    /// What a scripted command answers.
    indirect enum Reply: Sendable {
        case value(RedisValue)
        /// Several replies in a row, as a subscription's confirmations.
        case values([RedisValue])
        /// Waits before answering.
        case delay(Duration, then: Reply)
        /// Never answers, nor anything sent after it, as a server that hangs.
        case silence
        /// Ends the connection instead of answering.
        case close
    }

    /// One command the server received.
    struct Received: Hashable, Sendable {
        var client: Int
        var database: Int
        var command: RedisCommand
        var line: String { command.description }
    }

    let port: UInt16
    let settings: Settings
    private let listener: NWListener
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        var received: [Received] = []
        var clients: [Int: ScriptedRedisClient] = [:]
        var nextClient = 0
        var store: [Int: [Data: Data]] = [:]
        var isStopped = false
        var connectionCount = 0
    }

    private init(listener: NWListener, port: UInt16, settings: Settings) {
        self.listener = listener
        self.port = port
        self.settings = settings
    }

    /// A server listening on a free port of 127.0.0.1.
    static func start(_ configure: (inout Settings) -> Void = { _ in }) async throws -> ScriptedRedisServer {
        var settings = Settings()
        configure(&settings)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters: NWParameters
        if settings.offersTLS {
            let identity = try RedisTestTLS.identity("server")
            let tls = NWProtocolTLS.Options()
            let security = tls.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
            if let maximum = settings.tlsMaximumVersion { sec_protocol_options_set_max_tls_protocol_version(security, maximum) }
            if let secIdentity = sec_identity_create(identity) { sec_protocol_options_set_local_identity(security, secIdentity) }
            sec_protocol_options_set_tls_resumption_enabled(security, true)
            sec_protocol_options_set_tls_tickets_enabled(security, true)
            if settings.requestsClientCertificate {
                sec_protocol_options_set_peer_authentication_required(security, true)
                sec_protocol_options_set_verify_block(security, { _, _, complete in complete(true) }, DispatchQueue.global())
            }
            parameters = NWParameters(tls: tls, tcp: tcp)
        } else {
            parameters = NWParameters(tls: nil, tcp: tcp)
        }
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let ready = OSAllocatedUnfairLock<CheckedContinuation<UInt16, any Error>?>(initialState: nil)
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            ready.withLock { $0 = continuation }
            listener.stateUpdateHandler = { state in
                let waiting = ready.withLock { value -> CheckedContinuation<UInt16, any Error>? in
                    defer { value = nil }
                    return value
                }
                switch state {
                case .ready: waiting?.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error): waiting?.resume(throwing: error)
                default: if let waiting { ready.withLock { $0 = waiting } }
                }
            }
            listener.newConnectionHandler = { $0.cancel() }
            listener.start(queue: DispatchQueue(label: "ScriptedRedisServer.listener"))
        }
        let server = ScriptedRedisServer(listener: listener, port: port, settings: settings)
        listener.newConnectionHandler = { [weak server] connection in
            guard let server else { return connection.cancel() }
            server.accept(connection)
        }
        return server
    }

    /// The server as a profile's host.
    var host: RedisHost { RedisHost(host: "127.0.0.1", port: Int(port)) }
    var node: RedisNode { RedisNode(host: "127.0.0.1", port: Int(port)) }

    /// A profile for this server.
    func profile(_ configure: (inout RedisProfile) -> Void = { _ in }) -> RedisProfile {
        var profile = RedisProfile(name: "Scripted", hosts: [host])
        // Long enough for a busy Mac while every suite runs at once; tests of timing out set their own.
        profile.connectTimeoutSeconds = 30
        configure(&profile)
        return profile
    }

    func stop() {
        let clients = state.withLock { state -> [ScriptedRedisClient] in
            state.isStopped = true
            return Array(state.clients.values)
        }
        listener.cancel()
        for client in clients { client.close() }
    }

    /// Everything received, in order.
    var received: [Received] { state.withLock { $0.received } }
    /// The command lines received, in order: "HELLO 3 SETNAME PuggleDB".
    var lines: [String] { received.map(\.line) }
    /// Connections open now.
    var openClients: Int { state.withLock { $0.clients.count } }
    /// Connections accepted so far.
    var connectionCount: Int { state.withLock { $0.connectionCount } }
    /// The connections open now.
    var clients: [ScriptedRedisClient] { state.withLock { $0.clients.values.sorted { $0.id < $1.id } } }

    /// Ends every connection at once with a reset, as a restarted server would, and returns once the server's side of
    /// each has closed: from then on, the clients' networks know the connections are dead.
    func dropConnections() async {
        let clients = clients
        for client in clients { client.close() }
        for client in clients { await client.waitUntilClosed() }
    }

    /// Sends `value` to every connection, unasked.
    func broadcast(_ value: RedisValue) {
        for client in clients { client.write(value) }
    }

    // MARK: For the clients

    func record(_ received: Received) {
        state.withLock { $0.received.append(received) }
    }

    func ended(_ id: Int) {
        state.withLock { _ = $0.clients.removeValue(forKey: id) }
    }

    func value(_ key: Data, database: Int) -> Data? {
        state.withLock { $0.store[database]?[key] }
    }

    func set(_ key: Data, _ value: Data?, database: Int) {
        state.withLock { $0.store[database, default: [:]][key] = value }
    }

    func keys(database: Int) -> [Data] {
        state.withLock { Array(($0.store[database] ?? [:]).keys) }
    }

    func flush(database: Int) {
        state.withLock { $0.store[database] = [:] }
    }

    var keyspace: [(database: Int, keys: Int)] {
        state.withLock { state in state.store.filter { !$0.value.isEmpty }.map { ($0.key, $0.value.count) }.sorted { $0.0 < $1.0 } }
    }

    /// Delivers a published message to every subscriber; returns how many got it.
    func publish(channel: Data, message: Data, shard: Bool) -> Int {
        clients.reduce(0) { count, client in count + client.deliver(channel: channel, message: message, shard: shard) }
    }

    /// Sends a command line to every connection running MONITOR, except its own.
    func monitor(_ command: RedisCommand, from client: ScriptedRedisClient) {
        let arguments = command.arguments.map { "\"" + String(decoding: $0, as: UTF8.self) + "\"" }.joined(separator: " ")
        let line = "1700000000.000000 [\(client.database) 127.0.0.1:\(client.id)] " + arguments
        for monitor in clients where monitor.isMonitoring && monitor.id != client.id {
            monitor.write(.simple(line))
        }
    }

    private func accept(_ connection: NWConnection) {
        let client = state.withLock { state -> ScriptedRedisClient? in
            guard !state.isStopped else { return nil }
            state.nextClient += 1
            state.connectionCount += 1
            let client = ScriptedRedisClient(server: self, connection: connection, id: state.nextClient)
            state.clients[client.id] = client
            return client
        }
        guard let client else { return connection.cancel() }
        client.start()
    }

    /// `COMMAND INFO`'s legacy key positions (first, last, step) where they aren't 1, 1, 1.
    static let keyPositions: [String: (first: Int, last: Int, step: Int)] = [
        "del": (1, -1, 1), "unlink": (1, -1, 1), "exists": (1, -1, 1), "touch": (1, -1, 1), "mget": (1, -1, 1), "mset": (1, -1, 2),
        "ping": (0, 0, 0), "info": (0, 0, 0), "dbsize": (0, 0, 0), "time": (0, 0, 0), "echo": (0, 0, 0), "publish": (0, 0, 0), "config": (0, 0, 0),
        "config|get": (0, 0, 0), "config|set": (0, 0, 0), "object": (0, 0, 0), "object|encoding": (2, 2, 1),
    ]

    /// `COMMAND INFO`'s flags for common commands, as Redis 7 and later report them.
    static let commonFlags: [String: [String]] = [
        "mget": ["readonly", "fast"], "exists": ["readonly", "fast"], "touch": ["readonly", "fast"], "unlink": ["write", "fast"],
        "mset": ["write", "denyoom"],
        "get": ["readonly", "fast"], "set": ["write", "denyoom"], "del": ["write"], "hgetall": ["readonly"], "scan": ["readonly"],
        "ping": ["fast"], "info": ["loading", "stale"], "dbsize": ["readonly", "fast"], "incr": ["write", "denyoom", "fast"],
        "config": ["admin"], "config|get": ["admin", "noscript", "loading", "stale"], "config|set": ["admin", "noscript", "loading", "stale"],
        "json.get": ["readonly", "module"], "json.set": ["write", "denyoom", "module"], "lpush": ["write", "denyoom", "fast"],
        "custom.write": ["write", "module"], "custom.read": ["readonly", "module"], "object": [], "object|encoding": ["readonly"],
        "echo": ["fast"], "publish": ["pubsub", "loading", "stale", "fast", "may_replicate"], "time": ["loading", "stale", "fast"],
    ]
}

/// One client connection to the scripted server, with its protocol, database, user, transaction and subscriptions.
final class ScriptedRedisClient: @unchecked Sendable {
    // Unchecked: mutable state is only touched under `lock`.
    let id: Int
    private weak var server: ScriptedRedisServer?
    private let connection: NWConnection
    private let lock = NSLock()
    private var protocolVersion = RedisProtocolVersion.resp2
    private var currentDatabase = 0
    private var user: String?
    private var authenticated: Bool
    private var name: String?
    private var queued: [RedisCommand]?
    private var monitoring = false
    private var channels: Set<Data> = []
    private var patterns: Set<Data> = []
    private var shardChannels: Set<Data> = []
    /// A `.silence` reply hung the connection: what follows is recorded, never answered.
    private var isHung = false
    /// Marks a script leaves on the connection (`ASKING`, `READONLY`).
    private var marks: Set<String> = []
    /// Whether the server's side of the connection has closed, and who waits for it to.
    private var hasClosed = false
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []

    init(server: ScriptedRedisServer, connection: NWConnection, id: Int) {
        self.server = server
        self.connection = connection
        self.id = id
        authenticated = server.settings.password == nil
        isHung = server.settings.hangs
    }

    var database: Int { lock.withLock { currentDatabase } }

    /// The value of `key` in the connection's database, on its server.
    func serverValue(_ key: Data) -> Data? {
        server?.value(key, database: database)
    }

    /// Leaves a mark on the connection.
    func mark(_ name: String) {
        lock.withLock { _ = marks.insert(name) }
    }

    /// Removes a mark; true when it was there.
    func takeMark(_ name: String) -> Bool {
        lock.withLock { marks.remove(name) != nil }
    }

    /// Whether the connection has a mark.
    func hasMark(_ name: String) -> Bool {
        lock.withLock { marks.contains(name) }
    }
    var isMonitoring: Bool { lock.withLock { monitoring } }
    var clientName: String? { lock.withLock { name } }
    var signedInUser: String? { lock.withLock { user } }
    var speaks: RedisProtocolVersion { lock.withLock { protocolVersion } }
    private var subscriptionCount: Int { channels.count + patterns.count }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed: self?.markClosed()
            default: break
            }
        }
        connection.start(queue: DispatchQueue(label: "ScriptedRedisClient"))
        Task { await self.run() }
    }

    func close() {
        connection.forceCancel()
    }

    /// Waits until the server's side of the connection has closed.
    func waitUntilClosed() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let closed = lock.withLock { () -> Bool in
                if hasClosed { return true }
                closeWaiters.append(continuation)
                return false
            }
            if closed { continuation.resume() }
        }
    }

    private func markClosed() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            hasClosed = true
            defer { closeWaiters = [] }
            return closeWaiters
        }
        for waiter in waiters { waiter.resume() }
    }

    /// Sends a value in the connection's protocol.
    func write(_ value: RedisValue) {
        write([value])
    }

    private func write(_ values: [RedisValue]) {
        let version = lock.withLock { protocolVersion }
        var bytes: [UInt8] = []
        for value in values { RESPEncoder.reply(value, protocol: version, into: &bytes) }
        connection.send(content: Data(bytes), completion: .contentProcessed { _ in })
    }

    // MARK: Reading

    private func run() async {
        var parser = RESPParser()
        defer {
            connection.cancel()
            server?.ended(id)
        }
        while true {
            let data: Data
            do {
                data = try await withCheckedThrowingContinuation { continuation in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
                        if let data, !data.isEmpty {
                            continuation.resume(returning: data)
                        } else if let error {
                            continuation.resume(throwing: error)
                        } else if isComplete {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(returning: Data())
                        }
                    }
                }
            } catch {
                return
            }
            parser.append(data)
            do {
                while let value = try parser.next() {
                    guard let arguments = value.elements?.compactMap(\.data), !arguments.isEmpty else { return }
                    guard await handle(RedisCommand(arguments: arguments)) else { return }
                }
            } catch {
                return
            }
        }
    }

    /// Answers one command; false ends the connection.
    private func handle(_ command: RedisCommand) async -> Bool {
        guard let server else { return false }
        server.record(ScriptedRedisServer.Received(client: id, database: database, command: command))
        guard !isHung else { return true }
        if !isMonitoring { server.monitor(command, from: self) }
        let reply = await answer(command, server: server)
        return await send(reply)
    }

    private func send(_ reply: ScriptedRedisServer.Reply) async -> Bool {
        switch reply {
        case .value(let value):
            write(value)
        case .values(let values):
            write(values)
        case .delay(let duration, let then):
            try? await Task.sleep(for: duration)
            return await send(then)
        case .silence:
            isHung = true
        case .close:
            return false
        }
        return true
    }

    // MARK: Commands

    private func answer(_ command: RedisCommand, server: ScriptedRedisServer) async -> ScriptedRedisServer.Reply {
        let settings = server.settings
        let name = command.name
        let arguments = command.arguments.dropFirst().map { String(decoding: $0, as: UTF8.self) }
        func error(_ message: String) -> ScriptedRedisServer.Reply { .value(.error(RedisError(message: message))) }
        let isSignedIn = lock.withLock { authenticated }
        // Sign-in comes first.
        switch name {
        case "HELLO":
            if let refusal = settings.refusal() { return error(refusal) }
            return hello(arguments, settings: settings)
        case "AUTH":
            return auth(arguments, settings: settings)
        case "QUIT":
            write(.ok)
            return .close
        default:
            break
        }
        guard isSignedIn else { return error("NOAUTH Authentication required.") }
        let user = lock.withLock { self.user }
        if settings.denied.contains(name) || (user.flatMap { settings.users[$0]?.denied.contains(name) } ?? false) {
            return error("NOPERM User \(user ?? "default") has no permissions to run the '\(name.lowercased())' command")
        }
        // A RESP2 connection in subscriber mode runs only Pub/Sub commands.
        let subscribed = lock.withLock { protocolVersion == .resp2 && (subscriptionCount + shardChannels.count) > 0 }
        if subscribed, !["SUBSCRIBE", "PSUBSCRIBE", "SSUBSCRIBE", "UNSUBSCRIBE", "PUNSUBSCRIBE", "SUNSUBSCRIBE", "PING", "RESET"].contains(name) {
            return error("ERR Can't execute '\(name.lowercased())': only (P|S)SUBSCRIBE / (P|S)UNSUBSCRIBE / PING / QUIT / RESET are allowed in this context")
        }
        // A transaction queues everything but its own commands.
        let inTransaction = lock.withLock { queued != nil }
        if inTransaction, !["EXEC", "DISCARD", "MULTI", "WATCH"].contains(name) {
            lock.withLock { queued?.append(command) }
            return .value(.simple("QUEUED"))
        }
        if let scripted = await settings.respond(command, self) { return scripted }
        switch name {
        case "PING":
            if subscribed { return .value(.array([.bulk("pong"), .bulk(arguments.first ?? "")])) }
            return arguments.first.map { .value(.bulk($0)) } ?? .value(.simple("PONG"))
        case "ECHO":
            return .value(.bulk(command.arguments.count > 1 ? command.arguments[1] : Data()))
        case "CLIENT":
            return client(arguments, settings: settings)
        case "SELECT":
            guard let index = arguments.first.flatMap({ Int($0) }) else { return error("ERR value is not an integer or out of range") }
            if settings.mode == "cluster" { return error("ERR SELECT is not allowed in cluster mode") }
            if settings.mode == "sentinel" { return error("ERR unknown command 'SELECT', with args beginning with: '\(index)'") }
            guard index >= 0, index < settings.databases else { return error("ERR DB index is out of range") }
            lock.withLock { currentDatabase = index }
            return .value(.ok)
        case "RESET":
            lock.withLock {
                currentDatabase = 0
                protocolVersion = .resp2
                queued = nil
                monitoring = false
                channels = []
                patterns = []
                shardChannels = []
            }
            return .value(.simple("RESET"))
        case "INFO":
            return .value(.bulk(info(settings: settings, server: server)))
        case "CONFIG" where arguments.first?.uppercased() == "GET":
            guard arguments.count > 1, arguments[1] == "databases" else { return .value(.map([])) }
            return .value(.map([RedisPair(key: .bulk("databases"), value: .bulk(String(settings.databases)))]))
        case "MODULE" where arguments.first?.uppercased() == "LIST":
            return .value(.array(settings.modules.map { module in
                .map([RedisPair(key: .bulk("name"), value: .bulk(module.name)), RedisPair(key: .bulk("ver"), value: .integer(Int64(module.version))),
                      RedisPair(key: .bulk("path"), value: .bulk("/usr/lib/redis/modules/\(module.name).so")),
                      RedisPair(key: .bulk("args"), value: .array([]))])
            }))
        case "COMMAND" where arguments.first?.uppercased() == "INFO":
            let table = settings.commandFlags ?? ScriptedRedisServer.commonFlags
            return .value(.array(arguments.dropFirst().map { name in
                guard let flags = table[name.lowercased()] else { return .null }
                let keys = ScriptedRedisServer.keyPositions[name.lowercased()] ?? (1, 1, 1)
                return .array([.bulk(name.lowercased()), .integer(-1), .set(flags.map { .simple($0) }), .integer(Int64(keys.first)),
                               .integer(Int64(keys.last)), .integer(Int64(keys.step))])
            }))
        case "SENTINEL" where settings.mode == "sentinel" && arguments.first?.uppercased() == "MASTERS":
            return .value(.array(settings.sentinelMasters.map { master in
                .map(master.sorted { $0.key < $1.key }.map { RedisPair(key: .bulk($0.key), value: .bulk($0.value)) })
            }))
        case "GET":
            guard command.arguments.count == 2 else { return error("ERR wrong number of arguments for 'get' command") }
            return .value(server.value(command.arguments[1], database: database).map(RedisValue.bulk) ?? .null)
        case "SET":
            guard command.arguments.count >= 3 else { return error("ERR wrong number of arguments for 'set' command") }
            server.set(command.arguments[1], command.arguments[2], database: database)
            return .value(.ok)
        case "DEL", "UNLINK":
            let removed = command.arguments.dropFirst().filter { server.value($0, database: database) != nil }
            for key in removed { server.set(key, nil, database: database) }
            return .value(.integer(Int64(removed.count)))
        case "EXISTS", "TOUCH":
            return .value(.integer(Int64(command.arguments.dropFirst().filter { server.value($0, database: database) != nil }.count)))
        case "MGET":
            return .value(.array(command.arguments.dropFirst().map { server.value($0, database: database).map(RedisValue.bulk) ?? .null }))
        case "MSET":
            let pairs = Array(command.arguments.dropFirst())
            guard !pairs.isEmpty, pairs.count.isMultiple(of: 2) else { return error("ERR wrong number of arguments for 'mset' command") }
            for index in stride(from: 0, to: pairs.count, by: 2) { server.set(pairs[index], pairs[index + 1], database: database) }
            return .value(.ok)
        case "INCR":
            guard command.arguments.count == 2 else { return error("ERR wrong number of arguments for 'incr' command") }
            let current = server.value(command.arguments[1], database: database).flatMap { Int64(String(decoding: $0, as: UTF8.self)) } ?? 0
            server.set(command.arguments[1], Data(String(current + 1).utf8), database: database)
            return .value(.integer(current + 1))
        case "DBSIZE":
            return .value(.integer(Int64(server.keys(database: database).count)))
        case "FLUSHDB":
            server.flush(database: database)
            return .value(.ok)
        case "MULTI":
            if inTransaction { return error("ERR MULTI calls can not be nested") }
            lock.withLock { queued = [] }
            return .value(.ok)
        case "EXEC":
            guard let commands = lock.withLock({ () -> [RedisCommand]? in
                defer { queued = nil }
                return queued
            }) else { return error("ERR EXEC without MULTI") }
            var results: [RedisValue] = []
            for queuedCommand in commands {
                if case .value(let value) = await answer(queuedCommand, server: server) { results.append(value) } else { results.append(.null) }
            }
            return .value(.array(results))
        case "DISCARD":
            guard lock.withLock({ () -> Bool in
                defer { queued = nil }
                return queued != nil
            }) else { return error("ERR DISCARD without MULTI") }
            return .value(.ok)
        case "WATCH", "UNWATCH":
            if inTransaction, name == "WATCH" { return error("ERR WATCH inside MULTI is not allowed") }
            return .value(.ok)
        case "SUBSCRIBE", "PSUBSCRIBE", "SSUBSCRIBE", "UNSUBSCRIBE", "PUNSUBSCRIBE", "SUNSUBSCRIBE":
            return subscription(name, Array(command.arguments.dropFirst()))
        case "PUBLISH", "SPUBLISH":
            guard command.arguments.count == 3 else { return error("ERR wrong number of arguments for '\(name.lowercased())' command") }
            return .value(.integer(Int64(server.publish(channel: command.arguments[1], message: command.arguments[2], shard: name == "SPUBLISH"))))
        case "MONITOR":
            lock.withLock { monitoring = true }
            return .value(.ok)
        case "DEBUG" where arguments.first?.uppercased() == "SLEEP":
            let seconds = arguments.count > 1 ? Double(arguments[1]) ?? 0 : 0
            return .delay(.milliseconds(Int64(seconds * 1_000)), then: .value(.ok))
        default:
            let start = arguments.prefix(3).map { "'\($0)'" }.joined(separator: " ")
            return error("ERR unknown command '\(command.name.lowercased())', with args beginning with: \(start)")
        }
    }

    private func hello(_ arguments: [String], settings: ScriptedRedisServer.Settings) -> ScriptedRedisServer.Reply {
        func error(_ message: String) -> ScriptedRedisServer.Reply { .value(.error(RedisError(message: message))) }
        guard settings.knowsHello else {
            return error("ERR unknown command 'HELLO', with args beginning with: " + arguments.prefix(3).map { "'\($0)'" }.joined(separator: " "))
        }
        var version = lock.withLock { protocolVersion }
        var index = 0
        if let first = arguments.first {
            guard let number = Int(first), number == 2 || number == 3 else { return error("NOPROTO unsupported protocol version") }
            if number == 3, !settings.speaksRESP3 { return error("NOPROTO sorry, this protocol version is not supported.") }
            version = number == 3 ? .resp3 : .resp2
            index = 1
        }
        var signIn: (user: String, password: String)?
        var setName: String?
        while index < arguments.count {
            switch arguments[index].uppercased() {
            case "AUTH" where index + 2 < arguments.count:
                signIn = (arguments[index + 1], arguments[index + 2])
                index += 3
            case "SETNAME" where index + 1 < arguments.count:
                setName = arguments[index + 1]
                index += 2
            default:
                return error("ERR Syntax error in HELLO option '\(arguments[index])'")
            }
        }
        if let signIn {
            guard check(user: signIn.user, password: signIn.password, settings: settings) else {
                return error("WRONGPASS invalid username-password pair or user is disabled.")
            }
            lock.withLock {
                authenticated = true
                user = signIn.user == "default" ? nil : signIn.user
            }
        } else if !lock.withLock({ authenticated }) {
            return error("NOAUTH HELLO must be called with the client already authenticated, otherwise the HELLO <proto> AUTH <user> <pass> option can be used to authenticate the client and select the RESP protocol version at the same time")
        }
        if let setName {
            guard !setName.contains(" ") else { return error("ERR Client names cannot contain spaces, newlines or special characters.") }
            lock.withLock { name = setName }
        }
        lock.withLock { protocolVersion = version }
        return .value(.map([
            RedisPair(key: .bulk("server"), value: .bulk(settings.serverName)),
            RedisPair(key: .bulk("version"), value: .bulk(settings.version)),
            RedisPair(key: .bulk("proto"), value: .integer(Int64(version.rawValue))),
            RedisPair(key: .bulk("id"), value: .integer(Int64(id))),
            RedisPair(key: .bulk("mode"), value: .bulk(settings.mode)),
            RedisPair(key: .bulk("role"), value: .bulk("master")),
            RedisPair(key: .bulk("modules"), value: .array([])),
        ]))
    }

    private func auth(_ arguments: [String], settings: ScriptedRedisServer.Settings) -> ScriptedRedisServer.Reply {
        func error(_ message: String) -> ScriptedRedisServer.Reply { .value(.error(RedisError(message: message))) }
        let signIn: (user: String, password: String)
        switch arguments.count {
        case 1:
            if settings.password == nil, settings.users.isEmpty {
                return error(settings.knowsHello
                    ? "ERR AUTH <password> called without any password configured for the default user. Are you sure your configuration is correct?"
                    : "ERR Client sent AUTH, but no password is set")
            }
            signIn = ("default", arguments[0])
        case 2 where settings.knowsHello:
            signIn = (arguments[0], arguments[1])
        default:
            return error("ERR wrong number of arguments for 'auth' command")
        }
        guard check(user: signIn.user, password: signIn.password, settings: settings) else {
            return error(settings.knowsHello ? "WRONGPASS invalid username-password pair or user is disabled." : "ERR invalid password")
        }
        lock.withLock {
            authenticated = true
            user = signIn.user == "default" ? nil : signIn.user
        }
        return .value(.ok)
    }

    private func check(user: String, password: String, settings: ScriptedRedisServer.Settings) -> Bool {
        if user == "default" { return settings.password.map { $0 == password } ?? true }
        guard let known = settings.users[user], known.isEnabled else { return false }
        return known.password == password
    }

    private func client(_ arguments: [String], settings: ScriptedRedisServer.Settings) -> ScriptedRedisServer.Reply {
        func error(_ message: String) -> ScriptedRedisServer.Reply { .value(.error(RedisError(message: message))) }
        switch arguments.first?.uppercased() {
        case "SETNAME":
            guard arguments.count == 2, !arguments[1].contains(" ") else { return error("ERR Client names cannot contain spaces, newlines or special characters.") }
            lock.withLock { name = arguments[1] }
            return .value(.ok)
        case "GETNAME":
            return .value(clientName.map { .bulk($0) } ?? .null)
        case "ID":
            guard settings.knowsClientID else { return error("ERR Syntax error, try CLIENT (LIST | KILL | GETNAME | SETNAME | PAUSE | REPLY)") }
            return .value(.integer(Int64(id)))
        default:
            return error("ERR unknown subcommand '\(arguments.first ?? "")'. Try CLIENT HELP.")
        }
    }

    private func info(settings: ScriptedRedisServer.Settings, server: ScriptedRedisServer) -> String {
        var lines = ["# Server", "redis_version:\(settings.version)", "redis_mode:\(settings.mode)", "tcp_port:\(server.port)"]
        if settings.serverName != "redis" { lines.append("server_name:\(settings.serverName)") }
        lines += ["", "# Clients", "connected_clients:\(server.openClients)"]
        if settings.mode == "cluster" { lines += ["", "# Cluster", "cluster_enabled:1"] }
        lines += ["", "# Keyspace"]
        for entry in server.keyspace { lines.append("db\(entry.database):keys=\(entry.keys),expires=0,avg_ttl=0") }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    // MARK: Pub/Sub

    private func subscription(_ name: String, _ targets: [Data]) -> ScriptedRedisServer.Reply {
        let kind = name.lowercased()
        let reply: [RedisValue] = lock.withLock {
            func confirmation(_ target: RedisValue, count: Int) -> RedisValue {
                let elements: [RedisValue] = [.bulk(kind), target, .integer(Int64(count))]
                return protocolVersion == .resp3 ? .push(elements) : .array(elements)
            }
            var replies: [RedisValue] = []
            switch name {
            case "SUBSCRIBE", "PSUBSCRIBE":
                for target in targets {
                    if name == "SUBSCRIBE" { channels.insert(target) } else { patterns.insert(target) }
                    replies.append(confirmation(.bulk(target), count: subscriptionCount))
                }
            case "SSUBSCRIBE":
                for target in targets {
                    shardChannels.insert(target)
                    replies.append(confirmation(.bulk(target), count: shardChannels.count))
                }
            default:
                let isShard = name == "SUNSUBSCRIBE"
                let current: Set<Data> = name == "UNSUBSCRIBE" ? channels : name == "PUNSUBSCRIBE" ? patterns : shardChannels
                let leaving = targets.isEmpty ? current.sorted { $0.lexicographicallyPrecedes($1) } : targets
                if leaving.isEmpty { replies.append(confirmation(.null, count: isShard ? shardChannels.count : subscriptionCount)) }
                for target in leaving {
                    switch name {
                    case "UNSUBSCRIBE": channels.remove(target)
                    case "PUNSUBSCRIBE": patterns.remove(target)
                    default: shardChannels.remove(target)
                    }
                    replies.append(confirmation(.bulk(target), count: isShard ? shardChannels.count : subscriptionCount))
                }
            }
            return replies
        }
        guard !targets.isEmpty || !name.hasPrefix("SUB") && !name.hasPrefix("PSUB") && !name.hasPrefix("SSUB") else {
            return .value(.error(RedisError(message: "ERR wrong number of arguments for '\(kind)' command")))
        }
        return .values(reply)
    }

    /// Sends a published message when this connection subscribes to its channel (or a pattern matching it); returns 1
    /// when it did.
    func deliver(channel: Data, message: Data, shard: Bool) -> Int {
        let outgoing: [RedisValue] = lock.withLock {
            var outgoing: [RedisValue] = []
            func wrap(_ elements: [RedisValue]) -> RedisValue { protocolVersion == .resp3 ? .push(elements) : .array(elements) }
            if shard {
                if shardChannels.contains(channel) { outgoing.append(wrap([.bulk("smessage"), .bulk(channel), .bulk(message)])) }
                return outgoing
            }
            if channels.contains(channel) { outgoing.append(wrap([.bulk("message"), .bulk(channel), .bulk(message)])) }
            for pattern in patterns where Self.matches(pattern: String(decoding: pattern, as: UTF8.self), String(decoding: channel, as: UTF8.self)) {
                outgoing.append(wrap([.bulk("pmessage"), .bulk(pattern), .bulk(channel), .bulk(message)]))
            }
            return outgoing
        }
        if !outgoing.isEmpty { write(outgoing) }
        return outgoing.isEmpty ? 0 : 1
    }

    /// Glob matching with `*` and `?`, enough for tests.
    static func matches(pattern: String, _ text: String) -> Bool {
        let pattern = Array(pattern)
        let text = Array(text)
        func match(_ p: Int, _ t: Int) -> Bool {
            if p == pattern.count { return t == text.count }
            if pattern[p] == "*" { return (t...text.count).contains { match(p + 1, $0) } }
            guard t < text.count, pattern[p] == "?" || pattern[p] == text[t] else { return false }
            return match(p + 1, t + 1)
        }
        return match(0, 0)
    }
}

/// The RedisTLS fixture's identities.
enum RedisTestTLS {
    static let password = "puggle"

    static func data(_ name: String) throws -> Data {
        guard let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures/RedisTLS") else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: name])
        }
        return try Data(contentsOf: url)
    }

    /// `server` or `client`.
    static func identity(_ name: String) throws -> SecIdentity {
        try ClientIdentity(pkcs12: try data(name + ".p12"), password: password).identity
    }

    /// A CA certificate of the fixture as the TLS settings keep it: `ca.pem` (which signed the server's) or
    /// `other-ca.pem` (which didn't).
    static func ca(_ name: String = "ca.pem") throws -> CACertificate {
        CACertificate(fileName: name, pem: String(decoding: try data(name), as: UTF8.self))
    }

    /// When the fixture's server certificate expires (macOS accepts at most 825 days); `regenerate.sh` makes a new one.
    static func serverCertificateExpiry() throws -> Date? {
        let identity = try identity("server")
        var certificate: SecCertificate?
        SecIdentityCopyCertificate(identity, &certificate)
        guard let certificate, let values = SecCertificateCopyValues(certificate, [kSecOIDX509V1ValidityNotAfter] as CFArray, nil) as? [String: Any],
              let entry = values[kSecOIDX509V1ValidityNotAfter as String] as? [String: Any],
              let seconds = (entry[kSecPropertyKeyValue as String] as? NSNumber)?.doubleValue else { return nil }
        return Date(timeIntervalSinceReferenceDate: seconds)
    }
}
