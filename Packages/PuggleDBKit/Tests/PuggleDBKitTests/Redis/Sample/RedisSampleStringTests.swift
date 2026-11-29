import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redis sample server: strings", .timeLimit(.minutes(1)))
struct RedisSampleStringTests {
    private typealias T = RedisSampleTest

    @Test("SET's options combine, conflict and expire exactly as Redis's do: catches KEEPTTL dropping the TTL and GET with NX refused")
    func set() {
        let server = T.server()
        T.expect(server, [
            ("SET a hello EX 0", T.error("ERR invalid expire time in 'set' command")),
            ("SET a hello EX -1", T.error("ERR invalid expire time in 'set' command")),
            ("SET a hello EX abc", T.error("ERR value is not an integer or out of range")),
            ("SET a hello PX 0", T.error("ERR invalid expire time in 'set' command")),
            ("SET a hello EX 10 PX 100", T.error("ERR syntax error")),
            ("SET a hello NX XX", T.error("ERR syntax error")),
            ("SET a hello EX 10 KEEPTTL", T.error("ERR syntax error")),
            ("SET a hello EX", T.error("ERR syntax error")),
            ("SET a hello FOO", T.error("ERR syntax error")),
            ("SET a hello EX 10", .ok),
            ("TTL a", .integer(10)),
            ("SET a world KEEPTTL", .ok),
            ("TTL a", .integer(10)),
            ("SET a again", .ok),
            ("TTL a", .integer(-1)),
            ("SET a v1 NX", .null),
            ("SET a v2 XX", .ok),
            ("SET c v XX", .null),
            ("SET a v3 GET", .bulk("v2")),
            ("SET nope v GET", .null),
            ("SET a v4 NX GET", .bulk("v3")),
            ("GET a", .bulk("v3")),
            ("HSET h f v", .integer(1)),
            ("SET h x GET", T.error("WRONGTYPE Operation against a key holding the wrong kind of value")),
            ("GET h", T.error("WRONGTYPE Operation against a key holding the wrong kind of value")),
            ("SET past x EXAT 1", .ok),
            ("EXISTS past", .integer(0)),
            ("SET a x EXAT 0", T.error("ERR invalid expire time in 'set' command")),
            ("SET a x EX 9223372036854775807", T.error("ERR invalid expire time in 'set' command")),
            ("SETNX a x", .integer(0)),
            ("SETEX b 10 v", .ok),
            ("SETEX b 0 v", T.error("ERR invalid expire time in 'setex' command")),
            ("PSETEX b 100 v", .ok),
            ("PTTL b", .integer(100)),
        ])
    }

    @Test("GETRANGE, SETRANGE, STRLEN and APPEND clamp and pad as Redis does: catches off-by-one ranges and SETRANGE creating empty keys")
    func ranges() {
        let server = T.server()
        T.expect(server, [
            ("SET s \"Hello World\"", .ok),
            ("GETRANGE s 0 4", .bulk("Hello")),
            ("GETRANGE s -5 -1", .bulk("World")),
            ("GETRANGE s 5 2", .bulk("")),
            ("GETRANGE s 0 100", .bulk("Hello World")),
            ("GETRANGE s -100 2", .bulk("Hel")),
            ("GETRANGE nope 0 10", .bulk("")),
            ("GETRANGE s x 1", T.error("ERR value is not an integer or out of range")),
            ("GETRANGE s 20 30", .bulk("")),
            ("GETRANGE s -1 -5", .bulk("")),
            ("SETRANGE s 6 Redis", .integer(11)),
            ("GET s", .bulk("Hello Redis")),
            ("SETRANGE s 20 X", .integer(21)),
            ("GET s", .bulk(Data("Hello Redis".utf8) + Data(count: 9) + Data("X".utf8))),
            ("SETRANGE s -1 x", T.error("ERR offset is out of range")),
            ("SETRANGE fresh 0 \"\"", .integer(0)),
            ("EXISTS fresh", .integer(0)),
            ("SETRANGE fresh 3 ab", .integer(5)),
            ("GET fresh", .bulk(Data(count: 3) + Data("ab".utf8))),
            ("SETRANGE s 536870912 x", T.error("ERR string exceeds maximum allowed size (proto-max-bulk-len)")),
            ("STRLEN s", .integer(21)),
            ("STRLEN nope", .integer(0)),
            ("APPEND s !!", .integer(23)),
            ("APPEND new abc", .integer(3)),
            ("OBJECT ENCODING new", .bulk("embstr")),
            ("APPEND new d", .integer(4)),
            ("OBJECT ENCODING new", .bulk("raw")),
        ])
    }

    @Test("INCR and its family accept only Redis's strict integers and refuse overflow: catches leading zeros, spaces and wrapped results")
    func counters() {
        let server = T.server()
        T.expect(server, [
            ("INCR n", .integer(1)),
            ("INCRBY n 10", .integer(11)),
            ("INCRBY n abc", T.error("ERR value is not an integer or out of range")),
            ("DECR n", .integer(10)),
            ("DECRBY n 5", .integer(5)),
            ("SET f 1.5", .ok),
            ("INCR f", T.error("ERR value is not an integer or out of range")),
            ("SET big 9223372036854775807", .ok),
            ("INCR big", T.error("ERR increment or decrement would overflow")),
            ("SET small -9223372036854775808", .ok),
            ("DECR small", T.error("ERR increment or decrement would overflow")),
            ("DECRBY n -9223372036854775808", T.error("ERR decrement would overflow")),
            ("SET sp \" 1\"", .ok),
            ("INCR sp", T.error("ERR value is not an integer or out of range")),
            ("SET lead 01", .ok),
            ("INCR lead", T.error("ERR value is not an integer or out of range")),
            ("SET plus +5", .ok),
            ("INCR plus", T.error("ERR value is not an integer or out of range")),
            ("SET neg -0", .ok),
            ("INCR neg", T.error("ERR value is not an integer or out of range")),
            ("SET ttl 1 EX 100", .ok),
            ("INCR ttl", .integer(2)),
            ("TTL ttl", .integer(100)),
            ("OBJECT ENCODING ttl", .bulk("int")),
        ])
    }

    @Test("INCRBYFLOAT adds in long-double precision and writes the shortest text: catches 0.1 + 0.2 answering 0.30000000000000004")
    func floats() {
        let server = T.server()
        T.expect(server, [
            ("SET f 1.5", .ok),
            ("INCRBYFLOAT f 2.25", .bulk("3.75")),
            ("INCRBYFLOAT f abc", T.error("ERR value is not a valid float")),
            ("INCRBYFLOAT f inf", T.error("ERR increment would produce NaN or Infinity")),
            ("INCRBYFLOAT newf 3.0", .bulk("3")),
            ("INCRBYFLOAT newf 1e3", .bulk("1003")),
            ("INCRBYFLOAT newf 0.1", .bulk("1003.1")),
            ("SET dec 0.1", .ok),
            ("INCRBYFLOAT dec 0.2", .bulk("0.3")),
            ("SET huge 1e30", .ok),
            ("INCRBYFLOAT huge 1", .bulk("1000000000000000000000000000001")),
            ("SET tiny 1.5e-7", .ok),
            ("INCRBYFLOAT tiny 0", .bulk("0.00000015")),
            ("SET third 10", .ok),
            ("INCRBYFLOAT third 0.3333333333333333333333", .bulk("10.33333333333333333")),
            ("OBJECT ENCODING third", .bulk("embstr")),
        ])
    }

    @Test("Doubles are written as Redis writes scores: integers plainly, the shortest digits otherwise, exponents far from 1: catches 3.0 and 1e+21 written wrongly")
    func doubleText() {
        let cases: [(Double, String)] = [
            (0.1, "0.1"), (1e21, "1e+21"), (1e20, "1e+20"), (123_456_789_012_345_680, "123456789012345680"), (1.5e-7, "1.5e-7"),
            (0.000001, "0.000001"), (0.0000001, "1e-7"), (0.0001, "0.0001"), (123_456_789.123, "123456789.123"), (1e-5, "0.00001"),
            (3.0, "3"), (-0.0, "0"), (2.5e15, "2500000000000000"), (9_223_372_036_854_775_808, "9223372036854776000"), (1e300, "1e+300"),
            (-1e-300, "-1e-300"), (5e-324, "5e-324"), (.infinity, "inf"), (-.infinity, "-inf"), (0.30000000000000004, "0.30000000000000004"),
            (1.7976931348623157e308, "1.7976931348623157e+308"), (12_300_000, "12300000"),
        ]
        for (value, text) in cases {
            #expect(RedisSampleNumbers.text(value) == text, "\(value)")
        }
        let json: [(Double, String)] = [(15, "15.0"), (100, "100.0"), (1e16, "1e16"), (1e17, "1e17"), (1e-7, "1e-7"), (0.00001, "0.00001"),
                                        (0.000001, "1e-6"), (18_446_744_073_709_551_616, "1.8446744073709552e19"), (12.5, "12.5")]
        for (value, text) in json {
            #expect(RedisSampleNumbers.jsonText(value) == text, "\(value)")
        }
    }

    @Test("MGET, MSET, MSETNX, GETDEL, GETEX and GETSET answer as Redis does: catches MSETNX writing some keys and GETEX losing the value")
    func severalKeys() {
        let server = T.server()
        T.expect(server, [
            ("MSET a 1 b 2", .ok),
            ("MSET a 1 b", T.error("ERR wrong number of arguments for 'mset' command")),
            ("HSET h f v", .integer(1)),
            ("MGET a b nope h", .array([.bulk("1"), .bulk("2"), .null, .null])),
            ("MSETNX a 1 zz 2", .integer(0)),
            ("EXISTS zz", .integer(0)),
            ("MSETNX y 1 z 2", .integer(1)),
            ("GETDEL a", .bulk("1")),
            ("GETDEL a", .null),
            ("GETDEL h", T.error("WRONGTYPE Operation against a key holding the wrong kind of value")),
            ("GETEX b EX 100", .bulk("2")),
            ("TTL b", .integer(100)),
            ("GETEX b PERSIST", .bulk("2")),
            ("TTL b", .integer(-1)),
            ("GETEX b FOO", T.error("ERR syntax error")),
            ("GETSET b new", .bulk("2")),
            ("GET b", .bulk("new")),
        ])
    }
}
