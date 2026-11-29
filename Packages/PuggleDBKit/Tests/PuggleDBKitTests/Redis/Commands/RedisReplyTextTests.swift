import Foundation
import Testing
@testable import PuggleDBKit

/// Replies as text, the way Redis’s own command line writes them, for every kind of reply in both protocols, escaped
/// and raw, and reports shown as lines.
@Suite("Redis reply text", .timeLimit(.minutes(1)))
struct RedisReplyTextTests {
    @Test("Every scalar reply has its classic form", arguments: [
        (RedisValue.simple("OK"), "OK"),
        (.error(RedisError(message: "ERR unknown command 'FOO'")), "(error) ERR unknown command 'FOO'"),
        (.error(RedisError(message: "WRONGTYPE Operation against a key holding the wrong kind of value")),
         "(error) WRONGTYPE Operation against a key holding the wrong kind of value"),
        (.integer(1), "(integer) 1"),
        (.integer(-42), "(integer) -42"),
        (.integer(Int64.max), "(integer) 9223372036854775807"),
        (.integer(Int64.min), "(integer) -9223372036854775808"),
        (.null, "(nil)"),
        (.bulk("hello"), "\"hello\""),
        (.bulk(""), "\"\""),
        (.double(1.5), "(double) 1.5"),
        (.double(3), "(double) 3"),
        (.double(.infinity), "(double) inf"),
        (.double(-.infinity), "(double) -inf"),
        (.boolean(true), "(true)"),
        (.boolean(false), "(false)"),
        (.bigNumber("18446744073709551615"), "(big number) 18446744073709551615"),
        (.verbatim(format: "txt", text: "Some text\non lines"), "Some text\non lines"),
    ])
    func scalars(_ value: RedisValue, _ expected: String) {
        #expect(RedisReplyText.format(value) == expected)
    }

    @Test("Big integers keep every digit: catches a u64 or 64-bit integer rounded through a double")
    func precision() {
        #expect(RedisReplyText.format(.integer(9_007_199_254_740_993)) == "(integer) 9007199254740993")
        #expect(RedisReplyText.format(.bigNumber("-123456789012345678901234567890")) == "(big number) -123456789012345678901234567890")
    }

    @Test("Escaped strings show every byte in ASCII: catches UTF-8 or control bytes printed as they are")
    func escaped() {
        #expect(RedisReplyText.format(.bulk(Data("café".utf8))) == #""caf\xc3\xa9""#)
        #expect(RedisReplyText.format(.bulk(Data([0x00, 0x07, 0x08, 0x09, 0x0A, 0x0D, 0x22, 0x5C, 0x7F, 0xFF]))) == #""\x00\a\b\t\n\r\"\\\x7f\xff""#)
        #expect(RedisReplyText.quoted(Data("a b".utf8)) == "\"a b\"")
    }

    @Test("Raw strings show UTF-8 as it is, and only bytes that aren’t UTF-8 as \\xHH: catches emoji or Cyrillic shown as escapes in raw mode")
    func raw() {
        #expect(RedisReplyText.format(.bulk(Data("café 🐶\nпривет".utf8)), mode: .raw) == "\"café 🐶\nпривет\"")
        #expect(RedisReplyText.format(.bulk(Data([0x61, 0xFF, 0xC3, 0xA9, 0xC3])), mode: .raw) == "\"a\\xffé\\xc3\"")
        // The same reply can be shown either way: the text is a function of the reply.
        let reply = RedisValue.array([.bulk(Data("é".utf8))])
        #expect(RedisReplyText.format(reply, mode: .escaped) == #"1) "\xc3\xa9""#)
        #expect(RedisReplyText.format(reply, mode: .raw) == "1) \"é\"")
    }

    @Test("Lists are numbered, nested lists indented past their numbers with the first entry on the parent’s line: catches nested replies flattened")
    func nestedLists() {
        let reply = RedisValue.array([.bulk("a"), .array([.bulk("b"), .array([.integer(1), .null])]), .integer(3)])
        #expect(RedisReplyText.format(reply) == """
            1) "a"
            2) 1) "b"
               2) 1) (integer) 1
                  2) (nil)
            3) (integer) 3
            """)
    }

    @Test("Ten or more entries right-align their numbers and indent deeper: catches misaligned long lists")
    func wideLists() {
        let reply = RedisValue.array((1...10).map { .integer(Int64($0)) } + [.array([.bulk("x"), .bulk("y")])])
        let lines = RedisReplyText.format(reply).split(separator: "\n").map(String.init)
        #expect(lines[0] == " 1) (integer) 1")
        #expect(lines[9] == "10) (integer) 10")
        #expect(lines[10] == "11) 1) \"x\"")
        #expect(lines[11] == "    2) \"y\"")
    }

    @Test("Empty aggregates say so by kind: catches an empty reply shown as nothing")
    func emptyAggregates() {
        #expect(RedisReplyText.format(.array([])) == "(empty array)")
        #expect(RedisReplyText.format(.set([])) == "(empty set)")
        #expect(RedisReplyText.format(.map([])) == "(empty map)")
        #expect(RedisReplyText.format(.push([])) == "(empty push)")
        #expect(RedisReplyText.format(.array([.array([])])) == "1) (empty array)")
    }

    @Test("RESP3 maps are numbered entries of key => value and sets are numbered with ~: catches RESP3 replies shown as flat lists")
    func resp3Aggregates() {
        let map = RedisValue.map([
            RedisPair(key: .bulk("server"), value: .bulk("redis")),
            RedisPair(key: .bulk("modules"), value: .array([.bulk("search"), .bulk("json")])),
            RedisPair(key: .bulk("proto"), value: .integer(3)),
        ])
        #expect(RedisReplyText.format(map) == """
            1# "server" => "redis"
            2# "modules" => 1) "search"
               2) "json"
            3# "proto" => (integer) 3
            """)
        let set = RedisValue.set([.bulk("a"), .bulk("b")])
        #expect(RedisReplyText.format(set) == "1~ \"a\"\n2~ \"b\"")
        let push = RedisValue.push([.bulk("message"), .bulk("news"), .bulk("hi")])
        #expect(RedisReplyText.format(push) == "1) \"message\"\n2) \"news\"\n3) \"hi\"")
        let nested = RedisValue.array([.map([RedisPair(key: .bulk("k"), value: .boolean(true))]), .double(2.5)])
        #expect(RedisReplyText.format(nested) == "1) 1# \"k\" => (true)\n2) (double) 2.5")
    }

    @Test("Error replies inside a list keep their code: catches EXEC’s failed commands hidden")
    func errorsInLists() {
        let reply = RedisValue.array([.simple("OK"), .error(RedisError(message: "WRONGTYPE wrong kind"))])
        #expect(RedisReplyText.format(reply) == "1) OK\n2) (error) WRONGTYPE wrong kind")
    }

    @Test("Reports such as INFO and CLIENT LIST read as lines, in either protocol: catches a report shown as one quoted string with \\r\\n escapes", arguments: [
        RedisCommand("INFO"), RedisCommand("INFO", "server"), RedisCommand("CLIENT", "LIST"), RedisCommand("client", "info"),
        RedisCommand("CLUSTER", "NODES"), RedisCommand("MEMORY", "DOCTOR"), RedisCommand("LATENCY", "DOCTOR"), RedisCommand("LOLWUT"),
    ])
    func reports(_ command: RedisCommand) {
        let resp2 = RedisValue.bulk("# Server\r\nredis_version:8.12.0\r\n")
        #expect(RedisReplyText.format(resp2, for: command) == "# Server\nredis_version:8.12.0")
        let resp3 = RedisValue.verbatim(format: "txt", text: "# Server\r\nredis_version:8.12.0\r\n")
        #expect(RedisReplyText.format(resp3, for: command) == "# Server\nredis_version:8.12.0")
        // A report command that fails, or answers with a list, is shown the classic way.
        #expect(RedisReplyText.format(.error(RedisError(message: "ERR nope")), for: command) == "(error) ERR nope")
        #expect(RedisReplyText.format(.array([.bulk("a")]), for: command) == "1) \"a\"")
    }

    @Test("Other commands’ strings stay quoted: catches GET values shown as reports")
    func notReports() {
        #expect(RedisReplyText.format(.bulk("a\r\nb"), for: RedisCommand("GET", "k")) == #""a\r\nb""#)
        #expect(RedisReplyText.plainText(.integer(1)) == nil)
    }
}
