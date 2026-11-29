import Foundation

/// PuggleDB’s key file: Redis keys in JSON Lines, as `RedisExportFormat.jsonLines` describes it.
public enum RedisDumpFile {
    /// The extension key files are written with.
    public static let fileExtension = "jsonl"

    /// The first keys of a key file, for the import sheet: each key’s name, type and time to live, from its first line.
    /// Lines that don’t read are passed over; `limit` keys at most.
    public static func preview(of file: URL, limit: Int = 20) throws -> [RedisDumpFileEntry] {
        var lines = try RedisTransferSources.lines(.file(file), chunkSize: ChunkSize.standard)
        var entries: [RedisDumpFileEntry] = []
        while entries.count < limit, let line = try lines.next() {
            guard let record = try? RedisDumpFileRecord.parse(line), record.part == 1 else { continue }
            entries.append(RedisDumpFileEntry(key: record.key, type: record.type, ttl: record.ttl.map { .expires(milliseconds: $0) } ?? .persistent,
                                              line: lines.number))
        }
        return entries
    }
}

/// A key as a key file’s first line for it describes it.
public struct RedisDumpFileEntry: Hashable, Sendable {
    /// The key’s name.
    public var key: RedisKey
    /// Its type, as `TYPE` names it.
    public var type: RedisKeyType
    /// The time it had left when it was exported.
    public var ttl: RedisTTL
    /// The line it starts on, from 1.
    public var line: Int

    /// An entry as a key file describes it.
    public init(key: RedisKey, type: RedisKeyType, ttl: RedisTTL, line: Int) {
        self.key = key
        self.type = type
        self.ttl = ttl
        self.line = line
    }
}

// MARK: Lines

/// One line of a key file: a key’s first part (with its time to live) or a later one.
struct RedisDumpFileRecord: Hashable, Sendable {
    var key: RedisKey
    var type: RedisKeyType
    /// 1 for a key’s first line, 2, 3… for the lines that add to it.
    var part: Int
    /// Milliseconds left when it was exported, on the first part.
    var ttl: Int64?
    var parts: [RedisTransferPart]

    /// Reads a line. Throws a sentence saying what’s wrong with it.
    static func parse(_ line: [UInt8]) throws(TransferError) -> RedisDumpFileRecord {
        let value: PGJSONValue
        do {
            value = try PGJSONParser.parse(line)
        } catch {
            throw TransferError("The line isn’t JSON: \(error.message) (column \(TransferText.number(error.column))).")
        }
        guard case .object = value else { throw TransferError("The line isn’t a JSON object.") }
        guard let keyValue = value.member("key"), let key = RedisTransferJSON.bytes(keyValue) else {
            throw TransferError("The line has no “key”, or it isn’t a string or {\"base64\": …}.")
        }
        guard let typeName = value.member("type")?.text, !typeName.isEmpty else { throw TransferError("The line has no “type”.") }
        let type = RedisKeyType(rawValue: typeName)
        let part = Int(value.member("part")?.integer ?? 1)
        guard part >= 1 else { throw TransferError("“part” should be 1 or more.") }
        var ttl: Int64?
        if let ttlValue = value.member("ttl"), ttlValue != .null {
            guard let milliseconds = ttlValue.integer, milliseconds >= 0 else { throw TransferError("“ttl” should be a number of milliseconds.") }
            ttl = milliseconds
        }
        var record = RedisDumpFileRecord(key: RedisKey(key), type: type, part: part, ttl: ttl, parts: [])
        if let dump = value.member("dump") {
            guard case .string(let encoded) = dump, let payload = Data(base64Encoded: encoded) else { throw TransferError("“dump” should be base64 text.") }
            record.parts = [.dump(payload: payload, version: value.member("redisVersion")?.text)]
            return record
        }
        record.parts = try parts(of: value, type: type, part: part)
        return record
    }

    private static func parts(of line: PGJSONValue, type: RedisKeyType, part: Int) throws(TransferError) -> [RedisTransferPart] {
        let value = line.member("value")
        switch type {
        case .string:
            guard let value, let data = RedisTransferJSON.bytes(value) else { throw TransferError("A string’s “value” should be a string or {\"base64\": …}.") }
            return [.string(data)]
        case .hash:
            var parts: [RedisTransferPart] = []
            if let value { parts.append(.hash(try pairs(value, what: "A hash’s “value”", second: "value"))) }
            if let ttls = line.member("fieldTTLs") {
                guard let items = ttls.items else { throw TransferError("“fieldTTLs” should be a list of [field, milliseconds] pairs.") }
                parts.append(.fieldTTLs(try items.map { item throws(TransferError) in
                    guard let pair = item.items, pair.count == 2, let field = RedisTransferJSON.bytes(pair[0]), let milliseconds = pair[1].integer else {
                        throw TransferError("“fieldTTLs” should be a list of [field, milliseconds] pairs.")
                    }
                    return RedisTransferFieldTTL(field: field, milliseconds: milliseconds)
                }))
            }
            guard !parts.isEmpty else { throw TransferError("A hash’s line has no “value”.") }
            return parts
        case .list, .set:
            guard let items = value?.items else { throw TransferError("A \(type == .list ? "list" : "set")’s “value” should be a list of strings.") }
            let elements = try items.map { item throws(TransferError) in
                guard let data = RedisTransferJSON.bytes(item) else { throw TransferError("A \(type == .list ? "list" : "set")’s elements should be strings or {\"base64\": …}.") }
                return data
            }
            return [type == .list ? .list(elements) : .set(elements)]
        case .sortedSet:
            guard let items = value?.items else { throw TransferError("A sorted set’s “value” should be a list of [member, score] pairs.") }
            return [.sortedSet(try items.map { item throws(TransferError) in
                guard let pair = item.items, pair.count == 2, let member = RedisTransferJSON.bytes(pair[0]), let score = pair[1].text,
                      RedisValue.bulk(score).double != nil else {
                    throw TransferError("A sorted set’s “value” should be a list of [member, score] pairs, each score a number.")
                }
                return RedisTransferScored(member: member, score: score)
            })]
        case .stream:
            var parts: [RedisTransferPart] = []
            if let value {
                guard let items = value.items else { throw TransferError("A stream’s “value” should be a list of entries.") }
                parts.append(.stream(try items.map(entry)))
            }
            if let lastID = line.member("lastID")?.text {
                parts.append(.streamState(RedisTransferStreamState(lastID: lastID, entriesAdded: line.member("entriesAdded")?.integer,
                                                                   maxDeletedID: line.member("maxDeletedID")?.text,
                                                                   groups: try (line.member("groups")?.items ?? []).map(group))))
            }
            guard !parts.isEmpty else { throw TransferError("A stream’s line has neither “value” nor “lastID”.") }
            return parts
        case .json:
            guard let value else { throw TransferError("A JSON document’s line has no “value”.") }
            return [.json(PGJSONWriter.bytes(value, pretty: false))]
        default:
            throw TransferError("A key of type \(TransferText.quoted(type.rawValue)) needs its “dump”: PuggleDB writes such keys whole.")
        }
    }

    /// `[[first, second]…]`, or for a hand-written file an object of names and texts.
    private static func pairs(_ value: PGJSONValue, what: String, second: String) throws(TransferError) -> [RedisTransferPair] {
        if case .object(let members) = value {
            return try members.map { member throws(TransferError) in
                guard let data = RedisTransferJSON.bytes(member.value) else { throw TransferError("\(what) should hold strings.") }
                return RedisTransferPair(name: Data(member.key.utf8), value: data)
            }
        }
        guard let items = value.items else { throw TransferError("\(what) should be a list of [name, \(second)] pairs.") }
        return try items.map { item throws(TransferError) in
            guard let pair = item.items, pair.count == 2, let name = RedisTransferJSON.bytes(pair[0]), let data = RedisTransferJSON.bytes(pair[1]) else {
                throw TransferError("\(what) should be a list of [name, \(second)] pairs of strings.")
            }
            return RedisTransferPair(name: name, value: data)
        }
    }

    private static func entry(_ value: PGJSONValue) throws(TransferError) -> RedisTransferStreamEntry {
        guard let id = value.member("id")?.text, let fields = value.member("fields") else {
            throw TransferError("A stream entry should be {\"id\": …, \"fields\": [[field, value]…]}.")
        }
        return RedisTransferStreamEntry(id: id, fields: try pairs(fields, what: "A stream entry’s “fields”", second: "value"))
    }

    private static func group(_ value: PGJSONValue) throws(TransferError) -> RedisTransferStreamGroup {
        guard let nameValue = value.member("name"), let name = RedisTransferJSON.bytes(nameValue), let lastDelivered = value.member("lastDeliveredID")?.text else {
            throw TransferError("A stream group should have a “name” and a “lastDeliveredID”.")
        }
        let consumers = try (value.member("consumers")?.items ?? []).map { item throws(TransferError) in
            guard let consumer = RedisTransferJSON.bytes(item) else { throw TransferError("A stream group’s consumers should be strings.") }
            return consumer
        }
        let pending = try (value.member("pending")?.items ?? []).map { item throws(TransferError) in
            guard let id = item.member("id")?.text, let consumerValue = item.member("consumer"), let consumer = RedisTransferJSON.bytes(consumerValue) else {
                throw TransferError("A pending entry should have an “id” and a “consumer”.")
            }
            return RedisTransferPendingEntry(id: id, consumer: consumer, idle: item.member("idle")?.integer ?? 0, deliveries: item.member("deliveries")?.integer ?? 1)
        }
        return RedisTransferStreamGroup(name: name, lastDeliveredID: lastDelivered, entriesRead: value.member("entriesRead")?.integer, consumers: consumers,
                                        pending: pending)
    }
}

/// Writes key files’ lines.
enum RedisDumpFileWriter {
    /// Writes one line for a key: its first part (`part` 1, with its time to live) or a later one. Throws when a JSON
    /// document from the server doesn’t read as JSON.
    static func line(key: RedisKey, type: RedisKeyType, part: Int, ttl: Int64?, parts: [RedisTransferPart], into buffer: inout [UInt8]) throws(TransferError) {
        var line: [UInt8] = [UInt8(ascii: "{")]
        RedisTransferJSON.name("key", into: &line)
        RedisTransferJSON.write(bytes: key.bytes, into: &line)
        line.append(UInt8(ascii: ","))
        RedisTransferJSON.name("type", into: &line)
        RedisTransferJSON.write(text: type.rawValue, into: &line)
        if part > 1 {
            line += Array(",\"part\":\(part)".utf8)
        } else if let ttl {
            line += Array(",\"ttl\":\(ttl)".utf8)
        }
        var strings: [Data] = []
        var pairs: [RedisTransferPair] = []
        var fieldTTLs: [RedisTransferFieldTTL] = []
        var elements: [Data] = []
        var scored: [RedisTransferScored] = []
        var entries: [RedisTransferStreamEntry] = []
        var state: RedisTransferStreamState?
        var json: PGJSONValue?
        var dump: (payload: Data, version: String?)?
        for item in parts {
            switch item {
            case .string(let data): strings.append(data)
            case .hash(let more): pairs += more
            case .fieldTTLs(let more): fieldTTLs += more
            case .list(let more), .set(let more): elements += more
            case .sortedSet(let more): scored += more
            case .stream(let more): entries += more
            case .streamState(let found): state = found
            case .json(let text):
                do {
                    json = try PGJSONParser.parse(text)
                } catch {
                    throw TransferError("Its JSON couldn’t be read: \(error.message).")
                }
            case .dump(let payload, let version): dump = (payload, version)
            }
        }
        if let dump {
            line += Array(",\"dump\":\"".utf8) + Array(dump.payload.base64EncodedString().utf8) + [UInt8(ascii: "\"")]
            if let version = dump.version {
                line += Array(",\"redisVersion\":".utf8)
                RedisTransferJSON.write(text: version, into: &line)
            }
        } else {
            switch type {
            case .string:
                line += Array(",\"value\":".utf8)
                RedisTransferJSON.write(bytes: strings.reduce(Data(), +), into: &line)
            case .hash:
                line += Array(",\"value\":".utf8)
                writePairs(pairs.map { ($0.name, $0.value) }, into: &line)
                if !fieldTTLs.isEmpty {
                    line += Array(",\"fieldTTLs\":[".utf8)
                    for (index, ttl) in fieldTTLs.enumerated() {
                        if index > 0 { line.append(UInt8(ascii: ",")) }
                        line.append(UInt8(ascii: "["))
                        RedisTransferJSON.write(bytes: ttl.field, into: &line)
                        line += Array(",\(ttl.milliseconds)]".utf8)
                    }
                    line.append(UInt8(ascii: "]"))
                }
            case .list, .set:
                line += Array(",\"value\":[".utf8)
                for (index, element) in elements.enumerated() {
                    if index > 0 { line.append(UInt8(ascii: ",")) }
                    RedisTransferJSON.write(bytes: element, into: &line)
                }
                line.append(UInt8(ascii: "]"))
            case .sortedSet:
                line += Array(",\"value\":[".utf8)
                for (index, member) in scored.enumerated() {
                    if index > 0 { line.append(UInt8(ascii: ",")) }
                    line.append(UInt8(ascii: "["))
                    RedisTransferJSON.write(bytes: member.member, into: &line)
                    line.append(UInt8(ascii: ","))
                    RedisTransferJSON.write(text: member.score, into: &line)
                    line.append(UInt8(ascii: "]"))
                }
                line.append(UInt8(ascii: "]"))
            case .stream:
                if !entries.isEmpty || part == 1 {
                    line += Array(",\"value\":[".utf8)
                    for (index, entry) in entries.enumerated() {
                        if index > 0 { line.append(UInt8(ascii: ",")) }
                        line += Array("{\"id\":".utf8)
                        RedisTransferJSON.write(text: entry.id, into: &line)
                        line += Array(",\"fields\":".utf8)
                        writePairs(entry.fields.map { ($0.name, $0.value) }, into: &line)
                        line.append(UInt8(ascii: "}"))
                    }
                    line.append(UInt8(ascii: "]"))
                }
                if let state { writeState(state, into: &line) }
            case .json:
                line += Array(",\"value\":".utf8)
                PGJSONWriter.write(json ?? .null, pretty: false, level: 0, into: &line)
            default:
                break
            }
        }
        line += Array("}\n".utf8)
        buffer += line
    }

    private static func writePairs(_ pairs: [(Data, Data)], into line: inout [UInt8]) {
        line.append(UInt8(ascii: "["))
        for (index, pair) in pairs.enumerated() {
            if index > 0 { line.append(UInt8(ascii: ",")) }
            line.append(UInt8(ascii: "["))
            RedisTransferJSON.write(bytes: pair.0, into: &line)
            line.append(UInt8(ascii: ","))
            RedisTransferJSON.write(bytes: pair.1, into: &line)
            line.append(UInt8(ascii: "]"))
        }
        line.append(UInt8(ascii: "]"))
    }

    private static func writeState(_ state: RedisTransferStreamState, into line: inout [UInt8]) {
        line += Array(",\"lastID\":".utf8)
        RedisTransferJSON.write(text: state.lastID, into: &line)
        if let added = state.entriesAdded { line += Array(",\"entriesAdded\":\(added)".utf8) }
        if let maxDeleted = state.maxDeletedID {
            line += Array(",\"maxDeletedID\":".utf8)
            RedisTransferJSON.write(text: maxDeleted, into: &line)
        }
        guard !state.groups.isEmpty else { return }
        line += Array(",\"groups\":[".utf8)
        for (index, group) in state.groups.enumerated() {
            if index > 0 { line.append(UInt8(ascii: ",")) }
            line += Array("{\"name\":".utf8)
            RedisTransferJSON.write(bytes: group.name, into: &line)
            line += Array(",\"lastDeliveredID\":".utf8)
            RedisTransferJSON.write(text: group.lastDeliveredID, into: &line)
            if let read = group.entriesRead { line += Array(",\"entriesRead\":\(read)".utf8) }
            line += Array(",\"consumers\":[".utf8)
            for (number, consumer) in group.consumers.enumerated() {
                if number > 0 { line.append(UInt8(ascii: ",")) }
                RedisTransferJSON.write(bytes: consumer, into: &line)
            }
            line += Array("],\"pending\":[".utf8)
            for (number, entry) in group.pending.enumerated() {
                if number > 0 { line.append(UInt8(ascii: ",")) }
                line += Array("{\"id\":".utf8)
                RedisTransferJSON.write(text: entry.id, into: &line)
                line += Array(",\"consumer\":".utf8)
                RedisTransferJSON.write(bytes: entry.consumer, into: &line)
                line += Array(",\"idle\":\(entry.idle),\"deliveries\":\(entry.deliveries)}".utf8)
            }
            line += Array("]}".utf8)
        }
        line.append(UInt8(ascii: "]"))
    }
}
