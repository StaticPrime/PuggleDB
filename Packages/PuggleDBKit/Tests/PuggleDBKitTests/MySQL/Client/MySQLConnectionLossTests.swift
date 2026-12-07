import Foundation
import Network
import Testing
import os
@testable import PuggleDBKit

/// How a MySQL, MariaDB or Aurora MySQL connection tells its session that it was lost (`MySQLFailoverSign.lostConnection`,
/// a failover’s sign), over a scripted stream that decides which side notices first: the reader, at the stream’s end, or
/// a send that finds the connection reset before the reader has run. The session hears once either way, and not at all
/// when PuggleDB ended the connection itself or the server ended it for being idle.
@Suite("MySQL connection loss", .timeLimit(.minutes(1)))
struct MySQLConnectionLossTests {
    typealias ScriptedStream = MySQLScriptedLossStream

    /// The signs a connection gave its session, in order.
    final class Signs: Sendable {
        private let signs = OSAllocatedUnfairLock<[MySQLFailoverSign]>(initialState: [])

        var all: [MySQLFailoverSign] { signs.withLock { $0 } }

        /// The watch a session gives its connections, telling these signs.
        var watch: LockedValue<MySQLFailoverWatch> {
            LockedValue(MySQLFailoverWatch(sign: { [signs] sign in signs.withLock { $0.append(sign) } }))
        }
    }

    /// A connection signed in over `stream`, whose signs go to `signs` and whose stops go to `killQuery`.
    static func connection(over stream: ScriptedStream, signs: Signs, killQuery: (@Sendable (MySQLStatementStop) async -> Void)? = nil) -> MySQLClientConnection {
        let hooks = MySQLClientConnection.Hooks(killQuery: killQuery, watch: signs.watch)
        let startup = MySQLClientConnection.Startup(id: 1, database: "", place: "db.puggledb.test:3306", currentDatabase: "", status: .autocommit,
                                                    readOnlyRefusal: nil, commandTimeout: nil, allowsLocalFiles: false, setupStatements: [], hooks: hooks)
        return MySQLClientConnection(stream: stream, leftover: [], startup: startup)
    }

    /// Waits until `condition` holds, at most `seconds`, and says whether it did.
    static func waitFor(seconds: Double = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// Waits until the connection’s reader has had its last receive (bytes it ends on, such as a farewell, or the
    /// stream’s end), then gives it a moment for what it tells the session right after. Says whether it got that far.
    static func readerEnded(_ stream: ScriptedStream) async -> Bool {
        let ended = await waitFor { stream.receivesEnded >= 1 }
        try? await Task.sleep(for: .milliseconds(100))
        return ended
    }

    /// The error the server ends an idle connection with.
    static let idleFarewell = ScriptedMySQLError(code: 4031, message: "The client was disconnected by the server because of inactivity.").packet

    /// A statement that runs until it’s stopped.
    static func runForever(on connection: MySQLClientConnection) -> Task<[RelationalResult], any Error> {
        Task { try await connection.execute("SELECT SLEEP(600)", parameters: [], options: RelationalExecuteOptions()) }
    }

    @Test("A send that finds the connection reset before the reader has run tells the session once that the connection was lost, as the reader does when it notices first: catches a MySQL, MariaDB or Aurora MySQL window that never learns its connection was lost")
    func sendNoticesFirst() async throws {
        let stream = ScriptedStream()
        let signs = Signs()
        let connection = Self.connection(over: stream, signs: signs)
        // The reader waits for bytes that never come, so the send is first to find the reset, every time.
        stream.resetSends()
        let failure = await #expect(throws: DatabaseError.self) { try await connection.ping() }
        #expect(failure?.localizedDescription.contains("db.puggledb.test:3306") == true)
        #expect(!connection.isUsable)
        #expect(await Self.waitFor { !signs.all.isEmpty })
        #expect(await Self.readerEnded(stream))
        #expect(signs.all == [.lostConnection])
    }

    @Test("The reader noticing the reset first tells the session once, and a send that fails after it adds nothing: catches a loss told twice")
    func readerNoticesFirst() async throws {
        let stream = ScriptedStream()
        let signs = Signs()
        let connection = Self.connection(over: stream, signs: signs)
        stream.reset()
        #expect(await Self.waitFor { !signs.all.isEmpty })
        await #expect(throws: DatabaseError.self) { try await connection.send([MySQLCommand.ping.rawValue], sequenceID: 0) }
        await #expect(throws: DatabaseError.self) { try await connection.ping() }
        #expect(await Self.readerEnded(stream))
        #expect(signs.all == [.lostConnection])
    }

    @Test("A connection PuggleDB closes says goodbye and is no failover’s sign, even when a send fails after the close: catches a window told of a failover each time a console closes")
    func closedByPuggleDB() async throws {
        let stream = ScriptedStream()
        let signs = Signs()
        let connection = Self.connection(over: stream, signs: signs)
        await connection.close()
        #expect(stream.sent == [[MySQLCommand.quit.rawValue]])
        await #expect(throws: DatabaseError.self) { try await connection.send([MySQLCommand.ping.rawValue], sequenceID: 0) }
        #expect(await Self.readerEnded(stream))
        #expect(signs.all.isEmpty)
        // Closed at once, with a send right after, before the reader can have ended.
        let other = ScriptedStream()
        let otherSigns = Signs()
        let closed = Self.connection(over: other, signs: otherSigns)
        closed.closeNow()
        await #expect(throws: DatabaseError.self) { try await closed.send([MySQLCommand.ping.rawValue], sequenceID: 0) }
        #expect(await Self.readerEnded(other))
        #expect(otherSigns.all.isEmpty)
    }

    @Test("A connection the server ends for being idle (4031) is no failover’s sign: not when the reader reads the farewell before a send fails, nor when the farewell is on its way to the reader as a send finds the reset: catches an idle console taken for a failover")
    func idleFarewell() async throws {
        let stream = ScriptedStream()
        let signs = Signs()
        let connection = Self.connection(over: stream, signs: signs)
        stream.arrive(Self.idleFarewell)
        #expect(await Self.waitFor { !connection.isUsable })
        await #expect(throws: DatabaseError.self) { try await connection.send([MySQLCommand.ping.rawValue], sequenceID: 0) }
        #expect(await Self.readerEnded(stream))
        #expect(signs.all.isEmpty)

        let reset = ScriptedStream()
        let resetSigns = Signs()
        let pinged = Self.connection(over: reset, signs: resetSigns)
        reset.resetSends(onTheirWay: MySQLPackets.frame(Self.idleFarewell, sequenceID: 0).bytes)
        await #expect(throws: DatabaseError.self) { try await pinged.ping() }
        #expect(await Self.readerEnded(reset))
        #expect(resetSigns.all.isEmpty)
    }

    @Test("A connection PuggleDB ends itself after a stop, because the server didn’t stop the statement in time or because the stop was refused and the connection closed instead, is no failover’s sign, even when a send fails after: catches a stopped statement taken for a failover")
    func endedAfterStop() async throws {
        // The server ignores the stop: once `stopGrace` has passed, the connection is failed as here.
        let stream = ScriptedStream()
        let signs = Signs()
        let connection = Self.connection(over: stream, signs: signs)
        let ignored = Self.runForever(on: connection)
        #expect(await Self.waitFor { connection.isRunning && stream.sent.count == 1 })
        connection.fail(.connection(message: "\(connection.place) didn’t stop the statement when asked, so the connection was closed."))
        await #expect(throws: (any Error).self) { try await ignored.value }
        await #expect(throws: DatabaseError.self) { try await connection.send([MySQLCommand.ping.rawValue], sequenceID: 0) }
        #expect(await Self.readerEnded(stream))
        #expect(signs.all.isEmpty)

        // The stop is refused, as when PuggleDB can’t tell which server the connection reached: it’s closed instead.
        let refusing = ScriptedStream()
        let refusedSigns = Signs()
        let refused = Self.connection(over: refusing, signs: refusedSigns, killQuery: { stop in stop.refuse(.unknown) })
        let cancelled = Self.runForever(on: refused)
        #expect(await Self.waitFor { refused.isRunning && refusing.sent.count == 1 })
        await refused.cancel()
        await #expect(throws: (any Error).self) { try await cancelled.value }
        await #expect(throws: DatabaseError.self) { try await refused.send([MySQLCommand.ping.rawValue], sequenceID: 0) }
        #expect(await Self.readerEnded(refusing))
        #expect(refusedSigns.all.isEmpty)
    }
}

/// A server’s side of a signed-in MySQL connection, as a test scripts it: the packets that arrive for the reader, a reset
/// that the reader hears, and sends that fail as on a reset connection before the reader hears anything (handing it the
/// bytes that were on their way first, when there are some). A receive with nothing to take waits until something
/// arrives, the stream is reset, or it closes; what arrived is taken before a close or a reset shows.
final class MySQLScriptedLossStream: MySQLByteStream, Sendable {
    /// What a MySQL 8.0 server and PuggleDB share without TLS.
    static let sharedCapabilities: MySQLCapabilities = [.protocol41, .secureConnection, .pluginAuth, .pluginAuthLengthEncodedData, .transactions,
                                                        .connectAttributes]

    let greeting = MySQLGreeting(serverVersion: "8.0.42", connectionID: 42, scramble: Array(1...20), capabilities: sharedCapabilities,
                                 authPlugin: "caching_sha2_password")
    let capabilities = sharedCapabilities
    let tlsVersion: String? = nil
    let tlsCipher: String? = nil
    let nextSequenceID: UInt8 = 1
    let remote: NWEndpoint? = nil

    private struct State: Sendable {
        var arrived: [[UInt8]] = []
        var reader: CheckedContinuation<[UInt8], any Error>?
        var isClosed = false
        /// The reader hears of the reset once it has taken what arrived.
        var isReset = false
        /// Sends fail as on a reset connection, after handing the reader `onTheirWay`.
        var sendsFail = false
        var onTheirWay: [UInt8]?
        var sent: [[UInt8]] = []
        var receivesEnded = 0

        /// The receive waiting, now answered.
        mutating func takeReader() -> CheckedContinuation<[UInt8], any Error>? {
            guard let waiting = reader else { return nil }
            reader = nil
            receivesEnded += 1
            return waiting
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Each packet’s payload that was sent, in order.
    var sent: [[UInt8]] { state.withLock { $0.sent } }

    /// How many of the reader’s receives have ended, with bytes or with the stream’s end.
    var receivesEnded: Int { state.withLock { $0.receivesEnded } }

    /// The server sends `payload`, as one packet numbered `sequenceID`.
    func arrive(_ payload: [UInt8], sequenceID: UInt8 = 0) {
        hand(MySQLPackets.frame(payload, sequenceID: sequenceID).bytes)
    }

    /// The connection is reset under the reader: its receive fails once it has taken what arrived, and sends fail.
    func reset() {
        let reader = state.withLock { state -> CheckedContinuation<[UInt8], any Error>? in
            state.isReset = true
            state.sendsFail = true
            return state.takeReader()
        }
        reader?.resume(throwing: POSIXError(.ECONNRESET))
    }

    /// Sends fail from now on, as on a reset connection, before the reader hears of the reset. With `onTheirWay`, the
    /// bytes the server sent just before the reset reach the reader as the first such send fails.
    func resetSends(onTheirWay: [UInt8]? = nil) {
        state.withLock { state in
            state.sendsFail = true
            state.onTheirWay = onTheirWay
        }
    }

    func send(_ bytes: [UInt8]) async throws {
        let (failure, onTheirWay) = state.withLock { state -> (POSIXError?, [UInt8]?) in
            if state.isClosed { return (POSIXError(.ENOTCONN), nil) }
            if state.sendsFail {
                defer { state.onTheirWay = nil }
                return (POSIXError(.ECONNRESET), state.onTheirWay)
            }
            state.sent.append(contentsOf: Self.payloads(in: bytes))
            return (nil, nil)
        }
        if let onTheirWay { hand(onTheirWay) }
        if let failure { throw failure }
    }

    func receive() async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[UInt8], any Error>) in
            let outcome = state.withLock { state -> Result<[UInt8], POSIXError>? in
                let outcome: Result<[UInt8], POSIXError>
                if !state.arrived.isEmpty {
                    outcome = .success(state.arrived.removeFirst())
                } else if state.isClosed {
                    outcome = .failure(POSIXError(.ECANCELED))
                } else if state.isReset {
                    outcome = .failure(POSIXError(.ECONNRESET))
                } else {
                    state.reader = continuation
                    return nil
                }
                state.receivesEnded += 1
                return outcome
            }
            switch outcome {
            case .success(let bytes): continuation.resume(returning: bytes)
            case .failure(let error): continuation.resume(throwing: error)
            case nil: break
            }
        }
    }

    func close() {
        let reader = state.withLock { state -> CheckedContinuation<[UInt8], any Error>? in
            state.isClosed = true
            return state.takeReader()
        }
        reader?.resume(throwing: POSIXError(.ECANCELED))
    }

    /// Bytes reach the reader: the receive waiting, or else the next one.
    private func hand(_ bytes: [UInt8]) {
        let reader = state.withLock { state -> CheckedContinuation<[UInt8], any Error>? in
            if let waiting = state.takeReader() { return waiting }
            state.arrived.append(bytes)
            return nil
        }
        reader?.resume(returning: bytes)
    }

    /// The payloads of the packets in `bytes`.
    private static func payloads(in bytes: [UInt8]) -> [[UInt8]] {
        var payloads: [[UInt8]] = []
        var offset = 0
        while offset + 4 <= bytes.count {
            let length = Int(bytes[offset]) | Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2]) << 16
            payloads.append(Array(bytes[(offset + 4)..<min(bytes.count, offset + 4 + length)]))
            offset += 4 + length
        }
        return payloads
    }
}
