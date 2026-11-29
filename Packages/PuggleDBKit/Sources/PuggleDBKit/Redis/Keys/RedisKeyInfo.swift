import Foundation

/// What the key list and a key’s details show about a key: its type, time to live, length and memory.
public struct RedisKeyInfo: Hashable, Sendable, Identifiable {
    /// The key’s name.
    public var key: RedisKey
    /// The type it holds; `.none` when the key no longer exists, nil when the server wouldn’t say.
    public var type: RedisKeyType?
    /// Its time to live; nil when the server wouldn’t say.
    public var ttl: RedisTTL?
    /// How many things it holds, as its type counts them: a string’s bytes, a hash’s fields, a list’s elements, a set’s
    /// or sorted set’s members, a stream’s entries, a vector set’s elements, a JSON object’s or array’s top-level
    /// values (a JSON string’s length), a time series’ samples. Nil for types without one, when it wasn’t asked for, or
    /// when the server wouldn’t say.
    public var length: Int?
    /// Its memory, or why it wasn’t measured.
    public var memoryUsage: RedisKeyMemoryUsage

    public init(key: RedisKey, type: RedisKeyType?, ttl: RedisTTL? = nil, length: Int? = nil, memoryUsage: RedisKeyMemoryUsage = .notRequested) {
        self.key = key
        self.type = type
        self.ttl = ttl
        self.length = length
        self.memoryUsage = memoryUsage
    }

    /// The key’s name.
    public var id: RedisKey { key }

    /// Whether the key still existed when it was asked about.
    public var exists: Bool { type != RedisKeyType.none && ttl != .missing }
}

/// A key’s memory, from `MEMORY USAGE … SAMPLES 0`, or why it wasn’t measured.
public enum RedisKeyMemoryUsage: Hashable, Sendable {
    /// Bytes the key and its value take on the server.
    case bytes(Int64)
    /// It wasn’t asked for.
    case notRequested
    /// The key holds too many elements to measure without holding up the server (50,000 or more; for JSON, 100 or
    /// more top-level values).
    case tooLarge
    /// The connection is marked Production, where PuggleDB doesn’t make the server measure keys.
    case skippedForProduction
    /// The server can’t measure keys (before Redis 4.0), refused to (an ACL), or the key went away.
    case unavailable

    /// The bytes, when it was measured.
    public var bytes: Int64? {
        if case .bytes(let bytes) = self { bytes } else { nil }
    }
}

/// What deleting keys did, key by key.
public struct RedisKeyDeletion: Hashable, Sendable {
    /// Keys deleted.
    public var deleted: [RedisKey]
    /// Keys that were gone already.
    public var missing: [RedisKey]
    /// Keys the server refused to delete, with why.
    public var failures: [RedisKeyFailure]

    public init(deleted: [RedisKey] = [], missing: [RedisKey] = [], failures: [RedisKeyFailure] = []) {
        self.deleted = deleted
        self.missing = missing
        self.failures = failures
    }
}

/// A key the server refused to change, with its reason in the server’s words.
public struct RedisKeyFailure: Hashable, Sendable, Identifiable {
    /// The key’s name.
    public var key: RedisKey
    /// The server’s reason, as it wrote it.
    public var message: String

    public init(key: RedisKey, message: String) {
        self.key = key
        self.message = message
    }

    /// The key’s name.
    public var id: RedisKey { key }
}

/// What removing elements from a collection did. Redis deletes a hash, list, set or sorted set with its last element,
/// so the key itself can be gone afterwards.
public struct RedisKeyElementRemoval: Hashable, Sendable {
    /// How many were removed.
    public var removed: Int
    /// Whether the key is gone now, its last elements removed.
    public var keyDeleted: Bool

    public init(removed: Int, keyDeleted: Bool) {
        self.removed = removed
        self.keyDeleted = keyDeleted
    }
}
