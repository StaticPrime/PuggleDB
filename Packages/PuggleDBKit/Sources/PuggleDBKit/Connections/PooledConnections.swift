import Foundation

/// Which pooled connections the running task holds, so a pool never makes a caller wait for a connection it has itself:
/// a use of a pool inside another use of it (the outer one’s connection comes back only once the inner one ends).
enum PooledConnections {
    /// The pooled connections lent, by any pool, to the task that runs now or to a task that started it.
    @TaskLocal static var held: Set<ObjectIdentifier> = []

    /// Runs `body` with `connection` counted among the ones its task holds.
    static func holding<T>(_ connection: AnyObject, _ body: () async throws -> T) async rethrows -> T {
        try await $held.withValue(held.union([ObjectIdentifier(connection)])) { try await body() }
    }

    /// Whether the running task holds `connection`.
    static func isHeld(_ connection: AnyObject) -> Bool {
        held.contains(ObjectIdentifier(connection))
    }
}

/// A connection a pool’s `open` couldn’t make because the server has no room for another one (too many connections, or
/// too many for the account): the pool waits, within its limit, for one another caller has to come back, and gives its
/// caller `error` when it can’t.
struct PoolRoomRefusal: Error {
    /// What the caller is told when no connection comes back in time.
    let error: any Error
}
