import Foundation
import Network
import os

/// The packets a connection’s reader has received and its current operation hasn’t taken yet. When they add up to
/// more than `capacity` bytes (a slow consumer of a large result), the reader waits, so the server waits too instead
/// of filling the Mac’s memory. A single packet larger than the capacity still goes in when the inbox is empty.
final class MySQLInbox: Sendable {
    static let capacity = 8 << 20

    private struct State: Sendable {
        var queue: [MySQLPacket] = []
        var head = 0
        var weight = 0
        var failure: DatabaseError?
        var receiver: CheckedContinuation<MySQLPacket, any Error>?
        var pusher: CheckedContinuation<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Adds a packet, waiting while the inbox is over its capacity.
    func push(_ packet: MySQLPacket) async {
        let (receiver, mustWait) = state.withLock { state -> (CheckedContinuation<MySQLPacket, any Error>?, Bool) in
            if let receiver = state.receiver {
                state.receiver = nil
                return (receiver, false)
            }
            state.queue.append(packet)
            state.weight += packet.payload.count + 4
            return (nil, state.weight > Self.capacity)
        }
        if let receiver {
            receiver.resume(returning: packet)
            return
        }
        guard mustWait else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = state.withLock { state -> Bool in
                if state.weight <= Self.capacity || state.failure != nil { return true }
                state.pusher = continuation
                return false
            }
            if ready { continuation.resume() }
        }
    }

    /// The next packet, waiting for one. Not cancellable: a stopped operation reads on until its response has ended.
    /// Throws the connection’s failure once the packets before it are taken.
    func next() async throws -> MySQLPacket {
        let ready = state.withLock { state -> Result<MySQLPacket, DatabaseError>? in
            if state.head < state.queue.count { return .success(Self.popFirst(&state)) }
            if let failure = state.failure { return .failure(failure) }
            return nil
        }
        resumePusherIfRoom()
        if let ready { return try ready.get() }
        return try await withCheckedThrowingContinuation { continuation in
            let outcome = state.withLock { state -> Result<MySQLPacket, DatabaseError>? in
                if state.head < state.queue.count { return .success(Self.popFirst(&state)) }
                if let failure = state.failure { return .failure(failure) }
                state.receiver = continuation
                return nil
            }
            switch outcome {
            case .success(let packet)?: continuation.resume(returning: packet)
            case .failure(let error)?: continuation.resume(throwing: error)
            case nil: break
            }
            resumePusherIfRoom()
        }
    }

    /// Whether a packet is waiting to be taken.
    var hasPacket: Bool { state.withLock { $0.head < $0.queue.count } }

    /// Ends the inbox: the packets already in it can still be taken, then `next()` throws `error`.
    func fail(_ error: DatabaseError) {
        let (receiver, pusher) = state.withLock { state -> (CheckedContinuation<MySQLPacket, any Error>?, CheckedContinuation<Void, Never>?) in
            if state.failure == nil { state.failure = error }
            defer {
                state.receiver = nil
                state.pusher = nil
            }
            return (state.head < state.queue.count ? nil : state.receiver, state.pusher)
        }
        receiver?.resume(throwing: error)
        pusher?.resume()
    }

    private func resumePusherIfRoom() {
        let pusher = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard state.weight <= Self.capacity / 2, let pusher = state.pusher else { return nil }
            state.pusher = nil
            return pusher
        }
        pusher?.resume()
    }

    private static func popFirst(_ state: inout State) -> MySQLPacket {
        let packet = state.queue[state.head]
        state.head += 1
        state.weight -= packet.payload.count + 4
        if state.head == state.queue.count {
            state.queue.removeAll(keepingCapacity: true)
            state.head = 0
        } else if state.head > 1_024, state.head * 2 > state.queue.count {
            state.queue.removeFirst(state.head)
            state.head = 0
        }
        return packet
    }
}

/// Lets one operation at a time use a connection, in the order they asked. A task cancelled while it waits leaves the
/// line with `CancellationError`.
final class MySQLOperationLock: Sendable {
    private struct State: Sendable {
        var isLocked = false
        var waiters: [(id: Int, continuation: CheckedContinuation<Void, any Error>)] = []
        var nextID = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func acquire() async throws {
        try Task.checkCancellation()
        let id = state.withLock { state -> Int in
            state.nextID += 1
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let acquired = state.withLock { state -> Bool in
                    if !state.isLocked {
                        state.isLocked = true
                        return true
                    }
                    state.waiters.append((id, continuation))
                    return false
                }
                if acquired {
                    continuation.resume()
                } else if Task.isCancelled {
                    leave(id)
                }
            }
        } onCancel: {
            leave(id)
        }
    }

    func release() {
        let next = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            guard !state.waiters.isEmpty else {
                state.isLocked = false
                return nil
            }
            return state.waiters.removeFirst().continuation
        }
        next?.resume()
    }

    /// Whether an operation holds the lock.
    var isLocked: Bool { state.withLock { $0.isLocked } }

    private func leave(_ id: Int) {
        let waiter = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            guard let index = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
            return state.waiters.remove(at: index).continuation
        }
        waiter?.resume(throwing: CancellationError())
    }
}

/// The stop asked for one running statement: a `KILL QUERY` for its connection, on a side connection. Until that goes out
/// the stop can be withdrawn (the statement ended by itself), and from then on its answer must be waited for, since it
/// could otherwise stop the connection’s next statement. Where PuggleDB can’t be sure the number reaches the statement’s
/// connection, the stop is refused instead, and nothing goes out (`MySQLStopRefusal`).
final class MySQLStatementStop: Sendable {
    private enum Phase {
        case preparing
        case sent
        /// The server answered the `KILL QUERY`: it has stopped the statement.
        case answered
        case withdrawn
        case refused(MySQLStopRefusal)
    }

    /// The connection the statement runs on: its ID, its server’s identity and the address it reached, when they’re known,
    /// and whether that server knows the connection by that ID (`CONNECTION_ID()`), the number `KILL QUERY` takes.
    let connectionID: UInt32
    let server: String?
    let keepsNumbers: Bool
    let remote: NWEndpoint?
    private let phase = OSAllocatedUnfairLock(initialState: Phase.preparing)

    init(connectionID: UInt32, server: String? = nil, keepsNumbers: Bool = false, remote: NWEndpoint? = nil) {
        self.connectionID = connectionID
        self.server = server
        self.keepsNumbers = keepsNumbers
        self.remote = remote
    }

    /// Whether it has been withdrawn.
    var isWithdrawn: Bool {
        phase.withLock { if case .withdrawn = $0 { true } else { false } }
    }

    /// Why it was refused, when it was.
    var refusal: MySQLStopRefusal? {
        phase.withLock { if case .refused(let reason) = $0 { reason } else { nil } }
    }

    /// Whether the server answered the `KILL QUERY`, having stopped the statement.
    var isAnswered: Bool {
        phase.withLock { if case .answered = $0 { true } else { false } }
    }

    /// Marks the `KILL QUERY` as going out; false when the stop has been withdrawn, refused or answered, and it must not.
    func send() -> Bool {
        phase.withLock { phase in
            switch phase {
            case .withdrawn, .refused, .answered:
                return false
            case .preparing, .sent:
                phase = .sent
                return true
            }
        }
    }

    /// Marks the `KILL QUERY` that went out as answered by the server.
    func answered() {
        phase.withLock { phase in
            if case .sent = phase { phase = .answered }
        }
    }

    /// Withdraws the stop; false when the `KILL QUERY` has gone out already.
    func withdraw() -> Bool {
        phase.withLock { phase in
            switch phase {
            case .sent, .answered:
                return false
            case .preparing, .withdrawn, .refused:
                phase = .withdrawn
                return true
            }
        }
    }

    /// Refuses the stop for `reason`: no `KILL QUERY` goes out, and the statement’s connection is closed instead. Once
    /// it has gone out, or the stop was withdrawn, nothing changes.
    func refuse(_ reason: MySQLStopRefusal) {
        phase.withLock { phase in
            if case .preparing = phase { phase = .refused(reason) }
        }
    }

    /// Waits until `request` ends or `limit` passes, whichever is first, even when the waiting task is cancelled. The
    /// request goes on either way.
    static func wait(for request: Task<Void, Never>, atMost limit: Duration) async {
        let (ended, continuation) = AsyncStream<Void>.makeStream()
        let timer = Task {
            try? await Task.sleep(for: limit)
            continuation.finish()
        }
        Task {
            await request.value
            timer.cancel()
            continuation.finish()
        }
        // A task of its own, which the caller’s cancellation doesn’t reach.
        await Task { for await _ in ended {} }.value
    }
}

/// Why PuggleDB closed a connection rather than stop its statement with `KILL QUERY`: it couldn’t be sure the number would
/// reach that statement’s connection, and not another client’s.
public enum MySQLStopRefusal: Sendable, Hashable {
    /// The server knows the connection by another number than its greeting gave: something in between, such as a proxy,
    /// numbers connections its own way, and may take the number for one of its own.
    case renumbered
    /// The connection hadn’t said which server it reached, and the number that server knows it by, or the server wouldn’t.
    case unknown
    /// The server refused the transaction that keeps the check of which server was reached and `KILL QUERY` on one server.
    case transactionRefused
    /// Every side connection reached another of the servers the address leads to.
    case otherServers

    /// What the closed connection says, `place` being the address it reached as the profile names it. With `file`, the
    /// local file the statement was loading, which the connection closed before it ended: the statement can’t finish then,
    /// so the sentence says what the server keeps of it, rather than how to stop it.
    public func sentence(place: String, loadingFile file: String? = nil) -> String {
        let reason = switch self {
        case .renumbered:
            "it reaches \(place) through something that numbers connections its own way, such as a proxy, which may take the statement’s "
                + "number for another client’s connection"
        case .unknown:
            "it couldn’t tell which server the connection reached at \(place), or the number that server knows it by, and the statement’s "
                + "number may be another client’s connection there"
        case .transactionRefused:
            "\(place) refused the transaction that keeps PuggleDB’s check of which server it reached and KILL QUERY on one server, and without "
                + "it something in between could send KILL QUERY to another server, where the statement’s number may be another client’s connection"
        case .otherServers:
            "every connection it opened to \(place) to send it reached another server than the statement’s, where the statement’s number may be "
                + "another client’s connection"
        }
        if let file {
            return "PuggleDB didn’t send KILL QUERY to stop the statement loading “\(file)”, and closed the connection instead, without ending the file: "
                + "\(reason). " + MySQLRunOperation.unendedFile
        }
        return "PuggleDB didn’t send KILL QUERY to stop the statement, and closed the connection instead: \(reason). The statement may still run to "
            + "its end on the server; to stop it, find it in Processes on a connection made straight to the server, and use Kill Query."
    }
}

/// Reads packets straight from a stream while a connection signs in, before its reader takes over.
///
/// `@unchecked Sendable`: one task at a time uses it, while a connection signs in.
final class MySQLDirectPackets: @unchecked Sendable {
    let stream: any MySQLByteStream
    private var assembler = MySQLPacketAssembler(limit: MySQLPackets.largestSignInPayload)

    init(stream: any MySQLByteStream) {
        self.stream = stream
    }

    /// Whatever arrived after the last packet read, for the connection’s reader to start from.
    func takeRemaining() -> [UInt8] {
        assembler.takeRemaining()
    }

    func next() async throws -> MySQLPacket {
        while true {
            if let packet = try assembler.next() { return packet }
            assembler.append(try await stream.receive())
        }
    }

    /// Sends one logical packet numbered from `sequenceID`; returns the next number.
    @discardableResult
    func send(_ payload: [UInt8], sequenceID: UInt8) async throws -> UInt8 {
        let (bytes, next) = MySQLPackets.frame(payload, sequenceID: sequenceID)
        try await stream.send(bytes)
        return next
    }
}

/// Runs work with a time limit and a cancel that reach a stream’s reads: when `limit` passes first, or the task is
/// cancelled, `expire` runs (closing what the work waits on), and the work’s error becomes `onTimeout`’s (or
/// `CancellationError`).
enum MySQLDeadline {
    static func run<T: Sendable>(_ limit: Duration?, expire: @escaping @Sendable () -> Void, onTimeout: @escaping @Sendable (Duration) -> any Error,
                                 _ body: () async throws -> T) async throws -> T {
        let expired = LockedValue(false)
        let watchdog = limit.map { limit in
            Task {
                try? await Task.sleep(for: limit)
                guard !Task.isCancelled else { return }
                expired.set(true)
                expire()
            }
        }
        defer { watchdog?.cancel() }
        do {
            return try await withTaskCancellationHandler {
                try await body()
            } onCancel: {
                expire()
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if expired.value, let limit { throw onTimeout(limit) }
            throw error
        }
    }
}

/// Text the client writes in summaries and messages.
enum MySQLWireText {
    /// "1 row affected", "3 rows affected".
    static func affected(_ count: UInt64) -> String {
        count == 1 ? "1 row affected" : "\(count) rows affected"
    }

    /// "1 row in set", "3 rows in set".
    static func inSet(_ count: Int) -> String {
        count == 1 ? "1 row in set" : "\(count) rows in set"
    }

    /// Bytes as `0x…` in upper-case hex digits, as binary values are written.
    static func hex(_ bytes: some Collection<UInt8>) -> String {
        let digits: [UInt8] = Array("0123456789ABCDEF".utf8)
        var text = [UInt8]("0x".utf8)
        text.reserveCapacity(2 + bytes.count * 2)
        for byte in bytes {
            text.append(digits[Int(byte >> 4)])
            text.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: text, as: UTF8.self)
    }
}
