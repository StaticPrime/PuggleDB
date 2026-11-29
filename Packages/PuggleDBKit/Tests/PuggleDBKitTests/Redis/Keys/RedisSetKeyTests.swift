import Foundation
import Testing
@testable import PuggleDBKit

/// Set keys: pages of members with SSCAN, exact members, adding and removing.
@Suite("Redis set keys", .timeLimit(.minutes(1)))
struct RedisSetKeyTests {
    private func set(_ replies: [String: RedisValue], profile: RedisProfile = RedisProfile()) -> (RedisSetKey, ScriptedRedisSession) {
        let session = RedisKeysFixtures.session(replies, profile: profile)
        return (RedisSetKey(session: session, database: 0, key: RedisKey("s")), session)
    }

    @Test("A page scans with SSCAN MATCH until it fills, listing each member once: catches duplicate members from a rehashing set")
    func pages() async throws {
        let (set, session) = set([
            "SCARD s": .integer(4), "SSCAN s 0 MATCH a* COUNT 2": .array([.bulk("3"), .strings("a1")]),
            "SSCAN s 3 MATCH a* COUNT 2": .array([.bulk("6"), .strings("a1", "a2")]),
        ])
        let page = try await set.members(matching: "a*", pageSize: 2)
        #expect(page.members == [Data("a1".utf8), Data("a2".utf8)])
        #expect(page.nextCursor == "6")
        #expect(page.length == 4)
        #expect(session.sentLines == ["SCARD s", "SSCAN s 0 MATCH a* COUNT 2", "SSCAN s 3 MATCH a* COUNT 2"])
    }

    @Test("A member without glob characters is checked with SISMEMBER: catches an exact member search scanning the set")
    func exactMember() async throws {
        let (set, session) = set(["SCARD s": .integer(4), "SISMEMBER s pug": .integer(1), "SISMEMBER s cat": .integer(0)])
        #expect(try await set.members(matching: "pug").members == [Data("pug".utf8)])
        #expect(try await set.members(matching: "cat").members.isEmpty)
        #expect(!session.sentLines.contains { $0.hasPrefix("SSCAN") })
        let (gone, _) = self.set(["SCARD s": .integer(0), "SISMEMBER s pug": .integer(0)])
        await #expect(throws: RedisKeyError.keyNotFound(RedisKey("s"))) { try await gone.members(matching: "pug") }
    }

    @Test("Adding checks the set is still there and counts the new members; removing the last deletes it: catches SADD bringing back a deleted set")
    func changing() async throws {
        let (set, session) = set(["TYPE s": .simple("set"), "SADD s a b": .integer(1), "SREM s a b": .integer(2), "EXISTS s": .integer(0)])
        #expect(try await set.add([Data("a".utf8), Data("b".utf8)]) == 1)
        #expect(try await set.remove([Data("a".utf8), Data("b".utf8)]) == RedisKeyElementRemoval(removed: 2, keyDeleted: true))
        #expect(session.sentLines == ["TYPE s", "SADD s a b", "SREM s a b", "EXISTS s"])
        let (gone, goneSession) = self.set(["TYPE s": .simple("none")])
        await #expect(throws: RedisKeyError.keyNotFound(RedisKey("s"))) { try await gone.add([Data("a".utf8)]) }
        #expect(!goneSession.sentLines.contains { $0.hasPrefix("SADD") })
        let (readOnly, readOnlySession) = self.set([:], profile: RedisKeysFixtures.readOnlyProfile)
        await #expect(throws: DatabaseError.readOnly) { try await readOnly.add([Data("a".utf8)]) }
        await #expect(throws: DatabaseError.readOnly) { try await readOnly.remove([Data("a".utf8)]) }
        #expect(readOnlySession.sent.isEmpty)
    }
}
