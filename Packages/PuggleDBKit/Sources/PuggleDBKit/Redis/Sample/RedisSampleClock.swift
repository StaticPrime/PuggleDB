import Foundation

/// The sample server's clock: the real time, or a clock tests set and move by hand, so keys expire exactly when a
/// test says. Everything time-based reads it: TTLs and expiry, `TIME`, `LASTSAVE`, idle times, uptime, stream IDs
/// made with `*`, slow log and MONITOR timestamps.
public final class RedisSampleClock: @unchecked Sendable {
    // Unchecked: `manualTime` is only touched under `lock`.
    private let lock = NSLock()
    private var manualTime: Int64?

    /// The real time.
    public init() {}

    /// A clock that stays at `date` until it's moved.
    public init(fixedAt date: Date) {
        manualTime = Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
    }

    /// The real time.
    public static var system: RedisSampleClock { RedisSampleClock() }

    /// Whether it only moves when told to.
    public var isManual: Bool { lock.withLock { manualTime != nil } }

    /// Milliseconds since 1970.
    public var milliseconds: Int64 {
        lock.withLock { manualTime } ?? Int64((Date().timeIntervalSince1970 * 1000).rounded(.down))
    }

    /// The current time as a date.
    public var now: Date { Date(timeIntervalSince1970: Double(milliseconds) / 1000) }

    /// Moves a manual clock on (a real clock can't be moved, so it stops being real and starts from now).
    public func advance(milliseconds: Int64) {
        lock.withLock {
            let current = manualTime ?? Int64((Date().timeIntervalSince1970 * 1000).rounded(.down))
            manualTime = current + milliseconds
        }
    }

    /// Moves the clock on by seconds (see `advance(milliseconds:)`).
    public func advance(seconds: Double) {
        advance(milliseconds: Int64((seconds * 1000).rounded()))
    }

    /// Sets the time, making the clock manual.
    public func set(_ date: Date) {
        lock.withLock { manualTime = Int64((date.timeIntervalSince1970 * 1000).rounded(.down)) }
    }
}
