import Foundation
import Testing
@testable import PuggleDBKit

/// Paths and values as the table tab shows and takes them: path text with quoted names, one-line cells, literals,
/// editing text read back as every type, and the order values sort in.
@Suite("DynamoDB builder: paths and values as text")
struct DynamoDBBuilderTextTests {
    @Test("Paths read and write dots, brackets and quoted names")
    func paths() throws {
        let path = try #require(DynamoDBPathText.path("address.lines[2].zip"))
        #expect(path == ddPath("address.lines[2].zip"))
        #expect(DynamoDBPathText.text(path) == "address.lines[2].zip")
        let dotted = DynamoDBAttributePath("a.b", [.name("say \"hi\""), .index(0)])
        let text = DynamoDBPathText.text(dotted)
        #expect(text == "\"a.b\".\"say \"\"hi\"\"\"[0]")
        #expect(DynamoDBPathText.path(text) == dotted)
        #expect(DynamoDBPathText.path("") == nil)
        #expect(DynamoDBPathText.path("a..b") == nil)
        #expect(DynamoDBPathText.path("a[x]") == nil)
        #expect(DynamoDBPathText.path("[0]") == nil)
        #expect(DynamoDBPathText.path("  status ") == DynamoDBAttributePath("status"))
    }

    @Test("A path of more than 32 dereferences isn't read")
    func deepPaths() {
        let deep = (0...33).map { "a\($0)" }.joined(separator: ".")
        #expect(DynamoDBPathText.path(deep) == nil)
        let deepest = (0...32).map { "a\($0)" }.joined(separator: ".")
        #expect(DynamoDBPathText.path(deepest) != nil)
    }

    @Test("Cells are one line, numbers keep their exact text, and long values are cut")
    func cells() {
        #expect(DynamoDBValueText.cell(ddS("two\nlines")) == "two lines")
        #expect(DynamoDBValueText.cell(ddN("12345678901234567890.12345678901234567")) == "12345678901234567890.12345678901234567")
        #expect(DynamoDBValueText.cell(.binary(Data([0, 1, 2]))) == "AAEC")
        #expect(DynamoDBValueText.cell(.stringSet(["a", "b"])) == "[\"a\", \"b\"]")
        #expect(DynamoDBValueText.cell(.map(["city": "Nelson", "zip": ddN("7010")])) == "{\"city\": \"Nelson\", \"zip\": 7010}")
        #expect(DynamoDBValueText.cell(.null) == "null")
        let long = DynamoDBValueText.cell(.list(Array(repeating: ddS("abcdefghij"), count: 100)), limit: 40)
        #expect(long.count == 41)
        #expect(long.hasSuffix("…"))
    }

    @Test("Literals quote strings and mark sets and binary values")
    func literals() {
        #expect(DynamoDBValueText.literal(ddS("SHIPPED")) == "\"SHIPPED\"")
        #expect(DynamoDBValueText.literal(ddN("-0.5")) == "-0.5")
        #expect(DynamoDBValueText.literal(.numberSet([DynamoDBNumber(1), DynamoDBNumber(2)])) == "<<1, 2>>")
        #expect(DynamoDBValueText.literal(.binary(Data([0, 1, 2]))) == "b\"AAEC\"")
        #expect(DynamoDBValueText.literal(.list([true, .null])) == "[true, null]")
    }

    @Test("Every type's editing text reads back as the same value", arguments: [
        DynamoDBValue.string("  spaced, with comma  "), ddN("12345678901234567890.12345678901234567"), .binary(Data([0xFF, 0, 7])),
        .bool(true), .bool(false), .null, .stringSet(["a", "b, c", "\"quoted\"", " edge "]),
        .numberSet([DynamoDBNumber(3), DynamoDBNumber("1e-5")!]), .binarySet([Data([1]), Data([2, 3])]),
        .map(["city": "Nelson", "tags": .stringSet(["x"]), "n": .map(["deep": .list([1, "two"])])]),
        .list([1, "two", .null, .map([:]), .list([])]),
    ])
    func editingRoundTrips(_ value: DynamoDBValue) throws {
        let text = DynamoDBValueText.editing(value)
        let parsed = try DynamoDBValueText.parse(text, as: value.type).get()
        #expect(parsed == value)
        if case .number(let original) = value, case .number(let read) = parsed { #expect(read.text == original.text) }
    }

    @Test("Numbers DynamoDB can't keep are refused in its words")
    func numberProblems() {
        guard case .failure(let tooLong) = DynamoDBValueText.parse("1234567890123456789012345678901234567890", as: .number) else {
            Issue.record("39 digits read as a number")
            return
        }
        #expect(tooLong.message.contains("38"))
        guard case .failure(let notNumber) = DynamoDBValueText.parse("12abc", as: .number) else {
            Issue.record("12abc read as a number")
            return
        }
        #expect(notNumber.message.contains("isn’t a number"))
        guard case .failure = DynamoDBValueText.parse("1e200", as: .number) else {
            Issue.record("1e200 read as a number")
            return
        }
    }

    @Test("Sets need at least one element and no repeats")
    func setRules() {
        guard case .failure(let empty) = DynamoDBValueText.parse("", as: .stringSet) else {
            Issue.record("An empty set read")
            return
        }
        #expect(empty.message.contains("empty sets"))
        guard case .failure(let twice) = DynamoDBValueText.parse("1, 1.0", as: .numberSet) else {
            Issue.record("A set with 1 twice read")
            return
        }
        #expect(twice.message.contains("twice"))
        #expect((try? DynamoDBValueText.parse("a, b,", as: .stringSet).get()) == .stringSet(["a", "b"]))
        #expect((try? DynamoDBValueText.parse("\"\"", as: .stringSet).get()) == .stringSet([""]))
    }

    @Test("Maps and lists read DynamoDB JSON first, then plain JSON")
    func mapsAndLists() throws {
        #expect(try DynamoDBValueText.parse("{\"a\": {\"N\": \"1\"}}", as: .map).get() == .map(["a": ddN("1")]))
        #expect(try DynamoDBValueText.parse("{\"a\": 1, \"b\": [true]}", as: .map).get() == .map(["a": ddN("1"), "b": .list([true])]))
        #expect(try DynamoDBValueText.parse("{\"S\": \"x\"}, {\"N\": \"2\"}", as: .list).get() == .list(["x", ddN("2")]))
        #expect(try DynamoDBValueText.parse("[1, \"x\"]", as: .list).get() == .list([ddN("1"), "x"]))
        guard case .failure = DynamoDBValueText.parse("[1]", as: .map) else {
            Issue.record("An array read as a map")
            return
        }
    }

    @Test("Strings order by UTF-8 bytes, numbers by value, binary by unsigned bytes")
    func ordering() {
        #expect(DynamoDBValueText.compare(ddS("Z"), ddS("a")) == .orderedAscending)
        #expect(DynamoDBValueText.compare(ddS("é"), ddS("z")) == .orderedDescending)
        #expect(DynamoDBValueText.compare(ddN("10"), ddN("9.5")) == .orderedDescending)
        #expect(DynamoDBValueText.compare(ddN("1.0"), ddN("1")) == .orderedSame)
        #expect(DynamoDBValueText.compare(.binary(Data([0x80])), .binary(Data([0x7F]))) == .orderedDescending)
        #expect(DynamoDBValueText.compare(ddS("1"), ddN("1")) == nil)
        #expect(DynamoDBValueText.viewOrder(nil, ddS("a")) == .orderedAscending)
        #expect(DynamoDBValueText.viewOrder(ddN("5"), ddS("a")) == .orderedAscending)
    }

    @Test("Comma lists keep quoted commas, spaces and quotes")
    func lists() {
        #expect(DynamoDBValueText.splitList("a, b ,c") == ["a", "b", "c"])
        #expect(DynamoDBValueText.splitList("\"a, b\", \" c \"") == ["a, b", " c "])
        #expect(DynamoDBValueText.splitList("\"say \"\"hi\"\"\"") == ["say \"hi\""])
        #expect(DynamoDBValueText.splitList("") == [])
    }
}
