import Foundation
import Testing
@testable import PuggleDBKit

/// Snowflake's values from their canonical text: types read from their names, how values show, sort, are checked and
/// edited, and how they're written as literals.
@Suite("Snowflake values")
struct SnowflakeValueTests {
    let values = SnowflakeValueSemantics()
    let dialect = SnowflakeDialect()

    func type(_ name: String) -> RelationalColumnType { SnowflakeColumnTypes.columnType(name) }

    @Test("Types read from their names and synonyms, with their categories and the names DESCRIBE gives them")
    func types() {
        let categories: [(String, RelationalValueCategory)] = [
            ("NUMBER(38,0)", .integer), ("INT", .integer), ("NUMBER(10,2)", .decimal), ("DECIMAL(5, 3)", .decimal), ("FLOAT", .floatingPoint),
            ("DOUBLE PRECISION", .floatingPoint), ("VARCHAR(16777216)", .text), ("STRING", .text), ("TEXT", .text), ("BINARY(8388608)", .binary),
            ("BOOLEAN", .boolean), ("DATE", .date), ("TIME(9)", .time), ("TIMESTAMP_NTZ(9)", .timestamp), ("DATETIME", .timestamp),
            ("TIMESTAMP_LTZ(3)", .timestampWithTimeZone), ("TIMESTAMP WITH LOCAL TIME ZONE", .timestampWithTimeZone),
            ("TIMESTAMP_TZ(9)", .timestampWithTimeZone), ("VARIANT", .json), ("OBJECT", .json), ("ARRAY(NUMBER(38,0))", .json),
            ("MAP(VARCHAR, NUMBER)", .json), ("GEOGRAPHY", .spatial), ("GEOMETRY", .spatial), ("VECTOR(FLOAT, 3)", .vector), ("FILE", .other),
        ]
        for (name, category) in categories { #expect(SnowflakeColumnTypes.category(of: name) == category, "\(name)") }
        let normalized: [(String, String)] = [
            ("INT", "NUMBER(38,0)"), ("number", "NUMBER(38,0)"), ("DECIMAL(10, 2)", "NUMBER(10,2)"), ("DOUBLE", "FLOAT"), ("STRING", "VARCHAR(16777216)"),
            ("CHAR", "VARCHAR(1)"), ("VARCHAR(10)", "VARCHAR(10)"), ("VARBINARY", "BINARY(8388608)"), ("DATETIME", "TIMESTAMP_NTZ(9)"),
            ("TIMESTAMP_TZ(3)", "TIMESTAMP_TZ(3)"), ("TIME", "TIME(9)"), ("array(number(38,0))", "ARRAY(NUMBER(38,0))"), ("OBJECT", "OBJECT"),
            ("VECTOR(int, 4)", "VECTOR(INT, 4)"),
        ]
        for (name, expected) in normalized { #expect(SnowflakeColumnTypes.normalized(name) == expected, "\(name)") }
        let vector = SnowflakeColumnTypes.parse("VECTOR(INT, 4)")
        #expect(vector.base == .vector && vector.vectorElement == "INT" && vector.vectorDimension == 4)
        #expect(SnowflakeColumnTypes.parse("ARRAY(NUMBER)").isStructured && !SnowflakeColumnTypes.parse("ARRAY").isStructured)
    }

    @Test("Values show cut, on one line, binary as hex and JSON on one line; editors start from laid-out JSON")
    func showing() {
        #expect(values.display("a\nb", type: type("VARCHAR"), limit: 0) == "a⏎b")
        #expect(values.display("abcdef", type: type("VARCHAR"), limit: 3) == "abc…")
        #expect(values.display("00FF", type: type("BINARY"), limit: 0) == "00FF")
        #expect(values.display("{\n  \"a\": [1, 2]\n}", type: type("VARIANT"), limit: 0) == "{\"a\": [1, 2]}")
        #expect(values.editingText("{\"a\":1}", type: type("OBJECT")) == "{\n  \"a\": 1\n}")
        #expect(values.editingText(nil, type: type("VARCHAR")).isEmpty && values.editingText("x", type: type("DATE")) == "x")
        #expect(values.bytes(of: "00ff", type: type("BINARY")) == Data([0, 255]) && values.bytes(of: "0x0A", type: type("BINARY")) == Data([10]))
        #expect(values.bytes(of: "0F0", type: type("BINARY")) == nil && values.bytes(of: "zz", type: type("BINARY")) == nil)
        #expect(values.text(ofBytes: Data([0, 171, 255]), type: type("BINARY")) == "00ABFF")
    }

    @Test("Values sort as Snowflake sorts them, NULLs last")
    func sorting() {
        func sorted(_ texts: [String?], _ name: String) -> [String?] {
            texts.sorted { values.compare($0, $1, type: type(name)) == .orderedAscending }
        }
        #expect(sorted(["10", nil, "9.5", "-2"], "NUMBER(10,1)") == ["-2", "9.5", "10", nil])
        #expect(sorted(["NaN", "inf", "-inf", "1.5"], "FLOAT") == ["-inf", "1.5", "inf", "NaN"])
        #expect(sorted(["true", "false"], "BOOLEAN") == ["false", "true"])
        #expect(sorted(["2024-01-02 10:00:00 +02:00", "2024-01-02 09:30:00 +00:00"], "TIMESTAMP_TZ(9)")
            == ["2024-01-02 10:00:00 +02:00", "2024-01-02 09:30:00 +00:00"])
        #expect(sorted(["12:00:00.5", "12:00:00.25", "09:00:00"], "TIME(9)") == ["09:00:00", "12:00:00.25", "12:00:00.5"])
        #expect(sorted(["b", "B", "a"], "VARCHAR") == ["B", "a", "b"])
        #expect(values.compare("2024-01-02", "2024-01-02", type: type("DATE")) == .orderedSame)
        #expect(values.compare(nil, nil, type: type("DATE")) == .orderedSame)
    }

    @Test("Values Snowflake would surely refuse are caught before they're sent, in a sentence")
    func problems() {
        let cases: [(String, String, String?)] = [
            ("42", "NUMBER(38,0)", nil), ("1.5", "NUMBER(38,0)", nil), ("x", "NUMBER(38,0)", "“x” isn’t a whole number."),
            ("123456", "NUMBER(5,0)", "A NUMBER(5,0) holds at most 5 digits."), ("123.4", "NUMBER(5,3)", "A NUMBER(5,3) holds at most 2 digits before the decimal point."),
            ("-1e3", "FLOAT", nil), ("NaN", "FLOAT", nil), ("1,5", "FLOAT", "“1,5” isn’t a number: write digits (1.5, -2e10), inf, -inf or NaN."),
            ("yes", "BOOLEAN", nil), ("maybe", "BOOLEAN", "A BOOLEAN takes true or false (or yes, no, on, off, 1 and 0)."),
            ("0A1B", "BINARY", nil), ("0G", "BINARY", "“0G” isn’t hex: write pairs of hex digits (0A1B)."),
            ("0A1B", "BINARY(1)", "A BINARY(1) holds at most 1 byte; this has 2."),
            ("héllo", "VARCHAR(5)", nil), ("héllo!", "VARCHAR(5)", "A VARCHAR(5) holds at most 5 characters; this has 6."),
            ("2024-02-29", "DATE", nil), ("2023-02-29", "DATE", "“2023-02-29” isn’t a date: write YYYY-MM-DD."),
            ("23:59:59.123456789", "TIME", nil), ("24:00:00", "TIME", "“24:00:00” isn’t a time: write HH:MM:SS, with a fraction if you like."),
            ("2024-01-02T03:04:05", "TIMESTAMP_NTZ", nil), ("2024-01-02 03:04:05.5 -08:00", "TIMESTAMP_TZ", nil),
            ("2024-01-02 25:00", "TIMESTAMP_LTZ", "“2024-01-02 25:00” isn’t a timestamp: write YYYY-MM-DD HH:MM:SS +HH:MM."),
            ("{\"a\": 1}", "VARIANT", nil), ("[1, 2]", "OBJECT", "An OBJECT holds a JSON object: {…}."), ("{}", "ARRAY", "An ARRAY holds a JSON array: […]."),
            ("[1, 2, 3]", "VECTOR(INT, 3)", nil), ("[1.5, 2, 3]", "VECTOR(INT, 3)", "A VECTOR(INT, 3) holds a JSON array of 3 whole numbers: [1, 2, 3]."),
            ("[1, 2]", "VECTOR(FLOAT, 3)", "A VECTOR(FLOAT, 3) holds a JSON array of 3 numbers: [1, 2, 3]."),
            ("POINT(1 2)", "GEOGRAPHY", nil),
        ]
        for (text, name, expected) in cases {
            #expect(values.problem(with: text, for: type(name)) == expected, "\(text) as \(name)")
        }
        #expect(values.problem(with: "{oops", for: type("VARIANT"))?.hasPrefix("This isn’t JSON: ") == true)
    }

    @Test("Literals by type: numbers bare, FLOAT's specials and dates cast, true and false, conversions for bytes and JSON")
    func literals() {
        let cases: [(String?, String, String)] = [
            (nil, "NUMBER(38,0)", "NULL"), ("42", "NUMBER(38,0)", "42"), ("-1.50", "NUMBER(10,2)", "-1.50"), ("x", "NUMBER(38,0)", "'x'"),
            ("1e3", "FLOAT", "1e3"), ("inf", "FLOAT", "'inf'::FLOAT"), ("NaN", "FLOAT", "'NaN'::FLOAT"), ("yes", "BOOLEAN", "TRUE"),
            ("it's", "VARCHAR", "'it''s'"), ("2024-01-02", "DATE", "'2024-01-02'::DATE"), ("10:00:00", "TIME(9)", "'10:00:00'::TIME"),
            ("2024-01-02 03:04:05 +01:00", "TIMESTAMP_TZ(9)", "'2024-01-02 03:04:05 +01:00'::TIMESTAMP_TZ"),
            ("00FF", "BINARY", "TO_BINARY('00FF', 'HEX')"), ("{\"a\":1}", "VARIANT", "PARSE_JSON('{\"a\":1}')"),
            ("[1]", "ARRAY(NUMBER)", "PARSE_JSON('[1]')::ARRAY(NUMBER)"), ("POINT(1 2)", "GEOGRAPHY", "TO_GEOGRAPHY('POINT(1 2)')"),
            ("[1,2]", "VECTOR(FLOAT, 2)", "PARSE_JSON('[1,2]')::ARRAY::VECTOR(FLOAT, 2)"),
        ]
        for (text, name, expected) in cases {
            #expect(dialect.typedLiteral(text, type: type(name)) == expected, "\(text ?? "NULL") as \(name)")
        }
        #expect(SnowflakeLiterals.number("+1") == nil && SnowflakeLiterals.number(".5") == nil && SnowflakeLiterals.number("1,0") == nil)
    }
}
