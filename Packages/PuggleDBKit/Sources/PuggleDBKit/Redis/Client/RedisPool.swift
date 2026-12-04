import Foundation

/// The pooled connections to one server and logical database: at most `maxSize` at once, each lent to one caller at
/// a time, so a connection's commands never interleave. Each connection selects its database once, when it opens, so
/// lending one costs nothing.
///
/// Idle connections are reused, or closed by the session's sweep once they've sat for its idle limit. Broken ones,
/// and ones given back with a transaction, watch or subscription left over (or on another database), are closed
/// instead of reused. When a connection is lost, the idle ones are closed too (a server that restarted dropped them
/// all), so the next caller starts fresh. When every connection is lent, callers wait in line; when the server has no
/// room for another, a caller waits up to `waitLimit` for one another caller has to come back, never for one it holds
/// itself.
actor RedisPool {
    /// The server the connections go to.
    let node: RedisNode
    /// The logical database every connection has selected.
    let database: Int
    /// The most connections open at once.
    let maxSize: Int
    /// How long a caller waits for a connection to come back when the server has no room for another.
    let waitLimit: Duration
    private let open: @Sendable () async throws -> RedisClientConnection
    private let clock = ContinuousClock()
    private var idle: [(connection: RedisClientConnection, since: ContinuousClock.Instant)] = []
    private var lent: [Int: RedisClientConnection] = [:]
    private var opening = 0
    private var waiters: [(id: Int, continuation: CheckedContinuation<RedisClientConnection?, any Error>)] = []
    private var nextWaiter = 0
    private var isClosed = false

    /// A pool that opens connections with `open`.
    init(node: RedisNode, database: Int, maxSize: Int, waitLimit: Duration = .seconds(15), open: @escaping @Sendable () async throws -> RedisClientConnection) {
        self.node = node
        self.database = database
        self.maxSize = max(maxSize, 1)
        self.waitLimit = waitLimit
        self.open = open
    }

    /// Runs `body` with a connection of the pool, giving it back afterwards.
    nonisolated func withConnection<T: Sendable>(_ body: @Sendable (RedisClientConnection) async throws -> T) async throws -> T {
        let connection = try await checkOut()
        do {
            let value = try await PooledConnections.holding(connection) { try await body(connection) }
            await checkIn(connection)
            return value
        } catch {
            await checkIn(connection)
            throw error
        }
    }

    /// A connection for one caller; hand it back with `checkIn`.
    func checkOut() async throws -> RedisClientConnection {
        var deadline: ContinuousClock.Instant?
        while true {
            guard !isClosed else { throw CancellationError() }
            try Task.checkCancellation()
            while let entry = idle.popLast() {
                if entry.connection.isReusable(in: database) {
                    lent[entry.connection.id] = entry.connection
                    return entry.connection
                }
                entry.connection.closeNow()
            }
            // A caller holding every lent connection (a use inside its own) would wait for itself: it gets one more.
            if lent.count + opening < maxSize || (opening == 0 && !anotherCallerHoldsOne) {
                opening += 1
                let connection: RedisClientConnection
                do {
                    connection = try await open()
                } catch let refusal as PoolRoomRefusal {
                    opening -= 1
                    let limit = deadline ?? clock.now + waitLimit
                    deadline = limit
                    if !idle.isEmpty { continue }
                    guard anotherCallerHoldsOne || opening > 0, clock.now < limit else {
                        wakeWaiter()
                        throw refusal.error
                    }
                    if let handed = try await waitInLine(until: limit, failure: refusal.error) { return handed }
                    continue
                } catch {
                    opening -= 1
                    wakeWaiter()
                    throw error
                }
                opening -= 1
                guard !isClosed, !Task.isCancelled else {
                    connection.closeNow()
                    wakeWaiter()
                    throw CancellationError()
                }
                lent[connection.id] = connection
                return connection
            }
            if let handed = try await waitInLine() { return handed }
        }
    }

    /// Whether a connection is lent to a caller other than the running task: one that will come back without it.
    private var anotherCallerHoldsOne: Bool {
        lent.values.contains { !PooledConnections.isHeld($0) }
    }

    /// Takes a connection back: kept for the next caller when it's idle and healthy, closed otherwise. A lost
    /// connection closes the idle ones too.
    func checkIn(_ connection: RedisClientConnection) {
        guard lent.removeValue(forKey: connection.id) != nil else { return }
        guard !isClosed, connection.isReusable(in: database) else {
            let wasLost = connection.failureKind == .lost
            connection.closeNow()
            if wasLost { closeIdle() }
            wakeWaiter()
            return
        }
        if let waiter = popWaiter() {
            lent[connection.id] = connection
            waiter.resume(returning: connection)
        } else if lent.count + idle.count + opening >= maxSize {
            // One more than the pool holds, opened for a use inside another.
            connection.closeNow()
        } else {
            idle.append((connection, clock.now))
        }
    }

    /// Takes a connection opened outside the pool (the session's first) as an idle one, or closes it when there's no
    /// room or it doesn't fit.
    func adopt(_ connection: RedisClientConnection) {
        guard !isClosed, connection.isReusable(in: database), lent.count + idle.count + opening < maxSize else {
            connection.closeNow()
            return
        }
        if let waiter = popWaiter() {
            lent[connection.id] = connection
            waiter.resume(returning: connection)
        } else {
            idle.append((connection, clock.now))
        }
    }

    /// Closes connections idle for longer than `limit`.
    func closeIdle(olderThan limit: Duration) {
        let now = clock.now
        let stale = idle.filter { $0.since.duration(to: now) > limit }.map(\.connection)
        idle.removeAll { $0.since.duration(to: now) > limit }
        for connection in stale { connection.closeNow() }
    }

    /// Closes every idle connection.
    func closeIdle() {
        let connections = idle.map(\.connection)
        idle = []
        for connection in connections { connection.closeNow() }
    }

    /// Closes every connection, the lent ones too, and turns away everyone waiting.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        let connections = idle.map(\.connection) + Array(lent.values)
        idle = []
        lent = [:]
        let line = waiters
        waiters = []
        for waiter in line { waiter.continuation.resume(throwing: CancellationError()) }
        for connection in connections { connection.closeNow() }
    }

    /// Connections lent and idle, for tests.
    var counts: (lent: Int, idle: Int) { (lent.count, idle.count) }

    /// Whether one of its connections, lent or idle, is open.
    var hasOpenConnection: Bool { lent.values.contains(where: \.isUsable) || idle.contains { $0.connection.isUsable } }

    // MARK: Waiting

    /// Waits for a connection someone gives back (returned), or for room to open one (nil), until `deadline` when there is
    /// one, after which it throws `failure`.
    private func waitInLine(until deadline: ContinuousClock.Instant? = nil, failure: any Error = CancellationError()) async throws -> RedisClientConnection? {
        nextWaiter += 1
        let id = nextWaiter
        var timer: Task<Void, Never>?
        defer { timer?.cancel() }
        let handed = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RedisClientConnection?, any Error>) in
                waiters.append((id, continuation))
                timer = deadline.map { deadline in
                    Task.detached { [weak self] in
                        try? await Task.sleep(until: deadline, clock: .continuous)
                        guard !Task.isCancelled else { return }
                        await self?.leaveLine(id, throwing: failure)
                    }
                }
            }
        } onCancel: {
            Task { await self.leaveLine(id) }
        }
        if Task.isCancelled, let handed {
            checkIn(handed)
            throw CancellationError()
        }
        return handed
    }

    private func leaveLine(_ id: Int, throwing error: any Error = CancellationError()) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: error)
    }

    private func popWaiter() -> CheckedContinuation<RedisClientConnection?, any Error>? {
        waiters.isEmpty ? nil : waiters.removeFirst().continuation
    }

    /// Room came free: the first in line may open a connection.
    private func wakeWaiter() {
        popWaiter()?.resume(returning: nil)
    }
}
