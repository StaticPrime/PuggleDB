import Foundation

/// A made-up Redis that lives in memory, for the self-test, screenshots and the sample data mode: 16 logical
/// databases of strings, hashes (with field expiry), lists, sets, sorted sets, streams (with consumer groups) and JSON
/// documents, answered with Redis 8.2's replies and errors, in RESP2 or RESP3.
///
/// It runs the commands PuggleDB's Browser, Workbench, CLI and analysis tools send: connection commands (`PING`,
/// `SELECT`, `HELLO`, `CLIENT …`), key commands (`SCAN`, `TYPE`, `TTL`, `EXPIRE`, `RENAME`, `COPY`, `MEMORY USAGE`,
/// `OBJECT …`), each type's commands, `JSON.*`, server commands (`INFO`, `CONFIG GET`/`SET`, `SLOWLOG`, `COMMAND
/// COUNT`/`INFO`/`DOCS`, `MODULE LIST`, `TIME`), transactions (`MULTI`, `EXEC`, `WATCH`), Pub/Sub between its own
/// clients, and MONITOR. `COMMAND LIST` names every command it knows; anything else gets Redis's "unknown command".
///
/// Keys expire lazily when touched and in a sweep that runs at most every 100 milliseconds of its clock, which tests
/// can set and move by hand (`RedisSampleClock`). Each command "takes" a made-up but deterministic time, which the
/// slow log, `INFO commandstats` and the CPU counters use. Blocking commands answer at once instead of waiting.
///
/// Commands run one at a time under a lock. Each connection is a client (`openClient`); Pub/Sub messages, MONITOR
/// lines and RESP3 pushes go to the client's `messages` callback, which is called under the lock and must not call
/// back into the server.
public final class RedisSampleServer: @unchecked Sendable {
    // Unchecked: all mutable state is in `state`, only touched under `lock`.

    /// The server's identity and its clock.
    public struct Configuration: Sendable {
        /// The version `INFO`, `HELLO` and the connector report.
        public var version: RedisVersion
        /// The address `CLIENT LIST`'s `laddr` and `INFO`'s `tcp_port` report.
        public var host: String
        /// The port `INFO` and `CLIENT LIST` report.
        public var port: Int
        /// How many logical databases there are (16, as Redis's default).
        public var databaseCount: Int
        /// The clock everything time-based reads.
        public var clock: RedisSampleClock
        /// Seeds the server's IDs (`run_id`, replication ID) and its random choices (`RANDOMKEY`, `HRANDFIELD`).
        public var seed: UInt64

        /// A configuration: Redis 8.2.3 at 127.0.0.1:6379 with 16 databases on the real clock, unless told otherwise.
        public init(version: RedisVersion = RedisVersion(8, 2, 3), host: String = "127.0.0.1", port: Int = 6379, databaseCount: Int = 16,
                    clock: RedisSampleClock = RedisSampleClock(), seed: UInt64 = 0x5075_6767_6C65_5244) {
            self.version = version
            self.host = host
            self.port = port
            self.databaseCount = databaseCount
            self.clock = clock
            self.seed = seed
        }
    }

    /// The server's identity and clock.
    public let configuration: Configuration
    /// The clock everything time-based reads.
    public var clock: RedisSampleClock { configuration.clock }

    let lock = NSRecursiveLock()
    var state: RedisSampleState
    /// The client `run(_:)` and the sample data's loading use: database 0, RESP2, left out of `CLIENT LIST`.
    private(set) var sharedClientID: Int64 = 0

    /// An empty server (`RedisSampleData.makeServer()` makes one with the sample data).
    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        let now = configuration.clock.milliseconds
        state = RedisSampleState(databaseCount: configuration.databaseCount, now: now, seed: configuration.seed)
        sharedClientID = openClient(name: nil, database: 0, protocolVersion: .resp2, address: "127.0.0.1:50000")
        lock.withLock {
            state.clients[sharedClientID]?.isInternal = true
            state.totalConnectionsReceived = 0
        }
    }

    // MARK: Clients

    /// Opens a client (one connection): its own database, protocol, name, transaction and subscriptions.
    /// - Parameters:
    ///   - messages: receives what the server sends without being asked (Pub/Sub messages and confirmations sent by
    ///     `run(_:client:)`'s extra replies, MONITOR lines, RESP3 pushes).
    ///   - closed: called when the server closes the client (`CLIENT KILL`, `QUIT`).
    /// - Returns: the client's ID (`CLIENT ID`).
    @discardableResult
    public func openClient(name: String? = nil, database: Int = 0, protocolVersion: RedisProtocolVersion = .resp2, address: String? = nil,
                           messages: (@Sendable (RedisValue) -> Void)? = nil, closed: (@Sendable () -> Void)? = nil) -> Int64 {
        lock.withLock {
            let now = clock.milliseconds
            let id = state.nextClientID
            state.nextClientID += 1
            state.totalConnectionsReceived += 1
            let client = RedisSampleClient(id: id, address: address ?? "127.0.0.1:\(52_000 + Int(id * 37 % 9_000))", createdAt: now)
            client.name = name.flatMap { $0.isEmpty ? nil : $0 }
            client.database = max(0, min(database, configuration.databaseCount - 1))
            client.protocolVersion = protocolVersion.rawValue
            client.messages = messages
            client.closed = closed
            state.clients[id] = client
            return id
        }
    }

    /// Closes a client: its subscriptions and MONITOR end.
    public func closeClient(_ id: Int64) {
        lock.withLock { removeClient(id, notify: false) }
    }

    /// Forgets a client: its subscriptions, MONITOR and watches end; `notify` calls its `closed` callback.
    func removeClient(_ id: Int64, notify: Bool) {
        guard let client = state.clients.removeValue(forKey: id) else { return }
        for channel in client.channels { unsubscribeChannel(channel, client: id, kind: .channel) }
        for pattern in client.patterns { unsubscribeChannel(pattern, client: id, kind: .pattern) }
        for channel in client.shardChannels { unsubscribeChannel(channel, client: id, kind: .shard) }
        state.monitors.removeAll { $0 == id }
        unwatchAll(client)
        if notify { client.closed?() }
    }

    /// Whether a client is still open.
    public func isOpen(_ id: Int64) -> Bool { lock.withLock { state.clients[id] != nil } }

    /// The logical database a client is using.
    public func database(of id: Int64) -> Int { lock.withLock { state.clients[id]?.database ?? 0 } }

    /// Whether a client is running MONITOR.
    public func isMonitoring(_ id: Int64) -> Bool { lock.withLock { state.clients[id]?.isMonitor ?? false } }

    /// The protocol a client speaks (after any `HELLO`).
    public func protocolVersion(of id: Int64) -> RedisProtocolVersion {
        lock.withLock { RedisProtocolVersion(rawValue: state.clients[id]?.protocolVersion ?? 2) ?? .resp2 }
    }

    // MARK: Running commands

    /// Runs a command for a client and returns its replies: one for almost every command, one per channel for
    /// `SUBSCRIBE`, `PSUBSCRIBE`, `SSUBSCRIBE` and their `UNSUBSCRIBE`s, none after `MONITOR`'s own reply.
    public func run(_ command: RedisCommand, client id: Int64) -> [RedisValue] {
        lock.withLock { dispatch(command.arguments, client: id) }
    }

    /// Runs a command on the server's own client (database 0, RESP2) and returns its reply, for tests and for loading
    /// data.
    @discardableResult
    public func run(_ command: RedisCommand) -> RedisValue {
        run(command, client: sharedClientID).first ?? .null
    }

    @discardableResult
    public func run(_ name: String, _ arguments: RedisArgument...) -> RedisValue {
        run(RedisCommand(name, arguments: arguments))
    }

    /// Runs commands in order on one client, as a pipeline: one reply per command (the first reply of commands that
    /// send several).
    public func pipeline(_ commands: [RedisCommand], client id: Int64) -> [RedisValue] {
        lock.withLock { commands.map { dispatch($0.arguments, client: id).first ?? .null } }
    }

    /// Runs commands in order on a client in `database` (moving it there first), as a pooled connection does: one
    /// reply per command.
    public func run(_ commands: [RedisCommand], client id: Int64, database: Int) -> [RedisValue] {
        lock.withLock {
            if database >= 0, database < state.databases.count { state.clients[id]?.database = database }
            return commands.map { dispatch($0.arguments, client: id).first ?? .null }
        }
    }

    // MARK: Loading data

    /// Runs a command on the server's own client in a database, for loading data (no MONITOR clients see it).
    @discardableResult
    func load(_ arguments: [Data], database: Int) -> RedisValue {
        lock.withLock {
            state.clients[sharedClientID]?.database = database
            defer { state.clients[sharedClientID]?.database = 0 }
            return dispatch(arguments, client: sharedClientID).first ?? .null
        }
    }

    /// Forgets the counters loading data moved (commands, hits, writes since the last save), so the server starts
    /// fresh.
    func finishLoading() {
        lock.withLock {
            state.totalCommandsProcessed = 0
            state.commandMicroseconds = 0
            state.recentCommandTimes = []
            state.commandStats = [:]
            state.errorStats = [:]
            state.totalErrorReplies = 0
            state.keyspaceHits = 0
            state.keyspaceMisses = 0
            state.expiredKeys = 0
            state.dirty = 0
            state.slowlog = []
            if let client = state.clients[sharedClientID] {
                client.totalCommands = 0
                client.totalNetInput = 0
                client.totalNetOutput = 0
                client.lastCommand = "NULL"
            }
        }
    }

    /// Adds a pretend client that shows in `CLIENT LIST` (one of the sample shop's own services).
    func addSimulatedClient(name: String, address: String, database: Int, ageSeconds: Int64, idleSeconds: Int64, lastCommand: String, now: Int64) {
        let id = state.nextClientID
        state.nextClientID += 1
        let client = RedisSampleClient(id: id, address: address, createdAt: now - ageSeconds * 1000)
        client.name = name
        client.database = database
        client.lastInteraction = now - idleSeconds * 1000
        client.lastCommand = lastCommand
        client.isSimulated = true
        client.totalCommands = max(1, ageSeconds / max(1, idleSeconds + 1))
        state.clients[id] = client
    }

    /// Deletes every key whose expiry has passed, as Redis's background sweep does.
    public func sweepExpiredKeys() {
        lock.withLock { sweep(now: clock.milliseconds, force: true) }
    }

    /// How many keys each logical database holds (databases without keys are left out).
    public var keyCounts: [Int: Int] {
        lock.withLock {
            var counts: [Int: Int] = [:]
            for (index, database) in state.databases.enumerated() where !database.isEmpty { counts[index] = database.count }
            return counts
        }
    }

    // MARK: Dispatch

    func dispatch(_ arguments: [Data], client id: Int64) -> [RedisValue] {
        guard let client = state.clients[id] else { return [.error(RedisError(message: "ERR the connection is closed"))] }
        let now = clock.milliseconds
        sweep(now: now, force: false)
        guard let first = arguments.first else { return [RedisSampleError.reply("ERR empty command")] }
        client.lastInteraction = now
        client.totalNetInput += Int64(arguments.reduce(16) { $0 + $1.count + 8 })
        let name = RedisSampleText.string(first).lowercased()
        guard let spec = RedisSampleCommandTable.commands[name] else {
            if client.transaction != nil { client.transactionFailed = true }
            countError("ERR")
            return [RedisSampleError.unknownCommand(arguments)]
        }
        let resolved: RedisSampleCommandSpec
        switch spec.resolve(arguments) {
        case .success(let found): resolved = found
        case .failure(let error):
            if client.transaction != nil { client.transactionFailed = true }
            countError("ERR")
            return [error.reply]
        }
        client.lastCommand = resolved.name
        if client.isMonitor, name != "quit", name != "reset" {
            return [RedisSampleError.reply("ERR Replica can't interact with the keyspace")]
        }
        if client.protocolVersion == 2, client.subscriptionCount > 0, !RedisSampleCommandTable.allowedWhileSubscribed.contains(name) {
            return [RedisSampleError.reply("ERR Can't execute '\(resolved.name)': only (P|S)SUBSCRIBE / (P|S)UNSUBSCRIBE / PING / QUIT / RESET are allowed in this context")]
        }
        if client.transaction != nil, !RedisSampleCommandTable.transactionControl.contains(name) {
            client.transaction?.append(arguments)
            return [.simple("QUEUED")]
        }
        let replies = execute(resolved, arguments, client: client, now: now)
        client.totalCommands += 1
        client.totalNetOutput += Int64(replies.reduce(0) { $0 + Self.estimatedSize($1) })
        closePendingClients()
        return replies
    }

    /// Runs one resolved command (directly, or from `EXEC`): the handler, then stats, the slow log and MONITOR.
    func execute(_ spec: RedisSampleCommandSpec, _ arguments: [Data], client: RedisSampleClient, now: Int64) -> [RedisValue] {
        let call = RedisSampleCall(arguments: arguments, client: client, now: now)
        let reply = spec.handler?(self, call) ?? RedisSampleError.syntax
        let replies: [RedisValue]
        if RedisSampleCommandTable.multipleReplies.contains(spec.name), case .array(let each) = reply {
            replies = each
        } else {
            replies = [reply]
        }
        let duration = RedisSampleCost.microseconds(for: spec.name, arguments: arguments, reply: replies.first ?? .null, server: self)
        record(spec, arguments, client: client, now: now, duration: duration, failed: replies.first?.error != nil)
        if let error = replies.first?.error { countError(error.code) }
        return replies
    }

    /// Counts a command for INFO, the slow log and MONITOR.
    private func record(_ spec: RedisSampleCommandSpec, _ arguments: [Data], client: RedisSampleClient, now: Int64, duration: Int64, failed: Bool) {
        state.totalCommandsProcessed += 1
        state.commandMicroseconds += duration
        state.recentCommandTimes.append(now)
        if state.recentCommandTimes.count > 4096 { state.recentCommandTimes.removeFirst(2048) }
        var stats = state.commandStats[spec.name] ?? RedisSampleCommandStats()
        stats.calls += 1
        stats.microseconds += duration
        if failed { stats.failedCalls += 1 }
        state.commandStats[spec.name] = stats
        if !spec.flags.contains("skip_slowlog") {
            let threshold = state.settings.integer("slowlog-log-slower-than") ?? 10_000
            if threshold >= 0, duration >= threshold {
                addSlowlogEntry(arguments, client: client, now: now, duration: duration)
            }
        }
        if !state.monitors.isEmpty, !spec.flags.contains("admin"), !spec.flags.contains("skip_monitor") {
            feedMonitors(arguments, client: client, now: now, redacted: spec.name == "auth" || spec.name == "hello")
        }
    }

    /// Counts an error reply for INFO's errorstats.
    private func countError(_ code: String) {
        state.totalErrorReplies += 1
        state.errorStats[code, default: 0] += 1
    }

    /// A reply's size on the wire, roughly, for the network counters.
    static func estimatedSize(_ value: RedisValue) -> Int {
        switch value {
        case .bulk(let data): data.count + 8
        case .simple(let text): text.utf8.count + 3
        case .error(let error): error.message.utf8.count + 3
        case .array(let values), .set(let values), .push(let values): values.reduce(4) { $0 + estimatedSize($1) }
        case .map(let pairs): pairs.reduce(4) { $0 + estimatedSize($1.key) + estimatedSize($1.value) }
        case .verbatim(_, let text): text.utf8.count + 12
        default: 6
        }
    }

    // MARK: Slow log and MONITOR

    func addSlowlogEntry(_ arguments: [Data], client: RedisSampleClient, now: Int64, duration: Int64) {
        let maximumArguments = 32
        let maximumLength = 128
        var logged: [Data] = []
        for (offset, argument) in arguments.enumerated() {
            if offset == maximumArguments - 1, arguments.count > maximumArguments {
                logged.append(Data("... (\(arguments.count - maximumArguments + 1) more arguments)".utf8))
                break
            }
            if argument.count > maximumLength {
                logged.append(argument.prefix(maximumLength) + Data("... (\(argument.count - maximumLength) more bytes)".utf8))
            } else {
                logged.append(argument)
            }
        }
        let entry = RedisSampleSlowlogEntry(id: state.nextSlowlogID, time: now / 1000, microseconds: duration, arguments: logged,
                                            address: client.address, clientName: client.name ?? "")
        state.nextSlowlogID += 1
        state.slowlog.insert(entry, at: 0)
        let limit = max(0, Int(state.settings.integer("slowlog-max-len") ?? 128))
        if state.slowlog.count > limit { state.slowlog.removeLast(state.slowlog.count - limit) }
    }

    /// Sends a command's MONITOR line to every monitoring client but the one that ran it.
    private func feedMonitors(_ arguments: [Data], client: RedisSampleClient, now: Int64, redacted: Bool) {
        state.monitorSequence = (state.monitorSequence + 1) % 1000
        let micros = now % 1000 * 1000 + state.monitorSequence
        let stamp = "\(now / 1000)." + String(format: "%06lld", micros)
        let name = RedisSampleText.string(arguments[0]).lowercased()
        var words = [RedisSampleText.quoted(arguments[0])]
        var redactNext = 0
        for argument in arguments.dropFirst() {
            if redacted, name == "auth" || redactNext > 0 {
                words.append("\"(redacted)\"")
                redactNext = max(0, redactNext - 1)
                continue
            }
            words.append(RedisSampleText.quoted(argument))
            if redacted, RedisSampleText.string(argument).uppercased() == "AUTH" { redactNext = 2 }
        }
        let line = RedisValue.simple("\(stamp) [\(client.database) \(client.address)] " + words.joined(separator: " "))
        for monitor in state.monitors where monitor != client.id {
            state.clients[monitor]?.messages?(line)
        }
    }

    // MARK: Expiry

    /// Deletes expired keys and hash fields, at most every 100 milliseconds unless forced.
    func sweep(now: Int64, force: Bool) {
        guard force || now - state.lastSweep >= 100 || now < state.lastSweep else { return }
        state.lastSweep = now
        for database in state.databases.indices {
            for key in state.databases[database].expiredKeys(now: now) {
                state.databases[database].remove(key)
                state.expiredKeys += 1
                state.expiredKeysActive += 1
                touchWatchedKey(key, database: database)
            }
        }
    }

    /// The key's entry, deleting it first when it has expired.
    func entry(_ key: Data, database: Int, now: Int64) -> RedisSampleEntry? {
        guard let entry = state.databases[database][key] else { return nil }
        if let expiresAt = entry.expiresAt, expiresAt <= now {
            state.databases[database].remove(key)
            state.expiredKeys += 1
            touchWatchedKey(key, database: database)
            return nil
        }
        return entry
    }

    /// The key's value for a read, counting a keyspace hit or miss and its access.
    func read(_ key: Data, _ call: RedisSampleCall) -> RedisSampleValue? {
        guard let found = entry(key, database: call.database, now: call.now) else {
            state.keyspaceMisses += 1
            return nil
        }
        state.keyspaceHits += 1
        state.databases[call.database].touch(key, now: call.now)
        if case .hash(let hash) = found.value, hash.hasExpiringFields {
            state.expiredSubkeys += Int64(hash.removeExpired(now: call.now))
            if hash.isEmpty {
                deleteKey(key, database: call.database)
                return nil
            }
        }
        return found.value
    }

    /// Marks a key written: transactions watching it will fail.
    func touchWatchedKey(_ key: Data, database: Int) {
        guard let watchers = state.watchedKeys[database]?[key] else { return }
        for watcher in watchers { state.clients[watcher]?.watchedKeyChanged = true }
    }

    /// Stores a value under a key (a new key, or a new value for one), keeping the expiry when `keepingTTL`.
    func store(_ key: Data, _ value: RedisSampleValue, database: Int, now: Int64, keepingTTL: Bool = false, expiresAt: Int64? = nil) {
        let existing = state.databases[database][key]
        let expiry = keepingTTL ? existing?.expiresAt : expiresAt
        state.databases[database].set(key, RedisSampleEntry(value: value, expiresAt: expiry, lastAccess: now))
        touchWatchedKey(key, database: database)
        state.dirty += 1
    }

    /// Records a change made in place to a key's collection.
    func modified(_ key: Data, database: Int, now: Int64) {
        state.databases[database].touch(key, now: now)
        touchWatchedKey(key, database: database)
        state.dirty += 1
    }

    @discardableResult
    func deleteKey(_ key: Data, database: Int) -> Bool {
        guard state.databases[database].remove(key) != nil else { return false }
        touchWatchedKey(key, database: database)
        state.dirty += 1
        return true
    }

    /// The encoding limits from the current settings.
    var limits: RedisSampleEncodingLimits { state.settings.encodingLimits }

    // MARK: Watching

    func unwatchAll(_ client: RedisSampleClient) {
        for (database, key) in client.watched {
            state.watchedKeys[database]?[key]?.remove(client.id)
            if state.watchedKeys[database]?[key]?.isEmpty == true { state.watchedKeys[database]?[key] = nil }
        }
        client.watched = []
        client.watchedKeyChanged = false
    }
}

// MARK: - State

/// One client (connection) of the sample server.
final class RedisSampleClient {
    let id: Int64
    let address: String
    let createdAt: Int64
    var name: String?
    var database = 0
    var protocolVersion = 2
    var libraryName = ""
    var libraryVersion = ""
    var lastInteraction: Int64
    var lastCommand = "NULL"
    var totalCommands: Int64 = 0
    var totalNetInput: Int64 = 0
    var totalNetOutput: Int64 = 0
    var messages: (@Sendable (RedisValue) -> Void)?
    var closed: (@Sendable () -> Void)?
    var isMonitor = false
    /// A pretend client from the sample data: it shows in `CLIENT LIST` but sends nothing.
    var isSimulated = false
    /// The server's own client (`run(_:)`), left out of `CLIENT LIST` and the client count.
    var isInternal = false
    var channels: [Data] = []
    var patterns: [Data] = []
    var shardChannels: [Data] = []
    /// Queued commands while in MULTI.
    var transaction: [[Data]]?
    var transactionFailed = false
    var watched: [(Int, Data)] = []
    var watchedKeyChanged = false

    /// A client with its ID, address and the time it connected.
    init(id: Int64, address: String, createdAt: Int64) {
        self.id = id
        self.address = address
        self.createdAt = createdAt
        lastInteraction = createdAt
    }

    var subscriptionCount: Int { channels.count + patterns.count + shardChannels.count }
}

/// One slow log entry.
struct RedisSampleSlowlogEntry {
    var id: Int64
    /// Seconds since 1970.
    var time: Int64
    var microseconds: Int64
    var arguments: [Data]
    var address: String
    var clientName: String
}

/// Calls, time and failures of one command, for `INFO commandstats`.
struct RedisSampleCommandStats {
    var calls: Int64 = 0
    var microseconds: Int64 = 0
    var failedCalls: Int64 = 0
}

/// Everything the sample server holds and counts.
struct RedisSampleState {
    var databases: [RedisSampleDatabase]
    var clients: [Int64: RedisSampleClient] = [:]
    var nextClientID: Int64 = 3
    var settings = RedisSampleSettings()
    var slowlog: [RedisSampleSlowlogEntry] = []
    var nextSlowlogID: Int64 = 0
    var channels: [Data: [Int64]] = [:]
    var patterns: [Data: [Int64]] = [:]
    var shardChannels: [Data: [Int64]] = [:]
    var monitors: [Int64] = []
    var monitorSequence: Int64 = 0
    /// Clients to close once the current reply is out (`QUIT`, `CLIENT KILL` of oneself).
    var pendingClose: Set<Int64> = []
    var memoryPeak: Int64 = 0
    var watchedKeys: [Int: [Data: Set<Int64>]] = [:]
    var lastSweep: Int64
    var startedAt: Int64
    var lastSave: Int64
    var dirty: Int64 = 0
    var random: SampleRandom
    let runID: String
    let replicationID: String
    // Counters for INFO.
    var totalConnectionsReceived: Int64 = 0
    var totalCommandsProcessed: Int64 = 0
    var commandMicroseconds: Int64 = 0
    var recentCommandTimes: [Int64] = []
    var commandStats: [String: RedisSampleCommandStats] = [:]
    var errorStats: [String: Int64] = [:]
    var totalErrorReplies: Int64 = 0
    var keyspaceHits: Int64 = 0
    var keyspaceMisses: Int64 = 0
    var expiredKeys: Int64 = 0
    var expiredKeysActive: Int64 = 0
    var expiredSubkeys: Int64 = 0
    /// What the server had done before it was created (the sample data's story), added to the live counters.
    var baseline = RedisSampleBaseline()

    /// An empty server's state, with run and replication IDs from the seed.
    init(databaseCount: Int, now: Int64, seed: UInt64) {
        databases = Array(repeating: RedisSampleDatabase(), count: max(1, databaseCount))
        lastSweep = now
        startedAt = now
        lastSave = now
        var random = SampleRandom(seed: seed)
        func hex(_ count: Int) -> String {
            (0..<count).map { _ in String(format: "%x", random.integer(in: 0...15)) }.joined()
        }
        runID = hex(40)
        replicationID = hex(40)
        self.random = random
    }
}

/// Counters a long-running server would have built up, so a fresh sample server's INFO looks lived in.
struct RedisSampleBaseline {
    var commandsProcessed: Int64 = 0
    var connectionsReceived: Int64 = 0
    var networkInputBytes: Int64 = 0
    var networkOutputBytes: Int64 = 0
    var keyspaceHits: Int64 = 0
    var keyspaceMisses: Int64 = 0
    var expiredKeys: Int64 = 0
    /// The ops per second the made-up traffic hovers around.
    var opsPerSecond: Double = 0
    /// CPU seconds the server had used.
    var cpuSystem: Double = 0
    var cpuUser: Double = 0
    var rdbChangesSinceLastSave: Int64 = 0
}

// MARK: - Calls

/// One command as a handler sees it: its arguments, the client, its database and protocol, and the time it runs.
struct RedisSampleCall {
    let arguments: [Data]
    let client: RedisSampleClient
    let now: Int64

    /// A call of a command line by a client at a time.
    init(arguments: [Data], client: RedisSampleClient, now: Int64) {
        self.arguments = arguments
        self.client = client
        self.now = now
    }

    var count: Int { arguments.count }
    var database: Int { client.database }
    var reply: RedisSampleReplyBuilder { RedisSampleReplyBuilder(protocolVersion: client.protocolVersion) }

    subscript(index: Int) -> Data { arguments[index] }

    /// An argument as text in capitals, for matching options.
    func upper(_ index: Int) -> String { RedisSampleText.string(arguments[index]).uppercased() }

    /// An argument as text.
    func text(_ index: Int) -> String { RedisSampleText.string(arguments[index]) }

    /// The command's name in capitals.
    var name: String { upper(0) }
}
