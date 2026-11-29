import Foundation
import Testing
@testable import PuggleDBKit

/// Creating keys of the five core types: what the form checks, refusing names in use, and one transaction for the
/// value and its times to live.
@Suite("Redis new keys", .timeLimit(.minutes(1)))
struct RedisNewKeyTests {
    private func field(_ name: String, _ value: String, ttl: RedisTTL? = nil) -> RedisHashField {
        RedisHashField(field: Data(name.utf8), value: Data(value.utf8), ttl: ttl)
    }

    @Test("The form’s problems are found before anything is sent: catches empty collections and TTLs Redis refuses", arguments: [
        (RedisNewKey(name: RedisKey(""), value: .string(Data())), "Enter a name for the key."),
        (RedisNewKey(name: RedisKey("k"), value: .string(Data()), ttlSeconds: 0), "A time to live"),
        (RedisNewKey(name: RedisKey("k"), value: .string(Data()), ttlSeconds: 2_147_483_648), "A time to live"),
        (RedisNewKey(name: RedisKey("k"), value: .hash([])), "Add at least one field."),
        (RedisNewKey(name: RedisKey("k"), value: .list([])), "Add at least one element."),
        (RedisNewKey(name: RedisKey("k"), value: .set([])), "Add at least one member."),
        (RedisNewKey(name: RedisKey("k"), value: .sortedSet([])), "Add at least one member."),
        (RedisNewKey(name: RedisKey("k"), value: .sortedSet([RedisSortedSetMember(member: Data(), score: .nan)])), "Every member needs a score"),
        (RedisNewKey(name: RedisKey("k"), value: .hash([RedisHashField(field: Data(), value: Data(), ttl: .expires(milliseconds: 0))])),
         "A field’s time to live"),
    ])
    func problems(_ key: RedisNewKey, _ start: String) async throws {
        #expect(key.problem?.hasPrefix(start) == true, "\(key.problem ?? "none")")
        let session = RedisKeysFixtures.session([:])
        await #expect(throws: RedisKeyError.self) { try await key.create(session: session, database: 0) }
        #expect(session.sent.isEmpty)
    }

    @Test("A string is made with SET NX and its TTL in one command, after EXISTS: catches a new key overwriting one with its name")
    func string() async throws {
        let session = RedisKeysFixtures.session(["EXISTS k": .integer(0), "SET k hello NX EX 60": .ok])
        try await RedisNewKey(name: RedisKey("k"), value: .string(Data("hello".utf8)), ttlSeconds: 60).create(session: session, database: 0)
        #expect(session.sentLines == ["EXISTS k", "SET k hello NX EX 60"])
        #expect(RedisNewKey(name: RedisKey("k"), value: .string(Data())).problem == nil)
    }

    @Test("A name in use is refused before anything is made, or when someone takes it in between: catches Add Key merging into an existing key")
    func nameInUse() async throws {
        let taken = RedisKeysFixtures.session(["EXISTS k": .integer(1)])
        await #expect(throws: RedisKeyError.nameInUse(RedisKey("k"))) {
            try await RedisNewKey(name: RedisKey("k"), value: .set([Data("a".utf8)])).create(session: taken, database: 0)
        }
        #expect(taken.sentLines == ["EXISTS k"])
        let raced = RedisKeysFixtures.session(["EXISTS k": .integer(0), "SET k v NX": .null])
        await #expect(throws: RedisKeyError.nameInUse(RedisKey("k"))) {
            try await RedisNewKey(name: RedisKey("k"), value: .string(Data("v".utf8))).create(session: raced, database: 0)
        }
        let racedType = RedisKeysFixtures.session(["EXISTS k": .integer(0), "SADD k a": RedisKeysFixtures.wrongType, "TYPE k": .simple("string")])
        await #expect(throws: RedisKeyError.nameInUse(RedisKey("k"))) {
            try await RedisNewKey(name: RedisKey("k"), value: .set([Data("a".utf8)])).create(session: racedType, database: 0)
        }
    }

    @Test("A hash is made in one transaction with its field TTLs and its own: catches a hash that exists for a moment without its TTL")
    func hash() async throws {
        let session = RedisKeysFixtures.session([
            "EXISTS h": .integer(0), "HSET h a 1 b 2": .integer(2), "HPEXPIRE h 30000 FIELDS 1 b": RedisKeysFixtures.integers(1),
            "EXPIRE h 60": .integer(1),
        ])
        let key = RedisNewKey(name: RedisKey("h"), value: .hash([field("a", "1"), field("b", "2", ttl: .expires(milliseconds: 30_000))]), ttlSeconds: 60)
        try await key.create(session: session, database: 0)
        #expect(session.sentLines == ["EXISTS h", "MULTI", "HSET h a 1 b 2", "HPEXPIRE h 30000 FIELDS 1 b", "EXPIRE h 60", "EXEC"])
        let old = RedisKeysFixtures.session(["EXISTS h": .integer(0)], server: .scripted(version: RedisVersion(7, 2, 0)))
        await #expect(throws: RedisKeyError.needsVersion(feature: "A time to live for hash fields", version: RedisVersion(7, 4))) {
            try await key.create(session: old, database: 0)
        }
        #expect(old.sent.isEmpty)
        let ancient = RedisKeysFixtures.session(["EXISTS h": .integer(0), "HMSET h a 1": .ok], server: .scripted(version: RedisVersion(3, 2, 0)))
        try await RedisNewKey(name: RedisKey("h"), value: .hash([field("a", "1")])).create(session: ancient, database: 0)
        #expect(ancient.sentLines.contains("HMSET h a 1"))
    }

    @Test("Lists, sets and sorted sets are made in a transaction, elements in order and scores as typed: catches a list made backwards or 1.50 sent as 1.5")
    func collections() async throws {
        let session = RedisKeysFixtures.session([
            "EXISTS l": .integer(0), "RPUSH l a b c": .integer(3),
            "EXISTS s": .integer(0), "SADD s x y": .integer(2), "EXPIRE s 10": .integer(1),
            "EXISTS z": .integer(0), "ZADD z 1.50 a -inf b": .integer(2),
        ])
        try await RedisNewKey(name: RedisKey("l"), value: .list(["a", "b", "c"].map { Data($0.utf8) })).create(session: session, database: 0)
        try await RedisNewKey(name: RedisKey("s"), value: .set([Data("x".utf8), Data("y".utf8)]), ttlSeconds: 10).create(session: session, database: 0)
        let members = [RedisSortedSetMember(member: Data("a".utf8), scoreText: "1.50"), RedisSortedSetMember(member: Data("b".utf8), scoreText: "-inf")]
        try await RedisNewKey(name: RedisKey("z"), value: .sortedSet(members.compactMap { $0 })).create(session: session, database: 0)
        #expect(session.sentLines == [
            "EXISTS l", "MULTI", "RPUSH l a b c", "EXEC",
            "EXISTS s", "MULTI", "SADD s x y", "EXPIRE s 10", "EXEC",
            "EXISTS z", "MULTI", "ZADD z 1.50 a -inf b", "EXEC",
        ])
        #expect(RedisNewKeyValue.sortedSet([]).type == .sortedSet)
    }

    @Test("In a cluster the whole transaction goes to the key’s primary: catches MULTI sent to one node and the commands to another")
    func clusterTransaction() async throws {
        let session = RedisKeysFixtures.session(["EXISTS user:1": .integer(0), "SADD user:1 a": .integer(1)],
                                                server: .scripted(mode: .cluster), nodes: RedisTestCluster.primaries)
        try await RedisNewKey(name: RedisKey("user:1"), value: .set([Data("a".utf8)])).create(session: session, database: 0)
        #expect(session.sent.allSatisfy { $0.node == RedisTestCluster.primary(for: "user:1") })
    }

    @Test("A read-only connection refuses before anything is sent: catches Add Key on a read-only connection")
    func readOnly() async throws {
        let session = RedisKeysFixtures.session([:], profile: RedisKeysFixtures.readOnlyProfile)
        await #expect(throws: DatabaseError.readOnly) {
            try await RedisNewKey(name: RedisKey("k"), value: .string(Data())).create(session: session, database: 0)
        }
        #expect(session.sent.isEmpty)
    }
}
