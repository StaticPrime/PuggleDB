import Foundation
import Testing
@testable import PuggleDBKit

/// Copies: keys whole with DUMP and RESTORE, by type when the target refuses the payload or the key is too large, with
/// COPY within one connection; renamed, replaced, skipped or stopped at; expiring at the same moment.
@Suite("Redis copy", .timeLimit(.minutes(1)))
struct RedisCopyTests {
    @Test("Between two servers of one version every key goes whole with DUMP and RESTORE, expiring at the same moment: catches keys copied by type when they needn't be")
    func dumpAndRestore() async throws {
        let source = FakeRedis()
        RedisTransferTest.fill(source)
        let target = FakeRedis()
        let targetSession = target.session()
        let report = try await RedisCopyJob(filter: RedisTransferFilter(), targetDatabase: 0).run(from: source.session(), to: targetSession)
        #expect(report.documents == 9 && report.failed == 0 && report.issues.isEmpty)
        #expect(report.parts == [TransferReport.Part(name: "Copied whole with DUMP and RESTORE", documents: 9)])
        #expect(RedisTransferTest.sameKeys(source, target))
        #expect(targetSession.sentLines.filter { $0.hasPrefix("RESTORE") }.count == 9)
        #expect(targetSession.sentLines.contains { $0.hasPrefix("RESTORE queue ") && $0.hasSuffix(" REPLACE ABSTTL") })
    }

    @Test("When the target refuses the payloads (an older Redis), the keys go by type instead, and a key only DUMP can carry is an issue: catches a copy that fails every key")
    func typedFallback() async throws {
        let source = FakeRedis()
        RedisTransferTest.fill(source)
        let target = FakeRedis(version: RedisVersion(7, 2, 4))
        let report = try await RedisCopyJob(filter: RedisTransferFilter(), targetDatabase: 4).run(from: source.session(), to: target.session())
        #expect(report.documents == 8 && report.failed == 1, "\(report.issues)")
        #expect(report.parts == [TransferReport.Part(name: "Copied by type", documents: 8)])
        #expect(report.issues.contains { $0.message.contains("which a newer Redis made, so it and the keys after it were copied by type.") })
        #expect(report.issues.contains {
            $0.location == "key “series”" && $0.message.hasPrefix("A key of this type can only be copied whole, with DUMP and RESTORE. The target refused its DUMP payload")
        })
        // Everything but the time series arrived, as it was.
        let expected = FakeRedis()
        RedisTransferTest.fill(expected)
        var values = expected.values()
        values[Data("series".utf8)] = nil
        #expect(target.values(database: 4) == values)
        #expect(target.entry("queue", database: 4)?.expiresAt == source.entry("queue")?.expiresAt)
    }

    @Test("A target that doesn't allow RESTORE gets the keys by type, and so does a key too large to hold whole: catches a copy stuck on an ACL rule")
    func notPermittedAndLarge() async throws {
        let source = FakeRedis()
        source.put("small", .hash([("a", "1")]))
        // Large means more elements than the limit: 100,000, and here 1,000, to keep the key small.
        source.put("huge", .list((0..<1_010).map { Data(String($0).utf8) }))
        let target = FakeRedis()
        target.forbid("RESTORE")
        let sourceSession = source.session()
        let report = try await RedisCopyJob(filter: RedisTransferFilter(), targetDatabase: 0)
            .run(from: sourceSession, to: target.session(), stop: TransferStopSignal(), progress: { _ in }, wholeElements: 1_000)
        #expect(report.documents == 2 && report.failed == 0)
        #expect(report.parts == [TransferReport.Part(name: "Copied by type", documents: 2)])
        #expect(report.issues.count == 1 && report.issues[0].message.hasPrefix("The target doesn’t allow RESTORE"))
        #expect(!sourceSession.sentLines.contains("DUMP huge"))
        #expect(RedisTransferTest.sameKeys(source, target))
    }

    @Test("A source without DUMP, or a target without RESTORE (renamed away, as some hosts do), gets the keys by type: catches a copy that fails every key")
    func unknownDumpAndRestore() async throws {
        for disabledOnSource in [true, false] {
            let source = FakeRedis()
            source.put("small", .hash([("a", "1")]))
            source.put("temp", .string(Data("x".utf8)), ttl: 60_000)
            let target = FakeRedis()
            if disabledOnSource { source.disable("DUMP") } else { target.disable("RESTORE") }
            let report = try await RedisCopyJob(filter: RedisTransferFilter(), targetDatabase: 3).run(from: source.session(), to: target.session())
            #expect(report.documents == 2 && report.failed == 0, "\(report.issues)")
            #expect(report.parts == [TransferReport.Part(name: "Copied by type", documents: 2)])
            let expected = disabledOnSource ? "The source doesn’t have DUMP" : "The target doesn’t have RESTORE"
            #expect(report.issues.count == 1 && report.issues[0].message.hasPrefix(expected) && report.issues[0].message.hasSuffix("copied by type."),
                    "\(report.issues)")
            #expect(RedisTransferTest.sameKeys(source, target, secondDatabase: 3))
        }
    }

    @Test("Within one connection keys go with COPY, across databases with DB: catches a copy that reads every value back through PuggleDB")
    func copyCommand() async throws {
        let redis = FakeRedis()
        RedisTransferTest.fill(redis)
        let session = redis.session()
        let report = try await RedisCopyJob(filter: RedisTransferFilter(pattern: "*e*"), targetDatabase: 2).run(from: session, to: session)
        #expect(report.parts == [TransferReport.Part(name: "Copied with COPY", documents: report.documents)])
        #expect(report.documents == 6)
        #expect(session.sentLines.contains("COPY queue queue DB 2 REPLACE"))
        #expect(redis.entry("queue", database: 2)?.expiresAt == redis.entry("queue")?.expiresAt)
        #expect(!session.sentLines.contains { $0.hasPrefix("DUMP") })
    }

    @Test("Within one database a prefix makes the copies, and a copy that matches the pattern is never copied again: catches copies of copies")
    func sameDatabase() async throws {
        let redis = FakeRedis()
        for number in 0..<30 { redis.put("k\(number)", .string(Data("\(number)".utf8))) }
        let session = redis.session()
        let report = try await RedisCopyJob(filter: RedisTransferFilter(), targetDatabase: 0, rename: RedisTransferKeyRename(adding: "copy:")).run(from: session, to: session)
        #expect(report.documents == 30)
        #expect(redis.keyspace().count == 60)
        #expect(redis.entry("copy:k7")?.value == .string(Data("7".utf8)) && redis.entry("copy:copy:k7") == nil)

        await #expect(throws: TransferError("The keys would be copied onto themselves. Choose another database, or rename them with a prefix.")) {
            _ = try await RedisCopyJob(filter: RedisTransferFilter(), targetDatabase: 0).run(from: session, to: session)
        }
    }

    @Test("Renames by prefix replace the start of each name: catches the prefix added to keys it wasn't meant for")
    func renames() async throws {
        let source = FakeRedis()
        source.put("user:1", .string(Data("a".utf8)))
        source.put("other", .string(Data("b".utf8)))
        let target = FakeRedis()
        _ = try await RedisCopyJob(filter: RedisTransferFilter(), targetDatabase: 0, rename: RedisTransferKeyRename(removing: "user:", adding: "customer:"))
            .run(from: source.session(), to: target.session())
        #expect(Set(target.keyspace().keys) == [Data("customer:1".utf8), Data("customer:other".utf8)])
    }

    @Test("Keys already in the target are skipped, or the copy stops at the first, keeping what came before it: catches skip overwriting a key")
    func existingKeys() async throws {
        let source = FakeRedis()
        for name in ["a", "b", "c"] { source.put(name, .string(Data("new \(name)".utf8))) }
        func target() -> FakeRedis {
            let redis = FakeRedis()
            redis.put("b", .string(Data("old".utf8)))
            return redis
        }
        let skipped = target()
        let skip = try await RedisCopyJob(filter: RedisTransferFilter(), targetDatabase: 0, existing: .skip).run(from: source.session(), to: skipped.session())
        #expect(skip.documents == 2 && skip.skipped == 1 && skipped.entry("b")?.value == .string(Data("old".utf8)))

        let stopped = target()
        let stop = try await RedisCopyJob(filter: RedisTransferFilter(), targetDatabase: 0, existing: .stop).run(from: source.session(), to: stopped.session())
        #expect(stop.wasStopped && stop.documents == 1)
        #expect(stop.issues.last == TransferIssue(location: "key “b”", message: "“b” is already in the target, so the copy stopped here."))
        #expect(stopped.entry("a") != nil && stopped.entry("c") == nil)
    }

    @Test("Without TTLs the copies don't expire, whichever way they went: catches COPY bringing the expiry along")
    func withoutTTLs() async throws {
        let redis = FakeRedis()
        redis.put("temp", .string(Data("x".utf8)), ttl: 60_000)
        let session = redis.session()
        _ = try await RedisCopyJob(filter: RedisTransferFilter(), targetDatabase: 1, keepsTTLs: false).run(from: session, to: session)
        #expect(redis.entry("temp", database: 1) != nil && redis.entry("temp", database: 1)?.expiresAt == nil)
        let other = FakeRedis(version: RedisVersion(7, 2))
        _ = try await RedisCopyJob(filter: RedisTransferFilter(), targetDatabase: 0, keepsTTLs: false).run(from: redis.session(), to: other.session())
        #expect(other.entry("temp") != nil && other.entry("temp")?.expiresAt == nil)
    }

    @Test("From a cluster every primary is scanned and each key read from its node; into a cluster only database 0 is allowed: catches a copy of one node's keys")
    func cluster() async throws {
        let source = FakeRedis(nodes: FakeRedis.clusterNodes)
        for number in 0..<40 { source.put("key:\(number)", .string(Data("\(number)".utf8))) }
        let session = source.session()
        let target = FakeRedis()
        let report = try await RedisCopyJob(filter: RedisTransferFilter(), targetDatabase: 5).run(from: session, to: target.session())
        #expect(report.documents == 40 && target.keyspace(database: 5).count == 40)
        #expect(Set(session.sent.filter { $0.command.name == "SCAN" }.compactMap(\.node)) == Set(FakeRedis.clusterNodes))
        await #expect(throws: TransferError(RedisExportPlanning.clusterDatabase)) {
            _ = try await RedisCopyJob(filter: RedisTransferFilter(), targetDatabase: 1).run(from: target.session(), to: session)
        }
    }

    @Test("A read-only target is refused before anything is read, and stop ends the copy between batches: catches a copy into a read-only connection")
    func readOnlyAndStop() async throws {
        let source = FakeRedis()
        for number in 0..<2_500 { source.put("key:\(number)", .string(Data("\(number)".utf8))) }
        await #expect(throws: DatabaseError.readOnly) {
            _ = try await RedisCopyJob(filter: RedisTransferFilter(), targetDatabase: 0).run(from: source.session(), to: FakeRedis().session(readOnly: true))
        }
        let stop = TransferStopSignal()
        let target = FakeRedis()
        let session = ScriptedRedisSession(profile: RedisProfile(name: "Source"), server: source.server, nodes: source.nodes) { command, database, node in
            if command.name == "DUMP" { stop.stop() }
            return source.respond(command, database: database, node: node)
        }
        let report = try await RedisCopyJob(filter: RedisTransferFilter(), targetDatabase: 0).run(from: session, to: target.session(), stop: stop)
        #expect(report.wasStopped && report.documents == 1_000 && target.keyspace().count == 1_000)
    }
}
