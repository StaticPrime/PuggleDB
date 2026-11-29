import Foundation
import os

// MARK: Lines

/// One line `MONITOR` sent: a command a client ran, when, in which logical database, and from where.
public struct RedisMonitorLine: Hashable, Sendable, Identifiable {
    /// Who ran the command.
    public enum Source: Hashable, Sendable {
        /// A client connected over TCP, by its address ("172.17.0.1:59890").
        case client(String)
        /// A script or function, running the command with `redis.call` (the server writes "lua").
        case script
        /// A client connected over a Unix socket, by the socket’s path.
        case unixSocket(String)
        /// Something else the server wrote there.
        case other(String)

        /// As the server wrote it: "172.17.0.1:59890", "lua", "unix:/tmp/redis.sock".
        public var text: String {
            switch self {
            case .client(let address): address
            case .script: "lua"
            case .unixSocket(let path): "unix:" + path
            case .other(let text): text
            }
        }
    }

    /// The line’s number in the Profiler: 1 for the first line kept since it started.
    public var sequence: Int
    /// When the server ran the command, to the microsecond.
    public var time: Date
    /// The time as the server wrote it ("1795886046.126434").
    public var timestamp: String
    /// The logical database the command ran in.
    public var database: Int
    /// Who ran it.
    public var source: Source
    /// The command and its arguments, as bytes.
    public var arguments: [Data]
    /// The server that ran it.
    public var node: RedisNode?
    /// The whole line as the server sent it.
    public var text: String

    public var id: Int { sequence }

    public init(sequence: Int = 0, time: Date, timestamp: String, database: Int, source: Source, arguments: [Data], node: RedisNode? = nil, text: String) {
        self.sequence = sequence
        self.time = time
        self.timestamp = timestamp
        self.database = database
        self.source = source
        self.arguments = arguments
        self.node = node
        self.text = text
    }

    /// The command’s name in capitals ("SET").
    public var commandName: String {
        arguments.first.map { String(decoding: $0, as: UTF8.self).uppercased() } ?? ""
    }

    /// The arguments as one line, each quoted as the command line reads it.
    public var commandText: String { RedisCommandLine.line(arguments) }

    /// Reads a line: `1795886046.126434 [0 172.17.0.1:59890] "SET" "key" "value"`, the arguments quoted with `\"`,
    /// `\\`, `\n`, `\r`, `\t`, `\a`, `\b` and `\xHH` escapes. Some servers put the bracket right after the time, which
    /// is read too. Nil for anything else (MONITOR’s first answer, "OK").
    public static func parse(_ text: String, node: RedisNode? = nil, sequence: Int = 0) -> RedisMonitorLine? {
        guard let open = text.firstIndex(of: "["), let close = text[open...].firstIndex(of: "]") else { return nil }
        let timestamp = text[..<open].trimmingCharacters(in: .whitespaces)
        guard let seconds = Double(timestamp) else { return nil }
        let inside = text[text.index(after: open)..<close]
        let space = inside.firstIndex(of: " ") ?? inside.endIndex
        guard let database = Int(inside[..<space]) else { return nil }
        let sourceText = space < inside.endIndex ? String(inside[inside.index(after: space)...]) : ""
        let source: Source
        if sourceText == "lua" {
            source = .script
        } else if sourceText.hasPrefix("unix:") {
            source = .unixSocket(String(sourceText.dropFirst(5)))
        } else if sourceText.contains(":") {
            source = .client(sourceText)
        } else {
            source = .other(sourceText)
        }
        let rest = String(text[text.index(after: close)...])
        let arguments = (try? RedisCommandLine.split(rest)) ?? [Data(rest.trimmingCharacters(in: .whitespaces).utf8)]
        return RedisMonitorLine(sequence: sequence, time: Date(timeIntervalSince1970: seconds), timestamp: timestamp, database: database, source: source,
                                arguments: arguments, node: node, text: text)
    }
}

// MARK: Status

/// Why the Profiler stopped or couldn’t start.
public enum RedisProfilerError: Error, Hashable, Sendable, LocalizedError {
    /// The user may not run MONITOR (`NOPERM`).
    case notPermitted(node: String, message: String)
    /// The server has no MONITOR: it’s turned off or renamed, as managed services often do.
    case unavailable(node: String, message: String)
    /// The server didn’t answer MONITOR in time.
    case noAnswer(node: String)
    /// A MONITOR connection was lost, so the Profiler paused.
    case connectionLost(node: String, message: String)
    /// The log file couldn’t be written; the Profiler goes on without it.
    case logFailed(message: String)

    /// The server’s refusal of MONITOR as a reason.
    init(_ error: RedisError, node: RedisNode) {
        if error.code == "NOPERM" {
            self = .notPermitted(node: node.address, message: error.message)
        } else if error.message.lowercased().contains("unknown command") {
            self = .unavailable(node: node.address, message: error.message)
        } else {
            self = .connectionLost(node: node.address, message: error.message)
        }
    }

    public var errorDescription: String? {
        switch self {
        case .notPermitted(let node, _):
            "Your user isn’t allowed to run MONITOR on \(node), so the Profiler can’t run. Sign in as a user who may run it."
        case .unavailable(let node, _):
            "\(node) doesn’t offer MONITOR: managed services often turn it off, so the Profiler can’t run there."
        case .noAnswer(let node):
            "\(node) didn’t answer MONITOR, so the Profiler couldn’t start."
        case .connectionLost(let node, let message):
            "The Profiler lost its connection to \(node) and paused: \(message)"
        case .logFailed(let message):
            "PuggleDB couldn’t write the Profiler’s log, and goes on without it: \(message)"
        }
    }
}

/// Where the Profiler is.
public struct RedisProfilerStatus: Hashable, Sendable {
    /// Where a Profiler is in its life.
    public enum State: Hashable, Sendable {
        /// Made, not started yet.
        case ready
        case running
        /// Paused: its MONITOR connections are closed until it resumes.
        case paused
        /// Stopped for good.
        case stopped
    }

    /// Ready, running, paused or stopped.
    public var state: State
    /// Lines MONITOR sent while it ran, hidden ones included.
    public var receivedCount: Int
    /// Lines from PuggleDB’s own connections, left out.
    public var hiddenCount: Int
    /// Lines kept now (the newest 10,000 at most).
    public var keptCount: Int
    /// The newest line’s sequence number: ask `lines(after:)` with the last one seen.
    public var latestSequence: Int
    /// How long it has run, pauses left out.
    public var runningTime: Duration
    /// When it first started.
    public var startedAt: Date?
    /// Why it paused or stopped, or that its log couldn’t be written.
    public var problem: RedisProfilerError?
    /// Why PuggleDB’s own connections can’t be hidden (the user may not run `CLIENT LIST`); everything is shown then.
    public var filterProblem: String?

    public init(state: State = .ready, receivedCount: Int = 0, hiddenCount: Int = 0, keptCount: Int = 0, latestSequence: Int = 0,
                runningTime: Duration = .zero, startedAt: Date? = nil, problem: RedisProfilerError? = nil, filterProblem: String? = nil) {
        self.state = state
        self.receivedCount = receivedCount
        self.hiddenCount = hiddenCount
        self.keptCount = keptCount
        self.latestSequence = latestSequence
        self.runningTime = runningTime
        self.startedAt = startedAt
        self.problem = problem
        self.filterProblem = filterProblem
    }
}

// MARK: Profiler

/// The Profiler: every command the server runs, as `MONITOR` reports it, on a connection of its own to each node (every
/// node of a cluster, replicas included; else the server). It keeps the newest 10,000 lines, can leave out PuggleDB’s
/// own connections (found by name with `CLIENT LIST`), and can write every line it keeps to a file as it arrives.
///
/// PuggleDB’s connections are told apart by their client address. Lines from clients already identified pass straight
/// through, kept or left out. Lines from a client not yet identified wait, in a group of that client’s own, for the next
/// `CLIENT LIST` (one at a time, at least a quarter of a second apart) to say whose they are; a client that has gone by
/// then can’t be identified, and its lines are shown. Waiting never holds the Profiler up on a busy server: a group
/// that reaches 500 lines, the biggest groups when all of them add up to 20,000 lines, and lines that have waited 10
/// seconds are shown at once. Whatever can’t be identified is shown; nothing is dropped.
///
/// MONITOR costs the server: it sends every command to the Profiler too. Pausing closes the MONITOR connections, so a
/// paused Profiler costs nothing; resuming opens new ones. A lost connection pauses it, with the reason in `problem`.
public final class RedisProfiler: Sendable {
    /// Lines kept: the newest 10,000.
    public static let capacity = 10_000
    /// How long to wait for a server to accept MONITOR.
    static let answerTimeout: Duration = .seconds(15)

    /// How many lines from clients not yet identified may wait, for how long, and how often clients are looked up.
    struct HoldLimits: Sendable {
        /// Lines one client’s group may hold before they’re shown.
        var perClient = 500
        /// Lines every group together may hold before the biggest are shown.
        var total = 20_000
        /// How long a group may wait before it’s shown.
        var time: Duration = .seconds(10)
        /// The least time between two `CLIENT LIST` lookups.
        var lookupSpacing: Duration = .milliseconds(250)
    }

    /// Lines from one client not yet identified, waiting for a lookup.
    private struct Held: Sendable {
        var lines: [RedisMonitorLine]
        /// When the first of them arrived.
        var since: ContinuousClock.Instant
        /// The lookup round when the first arrived: a lookup that starts after it can tell whose they are.
        var round: Int
    }

    private struct Inner: Sendable {
        var state: RedisProfilerStatus.State = .ready
        var ring = RedisMonitorRing<RedisMonitorLine>(capacity: RedisProfiler.capacity)
        var received = 0
        var hidden = 0
        var runningSince: ContinuousClock.Instant?
        var accumulated: Duration = .zero
        var startedAt: Date?
        var problem: RedisProfilerError?
        var filterProblem: String?
        /// Bumped whenever the connections are opened or closed, so a closed connection’s reader knows it’s stale.
        var generation = 0
        var isOpening = false
        /// How many nodes the Profiler watches: with more than one, log lines name their node.
        var nodeCount = 1
        var connections: [any RedisConnection] = []
        var readers: [Task<Void, Never>] = []
        /// Each node’s client addresses as the latest lookup found them (and clients shown since without being found):
        /// whether they’re PuggleDB’s own.
        var known: [String: [String: Bool]] = [:]
        /// Lines waiting to be identified, per node and client address.
        var held: [String: [String: Held]] = [:]
        var heldCount = 0
        /// When the held groups were last checked for having waited too long.
        var lastExpiryCheck: ContinuousClock.Instant?
        /// The client each node ran a command for last, which the script lines that follow belong to.
        var lastClient: [String: String] = [:]
        /// Lookups started so far.
        var lookupRound = 0
        var lookupScheduled = false
        var lastLookup: ContinuousClock.Instant?
        /// Lines kept and not written to the log yet; whether the writer has been woken, or is writing.
        var logPending: [String] = []
        var logSignaled = false
        var logWriting = false
        var logBroken = false
        var observers: [UUID: AsyncStream<RedisProfilerStatus>.Continuation] = [:]
        var notifyScheduled = false
    }

    /// The session it watches.
    public let session: any RedisSession
    private let chosenNodes: [RedisNode]?
    private let hiddenPrefixes: [String]
    private let connectionName: String
    private let limits: HoldLimits
    /// Wakes the log writer when lines wait to be written.
    private let logSignal: AsyncStream<Void>.Continuation?
    private let inner = OSAllocatedUnfairLock(initialState: Inner())

    /// A Profiler for `nodes` (nil: every node of a cluster, else the server). With `hidingClientsNamed`, lines from
    /// connections whose name starts with it (PuggleDB’s own), ignoring case, are left out. With `log`, every line kept
    /// is written to it as a line of text (for a cluster, after the node’s address in brackets); the caller closes it.
    public convenience init(session: any RedisSession, nodes: [RedisNode]? = nil, hidingClientsNamed prefix: String? = nil,
                            connectionName: String? = nil, log: FileHandle? = nil) {
        self.init(session: session, nodes: nodes, hidingClientsNamedAnyOf: prefix.map { [$0] } ?? [], connectionName: connectionName, log: log)
    }

    /// A Profiler that leaves out lines from connections whose name starts with any of `prefixes`, ignoring case: the
    /// connection's client name and "puggledb" find all of PuggleDB's own (`RedisClientInfo.isNamed(withAnyPrefixOf:)`).
    /// Empty leaves nothing out.
    public convenience init(session: any RedisSession, nodes: [RedisNode]? = nil, hidingClientsNamedAnyOf prefixes: [String], connectionName: String? = nil,
                            log: FileHandle? = nil) {
        self.init(session: session, nodes: nodes, prefixes: prefixes, connectionName: connectionName, log: log, limits: HoldLimits())
    }

    init(session: any RedisSession, nodes: [RedisNode]?, prefixes: [String], connectionName: String?, log: FileHandle?, limits: HoldLimits) {
        self.session = session
        chosenNodes = nodes
        hiddenPrefixes = prefixes.filter { !$0.isEmpty }
        self.connectionName = connectionName ?? ((session.profile.clientName ?? "PuggleDB") + "-profiler").replacingOccurrences(of: " ", with: "-")
        self.limits = limits
        guard let log else {
            logSignal = nil
            return
        }
        let (signals, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        logSignal = signal
        // One writer, in the order lines were kept, taking everything that has piled up each time it wakes.
        Task { [weak self] in
            for await _ in signals {
                guard let self else { return }
                let lines = inner.withLock { inner -> [String] in
                    let taken = inner.logPending
                    inner.logPending = []
                    inner.logSignaled = false
                    inner.logWriting = !taken.isEmpty
                    return taken
                }
                guard !lines.isEmpty else { continue }
                do {
                    try log.write(contentsOf: Data(lines.map { $0 + "\n" }.joined().utf8))
                    inner.withLock { $0.logWriting = false }
                } catch {
                    logFailed(error)
                    return
                }
            }
        }
    }

    deinit {
        logSignal?.finish()
    }

    /// Where the Profiler is now.
    public var status: RedisProfilerStatus {
        inner.withLock { Self.status(of: $0) }
    }

    /// The lines kept, oldest first.
    public var lines: [RedisMonitorLine] {
        inner.withLock { $0.ring.elements }
    }

    /// The lines kept that came after the line numbered `sequence`, oldest first.
    public func lines(after sequence: Int) -> [RedisMonitorLine] {
        inner.withLock { $0.ring.elements(after: sequence) }
    }

    /// Empties the list of lines (the server isn’t touched, and the log keeps them). Numbers carry on.
    public func clear() {
        inner.withLock { $0.ring.removeAll() }
        notify()
    }

    /// The status now, then again whenever it changes: at once for a change of state, and at most every 50 ms while
    /// lines arrive.
    public func updates() -> AsyncStream<RedisProfilerStatus> {
        let (stream, continuation) = AsyncStream<RedisProfilerStatus>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        let current = inner.withLock { inner -> RedisProfilerStatus in
            inner.observers[id] = continuation
            return Self.status(of: inner)
        }
        continuation.yield(current)
        continuation.onTermination = { [weak self] _ in
            self?.inner.withLock { _ = $0.observers.removeValue(forKey: id) }
        }
        return stream
    }

    /// Starts MONITOR on every node. Throws `RedisProfilerError` when a node refuses it (the others are closed again),
    /// and does nothing unless the Profiler is ready.
    public func start() async throws {
        let proceed = inner.withLock { inner -> Bool in
            guard inner.state == .ready, !inner.isOpening else { return false }
            inner.isOpening = true
            return true
        }
        guard proceed else { return }
        try await open(starting: true)
    }

    /// Opens new MONITOR connections after a pause. Throws as `start()` does, staying paused.
    public func resume() async throws {
        let proceed = inner.withLock { inner -> Bool in
            guard inner.state == .paused, !inner.isOpening else { return false }
            inner.isOpening = true
            return true
        }
        guard proceed else { return }
        try await open(starting: false)
    }

    /// Closes the MONITOR connections until `resume()`. Lines and counts stay.
    public func pause() async {
        await close(to: .paused, problem: nil)
    }

    /// Closes the MONITOR connections for good, once the log has every line kept.
    public func stop() async {
        await close(to: .stopped, problem: nil)
    }

    // MARK: Opening and closing

    private func open(starting: Bool) async throws {
        let session = session
        var nodes = chosenNodes ?? []
        if chosenNodes == nil {
            let topology = await session.topology
            nodes = topology.isCluster ? topology.nodes : Array(topology.primaries.prefix(1))
        }
        if !hiddenPrefixes.isEmpty {
            let outcomes = await fetchClients(on: nodes)
            let prefixes = hiddenPrefixes
            inner.withLock { inner in
                inner.lastLookup = .now
                Self.learn(outcomes, prefixes: prefixes, in: &inner)
            }
        }
        let nodeCount = nodes.count
        let generation = inner.withLock { inner -> Int in
            inner.generation += 1
            inner.nodeCount = nodeCount
            return inner.generation
        }
        var opened: [any RedisConnection] = []
        var readers: [Task<Void, Never>] = []
        var answers: [(RedisNode, AsyncStream<RedisProfilerError?>)] = []
        do {
            for node in nodes {
                let connection = try await session.openConnection(database: 0, on: node, name: connectionName)
                opened.append(connection)
                let messages = connection.messages()
                let (answer, answered) = AsyncStream<RedisProfilerError?>.makeStream()
                answers.append((node, answer))
                readers.append(Task { [weak self] in
                    await self?.read(messages, node: node, generation: generation, answered: answered)
                })
                try await connection.sendWithoutReply(RedisCommand("MONITOR"))
            }
            try await Self.awaitAnswers(answers)
        } catch {
            for connection in opened { await connection.close() }
            for reader in readers { reader.cancel() }
            let reason = (error as? RedisProfilerError) ?? RedisProfilerError.connectionLost(node: nodes.first?.address ?? "the server",
                                                                                               message: RedisMonitorSupport.describe(error))
            let signal = logSignal
            inner.withLock { inner in
                inner.isOpening = false
                inner.generation += 1
                inner.problem = reason
                var kept: [RedisMonitorLine] = []
                Self.releaseAll(in: &inner, kept: &kept)
                Self.log(kept, in: &inner, signal: signal)
            }
            notify()
            throw reason
        }
        let now = ContinuousClock.now
        let connections = opened
        let tasks = readers
        let installed = inner.withLock { inner -> Bool in
            inner.isOpening = false
            // Stopped while the servers were answering: the new connections go at once.
            guard inner.generation == generation, inner.state != .stopped else { return false }
            inner.state = .running
            inner.connections = connections
            inner.readers = tasks
            inner.runningSince = now
            inner.problem = nil
            if starting { inner.startedAt = Date() }
            return true
        }
        if !installed {
            for connection in connections { await connection.close() }
            for reader in tasks { reader.cancel() }
        }
        notify()
    }

    /// Waits for each node’s first answer to MONITOR: "OK", or the error to throw.
    private static func awaitAnswers(_ answers: [(RedisNode, AsyncStream<RedisProfilerError?>)]) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for (node, answer) in answers {
                    var iterator = answer.makeAsyncIterator()
                    guard let first = await iterator.next() else { throw RedisProfilerError.noAnswer(node: node.address) }
                    if let error = first { throw error }
                }
            }
            group.addTask {
                try await Task.sleep(for: answerTimeout)
                throw RedisProfilerError.noAnswer(node: answers.first?.0.address ?? "The server")
            }
            try await group.next()
            group.cancelAll()
        }
    }

    private func close(to state: RedisProfilerStatus.State, problem: RedisProfilerError?) async {
        let now = ContinuousClock.now
        let signal = logSignal
        let (connections, readers) = inner.withLock { inner -> ([any RedisConnection], [Task<Void, Never>]) in
            guard inner.state != .stopped, inner.state != state || problem != nil else { return ([], []) }
            if inner.state == .ready, state == .paused { return ([], []) }
            if let since = inner.runningSince { inner.accumulated += since.duration(to: now) }
            inner.runningSince = nil
            inner.state = state
            inner.generation += 1
            if let problem { inner.problem = problem }
            let taken = (inner.connections, inner.readers)
            inner.connections = []
            inner.readers = []
            // Lines still waiting to be identified are shown: they can’t be identified any more.
            var kept: [RedisMonitorLine] = []
            Self.releaseAll(in: &inner, kept: &kept)
            Self.log(kept, in: &inner, signal: signal)
            inner.lastClient = [:]
            return taken
        }
        for connection in connections { await connection.close() }
        for reader in readers { reader.cancel() }
        await flushLog()
        notify()
    }

    // MARK: Reading

    private func read(_ messages: AsyncThrowingStream<RedisValue, any Error>, node: RedisNode, generation: Int,
                      answered: AsyncStream<RedisProfilerError?>.Continuation) async {
        var hasAnswered = false
        do {
            for try await message in messages {
                if !hasAnswered {
                    hasAnswered = true
                    if let error = message.error {
                        answered.yield(RedisProfilerError(error, node: node))
                        answered.finish()
                        return
                    }
                    answered.yield(nil)
                    answered.finish()
                    if Self.lineText(message).flatMap({ RedisMonitorLine.parse($0) }) == nil { continue }
                }
                if let error = message.error {
                    await lost(node: node, generation: generation, reason: RedisProfilerError(error, node: node))
                    return
                }
                guard let text = Self.lineText(message), let line = RedisMonitorLine.parse(text, node: node) else { continue }
                receive(line, generation: generation)
            }
            if !hasAnswered {
                answered.yield(.noAnswer(node: node.address))
                answered.finish()
                return
            }
            await lost(node: node, generation: generation, reason: .connectionLost(node: node.address, message: "The server closed the connection."))
        } catch {
            if !hasAnswered {
                answered.yield(.connectionLost(node: node.address, message: RedisMonitorSupport.describe(error)))
                answered.finish()
                return
            }
            await lost(node: node, generation: generation, reason: .connectionLost(node: node.address, message: RedisMonitorSupport.describe(error)))
        }
    }

    /// A connection that ended while the Profiler ran (not because it paused or stopped) pauses it.
    private func lost(node: RedisNode, generation: Int, reason: RedisProfilerError) async {
        let current = inner.withLock { $0.generation == generation && $0.state == .running }
        guard current else { return }
        await close(to: .paused, problem: reason)
    }

    /// MONITOR’s lines are status replies; some servers send bulk strings, or RESP3 pushes.
    static func lineText(_ message: RedisValue) -> String? {
        switch message {
        case .simple, .bulk, .verbatim: message.string
        case .push(let items): items.count == 1 ? items[0].string : nil
        default: nil
        }
    }

    /// Keeps, leaves out or holds one line, with work that doesn’t grow with the lines kept or the clients known.
    private func receive(_ line: RedisMonitorLine, generation: Int) {
        let hides = !hiddenPrefixes.isEmpty
        let limits = limits
        let signal = logSignal
        let now = ContinuousClock.now
        let needsLookup = inner.withLock { inner -> Bool in
            guard inner.generation == generation, inner.state == .running || inner.isOpening else { return false }
            inner.received += 1
            var kept: [RedisMonitorLine] = []
            var needsLookup = false
            if !hides || inner.filterProblem != nil {
                kept.append(Self.keep(line, in: &inner))
            } else {
                // Groups that have waited too long go first, being older than this line.
                Self.releaseExpired(at: now, limits: limits, in: &inner, kept: &kept)
                needsLookup = Self.sort(line, at: now, limits: limits, in: &inner, kept: &kept)
            }
            Self.log(kept, in: &inner, signal: signal)
            guard needsLookup, !inner.lookupScheduled else { return false }
            inner.lookupScheduled = true
            return true
        }
        if needsLookup { scheduleLookup() }
        notifyLines()
    }

    /// Keeps or leaves out a line whose client is identified, and holds one whose client isn’t: true when that client
    /// needs looking up. A script’s line belongs to the client whose command the node ran just before it.
    private static func sort(_ line: RedisMonitorLine, at now: ContinuousClock.Instant, limits: HoldLimits, in inner: inout Inner,
                             kept: inout [RedisMonitorLine]) -> Bool {
        let node = line.node?.address ?? ""
        let owner: String
        switch line.source {
        case .client(let address):
            inner.lastClient[node] = address
            owner = address
        case .script:
            guard let last = inner.lastClient[node] else {
                kept.append(keep(line, in: &inner))
                return false
            }
            owner = last
        case .unixSocket, .other:
            inner.lastClient[node] = nil
            kept.append(keep(line, in: &inner))
            return false
        }
        if inner.held[node]?[owner] != nil {
            hold(line, node: node, owner: owner, limits: limits, in: &inner, kept: &kept)
            return false
        }
        if let own = inner.known[node]?[owner] {
            if own { inner.hidden += 1 } else { kept.append(keep(line, in: &inner)) }
            return false
        }
        guard case .client = line.source else {
            kept.append(keep(line, in: &inner))
            return false
        }
        inner.held[node, default: [:]][owner] = Held(lines: [line], since: now, round: inner.lookupRound)
        inner.heldCount += 1
        if inner.heldCount > limits.total { releaseBiggest(limits: limits, in: &inner, kept: &kept) }
        return true
    }

    /// Adds a line to its client’s group, showing the group when it, or all the groups together, grow too big.
    private static func hold(_ line: RedisMonitorLine, node: String, owner: String, limits: HoldLimits, in inner: inout Inner,
                             kept: inout [RedisMonitorLine]) {
        inner.held[node]?[owner]?.lines.append(line)
        inner.heldCount += 1
        if (inner.held[node]?[owner]?.lines.count ?? 0) >= limits.perClient {
            release(node: node, owner: owner, in: &inner, kept: &kept)
        } else if inner.heldCount > limits.total {
            releaseBiggest(limits: limits, in: &inner, kept: &kept)
        }
    }

    /// Shows the biggest groups until the rest hold three quarters of the limit, so a client with a line or two waiting
    /// (a new connection of PuggleDB’s own) still waits for its lookup.
    private static func releaseBiggest(limits: HoldLimits, in inner: inout Inner, kept: inout [RedisMonitorLine]) {
        let groups = inner.held.flatMap { node, groups in groups.map { (node: node, owner: $0.key, count: $0.value.lines.count) } }
        for group in groups.sorted(by: { $0.count > $1.count }) {
            guard inner.heldCount > limits.total * 3 / 4 else { return }
            release(node: group.node, owner: group.owner, in: &inner, kept: &kept)
        }
    }

    /// Shows a group whose client couldn’t be identified, and that client’s later lines until a lookup finds it.
    private static func release(node: String, owner: String, in inner: inout Inner, kept: inout [RedisMonitorLine]) {
        guard let group = inner.held[node]?.removeValue(forKey: owner) else { return }
        inner.heldCount -= group.lines.count
        inner.known[node, default: [:]][owner] = false
        for line in group.lines { kept.append(keep(line, in: &inner)) }
        if inner.held[node]?.isEmpty == true { inner.held[node] = nil }
    }

    /// Shows every group, the longest waiting first.
    private static func releaseAll(in inner: inout Inner, kept: inout [RedisMonitorLine]) {
        let groups = inner.held.flatMap { node, groups in groups.map { (node: node, owner: $0.key, since: $0.value.since) } }
        for group in groups.sorted(by: { $0.since < $1.since }) {
            release(node: group.node, owner: group.owner, in: &inner, kept: &kept)
        }
    }

    /// Shows the groups that have waited too long, looking at most every quarter of a second.
    private static func releaseExpired(at now: ContinuousClock.Instant, limits: HoldLimits, in inner: inout Inner, kept: inout [RedisMonitorLine]) {
        guard inner.heldCount > 0 else { return }
        if let last = inner.lastExpiryCheck, last.duration(to: now) < .milliseconds(250) { return }
        inner.lastExpiryCheck = now
        let expired = inner.held.flatMap { node, groups in
            groups.filter { $0.value.since.duration(to: now) >= limits.time }.map { (node: node, owner: $0.key, since: $0.value.since) }
        }
        for group in expired.sorted(by: { $0.since < $1.since }) {
            release(node: group.node, owner: group.owner, in: &inner, kept: &kept)
        }
    }

    @discardableResult
    private static func keep(_ line: RedisMonitorLine, in inner: inout Inner) -> RedisMonitorLine {
        var line = line
        line.sequence = inner.ring.appendedCount + 1
        inner.ring.append(line)
        return line
    }

    /// Queues lines just kept for the log writer, every one of them (in a cluster, after their node’s address in
    /// brackets), however many the ring holds.
    private static func log(_ lines: [RedisMonitorLine], in inner: inout Inner, signal: AsyncStream<Void>.Continuation?) {
        guard let signal, !lines.isEmpty, !inner.logBroken else { return }
        let cluster = inner.nodeCount > 1
        inner.logPending.append(contentsOf: lines.map { cluster ? "[\($0.node?.address ?? "")] \($0.text)" : $0.text })
        if !inner.logSignaled {
            inner.logSignaled = true
            signal.yield()
        }
    }

    /// Waits, a few seconds at most, until the log has every line kept.
    private func flushLog() async {
        guard logSignal != nil else { return }
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            let done = inner.withLock { $0.logBroken || ($0.logPending.isEmpty && !$0.logWriting) }
            if done { return }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    private func logFailed(_ error: any Error) {
        logSignal?.finish()
        inner.withLock { inner in
            inner.logBroken = true
            inner.logPending = []
            inner.logWriting = false
            inner.problem = .logFailed(message: error.localizedDescription)
        }
        notify()
    }

    // MARK: PuggleDB’s own connections

    /// Each node’s clients (`CLIENT LIST`).
    private func fetchClients(on nodes: [RedisNode]) async -> [(node: RedisNode, result: Result<[RedisClientInfo], any Error>)] {
        let session = session
        let database = await RedisMonitorSupport.database(session.profile.database, for: session)
        return await RedisMonitorSupport.eachNode(nodes) { node in
            try await RedisClientList.clients(type: nil, database: database, on: node, session: session)
        }
    }

    /// Takes in what a lookup found: each node’s clients, and whether they’re PuggleDB’s own. When the user may not run
    /// `CLIENT LIST`, nothing is hidden from then on and `filterProblem` says why.
    private static func learn(_ outcomes: [(node: RedisNode, result: Result<[RedisClientInfo], any Error>)], prefixes: [String], in inner: inout Inner) {
        for (node, result) in outcomes {
            switch result {
            case .success(let clients):
                inner.known[node.address] = Dictionary(clients.map { ($0.address, $0.isNamed(withAnyPrefixOf: prefixes)) }, uniquingKeysWith: { $0 || $1 })
            case .failure(let error):
                if inner.filterProblem == nil {
                    inner.filterProblem = "PuggleDB’s own commands are shown too, because the server didn’t list its connections: "
                        + RedisMonitorSupport.describe(error)
                }
            }
        }
    }

    /// Leaves out or shows the groups whose first line came before lookup `round` started, by what it found: a client
    /// it didn’t find had gone, can’t be identified, and is shown. Groups that began during the lookup wait for the next.
    private static func resolve(round: Int, in inner: inout Inner, kept: inout [RedisMonitorLine]) {
        let ready = inner.held.flatMap { node, groups in
            groups.filter { $0.value.round < round }.map { (node: node, owner: $0.key, since: $0.value.since) }
        }
        for group in ready.sorted(by: { $0.since < $1.since }) {
            if inner.known[group.node]?[group.owner] == true, let held = inner.held[group.node]?.removeValue(forKey: group.owner) {
                inner.heldCount -= held.lines.count
                inner.hidden += held.lines.count
                if inner.held[group.node]?.isEmpty == true { inner.held[group.node] = nil }
            } else {
                release(node: group.node, owner: group.owner, in: &inner, kept: &kept)
            }
        }
    }

    /// Looks up the clients whose lines are waiting, a quarter of a second at least after the last lookup, and again
    /// while lines from clients that turned up since are waiting.
    private func scheduleLookup() {
        let spacing = limits.lookupSpacing
        Task { [weak self] in
            guard let self else { return }
            let wait = inner.withLock { inner -> Duration in
                guard let last = inner.lastLookup else { return .zero }
                let since = last.duration(to: .now)
                return since < spacing ? spacing - since : .zero
            }
            if wait > .zero { try? await Task.sleep(for: wait) }
            let (round, waiting) = inner.withLock { inner -> (Int, Set<String>) in
                inner.lookupRound += 1
                inner.lastLookup = .now
                return (inner.lookupRound, Set(inner.held.keys))
            }
            let nodes = await session.topology.nodes
            let targets = nodes.filter { waiting.contains($0.address) }
            let outcomes = await fetchClients(on: targets.isEmpty ? Array(nodes.prefix(1)) : targets)
            let prefixes = hiddenPrefixes
            let limits = limits
            let signal = logSignal
            let again = inner.withLock { inner -> Bool in
                Self.learn(outcomes, prefixes: prefixes, in: &inner)
                var kept: [RedisMonitorLine] = []
                if inner.filterProblem != nil {
                    Self.releaseAll(in: &inner, kept: &kept)
                } else {
                    Self.resolve(round: round, in: &inner, kept: &kept)
                    Self.releaseExpired(at: .now, limits: limits, in: &inner, kept: &kept)
                }
                Self.log(kept, in: &inner, signal: signal)
                let more = inner.heldCount > 0 && (inner.state == .running || inner.isOpening)
                inner.lookupScheduled = more
                return more
            }
            notifyLines()
            if again { scheduleLookup() }
        }
    }

    // MARK: Telling observers

    private static func status(of inner: Inner) -> RedisProfilerStatus {
        var running = inner.accumulated
        if let since = inner.runningSince { running += since.duration(to: .now) }
        return RedisProfilerStatus(state: inner.state, receivedCount: inner.received, hiddenCount: inner.hidden, keptCount: inner.ring.count,
                                   latestSequence: inner.ring.appendedCount, runningTime: running, startedAt: inner.startedAt, problem: inner.problem,
                                   filterProblem: inner.filterProblem)
    }

    private func notify() {
        let (observers, status) = inner.withLock { inner in (Array(inner.observers.values), Self.status(of: inner)) }
        for observer in observers { observer.yield(status) }
    }

    /// Tells observers about new lines at most every 50 ms.
    private func notifyLines() {
        let schedule = inner.withLock { inner -> Bool in
            guard !inner.notifyScheduled, !inner.observers.isEmpty else { return false }
            inner.notifyScheduled = true
            return true
        }
        guard schedule else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            self?.inner.withLock { $0.notifyScheduled = false }
            self?.notify()
        }
    }
}
