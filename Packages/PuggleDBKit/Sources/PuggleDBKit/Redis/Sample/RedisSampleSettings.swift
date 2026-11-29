import Foundation

/// The sample server's configuration parameters (`CONFIG GET`/`SET`): a realistic subset of Redis's, with their
/// defaults, aliases and Redis's validation messages.
struct RedisSampleSettings {
    enum Kind {
        case boolean
        case integer(ClosedRange<Int64>)
        case memory
        case choice([String])
        case save
        case keyspaceEvents
        case text
    }

    struct Parameter {
        let name: String
        let aliases: [String]
        let kind: Kind
        let isMutable: Bool
        let defaultValue: String

        /// A parameter with its kind, default and aliases.
        init(_ name: String, _ kind: Kind, _ defaultValue: String, aliases: [String] = [], mutable: Bool = true) {
            self.name = name
            self.aliases = aliases
            self.kind = kind
            isMutable = mutable
            self.defaultValue = defaultValue
        }
    }

    static let evictionPolicies = ["volatile-lru", "volatile-lfu", "volatile-random", "volatile-ttl", "allkeys-lru", "allkeys-lfu",
                                   "allkeys-random", "noeviction"]

    static let parameters: [Parameter] = [
        Parameter("databases", .integer(1...Int64(Int32.max)), "16", mutable: false),
        Parameter("port", .integer(0...65535), "6379", mutable: false),
        Parameter("bind", .text, "* -::*"),
        Parameter("protected-mode", .boolean, "no"),
        Parameter("requirepass", .text, ""),
        Parameter("maxclients", .integer(1...Int64(UInt32.max)), "10000"),
        Parameter("timeout", .integer(0...Int64(Int32.max)), "0"),
        Parameter("tcp-keepalive", .integer(0...Int64(Int32.max)), "300"),
        Parameter("hz", .integer(0...Int64(Int32.max)), "10"),
        Parameter("maxmemory", .memory, "0"),
        Parameter("maxmemory-policy", .choice(evictionPolicies), "noeviction"),
        Parameter("maxmemory-samples", .integer(1...64), "5"),
        Parameter("maxmemory-eviction-tenacity", .integer(0...100), "10"),
        Parameter("maxmemory-clients", .memory, "0"),
        Parameter("lfu-log-factor", .integer(0...Int64(Int32.max)), "10"),
        Parameter("lfu-decay-time", .integer(0...Int64(Int32.max)), "1"),
        Parameter("appendonly", .boolean, "no"),
        Parameter("appendfsync", .choice(["always", "everysec", "no"]), "everysec"),
        Parameter("appendfilename", .text, "appendonly.aof", mutable: false),
        Parameter("appenddirname", .text, "appendonlydir", mutable: false),
        Parameter("save", .save, "3600 1 300 100 60 10000"),
        Parameter("dir", .text, "/data"),
        Parameter("dbfilename", .text, "dump.rdb"),
        Parameter("rdbcompression", .boolean, "yes"),
        Parameter("rdbchecksum", .boolean, "yes"),
        Parameter("stop-writes-on-bgsave-error", .boolean, "yes"),
        Parameter("loglevel", .choice(["debug", "verbose", "notice", "warning", "nothing"]), "notice"),
        Parameter("logfile", .text, "", mutable: false),
        Parameter("daemonize", .boolean, "no", mutable: false),
        Parameter("supervised", .choice(["upstart", "systemd", "auto", "no"]), "no", mutable: false),
        Parameter("pidfile", .text, "", mutable: false),
        Parameter("unixsocket", .text, "", mutable: false),
        Parameter("tls-port", .integer(0...65535), "0", mutable: false),
        Parameter("slowlog-log-slower-than", .integer(-1...Int64.max), "10000"),
        Parameter("slowlog-max-len", .integer(0...Int64.max), "128"),
        Parameter("latency-monitor-threshold", .integer(0...Int64.max), "0"),
        Parameter("latency-tracking", .boolean, "yes"),
        Parameter("notify-keyspace-events", .keyspaceEvents, ""),
        Parameter("io-threads", .integer(1...128), "1", mutable: false),
        Parameter("hash-max-listpack-entries", .integer(0...Int64(Int32.max)), "128", aliases: ["hash-max-ziplist-entries"]),
        Parameter("hash-max-listpack-value", .integer(0...Int64(Int32.max)), "64", aliases: ["hash-max-ziplist-value"]),
        Parameter("list-max-listpack-size", .integer(Int64(Int32.min)...Int64(Int32.max)), "-2", aliases: ["list-max-ziplist-size"]),
        Parameter("list-compress-depth", .integer(0...Int64(Int32.max)), "0"),
        Parameter("set-max-intset-entries", .integer(0...Int64(Int32.max)), "512"),
        Parameter("set-max-listpack-entries", .integer(0...Int64(Int32.max)), "128"),
        Parameter("set-max-listpack-value", .integer(0...Int64(Int32.max)), "64"),
        Parameter("zset-max-listpack-entries", .integer(0...Int64(Int32.max)), "128", aliases: ["zset-max-ziplist-entries"]),
        Parameter("zset-max-listpack-value", .integer(0...Int64(Int32.max)), "64", aliases: ["zset-max-ziplist-value"]),
        Parameter("stream-node-max-bytes", .memory, "4096"),
        Parameter("stream-node-max-entries", .integer(0...Int64.max), "100"),
        Parameter("activedefrag", .boolean, "no"),
        Parameter("active-expire-effort", .integer(1...10), "1"),
        Parameter("lazyfree-lazy-eviction", .boolean, "no"),
        Parameter("lazyfree-lazy-expire", .boolean, "no"),
        Parameter("lazyfree-lazy-server-del", .boolean, "no"),
        Parameter("lazyfree-lazy-user-del", .boolean, "no"),
        Parameter("lazyfree-lazy-user-flush", .boolean, "no"),
        Parameter("replica-read-only", .boolean, "yes", aliases: ["slave-read-only"]),
        Parameter("replica-serve-stale-data", .boolean, "yes", aliases: ["slave-serve-stale-data"]),
        Parameter("repl-backlog-size", .memory, "1048576"),
        Parameter("cluster-enabled", .boolean, "no", mutable: false),
        Parameter("busy-reply-threshold", .integer(0...Int64.max), "5000", aliases: ["lua-time-limit"]),
        Parameter("client-output-buffer-limit", .text, "normal 0 0 0 slave 268435456 67108864 60 pubsub 33554432 8388608 60"),
        Parameter("client-query-buffer-limit", .memory, "1073741824"),
        Parameter("proto-max-bulk-len", .memory, "536870912"),
        Parameter("tracking-table-max-keys", .integer(0...Int64.max), "1000000"),
        Parameter("acllog-max-len", .integer(0...Int64(Int32.max)), "128"),
        Parameter("enable-debug-command", .choice(["yes", "no", "local"]), "no", mutable: false),
    ]

    private static let byName: [String: Parameter] = {
        var table: [String: Parameter] = [:]
        for parameter in parameters {
            table[parameter.name] = parameter
            for alias in parameter.aliases { table[alias] = parameter }
        }
        return table
    }()

    /// Values by canonical name.
    var values: [String: String] = Dictionary(uniqueKeysWithValues: parameters.map { ($0.name, $0.defaultValue) })

    /// A numeric parameter's value.
    func integer(_ name: String) -> Int64? { values[name].flatMap { Int64($0) } }

    var encodingLimits: RedisSampleEncodingLimits {
        RedisSampleEncodingLimits(
            hashListpackEntries: Int(integer("hash-max-listpack-entries") ?? 128),
            hashListpackValue: Int(integer("hash-max-listpack-value") ?? 64),
            setIntsetEntries: Int(integer("set-max-intset-entries") ?? 512),
            setListpackEntries: Int(integer("set-max-listpack-entries") ?? 128),
            setListpackValue: Int(integer("set-max-listpack-value") ?? 64),
            zsetListpackEntries: Int(integer("zset-max-listpack-entries") ?? 128),
            zsetListpackValue: Int(integer("zset-max-listpack-value") ?? 64),
            listListpackSize: Int(integer("list-max-listpack-size") ?? -2)
        )
    }

    /// `CONFIG GET`: name, value pairs for every parameter (or alias) a pattern matches, each once.
    func matching(_ patterns: [Data]) -> [(String, String)] {
        var result: [(String, String)] = []
        var seen: Set<String> = []
        for parameter in Self.parameters {
            for name in [parameter.name] + parameter.aliases where !seen.contains(name) {
                if patterns.contains(where: { RedisSampleText.matches($0, Data(name.utf8), ignoringCase: true) }) {
                    seen.insert(name)
                    result.append((name, values[parameter.name] ?? ""))
                }
            }
        }
        return result
    }

    /// `CONFIG SET` with several pairs: all are checked before any is applied. Returns the error message when one is
    /// refused.
    mutating func set(_ pairs: [(Data, Data)]) -> String? {
        var updates: [(String, String)] = []
        var seen: Set<String> = []
        for (rawName, rawValue) in pairs {
            let typed = RedisSampleText.string(rawName)
            let name = typed.lowercased()
            guard let parameter = Self.byName[name] else {
                return "ERR Unknown option or number of arguments for CONFIG SET - '\(typed)'"
            }
            func failure(_ reason: String) -> String { "ERR CONFIG SET failed (possibly related to argument '\(typed)') - \(reason)" }
            guard seen.insert(parameter.name).inserted else { return failure("duplicate parameter") }
            guard parameter.isMutable else { return failure("can't set immutable config") }
            let value = RedisSampleText.string(rawValue)
            switch Self.validate(value, parameter.kind) {
            case .success(let normalized): updates.append((parameter.name, normalized))
            case .failure(let reason): return failure(reason.message)
            }
        }
        for (name, value) in updates { values[name] = value }
        return nil
    }

    struct Reason: Error {
        let message: String
    }

    /// A memory value as CONFIG reads one: bytes, or a number with k, kb, m, mb, g or gb.
    static func memory(_ text: String) -> Int64? {
        let lowered = text.lowercased()
        let units: [(String, Int64)] = [("gb", 1 << 30), ("mb", 1 << 20), ("kb", 1 << 10), ("g", 1_000_000_000), ("m", 1_000_000), ("k", 1000), ("b", 1)]
        for (suffix, multiplier) in units where lowered.hasSuffix(suffix) {
            guard let number = Int64(lowered.dropLast(suffix.count)), number >= 0 else { return nil }
            return number.multipliedReportingOverflow(by: multiplier).overflow ? nil : number * multiplier
        }
        guard let number = Int64(lowered), number >= 0 else { return nil }
        return number
    }

    /// Checks a new value and writes it as CONFIG GET will show it, or gives Redis's reason for refusing it.
    private static func validate(_ value: String, _ kind: Kind) -> Result<String, Reason> {
        switch kind {
        case .boolean:
            switch value.lowercased() {
            case "yes": return .success("yes")
            case "no": return .success("no")
            default: return .failure(Reason(message: "argument must be 'yes' or 'no'"))
            }
        case .integer(let range):
            guard let number = RedisSampleNumbers.integer(Data(value.utf8)) else {
                return .failure(Reason(message: "argument couldn't be parsed into an integer"))
            }
            guard range.contains(number) else {
                return .failure(Reason(message: "argument must be between \(range.lowerBound) and \(range.upperBound) inclusive"))
            }
            return .success(String(number))
        case .memory:
            guard let bytes = memory(value) else { return .failure(Reason(message: "argument must be a memory value")) }
            return .success(String(bytes))
        case .choice(let options):
            guard options.contains(value.lowercased()) else {
                return .failure(Reason(message: "argument(s) must be one of the following: " + options.joined(separator: ", ")))
            }
            return .success(value.lowercased())
        case .save:
            let parts = value.split(separator: " ")
            guard parts.count % 2 == 0, parts.allSatisfy({ Int64($0).map { $0 >= 0 } ?? false }) else {
                return .failure(Reason(message: "Invalid save parameters"))
            }
            return .success(parts.joined(separator: " "))
        case .keyspaceEvents:
            let allowed = "Ag$lshzxeKEtmdnocaSTIV"
            guard value.allSatisfy({ allowed.contains($0) }) else {
                return .failure(Reason(message: "Invalid event class character. Use '\(allowed)'."))
            }
            let all = "g$lshzxetd"
            var flags = Set(value)
            if flags.contains("A") { flags.formUnion(all) }
            var result = all.allSatisfy({ flags.contains($0) }) ? "A" : String(all.filter { flags.contains($0) })
            if flags.contains("K") { result += "K" }
            if flags.contains("E") { result += "E" }
            result += "mnocSTIV".filter { flags.contains($0) }
            if !flags.contains("K") && !flags.contains("E") { result = "" }
            return .success(result)
        case .text:
            return .success(value)
        }
    }
}

/// The made-up time each command "takes", in microseconds: a base cost per command, a cost per element it touches,
/// and a little variation from its arguments, the same on every run. The slow log, `INFO commandstats` and the CPU
/// counters use it.
enum RedisSampleCost {
    /// How long a command "took".
    static func microseconds(for name: String, arguments: [Data], reply: RedisValue, server: RedisSampleServer) -> Int64 {
        var variation: UInt64 = 0xA5
        for argument in arguments.prefix(4) { variation = variation &* 31 &+ RedisSampleHashIndex.hash(argument) }
        let jitter = Int64(variation % 7)
        let base: Int64
        switch name {
        case "keys": base = 40 + Int64(server.state.databases.reduce(0) { $0 + $1.count }) / 3
        case "flushall", "flushdb": base = 120 + Int64(server.state.databases.reduce(0) { $0 + $1.count }) / 8
        case "info": base = 38
        case "client|list", "command", "command|docs", "command|info": base = 25
        case "scan", "hscan", "sscan", "zscan": base = 4 + Int64(elements(in: reply)) / 2
        case "hgetall", "smembers", "lrange", "zrange", "zrevrange", "zrangebyscore", "xrange", "xrevrange", "hkeys", "hvals", "mget",
             "json.get", "xreadgroup", "xread", "xinfo|stream":
            base = 3 + Int64(elements(in: reply)) / 3
        case "del", "unlink", "exists", "mset", "msetnx", "sadd", "hset", "rpush", "lpush", "zadd", "xadd", "srem", "hdel", "zrem":
            base = 2 + Int64(arguments.count) / 4
        case "memory|usage": base = 6
        case "sinter", "sunion", "sdiff": base = 8 + Int64(elements(in: reply))
        default: base = 1
        }
        return base + jitter
    }

    /// Roughly how many values a reply holds.
    private static func elements(in reply: RedisValue) -> Int {
        switch reply {
        case .array(let values), .set(let values): values.reduce(values.count) { $0 + (($1.elements?.count) ?? 0) }
        case .map(let pairs): pairs.count * 2
        default: 1
        }
    }
}
