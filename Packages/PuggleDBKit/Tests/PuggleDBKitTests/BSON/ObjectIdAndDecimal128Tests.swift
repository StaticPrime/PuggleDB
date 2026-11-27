import Foundation
import Testing
@testable import PuggleDBKit

/// ObjectId's hex text and Decimal128's string forms, which people read, paste and compare.
@Suite("ObjectId and Decimal128")
struct ObjectIdAndDecimal128Tests {
    // MARK: ObjectId

    @Test("An ObjectId's hex text round-trips through its 12 bytes: catches byte-order mistakes that show a different _id")
    func objectIdHexRoundTrips() throws {
        let id = try #require(ObjectId(hex: "66f1c0a2e4b0c9a1d2f3e4a5"))
        #expect(id.hex == "66f1c0a2e4b0c9a1d2f3e4a5")
        #expect(id.bytes == [0x66, 0xF1, 0xC0, 0xA2, 0xE4, 0xB0, 0xC9, 0xA1, 0xD2, 0xF3, 0xE4, 0xA5])
        #expect(ObjectId(bytes: id.bytes) == id)
    }

    @Test("ObjectId hex is case-insensitive going in and lowercase coming out: catches a pasted uppercase _id matching nothing")
    func objectIdIgnoresCase() throws {
        let upper = try #require(ObjectId(hex: "66F1C0A2E4B0C9A1D2F3E4A5"))
        #expect(upper == ObjectId(hex: "66f1c0a2e4b0c9a1d2f3e4a5"))
        #expect(upper.hex == "66f1c0a2e4b0c9a1d2f3e4a5")
        let parsed = try ShellSyntax.parseValue(#"ObjectId("66F1C0A2E4B0C9A1D2F3E4A5")"#)
        #expect(ShellSyntax.format(parsed) == #"ObjectId("66f1c0a2e4b0c9a1d2f3e4a5")"#)
    }

    @Test("ObjectId text that isn't exactly 24 hex digits is rejected: catches truncated, padded or non-hex ids being accepted",
          arguments: [
              "66f1c0a2e4b0c9a1d2f3e4a",
              "66f1c0a2e4b0c9a1d2f3e4a5f",
              "66f1c0a2e4b0c9a1d2f3e4g5",
              " 66f1c0a2e4b0c9a1d2f3e4a",
              "",
              String(repeating: "\u{E9}", count: 12),
          ])
    func invalidObjectIdHexIsRejected(_ hex: String) {
        #expect(ObjectId(hex: hex) == nil)
    }

    // MARK: Decimal128

    static let decimalForms: [(String, String)] = [
        ("2.000", "2.000"),
        ("0.10", "0.10"),
        ("1E+3", "1E+3"),
        ("1e3", "1E+3"),
        ("123E1", "1.23E+3"),
        ("-0", "-0"),
        ("0.00", "0.00"),
        ("0E+2", "0E+2"),
        ("123E-5", "0.00123"),
        ("123E-10", "1.23E-8"),
        ("5E-7", "5E-7"),
        ("50E-7", "0.0000050"),
        ("+12.5", "12.5"),
        (".5", "0.5"),
        ("Infinity", "Infinity"),
        ("-Infinity", "-Infinity"),
        ("inf", "Infinity"),
        ("NaN", "NaN"),
    ]

    @Test("Decimal128 keeps the digits it was given and prints the spec's strings: catches 2.000 shown as 2, or 1E+3 as 1000",
          arguments: decimalForms)
    func decimalStringForms(input: String, expected: String) throws {
        let decimal = try Decimal128(parsing: input)
        #expect(decimal.description == expected)
        #expect(try Decimal128(parsing: expected) == decimal)
    }

    @Test("Decimal128 precision is part of the value: catches 2.0 and 2.00 comparing equal, so an edit could drop a digit")
    func decimalPrecisionIsPartOfTheValue() throws {
        #expect(try Decimal128(parsing: "2.0") != Decimal128(parsing: "2.00"))
    }

    static let decimalErrors: [(String, Decimal128.ParseError)] = [
        ("", .invalidSyntax),
        ("abc", .invalidSyntax),
        ("1.2.3", .invalidSyntax),
        (" 1", .invalidSyntax),
        ("1E", .invalidSyntax),
        ("12345678901234567890123456789012345", .inexactRounding),
        ("1E+6145", .overflow),
        ("1E-6177", .underflow),
    ]

    @Test("Decimal128 text that can't be stored exactly is rejected with its reason: catches silent rounding of money values",
          arguments: decimalErrors)
    func decimalParseErrors(input: String, expected: Decimal128.ParseError) {
        #expect(throws: expected) { try Decimal128(parsing: input) }
    }
}
