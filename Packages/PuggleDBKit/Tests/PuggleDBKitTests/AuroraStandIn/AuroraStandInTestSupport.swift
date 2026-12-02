import Foundation
import os

/// Values gathered from callbacks, in order.
final class StandInRecorder<Value: Sendable>: Sendable {
    private let storage = OSAllocatedUnfairLock<[Value]>(initialState: [])

    init() {}

    func append(_ value: Value) {
        storage.withLock { $0.append(value) }
    }

    var values: [Value] { storage.withLock { $0 } }
}
