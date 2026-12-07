import Foundation
import os

/// One signed-in connection to MySQL: queries with their results streamed as they arrive, prepared statements for
/// runs with parameters, `LOAD DATA LOCAL INFILE` from the registered provider, warnings, session settings, resets,
/// pings and cancels.
///
/// A reader task takes the server’s packets as they come into a bounded inbox; the operation running reads its
/// response from there as its stream is iterated, so a slow consumer slows the server rather than filling memory.
/// Operations take turns in order. Stopping an operation (a cancel, its time limit, its stream dropped, or closing the
/// connection) sends `KILL QUERY` on a short side connection, and the operation reads on until its response ends, so the
/// connection stays usable; a server that doesn’t end it within `stopGrace` gets the connection closed. The turn ends only
/// once a `KILL QUERY` that went out was answered: one still on its way could stop the next operation instead. Where
/// PuggleDB can’t be sure `KILL QUERY` would reach this connection (`MySQLStopRefusal`), it closes the connection instead,
/// and the operation ends saying why.
final class MySQLClientConnection: MySQLConnection {
    /// How long a stopped operation may take to end before the connection is closed instead.
    static let stopGrace = Duration.seconds(15)
    /// How long closing the connection waits for the statement it stops to be stopped on the server.
    static let closeGrace = Duration.seconds(2)

    /// What a session’s connections share: how to stop a statement on a side connection, and who hears about signs of
    /// a failover.
    struct Hooks: Sendable {
        /// Stops the statement running on a connection (`KILL QUERY`, or Aurora’s `rds_kill_query`), unless the stop is
        /// withdrawn before that goes out, or refused (`MySQLStatementStop.refuse`); returns once the server has answered,
        /// or can’t be asked.
        var killQuery: (@Sendable (MySQLStatementStop) async -> Void)?
        /// Who hears about a failover’s signs, read when one shows: the session fills it in once it exists, so its
        /// first connection hears too.
        var watch: LockedValue<MySQLFailoverWatch>?

        init(killQuery: (@Sendable (MySQLStatementStop) async -> Void)? = nil, watch: LockedValue<MySQLFailoverWatch>? = nil) {
            self.killQuery = killQuery
            self.watch = watch
        }
    }

    /// Why an operation was asked to stop.
    enum StopReason: Sendable {
        case cancel
        case timeout(Duration)
        /// Its stop was refused, and the connection closed instead, with this sentence (`MySQLStopRefusal`).
        case refused(String)

        var error: any Error {
            switch self {
            case .cancel:
                CancellationError()
            case .timeout(let limit):
                MySQLServerError(code: 3024, sqlState: "HY000",
                                 message: "The statement ran longer than \(limit.wholeSecondsText), so PuggleDB stopped it.", isTimeout: true)
            case .refused(let message):
                DatabaseError.connection(message: message)
            }
        }
    }

    let id: Int
    /// The database it was opened to; empty for none.
    let database: String
    let connectionID: UInt32
    /// "db.example.com:3306", for errors.
    let place: String
    let tlsVersion: String?
    let tlsCipher: String?
    /// The capabilities both sides have.
    let capabilities: MySQLCapabilities
    let greeting: MySQLGreeting
    /// A read-only profile’s check of a statement (`MySQLStatementSafety.refusal(forStatement:)`); nil allows
    /// everything.
    let readOnlyRefusal: (@Sendable (String) -> String?)?
    /// How long a statement may run when its options don’t say; nil for no limit.
    let commandTimeout: Duration?
    /// The profile allows `LOAD DATA LOCAL INFILE`.
    let allowsLocalFiles: Bool
    /// Whether the server is Amazon Aurora, as its facts say once read (before that, as the profile’s kind says): its
    /// errors’ advice names Aurora’s ways only then.
    let serverIsAurora: @Sendable () -> Bool
    /// Whether the server is Amazon RDS for MySQL, as its facts say once read (before that, as the host’s name says): its
    /// errors’ advice names its parameter group.
    let serverIsAmazonRDS: @Sendable () -> Bool
    /// A MariaDB connection’s: its errors’ advice names MariaDB and its statements.
    let isMariaDB: Bool
    /// The account it’s signed in as, as `CURRENT_USER()` names it; empty until the server’s facts are read.
    let account: @Sendable () -> String
    /// The geographic spatial reference systems the server defines beyond MySQL’s own, once read (MySQL’s own alone
    /// before that): its spatial values are read and sent in their axis order.
    let spatialSystems: @Sendable () -> MySQLSpatialSystems
    /// The statements that put a new (or reset) connection in the profile’s settings.
    let setupStatements: [String]
    let hooks: Hooks
    let turns = MySQLOperationLock()
    /// Which server it reached, as a session’s connection says right after its sign-in
    /// (`MySQLConnectionFactory.identityQuery`): connection IDs are each server’s own. Nil when it didn’t say.
    let server = LockedValue<String?>(nil)
    /// Whether that server knows it by `connectionID`, the number `KILL QUERY` takes, as it said with `server`
    /// (`CONNECTION_ID()`): false when it didn’t say, and behind something that numbers connections its own way, such as a
    /// proxy.
    let keepsNumbers = LockedValue(false)
    /// `keepsNumbers`, as the app sees it.
    var keepsConnectionID: Bool { keepsNumbers.value }
    private let stream: any MySQLByteStream
    private let inbox: MySQLInbox
    private let state: OSAllocatedUnfairLock<State>

    private struct State: Sendable {
        var currentDatabase: String
        var serverStatus: MySQLServerStatus
        var transactionStatus = RelationalTransactionStatus.idle
        var messageHandler: (@Sendable (RelationalMessage) -> Void)?
        var fetchesWarnings = false
        var localFileProvider: (@Sendable (String) async throws -> AsyncThrowingStream<Data, any Error>)?
        var failure: DatabaseError?
        var isClosed = false
        var running: Int?
        var operations = 0
        var stop: StopReason?
        /// The stop asked for the operation running, and its request to the server on its way.
        var kill: (stop: MySQLStatementStop, request: Task<Void, Never>)?
        /// The local file the operation running sends the server (`sendingFile(_:operation:)`), until the packet that ends
        /// it is about to go out.
        var sendingFile: String?
        var timers: [Task<Void, Never>] = []
        /// The server ended the connection itself, with this error (4031 for an idle connection, 1053 for a shutdown).
        var farewell: MySQLErrorPacket?
        /// A failover sign was already given for this connection.
        var signalled = false
        /// A send found the connection lost before anything else had ended it: the reader tells the session, as when it
        /// notices first, once it has read what arrived before the loss (an idle farewell keeps it quiet).
        var lostOnSend = false
        /// A pool must not lend it again.
        var isRetired = false
        /// The sequence ID the next packet of a reply must have: one on from the last packet sent, then from each that came.
        var nextReply: UInt8 = 1
    }

    struct Startup: Sendable {
        var id: Int
        var database: String
        var place: String
        var currentDatabase: String
        var status: MySQLServerStatus
        var readOnlyRefusal: (@Sendable (String) -> String?)?
        var commandTimeout: Duration?
        var allowsLocalFiles: Bool
        var setupStatements: [String]
        var spatialSystems: @Sendable () -> MySQLSpatialSystems = { .builtIn }
        var hooks: Hooks
        var serverIsAurora: @Sendable () -> Bool = { false }
        var account: @Sendable () -> String = { "" }
        var serverIsAmazonRDS: @Sendable () -> Bool = { false }
        var isMariaDB = false
    }

    /// Takes over a stream that has just signed in (`leftover` holds whatever arrived after the sign-in’s OK).
    init(stream: any MySQLByteStream, leftover: [UInt8], startup: Startup) {
        id = startup.id
        database = startup.database
        connectionID = stream.greeting.connectionID
        place = startup.place
        tlsVersion = stream.tlsVersion
        tlsCipher = stream.tlsCipher
        capabilities = stream.capabilities
        greeting = stream.greeting
        readOnlyRefusal = startup.readOnlyRefusal
        commandTimeout = startup.commandTimeout
        allowsLocalFiles = startup.allowsLocalFiles
        serverIsAurora = startup.serverIsAurora
        account = startup.account
        serverIsAmazonRDS = startup.serverIsAmazonRDS
        isMariaDB = startup.isMariaDB
        setupStatements = startup.setupStatements
        hooks = startup.hooks
        spatialSystems = startup.spatialSystems
        self.stream = stream
        let inbox = MySQLInbox()
        self.inbox = inbox
        let state = OSAllocatedUnfairLock(initialState: State(currentDatabase: startup.currentDatabase, serverStatus: startup.status))
        self.state = state
        let place = startup.place
        let hooks = startup.hooks
        Task.detached {
            await Self.read(stream: stream, leftover: leftover, inbox: inbox, state: state, place: place, hooks: hooks)
        }
    }

    deinit {
        stream.close()
    }

    // MARK: Reading

    /// Reads packets until the stream ends. An error that arrives while nothing runs is the server ending the connection
    /// (4031 or 1053, say): it ends the connection there, as the close that follows may not be heard until something is
    /// sent, and a pool would lend the connection meanwhile. A connection lost from under PuggleDB is a failover’s sign,
    /// which the session hears from here once, whether the stream’s end or a send noticed it first (`lose(_:)`).
    private static func read(stream: any MySQLByteStream, leftover: [UInt8], inbox: MySQLInbox, state: OSAllocatedUnfairLock<State>, place: String,
                             hooks: Hooks) async {
        var assembler = MySQLPacketAssembler()
        assembler.append(leftover)
        do {
            while true {
                while let packet = try assembler.next() {
                    let arrival = state.withLock { state -> Arrival in
                        if state.running != nil {
                            // Numbered on from the last packet, as MySQL’s own client checks.
                            if packet.firstSequenceID == state.nextReply {
                                state.nextReply = packet.sequenceID &+ 1
                                return .response
                            }
                            // An error out of turn is the server ending the connection before it read the command.
                            guard packet.isError, let error = try? MySQLErrorPacket(packet.payload) else { return .misnumbered(due: state.nextReply) }
                            state.farewell = error
                            return .farewell
                        }
                        guard packet.isError, let error = try? MySQLErrorPacket(packet.payload) else { return .stray }
                        state.farewell = error
                        return .farewell
                    }
                    switch arrival {
                    case .response: await inbox.push(packet)
                    case .stray: continue
                    case .farewell: throw ServerEnded()
                    case .misnumbered(let due): throw MySQLProtocolError("a reply was numbered \(packet.firstSequenceID) where \(due) was due")
                    }
                }
                assembler.append(try await stream.receive())
            }
        } catch {
            let (failure, signals) = state.withLock { state -> (DatabaseError, Bool) in
                if let failure = state.failure { return (failure, state.lostOnSend && Self.signsLoss(&state)) }
                let failure: DatabaseError
                if state.isClosed {
                    failure = .connection(message: "The connection to \(place) was closed.")
                } else if let farewell = state.farewell {
                    failure = .connection(message: "\(place) ended the connection: \(farewell.message)")
                } else if let protocolError = error as? MySQLProtocolError {
                    failure = .connection(message: "\(place) sent data PuggleDB couldn’t read (\(protocolError.reason)), so the connection was closed.")
                } else {
                    failure = (error as? DatabaseError) ?? .connection(message: "The connection to \(place) failed: \(error.localizedDescription)")
                }
                state.failure = failure
                return (failure, Self.signsLoss(&state))
            }
            stream.close()
            inbox.fail(failure)
            if signals { hooks.watch?.value.sign?(.lostConnection) }
        }
    }

    /// ER_CLIENT_INTERACTION_TIMEOUT: the server ended the connection because it was idle for too long (`wait_timeout`).
    private static let idleTimeoutCode = 4031

    /// Whether the connection’s loss is a failover’s sign for the session, which hears it once: not when PuggleDB closed
    /// the connection, and not when the server ended it for being idle, which says nothing about the others. Marks it
    /// heard.
    private static func signsLoss(_ state: inout State) -> Bool {
        guard !state.isClosed, !state.signalled, state.farewell?.code != idleTimeoutCode else { return false }
        state.signalled = true
        return true
    }

    /// What a packet the reader takes is: part of the running operation’s response, a stray packet between commands, the
    /// error the server ends the connection with, or a reply numbered other than `due`.
    private enum Arrival { case response, stray, farewell, misnumbered(due: UInt8) }

    /// The server ended the connection with an error between commands.
    private struct ServerEnded: Error {}

    /// A packet is waiting in the inbox (the next one may be read without waiting for the network).
    var hasPacketWaiting: Bool { inbox.hasPacket }

    /// The next packet of the running operation’s response.
    func nextPacket() async throws -> MySQLPacket {
        try await inbox.next()
    }

    // MARK: State

    var transactionStatus: RelationalTransactionStatus {
        get async { state.withLock { $0.transactionStatus } }
    }

    var currentDatabase: String {
        get async { state.withLock { $0.currentDatabase } }
    }

    var serverStatus: MySQLServerStatus {
        get async { state.withLock { $0.serverStatus } }
    }

    var fetchesWarnings: Bool {
        get async { state.withLock { $0.fetchesWarnings } }
    }

    func setFetchesWarnings(_ fetches: Bool) async {
        state.withLock { $0.fetchesWarnings = fetches }
    }

    /// Whether `SHOW WARNINGS` follows statements that leave warnings.
    var isFetchingWarnings: Bool { state.withLock { $0.fetchesWarnings } }

    func setLocalFileProvider(_ provider: (@Sendable (String) async throws -> AsyncThrowingStream<Data, any Error>)?) async {
        state.withLock { $0.localFileProvider = provider }
    }

    /// The database it works in now, read without waiting.
    var currentDatabaseNow: String { state.withLock { $0.currentDatabase } }

    /// Whether the connection still works: it hasn’t failed or been closed.
    var isUsable: Bool { state.withLock { $0.failure == nil && !$0.isClosed } }

    /// Whether an operation runs on it.
    var isRunning: Bool { state.withLock { $0.running != nil } }

    /// Whether a pool may lend it again: usable, not retired, idle and outside a transaction.
    var isReusable: Bool {
        state.withLock { $0.failure == nil && !$0.isClosed && !$0.isRetired && $0.transactionStatus == .idle && $0.running == nil } && !turns.isLocked
    }

    /// Applies an OK or EOF packet’s status and session changes, returning what a run streams for them.
    func apply(status: MySQLServerStatus, changes: [MySQLSessionChange] = []) -> [RelationalEvent] {
        state.withLock { state in
            var events: [RelationalEvent] = []
            state.serverStatus = status
            for change in changes {
                if case .schema(let name) = change, !ScalarName.same(name, state.currentDatabase) {
                    state.currentDatabase = name
                    events.append(.databaseChanged(name))
                }
            }
            let transaction: RelationalTransactionStatus = status.contains(.inTransaction) ? .inTransaction : .idle
            if transaction != state.transactionStatus {
                state.transactionStatus = transaction
                events.append(.transactionStatus(transaction))
            }
            return events
        }
    }

    /// Hands a message to the message handler.
    func deliver(_ message: RelationalMessage) {
        state.withLock { $0.messageHandler }?(message)
    }

    /// Notes an error the server sent: a read-only refusal on a connection meant for the writer is a sign of a
    /// failover, which the session hears once.
    func noteServerError(_ error: MySQLErrorPacket) {
        guard let watch = hooks.watch?.value, watch.expectsWriter, MySQLServerError.readOnlyCodes.contains(error.code) else { return }
        let signals = state.withLock { state -> Bool in
            guard !state.signalled else { return false }
            state.signalled = true
            return true
        }
        if signals { watch.sign?(.readOnlyWriter) }
    }

    /// Whether the server last said a transaction is open.
    var isInTransaction: Bool { state.withLock { $0.transactionStatus == .inTransaction } }

    /// What an error inside a transaction did to it, which its packet doesn’t say: a deadlock (1213) rolled all of it back,
    /// and for any other the server has to be asked (`readStatus`): a lock wait timeout (1205) ends it or not, as
    /// `innodb_rollback_on_timeout` says.
    func transactionEvents(after error: MySQLErrorPacket) -> (events: [RelationalEvent], asksServer: Bool) {
        guard isInTransaction else { return ([], false) }
        guard error.code == 1213 else { return ([], true) }
        var status = state.withLock { $0.serverStatus }
        status.remove(.inTransaction)
        return (apply(status: status), false)
    }

    /// Reads the session’s status flags again with a ping, within the running operation; returns what a run streams for
    /// what changed.
    func readStatus() async throws -> [RelationalEvent] {
        try await send([MySQLCommand.ping.rawValue], sequenceID: 0)
        let packet = try await nextPacket()
        guard packet.isOK else { return [] }
        let ok = try MySQLOK(packet.payload, capabilities: capabilities)
        return apply(status: ok.status, changes: ok.sessionChanges)
    }

    /// The provider for the server’s `LOCAL INFILE` requests, when the profile allows them.
    var localFileProvider: (@Sendable (String) async throws -> AsyncThrowingStream<Data, any Error>)? {
        guard allowsLocalFiles else { return nil }
        return state.withLock { $0.localFileProvider }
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
            state.stop = nil
            state.kill = nil
            state.sendingFile = nil
            return .success(state.operations)
        }
        return try started.get()
    }

    /// Ends operation `number`: its timers stop, and why it was stopped (if it was) is returned. A `KILL QUERY` asked for
    /// it that hasn’t gone out is withdrawn; one that has is waited for, so it can’t stop the next operation. (A connection
    /// that has been closed or has failed has no next operation, and its statement may still run: its `KILL QUERY` goes
    /// on.) The caller releases the turn.
    @discardableResult
    func endOperation(_ number: Int) async -> StopReason? {
        let (timers, stop, kill) = state.withLock { state -> ([Task<Void, Never>], StopReason?, (stop: MySQLStatementStop, request: Task<Void, Never>)?) in
            guard state.running == number else { return ([], nil, nil) }
            let timers = state.timers
            let stop = state.stop
            let kill = state.failure == nil && !state.isClosed ? state.kill : nil
            state.timers = []
            state.running = nil
            state.stop = nil
            state.kill = nil
            state.sendingFile = nil
            return (timers, stop, kill)
        }
        for timer in timers { timer.cancel() }
        if let kill, !kill.stop.withdraw() { await kill.request.value }
        return stop
    }

    /// Sends one logical packet numbered from `sequenceID`; returns the next number.
    @discardableResult
    func send(_ payload: [UInt8], sequenceID: UInt8) async throws -> UInt8 {
        let (bytes, next) = MySQLPackets.frame(payload, sequenceID: sequenceID)
        try await sendRaw(bytes)
        return next
    }

    /// Sends bytes already framed as packets; the reply goes on numbering from the last of them.
    func sendRaw(_ bytes: [UInt8]) async throws {
        if let last = MySQLPacket.lastSequenceID(in: bytes) { state.withLock { $0.nextReply = last &+ 1 } }
        do {
            try await stream.send(bytes)
        } catch {
            throw lose((error as? DatabaseError) ?? .connection(message: "The connection to \(place) failed: \(error.localizedDescription)"))
        }
    }

    /// A send found the connection lost: marks it broken and closes it, as `fail(_:)` does. When nothing had ended it
    /// before, the reader then tells the session it was lost, as when the stream’s end shows it first, so a send that
    /// notices first, before the reader has run, doesn’t keep the session from hearing.
    private func lose(_ error: DatabaseError) -> DatabaseError {
        let failure = state.withLock { state -> DatabaseError in
            if let failure = state.failure { return failure }
            state.failure = error
            state.lostOnSend = true
            return error
        }
        stream.close()
        inbox.fail(failure)
        return failure
    }

    /// Asks the server to stop the operation running (operation `number`, when one is given): `KILL QUERY` on a side
    /// connection, once; the first reason counts. Returns the request on its way, which ends once the server has answered
    /// or can’t be asked, or, the stop refused, once the connection is closed instead; nil when that operation isn’t
    /// running.
    @discardableResult
    func requestStop(operation number: Int? = nil, reason: StopReason) -> Task<Void, Never>? {
        let target = (id: connectionID, server: server.value, keepsNumbers: keepsNumbers.value, remote: stream.remote)
        let killQuery = hooks.killQuery
        let (request, started) = state.withLock { state -> (Task<Void, Never>?, Int?) in
            guard let running = state.running, number == nil || number == running else { return (nil, nil) }
            if state.stop == nil { state.stop = reason }
            if let kill = state.kill { return (kill.request, nil) }
            let stop = MySQLStatementStop(connectionID: target.id, server: target.server, keepsNumbers: target.keepsNumbers, remote: target.remote)
            let request = Task { [weak self] in
                if let killQuery { await killQuery(stop) }
                if let refusal = stop.refusal { self?.refuseStop(refusal, operation: running) }
            }
            state.kill = (stop, request)
            return (request, running)
        }
        guard let request, let started else { return request }
        let grace = Task { [weak self] in
            await request.value
            try? await Task.sleep(for: Self.stopGrace)
            guard !Task.isCancelled, let self, self.state.withLock({ $0.running == started }) else { return }
            self.fail(.connection(message: "\(self.place) didn’t stop the statement when asked, so the connection was closed."))
        }
        state.withLock { $0.timers.append(grace) }
        return request
    }

    /// Closes the connection when operation `number` still runs and its stop was refused: the statement may run on (unless
    /// it was sending a local file, which is then left unended), so the operation ends as the connection does, saying why
    /// (after a time limit, that it ran past it).
    private func refuseStop(_ refusal: MySQLStopRefusal, operation number: Int) {
        let place = place
        let failure = state.withLock { state -> DatabaseError? in
            guard state.running == number, state.failure == nil, !state.isClosed else { return nil }
            var message = refusal.sentence(place: place, loadingFile: state.sendingFile)
            if case .timeout(let limit) = state.stop { message = "The statement ran longer than \(limit.wholeSecondsText). " + message }
            state.stop = .refused(message)
            return .connection(message: message)
        }
        if let failure { fail(failure) }
    }

    /// Notes that operation `number` sends the server the local file `name`: a stop refused while it’s sent closes the
    /// connection with the file unended, and says so (`MySQLStopRefusal.sentence(place:loadingFile:)`).
    func sendingFile(_ name: String, operation number: Int) {
        state.withLock { state in
            if state.running == number { state.sendingFile = name }
        }
    }

    /// Whether operation `number` may end the file it sends, with the empty packet: nil, and from then on a refused stop
    /// says the statement may run to its end. Otherwise the error the operation ends with: its stop was refused meanwhile,
    /// and the connection is closed with the file unended.
    func endingFile(operation number: Int) -> DatabaseError? {
        state.withLock { state in
            if let failure = state.failure { return failure }
            if case .refused(let message) = state.stop { return .connection(message: message) }
            if state.running == number { state.sendingFile = nil }
            return nil
        }
    }

    /// Stops operation `number` while it sends a local file, which the server would keep what it has of were the file
    /// ended, and waits for the stop: nil once the server has stopped the statement (its `KILL QUERY` answered), and the
    /// file may be ended. Otherwise the connection is closed with the file left unended, so the statement can’t finish
    /// (`MySQLRunOperation.unendedFile`), and the error the operation ends with is returned: the stop’s refusal
    /// (`MySQLStopRefusal`), or else `unstopped` (after a time limit, saying it ran past it).
    func stopSendingFile(operation number: Int, unstopped: String) async -> DatabaseError? {
        await requestStop(operation: number, reason: .cancel)?.value
        let place = place
        let (failure, closes) = state.withLock { state -> (DatabaseError?, Bool) in
            if let failure = state.failure { return (failure, false) }
            if state.isClosed { return (.connection(message: "The connection to \(place) was closed."), false) }
            guard state.running == number, state.kill?.stop.isAnswered != true else { return (nil, false) }
            var message = unstopped
            if case .timeout(let limit) = state.stop { message = "The statement ran longer than \(limit.wholeSecondsText). " + message }
            state.stop = .refused(message)
            return (.connection(message: message), true)
        }
        if closes, let failure { fail(failure) }
        return failure
    }

    /// Starts operation `number`’s time limit: when it passes, the operation is stopped as timed out.
    func startTimer(_ limit: Duration, operation number: Int) {
        let timer = Task { [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            self?.requestStop(operation: number, reason: .timeout(limit))
        }
        state.withLock { $0.timers.append(timer) }
    }

    /// Whether operation `number` was asked to stop (its events are dropped from then on).
    func isStopping(_ number: Int) -> Bool {
        state.withLock { $0.running == number && $0.stop != nil }
    }

    /// Reads what’s left of operation `number`’s response after its stream was dropped (the statement is stopped on the
    /// server first), then ends it and gives up the turn.
    func abandon(operation number: Int, tracker: MySQLResponseTracker, statementID: UInt32?) async {
        requestStop(operation: number, reason: .cancel)
        var tracker = tracker
        do {
            if try await drain(&tracker) { _ = try await readStatus() }
            if let statementID { try await closeStatement(statementID) }
        } catch {
            fail(Self.readFailure(error, place: place))
        }
        await endOperation(number)
        turns.release()
    }

    /// Reads a response to its end without keeping anything: a refused `LOCAL INFILE` request is answered with an
    /// empty file, and status flags are kept current. Returns whether an error left them to be read again (`readStatus`).
    private func drain(_ tracker: inout MySQLResponseTracker) async throws -> Bool {
        var asksServer = false
        while !tracker.isFinished {
            let packet = try await nextPacket()
            switch try tracker.consume(packet, readsColumns: false) {
            case .ok(let ok):
                _ = apply(status: ok.status, changes: ok.sessionChanges)
            case .endOfRows(let status, _, let ok):
                _ = apply(status: status, changes: ok?.sessionChanges ?? [])
            case .localFile:
                try await send([], sequenceID: packet.sequenceID &+ 1)
            case .error(let error):
                noteServerError(error)
                asksServer = transactionEvents(after: error).asksServer
            case .columnCount, .column, .columnsEnded, .row:
                break
            }
        }
        return asksServer
    }

    /// Closes a prepared statement (COM_STMT_CLOSE, which has no reply).
    func closeStatement(_ statementID: UInt32) async throws {
        var writer = MySQLWriter(capacity: 5)
        writer.write(MySQLCommand.statementClose.rawValue)
        writer.writeUInt32(statementID)
        try await send(writer.bytes, sequenceID: 0)
    }

    /// A reader failure as the connection reports it.
    static func readFailure(_ error: any Error, place: String) -> DatabaseError {
        if let protocolError = error as? MySQLProtocolError {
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

    /// Marks the connection as one a pool must not lend again (a failover left it on a reader, or it’s in a database its
    /// pool can’t go back from). Whoever has it goes on with it: the server answers for itself.
    func retire() {
        state.withLock { $0.isRetired = true }
    }

    // MARK: MySQLConnection

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        let request: MySQLRunOperation.Request = parameters.isEmpty ? .query(sql) : .prepared(sql, parameters)
        let operation = MySQLRunOperation(connection: self, request: request, options: options)
        return AsyncThrowingStream(unfolding: { try await operation.next() })
    }

    /// Gathers a run, read straight from its operation: a stream ends without an error in a cancelled task, whatever became
    /// of the statement, and here what it ends as is what the server answered.
    func execute(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) async throws -> [RelationalResult] {
        let request: MySQLRunOperation.Request = parameters.isEmpty ? .query(sql) : .prepared(sql, parameters)
        let operation = MySQLRunOperation(connection: self, request: request, options: options)
        var collector = RelationalResultCollector()
        while let event = try await operation.next() { collector.add(event) }
        if let error = collector.firstError { throw RelationalStatementError(error) }
        return collector.finish()
    }

    /// Runs PuggleDB’s own SQL (never refused on a read-only connection) and gathers it; a statement’s error is thrown
    /// as `MySQLServerError`.
    func runInternal(_ sql: String, parameters: [RelationalParameter] = [], options: RelationalExecuteOptions = RelationalExecuteOptions()) async throws
        -> [RelationalResult] {
        let operation = MySQLRunOperation(connection: self, request: .internal(sql, parameters), options: options)
        var collector = RelationalResultCollector(clock: nil)
        while let event = try await operation.next() { collector.add(event) }
        if let error = collector.firstError {
            throw MySQLServerError(code: error.number ?? 0, sqlState: error.code.isEmpty ? "HY000" : error.code, message: error.message)
        }
        return collector.finish()
    }

    /// Sends a command whose reply is one OK or error packet (COM_PING, COM_INIT_DB, COM_RESET_CONNECTION), and returns
    /// the OK. Throws the server’s error as `MySQLServerError`.
    @discardableResult
    func runCommand(_ command: MySQLCommand, argument: [UInt8] = []) async throws -> MySQLOK {
        try await turns.acquire()
        let number: Int
        do {
            number = try beginOperation()
        } catch {
            turns.release()
            throw error
        }
        do {
            try await send([command.rawValue] + argument, sequenceID: 0)
            let packet = try await nextPacket()
            if packet.isError {
                let error = try MySQLErrorPacket(packet.payload)
                await endOperation(number)
                turns.release()
                throw error.serverError
            }
            guard packet.isOK else { throw MySQLProtocolError("a command’s reply was neither OK nor an error") }
            let ok = try MySQLOK(packet.payload, capabilities: capabilities)
            _ = apply(status: ok.status, changes: ok.sessionChanges)
            await endOperation(number)
            turns.release()
            return ok
        } catch let error as MySQLServerError {
            throw error
        } catch {
            let failure = fail(Self.readFailure(error, place: place))
            await endOperation(number)
            turns.release()
            throw failure
        }
    }

    func apply(_ options: MySQLSessionOptions) async throws {
        let backslashEscapes = !state.withLock { $0.serverStatus.contains(.noBackslashEscapes) }
        for statement in Self.combined(options.setStatements(backslashEscapes: backslashEscapes, mariaDB: isMariaDB)) {
            _ = try await runInternal(statement)
        }
    }

    /// `SET` statements joined into as few as can be (`SET a = 1, b = 2`); `SET SESSION TRANSACTION …` stays apart.
    static func combined(_ statements: [String]) -> [String] {
        var joined: [String] = []
        var assignments: [String] = []
        for statement in statements {
            if statement.hasPrefix("SET "), !statement.hasPrefix("SET SESSION TRANSACTION"), !statement.hasPrefix("SET TRANSACTION") {
                assignments.append(String(statement.dropFirst(4)))
            } else {
                joined.append(statement)
            }
        }
        if !assignments.isEmpty { joined.insert("SET " + assignments.joined(separator: ", "), at: 0) }
        return joined
    }

    func reset() async throws {
        try await runCommand(.resetConnection)
        for statement in setupStatements {
            _ = try await runInternal(statement)
        }
        state.withLock { state in
            state.transactionStatus = .idle
            state.serverStatus.remove(.inTransaction)
        }
    }

    /// Makes `name` the connection’s database (COM_INIT_DB).
    func selectDatabase(_ name: String) async throws {
        try await runCommand(.initDB, argument: Array(name.utf8))
        state.withLock { $0.currentDatabase = name }
    }

    func ping() async throws {
        try await runCommand(.ping)
    }

    func cancel() async {
        await requestStop(reason: .cancel)?.value
    }

    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async {
        state.withLock { $0.messageHandler = handler }
    }

    /// Stops what’s running on the server first, waiting at most `closeGrace` for it (MySQL notices a closed connection
    /// only when it next writes to it, so a statement would run on, and commit). Says goodbye (COM_QUIT) when nothing is
    /// running, then closes; the server rolls back a transaction left open.
    func close() async {
        if let request = requestStop(reason: .cancel) { await MySQLStatementStop.wait(for: request, atMost: Self.closeGrace) }
        let idle = state.withLock { !$0.isClosed && $0.failure == nil && $0.running == nil } && !turns.isLocked
        if idle {
            let (bytes, _) = MySQLPackets.frame([MySQLCommand.quit.rawValue], sequenceID: 0)
            try? await stream.send(bytes)
        }
        closeNow()
    }

    func closeNow() {
        let place = place
        state.withLock { $0.isClosed = true }
        stream.close()
        inbox.fail(.connection(message: "The connection to \(place) was closed."))
    }

    // MARK: Read-only

    /// Why a read-only connection refuses `sql`, or nil when it may run.
    func refusal(for sql: String) -> String? {
        readOnlyRefusal?(sql)
    }
}

/// Who hears that a session’s connections show a failover’s signs, and whether a read-only refusal is one.
struct MySQLFailoverWatch: Sendable {
    /// Hears that a connection was lost, or that a write was refused as read-only on a connection meant for the writer.
    var sign: (@Sendable (MySQLFailoverSign) -> Void)?
    /// Whether a read-only refusal (1290, 1792, 1836) is a failover’s sign: the connections are meant for the writer.
    var expectsWriter = false

    init(sign: (@Sendable (MySQLFailoverSign) -> Void)? = nil, expectsWriter: Bool = false) {
        self.sign = sign
        self.expectsWriter = expectsWriter
    }
}

/// What a failover looks like from one connection.
enum MySQLFailoverSign: Sendable {
    /// The connection was lost.
    case lostConnection
    /// A write was refused as read-only on a connection meant for the writer.
    case readOnlyWriter
}
