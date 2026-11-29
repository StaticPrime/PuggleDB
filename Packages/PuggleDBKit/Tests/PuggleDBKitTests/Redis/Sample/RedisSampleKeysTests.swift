import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redis sample server: keys", .timeLimit(.minutes(1)))
struct RedisSampleKeysTests {
    private typealias T = RedisSampleTest

    @Test("DEL, UNLINK, EXISTS, TYPE and TOUCH count and name keys as Redis does: catches miscounted repeats and wrong type names")
    func basics() {
        let server = T.server()
        T.expect(server, [
            ("SET a 1", .ok),
            ("SET b 2", .ok),
            ("DEL a b c", .integer(2)),
            ("DEL", T.error("ERR wrong number of arguments for 'del' command")),
            ("UNLINK x", .integer(0)),
            ("SET a 1", .ok),
            ("EXISTS a a b", .integer(2)),
            ("TYPE a", .simple("string")),
            ("TYPE nope", .simple("none")),
            ("HSET h f v", .integer(1)),
            ("TYPE h", .simple("hash")),
            ("TOUCH a h nope", .integer(2)),
            ("FOO a b", T.error("ERR unknown command 'FOO', with args beginning with: 'a' 'b' ")),
        ])
    }

    @Test("RENAME, RENAMENX and COPY follow Redis's rules and errors: catches renaming onto itself, lost TTLs and copies that share state")
    func renameAndCopy() {
        let server = T.server()
        T.expect(server, [
            ("RENAME nope x", T.error("ERR no such key")),
            ("SET a 1", .ok),
            ("RENAME a a", .ok),
            ("EXPIRE a 100", .integer(1)),
            ("RENAME a b", .ok),
            ("TTL b", .integer(100)),
            ("EXISTS a", .integer(0)),
            ("RENAMENX b b", .integer(0)),
            ("SET c 3", .ok),
            ("RENAMENX b c", .integer(0)),
            ("COPY b d", .integer(1)),
            ("COPY b d", .integer(0)),
            ("COPY b d REPLACE", .integer(1)),
            ("COPY b d DB 1", .integer(1)),
            ("COPY b d DB 16", T.error("ERR DB index is out of range")),
            ("COPY b d DB x", T.error("ERR value is not an integer or out of range")),
            ("COPY b d FOO", T.error("ERR syntax error")),
            ("COPY b b", T.error("ERR source and destination objects are the same")),
            ("RPUSH list a b", .integer(2)),
            ("COPY list list2", .integer(1)),
            ("RPUSH list2 c", .integer(3)),
            ("LLEN list", .integer(2)),
        ])
    }

    @Test("EXPIRE and its options set, keep or refuse expiries exactly as Redis does: catches GT treating no TTL as zero and missing NX/XX conflicts")
    func expire() {
        let server = T.server()
        T.expect(server, [
            ("SET b 2", .ok),
            ("EXPIRE b 100", .integer(1)),
            ("TTL b", .integer(100)),
            ("PTTL b", .integer(100_000)),
            ("EXPIRE b 100 NX", .integer(0)),
            ("EXPIRE b 200 XX", .integer(1)),
            ("EXPIRE b 50 GT", .integer(0)),
            ("EXPIRE b 50 LT", .integer(1)),
            ("EXPIRE b 50 NX XX", T.error("ERR NX and XX, GT or LT options at the same time are not compatible")),
            ("EXPIRE b 50 GT LT", T.error("ERR GT and LT options at the same time are not compatible")),
            ("EXPIRE b 50 FOO", T.error("ERR Unsupported option FOO")),
            ("EXPIRE b abc", T.error("ERR value is not an integer or out of range")),
            ("EXPIRE b 9223372036854775807", T.error("ERR invalid expire time in 'expire' command")),
            ("PEXPIRE b 9223372036854775807", T.error("ERR invalid expire time in 'pexpire' command")),
            ("EXPIRE nope 10", .integer(0)),
            ("PERSIST b", .integer(1)),
            ("PERSIST b", .integer(0)),
            ("TTL b", .integer(-1)),
            ("TTL nope", .integer(-2)),
            ("EXPIRE b 10 GT", .integer(0)),
            ("EXPIRE b 10 LT", .integer(1)),
            ("SET e 1", .ok),
            ("EXPIRE e -1", .integer(1)),
            ("EXISTS e", .integer(0)),
            ("SET f 1", .ok),
            ("PEXPIREAT f 99999999999999", .integer(1)),
            ("EXPIRETIME f", .integer(100_000_000_000)),
            ("PEXPIRETIME f", .integer(99_999_999_999_999)),
            ("EXPIRETIME nope", .integer(-2)),
            ("SET g 1", .ok),
            ("EXPIRETIME g", .integer(-1)),
        ])
    }

    @Test("Keys expire when their time comes, lazily on access and in the sweep: catches DBSIZE counting expired keys and TTLs that never run down")
    func expiryWithClock() {
        let server = T.server()
        server.line("SET short x EX 5")
        server.line("SET long x EX 50")
        server.line("SET forever x")
        server.clock.advance(seconds: 2)
        #expect(server.line("TTL short") == .integer(3))
        #expect(server.line("PTTL long") == .integer(48_000))
        server.clock.advance(seconds: 4)
        #expect(server.line("DBSIZE") == .integer(2))
        #expect(server.line("GET short") == .null)
        #expect(server.line("EXISTS long") == .integer(1))
        server.clock.advance(seconds: 100)
        server.sweepExpiredKeys()
        #expect(server.keyCounts == [0: 1])
        #expect(server.line("INFO keyspace").string?.contains("db0:keys=1,expires=0") == true)
    }

    @Test("SCAN returns every key exactly once across pages, in a stable order, with MATCH, COUNT and TYPE: catches skipped or repeated keys and a cursor that never ends")
    func scan() {
        let server = T.server()
        for index in 0..<500 { server.line("SET key:\(index) v") }
        for index in 0..<20 { server.line("HSET hash:\(index) f v") }
        var cursor = "0"
        var seen: [String] = []
        var calls = 0
        repeat {
            let reply = server.line("SCAN \(cursor) COUNT 37")
            guard let parts = reply.elements, parts.count == 2 else {
                Issue.record("Unexpected reply \(reply)")
                return
            }
            cursor = parts[0].string ?? "0"
            seen += parts[1].texts
            calls += 1
        } while cursor != "0" && calls < 1000
        #expect(seen.count == 520)
        #expect(Set(seen).count == 520)
        #expect(calls > 10)
        // The same walk gives the same order.
        let first = server.line("SCAN 0 COUNT 600").elements?[1].texts ?? []
        #expect(first == server.line("SCAN 0 COUNT 600").elements?[1].texts)
        #expect(first.sorted() == seen.sorted())
        let hashes = server.line("SCAN 0 COUNT 1000 TYPE hash").elements?[1].texts ?? []
        #expect(Set(hashes) == Set((0..<20).map { "hash:\($0)" }))
        let matched = server.line("SCAN 0 COUNT 1000 MATCH key:1?").elements?[1].texts ?? []
        #expect(Set(matched) == Set((10..<20).map { "key:\($0)" }))
        T.expect(server, [
            ("SCAN abc", T.error("ERR invalid cursor")),
            ("SCAN -1", T.error("ERR invalid cursor")),
            ("SCAN 18446744073709551616", T.error("ERR invalid cursor")),
            ("SCAN 0 COUNT 0", T.error("ERR syntax error")),
            ("SCAN 0 COUNT abc", T.error("ERR value is not an integer or out of range")),
            ("SCAN 0 MATCH", T.error("ERR syntax error")),
            ("SCAN 0 FOO bar", T.error("ERR syntax error")),
        ])
        #expect(server.line("SCAN 0 TYPE nonsense COUNT 1000") == .array([.bulk("0"), .array([])]))
    }

    @Test("Keys added while a SCAN runs never break it: every key there from start to end is returned: catches cursors tied to positions that shift")
    func scanWhileChanging() {
        let server = T.server()
        for index in 0..<300 { server.line("SET stable:\(index) v") }
        var cursor = "0"
        var seen: Set<String> = []
        var step = 0
        repeat {
            let parts = server.line("SCAN \(cursor) COUNT 20").elements ?? []
            cursor = parts.first?.string ?? "0"
            seen.formUnion((parts.last?.texts ?? []).filter { $0.hasPrefix("stable:") })
            server.line("SET added:\(step) v")
            server.line("DEL added:\(max(0, step - 3))")
            step += 1
        } while cursor != "0" && step < 1000
        #expect(seen.count == 300)
    }

    @Test("KEYS, DBSIZE, RANDOMKEY, FLUSHDB and FLUSHALL answer like Redis, per database: catches FLUSHDB clearing other databases")
    func listingAndFlushing() {
        let server = T.server()
        T.expect(server, [
            ("KEYS *", .array([])),
            ("RANDOMKEY", .null),
            ("MSET user:1 a user:2 b order:1 c", .ok),
            ("DBSIZE", .integer(3)),
            ("DBSIZE x", T.error("ERR wrong number of arguments for 'dbsize' command")),
            ("FLUSHDB FOO", T.error("ERR syntax error")),
            ("COPY order:1 order:1 DB 2", .integer(1)),
        ])
        #expect(Set(server.line("KEYS user:*").texts) == ["user:1", "user:2"])
        #expect(["user:1", "user:2", "order:1"].contains(server.line("RANDOMKEY").string ?? ""))
        #expect(server.line("FLUSHDB ASYNC") == .ok)
        #expect(server.keyCounts == [2: 1])
        #expect(server.line("FLUSHALL SYNC") == .ok)
        #expect(server.keyCounts.isEmpty)
    }

    @Test("MEMORY USAGE and OBJECT report plausible sizes, encodings and errors: catches missing keys answering 0 and wrong encodings")
    func memoryAndObject() throws {
        let server = T.server()
        server.line("SET a 1")
        server.line("SET emb \"short string\"")
        server.line("SET big \"this is a string longer than forty-four characters for sure yes\"")
        T.expect(server, [
            ("OBJECT ENCODING a", .bulk("int")),
            ("OBJECT ENCODING emb", .bulk("embstr")),
            ("OBJECT ENCODING big", .bulk("raw")),
            ("OBJECT ENCODING nope", .null),
            ("MEMORY USAGE nope", .null),
            ("MEMORY USAGE a SAMPLES x", T.error("ERR value is not an integer or out of range")),
            ("MEMORY USAGE a FOO", T.error("ERR syntax error")),
            ("MEMORY", T.error("ERR wrong number of arguments for 'memory' command")),
            ("MEMORY FOO", T.error("ERR unknown subcommand 'FOO'. Try MEMORY HELP.")),
            ("OBJECT FOO a", T.error("ERR unknown subcommand 'FOO'. Try OBJECT HELP.")),
            ("OBJECT FREQ a", T.error("ERR An LFU maxmemory policy is not selected, access frequency not tracked. Please note that when switching between policies at runtime LRU and LFU data will take some time to adjust.")),
            ("OBJECT IDLETIME a", .integer(0)),
            ("OBJECT REFCOUNT a", .integer(1)),
        ])
        let small = try #require(server.line("MEMORY USAGE a").int)
        let large = try #require(server.line("MEMORY USAGE big SAMPLES 0").int)
        #expect(small > 0 && small < 64)
        #expect(large > small)
        server.clock.advance(seconds: 30)
        #expect(server.line("OBJECT IDLETIME emb") == .integer(30))
        server.line("CONFIG SET maxmemory-policy allkeys-lfu")
        #expect(server.line("OBJECT FREQ a").int != nil)
        // Collections change encoding at Redis's thresholds.
        server.line("RPUSH list a b c")
        server.line("SADD ints 1 2 3")
        server.line("SADD words apple banana")
        server.line("ZADD scores 1 a")
        server.line("HSET hash f v")
        server.line("XADD stream 1-1 f v")
        server.line("JSON.SET doc $ '{\"a\":1}'")
        #expect(server.line("OBJECT ENCODING list") == .bulk("listpack"))
        #expect(server.line("OBJECT ENCODING ints") == .bulk("intset"))
        #expect(server.line("OBJECT ENCODING words") == .bulk("listpack"))
        #expect(server.line("OBJECT ENCODING scores") == .bulk("listpack"))
        #expect(server.line("OBJECT ENCODING hash") == .bulk("listpack"))
        #expect(server.line("OBJECT ENCODING stream") == .bulk("stream"))
        #expect(server.line("TYPE doc") == .simple("ReJSON-RL"))
        server.line("SADD ints " + (4...600).map(String.init).joined(separator: " "))
        #expect(server.line("OBJECT ENCODING ints") == .bulk("hashtable"))
        server.line("ZADD scores " + (1...200).map { "\($0) m\($0)" }.joined(separator: " "))
        #expect(server.line("OBJECT ENCODING scores") == .bulk("skiplist"))
        server.line("HSET hash " + (1...200).map { "f\($0) v" }.joined(separator: " "))
        #expect(server.line("OBJECT ENCODING hash") == .bulk("hashtable"))
        server.line("RPUSH list " + (1...1000).map { "element\($0)" }.joined(separator: " "))
        #expect(server.line("OBJECT ENCODING list") == .bulk("quicklist"))
    }
}
