import Foundation

// MARK: Running commands

/// Runs the Workbench’s (or the CLI’s) commands on a connection of its own, so `SELECT`, transactions and blocking
/// commands behave as they would in a terminal.
///
/// Commands go in order, one at a time or as real pipelines of `batchSize` (written together, replies read in order).
/// Each gets its reply or error, the round trip, when it ran, the server and the logical database. A command that
/// takes longer than the timeout, or a run that’s cancelled, closes the connection (the only way to stop a command
/// the server is working on); the next run opens a new one in the same database. `MONITOR`, the subscribe commands,
/// the replication commands and `SCRIPT DEBUG` are refused with a sentence saying what to use instead.
///
/// In a cluster, a command whose key lives on another node is sent again to that node (following `MOVED` and `ASK`,
/// up to three times) on a connection of the runner’s own there; commands about the whole server can run on every
/// primary instead of one (`RedisWorkbenchOptions.runsOnEveryPrimary`).
public final class RedisWorkbenchRunner: Sendable {
    /// The most times a command follows `MOVED` or `ASK`.
    public static let maximumRedirects = 3
    /// Extra time given to a blocking command beyond its own timeout.
    static let blockingGrace = Duration.seconds(2)

    public let session: any RedisSession
    /// The name its connections give themselves (`CLIENT SETNAME`): no spaces.
    public let connectionName: String
    private let state: LockedValue<State>
    private let gate = RedisWorkbenchGate()

    private struct State: Sendable {
        var home: (any RedisConnection)?
        var redirects: [String: any RedisConnection] = [:]
        var database: Int
        var node: RedisNode?
        var inTransaction = false
        var cancelRequested = false
        var activeRace: (@Sendable () -> Void)?
    }

    /// A runner for a session, starting in `database`, on `node` (nil: the server, the sentinels’ primary, or a
    /// cluster’s first primary). Its connection opens when it first runs a command.
    public init(session: any RedisSession, database: Int, node: RedisNode? = nil, connectionName: String = "puggledb-workbench") {
        self.session = session
        self.connectionName = connectionName
        state = LockedValue(State(database: database, node: node))
    }

    /// The logical database the connection is in (after any `SELECT`).
    public var database: Int { state.value.database }

    /// Whether a `MULTI` is waiting for its `EXEC` or `DISCARD`.
    public var isInTransaction: Bool { state.value.inTransaction }

    /// The server the connection is to, once it’s open.
    public var node: RedisNode? { state.value.home?.node ?? state.value.node }

    /// Stops the running commands: closes the connections and ends the run, its unfinished commands marked
    /// cancelled. The next run opens a new connection in the same database (a transaction in progress is lost).
    public func cancel() async {
        let race = state.withLock { state -> (@Sendable () -> Void)? in
            state.cancelRequested = true
            return state.activeRace
        }
        race?()
        await closeConnections()
    }

    /// Closes the runner’s connections; a later run opens new ones.
    public func close() async {
        await closeConnections()
    }

    // MARK: Runs

    /// Runs a script with its parameters line applied over `options`.
    public func run(_ script: RedisScript, options: RedisWorkbenchOptions = RedisWorkbenchOptions(),
                    progress: @escaping @Sendable (RedisWorkbenchResult) -> Void = { _ in }) async -> RedisWorkbenchRun {
        await run(script.commands, script: script.text, options: options.applying(script.parameters), progress: progress)
    }

    /// Runs commands in order and reports each result as it comes (only failures in silent mode). Runs on one runner
    /// take turns.
    public func run(_ commands: [RedisScriptCommand], script: String = "", options: RedisWorkbenchOptions = RedisWorkbenchOptions(),
                    progress: @escaping @Sendable (RedisWorkbenchResult) -> Void = { _ in }) async -> RedisWorkbenchRun {
        await gate.acquire()
        state.withLock { $0.cancelRequested = false }
        let clock = ContinuousClock()
        let started = clock.now
        let startedAt = Date()
        var execution = Execution(runner: self, options: options, progress: progress)
        await execution.run(commands)
        let run = RedisWorkbenchRun(script: script, resultsMode: options.resultsMode, replyMode: options.replyMode, results: execution.results,
                                    commandCount: execution.count, succeeded: execution.succeeded, failed: execution.failed, startedAt: startedAt,
                                    duration: clock.now - started, wasCancelled: execution.wasCancelled, database: database)
        await gate.release()
        return run
    }

    // MARK: Connections

    fileprivate func homeConnection() async throws -> any RedisConnection {
        if let home = state.value.home, !home.isClosed { return home }
        let (database, node) = state.withLock { ($0.database, $0.node) }
        let connection = try await session.openConnection(database: database, on: node, name: connectionName)
        state.withLock {
            $0.home = connection
            $0.inTransaction = false
        }
        return connection
    }

    fileprivate func redirectConnection(to address: String) async throws -> any RedisConnection {
        if let connection = state.value.redirects[address], !connection.isClosed { return connection }
        let nodes = await session.topology.nodes
        let node = nodes.first { $0.address == address } ?? Self.node(address: address)
        let connection = try await session.openConnection(database: 0, on: node, name: connectionName)
        state.withLock { $0.redirects[address] = connection }
        return connection
    }

    /// A node from `host:port` (an IPv6 host in brackets or not).
    static func node(address: String) -> RedisNode {
        guard let colon = address.lastIndex(of: ":"), let port = Int(address[address.index(after: colon)...]) else {
            return RedisNode(host: address, port: RedisHost.defaultPort)
        }
        var host = String(address[..<colon])
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return RedisNode(host: host, port: port)
    }

    fileprivate func closeConnections() async {
        let connections = state.withLock { state -> [any RedisConnection] in
            let all = (state.home.map { [$0] } ?? []) + Array(state.redirects.values)
            state.home = nil
            state.redirects = [:]
            state.inTransaction = false
            return all
        }
        for connection in connections { await connection.close() }
    }

    fileprivate var cancelRequested: Bool { state.value.cancelRequested }

    /// The protocol the connection speaks: the open connection’s, else the session’s.
    fileprivate var protocolVersion: RedisProtocolVersion { state.value.home?.protocolVersion ?? session.server.protocolVersion }

    fileprivate func setActiveRace(_ cancel: (@Sendable () -> Void)?) {
        state.withLock { $0.activeRace = cancel }
    }

    fileprivate func update(database: Int? = nil, inTransaction: Bool? = nil) {
        state.withLock {
            if let database { $0.database = database }
            if let inTransaction { $0.inTransaction = inTransaction }
        }
    }

    // MARK: Waiting with a limit

    /// Runs an operation until it ends, the limit passes (`RedisWorkbenchTimeout`), the task is cancelled
    /// (`CancellationError`), or the runner is cancelled; giving up closes the connections so the operation ends too.
    fileprivate func race<T: Sendable>(limit: Duration?, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await Self.race(limit: limit, operation, register: { [weak self] cancel in
            self?.setActiveRace(cancel)
            // A cancel that came just before the race settles it at once, before anything is sent.
            if let cancel, self?.cancelRequested == true { cancel() }
        }, giveUp: { [weak self] in await self?.closeConnections() })
    }

    /// Runs an operation until it ends, the limit passes or the task is cancelled, whichever comes first, without
    /// waiting for an operation that doesn’t stop: `giveUp` runs when the timer or cancellation wins. `register`
    /// receives a way to cancel the race (and nil when it’s over).
    static func race<T: Sendable>(limit: Duration?, _ operation: @escaping @Sendable () async throws -> T,
                                  register: @escaping @Sendable ((@Sendable () -> Void)?) -> Void = { _ in },
                                  giveUp: @escaping @Sendable () async -> Void = {}) async throws -> T {
        let race = RedisWorkbenchRace<T>()
        register { if race.finish(.failure(CancellationError())) { Task { await giveUp() } } }
        defer { register(nil) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.install(continuation)
                guard !race.isSettled else { return }
                Task {
                    do {
                        race.finish(.success(try await operation()))
                    } catch {
                        race.finish(.failure(error))
                    }
                }
                if let limit {
                    race.setTimer(Task {
                        try? await Task.sleep(for: limit)
                        guard !Task.isCancelled, race.finish(.failure(RedisWorkbenchTimeout(limit: limit))) else { return }
                        await giveUp()
                    })
                }
            }
        } onCancel: {
            if race.finish(.failure(CancellationError())) {
                Task { await giveUp() }
            }
        }
    }
}

/// A command took longer than the time allowed.
struct RedisWorkbenchTimeout: Error {
    var limit: Duration
}

/// One operation racing a timer and cancellation: whichever finishes first resumes the waiting caller, once.
final class RedisWorkbenchRace<T: Sendable>: Sendable {
    private struct State: Sendable {
        var continuation: CheckedContinuation<T, any Error>?
        var result: Result<T, any Error>?
        var timer: Task<Void, Never>?
    }

    private let state = LockedValue(State())

    func install(_ continuation: CheckedContinuation<T, any Error>) {
        state.withLock { state in
            if let result = state.result {
                continuation.resume(with: result)
            } else {
                state.continuation = continuation
            }
        }
    }

    /// Whether the race is over.
    var isSettled: Bool { state.withLock { $0.result != nil } }

    func setTimer(_ timer: Task<Void, Never>) {
        let finished = state.withLock { state -> Bool in
            if state.result != nil { return true }
            state.timer = timer
            return false
        }
        if finished { timer.cancel() }
    }

    /// Settles the race with a result; false when it was already settled.
    @discardableResult
    func finish(_ result: Result<T, any Error>) -> Bool {
        state.withLock { state in
            guard state.result == nil else { return false }
            state.result = result
            state.continuation?.resume(with: result)
            state.continuation = nil
            state.timer?.cancel()
            state.timer = nil
            return true
        }
    }
}

/// Lets one run at a time use a runner; the others wait their turn.
actor RedisWorkbenchGate {
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        guard busy else {
            busy = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }
}

// MARK: One run

/// The state of one run: the batch being gathered, the results so far, and the counts.
private struct Execution {
    /// A command waiting in the batch.
    struct Pending {
        var command: RedisScriptCommand
        var redisCommand: RedisCommand
    }

    let runner: RedisWorkbenchRunner
    let options: RedisWorkbenchOptions
    let progress: @Sendable (RedisWorkbenchResult) -> Void
    var results: [RedisWorkbenchResult] = []
    var count = 0
    var succeeded = 0
    var failed = 0
    var wasCancelled = false
    /// Set when the connection failed: the rest of the run is skipped.
    var stopReason: String?
    var pending: [Pending] = []
    var isCluster: Bool?

    init(runner: RedisWorkbenchRunner, options: RedisWorkbenchOptions, progress: @escaping @Sendable (RedisWorkbenchResult) -> Void) {
        self.runner = runner
        self.options = options
        self.progress = progress
    }

    var batchLimit: Int { max(1, options.batchSize) }
    var isStopped: Bool { wasCancelled || stopReason != nil }

    /// Runs the commands in order. After a lost connection each remaining command gets one “not sent” result; after
    /// a cancel nothing more is recorded.
    mutating func run(_ commands: [RedisScriptCommand]) async {
        for command in commands {
            if wasCancelled || runner.cancelRequested { break }
            if let stopReason {
                record(command, outcome: .skipped(stopReason))
                continue
            }
            if let problem = command.problem {
                await flush()
                if wasCancelled { break }
                record(command, outcome: .refused(problem.message))
                continue
            }
            let redisCommand = command.command
            if let refusal = RedisCommandTraits.refusal(for: redisCommand, protocolVersion: runner.protocolVersion) {
                await flush()
                if wasCancelled { break }
                for _ in 0..<command.repeatCount { record(command, outcome: .refused(refusal.message)) }
                continue
            }
            for _ in 0..<command.repeatCount {
                if isStopped { break }
                if await runsOnEveryPrimary(redisCommand) {
                    await flush()
                    if isStopped { break }
                    await fanOut(command, redisCommand)
                    continue
                }
                pending.append(Pending(command: command, redisCommand: redisCommand))
                if pending.count >= batchLimit { await flush() }
            }
        }
        await flush()
        if runner.cancelRequested { wasCancelled = true }
    }

    // MARK: Recording

    mutating func record(_ command: RedisScriptCommand, outcome: RedisWorkbenchOutcome, executedAt: Date = Date(), roundTrip: Duration = .zero,
                         batchCount: Int = 1, node: RedisNode? = nil, database: Int? = nil, nodeResults: [RedisWorkbenchNodeResult] = [],
                         countsAsSuccess: Bool? = nil) {
        let result = RedisWorkbenchResult(id: count, commandID: command.id, text: command.text, arguments: command.arguments, outcome: outcome,
                                          executedAt: executedAt, roundTrip: roundTrip, batchCount: batchCount, node: node,
                                          database: database ?? runner.database, nodeResults: nodeResults, lines: command.lines)
        let success = countsAsSuccess ?? outcome.isSuccess
        count += 1
        if success { succeeded += 1 } else { failed += 1 }
        guard options.resultsMode != .silent || !success else { return }
        results.append(result)
        progress(result)
    }

    // MARK: Batches

    /// Sends the waiting commands as one pipeline (or one command) and records their replies. After a cancel the
    /// waiting commands are dropped unsent.
    mutating func flush() async {
        guard !pending.isEmpty else { return }
        let batch = pending
        pending = []
        if wasCancelled || runner.cancelRequested {
            wasCancelled = true
            return
        }
        if let stopReason {
            for item in batch { record(item.command, outcome: .skipped(stopReason)) }
            return
        }
        let connection: any RedisConnection
        do {
            connection = try await runner.homeConnection()
        } catch {
            let message = Self.message(for: error)
            for item in batch { record(item.command, outcome: .failed(message)) }
            stopReason = "Not sent, because the connection failed: " + message
            return
        }
        let commands = batch.map(\.redisCommand)
        let limit = Self.limit(for: commands, timeout: options.timeout)
        let executedAt = Date()
        let clock = ContinuousClock()
        let started = clock.now
        let databaseBefore = runner.database
        let replies: [RedisValue]
        do {
            replies = try await runner.race(limit: limit) {
                try await Self.send(commands, on: connection)
            }
        } catch DatabaseError.readOnly where commands.count > 1 {
            // One command that writes refuses the whole pipeline; send them one at a time so only it is refused.
            for item in batch {
                pending = [item]
                await flush()
                if isStopped { return }
            }
            return
        } catch {
            await handle(error, batch: batch, executedAt: executedAt, roundTrip: clock.now - started, node: connection.node, database: databaseBefore)
            return
        }
        let roundTrip = clock.now - started
        var database = databaseBefore
        for (index, item) in batch.enumerated() {
            let reply = replies.indices.contains(index) ? replies[index] : .error(RedisError(message: "ERR The server sent no reply for this command."))
            var outcome = RedisWorkbenchOutcome.reply(reply)
            var node = connection.node
            var extra = Duration.zero
            if !runner.isInTransaction, let redirect = await follow(reply, command: item.redisCommand, clock: clock) {
                outcome = redirect.outcome
                node = redirect.node ?? node
                extra = redirect.roundTrip
            }
            let ranIn = database
            if let reply = outcome.reply { track(item.redisCommand, reply: reply, database: &database) }
            record(item.command, outcome: outcome, executedAt: executedAt, roundTrip: roundTrip + extra, batchCount: batch.count, node: node,
                   database: ranIn)
        }
    }

    /// Sends one command or a pipeline; a lone command’s error reply comes back as a value.
    static func send(_ commands: [RedisCommand], on connection: any RedisConnection) async throws -> [RedisValue] {
        if commands.count == 1 {
            do {
                return [try await connection.send(commands[0])]
            } catch let error as RedisError {
                return [.error(error)]
            }
        }
        return try await connection.pipeline(commands)
    }

    /// Records a batch that failed as a whole: timed out, cancelled, refused as a write, or lost with its connection.
    /// A lost connection stops the run; after a timeout the run goes on with a new connection.
    mutating func handle(_ error: any Error, batch: [Pending], executedAt: Date, roundTrip: Duration, node: RedisNode?, database: Int) async {
        let outcome = outcome(for: error)
        if case .failed = outcome {
            stopReason = "Not sent, because the connection failed: " + Self.message(for: error)
            await runner.closeConnections()
        }
        for item in batch {
            record(item.command, outcome: outcome, executedAt: executedAt, roundTrip: roundTrip, batchCount: batch.count, node: node, database: database)
        }
    }

    /// What an error means for the commands it stopped.
    mutating func outcome(for error: any Error) -> RedisWorkbenchOutcome {
        if let timeout = error as? RedisWorkbenchTimeout {
            return .timedOut("No reply came within \(Self.describe(timeout.limit)), so the connection was closed. The command may or may not have run.")
        }
        if error is CancellationError || runner.cancelRequested || Task.isCancelled {
            wasCancelled = true
            return .cancelled
        }
        if case DatabaseError.readOnly = error {
            return .refused(DatabaseError.readOnly.errorDescription ?? "This connection is read-only.")
        }
        return .failed(Self.message(for: error) + " The command may or may not have run.")
    }

    /// Keeps track of the database and transactions as replies come: a `SELECT` that worked switches the database,
    /// `MULTI` starts a transaction, `EXEC` and `DISCARD` end it.
    func track(_ command: RedisCommand, reply: RedisValue, database: inout Int) {
        switch command.name {
        case "SELECT":
            guard reply.error == nil, reply.string?.uppercased() != "QUEUED", command.arguments.count > 1,
                  let index = Int(String(decoding: command.arguments[1], as: UTF8.self)) else { return }
            database = index
            runner.update(database: index)
        case "MULTI":
            if reply.error == nil { runner.update(inTransaction: true) }
        case "EXEC", "DISCARD":
            runner.update(inTransaction: false)
        default:
            break
        }
    }

    // MARK: Redirects

    struct Redirect {
        var outcome: RedisWorkbenchOutcome
        var node: RedisNode?
        var roundTrip: Duration
    }

    /// Follows `MOVED` and `ASK` replies to the node that has the key, up to three times, on the runner’s own
    /// connections there.
    mutating func follow(_ reply: RedisValue, command: RedisCommand, clock: ContinuousClock) async -> Redirect? {
        guard let error = reply.error, error.code == "MOVED" || error.code == "ASK" else { return nil }
        var current = error
        var redirect = Redirect(outcome: .reply(reply), node: nil, roundTrip: .zero)
        let limit = Self.limit(for: [command], timeout: options.timeout)
        for _ in 0..<RedisWorkbenchRunner.maximumRedirects {
            let parts = current.message.split(separator: " ")
            guard parts.count >= 3 else { break }
            let address = String(parts[2])
            let asking = current.code == "ASK"
            let started = clock.now
            do {
                let connection = try await runner.redirectConnection(to: address)
                redirect.node = connection.node
                let replies = try await runner.race(limit: limit) {
                    try await Self.send(asking ? [RedisCommand("ASKING"), command] : [command], on: connection)
                }
                redirect.roundTrip += clock.now - started
                let next = replies.last ?? .null
                redirect.outcome = .reply(next)
                guard let nextError = next.error, nextError.code == "MOVED" || nextError.code == "ASK" else { break }
                current = nextError
            } catch {
                redirect.roundTrip += clock.now - started
                redirect.outcome = outcome(for: error)
                break
            }
        }
        return redirect
    }

    // MARK: Every primary

    mutating func runsOnEveryPrimary(_ command: RedisCommand) async -> Bool {
        guard options.runsOnEveryPrimary, !runner.isInTransaction, RedisCommandTraits.runsOnEveryPrimary(command) else { return false }
        if isCluster == nil { isCluster = await runner.session.topology.isCluster }
        return isCluster == true
    }

    /// Runs a whole-server command on every primary at once, and records a reply from each (the command counts as
    /// failed when any primary’s reply is missing or an error).
    mutating func fanOut(_ command: RedisScriptCommand, _ redisCommand: RedisCommand) async {
        let session = runner.session
        let primaries = await session.primaries
        let limit = Self.limit(for: [redisCommand], timeout: options.timeout)
        let executedAt = Date()
        let clock = ContinuousClock()
        let started = clock.now
        let nodeResults = await withTaskGroup(of: (Int, RedisWorkbenchNodeResult).self) { group in
            for (index, node) in primaries.enumerated() {
                group.addTask {
                    let begun = clock.now
                    let outcome: RedisWorkbenchOutcome
                    do {
                        let reply = try await RedisWorkbenchRunner.race(limit: limit) {
                            try await session.send(redisCommand, database: 0, on: node)
                        }
                        outcome = .reply(reply)
                    } catch let error as RedisError {
                        outcome = .reply(.error(error))
                    } catch let timeout as RedisWorkbenchTimeout {
                        outcome = .timedOut("No reply came from \(node.address) within \(Self.describe(timeout.limit)).")
                    } catch is CancellationError {
                        outcome = .cancelled
                    } catch {
                        outcome = .failed(Self.message(for: error))
                    }
                    return (index, RedisWorkbenchNodeResult(node: node, outcome: outcome, roundTrip: clock.now - begun))
                }
            }
            var collected: [(Int, RedisWorkbenchNodeResult)] = []
            for await result in group { collected.append(result) }
            return collected.sorted { $0.0 < $1.0 }.map(\.1)
        }
        if nodeResults.contains(where: { $0.outcome == .cancelled }) || runner.cancelRequested { wasCancelled = true }
        let combined = RedisValue.map(nodeResults.map { result in
            RedisPair(key: .bulk(result.node.address), value: result.outcome.reply ?? .error(RedisError(message: "ERR " + (result.outcome.problem ?? ""))))
        })
        record(command, outcome: .reply(combined), executedAt: executedAt, roundTrip: clock.now - started, node: nil, database: 0,
               nodeResults: nodeResults, countsAsSuccess: nodeResults.allSatisfy { $0.outcome.isSuccess })
    }

    // MARK: Helpers

    /// The time a batch may take: the timeout, or longer for a blocking command whose own timeout is longer.
    static func limit(for commands: [RedisCommand], timeout: Duration?) -> Duration? {
        guard let timeout else { return nil }
        var limit = timeout
        for command in commands {
            if case .seconds(let seconds)? = RedisCommandTraits.blockingWait(command) {
                let wait = Duration.milliseconds(Int64(seconds * 1000)) + RedisWorkbenchRunner.blockingGrace
                if wait > limit { limit = wait }
            }
        }
        return limit
    }

    static func describe(_ duration: Duration) -> String {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        if seconds < 1 { return "\(Int((seconds * 1000).rounded())) milliseconds" }
        let rounded = (seconds * 10).rounded() / 10
        let text = rounded == rounded.rounded() ? String(Int(rounded)) : String(rounded)
        return text + (rounded == 1 ? " second" : " seconds")
    }

    static func message(for error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

