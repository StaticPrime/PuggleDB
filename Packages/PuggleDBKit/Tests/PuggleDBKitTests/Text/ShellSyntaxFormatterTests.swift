import Foundation
import Testing
@testable import PuggleDBKit

/// The JSON view's text: shell style, two-space indentation, and a constructor for
/// every type JSON can't spell, so each value reads back as the same type.
@Suite("Shell syntax formatting")
struct ShellSyntaxFormatterTests {
    @Test("An order document pretty-prints exactly as in the JSON view mockup: catches indentation, quoting or type-spelling drift")
    func orderDocumentMatchesTheMockup() throws {
        let id = try #require(ObjectId(hex: "66f1c0a2e4b0c9a1d2f3e4a5"))
        let discount = try #require(Decimal128("0.10"))
        let document: BSONDocument = [
            "_id": .objectId(id),
            "orderNo": .string("SO-10482"),
            "total": .double(18),
            "qty": .int32(1),
            "items": .array([.document(["sku": .string("MUG-01"), "qty": .int32(1)])]),
            "customer": .document(["name": .string("Dana Ortiz")]),
            "shippedAt": .date(BSONDate(millisecondsSinceEpoch: 1_790_604_191_000)),
            "loyaltyPoints": .int64(1200),
            "discount": .decimal128(discount),
        ]
        let expected = """
            {
              _id: ObjectId("66f1c0a2e4b0c9a1d2f3e4a5"),
              orderNo: "SO-10482",
              total: 18.0,
              qty: 1,
              items: [
                {
                  sku: "MUG-01",
                  qty: 1
                }
              ],
              customer: {
                name: "Dana Ortiz"
              },
              shippedAt: ISODate("2026-09-28T14:03:11.000Z"),
              loyaltyPoints: NumberLong(1200),
              discount: NumberDecimal("0.10")
            }
            """
        let pretty = ShellSyntax.formatPretty(document)
        #expect(pretty == expected)
        #expect(try ShellSyntax.parseDocument(pretty) == document)
    }

    @Test("Field names that aren't identifiers are quoted: catches order-no: 1, which can't be read back",
          arguments: [
              ("order-no", #"{ "order-no": 1 }"#),
              ("", #"{ "": 1 }"#),
              ("1a", #"{ "1a": 1 }"#),
              ("customer.name", #"{ "customer.name": 1 }"#),
              ("a b", #"{ "a b": 1 }"#),
              ("caf\u{E9}", "{ \"caf\u{E9}\": 1 }"),
              ("a\"b", #"{ "a\"b": 1 }"#),
              ("_id", "{ _id: 1 }"),
              ("orderNo", "{ orderNo: 1 }"),
              ("$in", "{ $in: 1 }"),
              ("a1", "{ a1: 1 }"),
          ])
    func fieldNamesAreQuotedWhenNeeded(key: String, expected: String) throws {
        let document: BSONDocument = [key: .int32(1)]
        let text = ShellSyntax.format(.document(document))
        #expect(text == expected)
        #expect(try ShellSyntax.parseDocument(text) == document)
    }

    @Test("Strings escape quotes, backslashes and control characters, and keep other text as is: catches a string that ends early")
    func stringsAreEscaped() throws {
        let value = BSONValue.string("say \"hi\" \\ bye\n\tend\u{1}\u{7F}\u{2028}caf\u{E9} \u{1F4E6}")
        let text = ShellSyntax.format(value)
        #expect(text == #""say \"hi\" \\ bye\n\tend\u0001\u007f\u"# + "2028caf\u{E9} \u{1F4E6}\"")
        #expect(try ShellSyntax.parseValue(text) == value)
    }

    static let int64Cases: [(Int64, String)] = [
        (1200, "NumberLong(1200)"),
        (-1200, "NumberLong(-1200)"),
        (9_007_199_254_740_991, "NumberLong(9007199254740991)"),
        (9_007_199_254_740_992, "NumberLong(9007199254740992)"),
        (9_007_199_254_740_993, #"NumberLong("9007199254740993")"#),
        (-9_007_199_254_740_993, #"NumberLong("-9007199254740993")"#),
        (.max, #"NumberLong("9223372036854775807")"#),
        (.min, #"NumberLong("-9223372036854775808")"#),
    ]

    @Test("Int64 values beyond ±2^53 print quoted: catches JavaScript rounding 9007199254740993 to ...992 when the text is reused",
          arguments: int64Cases)
    func int64Text(value: Int64, expected: String) throws {
        let text = ShellSyntax.format(.int64(value))
        #expect(text == expected)
        #expect(try ShellSyntax.parseValue(text) == .int64(value))
    }

    static let doubleCases: [(Double, String)] = [
        (18, "18.0"),
        (0.1, "0.1"),
        (-0.0, "-0.0"),
        (1e15, "1000000000000000.0"),
        (1e16, "1.0e+16"),
        (1.5e300, "1.5e+300"),
        (5e-324, "5.0e-324"),
        (.nan, "NaN"),
        (.infinity, "Infinity"),
        (-.infinity, "-Infinity"),
    ]

    @Test("Doubles always carry a decimal point, even with an exponent: catches 18.0 printed as 18 and read back as an Int32",
          arguments: doubleCases)
    func doubleText(value: Double, expected: String) throws {
        let text = ShellSyntax.format(.double(value))
        #expect(text == expected)
        #expect(try ShellSyntax.parseValue(text) == .double(value))
    }

    @Test("Finite doubles print with a decimal point and read back bit for bit: catches exponent forms that lose the point or digits",
          arguments: [1e-7, 2.5e-5, 123_456_789.123, 1e21, -1e-300, Double.greatestFiniteMagnitude, Double.leastNormalMagnitude])
    func doublesRoundTrip(value: Double) throws {
        let text = ShellSyntax.format(.double(value))
        #expect(text.contains("."), "formatted as \(text)")
        #expect(try ShellSyntax.parseValue(text) == .double(value), "formatted as \(text)")
    }

    static let dateCases: [(Int64, String)] = [
        (1_790_604_191_000, #"ISODate("2026-09-28T14:03:11.000Z")"#),
        (-1, #"ISODate("1969-12-31T23:59:59.999Z")"#),
        (-62_167_219_200_000, #"ISODate("0000-01-01T00:00:00.000Z")"#),
        (253_402_300_799_999, #"ISODate("9999-12-31T23:59:59.999Z")"#),
        (253_402_300_800_000, "new Date(253402300800000)"),
        (-62_167_219_200_001, "new Date(-62167219200001)"),
        (.max, "new Date(9223372036854775807)"),
        (.min, "new Date(-9223372036854775808)"),
    ]

    @Test("Dates print as ISODate within years 0000–9999 and as new Date(ms) outside: catches a five-digit or negative year",
          arguments: dateCases)
    func dateText(milliseconds: Int64, expected: String) throws {
        let value = BSONValue.date(BSONDate(millisecondsSinceEpoch: milliseconds))
        let text = ShellSyntax.format(value)
        #expect(text == expected)
        #expect(try ShellSyntax.parseValue(text) == value)
    }

    static let regexCases: [(BSONRegex, String)] = [
        (BSONRegex(pattern: #"^sku-\d+"#, options: "i"), #"/^sku-\d+/i"#),
        (BSONRegex(pattern: "a/b", options: "i"), #"RegExp("a/b", "i")"#),
        (BSONRegex(pattern: ""), #"RegExp("", "")"#),
        (BSONRegex(pattern: "*a"), #"RegExp("*a", "")"#),
    ]

    @Test("Regexes print as /…/ unless the pattern has a /, is empty or starts with *: catches a pattern cut short or read as a comment",
          arguments: regexCases)
    func regexText(regex: BSONRegex, expected: String) throws {
        let text = ShellSyntax.format(.regex(regex))
        #expect(text == expected)
        #expect(try ShellSyntax.parseValue(text) == .regex(regex))
    }

    static let bsonRegExpCases: [(BSONRegex, String)] = [
        (BSONRegex(pattern: "a[b", options: "i"), #"BSONRegExp("a[b", "i")"#),
        (BSONRegex(pattern: #"a[\]"#), #"BSONRegExp("a[\\]", "")"#),
        (BSONRegex(pattern: "a/[b", options: "i"), #"BSONRegExp("a/[b", "i")"#),
        (BSONRegex(pattern: "abc", options: "g"), #"BSONRegExp("abc", "g")"#),
        (BSONRegex(pattern: "a/b", options: "gi"), #"BSONRegExp("a/b", "gi")"#),
        // Brackets that do close stay literals.
        (BSONRegex(pattern: #"a\[b"#), #"/a\[b/"#),
        (BSONRegex(pattern: "[]]x"), "/[]]x/"),
        (BSONRegex(pattern: "[a]b]", options: "imsux"), "/[a]b]/imsux"),
    ]

    @Test("A regex with an open [ or flags beyond ilmsux prints as BSONRegExp(…): catches JSON-view text that can't be pasted back",
          arguments: bsonRegExpCases)
    func regexesThatNeedBSONRegExp(regex: BSONRegex, expected: String) throws {
        let text = ShellSyntax.format(.regex(regex))
        #expect(text == expected)
        #expect(try ShellSyntax.parseValue(text) == .regex(regex))
    }

    static let regexPatterns = [
        "", "a", "*a", "a/b", "a[b", "a[/]b", #"a\[b"#, #"a[\]"#, "[]]", "[[]", "a]b", #"a\"#, #"a\\"#, "a\nb", "(?i)x", "\u{2028}", "\u{E9}",
    ]
    static let regexOptions = ["", "i", "ilmsux", "g", "gi", "y", "\u{E9}", "\""]

    @Test("Every stored regex reads back from its text, whatever its pattern and flags: catches a mix the parser refuses")
    func everyRegexReadsBack() {
        for pattern in Self.regexPatterns {
            for options in Self.regexOptions {
                let value = BSONValue.regex(BSONRegex(pattern: pattern, options: options))
                let text = ShellSyntax.format(value)
                #expect((try? ShellSyntax.parseValue(text)) == value, "formatted as \(text)")
            }
        }
    }

    @Test("Render spans cover exactly each leaf value, by UTF-16 offset, with its type: catches colors shifted after an emoji")
    func renderSpansCoverEachLeafValue() throws {
        let id = try #require(ObjectId(hex: "66f1c0a2e4b0c9a1d2f3e4a5"))
        let name = BSONValue.string("Jos\u{E9} \u{1F4E6}")
        let shippedAt = BSONValue.date(BSONDate(millisecondsSinceEpoch: 1_790_604_191_000))
        let first: BSONDocument = [
            "_id": .objectId(id),
            "name": name,
            "tags": .array([.string("a"), .int32(2)]),
            "meta": .document(["n": .int64(5), "empty": .document([:]), "none": .array([])]),
            "shippedAt": shippedAt,
            "ok": .bool(true),
        ]
        let second: BSONDocument = ["total": .double(18), "note": .null]
        let rendering = ShellSyntax.render([first, second])

        #expect(rendering.text == ShellSyntax.formatPretty(first) + "\n\n" + ShellSyntax.formatPretty(second))
        // Keys, braces, commas and empty containers have no spans, so these are all of them, in order.
        let leaves: [BSONValue] = [.objectId(id), name, .string("a"), .int32(2), .int64(5), shippedAt, .bool(true), .double(18), .null]
        let spanTexts = rendering.spans.map { Self.slice($0.utf16Range, of: rendering.text) }
        let leafTexts = leaves.map { Optional(ShellSyntax.format($0)) }
        #expect(spanTexts == leafTexts)
        #expect(rendering.spans.map(\.type) == leaves.map(\.type))
    }

    @Test("Render records each document's whole text by UTF-16 offset: catches the JSON view's Copy Document taking a neighbor after an emoji")
    func renderRecordsEachDocumentsRange() {
        let documents: [BSONDocument] = [["name": .string("\u{1F4E6} box")], [:], ["n": .int32(1)]]

        let rendering = ShellSyntax.render(documents)

        #expect(rendering.documentRanges.map { Self.slice($0, of: rendering.text) } == documents.map { Optional(ShellSyntax.formatPretty($0)) })
        #expect(ShellSyntax.render([]).documentRanges.isEmpty)
    }

    /// The text a span covers, sliced by UTF-16 offsets the way `NSTextStorage` applies attributes.
    private static func slice(_ range: Range<Int>, of text: String) -> String? {
        let units = Array(text.utf16)
        guard range.lowerBound >= 0, range.upperBound <= units.count else { return nil }
        return String(decoding: units[range], as: UTF16.self)
    }
}
