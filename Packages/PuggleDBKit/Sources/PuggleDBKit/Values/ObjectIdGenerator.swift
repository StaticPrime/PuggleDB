import Foundation
import Security

/// New ObjectIds, as MongoDB makes them: 4 bytes of seconds since 1970, 5 random bytes chosen once per process, and a
/// 3-byte counter that starts at a random value, so ObjectIds made here sort by time and never repeat.
public enum ObjectIdGenerator {
    private static let state = State()

    /// The next ObjectId, for the current time.
    public static func next(date: Date = Date()) -> ObjectId {
        state.next(seconds: UInt32(clamping: Int64(date.timeIntervalSince1970)))
    }

    private final class State: @unchecked Sendable {
        // Unchecked: `counter` is only touched under `lock`.
        private let lock = NSLock()
        private let processPart: [UInt8]
        private var counter: UInt32

        init() {
            var random = [UInt8](repeating: 0, count: 8)
            if SecRandomCopyBytes(kSecRandomDefault, random.count, &random) != errSecSuccess {
                random = (0..<8).map { _ in UInt8.random(in: 0...255) }
            }
            processPart = Array(random.prefix(5))
            counter = UInt32(random[5]) << 16 | UInt32(random[6]) << 8 | UInt32(random[7])
        }

        func next(seconds: UInt32) -> ObjectId {
            let count = lock.withLock {
                counter = (counter &+ 1) & 0xFF_FFFF
                return counter
            }
            let bytes: [UInt8] = [
                UInt8(seconds >> 24), UInt8(truncatingIfNeeded: seconds >> 16), UInt8(truncatingIfNeeded: seconds >> 8),
                UInt8(truncatingIfNeeded: seconds),
            ] + processPart + [UInt8(truncatingIfNeeded: count >> 16), UInt8(truncatingIfNeeded: count >> 8), UInt8(truncatingIfNeeded: count)]
            // Twelve bytes always make an ObjectId.
            return ObjectId(bytes: bytes) ?? ObjectId(head: 0, tail: count)
        }
    }
}

extension WriteError {
    /// The server's message for this statement.
    public var message: String { error.message }
}
