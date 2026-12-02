import Foundation

// MARK: Following a response

/// Follows one command’s response packet by packet: an OK, an error, a `LOCAL INFILE` request, or a result set
/// (a column count, the column definitions, an EOF without `CLIENT_DEPRECATE_EOF`, the rows, and an EOF or OK that ends
/// them), and another result after any of them while the status says more exist. It reads only what it needs to know
/// where it is, so a stopped operation can drain the rest cheaply.
struct MySQLResponseTracker: Sendable {
    enum Phase: Hashable, Sendable {
        case response
        case columns(remaining: Int)
        case columnsEOF
        case rows
        case finished
    }

    /// What one packet was.
    enum Item: Sendable {
        /// A statement without a result set finished.
        case ok(MySQLOK)
        /// The command failed; the response ends.
        case error(MySQLErrorPacket)
        /// The server asks for a local file (`LOAD DATA LOCAL INFILE`), by the name in the statement.
        case localFile(String)
        /// A result set begins with this many columns.
        case columnCount(Int)
        /// A column definition (nil when it wasn’t read); `isLast` when the rows follow it directly.
        case column(MySQLColumnDefinition?, isLast: Bool)
        /// The EOF after the column definitions.
        case columnsEnded
        case row(MySQLPacket)
        /// The rows ended, with the status and warnings (and with `CLIENT_DEPRECATE_EOF`, the OK that ended them).
        case endOfRows(status: MySQLServerStatus, warnings: UInt16, ok: MySQLOK?)
    }

    private(set) var phase: Phase
    let capabilities: MySQLCapabilities

    init(capabilities: MySQLCapabilities, phase: Phase = .response) {
        self.capabilities = capabilities
        self.phase = phase
    }

    var isFinished: Bool { phase == .finished }

    /// Ends the response without reading more (a command refused before its reply).
    mutating func finish() {
        phase = .finished
    }

    mutating func consume(_ packet: MySQLPacket, readsColumns: Bool) throws(MySQLProtocolError) -> Item {
        switch phase {
        case .finished:
            throw MySQLProtocolError("a packet came after the response ended")
        case .response:
            guard let header = packet.header else { throw MySQLProtocolError("a reply is empty") }
            switch header {
            case 0x00:
                let ok = try MySQLOK(packet.payload, capabilities: capabilities)
                phase = ok.status.contains(.moreResultsExist) ? .response : .finished
                return .ok(ok)
            case 0xFF:
                phase = .finished
                return .error(try MySQLErrorPacket(packet.payload))
            case 0xFB:
                return .localFile(String(decoding: packet.payload.dropFirst(), as: UTF8.self))
            default:
                var reader = MySQLReader(packet.payload)
                let count = try reader.readLength()
                guard count > 0, count <= 65_535 else { throw MySQLProtocolError("a result has \(count) columns") }
                phase = .columns(remaining: Int(count))
                return .columnCount(Int(count))
            }
        case .columns(let remaining):
            if packet.isError {
                phase = .finished
                return .error(try MySQLErrorPacket(packet.payload))
            }
            let column = readsColumns ? try MySQLColumnDefinition(packet: packet.payload) : nil
            if remaining > 1 {
                phase = .columns(remaining: remaining - 1)
                return .column(column, isLast: false)
            }
            phase = capabilities.contains(.deprecateEOF) ? .rows : .columnsEOF
            return .column(column, isLast: phase == .rows)
        case .columnsEOF:
            guard packet.header == 0xFE else { throw MySQLProtocolError("the column definitions didn’t end with EOF") }
            phase = .rows
            return .columnsEnded
        case .rows:
            if packet.isError {
                phase = .finished
                return .error(try MySQLErrorPacket(packet.payload))
            }
            guard packet.isEndOfRows else { return .row(packet) }
            if capabilities.contains(.deprecateEOF) {
                let ok = try MySQLOK(packet.payload, capabilities: capabilities)
                phase = ok.status.contains(.moreResultsExist) ? .response : .finished
                return .endOfRows(status: ok.status, warnings: ok.warnings, ok: ok)
            }
            let eof = try MySQLEOF(packet.payload)
            phase = eof.status.contains(.moreResultsExist) ? .response : .finished
            return .endOfRows(status: eof.status, warnings: eof.warnings, ok: nil)
        }
    }
}

// MARK: Runs

/// One run on a connection, read as its stream is iterated: the request goes out on the first `next()`, and each later
/// call reads packets until it has an event to return, so nothing is read ahead of the consumer. Rows come in batches:
/// up to `batchRows` at once, and whatever has arrived when the next packet would wait for the network.
///
/// A run with parameters is a prepared statement: COM_STMT_PREPARE, COM_STMT_EXECUTE with the values, binary rows, and
/// COM_STMT_CLOSE. After the response, `SHOW WARNINGS` runs when the connection fetches warnings and the statement left
/// some.
///
/// `@unchecked Sendable`: its stream calls `next()` one call at a time; the operation’s number, which a cancellation
/// handler reads from another thread, is behind a lock.
final class MySQLRunOperation: @unchecked Sendable {
    /// Rows per batch at most, and roughly how much text a batch holds before it’s handed over.
    static let batchRows = 1_000
    static let batchWeight = 1 << 20
    /// How much of a local file goes in each packet.
    static let filePacketSize = 256 * 1024

    enum Request: Sendable {
        /// A statement as the person wrote it, refused on a read-only connection unless it only reads.
        case query(String)
        /// A statement with parameters (`?`), in order, run as a prepared statement.
        case prepared(String, [RelationalParameter])
        /// PuggleDB’s own SQL, never refused on a read-only connection; prepared when it has parameters.
        case `internal`(String, [RelationalParameter])

        var sql: String {
            switch self {
            case .query(let sql), .prepared(let sql, _), .internal(let sql, _): sql
            }
        }

        var parameters: [RelationalParameter] {
            switch self {
            case .query: []
            case .prepared(_, let parameters), .internal(_, let parameters): parameters
            }
        }
    }

    private let connection: MySQLClientConnection
    private let request: Request
    private let options: RelationalExecuteOptions
    private let identity = LockedValue<Int?>(nil)
    private var started = false
    private var finished = false
    private var holdsTurn = false
    /// The request started going out: a failure from here on leaves the connection out of step.
    private var requestStarted = false
    private var number = 0
    private var tracker: MySQLResponseTracker
    private var statementID: UInt32?
    private var binaryRows = false
    private var afterResponseDone = false
    private var events: [RelationalEvent] = []
    private var head = 0
    // The current result set.
    private var columns: [MySQLColumnDefinition] = []
    private var pendingColumns: [MySQLColumnDefinition] = []
    private var rowsInResult = 0
    private var rows: [RelationalRow] = []
    private var truncated: Set<RelationalCellIndex> = []
    private var weight = 0
    private var warnedUnreadable = false
    private var lastWarnings: UInt16 = 0
    private var sawError = false
    private var serverTimeout: MySQLServerError?

    init(connection: MySQLClientConnection, request: Request, options: RelationalExecuteOptions) {
        self.connection = connection
        self.request = request
        self.options = options
        tracker = MySQLResponseTracker(capabilities: connection.capabilities)
    }

    deinit {
        guard holdsTurn, !finished else { return }
        // The stream was dropped before the response ended: the rest is read (and the statement stopped) without it.
        let connection = connection, number = number, tracker = tracker, statementID = statementID
        Task { await connection.abandon(operation: number, tracker: tracker, statementID: statementID) }
    }

    // MARK: Iterating

    func next() async throws -> RelationalEvent? {
        if let event = take() { return event }
        guard !finished else { return nil }
        let identity = identity, connection = connection
        return try await withTaskCancellationHandler {
            try await produce()
        } onCancel: {
            if let number = identity.value { connection.requestStop(operation: number, reason: .cancel) }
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
                    // Asked to stop: nothing more is handed over, and the rest of the response is read in this same
                    // call, which then throws.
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

    /// Whether the run was asked to stop: its consumer’s task was cancelled, `cancel()` was called, or its time ran out.
    private func stopping() -> Bool {
        guard holdsTurn else { return false }
        if Task.isCancelled { connection.requestStop(operation: number, reason: .cancel) }
        return connection.isStopping(number)
    }

    // MARK: Starting

    private func start() async throws {
        let sql = request.sql
        switch request {
        case .query, .prepared:
            if let refusal = connection.refusal(for: sql) { throw DatabaseError.invalidWrite(message: refusal) }
        case .internal:
            break
        }
        try Task.checkCancellation()
        try await connection.turns.acquire()
        holdsTurn = true
        number = try connection.beginOperation()
        identity.set(number)
        let parameters = request.parameters
        requestStarted = true
        if parameters.isEmpty {
            try await connection.send([MySQLCommand.query.rawValue] + Array(sql.utf8), sequenceID: 0)
        } else {
            guard try await prepare(sql, parameters: parameters) else { return }
        }
        if let limit = options.timeout ?? connection.commandTimeout {
            connection.startTimer(limit, operation: number)
        }
        if Task.isCancelled { connection.requestStop(operation: number, reason: .cancel) }
    }

    /// Prepares the statement and sends COM_STMT_EXECUTE with the values; false when the server refused the statement
    /// (its error is the run’s message) or the values didn’t fit it.
    private func prepare(_ sql: String, parameters: [RelationalParameter]) async throws -> Bool {
        try await connection.send([MySQLCommand.statementPrepare.rawValue] + Array(sql.utf8), sequenceID: 0)
        let first = try await connection.nextPacket()
        if first.isError {
            let error = try MySQLErrorPacket(first.payload)
            connection.noteServerError(error)
            report(error.relationalMessage)
            sawError = true
            tracker.finish()
            return false
        }
        guard first.isOK else { throw MySQLProtocolError("the reply to COM_STMT_PREPARE was neither OK nor an error") }
        var reader = MySQLReader(first.payload, offset: 1)
        let statementID = try reader.readUInt32()
        let columnCount = Int(try reader.readUInt16())
        let parameterCount = Int(try reader.readUInt16())
        self.statementID = statementID
        let deprecateEOF = connection.capabilities.contains(.deprecateEOF)
        for _ in 0..<parameterCount { _ = try await connection.nextPacket() }
        if parameterCount > 0, !deprecateEOF { _ = try await connection.nextPacket() }
        for _ in 0..<columnCount { _ = try await connection.nextPacket() }
        if columnCount > 0, !deprecateEOF { _ = try await connection.nextPacket() }
        guard parameterCount == parameters.count else {
            let marks = parameterCount == 1 ? "1 placeholder (?)" : "\(parameterCount) placeholders (?)"
            let values = parameters.count == 1 ? "1 value was" : "\(parameters.count) values were"
            report(RelationalMessage(severity: .error, code: "HY000", number: 2034,
                                     message: "The statement has \(marks), but \(values) given. Give one value for each ?."))
            sawError = true
            tracker.finish()
            return false
        }
        var writer = MySQLWriter(capacity: 64)
        writer.write(MySQLCommand.statementExecute.rawValue)
        writer.writeUInt32(statementID)
        writer.write(0)
        writer.writeUInt32(1)
        if parameterCount > 0 {
            var encoded: [(type: MySQLFieldType, isUnsigned: Bool, data: [UInt8]?)] = []
            for (index, parameter) in parameters.enumerated() {
                do {
                    let sent = try MySQLValueCodec.encodeParameter(parameter.value, type: parameter.type)
                    encoded.append((sent.type, sent.isUnsigned, sent.data.map { [UInt8]($0) }))
                } catch {
                    let name = parameter.name ?? "value \(index + 1)"
                    report(RelationalMessage(severity: .error, code: "HY000", number: 2036, message: "\(name): \(error.localizedDescription)"))
                    sawError = true
                    tracker.finish()
                    return false
                }
            }
            var bitmap = [UInt8](repeating: 0, count: (parameterCount + 7) / 8)
            for (index, value) in encoded.enumerated() where value.data == nil {
                bitmap[index / 8] |= 1 << UInt8(index % 8)
            }
            writer.write(bitmap)
            writer.write(1)
            for value in encoded {
                writer.write(value.type.rawValue)
                writer.write(value.isUnsigned ? 0x80 : 0)
            }
            for value in encoded {
                if let data = value.data { writer.write(data) }
            }
        }
        try await connection.send(writer.bytes, sequenceID: 0)
        binaryRows = true
        return true
    }

    // MARK: Reading

    /// Reads one packet (or hands over the rows gathered so far); false once the response, and what follows it, have
    /// been read.
    private func step() async throws -> Bool {
        if !rows.isEmpty, !connection.hasPacketWaiting {
            flushRows()
            return true
        }
        if tracker.isFinished {
            flushRows()
            guard !afterResponseDone else { return false }
            afterResponseDone = true
            try await afterResponse()
            return true
        }
        let packet = try await connection.nextPacket()
        let isStopping = stopping()
        let item = try tracker.consume(packet, readsColumns: !isStopping)
        try await handle(item, packet: packet, stopping: isStopping)
        return true
    }

    private func handle(_ item: MySQLResponseTracker.Item, packet: MySQLPacket, stopping: Bool) async throws {
        switch item {
        case .ok(let ok):
            flushRows()
            let changes = connection.apply(status: ok.status, changes: ok.sessionChanges)
            lastWarnings = ok.warnings
            guard !stopping else { return }
            events += changes
            events.append(.rowsAffected(Int(clamping: ok.affectedRows), summary: Self.summary(ok)))
        case .error(let error):
            flushRows()
            connection.noteServerError(error)
            if !columns.isEmpty {
                if !stopping { events.append(.resultEnded(rowCount: rowsInResult, summary: "")) }
                columns = []
            }
            if stopping, error.code == 1317 { return }
            if error.code == 3024 {
                serverTimeout = MySQLServerError(code: error.code, sqlState: error.sqlState, message: error.message, isTimeout: true)
                connection.deliver(error.relationalMessage)
                return
            }
            sawError = true
            guard !stopping else { return }
            report(Self.explained(error, allowsLocalFiles: connection.allowsLocalFiles))
        case .localFile(let name):
            flushRows()
            try await sendLocalFile(name, after: packet.sequenceID, stopping: stopping)
        case .columnCount(let count):
            flushRows()
            pendingColumns = []
            pendingColumns.reserveCapacity(count)
        case .column(let column, let isLast):
            if let column { pendingColumns.append(column) }
            if isLast { beginResult(stopping: stopping) }
        case .columnsEnded:
            beginResult(stopping: stopping)
        case .row(let packet):
            rowsInResult += 1
            guard !stopping, options.maxRows.map({ rowsInResult <= $0 }) ?? true else { return }
            try appendRow(packet.payload)
            if rows.count >= Self.batchRows || weight >= Self.batchWeight { flushRows() }
        case .endOfRows(let status, let warnings, let ok):
            flushRows()
            let changes = connection.apply(status: status, changes: ok?.sessionChanges ?? [])
            lastWarnings = warnings
            if !stopping {
                events.append(.resultEnded(rowCount: rowsInResult, summary: MySQLWireText.inSet(rowsInResult)))
                events += changes
            }
            columns = []
        }
    }

    private func beginResult(stopping: Bool) {
        columns = pendingColumns
        pendingColumns = []
        rowsInResult = 0
        warnedUnreadable = false
        guard !stopping else { return }
        events.append(.columns(columns.map { column in
            RelationalColumn(name: column.name, type: MySQLValueCodec.columnType(for: column), origin: Self.origin(of: column))
        }))
    }

    /// Where a result column comes from: its table’s column, when the server names one. MySQL has no schemas, so the
    /// object’s database is the column’s database and its schema is empty.
    private static func origin(of column: MySQLColumnDefinition) -> RelationalColumnOrigin? {
        guard !column.orgTable.isEmpty, !column.orgName.isEmpty else { return nil }
        return RelationalColumnOrigin(object: RelationalObjectRef(database: column.schema, schema: "", name: column.orgTable), column: column.orgName)
    }

    /// What an OK says a statement did: "3 rows affected", with the server’s own words when it gave some.
    private static func summary(_ ok: MySQLOK) -> String {
        let affected = MySQLWireText.affected(ok.affectedRows)
        let info = ok.info.replacingOccurrences(of: "  ", with: ", ").trimmingCharacters(in: .whitespaces)
        return info.isEmpty ? affected : affected + " (" + info + ")"
    }

    /// The server’s error with advice where MySQL’s own message leaves the person stuck.
    static func explained(_ error: MySQLErrorPacket, allowsLocalFiles: Bool) -> RelationalMessage {
        var message = error.relationalMessage
        switch error.code {
        case 1148, 3948:
            message.hint = allowsLocalFiles
                ? "The server doesn’t take LOAD DATA LOCAL INFILE: its local_infile setting is off. On Amazon Aurora, turn it on in the instance’s DB parameter group."
                : "The connection’s settings don’t allow local files. Allow them in the connection’s settings, or load the file another way."
        case 1227:
            message.hint = "The account lacks the privilege. On Amazon Aurora even the master user has no SUPER: global settings change in its DB cluster or instance parameter group, and sessions end with CALL mysql.rds_kill(id)."
        case 3159:
            message.hint = "The server takes only TLS connections. Choose a TLS mode other than Disabled."
        case 1290 where error.message.localizedCaseInsensitiveContains("read-only") || error.message.localizedCaseInsensitiveContains("read_only"),
             1792, 1836:
            message.hint = MySQLServerError.readOnlyAdvice
        default:
            break
        }
        return message
    }

    private func report(_ message: RelationalMessage) {
        connection.deliver(message)
        events.append(.message(message))
    }

    private func appendRow(_ payload: [UInt8]) throws {
        let rowIndex = rows.count
        var row: RelationalRow = []
        row.reserveCapacity(columns.count)
        var reader = MySQLReader(payload)
        var nulls: [UInt8] = []
        if binaryRows {
            try reader.skip(1)
            nulls = try reader.readBytes((columns.count + 9) / 8)
        }
        for (index, column) in columns.enumerated() {
            var value: (text: String?, isTruncated: Bool)
            if binaryRows {
                let bit = index + 2
                if nulls[bit / 8] & (1 << UInt8(bit % 8)) != 0 {
                    value = (nil, false)
                } else {
                    let bytes = try Self.binaryValue(&reader, layout: column.type.binaryLayout)
                    do {
                        value = try bytes.withUnsafeBytes { try MySQLValueDecoder.binaryProtocol($0, column: column, limit: options.maxValueLength) }
                    } catch {
                        value = (MySQLWireText.hex(bytes), false)
                        warnUnreadable(column, error)
                    }
                }
            } else if let bytes = try reader.readLengthEncodedBytes() {
                do {
                    value = try bytes.withUnsafeBytes { try MySQLValueDecoder.textProtocol($0, column: column, limit: options.maxValueLength) }
                } catch {
                    value = (MySQLWireText.hex(bytes), false)
                    warnUnreadable(column, error)
                }
            } else {
                value = (nil, false)
            }
            if value.isTruncated { truncated.insert(RelationalCellIndex(row: rowIndex, column: index)) }
            weight += value.text?.utf8.count ?? 1
            row.append(value.text)
        }
        rows.append(row)
    }

    /// One binary-protocol value’s bytes, as its type lays it out.
    private static func binaryValue(_ reader: inout MySQLReader, layout: MySQLBinaryLayout) throws(MySQLProtocolError) -> [UInt8] {
        switch layout {
        case .fixed(let count): return try reader.readBytes(count)
        case .lengthByte: return try reader.readBytes(Int(try reader.readUInt8()))
        case .lengthEncoded: return try reader.readLengthEncodedBytes() ?? []
        }
    }

    private func warnUnreadable(_ column: MySQLColumnDefinition, _ error: any Error) {
        guard !warnedUnreadable else { return }
        warnedUnreadable = true
        let reason = (error as? MySQLProtocolError)?.reason ?? error.localizedDescription
        events.append(.message(RelationalMessage(
            severity: .warning, message: "Some values in column “\(column.name)” couldn’t be read as their type, so they’re shown as bytes: \(reason)."
        )))
    }

    private func flushRows() {
        guard !rows.isEmpty else { return }
        events.append(.rows(RelationalRowBatch(rows: rows, truncatedCells: truncated)))
        rows = []
        truncated = []
        weight = 0
    }

    // MARK: Local files

    /// Answers a `LOCAL INFILE` request with the registered provider’s file, a packet at a time, then an empty packet.
    /// A name the provider refuses (or no provider at all) gets an empty file and an error message, so nothing is
    /// loaded; a provider that fails part way closes the connection, so the server rolls the statement back rather than
    /// keep part of the file.
    private func sendLocalFile(_ name: String, after sequence: UInt8, stopping: Bool) async throws {
        var next = sequence &+ 1
        func packet(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
            let length = bytes.count
            defer { next = next &+ 1 }
            return [UInt8(length & 0xFF), UInt8((length >> 8) & 0xFF), UInt8((length >> 16) & 0xFF), next] + bytes
        }
        guard !stopping, let provider = connection.localFileProvider else {
            try await connection.sendRaw(packet([]))
            guard !stopping else { return }
            let reason = connection.allowsLocalFiles
                ? "no file was chosen for this statement, and PuggleDB sends only the file it chose for its own import"
                : "the connection’s settings don’t allow local files"
            sawError = true
            report(RelationalMessage(severity: .error, code: "HY000", number: 2068, message: "PuggleDB didn’t send the file “\(name)” the server asked for: \(reason)."))
            return
        }
        var sentAny = false
        do {
            let chunks = try await provider(name)
            for try await chunk in chunks {
                let bytes = [UInt8](chunk)
                var offset = 0
                while offset < bytes.count {
                    let end = min(offset + Self.filePacketSize, bytes.count)
                    try await connection.sendRaw(packet(bytes[offset..<end]))
                    sentAny = true
                    offset = end
                }
                if self.stopping() { break }
            }
        } catch let error as DatabaseError where error.isConnectionFailure {
            throw error
        } catch {
            guard !sentAny else {
                let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                throw connection.fail(.connection(
                    message: "Reading the file “\(name)” failed part way (\(reason)), so PuggleDB closed the connection and the server kept none of it."
                ))
            }
            try await connection.sendRaw(packet([]))
            sawError = true
            let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            report(RelationalMessage(severity: .error, code: "HY000", number: 2068, message: "PuggleDB didn’t send the file “\(name)”: \(reason)"))
            return
        }
        try await connection.sendRaw(packet([]))
    }

    // MARK: After the response

    /// Closes the prepared statement, then fetches the statement’s warnings when the connection asks for them.
    private func afterResponse() async throws {
        if let statementID {
            self.statementID = nil
            try await connection.closeStatement(statementID)
        }
        guard lastWarnings > 0, !sawError, !stopping(), connection.isFetchingWarnings else { return }
        try await connection.send([MySQLCommand.query.rawValue] + Array("SHOW WARNINGS".utf8), sequenceID: 0)
        var tracker = MySQLResponseTracker(capabilities: connection.capabilities)
        var warningColumns: [MySQLColumnDefinition] = []
        while !tracker.isFinished {
            let packet = try await connection.nextPacket()
            switch try tracker.consume(packet, readsColumns: true) {
            case .column(let column, _):
                if let column { warningColumns.append(column) }
            case .row(let row):
                var reader = MySQLReader(row.payload)
                var values: [String] = []
                for _ in warningColumns {
                    values.append(String(decoding: try reader.readLengthEncodedBytes() ?? [], as: UTF8.self))
                }
                guard values.count >= 3 else { continue }
                let severity: RelationalMessage.Severity = values[0].caseInsensitiveCompare("Note") == .orderedSame ? .notice : .warning
                let message = RelationalMessage(severity: severity, code: values[1], number: Int(values[1]), message: values[2])
                connection.deliver(message)
                events.append(.message(message))
            case .ok(let ok):
                _ = connection.apply(status: ok.status, changes: ok.sessionChanges)
            case .endOfRows(let status, _, let ok):
                _ = connection.apply(status: status, changes: ok?.sessionChanges ?? [])
            case .localFile:
                try await connection.send([], sequenceID: packet.sequenceID &+ 1)
            case .error, .columnCount, .columnsEnded:
                break
            }
        }
    }

    // MARK: Finishing

    private func finishNormally() throws {
        guard !finished else { return }
        finished = true
        let stop = connection.endOperation(number)
        connection.turns.release()
        holdsTurn = false
        if let stop { throw stop.error }
        if let serverTimeout { throw serverTimeout }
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
            thrown = connection.fail(MySQLClientConnection.readFailure(error, place: connection.place))
        }
        let stop = connection.endOperation(number)
        connection.turns.release()
        holdsTurn = false
        if requestStarted, let stop { return stop.error }
        return thrown
    }
}
