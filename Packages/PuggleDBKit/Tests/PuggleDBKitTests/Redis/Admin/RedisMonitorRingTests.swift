import Foundation
import Testing
@testable import PuggleDBKit

/// The ring the Profiler, Pub/Sub and the metrics history keep their newest items in.
@Suite("Redis monitor ring", .timeLimit(.minutes(1)))
struct RedisMonitorRingTests {
    @Test("Until it’s full the ring keeps everything in order; then each new item pushes out the oldest: catches items lost or reordered on wrapping")
    func wrapping() {
        var ring = RedisMonitorRing<Int>(capacity: 3)
        #expect(ring.isEmpty && ring.last == nil && ring.oldestSequence == 1)
        ring.append(contentsOf: [1, 2])
        #expect(ring.elements == [1, 2] && ring.count == 2 && ring.droppedCount == 0)
        ring.append(contentsOf: [3, 4, 5])
        #expect(ring.elements == [3, 4, 5])
        #expect(ring.last == 5)
        #expect(ring.appendedCount == 5 && ring.droppedCount == 2 && ring.oldestSequence == 3)
        ring.append(6)
        ring.append(7)
        ring.append(8)
        #expect(ring.elements == [6, 7, 8], "a full turn around the buffer")
    }

    @Test("Asking for what came after a sequence number gives only newer items still kept", arguments: [
        (0, [3, 4, 5]), (2, [3, 4, 5]), (3, [4, 5]), (4, [5]), (5, []), (9, []),
    ])
    func after(_ sequence: Int, _ expected: [Int]) {
        var ring = RedisMonitorRing<Int>(capacity: 3)
        ring.append(contentsOf: [1, 2, 3, 4, 5])
        #expect(ring.elements(after: sequence) == expected)
    }

    @Test("Emptying keeps the numbering going, and a capacity below 1 is 1")
    func removeAll() {
        var ring = RedisMonitorRing<String>(capacity: 2)
        ring.append(contentsOf: ["a", "b", "c"])
        ring.removeAll()
        #expect(ring.isEmpty && ring.appendedCount == 3 && ring.oldestSequence == 4)
        ring.append("d")
        #expect(ring.elements == ["d"] && ring.elements(after: 3) == ["d"])
        var tiny = RedisMonitorRing<Int>(capacity: 0)
        tiny.append(contentsOf: [1, 2])
        #expect(tiny.capacity == 1 && tiny.elements == [2])
    }
}
