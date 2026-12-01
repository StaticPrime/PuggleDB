import Foundation
import Testing
@testable import PuggleDBKit

/// The catalog’s own text: type names and categories from the catalog’s pieces, quoting, LIKE patterns, and module
/// headers (parameter defaults and the name’s place).
@Suite("SQL Server catalog text", .timeLimit(.minutes(1)))
struct SQLServerCatalogTextTests {
    // MARK: Types

    @Test("Type names follow sys.columns: nchar and nvarchar halve the byte length, -1 is max, decimals take precision and scale: catches nvarchar(80) shown for nvarchar(40)")
    func typeNames() {
        #expect(SQLServerCatalogTypes.name("nvarchar", maxLength: 80, precision: 0, scale: 0) == "nvarchar(40)")
        #expect(SQLServerCatalogTypes.name("nchar", maxLength: 2, precision: 0, scale: 0) == "nchar(1)")
        #expect(SQLServerCatalogTypes.name("varchar", maxLength: -1, precision: 0, scale: 0) == "varchar(max)")
        #expect(SQLServerCatalogTypes.name("nvarchar", maxLength: -1, precision: 0, scale: 0) == "nvarchar(max)")
        #expect(SQLServerCatalogTypes.name("varbinary", maxLength: 16, precision: 0, scale: 0) == "varbinary(16)")
        #expect(SQLServerCatalogTypes.name("decimal", maxLength: 9, precision: 10, scale: 2) == "decimal(10,2)")
        #expect(SQLServerCatalogTypes.name("numeric", maxLength: 17, precision: 38, scale: 0) == "numeric(38,0)")
        #expect(SQLServerCatalogTypes.name("datetime2", maxLength: 8, precision: 27, scale: 7) == "datetime2(7)")
        #expect(SQLServerCatalogTypes.name("time", maxLength: 5, precision: 16, scale: 3) == "time(3)")
        #expect(SQLServerCatalogTypes.name("float", maxLength: 8, precision: 53, scale: 0) == "float")
        #expect(SQLServerCatalogTypes.name("float", maxLength: 4, precision: 24, scale: 0) == "float(24)")
        #expect(SQLServerCatalogTypes.name("int", maxLength: 4, precision: 10, scale: 0) == "int")
        #expect(SQLServerCatalogTypes.name("timestamp", maxLength: 8, precision: 0, scale: 0) == "rowversion")
    }

    @Test("A vector’s dimensions come from the catalog when it has them, else from its length; float16 says so: catches vector(3) shown as vector")
    func vectorNames() {
        #expect(SQLServerCatalogTypes.name("vector", maxLength: 20, precision: 0, scale: 0, vectorDimensions: 3) == "vector(3)")
        #expect(SQLServerCatalogTypes.name("vector", maxLength: 20, precision: 0, scale: 0) == "vector(3)")
        #expect(SQLServerCatalogTypes.name("vector", maxLength: 14, precision: 0, scale: 0, vectorDimensions: 3, vectorBaseType: "float16") == "vector(3, float16)")
        #expect(SQLServerCatalogTypes.name("vector", maxLength: 20, precision: 0, scale: 0, vectorDimensions: 3, vectorBaseType: "float32") == "vector(3)")
    }

    @Test("A vector column reads as vector though SQL Server 2025 keeps it on varbinary’s system type, by its dimensions or its type’s name: catches vector(3) shown as varbinary(20)")
    func vectorColumns() {
        let column = SQLServerCatalogRow(["type_name": "vector", "system_type_name": "varbinary", "type_is_user_defined": "0", "max_length": "20",
                                          "vector_dimensions": "3", "vector_base_type": "float32"])
        #expect(SQLServerCatalogTypes.columnType(column) == (RelationalColumnType(name: "vector(3)", category: .vector), nil))
        let parameter = SQLServerCatalogRow(["type_name": "vector", "system_type_name": "varbinary", "type_is_user_defined": "0", "max_length": "20"])
        #expect(SQLServerCatalogTypes.columnType(parameter) == (RelationalColumnType(name: "vector(3)", category: .vector), nil))
        let bytes = SQLServerCatalogRow(["type_name": "varbinary", "system_type_name": "varbinary", "type_is_user_defined": "0", "max_length": "20"])
        #expect(SQLServerCatalogTypes.columnType(bytes) == (RelationalColumnType(name: "varbinary(20)", category: .binary), nil))
    }

    @Test("Every base type falls in the category its values behave like", arguments: [
        ("bit", RelationalValueCategory.boolean), ("tinyint", .integer), ("bigint", .integer), ("decimal", .decimal), ("numeric", .decimal),
        ("real", .floatingPoint), ("float", .floatingPoint), ("money", .money), ("smallmoney", .money), ("nvarchar", .text), ("sysname", .text),
        ("ntext", .text), ("varbinary", .binary), ("timestamp", .binary), ("uniqueidentifier", .uuid), ("date", .date), ("time", .time),
        ("datetime", .timestamp), ("datetime2", .timestamp), ("smalldatetime", .timestamp), ("datetimeoffset", .timestampWithTimeZone), ("xml", .xml),
        ("json", .json), ("vector", .vector), ("geography", .spatial), ("geometry", .spatial), ("hierarchyid", .hierarchy), ("sql_variant", .other),
    ])
    func categories(_ type: String, _ category: RelationalValueCategory) {
        #expect(SQLServerCatalogTypes.category(type) == category)
        #expect(SQLServerCatalogTypes.category(type.uppercased()) == category)
    }

    @Test("An alias type is described by its base type, as result sets describe it, with the alias kept apart: catches a Phone column typed as text named Phone")
    func aliasTypes() {
        let alias = SQLServerCatalogRow(["type_name": "Phone", "system_type_name": "nvarchar", "type_is_user_defined": "1", "type_schema": "dbo",
                                         "max_length": "40", "precision": "0", "scale": "0"])
        let (type, userType) = SQLServerCatalogTypes.columnType(alias)
        #expect(type == RelationalColumnType(name: "nvarchar(20)", category: .text) && userType == "dbo.Phone")
        let sysname = SQLServerCatalogRow(["type_name": "sysname", "system_type_name": "nvarchar", "type_is_user_defined": "0", "max_length": "256"])
        #expect(SQLServerCatalogTypes.columnType(sysname) == (RelationalColumnType(name: "nvarchar(128)", category: .text), "sysname"))
        let geography = SQLServerCatalogRow(["type_name": "geography", "system_type_name": "geography", "type_is_assembly": "1", "max_length": "-1"])
        #expect(SQLServerCatalogTypes.columnType(geography) == (RelationalColumnType(name: "geography", category: .spatial), nil))
        let clr = SQLServerCatalogRow(["type_name": "Point", "system_type_name": "Point", "type_is_assembly": "1", "type_is_user_defined": "1", "type_schema": "geo"])
        #expect(SQLServerCatalogTypes.columnType(clr) == (RelationalColumnType(name: "geo.Point", category: .other), "geo.Point"))
    }

    // MARK: Quoting and patterns

    @Test("Names are bracketed with closing brackets doubled, and literals double their quotes: catches a name that ends the quoting early")
    func quoting() {
        #expect(SQLServerCatalogText.quote("Order Lines") == "[Order Lines]")
        #expect(SQLServerCatalogText.quote("a]b") == "[a]]b]")
        #expect(SQLServerCatalogText.qualified("dbo", "x]") == "[dbo].[x]]]")
        #expect(SQLServerCatalogText.qualified("", "x") == "[x]")
        #expect(SQLServerCatalogText.literal("it's") == "N'it''s'")
        #expect(SQLServerCatalogText.literal(nil as String?) == "NULL")
    }

    @Test("A search matches its text anywhere, LIKE’s own wildcards matching themselves, while * and % stand for any run: catches “a_b” matching “axb”")
    func searchPatterns() {
        #expect(SQLServerCatalogText.searchPattern("order") == "%order%")
        #expect(SQLServerCatalogText.searchPattern("a_b") == "%a\\_b%")
        #expect(SQLServerCatalogText.searchPattern("[x]") == "%\\[x]%")
        #expect(SQLServerCatalogText.searchPattern("dm_os*counters") == "%dm\\_os%counters%")
        #expect(SQLServerCatalogText.searchPattern("  a%b ") == "%a%b%")
        #expect(SQLServerCatalogText.likeEscaped("50%\\") == "50\\%\\\\")
    }

    @Test("Catalog rows read bits whatever text they come as, and integers that come as decimals: catches a bit sent as “true” read as false")
    func catalogRows() {
        let row = SQLServerCatalogRow(["a": "1", "b": "true", "c": "0", "d": "False", "e": nil, "n": "12.000", "x": "7"])
        #expect(row.bool("a") && row.bool("b") && !row.bool("c") && !row.bool("d") && !row.bool("e") && !row.bool("missing"))
        #expect(row.optionalBool("e") == nil && row.optionalBool("c") == false)
        #expect(row.int("n") == 12 && row.int64("x") == 7 && row.int("e") == nil)
        #expect(throws: DatabaseError.self) { try row.text("e") }
    }

    // MARK: Module headers

    @Test("A procedure’s defaults are read from its header, commas inside strings and types included: catches “N'x,y'” cut at its comma")
    func procedureDefaults() throws {
        let text = """
            -- Lists orders.
            /* a /* nested */ comment */
            CREATE   PROCEDURE dbo.usp_orders
                @customer int = 1,
                @pattern nvarchar(10) = N'x,y',
                @total money OUTPUT,
                @floor decimal(10, 2)=-5.5 OUTPUT,
                @since date = NULL
            WITH RECOMPILE
            AS
            SELECT 1 AS x;
            """
        let header = try #require(SQLServerModuleHeader(text))
        #expect(header.kind == "PROCEDURE" && header.nameParts == ["dbo", "usp_orders"])
        #expect(header.parameters.map(\.name) == ["@customer", "@pattern", "@total", "@floor", "@since"])
        #expect(header.defaults == ["@customer": "1", "@pattern": "N'x,y'", "@floor": "-5.5", "@since": "NULL"])
        #expect(String(text[header.nameRange]) == "dbo.usp_orders")
    }

    @Test("A function’s parameters may say AS before their types and sit in parentheses; CREATE OR ALTER and PROC read too: catches “AS int” taken for the body")
    func functionHeaders() throws {
        let function = try #require(SQLServerModuleHeader("CREATE OR ALTER FUNCTION [sales].[f] (@a AS int = 3, @b decimal(10, 2), @c varchar(5) = 'x') RETURNS int AS BEGIN RETURN 1 END"))
        #expect(function.kind == "FUNCTION" && function.nameParts == ["sales", "f"])
        #expect(function.defaults == ["@a": "3", "@c": "'x'"] && function.parameters.count == 3)
        let short = try #require(SQLServerModuleHeader("create proc p (@x int = 0x1F) as select @x"))
        #expect(short.kind == "PROCEDURE" && short.defaults == ["@x": "0x1F"])
        let none = try #require(SQLServerModuleHeader("CREATE PROCEDURE dbo.p AS SELECT 1"))
        #expect(none.parameters.isEmpty)
        let view = try #require(SQLServerModuleHeader("CREATE VIEW [odd]]name].[v.w] AS SELECT 1 AS x"))
        #expect(view.kind == "VIEW" && view.nameParts == ["odd]name", "v.w"] && view.parameters.isEmpty)
        #expect(SQLServerModuleHeader("SELECT 1") == nil)
        #expect(SQLServerModuleHeader("-- only a comment") == nil)
    }

    @Test("A renamed module’s text gets its current name, and one already named right is left alone: catches a script that recreates the old name")
    func renamedModules() {
        let ref = RelationalObjectRef(database: "shop", schema: "dbo", name: "usp_new")
        #expect(SQLServerModuleHeader.definition("CREATE PROCEDURE dbo.usp_old\nAS SELECT 1", renamedTo: ref) == "CREATE PROCEDURE [dbo].[usp_new]\nAS SELECT 1")
        #expect(SQLServerModuleHeader.definition("CREATE PROCEDURE usp_old AS SELECT 1", renamedTo: ref) == "CREATE PROCEDURE [dbo].[usp_new] AS SELECT 1")
        let same = "CREATE PROCEDURE [DBO].[USP_NEW] AS SELECT 1"
        #expect(SQLServerModuleHeader.definition(same, renamedTo: ref) == same)
        #expect(SQLServerModuleHeader.definition("not a module", renamedTo: ref) == "not a module")
    }

    @Test("A bound default’s value is what follows AS in its CREATE DEFAULT: catches the whole statement shown as a column’s default")
    func boundDefaults() {
        #expect(SQLServerCatalogReader.boundValue("CREATE DEFAULT dbo.zero AS 0") == "0")
        #expect(SQLServerCatalogReader.boundValue("CREATE DEFAULT [dbo].[unknown]\nAS N'?' ;") == "N'?'")
    }
}
