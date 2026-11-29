import Foundation
import Testing
@testable import PuggleDBKit

/// Trees of values: reading JSON exactly, writing it back, and laying it out without changing a token.
@Suite("Redis JSON trees", .timeLimit(.minutes(1)))
struct RedisJSONNodeTests {
    @Test("Numbers keep every digit: catches big integers and long decimals rounded through doubles")
    func numbersStayExact() throws {
        let text = #"[123456789012345678901234567890, -0, 1.000000000000000000001, 1E400, 9007199254740993, -1.5e-7]"#
        let node = try RedisJSONNode.parse(text)
        #expect(node == .array([.number("123456789012345678901234567890"), .number("-0"), .number("1.000000000000000000001"), .number("1E400"),
                                .number("9007199254740993"), .number("-1.5e-7")]))
        #expect(node.compactText == "[123456789012345678901234567890,-0,1.000000000000000000001,1E400,9007199254740993,-1.5e-7]")
    }

    @Test("Objects keep their key order and duplicate keys: catches values reordered or lost when edited")
    func objectsKeepOrderAndDuplicates() throws {
        let node = try RedisJSONNode.parse(#"{"z":1,"a":2,"z":3}"#)
        #expect(node == .object([.init("z", .number("1")), .init("a", .number("2")), .init("z", .number("3"))]))
        #expect(node.compactText == #"{"z":1,"a":2,"z":3}"#)
        #expect(node["z"] == .number("1"))
        #expect(node.count == 3)
        #expect(node.children.map(\.label) == ["z", "a", "z"])
    }

    @Test("Trees lay out with four spaces, compactly, and on one line")
    func layouts() throws {
        let node = try RedisJSONNode.parse(#"{"name":"Biscuit","toys":["ball",{"kind":"rope"}],"empty":{},"none":[],"ok":true,"no":null}"#)
        #expect(node.text(indent: 4) == """
            {
                "name": "Biscuit",
                "toys": [
                    "ball",
                    {
                        "kind": "rope"
                    }
                ],
                "empty": {},
                "none": [],
                "ok": true,
                "no": null
            }
            """)
        #expect(node.text(indent: 2).contains("\n  \"name\""))
        #expect(node.compactText == #"{"name":"Biscuit","toys":["ball",{"kind":"rope"}],"empty":{},"none":[],"ok":true,"no":null}"#)
        #expect(node.oneLineText == #"{"name": "Biscuit", "toys": ["ball", {"kind": "rope"}], "empty": {}, "none": [], "ok": true, "no": null}"#)
        #expect(RedisJSONNode.string("x").text() == #""x""#)
    }

    @Test("Strings escape what JSON needs and read back the same: catches control characters written raw or quotes left unescaped")
    func stringEscaping() throws {
        let tricky = "quote \" backslash \\ tab \t newline \n nul \u{0} bell \u{7} unit \u{1F} del \u{7F} é ☕ 🐶 \u{2028}"
        let text = RedisJSONNode.string(tricky).compactText
        #expect(text == #""quote \" backslash \\ tab \t newline \n nul \u0000 bell \u0007 unit \u001f del "# + "\u{7F} é ☕ 🐶 \u{2028}\"")
        #expect(try RedisJSONNode.parse(text) == .string(tricky))
        #expect(try RedisJSONNode.parse(#""\u00e9\/\b\f\r\ud83d\udc36""#) == .string("é/\u{8}\u{C}\r🐶"))
        #expect(try RedisJSONNode.parse(#""lone \ud800 surrogate""#) == .string("lone \u{FFFD} surrogate"))
    }

    @Test("Layout changes spacing and nothing else: catches escapes rewritten or numbers reformatted when JSON is pretty-printed")
    func layoutKeepsTokens() throws {
        let source = #"{"a" : "\u00e9\/" , "n":[1.50, -0E+2 ,{ }],"a":true}"#
        #expect(try RedisJSONNode.layout(source, indent: 0) == #"{"a":"\u00e9\/","n":[1.50,-0E+2,{}],"a":true}"#)
        let pretty = try RedisJSONNode.layout(source, indent: 4)
        #expect(pretty == "{\n    \"a\": \"\\u00e9\\/\",\n    \"n\": [\n        1.50,\n        -0E+2,\n        {}\n    ],\n    \"a\": true\n}")
        #expect(try RedisJSONNode.layout(pretty, indent: 0) == #"{"a":"\u00e9\/","n":[1.50,-0E+2,{}],"a":true}"#)
    }

    @Test("Text that isn’t JSON is refused with the reason and its line and column", arguments: [
        ("{\"a\":1 \"b\":2}", "a comma or a closing bracket must come next", 1, 8),
        ("[1,]", "a value must come next", 1, 4),
        ("{\"a\":1,}", "a property name must be a string in double quotes", 1, 8),
        ("[1, 2", "it ends before its brackets close", 1, 6),
        ("{} []", "there’s more after the end of the value", 1, 4),
        ("   ", "it’s empty", 1, 4),
        ("[01]", "a value must be a string, number, object, array, true, false or null", 1, 2),
        ("\"tab\there\"", "a control character in a string must be escaped", 1, 5),
        ("\"\\x41\"", "a backslash in a string must start an escape JSON knows", 1, 2),
        ("[\n  1,\n  NaN\n]", "a value must be a string, number, object, array, true, false or null", 3, 3),
        ("{\"a\" 1}", "a colon must follow a property name", 1, 6),
        ("[truex]", "a value must be a string, number, object, array, true, false or null", 1, 2),
    ])
    func problems(_ text: String, _ reason: String, _ line: Int, _ column: Int) {
        #expect {
            try RedisJSONNode.parse(text)
        } throws: { error in
            let problem = error as? RedisFormatError
            return problem?.reason == reason && problem?.position == RedisFormatError.Position(line: line, column: column) && problem?.kind == .syntax
        }
    }

    @Test("NaN and the infinities read only where floats allow them")
    func nonFiniteNumbers() throws {
        let node = try RedisJSONNode.parse(Array("[NaN, Infinity, -Infinity]".utf8), format: .messagePack, allowingNonFinite: true)
        #expect(node == .array([.number("NaN"), .number("Infinity"), .number("-Infinity")]))
        #expect(throws: RedisFormatError.self) { try RedisJSONNode.parse("[NaN]") }
    }

    @Test("Nesting deeper than the limit is refused without exhausting the stack: catches a crafted value that crashes the viewer")
    func nestingLimit() throws {
        let deepest = String(repeating: "[", count: RedisJSONNode.maxDepth) + String(repeating: "]", count: RedisJSONNode.maxDepth)
        #expect(try RedisJSONNode.parse(deepest).depth == RedisJSONNode.maxDepth)
        let tooDeep = "[" + deepest + "]"
        #expect(throws: RedisFormatError.self) { try RedisJSONNode.parse(tooDeep) }
        #expect(throws: RedisFormatError.self) { try RedisJSONNode.parse(String(repeating: "[", count: 200_000)) }
        let node = try RedisJSONNode.parse(deepest)
        #expect(node.text(indent: 4).count > deepest.count)
        #expect(node == node)
    }

    @Test("Floats are written so they read back as floats, with the fewest digits")
    func floats() {
        #expect(RedisJSONNode.float(1.0) == .number("1.0"))
        #expect(RedisJSONNode.float(0.1) == .number("0.1"))
        #expect(RedisJSONNode.float(1e100) == .number("1e+100"))
        #expect(RedisJSONNode.float(-0.0) == .number("-0.0"))
        #expect(RedisJSONNode.float(Double.nan) == .number("NaN"))
        #expect(RedisJSONNode.float(-Double.infinity) == .number("-Infinity"))
        #expect(RedisJSONNode.float(Float(0.1)) == .number("0.1"))
        #expect(RedisJSONNode.float(Float.infinity) == .number("Infinity"))
        #expect(RedisJSONNode.integer(UInt64.max) == .number("18446744073709551615"))
        #expect(RedisJSONNode.integer(Int64.min) == .number("-9223372036854775808"))
    }

    @Test("Trees read by index and key")
    func reading() throws {
        let node = try RedisJSONNode.parse(#"{"toys":["ball","rope"],"name":"Biscuit","age":3}"#)
        #expect(node["toys"]?[1]?.stringValue == "rope")
        #expect(node["toys"]?[5] == nil)
        #expect(node["age"]?.numberText == "3")
        #expect(node["missing"] == nil)
        #expect(node.isContainer)
        #expect(!(node["name"]?.isContainer ?? true))
        #expect(node["toys"]?.children.map(\.label) == ["0", "1"])
    }
}
