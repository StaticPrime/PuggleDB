import Foundation
import os

/// One Amazon Redshift session as a `RedshiftConnection`, on PostgreSQL's wire client (`PGClientConnection`), which
/// reads the server's messages as they come and sends cancel requests.
///
/// - SQL alone goes as one simple query, so a script runs whole and stops at its first error; with parameters (`$1`,
///   sent as text) it's one statement through the extended protocol. Nothing else is sent: no type lookups, no
///   settings.
/// - Columns are named from Redshift's type OIDs (`RedshiftTypes`); rows are the server's text.
/// - A run's time limit cancels the statement on the server and ends the run with a timeout error. A read-only profile
///   refuses writes before they're sent, since Redshift has no read-only sessions.
/// - The server's notices go to the message handler as they arrive, and to the run going on as `.message` events.
/// - A message that points at a character of the request (its position) also says the line and column it falls on.
final class RedshiftClientConnection: RedshiftConnection {
    /// Rows per `.rows` event at most.
    static let batchRows = 1_000

    /// The wire connection, which a pool may lend again once this caller is done with it.
    let wire: PGClientConnection
    var database: String { wire.database }
    var processID: Int32 { wire.processID }
    /// "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com:5439", for errors.
    var place: String { wire.place }
    /// A read-only profile's check of what's sent (`RelationalDialect.readOnlyRefusal`); nil lets everything through.
    private let readOnlyRefusal: (@Sendable (String) -> String?)?
    private let turns = PGOperationLock()
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        var messageHandler: (@Sendable (RelationalMessage) -> Void)?
        /// The queue of the run going on now, which the server's notices go to as well.
        var run: RedshiftEventQueue?
        /// The text of the run going on now, which a notice's position points into.
        var runText: String?
        /// `cancel()` was called while the current run went on.
        var isCancelled = false
    }

    init(wire: PGClientConnection, readOnlyRefusal: (@Sendable (String) -> String?)? = nil) {
        self.wire = wire
        self.readOnlyRefusal = readOnlyRefusal
    }

    /// Sends the server's notices to the message handler and to the run going on. Called once, before the connection
    /// is handed out.
    func attach() async {
        let state = state
        await wire.setNoticeHandler { notice in
            let (handler, run, text) = state.withLock { ($0.messageHandler, $0.run, $0.runText) }
            let message = RedshiftServerMessages.message(notice, in: text)
            handler?(message)
            run?.pushNow(.message(message))
        }
    }

    var transactionStatus: RelationalTransactionStatus {
        get async { Self.relational(await wire.transactionStatus) }
    }

    /// Whether the connection still works: it hasn't failed or been closed.
    var isUsable: Bool { wire.isUsable }

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        let operation = RedshiftRunOperation(connection: self, sql: sql, parameters: parameters, isInternal: false, options: options)
        return AsyncThrowingStream(unfolding: { try await operation.next() })
    }

    /// Gathers a run straight from its operation, so what it ends as is what the server answered.
    func execute(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) async throws -> [RelationalResult] {
        try await Self.gather(RedshiftRunOperation(connection: self, sql: sql, parameters: parameters, isInternal: false, options: options))
    }

    /// Runs PuggleDB's own SQL, never refused on a read-only connection, and gathers it; a statement's error is thrown as
    /// `RelationalStatementError`.
    func runInternal(_ sql: String, parameters: [RelationalParameter] = [], options: RelationalExecuteOptions = RelationalExecuteOptions()) async throws
        -> [RelationalResult] {
        try await Self.gather(RedshiftRunOperation(connection: self, sql: sql, parameters: parameters, isInternal: true, options: options))
    }

    private static func gather(_ operation: RedshiftRunOperation) async throws -> [RelationalResult] {
        var collector = RelationalResultCollector()
        while let event = try await operation.next() { collector.add(event) }
        if let error = collector.firstError { throw RelationalStatementError(error) }
        return collector.finish()
    }

    func cancel() async {
        let running = state.withLock { state -> Bool in
            guard state.run != nil else { return false }
            state.isCancelled = true
            return true
        }
        if running { await wire.cancel() }
    }

    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async {
        state.withLock { $0.messageHandler = handler }
    }

    /// Stops what's running first, since Redshift goes on with a statement whose connection closed; then says goodbye
    /// and closes. The server rolls back a transaction left open.
    func close() async {
        if state.withLock({ $0.run != nil }) { await wire.cancel() }
        await wire.close()
    }

    // MARK: Running

    /// Runs one request and puts its events in `queue`, in the server's order. Throws when the run can't go on: the
    /// connection failed, the time limit ran out, or the run was cancelled.
    func perform(_ sql: String, parameters: [RelationalParameter], isInternal: Bool, options: RelationalExecuteOptions,
                 into queue: RedshiftEventQueue) async throws {
        if !isInternal, let refusal = readOnlyRefusal?(sql) { throw DatabaseError.invalidWrite(message: refusal) }
        if sql.utf8.contains(0) {
            throw DatabaseError.invalidWrite(message: "The statement holds a NUL character, which Amazon Redshift can’t receive. Remove it and try again.")
        }
        try await turns.acquire()
        defer { turns.release() }
        state.withLock {
            $0.run = queue
            $0.runText = sql
            $0.isCancelled = false
        }
        defer {
            state.withLock {
                $0.run = nil
                $0.runText = nil
            }
        }
        let before = await wire.transactionStatus
        let reader = RedshiftResultReader(options: options, text: sql)
        let state = state
        let status = try await wire.streamRun(sql, parameters: parameters.map(\.value), batchSize: Self.batchRows, timeout: options.timeout) { part in
            if case .error(let notice) = part, notice.code == "57014", Task.isCancelled || state.withLock({ $0.isCancelled }) {
                // The cancel's own error: the run ends as cancelled instead.
                reader.wasCancelled = true
                return
            }
            for event in reader.events(for: part) {
                if case .message(let message) = event { state.withLock { $0.messageHandler }?(message) }
                try await queue.push(event)
            }
        }
        if let notice = reader.timeout {
            throw RelationalStatementError(RedshiftServerMessages.timeout(notice, limit: options.timeout), isTimeout: true)
        }
        if reader.wasCancelled || Task.isCancelled { throw CancellationError() }
        if status != before { try await queue.push(.transactionStatus(Self.relational(status))) }
    }

    static func relational(_ status: PGTransactionStatus) -> RelationalTransactionStatus {
        switch status {
        case .idle: .idle
        case .inTransaction: .inTransaction
        case .failed: .failed
        }
    }
}

// MARK: Results

/// Turns what the wire hands over into a run's events: columns named from their types, rows kept up to `maxRows` (every
/// one counted) with long values cut at `maxValueLength`, and each statement's end. A statement without a result set
/// gives exactly one `.rowsAffected`: its count when its tag has one ("3 rows inserted"), else 0 with the tag as Redshift
/// sent it ("ANALYZE SKIP", "SET", "CREATE TABLE"), which says what it did.
final class RedshiftResultReader {
    let options: RelationalExecuteOptions
    /// The request's text, which an error's position points into.
    let text: String
    /// The current result set's value categories, while one is open.
    private var categories: [RelationalValueCategory]?
    private var rowsInResult = 0
    private var kept = 0
    /// What the server said when the time limit stopped the statement.
    private(set) var timeout: PGNotice?
    /// The statement was stopped by a cancel this run asked for.
    var wasCancelled = false

    init(options: RelationalExecuteOptions, text: String) {
        self.options = options
        self.text = text
    }

    func events(for part: PGClientConnection.RunPart) -> [RelationalEvent] {
        switch part {
        case .columns(let described):
            let columns = described.map(RedshiftTypes.column)
            categories = columns.map(\.type.category)
            rowsInResult = 0
            kept = 0
            return [.columns(columns)]
        case .rows(let rows):
            rowsInResult += rows.count
            let room = options.maxRows.map { max($0 - kept, 0) } ?? rows.count
            guard room > 0 else { return [] }
            var batch = rows.count > room ? Array(rows.prefix(room)) : rows
            kept += batch.count
            var truncated: Set<RelationalCellIndex> = []
            if let limit = options.maxValueLength, let categories {
                for row in batch.indices {
                    for column in batch[row].indices {
                        guard let value = batch[row][column] else { continue }
                        let category = column < categories.count ? categories[column] : .other
                        let (text, isCut) = Self.cut(value, category: category, limit: limit)
                        if isCut {
                            batch[row][column] = text
                            truncated.insert(RelationalCellIndex(row: row, column: column))
                        }
                    }
                }
            }
            return [.rows(RelationalRowBatch(rows: batch, truncatedCells: truncated))]
        case .completed(let tag):
            if categories != nil { return closeResult() }
            guard let counted = Self.count(inTag: tag) else { return [.rowsAffected(0, summary: tag)] }
            return [.rowsAffected(counted.count, summary: counted.summary)]
        case .error(let notice):
            return closeResult() + [.message(RedshiftServerMessages.message(notice, in: text))]
        case .timedOut(let notice):
            timeout = notice
            return closeResult()
        }
    }

    /// The end of the result set that's open, if one is.
    private func closeResult() -> [RelationalEvent] {
        guard categories != nil else { return [] }
        categories = nil
        return [.resultEnded(rowCount: rowsInResult, summary: Self.rows(rowsInResult))]
    }

    /// "1 row", "3 rows".
    static func rows(_ count: Int) -> String {
        count == 1 ? "1 row" : "\(count) rows"
    }

    /// The count a command tag gives and what it says: "INSERT 0 3" is 3 rows inserted, "SELECT 3" (CREATE TABLE AS) 3
    /// rows; nil for a tag without a count ("CREATE TABLE").
    static func count(inTag tag: String) -> (count: Int, summary: String)? {
        let words = tag.split(separator: " ")
        guard words.count > 1, let last = words.last, let count = Int(last), let verb = words.first else { return nil }
        let rows = rows(count)
        switch verb.uppercased() {
        case "INSERT": return (count, rows + " inserted")
        case "UPDATE": return (count, rows + " updated")
        case "DELETE": return (count, rows + " deleted")
        case "MERGE": return (count, rows + " merged")
        case "COPY": return (count, rows + " loaded")
        default: return (count, rows)
        }
    }

    /// A value cut at `limit` characters, or bytes for VARBYTE (two hex digits each). Numbers, booleans, dates, times
    /// and intervals are never cut.
    static func cut(_ value: String, category: RelationalValueCategory, limit: Int) -> (String, Bool) {
        switch category {
        case .integer, .decimal, .floatingPoint, .money, .boolean, .date, .time, .timestamp, .timestampWithTimeZone, .interval:
            return (value, false)
        case .binary:
            let digits = max(limit, 0) * 2
            return value.utf8.count > digits ? (String(value.prefix(digits)), true) : (value, false)
        default:
            guard value.utf8.count > limit, value.count > limit else { return (value, false) }
            return (String(value.prefix(max(limit, 0))), true)
        }
    }
}

/// The server's notices and errors as the shared layer's messages, in Redshift's words. The server's detail stays
/// `detail`, and its CONTEXT (where in a stored procedure it was raised) goes in `context`, apart from it, as PuggleDB's
/// PostgreSQL client keeps them. So an error's description is its message, detail and hint, as a PostgreSQL error's is.
enum RedshiftServerMessages {
    /// A notice or an error as Redshift sent it: its severity, SQLSTATE, message, detail, hint, position and context;
    /// with `text`, the request it came from, also the line and column its position falls on there.
    static func message(_ notice: PGNotice, in text: String? = nil) -> RelationalMessage {
        let severity: RelationalMessage.Severity = switch notice.severity.uppercased() {
        case "ERROR", "FATAL", "PANIC": .error
        case "WARNING": .warning
        case "NOTICE": .notice
        default: .info
        }
        let place = notice.position.flatMap { position in text.flatMap { place(ofCharacter: position, in: $0) } }
        return RelationalMessage(severity: severity, code: notice.code, message: notice.message, detail: given(notice.detail), hint: notice.hint,
                                 position: notice.position, line: place?.line, context: given(notice.context), column: place?.column)
    }

    /// The line and column (each from 1) of the `position`th character of `text`, counted as Redshift counts a
    /// position: from 1 in Unicode scalars, over the whole request, its earlier statements included. A line ends at
    /// "\n", "\r\n" or "\r"; the column counts characters as the text shows them. A position just past the end (an
    /// error at the end of the text) falls after its last character; nil for one outside the text.
    static func place(ofCharacter position: Int, in text: String) -> (line: Int, column: Int)? {
        let scalars = text.unicodeScalars
        guard position >= 1, let end = scalars.index(scalars.startIndex, offsetBy: position - 1, limitedBy: scalars.endIndex) else { return nil }
        var line = 1
        var lineStart = scalars.startIndex
        var previous: Unicode.Scalar?
        var index = scalars.startIndex
        while index < end {
            let scalar = scalars[index]
            index = scalars.index(after: index)
            if scalar == "\r" || (scalar == "\n" && previous != "\r") { line += 1 }
            if scalar == "\r" || scalar == "\n" { lineStart = index }
            previous = scalar
        }
        var before = String.UnicodeScalarView()
        before.append(contentsOf: scalars[lineStart..<end])
        return (line, String(before).count + 1)
    }

    /// The error a run that ran out of time ends with, the server's own words in its detail.
    static func timeout(_ notice: PGNotice, limit: Duration?) -> RelationalMessage {
        let within = limit.map { " of \($0.wholeSecondsText)" } ?? ""
        return RelationalMessage(severity: .error, code: notice.code, message: "The statement ran longer than its time limit\(within), so it was stopped.",
                                 detail: notice.message, context: given(notice.context))
    }

    /// A field the server sent, nil when it sent none or sent it empty.
    private static func given(_ text: String?) -> String? {
        text.flatMap { $0.isEmpty ? nil : $0 }
    }
}

// MARK: Runs

/// One run on a connection, read as its stream is iterated: the request starts on the first `next()`, in a task of its
/// own that takes the server's messages as they come and hands the events over through a queue holding only a few, so
/// a slow reader slows the server down instead of filling memory. Cancelling the iterating task, or dropping the
/// stream, cancels on the server, and the connection goes on.
final class RedshiftRunOperation: Sendable {
    private let connection: RedshiftClientConnection
    private let sql: String
    private let parameters: [RelationalParameter]
    private let isInternal: Bool
    private let options: RelationalExecuteOptions
    private let queue = RedshiftEventQueue()
    private let producer = OSAllocatedUnfairLock<Producer>(initialState: .notStarted)

    private enum Producer: Sendable {
        case notStarted
        case running(Task<Void, Never>)
    }

    init(connection: RedshiftClientConnection, sql: String, parameters: [RelationalParameter], isInternal: Bool, options: RelationalExecuteOptions) {
        self.connection = connection
        self.sql = sql
        self.parameters = parameters
        self.isInternal = isInternal
        self.options = options
    }

    deinit {
        // The stream was dropped: what's left is read (and the statement stopped) without it.
        queue.abandon()
        if case .running(let task) = producer.withLock({ $0 }) { task.cancel() }
    }

    func next() async throws -> RelationalEvent? {
        try start()
        let producer = producer
        return try await withTaskCancellationHandler {
            try await queue.next()
        } onCancel: {
            if case .running(let task) = producer.withLock({ $0 }) { task.cancel() }
        }
    }

    /// Starts the request on the first call.
    private func start() throws {
        let isNew = producer.withLock { state -> Bool in
            if case .notStarted = state { return true }
            return false
        }
        guard isNew else { return }
        try Task.checkCancellation()
        let connection = connection, sql = sql, parameters = parameters, isInternal = isInternal, options = options, queue = queue
        let task = Task {
            do {
                try await connection.perform(sql, parameters: parameters, isInternal: isInternal, options: options, into: queue)
                queue.finish(.success(()))
            } catch {
                queue.finish(.failure(error))
            }
        }
        producer.withLock { $0 = .running(task) }
    }
}

/// Hands a run's events from the task reading them off the wire to the one iterating its stream: at most `capacity`
/// wait at once before the reading task waits too. The server's notices go in whatever the count.
final class RedshiftEventQueue: Sendable {
    /// Events that may wait before the reading task waits.
    static let capacity = 8

    private struct State: Sendable {
        var events: [RelationalEvent] = []
        var head = 0
        var end: Result<Void, any Error>?
        var consumer: CheckedContinuation<RelationalEvent?, any Error>?
        var producer: CheckedContinuation<Void, any Error>?
        var isAbandoned = false

        var waiting: Int { events.count - head }

        /// The next event, or the end once every event is taken (a failure only once), or nil to wait.
        mutating func take() -> Result<RelationalEvent?, any Error>? {
            if head < events.count {
                let event = events[head]
                head += 1
                if head == events.count {
                    events.removeAll(keepingCapacity: true)
                    head = 0
                }
                return .success(event)
            }
            guard let end else { return nil }
            self.end = .success(())
            return end.map { nil }
        }
    }

    private enum Push: Sendable {
        case handed(CheckedContinuation<RelationalEvent?, any Error>)
        case queued
        case full
        case abandoned
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Adds an event, waiting while `capacity` wait already. Throws `CancellationError` once the reader is gone or the
    /// task is cancelled while it waits.
    func push(_ event: RelationalEvent) async throws {
        let outcome = state.withLock { state -> Push in
            if state.isAbandoned { return .abandoned }
            if let consumer = state.consumer {
                state.consumer = nil
                return .handed(consumer)
            }
            state.events.append(event)
            return state.waiting > Self.capacity ? .full : .queued
        }
        switch outcome {
        case .abandoned:
            throw CancellationError()
        case .handed(let consumer):
            consumer.resume(returning: event)
        case .queued:
            return
        case .full:
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    let ready = state.withLock { state -> Result<Void, any Error>? in
                        if state.isAbandoned || Task.isCancelled { return .failure(CancellationError()) }
                        if state.waiting <= Self.capacity { return .success(()) }
                        state.producer = continuation
                        return nil
                    }
                    if let ready { continuation.resume(with: ready) }
                }
            } onCancel: {
                let waiting = state.withLock { state -> CheckedContinuation<Void, any Error>? in
                    defer { state.producer = nil }
                    return state.producer
                }
                waiting?.resume(throwing: CancellationError())
            }
        }
    }

    /// Adds an event without waiting, whatever the count: the server's notices, read by the connection's reader.
    func pushNow(_ event: RelationalEvent) {
        let consumer = state.withLock { state -> CheckedContinuation<RelationalEvent?, any Error>? in
            guard !state.isAbandoned, state.end == nil else { return nil }
            if let consumer = state.consumer {
                state.consumer = nil
                return consumer
            }
            state.events.append(event)
            return nil
        }
        consumer?.resume(returning: event)
    }

    /// Ends the queue: once the events in it are taken, `next()` gives nil, or throws the failure.
    func finish(_ result: Result<Void, any Error>) {
        let consumer = state.withLock { state -> CheckedContinuation<RelationalEvent?, any Error>? in
            guard state.end == nil else { return nil }
            state.end = result
            guard state.waiting == 0, let consumer = state.consumer else { return nil }
            state.consumer = nil
            state.end = .success(())
            return consumer
        }
        consumer?.resume(with: result.map { nil })
    }

    /// The reader is gone: what's waiting is dropped, and `push` throws `CancellationError` from now on.
    func abandon() {
        let producer = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            state.isAbandoned = true
            state.events = []
            state.head = 0
            defer { state.producer = nil }
            return state.producer
        }
        producer?.resume(throwing: CancellationError())
    }

    /// The next event, waiting for one; nil at the end.
    func next() async throws -> RelationalEvent? {
        if let ready = takeAndWake() { return try ready.get() }
        return try await withCheckedThrowingContinuation { continuation in
            let ready = state.withLock { state -> Result<RelationalEvent?, any Error>? in
                if let ready = state.take() { return ready }
                state.consumer = continuation
                return nil
            }
            if let ready {
                continuation.resume(with: ready)
                wakeProducer()
            }
        }
    }

    private func takeAndWake() -> Result<RelationalEvent?, any Error>? {
        let ready = state.withLock { $0.take() }
        wakeProducer()
        return ready
    }

    /// Lets a waiting reading task go on once there's room.
    private func wakeProducer() {
        let producer = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            guard state.waiting <= Self.capacity, let producer = state.producer else { return nil }
            state.producer = nil
            return producer
        }
        producer?.resume()
    }
}
