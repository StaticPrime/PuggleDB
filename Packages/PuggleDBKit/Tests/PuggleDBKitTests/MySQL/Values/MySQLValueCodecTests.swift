import Foundation
import Testing
@testable import PuggleDBKit

/// MySQL’s values from their row bytes to canonical text, in both protocols: integers, decimals, floating point, BIT,
/// dates and times, strings, binary, JSON and vectors, at their boundaries. The expected texts are what MySQL 8.0.46
/// and 8.4.13 wrote for the same values.
@Suite("MySQL value codec", .timeLimit(.minutes(1)))
struct MySQLValueCodecTests {
    private typealias V = MySQLValueVectors

    // MARK: Integers

    /// Integer types, their flags, a binary row’s bytes and the text MySQL wrote.
    static let integers: [(MySQLFieldType, MySQLColumnFlags, String, String)] = [
        (MySQLFieldType.tiny, MySQLColumnFlags([]), "80", "-128"), (.tiny, [.unsigned], "FF", "255"), (.tiny, [], "7F", "127"),
        (.short, [], "0080", "-32768"), (.short, [.unsigned], "FFFF", "65535"), (.int24, [], "000080FF", "-8388608"),
        (.int24, [.unsigned], "FFFFFF00", "16777215"), (.long, [], "00000080", "-2147483648"), (.long, [.unsigned], "FFFFFFFF", "4294967295"),
        (.longLong, [], "0000000000000080", "-9223372036854775808"), (.longLong, [], "FFFFFFFFFFFFFF7F", "9223372036854775807"),
        (.longLong, [.unsigned], "FFFFFFFFFFFFFFFF", "18446744073709551615"), (.long, [], "2A000000", "42"),
    ]

    @Test("Binary integers read by their type’s size and sign, to every limit: catches TINYINT UNSIGNED 255 shown as -1 or MEDIUMINT read as three bytes",
          arguments: integers)
    func binaryIntegers(_ type: MySQLFieldType, _ flags: MySQLColumnFlags, _ hex: String, _ expected: String) throws {
        #expect(try V.binaryRow(hex, V.column(type, flags: flags)) == expected)
        #expect(try V.textRow(text: expected, V.column(type, flags: flags)).0 == expected)
    }

    @Test("ZEROFILL integers and YEAR keep their leading zeros in binary rows as the text protocol writes them: catches YEAR 0 shown as 0 instead of 0000")
    func zeroFill() throws {
        #expect(try V.binaryRow("2A000000", V.column(.long, length: 5, flags: [.unsigned, .zerofill])) == "00042")
        #expect(try V.binaryRow("0000", V.column(.year, length: 4, flags: [.unsigned, .zerofill, .number])) == "0000")
        #expect(try V.binaryRow("6B08", V.column(.year, length: 4, flags: [.unsigned, .zerofill, .number])) == "2155")
        #expect(try V.binaryRow("6D07", V.column(.year, length: 4, flags: [.unsigned, .zerofill, .number])) == "1901")
        // MySQL 8.4 sends YEAR(NOW()) as YEAR without ZEROFILL.
        #expect(try V.binaryRow("EA07", V.column(.year, length: 4, flags: [.unsigned, .number])) == "2026")
        #expect(try V.binaryRow("39300000", V.column(.long, length: 3, flags: [.unsigned, .zerofill])) == "12345")
        #expect(try V.textRow(text: "00042", V.column(.long, length: 5, flags: [.unsigned, .zerofill])).0 == "00042")
    }

    @Test("A binary value with the wrong byte count throws a sentence rather than reading garbage: catches an INT read from three bytes")
    func wrongLengths() {
        #expect(throws: MySQLValueError.self) { try V.binaryRow("010203", V.column(.long)) }
        #expect(throws: MySQLValueError.self) { try V.binaryRow("0102", V.column(.longLong)) }
        #expect(throws: MySQLValueError.self) { try V.binaryRow("010203", V.column(.double)) }
        #expect(throws: MySQLValueError.self) { try V.binaryRow("010203", V.column(.date)) }
        #expect(throws: MySQLValueError.self) { try V.binaryRow("0102030405", V.column(.time)) }
        do {
            _ = try V.binaryRow("010203", V.column(.long))
        } catch {
            #expect(error.localizedDescription == "The server sent 3 bytes for int, which takes 4.")
        }
    }

    @Test("Numbers and dates in text rows must be digits: catches a corrupt row read as a number")
    func textNumbersAreDigits() throws {
        #expect(throws: MySQLValueError.self) { try V.textRow(text: "１２", V.column(.long)) }
        #expect(try V.textRow(text: "-12345678.90", V.column(.newDecimal, length: 12, decimals: 2)).0 == "-12345678.90")
    }

    // MARK: DECIMAL

    @Test("DECIMAL keeps every digit of its scale in both protocols, to 65 digits: catches 1.50 shown as 1.5 or a big value rounded through a double",
          arguments: ["1.50", "-0.05", "0.00", "99999999999999999999999999999999999999999999999999999999999999999", "-0.000000000000000000000000000001",
                      "12345678.90", "-2147483648.0000"])
    func decimals(_ text: String) throws {
        let column = V.column(.newDecimal, length: 67, decimals: 30)
        #expect(try V.textRow(text: text, column).0 == text)
        #expect(try MySQLValueCodec.text(fromBinaryProtocol: Data(text.utf8), column: column, limit: nil, spatialSystems: .builtIn).text == text)
    }

    // MARK: FLOAT and DOUBLE

    /// Doubles and the text MySQL wrote for each.
    static let doubleTexts: [(Double, String)] = [
        (0.1, "0.1"), (1_234_567, "1234567"), (123_456_789, "123456789"), (1.7976931348623157e308, "1.7976931348623157e308"),
        (2.2250738585072014e-308, "2.2250738585072014e-308"), (5e-324, "5e-324"), (0.30000000000000004, "0.30000000000000004"),
        (3.141592653589793, "3.141592653589793"), (100, "100"), (-2.5, "-2.5"), (1e20, "1e20"), (1e15, "1e15"), (1e14, "100000000000000"),
        (1.2345678901234568e17, "1.2345678901234568e17"), (1e-5, "0.00001"), (1e-14, "0.00000000000001"), (1e-15, "0.000000000000001"),
        (1e-16, "1e-16"), (1.2345678901234568e-10, "0.00000000012345678901234568"), (1_234_567_890_123_456.7, "1234567890123456.8"),
        (0.3333333333333333, "0.3333333333333333"), (1e10, "10000000000"), (999_999_999_999_999, "999999999999999"), (1e-4, "0.0001"),
        (12345.6789, "12345.6789"), (0.00001234, "0.00001234"), (1.5e-7, "0.00000015"), (-1.7976931348623157e308, "-1.7976931348623157e308"),
        (1e-13, "0.0000000000001"), (1e22, "1e22"), (1e21, "1e21"), (1.2345678901234567890e19, "1.2345678901234567e19"), (-0.0, "-0"),
        (0, "0"), (1.4142135623730951, "1.4142135623730951"), (2.718281828459045, "2.718281828459045"), (1e308, "1e308"), (1.25, "1.25"),
        (-1e-20, "-1e-20"), (1.5, "1.5"), (3, "3"),
    ]

    @Test("Binary DOUBLEs read as MySQL writes them, shortest digits in fixed notation from 1e-15 to 1e15: catches 1e20 written as 1e+20 or 0.00001 as 1e-05",
          arguments: doubleTexts)
    func doubles(_ value: Double, _ expected: String) throws {
        #expect(try V.binaryRow(V.doubleHex(value), V.column(.double, length: 22, decimals: 31)) == expected)
        #expect(try V.textRow(text: expected, V.column(.double, length: 22, decimals: 31)).0 == expected)
        #expect(Double(expected) == value)
    }

    @Test("Binary FLOATs keep every digit, where the server’s text rows round to six: catches a FLOAT read as the double it widens to",
          arguments: [(Float(0.1), "0.1"), (1_234_567, "1234567"), (Float(Double(123_456_789)), "123456790"), (Float.greatestFiniteMagnitude, "3.4028234e38"),
                      (Float.leastNormalMagnitude, "1.1754944e-38"), (Float.leastNonzeroMagnitude, "1e-45"), (Float(Double(16_777_217)), "16777216"),
                      (3.14159265, "3.1415927"), (0.33333334, "0.33333334"), (100, "100"), (-2.5, "-2.5"), (1e20, "1e20"), (1e15, "1e15"),
                      (123_456, "123456"), (1e-5, "0.00001"), (1e-14, "0.00000000000001"), (1e-16, "1e-16"), (0.0025, "0.0025"), (7e22, "7e22"),
                      (-1.7e38, "-1.7e38"), (0, "0"), (-0.0, "-0")])
    func floats(_ value: Float, _ expected: String) throws {
        #expect(try V.binaryRow(V.floatHex(value), V.column(.float, length: 12, decimals: 31)) == expected)
        #expect(Float(expected) == value)
    }

    /// FLOATs by their bits, with the text each must read as: the ones whose shortest digits MySQL, which reads a number’s
    /// text as a DOUBLE and rounds that, would read as another FLOAT or refuse.
    static let floatsReadTwice: [(UInt32, String)] = [
        (0x15AE_43FD, "7.0385307e-26"), (0x15AE_43FE, "7.0385313e-26"), (0x95AE_43FD, "-7.0385307e-26"), (0x7F7F_FFFF, "3.4028234e38"),
        (0xFF7F_FFFF, "-3.4028234e38"), (0x7F7F_FFFE, "3.4028233e38"),
    ]

    @Test("A FLOAT’s text is one MySQL reads back as the same FLOAT, its DOUBLE rounded: catches 7.038531e-26 read as the FLOAT next to it, or the largest FLOAT refused",
          arguments: floatsReadTwice)
    func floatsReadBack(_ bits: UInt32, _ expected: String) throws {
        let value = Float(bitPattern: bits)
        #expect(try V.binaryRow(V.floatHex(value), V.column(.float, length: 12, decimals: 31)) == expected)
        let read = try #require(Double(expected))
        #expect(Float(read) == value && read.magnitude <= Double(Float.greatestFiniteMagnitude))
    }

    @Test("Any FLOAT’s text has at most 9 significant digits and reads back as that FLOAT as MySQL reads it, denormals too: catches digits lost or invented")
    func floatsRoundTrip() throws {
        // Every exponent, with fractions spread over the range.
        var bits: UInt32 = 1
        var checked = 0
        while bits < Float.infinity.bitPattern {
            let value = Float(bitPattern: bits)
            let text = try #require(try V.binaryRow(V.floatHex(value), V.column(.float, length: 12, decimals: 31)))
            let read = try #require(Double(text))
            guard Float(read) == value, read <= Double(Float.greatestFiniteMagnitude) else {
                Issue.record("\(value) reads as \(text), which MySQL reads as \(Float(read))")
                return
            }
            let digits = text.prefix { $0 != "e" }.filter { $0 != "." }.drop { $0 == "0" }
            #expect(digits.count <= 9 || text.hasSuffix("0"), "\(text)")
            checked += 1
            bits += 104_729
        }
        #expect(checked > 20_000)
    }

    @Test("FLOAT text rows pass through as the server rounded them: catches PuggleDB inventing digits the text protocol never sent")
    func floatTextRows() throws {
        for text in ["1234570", "123457000", "3.40282e38", "1.4013e-45", "16777200", "3.14159", "0.333333", "12345.7"] {
            #expect(try V.textRow(text: text, V.column(.float, length: 12, decimals: 31)).0 == text)
        }
    }

    @Test("FLOAT(M,D) and DOUBLE(M,D) show D decimals in binary rows as text rows do, ZEROFILL padded: catches 123.4567 shown as 123.45670318603516")
    func fixedDecimals() throws {
        #expect(try V.binaryRow(V.floatHex(123.4567), V.column(.float, length: 7, decimals: 4)) == "123.4567")
        #expect(try V.binaryRow(V.doubleHex(12_345_678.91), V.column(.double, length: 10, decimals: 2)) == "12345678.91")
        #expect(try V.binaryRow(V.doubleHex(1.5), V.column(.double, length: 10, decimals: 2)) == "1.50")
        #expect(try V.binaryRow(V.doubleHex(1.5), V.column(.double, length: 10, decimals: 2, flags: [.unsigned, .zerofill])) == "0000001.50")
        #expect(try V.binaryRow(V.doubleHex(2.5), V.column(.double, length: 22, decimals: 0)) == "2")
    }

    // MARK: BIT

    @Test("BIT(n) reads as n binary digits from its big-endian bytes, the same in both protocols: catches BIT(10) shown as 0x0201 or without its leading zeros",
          arguments: [("01", UInt32(1), "1"), ("00", 1, "0"), ("A5", 8, "10100101"), ("0201", 10, "1000000001"), ("0005", 10, "0000000101"),
                      ("FFFFFFFFFFFFFFFF", 64, String(repeating: "1", count: 64)), ("0F", 3, "1111")])
    func bits(_ hex: String, _ width: UInt32, _ expected: String) throws {
        let column = V.column(.bit, length: width, flags: [.unsigned])
        #expect(try V.textRow(hex, column) == expected)
        #expect(try V.binaryRow(hex, column) == expected)
    }

    @Test("A column said to be wider than MySQL allows pads only as far as MySQL could (BIT’s 64 digits, ZEROFILL’s 255), whatever a broken or hostile server sends: catches a value padded with up to 4 GB of zeros")
    func widthsPastMySQLs() throws {
        let bit = V.column(.bit, length: 100_000, flags: [.unsigned])
        #expect(try V.textRow("05", bit) == String(repeating: "0", count: 61) + "101")
        #expect(try V.binaryRow("05", bit) == String(repeating: "0", count: 61) + "101")
        #expect(try V.binaryRow("2A000000", V.column(.long, length: 100_000, flags: [.unsigned, .zerofill])) == String(repeating: "0", count: 253) + "42")
        #expect(try V.binaryRow(V.doubleHex(1.5), V.column(.double, length: 100_000, decimals: 2, flags: [.unsigned, .zerofill]))
            == String(repeating: "0", count: 251) + "1.50")
    }

    // MARK: Dates and times

    @Test("Binary DATEs read from 0, 4, 7 or 11 bytes, zero dates as MySQL writes them: catches 0000-00-00 failing to read")
    func dates() throws {
        let column = V.column(.date, length: 10, flags: [.binary])
        #expect(try V.binaryRow("", column) == "0000-00-00")
        #expect(try V.binaryRow("E8070508", column) == "2024-05-08")
        #expect(try V.binaryRow("E8070000", column) == "2024-00-00")
        #expect(try V.binaryRow("01000101", column) == "0001-01-01")
        #expect(try V.binaryRow("0F270C1F", column) == "9999-12-31")
        #expect(try V.binaryRow("E80705080C231D", column) == "2024-05-08")
        #expect(try V.textRow(text: "0000-00-00", column).0 == "0000-00-00")
    }

    @Test("Binary DATETIMEs and TIMESTAMPs show the column’s fractional digits, zero dates included: catches DATETIME(3) losing .123 or 0000-00-00 00:00:00.000 losing its zeros",
          arguments: [("", UInt8(0), "0000-00-00 00:00:00"), ("", 3, "0000-00-00 00:00:00.000"), ("E807021D173B3B78E00100", 3, "2024-02-29 23:59:59.123"),
                      ("0F270C1F173B3B3F420F00", 6, "9999-12-31 23:59:59.999999"), ("E80705080C231D", 0, "2024-05-08 12:35:29"),
                      ("E8070508", 0, "2024-05-08 00:00:00"), ("B2070101000001", 6, "1970-01-01 00:00:01.000000"),
                      ("E80705000C0000", 0, "2024-05-00 12:00:00"), ("E80705080C231D3F420F00", 31, "2024-05-08 12:35:29.999999"),
                      ("E80705080C231D01000000", 31, "2024-05-08 12:35:29.000001"), ("E80705080C231D", 31, "2024-05-08 12:35:29")])
    func dateTimes(_ hex: String, _ decimals: UInt8, _ expected: String) throws {
        #expect(try V.binaryRow(hex, V.column(.dateTime, decimals: decimals, flags: [.binary])) == expected)
        #expect(try V.binaryRow(hex, V.column(.timestamp, decimals: decimals, flags: [.binary])) == expected)
    }

    @Test("Binary TIMEs read negative and past 24 hours with the column’s fractional digits: catches -838:59:59 shown as 22:59:59 or -00:00:00.50 losing its sign",
          arguments: [("", UInt8(0), "00:00:00"), ("", 6, "00:00:00.000000"), ("0122000000163B3B", 0, "-838:59:59"),
                      ("0022000000163B3B", 6, "838:59:59.000000"), ("010000000000000020A10700", 2, "-00:00:00.50"), ("0004000000040000", 0, "100:00:00"),
                      ("01000000000C223801000000", 6, "-12:34:56.000001"), ("0000000000173B3B", 0, "23:59:59"),
                      ("00000000000C223801000000", 31, "12:34:56.000001"), ("0000000000173B3B", 31, "23:59:59")])
    func times(_ hex: String, _ decimals: UInt8, _ expected: String) throws {
        #expect(try V.binaryRow(hex, V.column(.time, decimals: decimals, flags: [.binary])) == expected)
    }

    @Test("Temporal text rows pass through as the server wrote them: catches a TIME past 24 hours or a zero date being rewritten",
          arguments: [(MySQLFieldType.time, "-838:59:59"), (.time, "838:59:59.000000"), (.time, "-00:00:00.50"), (.time, "100:00:00"),
                      (.date, "0000-00-00"), (.date, "2024-00-00"), (.dateTime, "2024-05-00 12:00:00"), (.timestamp, "9999-12-31 23:59:59.999999")])
    func temporalText(_ type: MySQLFieldType, _ text: String) throws {
        #expect(try V.textRow(text: text, V.column(type, decimals: 6, flags: [.binary])).0 == text)
    }

    // MARK: Text and binary

    @Test("Text reads in its column’s character set, every one the servers send: catches latin1’s € read as U+0080 or utf16 read as UTF-8",
          arguments: [
            (UInt16(255), "C39C6EC3AF63C3B664C3A920E697A5E69CAC20F09F90B6", "Ünïcödé 日本 🐶"), (45, "C3A9", "é"), (8, "4372E86D652080", "Crème €"),
            (8, "81", "\u{81}"), (8, "9F", "Ÿ"), (8, "E9", "é"), (11, "706C61696E", "plain"), (11, "E9", "\u{FFFD}"),
            (54, "007500740066003100360020 2713", "utf16 ✓"), (56, "41006700", "Ag"), (60, "00000041", "A"), (35, "00E9", "é"),
            (33, "6E61C3AF7665", "naïve"), (51, "CFF0E8E2E5F2", "Привет"), (13, "93FA967B", "日本"), (1, "A4A4A4E5", "中文"),
            (19, "C7D1B1B9", "한국"), (248, "D6D0CEC4", "中文"), (7, "EDC9D2", "Мир"), (9, "A3F364BC", "Łódź"), (3, "E9", "é"),
            (26, "8A9A", "Šš"), (57, "C7", "ا"), (40, "9F", "č"), (95, "82A082A2", "あい"), (12, "A4A2", "あ"), (28, "C4E3BAC3", "你好"),
            (39, "8E", "é"), (38, "8E", "é"), (36, "8F", "П"), (16, "E0", "א"), (25, "E1", "α"), (30, "DD", "İ"), (41, "C0", "Ą"),
            (59, "C0", "Ą"), (22, "A4", "є"), (18, "A1", "ก"), (97, "A4A2", "あ"), (24, "C4E3", "你"),
          ])
    func characterSets(_ collation: UInt16, _ hex: String, _ expected: String) throws {
        let column = V.column(.varString, collation: collation, length: 80)
        #expect(try V.textRow(hex, column) == expected)
        #expect(try V.binaryRow(hex, column) == expected)
    }

    @Test("Invalid UTF-8 reads as U+FFFD rather than failing: catches a row that stops reading at one bad byte")
    func invalidUTF8() throws {
        #expect(try V.textRow("61FF62", V.text()) == "a\u{FFFD}b")
    }

    @Test("Binary data reads as 0x and upper-case hex in both protocols, empty as 0x: catches VARBINARY read as text")
    func binary() throws {
        #expect(try V.textRow("00FF10", V.column(.varString, length: 20, flags: [.binary])) == "0x00FF10")
        #expect(try V.binaryRow("0A000000", V.column(.string, length: 4, flags: [.binary])) == "0x0A000000")
        #expect(try V.textRow("", V.column(.blob, length: 65_535, flags: [.blob, .binary])) == "0x")
        #expect(try V.textRow("616263", V.column(.varString, length: 12)) == "0x616263")
    }

    @Test("A binary collation on text keeps it text: catches utf8mb4_bin columns (the binary flag, utf8mb4’s ID) shown as hex")
    func binaryCollationStaysText() throws {
        #expect(try V.textRow(text: "BinCase", V.text(flags: [.binary])).0 == "BinCase")
    }

    @Test("ENUM and SET read as their labels, whatever their character set: catches an ENUM with a binary collation shown as hex")
    func labels() throws {
        #expect(try V.textRow(text: "b", V.text(.string, length: 4, flags: [.enumeration])).0 == "b")
        #expect(try V.textRow(text: "x,z", V.text(.string, length: 20, flags: [.set])).0 == "x,z")
        #expect(try V.textRow(text: "b", V.column(.string, length: 1, flags: [.enumeration])).0 == "b")
    }

    @Test("JSON reads as its UTF-8 text even with the binary character set columns get: catches a JSON column shown as hex")
    func json() throws {
        let text = #"{"a": 1, "b": [1, 2.5, 1e20, 0.1], "c": "x\ny", "d": null, "e": true, "é": "日本"}"#
        #expect(try V.textRow(text: text, V.column(.json, length: UInt32.max, flags: [.blob, .binary])).0 == text)
        #expect(try MySQLValueCodec.text(fromBinaryProtocol: Data(text.utf8), column: V.column(.json, collation: 255), limit: nil, spatialSystems: .builtIn).text == text)
    }

    @Test("NULL reads as nil in both protocols, and a NULL-typed column has no value: catches NULL read as an empty string")
    func nulls() throws {
        #expect(try MySQLValueCodec.text(fromTextProtocol: nil, column: V.text(), limit: nil, spatialSystems: .builtIn).text == nil)
        #expect(try MySQLValueCodec.text(fromBinaryProtocol: nil, column: V.column(.long), limit: nil, spatialSystems: .builtIn).text == nil)
        #expect(try MySQLValueCodec.text(fromBinaryProtocol: Data(), column: V.column(.null), limit: nil, spatialSystems: .builtIn).text == nil)
        #expect(try MySQLValueCodec.text(fromTextProtocol: Data(), column: V.text(), limit: nil, spatialSystems: .builtIn).text == "")
    }

    // MARK: Cutting

    @Test("Text is cut at the limit in characters, never inside a character, and says so: catches an emoji cut in half or a cut value reported whole")
    func cutText() throws {
        #expect(try V.textRow(text: "Ünïcödé", V.text(), limit: 3) == ("Ünï", true))
        #expect(try V.textRow(text: "🐶🐱", V.text(), limit: 1) == ("🐶", true))
        #expect(try V.textRow(text: "e\u{301}x", V.text(), limit: 2) == ("e\u{301}", true))
        #expect(try V.textRow(text: "e\u{301}x", V.text(), limit: 1) == ("", true))
        #expect(try V.textRow(text: "🇯🇵🇺🇸", V.text(), limit: 3) == ("🇯🇵", true))
        #expect(try V.textRow(text: "abc", V.text(), limit: 3) == ("abc", false))
        #expect(try V.textRow(text: "日本語", V.text(), limit: 3) == ("日本語", false))
        #expect(try V.textRow(text: "abc", V.text(), limit: nil) == ("abc", false))
        #expect(try V.textRow(text: "abc", V.text(), limit: 0) == ("", true))
    }

    @Test("Text in other character sets is cut in characters too: catches latin1 cut by bytes in the middle of nothing")
    func cutOtherCharacterSets() throws {
        #expect(try V.cut("4372E86D652080", V.column(.varString, collation: 8), limit: 3) == ("Crè", true))
        #expect(try V.cut("007500740066", V.column(.varString, collation: 54), limit: 2) == ("ut", true))
    }

    @Test("Binary is cut at the limit in bytes, JSON and WKT in characters, and short values aren’t cut: catches hex cut in the middle of a byte")
    func cutOthers() throws {
        #expect(try V.cut("00FF10", V.column(.blob, flags: [.blob, .binary]), limit: 2) == ("0x00FF", true))
        #expect(try V.cut("00FF10", V.column(.blob, flags: [.blob, .binary]), limit: 3) == ("0x00FF10", false))
        #expect(try V.textRow(text: #"{"a": 1}"#, V.column(.json), limit: 4) == (#"{"a""#, true))
        let point = "000000000101000000000000000000F03F0000000000000040"
        #expect(try V.cut(point, V.column(.geometry), limit: 5) == ("POINT", true))
        #expect(try V.cut(point, V.column(.geometry), limit: 5, binary: true) == ("POINT", true))
        #expect(try V.cut(point, V.column(.geometry), limit: 10) == ("POINT(1 2)", false))
    }

    // MARK: Vectors

    @Test("VECTOR reads as a JSON array of its floats, odd bytes as hex: catches a vector shown as raw bytes")
    func vectors() throws {
        let column = V.column(.vector, length: 8)
        #expect(try V.textRow(V.floatHex(1) + V.floatHex(2.5), column) == "[1,2.5]")
        #expect(try V.binaryRow(V.floatHex(-0.1) + V.floatHex(1e20), column) == "[-0.1,1e20]")
        #expect(try V.textRow("", column) == "[]")
        #expect(try V.textRow("010203", column) == "0x010203")
    }
}
