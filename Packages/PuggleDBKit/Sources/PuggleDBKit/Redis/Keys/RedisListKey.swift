import Foundation

/// Which end of a list.
public enum RedisListEnd: String, Hashable, Sendable, CaseIterable {
    /// The start: index 0.
    case head
    /// The end: index -1.
    case tail
}

/// A list’s element and its index.
public struct RedisListElement: Hashable, Sendable, Identifiable {
    /// Its index from the start, 0 being the first.
    public var index: Int
    /// The element’s value.
    public var value: Data

    public init(index: Int, value: Data) {
        self.index = index
        self.value = value
    }

    /// Its index, which is unique in a page.
    public var id: Int { index }
}

/// One page of a list’s elements, by index.
public struct RedisListPage: Hashable, Sendable {
    /// The page’s elements, in index order.
    public var elements: [RedisListElement]
    /// The index of the page’s first element.
    public var offset: Int
    /// The list’s elements when the page was read (`LLEN`).
    public var length: Int

    public init(elements: [RedisListElement], offset: Int, length: Int) {
        self.elements = elements
        self.offset = offset
        self.length = length
    }

    /// Whether elements come after the page.
    public var hasMore: Bool { offset + elements.count < length }
}

/// Elements taken off one end of a list.
public struct RedisListPop: Hashable, Sendable {
    /// The elements, in the order they came off.
    public var elements: [Data]
    /// Whether the list is gone, its last elements taken.
    public var keyDeleted: Bool

    public init(elements: [Data], keyDeleted: Bool) {
        self.elements = elements
        self.keyDeleted = keyDeleted
    }
}

/// Reads and changes a list key: its elements by index a page at a time, pushing and popping at either end, setting an
/// element and removing elements by value.
public struct RedisListKey: Sendable {
    /// Elements a page holds.
    public static let pageSize = 500

    /// The list’s name.
    public let key: RedisKey
    let access: RedisKeyAccess

    public init(session: any RedisSession, database: Int, key: RedisKey) {
        self.key = key
        access = RedisKeyAccess(session: session, database: database, key: key, type: .list)
    }

    /// The list’s elements (`LLEN`).
    public func length() async throws -> Int {
        try await access.expectLength(try await access.pipeline([access.command("LLEN")]).first ?? .null)
    }

    /// `count` elements from index `offset` (`LRANGE`), with the list’s length, in one pipeline.
    public func elements(from offset: Int = 0, count: Int = RedisListKey.pageSize) async throws -> RedisListPage {
        guard offset >= 0, count > 0 else { throw RedisKeyError.invalidInput("A page starts at index 0 or later and holds at least one element.") }
        let replies = try await access.pipeline([access.command("LLEN"), access.command("LRANGE", RedisArgument(offset), RedisArgument(offset + count - 1))])
        guard replies.count == 2 else { throw DatabaseError.invalidReply(InvalidReplyError(field: "LRANGE")) }
        let length = try await access.expectLength(replies[0])
        let values = try await access.checked(replies[1]).elements ?? []
        let elements = values.enumerated().map { RedisListElement(index: offset + $0.offset, value: RedisKeyReplies.bytes($0.element)) }
        return RedisListPage(elements: elements, offset: offset, length: length)
    }

    /// The element at an index (`LINDEX`; negative counts from the end, -1 being the last), with its index from the
    /// start; nil when the list has no element there.
    public func element(at index: Int) async throws -> RedisListElement? {
        let replies = try await access.pipeline([access.command("LLEN"), access.command("LINDEX", RedisArgument(index))])
        guard replies.count == 2 else { throw DatabaseError.invalidReply(InvalidReplyError(field: "LINDEX")) }
        let length = try await access.expectLength(replies[0])
        guard let value = try await access.checked(replies[1]).data else { return nil }
        return RedisListElement(index: index < 0 ? length + index : index, value: value)
    }

    // MARK: Changing

    /// Adds elements at one end, in the order given: pushed at the head, the list then starts with them as given;
    /// pushed at the tail, it ends with them. Uses `LPUSHX` and `RPUSHX`, which refuse rather than bring back a list
    /// deleted meanwhile (`RedisKeyError.keyNotFound`). Returns the list’s new length.
    @discardableResult
    public func push(_ values: [Data], to end: RedisListEnd) async throws -> Int {
        try access.requireWritable()
        guard !values.isEmpty else { throw RedisKeyError.invalidInput("Add at least one element.") }
        let name = end == .head ? "LPUSHX" : "RPUSHX"
        let ordered = end == .head ? Array(values.reversed()) : values
        let commands: [RedisCommand] = if access.server.version >= RedisVersion(4) {
            [access.command(name, arguments: RedisKeyReplies.arguments(ordered))]
        } else {
            // Before Redis 4.0, LPUSHX and RPUSHX take one element at a time.
            ordered.map { access.command(name, RedisArgument($0)) }
        }
        var length = 0
        for reply in try await access.pipeline(commands) {
            length = Int(try await access.checked(reply).int ?? 0)
            if length == 0 { throw RedisKeyError.keyNotFound(key) }
        }
        return length
    }

    /// Replaces the element at an index (`LSET`; negative counts from the end). An index the list doesn’t reach any
    /// more throws `RedisKeyError.indexOutOfRange`.
    public func set(_ value: Data, at index: Int) async throws {
        try access.requireWritable()
        do {
            _ = try await access.send(access.command("LSET", RedisArgument(index), RedisArgument(value)))
        } catch let error as RedisError where error.message.lowercased().contains("out of range") {
            throw RedisKeyError.indexOutOfRange(key, index: index)
        }
    }

    /// Takes `count` elements off one end and returns them: `LPOP` or `RPOP` with a count on Redis 6.2 and later;
    /// before that, one pop for each element in a transaction, so they still come off together. Taking the last ones
    /// deletes the list, which the result says.
    public func pop(_ count: Int, from end: RedisListEnd) async throws -> RedisListPop {
        try access.requireWritable()
        guard count >= 1 else { throw RedisKeyError.invalidInput("Remove at least one element.") }
        let name = end == .head ? "LPOP" : "RPOP"
        if count == 1 || access.capabilities.popCount {
            let pop = count == 1 ? access.command(name) : access.command(name, RedisArgument(count))
            let replies = try await access.pipeline([pop, access.command("EXISTS")])
            guard replies.count == 2 else { throw DatabaseError.invalidReply(InvalidReplyError(field: name)) }
            let reply = try await access.checked(replies[0])
            if reply.isNull { throw RedisKeyError.keyNotFound(key) }
            let elements = reply.elements.map { $0.compactMap(\.data) } ?? reply.data.map { [$0] } ?? []
            return RedisListPop(elements: elements, keyDeleted: replies[1].int == 0)
        }
        let length = try await self.length()
        let pops = Array(repeating: access.command(name), count: min(count, length))
        let results = try await access.transaction(pops + [access.command("EXISTS")])
        var elements: [Data] = []
        for reply in results.dropLast() {
            if let value = try await access.checked(reply).data { elements.append(value) }
        }
        if elements.isEmpty { throw RedisKeyError.keyNotFound(key) }
        return RedisListPop(elements: elements, keyDeleted: results.last?.int == 0)
    }

    /// Removes elements equal to `value` (`LREM`): all of them when `count` is 0, else the first `count` from the head,
    /// or for a negative `count`, from the tail. Removing the last ones deletes the list, which the result says.
    public func remove(_ value: Data, count: Int = 0) async throws -> RedisKeyElementRemoval {
        try access.requireWritable()
        return try await access.removal(access.command("LREM", RedisArgument(count), RedisArgument(value)))
    }
}
