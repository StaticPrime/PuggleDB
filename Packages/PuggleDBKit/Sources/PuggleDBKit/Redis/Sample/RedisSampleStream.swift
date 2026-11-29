import Foundation

/// A stream entry ID: milliseconds and a sequence number, "1700000000000-0".
struct RedisSampleStreamID: Hashable, Comparable, Sendable, CustomStringConvertible {
    var milliseconds: UInt64
    var sequence: UInt64

    static let zero = RedisSampleStreamID(milliseconds: 0, sequence: 0)
    static let maximum = RedisSampleStreamID(milliseconds: .max, sequence: .max)

    /// Order by milliseconds, then sequence.
    static func < (lhs: RedisSampleStreamID, rhs: RedisSampleStreamID) -> Bool {
        (lhs.milliseconds, lhs.sequence) < (rhs.milliseconds, rhs.sequence)
    }

    var description: String { "\(milliseconds)-\(sequence)" }
    var data: Data { Data(description.utf8) }

    /// The ID right after this one, nil after the last possible ID.
    var next: RedisSampleStreamID? {
        if sequence < .max { return RedisSampleStreamID(milliseconds: milliseconds, sequence: sequence + 1) }
        if milliseconds < .max { return RedisSampleStreamID(milliseconds: milliseconds + 1, sequence: 0) }
        return nil
    }

    /// The ID right before this one, nil before 0-0.
    var previous: RedisSampleStreamID? {
        if sequence > 0 { return RedisSampleStreamID(milliseconds: milliseconds, sequence: sequence - 1) }
        if milliseconds > 0 { return RedisSampleStreamID(milliseconds: milliseconds - 1, sequence: .max) }
        return nil
    }

    /// Reads an ID: "ms-seq", or "ms" with `missingSequence` as its sequence; with `allowingSpecial`, "-" and "+"
    /// mean the first and last possible IDs.
    static func parse(_ data: Data, missingSequence: UInt64 = 0, allowingSpecial: Bool = false) -> RedisSampleStreamID? {
        if allowingSpecial, data.count == 1 {
            if data.first == 0x2D { return .zero }
            if data.first == 0x2B { return .maximum }
        }
        let text = RedisSampleText.string(data)
        let parts = text.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first, let milliseconds = digits(first) else { return nil }
        if parts.count == 1 { return RedisSampleStreamID(milliseconds: milliseconds, sequence: missingSequence) }
        guard let sequence = digits(parts[1]) else { return nil }
        return RedisSampleStreamID(milliseconds: milliseconds, sequence: sequence)
    }

    /// An unsigned number written in digits only.
    private static func digits(_ text: Substring) -> UInt64? {
        guard !text.isEmpty, text.count <= 20, text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return UInt64(text)
    }
}

/// A stream: entries in ID order, the counters `XINFO` reports, and consumer groups with their pending entries.
final class RedisSampleStream {
    struct Entry {
        var id: RedisSampleStreamID
        /// Field, value, field, value…
        var fields: [Data]
    }

    /// One entry delivered to a consumer and not yet acknowledged.
    struct Pending {
        var consumer: Data
        /// When it was last delivered, in milliseconds since 1970.
        var deliveredAt: Int64
        var deliveries: Int64
    }

    final class Consumer {
        let name: Data
        /// The last time it tried to read or claim, and the last time it actually got something (-1: never).
        var seenAt: Int64
        var activeAt: Int64 = -1
        var pending: Set<RedisSampleStreamID> = []

        /// A consumer first seen at a time.
        init(name: Data, seenAt: Int64) {
            self.name = name
            self.seenAt = seenAt
        }

        /// An independent copy.
        func copy() -> Consumer {
            let copy = Consumer(name: name, seenAt: seenAt)
            copy.activeAt = activeAt
            copy.pending = pending
            return copy
        }
    }

    final class Group {
        let name: Data
        var lastDeliveredID: RedisSampleStreamID
        /// How many entries the group has read, -1 when it can't be known.
        var entriesRead: Int64
        var pending: [RedisSampleStreamID: Pending] = [:]
        var consumers: [Data: Consumer] = [:]

        /// A group that has delivered up to an ID.
        init(name: Data, lastDeliveredID: RedisSampleStreamID, entriesRead: Int64) {
            self.name = name
            self.lastDeliveredID = lastDeliveredID
            self.entriesRead = entriesRead
        }

        /// Pending IDs in order.
        var pendingIDs: [RedisSampleStreamID] { pending.keys.sorted() }

        /// Consumers by name, in byte order (as Redis lists them).
        var orderedConsumers: [Consumer] {
            consumers.values.sorted { $0.name.lexicographicallyPrecedes($1.name) }
        }

        /// A consumer by name, created (seen now) when it's new and `creating`.
        func consumer(_ name: Data, now: Int64, creating: Bool = true) -> Consumer? {
            if let existing = consumers[name] { return existing }
            guard creating else { return nil }
            let created = Consumer(name: name, seenAt: now)
            consumers[name] = created
            return created
        }

        /// An independent copy.
        func copy() -> Group {
            let copy = Group(name: name, lastDeliveredID: lastDeliveredID, entriesRead: entriesRead)
            copy.pending = pending
            copy.consumers = consumers.mapValues { $0.copy() }
            return copy
        }
    }

    private(set) var entries: [Entry] = []
    var lastID = RedisSampleStreamID.zero
    var maxDeletedID = RedisSampleStreamID.zero
    var entriesAdded: Int64 = 0
    var groups: [Data: Group] = [:]

    /// An empty stream.
    init() {}

    var count: Int { entries.count }
    var firstID: RedisSampleStreamID { entries.first?.id ?? .zero }

    /// Groups by name, in byte order.
    var orderedGroups: [Group] { groups.values.sorted { $0.name.lexicographicallyPrecedes($1.name) } }

    /// The position of the first entry at or after `id`.
    func firstIndex(atOrAfter id: RedisSampleStreamID) -> Int {
        entries.redisSampleFirstIndex { $0.id >= id }
    }

    /// The entry with an ID, nil when there's none (or it was deleted).
    func entry(_ id: RedisSampleStreamID) -> Entry? {
        let index = firstIndex(atOrAfter: id)
        return index < entries.count && entries[index].id == id ? entries[index] : nil
    }

    /// Appends an entry whose ID is after the last one.
    func append(_ id: RedisSampleStreamID, fields: [Data]) {
        entries.append(Entry(id: id, fields: fields))
        lastID = id
        entriesAdded += 1
    }

    /// Deletes an entry; true when it was there.
    @discardableResult
    func delete(_ id: RedisSampleStreamID) -> Bool {
        let index = firstIndex(atOrAfter: id)
        guard index < entries.count, entries[index].id == id else { return false }
        entries.remove(at: index)
        if id > maxDeletedID { maxDeletedID = id }
        return true
    }

    /// Removes the oldest `count` entries (trimming doesn't move `max-deleted-entry-id`).
    func trimFront(_ count: Int) {
        entries.removeFirst(min(count, entries.count))
    }

    /// Entries from `start` to `end` (inclusive), oldest first or, when `reverse`, newest first, at most `limit`.
    func range(_ start: RedisSampleStreamID, _ end: RedisSampleStreamID, limit: Int?, reverse: Bool) -> [Entry] {
        guard start <= end else { return [] }
        let low = firstIndex(atOrAfter: start)
        let high = entries.redisSampleFirstIndex { $0.id > end }
        guard low < high else { return [] }
        var slice = Array(entries[low..<high])
        if reverse { slice.reverse() }
        if let limit { slice = Array(slice.prefix(limit)) }
        return slice
    }

    // MARK: Group read counters

    /// Whether any deleted entry lies between `start` and `end` (`streamRangeHasTombstones`).
    func hasTombstones(from start: RedisSampleStreamID?, to end: RedisSampleStreamID? = nil) -> Bool {
        guard !entries.isEmpty, maxDeletedID != .zero, firstID <= maxDeletedID else { return false }
        let low = start ?? .zero
        let high = end ?? .maximum
        return low <= maxDeletedID && maxDeletedID <= high
    }

    /// How many entries come up to and including `id`, when that can be known (-1 otherwise).
    func estimatedEntriesRead(upTo id: RedisSampleStreamID) -> Int64 {
        if entriesAdded == 0 { return 0 }
        if entries.isEmpty, id <= lastID { return entriesAdded }
        if id == lastID { return entriesAdded }
        if id > lastID { return -1 }
        if maxDeletedID == .zero || maxDeletedID < firstID {
            if id < firstID { return entriesAdded - Int64(entries.count) }
            if id == firstID { return entriesAdded - Int64(entries.count) + 1 }
        }
        return -1
    }

    /// A group's lag: entries added that it hasn't read, nil when that can't be known.
    func lag(of group: Group) -> Int64? {
        if entriesAdded == 0 { return 0 }
        if group.entriesRead >= 0, !hasTombstones(from: group.lastDeliveredID) { return entriesAdded - group.entriesRead }
        let read = estimatedEntriesRead(upTo: group.lastDeliveredID)
        return read >= 0 ? entriesAdded - read : nil
    }

    /// Moves a group past an entry it just delivered, keeping its read counter.
    func advance(_ group: Group, to id: RedisSampleStreamID) {
        guard id > group.lastDeliveredID else { return }
        if group.entriesRead >= 0, !hasTombstones(from: id) {
            group.entriesRead += 1
        } else if entriesAdded > 0 {
            group.entriesRead = estimatedEntriesRead(upTo: id)
        }
        group.lastDeliveredID = id
    }

    /// An independent copy, for `COPY`.
    func copy() -> RedisSampleStream {
        let copy = RedisSampleStream()
        copy.entries = entries
        copy.lastID = lastID
        copy.maxDeletedID = maxDeletedID
        copy.entriesAdded = entriesAdded
        copy.groups = groups.mapValues { $0.copy() }
        return copy
    }

    var payloadBytes: Int { entries.reduce(0) { total, entry in total + 16 + entry.fields.reduce(0) { $0 + $1.count } } }
}
