import Foundation

// MARK: Values

/// A value the sample server holds under a key. Collections are reference types, changed in place under the server's
/// lock; `copy()` makes an independent one (for `COPY`).
enum RedisSampleValue {
    case string(RedisSampleString)
    case hash(RedisSampleHash)
    case list(RedisSampleList)
    case set(RedisSampleSet)
    case sortedSet(RedisSampleSortedSet)
    case stream(RedisSampleStream)
    case json(RedisSampleJSONDocument)

    /// `TYPE`'s name for it.
    var typeName: String {
        switch self {
        case .string: "string"
        case .hash: "hash"
        case .list: "list"
        case .set: "set"
        case .sortedSet: "zset"
        case .stream: "stream"
        case .json: "ReJSON-RL"
        }
    }

    /// An independent copy of the value, for `COPY`.
    func copy() -> RedisSampleValue {
        switch self {
        case .string(let value): .string(value)
        case .hash(let value): .hash(value.copy())
        case .list(let value): .list(value.copy())
        case .set(let value): .set(value.copy())
        case .sortedSet(let value): .sortedSet(value.copy())
        case .stream(let value): .stream(value.copy())
        case .json(let value): .json(value.copy())
        }
    }
}

/// The thresholds that decide when a collection leaves its compact encoding (`CONFIG SET` changes them).
struct RedisSampleEncodingLimits: Sendable {
    var hashListpackEntries = 128
    var hashListpackValue = 64
    var setIntsetEntries = 512
    var setListpackEntries = 128
    var setListpackValue = 64
    var zsetListpackEntries = 128
    var zsetListpackValue = 64
    /// `list-max-listpack-size`: negative values are sizes (-2 is 8 KB), positive ones element counts.
    var listListpackSize = -2

    /// The most bytes a list's listpack may hold before it becomes a quicklist.
    var listListpackBytes: Int {
        switch listListpackSize {
        case -1: 4096
        case -2: 8192
        case -3: 16384
        case -4: 32768
        case ..<(-4): 65536
        default: Int.max
        }
    }
}

// MARK: Strings

/// A string value. Redis keeps short canonical integers as `int`, short strings as `embstr` and the rest, or any
/// string changed in place by `APPEND` or `SETRANGE`, as `raw`.
struct RedisSampleString {
    var bytes: Data
    /// Changed in place, so `raw` whatever its length.
    var isRaw = false
    /// Written from a number Redis formats itself (`INCRBYFLOAT`), which it never stores as `int`.
    var isFormattedNumber = false

    /// A string value.
    init(_ bytes: Data, isRaw: Bool = false, isFormattedNumber: Bool = false) {
        self.bytes = bytes
        self.isRaw = isRaw
        self.isFormattedNumber = isFormattedNumber
    }
}

// MARK: Hashes

/// A hash: fields in insertion order while it's a listpack, in hash order once it's a hashtable, each with an
/// optional expiry (`HEXPIRE`).
final class RedisSampleHash {
    struct Field {
        var value: Data
        /// Milliseconds since 1970, nil when the field doesn't expire.
        var expiresAt: Int64?
    }

    private(set) var fields: [Data: Field] = [:]
    private var insertionOrder: [Data] = []
    private var index: RedisSampleHashIndex?
    /// How many fields have an expiry.
    private(set) var expiringCount = 0
    /// A field has had an expiry, which makes a listpack a `listpackex` for good.
    private(set) var usesFieldExpiry = false

    init() {}

    var count: Int { fields.count }
    var isEmpty: Bool { fields.isEmpty }
    var encoding: String { index == nil ? (usesFieldExpiry ? "listpackex" : "listpack") : "hashtable" }

    /// The fields in the order the hash lists them.
    var orderedFields: [Data] { index?.names ?? insertionOrder }

    subscript(field: Data) -> Field? { fields[field] }

    /// Sets a field's value, clearing its expiry as Redis does; true when the field is new.
    @discardableResult
    func set(_ field: Data, _ value: Data, limits: RedisSampleEncodingLimits) -> Bool {
        if let existing = fields[field] {
            if existing.expiresAt != nil { expiringCount -= 1 }
            fields[field] = Field(value: value, expiresAt: nil)
            convertIfNeeded(field: field, value: value, limits: limits)
            return false
        }
        fields[field] = Field(value: value, expiresAt: nil)
        if index != nil { index?.insert(field) } else { insertionOrder.append(field) }
        convertIfNeeded(field: field, value: value, limits: limits)
        return true
    }

    /// Changes a field's value and keeps its expiry (`HINCRBY` keeps a field's TTL).
    func update(_ field: Data, _ value: Data, limits: RedisSampleEncodingLimits) {
        guard fields[field] != nil else {
            set(field, value, limits: limits)
            return
        }
        fields[field]?.value = value
        convertIfNeeded(field: field, value: value, limits: limits)
    }

    @discardableResult
    func remove(_ field: Data) -> Bool {
        guard let existing = fields.removeValue(forKey: field) else { return false }
        if existing.expiresAt != nil { expiringCount -= 1 }
        if index != nil {
            index?.remove(field)
        } else if let position = insertionOrder.firstIndex(of: field) {
            insertionOrder.remove(at: position)
        }
        return true
    }

    /// Sets or removes a field's expiry (once set, the hash is a `listpackex` for good).
    func setExpiry(_ field: Data, _ expiresAt: Int64?) {
        guard let existing = fields[field] else { return }
        if existing.expiresAt != nil { expiringCount -= 1 }
        if expiresAt != nil {
            expiringCount += 1
            usesFieldExpiry = true
        }
        fields[field]?.expiresAt = expiresAt
    }

    /// Removes the fields whose expiry has passed and returns how many went.
    @discardableResult
    func removeExpired(now: Int64) -> Int {
        guard expiringCount > 0 else { return 0 }
        let expired = fields.compactMap { $0.value.expiresAt.map { at in at <= now } == true ? $0.key : nil }
        for field in expired { remove(field) }
        return expired.count
    }

    /// The earliest field expiry, for INFO's keyspace.
    var hasExpiringFields: Bool { expiringCount > 0 }

    /// Turns a listpack into a hashtable once it passes `hash-max-listpack-entries` or `-value`.
    private func convertIfNeeded(field: Data, value: Data, limits: RedisSampleEncodingLimits) {
        guard index == nil else { return }
        if fields.count > limits.hashListpackEntries || field.count > limits.hashListpackValue || value.count > limits.hashListpackValue {
            var converted = RedisSampleHashIndex()
            for name in insertionOrder { converted.insert(name) }
            index = converted
            insertionOrder = []
        }
    }

    /// A page of fields from `cursor`: a listpack answers whole in one call, as Redis does.
    func scan(cursor: UInt64, count: Int) -> (fields: [Data], next: UInt64) {
        guard let index else { return (cursor == 0 ? insertionOrder : [], 0) }
        var page: [Data] = []
        let next = index.scan(from: cursor, count: count) { page.append($0) }
        return (page, next)
    }

    /// An independent copy.
    func copy() -> RedisSampleHash {
        let copy = RedisSampleHash()
        copy.fields = fields
        copy.insertionOrder = insertionOrder
        copy.index = index
        copy.expiringCount = expiringCount
        copy.usesFieldExpiry = usesFieldExpiry
        return copy
    }

    /// Bytes of field names and values, for memory estimates.
    var payloadBytes: Int { fields.reduce(0) { $0 + $1.key.count + $1.value.value.count } }
}

// MARK: Lists

/// A list: a listpack while it's small, a quicklist once it passes `list-max-listpack-size`.
final class RedisSampleList {
    private(set) var items: [Data] = []
    private(set) var payloadBytes = 0

    init() {}

    /// A list holding these elements.
    init(_ items: [Data]) {
        self.items = items
        payloadBytes = items.reduce(0) { $0 + $1.count }
    }

    var count: Int { items.count }
    var isEmpty: Bool { items.isEmpty }

    /// `listpack` or `quicklist`, by `list-max-listpack-size`.
    func encoding(limits: RedisSampleEncodingLimits) -> String {
        if limits.listListpackSize > 0 { return items.count > limits.listListpackSize ? "quicklist" : "listpack" }
        return payloadBytes + items.count * 2 + 7 > limits.listListpackBytes ? "quicklist" : "listpack"
    }

    /// Adds values at the head, each in front of the one before (as LPUSH does).
    func pushFront(_ values: [Data]) {
        items.insert(contentsOf: values.reversed(), at: 0)
        payloadBytes += values.reduce(0) { $0 + $1.count }
    }

    /// Adds values at the tail.
    func pushBack(_ values: [Data]) {
        items.append(contentsOf: values)
        payloadBytes += values.reduce(0) { $0 + $1.count }
    }

    /// Removes and returns up to `count` values from the head.
    func popFront(_ count: Int) -> [Data] {
        let taken = Array(items.prefix(count))
        items.removeFirst(taken.count)
        payloadBytes -= taken.reduce(0) { $0 + $1.count }
        return taken
    }

    /// Removes and returns up to `count` values from the tail, last first.
    func popBack(_ count: Int) -> [Data] {
        let taken = Array(items.suffix(count).reversed())
        items.removeLast(taken.count)
        payloadBytes -= taken.reduce(0) { $0 + $1.count }
        return taken
    }

    /// Replaces the value at a position.
    func set(_ index: Int, _ value: Data) {
        payloadBytes += value.count - items[index].count
        items[index] = value
    }

    /// Inserts a value at a position.
    func insert(_ value: Data, at index: Int) {
        items.insert(value, at: index)
        payloadBytes += value.count
    }

    /// Removes the values at these positions.
    func remove(at offsets: [Int]) {
        for offset in offsets.sorted(by: >) {
            payloadBytes -= items[offset].count
            items.remove(at: offset)
        }
    }

    /// An independent copy.
    func copy() -> RedisSampleList { RedisSampleList(items) }
}

// MARK: Sets

/// A set: an intset (sorted integers) while it holds only integers, a listpack (insertion order) while it's small,
/// and a hashtable (hash order) after that.
final class RedisSampleSet {
    enum Encoding: String {
        case intset, listpack, hashtable
    }

    private(set) var members: Set<Data> = []
    private var integers: [Int64] = []
    private var insertionOrder: [Data] = []
    private var index: RedisSampleHashIndex?
    private(set) var encoding: Encoding = .intset

    init() {}

    var count: Int { members.count }
    var isEmpty: Bool { members.isEmpty }

    /// Whether a member is in the set.
    func contains(_ member: Data) -> Bool { members.contains(member) }

    /// The members in the order the set lists them.
    var orderedMembers: [Data] {
        switch encoding {
        case .intset: integers.map { RedisSampleNumbers.data($0) }
        case .listpack: insertionOrder
        case .hashtable: index?.names ?? []
        }
    }

    @discardableResult
    func add(_ member: Data, limits: RedisSampleEncodingLimits) -> Bool {
        guard !members.contains(member) else { return false }
        members.insert(member)
        switch encoding {
        case .intset:
            if let value = RedisSampleNumbers.integer(member) {
                let position = integers.redisSampleFirstIndex { $0 >= value }
                integers.insert(value, at: position)
                if integers.count > limits.setIntsetEntries { convert(to: .hashtable) }
            } else {
                let fitsListpack = members.count <= limits.setListpackEntries && member.count <= limits.setListpackValue
                    && insertionOrderFits(limits: limits)
                convert(to: fitsListpack ? .listpack : .hashtable, adding: member)
                return true
            }
        case .listpack:
            insertionOrder.append(member)
            if members.count > limits.setListpackEntries || member.count > limits.setListpackValue { convert(to: .hashtable) }
        case .hashtable:
            index?.insert(member)
        }
        return true
    }

    /// Whether the intset's integers are short enough for a listpack.
    private func insertionOrderFits(limits: RedisSampleEncodingLimits) -> Bool {
        integers.allSatisfy { RedisSampleNumbers.data($0).count <= limits.setListpackValue }
    }

    @discardableResult
    func remove(_ member: Data) -> Bool {
        guard members.remove(member) != nil else { return false }
        switch encoding {
        case .intset:
            if let value = RedisSampleNumbers.integer(member), let position = integers.firstIndex(of: value) { integers.remove(at: position) }
        case .listpack:
            if let position = insertionOrder.firstIndex(of: member) { insertionOrder.remove(at: position) }
        case .hashtable:
            index?.remove(member)
        }
        return true
    }

    /// Moves to a larger encoding, keeping the current order for a listpack (an intset's sorted integers come first).
    private func convert(to target: Encoding, adding member: Data? = nil) {
        let current = orderedMembers.filter { $0 != member }
        switch target {
        case .intset:
            break
        case .listpack:
            insertionOrder = current + (member.map { [$0] } ?? [])
            integers = []
        case .hashtable:
            var converted = RedisSampleHashIndex()
            for name in current { converted.insert(name) }
            if let member { converted.insert(member) }
            index = converted
            integers = []
            insertionOrder = []
        }
        encoding = target
    }

    /// A page of members from `cursor`: an intset or listpack answers whole in one call, as Redis does.
    func scan(cursor: UInt64, count: Int) -> (members: [Data], next: UInt64) {
        guard encoding == .hashtable, let index else { return (cursor == 0 ? orderedMembers : [], 0) }
        var page: [Data] = []
        let next = index.scan(from: cursor, count: count) { page.append($0) }
        return (page, next)
    }

    /// An independent copy.
    func copy() -> RedisSampleSet {
        let copy = RedisSampleSet()
        copy.members = members
        copy.integers = integers
        copy.insertionOrder = insertionOrder
        copy.index = index
        copy.encoding = encoding
        return copy
    }

    var payloadBytes: Int { members.reduce(0) { $0 + $1.count } }
}

// MARK: Sorted sets

/// A sorted set: members by score (then by bytes), as a listpack while it's small and a skiplist after that. Ranges
/// come from the sorted order; a skiplist's `ZSCAN` walks its members in hash order.
final class RedisSampleSortedSet {
    struct Entry {
        var score: Double
        var member: Data
    }

    private(set) var scores: [Data: Double] = [:]
    /// Ascending by score, then by member bytes.
    private(set) var entries: [Entry] = []
    private var index: RedisSampleHashIndex?

    init() {}

    var count: Int { entries.count }
    var isEmpty: Bool { entries.isEmpty }
    var encoding: String { index == nil ? "listpack" : "skiplist" }

    /// A member's score.
    func score(_ member: Data) -> Double? { scores[member] }

    /// Whether an entry sorts before a score and member.
    private static func precedes(_ a: Entry, _ score: Double, _ member: Data) -> Bool {
        a.score < score || (a.score == score && a.member.lexicographicallyPrecedes(member))
    }

    /// The position of a member with this score in the sorted order.
    private func position(_ score: Double, _ member: Data) -> Int {
        entries.redisSampleFirstIndex { !Self.precedes($0, score, member) }
    }

    /// Adds a member or moves it to a new score; true when it's new.
    @discardableResult
    func set(_ member: Data, _ score: Double, limits: RedisSampleEncodingLimits) -> Bool {
        if let old = scores[member] {
            guard old != score else { return false }
            entries.remove(at: position(old, member))
            entries.insert(Entry(score: score, member: member), at: position(score, member))
            scores[member] = score
            return false
        }
        scores[member] = score
        entries.insert(Entry(score: score, member: member), at: position(score, member))
        if index != nil {
            index?.insert(member)
        } else if entries.count > limits.zsetListpackEntries || member.count > limits.zsetListpackValue {
            var converted = RedisSampleHashIndex()
            for entry in entries { converted.insert(entry.member) }
            index = converted
        }
        return true
    }

    @discardableResult
    func remove(_ member: Data) -> Bool {
        guard let score = scores.removeValue(forKey: member) else { return false }
        entries.remove(at: position(score, member))
        index?.remove(member)
        return true
    }

    /// A member's position in ascending order.
    func rank(_ member: Data) -> Int? {
        guard let score = scores[member] else { return nil }
        return position(score, member)
    }

    /// The first position whose score is above (or at, when `inclusive`) `minimum`.
    func firstIndex(scoreAbove minimum: Double, inclusive: Bool) -> Int {
        entries.redisSampleFirstIndex { inclusive ? $0.score >= minimum : $0.score > minimum }
    }

    /// The first position past the scores at or below (or below, when not `inclusive`) `maximum`.
    func endIndex(scoreBelow maximum: Double, inclusive: Bool) -> Int {
        entries.redisSampleFirstIndex { inclusive ? $0.score > maximum : $0.score >= maximum }
    }

    /// A page of members and scores from `cursor`: a listpack answers whole in one call, as Redis does.
    func scan(cursor: UInt64, count: Int) -> (entries: [Entry], next: UInt64) {
        guard let index else { return (cursor == 0 ? entries : [], 0) }
        var page: [Entry] = []
        let next = index.scan(from: cursor, count: count) { member in
            if let score = scores[member] { page.append(Entry(score: score, member: member)) }
        }
        return (page, next)
    }

    /// An independent copy.
    func copy() -> RedisSampleSortedSet {
        let copy = RedisSampleSortedSet()
        copy.scores = scores
        copy.entries = entries
        copy.index = index
        return copy
    }

    var payloadBytes: Int { entries.reduce(0) { $0 + $1.member.count + 8 } }
}

extension Array {
    /// The first index whose element satisfies `predicate`, for a predicate that's false for a prefix of the array and
    /// true for the rest (binary search).
    func redisSampleFirstIndex(where predicate: (Element) -> Bool) -> Int {
        var low = 0
        var high = count
        while low < high {
            let middle = (low + high) / 2
            if predicate(self[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}
