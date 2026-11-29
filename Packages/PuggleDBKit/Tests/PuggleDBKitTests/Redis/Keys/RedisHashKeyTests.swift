import Foundation
import Testing
@testable import PuggleDBKit

/// Hash keys: pages of fields with a budget, exact fields, field times to live, and edits that keep them.
@Suite("Redis hash keys", .timeLimit(.minutes(1)))
struct RedisHashKeyTests {
    private func hash(_ replies: [String: RedisValue], server: RedisServerInfo = .scripted(),
                      profile: RedisProfile = RedisProfile()) -> (RedisHashKey, ScriptedRedisSession) {
        let session = RedisKeysFixtures.session(replies, server: server, profile: profile)
        return (RedisHashKey(session: session, database: 0, key: RedisKey("h")), session)
    }

    private func fields(_ range: Range<Int>) -> RedisValue {
        .array(range.flatMap { [RedisValue.bulk("f\($0)"), .bulk("v\($0)")] })
    }

    @Test("A page scans with HSCAN until it has 500 fields, then reads their TTLs with HPTTL: catches pages of one field or of the whole hash")
    func page() async throws {
        let ttls = RedisValue.array((0..<550).map { $0 == 0 ? .integer(60_000) : .integer(-1) })
        let hptl = "HPTTL h FIELDS 550 " + (0..<550).map { "f\($0)" }.joined(separator: " ")
        let (hash, session) = hash([
            "HLEN h": .integer(550), "HSCAN h 0 COUNT 500": .array([.bulk("7"), fields(0..<300)]),
            "HSCAN h 7 COUNT 500": .array([.bulk("0"), fields(300..<550)]), hptl: ttls,
        ])
        let page = try await hash.fields()
        #expect(page.fields.count == 550)
        #expect(page.isComplete)
        #expect(page.length == 550)
        #expect(page.fields[0] == RedisHashField(field: Data("f0".utf8), value: Data("v0".utf8), ttl: .expires(milliseconds: 60_000)))
        #expect(page.fields[1].ttl == .persistent)
        #expect(session.sentLines.prefix(3) == ["HLEN h", "HSCAN h 0 COUNT 500", "HSCAN h 7 COUNT 500"])
    }

    @Test("A rare pattern stops at the page’s budget and continues from its cursor: catches a field filter that scans a huge hash all at once")
    func budget() async throws {
        var replies: [String: RedisValue] = ["HLEN h": .integer(1_000_000)]
        for call in 0..<30 {
            replies["HSCAN h \(call * 10) MATCH needle* COUNT 500"] = .array([.bulk("\((call + 1) * 10)"), .array([])])
        }
        let (hash, session) = hash(replies)
        let page = try await hash.fields(matching: "needle*", includeTTL: false)
        #expect(page.fields.isEmpty)
        #expect(page.nextCursor == "200")
        #expect(session.sentLines.filter { $0.hasPrefix("HSCAN") }.count == 20)
        let next = try await hash.fields(matching: "needle*", after: page.nextCursor, budget: 1_000, includeTTL: false)
        #expect(next.nextCursor == "220")
    }

    @Test("A field name without glob characters is read with HGET, with its TTL: catches an exact field filter scanning")
    func exactField() async throws {
        let (hash, session) = hash(["HLEN h": .integer(9), "HGET h name": .bulk("pug"), "HPTTL h FIELDS 1 name": RedisKeysFixtures.integers(3_000)])
        let page = try await hash.fields(matching: "name")
        #expect(page.fields == [RedisHashField(field: Data("name".utf8), value: Data("pug".utf8), ttl: .expires(milliseconds: 3_000))])
        #expect(!session.sentLines.contains { $0.hasPrefix("HSCAN") })
        let (missingField, _) = self.hash(["HLEN h": .integer(9), "HGET h other": .null, "HPTTL h FIELDS 1 other": RedisKeysFixtures.integers(-2)])
        #expect(try await missingField.fields(matching: "other").fields.isEmpty)
        let (gone, _) = self.hash(["HLEN h": .integer(0), "HGET h name": .null, "HPTTL h FIELDS 1 name": RedisKeysFixtures.integers(-2)])
        await #expect(throws: RedisKeyError.keyNotFound(RedisKey("h"))) { try await gone.fields(matching: "name") }
    }

    @Test("Before Redis 7.4 no field TTLs are asked for: catches HPTTL errors on older servers")
    func oldServersSkipTTL() async throws {
        let (hash, session) = hash(["HLEN h": .integer(1), "HSCAN h 0 COUNT 500": .array([.bulk("0"), fields(0..<1)])],
                                   server: .scripted(version: RedisVersion(7, 2, 4)))
        let page = try await hash.fields()
        #expect(page.fields.first?.ttl == nil)
        #expect(!hash.supportsFieldTTL)
        #expect(!session.sentLines.contains { $0.hasPrefix("HPTTL") })
        await #expect(throws: RedisKeyError.needsVersion(feature: "A time to live for hash fields", version: RedisVersion(7, 4))) {
            try await hash.setTTL(seconds: 5, of: [Data("f0".utf8)])
        }
    }

    @Test("Editing a field’s value keeps its TTL: HSETEX KEEPTTL on Redis 8, HPEXPIRETIME and HPEXPIREAT on 7.4: catches an edit that forgets the field’s expiry")
    func editingKeepsTTL() async throws {
        let (modern, modernSession) = hash(["TYPE h": .simple("hash"), "HSETEX h KEEPTTL FIELDS 1 f new": .integer(1)])
        try await modern.setValue(Data("new".utf8), of: Data("f".utf8))
        #expect(modernSession.sentLines == ["TYPE h", "HSETEX h KEEPTTL FIELDS 1 f new"])

        let middle = RedisServerInfo.scripted(version: RedisVersion(7, 4, 2))
        let (expiring, expiringSession) = hash([
            "TYPE h": .simple("hash"), "HPEXPIRETIME h FIELDS 1 f": RedisKeysFixtures.integers(1_900_000_000_000), "HSET h f new": .integer(0),
            "HPEXPIREAT h 1900000000000 FIELDS 1 f": RedisKeysFixtures.integers(1),
        ], server: middle)
        try await expiring.setValue(Data("new".utf8), of: Data("f".utf8))
        #expect(expiringSession.sentLines == ["TYPE h", "HPEXPIRETIME h FIELDS 1 f", "HSET h f new", "HPEXPIREAT h 1900000000000 FIELDS 1 f"])

        let (lasting, lastingSession) = hash(["TYPE h": .simple("hash"), "HPEXPIRETIME h FIELDS 1 f": RedisKeysFixtures.integers(-1), "HSET h f new": .integer(0)],
                                             server: middle)
        try await lasting.setValue(Data("new".utf8), of: Data("f".utf8))
        #expect(!lastingSession.sentLines.contains { $0.hasPrefix("HPEXPIREAT") })

        let (old, oldSession) = hash(["TYPE h": .simple("hash"), "HSET h f new": .integer(0)], server: .scripted(version: RedisVersion(6, 2, 0)))
        try await old.setValue(Data("new".utf8), of: Data("f".utf8))
        #expect(oldSession.sentLines == ["TYPE h", "HSET h f new"])

        let (changed, _) = hash(["TYPE h": .simple("string")])
        await #expect(throws: RedisKeyError.typeChanged(RedisKey("h"), expected: .hash, actual: .string)) {
            try await changed.setValue(Data("new".utf8), of: Data("f".utf8))
        }
    }

    @Test("A server that reports Redis 8 but doesn’t know HSETEX keeps the field’s TTL the 7.4 way: catches an edit that fails on such a server")
    func editingWithoutHSETEX() async throws {
        let (hash, session) = hash([
            "TYPE h": .simple("hash"), "HSETEX h KEEPTTL FIELDS 1 f new": .error(RedisError(message: "ERR unknown command 'HSETEX', with args beginning with: ")),
            "HPEXPIRETIME h FIELDS 1 f": RedisKeysFixtures.integers(1_900_000_000_000), "HSET h f new": .integer(0),
            "HPEXPIREAT h 1900000000000 FIELDS 1 f": RedisKeysFixtures.integers(1),
        ])
        try await hash.setValue(Data("new".utf8), of: Data("f".utf8))
        #expect(session.sentLines.suffix(3) == ["HPEXPIRETIME h FIELDS 1 f", "HSET h f new", "HPEXPIREAT h 1900000000000 FIELDS 1 f"])

        let sample = RedisSampleConnector(server: RedisSampleData.makeServer())
        let sampleSession = try await sample.connect(RedisConnectionRequest(profile: RedisProfile(), secrets: ConnectionSecrets()))
        let user = RedisHashKey(session: sampleSession, database: 0, key: RedisKey("user:1003"))
        let before = try await user.ttls(of: [Data("reset_token".utf8)]).first ?? nil
        try await user.setValue(Data("edited".utf8), of: Data("reset_token".utf8))
        let after = try await user.ttls(of: [Data("reset_token".utf8)]).first ?? nil
        guard case .expires? = before, case .expires? = after else {
            Issue.record("The sample’s expiring field lost its TTL: \(String(describing: before)) → \(String(describing: after))")
            return
        }
        #expect(try await user.fields(matching: "reset_token").fields.first?.value == Data("edited".utf8))
    }

    @Test("Adding fields sends one HSET and an HPEXPIRE for each field with a TTL, and counts the new ones: catches field TTLs dropped when adding")
    func adding() async throws {
        let (hash, session) = hash(["TYPE h": .simple("hash"), "HSET h a 1 b 2": .integer(1), "HPEXPIRE h 30000 FIELDS 1 b": RedisKeysFixtures.integers(1)])
        let added = try await hash.set([RedisHashField(field: Data("a".utf8), value: Data("1".utf8)),
                                        RedisHashField(field: Data("b".utf8), value: Data("2".utf8), ttl: .expires(milliseconds: 30_000))])
        #expect(added == 1)
        #expect(session.sentLines == ["TYPE h", "HSET h a 1 b 2", "HPEXPIRE h 30000 FIELDS 1 b"])
        let (old, oldSession) = self.hash([:], server: .scripted(version: RedisVersion(7, 2, 0)))
        await #expect(throws: RedisKeyError.self) {
            try await old.set([RedisHashField(field: Data("b".utf8), value: Data("2".utf8), ttl: .expires(milliseconds: 30_000))])
        }
        #expect(oldSession.sent.isEmpty)
        let (gone, _) = self.hash(["TYPE h": .simple("none")])
        await #expect(throws: RedisKeyError.keyNotFound(RedisKey("h"))) { try await gone.set([RedisHashField(field: Data("a".utf8), value: Data())]) }
        let (ancient, ancientSession) = self.hash(["TYPE h": .simple("hash"), "HSET h a 1": .integer(1), "HSET h b 2": .integer(1)],
                                                  server: .scripted(version: RedisVersion(3, 2, 0)))
        #expect(try await ancient.set([RedisHashField(field: Data("a".utf8), value: Data("1".utf8)),
                                       RedisHashField(field: Data("b".utf8), value: Data("2".utf8))]) == 2)
        #expect(ancientSession.sentLines == ["TYPE h", "HSET h a 1", "HSET h b 2"])
    }

    @Test("Deleting the last fields reports the hash deleted, and a hash gone already is an error: catches an empty hash left on screen")
    func deleting() async throws {
        let (hash, _) = hash(["HDEL h a b": .integer(2), "EXISTS h": .integer(0)])
        #expect(try await hash.delete([Data("a".utf8), Data("b".utf8)]) == RedisKeyElementRemoval(removed: 2, keyDeleted: true))
        let (remaining, _) = self.hash(["HDEL h a": .integer(1), "EXISTS h": .integer(1)])
        #expect(try await remaining.delete([Data("a".utf8)]) == RedisKeyElementRemoval(removed: 1, keyDeleted: false))
        let (gone, _) = self.hash(["HDEL h a": .integer(0), "EXISTS h": .integer(0)])
        await #expect(throws: RedisKeyError.keyNotFound(RedisKey("h"))) { try await gone.delete([Data("a".utf8)]) }
    }

    @Test("Field TTLs are set and removed field by field, telling updated, deleted, missing and unchanged fields apart: catches a TTL of 0 not seen as deleting")
    func fieldTTLs() async throws {
        let (hash, _) = hash([
            "HEXPIRE h 60 FIELDS 2 a b": RedisKeysFixtures.integers(1, -2), "EXISTS h": .integer(1),
            "HEXPIRE h 0 FIELDS 1 a": RedisKeysFixtures.integers(2),
            "HPEXPIRE h 1500 FIELDS 1 a": RedisKeysFixtures.integers(1),
            "HPERSIST h FIELDS 2 a c": RedisKeysFixtures.integers(1, -1),
        ])
        let set = try await hash.setTTL(seconds: 60, of: [Data("a".utf8), Data("b".utf8)])
        #expect(set == RedisHashTTLUpdate(updated: [Data("a".utf8)], missing: [Data("b".utf8)]))
        #expect(try await hash.setTTL(seconds: 0, of: [Data("a".utf8)]).deleted == [Data("a".utf8)])
        #expect(try await hash.setTTL(milliseconds: 1_500, of: [Data("a".utf8)]).updated == [Data("a".utf8)])
        let removed = try await hash.removeTTL(of: [Data("a".utf8), Data("c".utf8)])
        #expect(removed == RedisHashTTLUpdate(updated: [Data("a".utf8)], unchanged: [Data("c".utf8)]))
        let (last, _) = self.hash(["HEXPIRE h 0 FIELDS 1 a": RedisKeysFixtures.integers(2), "EXISTS h": .integer(0)])
        #expect(try await last.setTTL(seconds: 0, of: [Data("a".utf8)]).keyDeleted)
        await #expect(throws: RedisKeyError.self) { try await hash.setTTL(seconds: -5, of: [Data("a".utf8)]) }
    }

    @Test("Writes on a read-only connection are refused before anything is sent: catches field edits on a read-only connection")
    func readOnly() async throws {
        let (hash, session) = hash([:], profile: RedisKeysFixtures.readOnlyProfile)
        await #expect(throws: DatabaseError.readOnly) { try await hash.setValue(Data(), of: Data("f".utf8)) }
        await #expect(throws: DatabaseError.readOnly) { try await hash.set([RedisHashField(field: Data("f".utf8), value: Data())]) }
        await #expect(throws: DatabaseError.readOnly) { try await hash.delete([Data("f".utf8)]) }
        await #expect(throws: DatabaseError.readOnly) { try await hash.removeTTL(of: [Data("f".utf8)]) }
        #expect(session.sent.isEmpty)
    }
}
