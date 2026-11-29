import Foundation

/// One key's value, expiry and access time.
struct RedisSampleEntry {
    var value: RedisSampleValue
    /// Milliseconds since 1970, nil when the key doesn't expire.
    var expiresAt: Int64?
    /// When it was last read or written, for `OBJECT IDLETIME`.
    var lastAccess: Int64
    /// A Morris counter of accesses, for `OBJECT FREQ` under an LFU policy.
    var frequency: UInt8 = 5
}

/// One logical database: its keys, the hash order `SCAN` walks, and the keys that expire.
struct RedisSampleDatabase {
    private(set) var entries: [Data: RedisSampleEntry] = [:]
    private(set) var order = RedisSampleHashIndex()
    /// Keys with an expiry.
    private(set) var volatileKeys: Set<Data> = []

    var count: Int { entries.count }
    var isEmpty: Bool { entries.isEmpty }

    subscript(key: Data) -> RedisSampleEntry? { entries[key] }

    /// Adds or replaces a key; a new key starts without an expiry unless one is given.
    mutating func set(_ key: Data, _ entry: RedisSampleEntry) {
        if entries.updateValue(entry, forKey: key) == nil { order.insert(key) }
        if entry.expiresAt != nil { volatileKeys.insert(key) } else { volatileKeys.remove(key) }
    }

    /// Replaces a key's value, keeping its expiry.
    mutating func replaceValue(_ key: Data, _ value: RedisSampleValue, now: Int64) {
        if entries[key] != nil {
            entries[key]?.value = value
            entries[key]?.lastAccess = now
        } else {
            set(key, RedisSampleEntry(value: value, expiresAt: nil, lastAccess: now))
        }
    }

    @discardableResult
    mutating func remove(_ key: Data) -> RedisSampleEntry? {
        guard let removed = entries.removeValue(forKey: key) else { return nil }
        order.remove(key)
        volatileKeys.remove(key)
        return removed
    }

    /// Sets or removes a key's expiry.
    mutating func setExpiry(_ key: Data, _ expiresAt: Int64?) {
        guard entries[key] != nil else { return }
        entries[key]?.expiresAt = expiresAt
        if expiresAt != nil { volatileKeys.insert(key) } else { volatileKeys.remove(key) }
    }

    /// Records an access: the idle time restarts and the frequency counter grows.
    mutating func touch(_ key: Data, now: Int64) {
        guard entries[key] != nil else { return }
        entries[key]?.lastAccess = now
        if let frequency = entries[key]?.frequency, frequency < 255 { entries[key]?.frequency = frequency + 1 }
    }

    /// Deletes every key.
    mutating func removeAll() {
        entries = [:]
        order.removeAll()
        volatileKeys = []
    }

    /// The keys whose expiry has passed.
    func expiredKeys(now: Int64) -> [Data] {
        volatileKeys.filter { key in (entries[key]?.expiresAt ?? .max) <= now }
    }
}
