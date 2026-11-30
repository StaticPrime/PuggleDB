import Foundation
import Testing
@testable import PuggleDBKit

/// Modules (views, procedures, functions, triggers, rules, defaults and CLR modules) scripted from their stored text
/// in every mode, and the SELECT, INSERT, UPDATE, DELETE, EXECUTE, Select Top and Execute Procedure SQL.
@Suite("SQL Server module and DML scripts", .timeLimit(.minutes(1)))
struct SQLServerModuleScriptTests {
    typealias Tables = ScriptingTables
    typealias Module = SQLServerModuleDefinition

    private func module(_ type: String, _ name: String = "p", definition: String?, parent: SQLServerQualifiedName? = nil) -> Module {
        var module = Module(scope: .schema, objectID: 1, schema: "dbo", name: name, typeCode: type, definition: definition)
        module.parent = parent
        return module
    }

    private func batches(_ module: Module, mode: SQLServerModuleScript.Mode = .create, options: RelationalScriptOptions = RelationalScriptOptions(),
                         server: SQLServerServerInfo? = ScriptingServers.sql2022) throws -> [String] {
        try SQLServerModuleScript.batches(for: module, mode: mode, context: Tables.context(server, options: options)).map(\.sql)
    }

    // MARK: Modes

    @Test("CREATE keeps the stored text, ALTER and CREATE OR ALTER rewrite its header, each with the settings it was made under: catches a module re-made under other settings")
    func modes() throws {
        var procedure = module("P", "ListOrders", definition: "CREATE PROCEDURE dbo.ListOrders\nAS\nSELECT 1;\n\n")
        procedure.usesQuotedIdentifier = false
        let create = try SQLServerModuleScript.batches(for: procedure, mode: .create, context: Tables.context())
        #expect(create == [SQLServerScriptBatch("CREATE PROCEDURE dbo.ListOrders\nAS\nSELECT 1;", settings: SQLServerScriptSettings(ansiNulls: true, quotedIdentifier: false))])
        #expect(try batches(procedure, mode: .alter) == ["ALTER PROCEDURE dbo.ListOrders\nAS\nSELECT 1;"])
        #expect(try batches(procedure, mode: .createOrAlter) == ["CREATE OR ALTER PROCEDURE dbo.ListOrders\nAS\nSELECT 1;"])
        #expect(throws: SQLServerScriptingError.self) { try batches(procedure, mode: .createOrAlter, server: ScriptingServers.sql2016) }
    }

    @Test("A script that runs again uses CREATE OR ALTER where it can, else a stub of the same kind made when missing and then ALTER: catches ALTER FUNCTION failing on a stub of another kind")
    func rerunnable() throws {
        let options = RelationalScriptOptions(checkExistence: true)
        let view = module("V", "v_orders", definition: "CREATE VIEW dbo.v_orders AS SELECT 1 AS a")
        #expect(try batches(view, options: options) == ["CREATE OR ALTER VIEW dbo.v_orders AS SELECT 1 AS a"])
        let old = RelationalScriptOptions(checkExistence: true, targetVersion: 13)
        let viewOld = try batches(view, options: old)
        #expect(viewOld == ["IF NOT EXISTS (SELECT 1 FROM sys.objects WHERE object_id = OBJECT_ID(N'[dbo].[v_orders]') AND type IN (N'V'))\n    EXEC sys.sp_executesql N'CREATE VIEW [dbo].[v_orders] AS SELECT 1 AS [stub];';",
                            "ALTER VIEW dbo.v_orders AS SELECT 1 AS a"])
        let stubs = [("P", "CREATE PROCEDURE [dbo].[x] AS RETURN;"), ("FN", "CREATE FUNCTION [dbo].[x]() RETURNS int AS BEGIN RETURN 0; END;"),
                     ("IF", "CREATE FUNCTION [dbo].[x]() RETURNS TABLE AS RETURN (SELECT 1 AS [stub]);"),
                     ("TF", "CREATE FUNCTION [dbo].[x]() RETURNS @stub TABLE ([stub] int) AS BEGIN RETURN; END;")]
        for (type, stub) in stubs {
            let text = try batches(module(type, "x", definition: "CREATE \(type == "P" ? "PROCEDURE" : "FUNCTION") dbo.x AS RETURN"), options: old)
            #expect(text[0].contains(SQLServerScriptText.literal(stub)))
        }
        var trigger = module("TR", "trg", definition: "CREATE TRIGGER dbo.trg ON dbo.v INSTEAD OF DELETE AS RETURN;", parent: SQLServerQualifiedName(schema: "dbo", name: "v"))
        trigger.isInsteadOf = true
        trigger.events = [SQLServerTableDefinition.TriggerEvent(type: "DELETE", isFirst: false, isLast: false)]
        #expect(try batches(trigger, options: old)[0].contains("CREATE TRIGGER [dbo].[trg] ON [dbo].[v] INSTEAD OF DELETE AS BEGIN RETURN; END;"))
        let rule = module("R", "Positive", definition: "CREATE RULE dbo.Positive AS @v > 0")
        #expect(try batches(rule, options: options) == ["IF NOT EXISTS (SELECT 1 FROM sys.objects WHERE object_id = OBJECT_ID(N'[dbo].[Positive]') AND type IN (N'R'))\n    EXEC sys.sp_executesql N'CREATE RULE dbo.Positive AS @v > 0';"])
    }

    @Test("An encrypted module can’t be scripted as CREATE, and says why: catches an empty or made-up body scripted")
    func encrypted() {
        let hidden = module("P", definition: nil)
        #expect(throws: SQLServerScriptingError.self) { try batches(hidden) }
        #expect(SQLServerModuleScript.drop(hidden, context: Tables.context()) == "DROP PROCEDURE [dbo].[p];")
    }

    @Test("CLR modules are written from their methods: parameters with defaults and OUTPUT, EXECUTE AS, returns and result columns: catches a CLR module that can’t be scripted")
    func clrModules() throws {
        var procedure = module("PC", "Compress", definition: nil)
        procedure.assembly = "Tools"
        procedure.assemblyClass = "Tools.Zip"
        procedure.assemblyMethod = "Compress"
        procedure.executeAsPrincipalID = -2
        procedure.parameters = [Module.Parameter(id: 1, name: "@input", sqlType: "varbinary(max)", isOutput: false, hasDefault: false, defaultValue: nil, isReadOnly: false, baseType: "varbinary"),
                                Module.Parameter(id: 2, name: "@level", sqlType: "int", isOutput: false, hasDefault: true, defaultValue: "6", isReadOnly: false, baseType: "int"),
                                Module.Parameter(id: 3, name: "@output", sqlType: "varbinary(max)", isOutput: true, hasDefault: false, defaultValue: nil, isReadOnly: false, baseType: "varbinary")]
        #expect(try batches(procedure) == ["CREATE PROCEDURE [dbo].[Compress]\n    @input varbinary(max),\n    @level int = 6,\n    @output varbinary(max) OUTPUT\nWITH EXECUTE AS OWNER\nAS EXTERNAL NAME [Tools].[Tools.Zip].[Compress]"])
        var function = module("FS", "Slug", definition: nil)
        function.assembly = "Tools"
        function.assemblyClass = "Tools.Text"
        function.assemblyMethod = "Slug"
        function.nullOnNullInput = true
        function.parameters = [Module.Parameter(id: 0, name: "", sqlType: "nvarchar(400)", isOutput: true, hasDefault: false, defaultValue: nil, isReadOnly: false, baseType: "nvarchar"),
                               Module.Parameter(id: 1, name: "@text", sqlType: "nvarchar(400)", isOutput: false, hasDefault: true, defaultValue: "x", isReadOnly: false, baseType: "nvarchar")]
        #expect(try batches(function) == ["CREATE FUNCTION [dbo].[Slug] (@text nvarchar(400) = N'x')\nRETURNS nvarchar(400)\nWITH RETURNS NULL ON NULL INPUT\nAS EXTERNAL NAME [Tools].[Tools.Text].[Slug]"])
        var table = module("FT", "Split", definition: nil)
        table.assembly = "Tools"
        table.assemblyClass = "Tools.Text"
        table.assemblyMethod = "Split"
        table.resultColumns = ["[part] nvarchar(100)", "[position] int"]
        #expect(try batches(table) == ["CREATE FUNCTION [dbo].[Split] ()\nRETURNS TABLE ([part] nvarchar(100), [position] int)\nAS EXTERNAL NAME [Tools].[Tools.Text].[Split]"])
        var aggregate = module("AF", "Concat", definition: nil)
        aggregate.assembly = "Tools"
        aggregate.assemblyClass = "Tools.Concat"
        aggregate.parameters = [Module.Parameter(id: 0, name: "", sqlType: "nvarchar(max)", isOutput: true, hasDefault: false, defaultValue: nil, isReadOnly: false, baseType: "nvarchar"),
                                Module.Parameter(id: 1, name: "@value", sqlType: "nvarchar(4000)", isOutput: false, hasDefault: false, defaultValue: nil, isReadOnly: false, baseType: "nvarchar")]
        #expect(try batches(aggregate) == ["CREATE AGGREGATE [dbo].[Concat] (@value nvarchar(4000))\nRETURNS nvarchar(max)\nEXTERNAL NAME [Tools].[Tools.Concat]"])
    }

    @Test("Triggers on tables, the database and the server keep their state and firing order, each in its own words: catches DISABLE TRIGGER aimed at the wrong scope")
    func triggerState() {
        var table = module("TR", "trg", definition: "CREATE TRIGGER dbo.trg ON dbo.Orders AFTER UPDATE AS RETURN;", parent: SQLServerQualifiedName(schema: "dbo", name: "Orders"))
        table.isDisabled = true
        table.events = [SQLServerTableDefinition.TriggerEvent(type: "UPDATE", isFirst: false, isLast: true)]
        #expect(SQLServerModuleScript.stateBatches(for: table, context: Tables.context())
            == ["DISABLE TRIGGER [dbo].[trg] ON [dbo].[Orders];\nEXEC sys.sp_settriggerorder @triggername = N'[dbo].[trg]', @order = N'Last', @stmttype = N'UPDATE';"])
        var database = Module(scope: .database, objectID: 2, schema: "", name: "audit", typeCode: "TR", definition: "CREATE TRIGGER audit ON DATABASE FOR DDL_TABLE_EVENTS AS RETURN;")
        database.events = [SQLServerTableDefinition.TriggerEvent(type: "DDL_TABLE_EVENTS", isFirst: true, isLast: false)]
        #expect(SQLServerModuleScript.stateBatches(for: database, context: Tables.context())
            == ["EXEC sys.sp_settriggerorder @triggername = N'[audit]', @order = N'First', @stmttype = N'DDL_TABLE_EVENTS', @namespace = N'DATABASE';"])
        var server = Module(scope: .server, objectID: 3, schema: "", name: "logon_audit", typeCode: "TR", definition: "CREATE TRIGGER logon_audit ON ALL SERVER FOR LOGON AS RETURN;")
        server.isDisabled = true
        #expect(SQLServerModuleScript.stateBatches(for: server, context: Tables.context()) == ["DISABLE TRIGGER [logon_audit] ON ALL SERVER;"])
        #expect(SQLServerModuleScript.drop(server, context: Tables.context(options: RelationalScriptOptions(checkExistence: true))) == "DROP TRIGGER IF EXISTS [logon_audit] ON ALL SERVER;")
        #expect(SQLServerModuleScript.drop(database, context: Tables.context(options: RelationalScriptOptions(checkExistence: true, targetVersion: 12))) == "DROP TRIGGER IF EXISTS [audit] ON DATABASE;")
    }

    @Test("A module’s extended properties land on it, its parameters and a view’s columns; a trigger’s under its table or view: catches a trigger’s comment put on a table")
    func moduleProperties() {
        func row(_ values: [String: String?]) -> SQLServerScriptRow {
            let names = Array(values.keys)
            return SQLServerScriptRow(names: Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, $0) }), values: names.map { values[$0] ?? nil })
        }
        var procedure = module("P", "p", definition: "CREATE PROCEDURE dbo.p @id int AS RETURN")
        procedure.properties = [row(["class": "1", "minor_id": "0", "name": "MS_Description", "value": "Lists"]),
                                row(["class": "2", "minor_id": "1", "name": "MS_Description", "value": "The key", "parameter_name": "@id"])]
        let properties = SQLServerModuleScript.properties(of: procedure, context: Tables.context())
        #expect(properties[0].hasSuffix("@level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'PROCEDURE', @level1name = N'p';"))
        #expect(properties[1].hasSuffix("@level1type = N'PROCEDURE', @level1name = N'p', @level2type = N'PARAMETER', @level2name = N'@id';"))
        var trigger = module("TR", "trg", definition: "CREATE TRIGGER dbo.trg ON dbo.v INSTEAD OF INSERT AS RETURN", parent: SQLServerQualifiedName(schema: "dbo", name: "v"))
        trigger.parentIsView = true
        trigger.properties = [row(["class": "1", "minor_id": "0", "name": "MS_Description", "value": "Routes"])]
        #expect(SQLServerModuleScript.properties(of: trigger, context: Tables.context())[0].hasSuffix("@level1type = N'VIEW', @level1name = N'v', @level2type = N'TRIGGER', @level2name = N'trg';"))
    }

    // MARK: Templates

    private var shapes: [SQLServerTableDefinition.Column] {
        var hidden = Tables.column(5, "ValidFrom", "datetime2", scale: 7, nullable: false)
        hidden.generatedAlwaysType = 1
        hidden.isHidden = true
        var shown = Tables.column(6, "ValidTo", "datetime2", scale: 7, nullable: false)
        shown.generatedAlwaysType = 2
        var version = Tables.column(4, "Version", "timestamp", length: 8, nullable: false)
        version.typeName = "timestamp"
        var total = Tables.column(7, "Total", "decimal", precision: 12, scale: 2)
        total.isComputed = true
        total.computedDefinition = "([Price]*(2))"
        return [Tables.identity(1, "ID"), Tables.column(2, "Name", "nvarchar", length: 100), Tables.column(3, "Price", "decimal", precision: 10, scale: 2, nullable: false),
                version, hidden, shown, total]
    }

    @Test("SELECT names what SELECT * returns; INSERT and UPDATE leave out what the server writes; all with template parameters: catches an INSERT naming an identity or rowversion")
    func templates() {
        let name = SQLServerQualifiedName(schema: "dbo", name: "Items")
        #expect(SQLServerDMLScripts.select(name, columns: shapes, isEdge: false) == "SELECT\n    [ID],\n    [Name],\n    [Price],\n    [Version],\n    [ValidTo],\n    [Total]\nFROM [dbo].[Items];")
        #expect(SQLServerDMLScripts.insert(name, columns: shapes, isEdge: false) == "INSERT INTO [dbo].[Items] (\n    [Name],\n    [Price]\n)\nVALUES (\n    <Name, nvarchar(50),>,\n    <Price, decimal,>\n);")
        #expect(SQLServerDMLScripts.update(name, columns: shapes) == "UPDATE [dbo].[Items]\nSET\n    [Name] = <Name, nvarchar(50),>,\n    [Price] = <Price, decimal,>\nWHERE <Search Conditions, ,>;")
        #expect(SQLServerDMLScripts.delete(name) == "DELETE FROM [dbo].[Items]\nWHERE <Search Conditions, ,>;")
        #expect(SQLServerDMLScripts.insert(name, columns: [Tables.identity(1, "ID")], isEdge: false) == "INSERT INTO [dbo].[Items]\nDEFAULT VALUES;")
    }

    @Test("A column set stands for its sparse columns in SELECT, and an edge’s ends are $from_id and $to_id: catches sparse values read twice or edges inserted without ends")
    func sparseAndGraph() {
        var sparse = Tables.column(2, "Color", "nvarchar", length: 40)
        sparse.isSparse = true
        var set = Tables.column(3, "Attributes", "xml", length: -1)
        set.isColumnSet = true
        let name = SQLServerQualifiedName(schema: "dbo", name: "Products")
        #expect(SQLServerDMLScripts.select(name, columns: [Tables.column(1, "ID", "int"), sparse, set], isEdge: false) == "SELECT\n    [ID],\n    [Attributes]\nFROM [dbo].[Products];")
        func graph(_ id: Int, _ type: Int) -> SQLServerTableDefinition.Column {
            var column = Tables.column(id, "internal_\(id)", "bigint")
            column.graphType = type
            return column
        }
        let edge = (1...8).map { graph($0, $0) } + [Tables.column(9, "Since", "date")]
        let knows = SQLServerQualifiedName(schema: "dbo", name: "Knows")
        #expect(SQLServerDMLScripts.select(knows, columns: edge, isEdge: true) == "SELECT\n    $edge_id,\n    $from_id,\n    $to_id,\n    [Since]\nFROM [dbo].[Knows];")
        #expect(SQLServerDMLScripts.insert(knows, columns: edge, isEdge: true).hasPrefix("INSERT INTO [dbo].[Knows] (\n    $from_id,\n    $to_id,\n    [Since]\n)"))
    }

    @Test("EXECUTE declares each parameter and names it in the call, outputs marked; a function’s SELECT passes template arguments: catches arguments passed by position")
    func executeAndFunctions() {
        var procedure = module("P", "Ship", definition: "CREATE PROCEDURE dbo.Ship @id int, @lines dbo.Lines READONLY, @total money OUTPUT AS RETURN 0")
        procedure.parameters = [Module.Parameter(id: 1, name: "@id", sqlType: "int", isOutput: false, hasDefault: false, defaultValue: nil, isReadOnly: false, baseType: "int"),
                                Module.Parameter(id: 2, name: "@lines", sqlType: "[dbo].[Lines]", isOutput: false, hasDefault: false, defaultValue: nil, isReadOnly: true, baseType: "Lines"),
                                Module.Parameter(id: 3, name: "@total", sqlType: "money", isOutput: true, hasDefault: false, defaultValue: nil, isReadOnly: false, baseType: "money")]
        #expect(SQLServerDMLScripts.execute(procedure) == """
            DECLARE @RC int;
            DECLARE @id int;
            DECLARE @lines [dbo].[Lines];
            DECLARE @total money;

            -- Set the parameters’ values here.

            EXECUTE @RC = [dbo].[Ship]
                @id = @id,
                @lines = @lines,
                @total = @total OUTPUT;
            """)
        var scalar = module("FN", "Tax", definition: "CREATE FUNCTION dbo.Tax(@amount money) RETURNS money AS BEGIN RETURN @amount END")
        scalar.parameters = [Module.Parameter(id: 1, name: "@amount", sqlType: "money", isOutput: false, hasDefault: false, defaultValue: nil, isReadOnly: false, baseType: "money")]
        #expect(SQLServerDMLScripts.selectFunction(scalar) == "SELECT [dbo].[Tax](<@amount, money,>);")
        var table = scalar
        table.typeCode = "IF"
        #expect(SQLServerDMLScripts.selectFunction(table) == "SELECT *\nFROM [dbo].[Tax](<@amount, money,>);")
    }

    @Test("Select Top names the database except on Azure SQL Database, and all rows leave TOP out: catches a three-part name sent to Azure SQL Database")
    func selectTop() {
        let ref = RelationalObjectRef(database: "shop", schema: "dbo", name: "Items")
        #expect(SQLServerDMLScripts.selectTop(ref, columns: shapes, isEdge: false, rows: 1000, namesDatabase: true)
            == "SELECT TOP (1000) [ID], [Name], [Price], [Version], [ValidTo], [Total]\nFROM [shop].[dbo].[Items];")
        #expect(SQLServerDMLScripts.selectTop(ref, columns: [], isEdge: false, rows: nil, namesDatabase: false) == "SELECT *\nFROM [dbo].[Items];")
    }

    @Test("Execute Procedure writes values by type, NULLs and defaults as asked, outputs declared and selected, and the return value last: catches a string sent unquoted")
    func executeProcedure() {
        let parameters = [SQLServerProcedureParameter(name: "@id", typeName: "int"), SQLServerProcedureParameter(name: "@name", typeName: "nvarchar(50)"),
                          SQLServerProcedureParameter(name: "@since", typeName: "datetime", hasDefault: true, defaultValue: "NULL"),
                          SQLServerProcedureParameter(name: "@note", typeName: "varchar(10)"),
                          SQLServerProcedureParameter(name: "@lines", typeName: "[dbo].[Lines]", isReadOnly: true),
                          SQLServerProcedureParameter(name: "@total", typeName: "decimal(10, 2)", isOutput: true)]
        let sql = SQLServerScripting.executeSQL(procedure: RelationalObjectRef(database: "shop", schema: "dbo", name: "Ship"), parameters: parameters,
                                                arguments: ["@id": .value("42"), "@name": .value("O'Brien"), "@note": .null, "@total": .value("1.50")])
        #expect(sql == """
            DECLARE @return_value int;
            DECLARE @lines [dbo].[Lines];
            -- Add the rows for @lines here: INSERT INTO @lines VALUES (…);
            DECLARE @total decimal(10, 2) = 1.50;

            EXEC @return_value = [dbo].[Ship]
                @id = 42,
                @name = N'O''Brien',
                @note = NULL,
                @lines = @lines,
                @total = @total OUTPUT;

            SELECT @total AS [@total];
            SELECT @return_value AS [Return Value];
            """)
    }

    @Test("A procedure’s parameters carry the defaults its text declares: catches a parameter with a default shown as required")
    func procedureParameters() {
        var procedure = module("P", "Find", definition: "CREATE PROCEDURE dbo.Find @term nvarchar(50), @limit int = 10\nAS SELECT 1")
        procedure.parameters = [Module.Parameter(id: 1, name: "@term", sqlType: "nvarchar(50)", isOutput: false, hasDefault: false, defaultValue: nil, isReadOnly: false, baseType: "nvarchar"),
                                Module.Parameter(id: 2, name: "@limit", sqlType: "int", isOutput: false, hasDefault: false, defaultValue: nil, isReadOnly: false, baseType: "int")]
        let parameters = SQLServerDMLScripts.parameters(of: procedure)
        #expect(parameters.map(\.hasDefault) == [false, true] && parameters[1].defaultValue == "10" && parameters[0].typeName == "nvarchar(50)")
    }
}
