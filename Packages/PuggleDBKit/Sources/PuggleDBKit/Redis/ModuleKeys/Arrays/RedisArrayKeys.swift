import Foundation

/// Reading and editing array keys, Redis 8.8’s preview type of values at unsigned 64-bit indexes, in one logical
/// database: ranges with their empty slots or populated slots only, searching and aggregating, setting values in a run
/// or at scattered indexes, appending, deleting slots and ranges, and making an array. A range or list of indexes
/// covers at most 1,000,000 per call. A server without arrays throws `RedisArrayKeyError.unavailable`
/// (`isAvailable()` asks first).
public struct RedisArrayKeys: Sendable {
    /// The most indexes a range, or a list of indexes or values, covers in one call.
    public static let maximumSpan: UInt64 = 1_000_000
    /// The largest index there is (one less than the largest unsigned 64-bit number, since the length must fit).
    public static let maximumIndex: UInt64 = .max - 1

    /// The session commands go through.
    public let session: any RedisSession
    /// The logical database the keys are in.
    public let database: Int

    /// Works with array keys in `database`, through `session`.
    public init(session: any RedisSession, database: Int) {
        self.session = session
        self.database = database
    }

    // MARK: Availability

    /// Whether the server has arrays: `COMMAND INFO ARGET` knows the command; when `COMMAND` is refused, a server of
    /// 8.8 or later is taken to have them.
    public func isAvailable() async -> Bool {
        do {
            let reply = try await session.send(RedisCommand("COMMAND", "INFO", "ARGET"), database: database)
            return !(reply.elements?.first?.isNull ?? true)
        } catch {
            return session.server.version >= RedisVersion(8, 8)
        }
    }

    // MARK: Reading

    /// How many slots the array can address, its highest index plus one (`ARLEN`); 0 when the key doesn’t exist.
    public func length(of key: RedisKey) async throws -> UInt64 {
        try RedisModuleKeyReply.required(RedisModuleKeyReply.uint64(try await send("ARLEN", key)), "length")
    }

    /// How many slots have a value (`ARCOUNT`).
    public func count(of key: RedisKey) async throws -> UInt64 {
        try RedisModuleKeyReply.required(RedisModuleKeyReply.uint64(try await send("ARCOUNT", key)), "count")
    }

    /// What the server says about the array (`ARINFO`).
    public func info(of key: RedisKey) async throws -> RedisArrayKeyInfo {
        guard let pairs = try await send("ARINFO", key).pairs else { throw RedisModuleKeyReply.invalid("array info") }
        func number(_ name: String) -> UInt64? { RedisModuleKeyReply.uint64(pairs.first { $0.key.string == name }?.value) }
        return RedisArrayKeyInfo(count: number("count") ?? 0, length: number("len") ?? 0, nextInsertIndex: number("next-insert-index"),
                                 slices: number("slices"), directorySize: number("directory-size"), superDirectoryEntries: number("super-dir-entries"),
                                 sliceSize: number("slice-size"), fields: pairs)
    }

    /// The value at an index (`ARGET`); nil when the slot is empty.
    public func value(at index: UInt64, in key: RedisKey) async throws -> Data? {
        try await send("ARGET", key, [Self.argument(index)]).data
    }

    /// Every slot from `start` to `end`, both included, empty ones as nil (`ARGETRANGE`); from the higher index down when
    /// `start` is greater than `end`. At most 1,000,000 slots.
    public func range(of key: RedisKey, from start: UInt64, to end: UInt64) async throws -> [RedisArrayKeySlot] {
        try Self.checkSpan(start, end)
        let reply = try await send("ARGETRANGE", key, [Self.argument(start), Self.argument(end)])
        guard let values = reply.elements else { throw RedisModuleKeyReply.invalid("array range") }
        return values.enumerated().map { offset, value in
            let index = start <= end ? start + UInt64(offset) : start - UInt64(offset)
            return RedisArrayKeySlot(index: index, value: value.isNull ? nil : value.data)
        }
    }

    /// The slots with a value from `start` to `end` (`ARSCAN … LIMIT n`), at most `limit` of them (1,000,000 at most);
    /// from the higher index down when `start` is greater than `end`.
    public func populatedSlots(of key: RedisKey, from start: UInt64 = 0, to end: UInt64 = RedisArrayKeys.maximumIndex,
                               limit: Int = Int(RedisArrayKeys.maximumSpan)) async throws -> [RedisArrayKeySlot] {
        guard limit > 0, UInt64(limit) <= Self.maximumSpan else { throw RedisArrayKeyError.tooMany(limit) }
        guard start <= Self.maximumIndex, end <= Self.maximumIndex else { throw RedisArrayKeyError.indexTooLarge }
        let reply = try await send("ARSCAN", key, [Self.argument(start), Self.argument(end), "LIMIT", RedisArgument(limit)])
        return try Self.indexedValues(reply)
    }

    /// The slots whose values match a search (`ARGREP key start end predicate… [AND] [NOCASE] [WITHVALUES] [LIMIT n]`), with
    /// their values when the search asks.
    public func search(_ key: RedisKey, _ search: RedisArrayKeySearch) async throws -> [RedisArrayKeySlot] {
        guard !search.predicates.isEmpty else { throw RedisArrayKeyError.invalidSearch("Add at least one condition to search for.") }
        var arguments: [RedisArgument] = search.range.map { [Self.argument($0.lowerBound), Self.argument($0.upperBound)] } ?? ["-", "+"]
        arguments += search.predicates.flatMap(\.arguments)
        if search.predicates.count > 1 { arguments.append(search.matchesAll ? "AND" : "OR") }
        if search.ignoresCase { arguments.append("NOCASE") }
        if search.withValues { arguments.append("WITHVALUES") }
        if let limit = search.limit {
            guard limit > 0, UInt64(limit) <= Self.maximumSpan else { throw RedisArrayKeyError.invalidSearch("The limit must be from 1 to 1,000,000.") }
            arguments += ["LIMIT", RedisArgument(limit)]
        }
        let reply = try await send("ARGREP", key, arguments)
        if search.withValues { return try Self.indexedValues(reply) }
        guard let items = reply.elements else { throw RedisModuleKeyReply.invalid("matches") }
        return try items.map { RedisArrayKeySlot(index: try RedisModuleKeyReply.required(RedisModuleKeyReply.uint64($0), "index"), value: nil) }
    }

    /// An aggregate over the slots from `start` to `end` (`AROP`), as the server writes it (`6.5`, `4`); nil when the
    /// range has no values it can use. At most 1,000,000 slots.
    public func aggregate(_ key: RedisKey, from start: UInt64, to end: UInt64, _ operation: RedisArrayKeyOperation) async throws -> String? {
        try Self.checkSpan(start, end)
        let reply = try await send("AROP", key, [Self.argument(start), Self.argument(end)] + operation.arguments)
        return reply.isNull ? nil : RedisModuleKeyReply.numberText(reply)
    }

    // MARK: Editing

    /// Sets values in a run from `start` (`ARSET key start value…`), replacing any there, and returns how many slots were
    /// empty before.
    @discardableResult
    public func set(_ values: [Data], from start: UInt64, in key: RedisKey) async throws -> UInt64 {
        let command = try Self.setCommand(key, values, from: start)
        return try RedisModuleKeyReply.required(RedisModuleKeyReply.uint64(try await send(command)), "written")
    }

    /// Sets values at scattered indexes (`ARMSET key index value…`), replacing any there, and returns how many slots were
    /// empty before.
    @discardableResult
    public func set(_ slots: [RedisArrayKeySlot], in key: RedisKey) async throws -> UInt64 {
        let command = try Self.scatteredSetCommand(key, slots)
        return try RedisModuleKeyReply.required(RedisModuleKeyReply.uint64(try await send(command)), "written")
    }

    /// Puts a value after the array’s last (`ARLEN`, then `ARSET` at that index) and returns its index.
    @discardableResult
    public func append(_ value: Data, to key: RedisKey) async throws -> UInt64 {
        let index = try await length(of: key)
        guard index <= Self.maximumIndex else { throw RedisArrayKeyError.full }
        try await set([value], from: index, in: key)
        return index
    }

    /// Empties slots (`ARDEL key index…`, at most 1,000,000), then checks whether the key still exists, in one round
    /// trip. Redis deletes an array when its last value goes.
    @discardableResult
    public func delete(at indexes: [UInt64], from key: RedisKey) async throws -> RedisArrayKeyRemoval {
        guard !indexes.isEmpty else { return RedisArrayKeyRemoval(removed: 0, keyDeleted: false) }
        guard UInt64(indexes.count) <= Self.maximumSpan else { throw RedisArrayKeyError.tooMany(indexes.count) }
        return try await removing(RedisCommand("ARDEL", arguments: [RedisArgument(key.bytes)] + indexes.map(Self.argument)), key: key)
    }

    /// Empties every slot in ranges (`ARDELRANGE key start end…`), then checks whether the key still exists, in one round
    /// trip.
    @discardableResult
    public func delete(ranges: [ClosedRange<UInt64>], from key: RedisKey) async throws -> RedisArrayKeyRemoval {
        guard !ranges.isEmpty else { return RedisArrayKeyRemoval(removed: 0, keyDeleted: false) }
        let arguments = ranges.flatMap { [Self.argument($0.lowerBound), Self.argument($0.upperBound)] }
        return try await removing(RedisCommand("ARDELRANGE", arguments: [RedisArgument(key.bytes)] + arguments), key: key)
    }

    /// Makes an array with values in a run from `start` (`ARSET`), refusing a name that’s taken (`EXISTS` first), then
    /// sets the time to live. A failed `EXPIRE` is reported in the result, since the key was made either way.
    public func create(_ key: RedisKey, values: [Data], from start: UInt64 = 0, ttl: Int? = nil) async throws -> RedisArrayKeyCreation {
        try await create(key, command: try Self.setCommand(key, values, from: start), ttl: ttl)
    }

    /// Makes an array with values at scattered indexes (`ARMSET`), refusing a name that’s taken, then sets the time to
    /// live.
    public func create(_ key: RedisKey, slots: [RedisArrayKeySlot], ttl: Int? = nil) async throws -> RedisArrayKeyCreation {
        try await create(key, command: try Self.scatteredSetCommand(key, slots), ttl: ttl)
    }

    private func create(_ key: RedisKey, command: RedisCommand, ttl: Int?) async throws -> RedisArrayKeyCreation {
        if let problem = RedisModuleKeyWrites.ttlProblem(ttl) { throw RedisArrayKeyError.invalidTTL(problem) }
        if try await RedisModuleKeyWrites.exists(key, session: session, database: database) { throw RedisArrayKeyError.keyExists(key) }
        let written = RedisModuleKeyReply.uint64(try await send(command)) ?? 0
        return RedisArrayKeyCreation(written: written, expiryError: await RedisModuleKeyWrites.applyTTL(ttl, to: key, session: session, database: database))
    }

    // MARK: Commands and replies

    static func setCommand(_ key: RedisKey, _ values: [Data], from start: UInt64) throws -> RedisCommand {
        guard !values.isEmpty else { throw RedisArrayKeyError.noValues }
        guard UInt64(values.count) <= maximumSpan else { throw RedisArrayKeyError.tooMany(values.count) }
        guard start <= maximumIndex, maximumIndex - start >= UInt64(values.count - 1) else { throw RedisArrayKeyError.indexTooLarge }
        return RedisCommand("ARSET", arguments: [RedisArgument(key.bytes), argument(start)] + values.map { RedisArgument($0) })
    }

    static func scatteredSetCommand(_ key: RedisKey, _ slots: [RedisArrayKeySlot]) throws -> RedisCommand {
        let filled = slots.compactMap { slot in slot.value.map { (slot.index, $0) } }
        guard !filled.isEmpty else { throw RedisArrayKeyError.noValues }
        guard UInt64(filled.count) <= maximumSpan else { throw RedisArrayKeyError.tooMany(filled.count) }
        guard filled.allSatisfy({ $0.0 <= maximumIndex }) else { throw RedisArrayKeyError.indexTooLarge }
        return RedisCommand("ARMSET", arguments: [RedisArgument(key.bytes)] + filled.flatMap { [argument($0.0), RedisArgument($0.1)] })
    }

    /// Refuses a range of more than 1,000,000 slots, or past the largest index.
    static func checkSpan(_ start: UInt64, _ end: UInt64) throws {
        guard start <= maximumIndex, end <= maximumIndex else { throw RedisArrayKeyError.indexTooLarge }
        let span = (start <= end ? end - start : start - end) + 1
        guard span <= maximumSpan else { throw RedisArrayKeyError.spanTooLarge(span) }
    }

    /// `[[index, value], …]`: indexes as integers, or above `Int64.max` as strings (RESP2) or big numbers (RESP3).
    static func indexedValues(_ reply: RedisValue) throws -> [RedisArrayKeySlot] {
        guard let items = reply.elements else { throw RedisModuleKeyReply.invalid("slots") }
        return try items.map { item in
            guard let pair = item.elements, pair.count == 2 else { throw RedisModuleKeyReply.invalid("slot") }
            return RedisArrayKeySlot(index: try RedisModuleKeyReply.required(RedisModuleKeyReply.uint64(pair[0]), "index"),
                                     value: pair[1].isNull ? nil : pair[1].data)
        }
    }

    static func argument(_ index: UInt64) -> RedisArgument {
        RedisArgument(String(index))
    }

    private func removing(_ command: RedisCommand, key: RedisKey) async throws -> RedisArrayKeyRemoval {
        do {
            let result = try await RedisModuleKeyWrites.removing([command], key: key, session: session, database: database)
            return RedisArrayKeyRemoval(removed: RedisModuleKeyReply.uint64(result.replies[0]) ?? 0, keyDeleted: result.keyDeleted)
        } catch where RedisModuleKeyReply.isUnknownCommand(error) {
            throw RedisArrayKeyError.unavailable
        }
    }

    private func send(_ name: String, _ key: RedisKey, _ more: [RedisArgument] = []) async throws -> RedisValue {
        try await send(RedisCommand(name, arguments: [RedisArgument(key.bytes)] + more))
    }

    /// Sends a command, turning “unknown command” into `RedisArrayKeyError.unavailable`.
    private func send(_ command: RedisCommand) async throws -> RedisValue {
        do {
            return try await session.send(command, database: database)
        } catch where RedisModuleKeyReply.isUnknownCommand(error) {
            throw RedisArrayKeyError.unavailable
        }
    }
}
