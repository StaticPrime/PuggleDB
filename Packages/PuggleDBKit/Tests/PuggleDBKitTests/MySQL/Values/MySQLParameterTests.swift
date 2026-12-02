import Foundation
import Testing
@testable import PuggleDBKit

/// Parameters as COM_STMT_EXECUTE sends them: each type’s wire type, signedness and bytes with their length prefix.
@Suite("MySQL parameters", .timeLimit(.minutes(1)))
struct MySQLParameterTests {
    private typealias V = MySQLValueVectors

    @Test("NULL goes in the null bitmap and untyped text as a UTF-8 string: catches NULL sent as the text \"NULL\" or untyped text refused")
    func nullAndUntyped() throws {
        #expect(try V.parameter(nil, V.type("int")) == (.null, false, "NULL"))
        #expect(try V.parameter(nil, nil) == (.null, false, "NULL"))
        #expect(try V.parameter("日本", nil) == (.varString, false, "06E697A5E69CAC"))
        #expect(try V.parameter("", nil) == (.varString, false, "00"))
    }

    @Test("Whole numbers go as BIGINT, unsigned only past its signed range, for every integer type and YEAR: catches 18446744073709551615 sent as -1")
    func integers() throws {
        #expect(try V.parameter("42", V.type("int")) == (.longLong, false, "2A00000000000000"))
        #expect(try V.parameter(" -1 ", V.type("tinyint")) == (.longLong, false, "FFFFFFFFFFFFFFFF"))
        #expect(try V.parameter("+7", V.type("smallint unsigned")) == (.longLong, false, "0700000000000000"))
        #expect(try V.parameter("18446744073709551615", V.type("bigint unsigned")) == (.longLong, true, "FFFFFFFFFFFFFFFF"))
        #expect(try V.parameter("9223372036854775808", V.type("bigint unsigned")) == (.longLong, true, "0000000000000080"))
        #expect(try V.parameter("-9223372036854775808", V.type("bigint")) == (.longLong, false, "0000000000000080"))
        #expect(try V.parameter("00042", V.type("int(5) unsigned zerofill")) == (.longLong, false, "2A00000000000000"))
        #expect(try V.parameter("2024", V.type("year")) == (.longLong, false, "E807000000000000"))
        #expect(try V.parameter("-0", V.type("int")) == (.longLong, false, "0000000000000000"))
    }

    @Test("Text that isn’t a whole number, or is past what MySQL’s integers hold, is refused with a sentence: catches 1.5 or 1e3 sent to an INT")
    func integerProblems() {
        for text in ["abc", "1.5", "1e3", "", "0x10", "12a"] {
            #expect(throws: MySQLValueError.self, "\(text)") { try V.parameter(text, V.type("int")) }
        }
        #expect(throws: MySQLValueError.self) { try V.parameter("18446744073709551616", V.type("bigint unsigned")) }
        #expect(throws: MySQLValueError.self) { try V.parameter("-9223372036854775809", V.type("bigint")) }
        do {
            _ = try V.parameter("abc", V.type("int"))
        } catch {
            #expect(error.localizedDescription == "“abc” isn’t a whole number.")
        }
    }

    @Test("DECIMAL goes as its text, written out in full when it has an exponent, never through a double: catches 1.5e3 sent as text the server reads as 1.5")
    func decimals() throws {
        func sent(_ text: String) throws -> String? {
            let (type, _, hex) = try V.parameter(text, V.type("decimal(65,30)"))
            #expect(type == .newDecimal)
            return String(bytes: V.bytes(hex).dropFirst(), encoding: .utf8)
        }
        #expect(try sent("1.50") == "1.50")
        #expect(try sent("1.5e3") == "1500")
        #expect(try sent("-.05") == "-.05")
        #expect(try sent("1.5E-3") == "0.0015")
        #expect(try sent(" 12345678901234567890123456789012345.123456789012345678901234567890 ")
            == "12345678901234567890123456789012345.123456789012345678901234567890")
        #expect(try sent("0") == "0")
        #expect(throws: MySQLValueError.self) { try V.parameter("NaN", V.type("decimal(5,2)")) }
        #expect(throws: MySQLValueError.self) { try V.parameter("1e70", V.type("decimal(5,2)")) }
        #expect(throws: MySQLValueError.self) { try V.parameter("abc", V.type("decimal(5,2)")) }
    }

    @Test("FLOAT and DOUBLE go as a DOUBLE’s 8 bytes; NaN, infinity and hex are refused: catches 0.1 sent as a FLOAT’s rounded bits")
    func floatingPoint() throws {
        #expect(try V.parameter("0.1", V.type("float")) == (.double, false, V.doubleHex(0.1)))
        #expect(try V.parameter("1e20", V.type("double")) == (.double, false, V.doubleHex(1e20)))
        #expect(try V.parameter("-0", V.type("double")) == (.double, false, V.doubleHex(-0.0)))
        for text in ["NaN", "inf", "-Infinity", "0x1p3", "1e400", "abc", ""] {
            #expect(throws: MySQLValueError.self, "\(text)") { try V.parameter(text, V.type("double")) }
        }
        do {
            _ = try V.parameter("inf", V.type("double"))
        } catch {
            #expect(error.localizedDescription == "MySQL can’t store NaN or infinity.")
        }
    }

    @Test("BIT goes as its value in an unsigned BIGINT, from binary digits or b'…': catches 0101 sent as the string '0101', which BIT reads as its bytes")
    func bits() throws {
        #expect(try V.parameter("0101", V.type("bit(4)")) == (.longLong, true, "0500000000000000"))
        #expect(try V.parameter("b'11'", V.type("bit(2)")) == (.longLong, true, "0300000000000000"))
        #expect(try V.parameter(String(repeating: "1", count: 64), V.type("bit(64)")) == (.longLong, true, "FFFFFFFFFFFFFFFF"))
        #expect(throws: MySQLValueError.self) { try V.parameter("012", V.type("bit(4)")) }
        #expect(throws: MySQLValueError.self) { try V.parameter(String(repeating: "1", count: 65), V.type("bit(64)")) }
    }

    @Test("Dates, dates and times, and times go as binary DATE, DATETIME and TIME, zero dates included: catches a time past 24 hours or a negative time sent wrong",
          arguments: [("2024-05-08", "date", MySQLFieldType.date, "04E8070508"), ("0000-00-00", "date", .date, "0400000000"),
                      ("2024-00-00", "date", .date, "04E8070000"), ("2024/5/8", "date", .date, "04E8070508"),
                      ("2024-05-08 12:00:00", "date", .dateTime, "07E80705080C0000"), ("2024-05-08 12:35:29.123", "datetime(3)", .dateTime, "0BE80705080C231D78E00100"),
                      ("2024-05-08T12:35:29", "timestamp", .dateTime, "07E80705080C231D"), ("2024-05-08", "datetime", .dateTime, "07E8070508000000"),
                      ("0000-00-00 00:00:00", "datetime", .dateTime, "0700000000000000"), ("-838:59:59", "time", .time, "080122000000163B3B"),
                      ("12:00:00.5", "time(1)", .time, "0C00000000000C000020A10700"), ("2 10:00:00", "time", .time, "0800020000000A0000"),
                      ("100:00", "time", .time, "080004000000040000"), ("00:00:00", "time", .time, "080000000000000000")])
    func temporal(_ text: String, _ typeName: String, _ type: MySQLFieldType, _ hex: String) throws {
        #expect(try V.parameter(text, V.type(typeName)) == (type, false, hex))
    }

    @Test("A date with an offset or more than six fractional digits goes as text for the server to read: catches +05:30 dropped or nanoseconds cut without rounding")
    func temporalAsText() throws {
        let offset = try V.parameter("2024-05-08 12:35:29+05:30", V.type("timestamp"))
        #expect(offset.0 == .varString && String(bytes: V.bytes(offset.2).dropFirst(), encoding: .utf8) == "2024-05-08 12:35:29+05:30")
        let nanos = try V.parameter("12:00:00.1234567", V.type("time(6)"))
        #expect(nanos.0 == .varString)
        #expect(try V.parameter("2024-05-08 12:00:00.1234567", V.type("datetime(6)")).0 == .varString)
    }

    @Test("Text that isn’t a date or time is refused with a sentence: catches February 30th or 25:00 sent for the server to guess at")
    func temporalProblems() {
        for (text, type) in [("2024-02-30", "date"), ("2024-13-01", "date"), ("May 8, 2024", "date"), ("24-05-08", "date"), ("2024-05-08 25:00:00", "datetime"),
                             ("2024-05-08 12:60:00", "datetime"), ("12:00:60", "time"), ("noon", "time"), ("2024-05-08 12:00:00+15:00", "datetime"),
                             ("2024-05-08 12:00:00-00:00", "datetime")] {
            #expect(throws: MySQLValueError.self, "\(text) as \(type)") { try V.parameter(text, V.type(type)) }
        }
    }

    @Test("Binary goes as a BLOB from 0x hex, empty included: catches 0x0A1B sent as the text '0x0A1B'")
    func binary() throws {
        #expect(try V.parameter("0x0A1B", V.type("varbinary(10)")) == (.blob, false, "020A1B"))
        #expect(try V.parameter("0x", V.type("blob")) == (.blob, false, "00"))
        #expect(try V.parameter("0Xff", V.type("binary(1)")) == (.blob, false, "01FF"))
        #expect(throws: MySQLValueError.self) { try V.parameter("0x0", V.type("blob")) }
        #expect(throws: MySQLValueError.self) { try V.parameter("abc", V.type("blob")) }
    }

    @Test("Spatial values go as a BLOB in MySQL’s own format, longitude first for SRID 4326: catches WKT sent as a string a GEOMETRY column refuses")
    func spatial() throws {
        #expect(try V.parameter("POINT(1 2)", V.type("point")) == (.blob, false, "19000000000101000000000000000000F03F0000000000000040"))
        #expect(try V.parameter("SRID=4326;POINT(10 20)", V.type("geometry")) == (.blob, false, "19E6100000010100000000000000000034400000000000002440"))
        #expect(throws: MySQLValueError.self) { try V.parameter("POINT(1)", V.type("geometry")) }
    }

    @Test("Text, ENUM, SET, JSON and other kinds’ types go as UTF-8 strings, booleans as a TINYINT: catches JSON sent as bytes or true sent as the text 'true'")
    func strings() throws {
        for type in ["varchar(10)", "text", "enum('a','b')", "set('x','y')", "json", "char(1)", "mediumtext"] {
            #expect(try V.parameter("é", V.type(type)) == (.varString, false, "02C3A9"), "\(type)")
        }
        #expect(try V.parameter("x", RelationalColumnType(name: "uuid", category: .uuid)) == (.varString, false, "0178"))
        #expect(try V.parameter("true", RelationalColumnType(name: "boolean", category: .boolean, nativeID: "x")) == (.tiny, false, "01"))
        #expect(try V.parameter("F", RelationalColumnType(name: "bool", category: .boolean, nativeID: "x")) == (.tiny, false, "00"))
        #expect(throws: MySQLValueError.self) { try V.parameter("maybe", RelationalColumnType(name: "bool", category: .boolean, nativeID: "x")) }
        #expect(try V.parameter("[1,2.5]", V.type("vector(2)")) == (.blob, false, "08" + V.floatHex(1) + V.floatHex(2.5)))
    }

    @Test("Length prefixes switch at 251, 65,536 and 16,777,216 bytes: catches a 300-byte string sent with a one-byte length")
    func lengthPrefixes() throws {
        func prefix(_ count: Int) -> String {
            let data = MySQLValueEncoder.lengthEncoded(Array(repeating: 0x61, count: count))
            #expect(data.count > count)
            return V.hex(data.prefix(data.count - count))
        }
        #expect(prefix(250) == "FA")
        #expect(prefix(251) == "FCFB00")
        #expect(prefix(65_535) == "FCFFFF")
        #expect(prefix(65_536) == "FD000001")
        #expect(prefix(16_777_216) == "FE0000000100000000")
    }

    @Test("Values sent as strings read back unchanged through the text protocol: catches a character lost between encoding and decoding")
    func stringRoundTrip() throws {
        for text in ["Ünïcödé 日本 🐶", "", "multi\nline", "quote ' and \\ backslash"] {
            let (_, _, hex) = try V.parameter(text, V.type("varchar(100)"))
            let bytes = V.bytes(hex)
            let length = bytes.first.map(Int.init) ?? 0
            #expect(try V.textRow(V.hex(bytes.dropFirst()), V.text()) == text)
            #expect(length == text.utf8.count)
        }
    }
}
