import Foundation

// MARK: Slots

/// A slot of an array: its index and its value, nil when it’s empty.
public struct RedisArrayKeySlot: Hashable, Sendable, Identifiable {
    /// The slot’s index.
    public var index: UInt64
    /// Its value; nil when it’s empty.
    public var value: Data?

    /// The index, which identifies the slot in lists.
    public var id: UInt64 { index }

    /// A slot from its index and value.
    public init(index: UInt64, value: Data?) {
        self.index = index
        self.value = value
    }
}

/// What `ARINFO` says about an array.
public struct RedisArrayKeyInfo: Hashable, Sendable {
    /// Slots with a value.
    public var count: UInt64
    /// Addressable slots: the highest index with a value, plus one.
    public var length: UInt64
    /// Where `ARINSERT` would put the next value.
    public var nextInsertIndex: UInt64?
    /// How many slices store its values.
    public var slices: UInt64?
    /// Entries in its directory of slices.
    public var directorySize: UInt64?
    /// Entries in its directory of directories.
    public var superDirectoryEntries: UInt64?
    /// Slots per slice.
    public var sliceSize: UInt64?
    /// Every field the server sent, in its order.
    public var fields: [RedisPair]

    /// Information from its parts.
    public init(count: UInt64, length: UInt64, nextInsertIndex: UInt64? = nil, slices: UInt64? = nil, directorySize: UInt64? = nil,
                superDirectoryEntries: UInt64? = nil, sliceSize: UInt64? = nil, fields: [RedisPair] = []) {
        self.count = count
        self.length = length
        self.nextInsertIndex = nextInsertIndex
        self.slices = slices
        self.directorySize = directorySize
        self.superDirectoryEntries = superDirectoryEntries
        self.sliceSize = sliceSize
        self.fields = fields
    }
}

// MARK: Searching and aggregating

/// A search of an array’s values (`ARGREP`).
public struct RedisArrayKeySearch: Hashable, Sendable {
    /// What a value is tested with.
    public enum Predicate: Hashable, Sendable {
        /// `EXACT`: the whole value.
        case exact(Data)
        /// `MATCH`: the value contains it.
        case contains(Data)
        /// `GLOB`: a glob pattern (`*`, `?`, `[…]`).
        case glob(Data)
        /// `RE`: a regular expression.
        case regex(Data)

        var arguments: [RedisArgument] {
            switch self {
            case .exact(let text): ["EXACT", RedisArgument(text)]
            case .contains(let text): ["MATCH", RedisArgument(text)]
            case .glob(let pattern): ["GLOB", RedisArgument(pattern)]
            case .regex(let pattern): ["RE", RedisArgument(pattern)]
            }
        }
    }

    /// What values are tested with.
    public var predicates: [Predicate]
    /// `AND`: a value must pass every predicate; otherwise any one (`OR`, the default).
    public var matchesAll: Bool
    /// The indexes to search; nil for the whole array.
    public var range: ClosedRange<UInt64>?
    /// `NOCASE`.
    public var ignoresCase: Bool
    /// `WITHVALUES`: return values with the indexes.
    public var withValues: Bool
    /// `LIMIT`: at most this many matches (1 to 1,000,000).
    public var limit: Int?

    /// A search: by default, of the whole array for values passing any predicate, with their values.
    public init(_ predicates: [Predicate], matchesAll: Bool = false, range: ClosedRange<UInt64>? = nil, ignoresCase: Bool = false,
                withValues: Bool = true, limit: Int? = nil) {
        self.predicates = predicates
        self.matchesAll = matchesAll
        self.range = range
        self.ignoresCase = ignoresCase
        self.withValues = withValues
        self.limit = limit
    }
}

/// What `AROP` computes over a range.
public enum RedisArrayKeyOperation: Hashable, Sendable {
    /// The sum of the numeric values.
    case sum
    /// The smallest numeric value.
    case minimum
    /// The largest numeric value.
    case maximum
    /// Bitwise AND of the integer values.
    case and
    /// Bitwise OR of the integer values.
    case or
    /// Bitwise XOR of the integer values.
    case xor
    /// How many values equal this one.
    case matching(Data)
    /// How many slots have a value.
    case used

    var arguments: [RedisArgument] {
        switch self {
        case .sum: ["SUM"]
        case .minimum: ["MIN"]
        case .maximum: ["MAX"]
        case .and: ["AND"]
        case .or: ["OR"]
        case .xor: ["XOR"]
        case .matching(let value): ["MATCH", RedisArgument(value)]
        case .used: ["USED"]
        }
    }
}

// MARK: Edits

/// What deleting slots did.
public struct RedisArrayKeyRemoval: Hashable, Sendable {
    /// How many slots had a value.
    public var removed: UInt64
    /// Whether the key is gone: Redis deletes an array when its last value goes.
    public var keyDeleted: Bool

    /// What deleting did, from its parts.
    public init(removed: UInt64, keyDeleted: Bool) {
        self.removed = removed
        self.keyDeleted = keyDeleted
    }
}

/// What making an array key did.
public struct RedisArrayKeyCreation: Hashable, Sendable {
    /// How many slots got a value.
    public var written: UInt64
    /// Why the time to live couldn’t be set, when it couldn’t: the key was made without one.
    public var expiryError: RedisError?

    /// What making the array did, from its parts.
    public init(written: UInt64, expiryError: RedisError? = nil) {
        self.written = written
        self.expiryError = expiryError
    }
}

/// Why an array call couldn’t go ahead.
public enum RedisArrayKeyError: Error, Hashable, Sendable, LocalizedError {
    /// The server has no arrays (a preview type that came in Redis 8.8).
    case unavailable
    /// A range of more indexes than one call takes.
    case spanTooLarge(UInt64)
    /// More indexes or values than one call takes.
    case tooMany(Int)
    /// An index past the largest there is.
    case indexTooLarge
    /// Nothing to write.
    case noValues
    /// The array has a value at its last index, so nothing can follow it.
    case full
    /// A search without predicates, or with a limit outside 1 to 1,000,000.
    case invalidSearch(String)
    /// The key exists already, so it can’t be made.
    case keyExists(RedisKey)
    /// The time to live isn’t one Redis takes.
    case invalidTTL(String)

    /// The reason as a sentence, with advice where there is some.
    public var errorDescription: String? {
        switch self {
        case .unavailable: "This server doesn’t have arrays. They’re a preview type that needs Redis 8.8 or later."
        case .spanTooLarge(let span): "A range can cover at most 1,000,000 indexes, and this one covers \(span.formatted())."
        case .tooMany(let count): "One call can take at most 1,000,000 indexes or values, and this has \(count.formatted())."
        case .indexTooLarge: "The largest index an array has is 18,446,744,073,709,551,614."
        case .noValues: "Enter at least one value."
        case .full: "The array has a value at its last possible index, so nothing can be added after it."
        case .invalidSearch(let reason): reason
        case .keyExists(let key): "The key “\(key.text)” exists already. Choose another name."
        case .invalidTTL(let reason): reason
        }
    }
}
