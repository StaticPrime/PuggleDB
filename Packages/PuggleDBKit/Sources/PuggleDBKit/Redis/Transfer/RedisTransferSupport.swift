import Foundation

// MARK: Scanning

/// Hands out the keys a filter takes, a batch at a time: the filter’s own keys, or `SCAN` on each primary in turn
/// (with `TYPE` when one type is asked for and the server has it). `SCAN` may name a key twice; a key is handed out once,
/// for the first million keys (past that, a key named twice may come twice).
struct RedisTransferScanner {
    /// What each `SCAN` asks for.
    static let count = 1000
    /// The most keys remembered for leaving out repeats.
    static let rememberedLimit = 1_000_000

    private let session: any RedisSession
    private let filter: RedisTransferFilter
    private let scanType: RedisKeyType?
    private var nodes: [RedisNode]?
    private var nodeIndex = 0
    private var cursor = Data("0".utf8)
    private var listed: ArraySlice<RedisKey>
    private var seen = Set<Data>()
    /// Keys never handed out: those the job made in the database it reads, so a copy within one database never copies
    /// its own copies.
    var excluded = Set<Data>()

    init(session: any RedisSession, filter: RedisTransferFilter) {
        self.session = session
        self.filter = filter
        listed = filter.keys[...]
        scanType = filter.types.count == 1 && session.server.capabilities.scanType ? filter.types[0] : nil
    }

    /// The next batch of keys (never empty), or nil when there are no more.
    mutating func next() async throws -> [RedisKey]? {
        if !filter.keys.isEmpty {
            while !listed.isEmpty {
                let batch = listed.prefix(Self.count)
                listed = listed.dropFirst(batch.count)
                let fresh = batch.filter { isFresh($0.bytes) }
                if !fresh.isEmpty { return fresh }
            }
            return nil
        }
        if nodes == nil { nodes = await session.primaries }
        let nodes = nodes ?? []
        while nodeIndex < nodes.count {
            try Task.checkCancellation()
            let node = nodes[nodeIndex]
            var arguments = [RedisArgument(cursor)]
            if !filter.matchesEveryName { arguments += ["MATCH", RedisArgument(filter.pattern)] }
            arguments += ["COUNT", RedisArgument(Self.count)]
            if let scanType { arguments += ["TYPE", RedisArgument(scanType.rawValue)] }
            let reply = try await session.send(RedisCommand("SCAN", arguments: arguments), database: filter.database, on: node)
            guard let parts = reply.elements, parts.count == 2, let next = parts[0].data, let names = parts[1].elements else {
                throw TransferError("The server’s answer to SCAN couldn’t be read.")
            }
            if next == Data("0".utf8) {
                nodeIndex += 1
                cursor = Data("0".utf8)
            } else {
                cursor = next
            }
            let fresh = names.compactMap(\.data).filter { isFresh($0) }
            if !fresh.isEmpty { return fresh.map(RedisKey.init) }
        }
        return nil
    }

    private mutating func isFresh(_ key: Data) -> Bool {
        guard !excluded.contains(key), !seen.contains(key) else { return false }
        if seen.count < Self.rememberedLimit { seen.insert(key) }
        return true
    }
}

/// How many keys a filter will hand out, when that’s known without scanning: the keys listed, or every key’s count
/// (`DBSIZE` on each primary). Nil otherwise, or when the count fails.
enum RedisTransferCounts {
    static func expected(_ filter: RedisTransferFilter, session: any RedisSession) async throws -> Int? {
        if !filter.keys.isEmpty { return Set(filter.keys).count }
        guard filter.takesEveryKey else { return nil }
        var total = 0
        for node in await session.primaries {
            do {
                guard let count = try await session.send(RedisCommand("DBSIZE"), database: filter.database, on: node).int else { return nil }
                total += Int(count)
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                return nil
            }
        }
        return total
    }
}

// MARK: Facts

/// What a job knows of a key before it reads its value.
struct RedisTransferFacts: Hashable, Sendable {
    var key: RedisKey
    var type: RedisKeyType
    /// Milliseconds left to live; nil when the key doesn’t expire.
    var ttl: Int64?
    /// When it expires, in milliseconds since 1970 (from `PEXPIRETIME`, or the time to live counted from now on servers
    /// before 7.0); nil when it doesn’t.
    var expiresAt: Int64?
    /// A string’s bytes, or a collection’s elements, when they were asked for and the type has them.
    var length: Int?
    /// `MEMORY USAGE`’s bytes, when they were asked for and the server gave them.
    var memory: Int?
}

/// Looks keys over: their types and times to live in one pipeline, then, when asked, their lengths and memory in a
/// second.
enum RedisTransferFactFinder {
    struct Wanted {
        /// Strings’ and collections’ lengths, which decide how a value is read.
        var lengths = false
        /// JSON documents’ lengths too, which take two more commands each.
        var jsonLengths = false
        var memory = false
        /// When keys expire, as moments (`PEXPIRETIME` on Redis 7.0 and later).
        var expiryTimes = false
    }

    /// The facts of the keys that still exist and are of one of `types` (any type when empty), in the keys’ order.
    static func facts(for keys: [RedisKey], runner: any RedisCommandRunner, server: RedisServerInfo, types: [RedisKeyType], wanted: Wanted,
                      now: Int64) async throws -> [RedisTransferFacts] {
        guard !keys.isEmpty else { return [] }
        let expiryTimes = wanted.expiryTimes && server.version >= RedisVersion(7)
        var commands: [RedisCommand] = []
        for key in keys {
            commands.append(RedisCommand("TYPE", RedisArgument(key.bytes)))
            commands.append(RedisCommand("PTTL", RedisArgument(key.bytes)))
            if expiryTimes { commands.append(RedisCommand("PEXPIRETIME", RedisArgument(key.bytes))) }
        }
        let replies = try await RedisTransferPipelines.send(commands, on: runner)
        let stride = expiryTimes ? 3 : 2
        let wantedTypes = Set(types)
        var facts: [RedisTransferFacts] = []
        for (index, key) in keys.enumerated() {
            let base = index * stride
            guard let typeName = replies[base].string, !typeName.isEmpty else { continue }
            let type = RedisKeyType(rawValue: typeName)
            guard type != .none, wantedTypes.isEmpty || wantedTypes.contains(type) else { continue }
            let pttl = replies[base + 1].int ?? -1
            // -2: gone since it was listed.
            if pttl == -2 { continue }
            var fact = RedisTransferFacts(key: key, type: type)
            if pttl >= 0 {
                fact.ttl = pttl
                let absolute = expiryTimes ? replies[base + 2].int.flatMap { $0 >= 0 ? $0 : nil } : nil
                fact.expiresAt = absolute ?? now + pttl
            }
            facts.append(fact)
        }
        guard wanted.lengths || wanted.memory, !facts.isEmpty else { return facts }
        var second: [RedisCommand] = []
        var slots: [(length: Int?, memory: Int?)] = []
        for fact in facts {
            var slot: (length: Int?, memory: Int?) = (nil, nil)
            if wanted.lengths, fact.type != .json || wanted.jsonLengths, let command = lengthCommand(fact, server: server) {
                slot.length = second.count
                second.append(command)
            }
            if wanted.memory, server.capabilities.memoryUsage {
                slot.memory = second.count
                second.append(RedisCommand("MEMORY", "USAGE", RedisArgument(fact.key.bytes)))
            }
            slots.append(slot)
        }
        let more = try await RedisTransferPipelines.send(second, on: runner)
        // A JSON document’s length depends on what it holds, which `JSON.TYPE` answered in its length’s place.
        var third: [RedisCommand] = []
        var jsonSlots: [(fact: Int, reply: Int)] = []
        for index in facts.indices {
            if let slot = slots[index].memory { facts[index].memory = more[slot].int.map { Int($0) } }
            guard let slot = slots[index].length else { continue }
            if facts[index].type == .json {
                let key = RedisArgument(facts[index].key.bytes)
                let kind = more[slot].elements?.first?.string ?? more[slot].string
                switch kind {
                case "object": third.append(RedisCommand("JSON.OBJLEN", key, "."))
                case "array": third.append(RedisCommand("JSON.ARRLEN", key, "."))
                case "string": third.append(RedisCommand("JSON.STRLEN", key, "."))
                default: continue
                }
                jsonSlots.append((index, third.count - 1))
            } else {
                facts[index].length = more[slot].int.map { Int($0) }
            }
        }
        if !third.isEmpty {
            let lengths = try await RedisTransferPipelines.send(third, on: runner)
            for slot in jsonSlots {
                facts[slot.fact].length = (lengths[slot.reply].elements?.first ?? lengths[slot.reply]).int.map { Int($0) }
            }
        }
        return facts
    }

    /// The command that gives a key’s length, by its type; nil for a type that has none PuggleDB reads here.
    private static func lengthCommand(_ fact: RedisTransferFacts, server: RedisServerInfo) -> RedisCommand? {
        let key = RedisArgument(fact.key.bytes)
        switch fact.type {
        case .string: return RedisCommand("STRLEN", key)
        case .hash: return RedisCommand("HLEN", key)
        case .list: return RedisCommand("LLEN", key)
        case .set: return RedisCommand("SCARD", key)
        case .sortedSet: return RedisCommand("ZCARD", key)
        case .stream: return RedisCommand("XLEN", key)
        case .json: return RedisCommand("JSON.TYPE", key, ".")
        case .vectorSet: return server.capabilities.vectorSets ? RedisCommand("VCARD", key) : nil
        default: return nil
        }
    }
}

// MARK: Batches

/// Keys grouped so that what one round trip brings back stays bounded: by their number, and by the bytes their values
/// are likely to take.
enum RedisTransferBatches {
    /// The most keys read whole in one round trip.
    static let maxKeys = 1000
    /// About the most bytes of values read whole in one round trip.
    static let maxBytes = 16 << 20

    /// The bytes a key’s value is likely to take, read whole: a string’s length, a collection’s elements at 64 bytes
    /// each, and for what PuggleDB can’t measure cheaply (a JSON document, a `DUMP` payload) a megabyte, to be safe.
    static func estimate(_ facts: RedisTransferFacts) -> Int {
        switch facts.type {
        case .string: max(facts.length ?? 0, 64)
        case .hash, .list, .set, .sortedSet, .stream, .vectorSet: max(facts.length ?? 1, 1) * 64
        default: 1 << 20
        }
    }

    /// The keys, in order, in groups of at most `maxKeys` and about `maxBytes` (a group always has one key).
    static func groups(_ facts: [RedisTransferFacts], maxKeys: Int = maxKeys, maxBytes: Int = maxBytes) -> [[RedisTransferFacts]] {
        var groups: [[RedisTransferFacts]] = []
        var group: [RedisTransferFacts] = []
        var bytes = 0
        for fact in facts {
            let size = estimate(fact)
            if !group.isEmpty, group.count >= maxKeys || bytes + size > maxBytes {
                groups.append(group)
                group = []
                bytes = 0
            }
            group.append(fact)
            bytes += size
        }
        if !group.isEmpty { groups.append(group) }
        return groups
    }

    /// A batch’s keys as they’re read, in order: runs of keys read whole (each run a bounded group), and large keys read
    /// a part at a time on their own.
    enum Run {
        case whole([RedisTransferFacts])
        case inParts(RedisTransferFacts)
    }

    static func runs(_ facts: [RedisTransferFacts]) -> [Run] {
        var runs: [Run] = []
        var whole: [RedisTransferFacts] = []
        func flush() {
            runs += groups(whole).map(Run.whole)
            whole = []
        }
        for fact in facts {
            if RedisTransferReader.readsWhole(fact) {
                whole.append(fact)
            } else {
                flush()
                runs.append(.inParts(fact))
            }
        }
        flush()
        return runs
    }
}

// MARK: Pipelines

/// Commands sent in pipelines of a bounded size, so neither a pipeline’s commands nor its replies grow without end.
enum RedisTransferPipelines {
    static let maxCommands = 1000
    static let maxBytes = 4 << 20

    /// Sends the commands in order, in as many pipelines as their number and size need; the replies come back in the
    /// same order, error replies as values.
    static func send(_ commands: [RedisCommand], on runner: any RedisCommandRunner) async throws -> [RedisValue] {
        guard !commands.isEmpty else { return [] }
        var replies: [RedisValue] = []
        replies.reserveCapacity(commands.count)
        var start = 0
        while start < commands.count {
            var end = start
            var bytes = 0
            while end < commands.count, end - start < maxCommands, end == start || bytes + size(commands[end]) <= maxBytes {
                bytes += size(commands[end])
                end += 1
            }
            let batch = Array(commands[start..<end])
            let answered = try await runner.pipeline(batch)
            guard answered.count == batch.count else { throw TransferError("The server answered \(answered.count) of \(batch.count) commands.") }
            replies += answered
            start = end
        }
        return replies
    }

    /// The bytes of a command’s arguments.
    static func size(_ command: RedisCommand) -> Int {
        command.arguments.reduce(0) { $0 + $1.count + 16 }
    }
}

// MARK: Types

/// Which types are read and written by their own commands, and what a server needs to hold a type.
enum RedisTransferTypes {
    /// Types read by their own commands and written with them; any other type goes whole, with `DUMP` and `RESTORE`.
    static let typed: Set<RedisKeyType> = [.string, .hash, .list, .set, .sortedSet, .stream, .json]

    /// Why the server can’t hold keys of the type, or nil when it can (or PuggleDB can’t tell).
    static func missingSupport(for type: RedisKeyType, on server: RedisServerInfo) -> String? {
        let capabilities = server.capabilities
        switch type {
        case .json where !capabilities.json:
            return "It’s a JSON document, and the target server has no JSON support (the JSON module)."
        case .timeSeries where !capabilities.timeSeries:
            return "It’s a time series, and the target server doesn’t have the time series module."
        case .bloomFilter, .cuckooFilter, .countMinSketch, .topK, .tDigest:
            return capabilities.probabilistic ? nil
                : "It’s a \(type.displayName.lowercased()), and the target server doesn’t have the module for probabilistic types."
        case .vectorSet where !capabilities.vectorSets:
            return "It’s a vector set, which needs Redis 8.0 or later on the target server."
        case .graph where !capabilities.graph:
            return "It’s a graph, and the target server doesn’t have the graph module."
        default:
            return nil
        }
    }
}

// MARK: Text

/// Places and names as Redis transfers’ issues and reports write them.
enum RedisTransferText {
    /// The key as issues name it: key “user:1”, the name cut short when it’s long.
    static func key(_ key: RedisKey) -> String {
        "key " + TransferText.quoted(key.text, limit: 80)
    }

    /// The line as issues name it: line 12, or line 12, key “user:1” when its key is known.
    static func line(_ number: Int, key: RedisKey? = nil) -> String {
        "line " + TransferText.number(number) + (key.map { ", " + Self.key($0) } ?? "")
    }

    /// “db0”.
    static func database(_ number: Int) -> String {
        "db\(number)"
    }

    /// A key’s name on one line, every key distinct: UTF-8 text as it is, except a backslash as `\\`, and control
    /// characters and bytes that aren’t UTF-8 as `\xHH`.
    static func printable(_ key: RedisKey) -> String {
        let bytes = Array(key.bytes)
        var result = ""
        var index = 0
        while index < bytes.count {
            let length = utf8Length(bytes[index])
            if length > 0, index + length <= bytes.count, let text = String(bytes: bytes[index..<(index + length)], encoding: .utf8),
               let scalar = text.unicodeScalars.first {
                switch scalar.value {
                case 0x5C: result += "\\\\"
                case 0..<0x20, 0x7F: result += String(format: "\\x%02x", scalar.value)
                default: result += text
                }
                index += length
            } else {
                result += String(format: "\\x%02x", bytes[index])
                index += 1
            }
        }
        return result
    }

    private static func utf8Length(_ first: UInt8) -> Int {
        switch first {
        case 0x00...0x7F: 1
        case 0xC2...0xDF: 2
        case 0xE0...0xEF: 3
        case 0xF0...0xF4: 4
        default: 0
        }
    }
}

/// Server and connection errors as transfers report them.
enum RedisTransferErrors {
    /// The error’s sentence, for an issue.
    static func message(_ error: any Error) -> String {
        if let error = error as? RedisError { return error.text }
        if let error = error as? TransferError { return error.message }
        if let description = (error as? any LocalizedError)?.errorDescription { return description }
        return error.localizedDescription
    }

    /// An error reply’s sentence, without a leading `ERR`.
    static func message(_ error: RedisError) -> String {
        error.text
    }

    /// Whether the job can go on with its next key after `error`: the server refused one command, which says nothing
    /// of the connection.
    static func isRefusal(_ error: any Error) -> Bool {
        error is RedisError
    }

    /// Whether a `RESTORE` was refused for its payload (made by a newer Redis, damaged, or of a type the server can’t
    /// load), so the key may still go by type.
    static func refusesPayload(_ error: RedisError) -> Bool {
        let message = error.message.lowercased()
        return message.contains("payload version or checksum") || message.contains("bad data format")
    }

    /// Whether the refusal was the payload’s version, which every payload from the same source shares.
    static func refusesPayloadVersion(_ error: RedisError) -> Bool {
        error.message.lowercased().contains("payload version or checksum")
    }

    /// Whether the server says the key is already there (`RESTORE` without `REPLACE`).
    static func isBusyKey(_ error: RedisError) -> Bool {
        error.code == "BUSYKEY"
    }

    /// Whether the user may not run the command (an ACL rule).
    static func isNotPermitted(_ error: RedisError) -> Bool {
        error.code == "NOPERM"
    }

    /// Whether the server doesn’t have the command at all: renamed away or turned off, as some hosts do with `DUMP`
    /// and `RESTORE`.
    static func isUnknownCommand(_ error: RedisError) -> Bool {
        error.code == "ERR" && error.message.lowercased().contains("unknown command")
    }
}

// MARK: JSON

/// Byte strings in PuggleDB’s key file: a JSON string when the bytes are UTF-8, otherwise `{"base64": "…"}`.
enum RedisTransferJSON {
    /// Writes a byte string.
    static func write(bytes: Data, into buffer: inout [UInt8]) {
        if let text = String(data: bytes, encoding: .utf8) {
            PGJSONWriter.string(text, into: &buffer)
        } else {
            buffer += Array("{\"base64\":\"".utf8)
            buffer += Array(bytes.base64EncodedString().utf8)
            buffer += Array("\"}".utf8)
        }
    }

    /// Writes text as a JSON string.
    static func write(text: String, into buffer: inout [UInt8]) {
        PGJSONWriter.string(text, into: &buffer)
    }

    /// Writes `"name":` before a member’s value.
    static func name(_ name: String, into buffer: inout [UInt8]) {
        PGJSONWriter.string(name, into: &buffer)
        buffer.append(UInt8(ascii: ":"))
    }

    /// A byte string read back: a string’s UTF-8, or a `{"base64": …}` object’s bytes; nil for anything else.
    static func bytes(_ value: PGJSONValue) -> Data? {
        switch value {
        case .string(let text):
            return Data(text.utf8)
        case .object(let members):
            guard members.count == 1, members[0].key == "base64", case .string(let encoded) = members[0].value else { return nil }
            return Data(base64Encoded: encoded)
        default:
            return nil
        }
    }

    /// A byte string as a value to write.
    static func value(_ bytes: Data) -> PGJSONValue {
        if let text = String(data: bytes, encoding: .utf8) { return .string(text) }
        return .object([PGJSONMember(key: "base64", value: .string(bytes.base64EncodedString()))])
    }
}

extension PGJSONValue {
    /// An object’s member by name, or nil.
    func member(_ name: String) -> PGJSONValue? {
        guard case .object(let members) = self else { return nil }
        return members.first { $0.key == name }?.value
    }

    /// An array’s items, or nil.
    var items: [PGJSONValue]? {
        if case .array(let items) = self { items } else { nil }
    }

    /// A whole number, from a JSON number or a string of digits.
    var integer: Int64? {
        switch self {
        case .number(let text), .string(let text): Int64(text)
        default: nil
        }
    }

    /// A string’s text, or a number’s digits.
    var text: String? {
        switch self {
        case .string(let text), .number(let text): text
        default: nil
        }
    }
}

// MARK: Lines

/// The lines of a file or text, read a chunk at a time: split at line feeds, a carriage return before one dropped. Only
/// one line is held at a time (and the chunk it’s in), however large the file.
struct RedisTransferLines {
    private let source: any ChunkSource
    private var buffer: [UInt8] = []
    private var start = 0
    private var searched = 0
    private var isAtEnd = false
    /// The number of the line last handed out, from 1.
    private(set) var number = 0

    init(_ source: any ChunkSource) {
        self.source = source
    }

    /// Bytes read from the file so far, and its size.
    var consumed: Int64 { source.consumed }
    var total: Int64? { source.total }

    /// The next line’s bytes, without its line break; nil at the end.
    mutating func next() throws -> [UInt8]? {
        while true {
            if searched < buffer.count, let newline = buffer[searched...].firstIndex(of: 0x0A) {
                let line = take(upTo: newline)
                start = newline + 1
                searched = start
                return line
            }
            searched = buffer.count
            if isAtEnd {
                guard start < buffer.count else { return nil }
                let line = take(upTo: buffer.count)
                start = buffer.count
                searched = start
                return line
            }
            if start > 0 {
                buffer.removeSubrange(0..<start)
                searched -= start
                start = 0
            }
            if let chunk = try source.nextChunk() {
                buffer += chunk
            } else {
                isAtEnd = true
            }
        }
    }

    private mutating func take(upTo end: Int) -> [UInt8] {
        number += 1
        var stop = end
        if stop > start, buffer[stop - 1] == 0x0D { stop -= 1 }
        return Array(buffer[start..<stop])
    }
}

/// The byte sources transfers read: a file (its text’s byte-order mark skipped, UTF-16 made UTF-8), or text in memory.
enum RedisTransferSources {
    static func lines(_ input: ImportInput, chunkSize: Int) throws -> RedisTransferLines {
        RedisTransferLines(try ImportSources.text(input, chunkSize: chunkSize))
    }
}
