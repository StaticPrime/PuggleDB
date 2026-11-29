import Foundation
import Testing
@testable import PuggleDBKit

/// PHP’s serialize format read and written back, checked against PHP’s own output.
@Suite("Redis PHP serialization", .timeLimit(.minutes(1)))
struct RedisPHPSerialTests {
    private func decode(_ text: String) throws -> RedisJSONNode {
        try RedisPHPSerial.decode(Array(text.utf8))
    }

    static let fixtures = ["null.txt", "scalars.txt", "list.txt", "assoc.txt", "object.txt", "std.txt", "enum.txt", "legacy.txt", "nested.txt",
                           "object-references.txt", "references.txt"]

    @Test("Everything PHP serialized reads and writes back byte for byte: catches a value PuggleDB can show but not save unchanged",
          arguments: fixtures)
    func roundTrips(_ name: String) throws {
        let data = try RedisFormatFixtures.data("PHP/" + name)
        let value = RedisValueFormat.phpSerialized.decode(data)
        #expect(value.failure == nil)
        #expect(try RedisValueFormat.phpSerialized.encode(try #require(value.editText)) == data)
        #expect(RedisValueFormat.phpSerialized.editCheck(for: data) == .exact)
    }

    @Test("Values read as the tree they hold")
    func trees() throws {
        let scalars = try RedisPHPSerial.decode(try RedisFormatFixtures.bytes("PHP/scalars.txt"))
        let expected: [RedisJSONNode] = [.null, .bool(true), .bool(false), .number("0"), .number("-7"), .number("42"), .number("9223372036854775807"),
                                         .number("-9223372036854775808"), .number("0.1"), .number("1.0"), .number("-0.0"), .number("1e+100"),
                                         .number("1.5e-07"), .number("Infinity"), .number("-Infinity"), .number("NaN"), .string(""), .string("héllo ☕"),
                                         .object([.init("@bytes", .string("bin\u{0}" + #"\xff"#))])]
        #expect(scalars == .array(expected))
        #expect(try RedisPHPSerial.decode(try RedisFormatFixtures.bytes("PHP/assoc.txt")).children.map(\.label) == ["name", "age", "toys", "5", "-3", "007"])
        #expect(try RedisPHPSerial.decode(try RedisFormatFixtures.bytes("PHP/object.txt")) == .object([
            .init("@class", .string("Pug")), .init("name", .string("Biscuit")), .init("\u{0}*\u{0}age", .number("3")), .init("\u{0}Pug\u{0}secret", .string("naps")),
        ]))
        #expect(try RedisPHPSerial.decode(try RedisFormatFixtures.bytes("PHP/references.txt")) == .array([.array([.number("1")]), .object([.init("@R", .number("2"))])]))
        #expect(try RedisPHPSerial.decode(try RedisFormatFixtures.bytes("PHP/object-references.txt"))[1] == .object([.init("@r", .number("2"))]))
        #expect(try RedisPHPSerial.decode(try RedisFormatFixtures.bytes("PHP/legacy.txt")) == .object([.init("@class", .string("Legacy")),
                                                                                                         .init("@serialized", .string("pug:3"))]))
        #expect(try RedisPHPSerial.decode(try RedisFormatFixtures.bytes("PHP/enum.txt")) == .object([.init("@enum", .string("Suit:Hearts"))]))
    }

    @Test("Floats are written exactly as PHP writes them, for 4,000 doubles PHP serialized: catches 1.0 saved as an integer or exponents written differently")
    func floatsMatchPHP() throws {
        var checked = 0
        for line in try RedisFormatFixtures.text("PHP/floats.txt").split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            let bits = try #require(UInt64(parts[0], radix: 16))
            let expected = String(parts[1])
            let value = Double(bitPattern: bits)
            #expect("d:" + RedisPHPSerial.phpFloat(value) + ";" == expected, "\(value)")
            // Reading PHP’s text and writing it back gives the same text.
            let node = try decode(expected)
            #expect(String(decoding: try RedisPHPSerial.encode(node), as: UTF8.self) == expected)
            checked += 1
        }
        #expect(checked == 4000)
    }

    @Test("JSON saved as PHP matches PHP’s own serialize of the decoded JSON: catches keys or floats written differently from PHP")
    func jsonMatchesPHP() throws {
        for line in try RedisFormatFixtures.text("PHP/json.txt").split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1)
            let json = String(decoding: try #require(Data(base64Encoded: String(parts[0]))), as: UTF8.self)
            #expect(String(decoding: try RedisValueFormat.phpSerialized.encode(json), as: UTF8.self) == String(parts[1]), "\(json)")
        }
    }

    @Test("Integers keep every digit both ways: catches big integers rounded")
    func bigIntegers() throws {
        #expect(try decode("i:123456789012345678901234567890;") == .number("123456789012345678901234567890"))
        #expect(try RedisValueFormat.phpSerialized.encode("[123456789012345678901234567890, -98765432109876543210]")
            == Data("a:2:{i:0;i:123456789012345678901234567890;i:1;i:-98765432109876543210;}".utf8))
        #expect(try decode("i:+007;") == .number("7"))
        #expect(try decode("i:-0;") == .number("0"))
    }

    @Test("Markers write back as the objects, enum cases and references they stand for")
    func markers() throws {
        func encode(_ json: String) throws -> String { String(decoding: try RedisValueFormat.phpSerialized.encode(json), as: UTF8.self) }
        #expect(try encode(#"{"@class":"Pug","name":"Biscuit","age":3}"#) == #"O:3:"Pug":2:{s:4:"name";s:7:"Biscuit";s:3:"age";i:3;}"#)
        #expect(try encode(#"{"@class":"Legacy","@serialized":"pug:3"}"#) == #"C:6:"Legacy":5:{pug:3}"#)
        #expect(try encode(#"{"@enum":"Suit:Hearts"}"#) == #"E:11:"Suit:Hearts";"#)
        #expect(try encode(#"[{"@r":1},{"@R":2}]"#) == "a:2:{i:0;r:1;i:1;R:2;}")
        #expect(try encode(#"{"@r":"x"}"#) == #"a:1:{s:2:"@r";s:1:"x";}"#)
        #expect(try encode(#"{"0":"a","1":"b","-5":"c","05":"d","-0":"e","9223372036854775808":"f"}"#)
            == #"a:6:{i:0;s:1:"a";i:1;s:1:"b";i:-5;s:1:"c";s:2:"05";s:1:"d";s:2:"-0";s:1:"e";s:19:"9223372036854775808";s:1:"f";}"#)
        #expect(try encode(#"[NaN, Infinity, -Infinity, 1.0, 2]"#) == "a:5:{i:0;d:NAN;i:1;d:INF;i:2;d:-INF;i:3;d:1;i:4;i:2;}")
        #expect(try encode(#""héllo""#) == #"s:6:"héllo";"#)
    }

    @Test("Escaped S strings and byte strings that aren’t UTF-8 read, the latter with escapes")
    func strings() throws {
        #expect(try decode(#"S:3:"\61bc";"#) == .string("abc"))
        let binary = Array("s:2:\"".utf8) + [0xFF, 0xFE] + Array("\";".utf8)
        #expect(try RedisPHPSerial.decode(binary) == .object([.init("@bytes", .string(#"\xff\xfe"#))]))
        #expect(try RedisPHPSerial.encode(try RedisPHPSerial.decode(binary)) == Data(binary))
        #expect(throws: RedisFormatError.self) { try RedisValueFormat.phpSerialized.encode(#"{"@bytes":"\\q"}"#) }
        #expect(try decode("s:5:\"a\nb\"c\";") == .string("a\nb\"c"))
        #expect(try decode("N;\n") == .null)
    }

    @Test("Text that isn’t serialized PHP is refused with the reason", arguments: [
        ("", "it’s empty"),
        ("s:5:\"abc\";", "a string at offset 5 isn’t 5 bytes long, as it says"),
        ("i:12", "it ends too soon"),
        ("x:1;", "a serialized value can’t start with “x” (at offset 0)"),
        ("N;N;", "there’s more after the end of the value, at offset 2"),
        ("a:1:{N;N;}", "a key at offset 5 isn’t an integer or a string"),
        ("b:yes;", "a boolean at offset 0 isn’t 0 or 1"),
        ("d:1.5.5;", "a float at offset 0 isn’t a number"),
        ("a:99999:{}", "an array says it has 99999 entries, more than the bytes left"),
    ])
    func problems(_ text: String, _ reason: String) {
        #expect(throws: RedisFormatProblem(reason)) { try decode(text) }
    }

    @Test("Integer keys follow PHP’s rule")
    func integerKeys() {
        for key in ["0", "1", "-1", "9223372036854775807", "-9223372036854775808", "42"] { #expect(RedisPHPSerial.isIntegerKey(key), "\(key)") }
        for key in ["", "-", "-0", "01", "1.0", "1e3", " 1", "9223372036854775808", "abc", "+1"] { #expect(!RedisPHPSerial.isIntegerKey(key), "\(key)") }
    }

    @Test("Deep nesting is decoded on a large stack, and refused past the limit")
    func deepNesting() throws {
        let deep = String(repeating: "a:1:{i:0;", count: 200) + "N;" + String(repeating: "}", count: 200)
        let node = try decode(deep)
        #expect(node.depth == 201)
        #expect(String(decoding: try RedisPHPSerial.encode(node), as: UTF8.self) == deep)
        let tooDeep = String(repeating: "a:1:{i:0;", count: 300) + "N;" + String(repeating: "}", count: 300)
        #expect(throws: RedisFormatProblem.tooDeep) { try decode(tooDeep) }
    }
}
