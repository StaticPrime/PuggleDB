/// The connections to one server: at most `maxSize` open at once, each lent to one operation at
/// a time. Idle connections are reused; one idle too long is replaced, since a NAT, a load
/// balancer or a Mac that slept may have dropped it without the socket noticing. When every
/// connection is busy, requests wait first-in, first-out; a request cancelled while waiting
/// leaves without opening anything.
actor ConnectionPool {
    /// Below the shortest common load-balancer idle timeout (4 minutes).
    static let maxIdleTime = Duration.seconds(180)

    let address: ServerAddress
    let maxSize: Int
    private let open: @Sendable () async throws -> WireConnection
    private let clock = ContinuousClock()

    /// What a waiting request is handed: a connection someone returned, or room to open one.
    private enum Grant: Sendable {
        case connection(WireConnection)
        case slot
    }

    private var idle: [(connection: WireConnection, since: ContinuousClock.Instant)] = []
    /// Lent connections, by ID, with the generation they were opened in.
    private var lent: [Int: (connection: WireConnection, generation: Int)] = [:]
    private var generations: [Int: Int] = [:]
    private var opening = 0
    /// Slots handed to waiting requests that haven't started opening yet.
    private var reservedSlots = 0
    private var waiters: [(id: Int, continuation: CheckedContinuation<Grant, any Error>)] = []
    private var nextWaiterID = 0
    /// Bumped by `clear()`: connections from an older generation are closed when they come back.
    private var generation = 0
    private var isClosed = false

    init(address: ServerAddress, maxSize: Int, open: @escaping @Sendable () async throws -> WireConnection) {
        self.address = address
        self.maxSize = max(maxSize, 1)
        self.open = open
    }

    /// A connection for one operation. Hand it back with `checkIn(_:)`.
    func checkOut() async throws -> WireConnection {
        guard !isClosed else { throw CancellationError() }
        try Task.checkCancellation()
        while let entry = idle.popLast() {
            if !entry.connection.isBroken, entry.since.duration(to: clock.now) <= Self.maxIdleTime {
                lend(entry.connection)
                return entry.connection
            }
            discard(entry.connection)
        }
        if slotsInUse < maxSize {
            return try await openNew()
        }
        switch try await waitForGrant() {
        case .connection(let connection):
            return connection
        case .slot:
            return try await openNew(slotReserved: true)
        }
    }

    /// Takes a connection back: kept for the next operation when it's healthy, closed otherwise.
    func checkIn(_ connection: WireConnection) {
        guard let entry = lent.removeValue(forKey: connection.id) else { return }
        let reusable = !isClosed && !connection.isBroken && entry.generation == generation
        guard reusable else {
            discard(connection)
            handOffSlot()
            return
        }
        if let waiter = popWaiter() {
            lend(connection)
            waiter.resume(returning: .connection(connection))
        } else {
            idle.append((connection, clock.now))
        }
    }

    /// Takes a connection opened outside the pool (Test Connection's signed-in one) as an idle one,
    /// or closes it when the pool is full or closed.
    func adopt(_ connection: WireConnection) {
        guard !isClosed, !connection.isBroken, idle.count + slotsInUse < maxSize else {
            connection.close()
            return
        }
        generations[connection.id] = generation
        if let waiter = popWaiter() {
            lend(connection)
            waiter.resume(returning: .connection(connection))
        } else {
            idle.append((connection, clock.now))
        }
    }

    /// Closes the idle connections and marks the lent ones to be closed when they come back:
    /// after a network error, the others to the same server are suspect too.
    func clear() {
        generation += 1
        let stale = idle.map(\.connection)
        idle = []
        for connection in stale { discard(connection) }
    }

    /// Closes every connection, lent ones included, so operations still running end, and fails
    /// every waiting request with `CancellationError`.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        let connections = idle.map(\.connection) + lent.values.map(\.connection)
        idle = []
        lent = [:]
        for connection in connections { discard(connection) }
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.continuation.resume(throwing: CancellationError()) }
    }

    /// Connections lent or idle, for tests.
    var openCount: Int { lent.count + idle.count }
    var idleCount: Int { idle.count }
    var waitingCount: Int { waiters.count }

    // MARK: Private

    private func lend(_ connection: WireConnection) {
        lent[connection.id] = (connection, generations[connection.id] ?? generation)
    }

    private func discard(_ connection: WireConnection) {
        generations[connection.id] = nil
        connection.close()
    }

    /// Connections lent, being opened, or promised to a waiting request.
    private var slotsInUse: Int { lent.count + opening + reservedSlots }

    /// Opens a connection in a slot this request holds; on failure the slot passes to the next
    /// waiting request.
    private func openNew(slotReserved: Bool = false) async throws -> WireConnection {
        if slotReserved { reservedSlots -= 1 }
        opening += 1
        let connection: WireConnection
        do {
            connection = try await open()
        } catch {
            opening -= 1
            handOffSlot()
            throw error
        }
        opening -= 1
        // The pool may have closed, or the request been cancelled, while this one opened.
        guard !isClosed, !Task.isCancelled else {
            connection.close()
            handOffSlot()
            throw CancellationError()
        }
        generations[connection.id] = generation
        lend(connection)
        return connection
    }

    /// A slot came free: the longest-waiting request may open a connection in it. The slot stays
    /// reserved for it until it runs, so no newer request takes it meanwhile.
    private func handOffSlot() {
        guard !isClosed, slotsInUse < maxSize, let waiter = popWaiter() else { return }
        reservedSlots += 1
        waiter.resume(returning: .slot)
    }

    private func popWaiter() -> CheckedContinuation<Grant, any Error>? {
        guard !waiters.isEmpty else { return nil }
        return waiters.removeFirst().continuation
    }

    private func waitForGrant() async throws -> Grant {
        nextWaiterID += 1
        let id = nextWaiterID
        let grant = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Grant, any Error>) in
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
        // A grant that arrived together with a cancel goes back to the pool.
        guard !Task.isCancelled, !isClosed else {
            switch grant {
            case .connection(let connection):
                checkIn(connection)
            case .slot:
                reservedSlots -= 1
                handOffSlot()
            }
            throw CancellationError()
        }
        return grant
    }

    private func cancelWaiter(_ id: Int) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}
