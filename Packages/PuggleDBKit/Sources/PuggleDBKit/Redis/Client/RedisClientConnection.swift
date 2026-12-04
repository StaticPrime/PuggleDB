import Foundation
import os

/// One signed-in connection to one Redis server: a pooled connection of a session, or a connection of its own for the
/// Workbench, the CLI, Pub/Sub or MONITOR.
///
/// A reader task takes the server's replies as they come and routes each one:
/// - RESP3 pushes (Pub/Sub confirmations and messages, invalidations) go to `messages()`, so ordinary commands keep
///   working on a subscribed RESP3 connection and their replies never mix with pushes;
/// - in RESP2, a subscribed connection's `message`, `pmessage` and `smessage` arrays and its subscription
///   confirmations go to `messages()` too, as do MONITOR's `+OK` and its lines;
/// - every other reply goes to the command waiting for it, in the order the commands were sent.
///
/// Operations (a command, or a pipeline that writes N commands and reads N replies) take turns in the order they were
/// asked for. A reply that doesn't come within the command timeout (plus what a blocking command may wait) closes the
/// connection, since its reply could still arrive later; so does cancelling the task that waits for one, which then
/// throws `CancellationError`. A connection is never used again with a reply in flight.
///
/// The connection keeps track of what changes it: `SELECT` (in a transaction too, once `EXEC` runs it), `MULTI`,
/// `EXEC`, `DISCARD`, `WATCH`, `HELLO`'s protocol, `RESET` and `QUIT`.
final class RedisClientConnection: RedisConnection {
    /// The server it's connected to.
    let node: RedisNode
    /// "cache.example.com:6379", for errors.
    let place: String
    /// Unique within the session, for its pools.
    let id: Int
    /// "TLS 1.3", or nil without TLS.
    let tlsVersion: String?
    private let stream: any RedisClientStream
    private let turns = RedisClientTurns()
    private let state: OSAllocatedUnfairLock<State>
    private let incoming: AsyncThrowingStream<RedisValue, any Error>
    private let incomingContinuation: AsyncThrowingStream<RedisValue, any Error>.Continuation
    /// A pooled connection has nobody listening, so what arrives unasked is dropped.
    private let deliversMessages: Bool
    /// Nil waits as long as it takes.
    private let commandTimeout: Duration?
    /// Refuses commands a read-only connection mustn't send. Pooled connections have none: their session checks.
    private let guardian: RedisClientCommandGuard?

    private enum Expectation: Sendable {
        /// A command's reply, for the operation collecting them.
        case reply(RedisClientReplies)
        /// The confirmations a `sendWithoutReply` subscription command has coming, one per channel or pattern.
        case subscription(family: RedisClientSubscriptionFamily, isSubscribe: Bool, remaining: Int, channels: [Data])
        /// MONITOR's `+OK`.
        case monitor
    }

    private struct State: Sendable {
        var protocolVersion = RedisProtocolVersion.resp2
        var clientID: Int64?
        var database = 0
        var failure: RedisClientFailure?
        var pending = RedisClientQueue<Expectation>()
        var inTransaction = false
        /// Commands queued in the transaction, whose effects (`SELECT`) apply when `EXEC` runs them.
        var queued: [RedisCommand] = []
        var watching = false
        var isMonitoring = false
        /// What the server will have subscribed once it has read everything sent, to know how many confirmations an
        /// `UNSUBSCRIBE` without arguments brings.
        var predicted: [RedisClientSubscriptionFamily: Set<Data>] = [:]
        /// The subscriptions the server last confirmed: channels and patterns together, and shard channels.
        var confirmedClassic = 0
        var confirmedShard = 0

        /// Whether the server considers the connection subscribed (in RESP2, only Pub/Sub commands and `PING` work then).
        var isSubscribed: Bool { confirmedClassic + confirmedShard > 0 }
        /// Whether the handshake has settled (`adopt`).
        var isSignedIn = false
        /// Before the handshake settled, an error the server sent unasked or in the replies of an exchange that then
        /// failed: why it refused the connection (a full server writes one as it takes the connection, then closes it).
        var refusal: RedisError?
        /// Whether the reader has stopped: the server, the network or the client ended the connection.
        var readerEnded = false
    }

    /// Takes over a stream that has just opened; the handshake runs on it next (`exchange`), then `adopt`.
    init(stream: any RedisClientStream, node: RedisNode, id: Int, commandTimeout: Duration?, deliversMessages: Bool, guardian: RedisClientCommandGuard?) {
        self.stream = stream
        self.node = node
        place = node.address
        self.id = id
        tlsVersion = stream.tlsVersion
        self.commandTimeout = commandTimeout
        self.deliversMessages = deliversMessages
        self.guardian = guardian
        state = OSAllocatedUnfairLock(initialState: State())
        (incoming, incomingContinuation) = AsyncThrowingStream.makeStream(of: RedisValue.self, throwing: (any Error).self, bufferingPolicy: .unbounded)
        startReading()
    }

    deinit {
        stream.close()
        incomingContinuation.finish()
    }

    /// Settles what the handshake found.
    func adopt(protocolVersion: RedisProtocolVersion, clientID: Int64?) {
        state.withLock { state in
            state.protocolVersion = protocolVersion
            state.clientID = clientID
            state.isSignedIn = true
        }
    }

    /// Why the server refused the connection before the handshake settled, when it said so: what the handshake reports
    /// rather than the end that followed.
    var refusalBeforeSignIn: RedisError? { state.withLock { $0.refusal } }

    // MARK: RedisConnection

    var protocolVersion: RedisProtocolVersion { state.withLock { $0.protocolVersion } }

    var clientID: Int64? { state.withLock { $0.clientID } }

    var database: Int {
        get async { state.withLock { $0.database } }
    }

    var isClosed: Bool { state.withLock { $0.failure != nil } }

    func send(_ command: RedisCommand) async throws -> RedisValue {
        let values = try await run([command])
        return try values[0].unwrapped()
    }

    func pipeline(_ commands: [RedisCommand]) async throws -> [RedisValue] {
        guard !commands.isEmpty else { return [] }
        return try await run(commands)
    }

    func sendWithoutReply(_ command: RedisCommand) async throws {
        guard let kind = RedisClientRules.withoutReply(command) else {
            throw DatabaseError.invalidWrite(
                message: "Only SUBSCRIBE, PSUBSCRIBE, SSUBSCRIBE, their UNSUBSCRIBEs and MONITOR are sent without waiting for a reply; \(command.name) has a reply of its own."
            )
        }
        try await guardian?.check([command])
        try await turns.acquire()
        defer { turns.release() }
        try Task.checkCancellation()
        let registered: Result<Void, any Error> = state.withLock { state in
            if let failure = state.failure { return .failure(failure.error) }
            if state.isMonitoring {
                return .failure(DatabaseError.invalidWrite(message: "This connection is running MONITOR, so it can’t run other commands. Close it, or use another connection."))
            }
            switch kind {
            case .monitor:
                state.pending.append(.monitor)
            case .subscription(let family, let isSubscribe):
                let channels = Array(command.arguments.dropFirst())
                let expected: Int
                if isSubscribe {
                    expected = max(channels.count, 1)
                    state.predicted[family, default: []].formUnion(channels)
                } else if channels.isEmpty {
                    // The server confirms each subscription it drops, or once when there's none.
                    expected = max(state.predicted[family]?.count ?? 0, 1)
                    state.predicted[family] = []
                } else {
                    expected = channels.count
                    state.predicted[family, default: []].subtract(channels)
                }
                state.pending.append(.subscription(family: family, isSubscribe: isSubscribe, remaining: expected, channels: channels))
            }
            return .success(())
        }
        try registered.get()
        do {
            try await write(RESPEncoder.commands([command]))
        } catch let failure as RedisClientFailure {
            throw failure.error
        }
    }

    func messages() -> AsyncThrowingStream<RedisValue, any Error> {
        incoming
    }

    func close() async {
        closeNow()
    }

    // MARK: For the session

    /// Whether the connection still works: it hasn't failed or been closed.
    var isUsable: Bool { state.withLock { $0.failure == nil } && !stream.hasEnded }

    /// How the connection ended, or nil while it works.
    var failureKind: RedisClientFailure.Kind? { state.withLock { $0.failure?.kind } }

    /// Whether a pool may lend it again for `database`: usable, idle, on that database, and with no transaction,
    /// watch, subscription or MONITOR left behind.
    func isReusable(in database: Int) -> Bool {
        let fits = state.withLock { state in
            state.failure == nil && state.pending.isEmpty && state.database == database && !state.inTransaction && !state.watching
                && !state.isMonitoring && !state.isSubscribed
        }
        return fits && !stream.hasEnded
    }

    /// Closes at once. Operations in flight fail; `messages()` finishes.
    func closeNow() {
        fail(RedisClientFailure(kind: .closed, error: .connection(message: "The connection to \(place) was closed.")))
    }

    /// Sends `commands` in one write and returns their replies in order, error replies as values. Throws
    /// `RedisClientFailure` when the connection fails (and is closed), or `CancellationError`. Nothing is checked: the
    /// handshake and the session use it directly.
    ///
    /// When the connection had already ended (the network may know before the reader does), or the network refuses
    /// the write, none of the commands reached the server, and the failure says so (`.notSent`). Once the write is
    /// out, a lost connection is `.lost`: the server may have run them.
    func exchange(_ commands: [RedisCommand], timeout: Duration?) async throws -> [RedisValue] {
        try await turns.acquire()
        defer { turns.release() }
        try Task.checkCancellation()
        if stream.hasEnded {
            // The network knows the connection is dead before its reader may have run; during the handshake, what the
            // server sent before the end (why it refused the connection) is read first.
            await readerFinishedBeforeSignIn()
            let failure = fail(RedisClientFailure(kind: .lost, error: .connection(message: "The connection to \(place) was lost.")))
            throw RedisClientFailure(kind: .notSent, error: failure.error)
        }
        let replies = RedisClientReplies(expected: commands.count)
        let registered: RedisClientFailure? = state.withLock { state in
            if let failure = state.failure { return failure }
            for _ in commands { state.pending.append(.reply(replies)) }
            return nil
        }
        if let registered { throw RedisClientFailure(kind: .notSent, error: registered.error) }
        let bytes = RESPEncoder.commands(commands)
        let place = place
        let what = commands.count == 1 ? commands[0].name : "\(commands.count) commands"
        do {
            // From here a reply is in flight: a cancel can't leave the connection usable.
            return try await withTaskCancellationHandler {
                try await write(bytes)
                let watchdog = timeout.map { limit in
                    Task { [weak self] in
                        try? await Task.sleep(for: limit)
                        guard !Task.isCancelled else { return }
                        self?.fail(RedisClientFailure(kind: .timedOut, error: .connection(
                            message: "\(place) didn’t answer \(what) within \(limit.wholeSecondsText), so PuggleDB closed the connection. If the server needs longer, raise the command timeout in the connection’s settings."
                        )))
                    }
                }
                defer { watchdog?.cancel() }
                let values = try await replies.wait()
                record(commands, values)
                return values
            } onCancel: {
                self.fail(RedisClientFailure(kind: .closed, error: .connection(
                    message: "The connection to \(place) was closed: a command on it was stopped before the server answered."
                )))
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if let refusal = replies.received.lazy.compactMap(\.error).first {
                state.withLock { state in
                    if !state.isSignedIn { state.refusal = state.refusal ?? refusal }
                }
            }
            throw error
        }
    }

    /// During the handshake, waits for the reader to take what the server sent before the connection ended, so a
    /// server’s reason for refusing it is heard rather than the end alone. The reader of an ended connection stops as
    /// soon as it runs; the five seconds are for a busy Mac that runs it late.
    private func readerFinishedBeforeSignIn() async {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while state.withLock({ !$0.isSignedIn && !$0.readerEnded }), clock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: Sending

    /// Checks `commands`, then exchanges them with the command timeout.
    private func run(_ commands: [RedisCommand]) async throws -> [RedisValue] {
        if let refusal = RedisClientRules.refusal(forReplying: commands) { throw refusal }
        if state.withLock({ $0.isMonitoring }) {
            throw DatabaseError.invalidWrite(message: "This connection is running MONITOR, so it can’t run other commands. Close it, or use another connection.")
        }
        try await guardian?.check(commands)
        do {
            return try await exchange(commands, timeout: RedisClientBlocking.limit(for: commands, base: commandTimeout))
        } catch let failure as RedisClientFailure {
            throw failure.error
        }
    }

    /// The most bytes a refused write may hold and still count as not sent: a connection with nothing in flight takes
    /// that much whole or not at all, so a refusal means none of it left.
    static let refusedWriteLimit = 64 * 1_024

    /// Writes `bytes`. A write the network refuses fails as `.notSent` (up to `refusedWriteLimit` bytes; a larger one
    /// may have gone out in part, so it counts as `.lost`); the connection itself is recorded as lost either way.
    private func write(_ bytes: [UInt8]) async throws {
        do {
            try await stream.send(bytes)
        } catch {
            // A server that refuses the connection writes why, then closes it: during the handshake that’s read first.
            await readerFinishedBeforeSignIn()
            let described = (error as? DatabaseError) ?? .connection(message: "The connection to \(place) failed: \(error.localizedDescription)")
            let recorded = fail(RedisClientFailure(kind: .lost, error: described))
            throw RedisClientFailure(kind: bytes.count <= Self.refusedWriteLimit ? .notSent : .lost, error: recorded.error)
        }
    }

    /// What the replies changed: the database, a transaction or watch, the protocol, a reset, or the end.
    private func record(_ commands: [RedisCommand], _ values: [RedisValue]) {
        let quit = state.withLock { state -> Bool in
            var quit = false
            for (command, value) in zip(commands, values) {
                let name = command.name
                if state.inTransaction, !["EXEC", "DISCARD", "MULTI", "WATCH"].contains(name) {
                    if value.error == nil { state.queued.append(command) }
                    continue
                }
                switch name {
                case "MULTI":
                    if value.error == nil {
                        state.inTransaction = true
                        state.queued = []
                    }
                case "EXEC":
                    if state.inTransaction, let results = value.elements {
                        for (queued, result) in zip(state.queued, results) {
                            Self.apply(queued, result, to: &state)
                        }
                    }
                    state.inTransaction = false
                    state.watching = false
                    state.queued = []
                case "DISCARD":
                    state.inTransaction = false
                    state.watching = false
                    state.queued = []
                case "WATCH":
                    if value.error == nil { state.watching = true }
                case "UNWATCH":
                    state.watching = false
                case "QUIT":
                    quit = true
                default:
                    Self.apply(command, value, to: &state)
                }
            }
            return quit
        }
        if quit {
            fail(RedisClientFailure(kind: .closed, error: .connection(message: "The connection to \(place) was closed with QUIT.")))
        }
    }

    /// One command's effect on the connection, once it has run.
    private static func apply(_ command: RedisCommand, _ value: RedisValue, to state: inout State) {
        guard value.error == nil else { return }
        switch command.name {
        case "SELECT":
            if let database = RedisClientRules.argument(command, 1).flatMap({ Int($0) }) { state.database = database }
        case "HELLO":
            if let proto = value.field("proto")?.int, let version = RedisProtocolVersion(rawValue: Int(proto)) {
                state.protocolVersion = version
            }
            if let id = value.field("id")?.int { state.clientID = id }
        case "RESET":
            state.database = 0
            state.protocolVersion = .resp2
            state.inTransaction = false
            state.watching = false
            state.queued = []
            state.isMonitoring = false
            state.predicted = [:]
            state.confirmedClassic = 0
            state.confirmedShard = 0
        default:
            break
        }
    }

    // MARK: Reading

    private func startReading() {
        let stream = stream
        Task.detached { [weak self] in
            defer { self?.state.withLock { $0.readerEnded = true } }
            var parser = RESPParser()
            while true {
                let chunk: [UInt8]
                do {
                    chunk = try await stream.receive()
                } catch {
                    self?.readerEnded(error)
                    return
                }
                guard let self else { return }
                parser.append(chunk)
                do throws(RESPProtocolError) {
                    while let value = try parser.next() {
                        self.route(value)
                    }
                } catch {
                    self.fail(RedisClientFailure(kind: .protocolViolation, error: .connection(
                        message: "\(self.place) sent a reply PuggleDB couldn’t read (\(error.reason)), so the connection was closed."
                    )))
                    return
                }
            }
        }
    }

    private func readerEnded(_ error: any Error) {
        let described = (error as? DatabaseError) ?? .connection(message: "The connection to \(place) failed: \(error.localizedDescription)")
        fail(RedisClientFailure(kind: .lost, error: described))
    }

    private enum Routed: Sendable {
        case reply(RedisClientReplies, RedisValue)
        case message(RedisValue)
        case unexpected
    }

    private func route(_ value: RedisValue) {
        switch state.withLock({ Self.decide(value, &$0) }) {
        case .reply(let replies, let value):
            replies.deliver(value)
        case .message(let value):
            if deliversMessages { incomingContinuation.yield(value) }
        case .unexpected:
            fail(RedisClientFailure(kind: .protocolViolation, error: .connection(
                message: "\(place) sent a reply PuggleDB didn’t ask for, so the connection was closed."
            )))
        }
    }

    private static func decide(_ value: RedisValue, _ state: inout State) -> Routed {
        if case .push(let elements) = value {
            if let confirmation = RedisClientRules.confirmation(elements) { confirm(confirmation, &state) }
            return .message(value)
        }
        if state.isMonitoring, case .simple = value {
            return .message(value)
        }
        if state.protocolVersion == .resp2, case .array(let elements) = value {
            // Subscribed, or about to be (the head of the line waits for confirmations): Pub/Sub arrays are
            // messages. A subscribed RESP2 connection runs nothing but Pub/Sub commands and PING, so no reply looks
            // like one.
            let awaitingConfirmations = if case .subscription? = state.pending.first { true } else { false }
            if state.isSubscribed || awaitingConfirmations {
                if RedisClientRules.isPublishedMessage(elements) { return .message(value) }
                if let confirmation = RedisClientRules.confirmation(elements) {
                    confirm(confirmation, &state)
                    return .message(value)
                }
            }
        }
        if !state.isSignedIn, state.pending.isEmpty, let error = value.error {
            // Unasked before the handshake settled: the server refusing the connection.
            state.refusal = state.refusal ?? error
        }
        while let head = state.pending.first {
            switch head {
            case .reply(let replies):
                state.pending.removeFirst()
                return .reply(replies, value)
            case .subscription(let family, let isSubscribe, _, let channels):
                state.pending.removeFirst()
                if value.error != nil {
                    // The command was refused (NOPERM, wrong arguments): its error is the only answer it gets.
                    if isSubscribe { state.predicted[family, default: []].subtract(channels) }
                    return .message(value)
                }
                // Fewer confirmations came than expected; this reply answers what was sent next.
                continue
            case .monitor:
                state.pending.removeFirst()
                if value.error == nil { state.isMonitoring = true }
                return .message(value)
            }
        }
        return .unexpected
    }

    /// Counts a confirmation against the oldest subscription command waiting for one of its kind.
    private static func confirm(_ confirmation: RedisClientSubscriptionConfirmation, _ state: inout State) {
        if let count = confirmation.count {
            if confirmation.family == .shardChannels { state.confirmedShard = count } else { state.confirmedClassic = count }
        }
        let match = state.pending.firstIndex { expectation in
            guard case .subscription(let family, let isSubscribe, _, _) = expectation else { return false }
            return family == confirmation.family && isSubscribe == confirmation.isSubscribe
        }
        guard let offset = match, case .subscription(let family, let isSubscribe, let remaining, let channels) = state.pending[offset] else { return }
        if remaining <= 1 {
            state.pending.remove(at: offset)
        } else {
            state.pending[offset] = .subscription(family: family, isSubscribe: isSubscribe, remaining: remaining - 1, channels: channels)
        }
    }

    // MARK: Failing

    /// Marks the connection as broken (keeping the first reason) and closes it: operations in flight fail with the
    /// reason, and `messages()` finishes, with the reason unless the connection was closed on purpose.
    @discardableResult
    func fail(_ failure: RedisClientFailure) -> RedisClientFailure {
        let (recorded, drained, isFirst) = state.withLock { state -> (RedisClientFailure, [Expectation], Bool) in
            let isFirst = state.failure == nil
            if isFirst { state.failure = failure }
            return (state.failure ?? failure, state.pending.drain(), isFirst)
        }
        stream.close()
        var failed = Set<ObjectIdentifier>()
        for case .reply(let replies) in drained where failed.insert(ObjectIdentifier(replies)).inserted {
            replies.fail(recorded)
        }
        if isFirst {
            if recorded.kind == .closed {
                incomingContinuation.finish()
            } else {
                incomingContinuation.finish(throwing: recorded.error)
            }
        }
        return recorded
    }
}
