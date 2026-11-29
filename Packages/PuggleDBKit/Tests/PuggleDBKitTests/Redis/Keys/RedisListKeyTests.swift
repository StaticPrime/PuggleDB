import Foundation
import Testing
@testable import PuggleDBKit

/// List keys: pages by index, lookups, pushing in order, setting, popping with and without a count, removing by value.
@Suite("Redis list keys", .timeLimit(.minutes(1)))
struct RedisListKeyTests {
    private func list(_ replies: [String: RedisValue], server: RedisServerInfo = .scripted(), profile: RedisProfile = RedisProfile(),
                      nodes: [RedisNode] = [RedisNode(host: "127.0.0.1", port: 6379)]) -> (RedisListKey, ScriptedRedisSession) {
        let session = RedisKeysFixtures.session(replies, server: server, profile: profile, nodes: nodes)
        return (RedisListKey(session: session, database: 0, key: RedisKey("l")), session)
    }

    @Test("A page is LRANGE from its offset with LLEN in the same pipeline: catches indexes that restart at 0 on every page")
    func pages() async throws {
        let (list, session) = list(["LLEN l": .integer(1_200), "LRANGE l 500 999": .array((500..<1_000).map { .bulk("e\($0)") })])
        let page = try await list.elements(from: 500)
        #expect(page.elements.first == RedisListElement(index: 500, value: Data("e500".utf8)))
        #expect(page.elements.last?.index == 999)
        #expect(page.hasMore)
        #expect(session.sentLines == ["LLEN l", "LRANGE l 500 999"])
        let (gone, _) = self.list(["LLEN l": .integer(0), "LRANGE l 0 499": .array([])])
        await #expect(throws: RedisKeyError.keyNotFound(RedisKey("l"))) { try await gone.elements() }
        let (changed, _) = self.list(["LLEN l": RedisKeysFixtures.wrongType, "LRANGE l 0 499": RedisKeysFixtures.wrongType, "TYPE l": .simple("set")])
        await #expect(throws: RedisKeyError.typeChanged(RedisKey("l"), expected: .list, actual: .set)) { try await changed.elements() }
    }

    @Test("An index lookup uses LINDEX, counts a negative index from the end, and finds nothing past the end: catches -1 shown as index -1")
    func lookups() async throws {
        let (list, _) = list(["LLEN l": .integer(3), "LINDEX l -1": .bulk("last"), "LINDEX l 7": .null])
        #expect(try await list.element(at: -1) == RedisListElement(index: 2, value: Data("last".utf8)))
        #expect(try await list.element(at: 7) == nil)
    }

    @Test("Pushing keeps the order given at either end, with LPUSHX and RPUSHX so a deleted list isn’t brought back: catches a, b, c landing as c, b, a")
    func pushing() async throws {
        let (list, session) = list(["LPUSHX l c b a": .integer(6), "RPUSHX l a b c": .integer(9)])
        #expect(try await list.push(["a", "b", "c"].map { Data($0.utf8) }, to: .head) == 6)
        #expect(try await list.push(["a", "b", "c"].map { Data($0.utf8) }, to: .tail) == 9)
        #expect(session.sentLines == ["LPUSHX l c b a", "RPUSHX l a b c"])
        let (gone, _) = self.list(["RPUSHX l a": .integer(0)])
        await #expect(throws: RedisKeyError.keyNotFound(RedisKey("l"))) { try await gone.push([Data("a".utf8)], to: .tail) }
        let (old, oldSession) = self.list(["LPUSHX l b": .integer(4), "LPUSHX l a": .integer(5)], server: .scripted(version: RedisVersion(3, 2, 0)))
        #expect(try await old.push([Data("a".utf8), Data("b".utf8)], to: .head) == 5)
        #expect(oldSession.sentLines == ["LPUSHX l b", "LPUSHX l a"])
        await #expect(throws: RedisKeyError.self) { try await list.push([], to: .tail) }
    }

    @Test("Setting an element uses LSET and says when the index or the list is gone: catches an out-of-range edit reported as a server error")
    func setting() async throws {
        let (list, _) = list([
            "LSET l 2 new": .ok, "LSET l 9 new": .error(RedisError(message: "ERR index out of range")),
            "LSET l 0 new": .error(RedisError(message: "ERR no such key")),
        ])
        try await list.set(Data("new".utf8), at: 2)
        await #expect(throws: RedisKeyError.indexOutOfRange(RedisKey("l"), index: 9)) { try await list.set(Data("new".utf8), at: 9) }
        await #expect(throws: RedisKeyError.keyNotFound(RedisKey("l"))) { try await list.set(Data("new".utf8), at: 0) }
    }

    @Test("Popping several uses LPOP with a count on Redis 6.2 and later and says when the list went with them: catches the count ignored")
    func poppingWithCount() async throws {
        let (list, session) = list(["LPOP l 3": .strings("a", "b", "c"), "EXISTS l": .integer(0), "RPOP l": .bulk("z")])
        let popped = try await list.pop(3, from: .head)
        #expect(popped == RedisListPop(elements: ["a", "b", "c"].map { Data($0.utf8) }, keyDeleted: true))
        #expect(try await list.pop(1, from: .tail).elements == [Data("z".utf8)])
        #expect(session.sentLines == ["LPOP l 3", "EXISTS l", "RPOP l", "EXISTS l"])
        let (gone, _) = self.list(["LPOP l 2": .null, "EXISTS l": .integer(0)])
        await #expect(throws: RedisKeyError.keyNotFound(RedisKey("l"))) { try await gone.pop(2, from: .head) }
        await #expect(throws: RedisKeyError.self) { try await list.pop(0, from: .head) }
    }

    @Test("Before Redis 6.2 several pops go in one transaction on the list’s primary, no more than it holds: catches only one element removed")
    func poppingInTransaction() async throws {
        let keyNode = RedisTestCluster.primary(for: "l")
        let (list, session) = list(["LLEN l": .integer(2), "RPOP l": .bulk("z"), "EXISTS l": .integer(0)],
                                   server: .scripted(version: RedisVersion(6, 0, 16), mode: .cluster), nodes: RedisTestCluster.primaries)
        let popped = try await list.pop(5, from: .tail)
        #expect(popped == RedisListPop(elements: [Data("z".utf8), Data("z".utf8)], keyDeleted: true))
        #expect(session.sentLines == ["LLEN l", "MULTI", "RPOP l", "RPOP l", "EXISTS l", "EXEC"])
        #expect(session.sent.allSatisfy { $0.node == keyNode })
    }

    @Test("Removing by value uses LREM and reports a list that went with its last elements: catches an emptied list left open")
    func removingByValue() async throws {
        let (list, _) = list(["LREM l 0 x": .integer(3), "EXISTS l": .integer(1), "LREM l -1 y": .integer(1)])
        #expect(try await list.remove(Data("x".utf8)) == RedisKeyElementRemoval(removed: 3, keyDeleted: false))
        #expect(try await list.remove(Data("y".utf8), count: -1).removed == 1)
        let (readOnly, session) = self.list([:], profile: RedisKeysFixtures.readOnlyProfile)
        await #expect(throws: DatabaseError.readOnly) { try await readOnly.remove(Data("x".utf8)) }
        await #expect(throws: DatabaseError.readOnly) { try await readOnly.pop(1, from: .head) }
        await #expect(throws: DatabaseError.readOnly) { try await readOnly.push([Data("x".utf8)], to: .head) }
        await #expect(throws: DatabaseError.readOnly) { try await readOnly.set(Data("x".utf8), at: 0) }
        #expect(session.sent.isEmpty)
    }
}
