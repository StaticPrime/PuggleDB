import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redis sample server: streams and JSON", .timeLimit(.minutes(1)))
struct RedisSampleStreamJSONTests {
    private typealias T = RedisSampleTest

    private static func entry(_ id: String, _ fields: String...) -> RedisValue {
        .array([.bulk(id), .array(fields.map { .bulk($0) })])
    }

    // MARK: Streams

    @Test("XADD validates and makes IDs, trims and refuses as Redis does: catches IDs at or below the top accepted and MAXLEN ~ trimming single entries")
    func xadd() {
        let server = T.server()
        T.expect(server, [
            ("XADD x * f", T.error("ERR wrong number of arguments for 'xadd' command")),
            ("XADD x 1-1 f v", .bulk("1-1")),
            ("XADD x 1-1 f v", T.error("ERR The ID specified in XADD is equal or smaller than the target stream top item")),
            ("XADD x 0-0 f v", T.error("ERR The ID specified in XADD must be greater than 0-0")),
            ("XADD x 1-* f v2", .bulk("1-2")),
            ("XADD x 2 f v3 g w", .bulk("2-0")),
            ("XADD x abc f v", T.error("ERR Invalid stream ID specified as stream command argument")),
            ("XADD nope NOMKSTREAM * f v", .null),
            ("XADD x MAXLEN -1 9-0 f v", T.error("ERR The MAXLEN argument must be >= 0.")),
            ("XADD x MAXLEN 2 MINID 1 10-0 f v", T.error("ERR syntax error, MAXLEN and MINID options at the same time are not compatible")),
            ("XADD x LIMIT 10 11-0 f v", T.error("ERR syntax error, LIMIT cannot be used without specifying a trimming strategy")),
            ("XADD x MAXLEN ~ 1 12-0 f v", .bulk("12-0")),
            ("XLEN x", .integer(4)),
            ("XADD x MAXLEN 2 13-0 f v", .bulk("13-0")),
            ("XLEN x", .integer(2)),
            ("XADD x 18446744073709551615-18446744073709551615 f v", .bulk("18446744073709551615-18446744073709551615")),
            ("XADD x * f v", T.error("ERR The stream has exhausted the last possible ID, unable to add more items")),
        ])
        let now = Int64(RedisSampleTest.start.timeIntervalSince1970 * 1000)
        #expect(server.line("XADD fresh * a 1") == .bulk("\(now)-0"))
        #expect(server.line("XADD fresh * a 2") == .bulk("\(now)-1"))
    }

    @Test("XRANGE, XREVRANGE, XDEL, XTRIM and XINFO STREAM read and report like Redis: catches exclusive bounds, COUNT 0 and deleted-entry IDs")
    func readingStreams() {
        let server = T.server()
        server.line("XADD s 1-0 a 1")
        server.line("XADD s 2-0 b 2")
        server.line("XADD s 3-0 c 3")
        T.expect(server, [
            ("XRANGE s - +", .array([Self.entry("1-0", "a", "1"), Self.entry("2-0", "b", "2"), Self.entry("3-0", "c", "3")])),
            ("XRANGE s - + COUNT 1", .array([Self.entry("1-0", "a", "1")])),
            ("XRANGE s - + COUNT 0", .null),
            ("XRANGE s (1-0 +", .array([Self.entry("2-0", "b", "2"), Self.entry("3-0", "c", "3")])),
            ("XRANGE s 2 2", .array([Self.entry("2-0", "b", "2")])),
            ("XRANGE s abc +", T.error("ERR Invalid stream ID specified as stream command argument")),
            ("XRANGE s + -", .array([])),
            ("XREVRANGE s + - COUNT 2", .array([Self.entry("3-0", "c", "3"), Self.entry("2-0", "b", "2")])),
            ("XDEL s 2-0 9-0", .integer(1)),
            ("XINFO STREAM nope", T.error("ERR no such key")),
        ])
        let info = server.line("XINFO STREAM s")
        #expect(info.field("length") == .integer(2))
        #expect(info.field("last-generated-id") == .bulk("3-0"))
        #expect(info.field("max-deleted-entry-id") == .bulk("2-0"))
        #expect(info.field("entries-added") == .integer(3))
        #expect(info.field("recorded-first-entry-id") == .bulk("1-0"))
        #expect(info.field("first-entry") == Self.entry("1-0", "a", "1"))
        #expect(info.field("last-entry") == Self.entry("3-0", "c", "3"))
        #expect(server.line("XINFO STREAM s FULL").field("entries")?.elements?.count == 2)
        #expect(server.line("XTRIM s MAXLEN 1") == .integer(1))
        #expect(server.line("XTRIM s FOO 1") == T.error("ERR syntax error"))
        server.line("HELLO 3")
        #expect(server.line("XINFO STREAM s").field("length") == .integer(1))
        if case .map = server.line("XINFO STREAM s") {} else { Issue.record("XINFO STREAM isn't a map in RESP3") }
    }

    @Test("Consumer groups deliver, track pending entries, acknowledge and claim as Redis does: catches redelivery counts, lag and NOGROUP texts")
    func consumerGroups() {
        let server = T.server()
        T.expect(server, [
            ("XGROUP CREATE s g $", T.error("ERR The XGROUP subcommand requires the key to exist. Note that for CREATE you may want to use the MKSTREAM option to create an empty stream automatically.")),
            ("XGROUP CREATE s g $ MKSTREAM", .ok),
            ("XGROUP CREATE s g $ MKSTREAM", T.error("BUSYGROUP Consumer Group name already exists")),
            ("XADD s 1-0 a 1", .bulk("1-0")),
            ("XADD s 2-0 b 2", .bulk("2-0")),
            ("XADD s 3-0 c 3", .bulk("3-0")),
            ("XGROUP CREATE s g4 0", .ok),
            ("XREADGROUP GROUP g4 alice COUNT 2 STREAMS s >", .array([.array([.bulk("s"), .array([Self.entry("1-0", "a", "1"), Self.entry("2-0", "b", "2")])])])),
            ("XREADGROUP GROUP g4 bob STREAMS s >", .array([.array([.bulk("s"), .array([Self.entry("3-0", "c", "3")])])])),
            ("XREADGROUP GROUP g4 bob STREAMS s >", .null),
            ("XREADGROUP GROUP g4 alice STREAMS s 1-0", .array([.array([.bulk("s"), .array([Self.entry("2-0", "b", "2")])])])),
            ("XREADGROUP GROUP nope alice STREAMS s >", T.error("NOGROUP No such key 's' or consumer group 'nope' in XREADGROUP with GROUP option")),
            ("XREADGROUP GROUP g4 alice STREAMS s", T.error("ERR wrong number of arguments for 'xreadgroup' command")),
            ("XPENDING s g4", .array([.integer(3), .bulk("1-0"), .bulk("3-0"), .array([.strings("alice", "2"), .strings("bob", "1")])])),
            ("XPENDING s g", .array([.integer(0), .null, .null, .null])),
            ("XPENDING s nope", T.error("NOGROUP No such key 's' or consumer group 'nope'")),
            ("XPENDING s g4 - +", T.error("ERR syntax error")),
            ("XACK s g4 1-0 9-9", .integer(1)),
            ("XACK s nope 1-0", .integer(0)),
            ("XCLAIM s g4 carol 0 2-0 JUSTID", .strings("2-0")),
            ("XCLAIM s g4 carol 0 2-0 3-0 IDLE 1000 RETRYCOUNT 5 JUSTID", .strings("2-0", "3-0")),
            ("XCLAIM s g4 carol abc 2-0", T.error("ERR Invalid min-idle-time argument for XCLAIM")),
            ("XGROUP DELCONSUMER s g4 carol", .integer(2)),
            ("XGROUP CREATECONSUMER s g4 erin", .integer(1)),
            ("XGROUP CREATECONSUMER s g4 erin", .integer(0)),
            ("XGROUP SETID s nope 0", T.error("NOGROUP No such consumer group 'nope' for key name 's'")),
            ("XGROUP DESTROY s g4", .integer(1)),
            ("XGROUP DESTROY s g4", .integer(0)),
        ])
        let groups = server.line("XINFO GROUPS s").elements ?? []
        #expect(groups.count == 1)
        #expect(groups.first?.field("lag") == .integer(3))
        #expect(groups.first?.field("entries-read") == .null)
    }

    @Test("Pending entries age with the clock and XCLAIM respects min-idle-time: catches idle times that never grow")
    func pendingIdleTimes() {
        let server = T.server()
        server.line("XADD s 1-0 a 1")
        server.line("XGROUP CREATE s g 0")
        server.line("XREADGROUP GROUP g alice STREAMS s >")
        server.clock.advance(seconds: 5)
        let pending = server.line("XPENDING s g - + 10").elements?.first?.elements ?? []
        #expect(pending.count == 4)
        #expect(pending.dropFirst(2).first == .integer(5000))
        #expect(server.line("XCLAIM s g bob 10000 1-0") == .array([]))
        #expect(server.line("XCLAIM s g bob 1000 1-0") == .array([Self.entry("1-0", "a", "1")]))
        let consumers = server.line("XINFO CONSUMERS s g").elements ?? []
        #expect(consumers.map { $0.field("name")?.string } == ["alice", "bob"])
        #expect(consumers.first?.field("idle") == .integer(5000))
        #expect(consumers.last?.field("pending") == .integer(1))
    }

    // MARK: JSON

    private static let document = "'{\"name\":\"Biscuit\",\"price\":12.5,\"tags\":[\"a\",\"b\"],\"stock\":{\"count\":3,\"warehouse\":\"north\"},\"active\":true,\"note\":null,\"big\":12345678901234567890}'"

    @Test("JSON.SET and JSON.GET read and write with JSONPath and legacy paths as Redis's JSON module does: catches unwrapped JSONPath results and legacy misses")
    func jsonGetAndSet() {
        let server = T.server()
        T.expect(server, [
            ("JSON.SET j $ \(Self.document)", .ok),
            ("JSON.GET j", .bulk("{\"name\":\"Biscuit\",\"price\":12.5,\"tags\":[\"a\",\"b\"],\"stock\":{\"count\":3,\"warehouse\":\"north\"},\"active\":true,\"note\":null,\"big\":12345678901234567890}")),
            ("JSON.GET j $.name", .bulk("[\"Biscuit\"]")),
            ("JSON.GET j .name", .bulk("\"Biscuit\"")),
            ("JSON.GET j name", .bulk("\"Biscuit\"")),
            ("JSON.GET j $.tags[-1]", .bulk("[\"b\"]")),
            ("JSON.GET j $.tags[5]", .bulk("[]")),
            ("JSON.GET j .tags[5]", T.error("ERR Path does not exist")),
            ("JSON.GET j $..count", .bulk("[3]")),
            ("JSON.GET j $.tags[*]", .bulk("[\"a\",\"b\"]")),
            ("JSON.GET j $.tags[0:1]", .bulk("[\"a\"]")),
            ("JSON.GET j .name .price", .bulk("{\".name\":\"Biscuit\",\".price\":12.5}")),
            ("JSON.GET j INDENT \"  \" NEWLINE \"\\n\" SPACE \" \" $.stock", .bulk("[\n  {\n    \"count\": 3,\n    \"warehouse\": \"north\"\n  }\n]")),
            ("JSON.GET nope $", .null),
            ("JSON.SET j $.name Pudding", T.error("expected value at line 1 column 1")),
            ("JSON.SET j $.newfield 42", .ok),
            ("JSON.SET j $.a.b 1", .null),
            ("JSON.SET j $.tags[9] '\"z\"'", T.error("ERR array index out of range")),
            ("JSON.SET j $.name '\"x\"' NX", .null),
            ("JSON.SET j $.zzz 1 XX", .null),
            ("JSON.SET j $.name 1 FOO", T.error("ERR syntax error")),
            ("JSON.SET new $.a 1", T.error("ERR new objects must be created at the root")),
            ("JSON.SET new3 $ '{\"a\":1}' XX", .null),
            ("SET s x", .ok),
            ("JSON.SET s $ 1", T.error("Existing key has wrong Redis type")),
            ("JSON.SET s $ '{bad'", T.error("Existing key has wrong Redis type")),
            ("JSON.SET e $ '{bad json'", T.error("key must be a string at line 1 column 2")),
            ("JSON.SET e $ '[1,2,]'", T.error("trailing comma at line 1 column 6")),
            ("JSON.SET e $ '\"abc'", T.error("EOF while parsing a string at line 1 column 4")),
            ("JSON.SET e $ 01", T.error("invalid number at line 1 column 2")),
            ("JSON.SET e $ 1e400", T.error("number out of range at line 1 column 5")),
            ("TYPE j", .simple("ReJSON-RL")),
        ])
    }

    @Test("JSON's inspecting and changing commands answer per match, with Redis's errors for legacy paths: catches nulls for wrong kinds and object member order after a delete")
    func jsonCommands() {
        let server = T.server()
        server.line("JSON.SET j $ \(Self.document)")
        T.expect(server, [
            ("JSON.TYPE j", .bulk("object")),
            ("JSON.TYPE j $..count", .strings("integer")),
            ("JSON.TYPE j $.price", .strings("number")),
            ("JSON.TYPE j .nope", .null),
            ("JSON.OBJKEYS j $.stock", .array([.strings("count", "warehouse")])),
            ("JSON.OBJKEYS j $.tags", .array([.null])),
            ("JSON.OBJKEYS j .tags", T.error("ERR Path does not exist or not an object")),
            ("JSON.OBJKEYS nope $", T.error("ERR could not perform this operation on a key that doesn't exist")),
            ("JSON.OBJLEN j", .integer(7)),
            ("JSON.OBJLEN j .tags", T.error("WRONGTYPE wrong type of path value - expected object")),
            ("JSON.ARRLEN j $.tags", T.integers(2)),
            ("JSON.ARRLEN j .name", T.error("ERR Path does not exist or not an array")),
            ("JSON.STRLEN j .name", .integer(7)),
            ("JSON.STRLEN j .price", T.error("WRONGTYPE wrong type of path value - expected string")),
            ("JSON.ARRAPPEND j $.tags '\"c\"' '\"d\"'", T.integers(4)),
            ("JSON.ARRAPPEND j $.name '\"c\"'", .array([.null])),
            ("JSON.NUMINCRBY j $.price 1.5", .bulk("[14.0]")),
            ("JSON.NUMINCRBY j .price 1", .bulk("15.0")),
            ("JSON.NUMINCRBY j $.name 1", .bulk("[null]")),
            ("JSON.NUMINCRBY j .name 1", T.error("ERR Path does not exist or does not contains a number")),
            ("JSON.NUMINCRBY j $.price abc", T.error("ERR expected value at line 1 column 1")),
            ("JSON.DEBUG MEMORY nope", .integer(0)),
            ("JSON.DEBUG FOO", T.error("ERR unknown subcommand - try `JSON.DEBUG HELP`")),
            ("JSON.DEL j $.note", .integer(1)),
            ("JSON.DEL j $.tags[0]", .integer(1)),
            ("JSON.GET j $.tags", .bulk("[[\"b\",\"c\",\"d\"]]")),
            ("JSON.SET o $ '{\"o\":{\"z\":1,\"a\":2,\"m\":3}}'", .ok),
            ("JSON.DEL o $.o.z", .integer(1)),
            ("JSON.GET o", .bulk("{\"o\":{\"m\":3,\"a\":2}}")),
            ("JSON.DEL j", .integer(1)),
            ("EXISTS j", .integer(0)),
        ])
        #expect((server.line("JSON.DEBUG MEMORY o").int ?? 0) > 0)
        server.line("HELLO 3")
        server.line("JSON.SET n $ '{\"a\":1}'")
        #expect(server.line("JSON.TYPE n") == .array([.bulk("object")]))
        #expect(server.line("JSON.TYPE n $") == .array([.strings("object")]))
        #expect(server.line("JSON.NUMINCRBY n .a 1") == .array([.integer(2)]))
    }

    @Test("JSON.DEBUG MEMORY tells small documents from ones over 1 KB: catches the browser never loading big documents a level at a time")
    func jsonMemory() throws {
        let server = RedisSampleTest.sampleServer()
        let small = try #require(server.line("JSON.DEBUG MEMORY product:TREAT-SALMON").int)
        let large = try #require(server.line("JSON.DEBUG MEMORY product:PUG-HARNESS-S").int)
        #expect(small < 1024)
        #expect(large > 1024)
    }
}
