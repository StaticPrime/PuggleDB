import Foundation

// MARK: Command traits

/// What the Workbench and the CLI need to know about a command before sending it: its full name (`CLIENT LIST`),
/// whether it can run in a result card at all, whether it blocks and for how long, whether it’s dangerous enough to
/// confirm on a production connection, whether it’s about the whole server (so a cluster can run it on every
/// primary), and whether its reply is a report best shown as lines.
///
/// Read-only connections are the client’s business (it refuses commands that write); these traits don’t repeat that.
public enum RedisCommandTraits {
    // MARK: Names

    /// Commands whose first argument names a subcommand (`CLIENT LIST`, `CONFIG GET`), for when there’s no catalog
    /// to ask.
    public static let containerCommands: Set<String> = [
        "ACL", "BACKUP", "BLESS", "CLIENT", "CLUSTER", "COMMAND", "CONFIG", "DEBUG", "FT.CONFIG", "FT.CURSOR", "FUNCTION",
        "HIMPORT", "HOTKEYS", "LATENCY", "MEMORY", "MODULE", "OBJECT", "PUBSUB", "SCRIPT", "SLOWLOG", "XGROUP", "XINFO",
    ]

    /// A command’s full name in capitals: `CLIENT LIST` for a container command with a subcommand, else its name
    /// (`SET`). The catalog, when given, says which commands are containers.
    public static func name(of command: RedisCommand, catalog: RedisCommandCatalog? = nil) -> String {
        let name = command.name
        guard command.arguments.count > 1 else { return name }
        let isContainer = catalog.flatMap { $0.doc(named: name).map { !$0.subcommands.isEmpty } } ?? containerCommands.contains(name)
        guard isContainer else { return name }
        return name + " " + String(decoding: command.arguments[1], as: UTF8.self).uppercased()
    }

    // MARK: Refusals

    /// Why a command isn’t sent from a result card or the CLI.
    public struct Refusal: Hashable, Sendable {
        public enum Reason: String, Hashable, Sendable {
            /// MONITOR: the Profiler shows the server’s commands as they run.
            case useProfiler
            /// SUBSCRIBE and its kin: Pub/Sub subscribes and shows messages.
            case usePubSub
            /// SYNC, PSYNC, REPLCONF: replicas use them to copy the server’s data.
            case replication
            /// SCRIPT DEBUG: Lua’s interactive debugger needs a terminal of its own.
            case scriptDebugger
            /// Commands that would undo the connection’s own settings or close it (HELLO with another protocol, RESET,
            /// QUIT), or stop the server answering (CLIENT REPLY OFF or SKIP).
            case connectionState
        }

        public var reason: Reason
        /// What happened and what to do instead, as sentences.
        public var message: String
    }

    /// Why the Workbench or the CLI won’t send a command, or nil when it can. `protocolVersion` is the connection’s,
    /// so `HELLO` that asks for the same protocol is allowed.
    public static func refusal(for command: RedisCommand, protocolVersion: RedisProtocolVersion? = nil) -> Refusal? {
        let name = command.name
        switch name {
        case "MONITOR":
            return Refusal(reason: .useProfiler, message: "MONITOR streams every command the server runs, which a result can’t show. Use the Profiler to watch them.")
        case "SUBSCRIBE", "PSUBSCRIBE", "SSUBSCRIBE", "UNSUBSCRIBE", "PUNSUBSCRIBE", "SUNSUBSCRIBE":
            return Refusal(reason: .usePubSub, message: "\(name) turns the connection over to channel messages, which a result can’t show. Use Pub/Sub to subscribe and see messages as they arrive.")
        case "SYNC", "PSYNC", "REPLCONF":
            return Refusal(reason: .replication, message: "\(name) is how replicas copy the server’s data, so PuggleDB doesn’t send it.")
        case "RESET":
            return Refusal(reason: .connectionState, message: "RESET would undo the connection’s own settings, such as its protocol and name, so PuggleDB doesn’t send it. Use SELECT, DISCARD or UNWATCH for the part you need.")
        case "QUIT":
            return Refusal(reason: .connectionState, message: "QUIT would close the connection, which PuggleDB does itself when you’re done.")
        case "HELLO":
            guard command.arguments.count > 1 else { return nil }
            let version = String(decoding: command.arguments[1], as: UTF8.self)
            if let protocolVersion, version == String(protocolVersion.rawValue) { return nil }
            return Refusal(reason: .connectionState, message: "HELLO \(version) would switch the connection to another protocol; PuggleDB chooses the protocol when it connects. Change it in the connection’s settings.")
        default:
            break
        }
        let full = Self.name(of: command)
        switch full {
        case "SCRIPT DEBUG":
            return Refusal(reason: .scriptDebugger, message: "SCRIPT DEBUG starts Lua’s interactive debugger, which needs a terminal of its own, so PuggleDB doesn’t send it.")
        case "CLIENT REPLY":
            let mode = command.arguments.count > 2 ? String(decoding: command.arguments[2], as: UTF8.self).uppercased() : ""
            guard mode == "OFF" || mode == "SKIP" else { return nil }
            return Refusal(reason: .connectionState, message: "CLIENT REPLY \(mode) stops the server answering, which would leave PuggleDB waiting, so it isn’t sent.")
        default:
            return nil
        }
    }

    // MARK: Blocking commands

    /// How long a command may wait on the server before it answers.
    public enum BlockingWait: Hashable, Sendable {
        /// Until its timeout passes.
        case seconds(Double)
        /// Until something arrives (a timeout of 0).
        case forever
    }

    /// Commands that wait for data or replicas before they answer.
    public static let blockingCommands: Set<String> = [
        "BLPOP", "BRPOP", "BRPOPLPUSH", "BLMOVE", "BLMPOP", "BZPOPMIN", "BZPOPMAX", "BZMPOP", "XREAD", "XREADGROUP", "WAIT",
        "WAITAOF",
    ]

    /// How long a command blocks, or nil when it answers at once: list and sorted-set pops by their timeout argument,
    /// XREAD and XREADGROUP only with BLOCK, WAIT and WAITAOF by their timeout, and DEBUG SLEEP by its seconds.
    /// A blocking command whose timeout can’t be read waits forever.
    public static func blockingWait(_ command: RedisCommand) -> BlockingWait? {
        let arguments = command.arguments.map { String(decoding: $0, as: UTF8.self) }
        func seconds(_ text: String?, scale: Double = 1) -> BlockingWait {
            guard let text, let value = Double(text), value.isFinite, value > 0 else { return .forever }
            return .seconds(value * scale)
        }
        switch command.name {
        case "BLPOP", "BRPOP", "BRPOPLPUSH", "BLMOVE", "BZPOPMIN", "BZPOPMAX":
            return seconds(arguments.count > 2 ? arguments.last : nil)
        case "BLMPOP", "BZMPOP":
            return seconds(arguments.count > 1 ? arguments[1] : nil)
        case "XREAD", "XREADGROUP":
            guard let block = arguments.firstIndex(where: { $0.uppercased() == "BLOCK" }) else { return nil }
            return seconds(block + 1 < arguments.count ? arguments[block + 1] : nil, scale: 0.001)
        case "WAIT":
            return seconds(arguments.count > 2 ? arguments[2] : nil, scale: 0.001)
        case "WAITAOF":
            return seconds(arguments.count > 3 ? arguments[3] : nil, scale: 0.001)
        case "DEBUG":
            guard arguments.count > 2, arguments[1].uppercased() == "SLEEP" else { return nil }
            return seconds(arguments[2])
        default:
            return nil
        }
    }

    // MARK: Dangerous commands

    /// Commands to confirm on a production connection when the server can’t list its own (`ACL CAT dangerous`
    /// needs Redis 6.0): ones that delete data, stop or reconfigure the server, or slow it down for everyone.
    /// Container commands stand for all their subcommands.
    public static let builtInDangerousCommands: Set<String> = [
        "ACL", "BGREWRITEAOF", "BGSAVE", "CLIENT KILL", "CLIENT PAUSE", "CLUSTER", "CONFIG", "DEBUG", "FAILOVER", "FLUSHALL",
        "FLUSHDB", "FUNCTION FLUSH", "KEYS", "LATENCY RESET", "MIGRATE", "MODULE", "MONITOR", "PFDEBUG", "PFSELFTEST",
        "PSYNC", "REPLCONF", "REPLICAOF", "RESTORE", "SAVE", "SCRIPT FLUSH", "SHUTDOWN", "SLAVEOF", "SLOWLOG RESET",
        "SWAPDB", "SYNC",
    ]

    /// The commands this server calls dangerous: `ACL CAT dangerous` on Redis 6.0 and later (subcommands written
    /// `CLIENT LIST`), else, or when that’s refused, `builtInDangerousCommands`.
    public static func dangerousCommands(using runner: any RedisCommandRunner, server: RedisServerInfo) async -> Set<String> {
        guard server.version >= RedisVersion(6) else { return builtInDangerousCommands }
        guard let reply = try? await runner.send(RedisCommand("ACL", "CAT", "dangerous")), let names = reply.elements else {
            return builtInDangerousCommands
        }
        return Set(names.compactMap { $0.string.map { $0.replacingOccurrences(of: "|", with: " ").uppercased() } })
    }

    /// Whether a command is in a dangerous set: by its full name, or by its container’s name.
    public static func isDangerous(_ command: RedisCommand, in dangerous: Set<String>) -> Bool {
        let full = name(of: command)
        return dangerous.contains(full) || dangerous.contains(command.name)
    }

    /// The dangerous commands among some, each full name once, in order: what a confirmation lists.
    public static func dangerousCommands(in commands: [RedisCommand], dangerous: Set<String>) -> [String] {
        var seen: Set<String> = []
        var found: [String] = []
        for command in commands where isDangerous(command, in: dangerous) {
            let full = name(of: command)
            if seen.insert(full).inserted { found.append(full) }
        }
        return found
    }

    // MARK: Whole-server commands

    /// Commands about one server rather than one key, which a cluster can run on every primary: keyspace reports and
    /// scans, flushes, configuration, logs, memory and latency reports, the client list, saving, and Search’s index list.
    public static let serverWideCommands: Set<String> = [
        "BGREWRITEAOF", "BGSAVE", "CLIENT LIST", "CONFIG GET", "CONFIG RESETSTAT", "CONFIG REWRITE", "CONFIG SET", "DBSIZE",
        "FLUSHALL", "FLUSHDB", "FT._LIST", "FUNCTION DELETE", "FUNCTION DUMP", "FUNCTION FLUSH", "FUNCTION LIST", "FUNCTION LOAD",
        "FUNCTION RESTORE", "FUNCTION STATS", "INFO", "KEYS", "LASTSAVE", "LATENCY DOCTOR", "LATENCY GRAPH", "LATENCY HISTOGRAM",
        "LATENCY HISTORY", "LATENCY LATEST", "LATENCY RESET", "MEMORY DOCTOR", "MEMORY MALLOC-STATS", "MEMORY PURGE",
        "MEMORY STATS", "PING", "RANDOMKEY", "ROLE", "SAVE", "SCAN", "SCRIPT EXISTS", "SCRIPT FLUSH", "SCRIPT KILL", "SCRIPT LOAD",
        "SLOWLOG GET", "SLOWLOG LEN", "SLOWLOG RESET", "TIME",
    ]

    /// Whether a command is about the whole server: in `serverWideCommands`, or, with a catalog from Redis 7 or later,
    /// one the server says goes to every shard or node (its `request_policy` tip).
    public static func runsOnEveryPrimary(_ command: RedisCommand, catalog: RedisCommandCatalog? = nil) -> Bool {
        let full = name(of: command, catalog: catalog)
        if serverWideCommands.contains(full) { return true }
        guard let doc = catalog?.doc(named: full) else { return false }
        return doc.tips.contains { $0 == "request_policy:all_shards" || $0 == "request_policy:all_nodes" }
    }

    // MARK: Reports

    /// Commands whose reply is a report to read as lines rather than a quoted string.
    public static let plainTextCommands: Set<String> = [
        "CLIENT INFO", "CLIENT LIST", "CLUSTER INFO", "CLUSTER NODES", "DEBUG HSTATS", "DEBUG HSTATS-KEY", "FT.EXPLAIN", "INFO",
        "LATENCY DOCTOR", "LATENCY GRAPH", "LOLWUT", "MEMORY DOCTOR", "MEMORY MALLOC-STATS", "PROXY INFO",
    ]

    /// Whether a command’s string reply reads best as lines.
    public static func prefersPlainText(_ command: RedisCommand) -> Bool {
        plainTextCommands.contains(command.name) || plainTextCommands.contains(name(of: command))
    }

    // MARK: Transactions

    /// Whether a command starts a transaction (`MULTI`), ends one (`EXEC`, `DISCARD`), or neither.
    public static func transactionChange(_ command: RedisCommand) -> Bool? {
        switch command.name {
        case "MULTI": true
        case "EXEC", "DISCARD": false
        default: nil
        }
    }

    // MARK: Explain and Profile

    /// `FT.EXPLAIN` for an `FT.SEARCH` or `FT.AGGREGATE`: the index and query as they were (quoted index names stay
    /// whole), plus the `PARAMS` and `DIALECT` the query needs.
    public static func explainCommand(for command: RedisCommand) -> RedisCommand? {
        guard ["FT.SEARCH", "FT.AGGREGATE"].contains(command.name), command.arguments.count >= 3 else { return nil }
        var arguments = [Data("FT.EXPLAIN".utf8), command.arguments[1], command.arguments[2]]
        let rest = Array(command.arguments.dropFirst(3))
        var index = 0
        while index < rest.count {
            let word = String(decoding: rest[index], as: UTF8.self).uppercased()
            if word == "PARAMS", index + 1 < rest.count, let count = Int(String(decoding: rest[index + 1], as: UTF8.self)), count >= 0,
               index + 1 + count < rest.count {
                arguments += rest[index...(index + 1 + count)]
                index += 2 + count
            } else if word == "DIALECT", index + 1 < rest.count {
                arguments += rest[index...(index + 1)]
                index += 2
            } else {
                index += 1
            }
        }
        return RedisCommand(arguments: arguments)
    }

    /// `FT.PROFILE` for an `FT.SEARCH` or `FT.AGGREGATE`: `FT.PROFILE index SEARCH|AGGREGATE [LIMITED] QUERY query …`
    /// with the rest of the arguments as they were.
    public static func profileCommand(for command: RedisCommand, limited: Bool = false) -> RedisCommand? {
        let kind: String
        switch command.name {
        case "FT.SEARCH": kind = "SEARCH"
        case "FT.AGGREGATE": kind = "AGGREGATE"
        default: return nil
        }
        guard command.arguments.count >= 3 else { return nil }
        var arguments = [Data("FT.PROFILE".utf8), command.arguments[1], Data(kind.utf8)]
        if limited { arguments.append(Data("LIMITED".utf8)) }
        arguments.append(Data("QUERY".utf8))
        arguments += command.arguments.dropFirst(2)
        return RedisCommand(arguments: arguments)
    }
}
