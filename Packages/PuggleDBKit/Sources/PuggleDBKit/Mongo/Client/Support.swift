import os

/// A value shared between tasks and callbacks that can't await an actor, guarded by a lock.
final class LockedValue<Value: Sendable>: Sendable {
    private let lock: OSAllocatedUnfairLock<Value>

    init(_ value: Value) {
        lock = OSAllocatedUnfairLock(initialState: value)
    }

    func withLock<Result: Sendable>(_ body: @Sendable (inout Value) throws -> Result) rethrows -> Result {
        try lock.withLock(body)
    }

    var value: Value {
        lock.withLock { $0 }
    }

    func set(_ newValue: Value) {
        lock.withLock { $0 = newValue }
    }
}

extension BSONValue {
    /// A reply's yes-or-no field, which servers send as a boolean or as a number.
    var flag: Bool? {
        switch self {
        case .bool(let value): value
        case .int32(let value): value != 0
        case .int64(let value): value != 0
        case .double(let value): value != 0
        default: nil
        }
    }
}

extension BSONDocument {
    /// `ok: 1`, sent as a double, an integer or a boolean.
    var isOK: Bool {
        self["ok"]?.flag ?? false
    }
}
