import Foundation
import os

/// The messages a connection's reader has received and its current operation hasn't taken yet. When they add up to
/// more than `capacity` (a slow consumer of a large result), the reader waits, so the server waits too instead of
/// filling the Mac's memory.
final class PGInbox: Sendable {
    static let capacity = 8 << 20

    private struct State: Sendable {
        var queue: [PGBackendMessage] = []
        var head = 0
        var weight = 0
        var failure: DatabaseError?
        var receiver: CheckedContinuation<PGBackendMessage, any Error>?
        var pusher: CheckedContinuation<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Adds a message, waiting while the inbox is over its capacity.
    func push(_ message: PGBackendMessage) async {
        let (receiver, mustWait) = state.withLock { state -> (CheckedContinuation<PGBackendMessage, any Error>?, Bool) in
            if let receiver = state.receiver {
                state.receiver = nil
                return (receiver, false)
            }
            state.queue.append(message)
            state.weight += message.weight
            return (nil, state.weight > Self.capacity)
        }
        if let receiver {
            receiver.resume(returning: message)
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

    /// The next message, waiting for one. Not cancellable: a cancelled operation goes on reading until the server is
    /// ready again. Throws the connection's failure once the messages before it are taken.
    func next() async throws -> PGBackendMessage {
        if let ready = try take() { return ready }
        return try await withCheckedThrowingContinuation { continuation in
            let outcome = state.withLock { state -> Result<PGBackendMessage, DatabaseError>? in
                if state.head < state.queue.count { return .success(Self.popFirst(&state)) }
                if let failure = state.failure { return .failure(failure) }
                state.receiver = continuation
                return nil
            }
            switch outcome {
            case .success(let message)?: continuation.resume(returning: message)
            case .failure(let error)?: continuation.resume(throwing: error)
            case nil: break
            }
            resumePusherIfRoom()
        }
    }

    /// A message that has already arrived, or nil.
    func poll() -> PGBackendMessage? {
        let message = state.withLock { state -> PGBackendMessage? in
            state.head < state.queue.count ? Self.popFirst(&state) : nil
        }
        resumePusherIfRoom()
        return message
    }

    /// Whether a message is waiting to be taken.
    var hasMessage: Bool { state.withLock { $0.head < $0.queue.count } }

    /// Ends the inbox: the messages already in it can still be taken, then `next()` throws `error`.
    func fail(_ error: DatabaseError) {
        let (receiver, pusher) = state.withLock { state -> (CheckedContinuation<PGBackendMessage, any Error>?, CheckedContinuation<Void, Never>?) in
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

    private func take() throws -> PGBackendMessage? {
        let outcome = state.withLock { state -> Result<PGBackendMessage, DatabaseError>? in
            if state.head < state.queue.count { return .success(Self.popFirst(&state)) }
            if let failure = state.failure { return .failure(failure) }
            return nil
        }
        resumePusherIfRoom()
        return try outcome?.get()
    }

    private func resumePusherIfRoom() {
        let pusher = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard state.weight <= Self.capacity / 2, let pusher = state.pusher else { return nil }
            state.pusher = nil
            return pusher
        }
        pusher?.resume()
    }

    private static func popFirst(_ state: inout State) -> PGBackendMessage {
        let message = state.queue[state.head]
        state.head += 1
        state.weight -= message.weight
        if state.head == state.queue.count {
            state.queue.removeAll(keepingCapacity: true)
            state.head = 0
        } else if state.head > 1_024, state.head * 2 > state.queue.count {
            state.queue.removeFirst(state.head)
            state.head = 0
        }
        return message
    }
}

/// Lets one operation at a time use a connection, in the order they asked. A task cancelled while it waits leaves the
/// line with `CancellationError`.
final class PGOperationLock: Sendable {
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
enum PGDeadline {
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
