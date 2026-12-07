import Foundation
import Testing
@testable import PuggleDBKit

private typealias Column = SnowflakeArrowTestColumn
private typealias Stream = SnowflakeArrowTestStream

private func meta(_ type: String, scale: Int? = nil, precision: Int? = nil, byteLength: Int? = nil) -> [(String, String)] {
    Column.snowflake(type, scale: scale, precision: precision, byteLength: byteLength)
}

private func rowType(_ name: String, _ type: String, precision: Int? = nil, scale: Int? = nil, length: Int? = nil,
                     fields: [SnowflakeRowType]? = nil, dimension: Int? = nil) -> SnowflakeRowType {
    SnowflakeRowType(name: name, type: type, precision: precision, scale: scale, length: length, fields: fields, vectorDimension: dimension)
}

private func decode(_ data: Data, _ columns: [SnowflakeRowType], zone: TimeZone = .gmt) throws -> [RelationalRow] {
    try SnowflakeArrowResultDecoder().chunkRows(data, columns: columns, timeZone: zone)
}

private func json(_ rows: [[String?]], _ columns: [SnowflakeRowType], zone: TimeZone = .gmt) -> [RelationalRow] {
    rows.map { SnowflakeJSONResultDecoder.canonical($0, columns: columns, timeZone: zone) }
}

private func gzip(_ body: Data) -> Data {
    var member = Data([0x1F, 0x8B, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03])
    member.append(SnowflakeStatementTests.deflate(body) ?? Data())
    var crc = CRC32()
    crc.update(Array(body))
    withUnsafeBytes(of: crc.value.littleEndian) { member.append(contentsOf: $0) }
    withUnsafeBytes(of: UInt32(body.count).littleEndian) { member.append(contentsOf: $0) }
    return member
}

/// Every type in one record batch, with the JSON rowset Snowflake sends for the same values.
private struct EveryType {
    var columns: [Column] = []
    var types: [SnowflakeRowType] = []
    var rows: [[String?]] = [[], [], [], []]

    mutating func add(_ column: Column, _ type: SnowflakeRowType, _ texts: [String?]) {
        columns.append(column)
        types.append(type)
        for (index, text) in texts.enumerated() { rows[index].append(text) }
    }

    init() {
        add(.integers("N1", [Int8(1), -128, 127, nil], metadata: meta("FIXED", scale: 0, precision: 38)), rowType("N1", "fixed", precision: 38, scale: 0),
            ["1", "-128", "127", nil])
        add(.integers("N2", [Int16(1230), -5, 0, nil], metadata: meta("FIXED", scale: 2, precision: 10)), rowType("N2", "fixed", precision: 10, scale: 2),
            ["12.30", "-0.05", "0.00", nil])
        add(.integers("N3", [Int32(123_456_789), -1, Int32.max, nil], metadata: meta("FIXED", scale: 4, precision: 18)),
            rowType("N3", "fixed", precision: 18, scale: 4), ["12345.6789", "-0.0001", "214748.3647", nil])
        add(.integers("N4", [Int64.max, Int64.min, 0, nil], metadata: meta("FIXED", scale: 0, precision: 38)), rowType("N4", "fixed", precision: 38, scale: 0),
            ["9223372036854775807", "-9223372036854775808", "0", nil])
        add(.decimals("N5", ["12345678901234567890123456789012345678", "-1", "0", nil], precision: 38, scale: 5, metadata: meta("FIXED", scale: 5, precision: 38)),
            rowType("N5", "fixed", precision: 38, scale: 5), ["123456789012345678901234567890123.45678", "-0.00001", "0.00000", nil])
        add(.doubles("R", [0.1, -1e100, .infinity, nil], metadata: meta("REAL")), rowType("R", "real"), ["0.1", "-1.000000000000000e+100", "inf", nil])
        add(.texts("T", ["héllo", "", "line\nbreak", nil], metadata: meta("TEXT")), rowType("T", "text", length: 16_777_216),
            ["héllo", "", "line\nbreak", nil])
        add(.variable("B", [[0xCA, 0xFE], [], [0x00, 0xFF], nil], type: .binary, metadata: meta("BINARY")), rowType("B", "binary"), ["cafe", "", "00FF", nil])
        add(.booleans("BO", [true, false, true, nil], metadata: meta("BOOLEAN")), rowType("BO", "boolean"), ["1", "0", "true", nil])
        add(.dates("D", [19782, -1, -719_162, nil], metadata: meta("DATE")), rowType("D", "date"), ["19782", "-1", "-719162", nil])
        add(.integers("TM9", [Int64(36_672_123_000_000), 0, 86_399_999_999_999, nil], metadata: meta("TIME", scale: 9)), rowType("TM9", "time", scale: 9),
            ["36672.123000000", "0.000000000", "86399.999999999", nil])
        add(.integers("TM3", [Int32(36_672_123), 0, 86_399_999, nil], metadata: meta("TIME", scale: 3)), rowType("TM3", "time", scale: 3),
            ["36672.123", "0.000", "86399.999", nil])
        add(.integers("NTZ9", [Int64(1_704_164_645_123_456_789), -1_500_000_000, 0, nil], metadata: meta("TIMESTAMP_NTZ", scale: 9)),
            rowType("NTZ9", "timestamp_ntz", scale: 9), ["1704164645.123456789", "-1.500000000", "0.000000000", nil])
        add(.structure("NTZS", [.integers("epoch", [Int64(1_704_164_645), -2, 253_402_300_799, 0]), .integers("fraction", [Int32(123_456_789), 500_000_000, 999_999_999, 0])],
                       valid: [true, true, true, false], metadata: meta("TIMESTAMP_NTZ", scale: 9)),
            rowType("NTZS", "timestamp_ntz", scale: 9), ["1704164645.123456789", "-1.500000000", "253402300799.999999999", nil])
        add(.integers("LTZ3", [Int64(1_704_164_645_123), 0, -1, nil], metadata: meta("TIMESTAMP_LTZ", scale: 3)), rowType("LTZ3", "timestamp_ltz", scale: 3),
            ["1704164645.123", "0.000", "-0.001", nil])
        add(.structure("LTZS", [.integers("epoch", [Int64(1_704_164_645), -1, 0, 0]), .integers("fraction", [Int32(0), 999_000_000, 1, 0])],
                       valid: [true, true, true, false], metadata: meta("TIMESTAMP_LTZ", scale: 9)),
            rowType("LTZS", "timestamp_ltz", scale: 9), ["1704164645.000000000", "-0.001000000", "0.000000001", nil])
        add(.structure("TZ3", [.integers("epoch", [Int64(1_704_164_645_000), 1_704_164_645_123, -1, 0]), .integers("timezone", [Int32(1500), 1140, 1440, 0])],
                       valid: [true, true, true, false], metadata: meta("TIMESTAMP_TZ", scale: 3, byteLength: 8)),
            rowType("TZ3", "timestamp_tz", scale: 3), ["1704164645.000 1500", "1704164645.123 1140", "-0.001 1440", nil])
        add(.structure("TZ9", [.integers("epoch", [Int64(1_704_164_645), -2, 0, 0]), .integers("fraction", [Int32(123_456_789), 500_000_000, 0, 0]),
                               .integers("timezone", [Int32(1770), 1440, 900, 0])],
                       valid: [true, true, true, false], metadata: meta("TIMESTAMP_TZ", scale: 9, byteLength: 16)),
            rowType("TZ9", "timestamp_tz", scale: 9), ["1704164645.123456789 1770", "-1.500000000 1440", "0.000000000 900", nil])
        add(.texts("V", ["{\n  \"a\": 1\n}", "[]", "\"x\"", nil], metadata: meta("VARIANT")), rowType("V", "variant"),
            ["{\n  \"a\": 1\n}", "[]", "\"x\"", nil])
        add(.texts("G", ["{\n  \"coordinates\": [\n    1,\n    2\n  ],\n  \"type\": \"Point\"\n}", "POINT(1 2)", "", nil], metadata: meta("OBJECT")),
            rowType("G", "geography"), ["{\n  \"coordinates\": [\n    1,\n    2\n  ],\n  \"type\": \"Point\"\n}", "POINT(1 2)", "", nil])
        add(.fixedSizeList("VI", .integers("item", [Int32(-1), 5, 0, 0, Int32.max, Int32.min, 0, 0]), size: 2, valid: [true, true, true, false],
                           metadata: meta("VECTOR")),
            rowType("VI", "vector", fields: [rowType("", "fixed")], dimension: 2), ["[-1,5]", "[0,0]", "[2147483647,-2147483648]", nil])
        add(.fixedSizeList("VF", .floats("item", [-1.2, 5.1, 15.87, 0, 0, 0, 1e-7, 123_456.5, -0.0, 0, 0, 0]), size: 3, valid: [true, true, true, false],
                           metadata: meta("VECTOR")),
            rowType("VF", "vector", fields: [rowType("", "real")], dimension: 3),
            ["[-1.200000,5.100000,15.870000]", "[0.000000,0.000000,0.000000]", "[0.000000,123456.500000,-0.000000]", nil])
        add(.structure("DF", [.integers("exponent", [Int16(-1), 1, 100, 0]), .variable("significand", [[0xF1], [0x01], [0x01], []], type: .binary)],
                       valid: [true, true, true, false], metadata: meta("DECFLOAT")),
            rowType("DF", "decfloat"), ["-1.5", "10", "1e100", nil])
        add(.integers("IYM", [Int32(14), -3, 0, nil], metadata: meta("INTERVAL_YEAR_MONTH", scale: 0)), rowType("IYM", "interval_year_month"),
            ["14", "-3", "0", nil])
        add(.integers("IDT", [Int64(3_600_000_000_000), -1, 0, nil], metadata: meta("INTERVAL_DAY_TIME", scale: 9)), rowType("IDT", "interval_day_time", scale: 9),
            ["3600000000000", "-1", "0", nil])
        add(.decimals("IDT2", ["86399999999999999999999", "-5", "0", nil], precision: 38, scale: 0, metadata: meta("INTERVAL_DAY_TIME", scale: 9)),
            rowType("IDT2", "interval_day_time", scale: 9), ["86399999999999999999999", "-5", "0", nil])
    }

    func value(_ row: Int, _ name: String, in rows: [RelationalRow]) -> String? {
        rows[row][types.firstIndex { $0.name == name }!]
    }
}

@Suite("Snowflake Arrow results")
struct SnowflakeArrowResultTests {
    @Test("Every type reads as the same text JSON results give for the same values")
    func everyType() throws {
        let every = EveryType()
        let tokyo = TimeZone(identifier: "Asia/Tokyo")!
        let arrow = try decode(Stream.stream([every.columns]), every.types, zone: tokyo)
        let expected = json(every.rows, every.types, zone: tokyo)
        #expect(arrow.count == 4)
        for (index, name) in every.types.map(\.name).enumerated() {
            #expect(arrow.map { $0[index] } == expected.map { $0[index] }, "column \(name)")
        }
        // The canonical text itself, so the two can't agree on something wrong.
        #expect(every.value(0, "N2", in: arrow) == "12.30")
        #expect(every.value(1, "N2", in: arrow) == "-0.05")
        #expect(every.value(0, "N5", in: arrow) == "123456789012345678901234567890123.45678")
        #expect(every.value(1, "R", in: arrow) == "-1e+100")
        #expect(every.value(0, "B", in: arrow) == "CAFE")
        #expect(every.value(0, "BO", in: arrow) == "true")
        #expect(every.value(2, "D", in: arrow) == "0001-01-01")
        #expect(every.value(0, "TM9", in: arrow) == "10:11:12.123")
        #expect(every.value(1, "NTZS", in: arrow) == "1969-12-31 23:59:58.5")
        #expect(every.value(2, "NTZS", in: arrow) == "9999-12-31 23:59:59.999999999")
        #expect(every.value(0, "LTZ3", in: arrow) == "2024-01-02 12:04:05.123 +09:00")
        #expect(every.value(2, "LTZ3", in: arrow) == "1970-01-01 08:59:59.999 +09:00")
        #expect(every.value(1, "TZ3", in: arrow) == "2024-01-01 22:04:05.123 -05:00")
        #expect(every.value(0, "TZ9", in: arrow) == "2024-01-02 08:34:05.123456789 +05:30")
        #expect(every.value(0, "VF", in: arrow) == "[-1.200000,5.100000,15.870000]")
        #expect(every.value(2, "VI", in: arrow) == "[2147483647,-2147483648]")
        #expect(every.value(2, "DF", in: arrow) == "1e100")
        #expect(arrow[3].allSatisfy { $0 == nil })
    }

    @Test("DECFLOAT reads as Snowflake writes it in JSON: plain up to 38 characters, else one digit, e and the exponent")
    func decfloats() throws {
        // (significand, exponent, text)
        let cases: [(String, Int16, String)] = [
            ("0", 0, "0"), ("-1", 0, "-1"), ("-15", -1, "-1.5"), ("1", 1, "10"), ("-2", 3, "-2000"), ("1", 100, "1e100"),
            ("-12345", -2, "-123.45"), ("123456", -3, "123.456"), ("-987654321", -258, "-9.87654321e-250"),
            ("12345678901234567890123456789012345678", 0, "12345678901234567890123456789012345678"),
            ("12345678901234567890123456789012345678", -1, "1.2345678901234567890123456789012345678e36"),
            ("123", -9, "0.000000123"), ("1", -36, "0.000000000000000000000000000000000001"), ("1", -37, "1e-37"),
            ("123", 35, "12300000000000000000000000000000000000"), ("123", 36, "1.23e38"), ("1500", -3, "1.5"), ("12", 199, "1.2e200"),
            ("-1234", 7997, "-1.234e8000"), ("1", 16384, "1e16384"),
            ("-99999999999999999999999999999999999999", 0, "-99999999999999999999999999999999999999"),
        ]
        var exponents: [Int16?] = []
        var significands: [[UInt8]?] = []
        for (digits, exponent, _) in cases {
            exponents.append(exponent)
            // Big-endian two's complement, as short as Snowflake might send it.
            var bytes = Array(Column.twosComplement(digits).reversed())
            while bytes.count > 1, (bytes[0] == 0 && bytes[1] & 0x80 == 0) || (bytes[0] == 0xFF && bytes[1] & 0x80 != 0) { bytes.removeFirst() }
            significands.append(bytes)
        }
        let column = Column.structure("DF", [.integers("exponent", exponents), .variable("significand", significands, type: .binary)],
                                      valid: Array(repeating: true, count: cases.count), metadata: meta("DECFLOAT"))
        let rows = try decode(Stream.stream([[column]]), [rowType("DF", "decfloat")])
        #expect(rows.map { $0[0] } == cases.map(\.2))
    }

    @Test("Empty results, nulls, several record batches and Arrow's null type")
    func shapes() throws {
        let number = [rowType("N", "fixed", precision: 10, scale: 2)]
        // No Arrow data at all, a schema without batches, a batch without rows.
        var data = SnowflakeQueryData()
        data.rowsetBase64 = ""
        #expect(try SnowflakeArrowResultDecoder().firstRows(of: data, columns: number, timeZone: .gmt).isEmpty)
        let empty = Column.integers("N", [Int64](), metadata: meta("FIXED", scale: 2))
        #expect(try decode(Stream.stream([], schema: [empty]), number).isEmpty)
        #expect(try decode(Stream.stream([[empty]]), number).isEmpty)
        // Three batches, with nulls in them.
        let batches = [[Column.integers("N", [Int64(150), nil], metadata: meta("FIXED", scale: 2))],
                       [Column.integers("N", [Int64?.none], metadata: meta("FIXED", scale: 2))],
                       [Column.integers("N", [Int64(-1)], metadata: meta("FIXED", scale: 2))]]
        #expect(try decode(Stream.stream(batches), number) == [["1.50"], [nil], [nil], ["-0.01"]])
        // Without continuation markers (before Arrow 0.15), and without the end marker.
        #expect(try decode(Stream.stream(batches, legacy: true), number) == [["1.50"], [nil], [nil], ["-0.01"]])
        #expect(try decode(Stream.stream(batches, endMarker: false), number) == [["1.50"], [nil], [nil], ["-0.01"]])
        // Arrow's null type has no buffers.
        let nulls = Column(name: "Z", type: .null, length: 3, nullCount: 3, buffers: [])
        #expect(try decode(Stream.stream([[nulls]]), [rowType("Z", "text")]) == [[nil], [nil], [nil]])
        // 64-bit offsets, Arrow's own date, time and timestamp types.
        let large = Column.variable("T", [Array("a".utf8), nil, Array("ü".utf8)], type: .largeUtf8, metadata: meta("TEXT"))
        #expect(try decode(Stream.stream([[large]]), [rowType("T", "text")]) == [["a"], [nil], ["ü"]])
        var milliseconds = Column.integers("D", [Int64(1_709_164_800_000), -1])
        milliseconds.type = .date(milliseconds: true)
        var time = Column.integers("TM", [Int64(36_672_123_456)])
        time.type = .time(unit: 2, bits: 64)
        time.length = 1
        var stamp = Column.integers("TS", [Int64(1_704_164_645_500)], metadata: meta("TIMESTAMP_NTZ", scale: 3))
        stamp.type = .timestamp(unit: 1)
        #expect(try decode(Stream.stream([[milliseconds]]), [rowType("D", "date")]) == [["2024-02-29"], ["1969-12-31"]])
        #expect(try decode(Stream.stream([[time]]), [rowType("TM", "time", scale: 6)]) == [["10:11:12.123456"]])
        #expect(try decode(Stream.stream([[stamp]]), [rowType("TS", "timestamp_ntz", scale: 3)]) == [["2024-01-02 03:04:05.5"]])
        // Unsigned integers and fixed-size binary.
        let unsigned = Column.integers("U", [UInt64.max, 0])
        #expect(try decode(Stream.stream([[unsigned]]), [rowType("U", "fixed", scale: 0)]) == [["18446744073709551615"], ["0"]])
        let fixedBinary = Column(name: "FB", type: .fixedSizeBinary(2), metadata: meta("BINARY"), length: 2, nullCount: 0,
                                 buffers: [[], [0xAB, 0x01, 0x00, 0xFF]])
        #expect(try decode(Stream.stream([[fixedBinary]]), [rowType("FB", "binary")]) == [["AB01"], ["00FF"]])
    }

    @Test("A NUMBER column reads alike whatever width each chunk sends it in")
    func chunks() throws {
        let columns = [rowType("N", "fixed", precision: 38, scale: 2), rowType("S", "text")]
        let first = Stream.stream([[Column.integers("N", [Int8(-5), 100], metadata: meta("FIXED", scale: 2)), .texts("S", ["a", "b"], metadata: meta("TEXT"))]])
        var data = SnowflakeQueryData()
        data.rowsetBase64 = first.base64EncodedString()
        let decoder = SnowflakeArrowResultDecoder()
        #expect(try decoder.firstRows(of: data, columns: columns, timeZone: .gmt) == [["-0.05", "a"], ["1.00", "b"]])
        let second = Stream.stream([[Column.decimals("N", ["-12345678901234567890123", "7"], precision: 38, scale: 2, metadata: meta("FIXED", scale: 2)),
                                     .texts("S", [nil, "d"], metadata: meta("TEXT"))]])
        #expect(try decoder.chunkRows(second, columns: columns, timeZone: .gmt) == [["-123456789012345678901.23", nil], ["0.07", "d"]])
        let third = Stream.stream([[Column.integers("N", [Int64(9_007_199_254_740_993)], metadata: meta("FIXED", scale: 2)), .texts("S", ["e"], metadata: meta("TEXT"))]])
        #expect(try decoder.chunkRows(third, columns: columns, timeZone: .gmt) == [["90071992547409.93", "e"]])
    }

    @Test("Structured OBJECT, ARRAY and MAP values in Arrow's own types read as Snowflake's indented JSON")
    func structured() throws {
        let list = Column.list("c", .integers("item", [Int64(1), 2], metadata: meta("FIXED", scale: 0)), offsets: [0, 2, 2, 2], valid: [true, true, false],
                               metadata: meta("ARRAY"))
        let object = Column.structure("O", [.integers("a", [Int64(1), nil, nil], metadata: meta("FIXED", scale: 0)),
                                            .texts("b", ["x\"y", "", nil], metadata: meta("TEXT")), list],
                                      valid: [true, true, false], metadata: meta("OBJECT"))
        let entries = Column.structure("entries", [.texts("key", ["k1", "k2"], metadata: meta("TEXT")),
                                                   .integers("value", [Int64(1), 2], metadata: meta("FIXED", scale: 0))], valid: [true, true])
        let map = Column.list("M", entries, offsets: [0, 2, 2, 2], valid: [true, true, false], type: .map, metadata: meta("MAP"))
        let dates = Column.list("A", .dates("item", [19782], metadata: meta("DATE")), offsets: [0, 1, 1, 1], valid: [true, true, false], metadata: meta("ARRAY"))
        let rows = try decode(Stream.stream([[object, map, dates]]), [rowType("O", "object"), rowType("M", "map"), rowType("A", "array")])
        #expect(rows[0][0] == "{\n  \"a\": 1,\n  \"b\": \"x\\\"y\",\n  \"c\": [\n    1,\n    2\n  ]\n}")
        #expect(rows[1][0] == "{\n  \"a\": null,\n  \"b\": \"\",\n  \"c\": []\n}")
        #expect(rows[0][1] == "{\n  \"k1\": 1,\n  \"k2\": 2\n}")
        #expect(rows[1][1] == "{}")
        #expect(rows[0][2] == "[\n  \"2024-02-29\"\n]")
        #expect(rows[2] == [nil, nil, nil])
    }
}

@Suite("Snowflake Arrow value text")
struct SnowflakeArrowTextTests {
    private func text(_ write: (inout SnowflakeArrowText) -> Void) -> String {
        var text = SnowflakeArrowText()
        write(&text)
        return text.string()
    }

    @Test("Dates, times, timestamps and offsets read exactly as the JSON path writes them")
    func dateTimes() {
        var generator = SystemRandomNumberGenerator()
        for days in stride(from: Int64(-1_000_000), through: 3_000_000, by: 997) {
            #expect(text { $0.date(days: days) } == SnowflakeWireValues.date(days: days))
        }
        for _ in 0..<3000 {
            let seconds = Int64.random(in: -(1 << 38)...(1 << 38), using: &generator)
            let nanos = [0, 500_000_000, 1, 999_999_999, Int.random(in: 0..<1_000_000_000, using: &generator)].randomElement(using: &generator)!
            #expect(text { $0.timestamp(seconds: seconds, nanos: nanos) } == SnowflakeWireValues.timestamp(seconds: seconds, nanos: nanos))
            #expect(text { $0.time(seconds: seconds, nanos: nanos) } == SnowflakeWireValues.time(seconds: seconds, nanos: nanos))
        }
        for minutes in -1500...1500 {
            #expect(text { $0.offset(minutes: minutes) } == " " + SnowflakeWireValues.offset(minutes: minutes))
        }
    }

    @Test("Decimals up to 128 bits keep exactly their scale's digits")
    func decimals() {
        func decimal(_ digits: String, scale: Int) -> String {
            let bytes = Column.twosComplement(digits)
            let low = bytes[0..<8].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            let high = bytes[8..<16].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            return text { $0.decimal(SnowflakeArrowInteger(twosComplementLow: low, high: high), scale: scale) }
        }
        #expect(decimal("170141183460469231731687303715884105727", scale: 0) == "170141183460469231731687303715884105727")
        #expect(decimal("-170141183460469231731687303715884105728", scale: 0) == "-170141183460469231731687303715884105728")
        #expect(decimal("99999999999999999999999999999999999999", scale: 38) == "0.99999999999999999999999999999999999999")
        #expect(decimal("-99999999999999999999999999999999999999", scale: 2) == "-999999999999999999999999999999999999.99")
        #expect(decimal("10000000000000000000", scale: 0) == "10000000000000000000")
        #expect(decimal("9999999999999999999", scale: 0) == "9999999999999999999")
        #expect(decimal("18446744073709551616", scale: 3) == "18446744073709551.616")
        #expect(decimal("100000000000000000000000000000000000000", scale: 1) == "10000000000000000000000000000000000000.0")
        #expect(decimal("-5", scale: 3) == "-0.005")
        #expect(decimal("0", scale: 4) == "0.0000")
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<2000 {
            let value = Int64.random(in: Int64.min...Int64.max, using: &generator) >> Int64.random(in: 0...60, using: &generator)
            let scale = Int.random(in: 0...12, using: &generator)
            var digits = String(value.magnitude)
            if digits.count <= scale { digits = String(repeating: "0", count: scale - digits.count + 1) + digits }
            let plain = (value < 0 ? "-" : "") + (scale == 0 ? digits : digits.dropLast(scale) + "." + digits.suffix(scale))
            #expect(text { $0.decimal(SnowflakeArrowInteger(value), scale: scale) } == SnowflakeWireValues.fixed(plain, scale: scale))
        }
    }

    @Test("Float vectors' elements read as C's \"%f\" writes them")
    func fixedSix() {
        var values: [Float] = [-1.2, 5.1, 15.87, 1e-7, 123_456.5, -0.0, 0, 0.007_812_5, 0.023_437_5, 5e-7, 1.5e-6, .greatestFiniteMagnitude,
                               -.greatestFiniteMagnitude, .leastNonzeroMagnitude, 16_777_215, 1e20, -1e-30, .infinity, -.infinity]
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<5000 {
            let value = Float(bitPattern: UInt32.random(in: 0...UInt32.max, using: &generator))
            if value.isFinite { values.append(value) }
        }
        for value in values {
            #expect(text { $0.fixedSix(value) } == String(format: "%f", Double(value)), "\(value.bitPattern)")
        }
    }
}

@Suite("Snowflake Arrow broken replies")
struct SnowflakeArrowBrokenReplyTests {
    private func failure(_ data: Data, _ columns: [SnowflakeRowType] = [rowType("N", "fixed")]) -> String? {
        do {
            _ = try decode(data, columns)
            return nil
        } catch let error as SnowflakeError {
            return error.reason == .invalidReply ? error.serverMessage.message : "wrong reason: \(error.reason)"
        } catch {
            return "not a Snowflake error: \(error)"
        }
    }

    /// A column of each layout Snowflake sends: integers, decimals, floats, text, binary, booleans, dates, structs,
    /// fixed-size lists, lists and maps.
    private static func layouts() -> (columns: [Column], types: [SnowflakeRowType]) {
        let every = EveryType()
        let names: Set = ["N3", "N5", "R", "T", "B", "BO", "D", "TZ9", "VF", "DF"]
        var columns: [Column] = []
        var types: [SnowflakeRowType] = []
        for (column, type) in zip(every.columns, every.types) where names.contains(type.name) {
            columns.append(column)
            types.append(type)
        }
        columns.append(.list("A", .integers("item", [Int64(1), 2, 3], metadata: meta("FIXED", scale: 0)), offsets: [0, 2, 2, 3, 3],
                             valid: [true, true, true, false], metadata: meta("ARRAY")))
        types.append(rowType("A", "array"))
        let entries = Column.structure("entries", [.texts("key", ["k1", "k2"], metadata: meta("TEXT")),
                                                   .integers("value", [Int64(1), 2], metadata: meta("FIXED", scale: 0))], valid: [true, true])
        columns.append(.list("M", entries, offsets: [0, 2, 2, 2, 2], valid: [true, true, false, false], type: .map, metadata: meta("MAP")))
        types.append(rowType("M", "map"))
        return (columns, types)
    }

    @Test("A stream cut anywhere, or with any byte changed, ends in an error sentence or in rows, never a crash")
    func cutAndFlipped() throws {
        let (columns, types) = Self.layouts()
        let good = Stream.stream([columns, columns])
        let full = try decode(good, types)
        #expect(full.count == 8)
        for length in 0..<good.count {
            do {
                let rows = try decode(good.prefix(length), types)
                #expect(rows.count <= full.count)
            } catch let error as SnowflakeError {
                #expect(error.reason == .invalidReply)
            }
        }
        for position in 0..<good.count {
            for value: UInt8 in [0x00, 0xFF, 0x80, good[position] ^ 0x01] where value != good[position] {
                var changed = good
                changed[position] = value
                do {
                    _ = try decode(changed, types)
                } catch let error as SnowflakeError {
                    #expect(error.reason == .invalidReply)
                }
            }
        }
    }

    @Test("Broken and unsupported streams say why in a sentence")
    func sentences() {
        let number = Column.integers("N", [Int64(1)], metadata: meta("FIXED", scale: 0))
        let columns = [rowType("N", "fixed")]
        var data = SnowflakeQueryData()
        data.rowsetBase64 = "not base64!"
        #expect(throws: SnowflakeError.self) { try SnowflakeArrowResultDecoder().firstRows(of: data, columns: columns, timeZone: .gmt) }
        #expect(failure(Stream.stream([[number]]), [rowType("A", "fixed"), rowType("B", "fixed")])?.contains("2") == true)
        #expect(failure(Stream.stream([[number]], compressed: true))?.contains("compressed with ZSTD") == true)
        #expect(failure(Stream.stream([[number]], bigEndian: true))?.contains("big-endian") == true)
        #expect(failure(Stream.stream([[number]], version: 2))?.contains("version 3") == true)
        let union = Column(name: "U", type: .union, length: 1, nullCount: 0, buffers: [[0]])
        #expect(failure(Stream.stream([[union]]))?.contains("Union") == true)
        #expect(failure(Stream.stream([[Column(name: "H", type: .halfFloat, length: 1, nullCount: 0, buffers: [[], [0, 0]])]]))?.contains("half") == true)
        var dictionary = number
        dictionary.isDictionaryEncoded = true
        #expect(failure(Stream.stream([[dictionary]]))?.contains("dictionary") == true)
        // Offsets past the data, offsets going backwards, a null without a validity bitmap.
        let pastData = Column(name: "T", type: .utf8, length: 1, nullCount: 0, buffers: [[], Column.little(Int32(0)) + Column.little(Int32(100)), [0x61]])
        #expect(failure(Stream.stream([[pastData]]), [rowType("T", "text")])?.contains("outside its data") == true)
        let backwards = Column(name: "T", type: .utf8, length: 2, nullCount: 0,
                               buffers: [[], [0, 5, 2].flatMap { Column.little(Int32($0)) }, Array("abcde".utf8)])
        #expect(failure(Stream.stream([[backwards]]), [rowType("T", "text")])?.contains("outside its data") == true)
        let noBitmap = Column(name: "N", type: .integer(bits: 64, signed: true), length: 1, nullCount: 1, buffers: [[], Column.little(Int64(0))])
        #expect(failure(Stream.stream([[noBitmap]])) != nil)
        // Rows before their schema, a second schema, a message longer than the bytes, too many rows, too deep a nesting.
        let schemaOnly = Stream.stream([], schema: [number], endMarker: false)
        let whole = Stream.stream([[number]])
        #expect(failure(whole.dropFirst(schemaOnly.count))?.contains("before their schema") == true)
        #expect(failure(schemaOnly + whole)?.contains("second schema") == true)
        var long = whole
        long.replaceSubrange(4..<8, with: Column.little(Int32.max))
        #expect(failure(long)?.contains("ends too soon") == true)
        let many = Column(name: "Z", type: .null, length: 1 << 25, nullCount: 1 << 25, buffers: [])
        #expect(failure(Stream.stream([[many]]), [rowType("Z", "text")]) != nil)
        var nested = Column.integers("leaf", [Int64(1)])
        for depth in 0..<40 { nested = .structure("level\(depth)", [nested], valid: [true]) }
        #expect(failure(Stream.stream([[nested]]), [rowType("O", "object")])?.contains("nest too deeply") == true)
        // Snowflake's struct types without the parts Snowflake writes.
        let oddTimestamp = Column.structure("TS", [.texts("epoch", ["x"]), .texts("fraction", ["y"])], valid: [true], metadata: meta("TIMESTAMP_NTZ", scale: 9))
        #expect(failure(Stream.stream([[oddTimestamp]]), [rowType("TS", "timestamp_ntz")])?.contains("parts") == true)
        let wideDecfloat = Column.structure("DF", [.integers("exponent", [Int16(0)]), .variable("significand", [Array(repeating: 1, count: 17)], type: .binary)],
                                            valid: [true], metadata: meta("DECFLOAT"))
        #expect(failure(Stream.stream([[wideDecfloat]]), [rowType("DF", "decfloat")])?.contains("more digits") == true)
        // 64-bit offsets and exponents far past Snowflake's, and rows out of nothing.
        let farZone = Column.structure("TZ", [.integers("epoch", [Int64(0)]), .integers("timezone", [Int64.min])], valid: [true],
                                       metadata: meta("TIMESTAMP_TZ", scale: 3))
        #expect(failure(Stream.stream([[farZone]]), [rowType("TZ", "timestamp_tz")])?.contains("out of range") == true)
        let farExponent = Column.structure("DF", [.integers("exponent", [Int64.max]), .variable("significand", [[0x7F]], type: .binary)],
                                           valid: [true], metadata: meta("DECFLOAT"))
        #expect(failure(Stream.stream([[farExponent]]), [rowType("DF", "decfloat")])?.contains("out of range") == true)
        let nothing = Column(name: "Z", type: .null, length: 1000, nullCount: 1000, buffers: [])
        #expect(failure(Stream.stream([[nothing]]), [rowType("Z", "text")])?.contains("1000 rows in 0 bytes") == true)
        #expect(failure(Data())?.contains("empty") == true)
        #expect(failure(Data([0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0]))?.contains("empty") == true)
    }
}

@Suite("Snowflake Arrow results, scripted", .serialized, .timeLimit(.minutes(1)))
struct SnowflakeArrowScriptedTests {
    private typealias Server = SnowflakeScriptedServer

    private func events(_ stream: AsyncThrowingStream<RelationalEvent, any Error>) async throws -> [RelationalEvent] {
        var events: [RelationalEvent] = []
        for try await event in stream { events.append(event) }
        return events
    }

    private func rows(_ events: [RelationalEvent]) -> [RelationalRow] {
        events.flatMap { event -> [RelationalRow] in
            if case .rows(let batch) = event { return batch.rows }
            return []
        }
    }

    @Test("An Arrow result and its chunks come out as the rows the same JSON result gives")
    func arrowAndJSON() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        let base = server.baseURL
        let first = Stream.stream([[Column.integers("AMOUNT", [Int16(150), -1], metadata: meta("FIXED", scale: 2)), .texts("NAME", ["a", nil], metadata: meta("TEXT"))]])
        let second = Stream.stream([[Column.integers("AMOUNT", [Int64(123_456_789_012), 0], metadata: meta("FIXED", scale: 2)),
                                     .texts("NAME", ["ü", ""], metadata: meta("TEXT"))]])
        let third = Stream.stream([[Column.decimals("AMOUNT", ["99999999"], precision: 10, scale: 2, metadata: meta("FIXED", scale: 2)),
                                    .texts("NAME", ["e"], metadata: meta("TEXT"))]])
        server.on(Server.queryPath) { request in
            let columns = [Server.column("AMOUNT", "fixed", precision: 10, scale: 2), Server.column("NAME", "text", length: 100)]
            let sql = Server.json(request)["sqlText"] as? String ?? ""
            if sql.contains("JSON") {
                return Server.rows(columns, [["1.50", "a"], ["-0.01", nil], ["1234567890.12", "ü"], ["0.00", ""], ["999999.99", "e"]])
            }
            let chunk = sql.contains("BROKEN") ? "/arrow/broken" : "/arrow/3"
            return Server.rows(columns, [], extra: [
                "queryResultFormat": "arrow", "rowsetBase64": first.base64EncodedString(), "total": 5, "chunkHeaders": ["x-test-header": "abc"],
                "chunks": [["url": base + "/arrow/2", "rowCount": 2, "uncompressedSize": second.count],
                           ["url": base + chunk, "rowCount": 1, "uncompressedSize": third.count]],
            ])
        }
        server.on("/arrow/2") { _ in TestHTTPServer.Response(status: 200, body: gzip(second)) }
        server.on("/arrow/3") { _ in TestHTTPServer.Response(status: 200, body: third) }
        server.on("/arrow/broken") { _ in TestHTTPServer.Response(status: 200, body: Data(repeating: 0xAB, count: 64)) }
        let session = try await SnowflakeConnector().open(server.profile(), secrets: ConnectionSecrets(password: "x"))
        let connection = try await session.openSnowflakeConnection(to: "")

        let arrow = try await events(connection.run("SELECT AMOUNT, NAME FROM ARROW"))
        let json = try await events(connection.run("SELECT AMOUNT, NAME FROM JSON"))
        #expect(rows(arrow) == [["1.50", "a"], ["-0.01", nil], ["1234567890.12", "ü"], ["0.00", ""], ["999999.99", "e"]])
        #expect(rows(arrow) == rows(json))
        #expect(arrow.first == json.first)
        #expect(arrow.last == .resultEnded(rowCount: 5, summary: "5 rows"))
        #expect(server.requests(to: "/arrow/2").first?.headers["x-test-header"] == "abc")

        await #expect(throws: (any Error).self) { _ = try await events(connection.run("SELECT AMOUNT, NAME FROM BROKEN")) }
        await connection.close()
        await session.disconnect()
    }
}
