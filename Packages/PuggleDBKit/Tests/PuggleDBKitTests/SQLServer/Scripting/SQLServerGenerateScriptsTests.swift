import Foundation
import Testing
@testable import PuggleDBKit

/// Generate Scripts end to end, through a scripted session: dependency order, phases, rows as multi-row INSERTs,
/// history tables brought along, built-in schemas left out quietly, notes, progress, streaming and cancelling; then
/// View Dependencies and the chooser’s list of objects.
@Suite("SQL Server Generate Scripts", .timeLimit(.minutes(1)))
struct SQLServerGenerateScriptsTests {
    typealias Catalog = ScriptingCatalog

    private static func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: "shop", schema: "dbo", name: name) }

    /// A small shop: customers and orders with a foreign key and a trigger, a view and a procedure on them, a
    /// system-versioned table with its history, a schema, a user and a role.
    private static var shop: [ScriptingAnswer] {
        var answers = [ScriptingResponder.allFeatures]
        func object(_ id: Int, _ name: String, _ type: String, parent: Int? = nil) -> [String: String?] {
            ["object_id": String(id), "schema_name": "dbo", "name": name, "type": type, "parent_id": parent.map(String.init),
             "parent_schema": parent == nil ? nil : "dbo", "parent_name": parent == nil ? nil : "Orders"]
        }
        answers.append(ScriptingAnswer(Catalog.dependencyObjects, [object(10, "Customers", "U "), object(11, "Orders", "U "), object(12, "v_orders", "V "),
                                                                   object(13, "p", "P "), object(14, "Accounts", "U "), object(15, "AccountsHistory", "U "),
                                                                   object(16, "trg_Orders", "TR", parent: 11)]))
        answers.append(ScriptingAnswer(Catalog.dependencyReferences, [["referencing_id": "12", "referenced_id": "11", "is_schema_bound_reference": "0"],
                                                                      ["referencing_id": "12", "referenced_id": "10", "is_schema_bound_reference": "0"],
                                                                      ["referencing_id": "13", "referenced_id": "12", "is_schema_bound_reference": "0"]]))
        answers.append(ScriptingAnswer("d.is_ambiguous = 0", [["referencing_id": "13", "referenced_schema_name": "dbo", "referenced_entity_name": "Missing"]]))
        answers.append(ScriptingAnswer(Catalog.dependencyHistory, [["object_id": "14", "history_table_id": "15"]]))
        answers.append(ScriptingAnswer(Catalog.dependencyForeignKeys, [["parent_object_id": "11", "referenced_object_id": "10"]]))
        answers += Catalog.table("Customers", id: 10, columns: [Catalog.column(1, "CustomerID", "int", nullable: false, identity: true),
                                                                Catalog.column(2, "Name", "nvarchar", length: 200)], primaryKey: "PK_Customers")
        answers += Catalog.table("Orders", id: 11, columns: [Catalog.column(1, "OrderID", "int", nullable: false), Catalog.column(2, "CustomerID", "int")],
                                 primaryKey: "PK_Orders", extra: [
                                    ScriptingAnswer(Catalog.foreignKeys, [["object_id": "40", "name": "FK_Orders_Customers", "is_system_named": "0", "is_disabled": "0",
                                                                           "is_not_trusted": "0", "is_not_for_replication": "0", "delete_referential_action": "0",
                                                                           "update_referential_action": "0", "referenced_schema": "dbo", "referenced_table": "Customers"]]),
                                    ScriptingAnswer(Catalog.foreignKeyColumns, [["constraint_object_id": "40", "column_name": "CustomerID", "referenced_column": "CustomerID"]]),
                                    ScriptingAnswer(Catalog.triggers, [["object_id": "16", "name": "trg_Orders", "is_disabled": "0", "is_instead_of_trigger": "0",
                                                                        "definition": "CREATE TRIGGER dbo.trg_Orders ON dbo.Orders AFTER INSERT AS SET NOCOUNT ON;",
                                                                        "uses_ansi_nulls": "1", "uses_quoted_identifier": "1"]]),
                                 ])
        var from = Catalog.column(2, "ValidFrom", "datetime2", length: 8, precision: 27, scale: 7, nullable: false)
        from["generated_always_type"] = "1"
        var to = Catalog.column(3, "ValidTo", "datetime2", length: 8, precision: 27, scale: 7, nullable: false)
        to["generated_always_type"] = "2"
        answers += Catalog.table("Accounts", id: 14, columns: [Catalog.column(1, "ID", "int", nullable: false), from, to], primaryKey: "PK_Accounts",
                                 header: ["temporal_type": "2", "history_schema": "dbo", "history_name": "AccountsHistory", "period_start": "ValidFrom",
                                          "period_end": "ValidTo"])
        answers += Catalog.table("AccountsHistory", id: 15, columns: [Catalog.column(1, "ID", "int", nullable: false),
                                                                      Catalog.column(2, "ValidFrom", "datetime2", length: 8, precision: 27, scale: 7, nullable: false),
                                                                      Catalog.column(3, "ValidTo", "datetime2", length: 8, precision: 27, scale: 7, nullable: false)],
                                 header: ["temporal_type": "1"])
        for (name, id, definition) in [("v_orders", "12", "CREATE VIEW dbo.v_orders AS SELECT o.OrderID, c.Name FROM dbo.Orders AS o JOIN dbo.Customers AS c ON c.CustomerID = o.CustomerID"),
                                       ("p", "13", "CREATE PROCEDURE dbo.p AS SELECT * FROM dbo.v_orders; SELECT * FROM dbo.Missing;")] {
            answers.append(ScriptingAnswer(Catalog.module, scope: Catalog.scope(name), [["object_id": id, "type": name == "p" ? "P " : "V ", "schema_name": "dbo",
                                                                                         "name": name, "definition": definition, "uses_ansi_nulls": "1",
                                                                                         "uses_quoted_identifier": "1"]]))
        }
        answers.append(ScriptingAnswer(Catalog.columns, scope: Catalog.scope("v_orders"), [Catalog.column(1, "OrderID", "int"), Catalog.column(2, "Name", "nvarchar", length: 200)]))
        answers.append(ScriptingAnswer("FROM sys.schemas AS s WHERE s.name = N'sales'", [["schema_id": "5", "name": "sales", "owner": "ana"]]))
        answers.append(ScriptingAnswer("LEFT JOIN sys.certificates AS c ON c.sid = dp.sid", scope: "dp.name = N'ana'",
                                       [["principal_id": "5", "type": "S", "authentication_type": "0", "is_fixed_role": "0"]]))
        answers.append(ScriptingAnswer("rm.member_principal_id = DATABASE_PRINCIPAL_ID", scope: "dp.name = N'ana'", [["name": "readers"]]))
        answers.append(ScriptingAnswer("LEFT JOIN sys.certificates AS c ON c.sid = dp.sid", scope: "dp.name = N'readers'",
                                       [["principal_id": "6", "type": "R", "authentication_type": "0", "is_fixed_role": "0", "owner": "dbo"]]))
        answers.append(ScriptingAnswer("rm.role_principal_id = DATABASE_PRINCIPAL_ID", scope: "dp.name = N'readers'", [["name": "ana"]]))
        answers.append(ScriptingAnswer("FROM [dbo].[Customers] ", [["c1": "1", "c2": "Ana"], ["c1": "2", "c2": "O'Brien"]]))
        answers.append(ScriptingAnswer("FROM [dbo].[Orders] ", [["c1": "10", "c2": "1"]]))
        answers.append(ScriptingAnswer("FROM [dbo].[Accounts] ", [["c1": "5"]]))
        return answers
    }

    private static var targets: [RelationalDefinitionTarget] {
        [.routine(RelationalRoutine(database: "shop", schema: "dbo", name: "p", kind: .procedure)), .object(ref("v_orders"), .view),
         .object(ref("Orders"), .table), .object(ref("Customers"), .table), .schema(database: "shop", name: "sales"), .schema(database: "shop", name: "dbo"),
         SQLServerScriptTargetKind.role.target(database: "shop", name: "readers"), SQLServerScriptTargetKind.user.target(database: "shop", name: "ana"),
         .object(ref("Accounts"), .table)]
    }

    @Test("Objects come in creation order, in phases (creates, memberships, rows, foreign keys, triggers), history tables brought along and dbo left out quietly: catches a view before its table or rows that fire triggers")
    func schemaAndData() async throws {
        let session = ScriptingResponder.session(Self.shop)
        let reports = LockedValue<[TransferProgress]>([])
        let options = RelationalScriptOptions(data: .schemaAndData, rowsPerInsert: 1)
        let script = try await scripting(session).scriptObjects(Self.targets, options: options, session: session) { progress in
            reports.set(reports.value + [progress])
        }
        #expect(script.hasPrefix("SET ANSI_NULLS ON;\nSET QUOTED_IDENTIFIER ON;\nGO\n"))
        #expect(script.containsInOrder([
            "-- “dbo.p” refers to “dbo.Missing”, which isn’t in the database.",
            "CREATE USER [ana] WITHOUT LOGIN;",
            "CREATE ROLE [readers];",
            "CREATE SCHEMA [sales] AUTHORIZATION [ana];",
            "CREATE TABLE [dbo].[AccountsHistory] (",
            "CREATE TABLE [dbo].[Accounts] (",
            "WITH (SYSTEM_VERSIONING = ON (HISTORY_TABLE = [dbo].[AccountsHistory]));",
            "CREATE TABLE [dbo].[Customers] (",
            "CREATE TABLE [dbo].[Orders] (",
            "CREATE VIEW dbo.v_orders AS",
            "CREATE PROCEDURE dbo.p AS",
            "ALTER ROLE [readers] ADD MEMBER [ana];",
            "INSERT INTO [dbo].[Accounts] ([ID]) VALUES\n    (5);",
            "SET IDENTITY_INSERT [dbo].[Customers] ON;",
            "INSERT INTO [dbo].[Customers] ([CustomerID], [Name]) VALUES\n    (1, N'Ana');",
            "INSERT INTO [dbo].[Customers] ([CustomerID], [Name]) VALUES\n    (2, N'O''Brien');",
            "SET IDENTITY_INSERT [dbo].[Customers] OFF;",
            "INSERT INTO [dbo].[Orders] ([OrderID], [CustomerID]) VALUES\n    (10, 1);",
            "ALTER TABLE [dbo].[Orders] ADD CONSTRAINT [FK_Orders_Customers] FOREIGN KEY ([CustomerID])",
            "CREATE TRIGGER dbo.trg_Orders ON dbo.Orders AFTER INSERT AS SET NOCOUNT ON;",
        ]))
        #expect(!script.contains("CREATE SCHEMA [dbo]") && !script.contains("“dbo”"))
        #expect(script.components(separatedBy: "ALTER ROLE [readers] ADD MEMBER [ana];").count == 2)
        #expect(!script.contains("INSERT INTO [dbo].[AccountsHistory]") && !script.contains("INSERT INTO [dbo].[v_orders]"))
        let last = try #require(reports.value.last)
        #expect(last.documents == 12 && last.expectedDocuments == 12 && reports.value.count == 12)
        #expect(session.calls.allSatisfy { $0.database == "shop" } && !session.sentSQL.contains { $0.hasPrefix("USE ") })
    }

    @Test("A script handed over a piece at a time joins to the same text as the whole one: catches a streamed dump that differs, or one held whole")
    func streaming() async throws {
        let session = ScriptingResponder.session(Self.shop)
        let options = RelationalScriptOptions(data: .schemaAndData, rowsPerInsert: 1)
        let whole = try await scripting(session).scriptObjects(Self.targets, options: options, session: session) { _ in }
        let pieces = LockedValue<[String]>([])
        try await scripting(session).scriptObjects(Self.targets, options: options, session: session, progress: { _ in }, write: { piece in
            pieces.set(pieces.value + [piece])
        })
        #expect(pieces.value.joined() == whole && pieces.value.count > 3)
        #expect(pieces.value.contains { $0.hasPrefix("\nINSERT INTO [dbo].[Customers]") || $0.hasPrefix("\nSET IDENTITY_INSERT [dbo].[Customers] ON;") })
    }

    @Test("Rows alone go in foreign-key order, without definitions: catches orders loaded before the customers they point at")
    func dataOnly() async throws {
        let session = ScriptingResponder.session(Self.shop)
        let script = try await SQLServerScripting.generateScript([.object(Self.ref("Orders"), .table), .object(Self.ref("Customers"), .table)],
                                                                 options: RelationalScriptOptions(data: .dataOnly), server: ScriptingServers.sql2022, session: session)
        #expect(script.containsInOrder(["INSERT INTO [dbo].[Customers] ([CustomerID], [Name]) VALUES\n    (1, N'Ana'),\n    (2, N'O''Brien');",
                                        "INSERT INTO [dbo].[Orders]"]))
        #expect(!script.contains("CREATE ") && !script.contains("SET ANSI_NULLS"))
    }

    @Test("A vector column, which SQL Server 2025 keeps on varbinary’s system type, scripts as vector and its rows are read as text, and sql_variant rows of different types share one VALUES list: catches a vector converted to bytes, which the server refuses")
    func vectorsAndVariants() async throws {
        var vector = Catalog.column(2, "Embedding", "vector", length: 20)
        vector["system_type_name"] = "varbinary"
        vector["vector_dimensions"] = "3"
        vector["vector_base_type_desc"] = "float32"
        var answers = [ScriptingResponder.allFeatures]
        answers += Catalog.table("Docs", id: 10, columns: [Catalog.column(1, "ID", "int", nullable: false), vector, Catalog.column(3, "Anything", "sql_variant", length: 8016)],
                                 primaryKey: "PK_Docs")
        answers.append(ScriptingAnswer("FROM [dbo].[Docs] ", [
            ["c1": "1", "c2": "[0.5,-1,2.25]", "c3": "42.5", "c4": "decimal", "c5": "5", "c6": "1", "c7": "5"],
            ["c1": "2", "c2": nil, "c3": "variant text", "c4": "nvarchar", "c5": "0", "c6": "0", "c7": "40"],
        ]))
        let session = ScriptingResponder.session(server: ScriptingServers.sql2025, answers)
        let script = try await SQLServerScripting.generateScript([.object(Self.ref("Docs"), .table)], options: RelationalScriptOptions(data: .schemaAndData, rowsPerInsert: 2),
                                                                 server: ScriptingServers.sql2025, session: session)
        #expect(script.contains("[Embedding] vector(3) NULL"))
        #expect(session.sentSQL.contains { $0.contains("CONVERT(nvarchar(max), [Embedding])") } && !session.sentSQL.contains { $0.contains("CAST([Embedding] AS varbinary") })
        #expect(script.contains("(1, N'[0.5,-1,2.25]', CAST(CAST(42.5 AS decimal(5, 1)) AS sql_variant)),\n    (2, NULL, CAST(CAST(N'variant text' AS nvarchar(20)) AS sql_variant));"))
    }

    @Test("The computed order lists what’s used first and notes missing references: catches a sheet showing an order the script won’t follow")
    func order() async throws {
        let session = ScriptingResponder.session(Self.shop)
        let order = try await SQLServerScripting.order(Self.targets, session: session)
        #expect(order.targets.map(\.name) == ["ana", "readers", "sales", "AccountsHistory", "Accounts", "Customers", "Orders", "v_orders", "p"])
        #expect(order.notes == ["“dbo.p” refers to “dbo.Missing”, which isn’t in the database."])
    }

    @Test("Objects are grouped by database as the server compares its names: under a binary collation two databases whose names differ only in how an accent is written are two, under the usual collations names that differ only in case are one: catches one twin’s objects ordered by the other’s dependencies")
    func groupsByDatabaseName() {
        let names = ["caf\u{E9}", "cafe\u{301}"]
        var binaryServer = ServerAdminTest.sql2022
        binaryServer.collation = "Latin1_General_100_BIN2"
        let binary = ScriptedRelationalSession(dialect: SQLServerDialect(server: binaryServer)) { _, _, _ in [] }
        let twins = names.map { RelationalDefinitionTarget.object(RelationalObjectRef(database: $0, schema: "dbo", name: "t"), .table) }
        let groups = SQLServerScriptGenerator.group(twins, session: binary)
        #expect(groups.count == 2 && zip(groups, names).allSatisfy { ScalarName.same($0.0 ?? "", $1) && $0.1.count == 1 }, "\(groups.map { $0.0 ?? "" })")

        let usual = ScriptedRelationalSession(dialect: SQLServerDialect(server: ServerAdminTest.sql2022)) { _, _, _ in [] }
        let cased = [RelationalDefinitionTarget.object(RelationalObjectRef(database: "Shop", schema: "dbo", name: "a"), .table),
                     .object(RelationalObjectRef(database: "shop", schema: "dbo", name: "b"), .table)]
        #expect(SQLServerScriptGenerator.group(cased, session: usual).map { [$0.0 ?? ""] + $0.1.map(\.name) } == [["Shop", "a", "b"]])
    }

    @Test("Cancelling stops the script with CancellationError: catches a dump that can’t be stopped")
    func cancelling() async throws {
        let session = ScriptingResponder.session(Self.shop)
        let task = Task { try await SQLServerScripting.generateScript(Self.targets, options: RelationalScriptOptions(data: .schemaAndData), server: ScriptingServers.sql2022, session: session) }
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test("An object that can’t be scripted becomes a comment and the rest goes on: catches one encrypted procedure stopping a whole dump")
    func unscriptable() async throws {
        let answers = [ScriptingResponder.allFeatures,
                       ScriptingAnswer(Catalog.module, scope: Catalog.scope("hidden"), [["object_id": "1", "type": "P ", "schema_name": "dbo", "name": "hidden"]])]
            + Catalog.table("Customers", id: 10, columns: [Catalog.column(1, "CustomerID", "int", nullable: false)])
        let session = ScriptingResponder.session(answers)
        let script = try await SQLServerScripting.generateScript([.routine(RelationalRoutine(database: "shop", schema: "dbo", name: "hidden", kind: .procedure)),
                                                                  .object(Self.ref("Customers"), .table)],
                                                                 options: RelationalScriptOptions(), server: ScriptingServers.sql2022, session: session)
        #expect(script.containsInOrder(["-- “dbo.hidden” is encrypted (WITH ENCRYPTION)", "CREATE TABLE [dbo].[Customers]"]))
    }

    // MARK: Dependencies and the chooser

    @Test("Dependencies list what an object uses and what uses it, with a note on dynamic SQL: catches a table’s foreign keys or triggers missing from its dependents")
    func dependencies() async throws {
        let answers = [ScriptingAnswer("SELECT @id AS id WHERE @id IS NOT NULL;", [["id": "11"]]),
                       ScriptingAnswer("d.referenced_database_name, d.referenced_schema_name, d.referenced_entity_name\nFROM sys.sql_expression_dependencies AS d\nLEFT JOIN",
                                       [["type": "FN", "schema_name": "dbo", "name": "fn_tax", "object_id": "20"],
                                        ["type": nil, "name": nil, "referenced_database_name": "archive", "referenced_schema_name": "dbo", "referenced_entity_name": "OldOrders"]]),
                       ScriptingAnswer("FROM sys.foreign_keys AS fk JOIN sys.objects AS o ON o.object_id = fk.referenced_object_id",
                                       [["type": "U ", "schema_name": "dbo", "name": "Customers", "object_id": "10"]]),
                       ScriptingAnswer("FROM sys.columns AS c JOIN sys.types AS tp ON tp.user_type_id = c.user_type_id\nWHERE c.object_id = @id AND tp.is_user_defined = 1",
                                       [["schema_name": "dbo", "name": "Money"]]),
                       ScriptingAnswer("JOIN sys.objects AS o ON o.object_id = CASE WHEN r.type IN ('C', 'D')",
                                       [["type": "V ", "schema_name": "dbo", "name": "v_orders", "object_id": "12"]]),
                       ScriptingAnswer("FROM sys.foreign_keys AS fk JOIN sys.objects AS o ON o.object_id = fk.parent_object_id",
                                       [["type": "U ", "schema_name": "dbo", "name": "OrderLines", "object_id": "17"],
                                        ["type": "TR", "schema_name": "dbo", "name": "trg_Orders", "object_id": "16", "parent_schema": "dbo", "parent_name": "Orders"]])]
        let session = ScriptingResponder.session(answers)
        let found = try await scripting(session).dependencies(of: .object(Self.ref("Orders"), .table), session: session)
        #expect(found.uses == [.routine(RelationalRoutine(database: "shop", schema: "dbo", name: "fn_tax", routineID: "20", kind: .function, language: "SQL")),
                               SQLServerScriptTargetKind.object.target(database: "archive", schema: "dbo", name: "OldOrders"),
                               .object(Self.ref("Customers"), .table),
                               SQLServerScriptTargetKind.type.target(database: "shop", schema: "dbo", name: "Money")])
        #expect(found.usedBy == [.object(Self.ref("v_orders"), .view), .object(Self.ref("OrderLines"), .table), .trigger(Self.ref("Orders"), "trg_Orders")])
        #expect(found.note?.contains("dynamic SQL") == true)
    }

    @Test("The chooser lists a database’s objects by group in creation order, built-in schemas and principals left out by the server’s rules: catches dbo offered for scripting")
    func scriptableObjects() async throws {
        let answers = [ScriptingAnswer("o.type IN ('U', 'V', 'P', 'PC'", [["type": "U ", "schema_name": "dbo", "name": "Orders", "object_id": "11"],
                                                                         ["type": "P ", "schema_name": "dbo", "name": "p", "object_id": "13"],
                                                                         ["type": "SO", "schema_name": "dbo", "name": "Numbers", "object_id": "18"]]),
                       ScriptingAnswer("FROM sys.schemas AS s WHERE s.schema_id BETWEEN 5 AND 16383", [["name": "sales"]]),
                       ScriptingAnswer("FROM sys.database_principals AS dp", [["name": "ana", "type": "S"], ["name": "readers", "type": "R"]]),
                       ScriptingAnswer("tp.is_table_type FROM sys.types AS tp WHERE tp.is_user_defined = 1 ORDER BY", [["schema_name": "dbo", "name": "Lines", "is_table_type": "1"]]),
                       ScriptingAnswer("FROM sys.triggers AS tr WHERE tr.parent_class = 0", [["name": "audit"]])]
        let session = ScriptingResponder.session(answers)
        let objects = try await SQLServerScripting.scriptableObjects(in: "shop", session: session)
        #expect(objects.map(\.group) == [.users, .roles, .schemas, .tableTypes, .sequences, .tables, .procedures, .databaseTriggers])
        #expect(objects.map(\.displayName) == ["ana", "readers", "sales", "dbo.Lines", "dbo.Numbers", "dbo.Orders", "dbo.p", "audit"])
        #expect(objects[5].target == .object(Self.ref("Orders"), .table) && SQLServerScriptableObject.Group.tableTypes.title == "Table Types")
    }
}
