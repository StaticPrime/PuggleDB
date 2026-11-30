import Foundation
import Testing
@testable import PuggleDBKit

/// SQL Server’s values from their wire bytes to canonical text and back: numbers, money, dates and times, GUIDs, binary,
/// strings, xml, json, vectors and sql_variant, at their boundaries.
@Suite("SQL Server value codec", .timeLimit(.minutes(1)))
struct SQLServerValueCodecTests {
    private typealias V = SQLServerValueVectors

    // MARK: Numbers

    @Test("Integers read by their byte count, tinyint unsigned and bigint to its limits: catches tinyint 255 shown as -1",
          arguments: [("FF", "255"), ("0080", "-32768"), ("FFFFFFFF", "-1"), ("0000000000000080", "-9223372036854775808"),
                      ("FFFFFFFFFFFFFF7F", "9223372036854775807"), ("2A000000", "42")])
    func integers(_ hex: String, _ expected: String) throws {
        #expect(try V.text(hex, TDSTypeInfo(type: .intN, length: hex.count / 2)) == expected)
        let fixed: TDSTypeID = [1: .int1, 2: .int2, 4: .int4, 8: .int8][hex.count / 2]!
        #expect(try V.text(hex, TDSTypeInfo(type: fixed)) == expected)
    }

    @Test("A value with the wrong byte count throws a sentence rather than reading garbage: catches an int read from three bytes")
    func wrongLengths() {
        #expect(throws: SQLServerValueError.self) { try V.text("010203", .int) }
        #expect(throws: SQLServerValueError.self) { try V.text("0102", .uniqueidentifier) }
        #expect(throws: SQLServerValueError.self) { try V.text("0000", .date) }
        #expect(throws: SQLServerValueError.self) { try V.text("01020304", .decimal(5, 2)) }
        do {
            _ = try V.text("010203", .int)
        } catch {
            #expect(error.localizedDescription == "The server sent 3 bytes for an integer, which takes 1, 2, 4 or 8.")
        }
    }

    @Test("bit reads as 1 or 0, and text writes as SQL Server reads it: true, false or any whole number: catches 'yes' accepted as a bit")
    func bits() throws {
        #expect(try V.text("01", .bit) == "1" && V.text("00", .bit) == "0" && V.text("01", TDSTypeInfo(type: .bit)) == "1")
        for (text, byte) in [("true", "01"), ("True", "01"), ("TRUE", "01"), ("false", "00"), ("False", "00"), ("FALSE", "00"), ("1", "01"), ("0", "00")] {
            #expect(try V.wire(text, .bit) == "01" + byte, "\(text)")
            #expect(try V.wire(text, .bit, for: .bulkLoad) == "01" + byte, "\(text)")
        }
        #expect(try V.wire(" 2 ", .bit) == "0101" && V.wire("-1", .bit) == "0101")
        #expect(throws: SQLServerValueError.self) { try V.wire("yes", .bit) }
        #expect(throws: SQLServerValueError.self) { try V.wire("1.5", .bit) }
    }

    @Test("real and float read in the shortest text that reads back the same, with SQL Server’s exponent style: catches 0.1 shown as 0.100000001",
          arguments: [("CDCCCC3D", "0.1"), ("9A9999999999B93F", "0.1"), ("408CB5781DAF1544", "1E+20"), ("48AFBC9AF2D77A3E", "1E-07"),
                      ("350F63BAB4697B43", "1.2345678901234568E+17"), ("343333333333D33F", "0.30000000000000004"), ("000000000000F03F", "1"),
                      ("00000000000004C0", "-2.5"), ("0000804B", "16777216"), ("0000C0BF", "-1.5")])
    func floats(_ hex: String, _ expected: String) throws {
        #expect(try V.text(hex, TDSTypeInfo(type: .floatN, length: hex.count / 2)) == expected)
        #expect(try V.roundTrip(expected, TDSTypeInfo(type: .floatN, length: hex.count / 2)) == expected)
    }

    @Test("real and float refuse what SQL Server can’t store: NaN, infinity, out of range and hex: catches 1e39 written as an infinite real")
    func floatProblems() throws {
        #expect(try V.wire("1e39", .float) == "08" + V.hex(TDSBytes.littleEndian((1e39 as Double).bitPattern, count: 8)))
        #expect(throws: SQLServerValueError.self) { try V.wire("1e39", .real) }
        #expect(throws: SQLServerValueError.self) { try V.wire("NaN", .float) }
        #expect(throws: SQLServerValueError.self) { try V.wire("inf", .float) }
        #expect(throws: SQLServerValueError.self) { try V.wire("0x10", .float) }
        #expect(throws: SQLServerValueError.self) { try V.wire("abc", .float) }
        #expect(try V.wire(" 1.5 ", .real) == "040000C03F")
    }

    @Test("decimal reads every digit of its scale from its 128-bit magnitude, sign byte 0 meaning negative: catches 1.50 shown as 1.5 or 0.05 as .05",
          arguments: [("0196000000", 5, 2, "1.50"), ("0005000000", 5, 2, "-0.05"), ("0000000000", 5, 2, "0.00"), ("0100000000", 9, 0, "0"),
                      ("01FFFFFFFF3F228A097AC4865AA84C3B4B", 38, 0, "99999999999999999999999999999999999999"),
                      ("01FFFFFFFF3F228A097AC4865AA84C3B4B", 38, 38, "0.99999999999999999999999999999999999999"),
                      ("00FFFFFFFF3F228A097AC4865AA84C3B4B", 38, 38, "-0.99999999999999999999999999999999999999"),
                      ("01000000000000000001000000", 28, 0, "18446744073709551616"), ("01000000000000000001000000", 28, 4, "1844674407370955.1616"),
                      ("01FFFFE7890423C78A", 19, 0, "9999999999999999999")])
    func decimals(_ hex: String, _ precision: Int, _ scale: Int, _ expected: String) throws {
        let type = TDSTypeInfo.decimal(precision, scale)
        #expect(try V.text(hex, type) == expected)
        #expect(try V.text(hex, .numeric(precision, scale)) == expected)
        #expect(try V.roundTrip(expected, type) == expected)
    }

    @Test("decimal text is rounded to the scale half away from zero, as SQL Server rounds, and refused when it doesn’t fit: catches 1.235 sent as 1.23")
    func decimalWriting() throws {
        #expect(try V.roundTrip("1.235", .decimal(5, 2)) == "1.24")
        #expect(try V.roundTrip("-1.235", .decimal(5, 2)) == "-1.24")
        #expect(try V.roundTrip(" +12.5 ", .decimal(10, 2)) == "12.50")
        #expect(try V.roundTrip(".5", .decimal(10, 2)) == "0.50")
        #expect(try V.roundTrip("5.", .decimal(10, 2)) == "5.00")
        #expect(try V.roundTrip("1.5e3", .decimal(10, 2)) == "1500.00")
        #expect(try V.wire("1.50", .decimal(5, 2)) == "050196000000")
        #expect(try V.wire("-0.05", .decimal(5, 2)) == "050005000000")
        do {
            _ = try V.wire("1234.5", .decimal(5, 2))
            Issue.record("A number too big for decimal(5,2) was sent.")
        } catch {
            #expect(error.localizedDescription == "“1234.5” is too big for decimal(5,2), which holds up to 3 digits before the decimal point.")
        }
        #expect(throws: SQLServerValueError.self) { try V.wire("NaN", .decimal(10, 2)) }
        #expect(throws: SQLServerValueError.self) { try V.wire("12a", .decimal(10, 2)) }
    }

    @Test("money comes high half first with four decimals, to its limits: catches the halves swapped or money shown through a Double",
          arguments: [("0000000008E20100", "12.3400"), ("FFFFFFFFF0D8FFFF", "-1.0000"), ("0000008000000000", "-922337203685477.5808"),
                      ("FFFFFF7FFFFFFFFF", "922337203685477.5807"), ("FFFFFFFFFFFFFFFF", "-0.0001"), ("00000080", "-214748.3648"), ("FFFFFF7F", "214748.3647")])
    func money(_ hex: String, _ expected: String) throws {
        let type = TDSTypeInfo(type: .moneyN, length: hex.count / 2)
        #expect(try V.text(hex, type) == expected)
        #expect(try V.text(hex, TDSTypeInfo(type: hex.count == 8 ? .money4 : .money)) == expected)
        #expect(try V.wire(expected, type) == String(format: "%02X", hex.count / 2) + hex)
    }

    @Test("money text reads with a currency sign and thousands separators, rounded to four decimals half away from zero: catches $1,234.56 refused")
    func moneyWriting() throws {
        #expect(try V.roundTrip("$1,234.56", .money) == "1234.5600")
        #expect(try V.roundTrip("1.00005", .money) == "1.0001")
        #expect(try V.roundTrip("-1.00005", .money) == "-1.0001")
        #expect(throws: SQLServerValueError.self) { try V.wire("214748.3648", .smallmoney) }
        #expect(throws: SQLServerValueError.self) { try V.wire("922337203685477.5808", .money) }
        #expect(throws: SQLServerValueError.self) { try V.wire("lots", .money) }
    }

    @Test("Integer text is checked against its type’s range: catches 300 sent as a tinyint")
    func integerWriting() throws {
        #expect(try V.wire("255", .tinyint) == "01FF" && V.wire("-9223372036854775808", .bigint) == "080000000000000080")
        do {
            _ = try V.wire("300", .tinyint)
            Issue.record("300 was sent as a tinyint.")
        } catch {
            #expect(error.localizedDescription == "“300” is out of range for tinyint, which holds 0 to 255.")
        }
        #expect(throws: SQLServerValueError.self) { try V.wire("1.0", .int) }
        #expect(throws: SQLServerValueError.self) { try V.wire("9223372036854775808", .bigint) }
    }

    // MARK: GUIDs and binary

    @Test("A GUID’s first three groups are little-endian on the wire and show in upper case: catches GUIDs shown in wire order")
    func guids() throws {
        #expect(try V.text("0403020106050807090A0B0C0D0E0F10", .uniqueidentifier) == "01020304-0506-0708-090A-0B0C0D0E0F10")
        #expect(try V.wire("01020304-0506-0708-090a-0b0c0d0e0f10", .uniqueidentifier) == "100403020106050807090A0B0C0D0E0F10")
        #expect(try V.wire("{01020304-0506-0708-090A-0B0C0D0E0F10}", .uniqueidentifier) == "100403020106050807090A0B0C0D0E0F10")
        #expect(throws: SQLServerValueError.self) { try V.wire("0102030405060708090A0B0C0D0E0F10", .uniqueidentifier) }
        #expect(throws: SQLServerValueError.self) { try V.wire("01020304-0506-0708-090A-0B0C0D0E0F10xyz", .uniqueidentifier) }
    }

    @Test("Binary reads as 0x and upper-case hex, empty as 0x, a rowversion too, and writes back from hex: catches an empty varbinary shown as NULL")
    func binary() throws {
        #expect(try V.text("", .varbinary(10)) == "0x" && V.text("000AFF", .varbinary(10)) == "0x000AFF")
        #expect(try V.text("00000000000007D1", .rowversion) == "0x00000000000007D1")
        #expect(try V.wire("0x0a1b", .varbinary(10)) == "02000A1B")
        #expect(try V.wire("0x", .varbinary(10)) == "0000")
        #expect(try V.wire(nil, .varbinary(10)) == "FFFF" && V.wire(nil, .varbinary(nil)) == "FFFFFFFFFFFFFFFF")
        #expect(throws: SQLServerValueError.self) { try V.wire("0x123", .varbinary(10)) }
        #expect(throws: SQLServerValueError.self) { try V.wire("ABCD", .varbinary(10)) }
        #expect(throws: SQLServerValueError.self) { try V.wire("0x010203", .binary(2)) }
    }

    // MARK: Dates and times

    @Test("date reads its three bytes of days from 0001-01-01, to 9999-12-31: catches the year 1 or 9999 off by a day",
          arguments: [("000000", "0001-01-01"), ("DAB937", "9999-12-31"), ("C5460B", "2024-05-08")])
    func dates(_ hex: String, _ expected: String) throws {
        #expect(try V.text(hex, .date) == expected)
        #expect(try V.wire(expected, .date) == "03" + hex)
    }

    @Test("time(n) reads n fractional digits, none for time(0), to the last tick of the day: catches time(7)’s last tick shown as 24:00",
          arguments: [("FFBF692AC9", 7, "23:59:59.9999999"), ("7F5101", 0, "23:59:59"), ("952CB302", 3, "12:34:56.789"), ("000000", 2, "00:00:00.00")])
    func times(_ hex: String, _ scale: Int, _ expected: String) throws {
        #expect(try V.text(hex, .time(scale)) == expected)
        #expect(try V.roundTrip(expected, .time(scale)) == expected)
    }

    @Test("datetime2 is the time’s bytes then the date’s, with its own scale’s digits: catches the date and time read in the wrong order")
    func dateTime2() throws {
        #expect(try V.text("FFBF692AC9DAB937", .datetime2(7)) == "9999-12-31 23:59:59.9999999")
        #expect(try V.text("000000000000", .datetime2(0)) == "0001-01-01 00:00:00")
        #expect(try V.roundTrip("2024-05-08 12:35:29.123", .datetime2(3)) == "2024-05-08 12:35:29.123")
        #expect(try V.roundTrip("2024-05-08T12:35:29.12345678", .datetime2(7)) == "2024-05-08 12:35:29.1234568")
        #expect(try V.roundTrip("2024-05-08", .datetime2(2)) == "2024-05-08 00:00:00.00")
        #expect(try V.roundTrip("2024-05-08 23:59:59.9995", .datetime2(3)) == "2024-05-09 00:00:00.000")
        #expect(try V.roundTrip("9999-12-31 23:59:59.99999999", .datetime2(7)) == "9999-12-31 23:59:59.9999999")
        #expect(try V.roundTrip("2024-05-08 12:00:00.99999996", .datetime2(7)) == "2024-05-08 12:00:00.9999999")
        #expect(throws: SQLServerValueError.self) { try V.wire("9999-12-31 23:59:59.9995", .datetime2(3)) }
        #expect(throws: SQLServerValueError.self) { try V.wire("2024-02-30", .datetime2(7)) }
    }

    @Test("datetimeoffset is stored in UTC and shown in local time with its offset, out to ±14:00: catches the UTC time shown as local")
    func dateTimeOffsets() throws {
        #expect(try V.text("075B9DDC02C5460BDF02", .datetimeOffset(7)) == "2024-05-08 12:35:29.1234567 +12:15")
        #expect(try V.text("00B0BD5875C5460BB8FC", .datetimeOffset(7)) == "2024-05-08 00:00:00.0000000 -14:00")
        #expect(try V.text("0010ACD153C4460B4803", .datetimeOffset(7)) == "2024-05-08 00:00:00.0000000 +14:00")
        #expect(try V.wire("2024-05-08 12:35:29.1234567 +12:15", .datetimeOffset(7)) == "0A075B9DDC02C5460BDF02")
        #expect(try V.roundTrip("2024-05-08T12:35:29Z", .datetimeOffset(0)) == "2024-05-08 12:35:29 +00:00")
        #expect(try V.roundTrip("2024-05-08 12:35:29", .datetimeOffset(3)) == "2024-05-08 12:35:29.000 +00:00")
        #expect(throws: SQLServerValueError.self) { try V.wire("0001-01-01 00:00:00 +05:00", .datetimeOffset(7)) }
        #expect(throws: SQLServerValueError.self) { try V.wire("2024-05-08 12:00 +15:00", .datetimeOffset(7)) }
    }

    @Test("datetime reads 1/300-second ticks as SQL Server shows them (.003, .007), from 1753 to 9999: catches milliseconds truncated rather than rounded")
    func datetimes() throws {
        #expect(try V.text("0000000000000000", .datetime) == "1900-01-01 00:00:00.000")
        #expect(try V.text("462EFFFF00000000", .datetime) == "1753-01-01 00:00:00.000")
        #expect(try V.text("7F242D00FF818B01", .datetime) == "9999-12-31 23:59:59.997")
        #expect(try V.text("6AB100001180CF00", .datetime) == "2024-05-08 12:35:29.123")
        #expect(try V.text("0000000001000000", .datetime) == "1900-01-01 00:00:00.003")
        #expect(try V.text("0000000002000000", .datetime) == "1900-01-01 00:00:00.007")
        #expect(try V.text("6AB100001180CF00", TDSTypeInfo(type: .datetime)) == "2024-05-08 12:35:29.123")
    }

    @Test("datetime text rounds to the nearest 1/300 second, .999 carrying into the next day: catches 23:59:59.999 written as the same day",
          arguments: [("2024-12-31 23:59:59.999", "2025-01-01 00:00:00.000"), ("2024-12-31 23:59:59.998", "2024-12-31 23:59:59.997"),
                      ("2024-12-31 23:59:59.995", "2024-12-31 23:59:59.997"), ("2024-12-31 23:59:59.994", "2024-12-31 23:59:59.993"),
                      ("2024-12-31 23:59:59.991", "2024-12-31 23:59:59.990"), ("1753-01-01", "1753-01-01 00:00:00.000"),
                      ("9999-12-31 23:59:59.997", "9999-12-31 23:59:59.997"), ("2024-05-08T12:35:29.123", "2024-05-08 12:35:29.123")])
    func datetimeRounding(_ text: String, _ expected: String) throws {
        #expect(try V.roundTrip(text, .datetime) == expected)
    }

    @Test("datetime text outside 1753–9999 is refused, 9999-12-31 23:59:59.999 included: catches a carry past the last day")
    func datetimeRange() {
        #expect(throws: SQLServerValueError.self) { try V.wire("1752-12-31 23:59:59", .datetime) }
        #expect(throws: SQLServerValueError.self) { try V.wire("9999-12-31 23:59:59.999", .datetime) }
    }

    @Test("smalldatetime reads to the minute and rounds at 29.999 seconds as SQL Server does, through 2079-06-06 23:59: catches 29.998 rounded up")
    func smallDatetimes() throws {
        #expect(try V.text("00000000", .smalldatetime) == "1900-01-01 00:00:00")
        #expect(try V.text("FFFF9F05", .smalldatetime) == "2079-06-06 23:59:00")
        #expect(try V.text("6AB1F302", .smalldatetime) == "2024-05-08 12:35:00")
        #expect(try V.roundTrip("2024-05-08 12:35:29.998", .smalldatetime) == "2024-05-08 12:35:00")
        #expect(try V.roundTrip("2024-05-08 12:35:29.999", .smalldatetime) == "2024-05-08 12:36:00")
        #expect(try V.roundTrip("2024-05-08 23:59:30", .smalldatetime) == "2024-05-09 00:00:00")
        #expect(throws: SQLServerValueError.self) { try V.wire("2079-06-06 23:59:30", .smalldatetime) }
        #expect(throws: SQLServerValueError.self) { try V.wire("1899-12-31", .smalldatetime) }
    }

    @Test("Date and time text reads ISO forms with a T or a space, slashes and compact dates, and says what’s wrong with the rest: catches February 30 accepted")
    func temporalText() throws {
        #expect(try V.roundTrip("2024/05/08", .date) == "2024-05-08" && V.roundTrip("20240508", .date) == "2024-05-08")
        #expect(try V.roundTrip(" 2024-5-8 ", .date) == "2024-05-08")
        let problems: [(String, TDSTypeInfo, String)] = [
            ("2024-02-30", .date, "“2024-02-30” isn’t a date: February 2024 has 29 days."),
            ("2024-13-01", .date, "“2024-13-01” isn’t a date: there’s no month 13."),
            ("25:00", .time(7), "“25:00” isn’t a time of day: hours go up to 23, and minutes and seconds up to 59."),
            ("tomorrow", .datetime2(7), "“tomorrow” isn’t a date and time."),
        ]
        for (text, type, message) in problems {
            do {
                _ = try V.wire(text, type)
                Issue.record("“\(text)” was sent.")
            } catch {
                #expect(error.localizedDescription == message)
            }
        }
        #expect(try V.roundTrip("23:59:59.99999999", .time(7)) == "23:59:59.9999999")
        #expect(throws: SQLServerValueError.self) { try V.wire("23:59:59.9995", .time(3)) }
        #expect(throws: SQLServerValueError.self) { try V.wire("12:00", .date) }
    }

    // MARK: Text

    @Test("nvarchar reads UTF-16LE, a lone surrogate as U+FFFD instead of failing the whole value: catches a cell lost to one bad code unit")
    func nvarchar() throws {
        #expect(try V.text(V.hex(TDSText.utf16Bytes("Ünïcödé 日本 🐶")), .nvarchar(50)) == "Ünïcödé 日本 🐶")
        #expect(try V.text("410000D84200", .nvarchar(50)) == "A\u{FFFD}B")
        #expect(try V.text("", .nvarchar(50)) == "")
        #expect(try V.text("4100", TDSTypeInfo(type: .nText)) == "A")
        #expect(try V.wire("Ab", .nvarchar(10)) == "040041006200")
        #expect(try V.wire("", .nvarchar(10)) == "0000")
        #expect(throws: SQLServerValueError.self) { try V.wire("abc", .nvarchar(2)) }
    }

    @Test("A value cut short in the middle of a character drops the half character: catches U+FFFD shown at the end of a cut value")
    func cutCharacters() throws {
        #expect(try V.cut("410042", .nvarchar(nil), limit: nil, truncated: true) == ("A", true))
        #expect(try V.cut("41003DD8", .nvarchar(nil), limit: nil, truncated: true) == ("A", true))
        #expect(try V.cut("41E697", .varchar(nil, collation: V.collation("0904D02400")), limit: nil, truncated: true) == ("A", true))
        #expect(try V.cut("4193", .varchar(nil, collation: V.collation("1104D00000")), limit: nil, truncated: true) == ("A", true))
        #expect(try V.cut("4193", .varchar(nil, collation: V.collation("1104D00000")), limit: nil) == ("A\u{FFFD}", false))
    }

    @Test("limit cuts text at characters and binary at bytes, and says so: catches a surrogate pair split by the cut")
    func limits() throws {
        #expect(try V.cut(V.hex(TDSText.utf16Bytes("🐶🐱🐭")), .nvarchar(nil), limit: 2) == ("🐶🐱", true))
        #expect(try V.cut(V.hex(TDSText.utf16Bytes("abc")), .nvarchar(nil), limit: 3) == ("abc", false))
        #expect(try V.cut("616263", .varchar(nil, collation: V.collation("0904D00034")), limit: 2) == ("ab", true))
        #expect(try V.cut("0102030405", .varbinary(nil), limit: 2) == ("0x0102", true))
        #expect(try V.cut("E697A5E69CACE8AA9E", .varchar(nil, collation: V.collation("0904D02400")), limit: 2) == ("日本", true))
        #expect(try V.cut("93FA967B8CEA", .varchar(nil, collation: V.collation("1104D00000")), limit: 2) == ("日本", true))
        #expect(try V.cut("2A000000", .int, limit: 1) == ("42", false))
    }

    @Test("xml reads as its UTF-16 text and json as its UTF-8 text: catches XML decoded as UTF-8")
    func xmlAndJSON() throws {
        #expect(try V.text(V.hex(TDSText.utf16Bytes("<a b=\"1\">é</a>")), .xml) == "<a b=\"1\">é</a>")
        #expect(try V.text("FFFE" + V.hex(TDSText.utf16Bytes("<a/>")), .xml) == "<a/>")
        #expect(try V.text(V.hex(Array("{\"a\":[1,2.50]}".utf8)), .json) == "{\"a\":[1,2.50]}")
        #expect(try V.wire("<a/>", .xml) == "0800000000000000" + "08000000" + V.hex(TDSText.utf16Bytes("<a/>")) + "00000000")
        let declared = try SQLServerValueCodec.encode("<?xml version=\"1.0\" encoding=\"utf-8\"?><a/>", as: .xml, for: .bulkLoad)
        #expect(V.data(of: declared, as: .xml, for: .bulkLoad) == TDSText.utf16Bytes("<?xml version=\"1.0\" encoding=\"UTF-16\"?><a/>"))
        #expect(TDSValueEncoder.utf16Declared(" <?xml version='1.0' encoding = 'ISO-8859-1' ?><a/>") == " <?xml version='1.0' encoding = 'UTF-16' ?><a/>")
        #expect(TDSValueEncoder.utf16Declared("<?xml version=\"1.0\"?><a/>") == "<?xml version=\"1.0\"?><a/>")
        #expect(TDSValueEncoder.utf16Declared("<a encoding=\"x\"/>") == "<a encoding=\"x\"/>")
        #expect(TDSTypeInfo.xml.sendable(for: .parameter) == .nvarchar(nil) && TDSTypeInfo.xml.sendable(for: .bulkLoad) == .nvarchar(nil))
    }

    // MARK: Vectors and sql_variant

    @Test("A vector reads as a JSON array, float32 and float16, each element in its shortest exact form: catches 0.1 in float16 shown as 0.0999755859375")
    func vectors() throws {
        #expect(try V.text("A9010300000000000000803F00002040000040C0", .vector(3)) == "[1,2.5,-3]")
        #expect(try V.text("A901030001000000003C662E00C0", .vector(3, float16: true)) == "[1,0.1,-2]")
        #expect(try V.text("A901020001000000FF7B0100", .vector(2, float16: true)) == "[65504,6E-08]")
        #expect(throws: SQLServerValueError.self) { try V.text("AA010300000000000000803F00002040000040C0", .vector(3)) }
        let bytes = try TDSVector.bytes("[1, 2.5, -3]", dimensions: 3, elementType: 0)
        #expect(V.hex(bytes) == "A9010300000000000000803F00002040000040C0")
        #expect(V.hex(try TDSVector.bytes("[1,0.1,-2]", dimensions: 3, elementType: 1)) == "A901030001000000003C662E00C0")
        #expect(throws: SQLServerValueError.self) { try TDSVector.bytes("[1, 2]", dimensions: 3, elementType: 0) }
        #expect(throws: SQLServerValueError.self) { try TDSVector.bytes("[1e6]", dimensions: 1, elementType: 1) }
        #expect(throws: SQLServerValueError.self) { try TDSVector.bytes("[1, \"a\"]", dimensions: nil, elementType: 0) }
    }

    @Test("Half floats convert both ways with ties to even, subnormals included: catches float16 subnormals read as zero")
    func halfFloats() {
        for bits: UInt16 in [0x0000, 0x8000, 0x0001, 0x03FF, 0x0400, 0x3C00, 0x3555, 0x7BFF, 0xFBFF, 0x2E66] {
            #expect(TDSVector.half(from: TDSVector.float(fromHalf: bits)) == bits)
        }
        #expect(TDSVector.half(from: 65520) == nil && TDSVector.half(from: 1e-9) == 0 && TDSVector.half(from: 1 + 1.0 / 2048) == 0x3C00)
    }

    @Test("sql_variant reads its value in its own type, from fixed integers to strings with their collation: catches an int variant shown as hex")
    func variants() throws {
        #expect(try V.text("38002A000000", .sqlVariant) == "42")
        #expect(try V.text("E7070904D00034" + "0600" + "610062006300", .sqlVariant) == "abc")
        #expect(try V.text("A7070904D00034" + "0300" + "616263", .sqlVariant) == "abc")
        #expect(try V.text("6A0205020196000000", .sqlVariant) == "1.50")
        #expect(try V.text("2A0103" + "952CB302" + "C5460B", .sqlVariant) == "2024-05-08 12:34:56.789")
        #expect(try V.text("3D00" + "6AB100001180CF00", .sqlVariant) == "2024-05-08 12:35:29.123")
        #expect(try V.text("", .sqlVariant) == nil)
        #expect(throws: SQLServerValueError.self) { try V.text("F100", .sqlVariant) }
        #expect(SQLServerValueCodec.variantType(of: TDSValue(bytes: Data(V.bytes("6A0205020196000000"))))?.sqlTypeName == "decimal(5,2)")
    }

    // MARK: NULL and framing

    @Test("NULL writes each length class’s marker, and every value carries its own length: catches NULL sent as an empty string")
    func framing() throws {
        #expect(try V.wire(nil, .int) == "00" && V.wire(nil, .nvarchar(10)) == "FFFF" && V.wire(nil, .nvarchar(nil)) == "FFFFFFFFFFFFFFFF")
        #expect(try V.wire(nil, .xml) == "FFFFFFFFFFFFFFFF" && V.wire(nil, .datetime2(7)) == "00")
        #expect(try V.wire("42", .int) == "042A000000" && V.wire("42", TDSTypeInfo(type: .int4)) == "042A000000")
        #expect(try V.wire("", .nvarchar(nil)) == "000000000000000000000000")
        #expect(try SQLServerValueCodec.text(of: .null, type: .int, limit: nil) == (nil, false))
    }
}
