import Foundation
import os

/// One signed-in connection to SQL Server: SQL batches, parameterized statements through sp_executesql, procedure calls
/// with output parameters, bulk loads, SET options and resets.
///
/// A reader task takes the server’s packets as they come into a bounded inbox; the operation running reads its
/// response’s tokens from there, one at a time, as its stream is iterated, so a slow consumer slows the server rather
/// than filling memory. Operations take turns in order. Cancelling an operation sends an attention, and the operation
/// reads on until the server acknowledges it (in this response or the next), so the connection stays usable; a server
/// that doesn’t answer within `attentionGrace` gets the connection closed.
final class TDSClientConnection: SQLServerConnection {
    /// How long a cancelled operation waits for the server’s acknowledgement before the connection is closed instead.
    static let attentionGrace = Duration.seconds(15)
    /// The SET options every connection starts with, and goes back to on a reset: SQL Server’s interactive defaults.
    static let sessionDefaults = SQLServerSessionOptions().setStatements.joined(separator: " ")

    let id: Int
    let database: String
    let processID: Int
    /// "db.example.com:1433", for errors.
    let place: String
    let tlsVersion: String?
    /// The TDS version the login settled on: "7.4", "8.0".
    let tdsVersion: String
    /// What the login response said, for the server’s facts.
    let login: TDSLogin.Response
    /// A read-only profile’s check of a batch (`SQLServerStatementSafety.refusal(forBatch:)`); nil allows everything.
    let readOnlyRefusal: (@Sendable (String) -> String?)?
    /// How long a statement may run when its options don’t say; nil for no limit.
    let commandTimeout: Duration?
    /// Reads the responses’ tokens; one operation at a time uses it, under `turns`.
    let reader: TDSTokenReader
    let turns = TDSOperationLock()
    private let stream: any TDSByteStream
    private let inbox: TDSInbox
    private let state: OSAllocatedUnfairLock<State>

    /// How far the running operation’s request has gone out.
    enum RequestPhase: Sendable {
        case idle
        case sending
        case sent
        /// Dropped before its last packet (IGNORE): the server answers with one DONE and no attention acknowledgement.
        case aborted
    }

    /// Why an attention was sent.
    enum AttentionReason: Sendable {
        case cancel
        case timeout(Duration)

        var error: any Error {
            switch self {
            case .cancel: CancellationError()
            case .timeout(let limit): SQLServerError.timeout(after: limit)
            }
        }
    }

    private struct State: Sendable {
        var currentDatabase: String
        var collation: SQLServerCollation?
        var packetSize: Int
        var transactionDescriptor: UInt64 = 0
        var transactionStatus = RelationalTransactionStatus.idle
        var messageHandler: (@Sendable (RelationalMessage) -> Void)?
        var failure: DatabaseError?
        var isClosed = false
        /// A severe error (class 20 and up) the server sent before ending the connection.
        var fatal: TDSServerMessage?
        var running: Int?
        var operations = 0
        var request = RequestPhase.idle
        var attention: AttentionReason?
        /// The attention packet went out, and its acknowledgement hasn’t been read.
        var awaitingAcknowledgement = false
        var timers: [Task<Void, Never>] = []
        var statistics = SQLServerClientStatistics()
        var requestStarted: ContinuousClock.Instant?
        var requestSent: ContinuousClock.Instant?
    }

    struct Startup: Sendable {
        var id: Int
        var database: String
        var processID: Int
        var place: String
        var tdsVersion: String
        var packetSize: Int
        var login: TDSLogin.Response
        var readOnlyRefusal: (@Sendable (String) -> String?)?
        var commandTimeout: Duration?
    }

    /// Takes over a stream that has just signed in (`splitter` holds whatever arrived after the login response).
    init(stream: any TDSByteStream, splitter: TDSPacketSplitter, startup: Startup) {
        id = startup.id
        database = startup.database
        processID = startup.processID
        place = startup.place
        tlsVersion = stream.tlsVersion
        tdsVersion = startup.tdsVersion
        login = startup.login
        readOnlyRefusal = startup.readOnlyRefusal
        commandTimeout = startup.commandTimeout
        self.stream = stream
        let inbox = TDSInbox()
        self.inbox = inbox
        let state = OSAllocatedUnfairLock(initialState: State(currentDatabase: startup.database, collation: startup.login.collation, packetSize: startup.packetSize))
        self.state = state
        let reader = TDSTokenReader(source: { try await inbox.next() })
        reader.onPacket = { packet in
            let now = ContinuousClock.now
            state.withLock { state in
                state.statistics.packetsReceived += 1
                state.statistics.bytesReceived += packet.payload.count + TDSPackets.headerSize
                if let sent = state.requestSent {
                    state.statistics.serverTime += now - sent
                    state.statistics.roundTrips += 1
                    state.requestSent = nil
                }
            }
        }
        self.reader = reader
        let place = startup.place
        Task.detached {
            await Self.read(stream: stream, splitter: splitter, inbox: inbox, state: state, place: place)
        }
    }

    deinit {
        stream.close()
    }

    // MARK: Reading

    /// Reads packets until the stream ends.
    private static func read(stream: any TDSByteStream, splitter: TDSPacketSplitter, inbox: TDSInbox, state: OSAllocatedUnfairLock<State>, place: String) async {
        var splitter = splitter
        do {
            while true {
                while let packet = try splitter.next() {
                    await inbox.push(packet)
                }
                splitter.append(try await stream.receive())
            }
        } catch {
            let failure: DatabaseError = state.withLock { state in
                if let failure = state.failure { return failure }
                let failure: DatabaseError
                if state.isClosed {
                    failure = .connection(message: "The connection to \(place) was closed.")
                } else if let fatal = state.fatal {
                    failure = .connection(message: "\(place) ended the connection: \(fatal.text)")
                } else if let protocolError = error as? TDSProtocolError {
                    failure = .connection(message: "\(place) sent data PuggleDB couldn’t read (\(protocolError.reason)), so the connection was closed.")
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

    /// A packet is waiting in the inbox (the next token may be read without waiting for the network).
    var hasPacketWaiting: Bool { inbox.hasPacket }

    // MARK: State

    var transactionStatus: RelationalTransactionStatus {
        get async { state.withLock { $0.transactionStatus } }
    }

    var currentDatabase: String {
        get async { state.withLock { $0.currentDatabase } }
    }

    var clientStatistics: SQLServerClientStatistics {
        get async { state.withLock { $0.statistics } }
    }

    /// The database’s collation, for `varchar` parameters.
    var collation: SQLServerCollation? { state.withLock { $0.collation } }

    var transactionDescriptor: UInt64 { state.withLock { $0.transactionDescriptor } }

    /// Whether the connection still works: it hasn’t failed or been closed.
    var isUsable: Bool { state.withLock { $0.failure == nil && !$0.isClosed } }

    /// Whether a pool may lend it again: usable, idle and outside a transaction.
    var isReusable: Bool {
        state.withLock { $0.failure == nil && !$0.isClosed && $0.transactionStatus == .idle && $0.running == nil } && !turns.isLocked
    }

    /// The connection moved to another database (`USE`), so a pool resets it before lending it again.
    var needsReset: Bool { state.withLock { $0.currentDatabase != database } }

    /// Applies a change the server reported, returning what a run streams for it.
    func apply(_ change: TDSEnvironmentChange) -> [RelationalEvent] {
        state.withLock { state in
            switch change {
            case .database(let name):
                guard name != state.currentDatabase else { return [] }
                state.currentDatabase = name
                return [.databaseChanged(name)]
            case .collation(let collation):
                if let collation { state.collation = collation }
                return []
            case .beginTransaction(let descriptor):
                state.transactionDescriptor = descriptor
                state.transactionStatus = .inTransaction
                state.statistics.transactions += 1
                return [.transactionStatus(.inTransaction)]
            case .commitTransaction, .rollbackTransaction, .transactionEnded:
                state.transactionDescriptor = 0
                guard state.transactionStatus != .idle else { return [] }
                state.transactionStatus = .idle
                return [.transactionStatus(.idle)]
            case .packetSize(let size):
                state.packetSize = min(max(size, TDSPackets.minimumSize), TDSPackets.maximumSize)
                return []
            default:
                return []
            }
        }
    }

    /// Marks an open transaction as one that can only be rolled back (error 3930), returning the event for it.
    func markTransactionFailed() -> RelationalEvent? {
        state.withLock { state in
            guard state.transactionStatus == .inTransaction else { return nil }
            state.transactionStatus = .failed
            return .transactionStatus(.failed)
        }
    }

    /// Hands a message to the message handler.
    func deliver(_ message: RelationalMessage) {
        state.withLock { $0.messageHandler }?(message)
    }

    /// Remembers a severe error, which explains the end of the connection that usually follows.
    func noteFatal(_ message: TDSServerMessage) {
        state.withLock { $0.fatal = $0.fatal ?? message }
    }

    /// Counts a finished statement for the client statistics.
    func count(_ done: TDSDone, resultRows: Int?) {
        state.withLock { state in
            if let resultRows {
                state.statistics.selectStatements += 1
                state.statistics.rowsSelected += resultRows
            } else if done.hasCount, TDSDone.changeCommands.contains(done.command) {
                state.statistics.changeStatements += 1
                state.statistics.rowsChanged += Int(done.rowCount)
            }
        }
    }

    // MARK: Operations

    /// Starts an operation, once the caller holds the turn: returns its number. Throws the connection’s failure.
    func beginOperation() throws -> Int {
        let place = place
        let started = state.withLock { state -> Result<Int, DatabaseError> in
            if let failure = state.failure { return .failure(failure) }
            if state.isClosed { return .failure(.connection(message: "The connection to \(place) was closed.")) }
            state.operations += 1
            state.running = state.operations
            state.request = .idle
            state.attention = nil
            state.awaitingAcknowledgement = false
            state.requestStarted = ContinuousClock.now
            return .success(state.operations)
        }
        return try started.get()
    }

    /// Ends operation `number`: its timers stop, its time is counted, and the attention reason (if it was cancelled or
    /// timed out) is returned. The caller releases the turn.
    @discardableResult
    func endOperation(_ number: Int) -> (attention: AttentionReason?, aborted: Bool) {
        let (timers, outcome) = state.withLock { state -> ([Task<Void, Never>], (AttentionReason?, Bool)) in
            guard state.running == number else { return ([], (nil, false)) }
            if let started = state.requestStarted { state.statistics.totalTime += ContinuousClock.now - started }
            let outcome = (state.attention, state.request == .aborted)
            let timers = state.timers
            state.timers = []
            state.running = nil
            state.request = .idle
            state.attention = nil
            state.awaitingAcknowledgement = false
            state.requestStarted = nil
            state.requestSent = nil
            return (timers, outcome)
        }
        for timer in timers { timer.cancel() }
        return outcome
    }

    /// Sends operation `number`’s request, cut into packets of the negotiated size. When it’s cancelled while its
    /// packets are still going out, the rest are dropped and the server is told to ignore the request.
    func sendRequest(_ type: TDSPacketType, payload: [UInt8], firstStatus: TDSPacketStatus = [], operation number: Int) async throws {
        let size = state.withLock { state -> Int in
            state.request = .sending
            return state.packetSize
        }
        let packets = TDSPackets.split(payload, type: type, size: size, firstStatus: firstStatus)
        for (index, packet) in packets.enumerated() {
            if index > 0, state.withLock({ $0.attention != nil }) {
                try await abortRequest(type, packetID: UInt8(truncatingIfNeeded: index + 1), operation: number)
                return
            }
            try await sendPacket(packet, isLast: index == packets.count - 1)
        }
        requestSent(operation: number)
    }

    /// Sends the next packet of a request being streamed (a bulk load’s rows).
    func sendPacket(_ packet: [UInt8], isLast: Bool) async throws {
        do {
            try await stream.send(packet)
        } catch {
            throw fail((error as? DatabaseError) ?? .connection(message: "The connection to \(place) failed: \(error.localizedDescription)"))
        }
        let now = ContinuousClock.now
        state.withLock { state in
            state.statistics.packetsSent += 1
            state.statistics.bytesSent += packet.count
            if isLast { state.requestSent = now }
        }
    }

    /// Ends a request whose packets are partly sent with an empty packet marked IGNORE: the server drops it.
    func abortRequest(_ type: TDSPacketType, packetID: UInt8, operation number: Int) async throws {
        let packet = TDSPackets.header(type: type.rawValue, status: [.endOfMessage, .ignore], length: TDSPackets.headerSize, packetID: packetID)
        state.withLock { $0.request = .aborted }
        try await sendPacket(packet, isLast: true)
    }

    /// Sets how far operation `number`’s request has gone out, for one sent packet by packet (a bulk load’s rows).
    func requestSent(operation number: Int, phase: RequestPhase) {
        state.withLock { state in
            if state.running == number { state.request = phase }
        }
    }

    /// The packet size the server agreed to.
    var packetSize: Int { state.withLock { $0.packetSize } }

    /// The request’s last packet went out; an attention asked for while it was going out follows now.
    func requestSent(operation number: Int) {
        let sendsAttention = state.withLock { state -> Bool in
            guard state.running == number, state.request == .sending else { return false }
            state.request = .sent
            guard state.attention != nil, !state.awaitingAcknowledgement else { return false }
            state.awaitingAcknowledgement = true
            return true
        }
        if sendsAttention { sendAttention(operation: number) }
    }

    /// Asks the server to stop operation `number`: an attention once its request has gone out (or IGNORE while it’s
    /// going out). The first reason counts. Does nothing when that operation isn’t running.
    func requestAttention(operation number: Int, reason: AttentionReason) {
        let sends = state.withLock { state -> Bool in
            guard state.running == number, state.attention == nil else { return false }
            state.attention = reason
            guard state.request == .sent, !state.awaitingAcknowledgement else { return false }
            state.awaitingAcknowledgement = true
            return true
        }
        if sends { sendAttention(operation: number) }
    }

    private func sendAttention(operation number: Int) {
        let stream = stream
        let grace = Task { [weak self] in
            do {
                try await stream.send(TDSPackets.attention)
            } catch {
                return
            }
            self?.state.withLock { $0.statistics.packetsSent += 1 }
            try? await Task.sleep(for: Self.attentionGrace)
            guard !Task.isCancelled, let self, self.state.withLock({ $0.running == number && $0.awaitingAcknowledgement }) else { return }
            self.fail(.connection(message: "\(self.place) didn’t stop the statement when asked, so the connection was closed."))
        }
        state.withLock { $0.timers.append(grace) }
    }

    /// Starts operation `number`’s time limit: when it passes, the operation is cancelled as timed out.
    func startTimer(_ limit: Duration, operation number: Int) {
        let timer = Task { [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            self?.requestAttention(operation: number, reason: .timeout(limit))
        }
        state.withLock { $0.timers.append(timer) }
    }

    /// Whether operation `number` asked for an attention whose acknowledgement it still has to read.
    func awaitsAcknowledgement(_ number: Int) -> Bool {
        state.withLock { $0.running == number && $0.awaitingAcknowledgement }
    }

    /// Whether operation `number` was asked to stop (its events are dropped from then on).
    func isStopping(_ number: Int) -> Bool {
        state.withLock { $0.running == number && $0.attention != nil }
    }

    /// The server acknowledged the attention.
    func acknowledgeAttention(_ number: Int) {
        state.withLock { state in
            if state.running == number { state.awaitingAcknowledgement = false }
        }
    }

    /// Reads what’s left of operation `number`’s response after its stream was dropped (an attention stops it on the
    /// server), then ends it and gives up the turn.
    func abandon(operation number: Int) async {
        requestAttention(operation: number, reason: .cancel)
        do {
            while true {
                if reader.isMessageComplete {
                    guard awaitsAcknowledgement(number) else { break }
                    reader.beginMessage()
                    continue
                }
                guard let token = try await reader.nextToken(rows: .skip) else { continue }
                switch token {
                case .environment(let change): _ = apply(change)
                case .message(let message): deliver(message.relationalMessage)
                case .done(let done) where done.status.contains(.attention): acknowledgeAttention(number)
                default: break
                }
            }
        } catch {
            fail(Self.readFailure(error, place: place))
        }
        endOperation(number)
        turns.release()
    }

    /// A reader failure as the connection reports it.
    static func readFailure(_ error: any Error, place: String) -> DatabaseError {
        if let protocolError = error as? TDSProtocolError {
            return .connection(message: "\(place) sent data PuggleDB couldn’t read (\(protocolError.reason)), so the connection was closed.")
        }
        return (error as? DatabaseError) ?? .connection(message: "The connection to \(place) failed: \(error.localizedDescription)")
    }

    /// Marks the connection as broken and closes it.
    @discardableResult
    func fail(_ error: DatabaseError) -> DatabaseError {
        let failure = state.withLock { state -> DatabaseError in
            if state.failure == nil { state.failure = error }
            return state.failure ?? error
        }
        stream.close()
        inbox.fail(failure)
        return failure
    }

    // MARK: SQLServerConnection

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        let operation = TDSRunOperation(connection: self, request: parameters.isEmpty ? .batch(sql) : .executeSQL(sql, parameters), options: options)
        return AsyncThrowingStream(unfolding: { try await operation.next() })
    }

    func callProcedure(_ name: String, parameters: [SQLServerParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        let operation = TDSRunOperation(connection: self, request: .procedure(name, parameters), options: options)
        return AsyncThrowingStream(unfolding: { try await operation.next() })
    }

    /// Runs PuggleDB’s own SQL (never refused on a read-only connection) and gathers it; a statement’s error is thrown
    /// as `SQLServerError`. `reset` sends the batch with RESETCONNECTION, so the session is reset before it runs.
    func runInternal(_ sql: String, reset: Bool = false, options: RelationalExecuteOptions = RelationalExecuteOptions()) async throws -> [RelationalResult] {
        let operation = TDSRunOperation(connection: self, request: .internal(sql, reset: reset), options: options)
        var collector = RelationalResultCollector(clock: nil)
        for try await event in AsyncThrowingStream(unfolding: { try await operation.next() }) {
            collector.add(event)
        }
        if let error = collector.firstError { throw SQLServerError(error) }
        return collector.finish()
    }

    /// The columns of `sql`’s first result set, as TDS describes them (types with their collations, and flags such as
    /// identity), for the client’s own use: a bulk load learns its table’s columns this way.
    func describe(_ sql: String) async throws -> [TDSColumn] {
        let captured = LockedValue<[TDSColumn]?>(nil)
        let operation = TDSRunOperation(connection: self, request: .internal(sql, reset: false), options: RelationalExecuteOptions()) { columns in
            captured.withLock { $0 = $0 ?? columns }
        }
        var collector = RelationalResultCollector(clock: nil)
        for try await event in AsyncThrowingStream(unfolding: { try await operation.next() }) {
            collector.add(event)
        }
        if let error = collector.firstError { throw SQLServerError(error) }
        return captured.value ?? []
    }

    func apply(_ options: SQLServerSessionOptions) async throws {
        _ = try await runInternal(options.setStatements.joined(separator: " "))
    }

    func reset() async throws {
        _ = try await runInternal(Self.sessionDefaults, reset: true)
        let database = database
        state.withLock { state in
            state.transactionDescriptor = 0
            state.transactionStatus = .idle
            state.currentDatabase = database
        }
    }

    func cancel() async {
        guard let running = state.withLock({ $0.running }) else { return }
        requestAttention(operation: running, reason: .cancel)
    }

    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async {
        state.withLock { $0.messageHandler = handler }
    }

    /// Closes the connection at once; the server rolls back a transaction left open. Operations still running fail.
    func close() async {
        closeNow()
    }

    func closeNow() {
        let place = place
        state.withLock { $0.isClosed = true }
        stream.close()
        inbox.fail(.connection(message: "The connection to \(place) was closed."))
    }

    // MARK: Parameters

    /// A statement’s parameter for sp_executesql: named as given (with "@"), or `@P1`… by position; sent as its
    /// type’s `nativeID` says, else its type name, else its category.
    func rpcParameter(_ parameter: RelationalParameter, position: Int) throws -> TDSRPCParameter {
        let name = parameter.name.map { $0.hasPrefix("@") ? $0 : "@" + $0 } ?? "@P\(position + 1)"
        var type: TDSTypeInfo
        if let declared = parameter.type {
            if let native = TDSTypeInfo(nativeID: declared.nativeID) {
                type = native
            } else if let named = TDSTypeNames.typeInfo(forName: declared.name, collation: collation) {
                type = named
            } else {
                type = TDSValues.parameterType(for: parameter.value, category: declared.category)
            }
        } else {
            type = TDSValues.parameterType(for: parameter.value, category: .text)
        }
        type = sendable(type, value: parameter.value)
        return TDSRPCParameter(name: name, type: type, value: try encode(parameter.value, as: type, name: name))
    }

    /// A procedure’s parameter, by its T-SQL type name.
    func rpcParameter(_ parameter: SQLServerParameter) throws -> TDSRPCParameter {
        guard let declared = TDSTypeNames.typeInfo(forName: parameter.typeName, collation: collation) else {
            throw DatabaseError.invalidWrite(message: "“\(parameter.typeName)” isn’t a type PuggleDB can send for \(parameter.name).")
        }
        let name = parameter.name.hasPrefix("@") ? parameter.name : "@" + parameter.name
        let type = sendable(declared, value: parameter.value)
        return TDSRPCParameter(name: name, type: type, value: try encode(parameter.value, as: type, name: name), isOutput: parameter.isOutput)
    }

    /// The type a parameter goes as: the `…N` form, the database’s collation for text, and nvarchar for types better
    /// sent as text (CLR types, json and vector, which the server converts from their canonical text).
    private func sendable(_ type: TDSTypeInfo, value: String?) -> TDSTypeInfo {
        var type = type.forSending
        switch type.type {
        case .udt, .json, .vector, .sqlVariant, .nText:
            type = TDSTypeInfo(type: .nVarChar, length: TDSTypeInfo.maxLength, collation: collation, isPLP: true)
        case .text:
            type = TDSTypeInfo(type: .bigVarChar, length: TDSTypeInfo.maxLength, collation: type.collation ?? collation, isPLP: true)
        case .image:
            type = TDSTypeInfo(type: .bigVarBinary, length: TDSTypeInfo.maxLength, isPLP: true)
        case .bigBinary where type.isRowVersion || type.userType == TDSTypeInfo.rowVersionUserType:
            type = TDSTypeInfo(type: .bigBinary, length: 8)
        default:
            break
        }
        if type.type.hasCollation, type.collation == nil || type.collation?.isRaw == true { type.collation = collation }
        return type
    }

    private func encode(_ value: String?, as type: TDSTypeInfo, name: String) throws -> [UInt8]? {
        guard let value else { return nil }
        do {
            return try TDSValues.encode(value, as: type)
        } catch let error as TDSValueError {
            throw DatabaseError.invalidWrite(message: "\(name): \(error.message)")
        }
    }

    // MARK: Read-only

    /// Why a read-only connection refuses `sql`, or nil when it may run.
    func refusal(for sql: String) -> String? {
        readOnlyRefusal?(sql)
    }

    /// Why a read-only connection refuses to call `procedure`: only SQL Server’s own procedures that read are allowed.
    func refusal(forProcedure procedure: String, parameters: [SQLServerParameter]) -> String? {
        guard readOnlyRefusal != nil else { return nil }
        let bare = procedure.split(separator: ".").last.map(String.init) ?? procedure
        let name = bare.trimmingCharacters(in: CharacterSet(charactersIn: "[]\"")).lowercased()
        if SQLServerStatementSafety.readOnlyProcedures.contains(name) {
            let updates = name == "sp_spaceused" && parameters.contains {
                $0.name.lowercased() == "@updateusage" && $0.value?.trimmingCharacters(in: .whitespaces).lowercased() == "true"
            }
            if !updates { return nil }
        }
        return "This connection is read-only, so it can’t run the procedure \(procedure): only SQL Server’s own procedures that read are allowed."
    }
}
