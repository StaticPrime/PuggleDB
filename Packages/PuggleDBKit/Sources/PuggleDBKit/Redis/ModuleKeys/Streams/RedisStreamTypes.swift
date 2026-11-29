import Foundation

// MARK: IDs

/// A stream entry’s ID: the milliseconds part (usually when the entry was added) and a sequence number for entries
/// added in the same millisecond. Written `1526919030474-55`.
public struct RedisStreamID: Hashable, Sendable, Comparable, CustomStringConvertible {
    /// The milliseconds part: when the entry was added, for IDs the server chose.
    public var milliseconds: UInt64
    /// The sequence number among entries of the same millisecond.
    public var sequence: UInt64

    /// An ID from its two parts.
    public init(milliseconds: UInt64, sequence: UInt64 = 0) {
        self.milliseconds = milliseconds
        self.sequence = sequence
    }

    /// Reads `ms-seq`, or `ms` alone, which is `ms-0`; nil for anything else (`*`, `$`, a negative number…).
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first, Self.isDigits(first), let milliseconds = UInt64(first) else { return nil }
        if parts.count == 2 {
            guard Self.isDigits(parts[1]), let sequence = UInt64(parts[1]) else { return nil }
            self.init(milliseconds: milliseconds, sequence: sequence)
        } else {
            self.init(milliseconds: milliseconds)
        }
    }

    /// `0-0`, which is smaller than any entry’s ID.
    public static let zero = RedisStreamID(milliseconds: 0, sequence: 0)
    /// The largest ID a stream can hold.
    public static let max = RedisStreamID(milliseconds: .max, sequence: .max)

    /// The smallest ID after this one; nil after `max`.
    public var next: RedisStreamID? {
        if sequence < .max { return RedisStreamID(milliseconds: milliseconds, sequence: sequence + 1) }
        if milliseconds < .max { return RedisStreamID(milliseconds: milliseconds + 1, sequence: 0) }
        return nil
    }

    /// The largest ID before this one; nil before `0-1`, since `0-0` is never an entry’s.
    public var previous: RedisStreamID? {
        if sequence > 0 {
            let id = RedisStreamID(milliseconds: milliseconds, sequence: sequence - 1)
            return id == .zero ? nil : id
        }
        if milliseconds > 0 { return RedisStreamID(milliseconds: milliseconds - 1, sequence: .max) }
        return nil
    }

    /// When the milliseconds part says the entry was added; nil when it can’t be a time (after the year 9999), as in
    /// streams whose IDs are counters rather than clocks.
    public var date: Date? {
        guard milliseconds <= 253_402_300_799_999 else { return nil }
        return Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    }

    /// The ID as Redis writes it: `1526919030474-55`.
    public var description: String { "\(milliseconds)-\(sequence)" }

    /// Orders IDs as the stream does: by milliseconds, then by sequence number.
    public static func < (lhs: RedisStreamID, rhs: RedisStreamID) -> Bool {
        (lhs.milliseconds, lhs.sequence) < (rhs.milliseconds, rhs.sequence)
    }

    private static func isDigits(_ text: Substring) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isASCII && $0.isNumber }
    }
}

/// The ID a new entry is added with (`XADD`).
public enum RedisStreamNewID: Hashable, Sendable, CustomStringConvertible {
    /// `*`: the server picks the next ID from its clock.
    case automatic
    /// An ID given in full (`ms-seq`; `ms` alone is `ms-0`).
    case explicit(RedisStreamID)
    /// `ms-*`: the milliseconds given, and the server picks the sequence number (Redis 7.0 and later).
    case automaticSequence(milliseconds: UInt64)

    /// Reads `*`, `ms`, `ms-seq` or `ms-*`; nil for anything else.
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed == "*" {
            self = .automatic
        } else if trimmed.hasSuffix("-*") {
            let digits = trimmed.dropLast(2)
            guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let milliseconds = UInt64(digits) else { return nil }
            self = .automaticSequence(milliseconds: milliseconds)
        } else if let id = RedisStreamID(trimmed) {
            self = .explicit(id)
        } else {
            return nil
        }
    }

    /// The argument `XADD` takes.
    public var description: String {
        switch self {
        case .automatic: "*"
        case .explicit(let id): id.description
        case .automaticSequence(let milliseconds): "\(milliseconds)-*"
        }
    }

    /// Why the ID can’t be added to a stream whose last ID is `lastID` (its `last-generated-id`, which an emptied
    /// stream keeps; nil for a new stream) on a server of `version`, or nil when it can. Redis refuses `0-0`, an ID
    /// that isn’t greater than the last one, and `ms-*` before 7.0.
    public func problem(after lastID: RedisStreamID?, version: RedisVersion? = nil) -> RedisStreamError? {
        switch self {
        case .automatic:
            if lastID == .max { return .exhausted }
        case .explicit(let id):
            if id == .zero { return .zeroID }
            if let lastID, id <= lastID { return .notAfterLast(id: description, last: lastID) }
        case .automaticSequence(let milliseconds):
            if let version, version < RedisVersion(7) {
                return .needsNewerServer(feature: "An ID with an automatic sequence number (ms-*)", version: RedisVersion(7), serverVersion: version)
            }
            if let lastID, milliseconds < lastID.milliseconds || (milliseconds == lastID.milliseconds && lastID.sequence == .max) {
                return .notAfterLast(id: description, last: lastID)
            }
        }
        return nil
    }
}

/// Where a consumer group starts reading (`XGROUP CREATE`, `XGROUP SETID`).
public enum RedisStreamGroupStart: Hashable, Sendable, CustomStringConvertible {
    /// `$`: only entries added from now on.
    case newEntries
    /// After this ID: `0` (`zero`) delivers the whole stream.
    case after(RedisStreamID)

    /// The whole stream (`0`).
    public static let beginning = RedisStreamGroupStart.after(.zero)

    /// Reads `$`, `0`, `ms` or `ms-seq`; nil for anything else.
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed == "$" {
            self = .newEntries
        } else if let id = RedisStreamID(trimmed) {
            self = .after(id)
        } else {
            return nil
        }
    }

    /// The argument the commands take.
    public var description: String {
        switch self {
        case .newEntries: "$"
        case .after(let id): id == .zero ? "0" : id.description
        }
    }
}

// MARK: Entries and pages

/// One field of an entry, as bytes.
public struct RedisStreamField: Hashable, Sendable {
    /// The field’s name.
    public var name: Data
    /// The field’s value.
    public var value: Data

    /// A field from its bytes.
    public init(name: Data, value: Data) {
        self.name = name
        self.value = value
    }

    /// A field from text, as UTF-8.
    public init(name: String, value: String) {
        self.init(name: Data(name.utf8), value: Data(value.utf8))
    }
}

/// An entry: its ID and its fields in the order they were added (a name can appear more than once).
public struct RedisStreamEntry: Hashable, Sendable, Identifiable {
    /// The entry’s ID.
    public var id: RedisStreamID
    /// The entry’s fields, in the order they were added.
    public var fields: [RedisStreamField]

    /// An entry from its ID and fields.
    public init(id: RedisStreamID, fields: [RedisStreamField]) {
        self.id = id
        self.fields = fields
    }

    /// The value in a column: the field with the column’s name, at the column’s occurrence; nil when the entry has no
    /// such field.
    public func value(for column: RedisStreamColumn) -> Data? {
        var seen = 0
        for field in fields where field.name == column.name {
            if seen == column.occurrence { return field.value }
            seen += 1
        }
        return nil
    }
}

/// A column of the entries grid: a field name, and which occurrence of it within an entry (0 for the first), so an
/// entry that repeats a name shows each value in a column of its own.
public struct RedisStreamColumn: Hashable, Sendable {
    /// The field name the column shows.
    public var name: Data
    /// Which occurrence of the name in an entry the column shows: 0 for the first.
    public var occurrence: Int

    /// A column for a field name’s occurrence.
    public init(name: Data, occurrence: Int = 0) {
        self.name = name
        self.occurrence = occurrence
    }

    /// The columns for entries: every field name in the order it’s first seen, and after each name, a column for each
    /// further occurrence some entry has.
    public static func columns(for entries: [RedisStreamEntry]) -> [RedisStreamColumn] {
        var order: [Data] = []
        var most: [Data: Int] = [:]
        for entry in entries {
            var counts: [Data: Int] = [:]
            for field in entry.fields {
                counts[field.name, default: 0] += 1
                if most[field.name] == nil { order.append(field.name) }
                most[field.name] = Swift.max(most[field.name] ?? 0, counts[field.name] ?? 0)
            }
        }
        return order.flatMap { name in (0..<(most[name] ?? 1)).map { RedisStreamColumn(name: name, occurrence: $0) } }
    }
}

/// One end of a range of entries.
public enum RedisStreamBound: Hashable, Sendable, CustomStringConvertible {
    /// `-`: before the first entry.
    case minimum
    /// `+`: after the last entry.
    case maximum
    /// An entry’s ID, included.
    case id(RedisStreamID)
    /// A time, in milliseconds since 1970: as a range’s start it’s the time’s first ID (`ms-0`), as its end the
    /// time’s last (`ms-18446744073709551615`), so both ends include the whole millisecond.
    case time(milliseconds: UInt64)

    /// A time as a bound, to the millisecond (times before 1970 are 1970).
    public static func time(_ date: Date) -> RedisStreamBound {
        .time(milliseconds: UInt64(Swift.max(0, (date.timeIntervalSince1970 * 1000).rounded(.down))))
    }

    /// The argument `XRANGE` and `XREVRANGE` take. A time is written as milliseconds alone, which Redis reads as the
    /// millisecond’s first ID in a start and its last in an end.
    public var description: String {
        switch self {
        case .minimum: "-"
        case .maximum: "+"
        case .id(let id): id.description
        case .time(let milliseconds): String(milliseconds)
        }
    }
}

/// Which way entries are listed.
public enum RedisStreamOrder: String, Hashable, Sendable, CaseIterable {
    /// Oldest first (`XRANGE`).
    case ascending
    /// Newest first (`XREVRANGE`), as the entries grid opens.
    case descending
}

/// A range of entries in an order: what one page of the grid asks for.
public struct RedisStreamRange: Hashable, Sendable {
    /// Where the range starts.
    public var start: RedisStreamBound
    /// Where the range ends (included).
    public var end: RedisStreamBound
    /// Which way the page lists entries.
    public var order: RedisStreamOrder

    /// A range in an order: by default the whole stream, newest first.
    public init(start: RedisStreamBound = .minimum, end: RedisStreamBound = .maximum, order: RedisStreamOrder = .descending) {
        self.start = start
        self.end = end
        self.order = order
    }

    /// The whole stream, newest first.
    public static let all = RedisStreamRange()
}

/// One page of entries.
public struct RedisStreamPage: Hashable, Sendable {
    /// The page’s entries, in the range’s order.
    public var entries: [RedisStreamEntry]
    /// The grid’s columns for this page’s entries (`RedisStreamColumn.columns(for:)` merges pages).
    public var columns: [RedisStreamColumn]
    /// The range of the next page: the same range, starting after this page’s last entry. Nil when this page wasn’t
    /// full, so the range has nothing more.
    public var nextRange: RedisStreamRange?

    /// A page from its entries, columns and next range.
    public init(entries: [RedisStreamEntry], columns: [RedisStreamColumn], nextRange: RedisStreamRange?) {
        self.entries = entries
        self.columns = columns
        self.nextRange = nextRange
    }
}

// MARK: Trimming

/// How `XTRIM` (or `XADD`, as it adds) removes the oldest entries.
public struct RedisStreamTrim: Hashable, Sendable {
    /// What decides which entries go.
    public enum Strategy: Hashable, Sendable {
        /// `MAXLEN`: keep at most this many entries.
        case maximumLength(Int)
        /// `MINID`: remove entries before this ID (Redis 6.2 and later).
        case minimumID(RedisStreamID)
    }

    /// What decides which entries go.
    public var strategy: Strategy
    /// `~`: trim only whole internal nodes, which is much cheaper; the stream may keep a few more entries than asked.
    public var approximate: Bool
    /// `LIMIT`: remove at most this many entries in one go (only with `approximate`; Redis 6.2 and later).
    public var limit: Int?

    /// A trim by a strategy, exact unless `approximate`.
    public init(_ strategy: Strategy, approximate: Bool = false, limit: Int? = nil) {
        self.strategy = strategy
        self.approximate = approximate
        self.limit = limit
    }

    /// The arguments: `MAXLEN ~ 1000 LIMIT 100`, or `MAXLEN 1000` for an exact trim (servers before 6.2 don’t take `=`).
    var arguments: [RedisArgument] {
        var arguments: [RedisArgument]
        switch strategy {
        case .maximumLength(let length): arguments = ["MAXLEN"] + (approximate ? ["~"] : []) + [RedisArgument(length)]
        case .minimumID(let id): arguments = ["MINID"] + (approximate ? ["~"] : []) + [RedisArgument(id.description)]
        }
        if approximate, let limit { arguments += ["LIMIT", RedisArgument(limit)] }
        return arguments
    }

    /// The server version the options need: `MINID` and `LIMIT` came in 6.2.
    var requiredVersion: RedisVersion? {
        if case .minimumID = strategy { return RedisVersion(6, 2) }
        if approximate, limit != nil { return RedisVersion(6, 2) }
        return nil
    }
}

// MARK: Stream, groups and consumers

/// What `XINFO STREAM` says about a stream. Fields that came in Redis 7.0 are nil on older servers.
public struct RedisStreamInfo: Hashable, Sendable {
    /// How many entries it has.
    public var length: Int
    /// Keys in the stream’s radix tree.
    public var radixTreeKeys: Int?
    /// Nodes in the stream’s radix tree.
    public var radixTreeNodes: Int?
    /// The ID of the last entry ever added, which a stream keeps after its entries are deleted: a new entry’s ID must be
    /// greater.
    public var lastGeneratedID: RedisStreamID?
    /// The largest ID deleted so far (7.0).
    public var maxDeletedEntryID: RedisStreamID?
    /// How many entries were ever added (7.0).
    public var entriesAdded: Int?
    /// The first entry’s ID as the server last recorded it (7.0).
    public var recordedFirstEntryID: RedisStreamID?
    /// How many consumer groups it has.
    public var groupCount: Int
    /// The oldest entry; nil when the stream is empty.
    public var firstEntry: RedisStreamEntry?
    /// The newest entry; nil when the stream is empty.
    public var lastEntry: RedisStreamEntry?
    /// Every field the server sent, in its order, including those PuggleDB doesn’t know.
    public var fields: [RedisPair]

    /// Information from its parts.
    public init(length: Int, radixTreeKeys: Int? = nil, radixTreeNodes: Int? = nil, lastGeneratedID: RedisStreamID? = nil,
                maxDeletedEntryID: RedisStreamID? = nil, entriesAdded: Int? = nil, recordedFirstEntryID: RedisStreamID? = nil,
                groupCount: Int = 0, firstEntry: RedisStreamEntry? = nil, lastEntry: RedisStreamEntry? = nil, fields: [RedisPair] = []) {
        self.length = length
        self.radixTreeKeys = radixTreeKeys
        self.radixTreeNodes = radixTreeNodes
        self.lastGeneratedID = lastGeneratedID
        self.maxDeletedEntryID = maxDeletedEntryID
        self.entriesAdded = entriesAdded
        self.recordedFirstEntryID = recordedFirstEntryID
        self.groupCount = groupCount
        self.firstEntry = firstEntry
        self.lastEntry = lastEntry
        self.fields = fields
    }
}

/// A consumer group, as `XINFO GROUPS` lists it.
public struct RedisStreamGroup: Hashable, Sendable, Identifiable {
    /// The group’s name.
    public var name: Data
    /// How many consumers it has.
    public var consumerCount: Int
    /// Entries delivered to its consumers and not yet acknowledged.
    public var pendingCount: Int
    /// The ID of the last entry delivered to the group: it reads on from there.
    public var lastDeliveredID: RedisStreamID
    /// How many entries it has read (7.0); nil before 7.0, or when the server can’t tell.
    public var entriesRead: Int?
    /// How many entries are still to be delivered to it (7.0); nil before 7.0, or when the server can’t tell.
    public var lag: Int?
    /// The smallest and greatest pending IDs and who has them, when asked for (`XPENDING key group`).
    public var pending: RedisStreamPendingSummary?

    /// The name, which identifies the group in lists.
    public var id: Data { name }

    /// A group from its parts.
    public init(name: Data, consumerCount: Int = 0, pendingCount: Int = 0, lastDeliveredID: RedisStreamID = .zero, entriesRead: Int? = nil,
                lag: Int? = nil, pending: RedisStreamPendingSummary? = nil) {
        self.name = name
        self.consumerCount = consumerCount
        self.pendingCount = pendingCount
        self.lastDeliveredID = lastDeliveredID
        self.entriesRead = entriesRead
        self.lag = lag
        self.pending = pending
    }
}

/// How long ago a consumer last read successfully (`XINFO CONSUMERS`’ `inactive`, Redis 7.2 and later).
public enum RedisStreamInactivity: Hashable, Sendable {
    /// It has never read successfully.
    case neverRead
    /// This many milliseconds ago.
    case milliseconds(Int64)
}

/// A consumer of a group, as `XINFO CONSUMERS` lists it.
public struct RedisStreamConsumer: Hashable, Sendable, Identifiable {
    /// The consumer’s name.
    public var name: Data
    /// Entries delivered to it and not yet acknowledged.
    public var pendingCount: Int
    /// Milliseconds since it last did anything (read, claimed or was created).
    public var idleMilliseconds: Int64
    /// Since it last read successfully; nil before Redis 7.2.
    public var inactivity: RedisStreamInactivity?

    /// The name, which identifies the consumer in lists.
    public var id: Data { name }

    /// A consumer from its parts.
    public init(name: Data, pendingCount: Int = 0, idleMilliseconds: Int64 = 0, inactivity: RedisStreamInactivity? = nil) {
        self.name = name
        self.pendingCount = pendingCount
        self.idleMilliseconds = idleMilliseconds
        self.inactivity = inactivity
    }
}

/// A consumer’s share of a group’s pending entries.
public struct RedisStreamPendingConsumer: Hashable, Sendable {
    /// The consumer’s name.
    public var name: Data
    /// How many pending entries it has.
    public var count: Int

    /// A consumer’s share from its parts.
    public init(name: Data, count: Int) {
        self.name = name
        self.count = count
    }
}

/// A group’s pending entries in short (`XPENDING key group`).
public struct RedisStreamPendingSummary: Hashable, Sendable {
    /// How many entries are pending.
    public var count: Int
    /// The smallest and greatest pending IDs; nil when nothing is pending.
    public var smallestID: RedisStreamID?
    /// The greatest pending ID; nil when nothing is pending.
    public var greatestID: RedisStreamID?
    /// The consumers with pending entries.
    public var consumers: [RedisStreamPendingConsumer]

    /// A summary from its parts.
    public init(count: Int, smallestID: RedisStreamID? = nil, greatestID: RedisStreamID? = nil, consumers: [RedisStreamPendingConsumer] = []) {
        self.count = count
        self.smallestID = smallestID
        self.greatestID = greatestID
        self.consumers = consumers
    }
}

/// An entry delivered and not yet acknowledged (`XPENDING key group start end count`).
public struct RedisStreamPendingEntry: Hashable, Sendable, Identifiable {
    /// The entry’s ID.
    public var id: RedisStreamID
    /// The consumer it was delivered to.
    public var consumer: Data
    /// Milliseconds since it was last delivered.
    public var idleMilliseconds: Int64
    /// How many times it has been delivered.
    public var deliveryCount: Int

    /// A pending entry from its parts.
    public init(id: RedisStreamID, consumer: Data, idleMilliseconds: Int64, deliveryCount: Int) {
        self.id = id
        self.consumer = consumer
        self.idleMilliseconds = idleMilliseconds
        self.deliveryCount = deliveryCount
    }

    /// When it was last delivered, counted back from `now`.
    public func lastDelivered(now: Date = Date()) -> Date {
        now.addingTimeInterval(-Double(idleMilliseconds) / 1000)
    }
}

/// One page of pending entries.
public struct RedisStreamPendingPage: Hashable, Sendable {
    /// The page’s pending entries, by ID.
    public var entries: [RedisStreamPendingEntry]
    /// Where the next page starts; nil when this page wasn’t full.
    public var nextStart: RedisStreamID?

    /// A page from its entries and where the next starts.
    public init(entries: [RedisStreamPendingEntry], nextStart: RedisStreamID?) {
        self.entries = entries
        self.nextStart = nextStart
    }
}

/// Which pending entries to list.
public struct RedisStreamPendingFilter: Hashable, Sendable {
    /// Only entries idle at least this long (`IDLE`, Redis 6.2 and later).
    public var minimumIdleMilliseconds: Int64?
    /// Only this consumer’s entries.
    public var consumer: Data?

    /// A filter: by default, every pending entry.
    public init(minimumIdleMilliseconds: Int64? = nil, consumer: Data? = nil) {
        self.minimumIdleMilliseconds = minimumIdleMilliseconds
        self.consumer = consumer
    }
}

/// The options of `XCLAIM`.
public struct RedisStreamClaimOptions: Hashable, Sendable {
    /// When the claimed entries count as last delivered.
    public enum Delivery: Hashable, Sendable {
        /// `IDLE`: this many milliseconds ago.
        case idle(milliseconds: Int64)
        /// `TIME`: at this time, in milliseconds since 1970.
        case time(milliseconds: Int64)
    }

    /// When the claimed entries count as delivered; nil for now.
    public var delivery: Delivery?
    /// `RETRYCOUNT`: sets each entry’s delivery count.
    public var retryCount: Int?
    /// `FORCE`: claims IDs even when they aren’t pending, as long as the entries exist.
    public var force: Bool

    /// Claim options: by default, none.
    public init(delivery: Delivery? = nil, retryCount: Int? = nil, force: Bool = false) {
        self.delivery = delivery
        self.retryCount = retryCount
        self.force = force
    }

    var arguments: [RedisArgument] {
        var arguments: [RedisArgument] = []
        switch delivery {
        case .idle(let milliseconds): arguments += ["IDLE", RedisArgument(milliseconds)]
        case .time(let milliseconds): arguments += ["TIME", RedisArgument(milliseconds)]
        case nil: break
        }
        if let retryCount { arguments += ["RETRYCOUNT", RedisArgument(retryCount)] }
        if force { arguments.append("FORCE") }
        return arguments
    }
}

/// What `XAUTOCLAIM` claimed.
public struct RedisStreamAutoClaim: Hashable, Sendable {
    /// Where the next call starts; `0-0` when the whole pending list has been gone through.
    public var nextStart: RedisStreamID
    /// The claimed entries (empty when only IDs were asked for).
    public var entries: [RedisStreamEntry]
    /// The claimed entries’ IDs.
    public var ids: [RedisStreamID]
    /// Pending IDs whose entries no longer exist, which the server dropped from the pending list (Redis 7.0 and later).
    public var deletedIDs: [RedisStreamID]

    /// What a claim returned, from its parts.
    public init(nextStart: RedisStreamID, entries: [RedisStreamEntry] = [], ids: [RedisStreamID] = [], deletedIDs: [RedisStreamID] = []) {
        self.nextStart = nextStart
        self.entries = entries
        self.ids = ids
        self.deletedIDs = deletedIDs
    }

    /// Whether the whole pending list has been gone through.
    public var isFinished: Bool { nextStart == .zero }
}

/// An entry to add when making a stream key: its ID and fields.
public struct RedisStreamNewEntry: Hashable, Sendable {
    /// The ID to add the entry with.
    public var id: RedisStreamNewID
    /// The entry’s fields, in order.
    public var fields: [RedisStreamField]

    /// An entry to add, by default with an ID the server chooses.
    public init(id: RedisStreamNewID = .automatic, fields: [RedisStreamField]) {
        self.id = id
        self.fields = fields
    }
}

/// What making a stream key did.
public struct RedisStreamCreation: Hashable, Sendable {
    /// The new entries’ IDs, in order.
    public var entryIDs: [RedisStreamID]
    /// Why the time to live couldn’t be set, when it couldn’t: the key was made without one.
    public var expiryError: RedisError?

    /// What making the key did, from its parts.
    public init(entryIDs: [RedisStreamID], expiryError: RedisError? = nil) {
        self.entryIDs = entryIDs
        self.expiryError = expiryError
    }
}

// MARK: Errors

/// Why a stream edit was refused before it was sent.
public enum RedisStreamError: Error, Hashable, Sendable, LocalizedError {
    /// The text isn’t an ID the command takes.
    case invalidID(String)
    /// `0-0`, which Redis never takes.
    case zeroID
    /// The ID isn’t greater than the stream’s last.
    case notAfterLast(id: String, last: RedisStreamID)
    /// The stream has used the largest ID there is.
    case exhausted
    /// An entry with no fields.
    case noFields
    /// The key exists already, so it can’t be made.
    case keyExists(RedisKey)
    /// The time to live isn’t one Redis takes.
    case invalidTTL(String)
    /// The option needs a newer server.
    case needsNewerServer(feature: String, version: RedisVersion, serverVersion: RedisVersion)

    /// The reason as a sentence, with advice where there is some.
    public var errorDescription: String? {
        switch self {
        case .invalidID(let text):
            "“\(text)” isn’t an entry ID. Enter * to let Redis choose one, or milliseconds and a sequence number such as 1700000000000-0."
        case .zeroID: "Redis doesn’t take 0-0 as an entry ID. Enter 0-1 or greater."
        case .notAfterLast(let id, let last): "The ID \(id) must be greater than the stream’s last ID, \(last)."
        case .exhausted: "The stream has used the largest ID there is, so it can’t take more entries."
        case .noFields: "An entry needs at least one field."
        case .keyExists(let key): "The key “\(key.text)” exists already. Choose another name."
        case .invalidTTL(let reason): reason
        case .needsNewerServer(let feature, let version, let serverVersion):
            "\(feature) needs Redis \(version.major).\(version.minor) or later, and this server runs \(serverVersion)."
        }
    }
}
