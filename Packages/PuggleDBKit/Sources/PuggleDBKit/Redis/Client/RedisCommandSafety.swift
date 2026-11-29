import Foundation

/// Which Redis commands change something, for read-only connections (which refuse them before anything is sent) and
/// for the app, which turns off the actions a read-only connection can't take.
///
/// A command writes when:
/// - it's one PuggleDB always counts as a change: scripting that may write (`EVAL`, `EVALSHA`, `FCALL`,
///   `SCRIPT LOAD`, `FLUSH` and `KILL`, `FUNCTION LOAD`, `DELETE`, `FLUSH`, `RESTORE` and `KILL`), `CONFIG SET`,
///   `REWRITE` and `RESETSTAT`, `SLOWLOG RESET`, ACL changes (`ACL SETUSER`, `DELUSER`, `LOAD`, `SAVE`, `LOG RESET`),
///   `FLUSHALL`, `FLUSHDB`, `SWAPDB`, `MOVE`, `MIGRATE`, `RESTORE`, `DEBUG`, `SHUTDOWN`, `FAILOVER`, `REPLICAOF`,
///   `SLAVEOF`, cluster changes (`CLUSTER ADDSLOTS`, `FAILOVER`, `FORGET`, `MEET`, `RESET`, `SETSLOT`…), sentinel
///   changes (`SENTINEL SET`, `MONITOR`, `REMOVE`, `FAILOVER`…), `MODULE LOAD`, `LOADEX` and `UNLOAD`, `SAVE`, `BGSAVE`,
///   `BGREWRITEAOF`, `CLIENT KILL`, `PAUSE`, `UNPAUSE` and `UNBLOCK`, `LATENCY RESET` and `MEMORY PURGE`;
/// - or the server flags it `write` (`COMMAND INFO`), when the server was asked;
/// - or, when it wasn't (or refused to say), it's in PuggleDB's own list of the commands that write, Redis's own and
///   the modules' (`JSON.SET`, `TS.ADD`, `FT.CREATE`, `BF.ADD`, `VADD`…).
///
/// `SORT`, `GEORADIUS` and `GEORADIUSBYMEMBER` write only with `STORE` or `STOREDIST`. Reads are allowed, and so are
/// `EVAL_RO`, `EVALSHA_RO` and `FCALL_RO`, `PUBLISH` and `SPUBLISH`, the subscriptions and `MONITOR`. A pipeline (or
/// a `MULTI` block) is refused whole when any command in it writes.
public enum RedisCommandSafety {
    /// Whether `command` changes data or the server, as far as PuggleDB knows without asking the server.
    public static func isWrite(_ command: RedisCommand) -> Bool {
        isWrite(command, serverFlags: nil)
    }

    /// Whether `command` writes, given the flags the server reported for it (`COMMAND INFO`: "write", "readonly"…), or
    /// PuggleDB's own list when they're nil.
    public static func isWrite(_ command: RedisCommand, serverFlags: Set<String>?) -> Bool {
        if let verdict = verdict(command) { return verdict }
        if let serverFlags { return serverFlags.contains("write") }
        return writes.contains(command.name)
    }

    /// The error a read-only connection refuses `command` with, or nil when it may run.
    public static func refusal(for command: RedisCommand) -> DatabaseError? {
        isWrite(command) ? .readOnly : nil
    }

    /// The error a read-only connection refuses a pipeline with (when any command in it writes), or nil.
    public static func refusal(for commands: [RedisCommand]) -> DatabaseError? {
        commands.contains(where: isWrite) ? .readOnly : nil
    }

    /// Whether `command` only reads, by PuggleDB's own list, so it may be sent again on a fresh connection when its
    /// connection was lost before the reply came. Writes, blocking commands, scripts and transactions are never sent
    /// twice.
    public static func isRetryableRead(_ command: RedisCommand) -> Bool {
        let name = command.name
        if let subcommands = readSubcommands[name] {
            return RedisClientRules.subcommand(command).map(subcommands.contains) ?? false
        }
        return reads.contains(name)
    }

    // MARK: Rules

    /// What PuggleDB decides on its own, whatever the server says: true for a change, false for something allowed,
    /// nil to go by the server's flags or the list.
    static func verdict(_ command: RedisCommand) -> Bool? {
        let name = command.name
        switch name {
        case "EVAL_RO", "EVALSHA_RO", "FCALL_RO", "PUBLISH", "SPUBLISH", "MONITOR",
             "SUBSCRIBE", "PSUBSCRIBE", "SSUBSCRIBE", "UNSUBSCRIBE", "PUNSUBSCRIBE", "SUNSUBSCRIBE":
            return false
        case "EVAL", "EVALSHA", "FCALL", "FLUSHALL", "FLUSHDB", "SWAPDB", "MOVE", "MIGRATE", "RESTORE", "RESTORE-ASKING",
             "DEBUG", "SHUTDOWN", "FAILOVER", "REPLICAOF", "SLAVEOF", "SAVE", "BGSAVE", "BGREWRITEAOF":
            return true
        case "SORT", "GEORADIUS", "GEORADIUSBYMEMBER":
            return command.arguments.dropFirst(2).contains { argument in
                let word = String(decoding: argument, as: UTF8.self).uppercased()
                return word == "STORE" || word == "STOREDIST"
            }
        default:
            break
        }
        guard let changing = changingSubcommands[name] else { return nil }
        let subcommand = RedisClientRules.subcommand(command)
        if name == "ACL", subcommand == "LOG" {
            return RedisClientRules.argument(command, 2)?.uppercased() == "RESET"
        }
        if let subcommand, changing.contains(subcommand) { return true }
        return nil
    }

    /// Container commands whose subcommands change something.
    static let changingSubcommands: [String: Set<String>] = [
        "SCRIPT": ["LOAD", "FLUSH", "KILL"],
        "FUNCTION": ["LOAD", "DELETE", "FLUSH", "RESTORE", "KILL"],
        "CONFIG": ["SET", "REWRITE", "RESETSTAT"],
        "SLOWLOG": ["RESET"],
        "ACL": ["SETUSER", "DELUSER", "LOAD", "SAVE"],
        "CLUSTER": [
            "ADDSLOTS", "ADDSLOTSRANGE", "BUMPEPOCH", "DELSLOTS", "DELSLOTSRANGE", "FAILOVER", "FLUSHSLOTS", "FORGET", "MEET",
            "REPLICATE", "RESET", "SAVECONFIG", "SET-CONFIG-EPOCH", "SETSLOT", "MIGRATION",
        ],
        "SENTINEL": ["SET", "MONITOR", "REMOVE", "FAILOVER", "RESET", "FLUSHCONFIG", "CONFIG", "SIMULATE-FAILURE"],
        "MODULE": ["LOAD", "LOADEX", "UNLOAD"],
        "CLIENT": ["KILL", "PAUSE", "UNPAUSE", "UNBLOCK"],
        "LATENCY": ["RESET"],
        "MEMORY": ["PURGE"],
        "XGROUP": ["CREATE", "CREATECONSUMER", "DELCONSUMER", "DESTROY", "SETID"],
    ]

    /// Redis's own commands and the modules' that change data, for servers that won't say (`COMMAND INFO` refused).
    static let writes: Set<String> = [
        // Keys and strings
        "APPEND", "COPY", "DECR", "DECRBY", "DEL", "DELEX", "EXPIRE", "EXPIREAT", "GETDEL", "GETEX", "GETSET", "INCR", "INCRBY",
        "INCRBYFLOAT", "MSET", "MSETNX", "MSETEX", "PERSIST", "PEXPIRE", "PEXPIREAT", "PSETEX", "RENAME", "RENAMENX", "SET",
        "SETEX", "SETNX", "SETRANGE", "UNLINK", "SETBIT", "BITFIELD", "BITOP", "PFADD", "PFMERGE", "PFDEBUG",
        // Hashes
        "HDEL", "HGETDEL", "HGETEX", "HINCRBY", "HINCRBYFLOAT", "HMSET", "HSET", "HSETEX", "HSETNX", "HEXPIRE", "HEXPIREAT",
        "HPEXPIRE", "HPEXPIREAT", "HPERSIST",
        // Lists
        "BLMOVE", "BLMPOP", "BLPOP", "BRPOP", "BRPOPLPUSH", "LINSERT", "LMOVE", "LMPOP", "LPOP", "LPUSH", "LPUSHX", "LREM", "LSET",
        "LTRIM", "RPOP", "RPOPLPUSH", "RPUSH", "RPUSHX",
        // Sets
        "SADD", "SDIFFSTORE", "SINTERSTORE", "SMOVE", "SPOP", "SREM", "SUNIONSTORE",
        // Sorted sets and geo
        "BZMPOP", "BZPOPMAX", "BZPOPMIN", "ZADD", "ZDIFFSTORE", "ZINCRBY", "ZINTERSTORE", "ZMPOP", "ZPOPMAX", "ZPOPMIN",
        "ZRANGESTORE", "ZREM", "ZREMRANGEBYLEX", "ZREMRANGEBYRANK", "ZREMRANGEBYSCORE", "ZUNIONSTORE", "GEOADD", "GEOSEARCHSTORE",
        // Streams
        "XACK", "XACKDEL", "XADD", "XAUTOCLAIM", "XCLAIM", "XDEL", "XDELEX", "XREADGROUP", "XSETID", "XTRIM", "XGROUP",
        // JSON
        "JSON.SET", "JSON.MSET", "JSON.MERGE", "JSON.DEL", "JSON.FORGET", "JSON.CLEAR", "JSON.TOGGLE", "JSON.NUMINCRBY",
        "JSON.NUMMULTBY", "JSON.NUMPOWBY", "JSON.STRAPPEND", "JSON.ARRAPPEND", "JSON.ARRINSERT", "JSON.ARRPOP", "JSON.ARRTRIM",
        // Time series
        "TS.CREATE", "TS.ALTER", "TS.ADD", "TS.MADD", "TS.INCRBY", "TS.DECRBY", "TS.DEL", "TS.CREATERULE", "TS.DELETERULE",
        // Search
        "FT.CREATE", "FT.ALTER", "FT.DROPINDEX", "FT.DROP", "FT._DROPINDEXIFX", "FT._DROPIFX", "FT._CREATEIFNX", "FT._ALTERIFNX",
        "FT.ALIASADD", "FT.ALIASUPDATE", "FT.ALIASDEL", "FT._ALIASADDIFNX", "FT._ALIASDELIFX", "FT.SYNUPDATE", "FT.DICTADD",
        "FT.DICTDEL", "FT.SUGADD", "FT.SUGDEL", "FT.ADD", "FT.DEL",
        // Probabilistic
        "BF.ADD", "BF.MADD", "BF.INSERT", "BF.RESERVE", "BF.LOADCHUNK", "CF.ADD", "CF.ADDNX", "CF.INSERT", "CF.INSERTNX", "CF.DEL",
        "CF.RESERVE", "CF.LOADCHUNK", "CMS.INITBYDIM", "CMS.INITBYPROB", "CMS.INCRBY", "CMS.MERGE", "TOPK.RESERVE", "TOPK.ADD",
        "TOPK.INCRBY", "TDIGEST.CREATE", "TDIGEST.ADD", "TDIGEST.MERGE", "TDIGEST.RESET",
        // Vector sets and graphs
        "VADD", "VREM", "VSETATTR", "GRAPH.QUERY", "GRAPH.DELETE", "GRAPH.COPY", "GRAPH.BULK", "GRAPH.RESTORE",
    ]

    /// Commands that only read, which may be sent again after a lost connection.
    static let reads: Set<String> = [
        // Server and connection
        "PING", "ECHO", "TIME", "INFO", "DBSIZE", "LASTSAVE", "ROLE", "LOLWUT", "COMMAND",
        // Keys
        "EXISTS", "TYPE", "TTL", "PTTL", "EXPIRETIME", "PEXPIRETIME", "SCAN", "KEYS", "RANDOMKEY", "DUMP", "TOUCH",
        // Strings and bits
        "GET", "MGET", "GETRANGE", "SUBSTR", "STRLEN", "GETBIT", "BITCOUNT", "BITPOS", "BITFIELD_RO", "LCS", "PFCOUNT",
        // Hashes
        "HGET", "HMGET", "HGETALL", "HKEYS", "HVALS", "HLEN", "HEXISTS", "HSTRLEN", "HSCAN", "HRANDFIELD", "HTTL", "HPTTL",
        "HEXPIRETIME", "HPEXPIRETIME",
        // Lists
        "LRANGE", "LLEN", "LINDEX", "LPOS",
        // Sets
        "SMEMBERS", "SCARD", "SISMEMBER", "SMISMEMBER", "SSCAN", "SRANDMEMBER", "SINTER", "SUNION", "SDIFF", "SINTERCARD",
        // Sorted sets and geo
        "ZRANGE", "ZRANGEBYSCORE", "ZRANGEBYLEX", "ZREVRANGE", "ZREVRANGEBYSCORE", "ZREVRANGEBYLEX", "ZSCORE", "ZMSCORE", "ZCARD",
        "ZCOUNT", "ZLEXCOUNT", "ZRANK", "ZREVRANK", "ZSCAN", "ZRANDMEMBER", "ZINTER", "ZUNION", "ZDIFF", "ZINTERCARD", "GEOPOS",
        "GEODIST", "GEOHASH", "GEOSEARCH", "GEORADIUS_RO", "GEORADIUSBYMEMBER_RO", "SORT_RO",
        // Streams
        "XRANGE", "XREVRANGE", "XLEN", "XPENDING",
        // JSON
        "JSON.GET", "JSON.MGET", "JSON.TYPE", "JSON.STRLEN", "JSON.ARRLEN", "JSON.ARRINDEX", "JSON.OBJKEYS", "JSON.OBJLEN",
        "JSON.RESP", "JSON.DEBUG",
        // Time series
        "TS.GET", "TS.MGET", "TS.RANGE", "TS.REVRANGE", "TS.MRANGE", "TS.MREVRANGE", "TS.INFO", "TS.QUERYINDEX",
        // Search
        "FT.SEARCH", "FT.AGGREGATE", "FT.INFO", "FT._LIST", "FT.EXPLAIN", "FT.EXPLAINCLI", "FT.PROFILE", "FT.SPELLCHECK",
        "FT.SUGGET", "FT.SUGLEN", "FT.SYNDUMP", "FT.TAGVALS", "FT.DICTDUMP",
        // Probabilistic
        "BF.EXISTS", "BF.MEXISTS", "BF.INFO", "BF.CARD", "BF.SCANDUMP", "CF.EXISTS", "CF.MEXISTS", "CF.COUNT", "CF.INFO",
        "CF.SCANDUMP", "CMS.QUERY", "CMS.INFO", "TOPK.QUERY", "TOPK.COUNT", "TOPK.LIST", "TOPK.INFO", "TDIGEST.QUANTILE",
        "TDIGEST.CDF", "TDIGEST.MIN", "TDIGEST.MAX", "TDIGEST.INFO", "TDIGEST.RANK", "TDIGEST.REVRANK", "TDIGEST.BYRANK",
        "TDIGEST.BYREVRANK", "TDIGEST.TRIMMED_MEAN",
        // Vector sets and graphs
        "VSIM", "VCARD", "VDIM", "VEMB", "VGETATTR", "VINFO", "VLINKS", "VRANDMEMBER", "VISMEMBER", "GRAPH.RO_QUERY", "GRAPH.LIST",
        "GRAPH.EXPLAIN",
    ]

    /// Container commands, and those of their subcommands that only read.
    static let readSubcommands: [String: Set<String>] = [
        "CONFIG": ["GET"],
        "CLIENT": ["LIST", "INFO", "GETNAME", "ID"],
        "SLOWLOG": ["GET", "LEN"],
        "ACL": ["WHOAMI", "LIST", "USERS", "CAT", "GETUSER", "DRYRUN"],
        "LATENCY": ["LATEST", "HISTORY", "DOCTOR", "HISTOGRAM", "GRAPH"],
        "MEMORY": ["USAGE", "STATS", "DOCTOR", "MALLOC-STATS"],
        "MODULE": ["LIST"],
        "FUNCTION": ["LIST", "DUMP", "STATS"],
        "SCRIPT": ["EXISTS"],
        "OBJECT": ["ENCODING", "FREQ", "IDLETIME", "REFCOUNT"],
        "XINFO": ["STREAM", "GROUPS", "CONSUMERS"],
        "CLUSTER": ["INFO", "NODES", "SLOTS", "SHARDS", "MYID", "MYSHARDID", "KEYSLOT", "COUNTKEYSINSLOT", "GETKEYSINSLOT", "LINKS"],
        "PUBSUB": ["CHANNELS", "NUMSUB", "NUMPAT", "SHARDCHANNELS", "SHARDNUMSUB"],
        "FT.CONFIG": ["GET"],
    ]
}

/// A session's read-only check, shared with its own connections: commands are judged by `RedisCommandSafety`, with
/// the flags the server reports for each (`COMMAND INFO`, asked once per command and kept for the session in its
/// command table) where its own rules don't decide.
final class RedisClientCommandGuard: Sendable {
    /// Whether the session is read-only; when it isn't, every command passes.
    let isReadOnly: Bool
    /// What the server said about its commands.
    let table: RedisClientCommandTable

    /// A check for a session that is read-only, or not, asking the server through `table`.
    init(isReadOnly: Bool, table: RedisClientCommandTable = RedisClientCommandTable()) {
        self.isReadOnly = isReadOnly
        self.table = table
    }

    /// Throws `DatabaseError.readOnly` when the connection is read-only and any of `commands` writes.
    func check(_ commands: [RedisCommand]) async throws {
        guard isReadOnly else { return }
        var undecided: [RedisCommand] = []
        for command in commands {
            switch RedisCommandSafety.verdict(command) {
            case true?: throw DatabaseError.readOnly
            case false?: continue
            case nil: undecided.append(command)
            }
        }
        guard !undecided.isEmpty else { return }
        let info = try await table.info(for: undecided)
        for command in undecided where RedisCommandSafety.isWrite(command, serverFlags: info[RedisClientCommandTable.lookup(command)]?.flags) {
            throw DatabaseError.readOnly
        }
    }

    /// Whether the server said `command` only reads (`readonly` without `write`), when it was asked.
    func isKnownRead(_ command: RedisCommand) -> Bool {
        guard let flags = table.knownInfo(command)?.flags else { return false }
        return flags.contains("readonly") && !flags.contains("write")
    }
}
