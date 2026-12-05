import Foundation

// MARK: Runs

/// One run on a connection, made as its stream is iterated: nothing is stepped ahead of the consumer. Its first `next()`
/// waits for the handle's turn; the run ends, and gives the turn on, before its last events are handed over, so a reader
/// that stops at an error leaves the connection free. A stream dropped early stops its statement.
///
/// `@unchecked Sendable`: its stream calls `next()` one call at a time.
final class SQLiteRunOperation: @unchecked Sendable {
    private let handle: SQLiteHandle
    private let request: SQLiteRunRequest
    private let messages: SQLiteMessageRelay
    private var id: Int?
    private var started = false
    private var finished = false
    private var buffered: [RelationalEvent] = []
    private var head = 0
    private var failure: (any Error)?
    private var timer: Task<Void, Never>?

    init(handle: SQLiteHandle, sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions, messages: SQLiteMessageRelay) {
        self.handle = handle
        request = SQLiteRunRequest(sql: sql, parameters: parameters, options: options, signal: SQLiteRunSignal())
        self.messages = messages
    }

    deinit {
        timer?.cancel()
        guard started, !finished, let id else { return }
        let handle = handle
        Task { await handle.abandon(id) }
    }

    var signal: SQLiteRunSignal { request.signal }

    func next() async throws -> RelationalEvent? {
        if let event = take() { return event }
        if let failure {
            self.failure = nil
            throw failure
        }
        guard !finished else { return nil }
        let id: Int
        if let known = self.id {
            id = known
        } else {
            id = await handle.reserveRunID()
            self.id = id
        }
        let isFirst = !started
        started = true
        if isFirst, let timeout = request.options.timeout {
            let signal = request.signal
            timer = Task {
                try? await Task.sleep(for: timeout)
                if !Task.isCancelled { signal.timeOut() }
            }
        }
        let handle = handle, request = request, signal = request.signal
        let step = await withTaskCancellationHandler {
            await handle.advance(id, starting: isFirst ? request : nil)
        } onCancel: {
            signal.cancel()
        }
        buffered = step.events
        head = 0
        for case .message(let message) in step.events { messages.deliver(message) }
        if step.isLast {
            finished = true
            timer?.cancel()
            switch step.failure {
            case .cancelled?: failure = CancellationError()
            case .timeout?: failure = SQLiteError(.timeout, code: 9, message: Self.timeoutSentence(request.options.timeout))
            case .closed?: failure = SQLiteErrors.closed
            case nil: break
            }
        }
        if let event = take() { return event }
        if let failure {
            self.failure = nil
            throw failure
        }
        return finished ? nil : try await next()
    }

    private func take() -> RelationalEvent? {
        guard head < buffered.count else { return nil }
        defer { head += 1 }
        return buffered[head]
    }

    static func timeoutSentence(_ timeout: Duration?) -> String {
        guard let timeout else { return "The statement ran past its time limit and was stopped." }
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        let limit = seconds == seconds.rounded() ? "\(Int(seconds)) second" + (seconds == 1 ? "" : "s") : String(format: "%.1f seconds", seconds)
        return "The statement ran past its time limit of \(limit) and was stopped."
    }
}

/// Where a connection's messages go as they come (`setMessageHandler`).
final class SQLiteMessageRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (RelationalMessage) -> Void)?

    func set(_ handler: (@Sendable (RelationalMessage) -> Void)?) { lock.withLock { self.handler = handler } }

    func deliver(_ message: RelationalMessage) {
        let handler = lock.withLock { self.handler }
        handler?(message)
    }
}

// MARK: Connections

/// A connection on one of a session's handles: its own (a console's, an import's), or one lent from the session's pool,
/// which the pool takes back (closing it does nothing).
final class SQLiteClientConnection: SQLiteConnection, @unchecked Sendable {
    let handle: SQLiteHandle
    let database: String
    private let ownsHandle: Bool
    private let messages = SQLiteMessageRelay()
    private let lock = NSLock()
    private var onClose: (@Sendable () -> Void)?

    init(handle: SQLiteHandle, database: String, ownsHandle: Bool, onClose: (@Sendable () -> Void)? = nil) {
        self.handle = handle
        self.database = database
        self.ownsHandle = ownsHandle
        self.onClose = onClose
    }

    var transactionStatus: RelationalTransactionStatus {
        get async { await handle.isAutocommit ? .idle : .inTransaction }
    }

    var lastInsertRowID: Int64 { get async { await handle.lastInsertRowID } }
    var totalChanges: Int64 { get async { await handle.totalChanges } }
    var isAutocommit: Bool { get async { await handle.isAutocommit } }

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        let operation = SQLiteRunOperation(handle: handle, sql: sql, parameters: parameters, options: options, messages: messages)
        return AsyncThrowingStream(unfolding: { try await operation.next() })
    }

    func executeMany(_ sql: String, parameterRows: [[RelationalParameter]]) async throws -> Int {
        let signal = SQLiteRunSignal()
        return try await withTaskCancellationHandler {
            try await handle.executeMany(sql, parameterRows: parameterRows, signal: signal)
        } onCancel: {
            signal.cancel()
        }
    }

    func measure(_ sql: String, parameters: [RelationalParameter], running: Bool, options: RelationalExecuteOptions) async throws -> SQLiteMeasurement {
        let signal = SQLiteRunSignal()
        let timer = options.timeout.map { timeout in
            Task {
                try? await Task.sleep(for: timeout)
                if !Task.isCancelled { signal.timeOut() }
            }
        }
        defer { timer?.cancel() }
        return try await withTaskCancellationHandler {
            try await handle.measure(sql, parameters: parameters, running: running, options: options, signal: signal)
        } onCancel: {
            signal.cancel()
        }
    }

    func backup(_ schema: String, toPath path: String, progress: @escaping @Sendable (_ copied: Int, _ total: Int) -> Void) async throws {
        let signal = SQLiteRunSignal()
        try await withTaskCancellationHandler {
            try await handle.backup(schema, toPath: path, signal: signal, progress: progress)
        } onCancel: {
            signal.cancel()
        }
    }

    /// Stops the run that holds the handle now, which then ends as cancelled.
    func cancel() async {
        handle.interruptTarget.cancelActive()
    }

    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async {
        messages.set(handler)
    }

    /// Closes its own handle, stopping what runs on it (an open transaction rolls back); a pooled connection goes back
    /// to its pool instead, so closing it does nothing.
    func close() async {
        guard ownsHandle else { return }
        let closing = lock.withLock {
            defer { onClose = nil }
            return onClose
        }
        handle.interruptTarget.cancelActive()
        await handle.close()
        closing?()
    }
}
