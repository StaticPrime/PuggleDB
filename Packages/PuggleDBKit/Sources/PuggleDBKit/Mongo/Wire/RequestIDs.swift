import os

/// Hands out request IDs, unique across the process: a reply names the request it answers
/// (`responseTo`), so a reply meant for another request is caught.
enum RequestIDs {
    private static let last = OSAllocatedUnfairLock<Int32>(initialState: 0)

    /// The next positive ID, starting over at 1 after `Int32.max`.
    static func next() -> Int32 {
        last.withLock { value in
            value = value == Int32.max ? 1 : value + 1
            return value
        }
    }
}
