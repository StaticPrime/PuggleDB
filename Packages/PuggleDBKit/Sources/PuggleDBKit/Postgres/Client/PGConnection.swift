import Foundation
import os

/// One signed-in connection to one database: the simple query protocol for scripts, the extended protocol for
/// parameters, row limits and streaming, COPY both ways, and cancel requests.
///
/// A reader task takes the server's messages as they come: notices and notifications go straight to their handlers
/// (so a `LISTEN`ing connection hears `NOTIFY`s while idle), run-time parameters to `parameters`, and everything else
/// to the operation running, through a bounded inbox. Operations take turns in order. Cancelling an operation's task
/// sends a CancelRequest, and the operation reads on until the server is ready again, so the connection stays usable;
/// a server that doesn't answer within `cancelGrace` gets the connection closed.
final class PGClientConnection: PostgresConnection {
    /// How long a cancelled operation waits for the server before the connection is closed instead.
    static let cancelGrace = Duration.seconds(15)
    /// How long `closeAndWaitForServer` waits for the server to end the connection.
    static let serverEndGrace = Duration.seconds(5)
    /// The largest CopyData message sent.
    static let copyChunk = 256 * 1024

    let id: Int
    let database: String
    let processID: Int32
    /// The role signed in as.
    let user: String
    /// "db.example.com:5432", for errors.
    let place: String
    let tlsVersion: String?
    let signInMethod: PGSignInMethod
    /// Opens a connection of its own to the same server and sends a CancelRequest for this one.
    private let sendCancel: @Sendable () async -> Void
    private let stream: any PGByteStream
    private let inbox = PGInbox()
    private let turns = PGOperationLock()
    private let typeNames: PGTypeNames
    private let state: OSAllocatedUnfairLock<State>

    private struct State: Sendable {
        var transactionStatus: PGTransactionStatus
        var parameters: [String: String]
        var noticeHandler: (@Sendable (PGNotice) -> Void)?
        var notificationHandler: (@Sendable (PGNotification) -> Void)?
        /// Why the connection can't be used any more.
        var failure: DatabaseError?
        var isClosed = false
        /// The operation running now (numbered), and the cancel request sent for it.
        var running: Int?
        var operations = 0
        var cancelling: Task<Void, Never>?
        /// A setting PuggleDB changed for one statement couldn't be put back, so the pool shouldn't lend it again.
        var needsReset = false
        /// The `statement_timeout` to put back before the next statement, when putting it back after the statement it
        /// was changed for failed (on a busy server the short timeout can cancel even that).
        var pendingStatementTimeout: String?
        /// The FATAL error the server sent before ending the connection (an administrator's command, an idle timeout).
        var fatal: PGNotice?
        /// When the last operation ended, or the connection signed in when none has run.
        var quietSince = ContinuousClock.now
    }

    struct Startup: Sendable {
        var id: Int
        var database: String
        var user: String
        var place: String
        var processID: Int32
        var secretKey: [UInt8]
        var parameters: [String: String]
        var transactionStatus: PGTransactionStatus
        var signInMethod: PGSignInMethod
    }

    /// Takes over a stream that has just signed in (`decoder` holds whatever arrived after ReadyForQuery).
    init(stream: any PGByteStream, decoder: PGMessageDecoder, startup: Startup, typeNames: PGTypeNames,
         cancel: @escaping @Sendable (_ processID: Int32, _ secretKey: [UInt8]) async -> Void) {
        id = startup.id
        database = startup.database
        user = startup.user
        place = startup.place
        processID = startup.processID
        tlsVersion = stream.tlsVersion
        signInMethod = startup.signInMethod
        self.stream = stream
        self.typeNames = typeNames
        let processID = startup.processID, secretKey = startup.secretKey
        sendCancel = { await cancel(processID, secretKey) }
        let state = OSAllocatedUnfairLock(initialState: State(transactionStatus: startup.transactionStatus, parameters: startup.parameters))
        self.state = state
        let inbox = inbox
        let place = startup.place
        Task.detached {
            await Self.read(stream: stream, decoder: decoder, inbox: inbox, state: state, place: place)
        }
    }

    deinit {
        stream.close()
    }

    // MARK: Reading

    /// Reads until the stream ends, routing each message.
    private static func read(stream: any PGByteStream, decoder: PGMessageDecoder, inbox: PGInbox, state: OSAllocatedUnfairLock<State>, place: String) async {
        var decoder = decoder
        do {
            while true {
                while let message = try decoder.next() {
                    switch message {
                    case .noticeResponse(let notice):
                        state.withLock { $0.noticeHandler }?(notice)
                    case .notificationResponse(let notification):
                        state.withLock { $0.notificationHandler }?(notification)
                    case .parameterStatus(let name, let value):
                        state.withLock { $0.parameters[name] = value }
                    case .errorResponse(let notice) where notice.severity == "FATAL" || notice.severity == "PANIC":
                        // The server ends the connection after it, so its reason is the connection's failure from here:
                        // the close may not be heard until something is sent, and a pool would lend the connection meanwhile.
                        state.withLock { $0.fatal = $0.fatal ?? notice }
                        await inbox.push(message)
                        throw ServerEnded()
                    default:
                        await inbox.push(message)
                    }
                }
                decoder.append(try await stream.receive())
            }
        } catch {
            let failure: DatabaseError = state.withLock { state in
                if let failure = state.failure { return failure }
                let failure: DatabaseError
                if state.isClosed {
                    failure = .connection(message: "The connection to \(place) was closed.")
                } else if let fatal = state.fatal {
                    failure = .connection(message: "\(place) ended the connection: \(fatal.message).")
                } else if let protocolError = error as? PGProtocolError {
                    failure = .connection(message: "\(place) sent a message PuggleDB couldn’t read (\(protocolError.reason)), so the connection was closed.")
                } else {
                    failure = (error as? DatabaseError) ?? .connection(message: "The connection to \(place) failed: \(error.localizedDescription)")
                }
                state.failure = failure
                return failure
            }
            stream.close()
            inbox.fail(failure)
        }
    }

    /// The server ended the connection with a FATAL or PANIC error.
    private struct ServerEnded: Error {}

    // MARK: PostgresConnection

    var transactionStatus: PGTransactionStatus {
        get async { state.withLock { $0.transactionStatus } }
    }

    var parameters: [String: String] {
        get async { state.withLock { $0.parameters } }
    }

    /// Whether the connection still works: it hasn't failed or been closed.
    var isUsable: Bool { state.withLock { $0.failure == nil && !$0.isClosed } }

    /// Whether the pool may lend it again: usable, idle, and with nothing PuggleDB changed left behind.
    var isReusable: Bool {
        state.withLock { $0.failure == nil && !$0.isClosed && $0.transactionStatus == .idle && !$0.needsReset }
    }

    /// How long the connection has gone without an operation: since its last one ended, or since it signed in.
    var quietTime: Duration { state.withLock { $0.quietSince }.duration(to: .now) }

    /// Whether the server still answers, asked without SQL: a Sync, which a server waiting for its next request answers
    /// with ReadyForQuery alone. False, with the connection closed, when it can't be used, when the server had ended it
    /// (its FATAL or the end of the connection comes back instead, even when the reader hadn't got to them yet), or when
    /// no answer comes within `limit`. Nothing else is sent, so a caller whose connection didn't answer has sent nothing.
    func answers(within limit: Duration) async -> Bool {
        let outcome: SyncOutcome
        do {
            outcome = try await exclusive {
                try await self.send(PGFrontend.sync)
                return try await withThrowingTaskGroup(of: SyncOutcome.self) { group in
                    group.addTask {
                        while true {
                            switch try await self.message() {
                            case .readyForQuery(let status):
                                self.state.withLock { $0.transactionStatus = status }
                                return .answered
                            case .errorResponse:
                                return .refused
                            default:
                                continue
                            }
                        }
                    }
                    group.addTask {
                        // Cancelled, it gives up at once, so the reader below is let go of in any case.
                        try? await Task.sleep(for: limit)
                        return .silent
                    }
                    let first = try await group.next() ?? .silent
                    if first == .silent {
                        // The reader can't be cancelled; failing the connection ends its wait.
                        self.fail(.connection(message: "\(self.place) didn’t answer within \(limit.wholeSecondsText), so the connection was closed."))
                    }
                    group.cancelAll()
                    return first
                }
            }
        } catch {
            outcome = .refused
        }
        guard outcome == .answered else {
            closeNow()
            return false
        }
        return true
    }

    /// How a Sync sent on its own came back.
    private enum SyncOutcome: Sendable {
        case answered
        /// An error came instead: the server's FATAL as it ended the connection.
        case refused
        case silent
    }

    func execute(_ sql: String, parameters: [String?], options: PGExecuteOptions) async throws -> [PGResult] {
        try Self.check(sql, parameters: parameters)
        return try await exclusive {
            var results: [PGResult]
            if let timeout = options.timeout {
                results = try await self.withStatementTimeout(timeout) {
                    try await self.run(sql, parameters: parameters, maxRows: options.maxRows)
                }
            } else {
                results = try await self.run(sql, parameters: parameters, maxRows: options.maxRows)
            }
            await self.nameTypes(in: &results)
            return results
        }
    }

    func stream(_ sql: String, parameters: [String?], batchSize: Int, columns: @Sendable ([PGColumn]) async throws -> Void,
                rows: @Sendable ([PGRow]) async throws -> Void) async throws -> String {
        try Self.check(sql, parameters: parameters)
        let size = Int32(clamping: max(batchSize, 1))
        return try await exclusive {
            try await self.send(PGFrontend.parse(statement: "", sql: sql) + PGFrontend.bind(portal: "", statement: "", parameters: parameters)
                + PGFrontend.describePortal("") + PGFrontend.flush)
            var described: [PGColumn]?
            while described == nil {
                switch try await self.message() {
                case .parseComplete, .bindComplete: continue
                case .rowDescription(let columns): described = columns
                case .noData: described = []
                case .errorResponse(let notice): throw try await self.syncAndDrain(throwing: PGError(notice))
                case let message: throw self.violation(message, while: "describing a query")
                }
            }
            let missing = self.typeNames.missing(in: described ?? [], database: self.database)
            if !missing.isEmpty {
                try await self.lookUpTypeNamesInPipeline(missing)
            }
            let named = self.typeNames.named(described ?? [], database: self.database)
            do {
                try await columns(named)
            } catch {
                throw try await self.syncAndDrain(throwing: error)
            }
            try await self.send(PGFrontend.execute(portal: "", maxRows: size) + PGFrontend.flush)
            var batch: [PGRow] = []
            var tag = ""
            var total = 0
            reading: while true {
                switch try await self.message() {
                case .dataRow(let row):
                    batch.append(row)
                    total += 1
                case .portalSuspended:
                    // The next batch is on its way while this one is handed over.
                    try await self.send(PGFrontend.execute(portal: "", maxRows: size) + PGFrontend.flush)
                    let delivered = batch
                    batch = []
                    do {
                        try await rows(delivered)
                    } catch {
                        throw try await self.syncAndDrain(throwing: error)
                    }
                case .commandComplete(let completed):
                    tag = completed
                    break reading
                case .emptyQueryResponse:
                    break reading
                case .errorResponse(let notice):
                    throw try await self.syncAndDrain(throwing: PGError(notice))
                case let message:
                    throw self.violation(message, while: "streaming rows")
                }
            }
            if !batch.isEmpty {
                do {
                    try await rows(batch)
                } catch {
                    throw try await self.syncAndDrain(throwing: error)
                }
            }
            if let failure = try await self.syncAndDrain(failure: nil) { throw failure }
            // A SELECT's tag counts only the last Execute's rows.
            if tag.hasPrefix("SELECT ") { tag = "SELECT \(total)" }
            return tag
        }
    }

    func copyOut(_ sql: String, chunk: @Sendable (Data) async throws -> Void) async throws -> String {
        try Self.check(sql)
        return try await exclusive {
            try await self.send(PGFrontend.query(sql))
            var tag = ""
            var failure: (any Error)?
            var pending = Data()
            var isCopying = false
            func deliver() async {
                guard !pending.isEmpty, failure == nil else {
                    pending.removeAll()
                    return
                }
                let data = pending
                pending = Data()
                do {
                    try await chunk(data)
                } catch {
                    // The server goes on sending until it's told to stop.
                    failure = error
                    self.requestCancel()
                }
            }
            while true {
                switch try await self.message() {
                case .copyOutResponse:
                    isCopying = true
                case .copyData(let data):
                    pending.append(contentsOf: data)
                    if pending.count >= Self.copyChunk || !self.inbox.hasMessage { await deliver() }
                case .copyDone:
                    await deliver()
                case .commandComplete(let completed):
                    if isCopying { tag = completed }
                case .errorResponse(let notice):
                    failure = failure ?? PGError(notice)
                case .copyInResponse:
                    try await self.send(PGFrontend.copyFail("PuggleDB expected COPY … TO STDOUT here."))
                    failure = failure ?? Self.notCopy(sql, expected: "TO STDOUT")
                case .rowDescription, .dataRow, .emptyQueryResponse:
                    failure = failure ?? Self.notCopy(sql, expected: "TO STDOUT")
                case .readyForQuery(let status):
                    self.state.withLock { $0.transactionStatus = status }
                    if let failure { throw self.cancelled(failure) }
                    if !isCopying { throw Self.notCopy(sql, expected: "TO STDOUT") }
                    return tag
                case .copyBothResponse:
                    throw self.violation(.copyBothResponse, while: "copying out")
                case let message:
                    throw self.violation(message, while: "copying out")
                }
            }
        }
    }

    func copyIn(_ sql: String, next: @Sendable () async throws -> Data?) async throws -> String {
        try Self.check(sql)
        return try await exclusive {
            try await self.send(PGFrontend.query(sql))
            var failure: (any Error)?
            var copying = false
            waiting: while true {
                switch try await self.message() {
                case .copyInResponse:
                    copying = true
                    break waiting
                case .errorResponse(let notice):
                    failure = PGError(notice)
                case .copyOutResponse, .copyData, .copyDone, .rowDescription, .dataRow, .commandComplete, .emptyQueryResponse:
                    failure = failure ?? Self.notCopy(sql, expected: "FROM STDIN")
                case .readyForQuery(let status):
                    self.state.withLock { $0.transactionStatus = status }
                    throw failure ?? Self.notCopy(sql, expected: "FROM STDIN")
                case let message:
                    throw self.violation(message, while: "starting a copy")
                }
            }
            if copying {
                sending: while true {
                    if let early = self.inbox.poll() {
                        // The server refused the data (or was cancelled) and stopped the copy.
                        if case .errorResponse(let notice) = early { failure = PGError(notice) }
                        break sending
                    }
                    let data: Data?
                    do {
                        data = try await next()
                    } catch {
                        failure = error
                        try await self.send(PGFrontend.copyFail("PuggleDB stopped the copy: \(error.localizedDescription)"))
                        break sending
                    }
                    guard let data else {
                        try await self.send(PGFrontend.copyDone)
                        break sending
                    }
                    var offset = data.startIndex
                    while offset < data.endIndex {
                        let end = data.index(offset, offsetBy: Self.copyChunk, limitedBy: data.endIndex) ?? data.endIndex
                        try await self.send(PGFrontend.copyData(data[offset..<end]))
                        offset = end
                    }
                }
            }
            var tag = ""
            while true {
                switch try await self.message() {
                case .commandComplete(let completed): tag = completed
                case .errorResponse(let notice): failure = failure ?? PGError(notice)
                case .readyForQuery(let status):
                    self.state.withLock { $0.transactionStatus = status }
                    if let failure { throw self.cancelled(failure) }
                    return tag
                case let message:
                    throw self.violation(message, while: "finishing a copy")
                }
            }
        }
    }

    func cancel() async {
        await requestCancel()?.value
    }

    func setNoticeHandler(_ handler: (@Sendable (PGNotice) -> Void)?) async {
        state.withLock { $0.noticeHandler = handler }
    }

    func setNotificationHandler(_ handler: (@Sendable (PGNotification) -> Void)?) async {
        state.withLock { $0.notificationHandler = handler }
    }

    /// Says goodbye (Terminate) when the connection is idle, then closes it. Operations still running fail.
    func close() async {
        let wasOpen = state.withLock { state -> Bool in
            defer { state.isClosed = true }
            return !state.isClosed && state.failure == nil && state.running == nil
        }
        if wasOpen { try? await stream.send(PGFrontend.terminate) }
        closeNow()
    }

    func closeAndWaitForServer() async {
        await close(waitingUpTo: Self.serverEndGrace)
    }

    /// Says goodbye (Terminate) when the connection is idle, then waits up to `limit` for the server to end the
    /// connection, which it does once the process that served it is gone (an idle connection's reader takes nothing
    /// more but the end); then closes it.
    func close(waitingUpTo limit: Duration) async {
        let wasOpen = state.withLock { state -> Bool in
            defer { state.isClosed = true }
            return !state.isClosed && state.failure == nil && state.running == nil
        }
        if wasOpen, (try? await stream.send(PGFrontend.terminate)) != nil {
            let inbox = inbox, stream = stream
            await withTaskGroup(of: Void.self) { group in
                group.addTask { while (try? await inbox.next()) != nil {} }
                group.addTask {
                    try? await Task.sleep(for: limit)
                    stream.close()
                }
                await group.next()
                group.cancelAll()
            }
        }
        closeNow()
    }

    /// Closes at once, without a Terminate.
    func closeNow() {
        state.withLock { $0.isClosed = true }
        stream.close()
    }

    // MARK: Operations

    /// Runs `body` when it's this caller's turn, with cancellation sending a CancelRequest. The turn ends only once a
    /// cancel request sent for it has reached the server: one still on its way could stop the next statement, while
    /// one that arrives between statements is dropped.
    private func exclusive<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        try await turns.acquire()
        defer { turns.release() }
        let place = place
        let started = state.withLock { state -> Result<Int, DatabaseError> in
            if let failure = state.failure { return .failure(failure) }
            if state.isClosed { return .failure(.connection(message: "The connection to \(place) was closed.")) }
            state.operations += 1
            state.running = state.operations
            state.cancelling = nil
            return .success(state.operations)
        }
        let number = try started.get()
        let outcome: Result<T, any Error>
        do {
            outcome = .success(try await withTaskCancellationHandler {
                do {
                    try await restorePendingStatementTimeout()
                    return try await body()
                } catch {
                    throw cancelled(error)
                }
            } onCancel: {
                self.requestCancel(operation: number)
            })
        } catch {
            outcome = .failure(error)
        }
        let cancelling = state.withLock { state -> Task<Void, Never>? in
            defer { state.cancelling = nil }
            return state.cancelling
        }
        await cancelling?.value
        state.withLock { state in
            state.running = nil
            state.quietSince = .now
        }
        return try outcome.get()
    }

    /// Asks the server to stop the running operation, once; if it hasn't finished `cancelGrace` later, the
    /// connection is closed. Returns the request on its way, or nil when nothing is running.
    @discardableResult
    private func requestCancel(operation: Int? = nil) -> Task<Void, Never>? {
        let sendCancel = sendCancel
        let (target, request) = state.withLock { state -> (Int?, Task<Void, Never>?) in
            guard let running = state.running, operation == nil || operation == running else { return (nil, nil) }
            if let existing = state.cancelling { return (nil, existing) }
            let request = Task { await sendCancel() }
            state.cancelling = request
            return (running, request)
        }
        guard let target else { return request }
        Task { [weak self] in
            try? await Task.sleep(for: Self.cancelGrace)
            guard let self, self.state.withLock({ $0.running == target }) else { return }
            self.fail(.connection(message: "\(self.place) didn’t stop the statement when asked, so the connection was closed."))
        }
        return request
    }

    /// A failure while the task was cancelled reads as the cancel.
    private func cancelled(_ error: any Error) -> any Error {
        guard Task.isCancelled else { return error }
        if let pgError = error as? PGError, pgError.code != "57014" { return error }
        return CancellationError()
    }

    private func send(_ bytes: [UInt8]) async throws {
        do {
            try await stream.send(bytes)
        } catch {
            throw fail((error as? DatabaseError) ?? .connection(message: "The connection to \(place) failed: \(error.localizedDescription)"))
        }
    }

    private func message() async throws -> PGBackendMessage {
        try await inbox.next()
    }

    /// Marks the connection as broken and closes it.
    @discardableResult
    private func fail(_ error: DatabaseError) -> DatabaseError {
        let failure = state.withLock { state -> DatabaseError in
            if state.failure == nil { state.failure = error }
            return state.failure ?? error
        }
        stream.close()
        inbox.fail(failure)
        return failure
    }

    /// The server sent something out of place: the connection can't be trusted to be in step any more.
    private func violation(_ message: PGBackendMessage, while doing: String) -> DatabaseError {
        fail(.connection(message: "\(place) sent \(message.name) while \(doing), which PuggleDB didn’t expect, so the connection was closed."))
    }

    /// Ends an extended-query pipeline: Sync, then everything up to ReadyForQuery. Returns `failure`, or the server's
    /// error when there was one.
    private func syncAndDrain(failure: (any Error)?) async throws -> (any Error)? {
        try await send(PGFrontend.sync)
        var failure = failure
        while true {
            switch try await message() {
            case .readyForQuery(let status):
                state.withLock { $0.transactionStatus = status }
                return failure
            case .errorResponse(let notice):
                failure = failure ?? PGError(notice)
            default:
                continue
            }
        }
    }

    private func syncAndDrain(throwing failure: any Error) async throws -> any Error {
        try await syncAndDrain(failure: failure) ?? failure
    }

    /// One statement or script: the simple query protocol for SQL alone, the extended one for parameters or a row
    /// limit. A row limit on a script (which the extended protocol can't take) falls back to the simple protocol and
    /// keeps the first rows of each result.
    private func run(_ sql: String, parameters: [String?], maxRows: Int?) async throws -> [PGResult] {
        guard !parameters.isEmpty || maxRows != nil else { return try await simpleQuery(sql) }
        do {
            return try await extendedQuery(sql, parameters: parameters, maxRows: maxRows)
        } catch let error as PGError where parameters.isEmpty && error.code == "42601" && error.notice.position == nil {
            // "cannot insert multiple commands into a prepared statement"
            return try await simpleQuery(sql, maxRows: maxRows)
        }
    }

    private func simpleQuery(_ sql: String, maxRows: Int? = nil) async throws -> [PGResult] {
        let clock = ContinuousClock()
        var mark = clock.now
        try await send(PGFrontend.query(sql))
        var results: [PGResult] = []
        var columns: [PGColumn] = []
        var rows: [PGRow] = []
        var failure: PGError?
        var copyingOut = false
        while true {
            switch try await message() {
            case .rowDescription(let described):
                columns = described
                rows = []
            case .dataRow(let row):
                if maxRows.map({ rows.count < $0 }) ?? true { rows.append(row) }
            case .commandComplete(let tag):
                results.append(PGResult(columns: columns, rows: rows, commandTag: tag, elapsed: mark.duration(to: clock.now)))
                mark = clock.now
                columns = []
                rows = []
                copyingOut = false
            case .emptyQueryResponse:
                mark = clock.now
            case .errorResponse(let notice):
                failure = PGError(notice)
            case .copyOutResponse:
                // A COPY … TO STDOUT run as a statement: its lines become rows of one column.
                copyingOut = true
                columns = [PGColumn(name: "COPY", typeOID: PGTypeOID.text, typeName: "text")]
                rows = []
            case .copyData(let data) where copyingOut:
                if maxRows.map({ rows.count < $0 }) ?? true {
                    var line = data[...]
                    if line.last == UInt8(ascii: "\n") { line = line.dropLast() }
                    rows.append([String(decoding: line, as: UTF8.self)])
                }
            case .copyDone where copyingOut:
                continue
            case .copyInResponse:
                try await send(PGFrontend.copyFail("COPY … FROM STDIN needs data, which PuggleDB sends with its own copy, not as a statement."))
            case .readyForQuery(let status):
                state.withLock { $0.transactionStatus = status }
                if let failure { throw failure }
                return results
            case let message:
                throw violation(message, while: "running a query")
            }
        }
    }

    private func extendedQuery(_ sql: String, parameters: [String?], maxRows: Int?) async throws -> [PGResult] {
        let clock = ContinuousClock()
        let start = clock.now
        var batch = PGFrontend.parse(statement: "", sql: sql) + PGFrontend.bind(portal: "", statement: "", parameters: parameters)
            + PGFrontend.describePortal("") + PGFrontend.execute(portal: "", maxRows: Int32(clamping: max(maxRows ?? 0, 0)))
        if maxRows != nil { batch += PGFrontend.closePortal("") }
        batch += PGFrontend.sync
        try await send(batch)
        var results: [PGResult] = []
        var columns: [PGColumn] = []
        var rows: [PGRow] = []
        var failure: PGError?
        while true {
            switch try await message() {
            case .parseComplete, .bindComplete, .closeComplete, .noData:
                continue
            case .rowDescription(let described):
                columns = described
            case .dataRow(let row):
                rows.append(row)
            case .commandComplete(let tag):
                results.append(PGResult(columns: columns, rows: rows, commandTag: tag, elapsed: start.duration(to: clock.now)))
            case .portalSuspended:
                // More rows than the limit: the rest aren't fetched, and there's no tag to tell how many.
                results.append(PGResult(columns: columns, rows: rows, commandTag: "", elapsed: start.duration(to: clock.now)))
            case .emptyQueryResponse:
                continue
            case .errorResponse(let notice):
                failure = PGError(notice)
            case .copyInResponse:
                try await send(PGFrontend.copyFail("COPY … FROM STDIN needs data, which PuggleDB sends with its own copy, not as a statement."))
            case .copyOutResponse, .copyData, .copyDone:
                continue
            case .readyForQuery(let status):
                state.withLock { $0.transactionStatus = status }
                if let failure { throw failure }
                return results
            case let message:
                throw violation(message, while: "running a query")
            }
        }
    }

    /// Runs `body` with `statement_timeout` set to `timeout`, then puts the previous value back. In a transaction
    /// that failed, the transaction's end undoes the change instead.
    private func withStatementTimeout<T>(_ timeout: Duration, _ body: () async throws -> T) async throws -> T {
        let milliseconds = max(1, Int((timeout.inSeconds * 1_000).rounded(.up)))
        let set = try await simpleQuery(
            "SELECT pg_catalog.current_setting('statement_timeout'), pg_catalog.set_config('statement_timeout', '\(milliseconds)ms', false)"
        )
        let previous = set.last?.rows.first?.first.flatMap { $0 } ?? "0"
        func restore() async {
            guard state.withLock({ $0.transactionStatus != .failed && $0.failure == nil }) else { return }
            // The short timeout is still in force while it's put back, so on a busy server it can cancel the restore
            // itself: that's tried again, and failing that, done before the connection's next statement.
            for attempt in 1...3 {
                do {
                    _ = try await simpleQuery("SELECT pg_catalog.set_config('statement_timeout', \(Self.literal(previous)), false)")
                    return
                } catch let error as PGError where error.code == "57014" && attempt < 3 {
                    continue
                } catch {
                    break
                }
            }
            state.withLock {
                $0.needsReset = true
                $0.pendingStatementTimeout = previous
            }
        }
        do {
            let value = try await body()
            await restore()
            return value
        } catch {
            await restore()
            throw error
        }
    }

    /// Puts back a `statement_timeout` that couldn't be put back after the statement it was changed for, before the
    /// next statement runs; once it's back, the pool may lend the connection again.
    private func restorePendingStatementTimeout() async throws {
        guard let previous = state.withLock({ $0.transactionStatus != .failed && $0.failure == nil ? $0.pendingStatementTimeout : nil }) else { return }
        _ = try await simpleQuery("SELECT pg_catalog.set_config('statement_timeout', \(Self.literal(previous)), false)")
        state.withLock {
            $0.pendingStatementTimeout = nil
            $0.needsReset = false
        }
    }

    // MARK: Type names

    /// Fills in the results' type names, looking up on this connection the ones the session doesn't know yet in its
    /// database. Inside a transaction the lookup runs in a savepoint of its own, so even a lookup that fails (a very
    /// short statement_timeout) leaves the caller's transaction as it was; in a failed transaction it's left out.
    private func nameTypes(in results: inout [PGResult]) async {
        let missing = typeNames.missing(in: results.flatMap(\.columns), database: database)
        let status = state.withLock { $0.transactionStatus }
        if !missing.isEmpty, !Task.isCancelled, status != .failed {
            let lookup = PGTypeNames.lookupSQL(missing)
            let savepoint = "puggledb_type_names"
            do {
                let found: [PGResult]
                if status == .inTransaction {
                    found = try await simpleQuery("SAVEPOINT \(savepoint); \(lookup); RELEASE SAVEPOINT \(savepoint)")
                } else {
                    found = try await simpleQuery(lookup)
                }
                if let rows = found.first(where: { $0.columns.count == 3 })?.rows { typeNames.store(PGTypeNames.entries(rows), database: database) }
            } catch is PGError where status == .inTransaction {
                _ = try? await simpleQuery("ROLLBACK TO SAVEPOINT \(savepoint); RELEASE SAVEPOINT \(savepoint)")
            } catch {}
        }
        for index in results.indices where !results[index].columns.isEmpty {
            results[index].columns = typeNames.named(results[index].columns, database: database)
        }
    }

    /// The lookup in the middle of a pipeline, with a statement and portal of its own so the open portal stays.
    private func lookUpTypeNamesInPipeline(_ keys: [PGTypeNames.Key]) async throws {
        let name = "puggledb_type_names"
        try await send(PGFrontend.parse(statement: name, sql: PGTypeNames.lookupSQL(keys)) + PGFrontend.bind(portal: name, statement: name, parameters: [])
            + PGFrontend.execute(portal: name, maxRows: 0) + PGFrontend.closePortal(name) + PGFrontend.closeStatement(name) + PGFrontend.flush)
        var rows: [PGRow] = []
        var closed = 0
        while closed < 2 {
            switch try await message() {
            case .parseComplete, .bindComplete, .commandComplete: continue
            case .dataRow(let row): rows.append(row)
            case .closeComplete: closed += 1
            case .errorResponse(let notice): throw try await syncAndDrain(throwing: PGError(notice))
            case let message: throw violation(message, while: "naming types")
            }
        }
        typeNames.store(PGTypeNames.entries(rows), database: database)
    }

    // MARK: Runs handed over as they arrive

    /// What `streamRun` hands over, in the order the server sends it.
    enum RunPart: Sendable {
        /// A result set begins, with its columns as the server describes them: types by OID, their names not looked up.
        case columns([PGColumn])
        /// More rows of the current result set.
        case rows([PGRow])
        /// A statement ended, with its command tag ("SELECT 3", "INSERT 0 1", "CREATE TABLE").
        case completed(String)
        /// The server refused a statement; nothing after it runs.
        case error(PGNotice)
        /// The run's time limit ran out and the server stopped the statement, with what it said.
        case timedOut(PGNotice)
    }

    /// Runs SQL and hands over what the server sends as it arrives, rows a batch at a time (up to `batchSize`, or
    /// whatever has come when the next row would wait): the simple query protocol for SQL alone (a script runs whole),
    /// the extended one for parameters (`$1`, sent as text). Nothing else is sent: no type lookups, no settings, so it
    /// suits servers that speak the protocol but lack PostgreSQL's newer SQL.
    ///
    /// When `timeout` passes first, the server is asked to cancel, and the error that stops the statement comes as
    /// `.timedOut`. A throw from `part` stops the run too: the server is asked to cancel, the rest is read without being
    /// handed over, and the throw comes back once the connection is ready again. Cancelling the task cancels on the
    /// server, as every operation does. Returns the transaction status the run left.
    func streamRun(_ sql: String, parameters: [String?], batchSize: Int, timeout: Duration? = nil,
                   part: (RunPart) async throws -> Void) async throws -> PGTransactionStatus {
        try Self.check(sql, parameters: parameters)
        let size = max(batchSize, 1)
        return try await exclusive {
            let expired = LockedValue(false)
            let operation = self.state.withLock { $0.running }
            let timer = timeout.map { limit in
                Task { [weak self] in
                    try? await Task.sleep(for: limit)
                    guard !Task.isCancelled, let self else { return }
                    expired.set(true)
                    self.requestCancel(operation: operation)
                }
            }
            defer { timer?.cancel() }
            if parameters.isEmpty {
                try await self.send(PGFrontend.query(sql))
            } else {
                try await self.send(PGFrontend.parse(statement: "", sql: sql) + PGFrontend.bind(portal: "", statement: "", parameters: parameters)
                    + PGFrontend.describePortal("") + PGFrontend.execute(portal: "", maxRows: 0) + PGFrontend.sync)
            }
            var failure: (any Error)?
            var batch: [PGRow] = []
            func deliver(_ value: RunPart) async {
                guard failure == nil else { return }
                do {
                    try await part(value)
                } catch {
                    // The server goes on until it's told to stop.
                    failure = error
                    self.requestCancel()
                }
            }
            func flush() async {
                guard !batch.isEmpty else { return }
                let rows = batch
                batch = []
                await deliver(.rows(rows))
            }
            while true {
                switch try await self.message() {
                case .parseComplete, .bindComplete, .noData, .closeComplete, .portalSuspended, .emptyQueryResponse:
                    continue
                case .rowDescription(let columns):
                    await flush()
                    await deliver(.columns(columns))
                case .dataRow(let row):
                    guard failure == nil else { continue }
                    batch.append(row)
                    if batch.count >= size || !self.inbox.hasMessage { await flush() }
                case .commandComplete(let tag):
                    await flush()
                    await deliver(.completed(tag))
                case .errorResponse(let notice):
                    await flush()
                    await deliver(expired.value && notice.code == "57014" ? .timedOut(notice) : .error(notice))
                case .copyInResponse:
                    try await self.send(PGFrontend.copyFail("COPY … FROM STDIN needs data, which PuggleDB doesn’t send with a statement."))
                case .copyOutResponse, .copyData, .copyDone:
                    continue
                case .readyForQuery(let status):
                    self.state.withLock { $0.transactionStatus = status }
                    if let failure { throw failure }
                    return status
                case let message:
                    throw self.violation(message, while: "running a query")
                }
            }
        }
    }

    // MARK: Helpers

    /// Refuses SQL the server can't receive.
    private static func check(_ sql: String, parameters: [String?] = []) throws {
        if sql.utf8.contains(0) {
            throw DatabaseError.invalidWrite(message: "The statement holds a NUL character, which PostgreSQL can’t receive. Remove it and try again.")
        }
        if parameters.count > Int(UInt16.max) {
            throw DatabaseError.invalidWrite(message: "A statement takes at most \(UInt16.max) parameters, and this one has \(parameters.count).")
        }
    }

    private static func notCopy(_ sql: String, expected: String) -> DatabaseError {
        .invalidWrite(message: "This statement isn’t a COPY … \(expected), which this copy needs.")
    }

    /// A string literal, quotes doubled.
    static func literal(_ text: String) -> String {
        "'" + ScalarText.doubling("'", in: text) + "'"
    }

    /// The server's version: `server_version_num`, and the text it reported. A server that won't say its number gets
    /// one read from the text.
    func serverVersion() async throws -> PGServerVersion {
        let text = state.withLock { $0.parameters["server_version"] } ?? ""
        let result: PGResult?
        do {
            result = try await execute("SHOW server_version_num", parameters: [], options: PGExecuteOptions()).last
        } catch is PGError {
            result = nil
        }
        let number = result?.rows.first?.first.flatMap { $0 }.flatMap { Int($0) } ?? PGServerVersion.number(fromText: text)
        return PGServerVersion(number: number, text: text)
    }
}

extension PGServerVersion {
    /// `server_version_num` from the version text: "16.4 (Debian…)" is 160004, "9.6.24" 90624, "18beta1" 180000.
    static func number(fromText text: String) -> Int {
        let numeric = text.prefix { $0.isNumber || $0 == "." }
        let parts = numeric.split(separator: ".").compactMap { Int($0) }
        guard let major = parts.first else { return 0 }
        if major >= 10 { return major * 10_000 + (parts.count > 1 ? parts[1] : 0) }
        return major * 10_000 + (parts.count > 1 ? parts[1] * 100 : 0) + (parts.count > 2 ? parts[2] : 0)
    }
}
