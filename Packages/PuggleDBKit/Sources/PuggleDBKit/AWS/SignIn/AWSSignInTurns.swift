import Foundation

/// Lets one sign-in of a connection at a time ask the person, in the order they asked, and remembers why the last turn
/// that failed did, for the sign-ins that waited through it. A task cancelled while it waits leaves the line with
/// `CancellationError`.
final class AWSSignInTurns: Sendable {
    private struct State: Sendable {
        var isTaken = false
        /// Each waiter, with how many turns had ended when it joined the line.
        var waiters: [(id: Int, ticket: Int, continuation: CheckedContinuation<Int, any Error>)] = []
        var nextID = 0
        /// How many turns have ended.
        var ended = 0
        /// The last turn that failed: how many turns had ended once it did, the settings it signed in with
        /// (a fingerprint of them), and why.
        var failure: (ended: Int, fingerprint: String, error: any Error)?
    }

    private let state = LockedValue(State())

    /// Waits for the turn. Returns a ticket for `failure(since:)`: how many turns had ended when it joined the line.
    func acquire() async throws -> Int {
        try Task.checkCancellation()
        let id = state.withLock { state -> Int in
            state.nextID += 1
            return state.nextID
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, any Error>) in
                let acquired = state.withLock { state -> Int? in
                    if !state.isTaken {
                        state.isTaken = true
                        return state.ended
                    }
                    state.waiters.append((id, state.ended, continuation))
                    return nil
                }
                if let acquired {
                    continuation.resume(returning: acquired)
                } else if Task.isCancelled {
                    leave(id)
                }
            }
        } onCancel: {
            leave(id)
        }
    }

    /// Why a turn with the settings `fingerprint` that ended after `ticket` was given failed, when one did: the sign-in
    /// holding the ticket waited through it.
    func failure(since ticket: Int, for fingerprint: String) -> (any Error)? {
        state.withLock { state -> (any Error)? in
            guard let failure = state.failure, failure.ended > ticket, failure.fingerprint == fingerprint else { return nil }
            return failure.error
        }
    }

    /// Ends the turn, giving it to the next in line; `failure` is the settings the turn signed in with and why it
    /// failed, when the sign-ins waiting fail the same way (nil when it didn't fail, or they don't).
    func release(failure: (fingerprint: String, error: any Error)?) {
        let next = state.withLock { state -> (continuation: CheckedContinuation<Int, any Error>, ticket: Int)? in
            state.ended += 1
            if let failure { state.failure = (state.ended, failure.fingerprint, failure.error) }
            guard !state.waiters.isEmpty else {
                state.isTaken = false
                return nil
            }
            let waiter = state.waiters.removeFirst()
            return (waiter.continuation, waiter.ticket)
        }
        if let next { next.continuation.resume(returning: next.ticket) }
    }

    /// Takes a waiter that was cancelled out of the line.
    private func leave(_ id: Int) {
        let waiter = state.withLock { state -> CheckedContinuation<Int, any Error>? in
            guard let index = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
            return state.waiters.remove(at: index).continuation
        }
        waiter?.resume(throwing: CancellationError())
    }
}
