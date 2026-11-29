import Foundation

// Stream commands: XADD, XLEN, XRANGE, XREVRANGE, XDEL, XTRIM, XREAD, XREADGROUP, XINFO STREAM/GROUPS/CONSUMERS,
// XGROUP CREATE/SETID/DESTROY/CREATECONSUMER/DELCONSUMER, XPENDING, XACK and XCLAIM. Reads never block.
extension RedisSampleServer {
    /// A stream key's stream: nil when missing, a refusal when the key holds another type.
    func streamValue(_ key: Data, _ call: RedisSampleCall) -> Result<RedisSampleStream?, RedisSampleRefusal> {
        guard let value = read(key, call) else { return .success(nil) }
        guard case .stream(let stream) = value else { return .failure(RedisSampleRefusal(RedisSampleError.wrongType)) }
        return .success(stream)
    }

    /// An entry as Redis replies with it: its ID and its fields and values.
    static func entryReply(_ entry: RedisSampleStream.Entry) -> RedisValue {
        .array([.bulk(entry.id.data), .array(entry.fields.map { .bulk($0) })])
    }

    // MARK: Trimming options

    /// MAXLEN or MINID, exact or approximate, with an optional LIMIT.
    private struct TrimRule {
        var maximumLength: Int64?
        var minimumID: RedisSampleStreamID?
        var approximate = false
        var limit: Int64?
    }

    /// Reads a trim rule at `index` (MAXLEN/MINID [=|~] threshold [LIMIT count]) and moves past it.
    private func trimRule(_ call: RedisSampleCall, _ index: inout Int, into rule: inout TrimRule?) -> RedisValue? {
        let strategy = call.upper(index)
        guard index + 1 < call.count else { return RedisSampleError.syntax }
        var current = rule ?? TrimRule()
        if (strategy == "MAXLEN" && current.minimumID != nil) || (strategy == "MINID" && current.maximumLength != nil) {
            return RedisSampleError.reply("ERR syntax error, MAXLEN and MINID options at the same time are not compatible")
        }
        index += 1
        if call.text(index) == "~" || call.text(index) == "=" {
            current.approximate = call.text(index) == "~"
            index += 1
            guard index < call.count else { return RedisSampleError.syntax }
        }
        if strategy == "MAXLEN" {
            guard let length = RedisSampleNumbers.integer(call[index]) else { return RedisSampleError.notInteger }
            guard length >= 0 else { return RedisSampleError.reply("ERR The MAXLEN argument must be >= 0.") }
            current.maximumLength = length
        } else {
            guard let id = RedisSampleStreamID.parse(call[index]) else { return RedisSampleError.invalidStreamID }
            current.minimumID = id
        }
        index += 1
        rule = current
        return nil
    }

    /// Trims a stream by a rule and returns how many entries went. Approximate trimming only removes whole nodes of
    /// `stream-node-max-entries` entries, as Redis does.
    private func trim(_ stream: RedisSampleStream, _ rule: TrimRule) -> Int {
        var removable = 0
        if let maximumLength = rule.maximumLength {
            removable = max(0, stream.count - Int(min(maximumLength, Int64(Int.max))))
        } else if let minimumID = rule.minimumID {
            removable = stream.entries.redisSampleFirstIndex { $0.id >= minimumID }
        }
        if rule.approximate {
            let nodeSize = max(1, Int(state.settings.integer("stream-node-max-entries") ?? 100))
            removable = removable / nodeSize * nodeSize
            let limit = Int(rule.limit ?? Int64(nodeSize * 100))
            if limit > 0 { removable = min(removable, limit / nodeSize * nodeSize) }
        }
        guard removable > 0 else { return 0 }
        stream.trimFront(removable)
        return removable
    }

    /// XADD: appends an entry to a stream, creating it when needed, perhaps trimming it.
    func xadd(_ call: RedisSampleCall) -> RedisValue {
        var index = 2
        var makeStream = true
        var rule: TrimRule?
        var limit: Int64?
        options: while index < call.count {
            switch call.upper(index) {
            case "NOMKSTREAM":
                makeStream = false
                index += 1
            case "MAXLEN", "MINID":
                if let refusal = trimRule(call, &index, into: &rule) { return refusal }
            case "LIMIT":
                guard index + 1 < call.count, let parsed = RedisSampleNumbers.integer(call[index + 1]) else { return RedisSampleError.notInteger }
                guard parsed >= 0 else { return RedisSampleError.reply("ERR The LIMIT argument must be >= 0.") }
                limit = parsed
                index += 2
            default:
                break options
            }
        }
        if limit != nil {
            guard rule != nil else { return RedisSampleError.reply("ERR syntax error, LIMIT cannot be used without specifying a trimming strategy") }
            guard rule?.approximate == true else { return RedisSampleError.reply("ERR syntax error, LIMIT cannot be used without the special ~ option") }
            rule?.limit = limit
        }
        guard index < call.count else { return RedisSampleError.syntax }
        let idArgument = call[index]
        let fields = Array(call.arguments.dropFirst(index + 1))
        guard !fields.isEmpty, fields.count % 2 == 0 else { return RedisSampleError.wrongArity("xadd") }
        // Parse the ID: "*", "ms-*", "ms" or "ms-seq".
        var explicit: RedisSampleStreamID?
        var autoSequenceFor: UInt64?
        if idArgument != Data("*".utf8) {
            let text = RedisSampleText.string(idArgument)
            if text.hasSuffix("-*") {
                guard let milliseconds = RedisSampleStreamID.parse(Data(text.dropLast(2).utf8))?.milliseconds, !text.dropLast(2).contains("-") else {
                    return RedisSampleError.invalidStreamID
                }
                autoSequenceFor = milliseconds
            } else {
                guard let parsed = RedisSampleStreamID.parse(idArgument) else { return RedisSampleError.invalidStreamID }
                explicit = parsed
            }
        }
        if explicit == .zero { return RedisSampleError.reply("ERR The ID specified in XADD must be greater than 0-0") }
        switch streamValue(call[1], call) {
        case .failure(let refusal):
            return refusal.reply
        case .success(let existing):
            if existing == nil, !makeStream { return .null }
            let stream = existing ?? RedisSampleStream()
            let id: RedisSampleStreamID
            if let explicit {
                guard explicit > stream.lastID else {
                    return RedisSampleError.reply("ERR The ID specified in XADD is equal or smaller than the target stream top item")
                }
                id = explicit
            } else if let milliseconds = autoSequenceFor {
                if milliseconds == stream.lastID.milliseconds {
                    guard stream.lastID.sequence < .max else {
                        return RedisSampleError.reply("ERR The ID specified in XADD is equal or smaller than the target stream top item")
                    }
                    id = RedisSampleStreamID(milliseconds: milliseconds, sequence: stream.lastID.sequence + 1)
                } else if milliseconds > stream.lastID.milliseconds {
                    id = RedisSampleStreamID(milliseconds: milliseconds, sequence: milliseconds == 0 ? 1 : 0)
                } else {
                    return RedisSampleError.reply("ERR The ID specified in XADD is equal or smaller than the target stream top item")
                }
            } else {
                let now = UInt64(max(0, call.now))
                if now > stream.lastID.milliseconds {
                    id = RedisSampleStreamID(milliseconds: now, sequence: 0)
                } else {
                    guard let next = stream.lastID.next else {
                        return RedisSampleError.reply("ERR The stream has exhausted the last possible ID, unable to add more items")
                    }
                    id = next
                }
            }
            if stream.lastID == .maximum { return RedisSampleError.reply("ERR The stream has exhausted the last possible ID, unable to add more items") }
            stream.append(id, fields: fields)
            if existing == nil { store(call[1], .stream(stream), database: call.database, now: call.now) }
            if let rule { _ = trim(stream, rule) }
            modified(call[1], database: call.database, now: call.now)
            return .bulk(id.data)
        }
    }

    /// XLEN: returns how many entries a stream holds.
    func xlen(_ call: RedisSampleCall) -> RedisValue {
        switch streamValue(call[1], call) {
        case .success(let stream): return .number(stream?.count ?? 0)
        case .failure(let refusal): return refusal.reply
        }
    }

    /// A range bound: "-", "+", an ID, an ID's milliseconds, or "(" before either for an exclusive bound.
    private func rangeBound(_ data: Data, isStart: Bool) -> RedisSampleStreamID?? {
        if data.first == 0x28 {
            guard let id = RedisSampleStreamID.parse(Data(data.dropFirst()), missingSequence: isStart ? 0 : .max) else { return .none }
            return .some(isStart ? id.next : id.previous)
        }
        guard let id = RedisSampleStreamID.parse(data, missingSequence: isStart ? 0 : .max, allowingSpecial: true) else { return .none }
        return .some(id)
    }

    /// XRANGE and XREVRANGE: returns the entries between two IDs, oldest first.
    func xrange(_ call: RedisSampleCall) -> RedisValue {
        let reverse = call.name == "XREVRANGE"
        let startArgument = reverse ? call[3] : call[2]
        let endArgument = reverse ? call[2] : call[3]
        guard case .some(let start) = rangeBound(startArgument, isStart: true), case .some(let end) = rangeBound(endArgument, isStart: false) else {
            return RedisSampleError.invalidStreamID
        }
        var limit: Int?
        if call.count > 4 {
            guard call.count == 6, call.upper(4) == "COUNT" else { return RedisSampleError.syntax }
            guard let count = RedisSampleNumbers.integer(call[5]) else { return RedisSampleError.notInteger }
            if count <= 0 { return .null }
            limit = Int(min(count, Int64(Int32.max)))
        }
        switch streamValue(call[1], call) {
        case .success(let stream):
            guard let stream, let start, let end else { return .array([]) }
            return .array(stream.range(start, end, limit: limit, reverse: reverse).map(Self.entryReply))
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// XDEL: deletes entries from a stream.
    func xdel(_ call: RedisSampleCall) -> RedisValue {
        var ids: [RedisSampleStreamID] = []
        for argument in call.arguments.dropFirst(2) {
            guard let id = RedisSampleStreamID.parse(argument) else { return RedisSampleError.invalidStreamID }
            ids.append(id)
        }
        switch streamValue(call[1], call) {
        case .success(let stream):
            guard let stream else { return .integer(0) }
            var deleted = 0
            for id in ids where stream.delete(id) { deleted += 1 }
            if deleted > 0 { modified(call[1], database: call.database, now: call.now) }
            return .number(deleted)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// XTRIM: removes a stream's oldest entries, down to a length or up to an ID.
    func xtrim(_ call: RedisSampleCall) -> RedisValue {
        var index = 2
        var rule: TrimRule?
        guard ["MAXLEN", "MINID"].contains(call.upper(index)) else { return RedisSampleError.syntax }
        if let refusal = trimRule(call, &index, into: &rule) { return refusal }
        if index < call.count {
            guard call.upper(index) == "LIMIT", index + 1 < call.count else { return RedisSampleError.syntax }
            guard let limit = RedisSampleNumbers.integer(call[index + 1]) else { return RedisSampleError.notInteger }
            guard rule?.approximate == true else { return RedisSampleError.reply("ERR syntax error, LIMIT cannot be used without the special ~ option") }
            rule?.limit = limit
            index += 2
            guard index == call.count else { return RedisSampleError.syntax }
        }
        switch streamValue(call[1], call) {
        case .success(let stream):
            guard let stream, let rule else { return .integer(0) }
            let removed = trim(stream, rule)
            if removed > 0 { modified(call[1], database: call.database, now: call.now) }
            return .number(removed)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    // MARK: Reading

    /// XREAD and XREADGROUP: returns entries after given IDs from one or more streams (this server answers at once instead of waiting).
    func xread(_ call: RedisSampleCall) -> RedisValue {
        let isGroup = call.name == "XREADGROUP"
        var index = 1
        var group: Data?
        var consumer: Data?
        var count: Int?
        var noAck = false
        var streamsAt: Int?
        while index < call.count {
            switch call.upper(index) {
            case "GROUP" where isGroup && index + 2 < call.count:
                group = call[index + 1]
                consumer = call[index + 2]
                index += 3
            case "COUNT" where index + 1 < call.count:
                guard let parsed = RedisSampleNumbers.integer(call[index + 1]) else { return RedisSampleError.notInteger }
                count = parsed <= 0 ? nil : Int(min(parsed, Int64(Int32.max)))
                index += 2
            case "BLOCK" where index + 1 < call.count:
                guard let timeout = RedisSampleNumbers.integer(call[index + 1]) else { return RedisSampleError.reply("ERR timeout is not an integer or out of range") }
                guard timeout >= 0 else { return RedisSampleError.reply("ERR timeout is negative") }
                index += 2
            case "NOACK" where isGroup:
                noAck = true
                index += 1
            case "STREAMS":
                streamsAt = index + 1
                index = call.count
            default:
                return RedisSampleError.syntax
            }
        }
        if isGroup, group == nil { return RedisSampleError.reply("ERR Missing GROUP option for XREADGROUP") }
        guard let streamsAt else { return RedisSampleError.syntax }
        let remaining = call.count - streamsAt
        guard remaining > 0, remaining % 2 == 0 else {
            return RedisSampleError.reply("ERR Unbalanced '\(call.text(0).lowercased())' list of streams: for each stream key an ID or '\(isGroup ? ">" : "$")' must be specified.")
        }
        let keys = Array(call.arguments[streamsAt..<(streamsAt + remaining / 2)])
        let ids = Array(call.arguments[(streamsAt + remaining / 2)...])
        var results: [(Data, RedisValue)] = []
        for (key, idArgument) in zip(keys, ids) {
            let stream: RedisSampleStream?
            switch streamValue(key, call) {
            case .success(let found): stream = found
            case .failure(let refusal): return refusal.reply
            }
            if isGroup, let group, let consumer {
                guard let stream, let groupState = stream.groups[group] else {
                    return RedisSampleError.reply("NOGROUP No such key '\(RedisSampleText.string(key))' or consumer group '\(RedisSampleText.string(group))' in XREADGROUP with GROUP option")
                }
                let reader = groupState.consumer(consumer, now: call.now) ?? RedisSampleStream.Consumer(name: consumer, seenAt: call.now)
                reader.seenAt = call.now
                if idArgument == Data(">".utf8) {
                    let after = groupState.lastDeliveredID.next ?? .maximum
                    let delivered = groupState.lastDeliveredID == .maximum ? [] : stream.range(after, .maximum, limit: count, reverse: false)
                    guard !delivered.isEmpty else { continue }
                    reader.activeAt = call.now
                    for entry in delivered {
                        stream.advance(groupState, to: entry.id)
                        guard !noAck else { continue }
                        if let previous = groupState.pending[entry.id] {
                            groupState.consumers[previous.consumer]?.pending.remove(entry.id)
                        }
                        groupState.pending[entry.id] = RedisSampleStream.Pending(consumer: consumer, deliveredAt: call.now, deliveries: 1)
                        reader.pending.insert(entry.id)
                    }
                    modified(key, database: call.database, now: call.now)
                    results.append((key, .array(delivered.map(Self.entryReply))))
                } else {
                    guard let after = RedisSampleStreamID.parse(idArgument) else { return RedisSampleError.invalidStreamID }
                    var history: [RedisValue] = []
                    for id in reader.pending.sorted() where id > after {
                        if let limit = count, history.count >= limit { break }
                        groupState.pending[id]?.deliveredAt = call.now
                        groupState.pending[id]?.deliveries += 1
                        if let entry = stream.entry(id) {
                            history.append(Self.entryReply(entry))
                        } else {
                            history.append(.array([.bulk(id.data), .null]))
                        }
                    }
                    if !history.isEmpty { reader.activeAt = call.now }
                    results.append((key, .array(history)))
                }
            } else {
                if idArgument == Data(">".utf8) {
                    return RedisSampleError.reply("ERR The > ID can be specified only when calling XREADGROUP using the GROUP <group> <consumer> option.")
                }
                let after: RedisSampleStreamID
                if idArgument == Data("$".utf8) {
                    continue
                } else if idArgument == Data("+".utf8) {
                    guard let last = stream?.entries.last else { continue }
                    results.append((key, .array([Self.entryReply(last)])))
                    continue
                } else {
                    guard let parsed = RedisSampleStreamID.parse(idArgument) else { return RedisSampleError.invalidStreamID }
                    after = parsed
                }
                guard let stream, let start = after.next else { continue }
                let entries = stream.range(start, .maximum, limit: count, reverse: false)
                guard !entries.isEmpty else { continue }
                results.append((key, .array(entries.map(Self.entryReply))))
            }
        }
        guard !results.isEmpty else { return .null }
        if call.reply.isRESP3 { return .map(results.map { RedisPair(key: .bulk($0.0), value: $0.1) }) }
        return .array(results.map { .array([.bulk($0.0), $0.1]) })
    }

    // MARK: XINFO

    /// XINFO STREAM: describes a stream: its length, IDs, groups and first and last entries, or everything with FULL.
    func xinfoStream(_ call: RedisSampleCall) -> RedisValue {
        var full = false
        var fullCount = 10
        if call.count > 3 {
            guard call.upper(3) == "FULL" else { return RedisSampleError.syntax }
            full = true
            if call.count == 6, call.upper(4) == "COUNT" {
                guard let parsed = RedisSampleNumbers.integer(call[5]) else { return RedisSampleError.notInteger }
                fullCount = parsed <= 0 ? Int.max : Int(min(parsed, Int64(Int32.max)))
            } else if call.count != 4 {
                return RedisSampleError.syntax
            }
        }
        switch streamValue(call[2], call) {
        case .failure(let refusal):
            return refusal.reply
        case .success(nil):
            return RedisSampleError.noSuchKey
        case .success(let stream?):
            let reply = call.reply
            let nodeSize = max(1, Int(state.settings.integer("stream-node-max-entries") ?? 100))
            let radixKeys = max(1, (stream.count + nodeSize - 1) / nodeSize)
            var fields: [(String, RedisValue)] = [
                ("length", .number(stream.count)),
                ("radix-tree-keys", .number(stream.count == 0 ? 0 : radixKeys)),
                ("radix-tree-nodes", .number(stream.count == 0 ? 1 : radixKeys + radixKeys / 2 + (radixKeys > 1 ? 1 : 0))),
                ("last-generated-id", .bulk(stream.lastID.data)),
                ("max-deleted-entry-id", .bulk(stream.maxDeletedID.data)),
                ("entries-added", .integer(stream.entriesAdded)),
                ("recorded-first-entry-id", .bulk(stream.firstID.data)),
            ]
            if full {
                fields.append(("entries", .array(stream.entries.prefix(fullCount).map(Self.entryReply))))
                let groups: [RedisValue] = stream.orderedGroups.map { fullDescription(of: $0, in: stream, reply: reply, limit: fullCount) }
                fields.append(("groups", .array(groups)))
            } else {
                fields.append(("groups", .number(stream.groups.count)))
                fields.append(("first-entry", stream.entries.first.map(Self.entryReply) ?? .null))
                fields.append(("last-entry", stream.entries.last.map(Self.entryReply) ?? .null))
            }
            return reply.map(named: fields)
        }
    }

    /// XINFO GROUPS: describes a stream's consumer groups.
    func xinfoGroups(_ call: RedisSampleCall) -> RedisValue {
        switch streamValue(call[2], call) {
        case .failure(let refusal):
            return refusal.reply
        case .success(nil):
            return RedisSampleError.noSuchKey
        case .success(let stream?):
            return .array(stream.orderedGroups.map { summary(of: $0, in: stream, reply: call.reply) })
        }
    }

    /// A group as `XINFO GROUPS` describes it.
    private func summary(of group: RedisSampleStream.Group, in stream: RedisSampleStream, reply: RedisSampleReplyBuilder) -> RedisValue {
        let entriesRead: RedisValue = group.entriesRead >= 0 ? .integer(group.entriesRead) : .null
        let lag: RedisValue = stream.lag(of: group).map { RedisValue.integer($0) } ?? .null
        let fields: [(String, RedisValue)] = [
            ("name", .bulk(group.name)),
            ("consumers", .number(group.consumers.count)),
            ("pending", .number(group.pending.count)),
            ("last-delivered-id", .bulk(group.lastDeliveredID.data)),
            ("entries-read", entriesRead),
            ("lag", lag),
        ]
        return reply.map(named: fields)
    }

    /// A group as `XINFO STREAM … FULL` describes it, with its pending entries and consumers.
    private func fullDescription(of group: RedisSampleStream.Group, in stream: RedisSampleStream, reply: RedisSampleReplyBuilder,
                                 limit: Int) -> RedisValue {
        let entriesRead: RedisValue = group.entriesRead >= 0 ? .integer(group.entriesRead) : .null
        let lag: RedisValue = stream.lag(of: group).map { RedisValue.integer($0) } ?? .null
        var pending: [RedisValue] = []
        for id in group.pendingIDs.prefix(limit) {
            guard let entry = group.pending[id] else { continue }
            pending.append(.array([.bulk(id.data), .bulk(entry.consumer), .integer(entry.deliveredAt), .integer(entry.deliveries)]))
        }
        var consumers: [RedisValue] = []
        for consumer in group.orderedConsumers {
            var owned: [RedisValue] = []
            for id in consumer.pending.sorted().prefix(limit) {
                guard let entry = group.pending[id] else { continue }
                owned.append(.array([.bulk(id.data), .integer(entry.deliveredAt), .integer(entry.deliveries)]))
            }
            let fields: [(String, RedisValue)] = [
                ("name", .bulk(consumer.name)),
                ("seen-time", .integer(consumer.seenAt)),
                ("active-time", .integer(consumer.activeAt)),
                ("pel-count", .number(consumer.pending.count)),
                ("pending", .array(owned)),
            ]
            consumers.append(reply.map(named: fields))
        }
        let fields: [(String, RedisValue)] = [
            ("name", .bulk(group.name)),
            ("last-delivered-id", .bulk(group.lastDeliveredID.data)),
            ("entries-read", entriesRead),
            ("lag", lag),
            ("pel-count", .number(group.pending.count)),
            ("pending", .array(pending)),
            ("consumers", .array(consumers)),
        ]
        return reply.map(named: fields)
    }

    /// XINFO CONSUMERS: describes a group's consumers.
    func xinfoConsumers(_ call: RedisSampleCall) -> RedisValue {
        switch streamValue(call[2], call) {
        case .failure(let refusal):
            return refusal.reply
        case .success(nil):
            return RedisSampleError.noSuchKey
        case .success(let stream?):
            guard let group = stream.groups[call[3]] else {
                return RedisSampleError.reply("NOGROUP No such consumer group '\(call.text(3))' for key name '\(call.text(2))'")
            }
            return .array(group.orderedConsumers.map { consumer in
                call.reply.map(named: [
                    ("name", .bulk(consumer.name)),
                    ("pending", .number(consumer.pending.count)),
                    ("idle", .integer(max(0, call.now - consumer.seenAt))),
                    ("inactive", .integer(consumer.activeAt < 0 ? -1 : max(0, call.now - consumer.activeAt))),
                ])
            })
        }
    }

    /// XINFO HELP: lists XINFO's subcommands.
    func xinfoHelp(_ call: RedisSampleCall) -> RedisValue {
        Self.help("XINFO", [
            ("CONSUMERS <key> <groupname>", "Show the consumers of a group, with their pending counts and idle times."),
            ("GROUPS <key>", "Show the consumer groups of a stream."),
            ("STREAM <key> [FULL [COUNT <count>]]", "Show a stream’s length, IDs and first and last entries, or everything with FULL."),
        ])
    }

    // MARK: XGROUP

    /// A group's starting ID: "$" is the stream's last ID.
    private func groupID(_ data: Data, stream: RedisSampleStream?) -> RedisSampleStreamID? {
        if data == Data("$".utf8) { return stream?.lastID ?? .zero }
        return RedisSampleStreamID.parse(data)
    }

    /// Reads XGROUP's optional `ENTRIESREAD n`.
    private func entriesReadOption(_ call: RedisSampleCall, from index: Int) -> Result<Int64?, RedisSampleRefusal> {
        guard index < call.count else { return .success(nil) }
        guard call.count == index + 2, call.upper(index) == "ENTRIESREAD" else {
            return .failure(RedisSampleRefusal(RedisSampleError.reply("ERR unknown subcommand or wrong number of arguments for '\(call.upper(1))'. Try XGROUP HELP.")))
        }
        guard let value = RedisSampleNumbers.integer(call[index + 1]) else { return .failure(RedisSampleRefusal(RedisSampleError.notInteger)) }
        guard value >= -1 else { return .failure(RedisSampleRefusal(RedisSampleError.reply("ERR value for ENTRIESREAD must be positive or -1"))) }
        return .success(value)
    }

    /// XGROUP CREATE: creates a consumer group that reads from after an ID ($ for new entries only).
    func xgroupCreate(_ call: RedisSampleCall) -> RedisValue {
        var makeStream = false
        var index = 5
        if index < call.count, call.upper(index) == "MKSTREAM" {
            makeStream = true
            index += 1
        }
        let entriesRead: Int64?
        switch entriesReadOption(call, from: index) {
        case .success(let value): entriesRead = value
        case .failure(let refusal): return refusal.reply
        }
        switch streamValue(call[2], call) {
        case .failure(let refusal):
            return refusal.reply
        case .success(let existing):
            guard let id = groupID(call[4], stream: existing) else { return RedisSampleError.invalidStreamID }
            let stream: RedisSampleStream
            if let existing {
                stream = existing
            } else {
                guard makeStream else { return RedisSampleError.streamKeyMissing }
                stream = RedisSampleStream()
                store(call[2], .stream(stream), database: call.database, now: call.now)
            }
            guard stream.groups[call[3]] == nil else { return RedisSampleError.reply("BUSYGROUP Consumer Group name already exists") }
            var read = entriesRead ?? (call[4] == Data("$".utf8) && existing != nil ? stream.entriesAdded : -1)
            // A group can't have read more entries than the stream has had.
            if read > stream.entriesAdded { read = stream.entriesAdded }
            stream.groups[call[3]] = RedisSampleStream.Group(name: call[3], lastDeliveredID: id, entriesRead: read)
            modified(call[2], database: call.database, now: call.now)
            return .okStatus
        }
    }

    /// The stream and group an XGROUP subcommand acts on, or its refusal.
    private func existingGroup(_ call: RedisSampleCall) -> Result<(RedisSampleStream, RedisSampleStream.Group), RedisSampleRefusal> {
        switch streamValue(call[2], call) {
        case .failure(let refusal): return .failure(refusal)
        case .success(nil): return .failure(RedisSampleRefusal(RedisSampleError.streamKeyMissing))
        case .success(let stream?):
            guard let group = stream.groups[call[3]] else {
                return .failure(RedisSampleRefusal(RedisSampleError.reply("NOGROUP No such consumer group '\(call.text(3))' for key name '\(call.text(2))'")))
            }
            return .success((stream, group))
        }
    }

    /// XGROUP SETID: moves a group's last delivered ID.
    func xgroupSetID(_ call: RedisSampleCall) -> RedisValue {
        let entriesRead: Int64?
        switch entriesReadOption(call, from: 5) {
        case .success(let value): entriesRead = value
        case .failure(let refusal): return refusal.reply
        }
        switch existingGroup(call) {
        case .failure(let refusal):
            return refusal.reply
        case .success(let (stream, group)):
            guard let id = groupID(call[4], stream: stream) else { return RedisSampleError.invalidStreamID }
            group.lastDeliveredID = id
            group.entriesRead = min(entriesRead ?? -1, stream.entriesAdded)
            modified(call[2], database: call.database, now: call.now)
            return .okStatus
        }
    }

    /// XGROUP DESTROY: removes a consumer group.
    func xgroupDestroy(_ call: RedisSampleCall) -> RedisValue {
        switch streamValue(call[2], call) {
        case .failure(let refusal): return refusal.reply
        case .success(nil): return RedisSampleError.streamKeyMissing
        case .success(let stream?):
            guard stream.groups.removeValue(forKey: call[3]) != nil else { return .integer(0) }
            modified(call[2], database: call.database, now: call.now)
            return .integer(1)
        }
    }

    /// XGROUP CREATECONSUMER: adds a consumer to a group.
    func xgroupCreateConsumer(_ call: RedisSampleCall) -> RedisValue {
        switch existingGroup(call) {
        case .failure(let refusal): return refusal.reply
        case .success(let (_, group)):
            guard group.consumers[call[4]] == nil else { return .integer(0) }
            _ = group.consumer(call[4], now: call.now)
            modified(call[2], database: call.database, now: call.now)
            return .integer(1)
        }
    }

    /// XGROUP DELCONSUMER: removes a consumer from a group, with its pending entries.
    func xgroupDeleteConsumer(_ call: RedisSampleCall) -> RedisValue {
        switch existingGroup(call) {
        case .failure(let refusal): return refusal.reply
        case .success(let (_, group)):
            guard let consumer = group.consumers.removeValue(forKey: call[4]) else { return .integer(0) }
            for id in consumer.pending { group.pending[id] = nil }
            modified(call[2], database: call.database, now: call.now)
            return .number(consumer.pending.count)
        }
    }

    /// XGROUP HELP: lists XGROUP's subcommands.
    func xgroupHelp(_ call: RedisSampleCall) -> RedisValue {
        Self.help("XGROUP", [
            ("CREATE <key> <groupname> <id|$> [option]", "Create a consumer group starting after <id> ($ is the last entry). MKSTREAM makes the stream if needed; ENTRIESREAD sets how many entries it has read."),
            ("CREATECONSUMER <key> <groupname> <consumer>", "Add a consumer to a group."),
            ("DELCONSUMER <key> <groupname> <consumer>", "Remove a consumer from a group, dropping its pending entries."),
            ("DESTROY <key> <groupname>", "Remove a consumer group."),
            ("SETID <key> <groupname> <id|$> [ENTRIESREAD entries_read]", "Move a group’s last delivered ID."),
        ])
    }

    // MARK: Pending entries

    /// XPENDING: summarizes a group's pending entries, or lists them, perhaps for one consumer or idle for a while.
    func xpending(_ call: RedisSampleCall) -> RedisValue {
        let key = call[1]
        let groupName = call[2]
        var minimumIdle: Int64?
        var index = 3
        if index < call.count, call.upper(index) == "IDLE" {
            guard index + 1 < call.count, let idle = RedisSampleNumbers.integer(call[index + 1]) else { return RedisSampleError.notInteger }
            minimumIdle = idle
            index += 2
        }
        var range: (RedisSampleStreamID, RedisSampleStreamID, Int, Data?)?
        if index < call.count {
            guard call.count - index >= 3, call.count - index <= 4 else { return RedisSampleError.syntax }
            guard case .some(let start?) = rangeBound(call[index], isStart: true), case .some(let end?) = rangeBound(call[index + 1], isStart: false) else {
                return RedisSampleError.invalidStreamID
            }
            guard let count = RedisSampleNumbers.integer(call[index + 2]) else { return RedisSampleError.notInteger }
            range = (start, end, Int(max(0, min(count, Int64(Int32.max)))), call.count - index == 4 ? call[index + 3] : nil)
        } else if minimumIdle != nil {
            return RedisSampleError.syntax
        }
        let stream: RedisSampleStream
        switch streamValue(key, call) {
        case .failure(let refusal): return refusal.reply
        case .success(let found):
            guard let found, found.groups[groupName] != nil else {
                return RedisSampleError.reply("NOGROUP No such key '\(RedisSampleText.string(key))' or consumer group '\(RedisSampleText.string(groupName))'")
            }
            stream = found
        }
        guard let group = stream.groups[groupName] else { return .null }
        let ids = group.pendingIDs
        guard let range else {
            guard let first = ids.first, let last = ids.last else { return .array([.integer(0), .null, .null, .null]) }
            var counts: [Data: Int] = [:]
            for pending in group.pending.values { counts[pending.consumer, default: 0] += 1 }
            let consumers = counts.keys.sorted { $0.lexicographicallyPrecedes($1) }.map { name in
                RedisValue.array([.bulk(name), .bulk(Data(String(counts[name] ?? 0).utf8))])
            }
            return .array([.number(ids.count), .bulk(first.data), .bulk(last.data), .array(consumers)])
        }
        var rows: [RedisValue] = []
        for id in ids where id >= range.0 && id <= range.1 {
            guard rows.count < range.2, let pending = group.pending[id] else { break }
            if let consumer = range.3, pending.consumer != consumer { continue }
            let idle = max(0, call.now - pending.deliveredAt)
            if let minimumIdle, idle < minimumIdle { continue }
            rows.append(.array([.bulk(id.data), .bulk(pending.consumer), .integer(idle), .integer(pending.deliveries)]))
        }
        return .array(rows)
    }

    /// XACK: marks entries a group's consumer handled, removing them from the pending list.
    func xack(_ call: RedisSampleCall) -> RedisValue {
        if case .failure(let refusal) = streamValue(call[1], call) { return refusal.reply }
        var ids: [RedisSampleStreamID] = []
        for argument in call.arguments.dropFirst(3) {
            guard let id = RedisSampleStreamID.parse(argument) else { return RedisSampleError.invalidStreamID }
            ids.append(id)
        }
        switch streamValue(call[1], call) {
        case .failure(let refusal): return refusal.reply
        case .success(let stream):
            guard let stream, let group = stream.groups[call[2]] else { return .integer(0) }
            var acknowledged = 0
            for id in ids {
                guard let pending = group.pending.removeValue(forKey: id) else { continue }
                group.consumers[pending.consumer]?.pending.remove(id)
                acknowledged += 1
            }
            if acknowledged > 0 { modified(call[1], database: call.database, now: call.now) }
            return .number(acknowledged)
        }
    }

    /// XCLAIM: gives pending entries idle for long enough to another consumer.
    func xclaim(_ call: RedisSampleCall) -> RedisValue {
        switch streamValue(call[1], call) {
        case .failure(let refusal): return refusal.reply
        case .success(let found):
            if found?.groups[call[2]] == nil {
                return RedisSampleError.reply("NOGROUP No such key '\(call.text(1))' or consumer group '\(call.text(2))'")
            }
        }
        guard let minimumIdle = RedisSampleNumbers.integer(call[4]) else {
            return RedisSampleError.reply("ERR Invalid min-idle-time argument for XCLAIM")
        }
        var ids: [RedisSampleStreamID] = []
        var index = 5
        while index < call.count, let id = RedisSampleStreamID.parse(call[index]) {
            ids.append(id)
            index += 1
        }
        var idle: Int64?
        var time: Int64?
        var retryCount: Int64?
        var force = false
        var justID = false
        while index < call.count {
            let option = call.upper(index)
            switch option {
            case "IDLE", "TIME", "RETRYCOUNT", "LASTID":
                guard index + 1 < call.count else { return RedisSampleError.reply("ERR Unrecognized XCLAIM option '\(call.text(index))'") }
                if option == "LASTID" {
                    guard RedisSampleStreamID.parse(call[index + 1]) != nil else { return RedisSampleError.invalidStreamID }
                } else {
                    guard let value = RedisSampleNumbers.integer(call[index + 1]) else {
                        return RedisSampleError.reply("ERR Invalid \(option == "IDLE" ? "IDLE" : option == "TIME" ? "TIME" : "RETRYCOUNT") option argument for XCLAIM")
                    }
                    switch option {
                    case "IDLE": idle = value
                    case "TIME": time = value
                    default: retryCount = value
                    }
                }
                index += 2
            case "FORCE":
                force = true
                index += 1
            case "JUSTID":
                justID = true
                index += 1
            default:
                return RedisSampleError.reply("ERR Unrecognized XCLAIM option '\(call.text(index))'")
            }
        }
        let deliveredAt = time ?? (idle.map { call.now - $0 } ?? call.now)
        switch streamValue(call[1], call) {
        case .failure(let refusal):
            return refusal.reply
        case .success(let found):
            guard let stream = found, let group = stream.groups[call[2]] else {
                return RedisSampleError.reply("NOGROUP No such key '\(call.text(1))' or consumer group '\(call.text(2))'")
            }
            let claimer = group.consumer(call[3], now: call.now) ?? RedisSampleStream.Consumer(name: call[3], seenAt: call.now)
            claimer.seenAt = call.now
            var claimed: [RedisValue] = []
            for id in ids {
                var pending = group.pending[id]
                if pending == nil {
                    guard force, stream.entry(id) != nil else { continue }
                    pending = RedisSampleStream.Pending(consumer: call[3], deliveredAt: call.now, deliveries: 0)
                }
                guard var entry = pending else { continue }
                guard let streamEntry = stream.entry(id) else {
                    group.pending[id] = nil
                    group.consumers[entry.consumer]?.pending.remove(id)
                    continue
                }
                if minimumIdle > 0, call.now - entry.deliveredAt < minimumIdle { continue }
                group.consumers[entry.consumer]?.pending.remove(id)
                entry.consumer = call[3]
                entry.deliveredAt = deliveredAt
                if let retryCount {
                    entry.deliveries = retryCount
                } else if !justID {
                    entry.deliveries += 1
                }
                group.pending[id] = entry
                claimer.pending.insert(id)
                claimer.activeAt = call.now
                claimed.append(justID ? .bulk(id.data) : Self.entryReply(streamEntry))
            }
            modified(call[1], database: call.database, now: call.now)
            return .array(claimed)
        }
    }
}
