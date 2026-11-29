import Foundation
import Testing
@testable import PuggleDBKit

/// String keys: the 5,000-byte preview, loading all, reading in chunks, and setting a value that keeps its time to live.
@Suite("Redis string keys", .timeLimit(.minutes(1)))
struct RedisStringKeyTests {
    private func string(_ replies: [String: RedisValue], server: RedisServerInfo = .scripted(),
                        profile: RedisProfile = RedisProfile()) -> (RedisStringKey, ScriptedRedisSession) {
        let session = RedisKeysFixtures.session(replies, server: server, profile: profile)
        return (RedisStringKey(session: session, database: 0, key: RedisKey("k")), session)
    }

    @Test("A preview is the first 5,000 bytes and the whole length, in one pipeline: catches a 100 MB value loaded to show a row")
    func preview() async throws {
        let start = Data(repeating: 0x61, count: 5_000)
        let (key, session) = string(["TYPE k": .simple("string"), "GETRANGE k 0 4999": .bulk(start), "STRLEN k": .integer(12_000)])
        let value = try await key.preview()
        #expect(value.bytes == start)
        #expect(value.length == 12_000)
        #expect(!value.isComplete)
        #expect(session.sentLines == ["TYPE k", "GETRANGE k 0 4999", "STRLEN k"])
        let (small, _) = string(["TYPE k": .simple("string"), "GETRANGE k 0 4999": .bulk("hi"), "STRLEN k": .integer(2)])
        #expect(try await small.preview().isComplete)
        let (empty, _) = string(["TYPE k": .simple("string"), "GETRANGE k 0 4999": .bulk(""), "STRLEN k": .integer(0)])
        let nothing = try await empty.preview()
        #expect(nothing.isComplete && nothing.bytes.isEmpty)
    }

    @Test("A missing key and a key of another type are told apart: catches an empty string shown for a deleted key")
    func missingAndChanged() async throws {
        let (missing, _) = string(["TYPE k": .simple("none"), "GETRANGE k 0 4999": .bulk(""), "STRLEN k": .integer(0)])
        await #expect(throws: RedisKeyError.keyNotFound(RedisKey("k"))) { try await missing.preview() }
        let (changed, _) = string(["TYPE k": .simple("hash"), "GETRANGE k 0 4999": RedisKeysFixtures.wrongType, "STRLEN k": RedisKeysFixtures.wrongType])
        await #expect(throws: RedisKeyError.typeChanged(RedisKey("k"), expected: .string, actual: .hash)) { try await changed.preview() }
        let (gone, _) = string(["GET k": .null])
        await #expect(throws: RedisKeyError.keyNotFound(RedisKey("k"))) { try await gone.value() }
        let (list, _) = string(["GET k": RedisKeysFixtures.wrongType, "TYPE k": .simple("list")])
        await #expect(throws: RedisKeyError.typeChanged(RedisKey("k"), expected: .string, actual: .list)) { try await list.value() }
        let (whole, _) = string(["GET k": .bulk("everything")])
        #expect(try await whole.value() == Data("everything".utf8))
    }

    @Test("Reading in chunks hands each GETRANGE to the caller and stops when the value gets shorter: catches a save that holds the whole value or never ends")
    func chunks() async throws {
        let (key, session) = string([
            "TYPE k": .simple("string"), "STRLEN k": .integer(25),
            "GETRANGE k 0 9": .bulk("0123456789"), "GETRANGE k 10 19": .bulk("abcdefghij"), "GETRANGE k 20 24": .bulk("ABCDE"),
        ])
        let received = RedisKeysRecorder<Data>()
        let count = try await key.read(chunkLength: 10) { received.append($0) }
        #expect(count == 25)
        #expect(received.values.reduce(Data(), +) == Data("0123456789abcdefghijABCDE".utf8))
        #expect(session.sentLines.filter { $0.hasPrefix("GETRANGE") }.count == 3)

        let (shrinking, _) = string([
            "TYPE k": .simple("string"), "STRLEN k": .integer(25),
            "GETRANGE k 0 9": .bulk("0123456789"), "GETRANGE k 10 19": .bulk("abc"),
        ])
        #expect(try await shrinking.read(chunkLength: 10) { _ in } == 13)
    }

    @Test("Setting a value keeps its TTL with KEEPTTL on Redis 6 and later, and with PTTL and PEXPIRE before: catches an edit that makes an expiring key permanent")
    func settingKeepsTTL() async throws {
        let (modern, modernSession) = string(["TYPE k": .simple("string"), "SET k new XX KEEPTTL": .ok])
        try await modern.set(Data("new".utf8))
        #expect(modernSession.sentLines == ["TYPE k", "SET k new XX KEEPTTL"])

        let old = RedisServerInfo.scripted(version: RedisVersion(5, 0, 14))
        let (expiring, expiringSession) = string(["TYPE k": .simple("string"), "PTTL k": .integer(5_000), "SET k new XX": .ok, "PEXPIRE k 5000": .integer(1)],
                                                 server: old)
        try await expiring.set(Data("new".utf8))
        #expect(expiringSession.sentLines == ["TYPE k", "PTTL k", "SET k new XX", "PEXPIRE k 5000"])

        let (permanent, permanentSession) = string(["TYPE k": .simple("string"), "PTTL k": .integer(-1), "SET k new XX": .ok], server: old)
        try await permanent.set(Data("new".utf8))
        #expect(!permanentSession.sentLines.contains { $0.hasPrefix("PEXPIRE") })
    }

    @Test("Setting a value doesn’t bring back a deleted key or overwrite one of another type: catches SET replacing a hash someone made meanwhile")
    func settingRefusals() async throws {
        let (gone, _) = string(["TYPE k": .simple("string"), "SET k new XX KEEPTTL": .null])
        await #expect(throws: RedisKeyError.keyNotFound(RedisKey("k"))) { try await gone.set(Data("new".utf8)) }
        let (changed, session) = string(["TYPE k": .simple("hash")])
        await #expect(throws: RedisKeyError.typeChanged(RedisKey("k"), expected: .string, actual: .hash)) { try await changed.set(Data("new".utf8)) }
        #expect(!session.sentLines.contains { $0.hasPrefix("SET") })
        let (readOnly, readOnlySession) = string([:], profile: RedisKeysFixtures.readOnlyProfile)
        await #expect(throws: DatabaseError.readOnly) { try await readOnly.set(Data("new".utf8)) }
        #expect(readOnlySession.sent.isEmpty)
    }
}
