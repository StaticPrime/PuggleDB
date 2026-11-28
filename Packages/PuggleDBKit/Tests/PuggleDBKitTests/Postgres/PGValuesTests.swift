import Foundation
import Testing
@testable import PuggleDBKit

/// Values in PostgreSQL's text format: their categories, how cells show them, their order, what an edit may hold,
/// JSON layout, bytea and arrays.
@Suite("PostgreSQL values")
struct PGValuesTests {
    private static func type(_ oid: UInt32) -> PGType {
        PGType.builtin(oid) ?? PGType(oid: oid, name: "", category: .other)
    }

    private static func named(_ oid: UInt32, _ name: String) -> PGType {
        var type = type(oid)
        type.name = name
        return type
    }

    // MARK: Categories

    @Test("Every kind of built-in type has its category, arrays included; an OID PuggleDB doesn't know is other")
    func categories() {
        let expected: [(UInt32, PGTypeCategory)] = [
            (16, .boolean), (20, .integer), (21, .integer), (23, .integer), (26, .integer), (1700, .decimal), (700, .floatingPoint),
            (701, .floatingPoint), (790, .money), (25, .text), (1043, .text), (1042, .text), (19, .text), (18, .text), (17, .binary),
            (114, .json), (3802, .json), (142, .xml), (2950, .uuid), (1082, .date), (1083, .time), (1266, .time), (1114, .timestamp),
            (1184, .timestamp), (1186, .interval), (869, .network), (650, .network), (829, .network), (774, .network), (1560, .bitString),
            (1562, .bitString), (600, .geometric), (718, .geometric), (3614, .textSearch), (3615, .textSearch), (3904, .range),
            (3910, .range), (4534, .range), (2249, .composite), (83, .composite), (2205, .other), (3220, .other), (4072, .other),
            (1007, .array), (1009, .array), (3807, .array), (1185, .array), (2287, .array), (6150, .array), (16_385, .other), (99_999, .other),
        ]
        for (oid, category) in expected {
            #expect(PGType.category(of: oid) == category, "OID \(oid)")
        }
        #expect(PGTypeCategory.money.isNumeric && PGTypeCategory.decimal.isNumeric && !PGTypeCategory.text.isNumeric)
    }

    @Test("Built-in types carry format_type's names and arrays their elements")
    func builtinNames() {
        #expect(PGType.builtin(23)?.name == "integer")
        #expect(PGType.builtin(1043)?.name == "character varying")
        #expect(PGType.builtin(1184)?.name == "timestamp with time zone")
        #expect(PGType.builtin(18)?.name == "\"char\"")
        #expect(PGType.builtin(1009) == PGType(oid: 1009, name: "text[]", category: .array, elementOID: 25))
        #expect(PGType.builtin(1020)?.elementOID == 603)
        #expect(PGType.builtin(16_400) == nil)
    }

    // MARK: Display

    @Test("Cells show booleans as words, bytea as cut hex, JSON on one line and long text cut, each line break as ⏎")
    func display() {
        #expect(PGValues.display("t", type: Self.type(16)) == "true")
        #expect(PGValues.display("f", type: Self.type(16)) == "false")
        #expect(PGValues.display("\\x0102ff", type: Self.type(17)) == "\\x0102ff")
        #expect(PGValues.display("\\x0102030405", type: Self.type(17), limit: 6) == "\\x0102…")
        // The old escape format reads as hex too.
        #expect(PGValues.display("ab\\000\\377\\\\", type: Self.type(17)) == "\\x616200ff5c")
        #expect(PGValues.display("{\n  \"a\": 1,\n  \"b\": [\n    1,\n    2\n  ]\n}", type: Self.type(114)) == "{\"a\": 1, \"b\": [1, 2]}")
        #expect(PGValues.display("{\"a\":1,\"b\":\"line\\nbreak\"}", type: Self.type(114)) == "{\"a\":1,\"b\":\"line\\nbreak\"}")
        #expect(PGValues.display("{\"pugs\": [\"Biscuit\"], \"vip\": true}", type: Self.type(3802)) == "{\"pugs\": [\"Biscuit\"], \"vip\": true}")
        #expect(PGValues.display("Gift wrap, please.\nIt's a surprise 🎁", type: Self.type(25)) == "Gift wrap, please.⏎It's a surprise 🎁")
        #expect(PGValues.display("one\r\ntwo\rthree", type: Self.type(25)) == "one⏎two⏎three")
        #expect(PGValues.display(String(repeating: "a", count: 600), type: Self.type(25)) == String(repeating: "a", count: 500) + "…")
        #expect(PGValues.display("abcdef", type: Self.type(25), limit: 6) == "abcdef")
        #expect(PGValues.display("🐶🐶🐶", type: Self.type(25), limit: 2) == "🐶🐶…")
        #expect(PGValues.display("{\"pug parent\",vip}", type: Self.type(1009)) == "{\"pug parent\",vip}")
        #expect(PGValues.display("12345.678", type: Self.type(1700)) == "12345.678")
    }

    // MARK: Order

    private static func sorted(_ values: [String?], _ type: PGType) -> [String?] {
        values.sorted { PGValues.compare($0, $1, type: type) == .orderedAscending }
    }

    @Test("Numbers sort by value at any size and precision, the infinities and NaN where the server puts them")
    func numberOrder() {
        let numeric = Self.type(1700)
        #expect(Self.sorted(["10", "9", "-1.5", "NaN", "Infinity", "-Infinity", "0", "-0.0001", "123456789012345678901234567890.5",
                             "123456789012345678901234567890.25"], numeric)
                == ["-Infinity", "-1.5", "-0.0001", "0", "9", "10", "123456789012345678901234567890.25", "123456789012345678901234567890.5",
                    "Infinity", "NaN"])
        #expect(PGValues.compare("1.50", "1.5", type: numeric) == .orderedSame)
        #expect(PGValues.compare("0.1000000000000000000001", "0.1", type: numeric) == .orderedDescending)
        #expect(PGValues.compare("-0", "0", type: numeric) == .orderedSame)
        let bigint = Self.type(20)
        #expect(Self.sorted(["9223372036854775807", "-9223372036854775808", "2", "10"], bigint)
                == ["-9223372036854775808", "2", "10", "9223372036854775807"])
        let float = Self.type(701)
        #expect(Self.sorted(["NaN", "1e+20", "-Infinity", "2.5", "-0", "Infinity", "1.5e-07"], float)
                == ["-Infinity", "-0", "1.5e-07", "2.5", "1e+20", "Infinity", "NaN"])
        let money = Self.type(790)
        #expect(Self.sorted(["$1,234.56", "-$5.00", "$99.99", "$0.00"], money) == ["-$5.00", "$0.00", "$99.99", "$1,234.56"])
    }

    @Test("Dates and times sort by instant: BC before AD, offsets counted, infinity at the ends")
    func temporalOrder() {
        #expect(Self.sorted(["2026-11-28", "infinity", "0044-03-15 BC", "0001-01-01", "-infinity", "10000-01-01", "0001-12-31 BC"], Self.type(1082))
                == ["-infinity", "0044-03-15 BC", "0001-12-31 BC", "0001-01-01", "2026-11-28", "10000-01-01", "infinity"])
        let timestamptz = Self.type(1184)
        // 10:00+05:30 is 04:30 UTC: before 05:00+00.
        #expect(PGValues.compare("2026-11-28 10:00:00+05:30", "2026-11-28 05:00:00+00", type: timestamptz) == .orderedAscending)
        #expect(PGValues.compare("2026-11-28 10:00:00+05:30", "2026-11-28 04:30:00+00", type: timestamptz) == .orderedSame)
        // 01:00+02 the next day is 23:00 UTC: after 22:30 and before 23:30.
        #expect(PGValues.compare("2026-11-29 01:00:00+02", "2026-11-28 22:30:00+00", type: timestamptz) == .orderedDescending)
        #expect(PGValues.compare("2026-11-29 01:00:00+02", "2026-11-28 23:30:00+00", type: timestamptz) == .orderedAscending)
        #expect(PGValues.compare("0044-03-15 05:03:58-04:56:02 BC", "1850-01-01 00:00:00-04:56:02", type: timestamptz) == .orderedAscending)
        #expect(PGValues.compare("2026-11-28 10:00:00.5+00", "2026-11-28 10:00:00.25+00", type: timestamptz) == .orderedDescending)
        #expect(Self.sorted(["2026-01-01 00:00:00", "2025-12-31 23:59:59.999999", "infinity", "-infinity"], Self.type(1114))
                == ["-infinity", "2025-12-31 23:59:59.999999", "2026-01-01 00:00:00", "infinity"])
        #expect(Self.sorted(["24:00:00", "09:00:00", "23:59:59.5", "10:00:00"], Self.type(1083)) == ["09:00:00", "10:00:00", "23:59:59.5", "24:00:00"])
        let timetz = Self.type(1266)
        #expect(PGValues.compare("10:00:00+02", "09:00:00+00", type: timetz) == .orderedAscending)
        // The same moment in two zones: the one further west sorts last, as the server does.
        #expect(PGValues.compare("10:00:00+01", "09:00:00+00", type: timetz) == .orderedAscending)
    }

    @Test("Intervals sort by span with a month as 30 days, in every interval style")
    func intervalOrder() {
        let interval = Self.type(1186)
        #expect(PGValues.compare("1 mon", "30 days", type: interval) == .orderedSame)
        #expect(PGValues.compare("1 day", "24:00:00", type: interval) == .orderedSame)
        #expect(PGValues.compare("1 year", "11 mons 29 days", type: interval) == .orderedDescending)
        #expect(PGValues.compare("-1 days +02:03:00", "-21:57:00", type: interval) == .orderedSame)
        #expect(Self.sorted(["1 year 2 mons 3 days 04:05:06.789", "-00:00:01", "00:00:00", "100:00:00", "infinity", "-infinity"], interval)
                == ["-infinity", "-00:00:01", "00:00:00", "100:00:00", "1 year 2 mons 3 days 04:05:06.789", "infinity"])
        // postgres_verbose, iso_8601 and sql_standard.
        #expect(PGValues.compare("@ 1 year 2 mons -3 days 4 hours 5 mins 6 secs ago", "-1 years -2 mons +3 days -04:05:06", type: interval) == .orderedSame)
        #expect(PGValues.compare("P1Y2M3DT4H5M6.789S", "1 year 2 mons 3 days 04:05:06.789", type: interval) == .orderedSame)
        #expect(PGValues.compare("P-1Y-2M3DT-4H-5M-6S", "-1 years -2 mons +3 days -04:05:06", type: interval) == .orderedSame)
        #expect(PGValues.compare("+1-2 +3 +4:05:06.789", "1 year 2 mons 3 days 04:05:06.789", type: interval) == .orderedSame)
        #expect(PGValues.compare("-0:00:01", "PT-1S", type: interval) == .orderedSame)
        #expect(PGValues.compare("3 0:00:01", "3 days 00:00:01", type: interval) == .orderedSame)
    }

    @Test("Booleans put false first, text sorts by code point, UUIDs by their bytes, NULLs last")
    func otherOrders() {
        #expect(Self.sorted(["t", nil, "f"], Self.type(16)) == ["f", "t", nil])
        #expect(Self.sorted(["b", "B", "é", "z", "a", nil, "Z"], Self.type(25)) == ["B", "Z", "a", "b", "z", "é", nil])
        #expect(Self.sorted(["ffffffff-0000-4000-8000-000000000000", "0a000000-0000-4000-8000-000000000000"], Self.type(2950))
                == ["0a000000-0000-4000-8000-000000000000", "ffffffff-0000-4000-8000-000000000000"])
        #expect(PGValues.compare(nil, nil, type: Self.type(23)) == .orderedSame)
        #expect(PGValues.compare(nil, "1", type: Self.type(23)) == .orderedDescending)
        #expect(Self.sorted(["10.0.0.2", "::1", "10.0.0.0/8", "9.255.255.255", "10.0.0.1"], Self.type(869))
                == ["9.255.255.255", "10.0.0.0/8", "10.0.0.1", "10.0.0.2", "::1"])
        #expect(Self.sorted(["0/16B3748", "16/B374D848", "1/0"], Self.type(3220)) == ["0/16B3748", "1/0", "16/B374D848"])
    }

    @Test("Enums sort by their labels' order, arrays element by element with the element's type, ranges by their bounds")
    func structuredOrders() {
        let status = PGType(oid: 16_400, name: "order_status", category: .enumeration, enumLabels: ["pending", "paid", "shipped"])
        #expect(Self.sorted(["shipped", "pending", "paid"], status) == ["pending", "paid", "shipped"])
        let integers = Self.type(1007)
        #expect(Self.sorted(["{10}", "{2}", "{2,1}", "{1,NULL}", "{1,5}", "{}"], integers) == ["{}", "{1,5}", "{1,NULL}", "{2}", "{2,1}", "{10}"])
        #expect(Self.sorted(["{{2,1},{1,1}}", "{{1,9},{1,1}}"], integers) == ["{{1,9},{1,1}}", "{{2,1},{1,1}}"])
        let ranges = Self.type(3904)
        #expect(Self.sorted(["[5,10)", "empty", "(,3)", "[1,3)", "[1,)"], ranges) == ["empty", "(,3)", "[1,3)", "[1,)", "[5,10)"])
        let times = Self.type(3910)
        #expect(PGValues.compare("[\"2026-01-01 00:00:00+02\",)", "[\"2025-12-31 23:00:00+00\",)", type: times) == .orderedAscending)
        let numbers = Self.type(3906)
        #expect(Self.sorted(["[10,20)", "[9.5,20)", "(10,20)"], numbers) == ["[9.5,20)", "[10,20)", "(10,20)"])
    }

    // MARK: Problems

    @Test("Whole numbers: signs, spaces, 0x and 1_000 forms pass; letters, fractions and values out of range don't")
    func integerProblems() {
        let integer = Self.type(23)
        for good in ["42", " 42 ", "+42", "-2147483648", "1_000", "0x1F", "0X1f", "0o17", "0b101", " 0x_1F", "2147483647"] {
            #expect(PGValues.problem(with: good, for: integer) == nil, "\(good)")
        }
        for bad in ["12a", "", "-", "4.0", "1__0", "_1", "0x", "1e3"] {
            #expect(PGValues.problem(with: bad, for: integer) != nil, "\(bad)")
        }
        #expect(PGValues.problem(with: "12a", for: integer) == "“12a” isn’t a whole number.")
        #expect(PGValues.problem(with: "2147483648", for: integer) == "“2147483648” is out of range for integer, which holds -2147483648 to 2147483647.")
        #expect(PGValues.problem(with: "32768", for: Self.type(21)) != nil)
        #expect(PGValues.problem(with: "9223372036854775808", for: Self.type(20)) != nil)
        #expect(PGValues.problem(with: "-9223372036854775808", for: Self.type(20)) == nil)
    }

    @Test("Decimals take any precision, NaN and infinity, and refuse what overflows numeric(p,s) once rounded")
    func decimalProblems() {
        let numeric = Self.type(1700)
        for good in ["NaN", "nan", "Infinity", "-inf", "1e5", ".5", "5.", " 1.5 ", "1_000.5", "0x1F", "123456789012345678901234567890.123456789"] {
            #expect(PGValues.problem(with: good, for: numeric) == nil, "\(good)")
        }
        for bad in ["1.2.3", "1e", ".", "abc", ""] {
            #expect(PGValues.problem(with: bad, for: numeric) != nil, "\(bad)")
        }
        let money = Self.named(1700, "numeric(5,2)")
        #expect(PGValues.problem(with: "999.994", for: money) == nil)
        #expect(PGValues.problem(with: "-999.99", for: money) == nil)
        #expect(PGValues.problem(with: "999.995", for: money) == "“999.995” is too big for numeric(5,2), which holds up to 3 digits before the decimal point.")
        #expect(PGValues.problem(with: "1000", for: money) != nil)
        #expect(PGValues.problem(with: "NaN", for: money) == nil)
        #expect(PGValues.problem(with: "Infinity", for: money) != nil)
        #expect(PGValues.problem(with: "0.001", for: Self.named(1700, "numeric(3,5)")) == nil)
        #expect(PGValues.problem(with: "0.01", for: Self.named(1700, "numeric(3,5)")) != nil)
        #expect(PGValues.problem(with: "12345", for: Self.named(1700, "numeric(3,-2)")) == nil)
        #expect(PGValues.problem(with: "123456", for: Self.named(1700, "numeric(3,-2)")) != nil)
    }

    @Test("Floating point takes what the server's reader takes, and refuses values that overflow or vanish")
    func floatingPointProblems() {
        let double = Self.type(701)
        for good in ["5.", ".5", "0x1p3", "1e-310", "inf", "-Infinity", "nan", " 1.5 ", "infinity ", "NaN"] {
            #expect(PGValues.problem(with: good, for: double) == nil, "\(good)")
        }
        for bad in ["1_000.5", "1e-400", "1e400", "abc", ""] {
            #expect(PGValues.problem(with: bad, for: double) != nil, "\(bad)")
        }
        #expect(PGValues.problem(with: "1e-50", for: Self.type(700)) == "“1e-50” is out of range for real.")
        #expect(PGValues.problem(with: "1e39", for: Self.type(700)) != nil)
        #expect(PGValues.problem(with: "1e38", for: Self.type(700)) == nil)
    }

    @Test("Booleans, UUIDs, money and text lengths are checked the way the server reads them")
    func simpleProblems() {
        let boolean = Self.type(16)
        for good in [" TRUE ", "tr", "of", "on", "Y", "1", "f", "no"] {
            #expect(PGValues.problem(with: good, for: boolean) == nil, "\(good)")
        }
        for bad in ["o", "yes!", "01", "maybe", ""] {
            #expect(PGValues.problem(with: bad, for: boolean) != nil, "\(bad)")
        }
        #expect(PGValues.problem(with: "maybe", for: boolean) == "“maybe” isn’t true or false.")
        let uuid = Self.type(2950)
        for good in ["A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11", "{a0eebc99-9c0b4ef8-bb6d6bb9-bd380a11}", "a0ee-bc99-9c0b-4ef8-bb6d-6bb9-bd38-0a11",
                     "a0eebc999c0b4ef8bb6d6bb9bd380a11"] {
            #expect(PGValues.problem(with: good, for: uuid) == nil, "\(good)")
        }
        for bad in [" a0eebc999c0b4ef8bb6d6bb9bd380a11", "a0eebc999c0b4ef8bb6d6bb9bd380a11-", "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a1",
                    "{a0eebc999c0b4ef8bb6d6bb9bd380a11"] {
            #expect(PGValues.problem(with: bad, for: uuid) != nil, "\(bad)")
        }
        let money = Self.type(790)
        for good in ["$1,234.56", "-$1,234.56", "(1,234.56)", "1234", "", " 12 "] {
            #expect(PGValues.problem(with: good, for: money) == nil, "\(good)")
        }
        #expect(PGValues.problem(with: "abc", for: money) != nil)
        let varchar = Self.named(1043, "character varying(3)")
        #expect(PGValues.problem(with: "abc  ", for: varchar) == nil)
        #expect(PGValues.problem(with: "äöü", for: varchar) == nil)
        #expect(PGValues.problem(with: "abcd", for: varchar) == "That’s 4 characters, but character varying(3) holds 3.")
        #expect(PGValues.problem(with: "a  b", for: varchar) != nil)
        #expect(PGValues.problem(with: "ab   ", for: Self.named(1042, "character(3)")) == nil)
        #expect(PGValues.problem(with: "abcd ", for: Self.named(1042, "character(3)")) != nil)
        #expect(PGValues.problem(with: "no\u{0}nul", for: Self.type(25)) != nil)
        #expect(PGValues.problem(with: String(repeating: "x", count: 10_000), for: Self.type(25)) == nil)
    }

    @Test("bytea, JSON and bit strings are checked by their grammar; jsonb also refuses what only it can't hold")
    func structuredProblems() {
        let bytea = Self.type(17)
        for good in ["\\x0102", "\\x01 02", "\\x", "\\x 01", "\\x01 ", "abc\\\\def", "abc\\001", "plain text"] {
            #expect(PGValues.problem(with: good, for: bytea) == nil, "\(good)")
        }
        for bad in ["\\x010", "\\x0g", "\\X0102", "abc\\8", "abc\\", "abc\\400", " \\x01"] {
            #expect(PGValues.problem(with: bad, for: bytea) != nil, "\(bad)")
        }
        let json = Self.type(114)
        for good in ["{\"a\":1}", " [1, 2] ", "\"\\u0000\"", "\"\\ud800\"", "1e400", "-0", "null", "{\"a\": {\"b\": [true, false, null]}}"] {
            #expect(PGValues.problem(with: good, for: json) == nil, "\(good)")
        }
        for bad in ["{a:1}", "01", "1.", "NaN", "", "[1,]", "\"tab\tin\"", "\"\\x\"", "{\"a\":1}{", "\u{00A0}1", "[1 2]", "{\"a\" 1}", "tru"] {
            #expect(PGValues.problem(with: bad, for: json) != nil, "\(bad)")
        }
        #expect(PGValues.problem(with: "{a:1}", for: json) == "That isn’t valid JSON: a property name must be a string in double quotes (at character 2).")
        let jsonb = Self.type(3802)
        #expect(PGValues.problem(with: "\"\\u0000\"", for: jsonb) != nil)
        #expect(PGValues.problem(with: "\"\\ud800\"", for: jsonb) != nil)
        #expect(PGValues.problem(with: "\"\\ud83d\\udc36\"", for: jsonb) == nil)
        let bit4 = Self.named(1560, "bit(4)")
        for good in ["1010", "x1", "XA", "b1010"] {
            #expect(PGValues.problem(with: good, for: bit4) == nil, "\(good)")
        }
        #expect(PGValues.problem(with: "101", for: bit4) == "That’s 3 bits, but bit(4) holds exactly 4.")
        #expect(PGValues.problem(with: "10a0", for: bit4) != nil)
        #expect(PGValues.problem(with: "10101", for: Self.named(1562, "bit varying(4)")) != nil)
        #expect(PGValues.problem(with: "", for: Self.named(1562, "bit varying(4)")) == nil)
        #expect(PGValues.problem(with: "10", for: Self.named(1560, "bit(1)")) != nil)
        // A result column's type has no length: any number of bits may be right.
        #expect(PGValues.problem(with: "10", for: Self.type(1560)) == nil)
    }

    @Test("Dates and times are checked when written the ISO way; other ways and special words go to the server")
    func temporalProblems() {
        let date = Self.type(1082)
        for good in ["2024-02-29", "2026-2-3", "20260203", "January 8, 1999", "today", "epoch", "J2451187", "0005-02-29 BC", "99999-01-01",
                     " 2026-01-01 ", "2026-01-01T10:00", "infinity"] {
            #expect(PGValues.problem(with: good, for: date) == nil, "\(good)")
        }
        for bad in ["2026-02-30", "2026-13-01", "1900-02-29", "0000-01-01", "0004-02-29 BC", "blah", "allballs"] {
            #expect(PGValues.problem(with: bad, for: date) != nil, "\(bad)")
        }
        #expect(PGValues.problem(with: "2026-02-30", for: date) == "“2026-02-30” isn’t a date: February 2026 has 28 days.")
        let time = Self.type(1083)
        for good in ["24:00:00", "23:59:60", "10:00 PM", "allballs", "now", "1:2", "10:00:00.1234567"] {
            #expect(PGValues.problem(with: good, for: time) == nil, "\(good)")
        }
        for bad in ["24:00:01", "23:60:00", "25:00", "23:59:60.5", "noon-ish"] {
            #expect(PGValues.problem(with: bad, for: time) != nil, "\(bad)")
        }
        let timestamptz = Self.type(1184)
        for good in ["2026-01-01 10:00 Europe/Paris", "2026-01-01T10:00:00Z", "2026-01-01 24:00:00", "now", "tomorrow", "2026-01-01 10:00:00+05"] {
            #expect(PGValues.problem(with: good, for: timestamptz) == nil, "\(good)")
        }
        for bad in ["2026-02-30 10:00", "2026-01-01 25:00", "yesterday-ish"] {
            #expect(PGValues.problem(with: bad, for: timestamptz) != nil, "\(bad)")
        }
        let interval = Self.type(1186)
        for good in ["1 day", "P1D", "@ 1 day ago", "1:2:3", "1", "infinity"] {
            #expect(PGValues.problem(with: good, for: interval) == nil, "\(good)")
        }
        for bad in ["", "abc", "-"] {
            #expect(PGValues.problem(with: bad, for: interval) != nil, "\(bad)")
        }
    }

    @Test("Network addresses: inet wants a whole address, cidr no bits past its mask, MAC addresses any of their forms")
    func networkProblems() {
        let inet = Self.type(869)
        for good in ["10.1.2.3/24", "::ffff:1.2.3.4", "01.02.03.04", "2001:DB8::1", "10.1.2.3"] {
            #expect(PGValues.problem(with: good, for: inet) == nil, "\(good)")
        }
        for bad in ["10", "10.1", "10.1.2.3/33", "::1/129", "1.2.3.256", " 10.1.2.3 ", "fe80::1%en0", "10.1.2.3/", "10.1.2.3/8a", "localhost"] {
            #expect(PGValues.problem(with: bad, for: inet) != nil, "\(bad)")
        }
        let cidr = Self.type(650)
        for good in ["10/8", "10.1/16", "10.1.2.3", "10.0.0.0/8", "192.168", "2001:db8::/32"] {
            #expect(PGValues.problem(with: good, for: cidr) == nil, "\(good)")
        }
        for bad in ["10.1.2.3/8", "2001:db8::1/32", "10.1.2.0/24 "] {
            #expect(PGValues.problem(with: bad, for: cidr) != nil, "\(bad)")
        }
        let mac = Self.type(829)
        for good in ["08:00:2b:01:02:03", "08-00-2b-01-02-03", "0800.2b01.0203", "08002b010203", " 08:00:2b:01:02:03 ", "8:0:2b:1:2:3"] {
            #expect(PGValues.problem(with: good, for: mac) == nil, "\(good)")
        }
        #expect(PGValues.problem(with: "not a mac", for: mac) != nil)
    }

    @Test("Enums want one of their labels; arrays want braces and elements their element type takes")
    func enumAndArrayProblems() {
        let status = PGType(oid: 16_400, name: "order_status", category: .enumeration, enumLabels: ["pending", "paid"])
        #expect(PGValues.problem(with: "paid", for: status) == nil)
        #expect(PGValues.problem(with: "Paid", for: status) == "“Paid” isn’t one of order_status’s values: pending, paid.")
        let integers = Self.type(1007)
        #expect(PGValues.problem(with: "{1, 2 ,NULL}", for: integers) == nil)
        #expect(PGValues.problem(with: "{{1,2},{3,4}}", for: integers) == nil)
        #expect(PGValues.problem(with: "{1,x}", for: integers) == "In the array: “x” isn’t a whole number.")
        #expect(PGValues.problem(with: "{1,2", for: integers) != nil)
        #expect(PGValues.problem(with: "1,2", for: integers) != nil)
        let varchars = Self.named(1015, "character varying(2)[]")
        #expect(PGValues.problem(with: "{ab,abc}", for: varchars) == "In the array: That’s 3 characters, but character varying(2) holds 2.")
    }

    // MARK: JSON, bytea and arrays

    @Test("Pretty JSON indents two spaces, keeps every digit, key order and escape, and leaves text that isn't JSON alone")
    func prettyJSON() {
        #expect(PGValues.prettyJSON("{\"b\":1,\"a\":[1,2.50,{}],\"c\":{\"d\":null,\"e\":\"x\\\"y\"},\"f\":[]}") == """
            {
              "b": 1,
              "a": [
                1,
                2.50,
                {}
              ],
              "c": {
                "d": null,
                "e": "x\\"y"
              },
              "f": []
            }
            """)
        #expect(PGValues.prettyJSON("123456789012345678901234567890.123456789") == "123456789012345678901234567890.123456789")
        #expect(PGValues.prettyJSON("[]") == "[]")
        #expect(PGValues.prettyJSON("{\"a\":1,\"a\":2}") == "{\n  \"a\": 1,\n  \"a\": 2\n}")
        #expect(PGValues.prettyJSON("not json {") == "not json {")
    }

    @Test("bytea reads in hex (spaces between pairs allowed) and in the escape format; anything else is nil")
    func byteaBytes() {
        #expect(PGValues.bytes(ofBytea: "\\x0102ff") == Data([1, 2, 255]))
        #expect(PGValues.bytes(ofBytea: "\\xDEADbeef") == Data([0xDE, 0xAD, 0xBE, 0xEF]))
        #expect(PGValues.bytes(ofBytea: "\\x01 02") == Data([1, 2]))
        #expect(PGValues.bytes(ofBytea: "\\x") == Data())
        #expect(PGValues.bytes(ofBytea: "ab\\000\\377\\\\c") == Data([0x61, 0x62, 0, 255, 0x5C, 0x63]))
        #expect(PGValues.bytes(ofBytea: "é") == Data([0xC3, 0xA9]))
        #expect(PGValues.bytes(ofBytea: "\\x0") == nil)
        #expect(PGValues.bytes(ofBytea: "\\xzz") == nil)
        #expect(PGValues.bytes(ofBytea: "a\\9") == nil)
    }

    @Test("Array elements: quoting, escapes, NULL and \"NULL\", nesting, bounds, spaces and box arrays' semicolons")
    func arrayElements() {
        #expect(PGValues.arrayElements("{1,2,NULL}") == ["1", "2", nil])
        #expect(PGValues.arrayElements("{\"a b\",c}") == ["a b", "c"])
        #expect(PGValues.arrayElements("{\"NULL\",null,NuLL}") == ["NULL", nil, nil])
        #expect(PGValues.arrayElements("{\"say \\\"hi\\\"\",\"back\\\\slash\",\"a,b\",\"{x}\"}") == ["say \"hi\"", "back\\slash", "a,b", "{x}"])
        #expect(PGValues.arrayElements("{}") == [])
        #expect(PGValues.arrayElements("{{1,2},{3,4}}") == ["{1,2}", "{3,4}"])
        #expect(PGValues.arrayElements("{{\"a}\",b},{c,d}}") == ["{\"a}\",b}", "{c,d}"])
        #expect(PGValues.arrayElements("[0:1]={x,y}") == ["x", "y"])
        #expect(PGValues.arrayElements(" { 1 , two words ,3 } ") == ["1", "two words", "3"])
        #expect(PGValues.arrayElements("{a\\,b,c}") == ["a,b", "c"])
        #expect(PGValues.arrayElements("{\"\"}") == [""])
        #expect(PGValues.arrayElements("{🐶,\"Zoë\"}") == ["🐶", "Zoë"])
        #expect(PGArrayText.elements("{(1,1),(0,0);(2,2),(1,1)}", delimiter: ";") == ["(1,1),(0,0)", "(2,2),(1,1)"])
        for bad in ["", "1,2", "{1,2", "{1,,2}", "{1,2}x", "{\"a}", "{a\"b}", "[1:2]{1,2}"] {
            #expect(PGValues.arrayElements(bad) == nil, "\(bad)")
        }
    }

    @Test("Literals double quotes and typed literals carry their type")
    func literals() {
        #expect(PGValues.literal("it's") == "'it''s'")
        #expect(PGValues.typedLiteral("42", typeName: "integer") == "'42'::integer")
        #expect(PGValues.typedLiteral(nil, typeName: "integer") == "NULL")
    }
}
