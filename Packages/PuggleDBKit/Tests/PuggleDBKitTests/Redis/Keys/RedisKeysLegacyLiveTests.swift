import Foundation
import Testing
@testable import PuggleDBKit

/// The fallbacks older servers need, against a real Redis 5 (`PUGGLEDB_LIVE_REDIS_5_URI`): types checked without
/// `SCAN … TYPE`, TTLs kept without `KEEPTTL`, several pops without a count, highest-first pages without `REV`, and
/// copies without `COPY`.
@Suite("Live: Redis keys on Redis 5", .enabled(if: RedisKeysLive.isLegacyAvailable), .timeLimit(.minutes(3)))
struct RedisKeysLegacyLiveTests {
    @Test("A type filter finds only that type with a TYPE pipeline, in pages and in bulk delete")
    func typeFilters() async throws {
        try await RedisKeysLive.withLegacyDatabase { session, database in
            #expect(!session.server.capabilities.scanType)
            var commands = (0..<600).map { RedisCommand("SET", RedisArgument("k:\($0)"), "v") }
            commands += (0..<12).map { RedisCommand("HSET", RedisArgument("k:h:\($0)"), "f", "v") }
            _ = try await session.pipeline(commands, database: database)
            let found = RedisKeysRecorder<RedisKey>()
            let scanner = RedisKeyScanner(session: session, database: database)
            _ = try await scanner.scanToEnd(after: RedisScanState(filter: RedisKeyFilter(pattern: "k:*", type: .hash)), size: 500) { page in
                for key in page.keys { found.append(key) }
            }
            #expect(Set(found.values) == Set((0..<12).map { RedisKey("k:h:\($0)") }))
            let summary = try await RedisBulkDelete(filter: RedisKeyFilter(type: .hash)).run(session: session, database: database)
            #expect(summary.deleted == 12)
            #expect(try await scanner.totalKeys() == 600)
        }
    }

    @Test("Setting a string keeps its TTL by reading and restoring it")
    func keptTTL() async throws {
        try await RedisKeysLive.withLegacyDatabase { session, database in
            try await RedisKeysLive.run(["SET s old EX 300"], session: session, database: database)
            try await RedisStringKey(session: session, database: database, key: RedisKey("s")).set(Data("new".utf8))
            let info = try await RedisKeyOperations(session: session, database: database).info(for: RedisKey("s"))
            #expect(info.length == 3)
            #expect(info.ttl?.seconds.map { $0 > 290 } == true)
        }
    }

    @Test("Several elements pop together in a transaction, and highest-first pages use ZREVRANGE")
    func popsAndDescending() async throws {
        try await RedisKeysLive.withLegacyDatabase { session, database in
            try await RedisKeysLive.run(["RPUSH l a b c d", "ZADD z 1 a 2 b 3 c"], session: session, database: database)
            let list = RedisListKey(session: session, database: database, key: RedisKey("l"))
            #expect(try await list.pop(3, from: .head) == RedisListPop(elements: ["a", "b", "c"].map { Data($0.utf8) }, keyDeleted: false))
            #expect(try await list.pop(5, from: .tail) == RedisListPop(elements: [Data("d".utf8)], keyDeleted: true))
            let set = RedisSortedSetKey(session: session, database: database, key: RedisKey("z"))
            #expect(try await set.members(descending: true).members.map(\.scoreText) == ["3", "2", "1"])
        }
    }

    @Test("A copy goes through DUMP and RESTORE with its TTL, and field TTLs are refused with the version they need")
    func copiesAndRefusals() async throws {
        try await RedisKeysLive.withLegacyDatabase { session, database in
            try await RedisKeysLive.run(["HSET h a 1 b 2", "EXPIRE h 400", "SET taken x"], session: session, database: database)
            let operations = RedisKeyOperations(session: session, database: database)
            try await operations.copy(RedisKey("h"), to: RedisKey("h2"))
            let copy = try await operations.info(for: RedisKey("h2"))
            #expect(copy.type == .hash && copy.length == 2)
            #expect(copy.ttl?.seconds.map { $0 > 390 } == true)
            await #expect(throws: RedisKeyError.nameInUse(RedisKey("taken"))) { try await operations.copy(RedisKey("h"), to: RedisKey("taken")) }
            let hash = RedisHashKey(session: session, database: database, key: RedisKey("h"))
            await #expect(throws: RedisKeyError.needsVersion(feature: "A time to live for hash fields", version: RedisVersion(7, 4))) {
                try await hash.setTTL(seconds: 5, of: [Data("a".utf8)])
            }
            try await hash.setValue(Data("9".utf8), of: Data("a".utf8))
            #expect(try await hash.fields(matching: "a").fields.first?.value == Data("9".utf8))
        }
    }
}
