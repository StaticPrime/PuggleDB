import Foundation
import Testing
@testable import PuggleDBKit

/// Sorted set keys: pages by rank both ways, exact score text, searches, adding without replacing, and score edits
/// that don’t bring members back.
@Suite("Redis sorted set keys", .timeLimit(.minutes(1)))
struct RedisSortedSetKeyTests {
    private func sortedSet(_ replies: [String: RedisValue], server: RedisServerInfo = .scripted(),
                           profile: RedisProfile = RedisProfile()) -> (RedisSortedSetKey, ScriptedRedisSession) {
        let session = RedisKeysFixtures.session(replies, server: server, profile: profile)
        return (RedisSortedSetKey(session: session, database: 0, key: RedisKey("z")), session)
    }

    @Test("A page is ZRANGE WITHSCORES, keeping each score’s text as the server wrote it: catches 0.10000000000000001 shown rounded or 1e+20 garbled")
    func pages() async throws {
        let (set, session) = sortedSet(["ZCARD z": .integer(3),
                                        "ZRANGE z 0 499 WITHSCORES": .strings("a", "0.10000000000000001", "b", "1e+20", "c", "inf")])
        let page = try await set.members()
        #expect(page.members.map(\.scoreText) == ["0.10000000000000001", "1e+20", "inf"])
        #expect(page.members.map(\.score) == [0.1, 1e20, .infinity])
        #expect(page.members.map(\.member) == ["a", "b", "c"].map { Data($0.utf8) })
        #expect(!page.hasMore)
        #expect(session.sentLines == ["ZCARD z", "ZRANGE z 0 499 WITHSCORES"])
    }

    @Test("Highest first uses ZRANGE REV on Redis 6.2 and later and ZREVRANGE before: catches descending order refused by older servers")
    func descending() async throws {
        let (modern, modernSession) = sortedSet(["ZCARD z": .integer(1), "ZRANGE z 0 9 REV WITHSCORES": .strings("a", "1")])
        #expect(try await modern.members(count: 10, descending: true).descending)
        #expect(modernSession.sentLines.last == "ZRANGE z 0 9 REV WITHSCORES")
        let (old, oldSession) = sortedSet(["ZCARD z": .integer(1), "ZREVRANGE z 0 9 WITHSCORES": .strings("a", "1")],
                                          server: .scripted(version: RedisVersion(6, 0, 5)))
        #expect(try await old.members(count: 10, descending: true).members.count == 1)
        #expect(oldSession.sentLines.last == "ZREVRANGE z 0 9 WITHSCORES")
    }

    @Test("RESP3’s nested member and double pairs read the same, scores written as Redis writes them: catches pages empty on RESP3")
    func resp3Pairs() async throws {
        let (set, _) = sortedSet(["ZCARD z": .integer(2),
                                  "ZRANGE z 0 499 WITHSCORES": .array([.array([.bulk("a"), .double(1.5)]), .array([.bulk("b"), .double(3)])])])
        let members = try await set.members().members
        #expect(members.map(\.scoreText) == ["1.5", "3"])
        #expect(members.map(\.score) == [1.5, 3])
    }

    @Test("A search scans with ZSCAN, and a member without glob characters is read with ZSCORE: catches search results without scores")
    func searching() async throws {
        let (set, session) = sortedSet([
            "ZCARD z": .integer(5), "ZSCAN z 0 MATCH p* COUNT 500": .array([.bulk("0"), .strings("pug", "2", "poodle", "-1.5")]),
            "ZSCORE z pug": .bulk("2"), "ZSCORE z cat": .null,
        ])
        let page = try await set.search(matching: "p*")
        #expect(page.members.map(\.scoreText) == ["2", "-1.5"])
        #expect(page.isComplete)
        #expect(try await set.search(matching: "pug").members == [RedisSortedSetMember(member: Data("pug".utf8), score: 2)])
        #expect(try await set.search(matching: "cat").members.isEmpty)
        #expect(session.sentLines.filter { $0.hasPrefix("ZSCAN") }.count == 1)
    }

    @Test("Adding uses ZADD NX for each member and tells new members from existing ones, unless replacing: catches Add Members changing existing scores")
    func adding() async throws {
        let (set, session) = sortedSet(["TYPE z": .simple("zset"), "ZADD z NX 1.50 a": .integer(1), "ZADD z NX inf b": .integer(0),
                                        "ZADD z 2 b": .integer(0)])
        let members = [RedisSortedSetMember(member: Data("a".utf8), scoreText: "1.50"), RedisSortedSetMember(member: Data("b".utf8), scoreText: "inf")]
            .compactMap { $0 }
        let addition = try await set.add(members)
        #expect(addition == RedisSortedSetAddition(added: [Data("a".utf8)], existing: [Data("b".utf8)]))
        #expect(session.sentLines == ["TYPE z", "ZADD z NX 1.50 a", "ZADD z NX inf b"])
        let replaced = try await set.add([RedisSortedSetMember(member: Data("b".utf8), score: 2)], replacingScores: true)
        #expect(replaced.existing == [Data("b".utf8)])
    }

    @Test("A new score is sent with ZADD XX and read back, so a member removed meanwhile isn’t brought back: catches a deleted member recreated by an edit")
    func scoring() async throws {
        let (set, session) = sortedSet([
            "ZADD z XX 5 a": .integer(0), "ZSCORE z a": .bulk("5"), "EXISTS z": .integer(1),
            "ZADD z XX 5 gone": .integer(0), "ZSCORE z gone": .null,
            "ZADD z XX INCR 2.5 a": .bulk("7.5"),
        ])
        #expect(try await set.setScore("5", of: Data("a".utf8)) == RedisSortedSetMember(member: Data("a".utf8), score: 5))
        await #expect(throws: RedisKeyError.memberNotFound(RedisKey("z"), member: Data("gone".utf8))) { try await set.setScore(5, of: Data("gone".utf8)) }
        #expect(session.sentLines.prefix(3) == ["ZADD z XX 5 a", "ZSCORE z a", "EXISTS z"])
        await #expect(throws: RedisKeyError.self) { try await set.setScore("five", of: Data("a".utf8)) }
        let (gone, _) = sortedSet(["ZADD z XX 1 a": .integer(0), "ZSCORE z a": .null, "EXISTS z": .integer(0)])
        await #expect(throws: RedisKeyError.keyNotFound(RedisKey("z"))) { try await gone.setScore("1", of: Data("a".utf8)) }
        let (incremented, incrementSession) = sortedSet(["ZADD z XX INCR 2.5 a": .bulk("7.5"), "ZSCORE z a": .bulk("7.5"), "EXISTS z": .integer(1)])
        #expect(try await incremented.increment(Data("a".utf8), by: 2.5).scoreText == "7.5")
        #expect(incrementSession.sentLines.first == "ZADD z XX INCR 2.5 a")
    }

    @Test("Scores read as Redis reads them: catches nan, hex and overflowing numbers sent to the server", arguments: [
        ("3", 3.0), ("-1.5", -1.5), (".5", 0.5), ("2e10", 2e10), ("1E-3", 0.001), ("inf", Double.infinity), ("+inf", Double.infinity),
        ("-inf", -Double.infinity), (" 4 ", 4.0), ("5.", 5.0),
    ])
    func validScores(_ text: String, _ value: Double) {
        #expect(RedisSortedSetMember.score(from: text) == value)
    }

    @Test("Text that isn’t a score is refused: catches a typo stored as 0", arguments: ["nan", "0x10", "1e400", "abc", "", "1.2.3", "1e", "-", "1e+"])
    func invalidScores(_ text: String) {
        #expect(RedisSortedSetMember.score(from: text) == nil)
        #expect(RedisSortedSetMember(member: Data(), scoreText: text) == nil)
    }

    @Test("Removing the last members deletes the sorted set, and writes on a read-only connection send nothing: catches an emptied set left open")
    func removing() async throws {
        let (set, _) = sortedSet(["ZREM z a": .integer(1), "EXISTS z": .integer(0)])
        #expect(try await set.remove([Data("a".utf8)]) == RedisKeyElementRemoval(removed: 1, keyDeleted: true))
        let (readOnly, session) = sortedSet([:], profile: RedisKeysFixtures.readOnlyProfile)
        await #expect(throws: DatabaseError.readOnly) { try await readOnly.remove([Data("a".utf8)]) }
        await #expect(throws: DatabaseError.readOnly) { try await readOnly.setScore("1", of: Data("a".utf8)) }
        await #expect(throws: DatabaseError.readOnly) { try await readOnly.increment(Data("a".utf8), by: 1) }
        await #expect(throws: DatabaseError.readOnly) { try await readOnly.add([RedisSortedSetMember(member: Data("a".utf8), score: 1)]) }
        #expect(session.sent.isEmpty)
    }
}
