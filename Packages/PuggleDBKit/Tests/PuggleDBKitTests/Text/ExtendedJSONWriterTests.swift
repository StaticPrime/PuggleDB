import Foundation
import Testing
@testable import PuggleDBKit

/// The exact canonical Extended JSON written for exports and persisted queries. The corpus
/// tests compare structurally; these pin the text: compact, in order, every type wrapped.
@Suite("Canonical Extended JSON writing")
struct ExtendedJSONWriterTests {
    private static let uuidBytes = Data([0x73, 0xFF, 0xD2, 0x64, 0x44, 0xB3, 0x4C, 0x69, 0x90, 0xE8, 0xE7, 0xD1, 0xDF, 0xC0, 0x35, 0xD4])

    static let valueCases: [(BSONValue, String)] = [
        (.int32(1), #"{"$numberInt":"1"}"#),
        (.int32(.min), #"{"$numberInt":"-2147483648"}"#),
        (.int64(1), #"{"$numberLong":"1"}"#),
        (.int64(.max), #"{"$numberLong":"9223372036854775807"}"#),
        (.double(1), #"{"$numberDouble":"1.0"}"#),
        (.double(-0.0), #"{"$numberDouble":"-0.0"}"#),
        (.double(1e300), #"{"$numberDouble":"1.0E+300"}"#),
        (.double(.infinity), #"{"$numberDouble":"Infinity"}"#),
        (.double(-.infinity), #"{"$numberDouble":"-Infinity"}"#),
        (.double(.nan), #"{"$numberDouble":"NaN"}"#),
        (.decimal128(Decimal128(high: 0x303C_0000_0000_0000, low: 10)), #"{"$numberDecimal":"0.10"}"#),
        (.decimal128(.infinity), #"{"$numberDecimal":"Infinity"}"#),
        (.date(BSONDate(millisecondsSinceEpoch: 1_790_604_191_000)), #"{"$date":{"$numberLong":"1790604191000"}}"#),
        (.date(BSONDate(millisecondsSinceEpoch: -1)), #"{"$date":{"$numberLong":"-1"}}"#),
        (.binary(BSONBinary(subtype: 0, data: Data([1, 2, 3]))), #"{"$binary":{"base64":"AQID","subType":"00"}}"#),
        (.binary(BSONBinary(subtype: 0x80, data: Data([0xFF]))), #"{"$binary":{"base64":"/w==","subType":"80"}}"#),
        (.binary(BSONBinary(subtype: 4, data: uuidBytes)), #"{"$binary":{"base64":"c//SZESzTGmQ6OfR38A11A==","subType":"04"}}"#),
        (.regex(BSONRegex(pattern: "^a/b", options: "mi")), #"{"$regularExpression":{"pattern":"^a/b","options":"im"}}"#),
        (.timestamp(BSONTimestamp(seconds: 1, increment: 2)), #"{"$timestamp":{"t":1,"i":2}}"#),
        (.timestamp(BSONTimestamp(seconds: .max, increment: .max)), #"{"$timestamp":{"t":4294967295,"i":4294967295}}"#),
        (.minKey, #"{"$minKey":1}"#),
        (.maxKey, #"{"$maxKey":1}"#),
        (.undefined, #"{"$undefined":true}"#),
        (.null, "null"),
        (.bool(true), "true"),
        (.string("say \"hi\"\n\u{1}"), #""say \"hi\"\n\u0001""#),
        (.javascript("x"), #"{"$code":"x"}"#),
        (.javascriptWithScope(code: "x", scope: ["y": .int32(1)]), #"{"$code":"x","$scope":{"y":{"$numberInt":"1"}}}"#),
        (.symbol("s"), #"{"$symbol":"s"}"#),
        (.array([.int32(1), .string("a")]), #"[{"$numberInt":"1"},"a"]"#),
    ]

    @Test("Each type is written in its exact canonical form: catches exports that other tools read back as a different type",
          arguments: valueCases)
    func canonicalValueText(value: BSONValue, expected: String) {
        #expect(ExtendedJSON.canonicalString(value) == expected)
    }

    @Test("ObjectIds, alone or in a DBPointer, are written as $oid: catches an _id exported as a plain string")
    func objectIdText() throws {
        let id = try #require(ObjectId(hex: "66f1c0a2e4b0c9a1d2f3e4a5"))
        #expect(ExtendedJSON.canonicalString(.objectId(id)) == #"{"$oid":"66f1c0a2e4b0c9a1d2f3e4a5"}"#)
        #expect(ExtendedJSON.canonicalString(.dbPointer(namespace: "shop.orders", id: id))
            == #"{"$dbPointer":{"$ref":"shop.orders","$id":{"$oid":"66f1c0a2e4b0c9a1d2f3e4a5"}}}"#)
    }

    @Test("Documents are written compactly, with keys in order and escaped: catches a reordered sort spec in a saved query")
    func documentText() {
        let document: BSONDocument = ["b": .int32(1), "a": .document(["c": .bool(false)]), "q\"k": .null]
        #expect(ExtendedJSON.canonicalString(document) == #"{"b":{"$numberInt":"1"},"a":{"c":false},"q\"k":null}"#)
    }
}
