import Foundation

/// One run on a connection, read as its stream is iterated: the request goes out on the first `next()`, and each later
/// call reads tokens until it has an event to return, so nothing is read ahead of the consumer. Rows come in batches:
/// up to `batchRows` at once, and whatever has arrived when the next token would wait for the network.
///
/// `@unchecked Sendable`: its stream calls `next()` one call at a time; the operation’s number, which a cancellation
/// handler reads from another thread, is behind a lock.
final class TDSRunOperation: @unchecked Sendable {
    /// Rows per batch at most, and roughly how much text a batch holds before it’s handed over.
    static let batchRows = 1_000
    static let batchWeight = 1 << 20
    /// The most a CLR value (geography, geometry) keeps when values are cut, so its text can still be written.
    static let clrValueLimit = 1 << 20

    enum Request: Sendable {
        case batch(String)
        case executeSQL(String, [RelationalParameter])
        case procedure(String, [SQLServerParameter])
        /// PuggleDB’s own SQL, never refused on a read-only connection; `reset` resets the session first.
        case `internal`(String, reset: Bool)
    }

    private let connection: TDSClientConnection
    private let request: Request
    private let options: RelationalExecuteOptions
    private let identity = LockedValue<Int?>(nil)
    private var started = false
    private var finished = false
    private var holdsTurn = false
    /// The request started going out: a failure from here on leaves the connection out of step.
    private var requestStarted = false
    private var number = 0
    private var events: [RelationalEvent] = []
    private var head = 0
    // The current result set.
    private var columns: [TDSColumn]?
    private var limits: [Int?] = []
    private var rowsInResult = 0
    private var rows: [RelationalRow] = []
    private var truncated: Set<RelationalCellIndex> = []
    private var weight = 0
    private var warnedUnreadable = false
    private var errorSinceDone = false
    private var outputParameters: [String: String?] = [:]
    private var returnStatus: Int32?

    /// Hears each result set’s columns as TDS describes them, for the client’s own runs.
    private let onColumns: (@Sendable ([TDSColumn]) -> Void)?

    init(connection: TDSClientConnection, request: Request, options: RelationalExecuteOptions, onColumns: (@Sendable ([TDSColumn]) -> Void)? = nil) {
        self.connection = connection
        self.request = request
        self.options = options
        self.onColumns = onColumns
    }

    deinit {
        guard holdsTurn, !finished else { return }
        // The stream was dropped before the response ended: the rest is read (and the server stopped) without it.
        let connection = connection, number = number
        Task { await connection.abandon(operation: number) }
    }

    // MARK: Iterating

    func next() async throws -> RelationalEvent? {
        if let event = take() { return event }
        guard !finished else { return nil }
        let identity = identity, connection = connection
        return try await withTaskCancellationHandler {
            try await produce()
        } onCancel: {
            if let number = identity.value { connection.requestAttention(operation: number, reason: .cancel) }
        }
    }

    private func take() -> RelationalEvent? {
        guard head < events.count else {
            if head > 0 {
                events.removeAll(keepingCapacity: true)
                head = 0
            }
            return nil
        }
        defer { head += 1 }
        return events[head]
    }

    private func produce() async throws -> RelationalEvent? {
        do {
            if !started {
                started = true
                try await start()
            }
            while true {
                if stopping() {
                    // Asked to stop: nothing more is handed over, and the rest of the response (with the attention's
                    // acknowledgement) is read in this same call, which then throws. An event returned now would let a
                    // cancelled consumer's next call end the stream as if the run had finished.
                    events.removeAll(keepingCapacity: true)
                    head = 0
                    rows = []
                    truncated = []
                    weight = 0
                } else if head < events.count {
                    break
                }
                guard try await step() else { break }
            }
        } catch {
            throw finish(throwing: error)
        }
        if !stopping(), let event = take() { return event }
        try finishNormally()
        return nil
    }

    /// Whether the run was asked to stop: its consumer’s task was cancelled (the attention is asked for here too, in
    /// case the cancellation handler ran before the request went out), `cancel()` was called, or its time ran out.
    private func stopping() -> Bool {
        guard holdsTurn else { return false }
        if Task.isCancelled { connection.requestAttention(operation: number, reason: .cancel) }
        return connection.isStopping(number)
    }

    // MARK: Starting

    private func start() async throws {
        let payload: [UInt8]
        let type: TDSPacketType
        var status: TDSPacketStatus = []
        // Refusals and values that can't be sent stop the run before anything goes out.
        switch request {
        case .batch(let sql), .executeSQL(let sql, _):
            try Self.check(sql)
            if let refusal = connection.refusal(for: sql) { throw DatabaseError.invalidWrite(message: refusal) }
        case .procedure(let name, let parameters):
            if let refusal = connection.refusal(forProcedure: name, parameters: parameters) { throw DatabaseError.invalidWrite(message: refusal) }
        case .internal(let sql, _):
            try Self.check(sql)
        }
        try await connection.turns.acquire()
        holdsTurn = true
        number = try connection.beginOperation()
        identity.set(number)
        let descriptor = connection.transactionDescriptor
        let collation = connection.collation
        switch request {
        case .batch(let sql):
            payload = TDSRequests.sqlBatch(sql, transaction: descriptor)
            type = .sqlBatch
        case .internal(let sql, let reset):
            payload = TDSRequests.sqlBatch(sql, transaction: descriptor)
            type = .sqlBatch
            if reset { status = .resetConnection }
        case .executeSQL(let sql, let parameters):
            let values = try parameters.enumerated().map { try connection.rpcParameter($1, position: $0) }
            payload = try TDSRequests.executeSQL(sql, parameters: values, collation: collation, transaction: descriptor)
            type = .rpc
        case .procedure(let name, let parameters):
            payload = TDSRequests.rpc(procedure: .name(name), parameters: try parameters.map(connection.rpcParameter), transaction: descriptor)
            type = .rpc
        }
        try Task.checkCancellation()
        connection.reader.beginMessage()
        requestStarted = true
        try await connection.sendRequest(type, payload: payload, firstStatus: status, operation: number)
        if let limit = options.timeout ?? connection.commandTimeout {
            connection.startTimer(limit, operation: number)
        }
        if Task.isCancelled { connection.requestAttention(operation: number, reason: .cancel) }
    }

    /// Refuses SQL the server can’t receive.
    private static func check(_ sql: String) throws {
        if sql.unicodeScalars.contains("\0") {
            throw DatabaseError.invalidWrite(message: "The SQL holds a NUL character, which SQL Server can’t receive. Remove it and try again.")
        }
    }

    // MARK: Reading

    /// Reads one token (or hands over the rows gathered so far); false once the response, and an attention’s
    /// acknowledgement, have been read.
    private func step() async throws -> Bool {
        let reader = connection.reader
        if !rows.isEmpty, reader.bufferedCount == 0, !connection.hasPacketWaiting {
            flushRows()
            return true
        }
        if reader.isMessageComplete {
            if connection.awaitsAcknowledgement(number) {
                // The acknowledgement comes in a response of its own.
                reader.beginMessage()
                return true
            }
            flushRows()
            return false
        }
        let mode: TDSTokenReader.RowMode = stopping() || (options.maxRows.map { rowsInResult >= $0 } ?? false) ? .skip : .keep(limits)
        guard let token = try await reader.nextToken(rows: mode) else { return true }
        // Read again now: the run may have been stopped while the token was on its way.
        handle(token, stopping: stopping())
        return true
    }

    private func handle(_ token: TDSToken, stopping: Bool) {
        switch token {
        case .columnMetadata(let described):
            flushRows()
            closeResultSet(count: nil, summary: "")
            columns = described
            onColumns?(described)
            limits = described.map { limit(for: $0.type) }
            rowsInResult = 0
            warnedUnreadable = false
            if !stopping {
                events.append(.columns(described.map { RelationalColumn(name: $0.name, type: $0.type.columnType) }))
            }
        case .row(let values):
            rowsInResult += 1
            guard !stopping else { return }
            appendRow(values)
            if rows.count >= Self.batchRows || weight >= Self.batchWeight { flushRows() }
        case .skippedRow:
            rowsInResult += 1
        case .done(let done):
            handle(done, stopping: stopping)
        case .message(let message):
            let relational = message.relationalMessage
            connection.deliver(relational)
            if message.level >= 20 { connection.noteFatal(message) }
            guard !stopping else { return }
            flushRows()
            events.append(.message(relational))
            if relational.isError {
                errorSinceDone = true
                if message.number == 3930, let event = connection.markTransactionFailed() { events.append(event) }
            }
        case .environment(let change):
            let changes = connection.apply(change)
            if !stopping {
                flushRows()
                events += changes
            }
        case .returnStatus(let status):
            returnStatus = status
        case .returnValue(let value):
            let text = (try? SQLServerValueCodec.text(of: value.value, type: value.type, limit: nil))?.text
            outputParameters[value.name] = .some(text)
        case .loginAck, .featureAck, .sspi, .fedAuthInfo, .ignored:
            break
        }
    }

    private func handle(_ done: TDSDone, stopping: Bool) {
        flushRows()
        if done.status.contains(.attention) { connection.acknowledgeAttention(number) }
        if columns != nil {
            let count = done.hasCount ? Int(clamping: done.rowCount) : rowsInResult
            connection.count(done, resultRows: count)
            closeResultSet(count: count, summary: done.hasCount ? TDSWireText.affected(count) : "", stopping: stopping)
        } else if done.hasCount, done.command != TDSDone.selectCommand {
            // A SELECT's count without a result set (SELECT @v = …) isn't a count of rows anyone saw.
            connection.count(done, resultRows: nil)
            let count = Int(clamping: done.rowCount)
            if !stopping { events.append(.rowsAffected(count, summary: TDSWireText.affected(count))) }
        }
        if done.status.contains(.error), !errorSinceDone, !done.status.contains(.attention), !stopping {
            let message = RelationalMessage(severity: .error, message: "The server reported an error in the statement without saying what it was.")
            connection.deliver(message)
            events.append(.message(message))
        }
        errorSinceDone = false
        if done.kind == .doneProc {
            let isSQLItself = done.isFinal && { if case .executeSQL = request { return true } else { return false } }()
            if !stopping, !outputParameters.isEmpty { events.append(.outputParameters(outputParameters)) }
            if !stopping, let returnStatus, !isSQLItself { events.append(.returnStatus(Int(returnStatus))) }
            outputParameters = [:]
            returnStatus = nil
        }
    }

    private func closeResultSet(count: Int?, summary: String, stopping: Bool = false) {
        guard columns != nil else { return }
        if !stopping { events.append(.resultEnded(rowCount: count ?? rowsInResult, summary: summary)) }
        columns = nil
        limits = []
    }

    /// How many bytes of a value of `type` to keep when values are cut at `maxValueLength`: the limit for binary,
    /// four bytes a character for text (enough for any encoding), the whole value for fixed-size types.
    private func limit(for type: TDSTypeInfo) -> Int? {
        guard let maxLength = options.maxValueLength else { return nil }
        switch type.type {
        case .bigBinary, .bigVarBinary, .binary, .varBinary, .image: return max(maxLength, 0)
        case .bigChar, .bigVarChar, .char, .varChar, .text, .nChar, .nVarChar, .nText, .xml, .json: return max(maxLength, 0) * 4
        case .udt: return max(maxLength, Self.clrValueLimit)
        default: return nil
        }
    }

    private func appendRow(_ values: [TDSValue]) {
        guard let columns else { return }
        let rowIndex = rows.count
        var row: RelationalRow = []
        row.reserveCapacity(values.count)
        for (index, value) in values.enumerated() where index < columns.count {
            let text: String?
            let isCut: Bool
            do {
                (text, isCut) = try SQLServerValueCodec.text(of: value, type: columns[index].type, limit: options.maxValueLength)
            } catch {
                text = value.bytes.map { TDSWireText.hex($0) }
                isCut = false
                if !warnedUnreadable {
                    warnedUnreadable = true
                    events.append(.message(RelationalMessage(
                        severity: .warning, message: "Some values in column “\(columns[index].name)” couldn’t be read as their type, so they’re shown as bytes: \(error.localizedDescription)"
                    )))
                }
            }
            if isCut { truncated.insert(RelationalCellIndex(row: rowIndex, column: index)) }
            weight += text?.utf8.count ?? 1
            row.append(text)
        }
        rows.append(row)
    }

    private func flushRows() {
        guard !rows.isEmpty else { return }
        events.append(.rows(RelationalRowBatch(rows: rows, truncatedCells: truncated)))
        rows = []
        truncated = []
        weight = 0
    }

    // MARK: Finishing

    private func finishNormally() throws {
        guard !finished else { return }
        finished = true
        let outcome = connection.endOperation(number)
        connection.turns.release()
        holdsTurn = false
        if let attention = outcome.attention { throw attention.error }
        if outcome.aborted { throw CancellationError() }
    }

    /// Ends the operation after `error`, returning what the stream throws: a refusal or a value problem as it is (nothing
    /// went out), the cancel or time limit when the operation was stopping, and otherwise the connection’s failure (a
    /// response read part way leaves the connection out of step, so it’s closed).
    private func finish(throwing error: any Error) -> any Error {
        guard !finished else { return error }
        finished = true
        guard holdsTurn else { return error }
        var thrown = error
        if requestStarted {
            thrown = connection.fail(TDSClientConnection.readFailure(error, place: connection.place))
        }
        let outcome = connection.endOperation(number)
        connection.turns.release()
        holdsTurn = false
        if requestStarted, let attention = outcome.attention { return attention.error }
        return thrown
    }
}
