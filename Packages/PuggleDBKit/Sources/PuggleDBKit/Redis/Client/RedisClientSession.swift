import Foundation
import os

/// A server could not be reached at all (its connection didn't open), so nothing was sent to it.
struct RedisClientUnreachable: Error, Sendable {
    var node: RedisNode
    var error: any Error
}

/// A connected Redis server, cluster, or primary found through sentinels: pools of connections per server and logical
/// database, connections of their own on request, and the session's SSH tunnel.
///
/// - Commands go where the router sends them, then to a connection of that server and database's pool, lent to one
///   caller at a time. Two calls of `send(_:database:)` may run on different connections, so state a command leaves
///   on its connection (`SELECT`, `MULTI` without `EXEC`, `WATCH`, subscriptions, `MONITOR`, `HELLO`, `AUTH`, `RESET`,
///   `QUIT`) is refused there with `DatabaseError.invalidWrite`; such commands belong on `openConnection`, and a
///   transaction may also go in one pipeline that ends with `EXEC` or `DISCARD`.
/// - In a cluster, a pipeline is split by node; each node's share goes as one pipeline, the shares at the same time,
///   and the replies come back in order. Commands sent to the wrong node follow `MOVED` and `ASK` (5 hops at most).
///   Only database 0 exists there. Calls `on` a node run on that node only, with redirects returned as errors.
/// - Work that never reached the server is sent once more on a fresh connection, whatever it is: when the connection
///   it was given turns out to have ended already (a pooled connection the server dropped or reset while it sat idle,
///   which the network knows before anyone reads from it), or the network refuses the write. Once a command has been
///   written, a lost connection sends it again only when it's a read: a command in `RedisCommandSafety`'s list of
///   reads, or one the server flagged read-only. Writes, blocking commands, scripts and transactions that may have
///   reached the server are never sent twice; their callers get the `DatabaseError.connection`. A node that can't be
///   reached at all makes a cluster's or the sentinels' router look again, and the command goes where it says.
/// - On a read-only connection every command is checked before anything is sent (`DatabaseError.readOnly`), with
///   the server's own flags for commands PuggleDB's rules don't decide (`COMMAND INFO`, asked once per command).
/// - Idle pooled connections are closed after `idleLimit`; disconnecting closes everything, the connections of their
///   own too, and the tunnel. Commands after that throw `CancellationError`.
final class RedisClientSession: RedisSession {
    /// Pooled connections per server and database.
    static let poolSize = 4
    /// Idle pooled connections are closed after this long.
    static let idleLimit = Duration.seconds(120)
    /// How often idle connections are looked for.
    static let sweepInterval = Duration.seconds(30)
    /// How many redirects one command follows before its error is returned.
    static let redirectLimit = 5

    /// The settings the session connected with.
    let profile: RedisProfile
    /// What the first connection found out about the server.
    let server: RedisServerInfo
    /// "TLS 1.3", or nil without TLS.
    let tlsVersion: String?
    /// The SSH tunnel every connection goes through, when the profile uses one.
    let tunnel: SSHTunnel?
    /// The read-only check, shared with the session's connections of their own.
    let commandGuard: RedisClientCommandGuard
    /// Where commands go.
    let router: any RedisClientRouting
    private let factory: RedisClientConnectionFactory
    private let poolSize: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct PoolKey: Hashable, Sendable {
        var address: String
        var database: Int
    }

    private struct State: Sendable {
        var pools: [PoolKey: RedisPool] = [:]
        var dedicated: [Int: WeakConnection] = [:]
        var isDisconnected = false
        var sweeper: Task<Void, Never>?
        /// The cluster's nodes don't know `CLUSTER SHARDS` (before Redis 7), so `CLUSTER SLOTS` is asked instead.
        var usesClusterSlots = false
    }

    private struct WeakConnection: @unchecked Sendable {
        // Unchecked: a weak reference to a Sendable class, only read under the session's lock.
        weak var connection: RedisClientConnection?
    }

    /// A session whose connections `factory` opens and whose commands `router` places; the idle sweep starts now.
    init(profile: RedisProfile, server: RedisServerInfo, tlsVersion: String?, tunnel: SSHTunnel?, factory: RedisClientConnectionFactory,
         router: any RedisClientRouting, commandGuard: RedisClientCommandGuard, poolSize: Int = RedisClientSession.poolSize,
         idleLimit: Duration = RedisClientSession.idleLimit, sweepInterval: Duration = RedisClientSession.sweepInterval) {
        self.profile = profile
        self.server = server
        self.tlsVersion = tlsVersion
        self.tunnel = tunnel
        self.factory = factory
        self.router = router
        self.commandGuard = commandGuard
        self.poolSize = poolSize
        commandGuard.table.setLearner { [weak self] names in
            guard let self else { throw CancellationError() }
            return try await self.describeCommands(names)
        }
        if let cluster = router as? RedisClusterRouter {
            cluster.setReader { [weak self] candidates in
                guard let self else { throw CancellationError() }
                return try await self.readClusterNodes(from: candidates)
            }
        }
        let sweeper = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: sweepInterval)
                guard let self else { return }
                for pool in self.state.withLock({ Array($0.pools.values) }) {
                    await pool.closeIdle(olderThan: idleLimit)
                }
            }
        }
        state.withLock { $0.sweeper = sweeper }
    }

    deinit {
        state.withLock { $0.sweeper }?.cancel()
        router.stop()
    }

    /// Whether the session works with a cluster's nodes.
    var isCluster: Bool { router is RedisClusterRouter }

    // MARK: RedisSession

    var topology: RedisTopology {
        get async { await router.topology }
    }

    var primaries: [RedisNode] {
        get async { await router.topology.primaries }
    }

    func send(_ command: RedisCommand, database: Int) async throws -> RedisValue {
        try await run([command], database: database, on: nil)[0].unwrapped()
    }

    func pipeline(_ commands: [RedisCommand], database: Int) async throws -> [RedisValue] {
        guard !commands.isEmpty else { return [] }
        return try await run(commands, database: database, on: nil)
    }

    func send(_ command: RedisCommand, database: Int, on node: RedisNode) async throws -> RedisValue {
        try await run([command], database: database, on: node)[0].unwrapped()
    }

    func pipeline(_ commands: [RedisCommand], database: Int, on node: RedisNode) async throws -> [RedisValue] {
        guard !commands.isEmpty else { return [] }
        return try await run(commands, database: database, on: node)
    }

    func openConnection(database: Int, on node: RedisNode?, name: String) async throws -> any RedisConnection {
        try checkOpen()
        try checkDatabase(database)
        let target: RedisNode
        if let node {
            guard let member = await router.member(node) else { throw await goneError(node) }
            target = member
        } else {
            guard let node = await router.defaultNode else { throw Self.noServer }
            target = node
        }
        let connection: RedisClientConnection
        do {
            connection = try await factory.open(
                target, database: database, name: name.isEmpty ? nil : name, deliversMessages: true, guardian: commandGuard,
                readOnlyReplica: isCluster && target.role == .replica
            ).connection
        } catch let error as DatabaseError {
            throw await openFailure(error, to: target)
        }
        let kept = state.withLock { state -> Bool in
            guard !state.isDisconnected else { return false }
            state.dedicated = state.dedicated.filter { $0.value.connection != nil }
            state.dedicated[connection.id] = WeakConnection(connection: connection)
            return true
        }
        guard kept else {
            connection.closeNow()
            throw CancellationError()
        }
        return connection
    }

    func refreshTopology() async throws {
        try checkOpen()
        try await router.refresh()
    }

    func disconnect() async {
        let (pools, dedicated, sweeper) = state.withLock { state -> ([RedisPool], [RedisClientConnection], Task<Void, Never>?) in
            state.isDisconnected = true
            defer {
                state.pools = [:]
                state.dedicated = [:]
                state.sweeper = nil
            }
            return (Array(state.pools.values), state.dedicated.values.compactMap(\.connection), state.sweeper)
        }
        sweeper?.cancel()
        router.stop()
        for pool in pools { await pool.close() }
        for connection in dedicated { connection.closeNow() }
        await tunnel?.close()
    }

    // MARK: Running

    /// Checks `commands`, then runs them on `node`, or where the router sends them.
    func run(_ commands: [RedisCommand], database: Int, on node: RedisNode?) async throws -> [RedisValue] {
        try checkOpen()
        if let refusal = RedisClientRules.refusal(forReplying: commands) ?? RedisClientRules.refusal(forPooled: commands) { throw refusal }
        try checkDatabase(database)
        try await commandGuard.check(commands)
        if let node {
            return try await run(commands, database: database, onNode: node)
        }
        return try await runRouted(commands, database: database)
    }

    /// Runs `commands` on `node` itself: no redirects are followed; work that wasn't sent, or a read whose connection
    /// was lost, is sent once more on a fresh connection.
    private func run(_ commands: [RedisCommand], database: Int, onNode node: RedisNode) async throws -> [RedisValue] {
        guard let member = await router.member(node) else { throw await goneError(node) }
        do {
            return try await exchange(commands, database: database, on: member)
        } catch let failure as RedisClientFailure
                    where failure.kind == .notSent || (failure.kind == .lost && commands.allSatisfy(isRetryable)) {
            do {
                return try await exchange(commands, database: database, on: member)
            } catch let failure as RedisClientFailure {
                throw failure.error
            } catch let unreachable as RedisClientUnreachable {
                throw unreachable.error
            }
        } catch let failure as RedisClientFailure {
            throw failure.error
        } catch let unreachable as RedisClientUnreachable {
            if router.followsTopology {
                let router = router
                Task { await router.lost(member) }
            }
            throw unreachable.error
        }
    }

    /// One part of a pipeline on its way: its commands, the node they go to, and the redirects followed so far.
    private struct Job: Sendable {
        var unit: Int
        var part: Int
        var node: RedisNode
        var commands: [RedisCommand]
        /// `ASKING` goes first (an `ASK` redirect).
        var asking = false
        var hops = 0
        /// Sent again already, after its node was lost or couldn't be reached.
        var retried = false
    }

    private enum Outcome: Sendable {
        case replies([RedisValue])
        case unreachable(RedisClientUnreachable)
        /// None of the part reached the server.
        case notSent(RedisClientFailure)
        /// The part was written, then its connection was lost.
        case lost(RedisClientFailure)
    }

    /// Routes the pipeline's units, runs each node's share as one pipeline (the nodes at the same time), follows
    /// redirects and lost nodes part by part, and puts the replies back together in order.
    private func runRouted(_ commands: [RedisCommand], database: Int) async throws -> [RedisValue] {
        let units = RedisClientUnits.split(commands)
        var routes: [RedisClientRouted] = []
        for unit in units { routes.append(try await router.route(unit)) }
        var replies = routes.map { [[RedisValue]?](repeating: nil, count: $0.parts.count) }
        var pending: [Job] = []
        for (unit, route) in routes.enumerated() {
            for (part, routed) in route.parts.enumerated() {
                pending.append(Job(unit: unit, part: part, node: routed.node, commands: routed.commands))
            }
        }
        while !pending.isEmpty {
            let outcomes = try await execute(pending, database: database)
            var next: [Job] = []
            for (job, outcome) in zip(pending, outcomes) {
                switch outcome {
                case .replies(let values):
                    if let redirected = await follow(job, values) {
                        next.append(redirected)
                    } else {
                        replies[job.unit][job.part] = values
                    }
                case .unreachable(let unreachable):
                    guard router.followsTopology, !job.retried else { throw unreachable.error }
                    await router.lost(job.node)
                    next.append(try await rerouted(job))
                case .notSent(let failure):
                    guard !job.retried else { throw failure.error }
                    if router.followsTopology {
                        await router.lost(job.node)
                        next.append(try await rerouted(job))
                    } else {
                        var again = job
                        again.retried = true
                        next.append(again)
                    }
                case .lost(let failure):
                    guard !job.retried, job.commands.allSatisfy(isRetryable) else { throw failure.error }
                    if router.followsTopology {
                        await router.lost(job.node)
                        next.append(try await rerouted(job))
                    } else {
                        var again = job
                        again.retried = true
                        next.append(again)
                    }
                }
            }
            pending = next
        }
        var results: [RedisValue] = []
        for (unit, route) in routes.enumerated() {
            results += Self.combine(route.combine, parts: replies[unit].map { $0 ?? [] }, count: units[unit].count)
        }
        return results
    }

    /// Runs jobs grouped by node, each group as one pipeline, the groups at the same time.
    private func execute(_ jobs: [Job], database: Int) async throws -> [Outcome] {
        var groups: [(node: RedisNode, jobs: [Int])] = []
        for (index, job) in jobs.enumerated() {
            if let group = groups.firstIndex(where: { $0.node.address == job.node.address }) {
                groups[group].jobs.append(index)
            } else {
                groups.append((job.node, [index]))
            }
        }
        var outcomes = [Outcome?](repeating: nil, count: jobs.count)
        try await withThrowingTaskGroup(of: [(Int, Outcome)].self) { tasks in
            for group in groups {
                let groupJobs = group.jobs.map { (index: $0, job: jobs[$0]) }
                tasks.addTask {
                    var commands: [RedisCommand] = []
                    for entry in groupJobs {
                        if entry.job.asking { commands.append(RedisCommand("ASKING")) }
                        commands += entry.job.commands
                    }
                    let outcome: Outcome
                    do {
                        let values = try await self.exchange(commands, database: database, on: group.node)
                        var offset = 0
                        var results: [(Int, Outcome)] = []
                        for entry in groupJobs {
                            if entry.job.asking { offset += 1 }
                            results.append((entry.index, .replies(Array(values[offset..<(offset + entry.job.commands.count)]))))
                            offset += entry.job.commands.count
                        }
                        return results
                    } catch let unreachable as RedisClientUnreachable {
                        outcome = .unreachable(unreachable)
                    } catch let failure as RedisClientFailure where failure.kind == .notSent {
                        outcome = .notSent(failure)
                    } catch let failure as RedisClientFailure where failure.kind == .lost {
                        outcome = .lost(failure)
                    } catch let failure as RedisClientFailure {
                        throw failure.error
                    }
                    return groupJobs.map { ($0.index, outcome) }
                }
            }
            for try await results in tasks {
                for (index, outcome) in results { outcomes[index] = outcome }
            }
        }
        return outcomes.map { $0 ?? .replies([]) }
    }

    /// The job again, where a redirect in its replies says, or nil when its replies stand.
    private func follow(_ job: Job, _ values: [RedisValue]) async -> Job? {
        guard job.hops < Self.redirectLimit else { return nil }
        let isSingle = job.commands.count == 1
        guard let error = isSingle ? values.first?.error : values.lazy.compactMap(\.error).first(where: { ["MOVED", "READONLY"].contains($0.code) }),
              let redirect = await router.redirect(for: error, from: job.node) else { return nil }
        var next = job
        next.hops += 1
        switch redirect {
        case .moved(let node):
            next.node = node
            next.asking = false
        case .ask(let node):
            guard isSingle else { return nil }
            next.node = node
            next.asking = true
        case .again(let node):
            guard isSingle else { return nil }
            try? await Task.sleep(for: .milliseconds(100))
            next.node = node
            next.asking = false
        }
        return next
    }

    /// The job sent where the router says now, after its node was lost.
    private func rerouted(_ job: Job) async throws -> Job {
        let route = try await router.route(job.commands)
        var next = job
        next.node = route.parts.first?.node ?? job.node
        next.asking = false
        next.retried = true
        return next
    }

    /// A unit's replies from its parts'.
    private static func combine(_ combine: RedisClientCombine, parts: [[RedisValue]], count: Int) -> [RedisValue] {
        switch combine {
        case .whole:
            let values = parts.first ?? []
            return values.count == count ? values : values + Array(repeating: .null, count: max(count - values.count, 0))
        case .sum:
            var total: Int64 = 0
            for part in parts {
                guard let reply = part.first else { continue }
                if reply.error != nil { return [reply] }
                total += reply.int ?? 0
            }
            return [.integer(total)]
        case .gather(let positions, let size):
            var values = [RedisValue](repeating: .null, count: size)
            for (index, part) in parts.enumerated() {
                guard let reply = part.first else { continue }
                if reply.error != nil { return [reply] }
                let elements = reply.elements ?? []
                for (offset, position) in positions[index].enumerated() where offset < elements.count && position < size {
                    values[position] = elements[offset]
                }
            }
            return [.array(values)]
        }
    }

    /// Sends `commands` on one connection of `node`'s pool for `database`. Throws `RedisClientUnreachable` when no
    /// connection could be opened, `RedisClientFailure` when the connection failed.
    private func exchange(_ commands: [RedisCommand], database: Int, on node: RedisNode) async throws -> [RedisValue] {
        let pool = try pool(for: node, database: database)
        let timeout = RedisClientBlocking.limit(for: commands, base: factory.commandTimeout)
        let connection: RedisClientConnection
        do {
            connection = try await pool.checkOut()
        } catch let error as DatabaseError where error.isConnectionFailure {
            throw RedisClientUnreachable(node: node, error: await openFailure(error, to: node))
        }
        do {
            let values = try await connection.exchange(commands, timeout: timeout)
            await pool.checkIn(connection)
            return values
        } catch {
            await pool.checkIn(connection)
            throw error
        }
    }

    /// Whether a command may be sent twice: a read by PuggleDB's list or the server's flags, that doesn't block.
    private func isRetryable(_ command: RedisCommand) -> Bool {
        guard RedisClientBlocking.seconds(command) == nil else { return false }
        return RedisCommandSafety.isRetryableRead(command) || commandGuard.isKnownRead(command)
    }

    /// `COMMAND INFO` for commands, from the session's default server.
    private func describeCommands(_ names: [String]) async throws -> RedisValue {
        guard let node = await router.defaultNode else { throw Self.noServer }
        let database = isCluster ? 0 : profile.database
        let reply: RedisValue
        do {
            reply = try await exchange([RedisCommand("COMMAND", arguments: ["INFO"] + names.map { RedisArgument($0) })], database: database, on: node)[0]
        } catch let failure as RedisClientFailure {
            throw failure.error
        } catch let unreachable as RedisClientUnreachable {
            throw unreachable.error
        }
        if let error = reply.error { throw error }
        return reply
    }

    /// The cluster's nodes, from the first of `candidates` that answers.
    private func readClusterNodes(from candidates: [RedisNode]) async throws -> [RedisNode] {
        var notes: [String] = []
        for node in candidates {
            do {
                let usesSlots = state.withLock { $0.usesClusterSlots }
                let (nodes, slotsOnly) = try await RedisClusterSlotMap.read(
                    defaultHost: node.host, prefersTLSPort: profile.usesTLS, usesSlots: usesSlots
                ) { commands in try await self.exchange(commands, database: 0, on: node) }
                if slotsOnly { state.withLock { $0.usesClusterSlots = true } }
                return nodes
            } catch let unreachable as RedisClientUnreachable {
                notes.append((unreachable.error as? DatabaseError)?.errorDescription ?? "Couldn’t reach \(node.address).")
            } catch let failure as RedisClientFailure {
                notes.append(failure.error.errorDescription ?? "Lost the connection to \(node.address).")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                notes.append((error as? DatabaseError)?.errorDescription ?? (error as? RedisError)?.message ?? "\(node.address) didn’t describe the cluster.")
            }
        }
        throw DatabaseError.connection(message: (["None of the cluster’s nodes answered."] + notes).joined(separator: " "))
    }

    // MARK: Pools and servers

    /// The error for one more connection to `node` that couldn't be opened. While others to it are open it isn't a lost
    /// connection (the server has no room for more): what's open goes on.
    private func openFailure(_ error: DatabaseError, to node: RedisNode) async -> DatabaseError {
        guard error.isConnectionFailure, await hasOpenConnection(to: node) else { return error }
        return .configuration(message: error.errorDescription ?? "")
    }

    /// Whether any of the session's connections to `node`, pooled or of its own, is open as far as the client knows (it
    /// hears when the server or the network ends one).
    private func hasOpenConnection(to node: RedisNode) async -> Bool {
        let (pools, dedicated) = state.withLock { state in
            (state.pools.filter { $0.key.address == node.address }.map(\.value), state.dedicated.values.compactMap(\.connection))
        }
        if dedicated.contains(where: { $0.isUsable && $0.node.address == node.address }) { return true }
        for pool in pools where await pool.hasOpenConnection { return true }
        return false
    }

    /// The pool for `node` and `database`, made on first use. Throws `CancellationError` after `disconnect`.
    private func pool(for node: RedisNode, database: Int) throws -> RedisPool {
        let key = PoolKey(address: node.address, database: database)
        let factory = factory
        let readOnlyReplica = isCluster && node.role == .replica
        let made = RedisPool(node: node, database: database, maxSize: poolSize, waitLimit: factory.connectTimeout) {
            var full = false
            do {
                return try await factory.open(node, database: database, readOnlyReplica: readOnlyReplica, full: { full = true }).connection
            } catch let error as DatabaseError where full {
                throw PoolRoomRefusal(error: error)
            }
        }
        let pool = state.withLock { state -> RedisPool? in
            guard !state.isDisconnected else { return nil }
            if let pool = state.pools[key] { return pool }
            state.pools[key] = made
            return made
        }
        guard let pool else { throw CancellationError() }
        return pool
    }

    /// Puts a connection opened while connecting in its server and database's pool.
    func adopt(_ connection: RedisClientConnection) async {
        let database = await connection.database
        guard let pool = try? pool(for: connection.node, database: database) else {
            connection.closeNow()
            return
        }
        await pool.adopt(connection)
    }

    private func checkOpen() throws {
        if state.withLock({ $0.isDisconnected }) { throw CancellationError() }
    }

    /// A cluster has only database 0.
    private func checkDatabase(_ database: Int) throws {
        if isCluster, database != 0 {
            throw DatabaseError.configuration(message: "A cluster has only database 0, so commands can’t run in database \(database).")
        }
        if database < 0 {
            throw DatabaseError.configuration(message: "\(database) isn’t a database number. Redis numbers its databases from 0.")
        }
    }

    private static let noServer = DatabaseError.connection(message: "The connection has no server to send commands to. Connect again.")

    /// The sentence for a node that isn't (or is no longer) one of the session's servers.
    private func goneError(_ node: RedisNode) async -> DatabaseError {
        switch await router.topology {
        case .cluster:
            .configuration(message: "\(node.address) isn’t part of the cluster any more. Refresh the cluster’s nodes, then choose one of them.")
        case .sentinel(let group, _, _, _):
            .configuration(message: "\(node.address) isn’t the primary or a replica of \(group) any more. Refresh the servers, then choose one of them.")
        case .standalone:
            .configuration(message: "\(node.address) isn’t one of this connection’s servers.")
        }
    }

    /// The pools, for tests.
    var poolCounts: [String: (lent: Int, idle: Int)] {
        get async {
            var counts: [String: (lent: Int, idle: Int)] = [:]
            for (key, pool) in state.withLock({ $0.pools }) {
                counts["\(key.address)/\(key.database)"] = await pool.counts
            }
            return counts
        }
    }
}

extension RedisClusterSlotMap {
    /// The nodes a cluster describes: `CLUSTER SHARDS`, or `CLUSTER SLOTS` on servers before Redis 7 (and when
    /// `usesSlots` says so already). Returns the nodes, and whether `CLUSTER SLOTS` had to be used. Throws the
    /// server's `RedisError` when it describes none.
    static func read(defaultHost: String, prefersTLSPort: Bool, usesSlots: Bool,
                     exchange: @Sendable ([RedisCommand]) async throws -> [RedisValue]) async throws -> (nodes: [RedisNode], usedSlots: Bool) {
        if !usesSlots {
            let reply = try await exchange([RedisCommand("CLUSTER", "SHARDS")])[0]
            if reply.error == nil {
                return (nodes(fromShards: reply, defaultHost: defaultHost, prefersTLSPort: prefersTLSPort), false)
            }
            guard let error = reply.error, RedisClientConnectionFactory.isUnknownCommand(error) || error.message.lowercased().contains("unknown subcommand") else {
                throw reply.error ?? RedisError(message: "ERR CLUSTER SHARDS failed")
            }
        }
        let reply = try await exchange([RedisCommand("CLUSTER", "SLOTS")])[0]
        if let error = reply.error { throw error }
        return (nodes(fromSlots: reply, defaultHost: defaultHost), true)
    }
}
