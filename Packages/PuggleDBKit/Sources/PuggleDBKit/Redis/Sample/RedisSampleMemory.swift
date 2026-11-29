import Foundation

/// The sample server's `MEMORY USAGE` and `OBJECT ENCODING`: plausible sizes worked out the way Redis lays values out
/// (the key's object, listpacks, hash tables, allocator size classes), close to what a real server reports.
enum RedisSampleMemory {
    /// The allocator's size class for a request of `bytes`: 8-byte steps to 64, then four classes per doubling.
    static func allocation(_ bytes: Int) -> Int {
        if bytes <= 8 { return 8 }
        if bytes <= 64 { return (bytes + 7) / 8 * 8 }
        if bytes <= 128 { return (bytes + 15) / 16 * 16 }
        var group = 128
        while group * 2 < bytes { group *= 2 }
        let step = group / 4
        return (bytes + step - 1) / step * step
    }

    /// Bytes for the key's object and name, before its value.
    private static func keyOverhead(_ key: Data) -> Int { 16 + key.count + 3 }

    /// A listpack entry's size: the bytes plus their length and back-length bytes (small integers take less).
    private static func listpackEntry(_ data: Data) -> Int {
        if let integer = RedisSampleNumbers.integer(data) {
            switch integer {
            case 0...127: return 2
            case -4096...4095: return 3
            case -32768...32767: return 4
            case -8_388_608...8_388_607: return 5
            case -2_147_483_648...2_147_483_647: return 6
            default: return 10
            }
        }
        return data.count + (data.count <= 63 ? 2 : (data.count <= 127 ? 3 : 4))
    }

    /// The buckets a hash table of `count` entries has: a power of two, at least 4.
    private static func buckets(_ count: Int) -> Int {
        var size = 4
        while size < count { size *= 2 }
        return size
    }

    /// Whether a string is stored in one allocation with its key.
    static func isEmbedded(key: Data, value: Data) -> Bool {
        keyOverhead(key) + value.count + 4 <= 64
    }

    /// `MEMORY USAGE` for a key.
    static func usage(key: Data, entry: RedisSampleEntry, limits: RedisSampleEncodingLimits) -> Int {
        let base = keyOverhead(key) + (entry.expiresAt == nil ? 0 : 8)
        switch entry.value {
        case .string(let string):
            switch encoding(of: entry.value, key: key, limits: limits) {
            case "int": return base
            case "embstr": return allocation(base + string.bytes.count + 4)
            default: return base + allocation(string.bytes.count + 4)
            }
        case .hash(let hash):
            if hash.encoding != "hashtable" {
                let entries = hash.fields.reduce(0) { $0 + listpackEntry($1.key) + listpackEntry($1.value.value) }
                return base + 7 + entries + (hash.usesFieldExpiry ? hash.count * 9 : 0)
            }
            let entries = hash.fields.reduce(0) { $0 + 16 + allocation($1.key.count + $1.value.value.count + 4) }
            return base + 8 * buckets(hash.count) + entries
        case .list(let list):
            let entries = list.items.reduce(0) { $0 + listpackEntry($1) }
            if list.encoding(limits: limits) == "listpack" { return base + 7 + entries }
            let nodes = max(1, (entries + limits.listListpackBytes - 1) / max(1, limits.listListpackBytes))
            return base + 40 + 32 * nodes + entries + 7 * nodes
        case .set(let set):
            switch set.encoding {
            case .intset:
                let integers = set.members.compactMap { RedisSampleNumbers.integer($0) }
                let width = integers.allSatisfy({ $0 >= -32768 && $0 <= 32767 }) ? 2 : (integers.allSatisfy({ $0 >= -2_147_483_648 && $0 <= 2_147_483_647 }) ? 4 : 8)
                return base + 8 + width * set.count
            case .listpack:
                return base + 7 + set.members.reduce(0) { $0 + listpackEntry($1) }
            case .hashtable:
                return base + 8 * buckets(set.count) + set.members.reduce(0) { $0 + 12 + allocation($1.count + 4) }
            }
        case .sortedSet(let sortedSet):
            if sortedSet.encoding == "listpack" {
                return base + 7 + sortedSet.entries.reduce(0) { $0 + listpackEntry($1.member) + listpackEntry(RedisSampleNumbers.data($1.score)) }
            }
            return base + 8 * buckets(sortedSet.count) + sortedSet.entries.reduce(0) { $0 + 48 + allocation($1.member.count + 4) }
        case .stream(let stream):
            let entries = stream.entries.reduce(0) { total, item in total + 4 + item.fields.reduce(0) { $0 + $1.count } }
            let groups = stream.groups.values.reduce(0) { total, group in
                total + 100 + group.pending.count * 30 + group.consumers.values.reduce(0) { $0 + 50 + $1.name.count }
            }
            return base + 260 + entries + groups
        case .json(let document):
            return base + 4 + document.root.debugMemory
        }
    }

    /// `OBJECT ENCODING` for a value under a key.
    static func encoding(of value: RedisSampleValue, key: Data = Data(), limits: RedisSampleEncodingLimits) -> String {
        switch value {
        case .string(let string):
            if !string.isRaw, !string.isFormattedNumber, string.bytes.count <= 20, RedisSampleNumbers.integer(string.bytes) != nil { return "int" }
            if !string.isRaw, isEmbedded(key: key, value: string.bytes) { return "embstr" }
            return "raw"
        case .hash(let hash): return hash.encoding
        case .list(let list): return list.encoding(limits: limits)
        case .set(let set): return set.encoding.rawValue
        case .sortedSet(let sortedSet): return sortedSet.encoding
        case .stream: return "stream"
        case .json: return "raw"
        }
    }

    /// Memory the whole dataset takes, for INFO's `used_memory`.
    static func datasetBytes(_ databases: [RedisSampleDatabase], limits: RedisSampleEncodingLimits) -> Int {
        var total = 0
        for database in databases {
            for (key, entry) in database.entries { total += usage(key: key, entry: entry, limits: limits) }
            total += 8 * buckets(database.count)
        }
        return total
    }
}
