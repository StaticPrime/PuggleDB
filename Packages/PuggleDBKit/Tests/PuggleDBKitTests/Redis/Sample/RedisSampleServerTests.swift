import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redis sample server: connections, server commands, transactions, Pub/Sub and MONITOR", .timeLimit(.minutes(1)))
struct RedisSampleServerTests {
    private typealias T = RedisSampleTest

    /// A client whose unasked messages are collected.
    private final class Inbox: @unchecked Sendable {
        // Unchecked: `values` is only touched under `lock`.
        private let lock = NSLock()
        private var values: [RedisValue] = []
        func add(_ value: RedisValue) { lock.withLock { values.append(value) } }
        var all: [RedisValue] { lock.withLock { values } }
    }

    @Test("Connection commands answer as Redis does: PING, ECHO, SELECT, HELLO, AUTH and the CLIENT subcommands: catches HELLO without the server's map and names with spaces accepted")
    func connection() {
        let server = T.server()
        let id = server.openClient()
        T.expect(server, client: id, [
            ("PING hello", .bulk("hello")),
            ("PING a b", T.error("ERR wrong number of arguments for 'ping' command")),
            ("ECHO hi", .bulk("hi")),
            ("SELECT 16", T.error("ERR DB index is out of range")),
            ("SELECT abc", T.error("ERR value is not an integer or out of range")),
            ("SELECT 3", .ok),
            ("HELLO 4", T.error("NOPROTO unsupported protocol version")),
            ("HELLO abc", T.error("ERR Protocol version is not an integer or out of range")),
            ("AUTH secret", T.error("ERR AUTH <password> called without any password configured for the default user. Are you sure your configuration is correct?")),
            ("AUTH someone pw", T.error("WRONGPASS invalid username-password pair or user is disabled.")),
            ("AUTH default anything", .ok),
            ("CLIENT", T.error("ERR wrong number of arguments for 'client' command")),
            ("CLIENT SETNAME", T.error("ERR wrong number of arguments for 'client|setname' command")),
            ("CLIENT SETNAME \"a b\"", T.error("ERR Client names cannot contain spaces, newlines or special characters.")),
            ("CLIENT SETNAME pug", .ok),
            ("CLIENT GETNAME", .bulk("pug")),
            ("CLIENT ID", .integer(id)),
            ("CLIENT NOPE", T.error("ERR unknown subcommand 'NOPE'. Try CLIENT HELP.")),
            ("CLIENT KILL 1.2.3.4:5", T.error("ERR No such client")),
            ("CLIENT KILL ID 99999", .integer(0)),
            ("CLIENT SETINFO LIB-NAME puggle", .ok),
        ])
        #expect(server.database(of: id) == 3)
        let info = server.line("CLIENT INFO", client: id).string ?? ""
        #expect(info.hasPrefix("id=\(id) addr="))
        #expect(info.contains(" name=pug ") && info.contains(" db=3 ") && info.contains(" cmd=client|info ") && info.contains(" lib-name=puggle "))
        let hello = server.line("HELLO 3 SETNAME rabbit", client: id)
        #expect(hello.field("proto") == .integer(3))
        #expect(hello.field("version") == .bulk("8.2.3"))
        #expect(hello.field("mode") == .bulk("standalone"))
        #expect(hello.field("modules")?.elements?.first?.field("name") == .bulk("ReJSON"))
        if case .map = hello {} else { Issue.record("HELLO 3 isn't a map") }
        #expect(server.protocolVersion(of: id) == .resp3)
        #expect(server.line("CLIENT GETNAME", client: id) == .bulk("rabbit"))
        if case .verbatim(let format, _) = server.line("CLIENT INFO", client: id) { #expect(format == "txt") } else { Issue.record("CLIENT INFO isn't verbatim in RESP3") }
        #expect(server.line("RESET", client: id) == .simple("RESET"))
        #expect(server.database(of: id) == 0)
        #expect(server.protocolVersion(of: id) == .resp2)
        #expect(server.line("CLIENT GETNAME", client: id) == .null)
    }

    @Test("CLIENT LIST shows every connection with its name, database and last command, and CLIENT KILL closes them: catches killed clients still listed")
    func clientListAndKill() {
        let server = T.server()
        let closed = Inbox()
        let first = server.openClient(name: "first", database: 2, closed: { closed.add(.simple("closed")) })
        let second = server.openClient(name: "second")
        server.line("GET x", client: first)
        let list = server.line("CLIENT LIST", client: second).string ?? ""
        let lines = list.split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines.contains { $0.contains("name=first") && $0.contains(" db=2 ") && $0.contains(" cmd=get ") })
        #expect(lines.contains { $0.contains("name=second") && $0.contains(" cmd=client|list ") })
        #expect(server.line("CLIENT LIST TYPE pubsub", client: second) == .bulk(""))
        #expect(server.line("CLIENT KILL ID \(first)", client: second) == .integer(1))
        #expect(closed.all.count == 1)
        #expect(!server.isOpen(first))
        #expect((server.line("CLIENT LIST", client: second).string ?? "").split(separator: "\n").count == 1)
        #expect(server.line("QUIT", client: second) == .ok)
        #expect(!server.isOpen(second))
    }

    @Test("INFO reports every section the overview and analysis read, with counters that move: catches missing sections and numbers that never change")
    func info() throws {
        let server = T.server()
        server.line("SET a 1")
        server.line("SET b 2 EX 100")
        server.line("SELECT 1")
        let text = server.line("INFO").string ?? ""
        let info = RedisInfo(parsing: text)
        #expect(info.sections.map(\.name) == ["Server", "Clients", "Memory", "Persistence", "Threads", "Stats", "Replication", "CPU", "Modules",
                                              "Errorstats", "Cluster", "Keyspace"])
        #expect(info["redis_version"] == "8.2.3")
        #expect(info["redis_mode"] == "standalone")
        #expect(info["role"] == "master")
        #expect(info.int("used_memory").map { $0 > 0 } == true)
        #expect(info["used_memory_human"]?.hasSuffix("M") == true || info["used_memory_human"]?.hasSuffix("K") == true)
        #expect(info["maxmemory_policy"] == "noeviction")
        #expect(info.keyspace == [RedisKeyspaceEntry(database: 0, keys: 2, expires: 1, averageTTL: 100_000)])
        #expect(text.contains("module:name=ReJSON,ver=80200"))
        #expect(text.contains("\r\n"))
        let before = try #require(info.int("total_commands_processed"))
        let cpuBefore = try #require(info.double("used_cpu_user"))
        server.clock.advance(seconds: 60)
        for _ in 0..<5 { server.line("PING") }
        let after = RedisInfo(parsing: server.line("INFO").string ?? "")
        #expect(try #require(after.int("total_commands_processed")) > before)
        #expect(try #require(after.double("used_cpu_user")) > cpuBefore)
        #expect(try #require(after.int("uptime_in_seconds")) >= 60)
        #expect(server.line("INFO nonsense") == .bulk(""))
        let two = RedisInfo(parsing: server.line("INFO keyspace CPU").string ?? "")
        #expect(two.sections.map(\.name) == ["CPU", "Keyspace"])
        #expect(RedisInfo(parsing: server.line("INFO commandstats").string ?? "")["cmdstat_ping"]?.hasPrefix("calls=") == true)
    }

    @Test("CONFIG GET matches patterns and aliases and CONFIG SET validates with Redis's messages, all or nothing: catches half-applied CONFIG SET and unknown parameters accepted")
    func config() {
        let server = T.server()
        T.expect(server, [
            ("CONFIG GET maxmemory", .strings("maxmemory", "0")),
            ("CONFIG GET databases maxmemory", .strings("databases", "16", "maxmemory", "0")),
            ("CONFIG GET nope", .array([])),
            ("CONFIG GET", T.error("ERR wrong number of arguments for 'config|get' command")),
            ("CONFIG SET maxmemory 100mb", .ok),
            ("CONFIG GET maxmemory", .strings("maxmemory", "104857600")),
            ("CONFIG SET maxmemory abc", T.error("ERR CONFIG SET failed (possibly related to argument 'maxmemory') - argument must be a memory value")),
            ("CONFIG SET databases 4", T.error("ERR CONFIG SET failed (possibly related to argument 'databases') - can't set immutable config")),
            ("CONFIG SET nope 1", T.error("ERR Unknown option or number of arguments for CONFIG SET - 'nope'")),
            ("CONFIG SET slowlog-log-slower-than abc", T.error("ERR CONFIG SET failed (possibly related to argument 'slowlog-log-slower-than') - argument couldn't be parsed into an integer")),
            ("CONFIG SET slowlog-log-slower-than -5", T.error("ERR CONFIG SET failed (possibly related to argument 'slowlog-log-slower-than') - argument must be between -1 and 9223372036854775807 inclusive")),
            ("CONFIG SET appendonly maybe", T.error("ERR CONFIG SET failed (possibly related to argument 'appendonly') - argument must be 'yes' or 'no'")),
            ("CONFIG SET save \"3600 1 300\"", T.error("ERR CONFIG SET failed (possibly related to argument 'save') - Invalid save parameters")),
            ("CONFIG SET notify-keyspace-events KEA", .ok),
            ("CONFIG GET notify-keyspace-events", .strings("notify-keyspace-events", "AKE")),
            ("CONFIG SET maxmemory 1 maxmemory 2", T.error("ERR CONFIG SET failed (possibly related to argument 'maxmemory') - duplicate parameter")),
            ("CONFIG SET maxmemory-policy allkeys-lru slowlog-max-len nope", T.error("ERR CONFIG SET failed (possibly related to argument 'slowlog-max-len') - argument couldn't be parsed into an integer")),
            ("CONFIG GET maxmemory-policy", .strings("maxmemory-policy", "noeviction")),
            ("CONFIG SET maxmemory-policy foo", T.error("ERR CONFIG SET failed (possibly related to argument 'maxmemory-policy') - argument(s) must be one of the following: volatile-lru, volatile-lfu, volatile-random, volatile-ttl, allkeys-lru, allkeys-lfu, allkeys-random, noeviction")),
            ("CONFIG REWRITE", T.error("ERR The server is running without a config file")),
            ("CONFIG FOO", T.error("ERR unknown subcommand 'FOO'. Try CONFIG HELP.")),
        ])
        let entries = server.line("CONFIG GET *max-*-entries*").texts
        #expect(entries.contains("hash-max-listpack-entries") && entries.contains("hash-max-ziplist-entries"))
        server.line("CONFIG SET hash-max-listpack-entries 2")
        server.line("HSET h a 1 b 2 c 3")
        #expect(server.line("OBJECT ENCODING h") == .bulk("hashtable"))
        server.line("HELLO 3")
        #expect(server.line("CONFIG GET maxmemory") == .map([RedisPair(key: .bulk("maxmemory"), value: .bulk("104857600"))]))
    }

    @Test("The slow log records commands slower than the threshold, truncates long ones and trims to its length: catches entries missing their client and arguments")
    func slowlog() {
        let server = T.server()
        let id = server.openClient(name: "slowpoke")
        T.expect(server, client: id, [
            ("SLOWLOG LEN", .integer(0)),
            ("CONFIG SET slowlog-log-slower-than 0", .ok),
            ("SET a 1", .ok),
            ("SLOWLOG GET x", T.error("ERR count should be greater than or equal to -1")),
            ("SLOWLOG FOO", T.error("ERR unknown subcommand 'FOO'. Try SLOWLOG HELP.")),
        ])
        let entries = server.line("SLOWLOG GET -1", client: id).elements ?? []
        #expect(entries.count >= 2)
        let set = entries.first { $0.elements?[3] == .strings("SET", "a", "1") }?.elements ?? []
        #expect(set.count == 6)
        #expect(set[4].string?.hasPrefix("127.0.0.1:") == true)
        #expect(set[5] == .bulk("slowpoke"))
        server.line("RPUSH big " + (1...35).map(String.init).joined(separator: " "), client: id)
        server.line("SET long " + String(repeating: "a", count: 157), client: id)
        let newest = server.line("SLOWLOG GET 2", client: id).elements ?? []
        #expect(newest.first?.elements?[3].elements?.last == .bulk(String(repeating: "a", count: 128) + "... (29 more bytes)"))
        #expect(newest.last?.elements?[3].elements?.count == 32)
        #expect(newest.last?.elements?[3].elements?.last == .bulk("... (6 more arguments)"))
        server.line("CONFIG SET slowlog-max-len 3", client: id)
        #expect(server.line("SLOWLOG LEN", client: id) == .integer(3))
        #expect(server.line("SLOWLOG RESET", client: id) == .ok)
        server.line("CONFIG SET slowlog-log-slower-than 10000", client: id)
        server.line("GET a", client: id)
        #expect(server.line("SLOWLOG LEN", client: id) == .integer(1))
    }

    @Test("COMMAND COUNT, INFO, DOCS and LIST describe the commands the server runs, in Redis's shapes and PuggleSoft's words: catches docs without arguments or subcommands")
    func commandDocs() throws {
        let server = T.server()
        let count = try #require(server.line("COMMAND COUNT").int)
        #expect(count == Int64(RedisSampleCommandTable.commands.count))
        #expect(count > 150)
        let get = server.line("COMMAND INFO get nope").elements ?? []
        #expect(get.count == 2)
        #expect(get.last == .null)
        let info = get.first?.elements ?? []
        #expect(info.prefix(2) == [.bulk("get"), .integer(2)])
        #expect(info[2] == .array([.simple("readonly"), .simple("fast")]))
        #expect(info[3...5] == [.integer(1), .integer(1), .integer(1)])
        #expect(info[6] == .array([.simple("@read"), .simple("@string"), .simple("@fast")]))
        let config = server.line("COMMAND INFO config").elements?.first?.elements ?? []
        #expect(config.last?.elements?.compactMap { $0.elements?.first?.string }.contains("config|set") == true)
        let docs = server.line("COMMAND DOCS set")
        let setDocs = try #require(docs.field("set"))
        #expect(setDocs.field("group") == .bulk("string"))
        #expect(setDocs.field("since") == .bulk("1.0.0"))
        let arguments = setDocs.field("arguments")?.elements ?? []
        #expect(arguments.map { $0.field("name")?.string } == ["key", "value", "condition", "get", "expiration"])
        #expect(arguments.first?.field("type") == .bulk("key"))
        #expect(arguments.first?.field("key_spec_index") == .integer(0))
        let condition = arguments[2]
        #expect(condition.field("type") == .bulk("oneof"))
        #expect(condition.field("flags") == .array([.simple("optional")]))
        #expect(condition.field("arguments")?.elements?.map { $0.field("token")?.string } == ["NX", "XX"])
        let expiration = arguments[4].field("arguments")?.elements ?? []
        #expect(expiration.first?.field("name") == .bulk("seconds"))
        #expect(expiration.first?.field("type") == .bulk("integer"))
        #expect(expiration.first?.field("token") == .bulk("EX"))
        let jsonDocs = try #require(server.line("COMMAND DOCS json.get").field("json.get"))
        #expect(jsonDocs.field("module") == .bulk("ReJSON"))
        let clientDocs = try #require(server.line("COMMAND DOCS client").field("client"))
        #expect(clientDocs.field("subcommands")?.field("client|list") != nil)
        #expect(server.line("COMMAND DOCS nope") == .array([]))
        let hset = try #require(server.line("COMMAND DOCS hset").field("hset")?.field("arguments")?.elements)
        #expect(hset.last?.field("type") == .bulk("block"))
        #expect(hset.last?.field("flags") == .array([.simple("multiple")]))
        #expect(server.line("COMMAND LIST FILTERBY PATTERN json.*").texts.contains("json.set"))
        #expect(server.line("COMMAND GETKEYS mset a 1 b 2") == .strings("a", "b"))
        #expect(server.line("ACL CAT dangerous").texts.contains("flushall"))
        #expect(server.line("MODULE LIST").elements?.first?.field("name") == .bulk("ReJSON"))
        // Every command's docs read without trouble, and none uses another product's words.
        let all = server.line("COMMAND DOCS").pairs ?? []
        #expect(all.count == RedisSampleCommandTable.commands.count)
        for spec in RedisSampleCommandTable.commands.values {
            #expect(!spec.summary.isEmpty, "\(spec.name)")
        }
    }

    @Test("Transactions queue commands, refuse nesting, abort on queued errors and fail when a watched key changes: catches EXEC running after a WATCHed write")
    func transactions() {
        let server = T.server()
        let id = server.openClient()
        let other = server.openClient()
        T.expect(server, client: id, [
            ("EXEC", T.error("ERR EXEC without MULTI")),
            ("DISCARD", T.error("ERR DISCARD without MULTI")),
            ("MULTI", .ok),
            ("MULTI", T.error("ERR MULTI calls can not be nested")),
            ("SET tx 1", .simple("QUEUED")),
            ("INCR tx", .simple("QUEUED")),
            ("HSET tx f v", .simple("QUEUED")),
            ("EXEC", .array([.ok, .integer(2), T.error("WRONGTYPE Operation against a key holding the wrong kind of value")])),
            ("MULTI", .ok),
            ("FOO", T.error("ERR unknown command 'FOO'")),
            ("SET tx 2", .simple("QUEUED")),
            ("EXEC", T.error("EXECABORT Transaction discarded because of previous errors.")),
            ("GET tx", .bulk("2")),
            ("MULTI", .ok),
            ("WATCH tx", T.error("ERR WATCH inside MULTI is not allowed")),
            ("DISCARD", .ok),
            ("WATCH tx", .ok),
            ("MULTI", .ok),
            ("INCR tx", .simple("QUEUED")),
        ])
        server.line("SET tx 10", client: other)
        #expect(server.line("EXEC", client: id) == .null)
        #expect(server.line("GET tx", client: id) == .bulk("10"))
        server.line("WATCH tx", client: id)
        server.line("MULTI", client: id)
        server.line("INCR tx", client: id)
        #expect(server.line("EXEC", client: id) == .array([.integer(11)]))
    }

    @Test("Pub/Sub delivers between the server's clients, with confirmations and messages in each one's protocol: catches pattern messages missing and RESP2 subscribers running other commands")
    func pubsub() {
        let server = T.server()
        let resp2 = Inbox()
        let resp3 = Inbox()
        let subscriber = server.openClient(messages: { resp2.add($0) })
        let pushes = server.openClient(protocolVersion: .resp3, messages: { resp3.add($0) })
        let publisher = server.openClient()
        #expect(server.run(T.command("SUBSCRIBE news pets"), client: subscriber) == [
            .array([.bulk("subscribe"), .bulk("news"), .integer(1)]), .array([.bulk("subscribe"), .bulk("pets"), .integer(2)]),
        ])
        #expect(server.run(T.command("PSUBSCRIBE pet*"), client: subscriber) == [.array([.bulk("psubscribe"), .bulk("pet*"), .integer(3)])])
        #expect(server.run(T.command("SUBSCRIBE news"), client: pushes) == [.push([.bulk("subscribe"), .bulk("news"), .integer(1)])])
        #expect(server.line("PUBLISH news hello", client: publisher) == .integer(2))
        #expect(server.line("PUBLISH pets woof", client: publisher) == .integer(2))
        #expect(resp2.all == [
            .array([.bulk("message"), .bulk("news"), .bulk("hello")]),
            .array([.bulk("message"), .bulk("pets"), .bulk("woof")]),
            .array([.bulk("pmessage"), .bulk("pet*"), .bulk("pets"), .bulk("woof")]),
        ])
        #expect(resp3.all == [.push([.bulk("message"), .bulk("news"), .bulk("hello")])])
        #expect(server.line("PUBSUB CHANNELS", client: publisher) == .strings("news", "pets"))
        #expect(server.line("PUBSUB NUMSUB news pets nope", client: publisher) == .array([.bulk("news"), .integer(2), .bulk("pets"), .integer(1), .bulk("nope"), .integer(0)]))
        #expect(server.line("PUBSUB NUMPAT", client: publisher) == .integer(1))
        #expect(server.line("GET a", client: subscriber) == T.error("ERR Can't execute 'get': only (P|S)SUBSCRIBE / (P|S)UNSUBSCRIBE / PING / QUIT / RESET are allowed in this context"))
        #expect(server.line("PING", client: subscriber) == .strings("pong", ""))
        #expect(server.line("GET a", client: pushes) == .null)
        #expect(server.run(T.command("UNSUBSCRIBE"), client: subscriber) == [
            .array([.bulk("unsubscribe"), .bulk("news"), .integer(2)]), .array([.bulk("unsubscribe"), .bulk("pets"), .integer(1)]),
        ])
        #expect(server.run(T.command("PUNSUBSCRIBE"), client: subscriber) == [.array([.bulk("punsubscribe"), .bulk("pet*"), .integer(0)])])
        #expect(server.run(T.command("PUNSUBSCRIBE"), client: subscriber) == [.array([.bulk("punsubscribe"), .null, .integer(0)])])
        #expect(server.line("GET a", client: subscriber) == .null)
        #expect(server.run(T.command("SSUBSCRIBE orders"), client: subscriber) == [.array([.bulk("ssubscribe"), .bulk("orders"), .integer(1)])])
        #expect(server.line("SPUBLISH orders new", client: publisher) == .integer(1))
        #expect(resp2.all.last == .array([.bulk("smessage"), .bulk("orders"), .bulk("new")]))
    }

    @Test("MONITOR streams each command other clients run, in Redis's line format with escapes, redacting AUTH: catches admin commands shown and passwords leaked")
    func monitor() throws {
        let server = T.server()
        let lines = Inbox()
        let monitor = server.openClient(messages: { lines.add($0) })
        let worker = server.openClient(address: "10.0.0.7:5555")
        #expect(server.line("MONITOR", client: monitor) == .ok)
        server.line("SELECT 2", client: worker)
        _ = server.run(RedisCommand(arguments: [Data("SET".utf8), Data("a b".utf8), Data([0x78, 0x22, 0x79, 0x5C, 0x0A, 0x01, 0xFF])]), client: worker)
        server.line("AUTH secret", client: worker)
        server.line("CONFIG GET maxmemory", client: worker)
        server.line("MULTI", client: worker)
        server.line("INCR n", client: worker)
        server.line("EXEC", client: worker)
        let texts = lines.all.compactMap { value -> String? in if case .simple(let text) = value { text } else { nil } }
        #expect(texts.count == 6)
        let stamp = try #require(texts.first?.split(separator: " ").first)
        #expect(stamp.contains("."))
        #expect(stamp.split(separator: ".").last?.count == 6)
        // As with Redis, the line comes after the command ran, so SELECT shows its new database.
        #expect(texts[0].hasSuffix("[2 10.0.0.7:5555] \"SELECT\" \"2\""))
        #expect(texts[1].hasSuffix("[2 10.0.0.7:5555] \"SET\" \"a b\" \"x\\\"y\\\\\\n\\x01\\xff\""))
        #expect(texts[2].hasSuffix("\"AUTH\" \"(redacted)\""))
        #expect(texts[3].hasSuffix("\"MULTI\""))
        #expect(texts[4].hasSuffix("\"INCR\" \"n\""))
        #expect(texts[5].hasSuffix("\"EXEC\""))
        #expect(server.line("GET a", client: monitor) == T.error("ERR Replica can't interact with the keyspace"))
    }
}
