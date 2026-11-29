import Foundation
@testable import PuggleDBKit

/// Replies captured byte for byte from real servers: a standalone Redis 8.12 and 6.2, a Redis 8.12 cluster of three primaries
/// with a replica each, and a Redis 6.2 cluster. Long text replies (INFO, CLIENT LIST, CLUSTER NODES) are kept as text, with
/// the line endings the server sent.
enum RedisToolsFixtures {
    /// Text written with `\n` line endings, sent with `\r\n` as INFO and CLUSTER INFO send it.
    static func crlf(_ text: String) -> String { text.replacingOccurrences(of: "\n", with: "\r\n") }

    /// `INFO` from a standalone Redis 8.12 (RESP2): keys in databases 0, 1 and 3, an io-threads setting of 2.
    static let redis8Info: RedisValue = .bulk(Self.redis8InfoText)

    /// `INFO` from the same Redis 8.12 a moment later, with its CPU and command counters further on.
    static let redis8InfoLater: RedisValue = .bulk(Self.redis8InfoLaterText)

    /// `HELLO` with no arguments from Redis 8.12 on a RESP2 connection (module file paths left out).
    static let redis8Hello: RedisValue = .array([
        .bulk("server"),
        .bulk("redis"),
        .bulk("version"),
        .bulk("8.12.0"),
        .bulk("proto"),
        .integer(2),
        .bulk("id"),
        .integer(12),
        .bulk("mode"),
        .bulk("standalone"),
        .bulk("role"),
        .bulk("master"),
        .bulk("modules"),
        .array([
            .array([
                .bulk("name"),
                .bulk("timeseries"),
                .bulk("ver"),
                .integer(81200),
                .bulk("path"),
                .bulk(""),
                .bulk("args"),
                .array([]),
            ]),
            .array([
                .bulk("name"),
                .bulk("search"),
                .bulk("ver"),
                .integer(81201),
                .bulk("path"),
                .bulk(""),
                .bulk("args"),
                .array([]),
            ]),
            .array([
                .bulk("name"),
                .bulk("vectorset"),
                .bulk("ver"),
                .integer(1),
                .bulk("path"),
                .bulk(""),
                .bulk("args"),
                .array([]),
            ]),
            .array([
                .bulk("name"),
                .bulk("bf"),
                .bulk("ver"),
                .integer(81200),
                .bulk("path"),
                .bulk(""),
                .bulk("args"),
                .array([]),
            ]),
            .array([
                .bulk("name"),
                .bulk("ReJSON"),
                .bulk("ver"),
                .integer(81200),
                .bulk("path"),
                .bulk(""),
                .bulk("args"),
                .array([]),
            ]),
        ]),
    ])

    /// `CONFIG GET io-threads` from Redis 8.12.
    static let redis8IOThreads: RedisValue = .strings("io-threads", "2")

    /// `CONFIG GET slowlog*` from Redis 8.12.
    static let redis8SlowLogConfig: RedisValue = .strings(
        "slowlog-entry-max-argc",
        "32",
        "slowlog-log-slower-than",
        "10000",
        "slowlog-entry-max-string-len",
        "128",
        "slowlog-max-len",
        "128")

    /// `CONFIG GET maxmemory*` from Redis 8.12 (RESP2: a flat array).
    static let redis8MaxMemoryConfig: RedisValue = .strings(
        "maxmemory-eviction-tenacity",
        "10",
        "maxmemory-policy",
        "noeviction",
        "maxmemory-samples",
        "5",
        "maxmemory",
        "0",
        "maxmemory-clients",
        "0")

    /// `ACL LIST` from Redis 8.12 with only the default user, who needs no password.
    static let redis8ACLList: RedisValue = .strings("user default on nopass sanitize-payload ~* &* +@all")

    /// `ACL LIST` from Redis 8.12 with a second user who has a password.
    static let redis8ACLListWithUser: RedisValue = .strings(
        "user default on nopass sanitize-payload ~* &* +@all",
        "user watcher on sanitize-payload #2bb80d537b1da3e38bd30361aa855686bde0eacd7162fef6a25fe97bf527a25b ~* resetchannels +@all")

    /// What Redis 8.12 answers a user without permission to run `INFO`.
    static let redis8NoPermInfo: RedisValue = .error(RedisError(message: "NOPERM User limited has no permissions to run the 'info' command"))

    /// What Redis 8.12 answers a user without permission to run `CONFIG`.
    static let redis8NoPermConfig: RedisValue = .error(RedisError(message: "NOPERM User limited has no permissions to run the 'config|get' command"))

    /// What Redis 8.12 answers a user without permission to run `SLOWLOG`.
    static let redis8NoPermSlowLog: RedisValue = .error(RedisError(message: "NOPERM User limited has no permissions to run the 'slowlog|get' command"))

    /// What Redis 8.12 answers a user without permission to run `CLIENT`.
    static let redis8NoPermClient: RedisValue = .error(RedisError(message: "NOPERM User limited has no permissions to run the 'client|list' command"))

    /// What Redis 8.12 answers a user without permission to run `MONITOR`.
    static let redis8NoPermMonitor: RedisValue = .error(RedisError(message: "NOPERM User limited has no permissions to run the 'monitor' command"))

    /// `CLIENT LIST` from Redis 8.12: plain connections, a named one with a library name and version, a subscriber and one in a transaction.
    static let redis8ClientList: RedisValue = .bulk(Self.redis8ClientListText)

    /// `CLIENT INFO` from Redis 8.12, for the named connection.
    static let redis8ClientInfo: RedisValue = .bulk(Self.redis8ClientInfoText)

    /// `CLIENT KILL ID 999999` from Redis 8.12, which matched no connection.
    static let redis8ClientKillMissing: RedisValue = .integer(0)

    /// `SLOWLOG GET 10` from Redis 8.12 (RESP2) after logging every command: a long argument cut short and an argument list cut at 32, with the
    /// argument counts and CPU estimates Redis 8.10 added.
    static let redis8SlowLog: RedisValue = .array([
        .array([
            .integer(5),
            .integer(1795886046),
            .integer(2),
            .strings("GET", "greeting"),
            .bulk("172.17.0.1:59890"),
            .bulk("pug-app"),
            .integer(2),
            .integer(0),
        ]),
        .array([
            .integer(4),
            .integer(1795886046),
            .integer(4),
            .strings("HSET", "user:2", "name", "Bo"),
            .bulk("172.17.0.1:59890"),
            .bulk("pug-app"),
            .integer(4),
            .integer(0),
        ]),
        .array([
            .integer(3),
            .integer(1795886046),
            .integer(4),
            .strings(
                "RPUSH",
                "many",
                "0",
                "1",
                "2",
                "3",
                "4",
                "5",
                "6",
                "7",
                "8",
                "9",
                "10",
                "11",
                "12",
                "13",
                "14",
                "15",
                "16",
                "17",
                "18",
                "19",
                "20",
                "21",
                "22",
                "23",
                "24",
                "25",
                "26",
                "27",
                "28",
                "... (11 more arguments)"),
            .bulk("172.17.0.1:59890"),
            .bulk("pug-app"),
            .integer(42),
            .integer(0),
        ]),
        .array([
            .integer(2),
            .integer(1795886046),
            .integer(2),
            .strings(
                "SET",
                "big",
                "vvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvv... (72 more bytes)"),
            .bulk("172.17.0.1:59890"),
            .bulk("pug-app"),
            .integer(3),
            .integer(0),
        ]),
        .array([
            .integer(1),
            .integer(1795886046),
            .integer(1),
            .strings("SLOWLOG", "RESET"),
            .bulk("172.17.0.1:59874"),
            .bulk(""),
            .integer(2),
            .integer(0),
        ]),
    ])

    /// `SLOWLOG GET 3` from Redis 8.12 on a RESP3 connection.
    static let redis8SlowLogRESP3: RedisValue = .array([
        .array([
            .integer(5),
            .integer(1795886046),
            .integer(2),
            .strings("GET", "greeting"),
            .bulk("172.17.0.1:59890"),
            .bulk("pug-app"),
            .integer(2),
            .integer(0),
        ]),
        .array([
            .integer(4),
            .integer(1795886046),
            .integer(4),
            .strings("HSET", "user:2", "name", "Bo"),
            .bulk("172.17.0.1:59890"),
            .bulk("pug-app"),
            .integer(4),
            .integer(0),
        ]),
        .array([
            .integer(3),
            .integer(1795886046),
            .integer(4),
            .strings(
                "RPUSH",
                "many",
                "0",
                "1",
                "2",
                "3",
                "4",
                "5",
                "6",
                "7",
                "8",
                "9",
                "10",
                "11",
                "12",
                "13",
                "14",
                "15",
                "16",
                "17",
                "18",
                "19",
                "20",
                "21",
                "22",
                "23",
                "24",
                "25",
                "26",
                "27",
                "28",
                "... (11 more arguments)"),
            .bulk("172.17.0.1:59890"),
            .bulk("pug-app"),
            .integer(42),
            .integer(0),
        ]),
    ])

    /// `SLOWLOG LEN` from Redis 8.12.
    static let redis8SlowLogLength: RedisValue = .integer(5)

    /// Redis 8.12’s answer to `MONITOR`.
    static let redis8MonitorStarted: RedisValue = .simple("OK")

    /// Lines `MONITOR` sent from Redis 8.12: commands in databases 0 and 2, quotes, control characters and bytes that aren’t UTF-8, a script’s
    /// own command, and a command over a Unix socket.
    static let redis8MonitorLines: [RedisValue] = [
        .simple(#"1795886046.126434 [0 172.17.0.1:59890] "SELECT" "0""#),
        .simple(#"1795886046.126664 [0 172.17.0.1:59890] "SET" "plain" "value""#),
        .simple(#"1795886046.126908 [0 172.17.0.1:59890] "SET" "quote\"d" "line\nbreak\ttab\\slash""#),
        .simple(#"1795886046.127158 [0 172.17.0.1:59890] "SET" "bin\x00\xff" "\x01\x02""#),
        .simple(#"1795886046.127413 [2 172.17.0.1:59890] "SELECT" "2""#),
        .simple(#"1795886046.127647 [2 172.17.0.1:59890] "GET" "in-two""#),
        .simple(#"1795886046.127893 [0 172.17.0.1:59890] "SELECT" "0""#),
        .simple(#"1795886046.128127 [0 172.17.0.1:59890] "EVAL" "return redis.call('SET', KEYS[1], ARGV[1])" "1" "fromlua" "1""#),
        .simple(#"1795886046.128179 [0 lua] "SET" "fromlua" "1""#),
        .simple(#"1795886046.193123 [0 unix:/tmp/redis.sock] "SET" "viaunix" "1""#),
    ]

    /// What a RESP2 subscriber received from Redis 8.12: confirmations, messages for channels and patterns, a sharded message, a payload that
    /// isn’t UTF-8, and the unsubscriptions.
    static let redis8PubSubRESP2: [RedisValue] = [
        .array([.bulk("subscribe"), .bulk("news.pugs"), .integer(1)]),
        .array([.bulk("subscribe"), .bulk("news.cats"), .integer(2)]),
        .array([.bulk("psubscribe"), .bulk("news.*"), .integer(3)]),
        .array([.bulk("ssubscribe"), .bulk("shard.1"), .integer(1)]),
        .strings("message", "news.pugs", "hello"),
        .strings("pmessage", "news.*", "news.pugs", "hello"),
        .array([.bulk("message"), .bulk("news.cats"), .bulk(Data([0x00, 0xFF, 0x62, 0x69, 0x6E]))]),
        .array([.bulk("pmessage"), .bulk("news.*"), .bulk("news.cats"), .bulk(Data([0x00, 0xFF, 0x62, 0x69, 0x6E]))]),
        .strings("smessage", "shard.1", "sharded"),
        .array([.bulk("unsubscribe"), .bulk("news.pugs"), .integer(2)]),
        .array([.bulk("unsubscribe"), .bulk("news.cats"), .integer(1)]),
        .array([.bulk("punsubscribe"), .bulk("news.*"), .integer(0)]),
        .array([.bulk("sunsubscribe"), .bulk("shard.1"), .integer(0)]),
    ]

    /// What a RESP3 subscriber received from Redis 8.12: pushes, and a reply to `PING` among them.
    static let redis8PubSubRESP3: [RedisValue] = [
        .push([.bulk("subscribe"), .bulk("news.pugs"), .integer(1)]),
        .push([.bulk("psubscribe"), .bulk("news.*"), .integer(2)]),
        .push([.bulk("ssubscribe"), .bulk("shard.1"), .integer(1)]),
        .push([.bulk("message"), .bulk("news.pugs"), .bulk("hi")]),
        .push([.bulk("pmessage"), .bulk("news.*"), .bulk("news.pugs"), .bulk("hi")]),
        .push([.bulk("smessage"), .bulk("shard.1"), .bulk("s")]),
        .push([.bulk("unsubscribe"), .bulk("news.pugs"), .integer(1)]),
        .simple("PONG"),
    ]

    /// `PUBSUB NUMSUB news.pugs nobody` from Redis 8.12.
    static let redis8PubSubNumSub: RedisValue = .array([.bulk("news.pugs"), .integer(2), .bulk("nobody"), .integer(0)])

    /// `PUBSUB NUMPAT` from Redis 8.12.
    static let redis8PubSubNumPat: RedisValue = .integer(1)

    /// `PUBSUB CHANNELS` from Redis 8.12.
    static let redis8PubSubChannels: RedisValue = .strings("news.pugs", "news.cats")

    /// `PUBLISH news.pugs hello` from Redis 8.12, heard by the channel’s subscriber and the pattern’s.
    static let redis8Publish: RedisValue = .integer(3)

    /// `MEMORY USAGE user:1 SAMPLES 0` from Redis 8.12.
    static let redis8MemoryUsage: RedisValue = .integer(50)

    /// `ZSCAN board 0 COUNT 2` from Redis 8.12 (RESP2).
    static let redis8ZScan: RedisValue = .array([.bulk("0"), .strings("ann", "10", "bo", "20")])

    /// `ZSCAN board 0 COUNT 2` from Redis 8.12 on a RESP3 connection.
    static let redis8ZScanRESP3: RedisValue = .array([.bulk("0"), .strings("ann", "10", "bo", "20")])

    /// `SCAN 0 MATCH * COUNT 2000` from Redis 8.12.
    static let redis8Scan: RedisValue = .array([
        .bulk("0"),
        .array([
            .bulk(#"quote"d"#),
            .bulk("queue"),
            .bulk(Data([0x62, 0x69, 0x6E, 0x00, 0xFF])),
            .bulk("counter"),
            .bulk("board"),
            .bulk("viaunix"),
            .bulk("tags"),
            .bulk("fromlua"),
            .bulk("user:1"),
            .bulk("plain"),
            .bulk("greeting"),
            .bulk("session:abc"),
            .bulk("events"),
        ]),
    ])

    /// `FT._LIST` from Redis 8.12.
    static let redis8SearchIndexList: RedisValue = .array([])

    /// `CONFIG SET no-such-setting 1` from Redis 8.12.
    static let redis8ConfigSetUnknown: RedisValue = .error(RedisError(message: "ERR Unknown option or number of arguments for CONFIG SET - 'no-such-setting'"))

    /// `CONFIG SET maxmemory lots` from Redis 8.12.
    static let redis8ConfigSetBadValue: RedisValue = .error(RedisError(message: "ERR CONFIG SET failed (possibly related to argument 'maxmemory') - argument must be a memory value"))

    /// `INFO` from a standalone Redis 6.2 (RESP2): keys in databases 0, 1 and 3, an io-threads setting of 1.
    static let redis62Info: RedisValue = .bulk(Self.redis62InfoText)

    /// `INFO` from the same Redis 6.2 a moment later, with its CPU and command counters further on.
    static let redis62InfoLater: RedisValue = .bulk(Self.redis62InfoLaterText)

    /// `HELLO` with no arguments from Redis 6.2 on a RESP2 connection (module file paths left out).
    static let redis62Hello: RedisValue = .array([
        .bulk("server"),
        .bulk("redis"),
        .bulk("version"),
        .bulk("6.2.24"),
        .bulk("proto"),
        .integer(2),
        .bulk("id"),
        .integer(3),
        .bulk("mode"),
        .bulk("standalone"),
        .bulk("role"),
        .bulk("master"),
        .bulk("modules"),
        .array([]),
    ])

    /// `CONFIG GET io-threads` from Redis 6.2.
    static let redis62IOThreads: RedisValue = .strings("io-threads", "1")

    /// `CONFIG GET slowlog*` from Redis 6.2.
    static let redis62SlowLogConfig: RedisValue = .strings("slowlog-max-len", "128", "slowlog-log-slower-than", "10000")

    /// `CONFIG GET maxmemory*` from Redis 6.2 (RESP2: a flat array).
    static let redis62MaxMemoryConfig: RedisValue = .strings(
        "maxmemory-policy",
        "noeviction",
        "maxmemory-samples",
        "5",
        "maxmemory-eviction-tenacity",
        "10",
        "maxmemory",
        "0")

    /// `ACL LIST` from Redis 6.2 with only the default user, who needs no password.
    static let redis62ACLList: RedisValue = .strings("user default on nopass ~* &* +@all")

    /// `ACL LIST` from Redis 6.2 with a second user who has a password.
    static let redis62ACLListWithUser: RedisValue = .strings(
        "user default on nopass ~* &* +@all",
        "user watcher on #2bb80d537b1da3e38bd30361aa855686bde0eacd7162fef6a25fe97bf527a25b ~* &* +@all")

    /// What Redis 6.2 answers a user without permission to run `INFO`.
    static let redis62NoPermInfo: RedisValue = .error(RedisError(message: "NOPERM this user has no permissions to run the 'info' command or its subcommand"))

    /// What Redis 6.2 answers a user without permission to run `CONFIG`.
    static let redis62NoPermConfig: RedisValue = .error(RedisError(message: "NOPERM this user has no permissions to run the 'config' command or its subcommand"))

    /// What Redis 6.2 answers a user without permission to run `SLOWLOG`.
    static let redis62NoPermSlowLog: RedisValue = .error(RedisError(message: "NOPERM this user has no permissions to run the 'slowlog' command or its subcommand"))

    /// What Redis 6.2 answers a user without permission to run `CLIENT`.
    static let redis62NoPermClient: RedisValue = .error(RedisError(message: "NOPERM this user has no permissions to run the 'client' command or its subcommand"))

    /// What Redis 6.2 answers a user without permission to run `MONITOR`.
    static let redis62NoPermMonitor: RedisValue = .error(RedisError(message: "NOPERM this user has no permissions to run the 'monitor' command or its subcommand"))

    /// `CLIENT LIST` from Redis 6.2: plain connections, a named one, a subscriber and one in a transaction.
    static let redis62ClientList: RedisValue = .bulk(Self.redis62ClientListText)

    /// `CLIENT INFO` from Redis 6.2, for the named connection.
    static let redis62ClientInfo: RedisValue = .bulk(Self.redis62ClientInfoText)

    /// `CLIENT KILL ID 999999` from Redis 6.2, which matched no connection.
    static let redis62ClientKillMissing: RedisValue = .integer(0)

    /// `SLOWLOG GET 10` from Redis 6.2 (RESP2) after logging every command: a long argument cut short and an argument list cut at 32.
    static let redis62SlowLog: RedisValue = .array([
        .array([
            .integer(5),
            .integer(1795886047),
            .integer(1),
            .strings("GET", "greeting"),
            .bulk("172.17.0.1:55180"),
            .bulk("pug-app"),
        ]),
        .array([
            .integer(4),
            .integer(1795886047),
            .integer(2),
            .strings("HSET", "user:2", "name", "Bo"),
            .bulk("172.17.0.1:55180"),
            .bulk("pug-app"),
        ]),
        .array([
            .integer(3),
            .integer(1795886047),
            .integer(5),
            .strings(
                "RPUSH",
                "many",
                "0",
                "1",
                "2",
                "3",
                "4",
                "5",
                "6",
                "7",
                "8",
                "9",
                "10",
                "11",
                "12",
                "13",
                "14",
                "15",
                "16",
                "17",
                "18",
                "19",
                "20",
                "21",
                "22",
                "23",
                "24",
                "25",
                "26",
                "27",
                "28",
                "... (11 more arguments)"),
            .bulk("172.17.0.1:55180"),
            .bulk("pug-app"),
        ]),
        .array([
            .integer(2),
            .integer(1795886047),
            .integer(1),
            .strings(
                "SET",
                "big",
                "vvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvv... (72 more bytes)"),
            .bulk("172.17.0.1:55180"),
            .bulk("pug-app"),
        ]),
        .array([
            .integer(1),
            .integer(1795886047),
            .integer(0),
            .strings("SLOWLOG", "RESET"),
            .bulk("172.17.0.1:55148"),
            .bulk(""),
        ]),
    ])

    /// `SLOWLOG GET 3` from Redis 6.2 on a RESP3 connection.
    static let redis62SlowLogRESP3: RedisValue = .array([
        .array([
            .integer(5),
            .integer(1795886047),
            .integer(1),
            .strings("GET", "greeting"),
            .bulk("172.17.0.1:55180"),
            .bulk("pug-app"),
        ]),
        .array([
            .integer(4),
            .integer(1795886047),
            .integer(2),
            .strings("HSET", "user:2", "name", "Bo"),
            .bulk("172.17.0.1:55180"),
            .bulk("pug-app"),
        ]),
        .array([
            .integer(3),
            .integer(1795886047),
            .integer(5),
            .strings(
                "RPUSH",
                "many",
                "0",
                "1",
                "2",
                "3",
                "4",
                "5",
                "6",
                "7",
                "8",
                "9",
                "10",
                "11",
                "12",
                "13",
                "14",
                "15",
                "16",
                "17",
                "18",
                "19",
                "20",
                "21",
                "22",
                "23",
                "24",
                "25",
                "26",
                "27",
                "28",
                "... (11 more arguments)"),
            .bulk("172.17.0.1:55180"),
            .bulk("pug-app"),
        ]),
    ])

    /// `SLOWLOG LEN` from Redis 6.2.
    static let redis62SlowLogLength: RedisValue = .integer(5)

    /// Redis 6.2’s answer to `MONITOR`.
    static let redis62MonitorStarted: RedisValue = .simple("OK")

    /// Lines `MONITOR` sent from Redis 6.2: commands in databases 0 and 2, quotes, control characters and bytes that aren’t UTF-8, a script’s
    /// own command.
    static let redis62MonitorLines: [RedisValue] = [
        .simple(#"1795886047.818965 [0 172.17.0.1:55180] "SELECT" "0""#),
        .simple(#"1795886047.819183 [0 172.17.0.1:55180] "SET" "plain" "value""#),
        .simple(#"1795886047.819393 [0 172.17.0.1:55180] "SET" "quote\"d" "line\nbreak\ttab\\slash""#),
        .simple(#"1795886047.819623 [0 172.17.0.1:55180] "SET" "bin\x00\xff" "\x01\x02""#),
        .simple(#"1795886047.819857 [2 172.17.0.1:55180] "SELECT" "2""#),
        .simple(#"1795886047.820086 [2 172.17.0.1:55180] "GET" "in-two""#),
        .simple(#"1795886047.820311 [0 172.17.0.1:55180] "SELECT" "0""#),
        .simple(#"1795886047.820552 [0 172.17.0.1:55180] "EVAL" "return redis.call('SET', KEYS[1], ARGV[1])" "1" "fromlua" "1""#),
        .simple(#"1795886047.820629 [0 lua] "SET" "fromlua" "1""#),
    ]

    /// What a RESP2 subscriber received from Redis 6.2: confirmations, messages for channels and patterns, a payload that isn’t UTF-8, and the
    /// unsubscriptions.
    static let redis62PubSubRESP2: [RedisValue] = [
        .array([.bulk("subscribe"), .bulk("news.pugs"), .integer(1)]),
        .array([.bulk("subscribe"), .bulk("news.cats"), .integer(2)]),
        .array([.bulk("psubscribe"), .bulk("news.*"), .integer(3)]),
        .strings("message", "news.pugs", "hello"),
        .strings("pmessage", "news.*", "news.pugs", "hello"),
        .array([.bulk("message"), .bulk("news.cats"), .bulk(Data([0x00, 0xFF, 0x62, 0x69, 0x6E]))]),
        .array([.bulk("pmessage"), .bulk("news.*"), .bulk("news.cats"), .bulk(Data([0x00, 0xFF, 0x62, 0x69, 0x6E]))]),
        .array([.bulk("unsubscribe"), .bulk("news.cats"), .integer(2)]),
        .array([.bulk("unsubscribe"), .bulk("news.pugs"), .integer(1)]),
        .array([.bulk("punsubscribe"), .bulk("news.*"), .integer(0)]),
    ]

    /// What a RESP3 subscriber received from Redis 6.2: pushes, and a reply to `PING` among them.
    static let redis62PubSubRESP3: [RedisValue] = [
        .push([.bulk("subscribe"), .bulk("news.pugs"), .integer(1)]),
        .push([.bulk("psubscribe"), .bulk("news.*"), .integer(2)]),
        .push([.bulk("message"), .bulk("news.pugs"), .bulk("hi")]),
        .push([.bulk("pmessage"), .bulk("news.*"), .bulk("news.pugs"), .bulk("hi")]),
        .push([.bulk("unsubscribe"), .bulk("news.pugs"), .integer(1)]),
        .simple("PONG"),
    ]

    /// `PUBSUB NUMSUB news.pugs nobody` from Redis 6.2.
    static let redis62PubSubNumSub: RedisValue = .array([.bulk("news.pugs"), .integer(2), .bulk("nobody"), .integer(0)])

    /// `PUBSUB NUMPAT` from Redis 6.2.
    static let redis62PubSubNumPat: RedisValue = .integer(1)

    /// `PUBSUB CHANNELS` from Redis 6.2.
    static let redis62PubSubChannels: RedisValue = .strings("news.cats", "news.pugs")

    /// `PUBLISH news.pugs hello` from Redis 6.2, heard by the channel’s subscriber and the pattern’s.
    static let redis62Publish: RedisValue = .integer(3)

    /// `MEMORY USAGE user:1 SAMPLES 0` from Redis 6.2.
    static let redis62MemoryUsage: RedisValue = .integer(77)

    /// `ZSCAN board 0 COUNT 2` from Redis 6.2 (RESP2).
    static let redis62ZScan: RedisValue = .array([.bulk("0"), .strings("ann", "10", "bo", "20")])

    /// `ZSCAN board 0 COUNT 2` from Redis 6.2 on a RESP3 connection.
    static let redis62ZScanRESP3: RedisValue = .array([.bulk("0"), .strings("ann", "10", "bo", "20")])

    /// `SCAN 0 MATCH * COUNT 2000` from Redis 6.2.
    static let redis62Scan: RedisValue = .array([
        .bulk("0"),
        .array([
            .bulk("counter"),
            .bulk(Data([0x62, 0x69, 0x6E, 0x00, 0xFF])),
            .bulk("greeting"),
            .bulk("session:abc"),
            .bulk("tags"),
            .bulk("queue"),
            .bulk("plain"),
            .bulk("board"),
            .bulk("events"),
            .bulk("fromlua"),
            .bulk("user:1"),
            .bulk(#"quote"d"#),
        ]),
    ])

    /// `FT._LIST` from Redis 6.2.
    static let redis62SearchIndexList: RedisValue = .error(RedisError(message: "ERR unknown command `FT._LIST`, with args beginning with: "))

    /// `CONFIG SET no-such-setting 1` from Redis 6.2.
    static let redis62ConfigSetUnknown: RedisValue = .error(RedisError(message: "ERR Unsupported CONFIG parameter: no-such-setting"))

    /// `CONFIG SET maxmemory lots` from Redis 6.2.
    static let redis62ConfigSetBadValue: RedisValue = .error(RedisError(message: "ERR Invalid argument 'lots' for CONFIG SET 'maxmemory' - argument must be a memory value"))

    /// `INFO` from Redis 8.12 on a RESP3 connection: a verbatim string.
    static let redis8InfoRESP3: RedisValue = .verbatim(format: "txt", text: Self.redis8InfoRESP3Text)

    /// `HELLO` with no arguments from Redis 8.12 on a RESP3 connection: a map (module file paths left out).
    static let redis8HelloRESP3: RedisValue = .map([
        RedisPair(key: .bulk("server"), value: .bulk("redis")),
        RedisPair(key: .bulk("version"), value: .bulk("8.12.0")),
        RedisPair(key: .bulk("proto"), value: .integer(3)),
        RedisPair(key: .bulk("id"), value: .integer(13)),
        RedisPair(key: .bulk("mode"), value: .bulk("standalone")),
        RedisPair(key: .bulk("role"), value: .bulk("master")),
        RedisPair(key: .bulk("modules"), value: .array([
            .map([
                RedisPair(key: .bulk("name"), value: .bulk("timeseries")),
                RedisPair(key: .bulk("ver"), value: .integer(81200)),
                RedisPair(key: .bulk("path"), value: .bulk("")),
                RedisPair(key: .bulk("args"), value: .array([])),
            ]),
            .map([
                RedisPair(key: .bulk("name"), value: .bulk("search")),
                RedisPair(key: .bulk("ver"), value: .integer(81201)),
                RedisPair(key: .bulk("path"), value: .bulk("")),
                RedisPair(key: .bulk("args"), value: .array([])),
            ]),
            .map([
                RedisPair(key: .bulk("name"), value: .bulk("vectorset")),
                RedisPair(key: .bulk("ver"), value: .integer(1)),
                RedisPair(key: .bulk("path"), value: .bulk("")),
                RedisPair(key: .bulk("args"), value: .array([])),
            ]),
            .map([
                RedisPair(key: .bulk("name"), value: .bulk("bf")),
                RedisPair(key: .bulk("ver"), value: .integer(81200)),
                RedisPair(key: .bulk("path"), value: .bulk("")),
                RedisPair(key: .bulk("args"), value: .array([])),
            ]),
            .map([
                RedisPair(key: .bulk("name"), value: .bulk("ReJSON")),
                RedisPair(key: .bulk("ver"), value: .integer(81200)),
                RedisPair(key: .bulk("path"), value: .bulk("")),
                RedisPair(key: .bulk("args"), value: .array([])),
            ]),
        ])),
    ])

    /// `CONFIG GET maxmemory*` from Redis 8.12 on a RESP3 connection: a map.
    static let redis8MaxMemoryConfigRESP3: RedisValue = .map([
        RedisPair(key: .bulk("maxmemory-eviction-tenacity"), value: .bulk("10")),
        RedisPair(key: .bulk("maxmemory-policy"), value: .bulk("noeviction")),
        RedisPair(key: .bulk("maxmemory-samples"), value: .bulk("5")),
        RedisPair(key: .bulk("maxmemory"), value: .bulk("0")),
        RedisPair(key: .bulk("maxmemory-clients"), value: .bulk("0")),
    ])

    /// `CLIENT LIST` from Redis 8.12 on a RESP3 connection: a verbatim string.
    static let redis8ClientListRESP3: RedisValue = .verbatim(format: "txt", text: Self.redis8ClientListRESP3Text)

    /// `PUBSUB SHARDCHANNELS` from Redis 8.12.
    static let redis8PubSubShardChannels: RedisValue = .strings("shard.1")

    /// `PUBSUB SHARDNUMSUB shard.1` from Redis 8.12.
    static let redis8PubSubShardNumSub: RedisValue = .array([.bulk("shard.1"), .integer(1)])

    /// `SPUBLISH shard.1 sharded` from Redis 8.12.
    static let redis8SPublish: RedisValue = .integer(1)

    /// `JSON.TYPE doc` from Redis 8.12, for an object.
    static let redis8JSONType: RedisValue = .bulk("object")

    /// `JSON.OBJLEN doc` from Redis 8.12.
    static let redis8JSONObjectLength: RedisValue = .integer(2)

    /// `TS.INFO temps` from Redis 8.12 (RESP2).
    static let redis8TimeSeriesInfo: RedisValue = .array([
        .simple("totalSamples"),
        .integer(1),
        .simple("memoryUsage"),
        .integer(5488),
        .simple("firstTimestamp"),
        .integer(1700000000000),
        .simple("lastTimestamp"),
        .integer(1700000000000),
        .simple("retentionTime"),
        .integer(0),
        .simple("chunkCount"),
        .integer(1),
        .simple("chunkSize"),
        .integer(4096),
        .simple("chunkType"),
        .simple("compressed"),
        .simple("duplicatePolicy"),
        .simple("block"),
        .simple("labels"),
        .array([]),
        .simple("sourceKey"),
        .null,
        .simple("rules"),
        .array([]),
        .simple("ignoreMaxTimeDiff"),
        .integer(0),
        .simple("ignoreMaxValDiff"),
        .bulk("0"),
    ])

    /// `TS.INFO temps` from Redis 8.12 on a RESP3 connection.
    static let redis8TimeSeriesInfoRESP3: RedisValue = .map([
        RedisPair(key: .simple("totalSamples"), value: .integer(1)),
        RedisPair(key: .simple("memoryUsage"), value: .integer(5488)),
        RedisPair(key: .simple("firstTimestamp"), value: .integer(1700000000000)),
        RedisPair(key: .simple("lastTimestamp"), value: .integer(1700000000000)),
        RedisPair(key: .simple("retentionTime"), value: .integer(0)),
        RedisPair(key: .simple("chunkCount"), value: .integer(1)),
        RedisPair(key: .simple("chunkSize"), value: .integer(4096)),
        RedisPair(key: .simple("chunkType"), value: .simple("compressed")),
        RedisPair(key: .simple("duplicatePolicy"), value: .simple("block")),
        RedisPair(key: .simple("labels"), value: .map([])),
        RedisPair(key: .simple("sourceKey"), value: .null),
        RedisPair(key: .simple("rules"), value: .map([])),
        RedisPair(key: .simple("ignoreMaxTimeDiff"), value: .integer(0)),
        RedisPair(key: .simple("ignoreMaxValDiff"), value: .double(0)),
    ])

    /// `VCARD vecs` from Redis 8.12.
    static let redis8VectorSetCardinality: RedisValue = .integer(1)

    /// `CONFIG GET *` from Redis 8.12 on a RESP3 connection: a map, in the server’s order.
    static let redis8ConfigAllRESP3: RedisValue = .map([
        RedisPair(key: .bulk("search-ext-load"), value: .bulk("")),
        RedisPair(key: .bulk("cluster-allow-reads-when-down"), value: .bulk("no")),
        RedisPair(key: .bulk("bind"), value: .bulk("* -::*")),
        RedisPair(key: .bulk("masteruser"), value: .bulk("")),
        RedisPair(key: .bulk("list-max-ziplist-size"), value: .bulk("-2")),
        RedisPair(key: .bulk("search-fork-gc-run-interval"), value: .bulk("30")),
        RedisPair(key: .bulk("lazyfree-lazy-user-del"), value: .bulk("no")),
        RedisPair(key: .bulk("bf-expansion-factor"), value: .bulk("2")),
        RedisPair(key: .bulk("search-fork-gc-clean-threshold"), value: .bulk("100")),
        RedisPair(key: .bulk("hash-min-template-entries"), value: .bulk("0")),
        RedisPair(key: .bulk("aof-timestamp-enabled"), value: .bulk("no")),
        RedisPair(key: .bulk("tls-protocols"), value: .bulk("")),
        RedisPair(key: .bulk("search-fork-gc-retry-interval"), value: .bulk("5")),
        RedisPair(key: .bulk("search-min-maintenance-workers"), value: .bulk("1")),
        RedisPair(key: .bulk("appendonly"), value: .bulk("no")),
        RedisPair(key: .bulk("tracking-table-max-keys"), value: .bulk("1000000")),
        RedisPair(key: .bulk("bf-error-rate"), value: .bulk("0.01")),
        RedisPair(key: .bulk("search-raw-docid-encoding"), value: .bulk("no")),
        RedisPair(key: .bulk("no-appendfsync-on-rewrite"), value: .bulk("no")),
        RedisPair(key: .bulk("min-replicas-max-lag"), value: .bulk("10")),
        RedisPair(key: .bulk("vset-force-single-threaded-execution"), value: .bulk("no")),
        RedisPair(key: .bulk("active-expire-effort"), value: .bulk("1")),
        RedisPair(key: .bulk("search-_simulate-in-flex"), value: .bulk("no")),
        RedisPair(key: .bulk("backupdirname"), value: .bulk("backupdir")),
        RedisPair(key: .bulk("bio-cpulist"), value: .bulk("")),
        RedisPair(key: .bulk("stream-stats"), value: .bulk("no")),
        RedisPair(key: .bulk("tls-auth-clients"), value: .bulk("yes")),
        RedisPair(key: .bulk("search-max-aggregate-groups"), value: .bulk("1000000")),
        RedisPair(key: .bulk("search-_disk-async-read-queue-factor"), value: .bulk("1")),
        RedisPair(key: .bulk("rdbchecksum"), value: .bulk("yes")),
        RedisPair(key: .bulk("shutdown-timeout"), value: .bulk("10")),
        RedisPair(key: .bulk("search-min-stem-len"), value: .bulk("4")),
        RedisPair(key: .bulk("slave-lazy-flush"), value: .bulk("no")),
        RedisPair(key: .bulk("slowlog-max-len"), value: .bulk("128")),
        RedisPair(key: .bulk("search-_numeric-compress"), value: .bulk("no")),
        RedisPair(key: .bulk("search-_max-trim-delay-ms"), value: .bulk("5000")),
        RedisPair(key: .bulk("search-max-prefix-expansions"), value: .bulk("200")),
        RedisPair(key: .bulk("server-cpulist"), value: .bulk("")),
        RedisPair(key: .bulk("acl-pubsub-default"), value: .bulk("resetchannels")),
        RedisPair(key: .bulk("search-on-timeout"), value: .bulk("return")),
        RedisPair(key: .bulk("set-proc-title"), value: .bulk("yes")),
        RedisPair(key: .bulk("cluster-slot-migration-write-pause-timeout"), value: .bulk("10000")),
        RedisPair(key: .bulk("maxmemory-clients"), value: .bulk("0")),
        RedisPair(key: .bulk("tls-session-cache-timeout"), value: .bulk("300")),
        RedisPair(key: .bulk("supervised"), value: .bulk("no")),
        RedisPair(key: .bulk("active-defrag-max-scan-fields"), value: .bulk("1000")),
        RedisPair(key: .bulk("search-index-cursor-limit"), value: .bulk("128")),
        RedisPair(key: .bulk("cluster-slot-stats-enabled"), value: .bulk("no")),
        RedisPair(key: .bulk("repl-backlog-size"), value: .bulk("1048576")),
        RedisPair(key: .bulk("ts-compaction-policy"), value: .bulk("")),
        RedisPair(key: .bulk("enable-module-command"), value: .bulk("no")),
        RedisPair(key: .bulk("search-_min-trim-delay-ms"), value: .bulk("2000")),
        RedisPair(key: .bulk("maxmemory-policy"), value: .bulk("noeviction")),
        RedisPair(key: .bulk("tls-auth-clients-user"), value: .bulk("off")),
        RedisPair(key: .bulk("tls-dh-params-file"), value: .bulk("")),
        RedisPair(key: .bulk("proto-max-bulk-len"), value: .bulk("536870912")),
        RedisPair(key: .bulk("zset-max-ziplist-entries"), value: .bulk("128")),
        RedisPair(key: .bulk("cluster-config-file"), value: .bulk("nodes.conf")),
        RedisPair(key: .bulk("shutdown-on-sigterm"), value: .bulk("default")),
        RedisPair(key: .bulk("socket-mark-id"), value: .bulk("0")),
        RedisPair(key: .bulk("protected-mode"), value: .bulk("no")),
        RedisPair(key: .bulk("search-multi-text-slop"), value: .bulk("100")),
        RedisPair(key: .bulk("appenddirname"), value: .bulk("appendonlydir")),
        RedisPair(key: .bulk("cluster-slave-no-failover"), value: .bulk("no")),
        RedisPair(key: .bulk("tls-ca-cert-file"), value: .bulk("")),
        RedisPair(key: .bulk("replica-ignore-maxmemory"), value: .bulk("yes")),
        RedisPair(key: .bulk("cluster-enabled"), value: .bulk("no")),
        RedisPair(key: .bulk("crash-log-enabled"), value: .bulk("yes")),
        RedisPair(key: .bulk("rdb-save-incremental-fsync"), value: .bulk("yes")),
        RedisPair(key: .bulk("search-indexer-yield-every-ops"), value: .bulk("1000")),
        RedisPair(key: .bulk("search-optimize-partial-update"), value: .bulk("yes")),
        RedisPair(key: .bulk("list-max-listpack-size"), value: .bulk("-2")),
        RedisPair(key: .bulk("search-union-iterator-heap"), value: .bulk("20")),
        RedisPair(key: .bulk("tls-port"), value: .bulk("0")),
        RedisPair(key: .bulk("min-slaves-to-write"), value: .bulk("0")),
        RedisPair(key: .bulk("latency-monitor-threshold"), value: .bulk("0")),
        RedisPair(key: .bulk("search-max-doctablesize"), value: .bulk("1000000")),
        RedisPair(key: .bulk("oom-score-adj"), value: .bulk("no")),
        RedisPair(key: .bulk("search-disk-drop-read-cache"), value: .bulk("no")),
        RedisPair(key: .bulk("ts-duplicate-policy"), value: .bulk("block")),
        RedisPair(key: .bulk("requirepass"), value: .bulk("")),
        RedisPair(key: .bulk("cluster-link-sendbuf-limit"), value: .bulk("0")),
        RedisPair(key: .bulk("tls-key-file-pass"), value: .bulk("")),
        RedisPair(key: .bulk("stream-idmp-duration"), value: .bulk("100")),
        RedisPair(key: .bulk("set-max-intset-entries"), value: .bulk("512")),
        RedisPair(key: .bulk("acllog-max-len"), value: .bulk("128")),
        RedisPair(key: .bulk("search-vss-max-resize"), value: .bulk("0")),
        RedisPair(key: .bulk("search-bm25std-tanh-factor"), value: .bulk("4")),
        RedisPair(key: .bulk("stop-writes-on-bgsave-error"), value: .bulk("yes")),
        RedisPair(key: .bulk("replica-read-only"), value: .bulk("yes")),
        RedisPair(key: .bulk("slave-serve-stale-data"), value: .bulk("yes")),
        RedisPair(key: .bulk("hash-max-listpack-entries"), value: .bulk("512")),
        RedisPair(key: .bulk("unixsocketperm"), value: .bulk("777")),
        RedisPair(key: .bulk("replica-announce-port"), value: .bulk("0")),
        RedisPair(key: .bulk("server_cpulist"), value: .bulk("")),
        RedisPair(key: .bulk("shutdown-on-sigint"), value: .bulk("default")),
        RedisPair(key: .bulk("search-friso-ini"), value: .bulk("")),
        RedisPair(key: .bulk("always-show-logo"), value: .bulk("no")),
        RedisPair(key: .bulk("sanitize-dump-payload"), value: .bulk("no")),
        RedisPair(key: .bulk("repl-diskless-sync-max-replicas"), value: .bulk("0")),
        RedisPair(key: .bulk("max-new-tls-connections-per-cycle"), value: .bulk("1")),
        RedisPair(key: .bulk("client-query-buffer-limit"), value: .bulk("1073741824")),
        RedisPair(key: .bulk("save"), value: .bulk("3600 1 300 100 60 10000")),
        RedisPair(key: .bulk("cluster-announce-port"), value: .bulk("0")),
        RedisPair(key: .bulk("replica-ignore-disk-write-errors"), value: .bulk("no")),
        RedisPair(key: .bulk("slave-read-only"), value: .bulk("yes")),
        RedisPair(key: .bulk("cluster-port"), value: .bulk("0")),
        RedisPair(key: .bulk("tls-client-key-file-pass"), value: .bulk("")),
        RedisPair(key: .bulk("tls-ca-cert-dir"), value: .bulk("")),
        RedisPair(key: .bulk("notify-keyspace-events"), value: .bulk("")),
        RedisPair(key: .bulk("aof_rewrite_cpulist"), value: .bulk("")),
        RedisPair(key: .bulk("replica-serve-stale-data"), value: .bulk("yes")),
        RedisPair(key: .bulk("search-default-scorer"), value: .bulk("BM25STD")),
        RedisPair(key: .bulk("tls-session-cache-size"), value: .bulk("20480")),
        RedisPair(key: .bulk("maxclients"), value: .bulk("10000")),
        RedisPair(key: .bulk("tls-expected-peer-name"), value: .bulk("")),
        RedisPair(key: .bulk("search-_print-profile-clock"), value: .bulk("yes")),
        RedisPair(key: .bulk("search-bg-index-sleep-gap"), value: .bulk("100")),
        RedisPair(key: .bulk("replica-lazy-flush"), value: .bulk("no")),
        RedisPair(key: .bulk("search-no-mem-pools"), value: .bulk("no")),
        RedisPair(key: .bulk("cf-bucket-size"), value: .bulk("2")),
        RedisPair(key: .bulk("hash-rdb-load-min-template-entries"), value: .bulk("0")),
        RedisPair(key: .bulk("array-sparse-kmin"), value: .bulk("5")),
        RedisPair(key: .bulk("stream-idmp-maxsize"), value: .bulk("100")),
        RedisPair(key: .bulk("search-_free-resource-on-thread"), value: .bulk("yes")),
        RedisPair(key: .bulk("slaveof"), value: .bulk("")),
        RedisPair(key: .bulk("search-monitor-expiration"), value: .bulk("yes")),
        RedisPair(key: .bulk("syslog-enabled"), value: .bulk("no")),
        RedisPair(key: .bulk("tls-ciphersuites"), value: .bulk("")),
        RedisPair(key: .bulk("enable-protected-configs"), value: .bulk("no")),
        RedisPair(key: .bulk("active-defrag-ignore-bytes"), value: .bulk("104857600")),
        RedisPair(key: .bulk("repl-diskless-load"), value: .bulk("disabled")),
        RedisPair(key: .bulk("bind-source-addr"), value: .bulk("")),
        RedisPair(key: .bulk("syslog-facility"), value: .bulk("local0")),
        RedisPair(key: .bulk("tls-cluster"), value: .bulk("no")),
        RedisPair(key: .bulk("lookahead"), value: .bulk("16")),
        RedisPair(key: .bulk("search-workers"), value: .bulk("16")),
        RedisPair(key: .bulk("lazyfree-lazy-user-flush"), value: .bulk("no")),
        RedisPair(key: .bulk("tls-ciphers"), value: .bulk("")),
        RedisPair(key: .bulk("active-defrag-cycle-max"), value: .bulk("25")),
        RedisPair(key: .bulk("active-defrag-cycle-min"), value: .bulk("1")),
        RedisPair(key: .bulk("search-partial-indexed-docs"), value: .bulk("no")),
        RedisPair(key: .bulk("syslog-ident"), value: .bulk("redis")),
        RedisPair(key: .bulk("repl-backlog-ttl"), value: .bulk("3600")),
        RedisPair(key: .bulk("slowlog-entry-max-string-len"), value: .bulk("128")),
        RedisPair(key: .bulk("search-no-gc"), value: .bulk("no")),
        RedisPair(key: .bulk("dbfilename"), value: .bulk("dump.rdb")),
        RedisPair(key: .bulk("aof-rewrite-incremental-fsync"), value: .bulk("yes")),
        RedisPair(key: .bulk("search-cursor-max-idle"), value: .bulk("300000")),
        RedisPair(key: .bulk("slave-announce-port"), value: .bulk("0")),
        RedisPair(key: .bulk("cluster-slot-migration-handoff-max-lag-bytes"), value: .bulk("1048576")),
        RedisPair(key: .bulk("ts-ignore-max-time-diff"), value: .bulk("0")),
        RedisPair(key: .bulk("tls-groups"), value: .bulk("")),
        RedisPair(key: .bulk("lazyfree-lazy-server-del"), value: .bulk("no")),
        RedisPair(key: .bulk("replica-full-sync-buffer-limit"), value: .bulk("0")),
        RedisPair(key: .bulk("set-max-listpack-entries"), value: .bulk("128")),
        RedisPair(key: .bulk("tls-cert-file"), value: .bulk("")),
        RedisPair(key: .bulk("search-fork-gc-sleep-before-exit"), value: .bulk("0")),
        RedisPair(key: .bulk("active-defrag-threshold-lower"), value: .bulk("10")),
        RedisPair(key: .bulk("crash-memcheck-enabled"), value: .bulk("yes")),
        RedisPair(key: .bulk("maxmemory-eviction-tenacity"), value: .bulk("10")),
        RedisPair(key: .bulk("tls-prefer-server-ciphers"), value: .bulk("no")),
        RedisPair(key: .bulk("appendfilename"), value: .bulk("appendonly.aof")),
        RedisPair(key: .bulk("hash-max-ziplist-entries"), value: .bulk("512")),
        RedisPair(key: .bulk("search-_prioritize-intersect-union-children"), value: .bulk("no")),
        RedisPair(key: .bulk("repl-diskless-sync"), value: .bulk("yes")),
        RedisPair(key: .bulk("io-threads-client-types"), value: .bulk("all")),
        RedisPair(key: .bulk("slave-announce-ip"), value: .bulk("")),
        RedisPair(key: .bulk("cluster-announce-human-nodename"), value: .bulk("")),
        RedisPair(key: .bulk("appendfsync"), value: .bulk("everysec")),
        RedisPair(key: .bulk("tls-client-key-file"), value: .bulk("")),
        RedisPair(key: .bulk("client-output-buffer-limit"), value: .bulk("normal 0 0 0 slave 268435456 67108864 60 pubsub 33554432 8388608 60")),
        RedisPair(key: .bulk("search-default-dialect"), value: .bulk("1")),
        RedisPair(key: .bulk("activerehashing"), value: .bulk("yes")),
        RedisPair(key: .bulk("lua-time-limit"), value: .bulk("5000")),
        RedisPair(key: .bulk("tls-session-caching"), value: .bulk("yes")),
        RedisPair(key: .bulk("proc-title-template"), value: .bulk("{title} {listen-addr} {server-mode}")),
        RedisPair(key: .bulk("preload-file"), value: .bulk("")),
        RedisPair(key: .bulk("repl-ping-slave-period"), value: .bulk("10")),
        RedisPair(key: .bulk("cf-initial-size"), value: .bulk("1024")),
        RedisPair(key: .bulk("backup-sealed-ttl"), value: .bulk("0")),
        RedisPair(key: .bulk("ts-libmr-protocol"), value: .bulk("INTERNAL")),
        RedisPair(key: .bulk("stream-node-max-bytes"), value: .bulk("4096")),
        RedisPair(key: .bulk("ts-topology-events"), value: .bulk("yes")),
        RedisPair(key: .bulk("cluster-allow-replica-migration"), value: .bulk("yes")),
        RedisPair(key: .bulk("hash-rdb-load-max-template-entries"), value: .bulk("0")),
        RedisPair(key: .bulk("tls-key-file"), value: .bulk("")),
        RedisPair(key: .bulk("array-slice-size"), value: .bulk("4096")),
        RedisPair(key: .bulk("search-min-phonetic-term-len"), value: .bulk("3")),
        RedisPair(key: .bulk("search-disk-use-direct-reads"), value: .bulk("no")),
        RedisPair(key: .bulk("activedefrag"), value: .bulk("no")),
        RedisPair(key: .bulk("zset-max-listpack-entries"), value: .bulk("128")),
        RedisPair(key: .bulk("search-tiered-hnsw-buffer-limit"), value: .bulk("1024")),
        RedisPair(key: .bulk("repl-disable-tcp-nodelay"), value: .bulk("no")),
        RedisPair(key: .bulk("aclfile"), value: .bulk("")),
        RedisPair(key: .bulk("cluster-allow-pubsubshard-when-down"), value: .bulk("yes")),
        RedisPair(key: .bulk("rdbcompression"), value: .bulk("yes")),
        RedisPair(key: .bulk("tcp-backlog"), value: .bulk("511")),
        RedisPair(key: .bulk("ts-num-threads"), value: .bulk("3")),
        RedisPair(key: .bulk("cluster-announce-tls-port"), value: .bulk("0")),
        RedisPair(key: .bulk("bf-initial-size"), value: .bulk("100")),
        RedisPair(key: .bulk("logfile"), value: .bulk("")),
        RedisPair(key: .bulk("tls-replication"), value: .bulk("no")),
        RedisPair(key: .bulk("search-on-oom"), value: .bulk("return")),
        RedisPair(key: .bulk("active-defrag-threshold-upper"), value: .bulk("100")),
        RedisPair(key: .bulk("ts-retention-policy"), value: .bulk("0")),
        RedisPair(key: .bulk("cluster-announce-hostname"), value: .bulk("")),
        RedisPair(key: .bulk("oom-score-adj-values"), value: .bulk("0 200 800")),
        RedisPair(key: .bulk("lazyfree-lazy-eviction"), value: .bulk("no")),
        RedisPair(key: .bulk("busy-reply-threshold"), value: .bulk("5000")),
        RedisPair(key: .bulk("slowlog-log-slower-than"), value: .bulk("10000")),
        RedisPair(key: .bulk("latency-tracking"), value: .bulk("yes")),
        RedisPair(key: .bulk("lfu-log-factor"), value: .bulk("10")),
        RedisPair(key: .bulk("loglevel"), value: .bulk("notice")),
        RedisPair(key: .bulk("aof-rewrite-cpulist"), value: .bulk("")),
        RedisPair(key: .bulk("timeout"), value: .bulk("0")),
        RedisPair(key: .bulk("search-bg-index-sleep-duration-us"), value: .bulk("1")),
        RedisPair(key: .bulk("search-internal-resp-schema"), value: .bulk("no")),
        RedisPair(key: .bulk("lfu-decay-time"), value: .bulk("1")),
        RedisPair(key: .bulk("cf-expansion-factor"), value: .bulk("1")),
        RedisPair(key: .bulk("enable-debug-command"), value: .bulk("no")),
        RedisPair(key: .bulk("aof-load-corrupt-tail-max-size"), value: .bulk("0")),
        RedisPair(key: .bulk("search-min-operation-workers"), value: .bulk("4")),
        RedisPair(key: .bulk("search-_max-foreground-timeout-limit"), value: .bulk("60000")),
        RedisPair(key: .bulk("bio_cpulist"), value: .bulk("")),
        RedisPair(key: .bulk("repl-compression-max-latency"), value: .bulk("100")),
        RedisPair(key: .bulk("json-auto-create-deep-paths"), value: .bulk("no")),
        RedisPair(key: .bulk("propagation-error-behavior"), value: .bulk("ignore")),
        RedisPair(key: .bulk("search-timeout"), value: .bulk("500")),
        RedisPair(key: .bulk("cluster-replica-validity-factor"), value: .bulk("10")),
        RedisPair(key: .bulk("cluster-announce-ip"), value: .bulk("")),
        RedisPair(key: .bulk("bgsave-cpulist"), value: .bulk("")),
        RedisPair(key: .bulk("search-gc-scan-size"), value: .bulk("100")),
        RedisPair(key: .bulk("search-max-search-results"), value: .bulk("1000000")),
        RedisPair(key: .bulk("cluster-replica-no-failover"), value: .bulk("no")),
        RedisPair(key: .bulk("bgsave_cpulist"), value: .bulk("")),
        RedisPair(key: .bulk("slowlog-entry-max-argc"), value: .bulk("32")),
        RedisPair(key: .bulk("rdb-del-sync-files"), value: .bulk("no")),
        RedisPair(key: .bulk("search-_trimming-state-check-delay-ms"), value: .bulk("100")),
        RedisPair(key: .bulk("latency-tracking-info-percentiles"), value: .bulk("50 99 99.9")),
        RedisPair(key: .bulk("hz"), value: .bulk("10")),
        RedisPair(key: .bulk("cluster-announce-bus-port"), value: .bulk("0")),
        RedisPair(key: .bulk("repl-ping-replica-period"), value: .bulk("10")),
        RedisPair(key: .bulk("search-min-prefix"), value: .bulk("2")),
        RedisPair(key: .bulk("set-max-listpack-value"), value: .bulk("64")),
        RedisPair(key: .bulk("disable-thp"), value: .bulk("yes")),
        RedisPair(key: .bulk("maxmemory"), value: .bulk("0")),
        RedisPair(key: .bulk("dir"), value: .bulk("/data")),
        RedisPair(key: .bulk("ts-ignore-max-val-diff"), value: .bulk("0.000000")),
        RedisPair(key: .bulk("hash-max-template-entries"), value: .bulk("0")),
        RedisPair(key: .bulk("slave-priority"), value: .bulk("100")),
        RedisPair(key: .bulk("zset-max-listpack-value"), value: .bulk("64")),
        RedisPair(key: .bulk("repl-compression"), value: .bulk("0")),
        RedisPair(key: .bulk("ts-encoding"), value: .bulk("compressed")),
        RedisPair(key: .bulk("aof-load-truncated"), value: .bulk("yes")),
        RedisPair(key: .bulk("array-sparse-kmax"), value: .bulk("10")),
        RedisPair(key: .bulk("lazyfree-lazy-expire"), value: .bulk("no")),
        RedisPair(key: .bulk("cf-max-iterations"), value: .bulk("20")),
        RedisPair(key: .bulk("cluster-slave-validity-factor"), value: .bulk("10")),
        RedisPair(key: .bulk("cluster-node-timeout"), value: .bulk("15000")),
        RedisPair(key: .bulk("cluster-compatibility-sample-ratio"), value: .bulk("0")),
        RedisPair(key: .bulk("databases"), value: .bulk("16")),
        RedisPair(key: .bulk("cluster-preferred-endpoint-type"), value: .bulk("ip")),
        RedisPair(key: .bulk("ignore-warnings"), value: .bulk("")),
        RedisPair(key: .bulk("hide-user-data-from-log"), value: .bulk("no")),
        RedisPair(key: .bulk("cf-max-expansions"), value: .bulk("32")),
        RedisPair(key: .bulk("ts-chunk-size-bytes"), value: .bulk("4096")),
        RedisPair(key: .bulk("stream-node-max-entries"), value: .bulk("100")),
        RedisPair(key: .bulk("slave-ignore-maxmemory"), value: .bulk("yes")),
        RedisPair(key: .bulk("tls-client-cert-file"), value: .bulk("")),
        RedisPair(key: .bulk("key-memory-histograms"), value: .bulk("no")),
        RedisPair(key: .bulk("tcp-keepalive"), value: .bulk("300")),
        RedisPair(key: .bulk("min-slaves-max-lag"), value: .bulk("10")),
        RedisPair(key: .bulk("max-new-connections-per-cycle"), value: .bulk("10")),
        RedisPair(key: .bulk("locale-collate"), value: .bulk("")),
        RedisPair(key: .bulk("min-replicas-to-write"), value: .bulk("0")),
        RedisPair(key: .bulk("daemonize"), value: .bulk("no")),
        RedisPair(key: .bulk("replicaof"), value: .bulk("")),
        RedisPair(key: .bulk("io-threads"), value: .bulk("2")),
        RedisPair(key: .bulk("list-compress-depth"), value: .bulk("0")),
        RedisPair(key: .bulk("search-_bg-index-mem-pct-thr"), value: .bulk("100")),
        RedisPair(key: .bulk("json-legacy-rdb-depth-limit"), value: .bulk("no")),
        RedisPair(key: .bulk("replica-announced"), value: .bulk("yes")),
        RedisPair(key: .bulk("jemalloc-bg-thread"), value: .bulk("yes")),
        RedisPair(key: .bulk("hash-max-ziplist-value"), value: .bulk("64")),
        RedisPair(key: .bulk("maxmemory-samples"), value: .bulk("5")),
        RedisPair(key: .bulk("off-cpu-tracking"), value: .bulk("yes")),
        RedisPair(key: .bulk("cluster-migration-barrier"), value: .bulk("1")),
        RedisPair(key: .bulk("hash-max-listpack-value"), value: .bulk("64")),
        RedisPair(key: .bulk("replica-priority"), value: .bulk("100")),
        RedisPair(key: .bulk("search-max-aggregate-results"), value: .bulk("2147483648")),
        RedisPair(key: .bulk("search-_bg-index-oom-pause-time"), value: .bulk("0")),
        RedisPair(key: .bulk("hash-rdb-load-template-disassembly-threshold"), value: .bulk("0")),
        RedisPair(key: .bulk("replica-announce-ip"), value: .bulk("")),
        RedisPair(key: .bulk("masterauth"), value: .bulk("")),
        RedisPair(key: .bulk("auto-aof-rewrite-percentage"), value: .bulk("100")),
        RedisPair(key: .bulk("cluster-bus-port-protected-mode"), value: .bulk("yes")),
        RedisPair(key: .bulk("cluster-require-full-coverage"), value: .bulk("yes")),
        RedisPair(key: .bulk("aof-use-rdb-preamble"), value: .bulk("yes")),
        RedisPair(key: .bulk("search-enable-unstable-features"), value: .bulk("no")),
        RedisPair(key: .bulk("search-workers-priority-bias-threshold"), value: .bulk("1")),
        RedisPair(key: .bulk("pidfile"), value: .bulk("")),
        RedisPair(key: .bulk("search-_fallback-to-main-thread-when-block-client-unavailable"), value: .bulk("yes")),
        RedisPair(key: .bulk("repl-timeout"), value: .bulk("60")),
        RedisPair(key: .bulk("search-_numeric-ranges-parents"), value: .bulk("0")),
        RedisPair(key: .bulk("repl-diskless-sync-delay"), value: .bulk("5")),
        RedisPair(key: .bulk("auto-aof-rewrite-min-size"), value: .bulk("67108864")),
        RedisPair(key: .bulk("search-_disk-async-read-pool-size"), value: .bulk("16")),
        RedisPair(key: .bulk("dynamic-hz"), value: .bulk("yes")),
        RedisPair(key: .bulk("port"), value: .bulk("6379")),
        RedisPair(key: .bulk("hll-sparse-max-bytes"), value: .bulk("3000")),
        RedisPair(key: .bulk("bitmap-default-roaring"), value: .bulk("no")),
        RedisPair(key: .bulk("unixsocket"), value: .bulk("/tmp/redis.sock")),
        RedisPair(key: .bulk("search-_info-on-zero-indexes"), value: .bulk("no")),
        RedisPair(key: .bulk("zset-max-ziplist-value"), value: .bulk("64")),
    ])

    /// `CONFIG GET *` from Redis 6.2 (RESP2): a flat array, in the server’s order.
    static let redis62ConfigAll: RedisValue = .strings(
        "rdbchecksum",
        "yes",
        "daemonize",
        "no",
        "io-threads-do-reads",
        "no",
        "lua-replicate-commands",
        "yes",
        "always-show-logo",
        "no",
        "protected-mode",
        "no",
        "rdbcompression",
        "yes",
        "rdb-del-sync-files",
        "no",
        "activerehashing",
        "yes",
        "stop-writes-on-bgsave-error",
        "yes",
        "set-proc-title",
        "yes",
        "dynamic-hz",
        "yes",
        "lazyfree-lazy-eviction",
        "no",
        "lazyfree-lazy-expire",
        "no",
        "lazyfree-lazy-server-del",
        "no",
        "lazyfree-lazy-user-del",
        "no",
        "lazyfree-lazy-user-flush",
        "no",
        "repl-disable-tcp-nodelay",
        "no",
        "repl-diskless-sync",
        "no",
        "gopher-enabled",
        "no",
        "aof-rewrite-incremental-fsync",
        "yes",
        "no-appendfsync-on-rewrite",
        "no",
        "cluster-require-full-coverage",
        "yes",
        "rdb-save-incremental-fsync",
        "yes",
        "aof-load-truncated",
        "yes",
        "aof-use-rdb-preamble",
        "yes",
        "cluster-replica-no-failover",
        "no",
        "cluster-slave-no-failover",
        "no",
        "replica-lazy-flush",
        "no",
        "slave-lazy-flush",
        "no",
        "replica-serve-stale-data",
        "yes",
        "slave-serve-stale-data",
        "yes",
        "replica-read-only",
        "yes",
        "slave-read-only",
        "yes",
        "replica-ignore-maxmemory",
        "yes",
        "slave-ignore-maxmemory",
        "yes",
        "jemalloc-bg-thread",
        "yes",
        "activedefrag",
        "no",
        "syslog-enabled",
        "no",
        "cluster-enabled",
        "no",
        "appendonly",
        "no",
        "cluster-allow-reads-when-down",
        "no",
        "crash-log-enabled",
        "yes",
        "crash-memcheck-enabled",
        "yes",
        "use-exit-on-panic",
        "no",
        "disable-thp",
        "yes",
        "cluster-allow-replica-migration",
        "yes",
        "replica-announced",
        "yes",
        "lua-enable-deprecated-api",
        "no",
        "aclfile",
        "",
        "unixsocket",
        "",
        "pidfile",
        "",
        "replica-announce-ip",
        "",
        "slave-announce-ip",
        "",
        "masteruser",
        "",
        "cluster-announce-ip",
        "",
        "syslog-ident",
        "redis",
        "dbfilename",
        "dump.rdb",
        "appendfilename",
        "appendonly.aof",
        "server_cpulist",
        "",
        "bio_cpulist",
        "",
        "aof_rewrite_cpulist",
        "",
        "bgsave_cpulist",
        "",
        "ignore-warnings",
        "",
        "proc-title-template",
        "{title} {listen-addr} {server-mode}",
        "masterauth",
        "",
        "requirepass",
        "",
        "supervised",
        "no",
        "syslog-facility",
        "local0",
        "repl-diskless-load",
        "disabled",
        "loglevel",
        "notice",
        "maxmemory-policy",
        "noeviction",
        "appendfsync",
        "everysec",
        "oom-score-adj",
        "no",
        "acl-pubsub-default",
        "allchannels",
        "sanitize-dump-payload",
        "no",
        "databases",
        "16",
        "port",
        "6379",
        "io-threads",
        "1",
        "auto-aof-rewrite-percentage",
        "100",
        "cluster-replica-validity-factor",
        "10",
        "cluster-slave-validity-factor",
        "10",
        "list-max-ziplist-size",
        "-2",
        "tcp-keepalive",
        "300",
        "cluster-migration-barrier",
        "1",
        "active-defrag-cycle-min",
        "1",
        "active-defrag-cycle-max",
        "25",
        "active-defrag-threshold-lower",
        "10",
        "active-defrag-threshold-upper",
        "100",
        "lfu-log-factor",
        "10",
        "lfu-decay-time",
        "1",
        "replica-priority",
        "100",
        "slave-priority",
        "100",
        "repl-diskless-sync-delay",
        "5",
        "maxmemory-samples",
        "5",
        "maxmemory-eviction-tenacity",
        "10",
        "timeout",
        "0",
        "replica-announce-port",
        "0",
        "slave-announce-port",
        "0",
        "tcp-backlog",
        "511",
        "cluster-announce-bus-port",
        "0",
        "cluster-announce-port",
        "0",
        "cluster-announce-tls-port",
        "0",
        "repl-timeout",
        "60",
        "repl-ping-replica-period",
        "10",
        "repl-ping-slave-period",
        "10",
        "list-compress-depth",
        "0",
        "rdb-key-save-delay",
        "0",
        "key-load-delay",
        "0",
        "active-expire-effort",
        "1",
        "hz",
        "10",
        "min-replicas-to-write",
        "0",
        "min-slaves-to-write",
        "0",
        "min-replicas-max-lag",
        "10",
        "min-slaves-max-lag",
        "10",
        "maxclients",
        "10000",
        "active-defrag-max-scan-fields",
        "1000",
        "slowlog-max-len",
        "128",
        "acllog-max-len",
        "128",
        "lua-time-limit",
        "5000",
        "cluster-node-timeout",
        "15000",
        "slowlog-log-slower-than",
        "10000",
        "latency-monitor-threshold",
        "0",
        "proto-max-bulk-len",
        "536870912",
        "stream-node-max-entries",
        "100",
        "repl-backlog-size",
        "1048576",
        "maxmemory",
        "0",
        "hash-max-ziplist-entries",
        "512",
        "set-max-intset-entries",
        "512",
        "zset-max-ziplist-entries",
        "128",
        "active-defrag-ignore-bytes",
        "104857600",
        "hash-max-ziplist-value",
        "64",
        "stream-node-max-bytes",
        "4096",
        "zset-max-ziplist-value",
        "64",
        "hll-sparse-max-bytes",
        "3000",
        "tracking-table-max-keys",
        "1000000",
        "client-query-buffer-limit",
        "1073741824",
        "repl-backlog-ttl",
        "3600",
        "auto-aof-rewrite-min-size",
        "67108864",
        "tls-port",
        "0",
        "tls-session-cache-size",
        "20480",
        "tls-session-cache-timeout",
        "300",
        "tls-cluster",
        "no",
        "tls-replication",
        "no",
        "tls-auth-clients",
        "yes",
        "tls-prefer-server-ciphers",
        "no",
        "tls-session-caching",
        "yes",
        "tls-cert-file",
        "",
        "tls-key-file",
        "",
        "tls-key-file-pass",
        "",
        "tls-client-cert-file",
        "",
        "tls-client-key-file",
        "",
        "tls-client-key-file-pass",
        "",
        "tls-dh-params-file",
        "",
        "tls-ca-cert-file",
        "",
        "tls-ca-cert-dir",
        "",
        "tls-protocols",
        "",
        "tls-ciphers",
        "",
        "tls-ciphersuites",
        "",
        "logfile",
        "",
        "watchdog-period",
        "0",
        "dir",
        "/data",
        "save",
        "3600 1 300 100 60 10000",
        "client-output-buffer-limit",
        "normal 0 0 0 slave 268435456 67108864 60 pubsub 33554432 8388608 60",
        "unixsocketperm",
        "0",
        "slaveof",
        "",
        "notify-keyspace-events",
        "",
        "bind",
        "",
        "oom-score-adj-values",
        "0 200 800")

    /// `CLUSTER SHARDS` from a Redis 8.12 cluster of three primaries with a replica each (RESP2).
    static let cluster8Shards: RedisValue = .array([
        .array([
            .bulk("slots"),
            .array([.integer(5461), .integer(10922)]),
            .bulk("nodes"),
            .array([
                .array([
                    .bulk("id"),
                    .bulk("d01618d86ccb328156ed2f9ec1cb793de1c2c8ba"),
                    .bulk("port"),
                    .integer(6379),
                    .bulk("ip"),
                    .bulk("172.18.0.7"),
                    .bulk("endpoint"),
                    .bulk("172.18.0.7"),
                    .bulk("hostname"),
                    .bulk("c8-2"),
                    .bulk("role"),
                    .bulk("master"),
                    .bulk("replication-offset"),
                    .integer(297),
                    .bulk("health"),
                    .bulk("online"),
                ]),
                .array([
                    .bulk("id"),
                    .bulk("43c1a0b2ab6625ad03b7f87f80be64a1336da159"),
                    .bulk("port"),
                    .integer(6379),
                    .bulk("ip"),
                    .bulk("172.18.0.11"),
                    .bulk("endpoint"),
                    .bulk("172.18.0.11"),
                    .bulk("hostname"),
                    .bulk("c8-6"),
                    .bulk("role"),
                    .bulk("replica"),
                    .bulk("replication-offset"),
                    .integer(297),
                    .bulk("health"),
                    .bulk("online"),
                ]),
            ]),
        ]),
        .array([
            .bulk("slots"),
            .array([.integer(0), .integer(5460)]),
            .bulk("nodes"),
            .array([
                .array([
                    .bulk("id"),
                    .bulk("04c59b516db51a6d9f3cb33d0a25a25d708a0b00"),
                    .bulk("port"),
                    .integer(6379),
                    .bulk("ip"),
                    .bulk("172.18.0.6"),
                    .bulk("endpoint"),
                    .bulk("172.18.0.6"),
                    .bulk("hostname"),
                    .bulk("c8-1"),
                    .bulk("role"),
                    .bulk("master"),
                    .bulk("replication-offset"),
                    .integer(224),
                    .bulk("health"),
                    .bulk("online"),
                ]),
                .array([
                    .bulk("id"),
                    .bulk("a5ff74a011a9831d0b1eb9b0cdef4ec3d973ae61"),
                    .bulk("port"),
                    .integer(6379),
                    .bulk("ip"),
                    .bulk("172.18.0.10"),
                    .bulk("endpoint"),
                    .bulk("172.18.0.10"),
                    .bulk("hostname"),
                    .bulk("c8-5"),
                    .bulk("role"),
                    .bulk("replica"),
                    .bulk("replication-offset"),
                    .integer(224),
                    .bulk("health"),
                    .bulk("online"),
                ]),
            ]),
        ]),
        .array([
            .bulk("slots"),
            .array([.integer(10923), .integer(16383)]),
            .bulk("nodes"),
            .array([
                .array([
                    .bulk("id"),
                    .bulk("d10aa59f0cd2b466a4965b8544bc4937f69bd53c"),
                    .bulk("port"),
                    .integer(6379),
                    .bulk("ip"),
                    .bulk("172.18.0.8"),
                    .bulk("endpoint"),
                    .bulk("172.18.0.8"),
                    .bulk("hostname"),
                    .bulk("c8-3"),
                    .bulk("role"),
                    .bulk("master"),
                    .bulk("replication-offset"),
                    .integer(268),
                    .bulk("health"),
                    .bulk("online"),
                ]),
                .array([
                    .bulk("id"),
                    .bulk("fee2c0fcf4e468d61c2d61cebb370ff0231cfe64"),
                    .bulk("port"),
                    .integer(6379),
                    .bulk("ip"),
                    .bulk("172.18.0.9"),
                    .bulk("endpoint"),
                    .bulk("172.18.0.9"),
                    .bulk("hostname"),
                    .bulk("c8-4"),
                    .bulk("role"),
                    .bulk("replica"),
                    .bulk("replication-offset"),
                    .integer(268),
                    .bulk("health"),
                    .bulk("online"),
                ]),
            ]),
        ]),
    ])

    /// `CLUSTER SHARDS` from the same cluster on a RESP3 connection.
    static let cluster8ShardsRESP3: RedisValue = .array([
        .map([
            RedisPair(key: .bulk("slots"), value: .array([.integer(5461), .integer(10922)])),
            RedisPair(key: .bulk("nodes"), value: .array([
                .map([
                    RedisPair(key: .bulk("id"), value: .bulk("d01618d86ccb328156ed2f9ec1cb793de1c2c8ba")),
                    RedisPair(key: .bulk("port"), value: .integer(6379)),
                    RedisPair(key: .bulk("ip"), value: .bulk("172.18.0.7")),
                    RedisPair(key: .bulk("endpoint"), value: .bulk("172.18.0.7")),
                    RedisPair(key: .bulk("hostname"), value: .bulk("c8-2")),
                    RedisPair(key: .bulk("role"), value: .bulk("master")),
                    RedisPair(key: .bulk("replication-offset"), value: .integer(325)),
                    RedisPair(key: .bulk("health"), value: .bulk("online")),
                ]),
                .map([
                    RedisPair(key: .bulk("id"), value: .bulk("43c1a0b2ab6625ad03b7f87f80be64a1336da159")),
                    RedisPair(key: .bulk("port"), value: .integer(6379)),
                    RedisPair(key: .bulk("ip"), value: .bulk("172.18.0.11")),
                    RedisPair(key: .bulk("endpoint"), value: .bulk("172.18.0.11")),
                    RedisPair(key: .bulk("hostname"), value: .bulk("c8-6")),
                    RedisPair(key: .bulk("role"), value: .bulk("replica")),
                    RedisPair(key: .bulk("replication-offset"), value: .integer(325)),
                    RedisPair(key: .bulk("health"), value: .bulk("online")),
                ]),
            ])),
        ]),
        .map([
            RedisPair(key: .bulk("slots"), value: .array([.integer(0), .integer(5460)])),
            RedisPair(key: .bulk("nodes"), value: .array([
                .map([
                    RedisPair(key: .bulk("id"), value: .bulk("04c59b516db51a6d9f3cb33d0a25a25d708a0b00")),
                    RedisPair(key: .bulk("port"), value: .integer(6379)),
                    RedisPair(key: .bulk("ip"), value: .bulk("172.18.0.6")),
                    RedisPair(key: .bulk("endpoint"), value: .bulk("172.18.0.6")),
                    RedisPair(key: .bulk("hostname"), value: .bulk("c8-1")),
                    RedisPair(key: .bulk("role"), value: .bulk("master")),
                    RedisPair(key: .bulk("replication-offset"), value: .integer(252)),
                    RedisPair(key: .bulk("health"), value: .bulk("online")),
                ]),
                .map([
                    RedisPair(key: .bulk("id"), value: .bulk("a5ff74a011a9831d0b1eb9b0cdef4ec3d973ae61")),
                    RedisPair(key: .bulk("port"), value: .integer(6379)),
                    RedisPair(key: .bulk("ip"), value: .bulk("172.18.0.10")),
                    RedisPair(key: .bulk("endpoint"), value: .bulk("172.18.0.10")),
                    RedisPair(key: .bulk("hostname"), value: .bulk("c8-5")),
                    RedisPair(key: .bulk("role"), value: .bulk("replica")),
                    RedisPair(key: .bulk("replication-offset"), value: .integer(238)),
                    RedisPair(key: .bulk("health"), value: .bulk("online")),
                ]),
            ])),
        ]),
        .map([
            RedisPair(key: .bulk("slots"), value: .array([.integer(10923), .integer(16383)])),
            RedisPair(key: .bulk("nodes"), value: .array([
                .map([
                    RedisPair(key: .bulk("id"), value: .bulk("d10aa59f0cd2b466a4965b8544bc4937f69bd53c")),
                    RedisPair(key: .bulk("port"), value: .integer(6379)),
                    RedisPair(key: .bulk("ip"), value: .bulk("172.18.0.8")),
                    RedisPair(key: .bulk("endpoint"), value: .bulk("172.18.0.8")),
                    RedisPair(key: .bulk("hostname"), value: .bulk("c8-3")),
                    RedisPair(key: .bulk("role"), value: .bulk("master")),
                    RedisPair(key: .bulk("replication-offset"), value: .integer(296)),
                    RedisPair(key: .bulk("health"), value: .bulk("online")),
                ]),
                .map([
                    RedisPair(key: .bulk("id"), value: .bulk("fee2c0fcf4e468d61c2d61cebb370ff0231cfe64")),
                    RedisPair(key: .bulk("port"), value: .integer(6379)),
                    RedisPair(key: .bulk("ip"), value: .bulk("172.18.0.9")),
                    RedisPair(key: .bulk("endpoint"), value: .bulk("172.18.0.9")),
                    RedisPair(key: .bulk("hostname"), value: .bulk("c8-4")),
                    RedisPair(key: .bulk("role"), value: .bulk("replica")),
                    RedisPair(key: .bulk("replication-offset"), value: .integer(296)),
                    RedisPair(key: .bulk("health"), value: .bulk("online")),
                ]),
            ])),
        ]),
    ])

    /// `CLUSTER NODES` from the Redis 8.12 cluster: addresses carry host names.
    static let cluster8Nodes: RedisValue = .bulk(Self.cluster8NodesText)

    /// `CLUSTER NODES` from the first primary while it migrates slot 100 to the second.
    static let cluster8NodesMigrating: RedisValue = .bulk(Self.cluster8NodesMigratingText)

    /// `CLUSTER NODES` from the second primary while it imports slot 100.
    static let cluster8NodesImporting: RedisValue = .bulk(Self.cluster8NodesImportingText)

    /// `CLUSTER INFO` from the Redis 8.12 cluster.
    static let cluster8Info: RedisValue = .bulk(Self.cluster8InfoText)

    /// `INFO` from node 1 of the Redis 8.12 cluster, a primary.
    static let cluster8InfoNode1: RedisValue = .bulk(Self.cluster8InfoNode1Text)

    /// `DBSIZE` from node 1 of the Redis 8.12 cluster.
    static let cluster8DBSizeNode1: RedisValue = .integer(0)

    /// `INFO` from node 2 of the Redis 8.12 cluster, a primary.
    static let cluster8InfoNode2: RedisValue = .bulk(Self.cluster8InfoNode2Text)

    /// `DBSIZE` from node 2 of the Redis 8.12 cluster.
    static let cluster8DBSizeNode2: RedisValue = .integer(2)

    /// `INFO` from node 3 of the Redis 8.12 cluster, a primary.
    static let cluster8InfoNode3: RedisValue = .bulk(Self.cluster8InfoNode3Text)

    /// `DBSIZE` from node 3 of the Redis 8.12 cluster.
    static let cluster8DBSizeNode3: RedisValue = .integer(1)

    /// `INFO` from node 4 of the Redis 8.12 cluster, a replica.
    static let cluster8InfoNode4: RedisValue = .bulk(Self.cluster8InfoNode4Text)

    /// `DBSIZE` from node 4 of the Redis 8.12 cluster.
    static let cluster8DBSizeNode4: RedisValue = .integer(1)

    /// `INFO` from node 5 of the Redis 8.12 cluster, a replica.
    static let cluster8InfoNode5: RedisValue = .bulk(Self.cluster8InfoNode5Text)

    /// `DBSIZE` from node 5 of the Redis 8.12 cluster.
    static let cluster8DBSizeNode5: RedisValue = .integer(0)

    /// `INFO` from node 6 of the Redis 8.12 cluster, a replica.
    static let cluster8InfoNode6: RedisValue = .bulk(Self.cluster8InfoNode6Text)

    /// `DBSIZE` from node 6 of the Redis 8.12 cluster.
    static let cluster8DBSizeNode6: RedisValue = .integer(2)

    /// `CLUSTER NODES` from a Redis 6.2 cluster of three primaries, one with a replica.
    static let cluster62Nodes: RedisValue = .bulk(Self.cluster62NodesText)

    /// `CLUSTER NODES` from the Redis 6.2 cluster after its replica stopped.
    static let cluster62NodesFailed: RedisValue = .bulk(Self.cluster62NodesFailedText)

    /// `CLUSTER INFO` from the Redis 6.2 cluster.
    static let cluster62Info: RedisValue = .bulk(Self.cluster62InfoText)

    /// `INFO` from the Redis 6.2 cluster’s first primary.
    static let cluster62InfoPrimary: RedisValue = .bulk(Self.cluster62InfoPrimaryText)

    /// `INFO` from the Redis 6.2 cluster’s replica.
    static let cluster62InfoReplica: RedisValue = .bulk(Self.cluster62InfoReplicaText)

    // MARK: Text

    static let redis8InfoText = crlf(#"""
        # Server
        redis_version:8.12.0
        redis_git_sha1:00000000
        redis_git_dirty:1
        redis_build_id:fd830cb91781c231
        redis_mode:standalone
        os:Linux 6.10.14-linuxkit aarch64
        arch_bits:64
        monotonic_clock:ARM CNTVCT @ 24 ticks/us
        multiplexing_api:epoll
        atomicvar_api:c11-builtin
        gcc_version:14.2.0
        process_id:1
        process_supervised:no
        run_id:85d388fd04fd07b9d501ddd9ff3ab28399532fe1
        tcp_port:6379
        server_time_usec:1795886046106555
        uptime_in_seconds:71
        uptime_in_days:0
        hz:10
        configured_hz:10
        lru_clock:723934
        executable:/data/redis-server
        config_file:
        io_threads_active:1
        listener0:name=tcp,bind=*,bind=-::*,port=6379
        listener2:name=unix,bind=/tmp/redis.sock

        # Clients
        connected_clients:1
        cluster_connections:0
        maxclients:10000
        client_recent_max_input_buffer:16
        client_recent_max_output_buffer:0
        blocked_clients:0
        tracking_clients:0
        pubsub_clients:0
        watching_clients:0
        clients_in_timeout_table:0
        active_clients:1
        total_watched_keys:0
        total_blocking_keys:0
        total_blocking_keys_on_nokey:0

        # Memory
        used_memory:2044368
        used_memory_human:1.95M
        used_memory_rss:32202752
        used_memory_rss_human:30.71M
        used_memory_peak:2044784
        used_memory_peak_human:1.95M
        used_memory_peak_time:1795886046
        used_memory_peak_perc:100.12%
        used_memory_overhead:1814048
        used_memory_startup:1725464
        used_memory_dataset:230320
        used_memory_dataset_perc:72.22%
        allocator_allocated:23151104
        allocator_active:28770304
        allocator_resident:32505856
        allocator_muzzy:0
        total_system_memory:8217190400
        total_system_memory_human:7.65G
        used_memory_lua:32768
        used_memory_vm_eval:32768
        used_memory_lua_human:32.00K
        used_memory_scripts_eval:0
        number_of_cached_scripts:0
        number_of_functions:0
        number_of_libraries:0
        used_memory_vm_functions:34816
        used_memory_vm_total:67584
        used_memory_vm_total_human:66.00K
        used_memory_functions:192
        used_memory_hash_templates:80
        used_memory_scripts:192
        used_memory_scripts_human:192B
        maxmemory:0
        maxmemory_human:0B
        maxmemory_policy:noeviction
        allocator_frag_ratio:1.29
        allocator_frag_bytes:3791296
        allocator_rss_ratio:1.13
        allocator_rss_bytes:3735552
        rss_overhead_ratio:0.99
        rss_overhead_bytes:-303104
        mem_fragmentation_ratio:18.44
        mem_fragmentation_bytes:30456648
        mem_not_counted_for_evict:0
        mem_replication_backlog:0
        mem_total_replication_buffers:0
        mem_replica_full_sync_buffer:0
        mem_clients_slaves:0
        mem_clients_normal:17680
        mem_clients_normal_shared:0
        mem_clients_normal_unshared:0
        mem_cluster_slot_migration_output_buffer:0
        mem_cluster_slot_migration_input_buffer:0
        mem_cluster_slot_migration_input_buffer_peak:0
        mem_cluster_links:0
        mem_aof_buffer:0
        mem_allocator:jemalloc-5.3.0
        mem_overhead_db_hashtable_rehashing:0
        active_defrag_running:0
        lazyfree_pending_objects:0
        lazyfreed_objects:0

        # Persistence
        loading:0
        async_loading:0
        current_cow_peak:0
        current_cow_size:0
        current_cow_size_age:0
        current_fork_perc:0.00
        current_save_keys_processed:0
        current_save_keys_total:0
        rdb_changes_since_last_save:16
        rdb_bgsave_in_progress:0
        rdb_last_save_time:1795886046
        rdb_last_bgsave_status:ok
        rdb_last_bgsave_time_sec:-1
        rdb_current_bgsave_time_sec:-1
        rdb_saves:0
        rdb_saves_consecutive_failures:0
        rdb_last_cow_size:0
        rdb_last_load_keys_expired:0
        rdb_last_load_keys_loaded:0
        aof_enabled:0
        aof_rewrite_in_progress:0
        aof_rewrite_scheduled:0
        aof_last_rewrite_time_sec:-1
        aof_current_rewrite_time_sec:-1
        aof_last_bgrewrite_status:ok
        aof_rewrites:0
        aof_rewrites_consecutive_failures:0
        aof_last_write_status:ok
        aof_last_cow_size:0
        backup_in_progress:0
        module_fork_in_progress:0
        module_fork_last_cow_size:0

        # Threads
        io_thread_0:clients=0,reads=0,writes=0
        io_thread_1:clients=1,reads=20,writes=18

        # Stats
        total_connections_received:2
        total_commands_processed:25
        instantaneous_ops_per_sec:0
        total_net_input_bytes:750
        total_net_output_bytes:772
        total_net_repl_input_bytes:0
        total_net_repl_output_bytes:0
        instantaneous_input_kbps:0.00
        instantaneous_output_kbps:0.00
        instantaneous_input_repl_kbps:0.00
        instantaneous_output_repl_kbps:0.00
        rejected_connections:0
        sync_full:0
        sync_partial_ok:0
        sync_partial_err:0
        expired_subkeys:0
        expired_subkeys_active:0
        expired_keys:0
        expired_keys_active:0
        expired_stale_perc:0.00
        expired_time_cap_reached_count:0
        expire_cycle_cpu_milliseconds:1
        evicted_keys:0
        blessed_keys:0
        evicted_clients:0
        evicted_scripts:0
        total_eviction_exceeded_time:0
        current_eviction_exceeded_time:0
        keyspace_hits:0
        keyspace_misses:0
        pubsub_channels:0
        pubsub_patterns:0
        pubsubshard_channels:0
        latest_fork_usec:0
        total_forks:0
        migrate_cached_sockets:0
        slave_expires_tracked_keys:0
        active_defrag_hits:0
        active_defrag_misses:0
        active_defrag_key_hits:0
        active_defrag_key_misses:0
        total_active_defrag_time:0
        current_active_defrag_time:0
        tracking_total_keys:0
        tracking_total_items:0
        tracking_total_prefixes:0
        unexpected_error_replies:0
        total_error_replies:0
        dump_payload_sanitizations:0
        total_reads_processed:20
        total_writes_processed:18
        io_threaded_reads_processed:20
        io_threaded_writes_processed:18
        io_threaded_total_prefetch_batches:0
        io_threaded_total_prefetch_entries:0
        client_query_buffer_limit_disconnections:0
        client_output_buffer_limit_disconnections:0
        reply_buffer_shrinks:0
        reply_buffer_expands:0
        eventloop_cycles:690
        eventloop_duration_sum:157314
        eventloop_duration_cmd_sum:4384
        instantaneous_eventloop_cycles_per_sec:8
        instantaneous_eventloop_duration_usec:716
        eventloop_cycles_with_clients_processing:18
        total_client_processing_events:20
        avg_pipeline_length_sum:19
        avg_pipeline_length_cnt:19
        avg_pipeline_length:1.00
        slowlog_commands_count:0
        slowlog_commands_time_ms_max:0.00
        slowlog_commands_time_ms_sum:0.00
        slow_command_off_cpu_events:0
        eventloop_off_cpu_events:0
        hash_templates:0
        hash_template_keys:0
        acl_access_denied_auth:0
        acl_access_denied_cmd:0
        acl_access_denied_key:0
        acl_access_denied_channel:0
        acl_access_denied_tls_cert:0

        # Replication
        role:master
        connected_slaves:0
        master_failover_state:no-failover
        master_replid:201c4ebc1e645c05d11e6aec79aa0c4653754070
        master_replid2:0000000000000000000000000000000000000000
        master_repl_offset:0
        second_repl_offset:-1
        repl_backlog_active:0
        repl_backlog_size:1048576
        repl_backlog_first_byte_offset:0
        repl_backlog_histlen:0

        # CPU
        used_cpu_sys:0.078316
        used_cpu_user:0.163645
        used_cpu_sys_children:0.002577
        used_cpu_user_children:0.006193
        used_cpu_sys_main_thread:0.064179
        used_cpu_user_main_thread:0.147842

        # Hotkeys

        # Modules
        module:name=timeseries,ver=81200,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors]
        module:name=search,ver=81201,api=1,filters=0,usedby=[],using=[ReJSON],options=[handle-io-errors]
        module:name=vectorset,ver=1,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors|handle-repl-async-load]
        module:name=bf,ver=81200,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors]
        module:name=ReJSON,ver=81200,api=1,filters=0,usedby=[search],using=[],options=[handle-io-errors]

        # Errorstats

        # Cluster
        cluster_enabled:0

        # Keyspace
        db0:keys=8,expires=1,avg_ttl=0,subexpiry=0
        db1:keys=1,expires=1,avg_ttl=0,subexpiry=0
        db3:keys=1,expires=0,avg_ttl=0,subexpiry=0

        # Keysizes
        db0_distrib_strings_sizes:1=1,2=1,4=1
        db0_distrib_lists_items:2=1
        db0_distrib_sets_items:2=1
        db0_distrib_zsets_items:2=1
        db0_distrib_hashes_items:2=1
        db0_distrib_streams_items:1=1
        db1_distrib_strings_sizes:1=1
        db3_distrib_strings_sizes:1=1

        """#)

    static let redis8InfoLaterText = crlf(#"""
        # Server
        redis_version:8.12.0
        redis_git_sha1:00000000
        redis_git_dirty:1
        redis_build_id:fd830cb91781c231
        redis_mode:standalone
        os:Linux 6.10.14-linuxkit aarch64
        arch_bits:64
        monotonic_clock:ARM CNTVCT @ 24 ticks/us
        multiplexing_api:epoll
        atomicvar_api:c11-builtin
        gcc_version:14.2.0
        process_id:1
        process_supervised:no
        run_id:85d388fd04fd07b9d501ddd9ff3ab28399532fe1
        tcp_port:6379
        server_time_usec:1795886047750180
        uptime_in_seconds:72
        uptime_in_days:0
        hz:10
        configured_hz:10
        lru_clock:723935
        executable:/data/redis-server
        config_file:
        io_threads_active:1
        listener0:name=tcp,bind=*,bind=-::*,port=6379
        listener2:name=unix,bind=/tmp/redis.sock

        # Clients
        connected_clients:5
        cluster_connections:0
        maxclients:10000
        client_recent_max_input_buffer:51
        client_recent_max_output_buffer:0
        blocked_clients:0
        tracking_clients:0
        pubsub_clients:1
        watching_clients:0
        clients_in_timeout_table:0
        active_clients:4
        total_watched_keys:0
        total_blocking_keys:0
        total_blocking_keys_on_nokey:0

        # Memory
        used_memory:3234656
        used_memory_human:3.08M
        used_memory_rss:33513472
        used_memory_rss_human:31.96M
        used_memory_peak:3242424
        used_memory_peak_human:3.09M
        used_memory_peak_time:1795886047
        used_memory_peak_perc:99.76%
        used_memory_overhead:1824976
        used_memory_startup:1725464
        used_memory_dataset:1409680
        used_memory_dataset_perc:93.41%
        allocator_allocated:31569632
        allocator_active:39256064
        allocator_resident:43188224
        allocator_muzzy:0
        total_system_memory:8217190400
        total_system_memory_human:7.65G
        used_memory_lua:34816
        used_memory_vm_eval:34816
        used_memory_lua_human:34.00K
        used_memory_scripts_eval:200
        number_of_cached_scripts:1
        number_of_functions:0
        number_of_libraries:0
        used_memory_vm_functions:34816
        used_memory_vm_total:69632
        used_memory_vm_total_human:68.00K
        used_memory_functions:192
        used_memory_hash_templates:80
        used_memory_scripts:392
        used_memory_scripts_human:392B
        maxmemory:0
        maxmemory_human:0B
        maxmemory_policy:noeviction
        allocator_frag_ratio:1.26
        allocator_frag_bytes:5709920
        allocator_rss_ratio:1.10
        allocator_rss_bytes:3932160
        rss_overhead_ratio:0.78
        rss_overhead_bytes:-9674752
        mem_fragmentation_ratio:12.76
        mem_fragmentation_bytes:30887936
        mem_not_counted_for_evict:0
        mem_replication_backlog:0
        mem_total_replication_buffers:0
        mem_replica_full_sync_buffer:0
        mem_clients_slaves:0
        mem_clients_normal:25944
        mem_clients_normal_shared:0
        mem_clients_normal_unshared:0
        mem_cluster_slot_migration_output_buffer:0
        mem_cluster_slot_migration_input_buffer:0
        mem_cluster_slot_migration_input_buffer_peak:0
        mem_cluster_links:0
        mem_aof_buffer:0
        mem_allocator:jemalloc-5.3.0
        mem_overhead_db_hashtable_rehashing:0
        active_defrag_running:0
        lazyfree_pending_objects:0
        lazyfreed_objects:0

        # Persistence
        loading:0
        async_loading:0
        current_cow_peak:0
        current_cow_size:0
        current_cow_size_age:0
        current_fork_perc:0.00
        current_save_keys_processed:0
        current_save_keys_total:0
        rdb_changes_since_last_save:67
        rdb_bgsave_in_progress:0
        rdb_last_save_time:1795886046
        rdb_last_bgsave_status:ok
        rdb_last_bgsave_time_sec:-1
        rdb_current_bgsave_time_sec:-1
        rdb_saves:0
        rdb_saves_consecutive_failures:0
        rdb_last_cow_size:0
        rdb_last_load_keys_expired:0
        rdb_last_load_keys_loaded:0
        aof_enabled:0
        aof_rewrite_in_progress:0
        aof_rewrite_scheduled:0
        aof_last_rewrite_time_sec:-1
        aof_current_rewrite_time_sec:-1
        aof_last_bgrewrite_status:ok
        aof_rewrites:0
        aof_rewrites_consecutive_failures:0
        aof_last_write_status:ok
        aof_last_cow_size:0
        backup_in_progress:0
        module_fork_in_progress:0
        module_fork_last_cow_size:0

        # Threads
        io_thread_0:clients=1,reads=11,writes=28
        io_thread_1:clients=4,reads=116,writes=108

        # Stats
        total_connections_received:11
        total_commands_processed:122
        instantaneous_ops_per_sec:44
        total_net_input_bytes:4916
        total_net_output_bytes:53062
        total_net_repl_input_bytes:0
        total_net_repl_output_bytes:0
        instantaneous_input_kbps:2.03
        instantaneous_output_kbps:16.11
        instantaneous_input_repl_kbps:0.00
        instantaneous_output_repl_kbps:0.00
        rejected_connections:0
        sync_full:0
        sync_partial_ok:0
        sync_partial_err:0
        expired_subkeys:0
        expired_subkeys_active:0
        expired_keys:0
        expired_keys_active:0
        expired_stale_perc:0.00
        expired_time_cap_reached_count:0
        expire_cycle_cpu_milliseconds:1
        evicted_keys:0
        blessed_keys:0
        evicted_clients:0
        evicted_scripts:0
        total_eviction_exceeded_time:0
        current_eviction_exceeded_time:0
        keyspace_hits:9
        keyspace_misses:2
        pubsub_channels:1
        pubsub_patterns:0
        pubsubshard_channels:0
        latest_fork_usec:0
        total_forks:0
        migrate_cached_sockets:0
        slave_expires_tracked_keys:0
        active_defrag_hits:0
        active_defrag_misses:0
        active_defrag_key_hits:0
        active_defrag_key_misses:0
        total_active_defrag_time:0
        current_active_defrag_time:0
        tracking_total_keys:0
        tracking_total_items:0
        tracking_total_prefixes:0
        unexpected_error_replies:0
        total_error_replies:7
        dump_payload_sanitizations:0
        total_reads_processed:127
        total_writes_processed:136
        io_threaded_reads_processed:116
        io_threaded_writes_processed:108
        io_threaded_total_prefetch_batches:0
        io_threaded_total_prefetch_entries:0
        client_query_buffer_limit_disconnections:0
        client_output_buffer_limit_disconnections:0
        reply_buffer_shrinks:6
        reply_buffer_expands:0
        eventloop_cycles:835
        eventloop_duration_sum:168438
        eventloop_duration_cmd_sum:5599
        instantaneous_eventloop_cycles_per_sec:72
        instantaneous_eventloop_duration_usec:189
        eventloop_cycles_with_clients_processing:120
        total_client_processing_events:122
        avg_pipeline_length_sum:121
        avg_pipeline_length_cnt:121
        avg_pipeline_length:1.00
        slowlog_commands_count:6
        slowlog_commands_time_ms_max:0.01
        slowlog_commands_time_ms_sum:0.02
        slow_command_off_cpu_events:0
        eventloop_off_cpu_events:0
        hash_templates:0
        hash_template_keys:0
        acl_access_denied_auth:0
        acl_access_denied_cmd:5
        acl_access_denied_key:0
        acl_access_denied_channel:0
        acl_access_denied_tls_cert:0

        # Replication
        role:master
        connected_slaves:0
        master_failover_state:no-failover
        master_replid:201c4ebc1e645c05d11e6aec79aa0c4653754070
        master_replid2:0000000000000000000000000000000000000000
        master_repl_offset:0
        second_repl_offset:-1
        repl_backlog_active:0
        repl_backlog_size:1048576
        repl_backlog_first_byte_offset:0
        repl_backlog_histlen:0

        # CPU
        used_cpu_sys:0.082914
        used_cpu_user:0.176644
        used_cpu_sys_children:0.002577
        used_cpu_user_children:0.006193
        used_cpu_sys_main_thread:0.067108
        used_cpu_user_main_thread:0.157762

        # Hotkeys

        # Modules
        module:name=timeseries,ver=81200,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors]
        module:name=search,ver=81201,api=1,filters=0,usedby=[],using=[ReJSON],options=[handle-io-errors]
        module:name=vectorset,ver=1,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors|handle-repl-async-load]
        module:name=bf,ver=81200,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors]
        module:name=ReJSON,ver=81200,api=1,filters=0,usedby=[search],using=[],options=[handle-io-errors]

        # Errorstats
        errorstat_ERR:count=2
        errorstat_NOPERM:count=5

        # Cluster
        cluster_enabled:0

        # Keyspace
        db0:keys=16,expires=1,avg_ttl=3599862,subexpiry=0
        db1:keys=1,expires=1,avg_ttl=899745,subexpiry=0
        db3:keys=4,expires=0,avg_ttl=0,subexpiry=0

        # Keysizes
        db0_distrib_strings_sizes:1=3,2=2,4=2,16=1
        db0_distrib_lists_items:2=1
        db0_distrib_sets_items:2=1
        db0_distrib_zsets_items:2=1
        db0_distrib_hashes_items:2=1
        db0_distrib_streams_items:1=1
        db1_distrib_strings_sizes:1=1
        db3_distrib_strings_sizes:1=1,128=1
        db3_distrib_lists_items:32=1
        db3_distrib_hashes_items:1=1

        """#)

    static let redis8ClientListText = #"""
        id=12 addr=172.17.0.1:59874 laddr=172.17.0.11:6379 fd=26 name= age=0 idle=0 flags=N db=0 sub=0 psub=0 ssub=0 multi=-1 watch=0 qbuf=0 qbuf-free=0 argv-mem=10 multi-mem=0 rbs=16384 rbp=7459 obl=0 oll=0 omem=0 omem-shared=0 omem-unshared=0 tot-mem=17690 events=r cmd=client|list user=default redir=-1 resp=2 lib-name= lib-ver= io-thread=1 tot-net-in=1194 tot-net-out=8868 tot-cmds=27 read-events=28 avg-pipeline-len-sum=28 avg-pipeline-len-cnt=28
        id=13 addr=172.17.0.1:59880 laddr=172.17.0.11:6379 fd=27 name= age=0 idle=0 flags=N db=0 sub=0 psub=0 ssub=0 multi=-1 watch=0 qbuf=0 qbuf-free=0 argv-mem=0 multi-mem=0 rbs=16384 rbp=7466 obl=0 oll=0 omem=0 omem-shared=0 omem-unshared=0 tot-mem=17664 events=r cmd=config|get user=default redir=-1 resp=3 lib-name= lib-ver= io-thread=1 tot-net-in=93 tot-net-out=9012 tot-cmds=4 read-events=4 avg-pipeline-len-sum=4 avg-pipeline-len-cnt=4
        id=15 addr=172.17.0.1:59890 laddr=172.17.0.11:6379 fd=28 name=pug-app age=0 idle=0 flags=N db=3 sub=0 psub=0 ssub=0 multi=-1 watch=0 qbuf=0 qbuf-free=0 argv-mem=0 multi-mem=0 rbs=16384 rbp=5 obl=0 oll=0 omem=0 omem-shared=0 omem-unshared=0 tot-mem=17664 events=r cmd=select user=default redir=-1 resp=2 lib-name=puglib lib-ver=1.2.3 io-thread=1 tot-net-in=173 tot-net-out=20 tot-cmds=4 read-events=4 avg-pipeline-len-sum=4 avg-pipeline-len-cnt=4
        id=16 addr=172.17.0.1:59900 laddr=172.17.0.11:6379 fd=29 name=pug-listener age=0 idle=0 flags=P db=0 sub=1 psub=0 ssub=0 multi=-1 watch=0 qbuf=0 qbuf-free=0 argv-mem=0 multi-mem=0 rbs=16384 rbp=38 obl=0 oll=0 omem=0 omem-shared=0 omem-unshared=0 tot-mem=17752 events=r cmd=subscribe user=default redir=-1 resp=2 lib-name= lib-ver= io-thread=0 tot-net-in=82 tot-net-out=43 tot-cmds=2 read-events=2 avg-pipeline-len-sum=2 avg-pipeline-len-cnt=2
        id=17 addr=172.17.0.1:59902 laddr=172.17.0.11:6379 fd=30 name= age=0 idle=0 flags=x db=0 sub=0 psub=0 ssub=0 multi=1 watch=0 qbuf=0 qbuf-free=0 argv-mem=0 multi-mem=5 rbs=16384 rbp=9 obl=0 oll=0 omem=0 omem-shared=0 omem-unshared=0 tot-mem=17829 events=r cmd=set user=default redir=-1 resp=2 lib-name= lib-ver= io-thread=1 tot-net-in=42 tot-net-out=14 tot-cmds=1 read-events=2 avg-pipeline-len-sum=2 avg-pipeline-len-cnt=2

        """#

    static let redis8ClientInfoText = #"""
        id=15 addr=172.17.0.1:59890 laddr=172.17.0.11:6379 fd=28 name=pug-app age=0 idle=0 flags=N db=3 sub=0 psub=0 ssub=0 multi=-1 watch=0 qbuf=0 qbuf-free=0 argv-mem=10 multi-mem=0 rbs=16384 rbp=5 obl=0 oll=0 omem=0 omem-shared=0 omem-unshared=0 tot-mem=17690 events=r cmd=client|info user=default redir=-1 resp=2 lib-name=puglib lib-ver=1.2.3 io-thread=1 tot-net-in=199 tot-net-out=20 tot-cmds=4 read-events=5 avg-pipeline-len-sum=5 avg-pipeline-len-cnt=5

        """#

    static let redis62InfoText = crlf(#"""
        # Server
        redis_version:6.2.24
        redis_git_sha1:00000000
        redis_git_dirty:0
        redis_build_id:b4a55ecd78c450b9
        redis_mode:standalone
        os:Linux 6.10.14-linuxkit aarch64
        arch_bits:64
        monotonic_clock:POSIX clock_gettime
        multiplexing_api:epoll
        atomicvar_api:c11-builtin
        gcc_version:14.2.0
        process_id:1
        process_supervised:no
        run_id:8a4529e184eadfcb7908db80b9bb6b969cfe3805
        tcp_port:6379
        server_time_usec:1795886047799872
        uptime_in_seconds:131
        uptime_in_days:0
        hz:10
        configured_hz:10
        lru_clock:723935
        executable:/data/redis-server
        config_file:
        io_threads_active:0

        # Clients
        connected_clients:1
        cluster_connections:0
        maxclients:10000
        client_recent_max_input_buffer:0
        client_recent_max_output_buffer:0
        blocked_clients:0
        tracking_clients:0
        clients_in_timeout_table:0

        # Memory
        used_memory:913496
        used_memory_human:892.09K
        used_memory_rss:16875520
        used_memory_rss_human:16.09M
        used_memory_peak:913496
        used_memory_peak_human:892.09K
        used_memory_peak_perc:100.19%
        used_memory_overhead:845272
        used_memory_startup:844632
        used_memory_dataset:68224
        used_memory_dataset_perc:99.07%
        allocator_allocated:3906040
        allocator_active:8781824
        allocator_resident:10747904
        total_system_memory:8217190400
        total_system_memory_human:7.65G
        used_memory_lua:31744
        used_memory_lua_human:31.00K
        used_memory_scripts:0
        used_memory_scripts_human:0B
        number_of_cached_scripts:0
        maxmemory:0
        maxmemory_human:0B
        maxmemory_policy:noeviction
        allocator_frag_ratio:2.25
        allocator_frag_bytes:4875784
        allocator_rss_ratio:1.22
        allocator_rss_bytes:1966080
        rss_overhead_ratio:1.57
        rss_overhead_bytes:6127616
        mem_fragmentation_ratio:19.98
        mem_fragmentation_bytes:16030888
        mem_not_counted_for_evict:0
        mem_replication_backlog:0
        mem_clients_slaves:0
        mem_clients_normal:0
        mem_aof_buffer:0
        mem_allocator:jemalloc-5.1.0
        active_defrag_running:0
        lazyfree_pending_objects:0
        lazyfreed_objects:0

        # Persistence
        loading:0
        current_cow_size:0
        current_cow_size_age:0
        current_fork_perc:0.00
        current_save_keys_processed:0
        current_save_keys_total:0
        rdb_changes_since_last_save:17
        rdb_bgsave_in_progress:0
        rdb_last_save_time:1795886047
        rdb_last_bgsave_status:ok
        rdb_last_bgsave_time_sec:-1
        rdb_current_bgsave_time_sec:-1
        rdb_last_cow_size:0
        aof_enabled:0
        aof_rewrite_in_progress:0
        aof_rewrite_scheduled:0
        aof_last_rewrite_time_sec:-1
        aof_current_rewrite_time_sec:-1
        aof_last_bgrewrite_status:ok
        aof_last_write_status:ok
        aof_last_cow_size:0
        module_fork_in_progress:0
        module_fork_last_cow_size:0

        # Stats
        total_connections_received:1
        total_commands_processed:17
        instantaneous_ops_per_sec:0
        total_net_input_bytes:724
        total_net_output_bytes:97
        instantaneous_input_kbps:0.00
        instantaneous_output_kbps:0.00
        rejected_connections:0
        sync_full:0
        sync_partial_ok:0
        sync_partial_err:0
        expired_keys:0
        expired_stale_perc:0.00
        expired_time_cap_reached_count:0
        expire_cycle_cpu_milliseconds:2
        evicted_keys:0
        keyspace_hits:0
        keyspace_misses:0
        pubsub_channels:0
        pubsub_patterns:0
        latest_fork_usec:0
        total_forks:0
        migrate_cached_sockets:0
        slave_expires_tracked_keys:0
        active_defrag_hits:0
        active_defrag_misses:0
        active_defrag_key_hits:0
        active_defrag_key_misses:0
        tracking_total_keys:0
        tracking_total_items:0
        tracking_total_prefixes:0
        unexpected_error_replies:0
        total_error_replies:0
        dump_payload_sanitizations:0
        total_reads_processed:18
        total_writes_processed:17
        io_threaded_reads_processed:0
        io_threaded_writes_processed:0

        # Replication
        role:master
        connected_slaves:0
        master_failover_state:no-failover
        master_replid:d17aedd20ccef8622655c1f072c78933a3f9f328
        master_replid2:0000000000000000000000000000000000000000
        master_repl_offset:0
        second_repl_offset:-1
        repl_backlog_active:0
        repl_backlog_size:1048576
        repl_backlog_first_byte_offset:0
        repl_backlog_histlen:0

        # CPU
        used_cpu_sys:0.094234
        used_cpu_user:0.105604
        used_cpu_sys_children:0.000195
        used_cpu_user_children:0.001099
        used_cpu_sys_main_thread:0.092940
        used_cpu_user_main_thread:0.106061

        # Modules

        # Errorstats

        # Cluster
        cluster_enabled:0

        # Keyspace
        db0:keys=8,expires=1,avg_ttl=0
        db1:keys=1,expires=1,avg_ttl=0
        db3:keys=1,expires=0,avg_ttl=0

        """#)

    static let redis62InfoLaterText = crlf(#"""
        # Server
        redis_version:6.2.24
        redis_git_sha1:00000000
        redis_git_dirty:0
        redis_build_id:b4a55ecd78c450b9
        redis_mode:standalone
        os:Linux 6.10.14-linuxkit aarch64
        arch_bits:64
        monotonic_clock:POSIX clock_gettime
        multiplexing_api:epoll
        atomicvar_api:c11-builtin
        gcc_version:14.2.0
        process_id:1
        process_supervised:no
        run_id:8a4529e184eadfcb7908db80b9bb6b969cfe3805
        tcp_port:6379
        server_time_usec:1795886049432626
        uptime_in_seconds:133
        uptime_in_days:0
        hz:10
        configured_hz:10
        lru_clock:723937
        executable:/data/redis-server
        config_file:
        io_threads_active:0

        # Clients
        connected_clients:5
        cluster_connections:0
        maxclients:10000
        client_recent_max_input_buffer:48
        client_recent_max_output_buffer:0
        blocked_clients:0
        tracking_clients:0
        clients_in_timeout_table:0

        # Memory
        used_memory:1044992
        used_memory_human:1020.50K
        used_memory_rss:16875520
        used_memory_rss_human:16.09M
        used_memory_peak:1228024
        used_memory_peak_human:1.17M
        used_memory_peak_perc:85.10%
        used_memory_overhead:948312
        used_memory_startup:844632
        used_memory_dataset:96680
        used_memory_dataset_perc:48.25%
        allocator_allocated:5173760
        allocator_active:10878976
        allocator_resident:12845056
        total_system_memory:8217190400
        total_system_memory_human:7.65G
        used_memory_lua:33792
        used_memory_lua_human:33.00K
        used_memory_scripts:152
        used_memory_scripts_human:152B
        number_of_cached_scripts:1
        maxmemory:0
        maxmemory_human:0B
        maxmemory_policy:noeviction
        allocator_frag_ratio:2.10
        allocator_frag_bytes:5705216
        allocator_rss_ratio:1.18
        allocator_rss_bytes:1966080
        rss_overhead_ratio:1.31
        rss_overhead_bytes:4030464
        mem_fragmentation_ratio:17.18
        mem_fragmentation_bytes:15893360
        mem_not_counted_for_evict:0
        mem_replication_backlog:0
        mem_clients_slaves:0
        mem_clients_normal:102544
        mem_aof_buffer:0
        mem_allocator:jemalloc-5.1.0
        active_defrag_running:0
        lazyfree_pending_objects:0
        lazyfreed_objects:0

        # Persistence
        loading:0
        current_cow_size:0
        current_cow_size_age:0
        current_fork_perc:0.00
        current_save_keys_processed:0
        current_save_keys_total:0
        rdb_changes_since_last_save:63
        rdb_bgsave_in_progress:0
        rdb_last_save_time:1795886047
        rdb_last_bgsave_status:ok
        rdb_last_bgsave_time_sec:-1
        rdb_current_bgsave_time_sec:-1
        rdb_last_cow_size:0
        aof_enabled:0
        aof_rewrite_in_progress:0
        aof_rewrite_scheduled:0
        aof_last_rewrite_time_sec:-1
        aof_current_rewrite_time_sec:-1
        aof_last_bgrewrite_status:ok
        aof_last_write_status:ok
        aof_last_cow_size:0
        module_fork_in_progress:0
        module_fork_last_cow_size:0

        # Stats
        total_connections_received:9
        total_commands_processed:90
        instantaneous_ops_per_sec:38
        total_net_input_bytes:4035
        total_net_output_bytes:27541
        instantaneous_input_kbps:1.78
        instantaneous_output_kbps:8.72
        rejected_connections:0
        sync_full:0
        sync_partial_ok:0
        sync_partial_err:0
        expired_keys:0
        expired_stale_perc:0.00
        expired_time_cap_reached_count:0
        expire_cycle_cpu_milliseconds:2
        evicted_keys:0
        keyspace_hits:3
        keyspace_misses:2
        pubsub_channels:1
        pubsub_patterns:0
        latest_fork_usec:0
        total_forks:0
        migrate_cached_sockets:0
        slave_expires_tracked_keys:0
        active_defrag_hits:0
        active_defrag_misses:0
        active_defrag_key_hits:0
        active_defrag_key_misses:0
        tracking_total_keys:0
        tracking_total_items:0
        tracking_total_prefixes:0
        unexpected_error_replies:0
        total_error_replies:8
        dump_payload_sanitizations:0
        total_reads_processed:101
        total_writes_processed:109
        io_threaded_reads_processed:0
        io_threaded_writes_processed:0

        # Replication
        role:master
        connected_slaves:0
        master_failover_state:no-failover
        master_replid:d17aedd20ccef8622655c1f072c78933a3f9f328
        master_replid2:0000000000000000000000000000000000000000
        master_repl_offset:0
        second_repl_offset:-1
        repl_backlog_active:0
        repl_backlog_size:1048576
        repl_backlog_first_byte_offset:0
        repl_backlog_histlen:0

        # CPU
        used_cpu_sys:0.098922
        used_cpu_user:0.112111
        used_cpu_sys_children:0.000195
        used_cpu_user_children:0.001099
        used_cpu_sys_main_thread:0.098529
        used_cpu_user_main_thread:0.111666

        # Modules

        # Errorstats
        errorstat_ERR:count=3
        errorstat_NOPERM:count=5

        # Cluster
        cluster_enabled:0

        # Keyspace
        db0:keys=12,expires=1,avg_ttl=3599283
        db1:keys=1,expires=1,avg_ttl=899283
        db3:keys=4,expires=0,avg_ttl=0

        """#)

    static let redis62ClientListText = #"""
        id=3 addr=172.17.0.1:55148 laddr=172.17.0.12:6379 fd=8 name= age=0 idle=0 flags=N db=0 sub=0 psub=0 multi=-1 qbuf=26 qbuf-free=40928 argv-mem=10 obl=0 oll=0 omem=0 tot-mem=61466 events=r cmd=client user=default redir=-1
        id=4 addr=172.17.0.1:55154 laddr=172.17.0.12:6379 fd=9 name= age=0 idle=0 flags=N db=0 sub=0 psub=0 multi=-1 qbuf=0 qbuf-free=40954 argv-mem=0 obl=0 oll=0 omem=0 tot-mem=61464 events=r cmd=config user=default redir=-1
        id=6 addr=172.17.0.1:55180 laddr=172.17.0.12:6379 fd=10 name=pug-app age=0 idle=0 flags=N db=3 sub=0 psub=0 multi=-1 qbuf=0 qbuf-free=40954 argv-mem=0 obl=0 oll=0 omem=0 tot-mem=61456 events=r cmd=select user=default redir=-1
        id=7 addr=172.17.0.1:55196 laddr=172.17.0.12:6379 fd=11 name=pug-listener age=0 idle=0 flags=P db=0 sub=1 psub=0 multi=-1 qbuf=0 qbuf-free=40954 argv-mem=0 obl=0 oll=0 omem=0 tot-mem=61456 events=r cmd=subscribe user=default redir=-1
        id=8 addr=172.17.0.1:55208 laddr=172.17.0.12:6379 fd=12 name= age=0 idle=0 flags=x db=0 sub=0 psub=0 multi=1 qbuf=0 qbuf-free=40954 argv-mem=0 obl=0 oll=0 omem=0 tot-mem=61464 events=r cmd=set user=default redir=-1

        """#

    static let redis62ClientInfoText = #"""
        id=6 addr=172.17.0.1:55180 laddr=172.17.0.12:6379 fd=10 name=pug-app age=0 idle=0 flags=N db=3 sub=0 psub=0 multi=-1 qbuf=26 qbuf-free=40928 argv-mem=10 obl=0 oll=0 omem=0 tot-mem=61466 events=r cmd=client user=default redir=-1

        """#

    static let redis8InfoRESP3Text = crlf(#"""
        # Server
        redis_version:8.12.0
        redis_git_sha1:00000000
        redis_git_dirty:1
        redis_build_id:fd830cb91781c231
        redis_mode:standalone
        os:Linux 6.10.14-linuxkit aarch64
        arch_bits:64
        monotonic_clock:ARM CNTVCT @ 24 ticks/us
        multiplexing_api:epoll
        atomicvar_api:c11-builtin
        gcc_version:14.2.0
        process_id:1
        process_supervised:no
        run_id:85d388fd04fd07b9d501ddd9ff3ab28399532fe1
        tcp_port:6379
        server_time_usec:1795886046111053
        uptime_in_seconds:71
        uptime_in_days:0
        hz:10
        configured_hz:10
        lru_clock:723934
        executable:/data/redis-server
        config_file:
        io_threads_active:1
        listener0:name=tcp,bind=*,bind=-::*,port=6379
        listener2:name=unix,bind=/tmp/redis.sock

        # Clients
        connected_clients:2
        cluster_connections:0
        maxclients:10000
        client_recent_max_input_buffer:22
        client_recent_max_output_buffer:0
        blocked_clients:0
        tracking_clients:0
        pubsub_clients:0
        watching_clients:0
        clients_in_timeout_table:0
        active_clients:2
        total_watched_keys:0
        total_blocking_keys:0
        total_blocking_keys_on_nokey:0

        # Memory
        used_memory:2137152
        used_memory_human:2.04M
        used_memory_rss:32202752
        used_memory_rss_human:30.71M
        used_memory_peak:2137568
        used_memory_peak_human:2.04M
        used_memory_peak_time:1795886046
        used_memory_peak_perc:100.08%
        used_memory_overhead:1831734
        used_memory_startup:1725464
        used_memory_dataset:305418
        used_memory_dataset_perc:74.19%
        allocator_allocated:23151104
        allocator_active:28770304
        allocator_resident:32505856
        allocator_muzzy:0
        total_system_memory:8217190400
        total_system_memory_human:7.65G
        used_memory_lua:32768
        used_memory_vm_eval:32768
        used_memory_lua_human:32.00K
        used_memory_scripts_eval:0
        number_of_cached_scripts:0
        number_of_functions:0
        number_of_libraries:0
        used_memory_vm_functions:34816
        used_memory_vm_total:67584
        used_memory_vm_total_human:66.00K
        used_memory_functions:192
        used_memory_hash_templates:80
        used_memory_scripts:192
        used_memory_scripts_human:192B
        maxmemory:0
        maxmemory_human:0B
        maxmemory_policy:noeviction
        allocator_frag_ratio:1.29
        allocator_frag_bytes:3791296
        allocator_rss_ratio:1.13
        allocator_rss_bytes:3735552
        rss_overhead_ratio:0.99
        rss_overhead_bytes:-303104
        mem_fragmentation_ratio:18.44
        mem_fragmentation_bytes:30456648
        mem_not_counted_for_evict:0
        mem_replication_backlog:0
        mem_total_replication_buffers:0
        mem_replica_full_sync_buffer:0
        mem_clients_slaves:0
        mem_clients_normal:35366
        mem_clients_normal_shared:0
        mem_clients_normal_unshared:0
        mem_cluster_slot_migration_output_buffer:0
        mem_cluster_slot_migration_input_buffer:0
        mem_cluster_slot_migration_input_buffer_peak:0
        mem_cluster_links:0
        mem_aof_buffer:0
        mem_allocator:jemalloc-5.3.0
        mem_overhead_db_hashtable_rehashing:0
        active_defrag_running:0
        lazyfree_pending_objects:0
        lazyfreed_objects:0

        # Persistence
        loading:0
        async_loading:0
        current_cow_peak:0
        current_cow_size:0
        current_cow_size_age:0
        current_fork_perc:0.00
        current_save_keys_processed:0
        current_save_keys_total:0
        rdb_changes_since_last_save:16
        rdb_bgsave_in_progress:0
        rdb_last_save_time:1795886046
        rdb_last_bgsave_status:ok
        rdb_last_bgsave_time_sec:-1
        rdb_current_bgsave_time_sec:-1
        rdb_saves:0
        rdb_saves_consecutive_failures:0
        rdb_last_cow_size:0
        rdb_last_load_keys_expired:0
        rdb_last_load_keys_loaded:0
        aof_enabled:0
        aof_rewrite_in_progress:0
        aof_rewrite_scheduled:0
        aof_last_rewrite_time_sec:-1
        aof_current_rewrite_time_sec:-1
        aof_last_bgrewrite_status:ok
        aof_rewrites:0
        aof_rewrites_consecutive_failures:0
        aof_last_write_status:ok
        aof_last_cow_size:0
        backup_in_progress:0
        module_fork_in_progress:0
        module_fork_last_cow_size:0

        # Threads
        io_thread_0:clients=0,reads=0,writes=0
        io_thread_1:clients=2,reads=30,writes=28

        # Stats
        total_connections_received:3
        total_commands_processed:35
        instantaneous_ops_per_sec:0
        total_net_input_bytes:1088
        total_net_output_bytes:10226
        total_net_repl_input_bytes:0
        total_net_repl_output_bytes:0
        instantaneous_input_kbps:0.00
        instantaneous_output_kbps:0.00
        instantaneous_input_repl_kbps:0.00
        instantaneous_output_repl_kbps:0.00
        rejected_connections:0
        sync_full:0
        sync_partial_ok:0
        sync_partial_err:0
        expired_subkeys:0
        expired_subkeys_active:0
        expired_keys:0
        expired_keys_active:0
        expired_stale_perc:0.00
        expired_time_cap_reached_count:0
        expire_cycle_cpu_milliseconds:1
        evicted_keys:0
        blessed_keys:0
        evicted_clients:0
        evicted_scripts:0
        total_eviction_exceeded_time:0
        current_eviction_exceeded_time:0
        keyspace_hits:0
        keyspace_misses:0
        pubsub_channels:0
        pubsub_patterns:0
        pubsubshard_channels:0
        latest_fork_usec:0
        total_forks:0
        migrate_cached_sockets:0
        slave_expires_tracked_keys:0
        active_defrag_hits:0
        active_defrag_misses:0
        active_defrag_key_hits:0
        active_defrag_key_misses:0
        total_active_defrag_time:0
        current_active_defrag_time:0
        tracking_total_keys:0
        tracking_total_items:0
        tracking_total_prefixes:0
        unexpected_error_replies:0
        total_error_replies:0
        dump_payload_sanitizations:0
        total_reads_processed:30
        total_writes_processed:28
        io_threaded_reads_processed:30
        io_threaded_writes_processed:28
        io_threaded_total_prefetch_batches:0
        io_threaded_total_prefetch_entries:0
        client_query_buffer_limit_disconnections:0
        client_output_buffer_limit_disconnections:0
        reply_buffer_shrinks:0
        reply_buffer_expands:0
        eventloop_cycles:701
        eventloop_duration_sum:157639
        eventloop_duration_cmd_sum:4579
        instantaneous_eventloop_cycles_per_sec:8
        instantaneous_eventloop_duration_usec:716
        eventloop_cycles_with_clients_processing:28
        total_client_processing_events:30
        avg_pipeline_length_sum:29
        avg_pipeline_length_cnt:29
        avg_pipeline_length:1.00
        slowlog_commands_count:0
        slowlog_commands_time_ms_max:0.00
        slowlog_commands_time_ms_sum:0.00
        slow_command_off_cpu_events:0
        eventloop_off_cpu_events:0
        hash_templates:0
        hash_template_keys:0
        acl_access_denied_auth:0
        acl_access_denied_cmd:0
        acl_access_denied_key:0
        acl_access_denied_channel:0
        acl_access_denied_tls_cert:0

        # Replication
        role:master
        connected_slaves:0
        master_failover_state:no-failover
        master_replid:201c4ebc1e645c05d11e6aec79aa0c4653754070
        master_replid2:0000000000000000000000000000000000000000
        master_repl_offset:0
        second_repl_offset:-1
        repl_backlog_active:0
        repl_backlog_size:1048576
        repl_backlog_first_byte_offset:0
        repl_backlog_histlen:0

        # CPU
        used_cpu_sys:0.078316
        used_cpu_user:0.164222
        used_cpu_sys_children:0.002577
        used_cpu_user_children:0.006193
        used_cpu_sys_main_thread:0.064273
        used_cpu_user_main_thread:0.148058

        # Hotkeys

        # Modules
        module:name=timeseries,ver=81200,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors]
        module:name=search,ver=81201,api=1,filters=0,usedby=[],using=[ReJSON],options=[handle-io-errors]
        module:name=vectorset,ver=1,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors|handle-repl-async-load]
        module:name=bf,ver=81200,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors]
        module:name=ReJSON,ver=81200,api=1,filters=0,usedby=[search],using=[],options=[handle-io-errors]

        # Errorstats

        # Cluster
        cluster_enabled:0

        # Keyspace
        db0:keys=8,expires=1,avg_ttl=0,subexpiry=0
        db1:keys=1,expires=1,avg_ttl=0,subexpiry=0
        db3:keys=1,expires=0,avg_ttl=0,subexpiry=0

        # Keysizes
        db0_distrib_strings_sizes:1=1,2=1,4=1
        db0_distrib_lists_items:2=1
        db0_distrib_sets_items:2=1
        db0_distrib_zsets_items:2=1
        db0_distrib_hashes_items:2=1
        db0_distrib_streams_items:1=1
        db1_distrib_strings_sizes:1=1
        db3_distrib_strings_sizes:1=1

        """#)

    static let redis8ClientListRESP3Text = #"""
        id=12 addr=172.17.0.1:59874 laddr=172.17.0.11:6379 fd=26 name= age=0 idle=0 flags=N db=0 sub=0 psub=0 ssub=0 multi=-1 watch=0 qbuf=0 qbuf-free=0 argv-mem=0 multi-mem=0 rbs=16384 rbp=7459 obl=0 oll=0 omem=0 omem-shared=0 omem-unshared=0 tot-mem=17664 events=r cmd=client|list user=default redir=-1 resp=2 lib-name= lib-ver= io-thread=1 tot-net-in=1194 tot-net-out=11069 tot-cmds=28 read-events=28 avg-pipeline-len-sum=28 avg-pipeline-len-cnt=28
        id=13 addr=172.17.0.1:59880 laddr=172.17.0.11:6379 fd=27 name= age=0 idle=0 flags=N db=0 sub=0 psub=0 ssub=0 multi=-1 watch=0 qbuf=0 qbuf-free=0 argv-mem=10 multi-mem=0 rbs=16384 rbp=7466 obl=0 oll=0 omem=0 omem-shared=0 omem-unshared=0 tot-mem=17690 events=r cmd=client|list user=default redir=-1 resp=3 lib-name= lib-ver= io-thread=1 tot-net-in=119 tot-net-out=9012 tot-cmds=4 read-events=5 avg-pipeline-len-sum=5 avg-pipeline-len-cnt=5
        id=15 addr=172.17.0.1:59890 laddr=172.17.0.11:6379 fd=28 name=pug-app age=0 idle=0 flags=N db=3 sub=0 psub=0 ssub=0 multi=-1 watch=0 qbuf=0 qbuf-free=0 argv-mem=0 multi-mem=0 rbs=16384 rbp=5 obl=0 oll=0 omem=0 omem-shared=0 omem-unshared=0 tot-mem=17664 events=r cmd=select user=default redir=-1 resp=2 lib-name=puglib lib-ver=1.2.3 io-thread=1 tot-net-in=173 tot-net-out=20 tot-cmds=4 read-events=4 avg-pipeline-len-sum=4 avg-pipeline-len-cnt=4
        id=16 addr=172.17.0.1:59900 laddr=172.17.0.11:6379 fd=29 name=pug-listener age=0 idle=0 flags=P db=0 sub=1 psub=0 ssub=0 multi=-1 watch=0 qbuf=0 qbuf-free=0 argv-mem=0 multi-mem=0 rbs=16384 rbp=38 obl=0 oll=0 omem=0 omem-shared=0 omem-unshared=0 tot-mem=17752 events=r cmd=subscribe user=default redir=-1 resp=2 lib-name= lib-ver= io-thread=0 tot-net-in=82 tot-net-out=43 tot-cmds=2 read-events=2 avg-pipeline-len-sum=2 avg-pipeline-len-cnt=2
        id=17 addr=172.17.0.1:59902 laddr=172.17.0.11:6379 fd=30 name= age=0 idle=0 flags=x db=0 sub=0 psub=0 ssub=0 multi=1 watch=0 qbuf=0 qbuf-free=0 argv-mem=0 multi-mem=5 rbs=16384 rbp=9 obl=0 oll=0 omem=0 omem-shared=0 omem-unshared=0 tot-mem=17829 events=r cmd=set user=default redir=-1 resp=2 lib-name= lib-ver= io-thread=1 tot-net-in=42 tot-net-out=14 tot-cmds=1 read-events=2 avg-pipeline-len-sum=2 avg-pipeline-len-cnt=2

        """#

    static let cluster8NodesText = #"""
        a5ff74a011a9831d0b1eb9b0cdef4ec3d973ae61 172.18.0.10:6379@16379,c8-5 slave 04c59b516db51a6d9f3cb33d0a25a25d708a0b00 0 1795886098125 1 connected
        43c1a0b2ab6625ad03b7f87f80be64a1336da159 172.18.0.11:6379@16379,c8-6 slave d01618d86ccb328156ed2f9ec1cb793de1c2c8ba 0 1795886099174 2 connected
        04c59b516db51a6d9f3cb33d0a25a25d708a0b00 172.18.0.6:6379@16379,c8-1 myself,master - 0 0 1 connected 0-5460
        d01618d86ccb328156ed2f9ec1cb793de1c2c8ba 172.18.0.7:6379@16379,c8-2 master - 0 1795886099072 2 connected 5461-10922
        d10aa59f0cd2b466a4965b8544bc4937f69bd53c 172.18.0.8:6379@16379,c8-3 master - 0 1795886098000 3 connected 10923-16383
        fee2c0fcf4e468d61c2d61cebb370ff0231cfe64 172.18.0.9:6379@16379,c8-4 slave d10aa59f0cd2b466a4965b8544bc4937f69bd53c 0 1795886098000 3 connected

        """#

    static let cluster8NodesMigratingText = #"""
        a5ff74a011a9831d0b1eb9b0cdef4ec3d973ae61 172.18.0.10:6379@16379,c8-5 slave 04c59b516db51a6d9f3cb33d0a25a25d708a0b00 0 1795886118148 1 connected
        43c1a0b2ab6625ad03b7f87f80be64a1336da159 172.18.0.11:6379@16379,c8-6 slave d01618d86ccb328156ed2f9ec1cb793de1c2c8ba 0 1795886116597 2 connected
        04c59b516db51a6d9f3cb33d0a25a25d708a0b00 172.18.0.6:6379@16379,c8-1 myself,master - 0 0 1 connected 0-5460 [100->-d01618d86ccb328156ed2f9ec1cb793de1c2c8ba]
        d01618d86ccb328156ed2f9ec1cb793de1c2c8ba 172.18.0.7:6379@16379,c8-2 master - 0 1795886117532 2 connected 5461-10922
        d10aa59f0cd2b466a4965b8544bc4937f69bd53c 172.18.0.8:6379@16379,c8-3 master - 0 1795886117000 3 connected 10923-16383
        fee2c0fcf4e468d61c2d61cebb370ff0231cfe64 172.18.0.9:6379@16379,c8-4 slave d10aa59f0cd2b466a4965b8544bc4937f69bd53c 0 1795886117114 3 connected

        """#

    static let cluster8NodesImportingText = #"""
        fee2c0fcf4e468d61c2d61cebb370ff0231cfe64 172.18.0.9:6379@16379,c8-4 slave d10aa59f0cd2b466a4965b8544bc4937f69bd53c 0 1795886118000 3 connected
        04c59b516db51a6d9f3cb33d0a25a25d708a0b00 172.18.0.6:6379@16379,c8-1 master - 0 1795886117000 1 connected 0-5460
        d10aa59f0cd2b466a4965b8544bc4937f69bd53c 172.18.0.8:6379@16379,c8-3 master - 0 1795886117000 3 connected 10923-16383
        43c1a0b2ab6625ad03b7f87f80be64a1336da159 172.18.0.11:6379@16379,c8-6 slave d01618d86ccb328156ed2f9ec1cb793de1c2c8ba 0 1795886118028 2 connected
        d01618d86ccb328156ed2f9ec1cb793de1c2c8ba 172.18.0.7:6379@16379,c8-2 myself,master - 0 0 2 connected 5461-10922 [100-<-04c59b516db51a6d9f3cb33d0a25a25d708a0b00]
        a5ff74a011a9831d0b1eb9b0cdef4ec3d973ae61 172.18.0.10:6379@16379,c8-5 slave 04c59b516db51a6d9f3cb33d0a25a25d708a0b00 0 1795886118539 1 connected

        """#

    static let cluster8InfoText = crlf(#"""
        cluster_state:ok
        cluster_slots_assigned:16384
        cluster_slots_ok:16384
        cluster_slots_pfail:0
        cluster_slots_fail:0
        cluster_known_nodes:6
        cluster_size:3
        cluster_current_epoch:6
        cluster_my_epoch:1
        cluster_stats_messages_ping_sent:279
        cluster_stats_messages_pong_sent:275
        cluster_stats_messages_sent:554
        cluster_stats_messages_ping_received:270
        cluster_stats_messages_pong_received:282
        cluster_stats_messages_meet_received:5
        cluster_stats_messages_received:557
        total_cluster_links_buffer_limit_exceeded:0
        cluster_slot_migration_active_tasks:0
        cluster_slot_migration_active_trim_running:0
        cluster_slot_migration_active_trim_current_job_keys:0
        cluster_slot_migration_active_trim_current_job_trimmed:0
        cluster_slot_migration_stats_active_trim_started:0
        cluster_slot_migration_stats_active_trim_completed:0
        cluster_slot_migration_stats_active_trim_cancelled:0

        """#)

    static let cluster8InfoNode1Text = crlf(#"""
        # Server
        redis_version:8.12.0
        redis_git_sha1:00000000
        redis_git_dirty:1
        redis_build_id:fd830cb91781c231
        redis_mode:cluster
        os:Linux 6.10.14-linuxkit aarch64
        arch_bits:64
        monotonic_clock:ARM CNTVCT @ 24 ticks/us
        multiplexing_api:epoll
        atomicvar_api:c11-builtin
        gcc_version:14.2.0
        process_id:1
        process_supervised:no
        run_id:42080f6a20af95c781ee7989a105a664decf227a
        tcp_port:6379
        server_time_usec:1795886172358569
        uptime_in_seconds:243
        uptime_in_days:0
        hz:10
        configured_hz:10
        lru_clock:724060
        executable:/data/redis-server
        config_file:
        io_threads_active:0
        listener0:name=tcp,bind=*,bind=-::*,port=6379

        # Clients
        connected_clients:1
        cluster_connections:10
        maxclients:10000
        client_recent_max_input_buffer:0
        client_recent_max_output_buffer:20504
        blocked_clients:0
        tracking_clients:0
        pubsub_clients:0
        watching_clients:0
        clients_in_timeout_table:0
        active_clients:1
        total_watched_keys:0
        total_blocking_keys:0
        total_blocking_keys_on_nokey:0

        # Memory
        used_memory:3813456
        used_memory_human:3.64M
        used_memory_rss:33386496
        used_memory_rss_human:31.84M
        used_memory_peak:3861896
        used_memory_peak_human:3.68M
        used_memory_peak_time:1795885948
        used_memory_peak_perc:98.75%
        used_memory_overhead:3383772
        used_memory_startup:3284688
        used_memory_dataset:429684
        used_memory_dataset_perc:81.26%
        allocator_allocated:15060816
        allocator_active:25427968
        allocator_resident:29687808
        allocator_muzzy:0
        total_system_memory:8217190400
        total_system_memory_human:7.65G
        used_memory_lua:32768
        used_memory_vm_eval:32768
        used_memory_lua_human:32.00K
        used_memory_scripts_eval:0
        number_of_cached_scripts:0
        number_of_functions:0
        number_of_libraries:0
        used_memory_vm_functions:34816
        used_memory_vm_total:67584
        used_memory_vm_total_human:66.00K
        used_memory_functions:192
        used_memory_hash_templates:80
        used_memory_scripts:192
        used_memory_scripts_human:192B
        maxmemory:0
        maxmemory_human:0B
        maxmemory_policy:noeviction
        allocator_frag_ratio:2.68
        allocator_frag_bytes:8539248
        allocator_rss_ratio:1.17
        allocator_rss_bytes:4259840
        rss_overhead_ratio:1.12
        rss_overhead_bytes:3698688
        mem_fragmentation_ratio:8.80
        mem_fragmentation_bytes:29592952
        mem_not_counted_for_evict:0
        mem_replication_backlog:20508
        mem_total_replication_buffers:20504
        mem_replica_full_sync_buffer:0
        mem_clients_slaves:0
        mem_clients_normal:0
        mem_clients_normal_shared:0
        mem_clients_normal_unshared:0
        mem_cluster_slot_migration_output_buffer:0
        mem_cluster_slot_migration_input_buffer:0
        mem_cluster_slot_migration_input_buffer_peak:0
        mem_cluster_links:10720
        mem_aof_buffer:0
        mem_allocator:jemalloc-5.3.0
        mem_overhead_db_hashtable_rehashing:0
        active_defrag_running:0
        lazyfree_pending_objects:0
        lazyfreed_objects:0

        # Persistence
        loading:0
        async_loading:0
        current_cow_peak:0
        current_cow_size:0
        current_cow_size_age:0
        current_fork_perc:0.00
        current_save_keys_processed:0
        current_save_keys_total:0
        rdb_changes_since_last_save:0
        rdb_bgsave_in_progress:0
        rdb_last_save_time:1795885929
        rdb_last_bgsave_status:ok
        rdb_last_bgsave_time_sec:0
        rdb_current_bgsave_time_sec:-1
        rdb_saves:0
        rdb_saves_consecutive_failures:0
        rdb_last_cow_size:499712
        rdb_last_load_keys_expired:0
        rdb_last_load_keys_loaded:0
        aof_enabled:0
        aof_rewrite_in_progress:0
        aof_rewrite_scheduled:0
        aof_last_rewrite_time_sec:-1
        aof_current_rewrite_time_sec:-1
        aof_last_bgrewrite_status:ok
        aof_rewrites:0
        aof_rewrites_consecutive_failures:0
        aof_last_write_status:ok
        aof_last_cow_size:0
        backup_in_progress:0
        module_fork_in_progress:0
        module_fork_last_cow_size:0

        # Threads
        io_thread_0:clients=2,reads=278,writes=51

        # Stats
        total_connections_received:27
        total_commands_processed:244
        instantaneous_ops_per_sec:0
        total_net_input_bytes:62367
        total_net_output_bytes:38519
        total_net_repl_input_bytes:0
        total_net_repl_output_bytes:308
        instantaneous_input_kbps:0.02
        instantaneous_output_kbps:0.00
        instantaneous_input_repl_kbps:0.00
        instantaneous_output_repl_kbps:0.00
        rejected_connections:0
        sync_full:1
        sync_partial_ok:0
        sync_partial_err:0
        expired_subkeys:0
        expired_subkeys_active:0
        expired_keys:0
        expired_keys_active:0
        expired_stale_perc:0.00
        expired_time_cap_reached_count:0
        expire_cycle_cpu_milliseconds:2
        evicted_keys:0
        blessed_keys:0
        evicted_clients:0
        evicted_scripts:0
        total_eviction_exceeded_time:0
        current_eviction_exceeded_time:0
        keyspace_hits:0
        keyspace_misses:0
        pubsub_channels:0
        pubsub_patterns:0
        pubsubshard_channels:0
        latest_fork_usec:841
        total_forks:1
        migrate_cached_sockets:0
        slave_expires_tracked_keys:0
        active_defrag_hits:0
        active_defrag_misses:0
        active_defrag_key_hits:0
        active_defrag_key_misses:0
        total_active_defrag_time:0
        current_active_defrag_time:0
        tracking_total_keys:0
        tracking_total_items:0
        tracking_total_prefixes:0
        unexpected_error_replies:0
        total_error_replies:4
        dump_payload_sanitizations:0
        total_reads_processed:278
        total_writes_processed:51
        io_threaded_reads_processed:0
        io_threaded_writes_processed:0
        io_threaded_total_prefetch_batches:0
        io_threaded_total_prefetch_entries:0
        client_query_buffer_limit_disconnections:0
        client_output_buffer_limit_disconnections:0
        reply_buffer_shrinks:19
        reply_buffer_expands:0
        eventloop_cycles:4109
        eventloop_duration_sum:763320
        eventloop_duration_cmd_sum:2036
        instantaneous_eventloop_cycles_per_sec:19
        instantaneous_eventloop_duration_usec:352
        eventloop_cycles_with_clients_processing:251
        total_client_processing_events:253
        avg_pipeline_length_sum:243
        avg_pipeline_length_cnt:242
        avg_pipeline_length:1.00
        slowlog_commands_count:0
        slowlog_commands_time_ms_max:0.00
        slowlog_commands_time_ms_sum:0.00
        slow_command_off_cpu_events:0
        eventloop_off_cpu_events:0
        hash_templates:0
        hash_template_keys:0
        acl_access_denied_auth:0
        acl_access_denied_cmd:0
        acl_access_denied_key:0
        acl_access_denied_channel:0
        acl_access_denied_tls_cert:0

        # Replication
        role:master
        connected_slaves:1
        slave0:ip=172.18.0.10,port=6379,state=online,offset=322,lag=1,io-thread=0
        master_failover_state:no-failover
        master_replid:de1a322fec9def67265d2a7eff6106dbffd11246
        master_replid2:0000000000000000000000000000000000000000
        master_repl_offset:322
        second_repl_offset:-1
        repl_backlog_active:1
        repl_backlog_size:1048576
        repl_backlog_first_byte_offset:1
        repl_backlog_histlen:322

        # CPU
        used_cpu_sys:0.322674
        used_cpu_user:0.600961
        used_cpu_sys_children:0.005953
        used_cpu_user_children:0.006582
        used_cpu_sys_main_thread:0.322002
        used_cpu_user_main_thread:0.598721

        # Hotkeys

        # Modules
        module:name=timeseries,ver=81200,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors]
        module:name=bf,ver=81200,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors]
        module:name=vectorset,ver=1,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors|handle-repl-async-load]
        module:name=search,ver=81201,api=1,filters=0,usedby=[],using=[ReJSON],options=[handle-io-errors]
        module:name=ReJSON,ver=81200,api=1,filters=0,usedby=[search],using=[],options=[handle-io-errors]

        # Errorstats
        errorstat_MOVED:count=4

        # Cluster
        cluster_enabled:1

        # Keyspace

        # Keysizes

        """#)

    static let cluster8InfoNode2Text = crlf(#"""
        # Server
        redis_version:8.12.0
        redis_git_sha1:00000000
        redis_git_dirty:1
        redis_build_id:fd830cb91781c231
        redis_mode:cluster
        os:Linux 6.10.14-linuxkit aarch64
        arch_bits:64
        monotonic_clock:ARM CNTVCT @ 24 ticks/us
        multiplexing_api:epoll
        atomicvar_api:c11-builtin
        gcc_version:14.2.0
        process_id:1
        process_supervised:no
        run_id:a08083599580ca3b01ae3417c4ea9a678a16a83f
        tcp_port:6379
        server_time_usec:1795886174029811
        uptime_in_seconds:244
        uptime_in_days:0
        hz:10
        configured_hz:10
        lru_clock:724061
        executable:/data/redis-server
        config_file:
        io_threads_active:0
        listener0:name=tcp,bind=*,bind=-::*,port=6379

        # Clients
        connected_clients:1
        cluster_connections:10
        maxclients:10000
        client_recent_max_input_buffer:0
        client_recent_max_output_buffer:20504
        blocked_clients:0
        tracking_clients:0
        pubsub_clients:0
        watching_clients:0
        clients_in_timeout_table:0
        active_clients:2
        total_watched_keys:0
        total_blocking_keys:0
        total_blocking_keys_on_nokey:0

        # Memory
        used_memory:3814088
        used_memory_human:3.64M
        used_memory_rss:33443840
        used_memory_rss_human:31.89M
        used_memory_peak:3861432
        used_memory_peak_human:3.68M
        used_memory_peak_time:1795886118
        used_memory_peak_perc:98.77%
        used_memory_overhead:3384788
        used_memory_startup:3284688
        used_memory_dataset:429300
        used_memory_dataset_perc:81.09%
        allocator_allocated:14958576
        allocator_active:24838144
        allocator_resident:28639232
        allocator_muzzy:0
        total_system_memory:8217190400
        total_system_memory_human:7.65G
        used_memory_lua:32768
        used_memory_vm_eval:32768
        used_memory_lua_human:32.00K
        used_memory_scripts_eval:0
        number_of_cached_scripts:0
        number_of_functions:0
        number_of_libraries:0
        used_memory_vm_functions:34816
        used_memory_vm_total:67584
        used_memory_vm_total_human:66.00K
        used_memory_functions:192
        used_memory_hash_templates:80
        used_memory_scripts:192
        used_memory_scripts_human:192B
        maxmemory:0
        maxmemory_human:0B
        maxmemory_policy:noeviction
        allocator_frag_ratio:2.61
        allocator_frag_bytes:8051664
        allocator_rss_ratio:1.15
        allocator_rss_bytes:3801088
        rss_overhead_ratio:1.17
        rss_overhead_bytes:4804608
        mem_fragmentation_ratio:8.81
        mem_fragmentation_bytes:29649664
        mem_not_counted_for_evict:0
        mem_replication_backlog:20508
        mem_total_replication_buffers:20504
        mem_replica_full_sync_buffer:0
        mem_clients_slaves:0
        mem_clients_normal:0
        mem_clients_normal_shared:0
        mem_clients_normal_unshared:0
        mem_cluster_slot_migration_output_buffer:0
        mem_cluster_slot_migration_input_buffer:0
        mem_cluster_slot_migration_input_buffer_peak:0
        mem_cluster_links:10720
        mem_aof_buffer:0
        mem_allocator:jemalloc-5.3.0
        mem_overhead_db_hashtable_rehashing:0
        active_defrag_running:0
        lazyfree_pending_objects:0
        lazyfreed_objects:0

        # Persistence
        loading:0
        async_loading:0
        current_cow_peak:0
        current_cow_size:0
        current_cow_size_age:0
        current_fork_perc:0.00
        current_save_keys_processed:0
        current_save_keys_total:0
        rdb_changes_since_last_save:2
        rdb_bgsave_in_progress:0
        rdb_last_save_time:1795885930
        rdb_last_bgsave_status:ok
        rdb_last_bgsave_time_sec:0
        rdb_current_bgsave_time_sec:-1
        rdb_saves:0
        rdb_saves_consecutive_failures:0
        rdb_last_cow_size:516096
        rdb_last_load_keys_expired:0
        rdb_last_load_keys_loaded:0
        aof_enabled:0
        aof_rewrite_in_progress:0
        aof_rewrite_scheduled:0
        aof_last_rewrite_time_sec:-1
        aof_current_rewrite_time_sec:-1
        aof_last_bgrewrite_status:ok
        aof_rewrites:0
        aof_rewrites_consecutive_failures:0
        aof_last_write_status:ok
        aof_last_cow_size:0
        backup_in_progress:0
        module_fork_in_progress:0
        module_fork_last_cow_size:0

        # Threads
        io_thread_0:clients=2,reads=250,writes=46

        # Stats
        total_connections_received:12
        total_commands_processed:242
        instantaneous_ops_per_sec:1
        total_net_input_bytes:64154
        total_net_output_bytes:18929
        total_net_repl_input_bytes:0
        total_net_repl_output_bytes:395
        instantaneous_input_kbps:0.04
        instantaneous_output_kbps:0.00
        instantaneous_input_repl_kbps:0.00
        instantaneous_output_repl_kbps:0.00
        rejected_connections:0
        sync_full:1
        sync_partial_ok:0
        sync_partial_err:0
        expired_subkeys:0
        expired_subkeys_active:0
        expired_keys:0
        expired_keys_active:0
        expired_stale_perc:0.00
        expired_time_cap_reached_count:0
        expire_cycle_cpu_milliseconds:2
        evicted_keys:0
        blessed_keys:0
        evicted_clients:0
        evicted_scripts:0
        total_eviction_exceeded_time:0
        current_eviction_exceeded_time:0
        keyspace_hits:0
        keyspace_misses:0
        pubsub_channels:0
        pubsub_patterns:0
        pubsubshard_channels:0
        latest_fork_usec:1419
        total_forks:1
        migrate_cached_sockets:0
        slave_expires_tracked_keys:0
        active_defrag_hits:0
        active_defrag_misses:0
        active_defrag_key_hits:0
        active_defrag_key_misses:0
        total_active_defrag_time:0
        current_active_defrag_time:0
        tracking_total_keys:0
        tracking_total_items:0
        tracking_total_prefixes:0
        unexpected_error_replies:0
        total_error_replies:1
        dump_payload_sanitizations:0
        total_reads_processed:250
        total_writes_processed:46
        io_threaded_reads_processed:0
        io_threaded_writes_processed:0
        io_threaded_total_prefetch_batches:0
        io_threaded_total_prefetch_entries:0
        client_query_buffer_limit_disconnections:0
        client_output_buffer_limit_disconnections:0
        reply_buffer_shrinks:4
        reply_buffer_expands:0
        eventloop_cycles:4093
        eventloop_duration_sum:764683
        eventloop_duration_cmd_sum:1478
        instantaneous_eventloop_cycles_per_sec:20
        instantaneous_eventloop_duration_usec:163
        eventloop_cycles_with_clients_processing:239
        total_client_processing_events:240
        avg_pipeline_length_sum:238
        avg_pipeline_length_cnt:238
        avg_pipeline_length:1.00
        slowlog_commands_count:0
        slowlog_commands_time_ms_max:0.00
        slowlog_commands_time_ms_sum:0.00
        slow_command_off_cpu_events:0
        eventloop_off_cpu_events:0
        hash_templates:0
        hash_template_keys:0
        acl_access_denied_auth:0
        acl_access_denied_cmd:0
        acl_access_denied_key:0
        acl_access_denied_channel:0
        acl_access_denied_tls_cert:0

        # Replication
        role:master
        connected_slaves:1
        slave0:ip=172.18.0.11,port=6379,state=online,offset=409,lag=1,io-thread=0
        master_failover_state:no-failover
        master_replid:30a20d33edaf916d0038166df7b4471bcd37c539
        master_replid2:0000000000000000000000000000000000000000
        master_repl_offset:409
        second_repl_offset:-1
        repl_backlog_active:1
        repl_backlog_size:1048576
        repl_backlog_first_byte_offset:1
        repl_backlog_histlen:409

        # CPU
        used_cpu_sys:0.322134
        used_cpu_user:0.613368
        used_cpu_sys_children:0.005425
        used_cpu_user_children:0.007255
        used_cpu_sys_main_thread:0.321045
        used_cpu_user_main_thread:0.611351

        # Hotkeys

        # Modules
        module:name=timeseries,ver=81200,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors]
        module:name=search,ver=81201,api=1,filters=0,usedby=[],using=[ReJSON],options=[handle-io-errors]
        module:name=bf,ver=81200,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors]
        module:name=vectorset,ver=1,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors|handle-repl-async-load]
        module:name=ReJSON,ver=81200,api=1,filters=0,usedby=[search],using=[],options=[handle-io-errors]

        # Errorstats
        errorstat_MOVED:count=1

        # Cluster
        cluster_enabled:1

        # Keyspace
        db0:keys=2,expires=0,avg_ttl=0,subexpiry=0

        # Keysizes
        db0_distrib_strings_sizes:1=2

        """#)

    static let cluster8InfoNode3Text = crlf(#"""
        # Server
        redis_version:8.12.0
        redis_git_sha1:00000000
        redis_git_dirty:1
        redis_build_id:fd830cb91781c231
        redis_mode:cluster
        os:Linux 6.10.14-linuxkit aarch64
        arch_bits:64
        monotonic_clock:ARM CNTVCT @ 24 ticks/us
        multiplexing_api:epoll
        atomicvar_api:c11-builtin
        gcc_version:14.2.0
        process_id:1
        process_supervised:no
        run_id:66ab56b9a41e309696a310bd2b822095e2780f70
        tcp_port:6379
        server_time_usec:1795886175688783
        uptime_in_seconds:245
        uptime_in_days:0
        hz:10
        configured_hz:10
        lru_clock:724063
        executable:/data/redis-server
        config_file:
        io_threads_active:0
        listener0:name=tcp,bind=*,bind=-::*,port=6379

        # Clients
        connected_clients:1
        cluster_connections:10
        maxclients:10000
        client_recent_max_input_buffer:0
        client_recent_max_output_buffer:20504
        blocked_clients:0
        tracking_clients:0
        pubsub_clients:0
        watching_clients:0
        clients_in_timeout_table:0
        active_clients:1
        total_watched_keys:0
        total_blocking_keys:0
        total_blocking_keys_on_nokey:0

        # Memory
        used_memory:3764560
        used_memory_human:3.59M
        used_memory_rss:33603584
        used_memory_rss_human:32.05M
        used_memory_peak:4044008
        used_memory_peak_human:3.86M
        used_memory_peak_time:1795885945
        used_memory_peak_perc:93.09%
        used_memory_overhead:3384628
        used_memory_startup:3284688
        used_memory_dataset:379932
        used_memory_dataset_perc:79.17%
        allocator_allocated:14787712
        allocator_active:24641536
        allocator_resident:28442624
        allocator_muzzy:0
        total_system_memory:8217190400
        total_system_memory_human:7.65G
        used_memory_lua:32768
        used_memory_vm_eval:32768
        used_memory_lua_human:32.00K
        used_memory_scripts_eval:0
        number_of_cached_scripts:0
        number_of_functions:0
        number_of_libraries:0
        used_memory_vm_functions:34816
        used_memory_vm_total:67584
        used_memory_vm_total_human:66.00K
        used_memory_functions:192
        used_memory_hash_templates:80
        used_memory_scripts:192
        used_memory_scripts_human:192B
        maxmemory:0
        maxmemory_human:0B
        maxmemory_policy:noeviction
        allocator_frag_ratio:2.67
        allocator_frag_bytes:8025920
        allocator_rss_ratio:1.15
        allocator_rss_bytes:3801088
        rss_overhead_ratio:1.18
        rss_overhead_bytes:5160960
        mem_fragmentation_ratio:8.97
        mem_fragmentation_bytes:29858936
        mem_not_counted_for_evict:0
        mem_replication_backlog:20508
        mem_total_replication_buffers:20504
        mem_replica_full_sync_buffer:0
        mem_clients_slaves:0
        mem_clients_normal:0
        mem_clients_normal_shared:0
        mem_clients_normal_unshared:0
        mem_cluster_slot_migration_output_buffer:0
        mem_cluster_slot_migration_input_buffer:0
        mem_cluster_slot_migration_input_buffer_peak:0
        mem_cluster_links:10720
        mem_aof_buffer:0
        mem_allocator:jemalloc-5.3.0
        mem_overhead_db_hashtable_rehashing:0
        active_defrag_running:0
        lazyfree_pending_objects:0
        lazyfreed_objects:0

        # Persistence
        loading:0
        async_loading:0
        current_cow_peak:0
        current_cow_size:0
        current_cow_size_age:0
        current_fork_perc:0.00
        current_save_keys_processed:0
        current_save_keys_total:0
        rdb_changes_since_last_save:1
        rdb_bgsave_in_progress:0
        rdb_last_save_time:1795885930
        rdb_last_bgsave_status:ok
        rdb_last_bgsave_time_sec:0
        rdb_current_bgsave_time_sec:-1
        rdb_saves:0
        rdb_saves_consecutive_failures:0
        rdb_last_cow_size:516096
        rdb_last_load_keys_expired:0
        rdb_last_load_keys_loaded:0
        aof_enabled:0
        aof_rewrite_in_progress:0
        aof_rewrite_scheduled:0
        aof_last_rewrite_time_sec:-1
        aof_current_rewrite_time_sec:-1
        aof_last_bgrewrite_status:ok
        aof_rewrites:0
        aof_rewrites_consecutive_failures:0
        aof_last_write_status:ok
        aof_last_cow_size:0
        backup_in_progress:0
        module_fork_in_progress:0
        module_fork_last_cow_size:0

        # Threads
        io_thread_0:clients=2,reads=242,writes=40

        # Stats
        total_connections_received:7
        total_commands_processed:238
        instantaneous_ops_per_sec:1
        total_net_input_bytes:68483
        total_net_output_bytes:18019
        total_net_repl_input_bytes:0
        total_net_repl_output_bytes:366
        instantaneous_input_kbps:0.04
        instantaneous_output_kbps:0.00
        instantaneous_input_repl_kbps:0.00
        instantaneous_output_repl_kbps:0.00
        rejected_connections:0
        sync_full:1
        sync_partial_ok:0
        sync_partial_err:0
        expired_subkeys:0
        expired_subkeys_active:0
        expired_keys:0
        expired_keys_active:0
        expired_stale_perc:0.00
        expired_time_cap_reached_count:0
        expire_cycle_cpu_milliseconds:2
        evicted_keys:0
        blessed_keys:0
        evicted_clients:0
        evicted_scripts:0
        total_eviction_exceeded_time:0
        current_eviction_exceeded_time:0
        keyspace_hits:0
        keyspace_misses:0
        pubsub_channels:0
        pubsub_patterns:0
        pubsubshard_channels:0
        latest_fork_usec:1474
        total_forks:1
        migrate_cached_sockets:0
        slave_expires_tracked_keys:0
        active_defrag_hits:0
        active_defrag_misses:0
        active_defrag_key_hits:0
        active_defrag_key_misses:0
        total_active_defrag_time:0
        current_active_defrag_time:0
        tracking_total_keys:0
        tracking_total_items:0
        tracking_total_prefixes:0
        unexpected_error_replies:0
        total_error_replies:1
        dump_payload_sanitizations:0
        total_reads_processed:242
        total_writes_processed:40
        io_threaded_reads_processed:0
        io_threaded_writes_processed:0
        io_threaded_total_prefetch_batches:0
        io_threaded_total_prefetch_entries:0
        client_query_buffer_limit_disconnections:0
        client_output_buffer_limit_disconnections:0
        reply_buffer_shrinks:3
        reply_buffer_expands:0
        eventloop_cycles:4160
        eventloop_duration_sum:774755
        eventloop_duration_cmd_sum:1289
        instantaneous_eventloop_cycles_per_sec:17
        instantaneous_eventloop_duration_usec:183
        eventloop_cycles_with_clients_processing:236
        total_client_processing_events:237
        avg_pipeline_length_sum:234
        avg_pipeline_length_cnt:234
        avg_pipeline_length:1.00
        slowlog_commands_count:0
        slowlog_commands_time_ms_max:0.00
        slowlog_commands_time_ms_sum:0.00
        slow_command_off_cpu_events:0
        eventloop_off_cpu_events:0
        hash_templates:0
        hash_template_keys:0
        acl_access_denied_auth:0
        acl_access_denied_cmd:0
        acl_access_denied_key:0
        acl_access_denied_channel:0
        acl_access_denied_tls_cert:0

        # Replication
        role:master
        connected_slaves:1
        slave0:ip=172.18.0.9,port=6379,state=online,offset=380,lag=0,io-thread=0
        master_failover_state:no-failover
        master_replid:c9e4b41409bbd6049d18d2ea8d8d4f294f422c84
        master_replid2:0000000000000000000000000000000000000000
        master_repl_offset:380
        second_repl_offset:-1
        repl_backlog_active:1
        repl_backlog_size:1048576
        repl_backlog_first_byte_offset:1
        repl_backlog_histlen:380

        # CPU
        used_cpu_sys:0.362335
        used_cpu_user:0.564751
        used_cpu_sys_children:0.009109
        used_cpu_user_children:0.005243
        used_cpu_sys_main_thread:0.360542
        used_cpu_user_main_thread:0.563798

        # Hotkeys

        # Modules
        module:name=timeseries,ver=81200,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors]
        module:name=search,ver=81201,api=1,filters=0,usedby=[],using=[ReJSON],options=[handle-io-errors]
        module:name=vectorset,ver=1,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors|handle-repl-async-load]
        module:name=bf,ver=81200,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors]
        module:name=ReJSON,ver=81200,api=1,filters=0,usedby=[search],using=[],options=[handle-io-errors]

        # Errorstats
        errorstat_MOVED:count=1

        # Cluster
        cluster_enabled:1

        # Keyspace
        db0:keys=1,expires=0,avg_ttl=0,subexpiry=0

        # Keysizes
        db0_distrib_strings_sizes:2=1

        """#)

    static let cluster8InfoNode4Text = crlf(#"""
        # Server
        redis_version:8.12.0
        redis_git_sha1:00000000
        redis_git_dirty:1
        redis_build_id:fd830cb91781c231
        redis_mode:cluster
        os:Linux 6.10.14-linuxkit aarch64
        arch_bits:64
        monotonic_clock:ARM CNTVCT @ 24 ticks/us
        multiplexing_api:epoll
        atomicvar_api:c11-builtin
        gcc_version:14.2.0
        process_id:1
        process_supervised:no
        run_id:bcb6cee017904102d12cb6a689127dc02d796ba5
        tcp_port:6379
        server_time_usec:1795886177373222
        uptime_in_seconds:247
        uptime_in_days:0
        hz:10
        configured_hz:10
        lru_clock:724065
        executable:/data/redis-server
        config_file:
        io_threads_active:0
        listener0:name=tcp,bind=*,bind=-::*,port=6379

        # Clients
        connected_clients:2
        cluster_connections:10
        maxclients:10000
        client_recent_max_input_buffer:24
        client_recent_max_output_buffer:0
        blocked_clients:0
        tracking_clients:0
        pubsub_clients:0
        watching_clients:0
        clients_in_timeout_table:0
        active_clients:1
        total_watched_keys:0
        total_blocking_keys:0
        total_blocking_keys_on_nokey:0

        # Memory
        used_memory:3739504
        used_memory_human:3.57M
        used_memory_rss:33374208
        used_memory_rss_human:31.83M
        used_memory_peak:3816064
        used_memory_peak_human:3.64M
        used_memory_peak_time:1795885945
        used_memory_peak_perc:97.99%
        used_memory_overhead:3387060
        used_memory_startup:3284688
        used_memory_dataset:352444
        used_memory_dataset_perc:77.49%
        allocator_allocated:14715360
        allocator_active:24576000
        allocator_resident:28377088
        allocator_muzzy:0
        total_system_memory:8217190400
        total_system_memory_human:7.65G
        used_memory_lua:32768
        used_memory_vm_eval:32768
        used_memory_lua_human:32.00K
        used_memory_scripts_eval:0
        number_of_cached_scripts:0
        number_of_functions:0
        number_of_libraries:0
        used_memory_vm_functions:34816
        used_memory_vm_total:67584
        used_memory_vm_total_human:66.00K
        used_memory_functions:296
        used_memory_hash_templates:80
        used_memory_scripts:296
        used_memory_scripts_human:296B
        maxmemory:0
        maxmemory_human:0B
        maxmemory_policy:noeviction
        allocator_frag_ratio:2.69
        allocator_frag_bytes:8032736
        allocator_rss_ratio:1.15
        allocator_rss_bytes:3801088
        rss_overhead_ratio:1.18
        rss_overhead_bytes:4997120
        mem_fragmentation_ratio:8.97
        mem_fragmentation_bytes:29654616
        mem_not_counted_for_evict:0
        mem_replication_backlog:20508
        mem_total_replication_buffers:20504
        mem_replica_full_sync_buffer:0
        mem_clients_slaves:0
        mem_clients_normal:2328
        mem_clients_normal_shared:0
        mem_clients_normal_unshared:0
        mem_cluster_slot_migration_output_buffer:0
        mem_cluster_slot_migration_input_buffer:0
        mem_cluster_slot_migration_input_buffer_peak:0
        mem_cluster_links:10720
        mem_aof_buffer:0
        mem_allocator:jemalloc-5.3.0
        mem_overhead_db_hashtable_rehashing:0
        active_defrag_running:0
        lazyfree_pending_objects:0
        lazyfreed_objects:0

        # Persistence
        loading:0
        async_loading:0
        current_cow_peak:0
        current_cow_size:0
        current_cow_size_age:0
        current_fork_perc:0.00
        current_save_keys_processed:0
        current_save_keys_total:0
        rdb_changes_since_last_save:1
        rdb_bgsave_in_progress:0
        rdb_last_save_time:1795885930
        rdb_last_bgsave_status:ok
        rdb_last_bgsave_time_sec:-1
        rdb_current_bgsave_time_sec:-1
        rdb_saves:0
        rdb_saves_consecutive_failures:0
        rdb_last_cow_size:0
        rdb_last_load_keys_expired:0
        rdb_last_load_keys_loaded:0
        aof_enabled:0
        aof_rewrite_in_progress:0
        aof_rewrite_scheduled:0
        aof_last_rewrite_time_sec:-1
        aof_current_rewrite_time_sec:-1
        aof_last_bgrewrite_status:ok
        aof_rewrites:0
        aof_rewrites_consecutive_failures:0
        aof_last_write_status:ok
        aof_last_cow_size:0
        backup_in_progress:0
        module_fork_in_progress:0
        module_fork_last_cow_size:0

        # Threads
        io_thread_0:clients=2,reads=40,writes=229

        # Stats
        total_connections_received:4
        total_commands_processed:42
        instantaneous_ops_per_sec:0
        total_net_input_bytes:1142
        total_net_output_bytes:25401
        total_net_repl_input_bytes:644
        total_net_repl_output_bytes:0
        instantaneous_input_kbps:0.00
        instantaneous_output_kbps:0.04
        instantaneous_input_repl_kbps:0.00
        instantaneous_output_repl_kbps:0.00
        rejected_connections:0
        sync_full:0
        sync_partial_ok:0
        sync_partial_err:0
        expired_subkeys:0
        expired_subkeys_active:0
        expired_keys:0
        expired_keys_active:0
        expired_stale_perc:0.00
        expired_time_cap_reached_count:0
        expire_cycle_cpu_milliseconds:0
        evicted_keys:0
        blessed_keys:0
        evicted_clients:0
        evicted_scripts:0
        total_eviction_exceeded_time:0
        current_eviction_exceeded_time:0
        keyspace_hits:0
        keyspace_misses:0
        pubsub_channels:0
        pubsub_patterns:0
        pubsubshard_channels:0
        latest_fork_usec:0
        total_forks:0
        migrate_cached_sockets:0
        slave_expires_tracked_keys:0
        active_defrag_hits:0
        active_defrag_misses:0
        active_defrag_key_hits:0
        active_defrag_key_misses:0
        total_active_defrag_time:0
        current_active_defrag_time:0
        tracking_total_keys:0
        tracking_total_items:0
        tracking_total_prefixes:0
        unexpected_error_replies:0
        total_error_replies:2
        dump_payload_sanitizations:0
        total_reads_processed:40
        total_writes_processed:229
        io_threaded_reads_processed:0
        io_threaded_writes_processed:0
        io_threaded_total_prefetch_batches:0
        io_threaded_total_prefetch_entries:0
        client_query_buffer_limit_disconnections:0
        client_output_buffer_limit_disconnections:0
        reply_buffer_shrinks:2
        reply_buffer_expands:0
        eventloop_cycles:3947
        eventloop_duration_sum:797241
        eventloop_duration_cmd_sum:1363
        instantaneous_eventloop_cycles_per_sec:11
        instantaneous_eventloop_duration_usec:214
        eventloop_cycles_with_clients_processing:36
        total_client_processing_events:37
        avg_pipeline_length_sum:38
        avg_pipeline_length_cnt:37
        avg_pipeline_length:1.03
        slowlog_commands_count:0
        slowlog_commands_time_ms_max:0.00
        slowlog_commands_time_ms_sum:0.00
        slow_command_off_cpu_events:0
        eventloop_off_cpu_events:0
        hash_templates:0
        hash_template_keys:0
        acl_access_denied_auth:0
        acl_access_denied_cmd:0
        acl_access_denied_key:0
        acl_access_denied_channel:0
        acl_access_denied_tls_cert:0

        # Replication
        role:slave
        master_host:172.18.0.8
        master_port:6379
        master_link_status:up
        master_last_io_seconds_ago:8
        master_sync_in_progress:0
        slave_read_repl_offset:380
        slave_repl_offset:380
        replica_full_sync_buffer_size:0
        replica_full_sync_buffer_peak:0
        master_current_sync_attempts:1
        master_total_sync_attempts:1
        master_link_up_since_seconds:227
        master_client_io_thread:0
        total_disconnect_time_sec:0
        slave_priority:100
        slave_read_only:1
        replica_announced:1
        connected_slaves:0
        master_failover_state:no-failover
        master_replid:c9e4b41409bbd6049d18d2ea8d8d4f294f422c84
        master_replid2:0000000000000000000000000000000000000000
        master_repl_offset:380
        second_repl_offset:-1
        repl_backlog_active:1
        repl_backlog_size:1048576
        repl_backlog_first_byte_offset:15
        repl_backlog_histlen:366

        # CPU
        used_cpu_sys:0.380654
        used_cpu_user:0.608655
        used_cpu_sys_children:0.004607
        used_cpu_user_children:0.005819
        used_cpu_sys_main_thread:0.375589
        used_cpu_user_main_thread:0.600660

        # Hotkeys

        # Modules
        module:name=bf,ver=81200,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors]
        module:name=vectorset,ver=1,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors|handle-repl-async-load]
        module:name=timeseries,ver=81200,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors]
        module:name=search,ver=81201,api=1,filters=0,usedby=[],using=[ReJSON],options=[handle-io-errors]
        module:name=ReJSON,ver=81200,api=1,filters=0,usedby=[search],using=[],options=[handle-io-errors]

        # Errorstats
        errorstat_ERR:count=1
        errorstat_MOVED:count=1

        # Cluster
        cluster_enabled:1

        # Keyspace
        db0:keys=1,expires=0,avg_ttl=0,subexpiry=0

        # Keysizes
        db0_distrib_strings_sizes:2=1

        """#)

    static let cluster8InfoNode5Text = crlf(#"""
        # Server
        redis_version:8.12.0
        redis_git_sha1:00000000
        redis_git_dirty:1
        redis_build_id:fd830cb91781c231
        redis_mode:cluster
        os:Linux 6.10.14-linuxkit aarch64
        arch_bits:64
        monotonic_clock:ARM CNTVCT @ 24 ticks/us
        multiplexing_api:epoll
        atomicvar_api:c11-builtin
        gcc_version:14.2.0
        process_id:1
        process_supervised:no
        run_id:f8d2e93e0b4dc8079e3526ff5b3901c883042964
        tcp_port:6379
        server_time_usec:1795886179023197
        uptime_in_seconds:249
        uptime_in_days:0
        hz:10
        configured_hz:10
        lru_clock:724066
        executable:/data/redis-server
        config_file:
        io_threads_active:0
        listener0:name=tcp,bind=*,bind=-::*,port=6379

        # Clients
        connected_clients:2
        cluster_connections:10
        maxclients:10000
        client_recent_max_input_buffer:24
        client_recent_max_output_buffer:0
        blocked_clients:0
        tracking_clients:0
        pubsub_clients:0
        watching_clients:0
        clients_in_timeout_table:0
        active_clients:1
        total_watched_keys:0
        total_blocking_keys:0
        total_blocking_keys_on_nokey:0

        # Memory
        used_memory:3689776
        used_memory_human:3.52M
        used_memory_rss:33357824
        used_memory_rss_human:31.81M
        used_memory_peak:3956192
        used_memory_peak_human:3.77M
        used_memory_peak_time:1795885945
        used_memory_peak_perc:93.27%
        used_memory_overhead:3386204
        used_memory_startup:3284688
        used_memory_dataset:303572
        used_memory_dataset_perc:74.94%
        allocator_allocated:14752832
        allocator_active:25493504
        allocator_resident:29294592
        allocator_muzzy:0
        total_system_memory:8217190400
        total_system_memory_human:7.65G
        used_memory_lua:32768
        used_memory_vm_eval:32768
        used_memory_lua_human:32.00K
        used_memory_scripts_eval:0
        number_of_cached_scripts:0
        number_of_functions:0
        number_of_libraries:0
        used_memory_vm_functions:34816
        used_memory_vm_total:67584
        used_memory_vm_total_human:66.00K
        used_memory_functions:296
        used_memory_hash_templates:80
        used_memory_scripts:296
        used_memory_scripts_human:296B
        maxmemory:0
        maxmemory_human:0B
        maxmemory_policy:noeviction
        allocator_frag_ratio:2.86
        allocator_frag_bytes:8912768
        allocator_rss_ratio:1.15
        allocator_rss_bytes:3801088
        rss_overhead_ratio:1.14
        rss_overhead_bytes:4063232
        mem_fragmentation_ratio:9.09
        mem_fragmentation_bytes:29687960
        mem_not_counted_for_evict:0
        mem_replication_backlog:20508
        mem_total_replication_buffers:20504
        mem_replica_full_sync_buffer:0
        mem_clients_slaves:0
        mem_clients_normal:2328
        mem_clients_normal_shared:0
        mem_clients_normal_unshared:0
        mem_cluster_slot_migration_output_buffer:0
        mem_cluster_slot_migration_input_buffer:0
        mem_cluster_slot_migration_input_buffer_peak:0
        mem_cluster_links:10720
        mem_aof_buffer:0
        mem_allocator:jemalloc-5.3.0
        mem_overhead_db_hashtable_rehashing:0
        active_defrag_running:0
        lazyfree_pending_objects:0
        lazyfreed_objects:0

        # Persistence
        loading:0
        async_loading:0
        current_cow_peak:0
        current_cow_size:0
        current_cow_size_age:0
        current_fork_perc:0.00
        current_save_keys_processed:0
        current_save_keys_total:0
        rdb_changes_since_last_save:0
        rdb_bgsave_in_progress:0
        rdb_last_save_time:1795885930
        rdb_last_bgsave_status:ok
        rdb_last_bgsave_time_sec:-1
        rdb_current_bgsave_time_sec:-1
        rdb_saves:0
        rdb_saves_consecutive_failures:0
        rdb_last_cow_size:0
        rdb_last_load_keys_expired:0
        rdb_last_load_keys_loaded:0
        aof_enabled:0
        aof_rewrite_in_progress:0
        aof_rewrite_scheduled:0
        aof_last_rewrite_time_sec:-1
        aof_current_rewrite_time_sec:-1
        aof_last_bgrewrite_status:ok
        aof_rewrites:0
        aof_rewrites_consecutive_failures:0
        aof_last_write_status:ok
        aof_last_cow_size:0
        backup_in_progress:0
        module_fork_in_progress:0
        module_fork_last_cow_size:0

        # Threads
        io_thread_0:clients=2,reads=42,writes=231

        # Stats
        total_connections_received:5
        total_commands_processed:42
        instantaneous_ops_per_sec:0
        total_net_input_bytes:1112
        total_net_output_bytes:32928
        total_net_repl_input_bytes:600
        total_net_repl_output_bytes:0
        instantaneous_input_kbps:0.00
        instantaneous_output_kbps:0.02
        instantaneous_input_repl_kbps:0.00
        instantaneous_output_repl_kbps:0.00
        rejected_connections:0
        sync_full:0
        sync_partial_ok:0
        sync_partial_err:0
        expired_subkeys:0
        expired_subkeys_active:0
        expired_keys:0
        expired_keys_active:0
        expired_stale_perc:0.00
        expired_time_cap_reached_count:0
        expire_cycle_cpu_milliseconds:0
        evicted_keys:0
        blessed_keys:0
        evicted_clients:0
        evicted_scripts:0
        total_eviction_exceeded_time:0
        current_eviction_exceeded_time:0
        keyspace_hits:0
        keyspace_misses:0
        pubsub_channels:0
        pubsub_patterns:0
        pubsubshard_channels:0
        latest_fork_usec:0
        total_forks:0
        migrate_cached_sockets:0
        slave_expires_tracked_keys:0
        active_defrag_hits:0
        active_defrag_misses:0
        active_defrag_key_hits:0
        active_defrag_key_misses:0
        total_active_defrag_time:0
        current_active_defrag_time:0
        tracking_total_keys:0
        tracking_total_items:0
        tracking_total_prefixes:0
        unexpected_error_replies:0
        total_error_replies:2
        dump_payload_sanitizations:0
        total_reads_processed:42
        total_writes_processed:231
        io_threaded_reads_processed:0
        io_threaded_writes_processed:0
        io_threaded_total_prefetch_batches:0
        io_threaded_total_prefetch_entries:0
        client_query_buffer_limit_disconnections:0
        client_output_buffer_limit_disconnections:0
        reply_buffer_shrinks:3
        reply_buffer_expands:0
        eventloop_cycles:4009
        eventloop_duration_sum:810260
        eventloop_duration_cmd_sum:1015
        instantaneous_eventloop_cycles_per_sec:19
        instantaneous_eventloop_duration_usec:497
        eventloop_cycles_with_clients_processing:37
        total_client_processing_events:38
        avg_pipeline_length_sum:38
        avg_pipeline_length_cnt:38
        avg_pipeline_length:1.00
        slowlog_commands_count:0
        slowlog_commands_time_ms_max:0.00
        slowlog_commands_time_ms_sum:0.00
        slow_command_off_cpu_events:0
        eventloop_off_cpu_events:0
        hash_templates:0
        hash_template_keys:0
        acl_access_denied_auth:0
        acl_access_denied_cmd:0
        acl_access_denied_key:0
        acl_access_denied_channel:0
        acl_access_denied_tls_cert:0

        # Replication
        role:slave
        master_host:172.18.0.6
        master_port:6379
        master_link_status:up
        master_last_io_seconds_ago:3
        master_sync_in_progress:0
        slave_read_repl_offset:336
        slave_repl_offset:336
        replica_full_sync_buffer_size:0
        replica_full_sync_buffer_peak:0
        master_current_sync_attempts:1
        master_total_sync_attempts:1
        master_link_up_since_seconds:229
        master_client_io_thread:0
        total_disconnect_time_sec:0
        slave_priority:100
        slave_read_only:1
        replica_announced:1
        connected_slaves:0
        master_failover_state:no-failover
        master_replid:de1a322fec9def67265d2a7eff6106dbffd11246
        master_replid2:0000000000000000000000000000000000000000
        master_repl_offset:336
        second_repl_offset:-1
        repl_backlog_active:1
        repl_backlog_size:1048576
        repl_backlog_first_byte_offset:15
        repl_backlog_histlen:322

        # CPU
        used_cpu_sys:0.347385
        used_cpu_user:0.605376
        used_cpu_sys_children:0.003558
        used_cpu_user_children:0.005088
        used_cpu_sys_main_thread:0.343448
        used_cpu_user_main_thread:0.603156

        # Hotkeys

        # Modules
        module:name=timeseries,ver=81200,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors]
        module:name=search,ver=81201,api=1,filters=0,usedby=[],using=[ReJSON],options=[handle-io-errors]
        module:name=bf,ver=81200,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors]
        module:name=vectorset,ver=1,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors|handle-repl-async-load]
        module:name=ReJSON,ver=81200,api=1,filters=0,usedby=[search],using=[],options=[handle-io-errors]

        # Errorstats
        errorstat_ERR:count=1
        errorstat_MOVED:count=1

        # Cluster
        cluster_enabled:1

        # Keyspace

        # Keysizes

        """#)

    static let cluster8InfoNode6Text = crlf(#"""
        # Server
        redis_version:8.12.0
        redis_git_sha1:00000000
        redis_git_dirty:1
        redis_build_id:fd830cb91781c231
        redis_mode:cluster
        os:Linux 6.10.14-linuxkit aarch64
        arch_bits:64
        monotonic_clock:ARM CNTVCT @ 24 ticks/us
        multiplexing_api:epoll
        atomicvar_api:c11-builtin
        gcc_version:14.2.0
        process_id:1
        process_supervised:no
        run_id:4442290b6998e34bf3955b298c612c628ec92f5e
        tcp_port:6379
        server_time_usec:1795886180641692
        uptime_in_seconds:250
        uptime_in_days:0
        hz:10
        configured_hz:10
        lru_clock:724068
        executable:/data/redis-server
        config_file:
        io_threads_active:0
        listener0:name=tcp,bind=*,bind=-::*,port=6379

        # Clients
        connected_clients:2
        cluster_connections:10
        maxclients:10000
        client_recent_max_input_buffer:24
        client_recent_max_output_buffer:0
        blocked_clients:0
        tracking_clients:0
        pubsub_clients:0
        watching_clients:0
        clients_in_timeout_table:0
        active_clients:1
        total_watched_keys:0
        total_blocking_keys:0
        total_blocking_keys_on_nokey:0

        # Memory
        used_memory:3739656
        used_memory_human:3.57M
        used_memory_rss:33460224
        used_memory_rss_human:31.91M
        used_memory_peak:3820672
        used_memory_peak_human:3.64M
        used_memory_peak_time:1795885945
        used_memory_peak_perc:97.88%
        used_memory_overhead:3387220
        used_memory_startup:3284688
        used_memory_dataset:352436
        used_memory_dataset_perc:77.46%
        allocator_allocated:14764544
        allocator_active:24772608
        allocator_resident:28901376
        allocator_muzzy:0
        total_system_memory:8217190400
        total_system_memory_human:7.65G
        used_memory_lua:32768
        used_memory_vm_eval:32768
        used_memory_lua_human:32.00K
        used_memory_scripts_eval:0
        number_of_cached_scripts:0
        number_of_functions:0
        number_of_libraries:0
        used_memory_vm_functions:34816
        used_memory_vm_total:67584
        used_memory_vm_total_human:66.00K
        used_memory_functions:296
        used_memory_hash_templates:80
        used_memory_scripts:296
        used_memory_scripts_human:296B
        maxmemory:0
        maxmemory_human:0B
        maxmemory_policy:noeviction
        allocator_frag_ratio:2.71
        allocator_frag_bytes:8180160
        allocator_rss_ratio:1.17
        allocator_rss_bytes:4128768
        rss_overhead_ratio:1.16
        rss_overhead_bytes:4558848
        mem_fragmentation_ratio:9.00
        mem_fragmentation_bytes:29740480
        mem_not_counted_for_evict:0
        mem_replication_backlog:20508
        mem_total_replication_buffers:20504
        mem_replica_full_sync_buffer:0
        mem_clients_slaves:0
        mem_clients_normal:2328
        mem_clients_normal_shared:0
        mem_clients_normal_unshared:0
        mem_cluster_slot_migration_output_buffer:0
        mem_cluster_slot_migration_input_buffer:0
        mem_cluster_slot_migration_input_buffer_peak:0
        mem_cluster_links:10720
        mem_aof_buffer:0
        mem_allocator:jemalloc-5.3.0
        mem_overhead_db_hashtable_rehashing:0
        active_defrag_running:0
        lazyfree_pending_objects:0
        lazyfreed_objects:0

        # Persistence
        loading:0
        async_loading:0
        current_cow_peak:0
        current_cow_size:0
        current_cow_size_age:0
        current_fork_perc:0.00
        current_save_keys_processed:0
        current_save_keys_total:0
        rdb_changes_since_last_save:2
        rdb_bgsave_in_progress:0
        rdb_last_save_time:1795885930
        rdb_last_bgsave_status:ok
        rdb_last_bgsave_time_sec:-1
        rdb_current_bgsave_time_sec:-1
        rdb_saves:0
        rdb_saves_consecutive_failures:0
        rdb_last_cow_size:0
        rdb_last_load_keys_expired:0
        rdb_last_load_keys_loaded:0
        aof_enabled:0
        aof_rewrite_in_progress:0
        aof_rewrite_scheduled:0
        aof_last_rewrite_time_sec:-1
        aof_current_rewrite_time_sec:-1
        aof_last_bgrewrite_status:ok
        aof_rewrites:0
        aof_rewrites_consecutive_failures:0
        aof_last_write_status:ok
        aof_last_cow_size:0
        backup_in_progress:0
        module_fork_in_progress:0
        module_fork_last_cow_size:0

        # Threads
        io_thread_0:clients=2,reads=42,writes=232

        # Stats
        total_connections_received:4
        total_commands_processed:44
        instantaneous_ops_per_sec:0
        total_net_input_bytes:1185
        total_net_output_bytes:25251
        total_net_repl_input_bytes:687
        total_net_repl_output_bytes:0
        instantaneous_input_kbps:0.01
        instantaneous_output_kbps:0.04
        instantaneous_input_repl_kbps:0.01
        instantaneous_output_repl_kbps:0.00
        rejected_connections:0
        sync_full:0
        sync_partial_ok:0
        sync_partial_err:0
        expired_subkeys:0
        expired_subkeys_active:0
        expired_keys:0
        expired_keys_active:0
        expired_stale_perc:0.00
        expired_time_cap_reached_count:0
        expire_cycle_cpu_milliseconds:0
        evicted_keys:0
        blessed_keys:0
        evicted_clients:0
        evicted_scripts:0
        total_eviction_exceeded_time:0
        current_eviction_exceeded_time:0
        keyspace_hits:0
        keyspace_misses:0
        pubsub_channels:0
        pubsub_patterns:0
        pubsubshard_channels:0
        latest_fork_usec:0
        total_forks:0
        migrate_cached_sockets:0
        slave_expires_tracked_keys:0
        active_defrag_hits:0
        active_defrag_misses:0
        active_defrag_key_hits:0
        active_defrag_key_misses:0
        total_active_defrag_time:0
        current_active_defrag_time:0
        tracking_total_keys:0
        tracking_total_items:0
        tracking_total_prefixes:0
        unexpected_error_replies:0
        total_error_replies:2
        dump_payload_sanitizations:0
        total_reads_processed:42
        total_writes_processed:232
        io_threaded_reads_processed:0
        io_threaded_writes_processed:0
        io_threaded_total_prefetch_batches:0
        io_threaded_total_prefetch_entries:0
        client_query_buffer_limit_disconnections:0
        client_output_buffer_limit_disconnections:0
        reply_buffer_shrinks:2
        reply_buffer_expands:0
        eventloop_cycles:4012
        eventloop_duration_sum:759094
        eventloop_duration_cmd_sum:836
        instantaneous_eventloop_cycles_per_sec:16
        instantaneous_eventloop_duration_usec:146
        eventloop_cycles_with_clients_processing:38
        total_client_processing_events:39
        avg_pipeline_length_sum:40
        avg_pipeline_length_cnt:39
        avg_pipeline_length:1.03
        slowlog_commands_count:0
        slowlog_commands_time_ms_max:0.00
        slowlog_commands_time_ms_sum:0.00
        slow_command_off_cpu_events:0
        eventloop_off_cpu_events:0
        hash_templates:0
        hash_template_keys:0
        acl_access_denied_auth:0
        acl_access_denied_cmd:0
        acl_access_denied_key:0
        acl_access_denied_channel:0
        acl_access_denied_tls_cert:0

        # Replication
        role:slave
        master_host:172.18.0.7
        master_port:6379
        master_link_status:up
        master_last_io_seconds_ago:1
        master_sync_in_progress:0
        slave_read_repl_offset:423
        slave_repl_offset:423
        replica_full_sync_buffer_size:0
        replica_full_sync_buffer_peak:0
        master_current_sync_attempts:1
        master_total_sync_attempts:1
        master_link_up_since_seconds:230
        master_client_io_thread:0
        total_disconnect_time_sec:0
        slave_priority:100
        slave_read_only:1
        replica_announced:1
        connected_slaves:0
        master_failover_state:no-failover
        master_replid:30a20d33edaf916d0038166df7b4471bcd37c539
        master_replid2:0000000000000000000000000000000000000000
        master_repl_offset:423
        second_repl_offset:-1
        repl_backlog_active:1
        repl_backlog_size:1048576
        repl_backlog_first_byte_offset:15
        repl_backlog_histlen:409

        # CPU
        used_cpu_sys:0.340753
        used_cpu_user:0.584398
        used_cpu_sys_children:0.005427
        used_cpu_user_children:0.006461
        used_cpu_sys_main_thread:0.340357
        used_cpu_user_main_thread:0.578435

        # Hotkeys

        # Modules
        module:name=search,ver=81201,api=1,filters=0,usedby=[],using=[ReJSON],options=[handle-io-errors]
        module:name=bf,ver=81200,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors]
        module:name=timeseries,ver=81200,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors]
        module:name=vectorset,ver=1,api=1,filters=0,usedby=[],using=[],options=[handle-io-errors|handle-repl-async-load]
        module:name=ReJSON,ver=81200,api=1,filters=0,usedby=[search],using=[],options=[handle-io-errors]

        # Errorstats
        errorstat_ERR:count=1
        errorstat_MOVED:count=1

        # Cluster
        cluster_enabled:1

        # Keyspace
        db0:keys=2,expires=0,avg_ttl=0,subexpiry=0

        # Keysizes
        db0_distrib_strings_sizes:1=2

        """#)

    static let cluster62NodesText = #"""
        45551ed236601140bfaaf35dec89e3b4d182dbbb 172.18.0.5:6379@16379 slave 9c4902d39d245756a3dd2dc1fcdbaba0b0266037 0 1795886125517 1 connected
        9c4902d39d245756a3dd2dc1fcdbaba0b0266037 172.18.0.2:6379@16379 myself,master - 0 1795886124000 1 connected 0-5460
        c6cc3aaa7afd235c0aec70f24633f2367cdac8da 172.18.0.4:6379@16379 master - 0 1795886124242 3 connected 10923-16383
        b833cc89a6e77215d55f317d4a5a3f18745d1fbc 172.18.0.3:6379@16379 master - 0 1795886124879 2 connected 5461-10922

        """#

    static let cluster62NodesFailedText = #"""
        45551ed236601140bfaaf35dec89e3b4d182dbbb 172.18.0.5:6379@16379 slave,fail 9c4902d39d245756a3dd2dc1fcdbaba0b0266037 1795886128040 1795886125517 1 connected
        9c4902d39d245756a3dd2dc1fcdbaba0b0266037 172.18.0.2:6379@16379 myself,master - 0 1795886133000 1 connected 0-5460
        c6cc3aaa7afd235c0aec70f24633f2367cdac8da 172.18.0.4:6379@16379 master - 0 1795886134438 3 connected 10923-16383
        b833cc89a6e77215d55f317d4a5a3f18745d1fbc 172.18.0.3:6379@16379 master - 0 1795886133348 2 connected 5461-10922

        """#

    static let cluster62InfoText = crlf(#"""
        cluster_state:ok
        cluster_slots_assigned:16384
        cluster_slots_ok:16384
        cluster_slots_pfail:0
        cluster_slots_fail:0
        cluster_known_nodes:4
        cluster_size:3
        cluster_current_epoch:3
        cluster_my_epoch:1
        cluster_stats_messages_ping_sent:232
        cluster_stats_messages_pong_sent:241
        cluster_stats_messages_sent:473
        cluster_stats_messages_ping_received:238
        cluster_stats_messages_pong_received:232
        cluster_stats_messages_meet_received:3
        cluster_stats_messages_received:473

        """#)

    static let cluster62InfoPrimaryText = crlf(#"""
        # Server
        redis_version:6.2.24
        redis_git_sha1:00000000
        redis_git_dirty:0
        redis_build_id:b4a55ecd78c450b9
        redis_mode:cluster
        os:Linux 6.10.14-linuxkit aarch64
        arch_bits:64
        monotonic_clock:POSIX clock_gettime
        multiplexing_api:epoll
        atomicvar_api:c11-builtin
        gcc_version:14.2.0
        process_id:1
        process_supervised:no
        run_id:ad2a12f6c27f922ead4d08e8b6f9994f81517758
        tcp_port:6379
        server_time_usec:1795886125703469
        uptime_in_seconds:208
        uptime_in_days:0
        hz:10
        configured_hz:10
        lru_clock:724013
        executable:/data/redis-server
        config_file:
        io_threads_active:0

        # Clients
        connected_clients:1
        cluster_connections:6
        maxclients:10000
        client_recent_max_input_buffer:32
        client_recent_max_output_buffer:0
        blocked_clients:0
        tracking_clients:0
        clients_in_timeout_table:0

        # Memory
        used_memory:2682104
        used_memory_human:2.56M
        used_memory_rss:15736832
        used_memory_rss_human:15.01M
        used_memory_peak:2682104
        used_memory_peak_human:2.56M
        used_memory_peak_perc:100.06%
        used_memory_overhead:2572208
        used_memory_startup:1503120
        used_memory_dataset:109896
        used_memory_dataset_perc:9.32%
        allocator_allocated:2946288
        allocator_active:10813440
        allocator_resident:12845056
        total_system_memory:8217190400
        total_system_memory_human:7.65G
        used_memory_lua:31744
        used_memory_lua_human:31.00K
        used_memory_scripts:0
        used_memory_scripts_human:0B
        number_of_cached_scripts:0
        maxmemory:0
        maxmemory_human:0B
        maxmemory_policy:noeviction
        allocator_frag_ratio:3.67
        allocator_frag_bytes:7867152
        allocator_rss_ratio:1.19
        allocator_rss_bytes:2031616
        rss_overhead_ratio:1.23
        rss_overhead_bytes:2891776
        mem_fragmentation_ratio:6.01
        mem_fragmentation_bytes:13118464
        mem_not_counted_for_evict:0
        mem_replication_backlog:1048576
        mem_clients_slaves:20512
        mem_clients_normal:0
        mem_aof_buffer:0
        mem_allocator:jemalloc-5.1.0
        active_defrag_running:0
        lazyfree_pending_objects:0
        lazyfreed_objects:0

        # Persistence
        loading:0
        current_cow_size:0
        current_cow_size_age:0
        current_fork_perc:0.00
        current_save_keys_processed:0
        current_save_keys_total:0
        rdb_changes_since_last_save:0
        rdb_bgsave_in_progress:0
        rdb_last_save_time:1795885950
        rdb_last_bgsave_status:ok
        rdb_last_bgsave_time_sec:0
        rdb_current_bgsave_time_sec:-1
        rdb_last_cow_size:266240
        aof_enabled:0
        aof_rewrite_in_progress:0
        aof_rewrite_scheduled:0
        aof_last_rewrite_time_sec:-1
        aof_current_rewrite_time_sec:-1
        aof_last_bgrewrite_status:ok
        aof_last_write_status:ok
        aof_last_cow_size:0
        module_fork_in_progress:0
        module_fork_last_cow_size:0

        # Stats
        total_connections_received:7
        total_commands_processed:188
        instantaneous_ops_per_sec:1
        total_net_input_bytes:60087
        total_net_output_bytes:21358
        instantaneous_input_kbps:0.05
        instantaneous_output_kbps:0.31
        rejected_connections:0
        sync_full:1
        sync_partial_ok:0
        sync_partial_err:1
        expired_keys:0
        expired_stale_perc:0.00
        expired_time_cap_reached_count:0
        expire_cycle_cpu_milliseconds:4
        evicted_keys:0
        keyspace_hits:0
        keyspace_misses:0
        pubsub_channels:0
        pubsub_patterns:0
        latest_fork_usec:518
        total_forks:1
        migrate_cached_sockets:0
        slave_expires_tracked_keys:0
        active_defrag_hits:0
        active_defrag_misses:0
        active_defrag_key_hits:0
        active_defrag_key_misses:0
        tracking_total_keys:0
        tracking_total_items:0
        tracking_total_prefixes:0
        unexpected_error_replies:0
        total_error_replies:1
        dump_payload_sanitizations:0
        total_reads_processed:198
        total_writes_processed:40
        io_threaded_reads_processed:0
        io_threaded_writes_processed:0

        # Replication
        role:master
        connected_slaves:1
        slave0:ip=172.18.0.5,port=6379,state=online,offset=224,lag=1
        master_failover_state:no-failover
        master_replid:c59317a29c0c56f03138cd054ab075645835423d
        master_replid2:0000000000000000000000000000000000000000
        master_repl_offset:224
        second_repl_offset:-1
        repl_backlog_active:1
        repl_backlog_size:1048576
        repl_backlog_first_byte_offset:1
        repl_backlog_histlen:224

        # CPU
        used_cpu_sys:0.245536
        used_cpu_user:0.229752
        used_cpu_sys_children:0.001551
        used_cpu_user_children:0.001609
        used_cpu_sys_main_thread:0.242994
        used_cpu_user_main_thread:0.229826

        # Modules

        # Errorstats
        errorstat_MOVED:count=1

        # Cluster
        cluster_enabled:1

        # Keyspace

        """#)

    static let cluster62InfoReplicaText = crlf(#"""
        # Server
        redis_version:6.2.24
        redis_git_sha1:00000000
        redis_git_dirty:0
        redis_build_id:b4a55ecd78c450b9
        redis_mode:cluster
        os:Linux 6.10.14-linuxkit aarch64
        arch_bits:64
        monotonic_clock:POSIX clock_gettime
        multiplexing_api:epoll
        atomicvar_api:c11-builtin
        gcc_version:14.2.0
        process_id:1
        process_supervised:no
        run_id:a25b7bb546fdbf5c41e2b3ff20a694d3cfecfd62
        tcp_port:6379
        server_time_usec:1795886125765234
        uptime_in_seconds:208
        uptime_in_days:0
        hz:10
        configured_hz:10
        lru_clock:724013
        executable:/data/redis-server
        config_file:
        io_threads_active:0

        # Clients
        connected_clients:2
        cluster_connections:6
        maxclients:10000
        client_recent_max_input_buffer:16
        client_recent_max_output_buffer:0
        blocked_clients:0
        tracking_clients:0
        clients_in_timeout_table:0

        # Memory
        used_memory:2682064
        used_memory_human:2.56M
        used_memory_rss:16105472
        used_memory_rss_human:15.36M
        used_memory_peak:2682064
        used_memory_peak_human:2.56M
        used_memory_peak_perc:100.86%
        used_memory_overhead:2572192
        used_memory_startup:1503120
        used_memory_dataset:109872
        used_memory_dataset_perc:9.32%
        allocator_allocated:3826544
        allocator_active:11272192
        allocator_resident:13238272
        total_system_memory:8217190400
        total_system_memory_human:7.65G
        used_memory_lua:31744
        used_memory_lua_human:31.00K
        used_memory_scripts:0
        used_memory_scripts_human:0B
        number_of_cached_scripts:0
        maxmemory:0
        maxmemory_human:0B
        maxmemory_policy:noeviction
        allocator_frag_ratio:2.95
        allocator_frag_bytes:7445648
        allocator_rss_ratio:1.17
        allocator_rss_bytes:1966080
        rss_overhead_ratio:1.22
        rss_overhead_bytes:2867200
        mem_fragmentation_ratio:6.15
        mem_fragmentation_bytes:13487144
        mem_not_counted_for_evict:0
        mem_replication_backlog:1048576
        mem_clients_slaves:0
        mem_clients_normal:20496
        mem_aof_buffer:0
        mem_allocator:jemalloc-5.1.0
        active_defrag_running:0
        lazyfree_pending_objects:0
        lazyfreed_objects:0

        # Persistence
        loading:0
        current_cow_size:0
        current_cow_size_age:0
        current_fork_perc:0.00
        current_save_keys_processed:0
        current_save_keys_total:0
        rdb_changes_since_last_save:0
        rdb_bgsave_in_progress:0
        rdb_last_save_time:1795885917
        rdb_last_bgsave_status:ok
        rdb_last_bgsave_time_sec:-1
        rdb_current_bgsave_time_sec:-1
        rdb_last_cow_size:0
        aof_enabled:0
        aof_rewrite_in_progress:0
        aof_rewrite_scheduled:0
        aof_last_rewrite_time_sec:-1
        aof_current_rewrite_time_sec:-1
        aof_last_bgrewrite_status:ok
        aof_last_write_status:ok
        aof_last_cow_size:0
        module_fork_in_progress:0
        module_fork_last_cow_size:0

        # Stats
        total_connections_received:2
        total_commands_processed:23
        instantaneous_ops_per_sec:0
        total_net_input_bytes:658
        total_net_output_bytes:14850
        instantaneous_input_kbps:0.00
        instantaneous_output_kbps:0.02
        rejected_connections:0
        sync_full:0
        sync_partial_ok:0
        sync_partial_err:0
        expired_keys:0
        expired_stale_perc:0.00
        expired_time_cap_reached_count:0
        expire_cycle_cpu_milliseconds:0
        evicted_keys:0
        keyspace_hits:0
        keyspace_misses:0
        pubsub_channels:0
        pubsub_patterns:0
        latest_fork_usec:0
        total_forks:0
        migrate_cached_sockets:0
        slave_expires_tracked_keys:0
        active_defrag_hits:0
        active_defrag_misses:0
        active_defrag_key_hits:0
        active_defrag_key_misses:0
        tracking_total_keys:0
        tracking_total_items:0
        tracking_total_prefixes:0
        unexpected_error_replies:0
        total_error_replies:0
        dump_payload_sanitizations:0
        total_reads_processed:25
        total_writes_processed:172
        io_threaded_reads_processed:0
        io_threaded_writes_processed:0

        # Replication
        role:slave
        master_host:172.18.0.2
        master_port:6379
        master_link_status:up
        master_last_io_seconds_ago:9
        master_sync_in_progress:0
        slave_read_repl_offset:224
        slave_repl_offset:224
        slave_priority:100
        slave_read_only:1
        replica_announced:1
        connected_slaves:0
        master_failover_state:no-failover
        master_replid:c59317a29c0c56f03138cd054ab075645835423d
        master_replid2:0000000000000000000000000000000000000000
        master_repl_offset:224
        second_repl_offset:-1
        repl_backlog_active:1
        repl_backlog_size:1048576
        repl_backlog_first_byte_offset:1
        repl_backlog_histlen:224

        # CPU
        used_cpu_sys:0.249748
        used_cpu_user:0.205033
        used_cpu_sys_children:0.000632
        used_cpu_user_children:0.000835
        used_cpu_sys_main_thread:0.249142
        used_cpu_user_main_thread:0.204536

        # Modules

        # Errorstats

        # Cluster
        cluster_enabled:1

        # Keyspace

        """#)

}
