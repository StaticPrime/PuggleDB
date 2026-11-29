import Foundation
import Testing
@testable import PuggleDBKit

/// Python pickles of every protocol read without running anything.
@Suite("Redis pickles", .timeLimit(.minutes(1)))
struct RedisPickleTests {
    private func decode(_ bytes: [UInt8]) throws -> RedisJSONNode {
        try RedisPickle.decode(bytes)
    }

    @Test("Every protocol from 0 to 5 reads the same dictionary of every kind of value: catches an opcode one protocol uses misread",
          arguments: 0...5)
    func everyProtocol(_ protocolVersion: Int) throws {
        let node = try decode(try RedisFormatFixtures.bytes("Pickle/everything-p\(protocolVersion).pickle"))
        #expect(node["text"] == .string("héllo ☕"))
        #expect(node["int"] == .number("42"))
        #expect(node["negative"] == .number("-7"))
        #expect(node["big"] == .number("1180591620717411303424"))
        #expect(node["big_negative"] == .number("-1180591620717411303424"))
        #expect(node["float"] == .number("0.1"))
        #expect(node["huge"] == .number("1e+100"))
        #expect(node["infinity"] == .number("Infinity"))
        #expect(node["negative_zero"] == .number("-0.0"))
        #expect(node["yes"] == .bool(true))
        #expect(node["no"] == .bool(false))
        #expect(node["nothing"] == .null)
        #expect(node["bytes"] == .string("\u{0}\u{1}binary" + #"\xff"#))
        #expect(node["bytearray"] == .string("pug"))
        #expect(node["list"] == .array([.number("1"), .string("two"), .number("3.0")]))
        #expect(node["tuple"] == .array([.number("1"), .number("2")]))
        #expect(node["set"] == .array([.number("1"), .number("2"), .number("3")]))
        #expect(node["frozenset"] == .array([.number("4")]))
        #expect(node.at("nested.a.b") == .array([.null]))
        #expect(node["shared"] == .array([.array([.number("1"), .number("2")]), .array([.number("1"), .number("2")])]))
        #expect(node["datetime"] == .string("2026-11-28T16:05:09.250000"))
        #expect(node["aware"] == .string("2026-11-28T16:05:09+00:00"))
        #expect(node["india"] == .string("2026-01-02T03:04:05+05:30"))
        #expect(node["date"] == .string("2026-11-28"))
        #expect(node["time"] == .string("16:05:09.123456"))
        #expect(node["delta"] == .object([.init("@reduce", .string("datetime.timedelta")), .init("@args", .array([.number("1"), .number("5"), .number("0")]))]))
        #expect(node["decimal"] == .number("12345.6789"))
        #expect(node["ordered"] == .object([.init("z", .number("1")), .init("a", .number("2"))]))
        #expect(node["default"] == .object([.init("k", .array([.number("1")]))]))
        #expect(node["counter"] == .object([.init("x", .number("2"))]))
        #expect(node["pug"] == .object([.init("@class", .string("__main__.Pug")), .init("name", .string("Biscuit")), .init("age", .number("3")),
                                        .init("toys", .array([.string("ball"), .string("rope")]))]))
        #expect(node["slotted"] == .object([.init("@class", .string("__main__.Slotted")), .init("x", .number("1")), .init("y", .number("2"))]))
        #expect(node["7"] == .string("int key"))
    }

    @Test("A list that contains itself shows where it recurs instead of looping")
    func recursion() throws {
        #expect(try decode(try RedisFormatFixtures.bytes("Pickle/recursive.pickle")) == .array([.number("1"), .object([.init("@recursive", .string("list"))])]))
    }

    @Test("Framed protocol 5 pickles and plain strings read")
    func framesAndStrings() throws {
        let numbers = try decode(try RedisFormatFixtures.bytes("Pickle/framed-big.pickle"))
        #expect(numbers.count == 3000)
        #expect(numbers[2999] == .number("2999"))
        #expect(try decode(try RedisFormatFixtures.bytes("Pickle/text.pickle")) == .string("just text"))
    }

    @Test("Python 2 pickles read: STRING, BINSTRING, INT and LONG text, and the dictionary and memo opcodes")
    func pythonTwo() throws {
        let text = "(dp0\nS'name'\np1\nS'Bis\\'cuit\\x21'\np2\nsS'age'\np3\nI3\nsS'big'\np4\nL12345678901234567890L\nsS'copy'\np5\ng2\ns."
        #expect(try decode(Array(text.utf8)) == .object([.init("name", .string("Bis'cuit!")), .init("age", .number("3")),
                                                         .init("big", .number("12345678901234567890")), .init("copy", .string("Bis'cuit!"))]))
        // Protocol 1: BINSTRING, SHORT_BINSTRING, BININT, BININT1, BININT2, BINFLOAT, EMPTY_LIST and APPENDS.
        var binary: [UInt8] = [0x5D, 0x28]
        binary += [0x54, 3, 0, 0, 0] + Array("pug".utf8)
        binary += [0x55, 2] + Array("ok".utf8)
        binary += [0x4A, 0xFE, 0xFF, 0xFF, 0xFF, 0x4B, 0xFF, 0x4D, 0x00, 0x01]
        binary += [0x47, 0x3F, 0xF8, 0, 0, 0, 0, 0, 0]
        binary += [0x65, 0x2E]
        #expect(try decode(binary) == .array([.string("pug"), .string("ok"), .number("-2"), .number("255"), .number("256"), .number("1.5")]))
    }

    @Test("Long integers of any size read in two’s complement")
    func longs() throws {
        #expect(try decode([0x80, 0x02, 0x8A, 0x01, 0xFF, 0x2E]) == .number("-1"))
        #expect(try decode([0x80, 0x02, 0x8A, 0x02, 0x00, 0x80, 0x2E]) == .number("-32768"))
        #expect(try decode([0x80, 0x02, 0x8A, 0x02, 0xFF, 0x00, 0x2E]) == .number("255"))
        #expect(try decode([0x80, 0x02, 0x8A, 0x00, 0x2E]) == .number("0"))
        #expect(try decode([0x80, 0x02, 0x8B, 0x09, 0, 0, 0] + [UInt8](repeating: 0, count: 8) + [0x01, 0x2E]) == .number("18446744073709551616"))
    }

    @Test("A call is shown as its global and arguments, never made: catches a pickle that runs code when it’s viewed")
    func callsAreNeverMade() throws {
        let attack = "cos\nsystem\n(S'rm -rf /'\ntR."
        #expect(try decode(Array(attack.utf8)) == .object([.init("@reduce", .string("os.system")), .init("@args", .array([.string("rm -rf /")]))]))
        // NEWOBJ of an unknown class with arguments and a state that isn’t a dictionary.
        let instance: [UInt8] = [0x80, 0x04, 0x8C, 0x03] + Array("app".utf8) + [0x8C, 0x05] + Array("Thing".utf8) + [0x93, 0x4B, 0x07, 0x85, 0x81]
            + [0x4B, 0x09, 0x62, 0x2E]
        #expect(try decode(instance) == .object([.init("@class", .string("app.Thing")), .init("@args", .array([.number("7")])), .init("@state", .number("9"))]))
        #expect(try decode(Array("cbuiltins\nlen\n.".utf8)) == .string("builtins.len"))
    }

    @Test("Bytes that aren’t a pickle are refused with the reason", arguments: [
        ([UInt8](), "it’s empty"),
        ([0xFF], "byte 0xff at offset 0 isn’t a pickle opcode"),
        ([0x4E], "it ends too soon"),
        (Array("g5\n.".utf8), "it fetches memo entry 5 at offset 0, which was never stored"),
        ([0x80, 0x05, 0x97, 0x2E], "it refers to out-of-band buffers, which aren’t stored in the value"),
        ([0x80, 0x09], "it uses pickle protocol 9, newer than 5"),
        (Array("a.".utf8), "it takes more from the stack than there is"),
        (Array("e.".utf8), "a MARK is missing"),
    ])
    func problems(_ bytes: [UInt8], _ reason: String) {
        #expect(throws: RedisFormatProblem(reason)) { try decode(bytes) }
    }

    @Test("References that fan out are stopped at a million values: catches a tiny pickle that expands without end")
    func fanOut() {
        // Each step makes a list holding the previous one twice, so 40 steps would hold 2⁴⁰ values.
        var bytes: [UInt8] = [0x80, 0x04, 0x5D, 0x94]
        for _ in 0..<40 { bytes += [0x32, 0x86, 0x94] }
        bytes.append(0x2E)
        #expect(throws: RedisFormatProblem("it expands to more than 1000000 values")) { try decode(bytes) }
    }

    @Test("Nesting deeper than the limit is refused without exhausting the stack, and nesting within it reads")
    func deepNesting() throws {
        let deep = [0x80, 0x04] + [UInt8](repeating: 0x5D, count: 1) + Array([UInt8](repeating: 0x85, count: 300)) + [0x2E]
        #expect(throws: RedisFormatProblem.tooDeep) { try decode(deep) }
        let fine = [0x80, 0x04, 0x5D] + [UInt8](repeating: 0x85, count: 200) + [0x2E]
        #expect(try decode(fine).depth == 201)
    }

    @Test("The Pickle format shows trees and can’t be edited")
    func format() throws {
        let value = RedisValueFormat.pickle.decode(try RedisFormatFixtures.data("Pickle/text.pickle"))
        #expect(value.content == .tree(.string("just text")))
        #expect(!value.isEditable)
        #expect(RedisValueFormat.pickle.decode(Data("not a pickle".utf8)).failure?.rawText == "not a pickle")
    }
}
