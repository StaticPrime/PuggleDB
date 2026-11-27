import Foundation

/// One shell: a JavaScript context bound to a connection, with a current database. Statements run one at a time on
/// the shell's own thread; database calls inside them go through the session.
///
/// The JavaScript is the MongoDB shell's API (`db.orders.find(…)`, `use shop`, `show dbs`, `printjson(…)`…) on
/// JavaScriptCore. Values keep their BSON types both ways: a document read and written back is the same document.
public final class MongoShell: Sendable {
    public struct Options: Sendable {
        /// The time limit of the finds and aggregations that JavaScript reads itself (`toArray()`, `next()`…): nil uses
        /// `CommandBuilder.defaultFindMaxTimeMS`, 0 none. A cursor's own `maxTimeMS(…)` wins.
        public var maxTimeMS: Int?
        /// Asked before updates, replacements, deletes, drops and renames; a no cancels the statement with the error
        /// "Cancelled". Nil asks nothing. A read-only connection refuses those writes without asking.
        public var confirm: (@Sendable (ShellConfirmation) async -> Bool)?

        public init(maxTimeMS: Int? = nil, confirm: (@Sendable (ShellConfirmation) async -> Bool)? = nil) {
            self.maxTimeMS = maxTimeMS
            self.confirm = confirm
        }
    }

    private struct State: Sendable {
        var database: String
        var isClosed = false
        /// The runs queued or running, which `interrupt()` stops.
        var runs: [ObjectIdentifier: ShellRunToken] = [:]
    }

    private let state: LockedValue<State>
    private let thread: ShellThread

    public init(session: any MongoSession, database: String, options: Options = Options()) {
        let state = LockedValue(State(database: database))
        self.state = state
        thread = ShellThread {
            ShellRuntime(session: session, database: database, options: options) { name in
                state.withLock { $0.database = name }
            }
        }
    }

    /// A shell let go without `close()` stops its runs, so no script runs on with nothing left to stop it, and its
    /// cursors are killed in the background.
    deinit {
        interrupt()
        thread.stop()
    }

    /// The current database, which `use` changes.
    public var database: String { state.value.database }

    /// Whether `interrupt()` can stop JavaScript that never calls the database or `sleep`, such as `while (true) {}`.
    /// It needs a JavaScriptCore function that macOS exports but doesn't document; without it, interrupting still stops
    /// database calls and sleeps.
    public static var canInterruptLoops: Bool { ShellWatchdog.isAvailable }

    /// Runs every statement of `script` in order, stopping at the first error. Events arrive as each statement runs;
    /// `.finished` is always the last. A second run while one is running waits for it (runs are serialized). A syntax
    /// error anywhere in the script fails it before anything runs. Cancelling the stream's iteration stops the run.
    public func run(_ script: String) -> AsyncStream<ShellEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: ShellEvent.self)
        let token = ShellRunToken()
        let id = ObjectIdentifier(token)
        continuation.onTermination = { termination in
            if case .cancelled = termination { token.interrupt() }
        }
        let accepted = state.withLock { state in
            guard !state.isClosed else { return false }
            state.runs[id] = token
            return true
        }
        let state = state
        let queued = accepted && thread.enqueue { runtime in
            runtime.run(script, token: token, continuation: continuation)
            state.withLock { _ = $0.runs.removeValue(forKey: id) }
        }
        if !queued {
            state.withLock { _ = $0.runs.removeValue(forKey: id) }
            continuation.yield(.failed(ShellError(kind: .runtime, message: "The shell is closed."), nil))
            continuation.yield(.finished(elapsed: .zero, interrupted: false))
            continuation.finish()
        }
        return stream
    }

    /// Stops the run: the database call in flight is cancelled and JavaScript stops at its next check (loops included).
    /// Runs waiting their turn are stopped too.
    public func interrupt() {
        for token in state.value.runs.values { token.interrupt() }
    }

    /// Throws away the JavaScript context and its variables and starts again on `database` (the Restart Shell command).
    /// A run in progress is stopped first.
    public func restart() {
        interrupt()
        thread.enqueue { runtime in runtime.reset() }
    }

    /// Closes open cursors and stops the thread. The shell can't be used after.
    public func close() async {
        let isFirst = state.withLock { state in
            defer { state.isClosed = true }
            return !state.isClosed
        }
        guard isFirst else { return }
        interrupt()
        let thread = thread
        let cursors: [MongoCursor] = await withCheckedContinuation { continuation in
            let queued = thread.enqueue { runtime in continuation.resume(returning: runtime.detachCursors()) }
            if !queued { continuation.resume(returning: []) }
            thread.stop()
        }
        for cursor in cursors { await cursor.close() }
    }
}
