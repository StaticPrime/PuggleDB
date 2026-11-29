import Foundation

/// Reading stream replies, in RESP2 and RESP3 and from every server version since 5.0.
enum RedisStreamReplies {
    // MARK: IDs and entries

    /// An ID reply.
    static func id(_ value: RedisValue?, _ field: String) throws -> RedisStreamID {
        try RedisModuleKeyReply.required(value?.string.flatMap(RedisStreamID.init), field)
    }

    /// An ID reply, or nil when it’s null or missing.
    static func optionalID(_ value: RedisValue?) -> RedisStreamID? {
        guard let value, !value.isNull else { return nil }
        return value.string.flatMap(RedisStreamID.init)
    }

    /// `[id, [field, value, …]]`. Nil for an entry the server lists without fields, as `XCLAIM` and `XAUTOCLAIM` do
    /// for a pending ID whose entry was deleted on servers before 7.0.
    static func entry(_ value: RedisValue) throws -> RedisStreamEntry? {
        guard let parts = value.elements, parts.count == 2 else { throw RedisModuleKeyReply.invalid("entry") }
        let id = try id(parts[0], "entry ID")
        if parts[1].isNull { return nil }
        guard let pairs = parts[1].pairs else { throw RedisModuleKeyReply.invalid("entry fields") }
        let fields = try pairs.map { pair in
            RedisStreamField(name: try RedisModuleKeyReply.required(pair.key.data, "field name"),
                             value: try RedisModuleKeyReply.required(pair.value.data, "field value"))
        }
        return RedisStreamEntry(id: id, fields: fields)
    }

    /// A list of entries (`XRANGE`, `XREVRANGE`, `XCLAIM`); null is none.
    static func entries(_ value: RedisValue) throws -> [RedisStreamEntry] {
        if value.isNull { return [] }
        guard let items = value.elements else { throw RedisModuleKeyReply.invalid("entries") }
        return try items.compactMap(entry)
    }

    /// A list of IDs (`XCLAIM … JUSTID`, `XAUTOCLAIM … JUSTID`).
    static func ids(_ value: RedisValue) throws -> [RedisStreamID] {
        if value.isNull { return [] }
        guard let items = value.elements else { throw RedisModuleKeyReply.invalid("IDs") }
        return try items.map { try id($0, "ID") }
    }

    // MARK: XINFO

    /// `XINFO STREAM`: a map in RESP3, a flat list of names and values in RESP2.
    static func info(_ value: RedisValue) throws -> RedisStreamInfo {
        guard let pairs = value.pairs else { throw RedisModuleKeyReply.invalid("stream info") }
        func field(_ name: String) -> RedisValue? { pairs.first { $0.key.string == name }?.value }
        return RedisStreamInfo(
            length: try RedisModuleKeyReply.required(RedisModuleKeyReply.int(field("length")), "length"),
            radixTreeKeys: RedisModuleKeyReply.int(field("radix-tree-keys")),
            radixTreeNodes: RedisModuleKeyReply.int(field("radix-tree-nodes")),
            lastGeneratedID: optionalID(field("last-generated-id")),
            maxDeletedEntryID: optionalID(field("max-deleted-entry-id")),
            entriesAdded: RedisModuleKeyReply.int(field("entries-added")),
            recordedFirstEntryID: optionalID(field("recorded-first-entry-id")),
            groupCount: RedisModuleKeyReply.int(field("groups")) ?? 0,
            firstEntry: try field("first-entry").flatMap { $0.isNull ? nil : try entry($0) },
            lastEntry: try field("last-entry").flatMap { $0.isNull ? nil : try entry($0) },
            fields: pairs
        )
    }

    /// `XINFO GROUPS`: a list of maps (or flat lists).
    static func groups(_ value: RedisValue) throws -> [RedisStreamGroup] {
        guard let items = value.elements else { throw RedisModuleKeyReply.invalid("groups") }
        return try items.map { item in
            guard item.pairs != nil else { throw RedisModuleKeyReply.invalid("group") }
            return RedisStreamGroup(
                name: try RedisModuleKeyReply.required(item.field("name")?.data, "name"),
                consumerCount: RedisModuleKeyReply.int(item.field("consumers")) ?? 0,
                pendingCount: RedisModuleKeyReply.int(item.field("pending")) ?? 0,
                lastDeliveredID: optionalID(item.field("last-delivered-id")) ?? .zero,
                entriesRead: RedisModuleKeyReply.int(item.field("entries-read")),
                lag: RedisModuleKeyReply.int(item.field("lag"))
            )
        }
    }

    /// `XINFO CONSUMERS`: a list of maps (or flat lists). `inactive` came in 7.2; -1 there means never.
    static func consumers(_ value: RedisValue) throws -> [RedisStreamConsumer] {
        guard let items = value.elements else { throw RedisModuleKeyReply.invalid("consumers") }
        return try items.map { item in
            guard item.pairs != nil else { throw RedisModuleKeyReply.invalid("consumer") }
            var inactivity: RedisStreamInactivity?
            if let inactive = item.field("inactive")?.int {
                inactivity = inactive < 0 ? .neverRead : .milliseconds(inactive)
            }
            return RedisStreamConsumer(
                name: try RedisModuleKeyReply.required(item.field("name")?.data, "name"),
                pendingCount: RedisModuleKeyReply.int(item.field("pending")) ?? 0,
                idleMilliseconds: item.field("idle")?.int ?? 0,
                inactivity: inactivity
            )
        }
    }

    // MARK: XPENDING

    /// `XPENDING key group`: `[count, smallest, greatest, [[consumer, count], …]]`, with nulls when nothing is pending.
    static func pendingSummary(_ value: RedisValue) throws -> RedisStreamPendingSummary {
        guard let parts = value.elements, parts.count == 4 else { throw RedisModuleKeyReply.invalid("pending summary") }
        var consumers: [RedisStreamPendingConsumer] = []
        if let list = parts[3].elements {
            consumers = try list.map { item in
                guard let pair = item.elements, pair.count == 2 else { throw RedisModuleKeyReply.invalid("pending consumer") }
                return RedisStreamPendingConsumer(name: try RedisModuleKeyReply.required(pair[0].data, "consumer"),
                                                  count: try RedisModuleKeyReply.required(RedisModuleKeyReply.int(pair[1]), "consumer count"))
            }
        } else if let pairs = parts[3].pairs {
            consumers = try pairs.map { pair in
                RedisStreamPendingConsumer(name: try RedisModuleKeyReply.required(pair.key.data, "consumer"),
                                           count: try RedisModuleKeyReply.required(RedisModuleKeyReply.int(pair.value), "consumer count"))
            }
        }
        return RedisStreamPendingSummary(count: RedisModuleKeyReply.int(parts[0]) ?? 0, smallestID: optionalID(parts[1]),
                                         greatestID: optionalID(parts[2]), consumers: consumers)
    }

    /// `XPENDING key group start end count`: `[[id, consumer, idle, deliveries], …]`.
    static func pendingEntries(_ value: RedisValue) throws -> [RedisStreamPendingEntry] {
        guard let items = value.elements else { throw RedisModuleKeyReply.invalid("pending entries") }
        return try items.map { item in
            guard let parts = item.elements, parts.count == 4 else { throw RedisModuleKeyReply.invalid("pending entry") }
            return RedisStreamPendingEntry(id: try id(parts[0], "pending ID"),
                                           consumer: try RedisModuleKeyReply.required(parts[1].data, "consumer"),
                                           idleMilliseconds: try RedisModuleKeyReply.required(parts[2].int, "idle"),
                                           deliveryCount: try RedisModuleKeyReply.required(RedisModuleKeyReply.int(parts[3]), "deliveries"))
        }
    }

    // MARK: XAUTOCLAIM

    /// `XAUTOCLAIM`: `[next start, entries or IDs, deleted IDs]`; the deleted IDs came in 7.0.
    static func autoClaim(_ value: RedisValue, justIDs: Bool) throws -> RedisStreamAutoClaim {
        guard let parts = value.elements, parts.count >= 2 else { throw RedisModuleKeyReply.invalid("auto claim") }
        let next = try id(parts[0], "next start")
        let deleted = parts.count > 2 ? try ids(parts[2]) : []
        if justIDs {
            return RedisStreamAutoClaim(nextStart: next, ids: try ids(parts[1]), deletedIDs: deleted)
        }
        let claimed = try entries(parts[1])
        return RedisStreamAutoClaim(nextStart: next, entries: claimed, ids: claimed.map(\.id), deletedIDs: deleted)
    }
}
