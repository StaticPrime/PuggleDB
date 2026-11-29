import Foundation

// MARK: Filter

/// What the key list shows: keys whose names match a pattern, of one type or of any.
public struct RedisKeyFilter: Hashable, Sendable {
    /// The pattern names must match (`*` for every name).
    public var pattern: RedisPattern
    /// Only keys of this type (`SCAN … TYPE`); nil for every type.
    public var type: RedisKeyType?

    public init(pattern: RedisPattern = .all, type: RedisKeyType? = nil) {
        self.pattern = pattern
        self.type = type
    }

    /// Every key, of every type.
    public static let all = RedisKeyFilter()

    /// Whether it narrows the list: a pattern other than `*`, or a type.
    public var isFiltering: Bool { !pattern.matchesEverything || type != nil }

    /// The one key the filter names, when its pattern has no glob characters. Such a filter looks the key up instead of
    /// scanning for it.
    public var exactName: RedisKey? { pattern.exactName }

    /// Whether a key of `type` named `key` belongs in the list: for a key just created or renamed, say, which the list
    /// can then show without scanning again.
    public func matches(_ key: RedisKey, type: RedisKeyType) -> Bool {
        if let wanted = self.type, !RedisKeyReplies.sameType(wanted, type) { return false }
        return pattern.matches(key)
    }
}

// MARK: Cursor and state

/// Where a scan of a database’s keys has got to: the SCAN cursor of each server still being scanned. In a cluster every
/// primary is scanned on its own, so there’s a cursor for each; a server that has finished is left out.
public struct RedisScanCursor: Hashable, Sendable, CustomStringConvertible {
    /// Each server still being scanned, by its address (“10.0.0.5:6379”), and its cursor there.
    public internal(set) var positions: [String: String]
    /// Whether the scan has begun. Before it has, every server is still to scan, from cursor 0.
    public internal(set) var hasStarted: Bool

    init(positions: [String: String], hasStarted: Bool) {
        self.positions = positions
        self.hasStarted = hasStarted
    }

    /// A scan that hasn’t begun.
    public static let start = RedisScanCursor(positions: [:], hasStarted: false)
    /// A scan that has reached the end on every server.
    public static let finished = RedisScanCursor(positions: [:], hasStarted: true)

    /// Whether every server has been scanned to its end.
    public var isFinished: Bool { hasStarted && positions.isEmpty }

    /// “0” when the scan hasn’t begun or has finished; one server’s cursor alone; for several,
    /// “host:port@cursor||host:port@cursor”, in address order.
    public var description: String {
        if positions.isEmpty { return "0" }
        if positions.count == 1, let only = positions.first { return only.value }
        return positions.sorted { $0.key < $1.key }.map { "\($0.key)@\($0.value)" }.joined(separator: "||")
    }
}

/// How far a scan has got: where it is, what it has looked at and found, and the database’s size. Every page hands back
/// the state to continue from.
public struct RedisScanState: Hashable, Sendable {
    /// What’s being looked for.
    public let filter: RedisKeyFilter
    /// Where the scan is on each server.
    public internal(set) var cursor: RedisScanCursor
    /// Keys looked at so far, all pages together. SCAN doesn’t say how many keys it looked at, so this counts each
    /// call’s COUNT, never more than a server’s keys, and once a server has finished, exactly its keys.
    public internal(set) var scanned: Int
    /// Keys found so far, all pages together. SCAN can return a key more than once, so a key can be counted twice.
    public internal(set) var found: Int
    /// The database’s keys, summed over its primaries (`DBSIZE`); nil when that isn’t known.
    public internal(set) var total: Int?
    /// Keys looked at on each server, by address.
    var serverScanned: [String: Int] = [:]
    /// Each server’s keys, by address, where known.
    var serverTotals: [String: Int] = [:]
    /// Whether the server refused SCAN’s TYPE option, so types are checked here instead.
    var checksTypesItself = false

    /// The state of a scan for `filter` that hasn’t begun.
    public init(filter: RedisKeyFilter = .all) {
        self.filter = filter
        cursor = .start
        scanned = 0
        found = 0
        total = nil
    }

    /// Whether the scan has reached the end, so there’s nothing more to find.
    public var isFinished: Bool { cursor.isFinished }

    /// Whether `scanned` has reached `total` while the scan hasn’t finished: it’s only an estimate then, shown with a
    /// “~” before it.
    public var isApproximate: Bool {
        guard !isFinished, let total else { return false }
        return scanned >= total
    }

    /// How much of the database has been looked at, from 0 to 1; nil while the total isn’t known.
    public var fractionScanned: Double? {
        if isFinished { return 1 }
        guard let total else { return nil }
        guard total > 0 else { return 0 }
        return min(Double(scanned) / Double(total), 1)
    }
}

/// Why a page of keys ended.
public enum RedisScanPageEnd: Hashable, Sendable {
    /// It found as many keys as were asked for.
    case filled
    /// It looked at the “keys to scan” number of keys and stopped with fewer found; scanning more may find more.
    case threshold
    /// The scan reached the end of the database.
    case finished
}

/// One page of a scan: the keys it found, and the state to continue from.
public struct RedisScanPage: Hashable, Sendable {
    /// The keys found, in the order the servers gave them, each once.
    public var keys: [RedisKey]
    /// The type of every key in the page, when the scan knows it without asking: the filter’s type, or the type the
    /// exact-name lookup found. The key list can then skip asking for types.
    public var type: RedisKeyType?
    /// The state to continue from.
    public var state: RedisScanState
    /// Why the page ended.
    public var end: RedisScanPageEnd
    /// Whether the filter named one key, which was looked up instead of scanned for.
    public var isExactLookup: Bool

    public init(keys: [RedisKey], type: RedisKeyType?, state: RedisScanState, end: RedisScanPageEnd, isExactLookup: Bool) {
        self.keys = keys
        self.type = type
        self.state = state
        self.end = end
        self.isExactLookup = isExactLookup
    }
}

// MARK: Scanner

/// Finds a database’s keys a page at a time with SCAN (`MATCH` for the pattern, `TYPE` for the type), on every primary
/// of a cluster at once, each with its own cursor.
///
/// A page asks for a number of keys (500 for the list, 10,000 for the tree) and SCANs with a COUNT of that number, at
/// most 2,000 a call, until it has found them, the scan reaches the end, or it has looked at the “keys to scan” number
/// of keys (10,000 unless set; at least 500) without finding enough. A database smaller than that number is always
/// scanned to its end. A pattern with no glob characters names one key, which is looked up with `TYPE` instead of
/// scanned for. Before Redis 6.0, which has no `SCAN … TYPE`, types are checked with `TYPE` for each key found.
public struct RedisKeyScanner: Sendable {
    /// Keys a page of the key list asks for.
    public static let listPageSize = 500
    /// Keys a page of the key tree asks for.
    public static let treePageSize = 10_000
    /// The most a single SCAN call is asked to look at (its COUNT).
    public static let maximumCount = 2_000
    /// The “keys to scan” a page stops after when it hasn’t found enough, unless set.
    public static let defaultKeysToScan = 10_000
    /// The fewest “keys to scan” a page can be set to.
    public static let minimumKeysToScan = 500

    /// The connected server or cluster.
    public let session: any RedisSession
    /// The logical database (0 in a cluster).
    public let database: Int
    /// Keys a page looks at before it stops without finding enough (at least `minimumKeysToScan`).
    public let keysToScan: Int

    public init(session: any RedisSession, database: Int, keysToScan: Int = RedisKeyScanner.defaultKeysToScan) {
        self.session = session
        self.database = database
        self.keysToScan = max(keysToScan, Self.minimumKeysToScan)
    }

    /// The first page of keys for a filter: up to `size` keys (`listPageSize` or `treePageSize`).
    public func firstPage(_ filter: RedisKeyFilter, size: Int) async throws -> RedisScanPage {
        try await nextPage(after: RedisScanState(filter: filter), size: size)
    }

    /// The page after `state`: “Scan more”, or the next stretch of an endless list. A finished scan gives an empty
    /// page.
    public func nextPage(after state: RedisScanState, size: Int) async throws -> RedisScanPage {
        if let name = state.filter.exactName { return try await lookUp(name, after: state) }
        guard !state.isFinished else {
            return RedisScanPage(keys: [], type: state.filter.type, state: state, end: .finished, isExactLookup: false)
        }
        let wanted = max(size, 1)
        let count = min(Self.maximumCount, wanted)
        let primaries = await session.primaries
        var next = state
        var positions: [String: String] = [:]
        if state.cursor.hasStarted {
            // A server that isn’t a primary any more (after a failover) is given up; a refresh finds its keys again.
            for node in primaries { positions[node.address] = state.cursor.positions[node.address] }
        } else {
            for node in primaries { positions[node.address] = "0" }
        }
        var active = Self.unique(primaries).filter { positions[$0.address] != nil }
        var keys: [RedisKey] = []
        var seen = Set<RedisKey>()
        var pageScanned = 0
        var firstRound = true
        var end = RedisScanPageEnd.finished
        while !active.isEmpty {
            try Task.checkCancellation()
            let rounds = try await scanRound(active, positions: positions, count: count, filter: next.filter,
                                             checksTypesItself: next.checksTypesItself, withTotals: firstRound)
            for (node, round) in zip(active, rounds) {
                let address = node.address
                if let total = round.total { next.serverTotals[address] = total }
                if round.typeRefused { next.checksTypesItself = true }
                for key in round.keys where seen.insert(key).inserted { keys.append(key) }
                var counted = (next.serverScanned[address] ?? 0) + count
                if round.cursor == "0" {
                    positions[address] = nil
                    if let total = next.serverTotals[address] { counted = total }
                } else {
                    positions[address] = round.cursor
                    if let total = next.serverTotals[address] { counted = min(counted, total) }
                }
                next.serverScanned[address] = counted
                pageScanned += count
            }
            firstRound = false
            active = active.filter { positions[$0.address] != nil }
            if active.isEmpty { break }
            if keys.count >= wanted {
                end = .filled
                break
            }
            let isSmall = Self.sum(next.serverTotals, over: primaries).map { $0 < keysToScan } ?? false
            if pageScanned >= keysToScan, !isSmall {
                end = .threshold
                break
            }
        }
        next.cursor = RedisScanCursor(positions: positions, hasStarted: true)
        next.found += keys.count
        next.scanned = next.serverScanned.values.reduce(0, +)
        next.total = Self.total(next, over: primaries)
        return RedisScanPage(keys: keys, type: next.filter.type, state: next, end: end, isExactLookup: false)
    }

    /// Pages from `state` until the scan reaches the end, each handed to `onPage` as it comes (its keys to add, its
    /// state for the progress). Cancelling the task stops it between two pages with `CancellationError`; the pages
    /// handed over by then stand, and the last one’s state continues the scan.
    public func scanToEnd(after state: RedisScanState, size: Int = RedisKeyScanner.treePageSize,
                          onPage: @Sendable (RedisScanPage) async throws -> Void) async throws -> RedisScanState {
        var current = state
        while !current.isFinished {
            try Task.checkCancellation()
            let page = try await nextPage(after: current, size: size)
            try await onPage(page)
            current = page.state
            if page.isExactLookup { break }
        }
        return current
    }

    /// The database’s keys, summed over its primaries: `DBSIZE`, or where that’s refused, `INFO keyspace`. Nil when
    /// neither tells.
    public func totalKeys() async throws -> Int? {
        let primaries = await session.primaries
        return Self.sum(try await serverTotals(primaries), over: primaries)
    }

    // MARK: Rounds

    /// What one SCAN call on one server gave.
    struct Round: Sendable {
        var cursor: String
        var keys: [RedisKey]
        var total: Int?
        var typeRefused: Bool
    }

    /// One SCAN call on each server, all at once; the results in the servers’ order.
    func scanRound(_ nodes: [RedisNode], positions: [String: String], count: Int, filter: RedisKeyFilter, checksTypesItself: Bool,
                   withTotals: Bool) async throws -> [Round] {
        if nodes.count == 1 {
            return [try await scan(nodes[0], cursor: positions[nodes[0].address] ?? "0", count: count, filter: filter,
                                   checksTypesItself: checksTypesItself, withTotal: withTotals)]
        }
        return try await withThrowingTaskGroup(of: (Int, Round).self) { group in
            for (index, node) in nodes.enumerated() {
                let cursor = positions[node.address] ?? "0"
                group.addTask {
                    (index, try await scan(node, cursor: cursor, count: count, filter: filter, checksTypesItself: checksTypesItself, withTotal: withTotals))
                }
            }
            var rounds = [Round](repeating: Round(cursor: "0", keys: [], total: nil, typeRefused: false), count: nodes.count)
            for try await (index, round) in group { rounds[index] = round }
            return rounds
        }
    }

    /// One SCAN call on one server, with `DBSIZE` in the same pipeline when `withTotal`.
    func scan(_ node: RedisNode, cursor: String, count: Int, filter: RedisKeyFilter, checksTypesItself: Bool, withTotal: Bool) async throws -> Round {
        let typeOnServer = filter.type != nil && !checksTypesItself && session.server.capabilities.scanType
        var commands: [RedisCommand] = []
        if withTotal { commands.append(RedisCommand("DBSIZE")) }
        commands.append(Self.scanCommand(cursor: cursor, filter: filter, count: count, withType: typeOnServer))
        let replies = try await session.pipeline(commands, database: database, on: node)
        guard replies.count == commands.count else { throw DatabaseError.invalidReply(InvalidReplyError(field: "SCAN")) }
        var total: Int?
        if withTotal {
            if let size = replies[0].int { total = Int(size) } else { total = try await infoTotal(on: node) }
        }
        var reply = replies[replies.count - 1]
        var typeRefused = false
        if typeOnServer, let error = reply.error, error.message.lowercased().contains("syntax") {
            // A server that doesn’t know SCAN’s TYPE option: types are checked here instead.
            typeRefused = true
            reply = try await session.send(Self.scanCommand(cursor: cursor, filter: filter, count: count, withType: false), database: database, on: node)
        }
        if let error = reply.error { throw error }
        let (next, elements) = try RedisKeyReplies.scan(reply)
        var keys = elements.compactMap { $0.data.map(RedisKey.init) }
        if let type = filter.type, !typeOnServer || typeRefused {
            keys = try await keep(keys, ofType: type, on: node)
        }
        return Round(cursor: next, keys: keys, total: total, typeRefused: typeRefused)
    }

    /// The keys among `keys` that hold `type`, asked with `TYPE` for each, in one pipeline.
    func keep(_ keys: [RedisKey], ofType type: RedisKeyType, on node: RedisNode) async throws -> [RedisKey] {
        guard !keys.isEmpty else { return [] }
        let replies = try await session.pipeline(keys.map { RedisCommand("TYPE", RedisArgument($0.bytes)) }, database: database, on: node)
        return zip(keys, replies).compactMap { key, reply in
            guard let name = reply.string, RedisKeyReplies.sameType(RedisKeyType(rawValue: name), type) else { return nil }
            return key
        }
    }

    /// `SCAN cursor [MATCH pattern] COUNT count [TYPE type]`; `MATCH *` is left out, as it matches everything anyway.
    static func scanCommand(cursor: String, filter: RedisKeyFilter, count: Int, withType: Bool) -> RedisCommand {
        var arguments: [RedisArgument] = [RedisArgument(cursor)]
        if !filter.pattern.matchesEverything { arguments += ["MATCH", RedisArgument(filter.pattern.bytes)] }
        arguments += ["COUNT", RedisArgument(count)]
        if withType, let type = filter.type { arguments += ["TYPE", RedisArgument(type.rawValue)] }
        return RedisCommand("SCAN", arguments: arguments)
    }

    // MARK: Exact names

    /// Looks up the one key an exact name names, with `TYPE`, on the server that holds it.
    func lookUp(_ name: RedisKey, after state: RedisScanState) async throws -> RedisScanPage {
        guard !state.cursor.hasStarted else {
            return RedisScanPage(keys: [], type: state.filter.type, state: state, end: .finished, isExactLookup: true)
        }
        let primaries = await session.primaries
        async let totals = serverTotals(primaries)
        let router = RedisKeyRouter(session: session, database: database)
        let reply = try await router.send(RedisCommand("TYPE", RedisArgument(name.bytes)), about: name.bytes)
        let type = RedisKeyType(rawValue: reply.string ?? "none")
        let isListed = type != RedisKeyType.none && (state.filter.type.map { RedisKeyReplies.sameType($0, type) } ?? true)
        var next = state
        next.serverTotals = try await totals
        next.serverScanned = next.serverTotals
        next.cursor = .finished
        next.found = isListed ? 1 : 0
        next.scanned = next.serverScanned.values.reduce(0, +)
        next.total = Self.total(next, over: primaries)
        return RedisScanPage(keys: isListed ? [name] : [], type: isListed ? type : state.filter.type, state: next, end: .finished, isExactLookup: true)
    }

    // MARK: Totals

    /// Each server’s keys, by address, where they can be found out.
    func serverTotals(_ nodes: [RedisNode]) async throws -> [String: Int] {
        try await withThrowingTaskGroup(of: (String, Int?).self) { group in
            for node in Self.unique(nodes) {
                group.addTask {
                    do {
                        let reply = try await session.send(RedisCommand("DBSIZE"), database: database, on: node)
                        if let size = reply.int { return (node.address, Int(size)) }
                    } catch is RedisError {}
                    return (node.address, try await infoTotal(on: node))
                }
            }
            var totals: [String: Int] = [:]
            for try await (address, total) in group {
                if let total { totals[address] = total }
            }
            return totals
        }
    }

    /// A server’s keys from `INFO keyspace`, for when `DBSIZE` is refused; nil when that’s refused too.
    func infoTotal(on node: RedisNode) async throws -> Int? {
        do {
            let reply = try await session.send(RedisCommand("INFO", "keyspace"), database: database, on: node)
            guard let text = reply.string else { return nil }
            let logical = session.server.mode == .cluster ? 0 : database
            return RedisInfo(parsing: text).keyspace.first { $0.database == logical }?.keys ?? 0
        } catch is RedisError {
            return nil
        }
    }

    /// The sum of the primaries’ totals; nil when any isn’t known.
    static func sum(_ totals: [String: Int], over primaries: [RedisNode]) -> Int? {
        var sum = 0
        for node in unique(primaries) {
            guard let total = totals[node.address] else { return nil }
            sum += total
        }
        return sum
    }

    /// The total a state shows. A server that answers `DBSIZE` with 0 while keys turn up doesn’t know its size, so the
    /// total is unknown then rather than 0.
    static func total(_ state: RedisScanState, over primaries: [RedisNode]) -> Int? {
        guard let total = sum(state.serverTotals, over: primaries) else { return nil }
        if total == 0, state.found > 0 || !state.isFinished { return nil }
        return total
    }

    /// The nodes with each address once.
    static func unique(_ nodes: [RedisNode]) -> [RedisNode] {
        var seen = Set<String>()
        return nodes.filter { seen.insert($0.address).inserted }
    }
}
