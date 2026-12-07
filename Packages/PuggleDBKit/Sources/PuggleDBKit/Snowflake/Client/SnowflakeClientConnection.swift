import Foundation

/// One Snowflake session as a `SnowflakeConnection`: runs one at a time, in order, each request sent with the session's
/// token, polled while it runs, and stopped with abort-request when its run is cancelled. When the session has ended for
/// good (the master token expired), a connection whose sign-in needs nobody signs in again, back in the same context,
/// and sends the request again; one in a transaction doesn't, since the transaction is gone.
final class SnowflakeClientConnection: SnowflakeConnection {
    /// Signs in a session in place of one that ended.
    typealias SignInAgain = @Sendable () async throws -> (link: SnowflakeSessionLink, login: SnowflakeLoginResult)

    private struct State: Sendable {
        var link: SnowflakeSessionLink
        var context: SnowflakeSessionContext
        var transactionStatus: RelationalTransactionStatus = .idle
        var lastQueryID: String?
        var timeZone: TimeZone
        var messageHandler: (@Sendable (RelationalMessage) -> Void)?
        /// The statement being sent or polled, for `cancel()`.
        var running: (requestID: UUID, sql: String)?
        var cancelRequested = false
        var isClosed = false
    }

    /// The account's Snowflake version.
    let serverVersion: String
    private let signInAgain: SignInAgain?
    /// A read-only profile's check of what's sent (`RelationalDialect.readOnlyRefusal`); nil lets everything through.
    private let readOnlyRefusal: (@Sendable (String) -> String?)?
    /// How a console's PUT and GET ask the person for files; nil where nobody can be asked.
    private let files: SnowflakeBoundFileAccess?
    private let turns = SnowflakeTurns()
    private let state: LockedValue<State>
    private let reader: SnowflakeResultReader

    init(link: SnowflakeSessionLink, login: SnowflakeLoginResult, signInAgain: SignInAgain? = nil,
         readOnlyRefusal: (@Sendable (String) -> String?)? = nil, files: SnowflakeBoundFileAccess? = nil) {
        serverVersion = login.serverVersion
        self.signInAgain = signInAgain
        self.readOnlyRefusal = readOnlyRefusal
        self.files = files
        state = LockedValue(State(link: link, context: login.context, timeZone: Self.timeZone(login.parameters["TIMEZONE"])))
        reader = SnowflakeResultReader(http: link.http)
    }

    /// Snowflake's time zone for TIMESTAMP_LTZ values: the session's TIMEZONE, else Snowflake's default.
    static func timeZone(_ name: String?) -> TimeZone {
        name.flatMap { TimeZone(identifier: $0) } ?? TimeZone(identifier: "America/Los_Angeles") ?? .gmt
    }

    /// The session's requests now.
    var link: SnowflakeSessionLink { state.value.link }

    var transactionStatus: RelationalTransactionStatus {
        get async { state.value.transactionStatus }
    }

    var context: SnowflakeSessionContext {
        get async { state.value.context }
    }

    /// The database the session works in now: the one it was opened to, until USE changes it.
    var database: String { state.value.context.database }

    /// The context now, without waiting.
    var currentContext: SnowflakeSessionContext { state.value.context }

    /// The transaction status now, without waiting.
    var currentTransactionStatus: RelationalTransactionStatus { state.value.transactionStatus }

    var lastQueryID: String? {
        get async { state.value.lastQueryID }
    }

    var isClosed: Bool { state.value.isClosed }

    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async {
        state.withLock { $0.messageHandler = handler }
    }

    // MARK: Running

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        let bindings = Self.bindings(parameters)
        return inTurn { emit in
            try await self.perform(sql, bindings: bindings, options: options, emit: emit)
        }
    }

    /// A run of `body` when the connection's turn comes, its events streamed; ending the stream cancels it.
    private func inTurn(_ body: @escaping @Sendable (@escaping @Sendable (RelationalEvent) -> Void) async throws -> Void)
        -> AsyncThrowingStream<RelationalEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream<RelationalEvent, any Error>.makeStream()
        let task = Task {
            do {
                try await turns.acquire()
            } catch {
                continuation.finish(throwing: error)
                return
            }
            do {
                try await body { continuation.yield($0) }
                turns.release()
                continuation.finish()
            } catch {
                turns.release()
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    /// Sends one request's SQL and reports what it did. Throws when the run can't go on (the session ended, the time
    /// limit ran out, the run was cancelled); a statement's error is a `.message`.
    private func perform(_ sql: String, bindings: [String: SnowflakeBinding], options: RelationalExecuteOptions, mayReopen: Bool = true,
                         emit: @escaping @Sendable (RelationalEvent) -> Void) async throws {
        guard !state.value.isClosed else { throw SnowflakeSessionLink.closedError }
        // Snowflake has no read-only session: a read-only connection refuses writes before they're sent.
        if let refusal = readOnlyRefusal?(sql) { throw DatabaseError.invalidWrite(message: refusal) }
        let requestID = UUID()
        func begin() {
            state.withLock {
                $0.running = (requestID, sql)
                $0.cancelRequested = false
            }
        }
        begin()
        defer { state.withLock { $0.running = nil } }
        var reply: SnowflakeReply<SnowflakeQueryData>
        do {
            do {
                reply = try await submitRequest(sql, requestID: requestID, bindings: bindings, options: options, asynchronously: false)
            } catch let error as SnowflakeError where error.reason == .sessionExpired && mayReopen {
                // Refused before it ran: sent again on a new session, when one can be had.
                guard try await signInAgainIfPossible(emit: emit) else { throw error }
                begin()
                reply = try await submitRequest(sql, requestID: requestID, bindings: bindings, options: options, asynchronously: false)
            }
            reply = try await finish(reply)
        } catch is CancellationError {
            await stop(requestID: requestID, sql: sql)
            throw CancellationError()
        } catch let error as SnowflakeError where error.reason == .sessionExpired {
            // The session is gone for good: a pool lets go of it.
            state.withLock { $0.isClosed = true }
            throw error
        }
        try await report(reply, sql: sql, options: options, emit: emit)
    }

    /// Sends a statement (`asynchronously`: without waiting for it to end) and returns Snowflake's first reply.
    private func submitRequest(_ sql: String, requestID: UUID, bindings: [String: SnowflakeBinding], options: RelationalExecuteOptions,
                               asynchronously: Bool) async throws -> SnowflakeReply<SnowflakeQueryData> {
        let link = link
        var body: [String: Any] = [
            "sqlText": sql,
            "asyncExec": asynchronously,
            "sequenceId": await link.nextSequenceID(),
            "querySubmissionTime": Int(Date().timeIntervalSince1970 * 1000),
            "isInternal": false,
            "describeOnly": false,
        ]
        var parameters: [String: Any] = [:]
        if let timeout = options.timeout {
            let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
            parameters["STATEMENT_TIMEOUT_IN_SECONDS"] = max(1, Int(seconds.rounded(.up)))
        }
        // Several statements go as one multi-statement request; one alone as itself.
        if SnowflakeStatementWords.statements(sql).count > 1 { parameters["MULTI_STATEMENT_COUNT"] = 0 }
        if !parameters.isEmpty { body["parameters"] = parameters }
        if !bindings.isEmpty { body["bindings"] = bindings.mapValues(\.json) }
        let request = SnowflakeHTTPRequest(method: "POST", path: "/queries/v1/query-request",
                                           query: [("requestId", requestID.uuidString.lowercased()), ("request_guid", UUID().uuidString.lowercased())],
                                           body: try JSONSerialization.data(withJSONObject: body), timeout: 300)
        let reply = try await link.send(SnowflakeQueryData.self, request)
        if let queryID = reply.data?.queryID, !queryID.isEmpty { state.withLock { $0.lastQueryID = queryID } }
        return reply
    }

    /// Polls a statement that's still running (`getResultUrl`) until its result comes.
    private func finish(_ first: SnowflakeReply<SnowflakeQueryData>) async throws -> SnowflakeReply<SnowflakeQueryData> {
        var reply = first
        var polls = 0
        while !reply.success && reply.isInProgress {
            let path: String
            if let url = reply.data?.getResultURL, !url.isEmpty {
                path = url
            } else if let queryID = reply.data?.queryID, !queryID.isEmpty {
                path = "/queries/\(queryID)/result"
            } else {
                throw SnowflakeError(.invalidReply, message: "Snowflake said the statement is still running, without saying where its result will be.")
            }
            let started = ContinuousClock.now
            reply = try await link.send(SnowflakeQueryData.self, SnowflakeHTTPRequest(method: "GET", path: path, timeout: 300), retries: true)
            polls += 1
            // Snowflake holds a poll until the result is ready or a while has passed; one that comes back at once waits a
            // little before the next.
            if reply.isInProgress, ContinuousClock.now - started < .milliseconds(500) {
                try await Task.sleep(for: .milliseconds(min(1000, 50 * polls)))
            }
        }
        return reply
    }

    /// Signs in again in place of a session that ended, and puts the new one in the old one's context. False when the
    /// connection can't: its sign-in needs the person, or a transaction was open.
    private func signInAgainIfPossible(emit: @escaping @Sendable (RelationalEvent) -> Void) async throws -> Bool {
        guard let signInAgain, state.value.transactionStatus == .idle else { return false }
        let before = state.value.context
        let (link, login) = try await signInAgain()
        state.withLock {
            $0.link = link
            $0.context = login.context
            $0.timeZone = Self.timeZone(login.parameters["TIMEZONE"])
        }
        let changes: [SnowflakeContextChange] = [
            before.role.isEmpty || before.role == login.context.role ? nil : .role(before.role),
            before.warehouse.isEmpty || before.warehouse == login.context.warehouse ? nil : .warehouse(before.warehouse),
            before.database.isEmpty || before.database == login.context.database ? nil : .database(before.database),
            before.schema.isEmpty || (before.schema == login.context.schema && before.database == login.context.database) ? nil
                : .schema(before.schema, database: before.database.isEmpty ? nil : before.database),
        ].compactMap { $0 }
        for change in changes {
            try await perform(Self.useSQL(change), bindings: [:], options: RelationalExecuteOptions(), mayReopen: false) { _ in }
        }
        deliver(RelationalMessage(severity: .info, message: "The Snowflake session had ended, so PuggleDB signed in again. Session variables and temporary tables from before are gone."),
                emit: emit)
        return true
    }

    /// Asks Snowflake to stop a statement whose run was cancelled, outside the cancelled task.
    private func stop(requestID: UUID, sql: String) async {
        let link = link
        await Task.detached { await link.abort(requestID: requestID, sql: sql) }.value
    }

    /// Reports a reply: the statement's error as a message, or its result set, count or status, and what changed in the
    /// session. A multi-statement request's statements are each reported, in order.
    private func report(_ reply: SnowflakeReply<SnowflakeQueryData>, sql: String, options: RelationalExecuteOptions,
                        emit: @escaping @Sendable (RelationalEvent) -> Void) async throws {
        if reply.success, let transfer = reply.data?.fileTransfer {
            // PUT and GET: the client moves the files itself (Stage/Files), sending the statement again when it must.
            try await SnowflakeFileTransfer(command: transfer, sql: sql, http: link.http, files: files) { statement in
                let again = try await self.finish(try await self.submitRequest(statement, requestID: UUID(), bindings: [:], options: options, asynchronously: false))
                guard again.success, let data = again.data else { throw Self.statementError(again) }
                return data
            }.run(emit: emit, message: { [weak self] message in self?.deliver(message, emit: emit) })
            afterStatement(sql: sql, data: reply.data ?? SnowflakeQueryData(), emit: emit)
            return
        }
        let data = reply.data ?? SnowflakeQueryData()
        guard reply.success else {
            let error = Self.statementError(reply)
            if error.reason == .cancelled, state.value.cancelRequested { throw CancellationError() }
            if error.reason == .timeout || error.reason == .sessionExpired { throw error }
            deliver(error.serverMessage, emit: emit)
            return
        }
        if let ids = data.resultIDs?.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }).filter({ !$0.isEmpty }), !ids.isEmpty {
            let statements = SnowflakeStatementWords.statements(sql)
            for (index, id) in ids.enumerated() {
                let first = try await link.send(SnowflakeQueryData.self, SnowflakeHTTPRequest(method: "GET", path: "/queries/\(id)/result", timeout: 300),
                                                retries: true)
                let child = try await finish(first)
                try await report(child, sql: statements.count == ids.count ? String(statements[index]) : "", options: options, emit: emit)
            }
            afterStatement(sql: "", data: data, emit: emit)
            return
        }
        try await reader.report(data, options: options, timeZone: state.value.timeZone, emit: emit, message: { [weak self] message in
            self?.deliver(message, emit: emit)
        })
        afterStatement(sql: sql, data: data, emit: emit)
    }

    /// A message to the run's stream and to the message handler.
    private func deliver(_ message: RelationalMessage, emit: @Sendable (RelationalEvent) -> Void) {
        emit(.message(message))
        state.value.messageHandler?(message)
    }

    /// What a statement changed in the session: its context, time zone and transaction.
    private func afterStatement(sql: String, data: SnowflakeQueryData, emit: @Sendable (RelationalEvent) -> Void) {
        let words = SnowflakeStatementWords.leading(sql, count: 2)
        let (databaseChange, transactionChange) = state.withLock { state -> (String?, RelationalTransactionStatus?) in
            var databaseChange: String?
            if let database = data.finalDatabaseName, database != state.context.database {
                state.context.database = database
                databaseChange = database
            }
            if let schema = data.finalSchemaName { state.context.schema = schema }
            if let warehouse = data.finalWarehouseName { state.context.warehouse = warehouse }
            if let role = data.finalRoleName { state.context.role = role }
            for parameter in data.parameters ?? [] where parameter.name.uppercased() == "TIMEZONE" {
                state.timeZone = Self.timeZone(parameter.value)
            }
            let before = state.transactionStatus
            if let status = Self.transactionStatus(after: words, type: data.statementTypeID, before: before) { state.transactionStatus = status }
            return (databaseChange, state.transactionStatus == before ? nil : state.transactionStatus)
        }
        if let databaseChange { emit(.databaseChanged(databaseChange)) }
        if let transactionChange { emit(.transactionStatus(transactionChange)) }
    }

    /// Where a transaction stands after a statement that began or ended one: BEGIN and START TRANSACTION begin one;
    /// COMMIT, ROLLBACK and every DDL statement (which commits) end it. Nil when the statement leaves it as it was.
    static func transactionStatus(after words: [String], type: Int?, before: RelationalTransactionStatus) -> RelationalTransactionStatus? {
        switch words.first {
        case "BEGIN":
            // BEGIN alone (or BEGIN TRANSACTION, BEGIN WORK, BEGIN NAME …) starts a transaction; BEGIN with statements after
            // it is a Snowflake Scripting block.
            let second = words.count > 1 ? words[1] : ""
            return second.isEmpty || second == "TRANSACTION" || second == "WORK" || second == "NAME" ? .inTransaction : nil
        case "START":
            return words.count > 1 && words[1] == "TRANSACTION" ? .inTransaction : nil
        case "COMMIT", "ROLLBACK":
            return .idle
        default:
            if let type, SnowflakeStatementType.ddlRange.contains(type), before == .inTransaction { return .idle }
            return nil
        }
    }

    /// A statement's error, as Snowflake sent it: its message, code, SQLSTATE, query ID and place.
    static func statementError(_ reply: SnowflakeReply<SnowflakeQueryData>) -> SnowflakeError {
        let data = reply.data
        let code = reply.codeNumber ?? data?.errorCode.flatMap { Int($0) }
        let message = reply.message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return SnowflakeError(code.map(SnowflakeError.reason(forCode:)) ?? .other, code: code, sqlState: data?.sqlState,
                              message: message.isEmpty ? "Snowflake refused the statement." : message, queryID: data?.queryID, line: data?.line,
                              position: data?.position)
    }

    /// Parameters as Snowflake's bindings, by position from "1": each typed from its `RelationalColumnType` (TEXT when it
    /// has none, or when its text isn't a value of the type, for Snowflake to convert).
    static func bindings(_ parameters: [RelationalParameter]) -> [String: SnowflakeBinding] {
        var bindings: [String: SnowflakeBinding] = [:]
        for (index, parameter) in parameters.enumerated() {
            let type = SnowflakeWireValues.bindType(for: parameter.type)
            guard let text = parameter.value else {
                bindings[String(index + 1)] = SnowflakeBinding(type: type, value: .single(nil))
                continue
            }
            if let converted = SnowflakeWireValues.bindValue(text, as: type) {
                bindings[String(index + 1)] = SnowflakeBinding(type: type, value: .single(converted))
            } else {
                bindings[String(index + 1)] = SnowflakeBinding(type: "TEXT", value: .single(text))
            }
        }
        return bindings
    }

    /// Columns of values as Snowflake's array bindings: one binding for each `?`, each with every row's value. A column
    /// with a value its type can't carry goes as text, for Snowflake to convert.
    static func arrayBindings(types: [RelationalColumnType], rows: ArraySlice<RelationalRow>) -> [String: SnowflakeBinding] {
        var bindings: [String: SnowflakeBinding] = [:]
        for (column, columnType) in types.enumerated() {
            let texts = rows.map { column < $0.count ? $0[column] : nil }
            let type = SnowflakeWireValues.bindType(for: columnType)
            var converted: [String?] = []
            converted.reserveCapacity(texts.count)
            for text in texts {
                guard let text else {
                    converted.append(nil)
                    continue
                }
                guard let value = SnowflakeWireValues.bindValue(text, as: type) else { break }
                converted.append(value)
            }
            bindings[String(column + 1)] = converted.count == texts.count ? SnowflakeBinding(type: type, value: .array(converted))
                : SnowflakeBinding(type: "TEXT", value: .array(texts))
        }
        return bindings
    }

    // MARK: Snowflake's own

    func use(_ change: SnowflakeContextChange) async throws {
        _ = try await execute(Self.useSQL(change))
    }

    /// The USE statement for a change.
    static func useSQL(_ change: SnowflakeContextChange) -> String {
        switch change {
        case .database(let name): "USE DATABASE " + SnowflakeNames.quoted(name)
        case .schema(let name, let database):
            "USE SCHEMA " + (database.map { SnowflakeNames.quoted($0) + "." } ?? "") + SnowflakeNames.quoted(name)
        case .warehouse(let name): "USE WAREHOUSE " + SnowflakeNames.quoted(name)
        case .role(let name): "USE ROLE " + SnowflakeNames.quoted(name)
        }
    }

    /// The most rows one array-binding request carries.
    static let rowsPerArrayBinding = 10_000
    /// About how much one array-binding request may carry, in bytes.
    static let bytesPerArrayBinding = 8 << 20

    func executeMany(_ sql: String, types: [RelationalColumnType], rows: [RelationalRow]) async throws -> Int {
        guard !rows.isEmpty else { return 0 }
        var changed = 0
        var start = 0
        while start < rows.count {
            var end = start
            var bytes = 0
            while end < rows.count, end - start < Self.rowsPerArrayBinding, bytes < Self.bytesPerArrayBinding {
                bytes += rows[end].reduce(8) { $0 + ($1?.utf8.count ?? 4) + 4 }
                end += 1
            }
            let bindings = Self.arrayBindings(types: types, rows: rows[start..<end])
            let results = try await RelationalRuns.gather(runBound(sql, bindings: bindings))
            changed += results.reduce(0) { $0 + ($1.hasResultSet ? 0 : $1.rowsAffected ?? 0) }
            start = end
        }
        return changed
    }

    /// A run with bindings already made.
    private func runBound(_ sql: String, bindings: [String: SnowflakeBinding]) -> AsyncThrowingStream<RelationalEvent, any Error> {
        inTurn { emit in
            try await self.perform(sql, bindings: bindings, options: RelationalExecuteOptions(), emit: emit)
        }
    }

    // MARK: Submitted queries

    func submit(_ sql: String, parameters: [RelationalParameter]) async throws -> String {
        guard !state.value.isClosed else { throw SnowflakeSessionLink.closedError }
        if let refusal = readOnlyRefusal?(sql) { throw DatabaseError.invalidWrite(message: refusal) }
        try await turns.acquire()
        defer { turns.release() }
        let reply = try await submitRequest(sql, requestID: UUID(), bindings: Self.bindings(parameters), options: RelationalExecuteOptions(),
                                            asynchronously: true)
        guard reply.success || reply.isInProgress, let queryID = reply.data?.queryID, !queryID.isEmpty else {
            throw Self.statementError(reply)
        }
        return queryID
    }

    func result(ofQuery queryID: String, options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        inTurn { emit in
            guard !self.state.value.isClosed else { throw SnowflakeSessionLink.closedError }
            let path = "/queries/" + (queryID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? queryID) + "/result"
            let first = try await self.link.send(SnowflakeQueryData.self, SnowflakeHTTPRequest(method: "GET", path: path, timeout: 300), retries: true)
            try await self.report(try await self.finish(first), sql: "", options: options, emit: emit)
        }
    }

    // MARK: Keeping the session

    /// Keeps the session alive while it's idle; a session that ended is found by the next statement.
    func heartbeat() async {
        try? await link.heartbeat()
    }

    // MARK: Stopping and closing

    func cancel() async {
        guard let running = state.withLock({ state -> (requestID: UUID, sql: String)? in
            state.cancelRequested = state.running != nil
            return state.running
        }) else { return }
        await link.abort(requestID: running.requestID, sql: running.sql)
    }

    func close() async {
        let wasClosed = state.withLock { state -> Bool in
            defer { state.isClosed = true }
            return state.isClosed
        }
        guard !wasClosed else { return }
        await cancel()
        await link.close()
    }
}

/// A statement's binding as Snowflake's request carries it.
struct SnowflakeBinding: Sendable, Hashable {
    enum Value: Sendable, Hashable {
        /// One value; nil for NULL.
        case single(String?)
        /// Every row's value, for array binding.
        case array([String?])
    }

    /// FIXED, REAL, TEXT, BOOLEAN, DATE, TIME, TIMESTAMP_NTZ, TIMESTAMP_LTZ, TIMESTAMP_TZ or BINARY.
    var type: String
    var value: Value

    /// As the request's JSON has it.
    var json: [String: Any] {
        switch value {
        case .single(let text): ["type": type, "value": text.map { $0 as Any } ?? NSNull()]
        case .array(let texts): ["type": type, "value": texts.map { $0.map { $0 as Any } ?? NSNull() }]
        }
    }
}

/// The first words of a statement, for telling BEGIN from a block and finding transaction statements, and a request's
/// statements.
enum SnowflakeStatementWords {
    /// A request's statements, split at semicolons outside quotes, `$$` strings and comments; blank ones (spaces and
    /// comments only) are left out. A Snowflake Scripting block splits here too, which only makes it count as several.
    static func statements(_ sql: String) -> [Substring] {
        let bytes = Array(sql.utf8)
        var pieces: [Substring] = []
        var start = 0
        var index = 0
        var hasContent = false
        func at(_ offset: Int) -> UInt8 { offset < bytes.count ? bytes[offset] : 0 }
        func piece(_ from: Int, _ to: Int) -> Substring {
            let utf8 = sql.utf8
            return sql[utf8.index(utf8.startIndex, offsetBy: from)..<utf8.index(utf8.startIndex, offsetBy: to)]
        }
        while index < bytes.count {
            let byte = bytes[index]
            switch byte {
            case UInt8(ascii: "'"), UInt8(ascii: "\""):
                hasContent = true
                index += 1
                while index < bytes.count {
                    if byte == UInt8(ascii: "'"), bytes[index] == UInt8(ascii: "\\") {
                        index += 2
                    } else if bytes[index] == byte {
                        if at(index + 1) == byte { index += 2 } else { break }
                    } else {
                        index += 1
                    }
                }
            case UInt8(ascii: "$") where at(index + 1) == UInt8(ascii: "$"):
                hasContent = true
                index += 2
                while index < bytes.count, !(bytes[index] == UInt8(ascii: "$") && at(index + 1) == UInt8(ascii: "$")) { index += 1 }
                index += 1
            case UInt8(ascii: "-") where at(index + 1) == UInt8(ascii: "-"), UInt8(ascii: "/") where at(index + 1) == UInt8(ascii: "/"):
                while index < bytes.count, bytes[index] != 0x0A { index += 1 }
            case UInt8(ascii: "/") where at(index + 1) == UInt8(ascii: "*"):
                index += 2
                while index < bytes.count, !(bytes[index] == UInt8(ascii: "*") && at(index + 1) == UInt8(ascii: "/")) { index += 1 }
                index += 1
            case UInt8(ascii: ";"):
                if hasContent { pieces.append(piece(start, index)) }
                start = index + 1
                hasContent = false
            case 0x20, 0x09...0x0D:
                break
            default:
                hasContent = true
            }
            index += 1
        }
        if hasContent { pieces.append(piece(start, bytes.count)) }
        return pieces
    }

    /// Up to `count` words in upper case, past spaces and comments (`--`, `//`, `/* */`); a word is ASCII letters, digits
    /// and underscores, starting with a letter or underscore. Stops at anything else.
    static func leading(_ sql: String, count: Int) -> [String] {
        let bytes = Array(sql.utf8)
        var words: [String] = []
        var index = 0
        func isWordByte(_ byte: UInt8, first: Bool) -> Bool {
            (byte | 0x20) >= UInt8(ascii: "a") && (byte | 0x20) <= UInt8(ascii: "z") || byte == UInt8(ascii: "_")
                || (!first && byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
        }
        while words.count < count, index < bytes.count {
            let byte = bytes[index]
            let following = index + 1 < bytes.count ? bytes[index + 1] : 0
            if byte == 0x20 || (0x09...0x0D).contains(byte) {
                index += 1
            } else if (byte == UInt8(ascii: "-") || byte == UInt8(ascii: "/")) && following == byte {
                while index < bytes.count, bytes[index] != 0x0A { index += 1 }
            } else if byte == UInt8(ascii: "/") && following == UInt8(ascii: "*") {
                index += 2
                while index < bytes.count, !(bytes[index] == UInt8(ascii: "*") && index + 1 < bytes.count && bytes[index + 1] == UInt8(ascii: "/")) {
                    index += 1
                }
                index = min(index + 2, bytes.count)
            } else if isWordByte(byte, first: true) {
                let start = index
                while index < bytes.count, isWordByte(bytes[index], first: false) { index += 1 }
                words.append(String(decoding: bytes[start..<index], as: UTF8.self).uppercased())
            } else {
                break
            }
        }
        return words
    }
}
