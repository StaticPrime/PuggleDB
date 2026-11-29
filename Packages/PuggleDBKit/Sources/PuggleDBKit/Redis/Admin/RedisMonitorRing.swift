import Foundation

/// The newest items of a stream, up to a capacity: once it’s full, each new item pushes out the oldest. Every item
/// appended gets the next sequence number (the first is 1), and the numbers keep counting through dropped items and
/// `removeAll()`, so a reader that remembers the last number it saw can ask for just what came after it. The Profiler
/// keeps its lines in one, Pub/Sub its messages and the metrics strip its history.
public struct RedisMonitorRing<Element: Sendable>: Sendable {
    /// The most items kept.
    public let capacity: Int
    private var buffer: [Element] = []
    /// Where the oldest item is, once the buffer has wrapped around.
    private var head = 0
    /// Every item ever appended, kept or not: the newest item’s sequence number.
    public private(set) var appendedCount = 0

    /// A ring that keeps up to `capacity` items (at least 1).
    public init(capacity: Int) {
        self.capacity = max(1, capacity)
        buffer.reserveCapacity(min(self.capacity, 4096))
    }

    /// How many items it holds now.
    public var count: Int { buffer.count }

    /// Whether it holds nothing.
    public var isEmpty: Bool { buffer.isEmpty }

    /// The sequence number of the oldest item kept (one past the newest when it’s empty).
    public var oldestSequence: Int { appendedCount - buffer.count + 1 }

    /// Items appended and later pushed out to make room, or cleared.
    public var droppedCount: Int { appendedCount - buffer.count }

    /// The items kept, oldest first.
    public var elements: [Element] {
        guard head > 0 else { return buffer }
        return Array(buffer[head...]) + Array(buffer[..<head])
    }

    /// The newest item.
    public var last: Element? {
        guard !buffer.isEmpty else { return nil }
        return buffer[(head + buffer.count - 1) % buffer.count]
    }

    /// The items kept whose sequence numbers come after `sequence`, oldest first: all of them for 0, none for the
    /// newest item’s number.
    public func elements(after sequence: Int) -> [Element] {
        let skipped = max(0, sequence - oldestSequence + 1)
        guard skipped < buffer.count else { return [] }
        return (skipped..<buffer.count).map { buffer[(head + $0) % buffer.count] }
    }

    /// Adds an item, pushing out the oldest when the ring is full.
    public mutating func append(_ element: Element) {
        if buffer.count < capacity {
            buffer.append(element)
        } else {
            buffer[head] = element
            head = (head + 1) % capacity
        }
        appendedCount += 1
    }

    /// Adds items in order.
    public mutating func append(contentsOf elements: some Sequence<Element>) {
        for element in elements { append(element) }
    }

    /// Empties the ring. Sequence numbers carry on from where they were.
    public mutating func removeAll() {
        buffer.removeAll(keepingCapacity: true)
        head = 0
    }
}
