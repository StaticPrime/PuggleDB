import Foundation
import Testing
@testable import PuggleDBKit

/// Imports: a key file’s lines read a batch at a time, each key written with its type’s commands, keys already there
/// replaced, skipped or stopped at, TTLs kept or not, names given a prefix.
@Suite("Redis import", .timeLimit(.minutes(1)))
struct RedisImportTests {
    private func file(_ lines: [String], in folder: URL, name: String = "keys.jsonl") throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        return url
    }

    private static let keys = [
        #"{"key":"a","type":"string","value":"new a"}"#,
        #"{"key":"b","type":"list","ttl":60000,"value":["x","y"]}"#,
        #"{"key":"c","type":"string","value":"new c"}"#,
    ]

    @Test("Keys already there are replaced, skipped, or stop the import at the first, and what came before stays: catches skip overwriting a key")
    func existingKeys() async throws {
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try file(Self.keys, in: folder)
        func target() -> FakeRedis {
            let redis = FakeRedis()
            redis.put("b", .list([Data("old".utf8)]))
            return redis
        }

        let replaced = target()
        let replace = try await RedisImportJob(file: url, format: .jsonLines, existing: .replace).run(session: replaced.session())
        #expect(replace.documents == 3 && replace.skipped == 0 && !replace.wasStopped)
        #expect(replaced.entry("b")?.value == .list([Data("x".utf8), Data("y".utf8)]))

        let skipped = target()
        let skip = try await RedisImportJob(file: url, format: .jsonLines, existing: .skip).run(session: skipped.session())
        #expect(skip.documents == 2 && skip.skipped == 1)
        #expect(skipped.entry("b")?.value == .list([Data("old".utf8)]) && skipped.entry("c") != nil)

        let stopped = target()
        let stop = try await RedisImportJob(file: url, format: .jsonLines, existing: .stop).run(session: stopped.session())
        #expect(stop.wasStopped && stop.documents == 1)
        #expect(stop.issues.last == TransferIssue(location: "line 2, key “b”", message: "It’s already in the database, so the import stopped here."))
        #expect(stopped.entry("a") != nil && stopped.entry("c") == nil && stopped.entry("b")?.value == .list([Data("old".utf8)]))
    }

    @Test("TTLs come back counted from the import, or not at all, and a prefix goes on every name: catches imported keys that never expire")
    func ttlsAndPrefix() async throws {
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try file(Self.keys, in: folder)
        let kept = FakeRedis()
        let before = kept.now
        _ = try await RedisImportJob(file: url, format: .jsonLines, database: 3, rename: RedisTransferKeyRename(adding: "restored:")).run(session: kept.session())
        // 60 seconds from when the key was written, however long the import took.
        let ttl = try #require(kept.entry("restored:b", database: 3)?.expiresAt)
        #expect(ttl >= before + 60_000 && ttl <= kept.now + 60_000)
        #expect(kept.keyspace(database: 3).count == 3 && kept.entry("a", database: 3) == nil)

        let dropped = FakeRedis()
        _ = try await RedisImportJob(file: url, format: .jsonLines, keepsTTLs: false).run(session: dropped.session())
        #expect(dropped.entry("b") != nil && dropped.entry("b")?.expiresAt == nil)
    }

    @Test("A key the target can't hold, a line that doesn't read and a part out of place are issues naming the line, and the rest go in: catches one bad line ending the import")
    func issues() async throws {
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try file([
            #"{"key":"doc","type":"ReJSON-RL","value":{"a":1}}"#,
            #"not json"#,
            #"{"type":"string","value":"x"}"#,
            #"{"key":"z","type":"zset","value":[["m","high"]]}"#,
            #"{"key":"lost","type":"list","part":2,"value":["x"]}"#,
            #"{"key":"series","type":"TSDB-TYPE"}"#,
            #"{"key":"fine","type":"set","value":["1",{"base64":"AP8="}]}"#,
        ], in: folder)
        let redis = FakeRedis(json: false)
        let report = try await RedisImportJob(file: url, format: .jsonLines).run(session: redis.session())
        #expect(report.documents == 1 && report.failed == 6)
        #expect(report.issues.map(\.location) == ["line 1, key “doc”", "line 2", "line 3", "line 4", "line 5, key “lost”", "line 6"])
        #expect(report.issues[0].message == "It’s a JSON document, and the target server has no JSON support (the JSON module).")
        #expect(report.issues[1].message.hasPrefix("The line isn’t JSON:"))
        #expect(report.issues[2].message.hasPrefix("The line has no “key”"))
        #expect(report.issues[3].message.hasPrefix("A sorted set’s “value” should be a list of [member, score] pairs"))
        #expect(report.issues[4].message == "This line adds part 2 to a key whose first line doesn’t come before it.")
        #expect(report.issues[5].message.hasPrefix("A key of type “TSDB-TYPE” needs its “dump”"))
        #expect(redis.entry("fine")?.value == .set([Data("1".utf8), Data([0x00, 0xFF])]))
    }

    @Test("A key the server refuses part-way is removed rather than left half-written: catches a list imported with half its elements")
    func failedPartsAreRemoved() async throws {
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try file([
            #"{"key":"long","type":"list","value":["1","2"]}"#,
            #"{"key":"long","type":"list","part":2,"value":["3","boom"]}"#,
            #"{"key":"next","type":"string","value":"ok"}"#,
        ], in: folder)
        let redis = FakeRedis()
        let session = ScriptedRedisSession(server: redis.server) { command, database, node in
            command.arguments.contains(Data("boom".utf8)) ? .error(RedisError(message: "OOM command not allowed when used memory > 'maxmemory'."))
                : redis.respond(command, database: database, node: node)
        }
        let report = try await RedisImportJob(file: url, format: .jsonLines).run(session: session)
        #expect(report.documents == 1 && report.failed == 1)
        #expect(report.issues == [TransferIssue(location: "line 1, key “long”", message: "OOM command not allowed when used memory > 'maxmemory'.")])
        #expect(redis.entry("long") == nil && redis.entry("next") != nil)
    }

    @Test("Hash fields' own TTLs come back on Redis 7.4, and a 7.2 target takes the hash without them, saying so: catches field TTLs silently dropped")
    func fieldTTLs() async throws {
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try file([#"{"key":"h","type":"hash","value":[["a","1"],["b","2"]],"fieldTTLs":[["a",50000]]}"#], in: folder)
        let modern = FakeRedis()
        _ = try await RedisImportJob(file: url, format: .jsonLines).run(session: modern.session())
        guard case .hash(_, _, let expiry)? = modern.entry("h")?.value else { Issue.record("No hash"); return }
        #expect(expiry.keys.map { String(decoding: $0, as: UTF8.self) } == ["a"])

        let older = FakeRedis(version: RedisVersion(7, 2, 4))
        let report = try await RedisImportJob(file: url, format: .jsonLines).run(session: older.session())
        #expect(report.documents == 1 && report.failed == 0)
        #expect(report.issues == [TransferIssue(location: "line 1, key “h”", message: "It was imported without its fields’ own times to live (they need Redis 7.4 or later).")])
    }

    @Test("A file's format is found from its first line, a commands file runs as an upload, and the preview lists a key file's keys: catches a key file run as commands")
    func formatsAndPreview() async throws {
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let keyFile = try file(["", "  " + Self.keys[0], Self.keys[1]], in: folder)
        let commands = try file(["# made by hand", "SET a 1"], in: folder, name: "commands.txt")
        #expect(RedisImportFormat.detect(keyFile) == .jsonLines)
        #expect(RedisImportFormat.detect(commands) == .commands)
        #expect(RedisImportFormat.detect(folder.appendingPathComponent("missing")) == nil)

        let redis = FakeRedis()
        let report = try await RedisImportJob(file: commands, format: .commands, database: 2, existing: .stop).run(session: redis.session())
        #expect(report.documents == 1 && redis.entry("a", database: 2) != nil)

        let preview = try RedisDumpFile.preview(of: keyFile)
        #expect(preview.map(\.key) == [RedisKey("a"), RedisKey("b")])
        #expect(preview[1] == RedisDumpFileEntry(key: RedisKey("b"), type: .list, ttl: .expires(milliseconds: 60_000), line: 3))
    }

    @Test("A read-only connection is refused before anything is read: catches an import that half-runs and then fails")
    func readOnly() async throws {
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try file(Self.keys, in: folder)
        let redis = FakeRedis()
        await #expect(throws: DatabaseError.readOnly) {
            _ = try await RedisImportJob(file: url, format: .jsonLines).run(session: redis.session(readOnly: true))
        }
        #expect(redis.keyspace().isEmpty)
    }
}
