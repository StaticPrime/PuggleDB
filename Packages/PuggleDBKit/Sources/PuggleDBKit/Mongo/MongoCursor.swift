/// A cursor that stays open on its server between batches, for code that reads a result a batch at a time over many
/// calls, such as the shell's `var c = db.orders.find(); c.next()`. `MongoSession.openCursor(_:on:)` opens one with
/// its first batch; each `nextBatch(size:)` asks the same server for more, until the server says there's no more.
///
/// Close a cursor that won't be read to the end, so the server frees it now rather than after its 10-minute idle
/// timeout. Batches are fetched one at a time: a call made while another is fetching waits for it.
public final class MongoCursor: Sendable {
    /// Fetches the next batch of the cursor with this ID, at most `size` documents (nil: the server's default), and
    /// returns them with the cursor's ID afterwards (0 once the server has closed it).
    public typealias Fetch = @Sendable (_ id: Int64, _ size: Int?) async throws -> (documents: [BSONDocument], id: Int64)
    /// Kills the cursor with this ID on its server. Best effort: it doesn't fail.
    public typealias Kill = @Sendable (_ id: Int64) async -> Void

    /// The collection the cursor reads, or for a listing, its `$cmd.list…` namespace.
    public let namespace: CollectionNamespace
    /// The documents that came with the command's reply.
    public let firstBatch: [BSONDocument]

    private struct State: Sendable {
        var id: Int64
        var isFetching = false
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    private let state: LockedValue<State>
    private let fetch: Fetch
    private let kill: Kill

    /// A cursor whose later batches come from `fetch` and whose close calls `kill`, for sessions other than the
    /// client's own (a test double, say). An `id` of 0 is a cursor the server already exhausted.
    public init(namespace: CollectionNamespace, id: Int64, firstBatch: [BSONDocument], fetch: @escaping Fetch, kill: @escaping Kill) {
        self.namespace = namespace
        self.firstBatch = firstBatch
        self.fetch = fetch
        self.kill = kill
        state = LockedValue(State(id: id))
    }

    /// The server's ID for the cursor; 0 once it's exhausted or closed.
    public var id: Int64 { state.value.id }

    /// Whether there's nothing more to fetch: the server said so, or the cursor was closed or failed.
    public var isExhausted: Bool { id == 0 }

    /// The next batch: at most `size` documents, or as many as the server sends by default when `size` is nil. Empty,
    /// without asking the server, once the cursor is exhausted. When fetching fails or is cancelled, the cursor can't
    /// be read further and counts as exhausted (a failed fetch's cursor is killed in the background).
    public func nextBatch(size: Int? = nil) async throws -> [BSONDocument] {
        await acquire()
        defer { release() }
        let id = state.value.id
        guard id != 0 else { return [] }
        try Task.checkCancellation()
        do {
            let (documents, next) = try await fetch(id, size.map { max($0, 0) })
            // A close that came in meanwhile has the last word.
            state.withLock { state in
                if state.id != 0 { state.id = next }
            }
            return documents
        } catch {
            state.withLock { $0.id = 0 }
            throw error
        }
    }

    /// Kills the cursor on its server, unless it's already exhausted. Calling it again does nothing.
    public func close() async {
        let id = state.withLock { state in
            let id = state.id
            state.id = 0
            return id
        }
        guard id != 0 else { return }
        await kill(id)
    }

    // MARK: One batch at a time

    private func acquire() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let isFree = state.withLock { state in
                guard state.isFetching else {
                    state.isFetching = true
                    return true
                }
                state.waiting.append(continuation)
                return false
            }
            if isFree { continuation.resume() }
        }
    }

    private func release() {
        let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard !state.waiting.isEmpty else {
                state.isFetching = false
                return nil
            }
            return state.waiting.removeFirst()
        }
        next?.resume()
    }
}
