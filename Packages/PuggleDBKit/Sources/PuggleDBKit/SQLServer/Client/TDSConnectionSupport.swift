import Foundation
import os

/// The packets a connection’s reader has received and its current operation hasn’t taken yet. When they add up to
/// more than `capacity` bytes (a slow consumer of a large result), the reader waits, so the server waits too instead
/// of filling the Mac’s memory.
final class TDSInbox: Sendable {
    static let capacity = 8 << 20

    private struct State: Sendable {
        var queue: [TDSPacket] = []
        var head = 0
        var weight = 0
        var failure: DatabaseError?
        var receiver: CheckedContinuation<TDSPacket, any Error>?
        var pusher: CheckedContinuation<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Adds a packet, waiting while the inbox is over its capacity.
    func push(_ packet: TDSPacket) async {
        let (receiver, mustWait) = state.withLock { state -> (CheckedContinuation<TDSPacket, any Error>?, Bool) in
            if let receiver = state.receiver {
                state.receiver = nil
                return (receiver, false)
            }
            state.queue.append(packet)
            state.weight += packet.payload.count + TDSPackets.headerSize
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

    /// The next packet, waiting for one. Not cancellable: a cancelled operation reads on until the server has
    /// answered its attention. Throws the connection’s failure once the packets before it are taken.
    func next() async throws -> TDSPacket {
        let ready = state.withLock { state -> Result<TDSPacket, DatabaseError>? in
            if state.head < state.queue.count { return .success(Self.popFirst(&state)) }
            if let failure = state.failure { return .failure(failure) }
            return nil
        }
        resumePusherIfRoom()
        if let ready { return try ready.get() }
        return try await withCheckedThrowingContinuation { continuation in
            let outcome = state.withLock { state -> Result<TDSPacket, DatabaseError>? in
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
        let (receiver, pusher) = state.withLock { state -> (CheckedContinuation<TDSPacket, any Error>?, CheckedContinuation<Void, Never>?) in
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

    private static func popFirst(_ state: inout State) -> TDSPacket {
        let packet = state.queue[state.head]
        state.head += 1
        state.weight -= packet.payload.count + TDSPackets.headerSize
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
final class TDSOperationLock: Sendable {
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

/// Runs `body` with a deadline: when `limit` passes first, `expire` runs (closing what `body` waits on) and the
/// result is `onTimeout`'s error instead of `body`'s.
enum TDSDeadline {
    static func run<T: Sendable>(
        _ limit: Duration?,
        expire: @escaping @Sendable () -> Void,
        onTimeout: @escaping @Sendable () -> any Error,
        _ body: () async throws -> T
    ) async throws -> T {
        guard let limit else { return try await body() }
        let expired = LockedValue(false)
        let watchdog = Task {
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            expired.set(true)
            expire()
        }
        defer { watchdog.cancel() }
        do {
            return try await body()
        } catch {
            if expired.value { throw onTimeout() }
            throw error
        }
    }
}
