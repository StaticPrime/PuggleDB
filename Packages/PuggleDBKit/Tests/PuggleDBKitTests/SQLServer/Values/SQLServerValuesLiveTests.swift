import Foundation
import Testing
@testable import PuggleDBKit

/// SQL Server’s values against real servers: every type’s edge values as the server sends them, parameters sent in each
/// type and read back, and rows written and read through a table in each type, all in scratch databases of their own.
@Suite("Live: SQL Server values", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerValuesLiveTests {
    /// What the server sends for a T-SQL expression, as canonical text.
    private func value(_ expression: String, _ session: any SQLServerSession, _ database: String) async throws -> String? {
        let result = try await session.query("SELECT \(expression) AS v", in: database)
        return result.rows.first?.first ?? nil
    }

    /// Expressions and the canonical text of what the server sends for each.
    private static let edges: [(String, String?)] = [
        ("CAST(255 AS tinyint)", "255"), ("CAST(-32768 AS smallint)", "-32768"), ("CAST(-2147483648 AS int)", "-2147483648"),
        ("CAST(-9223372036854775808 AS bigint)", "-9223372036854775808"), ("CAST(9223372036854775807 AS bigint)", "9223372036854775807"),
        ("CAST(1 AS bit)", "1"), ("CAST(NULL AS int)", nil), ("CAST(0.1 AS real)", "0.1"), ("CAST(1e20 AS float)", "1E+20"), ("CAST(1e-7 AS float)", "1E-07"),
        ("CAST(99999999999999999999999999999999999999 AS decimal(38,0))", "99999999999999999999999999999999999999"),
        ("CAST(0.99999999999999999999999999999999999999 AS decimal(38,38))", "0.99999999999999999999999999999999999999"),
        ("CAST(1.5 AS decimal(5,2))", "1.50"), ("CAST(-0.05 AS decimal(5,2))", "-0.05"), ("CAST(-922337203685477.5808 AS money)", "-922337203685477.5808"),
        ("CAST(922337203685477.5807 AS money)", "922337203685477.5807"), ("CAST(-214748.3648 AS smallmoney)", "-214748.3648"), ("CAST(12.34 AS money)", "12.3400"),
        ("CAST('0001-01-01' AS date)", "0001-01-01"), ("CAST('9999-12-31' AS date)", "9999-12-31"), ("CAST('23:59:59.9999999' AS time(7))", "23:59:59.9999999"),
        ("CAST('12:34:56' AS time(0))", "12:34:56"), ("CAST('9999-12-31 23:59:59.9999999' AS datetime2(7))", "9999-12-31 23:59:59.9999999"),
        ("CAST('0001-01-01' AS datetime2(0))", "0001-01-01 00:00:00"), ("CAST('2024-05-08 12:35:29.1234567 +12:15' AS datetimeoffset(7))", "2024-05-08 12:35:29.1234567 +12:15"),
        ("CAST('2024-05-08 00:00:00 -14:00' AS datetimeoffset(0))", "2024-05-08 00:00:00 -14:00"), ("CAST('1753-01-01' AS datetime)", "1753-01-01 00:00:00.000"),
        ("CAST('9999-12-31 23:59:59.997' AS datetime)", "9999-12-31 23:59:59.997"), ("CAST('2024-12-31 23:59:59.999' AS datetime)", "2025-01-01 00:00:00.000"),
        ("CAST('2024-05-08 12:00:00.005' AS datetime)", "2024-05-08 12:00:00.007"), ("CAST('2079-06-06 23:59' AS smalldatetime)", "2079-06-06 23:59:00"),
        ("CAST('01020304-0506-0708-090A-0B0C0D0E0F10' AS uniqueidentifier)", "01020304-0506-0708-090A-0B0C0D0E0F10"), ("CAST(0x AS varbinary(10))", "0x"),
        ("CAST(0x000AFF AS varbinary(10))", "0x000AFF"), ("CAST(0x0A AS binary(3))", "0x0A0000"), ("N'Ünïcödé 日本 🐶'", "Ünïcödé 日本 🐶"),
        ("NCHAR(0xD800)", "\u{FFFD}"), ("CAST('abc' AS char(5))", "abc  "), ("CAST(N'日本語' COLLATE Japanese_CI_AS AS varchar(20))", "日本語"),
        ("CAST(N'中文简体' COLLATE Chinese_PRC_CI_AS AS varchar(20))", "中文简体"), ("CAST(N'한국어' COLLATE Korean_Wansung_CI_AS AS varchar(20))", "한국어"),
        ("CAST(N'中文繁體' COLLATE Chinese_Taiwan_Stroke_CI_AS AS varchar(20))", "中文繁體"), ("CAST(N'ภาษาไทย' COLLATE Thai_CI_AS AS varchar(20))", "ภาษาไทย"),
        ("CAST(N'Русский' COLLATE Cyrillic_General_CI_AS AS varchar(20))", "Русский"), ("CAST(N'العربية' COLLATE Arabic_CI_AS AS varchar(20))", "العربية"),
        ("CAST(N'Ünïcödé' COLLATE Latin1_General_100_CI_AS_SC_UTF8 AS varchar(20))", "Ünïcödé"), ("CAST('abc' AS text)", "abc"), ("CAST(N'日本' AS ntext)", "日本"),
        ("CAST(0x0102 AS image)", "0x0102"), ("CAST('<a b=\"1\">é</a>' AS xml)", "<a b=\"1\">é</a>"), ("CAST(42 AS sql_variant)", "42"),
        ("CAST(N'abc' AS sql_variant)", "abc"), ("CAST(CAST(1.5 AS decimal(5,2)) AS sql_variant)", "1.50"),
        ("CAST(CAST('2024-05-08 12:35:29.123' AS datetime) AS sql_variant)", "2024-05-08 12:35:29.123"),
        ("geography::STGeomFromText('POINT (-122.349 47.651)', 4326)", "POINT (-122.349 47.651)"),
        ("geometry::STGeomFromText('POINT (-122.349 47.651)', 3857)", "SRID=3857;POINT (-122.349 47.651)"),
        ("geometry::STGeomFromText('POLYGON ((0 0, 3 0, 3 3, 0 3, 0 0), (1 1, 1 2, 2 2, 2 1, 1 1))', 0)", "POLYGON ((0 0, 3 0, 3 3, 0 3, 0 0), (1 1, 1 2, 2 2, 2 1, 1 1))"),
        ("geometry::STGeomFromText('COMPOUNDCURVE ((0 0, 1 0), CIRCULARSTRING (1 0, 2 1, 3 0), (3 0, 4 0))', 0)",
         "COMPOUNDCURVE ((0 0, 1 0), CIRCULARSTRING (1 0, 2 1, 3 0), (3 0, 4 0))"),
        ("geography::STGeomFromText('FULLGLOBE', 4326)", "FULLGLOBE"), ("CAST('/1/-2.18/' AS hierarchyid)", "/1/-2.18/"), ("hierarchyid::GetRoot()", "/"),
    ]

    @Test("Every type’s edge values read as the server sends them, in every code page, CLR types included: catches a type the client and codec read differently")
    func edgeValues() async throws {
        try await SQLServerLive.withScratchDatabase("values edges") { session, database in
            for (expression, expected) in Self.edges {
                let actual = try await value(expression, session, database)
                #expect(actual == expected, "\(expression)")
            }
        }
    }

    @Test("A varchar byte the code page leaves out reads as the server reads it: catches cp1252’s holes lost")
    func codePageHoles() async throws {
        try await SQLServerLive.withScratchDatabase("values holes") { session, database in
            _ = try await session.execute("CREATE TABLE dbo.t (v varchar(4) COLLATE Latin1_General_CI_AS, a varchar(4) COLLATE Arabic_CI_AS)", in: database)
            _ = try await session.execute("INSERT dbo.t VALUES (CAST(0x81 AS varbinary(4)), CAST(0x8A AS varbinary(4)))", in: database)
            let result = try await session.query("SELECT v, a, CAST(v AS nvarchar(4)), CAST(a AS nvarchar(4)) FROM dbo.t", in: database)
            let row = try #require(result.rows.first)
            #expect(row[0] == "\u{81}" && row[1] == "\u{0679}" && row[0] == row[2] && row[1] == row[3])
        }
    }

    @Test("Parameters sent in each type read back as SQL Server rounds and stores them: catches 23:59:59.999 sent as the same day, or 1.235 as 1.23")
    func parameters() async throws {
        let cases: [(String, TDSTypeInfo, String)] = [
            ("1.235", .decimal(5, 2), "1.24"), ("-1.235", .decimal(5, 2), "-1.24"), ("$1,234.56", .money, "1234.5600"), ("TRUE", .bit, "1"), ("0", .bit, "0"),
            ("2024-12-31 23:59:59.999", .datetime, "2025-01-01 00:00:00.000"), ("2024-05-08 12:35:29.998", .smalldatetime, "2024-05-08 12:35:00"),
            ("2024-05-08T12:35:29.12345678", .datetime2(7), "2024-05-08 12:35:29.1234568"), ("2024-05-08 12:35:29.1234567 +12:15", .datetimeOffset(7),
                                                                                         "2024-05-08 12:35:29.1234567 +12:15"),
            ("12:34:56.789", .time(3), "12:34:56.789"), ("0001-01-01", .date, "0001-01-01"),
            ("6f9619ff-8b86-d011-b42d-00c04fc964ff", .uniqueidentifier, "6F9619FF-8B86-D011-B42D-00C04FC964FF"), ("0x0A1B", .varbinary(10), "0x0A1B"),
            ("Ünïcödé 日本 🐶", .nvarchar(50), "Ünïcödé 日本 🐶"), ("1E+20", .float, "1E+20"), ("0.1", .real, "0.1"), ("-9223372036854775808", .bigint, "-9223372036854775808"),
            ("Crème brûlée €", .varchar(50, collation: SQLServerValueVectors.collation("0904D00000")), "Crème brûlée €"),
            ("日本語ｶﾀｶﾅ①", .varchar(50, collation: SQLServerValueVectors.collation("1104D00000")), "日本語ｶﾀｶﾅ①"), ("/1/-2.18/", .hierarchyid, "/1/-2.18/"),
        ]
        try await SQLServerLive.withScratchDatabase("values parameters") { session, database in
            for (text, type, expected) in cases {
                let cast = type.category == .hierarchy ? "CAST(@p AS hierarchyid)" : "@p"
                let result = try await session.query("SELECT \(cast) AS v", parameters: [RelationalParameter(name: "@p", value: text, type: type.columnType)], in: database)
                #expect(result.rows.first?.first == expected, "\(type.sqlTypeName) \(text)")
            }
        }
    }

    @Test("Rows written with parameters in every column type read back exactly, NULLs included: catches a value that changes on its way through a table")
    func tableRoundTrip() async throws {
        try await SQLServerLive.withScratchDatabase("values table") { session, database in
            _ = try await session.execute("""
                CREATE TABLE dbo.t (
                    i int NOT NULL PRIMARY KEY, b bit, ti tinyint, bi bigint, r real, f float, d decimal(38,10), m money, sm smallmoney,
                    dt date, t time(7), dt2 datetime2(3), dto datetimeoffset(7), dtm datetime, sdt smalldatetime, g uniqueidentifier,
                    vb varbinary(max), bn binary(4), nv nvarchar(max), vc varchar(50) COLLATE Japanese_CI_AS, x xml, h hierarchyid, geo geography, gm geometry,
                    rv rowversion)
                """, in: database)
            let row: [(String, String?)] = [
                ("i", "1"), ("b", "1"), ("ti", "255"), ("bi", "9223372036854775807"), ("r", "3.4028235E+38"), ("f", "2.2250738585072014E-308"),
                ("d", "1234567890123456789012345678.0123456789"), ("m", "-0.0001"), ("sm", "214748.3647"), ("dt", "2024-02-29"), ("t", "00:00:00.0000001"),
                ("dt2", "2024-05-08 12:35:29.123"), ("dto", "2024-05-08 00:00:00.0000000 +14:00"), ("dtm", "1753-01-01 00:00:00.003"), ("sdt", "1900-01-01 00:00:00"),
                ("g", "01020304-0506-0708-090A-0B0C0D0E0F10"), ("vb", "0x"), ("bn", "0xDEADBEEF"), ("nv", "multi\nline 🐶"), ("vc", "日本語"),
                ("x", "<a><b>1</b></a>"), ("h", "/1/2.5/"), ("geo", "POLYGON ((-122.358 47.653, -122.348 47.649, -122.348 47.658, -122.358 47.658, -122.358 47.653))"),
                ("gm", nil),
            ]
            let details = try await session.query("SELECT TOP (0) * FROM dbo.t", in: database)
            let types = Dictionary(uniqueKeysWithValues: details.columns.map { ($0.name, $0.type) })
            let names = row.map(\.0)
            let parameters = row.enumerated().map { index, cell in RelationalParameter(name: "@p\(index)", value: cell.1, type: types[cell.0]) }
            _ = try await session.execute("INSERT dbo.t (\(names.joined(separator: ", "))) VALUES (\(names.indices.map { "@p\($0)" }.joined(separator: ", ")))",
                                          parameters: parameters, in: database)
            let result = try await session.query("SELECT \(names.joined(separator: ", ")), rv FROM dbo.t", in: database)
            let back = try #require(result.rows.first)
            for (index, cell) in row.enumerated() { #expect(back[index] == cell.1, "\(cell.0)") }
            let rowVersion = try #require(back.last ?? nil)
            #expect(rowVersion.hasPrefix("0x") && rowVersion.count == 18 && result.columns.last?.type.name == "rowversion")
            #expect(result.columns.first(where: { $0.name == "d" })?.type.name == "decimal(38,10)" && result.columns.first(where: { $0.name == "vc" })?.type.name == "varchar(50)")
        }
    }

    @Test("json and vector read as their text on SQL Server 2025: catches a vector shown as hex")
    func jsonAndVector() async throws {
        guard SQLServerLive.is2025Available else { return }
        try await SQLServerLive.withScratchDatabase("values 2025", on: .sql2025) { session, database in
            let json = try await value("CAST('{\"a\":[1,2.50]}' AS json)", session, database)
            #expect(json?.replacingOccurrences(of: " ", with: "") == "{\"a\":[1,2.50]}")
            let vector = try await value("CAST('[1, 2.5, -3]' AS vector(3))", session, database)
            #expect(vector == "[1,2.5,-3]")
            let parameter = RelationalParameter(name: "@p", value: "[0.1, 2]", type: TDSTypeInfo.vector(2).columnType)
            let result = try await session.query("SELECT CAST(@p AS vector(2)) AS v", parameters: [parameter], in: database)
            #expect(result.rows.first?.first == "[0.1,2]")
        }
    }
}
