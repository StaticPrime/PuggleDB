import Foundation

/// A BSON ObjectId: 12 bytes, written as 24 lowercase hex digits.
public struct ObjectId: Sendable, Hashable, Comparable, CustomStringConvertible {
    /// Bytes 0..<8, big-endian.
    private let head: UInt64
    /// Bytes 8..<12, big-endian.
    private let tail: UInt32

    public init?(bytes: some Collection<UInt8>) {
        guard bytes.count == 12 else { return nil }
        var head: UInt64 = 0
        var tail: UInt32 = 0
        for (index, byte) in bytes.enumerated() {
            if index < 8 {
                head = head << 8 | UInt64(byte)
            } else {
                tail = tail << 8 | UInt32(byte)
            }
        }
        self.head = head
        self.tail = tail
    }

    /// From its two big-endian parts: bytes 0..<8 and bytes 8..<12.
    public init(head: UInt64, tail: UInt32) {
        self.head = head
        self.tail = tail
    }

    /// Accepts exactly 24 hex digits, in either case.
    public init?(hex: some StringProtocol) {
        guard hex.utf8.count == 24, let bytes = HexCoding.decode(hex) else { return nil }
        self.init(bytes: bytes)
    }

    public var bytes: [UInt8] {
        (0..<8).map { UInt8(truncatingIfNeeded: head >> (56 - 8 * $0)) }
            + (0..<4).map { UInt8(truncatingIfNeeded: tail >> (24 - 8 * $0)) }
    }

    public var hex: String { HexCoding.encode(bytes) }

    public var description: String { hex }

    /// The creation time stored in the first four bytes (seconds precision).
    public var creationDate: Date { Date(timeIntervalSince1970: TimeInterval(head >> 32)) }

    public static func < (lhs: ObjectId, rhs: ObjectId) -> Bool {
        (lhs.head, lhs.tail) < (rhs.head, rhs.tail)
    }
}
