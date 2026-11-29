import Foundation
import Testing
@testable import PuggleDBKit

/// The key browser’s data layer against a real Redis 8 (`PUGGLEDB_LIVE_REDIS_URI`), in a logical database of its own:
/// scanning, metadata, key operations, the five core types, new keys and bulk delete.
@Suite("Live: Redis keys", .enabled(if: RedisLive.isAvailable), .timeLimit(.minutes(3)))
struct RedisKeysLiveTests {
    private func fill(_ session: any RedisSession, _ database: Int, _ commands: [[RedisArgument]]) async throws {
        var start = 0
        while start < commands.count {
            let batch = commands[start..<min(start + 5_000, commands.count)].map { RedisCommand(arguments: $0.map(\.data)) }
            let replies = try await session.pipeline(batch, database: database)
            if let error = replies.compactMap(\.error).first { throw error }
            start += 5_000
        }
    }

    @Test("Pages, type filters, exact and binary names, and scanning to the end find what’s there")
    func scanning() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            var commands: [[RedisArgument]] = (0..<1_200).map { ["SET", RedisArgument("scan:\($0)"), "v"] }
            commands += (0..<30).map { ["HSET", RedisArgument("scan:h:\($0)"), "f", "v"] }
            commands.append(["SET", RedisArgument(Data([0xFF, 0x01])), "binary"])
            try await fill(session, database, commands)
            let scanner = RedisKeyScanner(session: session, database: database)

            let first = try await scanner.firstPage(.all, size: RedisKeyScanner.listPageSize)
            #expect(first.keys.count >= 500)
            #expect(first.state.total == 1_231)

            let hashes = RedisKeysRecorder<RedisKey>()
            let typed = try await scanner.scanToEnd(after: RedisScanState(filter: RedisKeyFilter(type: .hash)), size: 500) { page in
                #expect(page.type == .hash)
                for key in page.keys { hashes.append(key) }
            }
            #expect(typed.isFinished)
            #expect(Set(hashes.values) == Set((0..<30).map { RedisKey("scan:h:\($0)") }))

            let exact = try await scanner.firstPage(RedisKeyFilter(pattern: "scan:h:3"), size: 500)
            #expect(exact.keys == [RedisKey("scan:h:3")] && exact.type == .hash && exact.isExactLookup)
            let binary = try await scanner.firstPage(RedisKeyFilter(pattern: RedisPattern(text: #"\xff\x01"#)), size: 500)
            #expect(binary.keys == [RedisKey(Data([0xFF, 0x01]))])

            let all = RedisKeysRecorder<RedisKey>()
            _ = try await scanner.scanToEnd(after: RedisScanState(filter: RedisKeyFilter(pattern: "scan:*")), size: 500) { page in
                for key in page.keys { all.append(key) }
            }
            #expect(Set(all.values).count == 1_230)
            #expect(try await scanner.totalKeys() == 1_231)
        }
    }

    @Test("Metadata reads each type’s length and memory, module types included")
    func metadata() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            try await RedisKeysLive.run([
                "SET s hello", "EXPIRE s 100", "HSET h a 1 b 2", "RPUSH l a b c", "SADD set a b", "ZADD z 1 a", "XADD st * f v",
                #"JSON.SET doc $ "{\"a\":1,\"b\":2}""#, "TS.CREATE ts", "TS.ADD ts 1 1", "VADD vs VALUES 2 1 2 e1", "BF.ADD bf x",
            ], session: session, database: database)
            let names = ["s", "h", "l", "set", "z", "st", "doc", "ts", "vs", "bf", "missing"]
            let infos = try await RedisKeyOperations(session: session, database: database).info(for: names.map { RedisKey($0) }, memoryUsage: true)
            #expect(infos.map(\.type) == [.string, .hash, .list, .set, .sortedSet, .stream, .json, .timeSeries, .vectorSet, .bloomFilter, RedisKeyType.none])
            #expect(infos.map(\.length) == [5, 2, 3, 2, 1, 1, 2, 1, 1, nil, nil])
            #expect(infos[0].ttl?.seconds.map { $0 > 90 && $0 <= 100 } == true)
            #expect(infos[1].ttl == .persistent)
            #expect(infos.dropLast().allSatisfy { ($0.memoryUsage.bytes ?? 0) > 0 })
        }
    }

    @Test("Rename, TTLs, delete and copy change keys as asked and refuse what they should")
    func operations() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            try await RedisKeysLive.run(["SET a 1", "SET b 2", "EXPIRE a 500"], session: session, database: database)
            let operations = RedisKeyOperations(session: session, database: database)
            await #expect(throws: RedisKeyError.nameInUse(RedisKey("b"))) { try await operations.rename(RedisKey("a"), to: RedisKey("b")) }
            try await operations.rename(RedisKey("a"), to: RedisKey("c"))
            #expect(try await operations.info(for: RedisKey("c")).ttl?.seconds.map { $0 > 400 } == true)
            await #expect(throws: RedisKeyError.keyNotFound(RedisKey("a"))) { try await operations.rename(RedisKey("a"), to: RedisKey("d")) }
            #expect(try await operations.setTTL(RedisKey("b"), seconds: 60).seconds == 60)
            try await operations.removeTTL(RedisKey("b"))
            #expect(try await operations.info(for: RedisKey("b")).ttl == .persistent)
            try await operations.copy(RedisKey("c"), to: RedisKey("copy"))
            #expect(try await operations.info(for: RedisKey("copy")).ttl?.seconds.map { $0 > 400 } == true)
            await #expect(throws: RedisKeyError.nameInUse(RedisKey("b"))) { try await operations.copy(RedisKey("c"), to: RedisKey("b")) }
            let deletion = try await operations.delete(["b", "c", "nope"].map { RedisKey($0) })
            #expect(deletion.deleted == [RedisKey("b"), RedisKey("c")])
            #expect(deletion.missing == [RedisKey("nope")])
            #expect(try await operations.existing(["b", "copy"].map { RedisKey($0) }) == [RedisKey("copy")])
            #expect(try await operations.setTTL(RedisKey("copy"), seconds: 0) == .missing)
        }
    }

    @Test("A string previews its start, loads whole, reads in chunks and keeps its TTL when set")
    func strings() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            let value = Data((0..<12_000).map { UInt8($0 % 251) })
            try await RedisKeysLive.send(["SET", "big", RedisArgument(value), "EX", "300"], session: session, database: database)
            let string = RedisStringKey(session: session, database: database, key: RedisKey("big"))
            let preview = try await string.preview()
            #expect(preview.bytes == value.prefix(5_000))
            #expect(preview.length == 12_000)
            #expect(try await string.value() == value)
            let chunks = RedisKeysRecorder<Data>()
            #expect(try await string.read(chunkLength: 4_096) { chunks.append($0) } == 12_000)
            #expect(chunks.values.reduce(Data(), +) == value)
            try await string.set(Data("small".utf8))
            #expect(try await string.value() == Data("small".utf8))
            #expect(try await RedisKeyOperations(session: session, database: database).info(for: RedisKey("big")).ttl?.seconds.map { $0 > 200 } == true)
            try await RedisKeysLive.run(["HSET h f v"], session: session, database: database)
            await #expect(throws: RedisKeyError.typeChanged(RedisKey("h"), expected: .string, actual: .hash)) {
                try await RedisStringKey(session: session, database: database, key: RedisKey("h")).set(Data())
            }
            await #expect(throws: RedisKeyError.keyNotFound(RedisKey("gone"))) {
                try await RedisStringKey(session: session, database: database, key: RedisKey("gone")).set(Data())
            }
        }
    }

    @Test("A hash pages through its fields, keeps a field’s TTL when its value changes, and goes with its last field")
    func hashes() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            try await fill(session, database, (0..<1_100).map { ["HSET", "h", RedisArgument("f\($0)"), RedisArgument("v\($0)")] })
            let hash = RedisHashKey(session: session, database: database, key: RedisKey("h"))
            var seen = Set<Data>()
            var cursor: String?
            repeat {
                let page = try await hash.fields(after: cursor, includeTTL: false)
                #expect(page.length == 1_100)
                seen.formUnion(page.fields.map(\.field))
                cursor = page.nextCursor
            } while cursor != nil
            #expect(seen.count == 1_100)
            #expect(try await hash.fields(matching: "f7").fields.first?.value == Data("v7".utf8))

            let update = try await hash.setTTL(seconds: 600, of: [Data("f1".utf8), Data("nope".utf8)])
            #expect(update.updated == [Data("f1".utf8)] && update.missing == [Data("nope".utf8)])
            try await hash.setValue(Data("changed".utf8), of: Data("f1".utf8))
            let field = try await hash.fields(matching: "f1").fields.first
            #expect(field?.value == Data("changed".utf8))
            #expect(field?.ttl?.seconds.map { $0 > 500 } == true)
            #expect(try await hash.removeTTL(of: [Data("f1".utf8)]).updated == [Data("f1".utf8)])

            try await RedisKeysLive.run(["HSET small a 1 b 2"], session: session, database: database)
            let small = RedisHashKey(session: session, database: database, key: RedisKey("small"))
            #expect(try await small.set([RedisHashField(field: Data("c".utf8), value: Data("3".utf8), ttl: .expires(milliseconds: 60_000))]) == 1)
            #expect(try await small.delete([Data("a".utf8)]) == RedisKeyElementRemoval(removed: 1, keyDeleted: false))
            #expect(try await small.delete([Data("b".utf8), Data("c".utf8)]) == RedisKeyElementRemoval(removed: 2, keyDeleted: true))
            await #expect(throws: RedisKeyError.keyNotFound(RedisKey("small"))) { try await small.length() }
        }
    }

    @Test("A list pushes in order, pages, sets, pops several and removes by value")
    func lists() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            try await RedisKeysLive.run(["RPUSH l x"], session: session, database: database)
            let list = RedisListKey(session: session, database: database, key: RedisKey("l"))
            #expect(try await list.push(["a", "b", "c"].map { Data($0.utf8) }, to: .head) == 4)
            #expect(try await list.push(["d", "e"].map { Data($0.utf8) }, to: .tail) == 6)
            #expect(try await list.elements().elements.map { String(decoding: $0.value, as: UTF8.self) } == ["a", "b", "c", "x", "d", "e"])
            #expect(try await list.element(at: -1) == RedisListElement(index: 5, value: Data("e".utf8)))
            try await list.set(Data("X".utf8), at: 3)
            await #expect(throws: RedisKeyError.indexOutOfRange(RedisKey("l"), index: 40)) { try await list.set(Data(), at: 40) }
            #expect(try await list.pop(2, from: .head).elements == [Data("a".utf8), Data("b".utf8)])
            #expect(try await list.remove(Data("X".utf8)).removed == 1)
            #expect(try await list.pop(10, from: .tail) == RedisListPop(elements: ["e", "d", "c"].map { Data($0.utf8) }, keyDeleted: true))
            await #expect(throws: RedisKeyError.keyNotFound(RedisKey("l"))) { try await list.push([Data()], to: .tail) }
        }
    }

    @Test("A set pages through its members, finds exact ones, and goes with its last member")
    func sets() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            try await fill(session, database, (0..<1_000).map { ["SADD", "s", RedisArgument("m\($0)")] })
            let set = RedisSetKey(session: session, database: database, key: RedisKey("s"))
            var seen = Set<Data>()
            var cursor: String?
            repeat {
                let page = try await set.members(after: cursor)
                seen.formUnion(page.members)
                cursor = page.nextCursor
            } while cursor != nil
            #expect(seen.count == 1_000)
            #expect(try await set.members(matching: "m42").members == [Data("m42".utf8)])
            #expect(try await set.add([Data("m1".utf8), Data("new".utf8)]) == 1)
            try await RedisKeysLive.run(["SADD tiny a"], session: session, database: database)
            let tiny = RedisSetKey(session: session, database: database, key: RedisKey("tiny"))
            #expect(try await tiny.remove([Data("a".utf8)]).keyDeleted)
        }
    }

    @Test("A sorted set keeps the server’s score text, pages both ways, and edits scores without bringing members back")
    func sortedSets() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            try await RedisKeysLive.run(["ZADD z 0.1 a 1.50 b 1e20 c inf d"], session: session, database: database)
            let set = RedisSortedSetKey(session: session, database: database, key: RedisKey("z"))
            let ascending = try await set.members()
            #expect(ascending.members.map(\.scoreText) == ["0.1", "1.5", "1e+20", "inf"])
            #expect(try await set.members(descending: true).members.map(\.member) == ["d", "c", "b", "a"].map { Data($0.utf8) })
            #expect(try await set.search(matching: "b").members.first?.scoreText == "1.5")
            let addition = try await set.add([RedisSortedSetMember(member: Data("a".utf8), score: 9), RedisSortedSetMember(member: Data("e".utf8), score: 2)])
            #expect(addition == RedisSortedSetAddition(added: [Data("e".utf8)], existing: [Data("a".utf8)]))
            #expect(try await set.search(matching: "a").members.first?.scoreText == "0.1")
            #expect(try await set.setScore("2.25", of: Data("a".utf8)).scoreText == "2.25")
            #expect(try await set.increment(Data("a".utf8), by: 0.75).scoreText == "3")
            _ = try await set.remove([Data("e".utf8)])
            await #expect(throws: RedisKeyError.memberNotFound(RedisKey("z"), member: Data("e".utf8))) { try await set.setScore("1", of: Data("e".utf8)) }
            #expect(try await set.search(matching: "e").members.isEmpty)
        }
    }

    @Test("New keys of each type are made with their TTLs, and a name in use is refused")
    func newKeys() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            let keys = [
                RedisNewKey(name: RedisKey("n:string"), value: .string(Data("v".utf8)), ttlSeconds: 100),
                RedisNewKey(name: RedisKey("n:hash"), value: .hash([RedisHashField(field: Data("f".utf8), value: Data("v".utf8),
                                                                                   ttl: .expires(milliseconds: 50_000))]), ttlSeconds: 100),
                RedisNewKey(name: RedisKey("n:list"), value: .list([Data("a".utf8), Data("b".utf8)]), ttlSeconds: 100),
                RedisNewKey(name: RedisKey("n:set"), value: .set([Data("a".utf8)]), ttlSeconds: 100),
                RedisNewKey(name: RedisKey("n:zset"), value: .sortedSet([RedisSortedSetMember(member: Data("a".utf8), score: 1)]), ttlSeconds: 100),
            ]
            for key in keys { try await key.create(session: session, database: database) }
            let infos = try await RedisKeyOperations(session: session, database: database).info(for: keys.map(\.name))
            #expect(infos.map(\.type) == [.string, .hash, .list, .set, .sortedSet])
            #expect(infos.allSatisfy { $0.ttl?.seconds.map { $0 > 90 } == true })
            #expect(try await RedisHashKey(session: session, database: database, key: RedisKey("n:hash")).fields().fields.first?.ttl?.seconds
                .map { $0 > 40 } == true)
            #expect(try await RedisListKey(session: session, database: database, key: RedisKey("n:list")).elements().elements.map(\.value)
                == [Data("a".utf8), Data("b".utf8)])
            await #expect(throws: RedisKeyError.nameInUse(RedisKey("n:set"))) {
                try await RedisNewKey(name: RedisKey("n:set"), value: .set([Data("b".utf8)])).create(session: session, database: database)
            }
        }
    }

    @Test("Bulk delete counts, then deletes, every matching key and nothing else")
    func bulkDelete() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            var commands: [[RedisArgument]] = (0..<25_000).map { ["SET", RedisArgument("bulk:\($0)"), "v"] }
            commands += (0..<100).map { ["SET", RedisArgument("keep:\($0)"), "v"] }
            commands += (0..<50).map { ["HSET", RedisArgument("bulk:h:\($0)"), "f", "v"] }
            try await fill(session, database, commands)
            let typed = try await RedisBulkDelete(filter: RedisKeyFilter(pattern: "bulk:*", type: .hash)).run(session: session, database: database)
            #expect(typed.deleted == 50)
            let bulk = RedisBulkDelete(filter: RedisKeyFilter(pattern: "bulk:*"))
            let preview = try await bulk.preview(session: session, database: database)
            #expect(preview.matched == 25_000 && preview.isComplete)
            let progress = RedisKeysRecorder<RedisBulkDeleteProgress>()
            let summary = try await bulk.run(session: session, database: database) { progress.append($0) }
            #expect(summary.outcome == .completed)
            #expect(summary.deleted == 25_000)
            #expect(summary.failed == 0)
            #expect(progress.values.last?.fraction == 1)
            #expect(try await RedisKeyScanner(session: session, database: database).totalKeys() == 100)
        }
    }

    @Test("A read-only connection refuses every write before sending it")
    func readOnly() async throws {
        guard let uri = RedisLive.uri else { return }
        try await RedisLive.withScratchDatabase { writable, database in
            try await RedisKeysLive.run(["SET k v"], session: writable, database: database)
            let session = try await RedisKeysLive.session(uri: uri, database: database) { $0.isReadOnly = true }
            await #expect(throws: DatabaseError.readOnly) { try await RedisKeyOperations(session: session, database: database).delete([RedisKey("k")]) }
            await #expect(throws: DatabaseError.readOnly) { try await RedisStringKey(session: session, database: database, key: RedisKey("k")).set(Data()) }
            await #expect(throws: DatabaseError.readOnly) { try await RedisBulkDelete(filter: .all).run(session: session, database: database) }
            #expect(try await RedisStringKey(session: session, database: database, key: RedisKey("k")).value() == Data("v".utf8))
            await session.disconnect()
        }
    }
}
