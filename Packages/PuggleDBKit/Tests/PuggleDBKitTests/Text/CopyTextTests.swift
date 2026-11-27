import Foundation
import Testing
@testable import PuggleDBKit

/// The text the results' Copy commands put on the pasteboard: Copy in shell syntax, Copy as String bare, several values one per line, and
/// documents as the JSON view shows them, several as a list.
@Suite("Copy text")
struct CopyTextTests {
    private static let id = ObjectId(head: 0x66F1_C0A2_E4B0_C9A1, tail: 0xD2F3_E4A5)
    /// UUID 0e3b2a7c-91d4-4f6a-8b5e-2c1d0f9a8b7e (subtype 4).
    private static let uuid = BSONBinary(
        subtype: 4,
        data: Data([0x0E, 0x3B, 0x2A, 0x7C, 0x91, 0xD4, 0x4F, 0x6A, 0x8B, 0x5E, 0x2C, 0x1D, 0x0F, 0x9A, 0x8B, 0x7E])
    )
    /// 1.50: coefficient 150, exponent -2.
    private static let decimal = Decimal128(high: 0x303C_0000_0000_0000, low: 150)
    private static let shippedAt = BSONValue.date(BSONDate(millisecondsSinceEpoch: 1_790_604_191_000))
    /// Past year 9999, where ISO-8601 has no four-digit year.
    private static let farFuture = BSONValue.date(BSONDate(millisecondsSinceEpoch: 253_402_300_800_000))

    nonisolated struct ValueCase: Sendable, CustomTestStringConvertible {
        let value: BSONValue
        let copied: String
        let raw: String?
        var testDescription: String { copied }
    }

    /// Every BSON type: Copy's text, then Copy as String's (nil: no string form).
    nonisolated private static let valueCases: [ValueCase] = [
        ValueCase(value: .objectId(id), copied: #"ObjectId("66f1c0a2e4b0c9a1d2f3e4a5")"#, raw: "66f1c0a2e4b0c9a1d2f3e4a5"),
        ValueCase(value: shippedAt, copied: #"ISODate("2026-09-28T14:03:11.000Z")"#, raw: "2026-09-28T14:03:11.000Z"),
        ValueCase(value: farFuture, copied: "new Date(253402300800000)", raw: "new Date(253402300800000)"),
        ValueCase(value: .string("say \"hi\"\n\tbye \u{1F4E6}"), copied: #""say \"hi\"\n\tbye "# + "\u{1F4E6}\"", raw: "say \"hi\"\n\tbye \u{1F4E6}"),
        ValueCase(value: .int32(42), copied: "42", raw: "42"),
        ValueCase(value: .int64(1200), copied: "NumberLong(1200)", raw: "1200"),
        ValueCase(value: .int64(.max), copied: #"NumberLong("9223372036854775807")"#, raw: "9223372036854775807"),
        ValueCase(value: .double(18), copied: "18.0", raw: "18.0"),
        ValueCase(value: .decimal128(decimal), copied: #"NumberDecimal("1.50")"#, raw: "1.50"),
        ValueCase(value: .binary(uuid), copied: #"UUID("0e3b2a7c-91d4-4f6a-8b5e-2c1d0f9a8b7e")"#, raw: "0e3b2a7c-91d4-4f6a-8b5e-2c1d0f9a8b7e"),
        ValueCase(value: .binary(BSONBinary(subtype: 0, data: Data([1, 2, 3]))), copied: #"BinData(0, "AQID")"#, raw: "AQID"),
        ValueCase(value: .bool(true), copied: "true", raw: "true"),
        ValueCase(value: .null, copied: "null", raw: "null"),
        ValueCase(value: .regex(BSONRegex(pattern: "^sku", options: "i")), copied: "/^sku/i", raw: "/^sku/i"),
        ValueCase(value: .timestamp(BSONTimestamp(seconds: 1, increment: 2)), copied: "Timestamp({ t: 1, i: 2 })", raw: "Timestamp({ t: 1, i: 2 })"),
        ValueCase(value: .minKey, copied: "MinKey()", raw: "MinKey()"),
        ValueCase(value: .maxKey, copied: "MaxKey()", raw: "MaxKey()"),
        ValueCase(value: .javascript("x + 1"), copied: #"Code("x + 1")"#, raw: #"Code("x + 1")"#),
        ValueCase(value: .symbol("s"), copied: #"Symbol("s")"#, raw: #"Symbol("s")"#),
        ValueCase(value: .undefined, copied: "undefined", raw: "undefined"),
        ValueCase(value: .document([:]), copied: "{}", raw: nil),
        ValueCase(value: .array([]), copied: "[]", raw: nil),
        ValueCase(value: .document(["sku": .string("MUG-01"), "sizes": .array([.int32(1), .int32(2)])]), copied: """
            {
              sku: "MUG-01",
              sizes: [
                1,
                2
              ]
            }
            """, raw: nil),
    ]

    @Test("Copy is shell syntax, objects and arrays as the JSON view writes them, reading back as the same value: catches a type lost on paste",
          arguments: valueCases)
    func copyValue(_ valueCase: ValueCase) throws {
        let text = CopyText.value(valueCase.value)

        #expect(text == valueCase.copied)
        #expect(try ShellSyntax.parseValue(text) == valueCase.value)
    }

    @Test("Copy as String is the bare text: hex, a date as the Table shows it, an unquoted string, digits, a UUID, base64; objects and arrays have none",
          arguments: valueCases)
    func copyRawValue(_ valueCase: ValueCase) {
        #expect(CopyText.rawValue(valueCase.value) == valueCase.raw)
        #expect(CopyText.hasRawValue(valueCase.value) == (valueCase.raw != nil))
    }

    // MARK: Several values

    @Test("Several values copy one per line, objects and arrays on one line each: catches values run together or split across lines")
    func severalValuesOnePerLine() {
        let values: [BSONValue] = [.objectId(Self.id), .document(["a": .int32(1), "b": .array([.int32(2)])]), .string("x")]

        #expect(CopyText.lines(values, raw: false) == #"ObjectId("66f1c0a2e4b0c9a1d2f3e4a5")"# + "\n{ a: 1, b: [2] }\n\"x\"")
        #expect(CopyText.lines([.objectId(Self.id), .string("x"), .int64(7)], raw: true) == "66f1c0a2e4b0c9a1d2f3e4a5\nx\n7")
    }

    @Test("One value copies as Copy or Copy as String alone writes it, an object pretty-printed: catches a single object squeezed onto one line")
    func oneValueAsItself() {
        let document = BSONValue.document(["a": .int32(1)])

        #expect(CopyText.lines([document], raw: false) == CopyText.value(document))
        #expect(CopyText.lines([.string("x")], raw: true) == "x")
    }

    @Test("Raw values with an object or array among them have no text: catches an object's raw form invented, or silently left out")
    func rawLinesNeedARawFormForEveryValue() {
        #expect(CopyText.lines([.string("x"), .document(["a": .int32(1)])], raw: true) == nil)
        #expect(CopyText.lines([.array([])], raw: true) == nil)
    }

    // MARK: Documents

    @Test("One document copies exactly as the JSON view shows it: catches a different indentation or spelling than on screen")
    func oneDocumentAsTheJSONView() {
        let document: BSONDocument = ["_id": .objectId(Self.id), "total": .double(18), "items": .array([.document(["qty": .int32(1)])])]

        #expect(CopyText.documents([document]) == ShellSyntax.formatPretty(document))
    }

    @Test("Several documents copy as a list that reads back as those documents, in order: catches documents run together, which don't parse")
    func severalDocumentsAsAList() throws {
        let documents: [BSONDocument] = [["_id": .int32(1), "tags": .array([.string("a")])], ["_id": .int32(2)]]
        let expected = """
            [
              {
                _id: 1,
                tags: [
                  "a"
                ]
              },
              {
                _id: 2
              }
            ]
            """

        let text = CopyText.documents(documents)

        #expect(text == expected)
        #expect(try ShellSyntax.parseValue(text) == .array(documents.map(BSONValue.document)))
    }

    // Catches: a cancelled copy formatting every document or value to the end, holding a thread and
    // its text after a newer copy replaced it.
    @Test("Several documents or values stop between two once cancelled")
    func stopsOnceCancelled() {
        var checks = 0
        let cancelledAfterTwo = {
            checks += 1
            return checks > 2
        }
        let documents: [BSONDocument] = (0..<5).map { ["_id": .int32(Int32($0))] }
        let values: [BSONValue] = (0..<5).map { .int64(Int64($0)) }

        let partial = CopyText.documents(documents, stoppingWhen: cancelledAfterTwo)
        #expect(partial.contains("_id: 1"))
        #expect(!partial.contains("_id: 2"))
        checks = 0
        #expect(CopyText.lines(values, raw: false, stoppingWhen: cancelledAfterTwo) == "NumberLong(0)\nNumberLong(1)")
        checks = 0
        #expect(CopyText.lines(values, raw: true, stoppingWhen: cancelledAfterTwo) == "0\n1")
    }
}
