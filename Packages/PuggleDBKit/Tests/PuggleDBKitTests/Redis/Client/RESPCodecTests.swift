import Foundation
import Testing
@testable import PuggleDBKit

/// Reading RESP2 and RESP3 from bytes that arrive in pieces, and writing commands and replies.
@Suite("Redis RESP codec", .timeLimit(.minutes(1)))
struct RESPCodecTests {
    /// Every value in `text`, read in one piece.
    private func values(_ text: String) throws -> [RedisValue] {
        try values(Array(text.utf8), pieces: [Array(text.utf8).count])
    }

    /// Every value in `bytes`, fed in pieces of the given sizes (the last piece takes the rest).
    private func values(_ bytes: [UInt8], pieces: [Int]) throws -> [RedisValue] {
        var parser = RESPParser()
        var result: [RedisValue] = []
        var offset = 0
        for size in pieces where offset < bytes.count {
            let end = min(offset + size, bytes.count)
            parser.append(Array(bytes[offset..<end]))
            offset = end
            while let value = try parser.next() { result.append(value) }
        }
        if offset < bytes.count {
            parser.append(Array(bytes[offset...]))
            while let value = try parser.next() { result.append(value) }
        }
        return result
    }

    private func parseError(_ text: String) -> RESPProtocolError? {
        var parser = RESPParser()
        parser.append(Array(text.utf8))
        do {
            while try parser.next() != nil {}
            return nil
        } catch {
            return error
        }
    }

    // MARK: Types

    @Test("Every RESP2 and RESP3 type reads into its value: catches a type read as another or not at all", arguments: [
        ("+OK\r\n", RedisValue.simple("OK")),
        ("-ERR unknown command 'FOO'\r\n", .error(RedisError(message: "ERR unknown command 'FOO'"))),
        ("-WRONGTYPE Operation against a key holding the wrong kind of value\r\n",
         .error(RedisError(message: "WRONGTYPE Operation against a key holding the wrong kind of value"))),
        (":0\r\n", .integer(0)),
        (":-9223372036854775808\r\n", .integer(.min)),
        (":9223372036854775807\r\n", .integer(.max)),
        ("$5\r\nhello\r\n", .bulk("hello")),
        ("$0\r\n\r\n", .bulk("")),
        ("$4\r\na\r\nb\r\n", .bulk("a\r\nb")),
        ("$-1\r\n", .null),
        ("*-1\r\n", .null),
        ("*0\r\n", .array([])),
        ("*3\r\n:1\r\n$1\r\nx\r\n+y\r\n", .array([.integer(1), .bulk("x"), .simple("y")])),
        ("_\r\n", .null),
        (",3.25\r\n", .double(3.25)),
        (",-1.5e10\r\n", .double(-1.5e10)),
        (",inf\r\n", .double(.infinity)),
        (",-inf\r\n", .double(-.infinity)),
        ("#t\r\n", .boolean(true)),
        ("#f\r\n", .boolean(false)),
        ("(3492890328409238509324850943850943825024385\r\n", .bigNumber("3492890328409238509324850943850943825024385")),
        ("(-12\r\n", .bigNumber("-12")),
        ("=15\r\ntxt:Some string\r\n", .verbatim(format: "txt", text: "Some string")),
        ("=4\r\nmkd:\r\n", .verbatim(format: "mkd", text: "")),
        ("!21\r\nSYNTAX invalid syntax\r\n", .error(RedisError(message: "SYNTAX invalid syntax"))),
        ("%2\r\n+first\r\n:1\r\n+second\r\n:2\r\n", .map([RedisPair(key: .simple("first"), value: .integer(1)),
                                                        RedisPair(key: .simple("second"), value: .integer(2))])),
        ("%0\r\n", .map([])),
        ("~3\r\n+a\r\n+b\r\n+c\r\n", .set([.simple("a"), .simple("b"), .simple("c")])),
        (">3\r\n$7\r\nmessage\r\n$2\r\nch\r\n$2\r\nhi\r\n", .push([.bulk("message"), .bulk("ch"), .bulk("hi")])),
    ])
    func types(_ text: String, _ expected: RedisValue) throws {
        #expect(try values(text) == [expected])
    }

    @Test("NaN reads as a double that isn't a number: catches nan refused as an unknown number")
    func notANumber() throws {
        let read = try values(",nan\r\n")
        #expect(read.count == 1)
        #expect(read.first?.double?.isNaN == true)
    }

    @Test("Bulk strings keep their bytes, whatever they are: catches binary values decoded as text")
    func binaryBulk() throws {
        var bytes = Array("$4\r\n".utf8)
        bytes += [0x00, 0xFF, 0x0D, 0x0A]
        bytes += Array("\r\n".utf8)
        #expect(try values(bytes, pieces: [bytes.count]) == [.bulk(Data([0x00, 0xFF, 0x0D, 0x0A]))])
    }

    @Test("Nested aggregates of every kind read in order: catches elements attached to the wrong parent")
    func nesting() throws {
        let text = "*3\r\n%1\r\n+k\r\n*2\r\n:1\r\n~1\r\n#t\r\n_\r\n*1\r\n*0\r\n"
        #expect(try values(text) == [.array([
            .map([RedisPair(key: .simple("k"), value: .array([.integer(1), .set([.boolean(true)])]))]),
            .null,
            .array([.array([])]),
        ])])
    }

    // MARK: Pieces

    /// Many replies one after another, every type among them.
    private static let stream: String = [
        "+OK\r\n", "-ERR no\r\n", ":42\r\n", "$5\r\nhello\r\n", "$-1\r\n", "*-1\r\n", "*2\r\n$1\r\na\r\n:2\r\n", "_\r\n", ",1.5\r\n",
        "#f\r\n", "(123456789012345678901234567890\r\n", "=7\r\ntxt:abc\r\n", "!5\r\nERR x\r\n", "%1\r\n$1\r\nk\r\n$1\r\nv\r\n",
        "~2\r\n:1\r\n:2\r\n", ">2\r\n$4\r\npong\r\n$0\r\n\r\n", "|1\r\n+ttl\r\n:3600\r\n$3\r\nval\r\n",
        "*2\r\n|1\r\n+a\r\n+b\r\n:7\r\n:8\r\n", "$?\r\n;3\r\nabc\r\n;2\r\nde\r\n;0\r\n", "*?\r\n:1\r\n+two\r\n.\r\n",
    ].joined()

    private static let streamValues: [RedisValue] = [
        .simple("OK"), .error(RedisError(message: "ERR no")), .integer(42), .bulk("hello"), .null, .null, .array([.bulk("a"), .integer(2)]),
        .null, .double(1.5), .boolean(false), .bigNumber("123456789012345678901234567890"), .verbatim(format: "txt", text: "abc"),
        .error(RedisError(message: "ERR x")), .map([RedisPair(key: .bulk("k"), value: .bulk("v"))]), .set([.integer(1), .integer(2)]),
        .push([.bulk("pong"), .bulk("")]), .bulk("val"), .array([.integer(7), .integer(8)]), .bulk("abcde"),
        .array([.integer(1), .simple("two")]),
    ]

    @Test("Replies split in two at every byte read the same: catches a value lost or doubled at a piece's edge")
    func splitAtEveryByte() throws {
        let bytes = Array(Self.stream.utf8)
        #expect(try values(bytes, pieces: [bytes.count]) == Self.streamValues)
        for split in 1..<bytes.count {
            #expect(try values(bytes, pieces: [split]) == Self.streamValues, "split at \(split)")
        }
    }

    @Test("Replies fed one byte at a time read the same: catches a header read before it has fully arrived")
    func oneByteAtATime() throws {
        let bytes = Array(Self.stream.utf8)
        #expect(try values(bytes, pieces: Array(repeating: 1, count: bytes.count)) == Self.streamValues)
    }

    @Test("A bulk string of megabytes arriving in uneven pieces reads whole: catches large values cut or copied wrong")
    func largeBulk() throws {
        let payload = (0..<6_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }
        let bytes = Array("$\(payload.count)\r\n".utf8) + payload + Array("\r\n+after\r\n".utf8)
        let read = try values(bytes, pieces: [3, 1, 65_536, 1_000_003, 17, 4_000_000])
        #expect(read == [.bulk(Data(payload)), .simple("after")])
        // Everything but the final line feed: not a reply yet.
        var parser = RESPParser()
        parser.append(Array("$\(payload.count)\r\n".utf8) + payload + [0x0D])
        #expect(try parser.next() == nil)
    }

    @Test("An array of a hundred thousand elements reads in pieces: catches aggregates read again from the start")
    func longArray() throws {
        var text = "*100000\r\n"
        for index in 0..<100_000 { text += ":\(index)\r\n" }
        let bytes = Array(text.utf8)
        let read = try values(bytes, pieces: Array(repeating: 4_096, count: bytes.count / 4_096 + 1))
        #expect(read.count == 1)
        #expect(read.first?.elements?.count == 100_000)
        #expect(read.first?.elements?.last == .integer(99_999))
    }

    @Test("Deep nesting reads up to the limit and is refused past it: catches a server crashing the app with nested replies")
    func deepNesting() throws {
        let depth = RESPParser.maximumDepth
        let deep = String(repeating: "*1\r\n", count: depth - 1) + ":1\r\n"
        var value = try #require(try values(deep).first)
        var levels = 0
        while case .array(let elements) = value, let inner = elements.first {
            levels += 1
            value = inner
        }
        #expect(levels == depth - 1)
        #expect(value == .integer(1))
        let tooDeep = String(repeating: "*1\r\n", count: depth + 1) + ":1\r\n"
        #expect(parseError(tooDeep)?.reason == "replies nested more than \(depth) levels deep")
    }

    // MARK: Attributes and streams

    @Test("Attributes are read and dropped, at the top and inside aggregates: catches an attribute taken for the reply")
    func attributes() throws {
        #expect(try values("|1\r\n+key-popularity\r\n%2\r\n$1\r\na\r\n,0.1923\r\n$1\r\nb\r\n,0.0012\r\n*2\r\n:2039123\r\n:9543892\r\n")
            == [.array([.integer(2_039_123), .integer(9_543_892)])])
        #expect(try values("*3\r\n:1\r\n|1\r\n+note\r\n+x\r\n:2\r\n:3\r\n") == [.array([.integer(1), .integer(2), .integer(3)])])
        #expect(try values("|0\r\n+OK\r\n") == [.simple("OK")])
    }

    @Test("Streamed strings and aggregates read whole: catches RESP3's streamed forms refused or cut short")
    func streamed() throws {
        #expect(try values("$?\r\n;4\r\nHell\r\n;5\r\no wor\r\n;1\r\nd\r\n;0\r\n") == [.bulk("Hello word")])
        #expect(try values("*?\r\n:1\r\n:2\r\n:3\r\n.\r\n") == [.array([.integer(1), .integer(2), .integer(3)])])
        #expect(try values("~?\r\n+a\r\n.\r\n") == [.set([.simple("a")])])
        #expect(try values("%?\r\n+a\r\n:1\r\n+b\r\n:2\r\n.\r\n")
            == [.map([RedisPair(key: .simple("a"), value: .integer(1)), RedisPair(key: .simple("b"), value: .integer(2))])])
        #expect(try values("*?\r\n.\r\n") == [.array([])])
    }

    // MARK: Malformed input

    @Test("Bytes that aren't RESP are refused with a reason: catches a garbled reply read as something else", arguments: [
        ("?what\r\n", "an unknown reply type ‘?’"),
        (":12a\r\n", "an integer that isn’t a 64-bit number: “12a”"),
        (":99999999999999999999\r\n", "an integer that isn’t a 64-bit number: “99999999999999999999”"),
        ("$-2\r\n", "a bulk string with the negative length -2"),
        ("$x\r\n", "a bulk string whose length isn’t a number: “x”"),
        ("$3\r\nabcd\r\n", "a string longer than its length said"),
        ("%-1\r\n", "an aggregate with the negative length -1"),
        ("_x\r\n", "a null (_) followed by “x”"),
        (",abc\r\n", "a double that isn’t a number: “abc”"),
        ("#x\r\n", "a boolean that isn’t t or f: “x”"),
        ("(12.5\r\n", "a big number that isn’t digits: “12.5”"),
        ("=3\r\nabc\r\n", "a verbatim string without its three-letter format"),
        (";3\r\nabc\r\n", "a string chunk (;) outside a streamed string"),
        (".\r\n", "an end marker (.) outside a streamed aggregate"),
        (">?\r\n", "a streamed push, which RESP3 doesn’t have"),
        ("$?\r\n:1\r\n", "a value inside a streamed string, where only chunks (;) belong"),
        ("%?\r\n+a\r\n.\r\n", "a streamed map with a key but no value"),
    ])
    func malformed(_ text: String, _ reason: String) {
        #expect(parseError(text)?.reason == reason)
    }

    @Test("A value that hasn't fully arrived waits for more bytes: catches half a reply read as a whole one", arguments: [
        "+OK", "+OK\r", "$5\r\nhel", "$5\r\nhello\r", "*2\r\n:1\r\n", "%1\r\n+k\r\n", "|1\r\n+a\r\n+b\r\n", "$?\r\n;2\r\nab\r\n", ",1.5",
    ])
    func incomplete(_ text: String) throws {
        var parser = RESPParser()
        parser.append(Array(text.utf8))
        #expect(try parser.next() == nil)
    }

    // MARK: Writing

    @Test("Commands are written as arrays of bulk strings, binary arguments as they are: catches arguments joined or escaped")
    func commands() {
        let bytes = RESPEncoder.commands([RedisCommand("SET", "key", RedisArgument(Data([0x00, 0x0D, 0x0A]))), RedisCommand("PING")])
        var expected = Array("*3\r\n$3\r\nSET\r\n$3\r\nkey\r\n$3\r\n".utf8) + [0x00, 0x0D, 0x0A]
        expected += Array("\r\n*1\r\n$4\r\nPING\r\n".utf8)
        #expect(bytes == expected)
        #expect(RESPEncoder.commands([RedisCommand("ECHO", "")]) == Array("*2\r\n$4\r\nECHO\r\n$0\r\n\r\n".utf8))
    }

    @Test("Replies written in RESP3 read back the same: catches the scripted server and the reader disagreeing")
    func repliesRoundTripRESP3() throws {
        for value in Self.streamValues + [.double(.infinity), .double(-.infinity), .error(RedisError(message: "ERR line\nbreak"))] {
            #expect(try values(RESPEncoder.reply(value, protocol: .resp3), pieces: [1 << 20]) == [value])
        }
    }

    @Test("Replies written in RESP2 become what a RESP2 server sends: catches maps, sets, doubles and booleans sent as RESP3 to RESP2 clients")
    func repliesInRESP2() throws {
        func written(_ value: RedisValue) throws -> RedisValue? {
            try values(RESPEncoder.reply(value, protocol: .resp2), pieces: [1 << 20]).first
        }
        #expect(try written(.map([RedisPair(key: .bulk("a"), value: .integer(1))])) == .array([.bulk("a"), .integer(1)]))
        #expect(try written(.set([.bulk("x")])) == .array([.bulk("x")]))
        #expect(try written(.push([.bulk("message")])) == .array([.bulk("message")]))
        #expect(try written(.double(2.5)) == .bulk("2.5"))
        #expect(try written(.boolean(true)) == .integer(1))
        #expect(try written(.null) == .null)
        #expect(try written(.verbatim(format: "txt", text: "hi")) == .bulk("hi"))
        #expect(try written(.bigNumber("123")) == .bulk("123"))
    }
}
