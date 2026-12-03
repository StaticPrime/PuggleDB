import Foundation
import Testing
@testable import PuggleDBKit

/// The pieces every script is made of: names, literals, type names, values, module headers, the way batches are
/// joined, and the options, targets, presets and kinds scripting takes.
@Suite("SQL Server scripting text", .timeLimit(.minutes(1)))
struct SQLServerScriptTextTests {
    typealias Text = SQLServerScriptText

    // MARK: Names and literals

    @Test("Names are bracketed with closing brackets doubled, and qualified by their schema: catches a name with ] breaking out of its brackets")
    func names() {
        #expect(Text.quote("Order]s") == "[Order]]s]")
        #expect(Text.qualified("dbo", "Orders") == "[dbo].[Orders]")
        #expect(Text.qualified("", "Orders") == "[Orders]")
        #expect(Text.qualified(RelationalObjectRef(database: "shop", schema: "sales", name: "Lines"), "Qty") == "[sales].[Lines].[Qty]")
    }

    @Test("String literals are N'…' with quotes doubled: catches a quote in a comment or value ending the literal early")
    func literals() {
        #expect(Text.literal("it's") == "N'it''s'")
        #expect(Text.literal(nil) == "NULL")
        #expect(Text.literal("") == "N''")
    }

    @Test("A backslash before a line break splits the literal there, the first piece nvarchar(max): catches T-SQL joining the lines and dropping both")
    func backslashBeforeLineBreak() {
        #expect(Text.literal("C:\\temp\\\nnext") == "CAST(N'C:\\temp\\' AS nvarchar(max)) + N'\nnext'")
        #expect(Text.literal("a\\\r\nb") == "CAST(N'a\\' AS nvarchar(max)) + N'\r\nb'")
        #expect(Text.literal("a\\b\nc") == "N'a\\b\nc'")
    }

    // MARK: Types

    @Test("System types print their sizes as T-SQL writes them, n-types in characters and -1 as max: catches nvarchar(40) scripted as nvarchar(80)",
          arguments: [("nvarchar", 80, 0, 0, "nvarchar(40)"), ("varchar", -1, 0, 0, "varchar(max)"), ("varbinary", 16, 0, 0, "varbinary(16)"),
                      ("decimal", 9, 10, 2, "decimal(10, 2)"), ("datetime2", 8, 27, 3, "datetime2(3)"), ("time", 5, 16, 7, "time(7)"),
                      ("int", 4, 10, 0, "int"), ("float", 8, 53, 0, "float"), ("nchar", 20, 0, 0, "nchar(10)")])
    func systemTypes(_ name: String, _ length: Int, _ precision: Int, _ scale: Int, _ expected: String) {
        #expect(Text.systemTypeName(name, maxLength: length, precision: precision, scale: scale) == expected)
    }

    @Test("User-defined types are schema-qualified, typed XML names its collection, and vectors their dimensions: catches a type made in the wrong schema")
    func otherTypes() {
        #expect(Text.typeName("Phone", schema: "sales", isUserDefined: true, maxLength: 50, precision: 0, scale: 0) == "[sales].[Phone]")
        #expect(Text.typeName("xml", schema: "sys", isUserDefined: false, maxLength: -1, precision: 0, scale: 0,
                              xmlCollection: (schema: "dbo", name: "Orders", isDocument: true)) == "xml(DOCUMENT [dbo].[Orders])")
        #expect(Text.typeName("vector", schema: "sys", isUserDefined: false, maxLength: 0, precision: 0, scale: 0,
                              vector: (dimensions: 1536, baseType: "float32")) == "vector(1536)")
        #expect(Text.typeName("vector", schema: "sys", isUserDefined: false, maxLength: 0, precision: 0, scale: 0,
                              vector: (dimensions: 3, baseType: "FLOAT16")) == "vector(3, float16)")
        #expect(Text.normalizedType("DECIMAL(10, 2)") == Text.normalizedType("decimal(10,2)"))
        #expect(Text.baseType("nvarchar(40)") == "nvarchar")
    }

    @Test("Expressions are wrapped once, a stored definition left as it is: catches CHECK ((x)) doubling or a bare expression left unwrapped")
    func parentheses() {
        #expect(Text.parenthesized("([Price]>(0))") == "([Price]>(0))")
        #expect(Text.parenthesized("Price > 0") == "(Price > 0)")
        #expect(Text.parenthesized("(a) + (b)") == "((a) + (b))")
        #expect(Text.parenthesized("(N')(')") == "(N')(')")
        #expect(Text.mentions("([Price]>(0))", column: "price"))
        #expect(!Text.mentions("([PriceList]>(0))", column: "Price"))
    }

    // MARK: Values

    @Test("Values are written by their type: numbers bare, binary as 0x, datetime with a T, text as N'…': catches a date read by DATEFORMAT or a number quoted",
          arguments: [("42", "int", "42"), ("-7", "bigint", "-7"), ("12.50", "decimal", "12.50"), ("1.5E+10", "float", "1.5E+10"),
                      ("1.0000000000000000e+000", "float", "1.0000000000000000e+000"), ("true", "bit", "1"), ("0", "bit", "0"),
                      ("0x0aff", "varbinary", "0x0AFF"), ("2024-05-01 13:45:30.123", "datetime", "N'2024-05-01T13:45:30.123'"),
                      ("2024-05-01 13:45:30.1234567", "datetime2", "N'2024-05-01 13:45:30.1234567'"), ("O'Brien", "nvarchar", "N'O''Brien'"),
                      ("12abc", "int", "N'12abc'"), ("6F9619FF-8B86-D011-B42D-00C04FC964FF", "uniqueidentifier", "N'6F9619FF-8B86-D011-B42D-00C04FC964FF'")])
    func values(_ text: String, _ type: String, _ expected: String) {
        #expect(SQLServerScriptLiterals.value(text, baseType: type) == expected)
    }

    @Test("NULL stays NULL, and a sql_variant keeps its base type and size, cast to sql_variant so rows of other types can share its VALUES list: catches a variant reloaded as nvarchar, or text converted to a neighbor’s decimal")
    func variants() {
        #expect(SQLServerScriptLiterals.value(nil, baseType: "int") == "NULL")
        #expect(SQLServerScriptLiterals.variant("12.5", baseType: "decimal", precision: 9, scale: 2, maxLength: 5) == "CAST(CAST(12.5 AS decimal(9, 2)) AS sql_variant)")
        #expect(SQLServerScriptLiterals.variant("abc", baseType: "varchar", precision: 0, scale: 0, maxLength: 10) == "CAST(CAST(N'abc' AS varchar(10)) AS sql_variant)")
        #expect(SQLServerScriptLiterals.variant("abc", baseType: nil, precision: nil, scale: nil, maxLength: nil) == "CAST(N'abc' AS sql_variant)")
        #expect(SQLServerScriptLiterals.variant(nil, baseType: "int", precision: 10, scale: 0, maxLength: 4) == "NULL")
    }

    @Test("Template parameters are <name, type, default>, a type with a comma written by its name: catches Specify Values splitting decimal(10, 2)")
    func templateParameters() {
        #expect(SQLServerScriptLiterals.templateParameter("Note", type: "nvarchar(200)") == "<Note, nvarchar(200),>")
        #expect(SQLServerScriptLiterals.templateParameter("Price", type: "decimal(10, 2)") == "<Price, decimal,>")
        #expect(SQLServerScriptLiterals.templateParameter("Search Conditions", type: "") == "<Search Conditions, ,>")
    }

    // MARK: Module headers

    @Test("ALTER replaces CREATE where it stands, comments before it kept: catches a header comment lost or a CREATE inside the body changed")
    func alterHeader() throws {
        let text = "-- Lists orders.\n/* v2 */\nCREATE PROCEDURE [dbo].[ListOrders] AS SELECT 'CREATE' AS x;"
        let altered = try #require(SQLServerScriptModuleHeader.rewrite(text, verb: .alter, name: SQLServerQualifiedName(schema: "dbo", name: "ListOrders")))
        #expect(altered == "-- Lists orders.\n/* v2 */\nALTER PROCEDURE [dbo].[ListOrders] AS SELECT 'CREATE' AS x;")
    }

    @Test("A name the text no longer matches is replaced by the current one, and a bare name gets its schema: catches sp_rename’s stale text scripted")
    func nameFixUp() throws {
        let renamed = try #require(SQLServerScriptModuleHeader.rewrite("create proc dbo.OldName\nAS RETURN 1", verb: .create,
                                                                 name: SQLServerQualifiedName(schema: "dbo", name: "NewName")))
        #expect(renamed == "CREATE proc [dbo].[NewName]\nAS RETURN 1")
        let bare = try #require(SQLServerScriptModuleHeader.rewrite("CREATE VIEW v AS SELECT 1 AS a", verb: .createOrAlter,
                                                              name: SQLServerQualifiedName(schema: "sales", name: "v")))
        #expect(bare == "CREATE OR ALTER VIEW [sales].[v] AS SELECT 1 AS a")
        let quoted = try #require(SQLServerScriptModuleHeader.rewrite("CREATE FUNCTION \"dbo\".\"f\"() RETURNS int AS BEGIN RETURN 1 END", verb: .alter,
                                                                name: SQLServerQualifiedName(schema: "dbo", name: "f")))
        #expect(quoted.hasPrefix("ALTER FUNCTION \"dbo\".\"f\"()"))
    }

    @Test("CREATE OR ALTER in the stored text becomes the verb asked for, and nested comments are skipped: catches CREATE OR ALTER OR ALTER")
    func createOrAlterHeader() throws {
        let text = "/* outer /* inner */ still */ CREATE OR ALTER VIEW [dbo].[v] AS SELECT 1 AS a"
        #expect(SQLServerScriptModuleHeader.rewrite(text, verb: .createOrAlter, name: SQLServerQualifiedName(schema: "dbo", name: "v"))
            == "/* outer /* inner */ still */ CREATE OR ALTER VIEW [dbo].[v] AS SELECT 1 AS a")
        #expect(SQLServerScriptModuleHeader.rewrite(text, verb: .create, name: SQLServerQualifiedName(schema: "dbo", name: "v"))
            == "/* outer /* inner */ still */ CREATE VIEW [dbo].[v] AS SELECT 1 AS a")
        #expect(SQLServerScriptModuleHeader.parse("SELECT 1") == nil)
    }

    @Test("A trigger’s ON names its table as it is now, and ON DATABASE is left alone: catches a trigger made on a renamed table’s old name")
    func triggerTarget() throws {
        let text = "CREATE TRIGGER dbo.trg ON dbo.OldOrders AFTER INSERT AS SET NOCOUNT ON;"
        let fixed = try #require(SQLServerScriptModuleHeader.rewrite(text, verb: .create, name: SQLServerQualifiedName(schema: "dbo", name: "trg"),
                                                               target: SQLServerQualifiedName(schema: "dbo", name: "Orders")))
        // The trigger’s own name is right, so it stays as written; only the stale table name is replaced.
        #expect(fixed == "CREATE TRIGGER dbo.trg ON [dbo].[Orders] AFTER INSERT AS SET NOCOUNT ON;")
        let database = "CREATE TRIGGER audit ON DATABASE FOR CREATE_TABLE AS PRINT 'x';"
        #expect(SQLServerScriptModuleHeader.rewrite(database, verb: .alter, name: nil) == "ALTER TRIGGER audit ON DATABASE FOR CREATE_TABLE AS PRINT 'x';")
    }

    @Test("A procedure’s declared defaults are read from its header, strings and comments included: catches every parameter shown as required")
    func declaredDefaults() {
        let text = "CREATE PROCEDURE dbo.p\n    @id int, -- the key\n    @since date = NULL,\n    @label nvarchar(20) = N'a, b',\n    @limit int = -5 OUTPUT\nAS SELECT 1"
        let defaults = SQLServerDMLScripts.declaredDefaults(text)
        #expect(defaults["@id"] == nil)
        #expect(defaults["@since"] == "NULL")
        #expect(defaults["@label"] == "N'a, b'")
        #expect(defaults["@limit"] == "-5")
    }

    // MARK: Joining batches

    @Test("Batches end with GO and a blank line between them, and a stream’s pieces join to the same text: catches a streamed dump that differs from the whole one")
    func joiningBatches() async throws {
        let batches = ["SET ANSI_NULLS ON;", "\n", "CREATE TABLE [dbo].[a] ([x] int);\n", "", "DROP TABLE [dbo].[a];"]
        let whole = Text.script(batches)
        #expect(whole == "SET ANSI_NULLS ON;\nGO\n\nCREATE TABLE [dbo].[a] ([x] int);\nGO\n\nDROP TABLE [dbo].[a];\nGO\n")
        let collector = SQLServerTextCollector()
        let stream = SQLServerScriptStream { collector.append($0) }
        try await stream.write(Array(batches.prefix(2)))
        try await stream.write([])
        try await stream.write(Array(batches.dropFirst(2)))
        #expect(collector.text == whole)
        #expect(Text.script([]) == "")
    }

    @Test("SET statements are added only where a batch needs other settings, and the standard ones come back at the end: catches a console left with QUOTED_IDENTIFIER OFF")
    func settings() {
        var assembler = SQLServerScriptAssembler()
        assembler.add(SQLServerScriptBatch("CREATE VIEW a AS SELECT 1 AS x", settings: .standard))
        assembler.add(SQLServerScriptBatch("CREATE VIEW b AS SELECT 1 AS x", settings: .standard))
        assembler.add(SQLServerScriptBatch("CREATE VIEW c AS SELECT 1 AS x", settings: SQLServerScriptSettings(ansiNulls: true, quotedIdentifier: false)))
        assembler.add("GRANT SELECT ON c TO public;")
        #expect(assembler.finish() == ["SET ANSI_NULLS ON;\nSET QUOTED_IDENTIFIER ON;", "CREATE VIEW a AS SELECT 1 AS x", "CREATE VIEW b AS SELECT 1 AS x",
                                       "SET QUOTED_IDENTIFIER OFF;", "CREATE VIEW c AS SELECT 1 AS x", "GRANT SELECT ON c TO public;", "SET QUOTED_IDENTIFIER ON;"])
    }

    // MARK: Options

    @Test("Targets travel as major versions, 12 for Azure SQL Database, and follow the server when none is chosen: catches USE written for Azure")
    func targets() {
        #expect(SQLServerScriptTarget(server: ScriptingServers.azure).isAzureSQLDatabase)
        #expect(SQLServerScriptTarget(server: ScriptingServers.managedInstance) == .newest)
        #expect(SQLServerScriptTarget(server: ScriptingServers.sql2017) == .sqlServer2017)
        #expect(SQLServerScriptTarget(options: RelationalScriptOptions(targetVersion: 13), server: ScriptingServers.sql2022) == .sqlServer2016)
        #expect(SQLServerScriptTarget.sqlServer2016.hasDropIfExists && !SQLServerScriptTarget.sqlServer2016.hasCreateOrAlter)
        #expect(!SQLServerScriptTarget.sqlServer2017.hasSequentialKey && SQLServerScriptTarget.sqlServer2019.hasSequentialKey)
        #expect(SQLServerScriptTarget.choices.map(\.displayName).last == "Azure SQL Database")
        #expect(SQLServerScriptTarget.sqlServer2022.displayName == "SQL Server 2022")
        let azureReader = ScriptingTables.context(ScriptingServers.azure)
        #expect(!azureReader.allowsUse && ScriptingTables.context(ScriptingServers.sql2022).allowsUse)
    }

    @Test("Presets set what a script holds and read back from the options: catches Re-runnable scripting rows or Schema Only keeping existence checks")
    func presets() {
        let base = RelationalScriptOptions(includePermissions: true, targetVersion: 15)
        let rerunnable = SQLServerScriptPreset.rerunnable.applied(to: base)
        #expect(rerunnable.checkExistence && rerunnable.data == .none && rerunnable.includePermissions && rerunnable.targetVersion == 15)
        #expect(SQLServerScriptPreset.schemaAndData.applied(to: base).data == .schemaAndData)
        #expect(SQLServerScriptPreset.schemaOnly.applied(to: rerunnable).checkExistence == false)
        for preset in SQLServerScriptPreset.allCases {
            #expect(SQLServerScriptPreset(options: preset.applied(to: base)) == preset)
        }
    }

    @Test("Target kinds read the many names an explorer may use, a default by whether it has a table: catches a login or table type that can’t be scripted",
          arguments: [("login", false, SQLServerScriptTargetKind.login), ("Database Role", false, .role), ("UDDT", false, .type), ("table_type", false, .type),
                      ("foreignKey", true, .constraint), ("default", true, .constraint), ("default", false, .default), ("DDL Trigger", false, .databaseTrigger),
                      ("trigger", true, .object), ("statistic", true, .statistics), ("xml-schema-collection", false, .xmlSchemaCollection),
                      ("Spatial Index", true, .index), ("schema", false, .schema)])
    func targetKinds(_ word: String, _ hasParent: Bool, _ expected: SQLServerScriptTargetKind) {
        #expect(SQLServerScriptTargetKind(word: word, hasParent: hasParent) == expected)
    }

    @Test("A kind scripting doesn’t know reads as none, and its targets carry the canonical word: catches an unknown kind scripted as something else")
    func unknownKinds() {
        #expect(SQLServerScriptTargetKind(word: "job") == nil)
        #expect(SQLServerScriptTargetKind.login.target(database: nil, name: "pug") == .other(kind: "login", database: nil, schema: nil, name: "pug", parent: nil))
        #expect(SQLServerObjectScripts.isBuiltInSchema("DBO") && SQLServerObjectScripts.isBuiltInSchema("db_datareader") && !SQLServerObjectScripts.isBuiltInSchema("sales"))
    }

    // MARK: Names in comments, templates and headers

    @Test("Every line of a comment’s text is a comment, however its lines end: catches a name with a carriage return that ends its -- comment and runs its rest, GO lines included")
    func comments() {
        #expect(Text.comment("Table dbo.Orders") == "-- Table dbo.Orders" && Text.comment("a\nb") == "-- a\n-- b" && Text.comment("") == "-- ")
        for lineBreak in ["\n", "\r", "\r\n", "\u{85}", "\u{2028}", "\u{2029}", "\u{B}", "\u{C}"] {
            let comment = Text.comment("Table dbo.x" + lineBreak + "GO" + lineBreak + "DROP TABLE t")
            #expect(Text.comment("x" + lineBreak + "GO") == "-- x\n-- GO")
            #expect(TSQLSource(comment).tokens.allSatisfy { $0.kind == .comment }, "\(comment)")
        }
    }

    @Test("A template parameter’s name and type hold no comma, > or line break: catches a column’s name that ends its parameter or starts a GO line")
    func templateParameterMarks() {
        for mark in [",", ">", "\n", "\r", "\r\n"] {
            for text in ["x" + mark + "y", "x" + mark + SQLServerJoinedMarks.accent + "y", "x" + SQLServerJoinedMarks.sign + mark + "y"] {
                for written in [SQLServerScriptLiterals.templateParameter(text, type: "int"), SQLServerScriptLiterals.templateParameter("a", type: "[dbo].[" + text + "]")] {
                    let scalars = written.unicodeScalars
                    #expect(scalars.filter { $0 == "," }.count == 2 && scalars.filter { $0 == ">" }.count == 1 && scalars.last == ">", "\(written)")
                    #expect(!scalars.contains { $0 == "\n" || $0 == "\r" }, "\(written)")
                }
            }
        }
        #expect(SQLServerScriptLiterals.templateParameter("a,b>c", type: "x>y") == "<a b c, x y,>")
    }

    @Test("A module’s name is found where the server reads it, whatever joins its brackets, quotes or comments: catches a renamed module’s text rewritten at the wrong place")
    func joinedHeaders() throws {
        let (accent, sign) = (SQLServerJoinedMarks.accent, SQLServerJoinedMarks.sign)
        for name in SQLServerJoinedMarks.texts(with: "]") {
            let quoted = SQLServerJoinedMarks.written(name, open: "[", close: "]")
            for schema in ["", "[dbo].", "dbo . "] {
                let text = "/* " + accent + "*/ --" + accent + "\nCREATE VIEW " + schema + quoted + " AS SELECT 1 AS a"
                let header = try #require(SQLServerScriptModuleHeader.parse(text))
                #expect(SQLServerJoinedMarks.scalars(header.nameParts.last) == SQLServerJoinedMarks.scalars(name))
                let altered = SQLServerScriptModuleHeader.rewrite(text, verb: .alter, name: SQLServerQualifiedName(schema: "dbo", name: "v"))
                #expect(SQLServerJoinedMarks.scalars(altered) == SQLServerJoinedMarks.scalars("/* " + accent + "*/ --" + accent + "\nALTER VIEW [dbo].[v] AS SELECT 1 AS a"))
            }
        }
        // A comment that ends where a joined mark hides its end, and a name in double quotes.
        #expect(SQLServerScriptModuleHeader.parse("/* x" + sign + "*/CREATE VIEW dbo.v AS SELECT 1 AS a")?.nameParts == ["dbo", "v"])
        let doubled = "CREATE VIEW \"a\"\"" + accent + "\" AS SELECT 1 AS a"
        #expect(SQLServerJoinedMarks.scalars(SQLServerScriptModuleHeader.parse(doubled)?.nameParts.last) == SQLServerJoinedMarks.scalars("a\"" + accent))
        let trigger = try #require(SQLServerScriptModuleHeader.parse("CREATE TRIGGER dbo.trg ON [a]]" + accent + "] AFTER INSERT AS SET NOCOUNT ON;"))
        #expect(SQLServerJoinedMarks.scalars(trigger.targetParts?.last) == SQLServerJoinedMarks.scalars("a]" + accent))
        // A name with letters that aren’t ASCII, accents as marks of their own included, is still one word.
        #expect(SQLServerScriptModuleHeader.parse("CREATE VIEW dbo.cafe" + accent + "_données AS SELECT 1 AS a")?.nameParts.last == "cafe" + accent + "_données")
    }

    @Test("A parameter’s default is read whole whatever its quotes are joined to: catches a default cut at a quote, or the rest of the header taken for it")
    func joinedDefaults() {
        for value in SQLServerJoinedMarks.texts(with: "'") {
            let literal = SQLServerJoinedMarks.written(value, open: "N'", close: "'")
            let defaults = SQLServerDMLScripts.declaredDefaults("CREATE PROCEDURE dbo.p @a nvarchar(20) = " + literal + ", @b int = 2 AS SELECT 1")
            #expect(SQLServerJoinedMarks.scalars(defaults["@a"]) == SQLServerJoinedMarks.scalars(literal) && defaults["@b"] == "2", "\(SQLServerJoinedMarks.scalars(value) ?? [])")
        }
        let names = SQLServerDMLScripts.declaredDefaults("CREATE PROCEDURE [a]]" + SQLServerJoinedMarks.accent + "] @a int = 1, @b [t]]" + SQLServerJoinedMarks.accent + "] = 2 AS SELECT 1")
        #expect(names == ["@a": "1", "@b": "2"])
    }
}
