/// The cursors a session holds open on servers, so none outlives its use: a page that fills
/// early kills its own; one cancelled or failed part-way hands its cursor here to be killed in the
/// background; and a disconnect kills whatever is still held. Otherwise the server would keep each
/// for its 10-minute idle timeout.
///
/// Kills go on short-lived connections of their own, since the connection a cancel closed is gone
/// and the session's pools may be closing.
final class CursorRegistry: Sendable {
    struct Cursor: Hashable, Sendable {
        var id: Int64
        var namespace: CollectionNamespace
        var server: ServerAddress
        /// The read's `$readPreference`, which a member that isn't the primary may need again.
        var readPreference: BSONDocument?
    }

    private struct State: Sendable {
        var held: Set<Cursor> = []
        var kills: [Int: Task<Void, Never>] = [:]
        var nextKill = 0
        var isClosed = false
    }

    private let state = LockedValue(State())
    private let opener: ConnectionOpener

    init(opener: ConnectionOpener) {
        self.opener = opener
    }

    /// The server holds this cursor for an operation, from its first batch on.
    func hold(_ cursor: Cursor) {
        state.withLock { state in
            if !state.isClosed { _ = state.held.insert(cursor) }
        }
    }

    /// The operation no longer holds it: the server exhausted it, or the operation killed it.
    func release(_ cursor: Cursor) {
        state.withLock { state in _ = state.held.remove(cursor) }
    }

    /// The operation couldn't kill it itself; it's killed in the background. Returns at once.
    func abandon(_ cursor: Cursor) {
        let opener = opener
        state.withLock { state in
            guard state.held.remove(cursor) != nil, !state.isClosed else { return }
            state.nextKill += 1
            let number = state.nextKill
            state.kills[number] = Task.detached { [weak self] in
                await Self.kill([cursor], with: opener)
                self?.finishKill(number)
            }
        }
    }

    /// Kills every cursor still held and waits for background kills, all within `limit`. After
    /// this, holding a cursor does nothing.
    func close(within limit: Duration) async {
        let (held, kills) = state.withLock { state in
            state.isClosed = true
            let held = state.held
            state.held = []
            let kills = Array(state.kills.values)
            state.kills = [:]
            return (held, kills)
        }
        guard !held.isEmpty || !kills.isEmpty else { return }
        let opener = opener
        let work = Task.detached {
            await withTaskGroup(of: Void.self) { group in
                if !held.isEmpty { group.addTask { await Self.kill(Array(held), with: opener) } }
                for kill in kills { group.addTask { await kill.value } }
            }
        }
        let timer = Task.detached {
            try? await Task.sleep(for: limit)
            work.cancel()
            for kill in kills { kill.cancel() }
        }
        await work.value
        timer.cancel()
    }

    /// Cursors held now, for tests.
    var heldCount: Int { state.withLock { $0.held.count } }

    private func finishKill(_ number: Int) {
        state.withLock { state in state.kills[number] = nil }
    }

    /// One short-lived connection per server, one `killCursors` per collection. Best effort: a
    /// kill that fails leaves the cursor to the server's idle timeout.
    private static func kill(_ cursors: [Cursor], with opener: ConnectionOpener) async {
        let byServer = Dictionary(grouping: cursors, by: \.server)
        await withTaskGroup(of: Void.self) { group in
            for (server, cursors) in byServer {
                group.addTask {
                    guard let connection = try? await opener.open(server) else { return }
                    defer { connection.close() }
                    for (namespace, open) in Dictionary(grouping: cursors, by: \.namespace) {
                        let command = CommandBuilder.killCursors(namespace.collection, cursorIDs: open.map(\.id).sorted())
                        _ = try? await connection.run(
                            command,
                            database: namespace.database,
                            readPreference: open.first?.readPreference,
                            timeout: .seconds(5)
                        )
                    }
                }
            }
        }
    }
}
