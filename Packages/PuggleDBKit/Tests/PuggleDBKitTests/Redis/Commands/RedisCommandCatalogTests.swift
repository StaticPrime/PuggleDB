import Foundation
import Testing
@testable import PuggleDBKit

/// The command catalog read from what real servers answered to `COMMAND` and `COMMAND DOCS` (Redis 8.12 in RESP3,
/// 7.2 in RESP2, and 6.2 and 5 with PuggleDB’s own grammar), its searches, groups, syntax lines and templates.
@Suite("Redis command catalog", .timeLimit(.minutes(1)))
struct RedisCommandCatalogTests {
    private let redis8 = RedisCommandCatalogFixtures.redis8
    private let redis72 = RedisCommandCatalogFixtures.redis72
    private let redis62 = RedisCommandCatalogFixtures.redis62
    private let redis5 = RedisCommandCatalogFixtures.redis5

    // MARK: Reading

    @Test("Redis 8’s COMMAND DOCS in RESP3 gives every command its documentation, module commands included: catches RESP3 maps not read")
    func redis8Docs() throws {
        #expect(redis8.commands.count > 600)
        let set = try #require(redis8.doc(named: "set"))
        #expect(set.source == .server)
        #expect(set.summary.hasPrefix("Sets the string value of a key"))
        #expect(set.since == "1.0.0")
        #expect(set.group == .builtIn("string"))
        #expect(set.complexity == "O(1)")
        #expect(set.history.first == RedisCommandDoc.Change(version: "2.6.12", text: "Added the `EX`, `PX`, `NX` and `XX` options."))
        #expect(set.arity == -3)
        #expect(set.flags == ["write", "denyoom"])
        #expect(set.aclCategories == ["write", "string", "slow"])
        #expect(set.firstKey == 1 && set.lastKey == 1 && set.keyStep == 1)
        #expect(set.keySpecs.first?.beginSearch == .index(1))
        #expect(set.syntax == "SET key value [NX | XX | IFEQ ifeq-value | IFNE ifne-value | IFDEQ ifdeq-digest | IFDNE ifdne-digest] [GET] "
                + "[EX seconds | PX milliseconds | EXAT unix-time-seconds | PXAT unix-time-milliseconds | KEEPTTL]")
        let search = try #require(redis8.doc(named: "FT.SEARCH"))
        #expect(search.module == "search")
        #expect(search.group.displayName == "Search" && search.group.isModule)
        #expect(search.arguments.first?.summary?.contains("name of the index") == true)
        let json = try #require(redis8.doc(named: "json.get"))
        #expect(json.name == "JSON.GET")
        #expect(json.syntax == "JSON.GET key [INDENT indent] [NEWLINE newline] [SPACE space] [FORMAT <STRING | EXPAND1 | EXPAND>] [path [path ...]]")
        #expect(redis8.doc(named: "VADD")?.group.displayName == "Vector Set")
        #expect(redis8.doc(named: "TS.RANGE")?.group.displayName == "Time Series")
    }

    @Test("Container commands list their subcommands, each documented under its two-word name: catches CLIENT LIST missing from the catalog")
    func subcommands() throws {
        let client = try #require(redis8.doc(named: "CLIENT"))
        #expect(client.subcommands.contains("CLIENT LIST"))
        #expect(client.subcommands.contains("CLIENT KILL"))
        let list = try #require(redis8.doc(named: "client|list"))
        #expect(list.container == "CLIENT")
        #expect(list.syntax == "CLIENT LIST [TYPE <NORMAL | MASTER | REPLICA | PUBSUB>] [ID client-id [client-id ...]]")
        #expect(list.tips.contains("nondeterministic_output"))
        #expect(list.aclCategories.contains("dangerous"))
        #expect(redis8.doc(for: RedisCommand("client", "list"))?.name == "CLIENT LIST")
        #expect(redis8.doc(for: RedisCommand("client", "nosuch"))?.name == "CLIENT")
        #expect(redis8.doc(for: RedisCommand("GET", "client"))?.name == "GET")
        #expect(redis8.doc(named: "FT.CONFIG GET")?.container == "FT.CONFIG")
    }

    @Test("Syntax lines follow the documentation’s conventions: choices in <…>, repeats with ..., keywords written again when the server says so", arguments: [
        ("GEORADIUS", "GEORADIUS key longitude latitude radius <M | KM | FT | MI> [WITHCOORD] [WITHDIST] [WITHHASH] [COUNT count [ANY]] [ASC | DESC] [STORE key | STOREDIST key]"),
        ("SORT", "SORT key [BY pattern] [LIMIT offset count] [GET pattern [GET pattern ...]] [ASC | DESC] [ALPHA] [STORE destination]"),
        ("ZADD", "ZADD key [NX | XX] [GT | LT] [CH] [INCR] score member [score member ...]"),
        ("PING", "PING [message]"),
        ("DBSIZE", "DBSIZE"),
    ])
    func syntaxLines(_ name: String, _ syntax: String) {
        #expect(redis8.doc(named: name)?.syntax == syntax)
    }

    @Test("Deprecated commands say since when and what replaces them: catches GEORADIUS offered without a warning")
    func deprecation() throws {
        let georadius = try #require(redis8.doc(named: "GEORADIUS"))
        #expect(georadius.isDeprecated)
        #expect(georadius.deprecatedSince == "6.2.0")
        #expect(georadius.replacedBy?.contains("GEOSEARCH") == true)
        #expect(redis8.doc(named: "GET")?.isDeprecated == false)
    }

    @Test("Redis 7.2’s COMMAND DOCS in RESP2 reads the same way as RESP3’s: catches flat key-value arrays not read as maps")
    func redis72Docs() throws {
        let set = try #require(redis72.doc(named: "SET"))
        #expect(set.source == .server)
        #expect(set.syntax == "SET key value [NX | XX] [GET] [EX seconds | PX milliseconds | EXAT unix-time-seconds | PXAT unix-time-milliseconds | KEEPTTL]")
        #expect(redis72.doc(named: "CLIENT LIST")?.syntax == "CLIENT LIST [TYPE <NORMAL | MASTER | REPLICA | PUBSUB>] [ID client-id [client-id ...]]")
        #expect(redis72.doc(named: "FT.SEARCH") == nil)
        #expect(redis72.doc(named: "HEXPIRE") == nil)
        #expect(redis8.doc(named: "HEXPIRE") != nil)
        #expect(redis72.groups.allSatisfy { !$0.isModule })
    }

    @Test("Redis 6.2 has no COMMAND DOCS, so PuggleDB’s grammar documents common commands it lists, and ACL categories group the rest: catches an empty Command Helper on older servers")
    func redis62Grammar() throws {
        let set = try #require(redis62.doc(named: "SET"))
        #expect(set.source == .builtIn)
        #expect(set.syntax == "SET key value [NX | XX] [GET] [EX seconds | PX milliseconds | EXAT unix-time-seconds | PXAT unix-time-milliseconds | KEEPTTL]")
        #expect(set.arity == -3)
        #expect(set.aclCategories.contains("string"))
        let clientList = try #require(redis62.doc(named: "CLIENT LIST"))
        #expect(clientList.source == .builtIn)
        #expect(clientList.container == "CLIENT")
        #expect(redis62.doc(named: "CLIENT")?.subcommands.contains("CLIENT LIST") == true)
        let lpushx = try #require(redis62.doc(named: "LPUSHX"))
        #expect(lpushx.source == .none)
        #expect(lpushx.group == .builtIn("list"))
        #expect(lpushx.syntax == "LPUSHX")
        #expect(redis62.doc(named: "HEXPIRE") == nil)
    }

    @Test("Redis 5 gets the grammar only for commands it has, and groups from the grammar: catches GETDEL offered on a server without it")
    func redis5Grammar() {
        #expect(redis5.doc(named: "GETDEL") == nil)
        #expect(redis5.doc(named: "COPY") == nil)
        #expect(redis5.doc(named: "SUNIONSTORE")?.group == .builtIn("set"))
        #expect(redis5.doc(named: "XADD")?.source == .builtIn)
        #expect(redis5.doc(named: "LPUSHX")?.group == .other)
        #expect(redis5.doc(named: "SET")?.aclCategories == [])
    }

    @Test("A server that refuses COMMAND still gets the grammar for every command it covers: catches an empty catalog behind restrictive ACLs")
    func noReplies() {
        let catalog = RedisCommandCatalog(commandInfo: nil, commandDocs: nil, serverVersion: RedisVersion(6, 2))
        #expect(catalog.doc(named: "SET")?.source == .builtIn)
        #expect(catalog.doc(named: "CONFIG GET")?.container == "CONFIG")
        #expect(catalog.doc(named: "CONFIG")?.subcommands.contains("CONFIG GET") == true)
    }

    // MARK: Key positions

    @Test("Key positions come from key specifications, or from the first and last key and step: catches MSET’s values taken for keys", arguments: [
        ("MSET a 1 b 2", [1, 3]),
        ("SET k v", [1]),
        ("BLPOP a b 5", [1, 2]),
        ("ZUNIONSTORE dest 2 a b WEIGHTS 1 2", [1, 3, 4]),
        ("XREAD COUNT 1 STREAMS s1 s2 0 0", [4, 5]),
        ("OBJECT ENCODING k", [2]),
        ("PING", []),
    ])
    func keyPositions(_ line: String, _ positions: [Int]) throws {
        let command = RedisCommand(arguments: try RedisCommandLine.split(line))
        let doc = try #require(redis8.doc(for: command))
        #expect(doc.keyPositions(in: command) == positions)
        // Redis 5 has only first, last and step.
        if let old = redis5.doc(for: command), old.keySpecs.isEmpty, !doc.flags.contains("movablekeys") {
            #expect(old.keyPositions(in: command) == positions)
        }
    }

    // MARK: Groups and searching

    @Test("Groups are Redis’s own, then one per module type: catches the probabilistic module’s commands lumped together")
    func groups() {
        let names = redis8.groups.map(\.displayName)
        #expect(names.contains("String") && names.contains("Sorted Set") && names.contains("Pub/Sub") && names.contains("Keys"))
        for module in ["Search", "JSON", "Time Series", "Bloom Filter", "Cuckoo Filter", "Count-Min Sketch", "Top-K", "T-Digest", "Vector Set"] {
            #expect(names.contains(module), "missing \(module)")
        }
        let firstModule = redis8.groups.firstIndex { $0.isModule } ?? 0
        #expect(redis8.groups[..<firstModule].allSatisfy { !$0.isModule })
        #expect(redis8.groups[firstModule...].allSatisfy { $0.isModule })
        #expect(!names.contains("Other"))
    }

    @Test("Searching ranks the exact name, then names that start with it, names that hold it, then summaries: catches EXPIRE buried under PEXPIRETIME")
    func searching() {
        let results = redis8.search("expire").map(\.name)
        #expect(results.first == "EXPIRE")
        #expect(results.firstIndex(of: "EXPIREAT")! < results.firstIndex(of: "PEXPIRE")!)
        #expect(results.contains("HEXPIRE"))
        // Summaries are searched too, and every word of the text must appear.
        let summary = redis8.search("consumer group").map(\.name)
        #expect(summary.contains("XGROUP CREATE"))
        #expect(redis8.search("client list").first?.name == "CLIENT LIST")
        #expect(redis8.search("zzz-nothing").isEmpty)
    }

    @Test("A group limits the search, and empty text lists the group: catches the filter ignored while typing")
    func groupFilter() throws {
        let json = try #require(redis8.groups.first { $0.id == "json" })
        let all = redis8.search("", in: json)
        #expect(!all.isEmpty && all.allSatisfy { $0.name.hasPrefix("JSON.") })
        #expect(redis8.search("get", in: json).first?.name == "JSON.GET")
        #expect(redis8.search("", in: nil).count == redis8.commands.filter { !$0.isInternal }.count)
    }

    @Test("Internal commands stay out of lists unless asked for: catches REPLCONF and _FT.DEBUG offered in the Helper")
    func internalCommands() {
        let listed = Set(redis8.search("").map(\.name))
        #expect(!listed.contains("_FT.DEBUG"))
        #expect(!listed.contains("FT._CREATEIFNX"))
        #expect(!listed.contains("SEARCH.CLUSTERINFO"))
        #expect(!listed.contains("TIMESERIES.CLUSTERSET"))
        #expect(listed.contains("FT._LIST"))
        #expect(redis8.doc(named: "REPLCONF")?.isInternal == true)
        #expect(Set(redis8.search("", includingInternal: true).map(\.name)).contains("_FT.DEBUG"))
    }

    // MARK: Templates

    @Test("Insert writes the required arguments with placeholders to fill in turn: catches a template that inserts the whole syntax line")
    func templates() throws {
        let set = try #require(redis8.doc(named: "SET")).template()
        #expect(set.text == "SET key value")
        #expect(set.placeholders.map(\.name) == ["key", "value"])
        #expect(set.placeholders.map { (set.text as NSString).substring(with: $0.range) } == ["key", "value"])
        let lmove = try #require(redis8.doc(named: "LMOVE")).template()
        #expect(lmove.text == "LMOVE source destination LEFT LEFT")
        #expect(lmove.placeholders[2].choices == ["LEFT", "RIGHT"])
        let withOptional = try #require(redis8.doc(named: "SET")).template(includingOptional: true)
        #expect(withOptional.text.hasPrefix("SET key value [NX | XX"))
        #expect(withOptional.placeholders.count == 5)
        #expect(withOptional.placeholders[2].isOptional)
        let clientKill = try #require(redis8.doc(named: "CLIENT GETNAME")).template()
        #expect(clientKill.text == "CLIENT GETNAME" && clientKill.placeholders.isEmpty)
        let xread = try #require(redis8.doc(named: "XREAD")).template()
        #expect(xread.text == "XREAD STREAMS key id")
    }

    // MARK: Caching and loading

    @Test("Catalogs are cached by server version and modules, in memory and on disk: catches COMMAND DOCS read again on every connect")
    func caching() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("puggledb-catalog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = RedisServerInfo.scripted(version: RedisVersion(8, 12, 0), modules: [RedisModule(name: "search", version: RedisVersion(8, 12, 1))])
        let key = RedisCommandCatalogCache.key(for: server)
        #expect(key == "redis 8.12.0 search@8.12.1")
        let cache = RedisCommandCatalogCache(directory: directory)
        #expect(cache.catalog(for: key) == nil)
        cache.store(redis72, for: key)
        #expect(cache.catalog(for: key) == redis72)
        // A new cache on the same folder reads the file back.
        let reopened = RedisCommandCatalogCache(directory: directory)
        let read = try #require(reopened.catalog(for: key))
        #expect(read.commands == redis72.commands)
        #expect(read.serverVersion == redis72.serverVersion)
        #expect(reopened.catalog(for: "redis 8.12.0 ") == nil)
        reopened.removeAll()
        #expect(RedisCommandCatalogCache(directory: directory).catalog(for: key) == nil)
    }

    @Test("Loading asks COMMAND, then COMMAND DOCS on Redis 7 and later, and uses the cache the next time: catches docs asked of Redis 6")
    func loading() async throws {
        let info = try RedisCommandCatalogFixtures.reply("redis-7.2-command.resp")
        let docs = try RedisCommandCatalogFixtures.reply("redis-7.2-command-docs.resp")
        let session = ScriptedRedisSession(server: .scripted(version: RedisVersion(7, 2, 17)), replies: ["COMMAND": info, "COMMAND DOCS": docs])
        let cache = RedisCommandCatalogCache()
        let catalog = try await RedisCommandCatalog.load(from: session, cache: cache)
        #expect(catalog.doc(named: "SET")?.source == .server)
        #expect(session.sentLines == ["COMMAND", "COMMAND DOCS"])
        _ = try await RedisCommandCatalog.load(from: session, cache: cache)
        #expect(session.sentLines.count == 2)

        let old = ScriptedRedisSession(server: .scripted(version: RedisVersion(6, 2, 24)), replies: ["COMMAND": try RedisCommandCatalogFixtures.reply("redis-6.2-command.resp")])
        let oldCatalog = try await RedisCommandCatalog.load(from: old, cache: nil)
        #expect(old.sentLines == ["COMMAND"])
        #expect(oldCatalog.doc(named: "SET")?.source == .builtIn)
    }

    @Test("A refused COMMAND DOCS leaves the grammar in its place, and a lost connection is thrown: catches ACL errors failing the whole catalog")
    func refusedDocs() async throws {
        let info = try RedisCommandCatalogFixtures.reply("redis-6.2-command.resp")
        let session = ScriptedRedisSession(server: .scripted(version: RedisVersion(7, 2)), replies: ["COMMAND": info])
        let catalog = try await RedisCommandCatalog.load(from: session, cache: nil)
        #expect(catalog.doc(named: "SET")?.source == .builtIn)

        let lost = RedisWorkbenchTestSession { _, _, _ in .null }
        let failing = FailingRedisCatalogRunner()
        await #expect(throws: DatabaseError.self) {
            _ = try await RedisCommandCatalog.load(using: failing, server: lost.server, cache: nil)
        }
    }
}

/// A runner whose connection is gone.
private struct FailingRedisCatalogRunner: RedisCommandRunner {
    func send(_ command: RedisCommand) async throws -> RedisValue {
        throw DatabaseError.connection(message: "The connection was lost.")
    }

    func pipeline(_ commands: [RedisCommand]) async throws -> [RedisValue] {
        throw DatabaseError.connection(message: "The connection was lost.")
    }
}
