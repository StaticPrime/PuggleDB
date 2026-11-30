import Foundation
import Testing
@testable import PuggleDBKit

/// Script As end to end, through a scripted session: what each target offers, the catalog reads each kind makes (in
/// the object’s own database, never with USE), and the scripts they come back as.
@Suite("SQL Server Script As", .timeLimit(.minutes(1)))
struct SQLServerScriptAsTests {
    typealias Catalog = ScriptingCatalog
    private let orders = RelationalObjectRef(database: "shop", schema: "dbo", name: "Orders")

    private var ordersAnswers: [ScriptingAnswer] {
        [ScriptingResponder.allFeatures]
            + Catalog.table("Orders", columns: [Catalog.column(1, "OrderID", "int", nullable: false, identity: true),
                                                 Catalog.column(2, "Note", "nvarchar", length: 400)], primaryKey: "PK_Orders",
                            extra: [ScriptingAnswer(Catalog.properties, [["class": "1", "major_id": "100", "minor_id": "0", "name": "MS_Description",
                                                                          "value": "Customer orders"]])])
    }

    // MARK: Kinds

    @Test("Each target offers the script kinds that apply, CREATE OR ALTER only where the server has it: catches ALTER offered for a table or EXECUTE for a view")
    func kinds() {
        let dialect = SQLServerDialect(server: ScriptingServers.sql2022)
        #expect(dialect.scriptKinds(for: .object(orders, .table)) == [.create, .drop, .dropAndCreate, .select, .insert, .update, .delete])
        #expect(dialect.scriptKinds(for: .object(orders, .view)) == [.create, .alter, .createOrAlter, .drop, .dropAndCreate, .select, .insert, .update, .delete])
        let procedure = RelationalRoutine(database: "shop", schema: "dbo", name: "p", kind: .procedure)
        #expect(dialect.scriptKinds(for: .routine(procedure)).last == .execute)
        #expect(dialect.scriptKinds(for: .routine(RelationalRoutine(database: "shop", schema: "dbo", name: "f", kind: .tableFunction))).last == .select)
        #expect(dialect.scriptKinds(for: .object(orders, .sequence)) == [.create, .alter, .drop, .dropAndCreate])
        #expect(dialect.scriptKinds(for: .other(kind: "login", database: nil, schema: nil, name: "pug", parent: nil)) == [.create, .drop, .dropAndCreate])
        #expect(dialect.scriptKinds(for: .other(kind: "column", database: "shop", schema: "dbo", name: "Note", parent: orders)) == [.create, .drop])
        #expect(dialect.scriptKinds(for: .other(kind: "job", database: nil, schema: nil, name: "nightly", parent: nil)).isEmpty)
        #expect(dialect.scriptKinds(for: .other(kind: "index", database: "shop", schema: "dbo", name: "IX", parent: orders)) == [.create, .drop, .dropAndCreate])
        #expect(SQLServerDialect(server: ScriptingServers.sql2016).scriptKinds(for: .trigger(orders, "trg")).contains(.createOrAlter))
        #expect(!SQLServerDialect(server: ScriptingServers.sql2016RTM).scriptKinds(for: .trigger(orders, "trg")).contains(.createOrAlter))
    }

    // MARK: Tables

    @Test("A table’s CREATE reads its catalog in its own database and starts with USE when asked: catches a script run in the wrong database")
    func tableCreate() async throws {
        let session = ScriptingResponder.session(ordersAnswers)
        let script = try await scripting(session).script(.create, for: .object(orders, .table), options: RelationalScriptOptions(includeUse: true), session: session)
        #expect(script == """
            USE [shop];
            GO

            SET ANSI_NULLS ON;
            SET QUOTED_IDENTIFIER ON;
            GO

            CREATE TABLE [dbo].[Orders] (
                [OrderID] int IDENTITY(1, 1) NOT NULL,
                [Note] nvarchar(200) NULL,
                CONSTRAINT [PK_Orders] PRIMARY KEY CLUSTERED ([OrderID])
            );
            GO

            EXEC sys.sp_addextendedproperty @name = N'MS_Description', @value = N'Customer orders', @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'Orders';
            GO

            """)
        #expect(session.calls.allSatisfy { $0.database == "shop" && !$0.isDedicated } && !session.sentSQL.contains { $0.contains("USE ") })
    }

    @Test("Azure SQL Database never gets USE, even when asked: catches a script that fails on Azure’s one-database connections")
    func azureNoUse() async throws {
        let session = ScriptingResponder.session(server: ScriptingServers.azure, ordersAnswers)
        let script = try await scripting(session).script(.create, for: .object(orders, .table), options: RelationalScriptOptions(includeUse: true), session: session)
        #expect(!script.contains("USE ") && script.contains("CREATE TABLE [dbo].[Orders]"))
    }

    @Test("DROP and CREATE drops first, and a table that isn’t there says so in a sentence: catches a raw empty script for a dropped table")
    func tableDropAndMissing() async throws {
        let session = ScriptingResponder.session(ordersAnswers)
        let script = try await scripting(session).script(.dropAndCreate, for: .object(orders, .table), options: RelationalScriptOptions(), session: session)
        #expect(script.hasPrefix("DROP TABLE [dbo].[Orders];\nGO\n\nSET ANSI_NULLS ON;"))
        let missing = RelationalObjectRef(database: "shop", schema: "dbo", name: "Gone")
        let error = await #expect(throws: SQLServerScriptingError.self) {
            try await scripting(session).script(.create, for: .object(missing, .table), options: RelationalScriptOptions(), session: session)
        }
        #expect(error?.reason == .notFound && error?.message == "The table “dbo.Gone” isn’t in the database “shop” any more. Refresh the explorer and try again.")
        await #expect(throws: SQLServerScriptingError.self) {
            try await scripting(session).script(.alter, for: .object(orders, .table), options: RelationalScriptOptions(), session: session)
        }
    }

    @Test("A table’s SELECT, INSERT, UPDATE and DELETE come from its columns: catches templates built without reading the table")
    func tableTemplates() async throws {
        let session = ScriptingResponder.session(ordersAnswers)
        let insert = try await scripting(session).script(.insert, for: .object(orders, .table), options: RelationalScriptOptions(), session: session)
        #expect(insert == "INSERT INTO [dbo].[Orders] (\n    [Note]\n)\nVALUES (\n    <Note, nvarchar(200),>\n);\nGO\n")
        let select = try await SQLServerScripting.selectTopSQL(orders, rows: 1000, server: ScriptingServers.sql2022, session: session)
        #expect(select == "SELECT TOP (1000) [OrderID], [Note]\nFROM [shop].[dbo].[Orders];")
    }

    // MARK: Modules

    private var procedureAnswers: [ScriptingAnswer] {
        [ScriptingResponder.allFeatures,
         ScriptingAnswer(Catalog.module, scope: Catalog.scope("Ship"), [["object_id": "200", "type": "P ", "schema_name": "dbo", "name": "Ship",
                                                                          "definition": "CREATE PROCEDURE dbo.Ship @id int AS SELECT @id;", "uses_ansi_nulls": "1",
                                                                          "uses_quoted_identifier": "1"]]),
         ScriptingAnswer(Catalog.parameters, scope: Catalog.scope("Ship"), [["parameter_id": "1", "name": "@id", "type_name": "int", "type_schema": "sys",
                                                                              "is_user_defined": "0", "max_length": "4", "precision": "10", "scale": "0",
                                                                              "is_output": "0", "has_default_value": "0", "is_readonly": "0"]]),
         ScriptingAnswer(Catalog.permissions, scope: Catalog.scope("Ship"), [["state": "G", "permission_name": "EXECUTE", "grantee": "app"]])]
    }

    @Test("A procedure scripts with its SET lines, its permissions when asked, as ALTER and as EXECUTE: catches a module scripted without its settings")
    func procedure() async throws {
        let session = ScriptingResponder.session(procedureAnswers)
        let routine = RelationalDefinitionTarget.routine(RelationalRoutine(database: "shop", schema: "dbo", name: "Ship", kind: .procedure))
        let create = try await scripting(session).script(.create, for: routine, options: RelationalScriptOptions(includePermissions: true), session: session)
        #expect(create == "SET ANSI_NULLS ON;\nSET QUOTED_IDENTIFIER ON;\nGO\n\nCREATE PROCEDURE dbo.Ship @id int AS SELECT @id;\nGO\n\nGRANT EXECUTE ON [dbo].[Ship] TO [app];\nGO\n")
        let alter = try await scripting(session).script(.alter, for: routine, options: RelationalScriptOptions(), session: session)
        #expect(alter.contains("ALTER PROCEDURE dbo.Ship @id int AS SELECT @id;") && !alter.contains("GRANT"))
        let execute = try await scripting(session).script(.execute, for: routine, options: RelationalScriptOptions(), session: session)
        #expect(execute.contains("DECLARE @id int;") && execute.contains("EXECUTE @RC = [dbo].[Ship]\n    @id = @id;"))
        let drop = try await scripting(session).script(.drop, for: routine, options: RelationalScriptOptions(checkExistence: true), session: session)
        #expect(drop == "DROP PROCEDURE IF EXISTS [dbo].[Ship];\nGO\n")
        let parameters = try await SQLServerScripting.procedureParameters(of: routine, session: session)
        #expect(parameters == [SQLServerProcedureParameter(name: "@id", typeName: "int")])
    }

    @Test("ALTER of an indexed view makes its indexes again, since ALTER VIEW drops them: catches an indexed view losing its index")
    func indexedViewAlter() async throws {
        let view = "v_totals"
        let answers = [ScriptingResponder.allFeatures,
                       ScriptingAnswer(Catalog.module, scope: Catalog.scope(view), [["object_id": "300", "type": "V ", "schema_name": "dbo", "name": view,
                                                                                     "definition": "CREATE VIEW dbo.v_totals WITH SCHEMABINDING AS SELECT 1 AS a",
                                                                                     "uses_ansi_nulls": "1", "uses_quoted_identifier": "1"]]),
                       ScriptingAnswer(Catalog.columns, scope: Catalog.scope(view), [Catalog.column(1, "a", "int")]),
                       ScriptingAnswer(Catalog.indexes, scope: Catalog.scope(view), [["index_id": "1", "name": "CIX_totals", "type": "1", "is_unique": "1",
                                                                                      "is_primary_key": "0", "is_unique_constraint": "0", "data_space": "PRIMARY",
                                                                                      "data_space_type": "FG"]]),
                       ScriptingAnswer(Catalog.indexColumns, scope: Catalog.scope(view), [["index_id": "1", "name": "a", "key_ordinal": "1"]])]
        let session = ScriptingResponder.session(answers)
        let alter = try await scripting(session).script(.alter, for: .object(RelationalObjectRef(database: "shop", schema: "dbo", name: view), .view),
                                                                      options: RelationalScriptOptions(), session: session)
        #expect(alter.containsInOrder(["ALTER VIEW dbo.v_totals WITH SCHEMABINDING AS SELECT 1 AS a\nGO", "CREATE UNIQUE CLUSTERED INDEX [CIX_totals] ON [dbo].[v_totals] ([a]);"]))
    }

    // MARK: Other objects

    @Test("A SQL login scripts with a password to fill in, its SID, defaults, state and roles, read in master: catches a password hash or a real password in a script")
    func login() async throws {
        let answers = [ScriptingResponder.allFeatures,
                       ScriptingAnswer("LEFT JOIN sys.sql_logins AS sl", [["principal_id": "300", "type": "S", "is_disabled": "1", "default_database_name": "shop",
                                                                           "default_language_name": "us_english", "is_fixed_role": "0", "is_policy_checked": "1",
                                                                           "is_expiration_checked": "0", "sid": "0xA1B2"]]),
                       ScriptingAnswer("rm.member_principal_id = SUSER_ID", [["name": "dbcreator"]])]
        let session = ScriptingResponder.session(answers)
        let script = try await scripting(session).script(.create, for: SQLServerScriptTargetKind.login.target(database: nil, name: "pug"),
                                                                       options: RelationalScriptOptions(), session: session)
        #expect(script.contains("-- SQL Server never shows passwords: fill in the password (Specify Values) before running this.\n"
                                + "CREATE LOGIN [pug] WITH PASSWORD = N'<password, sysname,>', SID = 0xA1B2, DEFAULT_DATABASE = [shop], "
                                + "DEFAULT_LANGUAGE = [us_english], CHECK_EXPIRATION = OFF, CHECK_POLICY = ON;"))
        #expect(script.containsInOrder(["ALTER LOGIN [pug] DISABLE;", "ALTER SERVER ROLE [dbcreator] ADD MEMBER [pug];"]))
        #expect(session.calls.allSatisfy { $0.database == "master" })
    }

    @Test("Users script by kind: for a login, without one, contained with a password to fill in, from Microsoft Entra ID: catches a contained user made with a login")
    func users() async throws {
        func script(type: String, authentication: String, login: String?) async throws -> String {
            let answers = [ScriptingResponder.allFeatures,
                           ScriptingAnswer("LEFT JOIN sys.certificates AS c ON c.sid = dp.sid", [["principal_id": "7", "type": type, "authentication_type": authentication,
                                                                                                  "default_schema_name": "sales", "is_fixed_role": "0",
                                                                                                  "login_name": login]]),
                           ScriptingAnswer("rm.member_principal_id = DATABASE_PRINCIPAL_ID", [["name": "db_datareader"]])]
            let session = ScriptingResponder.session(answers)
            return try await scripting(session).script(.create, for: SQLServerScriptTargetKind.user.target(database: "shop", name: "ana"),
                                                                     options: RelationalScriptOptions(), session: session)
        }
        #expect(try await script(type: "S", authentication: "1", login: "ana_login").contains("CREATE USER [ana] FOR LOGIN [ana_login] WITH DEFAULT_SCHEMA = [sales];\nGO\n\nALTER ROLE [db_datareader] ADD MEMBER [ana];"))
        #expect(try await script(type: "S", authentication: "0", login: nil).contains("CREATE USER [ana] WITHOUT LOGIN WITH DEFAULT_SCHEMA = [sales];"))
        #expect(try await script(type: "S", authentication: "2", login: nil).contains("CREATE USER [ana] WITH PASSWORD = N'<password, sysname,>', DEFAULT_SCHEMA = [sales];"))
        #expect(try await script(type: "E", authentication: "4", login: nil).contains("CREATE USER [ana] FROM EXTERNAL PROVIDER WITH DEFAULT_SCHEMA = [sales];"))
    }

    @Test("A schema scripts with its owner, a built-in one refuses in a sentence, and a sequence and an alias type script whole: catches CREATE SCHEMA [dbo]")
    func schemasSequencesTypes() async throws {
        let answers = [ScriptingResponder.allFeatures,
                       ScriptingAnswer("FROM sys.schemas AS s WHERE s.name = N'sales'", [["schema_id": "5", "name": "sales", "owner": "pug"]]),
                       ScriptingAnswer("FROM sys.schemas AS s WHERE s.name = N'dbo'", [["schema_id": "1", "name": "dbo", "owner": "dbo"]]),
                       ScriptingAnswer("FROM sys.sequences AS sq", [["type_name": "bigint", "type_schema": "sys", "is_user_defined": "0", "precision": "19",
                                                                     "start_value": "1", "increment": "1", "minimum_value": "1", "maximum_value": "9223372036854775807",
                                                                     "is_cycling": "0", "is_cached": "1", "cache_size": "50"]]),
                       ScriptingAnswer("tp.is_table_type, tp.is_assembly_type FROM sys.types AS tp", [["user_type_id": "257", "is_table_type": "0", "is_assembly_type": "0"]]),
                       ScriptingAnswer("LEFT JOIN sys.table_types AS tt", [["base_type": "nvarchar", "max_length": "50", "precision": "0", "scale": "0", "is_nullable": "0"]])]
        let session = ScriptingResponder.session(answers)
        let scripting = try PuggleDBKitTests.scripting(session)
        #expect(try await scripting.script(.create, for: .schema(database: "shop", name: "sales"), options: RelationalScriptOptions(), session: session)
            == "CREATE SCHEMA [sales] AUTHORIZATION [pug];\nGO\n")
        let rerunnable = try await scripting.script(.create, for: .schema(database: "shop", name: "sales"), options: RelationalScriptOptions(checkExistence: true), session: session)
        #expect(rerunnable == "IF SCHEMA_ID(N'sales') IS NULL\n    EXEC sys.sp_executesql N'CREATE SCHEMA [sales] AUTHORIZATION [pug];';\nGO\n")
        let builtIn = await #expect(throws: SQLServerScriptingError.self) {
            try await scripting.script(.create, for: .schema(database: "shop", name: "dbo"), options: RelationalScriptOptions(), session: session)
        }
        #expect(builtIn?.reason == .notScriptable)
        let sequence = try await scripting.script(.create, for: .object(RelationalObjectRef(database: "shop", schema: "dbo", name: "OrderNumbers"), .sequence),
                                                  options: RelationalScriptOptions(), session: session)
        #expect(sequence == "CREATE SEQUENCE [dbo].[OrderNumbers]\n    AS bigint\n    START WITH 1\n    INCREMENT BY 1\n    MINVALUE 1\n    MAXVALUE 9223372036854775807\n    NO CYCLE\n    CACHE 50;\nGO\n")
        let alter = try await scripting.script(.alter, for: .object(RelationalObjectRef(database: "shop", schema: "dbo", name: "OrderNumbers"), .sequence),
                                               options: RelationalScriptOptions(), session: session)
        #expect(alter.hasPrefix("ALTER SEQUENCE [dbo].[OrderNumbers]\n    -- RESTART WITH 1\n    INCREMENT BY 1"))
        let type = try await scripting.script(.create, for: SQLServerScriptTargetKind.type.target(database: "shop", schema: "dbo", name: "Phone"),
                                              options: RelationalScriptOptions(checkExistence: true), session: session)
        #expect(type == "IF TYPE_ID(N'[dbo].[Phone]') IS NULL\n    CREATE TYPE [dbo].[Phone] FROM nvarchar(25) NOT NULL;\nGO\n")
    }

    @Test("A kind scripting doesn’t know, or a part without its table, fails with a sentence: catches a crash or an empty script")
    func unknownKinds() async throws {
        let session = ScriptingResponder.session([ScriptingResponder.allFeatures])
        let error = await #expect(throws: SQLServerScriptingError.self) {
            try await scripting(session).script(.create, for: .other(kind: "job", database: nil, schema: nil, name: "nightly", parent: nil),
                                                              options: RelationalScriptOptions(), session: session)
        }
        #expect(error?.message == "PuggleDB can’t script this kind of object (“job”) yet.")
        await #expect(throws: SQLServerScriptingError.self) {
            try await scripting(session).script(.create, for: .other(kind: "statistics", database: "shop", schema: "dbo", name: "st", parent: nil),
                                                              options: RelationalScriptOptions(), session: session)
        }
    }
}

/// The session’s dialect as scripting, which SQL Server’s always is.
func scripting(_ session: ScriptedRelationalSession) throws -> any RelationalScripting {
    try #require(session.dialect as? any RelationalScripting)
}
