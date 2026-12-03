import Foundation
import Testing
@testable import PuggleDBKit

/// SQL Server’s type names both ways, their categories, the native IDs that keep a TDS type whole, the types values are
/// sent as, and the TYPE_INFO bytes that declare them.
@Suite("SQL Server type names", .timeLimit(.minutes(1)))
struct SQLServerTypeNameTests {
    private typealias V = SQLServerValueVectors
    private static let latin = SQLServerValueVectors.collation("0904D00034")

    @Test("TDS types name themselves as T-SQL writes them, fixed and nullable forms alike: catches an INTN of 8 named int",
          arguments: [(TDSTypeInfo.bigint, "bigint"), (TDSTypeInfo(type: .int1), "tinyint"), (.bit, "bit"), (.real, "real"), (TDSTypeInfo(type: .float8), "float"),
                      (.smallmoney, "smallmoney"), (TDSTypeInfo(type: .money), "money"), (.smalldatetime, "smalldatetime"), (.decimal(10, 2), "decimal(10,2)"),
                      (.numeric(38, 38), "numeric(38,38)"), (.uniqueidentifier, "uniqueidentifier"), (.time(0), "time(0)"), (.datetime2(3), "datetime2(3)"),
                      (.datetimeOffset(7), "datetimeoffset(7)"), (.char(10), "char(10)"), (.varchar(nil), "varchar(max)"), (.nchar(5), "nchar(5)"),
                      (.nvarchar(50), "nvarchar(50)"), (.nvarchar(nil), "nvarchar(max)"), (.binary(16), "binary(16)"), (.varbinary(nil), "varbinary(max)"),
                      (.rowversion, "rowversion"), (.text, "text"), (.ntext, "ntext"), (.image, "image"), (.xml, "xml"), (.json, "json"),
                      (.sqlVariant, "sql_variant"), (.geography, "geography"), (.hierarchyid, "hierarchyid"), (.vector(3), "vector(3)"),
                      (.vector(5, float16: true), "vector(5, float16)")])
    func names(_ type: TDSTypeInfo, _ name: String) {
        #expect(type.sqlTypeName == name)
    }

    @Test("Typed XML and user CLR types name their schema: catches a user type shown as varbinary")
    func qualifiedNames() {
        var typed = TDSTypeInfo.xml
        typed.xmlSchema = .init(database: "shop", owningSchema: "dbo", collection: "Orders")
        #expect(typed.sqlTypeName == "xml(dbo.Orders)")
        let user = TDSTypeInfo(type: .udt, udt: .init(database: "shop", schema: "dbo", typeName: "Point3D", assemblyQualifiedName: "Shop.Point3D, Shop"))
        #expect(user.sqlTypeName == "dbo.Point3D" && user.category == .binary)
    }

    @Test("A user’s CLR type and a schema collection are written as T-SQL reads them back, in brackets when they need them: catches a type’s name that runs as SQL after CAST(… AS")
    func craftedNames() {
        for name in ["x) ; DROP TABLE prod --", "Point 3D", "a.b", "order"] + SQLServerJoinedMarks.texts(with: "]") {
            let bracketed = SQLServerJoinedMarks.written(name, open: "[", close: "]")
            let user = TDSTypeInfo(type: .udt, udt: .init(database: "shop", schema: "dbo", typeName: name, assemblyQualifiedName: "Shop.X, Shop"))
            let literal = SyntaxTesting.dialect.typedLiteral("a", type: user.columnType)
            #expect(SQLServerJoinedMarks.scalars(user.sqlTypeName) == SQLServerJoinedMarks.scalars("dbo." + bracketed))
            #expect(SQLServerJoinedMarks.scalars(literal) == SQLServerJoinedMarks.scalars("CAST(N'a' AS dbo." + bracketed + ")"))
            let table = TDSTypeInfo(type: .tvp, udt: .init(schema: name, typeName: name))
            #expect(SQLServerJoinedMarks.scalars(table.sqlTypeName) == SQLServerJoinedMarks.scalars(bracketed + "." + bracketed))
            var typed = TDSTypeInfo.xml
            typed.xmlSchema = .init(database: "shop", owningSchema: name, collection: name)
            #expect(SQLServerJoinedMarks.scalars(typed.sqlTypeName) == SQLServerJoinedMarks.scalars("xml(" + bracketed + "." + bracketed + ")"))
        }
    }

    @Test("T-SQL type names read back as TDS types, with synonyms, brackets, defaults and max: catches varchar read as varchar(30)",
          arguments: [("int", TDSTypeInfo.int), ("INTEGER", .int), ("[nvarchar](40)", .nvarchar(40)), ("NVARCHAR(MAX)", .nvarchar(nil)), ("varchar", .varchar(1)),
                      ("character varying(20)", .varchar(20)), ("national character varying(9)", .nvarchar(9)), ("decimal", .decimal(18, 0)),
                      ("dec(10)", .decimal(10, 0)), ("numeric(38, 38)", .numeric(38, 38)), ("float(24)", .real), ("float(25)", .float),
                      ("double precision", .float), ("datetime2", .datetime2(7)), ("time(0)", .time(0)), ("sysname", .nvarchar(128)),
                      ("timestamp", .rowversion), ("rowversion", .rowversion), ("binary varying(8000)", .varbinary(8000)), ("vector(3, float16)", .vector(3, float16: true)),
                      ("vector(1998)", .vector(1998)), ("sys.geography", .geography), ("HierarchyID", .hierarchyid), ("sql_variant", .sqlVariant)])
    func parsing(_ name: String, _ type: TDSTypeInfo) {
        #expect(TDSTypeInfo(sqlTypeName: name) == type, "\(name)")
    }

    @Test("Names that aren’t SQL Server’s types, or have arguments out of range, read as nothing: catches varchar(8001) accepted",
          arguments: ["varchar(8001)", "nvarchar(4001)", "decimal(39,0)", "decimal(5,6)", "time(8)", "char(max)", "vector(1999)", "vector(3, float64)", "dbo.Phone",
                      "Phone", "", "int(", "table"])
    func badNames(_ name: String) {
        #expect(TDSTypeInfo(sqlTypeName: name) == nil, "\(name)")
    }

    @Test("A name keeps the collation it’s read with, and typed XML its schema collection: catches a varchar column’s code page lost")
    func parsingDetails() {
        #expect(TDSTypeInfo(sqlTypeName: "varchar(10)", collation: Self.latin)?.collation == Self.latin)
        #expect(TDSTypeInfo(sqlTypeName: "xml(CONTENT dbo.Orders)")?.xmlSchema?.collection == "Orders")
        #expect(TDSTypeInfo(sqlTypeName: "XML([dbo].[Orders])")?.sqlTypeName == "xml(dbo.Orders)")
        #expect(TDSTypeInfo(sqlTypeName: "Vector(3, Float16)") == .vector(3, float16: true))
    }

    @Test("Each type has the category its values behave as: catches datetimeoffset sorted as a plain timestamp")
    func categories() {
        let expected: [(TDSTypeInfo, RelationalValueCategory)] = [
            (.int, .integer), (TDSTypeInfo(type: .int8), .integer), (.bit, .boolean), (.float, .floatingPoint), (.decimal(5, 2), .decimal), (.money, .money),
            (.date, .date), (.time(7), .time), (.datetime, .timestamp), (.datetime2(7), .timestamp), (.datetimeOffset(7), .timestampWithTimeZone),
            (.uniqueidentifier, .uuid), (.nvarchar(5), .text), (.text, .text), (.varbinary(5), .binary), (.rowversion, .binary), (.image, .binary),
            (.xml, .xml), (.json, .json), (.vector(3), .vector), (.geometry, .spatial), (.geography, .spatial), (.hierarchyid, .hierarchy),
            (.sqlVariant, .other),
        ]
        for (type, category) in expected { #expect(type.category == category, "\(type.sqlTypeName)") }
    }

    @Test("A native ID keeps everything TDS said about a type, odd characters in names included, and only reads its own: catches a collation lost between grid and edit")
    func nativeIDs() {
        var typed = TDSTypeInfo.xml
        typed.xmlSchema = .init(database: "shop.db", owningSchema: "dbo", collection: "a;b=c%d")
        let types: [TDSTypeInfo] = [
            .nvarchar(50, collation: Self.latin), .varchar(nil, collation: Self.latin), .decimal(38, 4), .datetimeOffset(3), .rowversion, typed, .vector(3, float16: true),
            TDSTypeInfo(type: .udt, length: 0xFFFF, udt: .init(database: "shop", schema: "sys", typeName: "geography",
                                                               assemblyQualifiedName: "Microsoft.SqlServer.Types.SqlGeography, Microsoft.SqlServer.Types, Version=16.0.0.0"),
                        isPLP: true),
            TDSTypeInfo(type: .int4),
        ]
        for type in types {
            #expect(TDSTypeInfo(nativeID: type.nativeID) == type, "\(type.nativeID)")
        }
        #expect(TDSTypeInfo.nvarchar(50, collation: Self.latin).nativeID == "tds:E7;l=100;c=0904D00034")
        #expect(TDSTypeInfo(nativeID: "23") == nil && TDSTypeInfo(nativeID: "") == nil && TDSTypeInfo(nativeID: "tds:ZZ") == nil)
        let column = TDSTypeInfo.decimal(10, 2).columnType
        #expect(column.name == "decimal(10,2)" && column.category == .decimal && TDSTypeInfo(columnType: column) == .decimal(10, 2))
        #expect(TDSTypeInfo(columnType: RelationalColumnType(name: "nvarchar(20)", category: .text)) == .nvarchar(20))
        #expect(TDSTypeInfo(columnType: RelationalColumnType(name: "Phone", category: .text)) == nil)
    }

    @Test("The catalog’s numbers write type names the way T-SQL does: catches nvarchar(100) for a 50-character column")
    func catalogNames() {
        #expect(TDSTypeInfo.sqlTypeName(systemType: "nvarchar", maxLength: 100, precision: 0, scale: 0) == "nvarchar(50)")
        #expect(TDSTypeInfo.sqlTypeName(systemType: "nvarchar", maxLength: -1, precision: 0, scale: 0) == "nvarchar(max)")
        #expect(TDSTypeInfo.sqlTypeName(systemType: "varbinary", maxLength: 16, precision: 0, scale: 0) == "varbinary(16)")
        #expect(TDSTypeInfo.sqlTypeName(systemType: "decimal", maxLength: 9, precision: 10, scale: 2) == "decimal(10,2)")
        #expect(TDSTypeInfo.sqlTypeName(systemType: "datetime2", maxLength: 8, precision: 27, scale: 7) == "datetime2(7)")
        #expect(TDSTypeInfo.sqlTypeName(systemType: "float", maxLength: 4, precision: 24, scale: 0) == "real")
        #expect(TDSTypeInfo.sqlTypeName(systemType: "timestamp", maxLength: 8, precision: 0, scale: 0) == "rowversion")
        #expect(TDSTypeInfo.sqlTypeName(systemType: "int", maxLength: 4, precision: 10, scale: 0) == "int")
        #expect(SQLServerValueCodec.columnType(forTypeName: "datetime2(3)") == TDSTypeInfo.datetime2(3).columnType)
        #expect(SQLServerValueCodec.columnType(forTypeName: "Phone") == RelationalColumnType(name: "Phone", category: .other))
    }

    // MARK: Sending

    @Test("Values are sent as the nullable forms, current types and text the server converts, as TYPE_INFO declares them: catches a fixed int sent where INTN is needed")
    func sendableTypes() {
        let parameter: [(TDSTypeInfo, TDSTypeInfo)] = [
            (TDSTypeInfo(type: .int4), .int), (TDSTypeInfo(type: .bit), .bit), (TDSTypeInfo(type: .datetime), .datetime), (TDSTypeInfo(type: .money4), .smallmoney),
            (.text, .varchar(nil)), (.ntext, .nvarchar(nil)), (.image, .varbinary(nil)), (.xml, .nvarchar(nil)), (.json, .nvarchar(nil)),
            (.vector(3), .nvarchar(nil)), (.sqlVariant, .nvarchar(4_000)), (.geometry, .nvarchar(nil)), (.hierarchyid, .nvarchar(4_000)),
            (.rowversion, .binary(8)), (.varchar(10, collation: Self.latin), .varchar(10, collation: Self.latin)),
            (TDSTypeInfo(type: .udt, udt: .init(schema: "dbo", typeName: "Point3D")), .varbinary(nil)),
        ]
        for (type, sent) in parameter { #expect(type.sendable(for: .parameter) == sent, "\(type.sqlTypeName)") }
        #expect(TDSTypeInfo.hierarchyid.sendable(for: .bulkLoad) == .varbinary(892))
        #expect(TDSTypeInfo.xml.sendable(for: .bulkLoad) == .nvarchar(nil))
    }

    @Test("TYPE_INFO bytes declare each type as TDS lays it out, a character type with its collation or the database’s: catches nvarchar(50) declared 50 bytes long")
    func typeInfoBytes() {
        let expected: [(TDSTypeInfo, String)] = [
            (.int, "2604"), (.bit, "6801"), (.float, "6D08"), (.money, "6E08"), (.datetime, "6F08"), (.decimal(10, 2), "6A090A02"), (.uniqueidentifier, "2410"),
            (.date, "28"), (.datetime2(7), "2A07"), (.time(3), "2903"), (.datetimeOffset(0), "2B00"), (.nvarchar(50, collation: Self.latin), "E764000904D00034"),
            (.nvarchar(nil, collation: Self.latin), "E7FFFF0904D00034"), (.varchar(8_000, collation: Self.latin), "A7401F0904D00034"), (.varbinary(nil), "A5FFFF"),
            (.binary(8), "AD0800"), (.xml, "F100"), (.json, "F4"), (.vector(3), "F5140000"), (.sqlVariant, "62491F0000"),
            (.hierarchyid, "F00003730079007300" + "0B" + V.hex(TDSText.utf16Bytes("hierarchyid"))), (TDSTypeInfo(type: .int4), "38"),
        ]
        for (type, hex) in expected { #expect(V.hex(type.typeInfoBytes()) == hex, "\(type.sqlTypeName)") }
        #expect(V.hex(TDSTypeInfo.nvarchar(10).typeInfoBytes(defaultCollation: Self.latin)) == "E714000904D00034")
        #expect(V.hex(TDSTypeInfo.nvarchar(10).typeInfoBytes()) == "E714000000000000")
    }

    @Test("A parameter whose column type isn’t known is sent by its category, sized by its value: catches every decimal sent with scale 0")
    func parameterTypes() {
        #expect(SQLServerValueCodec.parameterType(for: "abc", category: .text) == .nvarchar(4_000))
        #expect(SQLServerValueCodec.parameterType(for: String(repeating: "x", count: 4_001), category: .text) == .nvarchar(nil))
        #expect(SQLServerValueCodec.parameterType(for: nil, category: .other) == .nvarchar(4_000))
        #expect(SQLServerValueCodec.parameterType(for: "1.250", category: .decimal) == .decimal(38, 3))
        #expect(SQLServerValueCodec.parameterType(for: "1e3", category: .decimal) == .decimal(38, 0))
        #expect(SQLServerValueCodec.parameterType(for: "1.25e-3", category: .decimal) == .decimal(38, 5))
        #expect(SQLServerValueCodec.parameterType(for: String(repeating: "9", count: 30) + ".1234567890", category: .decimal) == .decimal(38, 8))
        #expect(SQLServerValueCodec.parameterType(for: "42", category: .integer) == .bigint)
        #expect(SQLServerValueCodec.parameterType(for: "99999999999999999999", category: .integer) == .decimal(38, 0))
        #expect(SQLServerValueCodec.parameterType(for: "0x01", category: .binary) == .varbinary(8_000))
        #expect(SQLServerValueCodec.parameterType(for: "2024-05-08", category: .timestamp) == .datetime2(7))
        #expect(SQLServerValueCodec.parameterType(for: "1", category: .boolean) == .bit)
        #expect(SQLServerValueCodec.parameterType(for: "x", columnType: TDSTypeInfo.char(3).columnType) == .char(3))
        #expect(SQLServerValueCodec.parameterType(for: "x", columnType: RelationalColumnType(name: "varchar(9)", category: .text)) == .varchar(9))
        #expect(SQLServerValueCodec.parameterType(for: "x", columnType: RelationalColumnType(name: "Phone", category: .text)) == .nvarchar(4_000))
    }

    @Test("A native ID keeps the names in it apart whatever joins their dots and semicolons, and reads back as the type: catches a schema’s name read as part of a type’s")
    func joinedNativeIDs() throws {
        for mark in [".", ";", "=", "%"] {
            for name in SQLServerJoinedMarks.texts(with: mark) {
                let udt = TDSTypeInfo(type: .udt, udt: .init(database: name, schema: name, typeName: name, assemblyQualifiedName: name))
                let read = try #require(TDSTypeInfo(nativeID: udt.nativeID), "\(SQLServerJoinedMarks.scalars(name) ?? [])")
                #expect(([read.udt?.database, read.udt?.schema, read.udt?.typeName, read.udt?.assemblyQualifiedName].map { SQLServerJoinedMarks.scalars($0) })
                    == Array(repeating: SQLServerJoinedMarks.scalars(name), count: 4), "\(SQLServerJoinedMarks.scalars(name) ?? [])")
                var xml = TDSTypeInfo.xml
                xml.xmlSchema = .init(database: name, owningSchema: name, collection: name)
                let readXML = try #require(TDSTypeInfo(nativeID: xml.nativeID), "\(SQLServerJoinedMarks.scalars(name) ?? [])")
                #expect(([readXML.xmlSchema?.database, readXML.xmlSchema?.owningSchema, readXML.xmlSchema?.collection].map { SQLServerJoinedMarks.scalars($0) })
                    == Array(repeating: SQLServerJoinedMarks.scalars(name), count: 3), "\(SQLServerJoinedMarks.scalars(name) ?? [])")
            }
        }
    }
}
