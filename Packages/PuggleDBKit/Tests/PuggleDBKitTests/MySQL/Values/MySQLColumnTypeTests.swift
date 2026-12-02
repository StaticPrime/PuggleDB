import Foundation
import Testing
@testable import PuggleDBKit

/// Result columns’ and catalog type names’ shared column types: names as MySQL writes them, categories and `nativeID`.
/// The column definitions are what MySQL 8.0.46 and 8.4.13 sent for a table with every type and for common expressions.
@Suite("MySQL column types", .timeLimit(.minutes(1)))
struct MySQLColumnTypeTests {
    private typealias V = MySQLValueVectors

    /// A wire type, collation, length, decimals and flags, and the name and category they make.
    static let wire: [(MySQLFieldType, UInt16, UInt32, UInt8, MySQLColumnFlags, String, RelationalValueCategory)] = [
        (.tiny, 63, 4, 0, [.number], "tinyint", .integer), (.tiny, 63, 3, 0, [.unsigned, .number], "tinyint unsigned", .integer),
        (.tiny, 63, 1, 0, [.number], "tinyint(1)", .integer), (.short, 63, 6, 0, [.number], "smallint", .integer),
        (.short, 63, 5, 0, [.unsigned, .number], "smallint unsigned", .integer), (.int24, 63, 9, 0, [.number], "mediumint", .integer),
        (.int24, 63, 8, 0, [.unsigned, .number], "mediumint unsigned", .integer), (.long, 63, 11, 0, [.number], "int", .integer),
        (.long, 63, 10, 0, [.unsigned, .number], "int unsigned", .integer), (.long, 63, 5, 0, [.unsigned, .zerofill, .number], "int(5) unsigned zerofill", .integer),
        (.longLong, 63, 20, 0, [.number], "bigint", .integer), (.longLong, 63, 20, 0, [.unsigned, .number], "bigint unsigned", .integer),
        (.newDecimal, 63, 12, 2, [.number], "decimal(10,2)", .decimal), (.newDecimal, 63, 11, 2, [.unsigned, .number], "decimal(10,2) unsigned", .decimal),
        (.newDecimal, 63, 66, 0, [.number], "decimal(65,0)", .decimal), (.newDecimal, 63, 67, 30, [.number], "decimal(65,30)", .decimal),
        (.newDecimal, 63, 2, 0, [.number], "decimal(1,0)", .decimal), (.float, 63, 12, 31, [.number], "float", .floatingPoint),
        (.float, 63, 7, 4, [.number], "float(7,4)", .floatingPoint), (.double, 63, 22, 31, [.number], "double", .floatingPoint),
        (.double, 63, 10, 2, [.number], "double(10,2)", .floatingPoint), (.float, 63, 12, 31, [.unsigned, .number], "float unsigned", .floatingPoint),
        (.bit, 63, 1, 0, [.unsigned], "bit(1)", .bitString), (.bit, 63, 64, 0, [.unsigned], "bit(64)", .bitString),
        (.date, 63, 10, 0, [.binary], "date", .date), (.dateTime, 63, 19, 0, [.binary], "datetime", .timestamp),
        (.dateTime, 63, 23, 3, [.binary], "datetime(3)", .timestamp), (.timestamp, 63, 26, 6, [.binary], "timestamp(6)", .timestamp),
        (.time, 63, 10, 0, [.binary], "time", .time), (.time, 63, 13, 2, [.binary], "time(2)", .time),
        (.year, 63, 4, 0, [.unsigned, .zerofill, .number], "year", .integer), (.string, 255, 40, 0, [], "char(10)", .text),
        (.varString, 255, 1020, 0, [], "varchar(255)", .text), (.varString, 255, 80, 0, [.binary], "varchar(20)", .text),
        (.string, 63, 4, 0, [.binary], "binary(4)", .binary), (.varString, 63, 20, 0, [.binary], "varbinary(20)", .binary),
        (.blob, 255, 1020, 0, [.blob], "tinytext", .text), (.blob, 255, 262_140, 0, [.blob], "text", .text),
        (.blob, 255, 67_108_860, 0, [.blob], "mediumtext", .text), (.blob, 255, 4_294_967_295, 0, [.blob], "longtext", .text),
        (.blob, 63, 255, 0, [.blob, .binary], "tinyblob", .binary), (.blob, 63, 65_535, 0, [.blob, .binary], "blob", .binary),
        (.blob, 63, 16_777_215, 0, [.blob, .binary], "mediumblob", .binary), (.blob, 63, 4_294_967_295, 0, [.blob, .binary], "longblob", .binary),
        (.string, 255, 4, 0, [.enumeration], "enum", .enumeration), (.string, 255, 20, 0, [.set], "set", .other),
        (.json, 63, 4_294_967_295, 0, [.blob, .binary], "json", .json), (.geometry, 63, 4_294_967_295, 0, [.blob, .binary], "geometry", .spatial),
        // Expressions.
        (.varString, 255, 12, 31, [.notNull], "varchar(3)", .text), (.longLong, 63, 2, 0, [.notNull, .binary, .number], "bigint", .integer),
        (.newDecimal, 63, 4, 1, [.notNull, .binary, .number], "decimal(2,1)", .decimal), (.null, 63, 0, 0, [.binary, .number], "null", .other),
        (.json, 255, 4_294_967_292, 31, [.binary], "json", .json), (.varString, 63, 1, 0, [.notNull, .binary], "varbinary(1)", .binary),
        (.newDecimal, 63, 24, 0, [.binary, .number], "decimal(23,0)", .decimal), (.newDecimal, 63, 7, 4, [.binary, .number], "decimal(5,4)", .decimal),
        (.double, 63, 3, 31, [.notNull, .binary, .number], "double", .floatingPoint), (.float, 63, 23, 31, [.notNull, .binary, .number], "float", .floatingPoint),
        (.longLong, 63, 1, 0, [.notNull, .binary, .number], "bigint", .integer), (.longBlob, 255, 16_384, 31, [], "longtext", .text),
        (.year, 63, 4, 0, [.unsigned, .binary, .number], "year", .integer),
        // With character_set_results NULL: each column in its own character set.
        (.varString, 8, 20, 0, [], "varchar(20)", .text), (.varString, 33, 60, 0, [], "varchar(20)", .text), (.varString, 11, 20, 0, [], "varchar(20)", .text),
        (.varString, 54, 80, 0, [], "varchar(20)", .text), (.string, 8, 5, 0, [], "char(5)", .text), (.blob, 8, 255, 0, [.blob], "tinytext", .text),
        (.blob, 255, 65_535, 0, [.blob], "text", .text), (.varString, 46, 80, 0, [.binary], "varchar(20)", .text), (.vector, 63, 12, 0, [.binary], "vector(3)", .vector),
    ]

    @Test("Result columns are named as MySQL writes their types, with the right category: catches utf8mb4 TEXT (262140 bytes) named mediumtext or VARCHAR without its length",
          arguments: wire)
    func wireTypes(_ type: MySQLFieldType, _ collation: UInt16, _ length: UInt32, _ decimals: UInt8, _ flags: MySQLColumnFlags, _ name: String,
                   _ category: RelationalValueCategory) {
        let columnType = MySQLValueCodec.columnType(for: V.column(type, collation: collation, length: length, decimals: decimals, flags: flags))
        #expect(columnType.name == name)
        #expect(columnType.category == category)
        #expect(columnType.nativeID == "mysql:\(type.rawValue),\(flags.rawValue),\(collation),\(length),\(decimals)")
        #expect(columnType.enumLabels == nil)
    }

    /// Catalog names (`COLUMN_TYPE`), and the name and category each reads as.
    static let catalog: [(String, String, RelationalValueCategory)] = [
        ("int unsigned", "int unsigned", .integer), ("int(11)", "int", .integer), ("int(5) unsigned zerofill", "int(5) unsigned zerofill", .integer),
        ("tinyint(1)", "tinyint(1)", .integer), ("tinyint(4)", "tinyint", .integer), ("bigint(20) unsigned", "bigint unsigned", .integer),
        ("BIGINT UNSIGNED", "bigint unsigned", .integer), ("decimal(10,2)", "decimal(10,2)", .decimal), ("numeric(10,2)", "decimal(10,2)", .decimal),
        ("decimal", "decimal(10,0)", .decimal), ("dec(5)", "decimal(5,0)", .decimal), ("decimal(10,2) unsigned zerofill", "decimal(10,2) unsigned zerofill", .decimal),
        ("float", "float", .floatingPoint), ("float(7,4)", "float(7,4)", .floatingPoint), ("float(30)", "double", .floatingPoint),
        ("float(24)", "float", .floatingPoint), ("double precision", "double", .floatingPoint), ("real", "double", .floatingPoint),
        ("double(10,2) unsigned", "double(10,2) unsigned", .floatingPoint), ("bit", "bit(1)", .bitString), ("bit(8)", "bit(8)", .bitString),
        ("date", "date", .date), ("datetime(6)", "datetime(6)", .timestamp), ("datetime(0)", "datetime", .timestamp), ("timestamp", "timestamp", .timestamp),
        ("time(3)", "time(3)", .time), ("year(4)", "year", .integer), ("char(10)", "char(10)", .text), ("char", "char(1)", .text),
        ("varchar(255)", "varchar(255)", .text), ("character varying(10)", "varchar(10)", .text), ("nvarchar(10)", "varchar(10)", .text),
        ("national varchar(10)", "varchar(10)", .text), ("national character(3)", "char(3)", .text), ("binary(16)", "binary(16)", .binary),
        ("varbinary(20)", "varbinary(20)", .binary), ("text", "text", .text), ("text(100)", "tinytext", .text), ("text(1000)", "text", .text),
        ("long varchar", "mediumtext", .text), ("longtext", "longtext", .text), ("blob(70000)", "mediumblob", .binary), ("long varbinary", "mediumblob", .binary),
        ("json", "json", .json), ("point", "point", .spatial), ("geomcollection", "geomcollection", .spatial), ("geometry", "geometry", .spatial),
        ("boolean", "tinyint(1)", .integer), ("bool", "tinyint(1)", .integer), ("serial", "bigint unsigned", .integer), ("set('x','y')", "set('x','y')", .other),
        ("vector(3)", "vector(3)", .vector), ("integer", "int", .integer), ("middleint", "mediumint", .integer), ("uuid", "uuid", .other),
        ("timestamp with time zone", "timestamp with time zone", .other), ("varchar(20) character set latin1 collate latin1_bin", "varchar(20)", .text),
    ]

    @Test("Catalog type names read as MySQL writes them, synonyms included, unknown names kept: catches numeric(10,2) or int(11) named differently from a result column’s type",
          arguments: catalog)
    func catalogTypes(_ text: String, _ name: String, _ category: RelationalValueCategory) {
        let type = V.type(text)
        #expect(type.name == name)
        #expect(type.category == category)
    }

    @Test("ENUM and SET labels read from their quoted list, quotes and escapes undone and written back the same way: catches it''s read as two labels")
    func labels() {
        let type = V.type(#"enum('a','it''s','back\\slash','line\nbreak', 'spaced')"#)
        #expect(type.category == .enumeration)
        #expect(type.enumLabels == ["a", "it's", "back\\slash", "line\nbreak", "spaced"])
        #expect(type.name == #"enum('a','it''s','back\\slash','line\nbreak','spaced')"#)
        #expect(MySQLTypeInfo(columnType: type).labels == type.enumLabels)
        let set = V.type("SET('x','Y')")
        #expect(set.enumLabels == nil)
        #expect(MySQLTypeInfo(columnType: set).labels == ["x", "Y"])
        #expect(V.type("enum('')").enumLabels == [""])
    }

    @Test("A catalog type names its collation in nativeID, from the collation given or the one its name says: catches a latin1 column checked as utf8mb4")
    func collations() {
        #expect(MySQLTypeInfo(columnType: V.type("varchar(20)", collation: "latin1_swedish_ci")).collationID == 8)
        #expect(MySQLTypeInfo(columnType: V.type("varchar(20) character set latin1")).collationID == 8)
        #expect(MySQLTypeInfo(columnType: V.type("varchar(20) charset utf8mb3")).collationID == 33)
        #expect(MySQLTypeInfo(columnType: V.type("nchar(5)")).collationID == 33)
        #expect(MySQLTypeInfo(columnType: V.type("varchar(20) collate utf8mb4_bin")).hasBinaryCollation)
        #expect(MySQLTypeInfo(columnType: V.type("char(10) binary")).hasBinaryCollation)
        #expect(MySQLTypeInfo(columnType: V.type("text")).collationID == MySQLCharacterSet.utf8mb4DefaultID)
        #expect(MySQLTypeInfo(columnType: V.type("int")).collationID == MySQLCharacterSet.binaryID)
        #expect(V.type("varchar(20)", collation: "latin1_swedish_ci").nativeID == "mysql:253,0,8,20,0")
        #expect(V.type("varchar(255)").nativeID == "mysql:253,0,255,1020,0")
        #expect(V.type("decimal(10,2)").nativeID == "mysql:246,32768,63,12,2")
    }

    /// Catalog names and the result column definitions of the same types.
    static let sameTypes: [(String, MySQLFieldType, UInt32, UInt8, MySQLColumnFlags)] = [("tinyint(1)", MySQLFieldType.tiny, UInt32(1), UInt8(0), MySQLColumnFlags([.number])),
                      ("int unsigned", .long, 10, 0, [.unsigned, .number]), ("decimal(10,2)", .newDecimal, 12, 2, [.number]),
                      ("datetime(6)", .dateTime, 26, 6, [.binary]), ("time(2)", .time, 13, 2, [.binary]), ("float(7,4)", .float, 7, 4, [.number]),
                      ("double", .double, 22, 31, [.number]), ("bit(10)", .bit, 10, 0, [.unsigned]), ("year", .year, 4, 0, [.unsigned, .zerofill, .number])]

    @Test("A catalog type and the result column of the same type describe the same type: catches the two paths disagreeing about lengths or flags",
          arguments: sameTypes)
    func pathsAgree(_ name: String, _ type: MySQLFieldType, _ length: UInt32, _ decimals: UInt8, _ flags: MySQLColumnFlags) {
        let catalog = V.type(name)
        let wire = MySQLValueCodec.columnType(for: V.column(type, length: length, decimals: decimals, flags: flags))
        #expect(catalog == wire)
    }

    @Test("A type another kind named is read by its category, and its name kept: catches PostgreSQL’s timestamptz or SQL Server’s datetime2 read as text")
    func otherKinds() {
        let tz = MySQLTypeInfo(columnType: RelationalColumnType(name: "timestamp with time zone", category: .timestampWithTimeZone))
        #expect(tz.kind == .datetime)
        #expect(MySQLTypeInfo(columnType: RelationalColumnType(name: "datetime2(7)", category: .timestamp)).kind == .datetime)
        #expect(MySQLTypeInfo(columnType: RelationalColumnType(name: "bytea", category: .binary)).kind == .longblob)
        #expect(MySQLTypeInfo(columnType: RelationalColumnType(name: "boolean", category: .boolean)).kind == .boolean)
        #expect(MySQLTypeInfo(columnType: RelationalColumnType(name: "money", category: .money)).kind == .decimal)
        #expect(MySQLTypeInfo(columnType: RelationalColumnType(name: "hierarchyid", category: .hierarchy)).kind == .unknown("hierarchyid"))
        #expect(MySQLValueCodec.columnType(forTypeName: "  my_domain  ") == RelationalColumnType(name: "my_domain", category: .other))
    }
}
