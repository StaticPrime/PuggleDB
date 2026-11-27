import Foundation
import Testing
@testable import PuggleDBKit

/// Literals and constructors for the types JSON can't spell, as people type them in the
/// query bar and as the formatter writes them.
@Suite("Shell syntax constructors")
struct ShellSyntaxConstructorTests {
    static let numberCases: [(String, BSONValue)] = [
        ("42", .int32(42)),
        ("-42", .int32(-42)),
        ("2147483647", .int32(.max)),
        ("-2147483648", .int32(.min)),
        ("2147483648", .int64(2_147_483_648)),
        ("3000000000", .int64(3_000_000_000)),
        ("42.0", .double(42)),
        ("4.2e1", .double(42)),
        ("NumberInt(7)", .int32(7)),
        (#"NumberInt("7")"#, .int32(7)),
        ("NumberLong(7)", .int64(7)),
        (#"NumberLong("7")"#, .int64(7)),
        ("Double(7)", .double(7)),
    ]

    @Test("Number literals keep their width: catches 42 read as a Double, or 3000000000 cut down to an Int32",
          arguments: numberCases)
    func numbersKeepTheirType(text: String, expected: BSONValue) throws {
        #expect(try ShellSyntax.parseValue(text) == expected)
    }

    @Test("NumberLong keeps every digit across the 64-bit range: catches a detour through Double losing the last digits")
    func numberLongIsExact() throws {
        #expect(try ShellSyntax.parseValue(#"NumberLong("9223372036854775807")"#) == .int64(.max))
        #expect(try ShellSyntax.parseValue(#"NumberLong("-9223372036854775808")"#) == .int64(.min))
        #expect(try ShellSyntax.parseValue(#"NumberLong("9007199254740993")"#) == .int64(9_007_199_254_740_993))
        #expect(try ShellSyntax.parseValue("NumberLong(9007199254740993)") == .int64(9_007_199_254_740_993))
    }

    @Test("NumberDecimal keeps its digits as typed: catches 0.10 becoming 0.1 and losing the precision people chose it for")
    func numberDecimalKeepsItsDigits() throws {
        let value = try ShellSyntax.parseValue(#"NumberDecimal("0.10")"#)
        // Coefficient 10, exponent -2 (biased 6174), per IEEE 754-2008's BID encoding.
        #expect(value == .decimal128(Decimal128(high: 0x303C_0000_0000_0000, low: 10)))
        #expect(ShellSyntax.format(value) == #"NumberDecimal("0.10")"#)
    }

    static let dateCases: [(String, Int64)] = [
        (#"new Date("2026-09-30T12:00:00Z")"#, 1_790_769_600_000),
        (#"ISODate("2026-09-30")"#, 1_790_726_400_000),
        (#"ISODate("2026-09-30T12:00:00+05:30")"#, 1_790_749_800_000),
        (#"ISODate("2026-09-30T12:00:00-0800")"#, 1_790_798_400_000),
        (#"ISODate("2026-09-28T14:03:11.000Z")"#, 1_790_604_191_000),
        ("new Date(1790604191000)", 1_790_604_191_000),
    ]

    @Test("Date constructors accept ISO text, a date alone, zone offsets and milliseconds: catches ISODate(\"2026-09-30\") rejected",
          arguments: dateCases)
    func dateConstructors(text: String, milliseconds: Int64) throws {
        #expect(try ShellSyntax.parseValue(text) == .date(BSONDate(millisecondsSinceEpoch: milliseconds)))
    }

    @Test("Both Timestamp spellings read as seconds, then increment: catches t and i swapped",
          arguments: ["Timestamp(1, 2)", "Timestamp({ t: 1, i: 2 })"])
    func timestamps(text: String) throws {
        #expect(try ShellSyntax.parseValue(text) == .timestamp(BSONTimestamp(seconds: 1, increment: 2)))
    }

    private static let uuidBytes = Data([0x73, 0xFF, 0xD2, 0x64, 0x44, 0xB3, 0x4C, 0x69, 0x90, 0xE8, 0xE7, 0xD1, 0xDF, 0xC0, 0x35, 0xD4])

    static let binaryCases: [(String, BSONValue)] = [
        (#"UUID("73ffd264-44b3-4c69-90e8-e7d1dfc035d4")"#, .binary(BSONBinary(subtype: 4, data: uuidBytes))),
        (#"UUID("73FFD26444B34C6990E8E7D1DFC035D4")"#, .binary(BSONBinary(subtype: 4, data: uuidBytes))),
        (#"BinData(4, "c//SZESzTGmQ6OfR38A11A==")"#, .binary(BSONBinary(subtype: 4, data: uuidBytes))),
        (#"BinData(0, "AQID")"#, .binary(BSONBinary(subtype: 0, data: Data([1, 2, 3])))),
        (#"HexData(0, "010203")"#, .binary(BSONBinary(subtype: 0, data: Data([1, 2, 3])))),
        (#"BinData(128, "/w==")"#, .binary(BSONBinary(subtype: 0x80, data: Data([0xFF])))),
    ]

    @Test("UUID, BinData and HexData read as binary with the right subtype and bytes: catches a UUID stored with subtype 0 or 3",
          arguments: binaryCases)
    func binaryConstructors(text: String, expected: BSONValue) throws {
        #expect(try ShellSyntax.parseValue(text) == expected)
    }

    static let regexCases: [(String, BSONRegex)] = [
        (#"/^sku-\d+/i"#, BSONRegex(pattern: #"^sku-\d+"#, options: "i")),
        ("/a[/]b/", BSONRegex(pattern: "a[/]b")),
        ("/x/mi", BSONRegex(pattern: "x", options: "im")),
        (#"RegExp("a/b", "i")"#, BSONRegex(pattern: "a/b", options: "i")),
        (#"RegExp("^ship")"#, BSONRegex(pattern: "^ship")),
    ]

    @Test("Regex literals and RegExp(…) read as BSON regexes with sorted flags: catches a / inside [...] ending the pattern early",
          arguments: regexCases)
    func regexes(text: String, expected: BSONRegex) throws {
        #expect(try ShellSyntax.parseValue(text) == .regex(expected))
    }

    @Test("BSONRegExp(…) takes any options BSON can store; literals and RegExp(…) still refuse unknown flags: catches /x/g pasted back")
    func bsonRegExpTakesAnyOptions() throws {
        #expect(try ShellSyntax.parseValue(#"BSONRegExp("abc", "g")"#) == .regex(BSONRegex(pattern: "abc", options: "g")))
        #expect(try ShellSyntax.parseValue(#"BSONRegExp("a[b", "zi")"#) == .regex(BSONRegex(pattern: "a[b", options: "iz")))
        #expect(throws: ShellSyntaxError.self) { try ShellSyntax.parseValue(#"BSONRegExp("abc", "\u0000")"#) }
        #expect(throws: ShellSyntaxError.self) { try ShellSyntax.parseValue(#"RegExp("abc", "g")"#) }
        #expect(throws: ShellSyntaxError.self) { try ShellSyntax.parseValue("/abc/g") }
    }

    static let keywordCases: [(String, BSONValue)] = [
        ("MinKey", .minKey),
        ("MinKey()", .minKey),
        ("MaxKey", .maxKey),
        ("MaxKey()", .maxKey),
        ("NaN", .double(.nan)),
        ("Infinity", .double(.infinity)),
        ("-Infinity", .double(-.infinity)),
        ("undefined", .undefined),
    ]

    @Test("MinKey, MaxKey, NaN, Infinity and undefined read as their BSON values: catches them taken for unquoted strings",
          arguments: keywordCases)
    func keywords(text: String, expected: BSONValue) throws {
        #expect(try ShellSyntax.parseValue(text) == expected)
    }

    @Test("Code(…) reads as JavaScript and keeps its scope: catches the scope being dropped")
    func code() throws {
        #expect(try ShellSyntax.parseValue(#"Code("function () { return 1 }")"#) == .javascript("function () { return 1 }"))
        #expect(try ShellSyntax.parseValue(#"Code("x + y", { x: 1 })"#) == .javascriptWithScope(code: "x + y", scope: ["x": .int32(1)]))
    }

    @Test("DBRef(…) becomes a $ref, $id, $db document in that order: catches references that servers and drivers don't recognize")
    func dbRef() throws {
        let id = try #require(ObjectId(hex: "66f1c0a2e4b0c9a1d2f3e4a5"))
        let reference = try ShellSyntax.parseValue(#"DBRef("orders", ObjectId("66f1c0a2e4b0c9a1d2f3e4a5"))"#)
        #expect(reference == .document(["$ref": .string("orders"), "$id": .objectId(id)]))

        let withDatabase = try ShellSyntax.parseValue(#"DBRef("orders", ObjectId("66f1c0a2e4b0c9a1d2f3e4a5"), "shop")"#)
        #expect(withDatabase == .document(["$ref": .string("orders"), "$id": .objectId(id), "$db": .string("shop")]))
    }
}
