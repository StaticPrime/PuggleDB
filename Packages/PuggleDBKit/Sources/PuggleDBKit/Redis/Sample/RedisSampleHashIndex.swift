import Foundation

/// Names (keys, fields or members) kept in the order of a stable 32-bit hash, the order the sample server's `SCAN`,
/// `HSCAN`, `SSCAN` and `ZSCAN` walk, and in which large collections list their contents.
///
/// A cursor is the hash of the next name to visit (0 starts and ends a walk), so a walk returns every name that was
/// there for the whole of it exactly once, whatever is added or removed meanwhile; a name added mid-walk appears only
/// when its hash comes after the cursor, as with a real server. Names that share a hash are always returned together.
/// The hash is FNV-1a with a final mix, never Swift's per-process seeded hash, so the order is the same on every run.
struct RedisSampleHashIndex: Sendable {
    /// One name and its hash.
    struct Slot: Sendable {
        var hash: UInt64
        var name: Data
    }

    /// How many names it holds.
    private(set) var count = 0
    /// Bucket `i` holds the hashes whose top bits are `i`, sorted by hash and then by bytes.
    private var buckets: [[Slot]]
    /// How far a hash shifts right to give its bucket.
    private var shift: UInt64

    private static let hashBits: UInt64 = 32
    private static let initialBucketBits: UInt64 = 4
    private static let maximumBucketBits: UInt64 = 20

    /// An empty index.
    init() {
        shift = Self.hashBits - Self.initialBucketBits
        buckets = Array(repeating: [], count: 1 << Int(Self.initialBucketBits))
    }

    /// The order hash of a name: FNV-1a over its bytes, mixed and cut to 32 bits.
    static func hash(_ name: Data) -> UInt64 {
        var value: UInt64 = 0xCBF2_9CE4_8422_2325
        name.withUnsafeBytes { raw in
            for byte in raw {
                value ^= UInt64(byte)
                value = value &* 0x0000_0100_0000_01B3
            }
        }
        value ^= value >> 33
        value = value &* 0xFF51_AFD7_ED55_8CCD
        value ^= value >> 33
        value = value &* 0xC4CE_B9FE_1A85_EC53
        value ^= value >> 33
        return value >> (64 - hashBits)
    }

    /// The bucket a hash belongs in.
    private func bucket(for hash: UInt64) -> Int {
        Int(hash >> shift)
    }

    /// Where `name` is in its bucket, or where it would go.
    private func position(of name: Data, hash: UInt64, in bucket: [Slot]) -> (index: Int, found: Bool) {
        var low = 0
        var high = bucket.count
        while low < high {
            let middle = (low + high) / 2
            let slot = bucket[middle]
            if slot.hash < hash || (slot.hash == hash && slot.name.lexicographicallyPrecedes(name)) {
                low = middle + 1
            } else {
                high = middle
            }
        }
        let found = low < bucket.count && bucket[low].hash == hash && bucket[low].name == name
        return (low, found)
    }

    /// Adds a name that isn't there yet (adding one that is does nothing).
    mutating func insert(_ name: Data) {
        let hash = Self.hash(name)
        let index = bucket(for: hash)
        let (position, found) = position(of: name, hash: hash, in: buckets[index])
        guard !found else { return }
        buckets[index].insert(Slot(hash: hash, name: name), at: position)
        count += 1
        if count > buckets.count * 8, shift > Self.hashBits - Self.maximumBucketBits { grow() }
    }

    /// Removes a name (removing one that isn't there does nothing).
    mutating func remove(_ name: Data) {
        let hash = Self.hash(name)
        let index = bucket(for: hash)
        let (position, found) = position(of: name, hash: hash, in: buckets[index])
        guard found else { return }
        buckets[index].remove(at: position)
        count -= 1
    }

    /// Empties the index.
    mutating func removeAll() {
        shift = Self.hashBits - Self.initialBucketBits
        buckets = Array(repeating: [], count: 1 << Int(Self.initialBucketBits))
        count = 0
    }

    /// Doubles the buckets: each splits in two, in order.
    private mutating func grow() {
        shift -= 1
        var grown: [[Slot]] = Array(repeating: [], count: buckets.count * 2)
        for slots in buckets {
            for slot in slots { grown[Int(slot.hash >> shift)].append(slot) }
        }
        buckets = grown
    }

    /// Calls `body` with every name, in hash order.
    func forEach(_ body: (Data) -> Void) {
        for slots in buckets {
            for slot in slots { body(slot.name) }
        }
    }

    /// Every name, in hash order.
    var names: [Data] {
        var result: [Data] = []
        result.reserveCapacity(count)
        forEach { result.append($0) }
        return result
    }

    /// Visits about `count` names from `cursor` on (never splitting names that share a hash) and returns the cursor of
    /// the next walk, 0 when it has reached the end.
    func scan(from cursor: UInt64, count wanted: Int, visit: (Data) -> Void) -> UInt64 {
        guard cursor < (1 << Self.hashBits) else { return 0 }
        var visited = 0
        var lastHash: UInt64?
        var index = bucket(for: cursor)
        let start = buckets[index]
        var low = 0
        var high = start.count
        while low < high {
            let middle = (low + high) / 2
            if start[middle].hash < cursor { low = middle + 1 } else { high = middle }
        }
        var position = low
        while index < buckets.count {
            let slots = buckets[index]
            while position < slots.count {
                let slot = slots[position]
                if visited >= wanted, slot.hash != lastHash { return slot.hash }
                visit(slot.name)
                visited += 1
                lastHash = slot.hash
                position += 1
            }
            index += 1
            position = 0
        }
        return 0
    }

    /// The name at a uniformly chosen position, for `RANDOMKEY` and `HRANDFIELD`; nil when empty.
    func name(atOffset offset: Int) -> Data? {
        guard count > 0 else { return nil }
        var remaining = offset % count
        for slots in buckets {
            if remaining < slots.count { return slots[remaining].name }
            remaining -= slots.count
        }
        return nil
    }
}
