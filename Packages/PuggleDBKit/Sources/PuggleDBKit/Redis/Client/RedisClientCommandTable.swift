import Foundation

/// What a server said about one command (`COMMAND INFO`): its flags, and where its keys are.
struct RedisClientCommandInfo: Hashable, Sendable {
    /// Lowercase flags: "write", "readonly", "movablekeys"…
    var flags: Set<String>
    /// The legacy key positions: first, last (negative counts from the end) and step; 0 for a command without keys.
    var firstKey: Int
    var lastKey: Int
    var keyStep: Int
    /// Redis 7's key specs, which describe every way a command names keys.
    var keySpecs: [RedisClientKeySpec]

    /// One entry of a `COMMAND INFO` reply: `[name, arity, flags, first key, last key, step, (categories, tips, key
    /// specs, subcommands)]`.
    init?(entry: RedisValue) {
        guard let details = entry.elements, details.count > 5 else { return nil }
        flags = Set((details[2].elements ?? []).compactMap { $0.string?.lowercased() })
        firstKey = details[3].int.map { Int($0) } ?? 0
        lastKey = details[4].int.map { Int($0) } ?? 0
        keyStep = details[5].int.map { Int($0) } ?? 0
        keySpecs = details.count > 8 ? (details[8].elements ?? []).compactMap(RedisClientKeySpec.init(value:)) : []
    }

    /// A description given piece by piece, for tests.
    init(flags: Set<String>, firstKey: Int = 0, lastKey: Int = 0, keyStep: Int = 0, keySpecs: [RedisClientKeySpec] = []) {
        self.flags = flags
        self.firstKey = firstKey
        self.lastKey = lastKey
        self.keyStep = keyStep
        self.keySpecs = keySpecs
    }
}

/// One of Redis 7's key specs: where the search for keys begins (an argument position, or the argument after a
/// keyword), and how keys are found from there (a range, or a count of keys given in the command).
struct RedisClientKeySpec: Hashable, Sendable {
    enum Begin: Hashable, Sendable {
        /// At this argument (the command's name is 0).
        case index(Int)
        /// After `keyword`, searched for from `startFrom` (negative: from the end, backwards).
        case keyword(String, startFrom: Int)
        case unknown
    }

    enum Find: Hashable, Sendable {
        /// Keys from the beginning to `lastKey` (negative counts from the end; with a limit, a part of the rest),
        /// every `keyStep`.
        case range(lastKey: Int, keyStep: Int, limit: Int)
        /// The number of keys at `keyNumberIndex` (from the beginning), the first key `firstKey` after the beginning,
        /// every `keyStep`.
        case keyNumber(keyNumberIndex: Int, firstKey: Int, keyStep: Int)
        case unknown
    }

    /// Where the search for keys begins.
    var begin: Begin
    /// How keys are found from there.
    var find: Find

    /// A key spec given piece by piece.
    init(begin: Begin, find: Find) {
        self.begin = begin
        self.find = find
    }

    /// A key spec as `COMMAND INFO` gives it: a map (a flat array in RESP2) with `begin_search` and `find_keys`, each
    /// with a `type` and a `spec`.
    init?(value: RedisValue) {
        guard let beginSearch = value.field("begin_search"), let findKeys = value.field("find_keys") else { return nil }
        let beginSpec = beginSearch.field("spec")
        switch beginSearch.field("type")?.string {
        case "index":
            begin = .index(beginSpec?.field("index")?.int.map { Int($0) } ?? 0)
        case "keyword":
            begin = .keyword(beginSpec?.field("keyword")?.string ?? "", startFrom: beginSpec?.field("startfrom")?.int.map { Int($0) } ?? 1)
        default:
            begin = .unknown
        }
        let findSpec = findKeys.field("spec")
        func number(_ name: String) -> Int { findSpec?.field(name)?.int.map { Int($0) } ?? 0 }
        switch findKeys.field("type")?.string {
        case "range":
            find = .range(lastKey: number("lastkey"), keyStep: max(number("keystep"), 1), limit: number("limit"))
        case "keynum":
            find = .keyNumber(keyNumberIndex: number("keynumidx"), firstKey: number("firstkey"), keyStep: max(number("keystep"), 1))
        default:
            find = .unknown
        }
    }

    /// The positions of the keys this spec finds in `arguments`, or nil when it can't say (an unknown spec, or a
    /// command whose arguments don't fit it).
    func positions(in arguments: [Data]) -> [Int]? {
        let count = arguments.count
        var first: Int
        switch begin {
        case .index(let index):
            first = index
        case .keyword(let keyword, let startFrom):
            let wanted = keyword.uppercased()
            let indices = startFrom >= 0 ? Array(max(startFrom, 1)..<max(count, max(startFrom, 1))) : Array(stride(from: count + startFrom, through: 1, by: -1))
            guard let found = indices.first(where: { $0 < count && String(decoding: arguments[$0], as: UTF8.self).uppercased() == wanted }) else {
                return []
            }
            first = found + 1
        case .unknown:
            return nil
        }
        var last: Int
        var step: Int
        switch find {
        case .range(let lastKey, let keyStep, let limit):
            step = keyStep
            if lastKey >= 0 {
                last = first + lastKey
            } else if limit <= 1 {
                last = count + lastKey
            } else {
                last = first + ((count - first) / limit + lastKey)
            }
        case .keyNumber(let keyNumberIndex, let firstKey, let keyStep):
            step = keyStep
            guard first + keyNumberIndex < count,
                  let keys = Int(String(decoding: arguments[first + keyNumberIndex], as: UTF8.self)), keys >= 0 else { return nil }
            first += firstKey
            last = first + (keys - 1) * keyStep
            if keys == 0 { return [] }
        case .unknown:
            return nil
        }
        guard first >= 1, first < count, last >= first, last < count else { return first >= count ? [] : nil }
        return Array(stride(from: first, through: last, by: step))
    }
}

/// The commands a session's server has described (`COMMAND INFO`), asked once per command and kept for the session:
/// their flags decide what a read-only connection refuses, and their key specs where a cluster sends them.
final class RedisClientCommandTable: Sendable {
    /// Asks the server about commands (lowercase names, or `name|subcommand`) and returns `COMMAND INFO`'s reply, in
    /// the order asked. Throws `RedisError` when the server won't say.
    typealias Learner = @Sendable (_ names: [String]) async throws -> RedisValue

    private let learner = LockedValue<Learner?>(nil)
    private let known = LockedValue(Known())

    private struct Known: Sendable {
        /// By lookup name; nil for a command the server doesn't have.
        var entries: [String: RedisClientCommandInfo?] = [:]
        /// The server refused `COMMAND INFO`, so PuggleDB's own lists decide.
        var serverRefuses = false
    }

    /// A table that knows nothing yet.
    init() {}

    /// Sets how the server is asked (the session does, once it exists).
    func setLearner(_ learner: @escaping Learner) {
        self.learner.set(learner)
    }

    /// What the server said about each command, by its lookup name (`RedisClientCommandTable.lookup`); asks about
    /// those not known yet, in one `COMMAND INFO`. Commands the server doesn't have, or all of them when it won't say,
    /// are left out.
    func info(for commands: [RedisCommand]) async throws -> [String: RedisClientCommandInfo] {
        let names = Set(commands.flatMap { Self.lookups($0) })
        let (missing, refused) = known.withLock { known in (names.filter { known.entries[$0] == nil }.sorted(), known.serverRefuses) }
        if !missing.isEmpty, !refused, let learner = learner.value {
            do {
                let reply = try await learner(missing)
                let entries = reply.elements ?? []
                known.withLock { known in
                    for (index, name) in missing.enumerated() {
                        // Kept even when nil (the server has no such command), so it isn't asked again.
                        known.entries.updateValue(entries.indices.contains(index) ? RedisClientCommandInfo(entry: entries[index]) : nil, forKey: name)
                    }
                }
            } catch is RedisError {
                known.withLock { $0.serverRefuses = true }
            }
        }
        return known.withLock { known in
            guard !known.serverRefuses else { return [:] }
            var result: [String: RedisClientCommandInfo] = [:]
            for command in commands {
                // A subcommand's own description (Redis 7 and later), else its container's.
                if let info = Self.lookups(command).compactMap({ known.entries[$0] ?? nil }).first {
                    result[Self.lookup(command)] = info
                }
            }
            return result
        }
    }

    /// What the server said about `command`, when it was asked already.
    func knownInfo(_ command: RedisCommand) -> RedisClientCommandInfo? {
        known.withLock { known in
            guard !known.serverRefuses else { return nil }
            return Self.lookups(command).compactMap { known.entries[$0] ?? nil }.first
        }
    }

    /// The names a command is looked up by: `name|subcommand` first for container commands, then the name.
    static func lookups(_ command: RedisCommand) -> [String] {
        let name = command.name.lowercased()
        if containers.contains(command.name), let subcommand = RedisClientRules.subcommand(command) {
            return [name + "|" + subcommand.lowercased(), name]
        }
        return [name]
    }

    /// The first name a command is looked up by.
    static func lookup(_ command: RedisCommand) -> String {
        lookups(command)[0]
    }

    /// Commands whose second word picks a subcommand with flags and keys of its own.
    static let containers: Set<String> = [
        "ACL", "CLIENT", "CLUSTER", "COMMAND", "CONFIG", "FUNCTION", "LATENCY", "MEMORY", "MODULE", "OBJECT", "PUBSUB", "SCRIPT",
        "SLOWLOG", "XGROUP", "XINFO", "SENTINEL", "FT.CONFIG", "FT.CURSOR",
    ]
}

/// Where a command's keys are, which a cluster needs to send it to the node that holds them.
///
/// The server's key specs decide (Redis 7 and later), then its legacy key positions (first, last and step), then
/// PuggleDB's own rules for the commands that name keys in other ways (`EVAL`'s count of keys, `XREAD`'s `STREAMS`,
/// `ZUNIONSTORE`, `MIGRATE`…). A command none of these describe has its first argument taken as its key: for a
/// command without keys that only picks the node it runs on, and a node that doesn't hold a key says where it is
/// (`MOVED`).
enum RedisClientKeys {
    /// The positions of `command`'s keys (the command's name is 0).
    static func positions(_ command: RedisCommand, info: RedisClientCommandInfo?) -> [Int] {
        let arguments = command.arguments
        if let info {
            if !info.keySpecs.isEmpty {
                var found: [Int] = []
                var complete = true
                for spec in info.keySpecs {
                    guard let positions = spec.positions(in: arguments) else {
                        complete = false
                        continue
                    }
                    found += positions
                }
                if complete { return unique(found) }
            } else if info.firstKey > 0, !info.flags.contains("movablekeys") {
                let last = info.lastKey < 0 ? arguments.count + info.lastKey : info.lastKey
                guard info.firstKey < arguments.count, last >= info.firstKey else { return [] }
                return Array(stride(from: info.firstKey, through: min(last, arguments.count - 1), by: max(info.keyStep, 1)))
            } else if info.firstKey == 0, !info.flags.contains("movablekeys") {
                return []
            }
        }
        return fallback(command)
    }

    /// The keys themselves.
    static func keys(_ command: RedisCommand, info: RedisClientCommandInfo?) -> [Data] {
        positions(command, info: info).map { command.arguments[$0] }
    }

    /// PuggleDB's own rules, for servers that don't describe their commands.
    static func fallback(_ command: RedisCommand) -> [Int] {
        let arguments = command.arguments
        let count = arguments.count
        func number(_ index: Int) -> Int? {
            index < count ? Int(String(decoding: arguments[index], as: UTF8.self)) : nil
        }
        func counted(at index: Int, from start: Int) -> [Int] {
            guard let keys = number(index), keys > 0 else { return [] }
            return Array(start..<min(start + keys, count))
        }
        switch command.name {
        case "PING", "ECHO", "INFO", "TIME", "DBSIZE", "FLUSHALL", "FLUSHDB", "SCAN", "KEYS", "RANDOMKEY", "MULTI", "EXEC", "DISCARD", "UNWATCH",
             "SELECT", "HELLO", "AUTH", "CLIENT", "CONFIG", "CLUSTER", "COMMAND", "SCRIPT", "FUNCTION", "SLOWLOG", "LATENCY", "ACL", "MODULE", "SAVE",
             "BGSAVE", "BGREWRITEAOF", "LASTSAVE", "ROLE", "READONLY", "READWRITE", "ASKING", "WAIT", "WAITAOF", "SUBSCRIBE", "PSUBSCRIBE",
             "UNSUBSCRIBE", "PUNSUBSCRIBE", "PUBLISH", "PUBSUB", "MONITOR", "DEBUG", "SHUTDOWN", "SWAPDB", "FT._LIST", "LOLWUT":
            return []
        case "DEL", "UNLINK", "EXISTS", "TOUCH", "MGET", "WATCH", "SINTER", "SUNION", "SDIFF", "SINTERSTORE", "SUNIONSTORE", "SDIFFSTORE",
             "PFCOUNT", "PFMERGE", "RENAME", "RENAMENX", "COPY", "SMOVE", "LMOVE", "RPOPLPUSH", "ZRANGESTORE", "GEOSEARCHSTORE", "BITOP",
             "JSON.MGET":
            // Every argument from the first (BITOP's operation and JSON.MGET's path aside).
            if command.name == "BITOP" { return count > 2 ? Array(2..<count) : [] }
            if command.name == "JSON.MGET" { return count > 2 ? Array(1..<(count - 1)) : [] }
            if command.name == "COPY" { return count > 2 ? [1, 2] : [] }
            return count > 1 ? Array(1..<count) : []
        case "MSET", "MSETNX":
            return count > 1 ? Array(stride(from: 1, to: count, by: 2)) : []
        case "BLPOP", "BRPOP", "BZPOPMIN", "BZPOPMAX":
            return count > 2 ? Array(1..<(count - 1)) : []
        case "BLMOVE", "BRPOPLPUSH":
            return count > 2 ? [1, 2] : []
        case "EVAL", "EVALSHA", "EVAL_RO", "EVALSHA_RO", "FCALL", "FCALL_RO":
            return counted(at: 2, from: 3)
        case "ZUNIONSTORE", "ZINTERSTORE", "ZDIFFSTORE":
            return count > 1 ? [1] + counted(at: 2, from: 3) : []
        case "ZUNION", "ZINTER", "ZDIFF", "ZINTERCARD", "SINTERCARD", "LMPOP", "ZMPOP":
            return counted(at: 1, from: 2)
        case "BLMPOP", "BZMPOP":
            return counted(at: 2, from: 3)
        case "XREAD", "XREADGROUP":
            guard let streams = arguments.firstIndex(where: { String(decoding: $0, as: UTF8.self).uppercased() == "STREAMS" }) else { return [] }
            let rest = count - streams - 1
            return rest > 0 ? Array((streams + 1)..<(streams + 1 + rest / 2)) : []
        case "OBJECT", "MEMORY", "XINFO", "XGROUP":
            return count > 2 ? [2] : []
        case "MIGRATE":
            if let keys = arguments.firstIndex(where: { String(decoding: $0, as: UTF8.self).uppercased() == "KEYS" }) {
                return Array((keys + 1)..<count)
            }
            return count > 3 && !arguments[3].isEmpty ? [3] : []
        case "SORT", "SORT_RO", "GEORADIUS", "GEORADIUSBYMEMBER":
            var positions = count > 1 ? [1] : []
            if let store = arguments.firstIndex(where: { ["STORE", "STOREDIST"].contains(String(decoding: $0, as: UTF8.self).uppercased()) }), store + 1 < count {
                positions.append(store + 1)
            }
            return positions
        default:
            return count > 1 ? [1] : []
        }
    }

    private static func unique(_ positions: [Int]) -> [Int] {
        var seen = Set<Int>()
        return positions.filter { seen.insert($0).inserted }
    }
}
