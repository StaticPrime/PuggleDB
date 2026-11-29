import Foundation
import Testing
@testable import PuggleDBKit

/// Protocol Buffers messages read without their schema.
@Suite("Redis Protocol Buffers", .timeLimit(.minutes(1)))
struct RedisProtobufTests {
    private func decode(_ bytes: [UInt8]) throws -> RedisJSONNode {
        try RedisProtobuf.decode(bytes)
    }

    @Test("A real message reads by field number: nested and repeated messages, strings, packed numbers, maps, every wire type")
    func realMessage() throws {
        let kennel = try decode(try RedisFormatFixtures.bytes("Protobuf/kennel.pb"))
        #expect(kennel.children.map(\.label) == ["1", "2"])
        #expect(kennel["2"] == .string("Montréal"))
        #expect(kennel["1"]?.count == 2)
        let biscuit = try #require(kennel.at("1.0"))
        #expect(biscuit.children.map(\.label) == (1...15).map(String.init))
        #expect(biscuit["1"] == .string("Biscuit"))
        #expect(biscuit["2"] == .number("3"))
        #expect(biscuit["3"] == .number("8.25"))
        #expect(biscuit["4"] == .number("1"))
        #expect(biscuit["5"] == .array([.string("ball"), .string("rope")]))
        #expect(biscuit["6"] == .object([.init("1", .string("Sam")), .init("2", .number("2019"))]))
        #expect(biscuit["7"] == .number("3")) // sint32 −2, zigzag-encoded
        #expect(biscuit["8"] == .number("42"))
        #expect(biscuit["9"] == .number("1.5"))
        #expect(biscuit["10"] == .string("\u{1}\u{2}" + #"\xac"# + "\u{2}")) // packed 1, 2, 300
        #expect(biscuit["11"] == .string(#"\x89"# + "PNG\u{0}\u{1}"))
        #expect(biscuit["12"] == .number("-5"))
        #expect(biscuit["13"] == .object([.init("1", .string("naps")), .init("2", .number("12"))]))
        #expect(biscuit["14"] == .number("-1234567890123"))
        #expect(biscuit["15"] == .number("-1")) // the largest uint64 has every bit set, which reads as −1
        #expect(kennel.at("1.1") == .object([.init("1", .string("Waffle")), .init("2", .number("1"))]))
        #expect(try decode(try RedisFormatFixtures.bytes("Protobuf/owner.pb")) == .object([.init("1", .string("Sam")), .init("2", .number("2019"))]))
    }

    /// A message of one field.
    private static func field(_ number: String, _ value: RedisJSONNode) -> RedisJSONNode {
        .object([RedisJSONNode.Member(number, value)])
    }

    static let wireSamples: [(bytes: [UInt8], node: RedisJSONNode)] = {
        var samples: [(bytes: [UInt8], node: RedisJSONNode)] = []
        samples.append(([0x08, 0x96, 0x01], field("1", .number("150"))))
        samples.append(([0x08] + [UInt8](repeating: 0xFF, count: 9) + [0x01], field("1", .number("-1"))))
        samples.append(([0x0D, 0x00, 0x00, 0xC0, 0x3F], field("1", .number("1.5"))))
        samples.append(([0x0D, 0x01, 0x00, 0x00, 0x00], field("1", .number("1"))))
        samples.append(([0x09, 0, 0, 0, 0, 0, 0, 0x04, 0x40], field("1", .number("2.5"))))
        samples.append(([0x09, 0x2A, 0, 0, 0, 0, 0, 0, 0], field("1", .number("42"))))
        samples.append(([0x12, 0x03, 0x70, 0x75, 0x67], field("2", .string("pug"))))
        samples.append(([0x12, 0x00], field("2", .string(""))))
        samples.append(([0x12, 0x02, 0x08, 0x01], field("2", field("1", .number("1")))))
        samples.append(([0x12, 0x02, 0xFF, 0xFE], field("2", .string(#"\xff\xfe"#))))
        let repeated: RedisJSONNode = .object([RedisJSONNode.Member("1", .array([.number("1"), .number("2"), .number("4")])),
                                               RedisJSONNode.Member("2", .number("3"))])
        samples.append(([0x08, 0x01, 0x08, 0x02, 0x10, 0x03, 0x08, 0x04], repeated))
        samples.append(([0x1B, 0x08, 0x05, 0x1C], field("3", field("1", .number("5")))))
        return samples
    }()

    @Test("Wire types read as what they most likely hold: varints signed, floats when the bits make one, groups as messages",
          arguments: wireSamples.indices)
    func wireTypes(_ index: Int) throws {
        let sample = Self.wireSamples[index]
        #expect(try decode(sample.bytes) == sample.node)
    }

    @Test("Bytes that aren’t a message are refused with the reason", arguments: [
        ([UInt8](), "it’s empty"),
        ([0x0F], "wire type 7 at offset 0 doesn’t exist"),
        ([0x00, 0x01], "field number 0 at offset 0 isn’t allowed"),
        ([0x12, 0x05, 0x70], "a field at offset 0 is longer than the bytes left"),
        ([0x08], "it ends too soon"),
        ([0x08, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01], "a varint is longer than 64 bits"),
        ([0x0C], "a group ends at offset 0 where none started"),
        ([0x0B, 0x08, 0x01], "a group isn’t ended"),
    ] as [([UInt8], String)])
    func problems(_ bytes: [UInt8], _ reason: String) {
        #expect(throws: RedisFormatProblem(reason)) { try decode(bytes) }
    }

    @Test("Printable text inside a message stays text even when it would also read as a message: catches short strings shown as numbers")
    func textBeforeMessages() throws {
        // “hi” is 68 69, which also reads as field 13 holding the varint 105.
        #expect(try decode([0x0A, 0x02, 0x68, 0x69]) == .object([.init("1", .string("hi"))]))
    }

    @Test("Messages nested deeper than the limit are refused without exhausting the stack, and ones within it read")
    func deepNesting() throws {
        func nested(_ levels: Int) -> [UInt8] {
            var message: [UInt8] = [0x08, 0x01]
            for _ in 0..<levels {
                var length = message.count
                var prefix: [UInt8] = [0x0A]
                repeat {
                    prefix.append(UInt8(length & 0x7F) | (length >= 0x80 ? 0x80 : 0))
                    length >>= 7
                } while length > 0
                message = prefix + message
            }
            return message
        }
        #expect(try decode(nested(100)).depth == 102)
        var message: [UInt8] = [0x08, 0x01]
        for _ in 0..<300 {
            var length = message.count
            var prefix: [UInt8] = [0x0A]
            repeat {
                prefix.append(UInt8(length & 0x7F) | (length >= 0x80 ? 0x80 : 0))
                length >>= 7
            } while length > 0
            message = prefix + message
        }
        #expect(throws: RedisFormatProblem.tooDeep) { try decode(message) }
        #expect(RedisValueFormat.protobuf.decode(Data()).failure?.reason == "it’s empty")
        #expect(!RedisValueFormat.protobuf.decode(Data([0x08, 0x01])).isEditable)
    }
}
