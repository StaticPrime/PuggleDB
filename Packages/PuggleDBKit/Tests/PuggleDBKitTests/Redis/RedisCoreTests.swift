import Foundation
import Testing
@testable import PuggleDBKit

/// The Redis types every layer shares: replies, commands as lines, INFO, slots, versions, key names, and Redis
/// connections and queries in the library.
@Suite("Redis core")
struct RedisCoreTests {
    // MARK: Replies

    @Test("Replies read as text, numbers, booleans, elements and pairs whichever protocol sent them")
    func replyAccessors() {
        #expect(RedisValue.bulk("12").int == 12)
        #expect(RedisValue.integer(5).string == "5")
        #expect(RedisValue.bulk("1.5").double == 1.5)
        #expect(RedisValue.bulk("-inf").double == -.infinity)
        #expect(RedisValue.integer(1).bool == true)
        #expect(RedisValue.integer(2).bool == nil)
        #expect(RedisValue.verbatim(format: "txt", text: "hi").string == "hi")
        let flat = RedisValue.strings("name", "pug", "age", "3")
        #expect(flat.pairs?.count == 2)
        #expect(flat.field("age")?.int == 3)
        let map = RedisValue.map([RedisPair(key: .bulk("length"), value: .integer(4))])
        #expect(map.field("length")?.int == 4)
        #expect(RedisValue.array([.integer(1)]).pairs == nil)
        #expect(RedisValue.null.isNull)
    }

    @Test("An error reply's code is its first word in capitals, else ERR: catches MOVED or WRONGTYPE replies not recognized")
    func errorCodes() {
        #expect(RedisError(message: "WRONGTYPE Operation against a key holding the wrong kind of value").code == "WRONGTYPE")
        #expect(RedisError(message: "MOVED 3999 127.0.0.1:6381").code == "MOVED")
        #expect(RedisError(message: "ERR unknown command 'FOO'").text == "unknown command 'FOO'")
        #expect(RedisError(message: "something went wrong").code == "ERR")
        #expect(throws: RedisError.self) { try RedisValue.error(RedisError(message: "ERR no")).unwrapped() }
    }

    // MARK: Command lines

    @Test("Lines split as Redis's own command line splits them", arguments: [
        ("SET key value", ["SET", "key", "value"]),
        ("  GET   spaced  ", ["GET", "spaced"]),
        (#"SET "a key" "line\nbreak""#, ["SET", "a key", "line\nbreak"]),
        (#"SET 'it\'s' x"#, ["SET", "it's", "x"]),
        (#"ECHO "\x41\x42""#, ["ECHO", "AB"]),
        (#"ECHO a"b c""#, ["ECHO", "ab c"]),
        ("", []),
        (#"ECHO """#, ["ECHO", ""]),
    ])
    func splitting(_ line: String, _ expected: [String]) throws {
        #expect(try RedisCommandLine.split(line) == expected.map { Data($0.utf8) })
    }

    @Test("Lines that can't be read say why: catches a command sent with a quote missing", arguments: [
        (#"SET "open"#, RedisCommandLineError.unbalancedQuotes),
        (#"SET 'open"#, RedisCommandLineError.unbalancedQuotes),
        (#"SET "a"b"#, RedisCommandLineError.textAfterClosingQuote),
    ])
    func badLines(_ line: String, _ error: RedisCommandLineError) {
        #expect(throws: error) { try RedisCommandLine.split(line) }
    }

    @Test("Any bytes quote into a line that splits back to the same bytes: catches binary keys garbled by the Workbench")
    func quotingRoundTrips() throws {
        let arguments: [Data] = [Data("plain".utf8), Data("with space".utf8), Data(#"quote " and \ backslash"#.utf8), Data(),
                                 Data([0x00, 0xFF, 0x0A, 0x41]), Data("café ☕︎".utf8), Data("tab\there".utf8), Data("it's".utf8)]
        let line = RedisCommandLine.line(arguments)
        #expect(try RedisCommandLine.split(line) == arguments)
        #expect(RedisCommandLine.quote(Data("plain".utf8)) == "plain")
        #expect(RedisCommandLine.quote(Data()) == #""""#)
        #expect(RedisCommand("SET", "a key", 3).description == #"SET "a key" 3"#)
    }

    @Test("Doubles are written the way Redis reads them")
    func doubleArguments() {
        #expect(RedisArgument(3.0).data == Data("3".utf8))
        #expect(RedisArgument(1.5).data == Data("1.5".utf8))
        #expect(RedisArgument(Double.infinity).data == Data("inf".utf8))
        #expect(RedisArgument(-Double.infinity).data == Data("-inf".utf8))
    }

    // MARK: INFO, slots, versions

    @Test("INFO reads into sections, fields and the keyspace")
    func info() {
        let text = "# Server\r\nredis_version:8.2.1\r\nredis_mode:standalone\r\n\r\n# Clients\r\nconnected_clients:3\r\n\r\n# Keyspace\r\ndb0:keys=12,expires=2,avg_ttl=5000\r\ndb3:keys=1,expires=0,avg_ttl=0\r\n"
        let info = RedisInfo(parsing: text)
        #expect(info.sections.map(\.name) == ["Server", "Clients", "Keyspace"])
        #expect(info["redis_version"] == "8.2.1")
        #expect(info.int("connected_clients") == 3)
        #expect(info.section("server")?["redis_mode"] == "standalone")
        #expect(info.keyspace == [RedisKeyspaceEntry(database: 0, keys: 12, expires: 2, averageTTL: 5000), RedisKeyspaceEntry(database: 3, keys: 1)])
    }

    @Test("Keys hash to Redis Cluster's slots, hash tags included: catches commands sent to the wrong node")
    func slots() {
        #expect(RedisSlots.crc16(Array("123456789".utf8)[...]) == 0x31C3)
        #expect(RedisSlots.slot(for: "foo") == 12182)
        #expect(RedisSlots.slot(for: "{user1000}.following") == RedisSlots.slot(for: "user1000"))
        #expect(RedisSlots.slot(for: "foo{}{bar}") == RedisSlots.slot(for: "foo{}{bar}".data(using: .utf8)!))
        #expect(RedisSlots.slot(for: "foo{}{bar}") != RedisSlots.slot(for: "bar"))
    }

    @Test("Versions read from servers and modules, and compare")
    func versions() {
        #expect(RedisVersion("7.2.4") == RedisVersion(7, 2, 4))
        #expect(RedisVersion("8.0.0-rc1") == RedisVersion(8))
        #expect(RedisVersion("garbage") == nil)
        #expect(RedisVersion(moduleVersion: 20810) == RedisVersion(2, 8, 10))
        #expect(RedisVersion(6, 2) < RedisVersion(7))
        #expect(RedisCapabilities(version: RedisVersion(7, 4)).hashFieldExpiration)
        #expect(!RedisCapabilities(version: RedisVersion(5, 0, 14)).acl)
    }

    // MARK: Keys

    @Test("Key names show as text with bytes that aren't UTF-8 escaped, and every key keeps a distinct name")
    func keyNames() {
        #expect(RedisKey("user:1").text == "user:1")
        #expect(RedisKey(Data([0x61, 0xFF, 0x62])).text == #"a\xffb"#)
        #expect(RedisKey(#"a\xffb"#).text == #"a\\xffb"#)
        #expect(RedisKey("é").hex == "c3a9")
        #expect(RedisKey(Data([0x61, 0xFF])).display(.hex) == "61ff")
        #expect(RedisKey("a") < RedisKey("b"))
    }

    @Test("TTL replies read as never, a time, or gone")
    func ttl() {
        #expect(RedisTTL(ttlReply: -1) == .persistent)
        #expect(RedisTTL(ttlReply: -2) == .missing)
        #expect(RedisTTL(pttlReply: 1500).seconds == 2)
        #expect(RedisKeyType(rawValue: "ReJSON-RL") == .json)
        #expect(RedisKeyType(rawValue: "mystery").displayName == "mystery")
    }

    // MARK: Library

    @Test("A Redis connection saves and reads back with its tags: catches saved Redis connections lost at launch")
    func libraryRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDBTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("Connections.json")
        var profile = RedisProfile(name: "Cache", deployment: .sentinel, hosts: [RedisHost(host: "s1", port: 26379), RedisHost(host: "s2", port: 26379)],
                                   sentinel: RedisSentinelSettings(group: "mymaster", username: "watcher"), username: "app", database: 3)
        profile.tls = TLSSettings(isEnabled: true, allowsInvalidHostnames: true)
        profile.keyDelimiters = [":", "/"]
        profile.environment = .production
        profile.compression = .zstd
        var saved = SavedConnection(redis: profile)
        saved.tags = [ConnectionTag(key: " Env ", value: "PRODUCTION")]
        let store = ConnectionLibraryStore(fileURL: url)
        try store.save(ConnectionLibrary(connections: [saved]))
        let loaded = ConnectionLibraryStore(fileURL: url).load()
        #expect(loaded.problem == nil)
        #expect(loaded.library.connections == [saved])
        #expect(loaded.library.connections.first?.tags.first?.description == "env: production")
        #expect(loaded.library.connections.first?.serverDescription == "mymaster via s1:26379 +1")
    }

    @Test("A Redis connection saved by an older version, with fields missing, still opens: catches connections hidden by a new field")
    func profileFromOlderFile() throws {
        let id = UUID()
        let json = #"{"id": "\#(id.uuidString)", "hosts": [{"host": "cache.example.com", "port": 6380}]}"#
        let profile = try JSONDecoder().decode(RedisProfile.self, from: Data(json.utf8))
        #expect(profile.hosts == [RedisHost(host: "cache.example.com", port: 6380)])
        #expect(profile.keyDelimiters == [":"])
        #expect(profile.deployment == .automatic)
        #expect(profile.suggestedName == "cache.example.com:6380")
        #expect(profile.duplicate(id: ConnectionProfile.ID(UUID())).lastConnectedAt == nil)
    }

    @Test("Redis commands and searches save as queries and read back")
    func savedQueries() throws {
        let bodies: [QueryBody] = [.redis("SET a 1\nGET a"),
                                   .redisSearch(RedisSavedSearch(index: "idx:dogs", command: "FT.SEARCH idx:dogs @breed:{pug}", builder: Data("{}".utf8)))]
        for body in bodies {
            let data = try JSONEncoder().encode(body)
            #expect(try JSONDecoder().decode(QueryBody.self, from: data) == body)
        }
        #expect(bodies[1].text == "FT.SEARCH idx:dogs @breed:{pug}")
        #expect(bodies[1].kind.displayName == "Redis Search")
    }

    @Test("The sentinels' password is a secret of its own")
    func sentinelSecret() {
        var secrets = ConnectionSecrets(password: "primary")
        secrets[.sentinelPassword] = Data("watch".utf8)
        #expect(secrets.sentinelPassword == "watch")
        #expect(!secrets.description.contains("watch"))
    }

    @Test("Connection strings are recognized by their scheme")
    func recognizesConnectionStrings() {
        #expect(RedisConnectionString.looksLikeConnectionString("redis://localhost"))
        #expect(RedisConnectionString.looksLikeConnectionString(" REDISS://cache:6380 "))
        #expect(!RedisConnectionString.looksLikeConnectionString("mongodb://localhost"))
    }

    // MARK: Test support

    @Test("The scripted session answers, records and binds runners to databases and nodes")
    func scriptedSession() async throws {
        let session = ScriptedRedisSession(replies: ["GET a": .bulk("1"), "DBSIZE": .integer(2)])
        #expect(try await session.runner(database: 2).send(RedisCommand("GET", "a")).string == "1")
        let replies = try await session.pipeline([RedisCommand("DBSIZE"), RedisCommand("NOPE")], database: 0)
        #expect(replies.first?.int == 2)
        #expect(replies.last?.error != nil)
        await #expect(throws: RedisError.self) { try await session.send(RedisCommand("NOPE"), database: 0) }
        #expect(session.sent.first?.database == 2)
        #expect(session.sentLines == ["GET a", "DBSIZE", "NOPE", "NOPE"])
    }
}
