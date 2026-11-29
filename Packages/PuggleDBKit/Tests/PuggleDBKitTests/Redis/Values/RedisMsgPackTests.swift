import Foundation
import Testing
@testable import PuggleDBKit

/// MessagePack read against the specification’s examples and a real encoder’s output, written back in its smallest
/// encodings, and the LZ4 extensions .NET apps use.
@Suite("Redis MessagePack", .timeLimit(.minutes(1)))
struct RedisMsgPackTests {
    private func decode(_ bytes: [UInt8]) throws -> RedisJSONNode {
        try RedisMsgPack.decode(bytes)
    }

    @Test("The specification’s example reads as its object")
    func specificationExample() throws {
        let bytes: [UInt8] = [0x82, 0xA7] + Array("compact".utf8) + [0xC3, 0xA6] + Array("schema".utf8) + [0x00]
        #expect(try decode(bytes) == .object([.init("compact", .bool(true)), .init("schema", .number("0"))]))
        #expect(try RedisMsgPack.encode(try decode(bytes)) == Data(bytes))
    }

    @Test("A real encoder’s output reads with every value exact, unsigned and signed 64-bit extremes included")
    func realSample() throws {
        let node = try decode(try RedisFormatFixtures.bytes("MessagePack/sample.msgpack"))
        #expect(node["name"] == .string("Biscuit"))
        #expect(node["age"] == .number("3"))
        #expect(node["weight"] == .number("8.25"))
        #expect(node["good"] == .bool(true))
        #expect(node["bad"] == .bool(false))
        #expect(node["nothing"] == .null)
        #expect(node["toys"] == .array([.string("ball"), .string("rope")]))
        #expect(node.at("owner.since") == .number("2019"))
        #expect(node["negative"] == .number("-33"))
        #expect(node["big"] == .number("18446744073709551615"))
        #expect(node["small"] == .number("-9223372036854775808"))
        #expect(node["photo"] == .object([.init("@bin", .string(#"\x89"# + "PNG\u{0}\u{1}"))]))
        #expect(node["unicode"] == .string("pug ☕"))
        #expect(node.children.map(\.label) == ["name", "age", "weight", "good", "bad", "nothing", "toys", "owner", "negative", "big", "small",
                                               "photo", "unicode"])
    }

    @Test("Every header size reads: catches 16-bit and 32-bit strings, arrays, maps and binary misread")
    func headerSizes() throws {
        let node = try decode(try RedisFormatFixtures.bytes("MessagePack/sizes.msgpack"))
        #expect(node["str8"] == .string(String(repeating: "x", count: 40)))
        #expect(node["str16"] == .string(String(repeating: "y", count: 300)))
        #expect(node["array16"] == .array((0..<20).map { .number(String($0)) }))
        #expect(node["map16"]?.count == 20)
        #expect(node["bin8"] == .object([.init("@bin", .string("\u{1}\u{1}\u{1}"))]))
        #expect(node["bin16"] == .object([.init("@bin", .string(String(repeating: "\u{2}", count: 300)))]))
        let ints = ["0", "127", "128", "255", "256", "65535", "65536", "4294967295", "4294967296", "-1", "-32", "-33", "-128", "-129", "-32768", "-32769",
                    "-2147483648", "-2147483649"]
        #expect(node["ints"] == .array(ints.map { .number($0) }))
        // 32-bit headers, written by hand.
        let str32: [UInt8] = [0xDB, 0, 0, 0, 3] + Array("pug".utf8)
        #expect(try decode(str32) == .string("pug"))
        #expect(try decode([0xC6, 0, 0, 0, 2, 0xFF, 0x00]) == .object([.init("@bin", .string(#"\xff"# + "\u{0}"))]))
        #expect(try decode([0xDD, 0, 0, 0, 2, 0x01, 0xC0]) == .array([.number("1"), .null]))
        #expect(try decode([0xDF, 0, 0, 0, 1, 0xA1, 0x6B, 0xC3]) == .object([.init("k", .bool(true))]))
        #expect(try decode([0xCF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]) == .number("18446744073709551615"))
        #expect(try decode([0xD3, 0x80, 0, 0, 0, 0, 0, 0, 0]) == .number("-9223372036854775808"))
    }

    @Test("Floats keep their size’s shortest digits")
    func floats() throws {
        #expect(try decode(try RedisFormatFixtures.bytes("MessagePack/single-floats.msgpack")) == .array([.number("1.5"), .number("0.1"), .number("-2.0")]))
        #expect(try decode([0xCB, 0x7F, 0xF8, 0, 0, 0, 0, 0, 0]) == .number("NaN"))
        #expect(try decode([0xCB, 0xFF, 0xF0, 0, 0, 0, 0, 0, 0]) == .number("-Infinity"))
    }

    @Test("Timestamps of every size read as UTC dates, and other extensions show their type and bytes")
    func extensions() throws {
        let dates = ["2025-11-28T16:05:09Z", "2025-11-28T16:05:09.250Z", "1969-12-31T23:59:59.500Z", "2603-10-11T11:33:20.000000001Z"]
        #expect(try decode(try RedisFormatFixtures.bytes("MessagePack/timestamps.msgpack"))
            == .array(dates.map { .object([.init("@timestamp", .string($0))]) }))
        #expect(try decode(try RedisFormatFixtures.bytes("MessagePack/ext.msgpack"))
            == .object([.init("@ext", .number("5")), .init("@data", .string("\u{1}\u{2}\u{3}"))]))
        #expect(throws: RedisFormatProblem.self) { try decode([0xD4, 0xFF, 0x00]) }
    }

    @Test("Map keys that aren’t strings become member names")
    func mapKeys() throws {
        let bytes: [UInt8] = [0x84, 0x01, 0xA3] + Array("one".utf8) + [0xC0, 0x01, 0xC3, 0x02, 0x92, 0x01, 0x02, 0x03]
        #expect(try decode(bytes) == .object([.init("1", .string("one")), .init("null", .number("1")), .init("true", .number("2")),
                                              .init("[1,2]", .number("3"))]))
    }

    @Test("Bytes that aren’t MessagePack are refused with the reason: catches plain text shown as a number and garbage", arguments: [
        ([UInt8](), "it’s empty"),
        ([0xC1], "byte 0xc1 at offset 0 is never used in MessagePack"),
        ([0x92, 0x01], "an array says it has 2 elements, more than the bytes left"),
        ([0x92, 0x01, 0xA5, 0x61], "it ends too soon"),
        (Array("hello".utf8), "there are 4 more bytes after the end of the value"),
        ([0xDD, 0xFF, 0xFF, 0xFF, 0xFF, 0x01], "an array says it has 4294967295 elements, more than the bytes left"),
        ([0xDF, 0xFF, 0xFF, 0xFF, 0xFF], "a map says it has 4294967295 entries, more than the bytes left"),
        ([0xDB, 0xFF, 0xFF, 0xFF, 0xFF], "it ends too soon"),
    ])
    func problems(_ bytes: [UInt8], _ reason: String) {
        #expect(throws: RedisFormatProblem(reason)) { try decode(bytes) }
    }

    @Test("Deep nesting is refused, not followed until the stack runs out")
    func deepNesting() {
        #expect(throws: RedisFormatProblem.tooDeep) { try decode(Array(repeating: 0x91, count: 100_000) + [0xC0]) }
        #expect((try? decode(Array(repeating: 0x91, count: 200) + [0xC0])) != nil)
    }

    // MARK: Writing

    @Test("Whole numbers are written in their smallest encoding, unsigned from 0 up and signed below", arguments: [
        ("0", [0x00]), ("127", [0x7F]), ("128", [0xCC, 0x80]), ("255", [0xCC, 0xFF]), ("256", [0xCD, 0x01, 0x00]), ("65535", [0xCD, 0xFF, 0xFF]),
        ("65536", [0xCE, 0x00, 0x01, 0x00, 0x00]), ("4294967296", [0xCF, 0, 0, 0, 1, 0, 0, 0, 0]), ("18446744073709551615", [0xCF] + [UInt8](repeating: 0xFF, count: 8)),
        ("-1", [0xFF]), ("-32", [0xE0]), ("-33", [0xD0, 0xDF]), ("-128", [0xD0, 0x80]), ("-129", [0xD1, 0xFF, 0x7F]), ("-32769", [0xD2, 0xFF, 0xFF, 0x7F, 0xFF]),
        ("-2147483649", [0xD3, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F, 0xFF, 0xFF, 0xFF]), ("-0", [0x00]),
    ] as [(String, [UInt8])])
    func integers(_ text: String, _ bytes: [UInt8]) throws {
        #expect(try RedisMsgPack.encode(.number(text)) == Data(bytes))
    }

    @Test("Strings, arrays and maps get the shortest header at each boundary")
    func headers() throws {
        func header(_ node: RedisJSONNode) throws -> [UInt8] { Array(try RedisMsgPack.encode(node).prefix(5)) }
        #expect(try header(.string(String(repeating: "a", count: 31))).first == 0xBF)
        #expect(try header(.string(String(repeating: "a", count: 32))).prefix(2) == [0xD9, 32])
        #expect(try header(.string(String(repeating: "a", count: 256))).prefix(3) == [0xDA, 0x01, 0x00])
        #expect(try header(.string(String(repeating: "a", count: 65536))) == [0xDB, 0x00, 0x01, 0x00, 0x00])
        #expect(try header(.array(Array(repeating: .null, count: 15))).first == 0x9F)
        #expect(try header(.array(Array(repeating: .null, count: 16))).prefix(3) == [0xDC, 0x00, 0x10])
        #expect(try header(.array(Array(repeating: .null, count: 65536))) == [0xDD, 0x00, 0x01, 0x00, 0x00])
        #expect(try header(.object((0..<15).map { .init(String($0), .null) })).first == 0x8F)
        #expect(try header(.object((0..<16).map { .init(String($0), .null) })).prefix(3) == [0xDE, 0x00, 0x10])
        #expect(try RedisMsgPack.encode(.number("1.5")) == Data([0xCB, 0x3F, 0xF8, 0, 0, 0, 0, 0, 0]))
        #expect(try RedisMsgPack.encode(.number("NaN")).first == 0xCB)
        #expect(try RedisMsgPack.encode(.number("-Infinity")) == Data([0xCB, 0xFF, 0xF0, 0, 0, 0, 0, 0, 0]))
    }

    @Test("Numbers past 64 bits are refused rather than rounded: catches big integers silently changed")
    func bigIntegers() {
        for text in ["18446744073709551616", "-9223372036854775809", "123456789012345678901234567890"] {
            #expect {
                try RedisMsgPack.encode(.number(text))
            } throws: { ($0 as? RedisFormatError)?.kind == .unrepresentable }
        }
    }

    @Test("Canonical MessagePack round-trips byte for byte through the editor: catches values re-encoded differently on save")
    func roundTrips() throws {
        var random = RedisFormatTestRandom(seed: 7)
        func tree(_ depth: Int) -> RedisJSONNode {
            switch Int.random(in: 0..<(depth > 3 ? 5 : 7), using: &random) {
            case 0: return .null
            case 1: return .bool(Bool.random(using: &random))
            case 2: return .integer(Int64.random(in: Int64.min...Int64.max, using: &random) >> UInt64.random(in: 0..<63, using: &random))
            case 3: return .float(Double(bitPattern: UInt64.random(in: 0...UInt64.max, using: &random)))
            case 4: return .string(String((0..<Int.random(in: 0..<40, using: &random)).map { _ in Character(Unicode.Scalar(UInt8.random(in: 32...126, using: &random))) }) + "é")
            case 5: return .array((0..<Int.random(in: 0..<20, using: &random)).map { _ in tree(depth + 1) })
            default: return .object((0..<Int.random(in: 0..<20, using: &random)).map { _ in .init(String(Int.random(in: 0..<50, using: &random)), tree(depth + 1)) })
            }
        }
        for _ in 0..<300 {
            let bytes = try RedisMsgPack.encode(tree(0))
            let value = RedisValueFormat.messagePack.decode(bytes)
            #expect(try RedisValueFormat.messagePack.encode(try #require(value.editText)) == bytes)
            #expect(RedisValueFormat.messagePack.editCheck(for: bytes) == .exact)
        }
        for name in ["sample", "sizes", "timestamps", "ext"] {
            #expect(RedisValueFormat.messagePack.editCheck(for: try RedisFormatFixtures.data("MessagePack/\(name).msgpack")) == .exact, "\(name)")
        }
        // 32-bit floats come back as 64-bit ones, and LZ4 blocks come back expanded.
        #expect(RedisValueFormat.messagePack.editCheck(for: try RedisFormatFixtures.data("MessagePack/single-floats.msgpack")) == .rewrites)
        #expect(RedisValueFormat.messagePack.editCheck(for: try RedisFormatFixtures.data("MessagePack/lz4-block.msgpack")) == .rewrites)
    }

    @Test("Text that isn’t JSON can’t be saved as MessagePack, and the app may offer to save it as text")
    func savingText() throws {
        #expect(try RedisValueFormat.messagePack.encode(#"{"a": [1, 2.5, "x", null, NaN]}"#)
            == Data([0x81, 0xA1, 0x61, 0x95, 0x01, 0xCB, 0x40, 0x04, 0, 0, 0, 0, 0, 0, 0xA1, 0x78, 0xC0, 0xCB, 0x7F, 0xF8, 0, 0, 0, 0, 0, 0]))
        #expect {
            try RedisValueFormat.messagePack.encode("not json")
        } throws: { ($0 as? RedisFormatError)?.kind == .syntax && ($0 as? RedisFormatError)?.format == .messagePack }
        let failed = RedisValueFormat.messagePack.decode(Data("plain".utf8))
        #expect(failed.failure?.rawText == "plain")
        #expect(failed.editText == "plain")
    }

    @Test("Binary, extensions and timestamps write back from their markers in the shortest form: catches bytes saved as text when a value is edited")
    func markers() throws {
        func encode(_ json: String) throws -> [UInt8] { [UInt8](try RedisValueFormat.messagePack.encode(json)) }
        #expect(try encode(#"{"@bin":"\\xff\\x00pug"}"#) == [0xC4, 0x05, 0xFF, 0x00, 0x70, 0x75, 0x67])
        #expect(try encode(#"{"@bin":"x"}"#) == [0xC4, 0x01, 0x78])
        #expect(try encode(#"{"@ext":-5,"@data":"\\x01\\x02\\x03\\x04"}"#) == [0xD6, 0xFB, 0x01, 0x02, 0x03, 0x04])
        #expect(try encode(#"{"@ext":7,"@data":"abc"}"#) == [0xC7, 0x03, 0x07, 0x61, 0x62, 0x63])
        #expect(try encode(#"{"@timestamp":"1970-01-01T00:00:01Z"}"#) == [0xD6, 0xFF, 0, 0, 0, 1])
        #expect(try encode(#"{"@timestamp":"1970-01-01T00:00:01.5Z"}"#) == [0xD7, 0xFF, 0x77, 0x35, 0x94, 0x00, 0, 0, 0, 1])
        #expect(try encode(#"{"@timestamp":"1969-12-31T23:59:59Z"}"#) == [0xC7, 0x0C, 0xFF, 0, 0, 0, 0] + [UInt8](repeating: 0xFF, count: 8))
        // Objects that only look a little like markers stay maps.
        #expect(try encode(#"{"@bin":1}"#) == [0x81, 0xA4, 0x40, 0x62, 0x69, 0x6E, 0x01])
        #expect(try encode(#"{"@ext":300,"@data":""}"#).first == 0x82)
        #expect(throws: RedisFormatError.self) { try encode(#"{"@bin":"stray \\q"}"#) }
        #expect(throws: RedisFormatError.self) { try encode(#"{"@timestamp":"yesterday"}"#) }
    }

    // MARK: LZ4 extensions

    @Test("The .NET LZ4 extensions expand in place: one block (99) and a block array (98) both read as the value they hold")
    func lz4Extensions() throws {
        let inner = try decode(try RedisFormatFixtures.bytes("MessagePack/lz4-inner.msgpack"))
        #expect(inner["name"] == .string("Biscuit"))
        #expect(try decode(try RedisFormatFixtures.bytes("MessagePack/lz4-block.msgpack")) == inner)
        #expect(try decode(try RedisFormatFixtures.bytes("MessagePack/lz4-block-array.msgpack")) == inner)
    }

    @Test("A block extension with a four-byte size reads too, and one that would expand past 100 MB or is damaged shows as an extension")
    func lz4ExtensionVariants() throws {
        let innerBytes = try RedisFormatFixtures.bytes("MessagePack/lz4-inner.msgpack")
        let real = try RedisFormatFixtures.bytes("MessagePack/lz4-block.msgpack")
        // Real layout: C7 <length> 63 D2 <size: 4 bytes> <block>. Inline layout: <size: 4 bytes> <block>.
        let block = Array(real[8...])
        let size = UInt32(innerBytes.count)
        let payload: [UInt8] = [UInt8(size >> 24), UInt8(size >> 16 & 0xFF), UInt8(size >> 8 & 0xFF), UInt8(size & 0xFF)] + block
        let inline: [UInt8] = [0xC7, UInt8(payload.count), 0x63] + payload
        #expect(try decode(inline) == (try decode(innerBytes)))
        // 200,000,000 bytes is past the 100 MB allowance.
        let huge: [UInt8] = [0xC7, 0x07, 0x63, 0xD2, 0x0B, 0xEB, 0xC2, 0x00, 0x00, 0x00]
        #expect(try decode(huge)["@ext"] == .number("99"))
        var damaged = real
        damaged[damaged.count - 1] ^= 0xFF
        damaged[10] = 0xFF
        #expect((try? decode(damaged))?["@ext"] == .number("99"))
    }
}
