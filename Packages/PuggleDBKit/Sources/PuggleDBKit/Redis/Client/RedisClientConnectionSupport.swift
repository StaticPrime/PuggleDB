import Foundation
import os

/// Why a connection can't be used any more, and how it came to that: the session sends an operation again only when
/// none of it left the Mac (any command), or when the connection was lost after it was sent (reads only); never after
/// a timeout or a close.
struct RedisClientFailure: Error, Sendable {
    enum Kind: Hashable, Sendable {
        /// The connection had already ended before the operation was written, or the network refused the write: none
        /// of it reached the server, so it can be sent again, write or not. (The connection itself counts as lost.)
        case notSent
        /// The server closed the connection, or the network dropped it, after the operation was sent.
        case lost
        /// No reply came in time, so PuggleDB closed the connection.
        case timedOut
        /// Closed on purpose: by `close()`, the session's disconnect, a cancelled command or `QUIT`.
        case closed
        /// The server sent something PuggleDB couldn't read or didn't ask for.
        case protocolViolation
    }

    /// How the connection came to fail.
    var kind: Kind
    /// The sentence callers get.
    var error: DatabaseError
}

/// Lets one operation at a time use a connection, in the order they asked. A task cancelled while it waits leaves the
/// line with `CancellationError`.
final class RedisClientTurns: Sendable {
    private struct State: Sendable {
        var isTaken = false
        var waiters: [(id: Int, continuation: CheckedContinuation<Void, any Error>)] = []
        var nextID = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Waits for the caller's turn. Throws `CancellationError` when the task is cancelled first.
    func acquire() async throws {
        try Task.checkCancellation()
        let id = state.withLock { state -> Int in
            state.nextID += 1
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let acquired = state.withLock { state -> Bool in
                    if !state.isTaken {
                        state.isTaken = true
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

    /// Ends the turn, handing it to the next in line.
    func release() {
        let next = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            guard !state.waiters.isEmpty else {
                state.isTaken = false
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

/// Collects one operation's replies as the reader hands them over, and wakes the operation when the last has come or
/// the connection failed. Either may happen before the operation starts waiting.
final class RedisClientReplies: Sendable {
    private struct State: Sendable {
        var values: [RedisValue] = []
        var failure: RedisClientFailure?
        var continuation: CheckedContinuation<[RedisValue], any Error>?
    }

    /// How many replies the operation waits for.
    let expected: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// A collector for `expected` replies.
    init(expected: Int) {
        self.expected = expected
        state.withLock { $0.values.reserveCapacity(expected) }
    }

    /// Adds the next reply, in order.
    func deliver(_ value: RedisValue) {
        let finished = state.withLock { state -> (CheckedContinuation<[RedisValue], any Error>, [RedisValue])? in
            guard state.failure == nil, state.values.count < expected else { return nil }
            state.values.append(value)
            guard state.values.count == expected, let continuation = state.continuation else { return nil }
            state.continuation = nil
            return (continuation, state.values)
        }
        if let (continuation, values) = finished { continuation.resume(returning: values) }
    }

    /// The replies that have come so far.
    var received: [RedisValue] { state.withLock { $0.values } }

    /// Ends the wait with the connection's failure, unless every reply has already come.
    func fail(_ failure: RedisClientFailure) {
        let waiting = state.withLock { state -> CheckedContinuation<[RedisValue], any Error>? in
            guard state.failure == nil, state.values.count < expected else { return nil }
            state.failure = failure
            defer { state.continuation = nil }
            return state.continuation
        }
        waiting?.resume(throwing: failure)
    }

    /// Every reply, in order. Throws `RedisClientFailure`.
    func wait() async throws -> [RedisValue] {
        try await withCheckedThrowingContinuation { continuation in
            let ready = state.withLock { state -> Result<[RedisValue], RedisClientFailure>? in
                if state.values.count == expected { return .success(state.values) }
                if let failure = state.failure { return .failure(failure) }
                state.continuation = continuation
                return nil
            }
            switch ready {
            case .success(let values)?: continuation.resume(returning: values)
            case .failure(let failure)?: continuation.resume(throwing: failure)
            case nil: break
            }
        }
    }
}

/// A first-in, first-out queue that takes from the front in constant time.
struct RedisClientQueue<Element: Sendable>: Sendable {
    private var elements: [Element] = []
    private var head = 0

    /// Whether nothing is waiting.
    var isEmpty: Bool { head == elements.count }
    /// How many elements are waiting.
    var count: Int { elements.count - head }
    /// The element at the front.
    var first: Element? { isEmpty ? nil : elements[head] }

    /// Adds an element at the back.
    mutating func append(_ element: Element) {
        elements.append(element)
    }

    /// Takes the element at the front.
    @discardableResult
    mutating func removeFirst() -> Element {
        let element = elements[head]
        head += 1
        if head == elements.count {
            elements.removeAll(keepingCapacity: elements.count <= 1_024)
            head = 0
        } else if head >= 1_024, head * 2 >= elements.count {
            elements.removeFirst(head)
            head = 0
        }
        return element
    }

    /// Replaces the first element.
    mutating func replaceFirst(_ element: Element) {
        elements[head] = element
    }

    /// Every element, front first, leaving the queue empty.
    mutating func drain() -> [Element] {
        defer {
            elements = []
            head = 0
        }
        return Array(elements[head...])
    }

    /// The elements, front first.
    var all: ArraySlice<Element> { elements[head...] }

    /// The index (from the front) of the first element that matches.
    func firstIndex(where predicate: (Element) -> Bool) -> Int? {
        elements[head...].firstIndex(where: predicate).map { $0 - head }
    }

    /// Removes the element at `offset` from the front.
    mutating func remove(at offset: Int) {
        if offset == 0 {
            removeFirst()
        } else {
            elements.remove(at: head + offset)
        }
    }

    /// The element at `offset` from the front.
    subscript(offset: Int) -> Element {
        get { elements[head + offset] }
        set { elements[head + offset] = newValue }
    }
}
