import Foundation
import Testing
@testable import PuggleDBKit

/// Database Analysis and the tips against the live server in `PUGGLEDB_LIVE_REDIS_URI`, on a database of its own.
@Suite("Live: Redis database analysis", .enabled(if: RedisLive.isAvailable), .timeLimit(.minutes(3)))
struct RedisAnalysisLiveTests {
    /// Commands that fill a database with keys of every built-in type, JSON, timestamps, expiries, and a set too big to
    /// measure exactly. 38 keys.
    private static func seed() -> [RedisCommand] {
        var commands: [RedisCommand] = (0..<30).map { RedisCommand("SET", RedisArgument("user:\($0)"), "x") }
        commands.append(RedisCommand("SET", "session:soon", "v", "EX", "1800"))
        commands.append(RedisCommand("SET", "session:later", "v", "EX", "7200"))
        commands.append(RedisCommand("HSET", arguments: ["user:big"] + (0..<5_001).flatMap { [RedisArgument("f\($0)"), RedisArgument("v")] }))
        commands.append(RedisCommand("RPUSH", arguments: ["queue:jobs"] + (0..<1_001).map { RedisArgument("job\($0)") }))
        commands.append(RedisCommand("SADD", arguments: ["tags:all"] + (0..<1_001).map { RedisArgument("tag\($0)") }))
        commands.append(RedisCommand("ZADD", "events:clicks", "1700000000000", "click1", "1700000000500", "click2"))
        commands.append(RedisCommand("JSON.SET", "doc:1", "$", #"{"name": "Pug", "tags": [1, 2]}"#))
        for start in stride(from: 0, to: 60_000, by: 5_000) {
            commands.append(RedisCommand("SADD", arguments: ["ids:huge"] + (start..<start + 5_000).map { RedisArgument("member-\($0)") }))
        }
        return commands
    }

    @Test("An analysis of a seeded database finds its types, namespaces, biggest keys, expiries and tips, and its report saves and reads back")
    func seeded() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            let replies = try await session.pipeline(Self.seed(), database: database)
            #expect(replies.allSatisfy { $0.error == nil }, "seeding: \(replies.compactMap(\.error))")
            let progress = LockedValue<Double>(0)
            let report = try await RedisAnalysis.run(options: RedisAnalysisOptions(profile: session.profile, database: database), session: session) { value in
                progress.set(value.fraction)
            }
            #expect(progress.value == 1)
            #expect(report.connectionID == session.profile.id)
            #expect(report.database == database)
            #expect(report.keysSampled == 38)
            #expect(report.totalKeys == 38)
            #expect(report.nodes.first?.isComplete == true)
            #expect(report.extrapolationFactor == 1 && !report.canExtrapolate)
            #expect(report.memoryMeasured)
            #expect(report.estimatedMemoryKeys == 1)
            let types = Dictionary(uniqueKeysWithValues: report.types.map { ($0.type, $0.keys) })
            #expect(types == [.string: 32, .hash: 1, .list: 1, .set: 2, .sortedSet: 1, .json: 1])
            #expect(report.namespacesByKeys.first?.text == "user")
            #expect(report.namespacesByKeys.first?.keys == 31)
            #expect(report.namespacesByMemory.first?.text == "ids")
            #expect(report.topKeysByLength.first?.key.text == "ids:huge")
            #expect(report.topKeysByLength.first?.memoryIsEstimate == true)
            #expect(report.topKeysByLength.contains { $0.key.text == "doc:1" && $0.length == 2 })
            let buckets = Dictionary(uniqueKeysWithValues: report.expiration.map { ($0.expiry, $0.keys) })
            #expect(buckets[.underOneHour] == 1 && buckets[.oneToFourHours] == 1 && buckets[.noExpiry] == 36)

            // Tips that come from the seeded keys alone.
            let rules = Set(report.recommendations.map(\.rule))
            let fromData: Set<RedisRecommendationRule> = [.bigHashes, .bigSets, .listCompression, .timeSeries, .smallStringsToHashes]
            #expect(fromData.isSubset(of: rules), "found \(rules)")
            #expect(report.recommendations.first { $0.rule == .bigHashes }?.exampleKey == Data("user:big".utf8))
            #expect(report.recommendations.first { $0.rule == .timeSeries }?.exampleKey == Data("events:clicks".utf8))
            // Tips that go by server-wide state other suites change at the same time, checked against what the server said:
            // search indexes (other suites make and drop them) as the report kept them, and the compact-encoding limits.
            let indexes = report.nodes.first?.searchIndexes ?? 0
            #expect(rules.contains(.searchJSON) == (indexes == 0), "\(indexes) search indexes")
            for (rule, setting, longest) in [(RedisRecommendationRule.setIntsetEncoding, "set-max-intset-entries", Int64(60_000)),
                                             (.hashEncoding, "hash-max-listpack-entries", 5_001)] {
                if let tip = report.recommendations.first(where: { $0.rule == rule }) {
                    #expect((tip.limit ?? .max) < (tip.measured ?? 0), "\(rule) came up for a key within the limit")
                } else {
                    let reply = try await session.send(RedisCommand("CONFIG", "GET", RedisArgument(setting)), database: database)
                    let limit = RedisServerConfig.entries(from: reply).first.flatMap { Int64($0.value) } ?? .max
                    #expect(limit >= longest, "\(rule) didn’t come up although \(setting) is \(limit)")
                }
            }

            let folder = RedisAnalysisTesting.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let store = RedisAnalysisStore(directory: folder)
            try store.save(report)
            let summary = try #require(store.summaries(for: session.profile.id, database: database).first)
            #expect(summary.keysSampled == 38)
            #expect(try store.load(summary) == report)

            let filtered = try await RedisAnalysis.run(options: RedisAnalysisOptions(database: database, pattern: Data("user:*".utf8)), session: session)
            #expect(filtered.keysSampled == 31 && filtered.extrapolationFactor == nil)
            let hashes = try await RedisAnalysis.run(options: RedisAnalysisOptions(database: database, type: .hash), session: session)
            #expect(hashes.keysSampled == 1 && hashes.types.map(\.type) == [.hash])
        }
    }

    @Test("The tips that come up on connecting and on loading the key list read the live server")
    func liveTips() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            _ = try await session.send(RedisCommand("JSON.SET", "doc:live", "$", #"{"a": 1}"#), database: database)
            let key = RedisKey("doc:live")
            // Other suites make and drop search indexes all the time, so the JSON search tip is checked against the count
            // the server gives, and the check that asks for itself only for what it may bring up.
            let indexes = try await session.send(RedisCommand("FT._LIST"), database: database).elements?.count ?? 0
            let expected: [RedisRecommendationRule] = indexes == 0 ? [.searchJSON] : []
            #expect(RedisRecommendations.live(.keyListLoaded(totalKeys: 1, jsonKey: key.bytes, searchIndexCount: indexes)).map(\.rule) == expected)
            let tips = await RedisRecommendations.checkKeyList(totalKeys: 1, keys: [key], types: [.json], database: database, session: session)
            #expect(tips.allSatisfy { $0.rule == .searchJSON && $0.exampleKey == key.bytes })
            #expect(await RedisRecommendations.checkKeyList(totalKeys: 1, keys: [RedisKey("plain")], types: [.string], database: database,
                                                            session: session).isEmpty)
            #expect(await RedisRecommendations.checkConnection(session: session).allSatisfy { $0.rule != .upgradeRedis })
        }
    }
}
