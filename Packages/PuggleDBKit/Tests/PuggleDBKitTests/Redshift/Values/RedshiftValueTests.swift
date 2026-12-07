import Foundation
import Testing
@testable import PuggleDBKit

/// How Amazon Redshift's values show, compare, check and edit: its own types (SUPER, GEOMETRY and GEOGRAPHY, VARBYTE,
/// HLLSKETCH, TIMETZ, both intervals) and the common types by Redshift's rules.
@Suite("Amazon Redshift values")
struct RedshiftValueTests {
    let values = RedshiftValueSemantics()

    static func named(_ name: String, _ category: RelationalValueCategory = .other) -> RelationalColumnType {
        RelationalColumnType(name: name, category: category)
    }

    static let superType = RedshiftTypes.columnType(oid: RedshiftTypes.superOID)
    static let geometry = RedshiftTypes.columnType(oid: RedshiftTypes.geometryOID)
    static let geography = RedshiftTypes.columnType(oid: RedshiftTypes.geographyOID)
    static let varbyte = RedshiftTypes.columnType(oid: RedshiftTypes.varbyteOID, modifier: 14)
    static let sketch = RedshiftTypes.columnType(oid: RedshiftTypes.hllSketchOID)
    static let timetz = RedshiftTypes.columnType(oid: RedshiftTypes.timeWithTimeZoneOID)
    static let double = RedshiftTypes.columnType(oid: PGTypeOID.float8)
    static let real = RedshiftTypes.columnType(oid: PGTypeOID.float4)

    // MARK: Shapes

    @Test("GEOMETRY and GEOGRAPHY's hex EWKB reads as EWKT: each shape, its SRID, Z and M, empty points, either byte order; anything else isn't read")
    func shapes() {
        let cases: [(String, String?)] = [
            ("0101000000000000000000F03F0000000000000040", "POINT(1 2)"),
            ("0101000020E6100000000000000000F03F0000000000000040", "SRID=4326;POINT(1 2)"),
            ("01020000000200000000000000000000000000000000000000000000000000F03F000000000000F03F", "LINESTRING(0 0,1 1)"),
            ("0103000000010000000400000000000000000000000000000000000000000000000000F03F0000000000000000000000000000F03F000000000000F03F"
                + "00000000000000000000000000000000", "POLYGON((0 0,1 0,1 1,0 0))"),
            ("0104000000020000000101000000000000000000F03F0000000000000040010100000000000000000008400000000000001040", "MULTIPOINT((1 2),(3 4))"),
            ("01050000000100000001020000000200000000000000000000000000000000000000000000000000F03F000000000000F03F", "MULTILINESTRING((0 0,1 1))"),
            ("0107000000020000000101000000000000000000F03F000000000000004001020000000200000000000000000000000000000000000000000000000000F03F"
                + "000000000000F03F", "GEOMETRYCOLLECTION(POINT(1 2),LINESTRING(0 0,1 1))"),
            ("0101000080000000000000F03F00000000000000400000000000000840", "POINT Z (1 2 3)"),
            ("01E9030000000000000000F03F00000000000000400000000000000840", "POINT Z (1 2 3)"),
            ("0101000000000000000000F87F000000000000F87F", "POINT EMPTY"),
            ("00000000013FF8000000000000C051C3D3C3611340", "POINT(1.5 -71.0598)"),
            ("0101000020E61000006666666666965EC08FC2F5285CCF4740", "SRID=4326;POINT(-122.35 47.62)"),
            ("0101000000000000000000F03F00000000000000", nil),
            ("0101000000000000000000F03F000000000000004000", nil),
            ("0109000000", nil),
            ("01020000000000FFFF", nil),
            ("POINT(1 2)", nil),
            ("", nil),
        ]
        for (hex, text) in cases {
            #expect(RedshiftSpatialText.text(ofHex: hex) == text, "\(hex)")
        }
        #expect(RedshiftSpatialText.looksLikeText("POINT(1 2)") && RedshiftSpatialText.looksLikeText("srid=4326; point (1 2)"))
        #expect(RedshiftSpatialText.looksLikeText("MultiPolygon EMPTY") && !RedshiftSpatialText.looksLikeText("SRID=x;POINT(1 2)"))
        #expect(!RedshiftSpatialText.looksLikeText("circle(1 2)"))
    }

    // MARK: Showing and editing

    @Test("SUPER shows on one line and edits laid out; shapes show and edit as EWKT; VARBYTE and HLLSKETCH show as sent; floating point with the fewest digits that read back the same")
    func showing() {
        #expect(values.display("{\"a\":\n  [1, 2]\n}", type: Self.superType, limit: 0) == "{\"a\": [1, 2]}")
        #expect(values.editingText("{\"a\":[1,2]}", type: Self.superType) == PGValues.prettyJSON("{\"a\":[1,2]}"))
        #expect(values.display("\"plain\"", type: Self.superType, limit: 0) == "\"plain\"")
        let point = "0101000020E6100000000000000000F03F0000000000000040"
        #expect(values.display(point, type: Self.geometry, limit: 0) == "SRID=4326;POINT(1 2)")
        #expect(values.display(point, type: Self.geography, limit: 12) == "SRID=4326;PO…")
        #expect(values.editingText(point, type: Self.geometry) == "SRID=4326;POINT(1 2)")
        #expect(values.editingText("POINT(1 2)", type: Self.geometry) == "POINT(1 2)")
        #expect(values.display("616263", type: Self.varbyte, limit: 4) == "6162…")
        #expect(values.display("{\"logm\":15,\n\"sparse\":{}}", type: Self.sketch, limit: 0) == "{\"logm\":15, \"sparse\":{}}")
        #expect(values.display("AQIDBA==", type: Self.sketch, limit: 0) == "AQIDBA==")
        #expect(values.display("0.10000000000000001", type: Self.double, limit: 0) == "0.1")
        #expect(values.display("0.100000001", type: Self.real, limit: 0) == "0.1")
        #expect(values.display("100", type: Self.double, limit: 0) == "100")
        #expect(values.display("1e+20", type: Self.double, limit: 0) == "1e+20")
        #expect(values.display("-0", type: Self.double, limit: 0) == "-0")
        #expect(values.display("NaN", type: Self.double, limit: 0) == "NaN" && values.display("-Infinity", type: Self.real, limit: 0) == "-Infinity")
        #expect(values.editingText("0.30000000000000004", type: Self.double) == "0.30000000000000004")
        #expect(values.editingText("2.2000000000000002", type: Self.double) == "2.2")
        #expect(values.display("t", type: RedshiftTypes.columnType(oid: PGTypeOID.bool), limit: 0) == "true")
        #expect(values.display("line one\nline two", type: RedshiftTypes.columnType(oid: PGTypeOID.varchar), limit: 0) == "line one⏎line two")
        #expect(values.editingText(nil, type: Self.superType) == "")
    }

    @Test("VARBYTE's bytes come from hex with or without 0x or \\x, and go back as lower-case hex")
    func bytes() {
        #expect(values.bytes(of: "616263", type: Self.varbyte) == Data("abc".utf8))
        #expect(values.bytes(of: "0x6162", type: Self.varbyte) == Data("ab".utf8) && values.bytes(of: "\\x61", type: Self.varbyte) == Data("a".utf8))
        #expect(values.bytes(of: "", type: Self.varbyte) == Data())
        #expect(values.bytes(of: "6", type: Self.varbyte) == nil && values.bytes(of: "zz", type: Self.varbyte) == nil)
        #expect(values.text(ofBytes: Data([0x00, 0xAB, 0xFF]), type: Self.varbyte) == "00abff")
    }

    // MARK: Comparing

    @Test("VARBYTE sorts by its bytes, TIMETZ by the instant and then the offset, SUPER's numbers by value, and NULLs last")
    func comparing() {
        #expect(values.compare("0a", "0B", type: Self.varbyte) == .orderedAscending)
        #expect(values.compare("0100", "ff", type: Self.varbyte) == .orderedAscending)
        #expect(values.compare("10:00:00+02", "09:30:00+00", type: Self.timetz) == .orderedAscending)
        #expect(values.compare("10:00:00+02", "08:00:00+00", type: Self.timetz) == .orderedAscending)
        #expect(values.compare("08:00:00-00:30", "08:00:00+00", type: Self.timetz) == .orderedDescending)
        #expect(values.compare("23:59:59.5+00", "23:59:59.25+00", type: Self.timetz) == .orderedDescending)
        #expect(values.compare("noon", "10:00:00+02", type: Self.timetz) == .orderedDescending)
        #expect(values.compare("9", "10", type: Self.superType) == .orderedAscending)
        #expect(values.compare("\"b\"", "\"a\"", type: Self.superType) == .orderedDescending)
        #expect(values.compare(nil, "1", type: Self.superType) == .orderedDescending && values.compare("1", nil, type: Self.varbyte) == .orderedAscending)
        let yearsToMonths = RedshiftTypes.columnType(oid: RedshiftTypes.intervalYearToMonthOID)
        #expect(values.compare("1 year 2 mons", "11 mons", type: yearsToMonths) == .orderedDescending)
        let daysToSeconds = RedshiftTypes.columnType(oid: RedshiftTypes.intervalDayToSecondOID)
        #expect(values.compare("1 day", "23:00:00", type: daysToSeconds) == .orderedDescending)
        #expect(values.compare("2.5", "10", type: RedshiftTypes.columnType(oid: PGTypeOID.numeric)) == .orderedAscending)
    }

    // MARK: Checking

    @Test("Integers and DECIMAL take decimal digits only, in range and within their precision; DECIMAL holds no infinity")
    func numbers() {
        let smallint = RedshiftTypes.columnType(oid: PGTypeOID.int2)
        #expect(values.problem(with: "0x1F", for: smallint) == "“0x1F” isn’t a whole number.")
        #expect(values.problem(with: "1_000", for: Self.named("integer")) == "“1_000” isn’t a whole number.")
        #expect(values.problem(with: "40000", for: smallint) == "“40000” is out of range for smallint, which holds -32768 to 32767.")
        #expect(values.problem(with: " -42 ", for: Self.named("int8")) == nil)
        let money = Self.named("numeric(5,2)")
        #expect(values.problem(with: "123.456", for: money) == nil)
        #expect(values.problem(with: "1234.5", for: money) == "“1234.5” is too big for numeric(5,2), which holds up to 3 digits before the decimal point.")
        #expect(values.problem(with: "Infinity", for: money) == "DECIMAL can’t hold infinity.")
        #expect(values.problem(with: "1e3", for: Self.named("decimal")) == nil)
        #expect(values.problem(with: "lots", for: Self.named("decimal(10,0)")) == "“lots” isn’t a number.")
        #expect(values.problem(with: "1e400", for: Self.double) == "“1e400” is out of range for double precision.")
        #expect(values.problem(with: "NaN", for: Self.double) == nil)
    }

    @Test("CHAR and VARCHAR lengths count bytes in UTF-8, spaces past the end are dropped, VARCHAR and TEXT without a length hold 256 and CHAR 1, and CHAR takes single-byte characters only, in the import's words")
    func text() {
        let varchar = RedshiftTypes.columnType(oid: PGTypeOID.varchar, modifier: 7)
        #expect(values.problem(with: "abc", for: varchar) == nil)
        #expect(values.problem(with: "héé", for: varchar) == "That’s 5 bytes, but character varying(3) holds 3: Amazon Redshift counts its length in bytes.")
        #expect(values.problem(with: "abc   ", for: varchar) == nil)
        #expect(values.problem(with: "é", for: Self.named("character(4)"))
            == "Amazon Redshift’s CHAR holds single-byte characters only, and “é” isn’t one. A VARCHAR column takes it.")
        #expect(values.problem(with: "abcde", for: Self.named("char(4)")) == "That’s 5 bytes, but char(4) holds 4: Amazon Redshift counts its length in bytes.")
        #expect(values.problem(with: "ab", for: Self.named("char")) == "That’s 2 bytes, but char holds 1: Amazon Redshift counts its length in bytes.")
        #expect(values.problem(with: String(repeating: "a", count: 256), for: Self.named("bpchar")) == nil)
        #expect(values.problem(with: String(repeating: "ü", count: 300), for: RedshiftTypes.columnType(oid: PGTypeOID.varchar))
            == "That’s 600 bytes, but character varying holds 256: Amazon Redshift counts its length in bytes.")
        #expect(values.problem(with: String(repeating: "ü", count: 128), for: Self.named("text")) == nil)
        #expect(values.problem(with: String(repeating: "ü", count: 30_000), for: Self.named("varchar(max)")) == nil)
        #expect(values.problem(with: "a\u{0}b", for: varchar) == "Amazon Redshift text can’t hold the NUL character (U+0000).")
    }

    @Test("SUPER and sparse sketches are JSON, shapes are hex EWKB or WKT, VARBYTE is hex within its length, dense sketches are Base64")
    func ownTypes() {
        #expect(values.problem(with: "{\"a\": [1, 2]}", for: Self.superType) == nil)
        #expect(values.problem(with: "\"text\"", for: Self.superType) == nil && values.problem(with: "42", for: Self.superType) == nil)
        #expect(values.problem(with: "text", for: Self.superType)
            == "That isn’t JSON, which a SUPER column takes: Found an unknown word where a value should be (line 1, column 1). Text goes in double quotes.")
        #expect(values.problem(with: "POINT(1 2)", for: Self.geometry) == nil)
        #expect(values.problem(with: "SRID=4326;POINT(-122.35 47.62)", for: Self.geography) == nil)
        #expect(values.problem(with: "0101000000000000000000F03F0000000000000040", for: Self.geometry) == nil)
        #expect(values.problem(with: "00ff", for: Self.geometry) == "That hex isn’t a shape’s EWKB.")
        #expect(values.problem(with: "circle", for: Self.geometry)
            == "“circle” isn’t a shape: write it as WKT, like POINT(1 2), or with its SRID, like SRID=4326;POINT(1 2).")
        #expect(values.problem(with: "6162", for: Self.varbyte) == nil && values.problem(with: "", for: Self.varbyte) == nil)
        #expect(values.problem(with: "abc", for: Self.varbyte) == "That isn’t hex, which a VARBYTE column takes: two digits from 0 to 9 and a to f for each byte.")
        #expect(values.problem(with: "6162636465666768696a6b", for: Self.varbyte) == "That’s 11 bytes, but varbyte(10) holds 10.")
        #expect(values.problem(with: String(repeating: "00", count: 64_001), for: Self.named("varbyte"))
            == "That’s 64,001 bytes, but varbyte holds 64,000.")
        #expect(values.problem(with: "{\"logm\": 15, \"sparse\": {\"indices\": [1], \"values\": [2]}}", for: Self.sketch) == nil)
        #expect(values.problem(with: "{\"logm\": }", for: Self.sketch)?.hasPrefix("That isn’t a sketch’s JSON: ") == true)
        #expect(values.problem(with: "AQIDBA==", for: Self.sketch) == nil)
        #expect(values.problem(with: "not a sketch", for: Self.sketch)
            == "That isn’t an HLLSKETCH: a sketch is JSON, as Redshift shows a sparse one, or Base64, as it shows a dense one.")
    }

    @Test("Booleans, dates, times with their offsets and intervals are checked as PostgreSQL's code checks them")
    func common() {
        #expect(values.problem(with: "yes", for: RedshiftTypes.columnType(oid: PGTypeOID.bool)) == nil)
        #expect(values.problem(with: "maybe", for: RedshiftTypes.columnType(oid: PGTypeOID.bool)) == "“maybe” isn’t true or false.")
        #expect(values.problem(with: "10:30:00+02", for: Self.timetz) == nil)
        #expect(values.problem(with: "25:30:00+02", for: Self.timetz) != nil)
        #expect(values.problem(with: "2026-02-30", for: RedshiftTypes.columnType(oid: PGTypeOID.date)) != nil)
        #expect(values.problem(with: "1-2", for: RedshiftTypes.columnType(oid: RedshiftTypes.intervalYearToMonthOID)) == nil)
        #expect(values.problem(with: "forever", for: RedshiftTypes.columnType(oid: RedshiftTypes.intervalDayToSecondOID)) != nil)
    }

    @Test("Types are told apart by the names SQL writes, whatever their spelling: lengths, precision and quoting included")
    func kinds() {
        typealias Kind = RedshiftValueSemantics.Kind
        let cases: [(String, Kind)] = [
            ("character varying(256)", .varchar(length: 256)), ("VARCHAR(10)", .varchar(length: 10)), ("nvarchar", .varchar(length: nil)),
            ("varchar(MAX)", .varchar(length: 65535)), ("text", .varchar(length: nil)), ("char(max)", .character(length: 4096)),
            ("character(1)", .character(length: 1)), ("bpchar", .character(length: nil)), ("numeric(18,2)", .decimal(precision: 18, scale: 2)),
            ("decimal", .decimal(precision: nil, scale: nil)), ("\"super\"", .superValue), ("varbyte(64000)", .varbyte(length: 64000)),
            ("binary varying", .varbyte(length: nil)), ("pg_catalog.int4", .integer(name: "integer")), ("float", .doublePrecision),
            ("float4", .real), ("timetz", .timeWithTimeZone), ("time with time zone", .timeWithTimeZone), ("geography", .geography),
            ("hllsketch", .hllSketch), ("date", .other),
        ]
        for (name, kind) in cases {
            #expect(RedshiftValueSemantics.kind(of: Self.named(name)) == kind, "\(name)")
        }
        #expect(RedshiftValueSemantics.kind(of: Self.named("mystery", .json)) == .superValue)
    }
}
