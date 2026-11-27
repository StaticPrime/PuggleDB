import Foundation
import Testing
@testable import PuggleDBKit

/// `BSONDate`'s ISO-8601 conversion, done arithmetically in the proleptic Gregorian calendar, UTC.
/// The corpus covers a few instants; these pin the calendar edges people actually hit.
@Suite("BSON dates")
struct BSONDateTests {
    static let instants: [(Int64, String)] = [
        (0, "1970-01-01T00:00:00.000Z"),
        (-1, "1969-12-31T23:59:59.999Z"),
        (-2_208_988_800_000, "1900-01-01T00:00:00.000Z"),
        (951_782_400_000, "2000-02-29T00:00:00.000Z"),
        (1_709_208_000_000, "2024-02-29T12:00:00.000Z"),
        (1_790_604_191_000, "2026-09-28T14:03:11.000Z"),
        (-62_167_219_200_000, "0000-01-01T00:00:00.000Z"),
        (253_402_300_799_999, "9999-12-31T23:59:59.999Z"),
    ]

    @Test("ISO text and milliseconds convert both ways at calendar edges: catches off-by-one days before 1970, on leap days, at 0000/9999",
          arguments: instants)
    func isoTextRoundTrips(milliseconds: Int64, text: String) {
        #expect(BSONDate(millisecondsSinceEpoch: milliseconds).iso8601String == text)
        #expect(BSONDate(iso8601: text)?.millisecondsSinceEpoch == milliseconds)
    }

    @Test("Instants outside years 0000–9999 have no ISO text: catches a five-digit or negative year that can't be read back",
          arguments: [Int64(253_402_300_800_000), -62_167_219_200_001, .max, .min])
    func yearsOutsideISORangeHaveNoText(milliseconds: Int64) {
        #expect(BSONDate(millisecondsSinceEpoch: milliseconds).iso8601String == nil)
    }

    @Test("Impossible dates and times are rejected: catches 2023-02-29 silently becoming March 1st",
          arguments: [
              "2023-02-29", "1900-02-29", "2026-13-01", "2026-00-10", "2026-09-31", "2026-09-00",
              "2026-09-30T24:00:00Z", "2026-09-30T12:60:00Z", "2026-09-30T12:00:60Z",
              "2026-9-30", "2026-09-30T", "2026-09-30T12:00:00Zjunk", "2026-09-30T12:00:00+5:30", "not a date", "",
          ])
    func invalidTextIsRejected(_ text: String) {
        #expect(BSONDate(iso8601: text) == nil)
    }

    static let zonedTexts: [(String, String)] = [
        ("2026-09-30T12:00:00+05:30", "2026-09-30T06:30:00.000Z"),
        ("2026-09-30T12:00:00-0800", "2026-09-30T20:00:00.000Z"),
        ("2026-09-30T12:00:00-08:00", "2026-09-30T20:00:00.000Z"),
        ("2026-01-01T01:00:00+02:00", "2025-12-31T23:00:00.000Z"),
        ("2026-09-30T12:00:00Z", "2026-09-30T12:00:00.000Z"),
        ("2026-09-30T12:00:00", "2026-09-30T12:00:00.000Z"),
        ("2026-09-30T12:00Z", "2026-09-30T12:00:00.000Z"),
        ("2026-09-30", "2026-09-30T00:00:00.000Z"),
    ]

    @Test("Zone offsets convert to UTC, and no zone means UTC: catches +05:30 applied in the wrong direction",
          arguments: zonedTexts)
    func offsetsConvertToUTC(text: String, utc: String) {
        #expect(BSONDate(iso8601: text)?.iso8601String == utc)
    }

    static let fractionTexts: [(String, String)] = [
        ("2026-09-30T12:00:00.1239Z", "2026-09-30T12:00:00.123Z"),
        ("2026-09-30T12:00:00.9999999Z", "2026-09-30T12:00:00.999Z"),
        ("2026-09-30T12:00:00.5Z", "2026-09-30T12:00:00.500Z"),
        ("2026-09-30T12:00:00.05Z", "2026-09-30T12:00:00.050Z"),
    ]

    @Test("Fractions beyond milliseconds are truncated, never rounded: catches .9999 rolling over into the next second",
          arguments: fractionTexts)
    func fractionsTruncateToMilliseconds(text: String, utc: String) {
        #expect(BSONDate(iso8601: text)?.iso8601String == utc)
    }

    @Test("A Date with sub-millisecond precision truncates to the millisecond: catches a picked date saved 1 ms later")
    func foundationDateTruncates() {
        #expect(BSONDate(Date(timeIntervalSince1970: 1.9999)).millisecondsSinceEpoch == 1999)
    }
}
