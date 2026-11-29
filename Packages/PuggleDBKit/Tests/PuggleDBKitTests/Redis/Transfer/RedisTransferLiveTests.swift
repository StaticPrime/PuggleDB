import Foundation
import Testing
@testable import PuggleDBKit

/// Live servers for the transfer suites. `PUGGLEDB_LIVE_REDIS_URI` is a Redis 8 (see `RedisLive`);
/// `PUGGLEDB_LIVE_REDIS_72_URI` is a Redis 7.2 for copies between versions, for example
/// `docker run -d --rm --name puggledb-test-transfer-old -p 127.0.0.1:56481:6379 redis:7.2-alpine` and
/// `PUGGLEDB_LIVE_REDIS_72_URI=redis://127.0.0.1:56481`. Its database 1 is emptied, key by key, by the suite that uses
/// it. On the Redis 8 every database comes from `RedisScratchDatabases`, and nothing is flushed.
enum RedisTransferLive {
    static var oldURI: String? { ProcessInfo.processInfo.environment["PUGGLEDB_LIVE_REDIS_72_URI"] }
    static var hasOldServer: Bool { RedisLive.isAvailable && oldURI != nil }

    /// A session to the older server, in `database`, emptied first.
    static func oldSession(database: Int) async throws -> any RedisSession {
        guard let oldURI else { throw DatabaseError.configuration(message: "PUGGLEDB_LIVE_REDIS_72_URI isn't set.") }
        var (profile, password) = try RedisConnectionString.parse(oldURI)
        profile.database = database
        let session = try await RedisClientConnector(appVersion: "test").connect(RedisConnectionRequest(profile: profile, secrets: ConnectionSecrets(password: password)))
        try await RedisLive.emptyDatabase(database, of: session)
        return session
    }

    static let binary = Data([0x00, 0xFF, 0xFE, 0x0A, 0x22, 0x5C, 0x80])

    private static func command(_ arguments: [Any]) -> RedisCommand {
        RedisCommand(arguments: arguments.map { argument in
            switch argument {
            case let data as Data: data
            case let text as String: Data(text.utf8)
            default: Data("\(argument)".utf8)
            }
        })
    }

    /// Keys of every type in a database: binary names and values, TTLs (a hash field’s too), a stream with a group, a
    /// consumer and a pending entry, a JSON document, a time series, a Bloom filter, a vector set, and keys large enough
    /// to go in parts.
    static func fill(_ session: any RedisSession, database: Int) async throws {
        let commands: [[Any]] = [
            ["SET", "user:1", "Ada \"Lovelace\"\nline two"],
            ["SET", binary, binary + Data("tail".utf8), "PX", 600_000],
            ["HSET", "profile:1", "name", "Ada", binary, binary],
            ["HPEXPIRE", "profile:1", 300_000, "FIELDS", 1, "name"],
            ["RPUSH", "queue", "a", binary, "", "c d"],
            ["PEXPIRE", "queue", 120_000],
            ["SADD", "tags", "x", "y", binary],
            ["ZADD", "scores", "-1.5", "low", "1e300", "high", "0.1", binary, "inf", "inf"],
            ["XADD", "events", "1700000000000-0", "f", "v"],
            ["XADD", "events", "1700000000000-1", "f", binary, "f", "again"],
            ["XGROUP", "CREATE", "events", "workers", "0"],
            ["XREADGROUP", "GROUP", "workers", "w1", "COUNT", 1, "STREAMS", "events", ">"],
            ["XGROUP", "CREATECONSUMER", "events", "workers", "idle"],
            ["JSON.SET", "doc", "$", #"{"name":"Ada","n":12.5,"tags":["a","b"],"nested":{"x":null}}"#],
            ["TS.CREATE", "series"],
            ["TS.ADD", "series", 1000, 1.5],
            ["TS.ADD", "series", 2000, 2.5],
            ["BF.ADD", "bloom", "item"],
            ["VADD", "vectors", "VALUES", 3, 0.1, 0.2, 0.3, "element"],
            ["SET", "big", String(repeating: "0123456789", count: 250_000)],
        ]
        let replies = try await session.pipeline(commands.map(command), database: database)
        if let error = replies.compactMap(\.error).first { throw error }
        let list = (0..<2_500).map { "item \($0)" }
        _ = try await session.send(command(["RPUSH", "long"] + list), database: database)
        let fields = (0..<1_500).flatMap { ["f\($0)", "v\($0)"] }
        _ = try await session.send(command(["HSET", "wide"] + fields), database: database)
    }

    /// Every key of a database and what it holds, in words that compare: values by type (sets and hashes sorted), whether
    /// it expires, a stream's groups, consumers and pending entries; a module's value as its `DUMP` payload unless asked
    /// not to. Each step is one pipeline for every key, so a busy machine adds a few waits, not one per command.
    static func snapshot(_ session: any RedisSession, database: Int, payloads: Bool = true) async throws -> [Data: String] {
        var keys: [Data] = []
        for node in await session.primaries {
            var cursor = Data("0".utf8)
            repeat {
                let reply = try await session.send(RedisCommand("SCAN", RedisArgument(cursor), "COUNT", 1000), database: database, on: node)
                cursor = reply.elements?[0].data ?? Data("0".utf8)
                keys += reply.elements?[1].elements?.compactMap(\.data) ?? []
            } while cursor != Data("0".utf8)
        }
        func line(_ reply: RedisValue) -> String {
            switch reply {
            case .bulk(let data): data.map { String(format: "%02x", $0) }.joined()
            case .array(let items), .set(let items): "[" + items.map(line).joined(separator: ",") + "]"
            case .map(let pairs): "{" + pairs.map { line($0.key) + ":" + line($0.value) }.joined(separator: ",") + "}"
            default: reply.string ?? "\(reply)"
            }
        }
        func pipeline(_ commands: [RedisCommand]) async throws -> [RedisValue] {
            commands.isEmpty ? [] : try await session.pipeline(commands, database: database)
        }
        let basics = try await pipeline(keys.flatMap { [RedisCommand("TYPE", RedisArgument($0)), RedisCommand("PTTL", RedisArgument($0))] })
        let types = keys.indices.map { basics[$0 * 2].string ?? "" }
        // Each key's commands for its value, in one pipeline; `slots` says where each key's replies start.
        var commands: [RedisCommand] = []
        var slots: [Int] = []
        for (key, type) in zip(keys, types) {
            slots.append(commands.count)
            let k = RedisArgument(key)
            switch type {
            case "string": commands.append(RedisCommand("GET", k))
            case "hash": commands.append(RedisCommand("HGETALL", k))
            case "list": commands.append(RedisCommand("LRANGE", k, 0, -1))
            case "set": commands.append(RedisCommand("SMEMBERS", k))
            case "zset": commands.append(RedisCommand("ZRANGE", k, 0, -1, "WITHSCORES"))
            case "stream": commands += [RedisCommand("XRANGE", k, "-", "+"), RedisCommand("XINFO", "STREAM", k), RedisCommand("XINFO", "GROUPS", k)]
            case "ReJSON-RL": commands.append(RedisCommand("JSON.GET", k, "."))
            default: if payloads { commands.append(RedisCommand("DUMP", k)) }
            }
        }
        let values = try await pipeline(commands)
        // Then what the values name: hash fields' times to live, and each stream group's consumers and pending entries.
        var more: [RedisCommand] = []
        var moreSlots: [Int: Int] = [:]
        for (index, (key, type)) in zip(keys, types).enumerated() {
            if type == "hash", session.server.capabilities.hashFieldExpiration {
                let fields = (values[slots[index]].pairs ?? []).compactMap(\.key.data)
                moreSlots[index] = more.count
                more.append(RedisCommand(arguments: [Data("HPTTL".utf8), key, Data("FIELDS".utf8), Data("\(fields.count)".utf8)] + fields))
            } else if type == "stream" {
                moreSlots[index] = more.count
                for group in values[slots[index] + 2].elements ?? [] {
                    let name = RedisArgument(group.field("name")?.data ?? Data())
                    more += [RedisCommand("XINFO", "CONSUMERS", RedisArgument(key), name), RedisCommand("XPENDING", RedisArgument(key), name, "-", "+", 100)]
                }
            }
        }
        let details = try await pipeline(more)
        var result: [Data: String] = [:]
        for (index, (key, type)) in zip(keys, types).enumerated() {
            let expires = (basics[index * 2 + 1].int ?? -1) >= 0
            let slot = slots[index]
            var value: String
            switch type {
            case "hash":
                let pairs = values[slot].pairs ?? []
                value = pairs.map { line($0.key) + "=" + line($0.value) }.sorted().joined(separator: ",")
                if let detail = moreSlots[index] {
                    let ttls = details[detail].elements ?? []
                    value += " ttls " + zip(pairs, ttls).filter { ($0.1.int ?? -1) >= 0 }.map { line($0.0.key) }.sorted().joined(separator: ",")
                }
            case "set":
                value = values[slot].elements?.map(line).sorted().joined(separator: ",") ?? ""
            case "stream":
                value = line(values[slot])
                let info = values[slot + 1]
                value += " last " + (info.field("last-generated-id")?.string ?? "") + " added " + (info.field("entries-added")?.string ?? "")
                var detail = moreSlots[index] ?? 0
                for group in values[slot + 2].elements ?? [] {
                    value += " group " + line(group.field("name") ?? .null) + " " + (group.field("last-delivered-id")?.string ?? "")
                        + " read " + (group.field("entries-read")?.string ?? "")
                    let consumers = details[detail].elements ?? []
                    value += " consumers " + consumers.compactMap { $0.field("name")?.string }.sorted().joined(separator: ",")
                    // A pending entry's ID, consumer and deliveries; how long it has been idle changes as the test runs.
                    let pending = details[detail + 1].elements ?? []
                    value += " pending " + pending.map { entry in (entry.elements ?? []).enumerated().filter { $0.offset != 2 }.map { line($0.element) }.joined(separator: "/") }
                        .joined(separator: ",")
                    detail += 2
                }
            case "string", "list", "zset", "ReJSON-RL":
                value = line(values[slot])
            default:
                value = payloads ? line(values[slot]) : ""
            }
            result[key] = type + (expires ? " expiring " : " ") + value
        }
        return result
    }
}

/// Exports, imports, copies and uploads against real servers: a round trip through each file format on Redis 8, copies
/// between two Redis 8 sessions (whole, with DUMP and RESTORE) and from Redis 8 to 7.2 (by type), and an upload of
/// 100,000 commands. Each test takes one database from the shared pool, never two, so no test holds one while it
/// waits for another; a round trip empties its database, key by key, and reads the file back into it.
@Suite("Live: Redis transfer", .enabled(if: RedisLive.isAvailable), .timeLimit(.minutes(3)))
struct RedisTransferLiveTests {
    @Test("Every type goes through the key file and back exactly: catches a type or a TTL lost on the way to a file")
    func keyFileRoundTrip() async throws {
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await RedisLive.withScratchDatabase { session, database in
            try await RedisTransferLive.fill(session, database: database)
            let file = folder.appendingPathComponent("keys.jsonl")
            let exported = try await RedisExportJob(filter: RedisTransferFilter(database: database), format: .jsonLines(includesStreamGroups: true),
                                                    destination: .file(file)).run(session: session)
            #expect(exported.failed == 0, "\(exported.issues)")
            let before = try await RedisTransferLive.snapshot(session, database: database)
            #expect(exported.documents == before.count)
            try await RedisLive.emptyDatabase(database, of: session)
            let imported = try await RedisImportJob(file: file, format: .jsonLines, database: database).run(session: session)
            #expect(imported.failed == 0 && imported.documents == before.count, "\(imported.issues)")
            #expect(try await RedisTransferLive.snapshot(session, database: database) == before)
        }
    }

    @Test("Every type goes through a commands file and a bulk upload back exactly: catches a file a real server won't replay")
    func commandsRoundTrip() async throws {
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await RedisLive.withScratchDatabase { session, database in
            try await RedisTransferLive.fill(session, database: database)
            let file = folder.appendingPathComponent("keys.txt")
            let exported = try await RedisExportJob(filter: RedisTransferFilter(database: database), format: .commands(replacesKeys: true, includesStreamGroups: true),
                                                    destination: .file(file)).run(session: session)
            #expect(exported.failed == 0, "\(exported.issues)")
            let before = try await RedisTransferLive.snapshot(session, database: database)
            try await RedisLive.emptyDatabase(database, of: session)
            let uploaded = try await RedisBulkUpload(input: .file(file), database: database).run(session: session)
            #expect(uploaded.failed == 0, "\(uploaded.issues)")
            #expect(try await RedisTransferLive.snapshot(session, database: database) == before)
        }
    }

    @Test("Between two Redis 8 sessions every key goes whole with DUMP and RESTORE: catches a copy that falls back when it needn't")
    func copyWhole() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            try await RedisTransferLive.fill(session, database: database)
            let before = try await RedisTransferLive.snapshot(session, database: database)
            // A session of its own is another connection to the copy, so the keys go with DUMP and RESTORE rather than
            // COPY; they land beside the originals, under a prefix, and the filter lists the originals so none is copied
            // twice.
            let target = try await RedisLive.session(database: database)
            let prefix = Data("copy:".utf8)
            let filter = RedisTransferFilter(database: database, keys: before.keys.map(RedisKey.init))
            let report = try await RedisCopyJob(filter: filter, targetDatabase: database, rename: RedisTransferKeyRename(removingBytes: Data(), addingBytes: prefix))
                .run(from: session, to: target)
            await target.disconnect()
            #expect(report.failed == 0 && report.documents == before.count, "\(report.issues)")
            #expect(report.parts == [TransferReport.Part(name: "Copied whole with DUMP and RESTORE", documents: before.count)])
            // A time series' payload holds its own key's name, so modules' values compare by what they hold instead.
            var copies: [Data: String] = [:]
            for (key, value) in try await RedisTransferLive.snapshot(session, database: database, payloads: false) where key.starts(with: prefix) {
                copies[Data(key.dropFirst(prefix.count))] = value
            }
            #expect(copies == (try await RedisTransferLive.snapshot(session, database: database, payloads: false)).filter { !$0.key.starts(with: prefix) })
            let samples = try await session.pipeline([RedisCommand("TS.RANGE", "series", "-", "+"), RedisCommand("TS.RANGE", "copy:series", "-", "+"),
                                                      RedisCommand("BF.EXISTS", "copy:bloom", "item"), RedisCommand("VCARD", "copy:vectors")], database: database)
            #expect(samples[0] == samples[1] && samples[0].elements?.count == 2 && samples[2].bool == true && samples[3].int == 1)
        }
    }

    @Test("Within one Redis 8 connection keys go with COPY, renamed by prefix: catches COPY's DB option sent wrong")
    func copyWithinConnection() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            try await RedisTransferLive.fill(session, database: database)
            let report = try await RedisCopyJob(filter: RedisTransferFilter(database: database, pattern: "user:*"), targetDatabase: database,
                                                rename: RedisTransferKeyRename(adding: "copy:")).run(from: session, to: session)
            #expect(report.parts == [TransferReport.Part(name: "Copied with COPY", documents: 1)])
            #expect(try await session.send(RedisCommand("GET", "copy:user:1"), database: database).string == "Ada \"Lovelace\"\nline two")
        }
    }

    @Test("From Redis 8 to 7.2 the keys go by type, those 7.2 can't hold are issues, and fields' own TTLs are noted: catches a copy to an older server that fails every key")
    func copyToOlderServer() async throws {
        guard RedisTransferLive.hasOldServer else { return }
        try await RedisLive.withScratchDatabase { session, source in
            try await RedisTransferLive.fill(session, database: source)
            let older = try await RedisTransferLive.oldSession(database: 1)
            let report = try await RedisCopyJob(filter: RedisTransferFilter(database: source), targetDatabase: 1).run(from: session, to: older)
            let unsupported = ["doc", "series", "bloom", "vectors"]
            #expect(report.failed == unsupported.count, "\(report.issues)")
            #expect(report.parts.map(\.name) == ["Copied by type"])
            #expect(report.issues.contains { $0.message.contains("which a newer Redis made") })
            #expect(report.issues.contains { $0.location == "key “profile:1”" && $0.message.contains("fields’ own times to live") })
            var before = try await RedisTransferLive.snapshot(session, database: source)
            for name in unsupported { before[Data(name.utf8)] = nil }
            // 7.2 has no field TTLs, so the hash compares without them.
            before = before.mapValues { $0.components(separatedBy: " ttls ").first ?? $0 }
            #expect(try await RedisTransferLive.snapshot(older, database: 1) == before)
            await older.disconnect()
        }
    }

    @Test("An upload's SELECT and MULTI … EXEC run as typed, on a connection of its own: catches the session's shared connections refusing them")
    func selectAndTransaction() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            // SELECT names the upload's own database, so the test needs no second one: the session's shared connections
            // would refuse it outright. That SELECT moves later lines to another database is the unit tests' to show.
            let text = "SET a 1\nSELECT \(database)\nMULTI\nSET b 2\nINCR b\nEXEC\nSET c 3\nSUBSCRIBE news\n"
            let report = try await RedisBulkUpload(input: .text(text), database: database).run(session: session)
            #expect(report.documents == 7 && report.failed == 1, "\(report.issues)")
            #expect(report.issues.first?.location == "line 8")
            #expect(try await session.send(RedisCommand("GET", "a"), database: database).string == "1")
            #expect(try await session.send(RedisCommand("GET", "b"), database: database).string == "3")
            #expect(try await session.send(RedisCommand("GET", "c"), database: database).string == "3")
        }
    }

    @Test("A file of 100,000 commands uploads in pipelines, every command counted: catches an upload that loses commands at a pipeline's edge")
    func largeUpload() async throws {
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("upload.txt")
        var text = ""
        var names = Set<String>()
        var listLengths: [String: Int] = [:]
        for number in 0..<100_000 {
            switch number % 4 {
            case 0:
                text += "SET key:\(number) \"value \(number)\"\n"
                names.insert("key:\(number)")
            case 1:
                text += "HSET hash:\(number % 1000) field\(number) \(number)\n"
                names.insert("hash:\(number % 1000)")
            case 2:
                text += "RPUSH list:\(number % 100) \(number)\n"
                names.insert("list:\(number % 100)")
                listLengths["list:\(number % 100)", default: 0] += 1
            default:
                text += "SADD set:\(number % 10) \"member \\x\(String(format: "%02x", number % 256))\"\n"
                names.insert("set:\(number % 10)")
            }
        }
        try Data(text.utf8).write(to: file)
        try await RedisLive.withScratchDatabase { session, database in
            let report = try await RedisBulkUpload(input: .file(file), database: database).run(session: session)
            #expect(report.documents == 100_000 && report.failed == 0, "\(report.issues)")
            #expect(try await session.send(RedisCommand("DBSIZE"), database: database).int == Int64(names.count))
            #expect(try await session.send(RedisCommand("GET", "key:99996"), database: database).string == "value 99996")
            #expect(try await session.send(RedisCommand("LLEN", "list:2"), database: database).int == Int64(listLengths["list:2"] ?? 0))
        }
    }
}
