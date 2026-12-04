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

    @Test("A column of a user’s CLR type has the type’s name as T-SQL reads it back, and copies, changes and scripts of its table write it so: catches a type’s name that runs as SQL")
    func craftedTypes() {
        for name in ["x) ; DROP TABLE prod --", "Point 3D", "a.b", "order"] + SQLServerJoinedMarks.texts(with: "]") {
            let bracketed = SQLServerJoinedMarks.written(name, open: "[", close: "]")
            let row = SQLServerCatalogRow(["type_name": name, "system_type_name": name, "type_is_assembly": "1", "type_is_user_defined": "1", "type_schema": "geo"])
            let (type, userType) = SQLServerCatalogTypes.columnType(row)
            #expect(SQLServerJoinedMarks.scalars(type.name) == SQLServerJoinedMarks.scalars("geo." + bracketed))
            let column = RelationalColumnInfo(name: "place", position: 1, type: type)
            let object = RelationalObject(ref: RelationalObjectRef(database: "shop", schema: "dbo", name: "t"), kind: .table)
            let details = RelationalTableDetails(object: object, columns: [column])
            let copied = RelationalTableDefinition(details: details, targetName: "t", maxLength: 128).columns
            #expect(SQLServerJoinedMarks.scalars(SyntaxTesting.dialect.createTable(object.ref, columns: copied, comment: "").first)
                == SQLServerJoinedMarks.scalars("CREATE TABLE [dbo].[t] (\n    [place] geo." + bracketed + " NULL\n);"))
            var changed = copied[0]
            changed.isNullable = false
            let plan = SQLServerTableChangePlanner.plan([.alterColumn(name: "place", draft: changed)], for: details)
            #expect(plan.statements.contains { SQLServerJoinedMarks.scalars($0) == SQLServerJoinedMarks.scalars("ALTER TABLE [dbo].[t] ALTER COLUMN [place] geo." + bracketed + " NOT NULL;") },
                    "\(plan.statements)")
            let line = SQLServerCatalogReader.columnLine(column, facts: SQLServerColumnFacts(name: "place", userType: userType), in: SQLServerTableDetails(details: details))
            #expect(SQLServerJoinedMarks.scalars(line) == SQLServerJoinedMarks.scalars("[place] [geo]." + bracketed + " NULL"))
        }
    }

    @Test("A column of a user type or an XML schema collection in a schema whose name has a dot is written with that schema: catches [my].[sales.Phone], another type’s name")
    func dottedTypeSchemas() throws {
        let alias = SQLServerCatalogRow(["name": "phone", "column_id": "1", "type_name": "Phone", "system_type_name": "nvarchar", "type_is_user_defined": "1",
                                         "type_schema": "my.sales", "max_length": "40", "precision": "0", "scale": "0", "is_nullable": "1"])
        let typed = SQLServerCatalogRow(["name": "invoice", "column_id": "2", "type_name": "xml", "system_type_name": "xml", "max_length": "-1",
                                         "xml_collection": "Invoices", "xml_collection_schema": "my.sales", "is_nullable": "1"])
        let (column, facts) = try SQLServerCatalogReader.column(alias, database: "shop")
        let (xmlColumn, xmlFacts) = try SQLServerCatalogReader.column(typed, database: "shop")
        let object = RelationalObject(ref: RelationalObjectRef(database: "shop", schema: "dbo", name: "t"), kind: .table)
        let table = SQLServerTableDetails(details: RelationalTableDetails(object: object, columns: [column, xmlColumn]))
        #expect(SQLServerCatalogReader.columnLine(column, facts: facts, in: table) == "[phone] [my.sales].[Phone] NULL")
        #expect(SQLServerCatalogReader.columnLine(xmlColumn, facts: xmlFacts, in: table) == "[invoice] xml(CONTENT [my.sales].[Invoices]) NULL")
        // Shown as the server names them.
        #expect(facts.userType == "my.sales.Phone" && xmlFacts.xmlSchemaCollection == "my.sales.Invoices")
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

    // MARK: Joined marks

    @Test("Wildcards in a search match themselves whatever they’re joined to: catches a search that matches everything")
    func joinedPatterns() {
        let (accent, sign) = (SQLServerJoinedMarks.accent, SQLServerJoinedMarks.sign)
        for mark in ["%", "_", "[", "\\"] {
            for text in ["x" + mark + accent, sign + mark + "x"] {
                let escaped = text.unicodeScalars.map { String($0) == mark ? "\\" + mark : String($0) }.joined()
                #expect(SQLServerJoinedMarks.scalars(SQLServerCatalogText.likeEscaped(text)) == SQLServerJoinedMarks.scalars(escaped))
                if mark != "%" {
                    #expect(SQLServerJoinedMarks.scalars(SQLServerCatalogText.searchPattern(text)) == SQLServerJoinedMarks.scalars("%" + escaped + "%"))
                }
            }
        }
        // `*` and `%` still stand for any run, and a search ending in one needs no other.
        #expect(SQLServerJoinedMarks.scalars(SQLServerCatalogText.searchPattern("a*" + accent)) == SQLServerJoinedMarks.scalars("%a%" + accent + "%"))
        #expect(SQLServerCatalogText.searchPattern("a*") == "%a%" && SQLServerCatalogText.searchPattern("a%") == "%a%" && SQLServerCatalogText.searchPattern("") == "%")
        #expect(SQLServerJoinedMarks.scalars(SQLServerCatalogText.searchPattern("a" + sign)) == SQLServerJoinedMarks.scalars("%a" + sign + "%"))
    }

    @Test("A user’s type is in brackets whatever joins the dot after its schema, and a mask’s text stays in its string: catches a type’s name that runs as SQL in its table’s script")
    func joinedDefinitions() {
        let (accent, sign) = (SQLServerJoinedMarks.accent, SQLServerJoinedMarks.sign)
        #expect(SQLServerJoinedMarks.scalars(SQLServerCatalogReader.quoteTypeName("dbo." + accent + "x; DROP TABLE t --"))
            == SQLServerJoinedMarks.scalars("[dbo].[" + accent + "x; DROP TABLE t --]"))
        #expect(SQLServerJoinedMarks.scalars(SQLServerCatalogReader.quoteTypeName("a" + sign + ".Phone")) == SQLServerJoinedMarks.scalars("[a" + sign + "].[Phone]"))
        #expect(SQLServerCatalogReader.quoteTypeName("dbo.Phone") == "[dbo].[Phone]" && SQLServerCatalogReader.quoteTypeName("sysname") == "sysname")
        let column = RelationalColumnInfo(name: "phone", position: 1, type: RelationalColumnType(name: "nvarchar(20)", category: .text))
        let mask = "partial(1,\"x'" + accent + "\",0)"
        let object = RelationalObject(ref: RelationalObjectRef(database: "shop", schema: "dbo", name: "t"), kind: .table)
        let table = SQLServerTableDetails(details: RelationalTableDetails(object: object, columns: [column]))
        let line = SQLServerCatalogReader.columnLine(column, facts: SQLServerColumnFacts(name: "phone", maskingFunction: mask), in: table)
        let doubled = "partial(1,\"x''" + accent + "\",0)"
        #expect(SQLServerJoinedMarks.scalars(line) == SQLServerJoinedMarks.scalars("[phone] nvarchar(20) MASKED WITH (FUNCTION = '" + doubled + "') NULL"))
        let index = SQLServerTableDetailsReader.definition(
            of: SQLServerIndexFacts(name: "i", type: 8, vectorIndexType: "a'" + accent, distanceMetric: "b'" + accent), name: "i", keys: [RelationalIndexKey(column: "v")],
            included: [], predicate: nil, isUnique: false, constraint: nil, partitionColumn: nil, table: object.ref, isMemoryOptimized: false)
        #expect(SQLServerJoinedMarks.scalars(index)
            == SQLServerJoinedMarks.scalars("CREATE VECTOR INDEX [i] ON [dbo].[t] ([v]) WITH (METRIC = 'b''" + accent + "', TYPE = 'a''" + accent + "')"))
    }

    @Test("A module’s name and its parameters’ defaults are found where the server reads them, whatever joins their marks: catches a renamed module’s text rewritten at the wrong place")
    func joinedHeaders() throws {
        let (accent, sign) = (SQLServerJoinedMarks.accent, SQLServerJoinedMarks.sign)
        let ref = RelationalObjectRef(database: "shop", schema: "dbo", name: "usp_new")
        for name in SQLServerJoinedMarks.texts(with: "]") {
            let quoted = SQLServerJoinedMarks.written(name, open: "[", close: "]")
            let text = "/* x" + sign + "*/ --" + accent + "\nCREATE PROCEDURE dbo." + quoted + " @a int = 1 AS SELECT 1"
            let header = try #require(SQLServerModuleHeader(text))
            #expect(SQLServerJoinedMarks.scalars(header.nameParts.last) == SQLServerJoinedMarks.scalars(name) && header.defaults == ["@a": "1"])
            #expect(SQLServerJoinedMarks.scalars(SQLServerModuleHeader.definition(text, renamedTo: ref))
                == SQLServerJoinedMarks.scalars("/* x" + sign + "*/ --" + accent + "\nCREATE PROCEDURE [dbo].[usp_new] @a int = 1 AS SELECT 1"))
        }
        for value in SQLServerJoinedMarks.texts(with: "'") {
            let literal = SQLServerJoinedMarks.written(value, open: "N'", close: "'")
            let header = try #require(SQLServerModuleHeader("CREATE PROCEDURE dbo.p @a nvarchar(20) = " + literal + ", @b int = 2 AS SELECT 1"))
            #expect(SQLServerJoinedMarks.scalars(header.defaults["@a"]) == SQLServerJoinedMarks.scalars(literal) && header.defaults["@b"] == "2", "\(SQLServerJoinedMarks.scalars(value) ?? [])")
        }
        #expect(SQLServerModuleHeader("CREATE VIEW dbo.cafe" + accent + "_données AS SELECT 1 AS a")?.nameParts.last == "cafe" + accent + "_données")
    }
}
