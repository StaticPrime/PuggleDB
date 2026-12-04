import Foundation
import Testing
@testable import PuggleDBKit

/// MySQL’s values against every live server the run started.
@Suite("Live: MySQL values", .enabled(if: MySQLLive.isAvailable), .inTurns, .timeLimit(.minutes(5)))
struct LiveMySQLValuesTests {
    @Test("A row of every type reads the same through text rows, binary rows and the catalog’s types: catches a type the two protocols read differently",
          arguments: MySQLLive.Server.allCases)
    func everyType(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLValuesLiveChecks.everyType(on: server)
    }

    @Test("A row of every type written with typed parameters reads back exactly, spatial axis order included: catches a parameter type the server reads differently",
          arguments: MySQLLive.Server.allCases)
    func parameters(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLValuesLiveChecks.parameters(on: server)
    }

    @Test("Edge values read the same through text rows and binary rows, as the server writes them: catches DOUBLE, TIME or spatial text that differs between protocols",
          arguments: MySQLLive.Server.allCases)
    func edges(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLValuesLiveChecks.edges(on: server)
    }

    @Test("Text the server sends in each column’s own character set reads the same as converted text, and long values are cut whole: catches latin1 or utf16 read as UTF-8",
          arguments: MySQLLive.Server.allCases)
    func characterSetsAndCuts(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLValuesLiveChecks.characterSetsAndCuts(on: server)
    }

    @Test("What problem refuses, the server refuses, and what it allows, the server stores: catches a check that lets a value through for the server to clamp",
          arguments: MySQLLive.Server.allCases)
    func problemsMatchTheServer(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLValuesLiveChecks.problemsMatchTheServer(on: server)
    }

    @Test("The collation table and the spatial reference systems’ axis orders match the server’s own: catches a collation ID read in the wrong character set, or one a newer server added",
          arguments: MySQLLive.Server.allCases)
    func tablesMatchTheServer(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLValuesLiveChecks.tablesMatchTheServer(on: server)
    }

    @Test("A geographic system an administrator makes is read by the next session, which shows and writes its points as the server does: catches its coordinates swapped when saved",
          arguments: MySQLLive.Server.allCases)
    func serversOwnSystems(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLValuesLiveChecks.serversOwnSystems(on: server)
    }

    @Test("One SRID defined latitude first on one fresh install and longitude first on another, with a session open to each: each session shows, sends and checks its points as its own server reads them: catches one server’s points swapped by the other’s definition")
    func systemsPerServer() async throws {
        let fresh = MySQLLive.servers.filter { !$0.isAuroraLike }
        guard fresh.count >= 2 else { return }
        try await MySQLValuesLiveChecks.systemsPerServer(on: fresh[0], and: fresh[1])
    }
}

/// The live checks, run against each server in scratch databases of their own.
enum MySQLValuesLiveChecks {
    /// A column of the every-type table: its definition, the SQL that writes its value, the canonical text it reads
    /// back as, and its type’s name as a result column gives it.
    struct Column: Sendable {
        var name: String
        var definition: String
        var literal: String
        var text: String?
        var resultType: String
    }

    static let columns: [Column] = [
        Column(name: "ti", definition: "TINYINT", literal: "-128", text: "-128", resultType: "tinyint"),
        Column(name: "tiu", definition: "TINYINT UNSIGNED", literal: "255", text: "255", resultType: "tinyint unsigned"),
        Column(name: "t1", definition: "TINYINT(1)", literal: "5", text: "5", resultType: "tinyint(1)"),
        Column(name: "si", definition: "SMALLINT", literal: "-32768", text: "-32768", resultType: "smallint"),
        Column(name: "siu", definition: "SMALLINT UNSIGNED", literal: "65535", text: "65535", resultType: "smallint unsigned"),
        Column(name: "mi", definition: "MEDIUMINT", literal: "-8388608", text: "-8388608", resultType: "mediumint"),
        Column(name: "miu", definition: "MEDIUMINT UNSIGNED", literal: "16777215", text: "16777215", resultType: "mediumint unsigned"),
        Column(name: "i", definition: "INT", literal: "-2147483648", text: "-2147483648", resultType: "int"),
        Column(name: "iu", definition: "INT UNSIGNED", literal: "4294967295", text: "4294967295", resultType: "int unsigned"),
        Column(name: "iz", definition: "INT(5) ZEROFILL", literal: "42", text: "00042", resultType: "int(5) unsigned zerofill"),
        Column(name: "bi", definition: "BIGINT", literal: "-9223372036854775808", text: "-9223372036854775808", resultType: "bigint"),
        Column(name: "biu", definition: "BIGINT UNSIGNED", literal: "18446744073709551615", text: "18446744073709551615", resultType: "bigint unsigned"),
        Column(name: "d", definition: "DECIMAL(10,2)", literal: "-12345678.90", text: "-12345678.90", resultType: "decimal(10,2)"),
        Column(name: "du", definition: "DECIMAL(10,2) UNSIGNED", literal: "12345678.9", text: "12345678.90", resultType: "decimal(10,2) unsigned"),
        Column(name: "d0", definition: "DECIMAL(65,0)", literal: String(repeating: "9", count: 65), text: String(repeating: "9", count: 65),
               resultType: "decimal(65,0)"),
        Column(name: "d30", definition: "DECIMAL(65,30)", literal: "-0.000000000000000000000000000001", text: "-0.000000000000000000000000000001",
               resultType: "decimal(65,30)"),
        Column(name: "f", definition: "FLOAT", literal: "0.1", text: "0.1", resultType: "float"),
        Column(name: "f74", definition: "FLOAT(7,4)", literal: "123.4567", text: "123.4567", resultType: "float(7,4)"),
        Column(name: "db", definition: "DOUBLE", literal: "0.1e0 + 0.2e0", text: "0.30000000000000004", resultType: "double"),
        Column(name: "db102", definition: "DOUBLE(10,2)", literal: "12345678.91", text: "12345678.91", resultType: "double(10,2)"),
        Column(name: "dbe", definition: "DOUBLE", literal: "1e-16", text: "1e-16", resultType: "double"),
        Column(name: "bt1", definition: "BIT(1)", literal: "b'1'", text: "1", resultType: "bit(1)"),
        Column(name: "bt10", definition: "BIT(10)", literal: "b'1000000001'", text: "1000000001", resultType: "bit(10)"),
        Column(name: "bt64", definition: "BIT(64)", literal: "18446744073709551615", text: String(repeating: "1", count: 64), resultType: "bit(64)"),
        Column(name: "dt", definition: "DATE", literal: "'2024-02-29'", text: "2024-02-29", resultType: "date"),
        Column(name: "dz", definition: "DATE", literal: "'0000-00-00'", text: "0000-00-00", resultType: "date"),
        Column(name: "dtm", definition: "DATETIME", literal: "'2024-05-08 12:35:29'", text: "2024-05-08 12:35:29", resultType: "datetime"),
        Column(name: "dtm3", definition: "DATETIME(3)", literal: "'2024-02-29 23:59:59.123'", text: "2024-02-29 23:59:59.123", resultType: "datetime(3)"),
        Column(name: "dtm6", definition: "DATETIME(6)", literal: "'9999-12-31 23:59:59.999999'", text: "9999-12-31 23:59:59.999999",
               resultType: "datetime(6)"),
        Column(name: "ts6", definition: "TIMESTAMP(6) NULL", literal: "'2038-01-19 03:14:07.999999'", text: "2038-01-19 03:14:07.999999",
               resultType: "timestamp(6)"),
        Column(name: "tm", definition: "TIME", literal: "'-838:59:59'", text: "-838:59:59", resultType: "time"),
        Column(name: "tm6", definition: "TIME(6)", literal: "'838:59:59'", text: "838:59:59.000000", resultType: "time(6)"),
        Column(name: "tm2", definition: "TIME(2)", literal: "'-00:00:00.5'", text: "-00:00:00.50", resultType: "time(2)"),
        Column(name: "th", definition: "TIME", literal: "'100:00:00'", text: "100:00:00", resultType: "time"),
        Column(name: "y", definition: "YEAR", literal: "0", text: "0000", resultType: "year"),
        Column(name: "y2", definition: "YEAR", literal: "2155", text: "2155", resultType: "year"),
        Column(name: "c", definition: "CHAR(10)", literal: "'abc  '", text: "abc", resultType: "char(10)"),
        Column(name: "vc", definition: "VARCHAR(255)", literal: "'Ünïcödé 日本 🐶'", text: "Ünïcödé 日本 🐶", resultType: "varchar(255)"),
        Column(name: "vcl", definition: "VARCHAR(20) CHARACTER SET latin1", literal: "'Crème €'", text: "Crème €", resultType: "varchar(20)"),
        Column(name: "vc3", definition: "VARCHAR(20) CHARACTER SET utf8mb3", literal: "'naïve'", text: "naïve", resultType: "varchar(20)"),
        Column(name: "vcb", definition: "VARCHAR(20) COLLATE utf8mb4_bin", literal: "'BinCase'", text: "BinCase", resultType: "varchar(20)"),
        Column(name: "vcu", definition: "VARCHAR(20) CHARACTER SET utf16", literal: "'utf16 ✓'", text: "utf16 ✓", resultType: "varchar(20)"),
        Column(name: "bn", definition: "BINARY(4)", literal: "0x0A", text: "0x0A000000", resultType: "binary(4)"),
        Column(name: "vb", definition: "VARBINARY(20)", literal: "0x00FF10", text: "0x00FF10", resultType: "varbinary(20)"),
        Column(name: "bl", definition: "BLOB", literal: "X''", text: "0x", resultType: "blob"),
        Column(name: "tx", definition: "TEXT", literal: "'multi\\nline'", text: "multi\nline", resultType: "text"),
        Column(name: "e", definition: "ENUM('a','b','c')", literal: "'b'", text: "b", resultType: "enum"),
        Column(name: "s", definition: "SET('x','y','z')", literal: "'z,x'", text: "x,z", resultType: "set"),
        Column(name: "j", definition: "JSON", literal: #"'{"b":[1,2.5,1e20],"a":"é"}'"#, text: #"{"a": "é", "b": [1, 2.5, 1e20]}"#, resultType: "json"),
        Column(name: "g", definition: "GEOMETRY", literal: "ST_GeomFromText('POINT(1 2)')", text: "POINT(1 2)", resultType: "geometry"),
        Column(name: "g4326", definition: "GEOMETRY SRID 4326", literal: "ST_GeomFromText('POINT(10 20)', 4326)", text: "SRID=4326;POINT(10 20)",
               resultType: "geometry"),
        Column(name: "pg", definition: "POLYGON", literal: "ST_GeomFromText('POLYGON((0 0,10 0,10 10,0 10,0 0),(1 1,1 2,2 2,2 1,1 1))')",
               text: "POLYGON((0 0,10 0,10 10,0 10,0 0),(1 1,1 2,2 2,2 1,1 1))", resultType: "geometry"),
        Column(name: "gc", definition: "GEOMETRYCOLLECTION", literal: "ST_GeomFromText('GEOMETRYCOLLECTION(POINT(1 1),LINESTRING(0 0,1 1))')",
               text: "GEOMETRYCOLLECTION(POINT(1 1),LINESTRING(0 0,1 1))", resultType: "geometry"),
        Column(name: "n", definition: "INT NULL", literal: "NULL", text: nil, resultType: "int"),
    ]

    /// The table’s column list for SQL.
    static var names: String { columns.map { "`\($0.name)`" }.joined(separator: ", ") }

    /// A dedicated connection that allows zero dates and reads TIMESTAMP in UTC.
    static func connection(_ session: any MySQLSession, database: String) async throws -> any MySQLConnection {
        let connection = try await session.openConnection(database: database)
        _ = try await connection.execute("SET SESSION sql_mode = 'NO_ENGINE_SUBSTITUTION', time_zone = '+00:00'")
        return connection
    }

    /// Makes a table with every column, empty.
    static func makeTable(_ table: String, on connection: any MySQLConnection) async throws {
        let definitions = columns.map { "`\($0.name)` \($0.definition)" }.joined(separator: ", ")
        _ = try await connection.execute("CREATE TABLE `\(table)` (\(definitions))")
    }

    /// A parameter that makes a statement prepared, so its rows come back in the binary protocol.
    static let binaryProtocol = RelationalParameter(value: "1", type: MySQLValueCodec.columnType(forTypeName: "int"))

    /// Expects a row to hold the columns’ canonical texts, saying which column differs.
    static func expect(_ row: RelationalRow?, _ what: String, sourceLocation: SourceLocation = #_sourceLocation) {
        guard let row else {
            Issue.record("No row came back from the \(what).", sourceLocation: sourceLocation)
            return
        }
        for (index, column) in columns.enumerated() {
            #expect(row.indices.contains(index) && row[index] == column.text, "\(column.name) through the \(what)", sourceLocation: sourceLocation)
        }
    }

    // MARK: Checks

    static func everyType(on server: MySQLLive.Server) async throws {
        try await MySQLLive.withScratchDatabase("values_types", on: server) { session, database in
            let connection = try await connection(session, database: database)
            do {
                try await makeTable("t", on: connection)
                _ = try await connection.execute("INSERT INTO t (\(names)) VALUES (\(columns.map(\.literal).joined(separator: ", ")))")
                let text = try await connection.query("SELECT \(names) FROM t")
                expect(text.rows.first, "text protocol")
                for (index, column) in columns.enumerated() {
                    #expect(text.columns[index].type.name == column.resultType, "\(column.name)’s type")
                }
                let binary = try await connection.query("SELECT \(names) FROM t WHERE ? = 1", parameters: [binaryProtocol])
                expect(binary.rows.first, "binary protocol")
                #expect(binary.columns.map(\.type.name) == text.columns.map(\.type.name))

                // The catalog’s names read into the same categories, with the labels and spatial types the wire leaves out.
                let catalog = try await connection.query("""
                    SELECT COLUMN_NAME, COLUMN_TYPE, COLLATION_NAME FROM information_schema.COLUMNS
                    WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 't' ORDER BY ORDINAL_POSITION
                    """)
                #expect(catalog.rows.count == columns.count)
                for (index, row) in catalog.rows.enumerated() where index < columns.count {
                    let type = MySQLValueCodec.columnType(forTypeName: row[1] ?? "", collation: row[2] ?? nil)
                    let wire = text.columns[index].type
                    #expect(type.category == wire.category, "\(columns[index].name): \(row[1] ?? "")")
                    switch columns[index].name {
                    case "e": #expect(type.name == "enum('a','b','c')" && type.enumLabels == ["a", "b", "c"])
                    case "s": #expect(type.name == "set('x','y','z')")
                    case "pg": #expect(type.name == "polygon")
                    case "gc": #expect(type.name == "geomcollection" || type.name == "geometrycollection")
                    default: #expect(type.name == wire.name, "\(columns[index].name): \(row[1] ?? "") reads as \(type.name), the wire as \(wire.name)")
                    }
                }
            } catch {
                await connection.close()
                throw error
            }
            await connection.close()
        }
    }

    static func parameters(on server: MySQLLive.Server) async throws {
        try await MySQLLive.withScratchDatabase("values_parameters", on: server) { session, database in
            let connection = try await connection(session, database: database)
            do {
                try await makeTable("t", on: connection)
                let catalog = try await connection.query("""
                    SELECT COLUMN_TYPE, COLLATION_NAME FROM information_schema.COLUMNS
                    WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 't' ORDER BY ORDINAL_POSITION
                    """)
                let types = catalog.rows.map { MySQLValueCodec.columnType(forTypeName: $0[0] ?? "", collation: $0[1] ?? nil) }
                #expect(types.count == columns.count)
                let parameters = columns.enumerated().map { index, column in
                    RelationalParameter(value: column.text, type: index < types.count ? types[index] : nil)
                }
                let marks = columns.map { _ in "?" }.joined(separator: ", ")
                _ = try await connection.execute("INSERT INTO t (\(names)) VALUES (\(marks))", parameters: parameters)
                expect(try await connection.query("SELECT \(names) FROM t").rows.first, "text protocol after typed parameters")
                expect(try await connection.query("SELECT \(names) FROM t WHERE ? = 1", parameters: [binaryProtocol]).rows.first,
                       "binary protocol after typed parameters")

                // The spatial value went in MySQL’s storage order: latitude 10, longitude 20.
                let axes = try await connection.query("SELECT ST_Latitude(g4326), ST_Longitude(g4326), ST_AsText(g4326) FROM t")
                #expect(axes.rows.first == ["10", "20", "POINT(10 20)"])

                // Untyped parameters go as strings the server converts.
                let untyped = try await connection.query("SELECT ? + 1, CONCAT(?, '')", parameters: [RelationalParameter(value: "41"),
                                                                                                    RelationalParameter(value: "日本")])
                #expect(untyped.rows.first == ["42", "日本"])
            } catch {
                await connection.close()
                throw error
            }
            await connection.close()
        }
    }

    /// Expressions and the canonical text of what the server sends for each.
    static let edgeValues: [(String, String?)] = [
        ("18446744073709551615", "18446744073709551615"), ("-9223372036854775808", "-9223372036854775808"), ("CAST(1.5 AS DECIMAL(5,2))", "1.50"),
        ("-0.05", "-0.05"), ("CAST(1 AS DECIMAL(65,30))", "1." + String(repeating: "0", count: 30)), ("0.1e0 + 0.2e0", "0.30000000000000004"),
        ("1e20", "1e20"), ("1e15", "1e15"), ("1e14", "100000000000000"), ("123456789012345678e0", "1.2345678901234568e17"),
        ("1234567890123456.7e0", "1234567890123456.8"), ("1e-5", "0.00001"), ("1e-15", "0.000000000000001"), ("1e-16", "1e-16"),
        ("1.2345678901234568e-10", "0.00000000012345678901234568"), ("1.7976931348623157e308", "1.7976931348623157e308"),
        ("-1.7976931348623157e308", "-1.7976931348623157e308"), ("4.9e-324", "5e-324"), ("-0e0", "-0"), ("1/3e0", "0.3333333333333333"),
        ("SQRT(2)", "1.4142135623730951"), ("CAST(0.1 AS FLOAT)", "0.1"), ("CAST(-2.5 AS FLOAT)", "-2.5"), ("b'101'", "0x05"), ("X''", "0x"),
        ("CAST('abc' AS BINARY)", "0x616263"), ("CAST('2024-05-08' AS DATETIME(3))", "2024-05-08 00:00:00.000"), ("CAST('-838:59:59' AS TIME)", "-838:59:59"),
        ("CAST('838:59:59.999999' AS TIME(6))", "838:59:59.000000"), ("TIME('100:00:00')", "100:00:00"), ("CAST('-00:00:01' AS TIME)", "-00:00:01"),
        ("CAST('2024-02-29' AS DATE)", "2024-02-29"), ("'Ünïcödé 日本 🐶'", "Ünïcödé 日本 🐶"), ("CONVERT('Crème €' USING latin1)", "Crème €"),
        (#"CAST('{"b":1,"a":2}' AS JSON)"#, #"{"a": 2, "b": 1}"#), ("JSON_OBJECT('k', 0.1e0 + 0.2e0)", #"{"k": 0.30000000000000004}"#),
        ("ST_GeomFromText('POINT(1 2)')", "POINT(1 2)"), ("ST_GeomFromText('POINT(10 20)', 4326)", "SRID=4326;POINT(10 20)"),
        ("ST_GeomFromText('POINT(10 20)', 3857)", "SRID=3857;POINT(10 20)"), ("ST_GeomFromText('MULTIPOINT(1 1, 2 2)')", "MULTIPOINT((1 1),(2 2))"),
        ("ST_GeomFromText('GEOMETRYCOLLECTION EMPTY')", "GEOMETRYCOLLECTION EMPTY"),
        ("ST_GeomFromText('MULTIPOLYGON(((0 0,1 0,1 1,0 0)),((2 2,3 2,3 3,2 2)))')", "MULTIPOLYGON(((0 0,1 0,1 1,0 0)),((2 2,3 2,3 3,2 2)))"),
        ("POINT(0.1e0 + 0.2e0, 1/3e0)", "POINT(0.30000000000000004 0.3333333333333333)"), ("POINT(1e20, -0e0)", "POINT(1e20 -0)"), ("NULL", nil),
    ]

    static func edges(on server: MySQLLive.Server) async throws {
        try await MySQLLive.withScratchDatabase("values_edges", on: server) { session, database in
            for (expression, expected) in edgeValues {
                let text = try await session.query("SELECT \(expression) AS v", in: database)
                #expect(text.rows.first?.first == expected, "\(expression) through the text protocol")
                let binary = try await session.query("SELECT \(expression) AS v FROM DUAL WHERE ? = 1", parameters: [binaryProtocol], in: database)
                #expect(binary.rows.first?.first == expected, "\(expression) through the binary protocol")
            }
        }
    }

    static func characterSetsAndCuts(on server: MySQLLive.Server) async throws {
        try await MySQLLive.withScratchDatabase("values_charsets", on: server) { session, database in
            let connection = try await connection(session, database: database)
            do {
                _ = try await connection.execute("""
                    CREATE TABLE t (l VARCHAR(20) CHARACTER SET latin1, m3 VARCHAR(20) CHARACTER SET utf8mb3, u16 VARCHAR(20) CHARACTER SET utf16,
                    a VARCHAR(20) CHARACTER SET ascii, c CHAR(5) CHARACTER SET latin1, tt TINYTEXT CHARACTER SET latin1, k VARCHAR(20) CHARACTER SET cp1251,
                    sj VARCHAR(20) CHARACTER SET sjis, u VARCHAR(20))
                    """)
                _ = try await connection.execute("INSERT INTO t VALUES ('Crème €', 'naïve', 'utf16 ✓', 'plain', 'é', 'tïny', 'Привет', '日本', 'Ünïcödé')")
                let expected: RelationalRow = ["Crème €", "naïve", "utf16 ✓", "plain", "é", "tïny", "Привет", "日本", "Ünïcödé"]
                #expect(try await connection.query("SELECT * FROM t").rows.first == expected)
                _ = try await connection.execute("SET character_set_results = NULL")
                let raw = try await connection.query("SELECT * FROM t")
                #expect(raw.rows.first == expected, "each column read in its own character set")
                #expect(raw.columns.map(\.type.name) == ["varchar(20)", "varchar(20)", "varchar(20)", "varchar(20)", "char(5)", "tinytext", "varchar(20)",
                                                         "varchar(20)", "varchar(20)"])
                #expect(try await connection.query("SELECT * FROM t WHERE ? = 1", parameters: [binaryProtocol]).rows.first == expected)
            } catch {
                await connection.close()
                throw error
            }
            await connection.close()

            // Long values are cut at the limit, whole characters and whole bytes, in both protocols.
            let options = RelationalExecuteOptions(maxValueLength: 3)
            for parameters in [[], [binaryProtocol]] {
                let sql = parameters.isEmpty ? "SELECT 'Ünïcödé' AS a, X'00FF10AA' AS b, 'ab' AS c" : "SELECT 'Ünïcödé' AS a, X'00FF10AA' AS b, 'ab' AS c FROM DUAL WHERE ? = 1"
                let result = try #require(try await session.execute(sql, parameters: parameters, in: database, options: options).last)
                #expect(result.rows.first == ["Ünï", "0x00FF10", "ab"])
                #expect(result.truncatedCells == [RelationalCellIndex(row: 0, column: 0), RelationalCellIndex(row: 0, column: 1)])
            }
        }
    }

    /// Values a column can’t hold and ones it can, by column, and what the server makes of the first: nil when it
    /// refuses it, else the value MySQL 8 clamps it to without a word (a binary TIME past 838:59:59, even in strict mode;
    /// MySQL 9 refuses it).
    static let fits: [(column: String, definition: String, refused: String, stored: String, clampedTo: String?)] = [
        ("ti", "TINYINT", "300", "-128", nil), ("v5", "VARCHAR(5)", "abcdef", "abcde", nil), ("e", "ENUM('a','b')", "q", "B", nil),
        ("d52", "DECIMAL(5,2)", "1234.5", "999.99", nil), ("tm", "TIME", "839:00:00", "-838:59:59", "838:59:59"),
        ("l", "VARCHAR(5) CHARACTER SET latin1", "日本", "Crème", nil), ("b4", "BIT(4)", "11111", "1111", nil), ("y", "YEAR", "1800", "1901", nil),
        ("ts", "TIMESTAMP NULL", "1960-01-01 00:00:00", "2001-02-03 04:05:06", nil), ("s", "SET('x','y')", "x,w", "y,x", nil), ("u", "INT UNSIGNED", "-1", "0", nil),
        ("b2", "BINARY(2)", "0x010203", "0x0102", nil),
    ]

    static func problemsMatchTheServer(on server: MySQLLive.Server) async throws {
        try await MySQLLive.withScratchDatabase("values_fits", on: server) { session, database in
            let definitions = fits.map { "`\($0.column)` \($0.definition)" }.joined(separator: ", ")
            _ = try await session.execute("CREATE TABLE t (\(definitions))", in: database)
            let catalog = try await session.query("""
                SELECT COLUMN_TYPE, COLLATION_NAME FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 't'
                ORDER BY ORDINAL_POSITION
                """, in: database)
            let semantics = MySQLValueSemantics(server: nil)
            for (index, fit) in fits.enumerated() {
                let type = MySQLValueCodec.columnType(forTypeName: catalog.rows[index][0] ?? "", collation: catalog.rows[index][1] ?? nil)
                #expect(semantics.problem(with: fit.refused, for: type) != nil, "\(fit.definition) refuses \(fit.refused)")
                #expect(semantics.problem(with: fit.stored, for: type) == nil, "\(fit.definition) takes \(fit.stored)")
                // The server, in its default strict mode, refuses it, or changes it without a word.
                let sql = "INSERT INTO t (`\(fit.column)`) VALUES (?)"
                do {
                    _ = try await session.execute(sql, parameters: [RelationalParameter(value: fit.refused, type: type)], in: database)
                    if let clamped = fit.clampedTo {
                        let found = try await session.query("SELECT COUNT(*) FROM t WHERE `\(fit.column)` = ?",
                                                            parameters: [RelationalParameter(value: clamped, type: type)], in: database)
                        #expect(found.rows.first?.first == "1", "\(fit.definition) clamped \(fit.refused) to \(clamped)")
                    } else {
                        Issue.record("\(fit.definition) stored \(fit.refused)")
                    }
                } catch {
                    // MySQL 9 refuses what 8.0 and 8.4 clamp; both mean the check is right to refuse it first.
                    #expect(fit.clampedTo == nil || session.server.isAtLeast(9, 0),
                            "\(fit.definition) refused \(fit.refused), which \(session.server.serverDescription) used to clamp to \(fit.clampedTo ?? "")")
                }
                _ = try await session.execute(sql, parameters: [RelationalParameter(value: fit.stored, type: type)], in: database)
            }
        }
    }

    static func tablesMatchTheServer(on server: MySQLLive.Server) async throws {
        let session = try await MySQLLive.session(for: server)
        do {
            let collations = try await session.query("""
                SELECT c.ID, c.COLLATION_NAME, c.CHARACTER_SET_NAME, s.MAXLEN, c.IS_DEFAULT, c.PAD_ATTRIBUTE FROM information_schema.COLLATIONS c
                JOIN information_schema.CHARACTER_SETS s ON s.CHARACTER_SET_NAME = c.CHARACTER_SET_NAME ORDER BY c.ID
                """, in: "")
            #expect(collations.rows.count >= 286)
            for row in collations.rows {
                guard let id = row[0].flatMap({ UInt16($0) }) else { continue }
                let known = MySQLCharacterSet.with(id: id)
                #expect(known?.collation == row[1] && known?.name == row[2] && known?.maxBytesPerCharacter == row[3].flatMap { Int($0) }
                    && known?.isDefault == (row[4] == "Yes") && known?.padsWithSpaces == (row[5] == "PAD SPACE"), "collation \(id)")
            }
            let systems = try await session.query("SELECT SRS_ID, DEFINITION FROM INFORMATION_SCHEMA.ST_SPATIAL_REFERENCE_SYSTEMS", in: "")
            for row in systems.rows {
                guard let id = row[0].flatMap({ UInt32($0) }), let definition = row[1] ?? nil else { continue }
                let isGeographic = definition.hasPrefix("GEOGCS")
                let firstAxis = definition.range(of: "AXIS[").flatMap { definition[$0.upperBound...].split(separator: "]").first }
                let latitudeFirst = isGeographic && (firstAxis?.hasSuffix("NORTH") == true || firstAxis?.hasSuffix("SOUTH") == true)
                #expect(session.server.spatialSystems.isLatitudeFirst(id) == latitudeFirst, "SRID \(id)")
                #expect(session.server.spatialSystems.isGeographic(id) == isGeographic, "SRID \(id)")
            }
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }

    /// A latitude-first geographic system made under an unlikely SRID, read by a session that starts after it: its points
    /// show and go in as the server reads them. The system is dropped again, also when a check fails.
    static func serversOwnSystems(on server: MySQLLive.Server) async throws {
        let srid = UInt32.random(in: 4_100_000..<4_200_000)
        let name = "puggledb_t_axes_\(srid)"
        let definition = "GEOGCS[\"\(name)\",DATUM[\"World Geodetic System 1984\",SPHEROID[\"WGS 84\",6378137,298.257223563]],PRIMEM[\"Greenwich\",0],"
            + "UNIT[\"degree\",0.017453292519943278],AXIS[\"Lat\",NORTH],AXIS[\"Lon\",EAST]]"
        let admin = try await MySQLLive.session(for: server)
        do {
            #expect(!admin.server.spatialSystems.isGeographic(srid), "\(server): known before it was made")
            do {
                _ = try await admin.execute("CREATE SPATIAL REFERENCE SYSTEM \(srid) NAME '\(name)' DEFINITION '\(definition)'", in: "")
            } catch let error as RelationalStatementError where error.serverMessage.number == 3631 {
                // The servers set up like Aurora: their admin, without SUPER, may not make one (3631).
                await admin.disconnect()
                return
            }
            do {
                try await MySQLLive.withScratchDatabase("srs_axes", on: server) { session, database in
                    let systems = session.server.spatialSystems
                    #expect(systems.isLatitudeFirst(srid) && systems.isGeographic(srid), "\(server)")
                    _ = try await session.execute("CREATE TABLE places (id INT PRIMARY KEY, place GEOMETRY SRID \(srid))", in: database)
                    _ = try await session.execute("INSERT INTO places VALUES (1, ST_GeomFromText('POINT(10 20)', \(srid)))", in: database)
                    // PuggleDB’s own bytes for a point go in as the server reads its text.
                    let bytes = try MySQLSpatial.bytes(of: "SRID=\(srid);POINT(30 40)", systems: systems).map { String(format: "%02X", $0) }.joined()
                    _ = try await session.execute("INSERT INTO places VALUES (2, UNHEX('\(bytes)'))", in: database)
                    let read = try await session.query("SELECT place, ST_AsText(place), ST_Latitude(place) FROM places ORDER BY id", in: database)
                    #expect(read.rows == [["SRID=\(srid);POINT(10 20)", "POINT(10 20)", "10"], ["SRID=\(srid);POINT(30 40)", "POINT(30 40)", "30"]], "\(server)")
                }
            } catch {
                _ = try? await admin.execute("DROP SPATIAL REFERENCE SYSTEM \(srid)", in: "")
                throw error
            }
            _ = try await admin.execute("DROP SPATIAL REFERENCE SYSTEM \(srid)", in: "")
        } catch {
            await admin.disconnect()
            throw error
        }
        await admin.disconnect()
    }

    /// One unlikely SRID made on two servers, latitude first on the first and longitude first on the second, and a session
    /// open to each at once: each shows, sends and checks its points as its own server reads them. The systems are dropped
    /// again, also when a check fails.
    static func systemsPerServer(on first: MySQLLive.Server, and second: MySQLLive.Server) async throws {
        let srid = UInt32.random(in: 4_100_000..<4_200_000)
        let name = "puggledb_t_axes_\(srid)"
        func definition(_ axes: String) -> String {
            "GEOGCS[\"\(name)\",DATUM[\"World Geodetic System 1984\",SPHEROID[\"WGS 84\",6378137,298.257223563]],PRIMEM[\"Greenwich\",0],"
                + "UNIT[\"degree\",0.017453292519943278],\(axes)]"
        }
        var made: [any MySQLSession] = []
        var failure: (any Error)?
        do {
            for (server, axes) in [(first, "AXIS[\"Lat\",NORTH],AXIS[\"Lon\",EAST]"), (second, "AXIS[\"Lon\",EAST],AXIS[\"Lat\",NORTH]")] {
                let admin = try await MySQLLive.session(for: server)
                do {
                    _ = try await admin.execute("CREATE SPATIAL REFERENCE SYSTEM \(srid) NAME '\(name)' DEFINITION '\(definition(axes))'", in: "")
                } catch {
                    await admin.disconnect()
                    throw error
                }
                made.append(admin)
            }
            try await MySQLLive.withScratchDatabase("srs_first", on: first) { one, oneDatabase in
                try await MySQLLive.withScratchDatabase("srs_second", on: second) { other, otherDatabase in
                    let geometry = MySQLValueCodec.columnType(forTypeName: "geometry")
                    // POINT(10 20) is latitude 10 on the first server and latitude 20 on the second.
                    for (session, database, latitude) in [(one, oneDatabase, "10"), (other, otherDatabase, "20")] {
                        _ = try await session.execute("CREATE TABLE places (id INT PRIMARY KEY, place GEOMETRY SRID \(srid))", in: database)
                        _ = try await session.execute("INSERT INTO places VALUES (1, ST_GeomFromText('POINT(10 20)', \(srid)))", in: database)
                        let sent = RelationalParameter(value: "SRID=\(srid);POINT(10 20)", type: geometry)
                        _ = try await session.execute("INSERT INTO places VALUES (2, ?)", parameters: [sent], in: database)
                        let read = try await session.query("SELECT place, ST_AsText(place), ST_Latitude(place) FROM places ORDER BY id", in: database)
                        let row: [String?] = ["SRID=\(srid);POINT(10 20)", "POINT(10 20)", latitude]
                        #expect(read.rows == [row, row], "\(session.server.serverDescription)")
                    }
                    #expect(one.dialect.values.problem(with: "SRID=\(srid);POINT(100 20)", for: geometry) != nil, "\(first)")
                    #expect(other.dialect.values.problem(with: "SRID=\(srid);POINT(100 20)", for: geometry) == nil, "\(second)")
                }
            }
        } catch {
            failure = error
        }
        for admin in made {
            do {
                _ = try await admin.execute("DROP SPATIAL REFERENCE SYSTEM \(srid)", in: "")
            } catch {
                Issue.record("\(admin.server.serverDescription) kept SRID \(srid): \(error)")
            }
            await admin.disconnect()
        }
        if let failure { throw failure }
    }
}
