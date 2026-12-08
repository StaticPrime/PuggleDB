import Foundation
import Testing
@testable import PuggleDBKit

@Suite("DynamoDB values")
struct DynamoDBValueTests {
    private func number(_ text: String) throws -> DynamoDBNumber {
        try #require(DynamoDBNumber(text))
    }

    @Test("Numbers keep their text, compare and hash by value, and DynamoDB's own form trims zeros: catches 1.50 and 1.5 read as different numbers, or a 38-digit number rounded through a Double")
    func numbersByValue() throws {
        #expect(try number("1.50") == number("1.5"))
        #expect(try number("1.50").text == "1.50")
        #expect(try number("1.50").canonicalText == "1.5")
        #expect(try number("6.02e2").canonicalText == "602")
        #expect(try number("-0.00120").canonicalText == "-0.0012")
        #expect(try number("0.000").canonicalText == "0")
        #expect(try number("-0") == number("0"))
        #expect(try Set([number("10"), number("1e1"), number("10.000")]).count == 1)
        let long = "12345678901234567890123456789012345678"
        #expect(try number(long).canonicalText == long)
        #expect(try number(long) != number("12345678901234567890123456789012345679"))
        #expect(try number(long).problem == nil)
        #expect(try number("1.5").significantDigits == 2)
    }

    @Test("Numbers sort by value across signs, exponents and zero: catches text order putting 10 before 9 or -1 after -2")
    func numbersSort() throws {
        let sorted = try ["10", "-2", "9", "0", "-1", "1e-3", "-0.5", "100", "1E2", "0.01"].map(number).sorted()
        #expect(sorted.map(\.canonicalText) == ["-2", "-1", "-0.5", "0", "0.001", "0.01", "9", "10", "100", "100"])
        #expect(try number("-1") < number("0"))
        #expect(try !(number("0") < number("-0")))
    }

    @Test("Numbers DynamoDB refuses say why in its words: more than 38 digits, above 1E+126, below 1E-130; the edges fit: catches a number DynamoDB would refuse sent anyway")
    func numberProblems() throws {
        #expect(try number(String(repeating: "1", count: 39)).problem?.hasPrefix("Attempting to store more than 38 significant digits") == true)
        #expect(try number("1E126").problem?.hasPrefix("Number overflow.") == true)
        #expect(try number("9.9999999999999999999999999999999999999E+125").problem == nil)
        #expect(try number("-9.9999999999999999999999999999999999999E+125").problem == nil)
        #expect(try number("1E-130").problem == nil)
        #expect(try number("1E-131").problem?.hasPrefix("Number underflow.") == true)
        #expect(try number("1e999999999").problem?.hasPrefix("Number overflow.") == true)
    }

    @Test("Only a number's own text reads as one: catches +1, NaN, a comma or a bare exponent taken for numbers")
    func numberText() {
        for text in ["+1", "NaN", "Infinity", "1,5", "", "-", ".", "1e", "1e+", "e5", "0x10", "1.2.3", "1 2"] {
            #expect(DynamoDBNumber(text) == nil, "\(text)")
        }
        for text in ["1", "-1", ".5", "5.", "1e5", "1E-5", "1e+5", " 12 ", "007"] {
            #expect(DynamoDBNumber(text) != nil, "\(text)")
        }
    }

    @Test("Stored sizes follow DynamoDB's rules: 23 bytes for its own shirt example, 3 for 1.5, 5 for 3.14159, 400 KB the limit: catches sizes measured as JSON")
    func sizes() throws {
        let shirt: DynamoDBItem = ["shirt-color": "R", "shirt-size": "M"]
        #expect(shirt.storedSize == 23)
        #expect(try number("1.5").storedSize == 3)
        #expect(try number("3.14159").storedSize == 5)
        #expect(try number("-1.5").storedSize == 4)
        #expect(DynamoDBValue.bool(true).storedSize == 1)
        #expect(DynamoDBValue.null.storedSize == 1)
        #expect(DynamoDBItem.maxStoredSize == 409_600)
    }

    @Test("Every type goes to DynamoDB JSON and back exactly, numbers as their text and attributes in their order: catches a type tag misspelled or a number rewritten")
    func dynamoDBJSONRoundTrip() throws {
        let text = #"{"id":{"S":"p-1"},"price":{"N":"12.50"},"photo":{"B":"AAEC"},"tags":{"SS":["a","b"]},"sizes":{"NS":["1","2.0"]},"# +
            #""blobs":{"BS":["AQ==","Ag=="]},"meta":{"M":{"z":{"BOOL":false},"a":{"NULL":true}}},"list":{"L":[{"S":"x"},{"N":"-3"},{"L":[]}]},"# +
            #""gone":{"NULL":true},"ok":{"BOOL":true}}"#
        let item = try DynamoDBJSON.item(from: text)
        #expect(item.names == ["id", "price", "photo", "tags", "sizes", "blobs", "meta", "list", "gone", "ok"])
        #expect(item["price"]?.numberValue?.text == "12.50")
        #expect(item["photo"] == .binary(Data([0, 1, 2])))
        #expect(item["meta"]?.mapValue?.names == ["z", "a"])
        #expect(item["list"]?.depth == 2)
        #expect(DynamoDBJSON.text(item) == text)
        #expect(try DynamoDBItem(dynamoDBJSON: item.dynamoDBJSON(pretty: true)) == item)
    }

    @Test("Items are equal whatever their attributes' order, and sets whatever their elements' order; lists keep order: catches a reordered item shown as changed")
    func equality() throws {
        let first = try DynamoDBJSON.item(from: #"{"a":{"S":"1"},"b":{"SS":["x","y"]},"c":{"NS":["1","2"]}}"#)
        let second = try DynamoDBJSON.item(from: #"{"c":{"NS":["2.0","1"]},"b":{"SS":["y","x"]},"a":{"S":"1"}}"#)
        #expect(first == second)
        #expect(Set([first, second]).count == 1)
        #expect(DynamoDBValue.list(["x", "y"]) != DynamoDBValue.list(["y", "x"]))
        var changed = first
        changed["a"] = "2"
        changed["d"] = .null
        #expect(changed.names == ["a", "b", "c", "d"])
        changed["b"] = nil
        #expect(changed.names == ["a", "c", "d"])
    }

    @Test("Text that isn't DynamoDB JSON says where and why: an unknown type, a number that isn't one, base64 with junk, NULL false, two types in one value")
    func dynamoDBJSONErrors() {
        let cases: [(String, String)] = [
            (#"{"a":{"X":"1"}}"#, "“X”"),
            (#"{"a":{"N":"twelve"}}"#, "a"),
            (#"{"a":{"B":"AA*="}}"#, "a"),
            (#"{"a":{"NULL":false}}"#, "NULL"),
            (#"{"a":{"S":"x","N":"1"}}"#, "one type"),
            (#"{"a":{"L":[{"S":1}]}}"#, "a[0]"),
            (#"["a"]"#, "JSON object"),
            (#"{"a":"#, "doesn’t read"),
        ]
        for (text, words) in cases {
            do {
                _ = try DynamoDBJSON.item(from: text)
                Issue.record("\(text) read")
            } catch {
                #expect(error.message.contains(words), "\(text): \(error.message)")
            }
        }
    }

    @Test("Plain JSON reads numbers exactly and writes values back as plain JSON: catches 38-digit numbers rounded, or sets written as DynamoDB JSON")
    func plainJSON() throws {
        let item = try DynamoDBPlainJSON.item(from: #"{"id":"p1","n":12345678901234567890123456789012345678,"ok":true,"none":null,"m":{"x":[1,"a"]}}"#)
        #expect(item["n"]?.numberValue?.text == "12345678901234567890123456789012345678")
        #expect(item["none"] == .null)
        #expect(item["m"] == .map(["x": .list([.number(DynamoDBNumber(1)), "a"])]))
        #expect(DynamoDBPlainJSON.text(item) == #"{"id":"p1","n":12345678901234567890123456789012345678,"ok":true,"none":null,"m":{"x":[1,"a"]}}"#)
        #expect(DynamoDBPlainJSON.text(DynamoDBValue.stringSet(["a", "b"])) == #"["a","b"]"#)
    }

    @Test("Numbers encode as their text in a JSON string, so saved settings keep every digit")
    func numberCoding() throws {
        let data = try JSONEncoder().encode([try number("1.50")])
        #expect(String(decoding: data, as: UTF8.self) == #"["1.50"]"#)
        #expect(try JSONDecoder().decode([DynamoDBNumber].self, from: data) == [try number("1.5")])
        #expect(throws: DecodingError.self) { try JSONDecoder().decode([DynamoDBNumber].self, from: Data(#"["x"]"#.utf8)) }
    }
}
