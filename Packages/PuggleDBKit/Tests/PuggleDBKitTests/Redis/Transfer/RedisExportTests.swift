import Foundation
import Testing
@testable import PuggleDBKit

/// Exports: keys read a batch at a time (on every primary of a cluster) and written as PuggleDB’s key file, as Redis
/// commands, or as a list in CSV, large values a part at a time.
@Suite("Redis export", .timeLimit(.minutes(1)))
struct RedisExportTests {
    private func export(_ redis: FakeRedis, filter: RedisTransferFilter = RedisTransferFilter(), format: RedisExportFormat,
                        to url: URL, stop: TransferStopSignal = TransferStopSignal()) async throws -> TransferReport {
        try await RedisExportJob(filter: filter, format: format, destination: .file(url)).run(session: redis.session(), stop: stop)
    }

    @Test("Every type goes into the key file and an import brings it back exactly, binary names and values, TTLs and stream groups too: catches a type lost on the way")
    func keyFileRoundTrip() async throws {
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = FakeRedis()
        RedisTransferTest.fill(source)
        let start = source.now
        let file = folder.appendingPathComponent("keys.jsonl")
        let report = try await export(source, format: .jsonLines(includesStreamGroups: true), to: file)
        #expect(report.documents == 9 && report.failed == 0 && report.output == file)
        #expect(try RedisTransferTest.lines(file).count == 9)

        let target = FakeRedis()
        let imported = try await RedisImportJob(file: file, format: .jsonLines).run(session: target.session())
        #expect(imported.documents == 9 && imported.failed == 0, "\(imported.issues)")
        #expect(RedisTransferTest.sameKeys(source, target, since: start))
    }

    @Test("A key file's lines say each type plainly: text as strings, other bytes as base64, scores as their exact text, a JSON document as JSON: catches binary bytes written as broken text")
    func keyFileLines() async throws {
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let redis = FakeRedis()
        RedisTransferTest.fill(redis)
        let file = folder.appendingPathComponent("keys.jsonl")
        _ = try await export(redis, format: .jsonLines(includesStreamGroups: false), to: file)
        let lines = try RedisTransferTest.lines(file)
        func line(_ key: String) -> String? { lines.first { $0.hasPrefix("{\"key\":\"\(key)\"") } }
        #expect(line("user:1") == #"{"key":"user:1","type":"string","value":"Ada \"Lovelace\"\nline two"}"#)
        #expect(lines.contains { $0.hasPrefix(#"{"key":{"base64":"AP/+CiJcgA=="},"type":"string","ttl":"#) })
        #expect(line("doc") == #"{"key":"doc","type":"ReJSON-RL","value":{"name":"Ada","big":12345678901234567890.50,"tags":["a","b"],"nested":{"x":null}}}"#)
        #expect(line("scores")?.contains(#"["inf","inf"]"#) == true && line("scores")?.contains(#"["high","1e+300"]"#) == true)
        #expect(line("events")?.contains(#""lastID":"1700000000005-0","entriesAdded":5,"maxDeletedID":"1700000000004-0""#) == true)
        #expect(line("events")?.contains("groups") == false)
        #expect(line("series")?.contains(#""dump":"#) == true && line("series")?.contains(#""redisVersion":"8.2.0""#) == true)
        let queueTTL = line("queue").flatMap { $0.components(separatedBy: #""ttl":"#).dropFirst().first }.flatMap { Int($0.prefix { $0.isNumber }) }
        #expect(queueTTL.map { (1...120_000).contains($0) } == true)
    }

    @Test("The commands file recreates every key when uploaded, with PEXPIRE for TTLs and DEL first when it replaces: catches a file the command line can't replay")
    func commandsRoundTrip() async throws {
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = FakeRedis()
        RedisTransferTest.fill(source)
        let start = source.now
        let file = folder.appendingPathComponent("keys.txt")
        let report = try await export(source, format: .commands(replacesKeys: true, includesStreamGroups: true), to: file)
        #expect(report.documents == 9 && report.failed == 0)
        let lines = try RedisTransferTest.lines(file)
        #expect(lines.contains("DEL user:1") && lines.contains(#"SET user:1 "Ada \"Lovelace\"\nline two""#))
        #expect(lines.contains { $0.hasPrefix("PEXPIRE queue ") })
        #expect(lines.contains { $0.hasPrefix("RESTORE series ") && $0.hasSuffix(" REPLACE") })
        #expect(lines.contains { $0.hasPrefix("XGROUP CREATE events workers 1700000000000-1 ENTRIESREAD 2") })
        #expect(lines.contains { $0.hasPrefix("XCLAIM events workers w1 0 1700000000000-1 IDLE 5000 RETRYCOUNT 3 FORCE JUSTID") })
        #expect(lines.allSatisfy { (try? RedisCommandLine.split($0)) != nil })

        let target = FakeRedis()
        target.put("user:1", .list([Data("old".utf8)]))
        let uploaded = try await RedisBulkUpload(input: .file(file)).run(session: target.session())
        #expect(uploaded.failed == 0, "\(uploaded.issues)")
        #expect(RedisTransferTest.sameKeys(source, target, since: start))
    }

    @Test("A key list in CSV names each key (bytes that aren't UTF-8 as \\xHH), its type, TTL, memory and length: catches a list that can't tell binary keys apart")
    func keyList() async throws {
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let redis = FakeRedis()
        RedisTransferTest.fill(redis)
        let file = folder.appendingPathComponent("keys.csv")
        let report = try await export(redis, format: .keyList(CSVExportOptions(), includesMemory: true), to: file)
        #expect(report.documents == 9)
        let lines = try RedisTransferTest.lines(file)
        #expect(lines.first == "key,type,ttl,memory,length")
        #expect(lines.contains { $0.hasPrefix("profile:1,hash,,") && $0.hasSuffix(",2") })
        #expect(lines.contains { $0.hasPrefix("doc,ReJSON-RL,,") && $0.hasSuffix(",4") })
        #expect(lines.contains { $0.hasPrefix(#""\x00\xff\xfe\x0a""\\\x80",string,"#) })
        let queue = lines.first { $0.hasPrefix("queue,list,") }?.split(separator: ",", omittingEmptySubsequences: false)
        #expect(queue?.count == 5 && queue.flatMap { Int($0[2]) }.map { (1...120_000).contains($0) } == true && queue?.last == "4")

        let chosen = folder.appendingPathComponent("chosen.csv")
        _ = try await export(redis, filter: RedisTransferFilter(pattern: "user:*"), format: .keyList(CSVExportOptions(fields: ["type", "key"], delimiter: ";"), includesMemory: false),
                             to: chosen)
        #expect(try RedisTransferTest.lines(chosen) == ["type;key", "string;user:1"])
        let unknownColumn = RedisExportJob(filter: RedisTransferFilter(), format: .keyList(CSVExportOptions(fields: ["size"]), includesMemory: false), destination: .text)
        #expect(unknownColumn.problem?.hasPrefix("“size” isn’t a column a key list has.") == true)
    }

    @Test("A large string, list, hash, set, sorted set and stream are read and written a part at a time, and read back whole: catches a large key held, or sent back, in one piece")
    func largeValuesInParts() async throws {
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = FakeRedis()
        // Text, with an “é” cut in two by the first part’s end, so those parts aren’t UTF-8 on their own.
        var big = Data((0..<(2 * RedisTransferReader.stringPart + 123)).map { UInt8(ascii: "a") + UInt8($0 % 26) })
        big.replaceSubrange((RedisTransferReader.stringPart - 1)...RedisTransferReader.stringPart, with: [0xC3, 0xA9])
        source.put("big", .string(big), ttl: 90_000)
        source.put("long", .list((0..<2_500).map { Data("item \($0)".utf8) }))
        let fields = (0..<1_500).map { Data("f\($0)".utf8) }
        source.put("wide", .hash(fields: fields, values: Dictionary(uniqueKeysWithValues: fields.map { ($0, $0 + Data("!".utf8)) }), expiry: [:]))
        source.put("many", .set((0..<1_200).map { Data("m\($0)".utf8) }))
        source.put("ranked", .zset(Dictionary(uniqueKeysWithValues: (0..<1_001).map { (Data("r\($0)".utf8), Double($0) / 3) })))
        var stream = FakeRedis.Stream()
        stream.entries = (1...2_001).map { FakeRedis.StreamEntry(id: FakeRedis.StreamID(milliseconds: UInt64($0), sequence: 0), fields: [Data("n".utf8), Data("\($0)".utf8)]) }
        stream.lastID = FakeRedis.StreamID(milliseconds: 2_001, sequence: 0)
        stream.entriesAdded = 2_001
        source.put("log", .stream(stream))
        let start = source.now
        let session = source.session()
        let file = folder.appendingPathComponent("large.jsonl")
        let report = try await RedisExportJob(filter: RedisTransferFilter(), format: .jsonLines(includesStreamGroups: true), destination: .file(file)).run(session: session)
        #expect(report.documents == 6 && report.failed == 0)
        #expect(session.sentLines.filter { $0.hasPrefix("GETRANGE big") }.count == 3)
        #expect(!session.sentLines.contains("GET big") && !session.sentLines.contains("LRANGE long 0 -1") && !session.sentLines.contains("HGETALL wide"))
        let lines = try RedisTransferTest.lines(file)
        let bigLines = lines.filter { $0.hasPrefix(#"{"key":"big","#) }
        #expect(bigLines.count == 3)
        #expect(bigLines.count == 3 && bigLines[0].contains(#""value":{"base64":"#) && bigLines[1].contains(#""value":{"base64":"#)
            && !bigLines[2].contains("base64"))
        #expect(lines.contains { $0.hasPrefix(#"{"key":"long","type":"list","part":3,"#) })
        #expect(lines.contains { $0.hasPrefix(#"{"key":"log","type":"stream","part":3,"#) && $0.contains(#""lastID":"2001-0""#) })

        let target = FakeRedis()
        let imported = try await RedisImportJob(file: file, format: .jsonLines).run(session: target.session(), stop: TransferStopSignal(), progress: { _ in },
                                                                                    chunkSize: 1000)
        #expect(imported.documents == 6 && imported.failed == 0, "\(imported.issues)")
        #expect(RedisTransferTest.sameKeys(source, target, since: start))

        let commands = folder.appendingPathComponent("large.txt")
        _ = try await RedisExportJob(filter: RedisTransferFilter(), format: .commands(replacesKeys: false, includesStreamGroups: true), destination: .file(commands))
            .run(session: source.session())
        #expect(try RedisTransferTest.lines(commands).filter { $0.hasPrefix("APPEND big ") }.count == 2)
        let replayed = FakeRedis()
        _ = try await RedisBulkUpload(input: .file(commands)).run(session: replayed.session())
        #expect(RedisTransferTest.sameKeys(source, replayed, since: start))
    }

    @Test("In a cluster every primary is scanned, and each key is read from the node that holds it: catches an export of one node's keys")
    func cluster() async throws {
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let redis = FakeRedis(nodes: FakeRedis.clusterNodes)
        for number in 0..<60 { redis.put("key:\(number)", .string(Data("\(number)".utf8))) }
        let session = redis.session()
        let file = folder.appendingPathComponent("cluster.jsonl")
        let report = try await RedisExportJob(filter: RedisTransferFilter(), format: .jsonLines(includesStreamGroups: false), destination: .file(file)).run(session: session)
        #expect(report.documents == 60)
        let scanned = Set(session.sent.filter { $0.command.name == "SCAN" }.compactMap(\.node))
        #expect(scanned == Set(FakeRedis.clusterNodes))
        #expect(session.sent.filter { $0.command.name == "GET" }.allSatisfy { $0.node == nil })
        #expect(Set(try RedisTransferTest.lines(file)).count == 60)
        await #expect(throws: TransferError(RedisExportPlanning.clusterDatabase)) {
            _ = try await RedisExportJob(filter: RedisTransferFilter(database: 2), format: .jsonLines(includesStreamGroups: false), destination: .text).run(session: session)
        }
    }

    @Test("The pattern, the types and a list of keys choose what's exported; one type is asked of SCAN, several are sorted out after: catches every key exported whatever the filter")
    func filters() async throws {
        let redis = FakeRedis()
        RedisTransferTest.fill(redis)
        redis.put("user:2", .hash([("a", "b")]))
        let session = redis.session()
        let oneType = try await RedisExportJob(filter: RedisTransferFilter(pattern: "user:*", types: [.hash]), format: .jsonLines(includesStreamGroups: false),
                                               destination: .text).run(session: session)
        #expect(oneType.text?.contains(#""key":"user:2""#) == true && oneType.text?.contains(#""key":"user:1""#) == false)
        #expect(session.sentLines.contains { $0.hasPrefix("SCAN 0 MATCH user:* COUNT 1000 TYPE hash") })

        let twoTypes = try await RedisExportJob(filter: RedisTransferFilter(types: [.list, .set]), format: .keyList(CSVExportOptions(fields: ["key"]), includesMemory: false),
                                                destination: .text).run(session: session)
        #expect(twoTypes.text == "key\nqueue\ntags\n")

        let listed = try await RedisExportJob(filter: RedisTransferFilter(keys: [RedisKey("doc"), RedisKey("missing"), RedisKey("doc")]),
                                              format: .keyList(CSVExportOptions(fields: ["key"]), includesMemory: false), destination: .text).run(session: session)
        #expect(listed.text == "key\ndoc\n")
    }

    @Test("A stopped export leaves no file, and an export to a folder names its file for the connection and database: catches half a file left behind")
    func stopAndFolder() async throws {
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let redis = FakeRedis()
        for number in 0..<2_500 { redis.put("key:\(number)", .string(Data("\(number)".utf8))) }
        let stop = TransferStopSignal()
        let session = ScriptedRedisSession(profile: RedisProfile(name: "Pug Cache"), server: redis.server, nodes: redis.nodes) { command, database, node in
            if command.name == "TYPE" { stop.stop() }
            return redis.respond(command, database: database, node: node)
        }
        let file = folder.appendingPathComponent("stopped.jsonl")
        let report = try await RedisExportJob(filter: RedisTransferFilter(), format: .jsonLines(includesStreamGroups: false), destination: .file(file))
            .run(session: session, stop: stop)
        #expect(report.wasStopped && report.documents == 1_000)
        #expect(!FileManager.default.fileExists(atPath: file.path))

        let toFolder = try await RedisExportJob(filter: RedisTransferFilter(pattern: "key:1?"), format: .commands(replacesKeys: false, includesStreamGroups: false),
                                                destination: .folder(folder)).run(session: ScriptedRedisSession(profile: RedisProfile(name: "Pug/Cache"), server: redis.server,
                                                                                                                   respond: redis.respond))
        #expect(toFolder.output == folder && toFolder.documents == 10)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("Pug%2FCache db0.txt").path))
    }

    @Test("Keys read whole go in round trips of about 16 MB, in order, with large keys read on their own between them: catches a batch of large values held at once")
    func batchesBySize() {
        func fact(_ name: String, _ type: RedisKeyType, _ length: Int?) -> RedisTransferFacts {
            RedisTransferFacts(key: RedisKey(name), type: type, length: length)
        }
        let strings = (0..<40).map { fact("s\($0)", .string, 900_000) }
        #expect(RedisTransferBatches.groups(strings).map(\.count) == [18, 18, 4])
        #expect(RedisTransferBatches.groups((0..<2_500).map { fact("k\($0)", .string, 10) }).map(\.count) == [1000, 1000, 500])
        #expect(RedisTransferBatches.groups([fact("huge", .string, 100 << 20), fact("tiny", .string, 1)]).map(\.count) == [1, 1])
        #expect(RedisTransferBatches.estimate(fact("h", .hash, 1000)) == 64_000 && RedisTransferBatches.estimate(fact("t", .timeSeries, nil)) == 1 << 20)
        let runs = RedisTransferBatches.runs([fact("a", .string, 5), fact("big", .list, 5_000), fact("b", .set, 3), fact("c", .stream, 2)])
        let shape = runs.map { run -> String in
            switch run {
            case .whole(let group): "whole " + group.map(\.key.text).joined(separator: ",")
            case .inParts(let fact): "parts " + fact.key.text
            }
        }
        #expect(shape == ["whole a", "parts big", "whole b", "parts c"])
    }

    @Test("A key the server refuses to read is an issue and the rest go on: catches one changed key ending the export")
    func refusedKey() async throws {
        let redis = FakeRedis()
        redis.put("good", .string(Data("1".utf8)))
        redis.put("bad", .string(Data("2".utf8)))
        let session = ScriptedRedisSession(server: redis.server) { command, database, node in
            command.description == "GET bad" ? .error(RedisError(message: "WRONGTYPE Operation against a key holding the wrong kind of value"))
                : redis.respond(command, database: database, node: node)
        }
        let report = try await RedisExportJob(filter: RedisTransferFilter(), format: .jsonLines(includesStreamGroups: false), destination: .text).run(session: session)
        #expect(report.documents == 1 && report.failed == 1)
        #expect(report.issues == [TransferIssue(location: "key “bad”", message: "WRONGTYPE Operation against a key holding the wrong kind of value")])
    }
}
