import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redis sample server: hashes, lists, sets and sorted sets", .timeLimit(.minutes(1)))
struct RedisSampleCollectionTests {
    private typealias T = RedisSampleTest

    // MARK: Hashes

    @Test("Hash commands set, read and count fields as Redis does, in insertion order while small: catches odd argument counts accepted and reordered fields")
    func hashes() {
        let server = T.server()
        T.expect(server, [
            ("HSET h", T.error("ERR wrong number of arguments for 'hset' command")),
            ("HSET h f v g", T.error("ERR wrong number of arguments for 'hset' command")),
            ("HSET h f v g w", .integer(2)),
            ("HSET h f v2 n 5", .integer(1)),
            ("HGET h f", .bulk("v2")),
            ("HGET h nope", .null),
            ("HMGET h f nope g", .array([.bulk("v2"), .null, .bulk("w")])),
            ("HDEL h g nope", .integer(1)),
            ("HLEN h", .integer(2)),
            ("HGETALL h", .strings("f", "v2", "n", "5")),
            ("HEXISTS h f", .integer(1)),
            ("HINCRBY h n 3", .integer(8)),
            ("HINCRBY h f 1", T.error("ERR hash value is not an integer")),
            ("HINCRBY h n 9223372036854775807", T.error("ERR increment or decrement would overflow")),
            ("HINCRBYFLOAT h n 1.5", .bulk("9.5")),
            ("HINCRBYFLOAT h f 1", T.error("ERR hash value is not a float")),
            ("HSETNX h f x", .integer(0)),
            ("HSETNX h z x", .integer(1)),
            ("HKEYS h", .strings("f", "n", "z")),
            ("HVALS h", .strings("v2", "9.5", "x")),
            ("HSTRLEN h f", .integer(2)),
            ("HSCAN h 0", .array([.bulk("0"), .strings("f", "v2", "n", "9.5", "z", "x")])),
            ("HSCAN h 0 MATCH n*", .array([.bulk("0"), .strings("n", "9.5")])),
            ("HSCAN h 0 NOVALUES", .array([.bulk("0"), .strings("f", "n", "z")])),
            ("HSCAN h abc", T.error("ERR invalid cursor")),
            ("HRANDFIELD nope", .null),
            ("HRANDFIELD nope 2", .array([])),
            ("HRANDFIELD h 0", .array([])),
            ("HRANDFIELD h 1 FOO", T.error("ERR syntax error")),
            ("HDEL h f n z", .integer(3)),
            ("EXISTS h", .integer(0)),
            ("HGETALL h", .array([])),
        ])
        #expect(server.line("HRANDFIELD nope2 -3") == .array([]))
    }

    @Test("Hash field expiry sets, reports and removes TTLs with Redis's codes and errors: catches HSET keeping a TTL and expired fields still read")
    func hashFieldExpiry() {
        let server = T.server()
        server.line("HSET h f v n 5")
        T.expect(server, [
            ("HEXPIRE h 100 FIELDS 1 f", T.integers(1)),
            ("HEXPIRE h 100 FIELDS 2 f nope", T.integers(1, -2)),
            ("HEXPIRE nope 100 FIELDS 1 f", T.integers(-2)),
            ("HEXPIRE h 100 FIELDS 0", T.error("ERR wrong number of arguments for 'hexpire' command")),
            ("HEXPIRE h 100 FIELDS 3 f n", T.error("ERR wrong number of arguments")),
            ("HEXPIRE h 100 FIELDS 1 f extra", T.error("ERR unknown argument: extra")),
            ("HEXPIRE h abc FIELDS 1 f", T.error("ERR value is not an integer or out of range")),
            ("HEXPIRE h -1 FIELDS 1 f", T.error("ERR invalid expire time, must be >= 0")),
            ("HEXPIRE h 100 NX FIELDS 1 f", T.integers(0)),
            ("HEXPIRE h 200 XX FIELDS 1 f", T.integers(1)),
            ("HEXPIRE h 50 GT FIELDS 1 f", T.integers(0)),
            ("HEXPIRE h 50 LT FIELDS 1 f", T.integers(1)),
            ("HEXPIRE h 100 FIELD 1 f", T.error("ERR unknown argument: FIELD")),
            ("HEXPIRE h 100 NX XX FIELDS 1 f", T.error("ERR Multiple condition flags specified")),
            ("HEXPIRE h 100 FIELDS abc f", T.error("ERR Parameter `numFields` should be greater than 0")),
            ("HTTL h FIELDS 3 f n nope", T.integers(50, -1, -2)),
            ("HPTTL h FIELDS 1 f", T.integers(50_000)),
            ("HTTL h FIELDS 2 f", T.error("ERR The `numfields` parameter must match the number of arguments")),
            ("HTTL h FIELDS 0 f", T.error("ERR Number of fields must be a positive integer")),
            ("HTTL h FOO 1 f", T.error("ERR Mandatory argument FIELDS is missing or not at the right position")),
            ("OBJECT ENCODING h", .bulk("listpackex")),
            ("HPERSIST h FIELDS 3 f n nope", T.integers(1, -1, -2)),
            ("HTTL h FIELDS 1 f", T.integers(-1)),
            ("HEXPIRE h 0 FIELDS 1 n", T.integers(2)),
            ("HGETALL h", .strings("f", "v")),
            ("HPEXPIRE h 100000 FIELDS 1 f", T.integers(1)),
            ("HEXPIRETIME h FIELDS 1 f", T.integers(Int(RedisSampleTest.start.timeIntervalSince1970) + 100)),
            ("HSET h f again", .integer(0)),
            ("HTTL h FIELDS 1 f", T.integers(-1)),
            ("SET s x", .ok),
            ("HTTL s FIELDS 1 f", T.error("WRONGTYPE Operation against a key holding the wrong kind of value")),
        ])
        server.line("HSET h soon x")
        server.line("HEXPIRE h 5 FIELDS 1 soon")
        #expect(server.line("INFO keyspace").string?.contains("subexpiry=1") == true)
        server.clock.advance(seconds: 6)
        #expect(server.line("HGET h soon") == .null)
        #expect(server.line("HLEN h") == .integer(1))
        server.line("HEXPIRE h 1 FIELDS 1 f")
        server.clock.advance(seconds: 2)
        #expect(server.line("EXISTS h") == .integer(0))
    }

    @Test("A large hash walks its fields with a cursor, every field once: catches HSCAN repeating or losing fields past the listpack size")
    func largeHashScan() {
        let server = T.server()
        server.line("HSET big " + (0..<500).map { "field\($0) value\($0)" }.joined(separator: " "))
        #expect(server.line("OBJECT ENCODING big") == .bulk("hashtable"))
        var cursor = "0"
        var fields: [String] = []
        var calls = 0
        repeat {
            let parts = server.line("HSCAN big \(cursor) COUNT 50").elements ?? []
            cursor = parts.first?.string ?? "0"
            let items = parts.last?.texts ?? []
            fields += stride(from: 0, to: items.count, by: 2).map { items[$0] }
            calls += 1
        } while cursor != "0" && calls < 100
        #expect(Set(fields).count == 500)
        #expect(fields.count == 500)
        #expect(calls > 5)
    }

    // MARK: Lists

    @Test("List commands push, pop, range, insert and remove as Redis does: catches LPOP with a count on a missing key answering an empty array")
    func lists() {
        let server = T.server()
        T.expect(server, [
            ("LPUSH l", T.error("ERR wrong number of arguments for 'lpush' command")),
            ("LPUSH l a b c", .integer(3)),
            ("RPUSH l x y", .integer(5)),
            ("LRANGE l 0 -1", .strings("c", "b", "a", "x", "y")),
            ("LRANGE l -100 100", .strings("c", "b", "a", "x", "y")),
            ("LRANGE l 3 1", .array([])),
            ("LRANGE l x 1", T.error("ERR value is not an integer or out of range")),
            ("LLEN l", .integer(5)),
            ("LINDEX l -1", .bulk("y")),
            ("LINDEX l 100", .null),
            ("LSET l 0 C", .ok),
            ("LSET l 100 z", T.error("ERR index out of range")),
            ("LSET nope 0 z", T.error("ERR no such key")),
            ("LPOP l", .bulk("C")),
            ("RPOP l", .bulk("y")),
            ("LPOP l 2", .strings("b", "a")),
            ("LPOP l 0", .array([])),
            ("LPOP l -1", T.error("ERR value is out of range, must be positive")),
            ("LPOP nope", .null),
            ("LPOP nope 2", .null),
            ("RPUSH l2 a b a c a", .integer(5)),
            ("LREM l2 2 a", .integer(2)),
            ("LRANGE l2 0 -1", .strings("b", "c", "a")),
            ("LREM l2 -1 a", .integer(1)),
            ("RPUSH l3 a b c", .integer(3)),
            ("LINSERT l3 BEFORE b X", .integer(4)),
            ("LINSERT l3 AFTER c Y", .integer(5)),
            ("LINSERT l3 AFTER nope Y", .integer(-1)),
            ("LINSERT l3 MIDDLE b Y", T.error("ERR syntax error")),
            ("LINSERT nope BEFORE a b", .integer(0)),
            ("LRANGE l3 0 -1", .strings("a", "X", "b", "c", "Y")),
            ("LPUSHX nope a", .integer(0)),
            ("RPUSHX l3 z", .integer(6)),
            ("LPOS l3 b", .integer(2)),
            ("LPOS l3 b RANK 0", T.error("ERR RANK can't be zero: use 1 to start from the first match, 2 from the second ... or use negative to start from the end of the list")),
            ("LMOVE l3 l4 LEFT RIGHT", .bulk("a")),
            ("RPOP l3 100", .strings("z", "Y", "c", "b", "X")),
            ("EXISTS l3", .integer(0)),
            ("LTRIM l2 0 0", .ok),
            ("LRANGE l2 0 -1", .strings("b")),
            ("BLPOP empty l2 0", .strings("l2", "b")),
            ("BLPOP empty 0", .null),
            ("SET s x", .ok),
            ("LPUSH s a", T.error("WRONGTYPE Operation against a key holding the wrong kind of value")),
        ])
    }

    // MARK: Sets

    @Test("Set commands keep an intset sorted and a listpack in insertion order, as Redis does: catches SMEMBERS order and SREM leaving empty sets")
    func sets() {
        let server = T.server()
        T.expect(server, [
            ("SADD s", T.error("ERR wrong number of arguments for 'sadd' command")),
            ("SADD s 3 1 2 1", .integer(3)),
            ("SMEMBERS s", .strings("1", "2", "3")),
            ("OBJECT ENCODING s", .bulk("intset")),
            ("SADD s banana apple", .integer(2)),
            ("SMEMBERS s", .strings("1", "2", "3", "banana", "apple")),
            ("OBJECT ENCODING s", .bulk("listpack")),
            ("SADD t banana apple cherry", .integer(3)),
            ("SREM t apple nope", .integer(1)),
            ("SMEMBERS t", .strings("banana", "cherry")),
            ("SCARD t", .integer(2)),
            ("SISMEMBER t banana", .integer(1)),
            ("SMISMEMBER t banana nope", T.integers(1, 0)),
            ("SSCAN t 0 COUNT 1", .array([.bulk("0"), .strings("banana", "cherry")])),
            ("SSCAN t 0 MATCH b*", .array([.bulk("0"), .strings("banana")])),
            ("SADD u 10 -5 3 100 0", .integer(5)),
            ("SMEMBERS u", .strings("-5", "0", "3", "10", "100")),
            ("SINTER u s", .strings("3")),
            ("SDIFF s u", .strings("1", "2", "banana", "apple")),
            ("SMOVE t u banana", .integer(1)),
            ("SRANDMEMBER nope", .null),
            ("SPOP nope", .null),
            ("SREM t cherry", .integer(1)),
            ("EXISTS t", .integer(0)),
        ])
        server.line("HELLO 3")
        #expect(server.line("SMEMBERS u") == .set(["-5", "0", "3", "10", "100", "banana"].map { .bulk($0) }))
    }

    // MARK: Sorted sets

    @Test("ZADD's flags, INCR and errors follow Redis's rules: catches GT adding nothing, CH miscounting and NaN accepted")
    func zadd() {
        let server = T.server()
        T.expect(server, [
            ("ZADD z 1", T.error("ERR wrong number of arguments for 'zadd' command")),
            ("ZADD z 1 a 2", T.error("ERR syntax error")),
            ("ZADD z abc a", T.error("ERR value is not a valid float")),
            ("ZADD z nan a", T.error("ERR value is not a valid float")),
            ("ZADD z 1 a 2 b 3 c", .integer(3)),
            ("ZADD z NX 5 a 4 d", .integer(1)),
            ("ZADD z XX 6 a 7 e", .integer(0)),
            ("ZADD z XX NX 1 a", T.error("ERR XX and NX options at the same time are not compatible")),
            ("ZADD z GT LT 1 a", T.error("ERR GT, LT, and/or NX options at the same time are not compatible")),
            ("ZADD z CH 6 a 9 f", .integer(1)),
            ("ZADD z GT CH 1 a 10 b", .integer(1)),
            ("ZADD z LT CH 1 a 10 b", .integer(1)),
            ("ZADD z INCR 2 a", .bulk("3")),
            ("ZADD z INCR 2 a 3 b", T.error("ERR INCR option supports a single increment-element pair")),
            ("ZADD z NX INCR 2 a", .null),
            ("ZADD z XX INCR 2 nope", .null),
            ("ZADD z INCR inf a", .bulk("inf")),
            ("ZADD z INCR -inf a", T.error("ERR resulting score is not a number (NaN)")),
            ("ZADD z 1 a", .integer(0)),
            ("ZRANGE z 0 -1 WITHSCORES", .strings("a", "1", "c", "3", "d", "4", "f", "9", "b", "10")),
            ("ZINCRBY scores 0.1 m", .bulk("0.1")),
            ("ZINCRBY scores 0.2 m", .bulk("0.30000000000000004")),
        ])
    }

    @Test("ZRANGE reads by rank, score and name, reversed and limited, as Redis does: catches REV bounds read the wrong way round and BYLEX on mixed scores")
    func zrange() {
        let server = T.server()
        server.line("ZADD z 1 a 3 c 4 d 9 f 10 b")
        T.expect(server, [
            ("ZRANGE z 0 -1 REV", .strings("b", "f", "d", "c", "a")),
            ("ZRANGE z 2 5 BYSCORE", .strings("c", "d")),
            ("ZRANGE z (2 +inf BYSCORE WITHSCORES", .strings("c", "3", "d", "4", "f", "9", "b", "10")),
            ("ZRANGE z -inf +inf BYSCORE LIMIT 1 2", .strings("c", "d")),
            ("ZRANGE z +inf -inf BYSCORE REV LIMIT 0 2", .strings("b", "f")),
            ("ZRANGE z 0 -1 LIMIT 0 1", T.error("ERR syntax error, LIMIT is only supported in combination with either BYSCORE or BYLEX")),
            ("ZRANGE z abc 1 BYSCORE", T.error("ERR min or max is not a float")),
            ("ZRANGE z [a [c BYLEX", .strings("a", "c")),
            ("ZRANGE z [c [a BYLEX REV", .strings("b", "f", "d", "c", "a")),
            ("ZRANGE z a c BYLEX", T.error("ERR min or max not valid string range item")),
            ("ZRANGE z 0 -1 BYLEX BYSCORE", T.error("ERR syntax error")),
            ("ZRANGE z 0 -1 WITHSCORES BYLEX", T.error("ERR syntax error, WITHSCORES not supported in combination with BYLEX")),
            ("ZREVRANGE z 0 1 WITHSCORES", .strings("b", "10", "f", "9")),
            ("ZRANGEBYSCORE z 1 3 WITHSCORES", .strings("a", "1", "c", "3")),
            ("ZREVRANGEBYSCORE z 3 1", .strings("c", "a")),
            ("ZCOUNT z (1 3", .integer(1)),
            ("ZRANK z d", .integer(2)),
            ("ZREVRANK z d", .integer(2)),
            ("ZRANK z d WITHSCORE", .array([.integer(2), .bulk("4")])),
            ("ZSCORE z nope", .null),
            ("ZMSCORE z b nope", .array([.bulk("10"), .null])),
            ("ZSCAN z 0 MATCH d*", .array([.bulk("0"), .strings("d", "4")])),
            ("ZPOPMIN z", .strings("a", "1")),
            ("ZPOPMAX z 2", .strings("b", "10", "f", "9")),
            ("ZCARD z", .integer(2)),
        ])
        server.line("ZADD lex 0 b 0 a 0 c 0 d")
        #expect(server.line("ZRANGEBYLEX lex (a [c") == .strings("b", "c"))
        #expect(server.line("ZLEXCOUNT lex - +") == .integer(4))
        server.line("HELLO 3")
        #expect(server.line("ZRANGE lex 0 0 WITHSCORES") == .array([.array([.bulk("a"), .double(0)])]))
        #expect(server.line("ZSCORE lex a") == .double(0))
        #expect(server.line("ZPOPMIN lex") == .array([.bulk("a"), .double(0)]))
    }
}
