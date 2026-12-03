import Foundation
import Testing
@testable import PuggleDBKit

/// Scripting against real SQL Servers: a rich schema scripted from one scratch database and run into another must
/// script the same again; rows must come back exact; change plans, renames and deletes must run and leave what they
/// say. Every suite works in scratch databases of its own, and drops anything server-level it makes.
@Suite("Live: SQL Server scripting", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerScriptingLiveTests {
    // MARK: Helpers

    /// A script’s batches: the text between `GO` lines.
    static func batches(_ script: String) -> [String] {
        var batches: [String] = []
        var current: [Substring] = []
        for line in script.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingCharacters(in: .whitespaces).uppercased() == "GO" {
                let batch = current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !batch.isEmpty { batches.append(batch) }
                current = []
            } else {
                current.append(line)
            }
        }
        let rest = current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !rest.isEmpty { batches.append(rest) }
        return batches
    }

    /// Runs batches in order on one connection to `database` (so SET statements carry over); the first error stops.
    static func run(_ batches: [String], in database: String, session: any SQLServerSession) async throws {
        let connection = try await session.openConnection(to: database)
        do {
            for batch in batches { _ = try await connection.execute(batch) }
        } catch {
            await connection.close()
            throw error
        }
        await connection.close()
    }

    /// Runs a plan’s statements as the structure tab does: on one connection, in one transaction when it says so,
    /// rolled back on the first error.
    static func apply(_ plan: RelationalChangePlan, in database: String, session: any SQLServerSession) async throws {
        let connection = try await session.openConnection(to: database)
        do {
            if plan.runsInTransaction { _ = try await connection.execute("SET XACT_ABORT ON; BEGIN TRANSACTION;") }
            for statement in plan.statements { _ = try await connection.execute(statement) }
            if plan.runsInTransaction { _ = try await connection.execute("COMMIT TRANSACTION;") }
        } catch {
            if plan.runsInTransaction { _ = try? await connection.execute("IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;") }
            await connection.close()
            throw error
        }
        await connection.close()
    }

    static func values(_ sql: String, in database: String, session: any SQLServerSession) async throws -> [RelationalRow] {
        try await session.query(sql, in: database).rows
    }

    static func scripting(_ session: any SQLServerSession) throws -> SQLServerDialect {
        try #require(session.dialect as? SQLServerDialect)
    }

    /// A schema with most of what a database holds: a schema, types, a sequence, tables with every kind of column and
    /// constraint, a system-versioned table, an indexed view, functions, a procedure, a disabled trigger with a firing
    /// order, a synonym, a user, a role, comments and a grant.
    static let richSchema = [
        "CREATE SCHEMA [sales] AUTHORIZATION [dbo];",
        "CREATE TYPE [dbo].[Phone] FROM nvarchar(25) NOT NULL;",
        "CREATE TYPE [sales].[Lines] AS TABLE ([Product] int NOT NULL PRIMARY KEY, [Qty] int NOT NULL DEFAULT ((1)) CHECK ([Qty] > 0));",
        "CREATE SEQUENCE [sales].[OrderNumbers] AS bigint START WITH 1000 INCREMENT BY 10 MINVALUE 1000 NO MAXVALUE CACHE 20;",
        """
        CREATE TABLE [sales].[Customers] (
            [CustomerID] int IDENTITY(10, 5) NOT NULL CONSTRAINT [PK_Customers] PRIMARY KEY CLUSTERED,
            [Name] nvarchar(100) COLLATE Latin1_General_100_CS_AS NOT NULL,
            [Phone] [dbo].[Phone] NULL,
            [Code] varchar(12) NULL,
            [Created] datetime2(3) NOT NULL CONSTRAINT [DF_Customers_Created] DEFAULT (sysutcdatetime()),
            [Active] bit NOT NULL DEFAULT ((1)),
            [Color] nvarchar(20) SPARSE NULL,
            [Props] xml COLUMN_SET FOR ALL_SPARSE_COLUMNS,
            CONSTRAINT [UQ_Customers_Code] UNIQUE NONCLUSTERED ([Code] DESC) WITH (FILLFACTOR = 90)
        );
        """,
        """
        CREATE TABLE [sales].[Orders] (
            [OrderID] bigint NOT NULL CONSTRAINT [DF_Orders_Number] DEFAULT (NEXT VALUE FOR [sales].[OrderNumbers]),
            [CustomerID] int NOT NULL,
            [Quantity] int NOT NULL,
            [Price] decimal(12, 2) NOT NULL,
            [Total] AS ([Quantity] * [Price]) PERSISTED,
            [Note] nvarchar(max) NULL,
            CONSTRAINT [PK_Orders] PRIMARY KEY CLUSTERED ([OrderID]) WITH (DATA_COMPRESSION = PAGE),
            CONSTRAINT [CK_Orders_Quantity] CHECK ([Quantity] > 0)
        );
        """,
        "ALTER TABLE [sales].[Orders] WITH NOCHECK ADD CONSTRAINT [FK_Orders_Customers] FOREIGN KEY ([CustomerID]) REFERENCES [sales].[Customers] ([CustomerID]) ON DELETE CASCADE;",
        "CREATE NONCLUSTERED INDEX [IX_Orders_Customer] ON [sales].[Orders] ([CustomerID]) INCLUDE ([Price]) WHERE ([Quantity] > (1));",
        """
        CREATE TABLE [dbo].[Accounts] (
            [ID] int NOT NULL CONSTRAINT [PK_Accounts] PRIMARY KEY,
            [Balance] money NOT NULL,
            [ValidFrom] datetime2(7) GENERATED ALWAYS AS ROW START HIDDEN NOT NULL,
            [ValidTo] datetime2(7) GENERATED ALWAYS AS ROW END HIDDEN NOT NULL,
            PERIOD FOR SYSTEM_TIME ([ValidFrom], [ValidTo])
        ) WITH (SYSTEM_VERSIONING = ON (HISTORY_TABLE = [dbo].[AccountsHistory], HISTORY_RETENTION_PERIOD = 3 MONTHS));
        """,
        "CREATE VIEW [sales].[v_customer_totals] WITH SCHEMABINDING AS SELECT o.[CustomerID], COUNT_BIG(*) AS [Orders], SUM(o.[Quantity]) AS [Items] FROM [sales].[Orders] AS o GROUP BY o.[CustomerID];",
        "CREATE UNIQUE CLUSTERED INDEX [CIX_v_customer_totals] ON [sales].[v_customer_totals] ([CustomerID]);",
        "CREATE FUNCTION [sales].[fn_tax] (@amount decimal(12, 2)) RETURNS decimal(12, 2) AS BEGIN RETURN @amount * 0.2; END;",
        "CREATE FUNCTION [sales].[fn_orders] (@customer int) RETURNS TABLE AS RETURN (SELECT [OrderID], [Total] FROM [sales].[Orders] WHERE [CustomerID] = @customer);",
        """
        CREATE PROCEDURE [sales].[usp_place]
            @customer int,
            @quantity int = 1,
            @order bigint OUTPUT
        AS
        BEGIN
            SET NOCOUNT ON;
            SET @order = NEXT VALUE FOR [sales].[OrderNumbers];
            INSERT INTO [sales].[Orders] ([OrderID], [CustomerID], [Quantity], [Price]) VALUES (@order, @customer, @quantity, 1);
            RETURN 0;
        END;
        """,
        "CREATE TRIGGER [sales].[trg_Orders_Audit] ON [sales].[Orders] AFTER INSERT, UPDATE AS SET NOCOUNT ON;",
        "DISABLE TRIGGER [sales].[trg_Orders_Audit] ON [sales].[Orders];",
        "EXEC sys.sp_settriggerorder @triggername = N'[sales].[trg_Orders_Audit]', @order = N'First', @stmttype = N'INSERT';",
        "CREATE SYNONYM [dbo].[Clients] FOR [sales].[Customers];",
        "CREATE USER [puggledb_reader] WITHOUT LOGIN WITH DEFAULT_SCHEMA = [sales];",
        "CREATE ROLE [puggledb_readers] AUTHORIZATION [dbo];",
        "ALTER ROLE [puggledb_readers] ADD MEMBER [puggledb_reader];",
        "GRANT SELECT ON [sales].[Customers] TO [puggledb_readers];",
        "GRANT EXECUTE ON [sales].[usp_place] TO [puggledb_readers];",
        "EXEC sys.sp_addextendedproperty @name = N'MS_Description', @value = N'People who buy — and it''s fine', @level0type = N'SCHEMA', @level0name = N'sales', @level1type = N'TABLE', @level1name = N'Customers';",
        "EXEC sys.sp_addextendedproperty @name = N'MS_Description', @value = N'Shown on invoices', @level0type = N'SCHEMA', @level0name = N'sales', @level1type = N'TABLE', @level1name = N'Customers', @level2type = N'COLUMN', @level2name = N'Name';",
    ]

    // MARK: Round trips

    @Test("A rich schema scripted with Generate Scripts and run into another database scripts the same again, object by object: catches DDL the server reads differently")
    func schemaRoundTrip() async throws {
        try await SQLServerLive.withScratchDatabase("scripting_schema_a") { source, sourceName in
            try await Self.run(Self.richSchema, in: sourceName, session: source)
            let dialect = try Self.scripting(source)
            let objects = try await SQLServerScripting.scriptableObjects(in: sourceName, session: source)
            #expect(objects.contains { $0.displayName == "sales.Customers" } && !objects.contains { $0.displayName == "dbo" })
            let options = RelationalScriptOptions(includePermissions: true)
            let script = try await dialect.scriptObjects(objects.map(\.target), options: options, session: source) { _ in }
            try await SQLServerLive.withScratchDatabase("scripting_schema_b") { copy, copyName in
                try await Self.run(Self.batches(script), in: copyName, session: copy)
                let copyObjects = try await SQLServerScripting.scriptableObjects(in: copyName, session: copy)
                #expect(copyObjects.map(\.displayName) == objects.map(\.displayName))
                let again = try await Self.scripting(copy).scriptObjects(copyObjects.map(\.target), options: options, session: copy) { _ in }
                #expect(again == script)
                for (original, copied) in zip(objects, copyObjects) {
                    for kind in dialect.scriptKinds(for: original.target) where kind != .execute {
                        let first = try await dialect.script(kind, for: original.target, options: options, session: source)
                        let second = try await Self.scripting(copy).script(kind, for: copied.target, options: options, session: copy)
                        #expect(first == second, "\(kind.displayName) of \(original.displayName) differs")
                    }
                }
            }
        }
    }

    @Test("Rows scripted as INSERTs come back exact: every common type, identities, NULLs, quotes, a backslash before a line break, long text, spatial SRIDs: catches values changed by the round trip")
    func dataRoundTrip() async throws {
        let table = """
            CREATE TABLE [dbo].[Everything] (
                [ID] int IDENTITY(1, 1) NOT NULL PRIMARY KEY,
                [Text] nvarchar(max) NULL, [Latin] varchar(50) COLLATE Latin1_General_100_CI_AS NULL, [Fixed] char(4) NULL,
                [Exact] decimal(38, 10) NULL, [Cash] money NULL, [Approx] float NULL, [Small] real NULL, [Flag] bit NULL, [Tiny] tinyint NULL, [Big] bigint NULL,
                [Old] datetime NULL, [Minute] smalldatetime NULL, [Precise] datetime2(7) NULL, [Zoned] datetimeoffset(7) NULL, [Day] date NULL, [Clock] time(7) NULL,
                [Guid] uniqueidentifier NULL, [Bytes] varbinary(max) NULL, [Doc] xml NULL, [Place] geography NULL, [Shape] geometry NULL, [Node] hierarchyid NULL,
                [Anything] sql_variant NULL, [Version] rowversion NOT NULL, [Twice] AS ([Tiny] * 2)
            );
            """
        // [Twice] doubles [Tiny]: doubling the smallest bigint [Big] holds would overflow (error 8115) when it’s read.
        let rows = [
            "INSERT INTO [dbo].[Everything] ([Text], [Latin], [Fixed], [Exact], [Cash], [Approx], [Small], [Flag], [Tiny], [Big], [Old], [Minute], [Precise], [Zoned], [Day], [Clock], [Guid], [Bytes], [Doc], [Place], [Shape], [Node], [Anything]) VALUES "
                + "(N'O''Brien says ''hi'' — ünïcode ✓', 'Café señor', 'ab', 1234567890123456789012345678.0123456789, -922337203685477.5808, 0.1, 3.4E+38, 1, 255, -9223372036854775808, "
                + "'2024-05-01T13:45:30.997', '2024-05-01T13:45:00', '9999-12-31T23:59:59.9999999', '2024-05-01T13:45:30.1234567+05:45', '0001-01-01', '23:59:59.9999999', "
                + "'6F9619FF-8B86-D011-B42D-00C04FC964FF', 0x00FF10, N'<a b=\"1\">x &amp; y</a>', geography::STGeomFromText('POINT(-122.35 47.65)', 4269), "
                + "geometry::STGeomFromText('LINESTRING(0 0, 10 10)', 0), hierarchyid::Parse('/1/2/'), CAST(42.5 AS decimal(5, 1)));",
            "INSERT INTO [dbo].[Everything] ([Text], [Anything]) VALUES (N'C:\\folder\\' + NCHAR(10) + N'next line', CAST(N'variant text' AS nvarchar(20)));",
            "INSERT INTO [dbo].[Everything] ([Text], [Anything]) VALUES (REPLICATE(CAST(N'x' AS nvarchar(max)), 9000), CAST('2024-01-02T03:04:05.123' AS datetime));",
            "INSERT INTO [dbo].[Everything] DEFAULT VALUES;",
            "DELETE FROM [dbo].[Everything] WHERE [ID] = 4;",
        ]
        let fingerprint = """
            SELECT [ID], CONVERT(varbinary(max), [Text]) AS t, CONVERT(varbinary(max), [Latin]) AS l, [Fixed], CONVERT(nvarchar(60), [Exact]), CONVERT(nvarchar(40), [Cash]),
                CONVERT(nvarchar(40), [Approx], 3), CONVERT(nvarchar(40), [Small], 3), [Flag], [Tiny], [Big], CONVERT(nvarchar(40), [Old], 121), CONVERT(nvarchar(40), [Minute], 121),
                CONVERT(nvarchar(40), [Precise], 121), CONVERT(nvarchar(40), [Zoned], 121), CONVERT(nvarchar(20), [Day], 121), CONVERT(nvarchar(20), [Clock], 121),
                CONVERT(nvarchar(40), [Guid]), CONVERT(varchar(max), [Bytes], 1), CONVERT(nvarchar(max), [Doc]), CONVERT(varchar(max), CAST([Place] AS varbinary(max)), 1),
                CONVERT(varchar(max), CAST([Shape] AS varbinary(max)), 1), [Node].ToString(), CONVERT(nvarchar(100), SQL_VARIANT_PROPERTY([Anything], 'BaseType')),
                CONVERT(nvarchar(max), [Anything]), [Twice]
            FROM [dbo].[Everything] ORDER BY [ID];
            """
        try await SQLServerLive.withScratchDatabase("scripting_data_a") { source, sourceName in
            try await Self.run([table] + rows, in: sourceName, session: source)
            let target = RelationalDefinitionTarget.object(RelationalObjectRef(database: sourceName, schema: "dbo", name: "Everything"), .table)
            let script = try await SQLServerScripting.generateScript([target], options: RelationalScriptOptions(data: .schemaAndData, rowsPerInsert: 2),
                                                                     server: try Self.scripting(source).server, session: source)
            #expect(script.contains("SET IDENTITY_INSERT [dbo].[Everything] ON;") && !script.contains("[Version]) VALUES") && !script.contains("[Twice]) VALUES"))
            #expect(script.components(separatedBy: "INSERT INTO [dbo].[Everything]").count == 3)
            try await SQLServerLive.withScratchDatabase("scripting_data_b") { copy, copyName in
                try await Self.run(Self.batches(script), in: copyName, session: copy)
                let original = try await Self.values(fingerprint, in: sourceName, session: source)
                let copied = try await Self.values(fingerprint, in: copyName, session: copy)
                #expect(copied == original)
                let next = try await Self.values("INSERT INTO [dbo].[Everything] DEFAULT VALUES; SELECT SCOPE_IDENTITY();", in: copyName, session: copy)
                #expect(next.first?.first == "5")
            }
        }
    }

    // MARK: Change plans

    @Test("Change plans run as the structure tab runs them: in place for a type change, and a rebuild for a new column order that keeps rows, keys and other tables’ foreign keys: catches a plan the server refuses")
    func changePlans() async throws {
        try await SQLServerLive.withScratchDatabase("scripting_plans") { session, name in
            try await Self.run([
                "CREATE TABLE [dbo].[Customers] ([ID] int IDENTITY(1, 1) NOT NULL CONSTRAINT [PK_Customers] PRIMARY KEY, [Name] nvarchar(50) COLLATE Latin1_General_100_CS_AS NOT NULL, [Score] int NULL CONSTRAINT [DF_Customers_Score] DEFAULT ((0)) CONSTRAINT [CK_Customers_Score] CHECK ([Score] >= 0));",
                "CREATE INDEX [IX_Customers_Score] ON [dbo].[Customers] ([Score]) INCLUDE ([Name]);",
                "CREATE STATISTICS [ST_Customers_Score] ON [dbo].[Customers] ([Score]);",
                "CREATE TABLE [dbo].[Orders] ([ID] int NOT NULL PRIMARY KEY, [CustomerID] int NOT NULL CONSTRAINT [FK_Orders_Customers] FOREIGN KEY REFERENCES [dbo].[Customers] ([ID]) ON DELETE CASCADE);",
                "CREATE TRIGGER [dbo].[trg_Customers] ON [dbo].[Customers] AFTER INSERT AS SET NOCOUNT ON;",
                "GRANT SELECT ON [dbo].[Customers] TO [public];",
                "INSERT INTO [dbo].[Customers] ([Name], [Score]) VALUES (N'Ana', 5), (N'Bo', NULL), (N'Cy', 7); DELETE FROM [dbo].[Customers] WHERE [ID] = 3;",
                "INSERT INTO [dbo].[Orders] ([ID], [CustomerID]) VALUES (1, 1), (2, 2);",
            ], in: name, session: session)
            let ref = RelationalObjectRef(database: name, schema: "dbo", name: "Customers")
            let details = RelationalTableDetails(
                object: RelationalObject(ref: ref, kind: .table),
                columns: [RelationalColumnInfo(name: "ID", position: 1, type: RelationalColumnType(name: "int"), isNullable: false, identity: .always, identitySeed: "1", identityIncrement: "1"),
                          RelationalColumnInfo(name: "Name", position: 2, type: RelationalColumnType(name: "nvarchar(50)"), isNullable: false, collation: "Latin1_General_100_CS_AS"),
                          RelationalColumnInfo(name: "Score", position: 3, type: RelationalColumnType(name: "int"), defaultExpression: "((0))", defaultConstraintName: "DF_Customers_Score")],
                constraints: [RelationalConstraint(name: "PK_Customers", kind: .primaryKey, columns: ["ID"], index: "PK_Customers"),
                              RelationalConstraint(name: "CK_Customers_Score", kind: .check, columns: ["Score"], definition: "([Score]>=(0))")],
                indexes: [RelationalIndex(name: "PK_Customers", keys: [RelationalIndexKey(column: "ID")], method: "clustered", isUnique: true, isPrimary: true, isClustered: true, constraint: "PK_Customers"),
                          RelationalIndex(name: "IX_Customers_Score", keys: [RelationalIndexKey(column: "Score")], includedColumns: ["Name"], method: "nonclustered")],
                triggers: [RelationalTrigger(name: "trg_Customers", definition: "CREATE TRIGGER [dbo].[trg_Customers] ON [dbo].[Customers] AFTER INSERT AS SET NOCOUNT ON;")],
                referencedBy: [RelationalConstraintReference(table: RelationalObjectRef(database: name, schema: "dbo", name: "Orders"), constraint: "FK_Orders_Customers",
                                                              columns: ["CustomerID"], referencedColumns: ["ID"])])
            // From the details alone: a column added at the end, with a comment.
            let add = try Self.scripting(session).plan([.addColumn(RelationalColumnDraft(name: "Notes", type: "nvarchar(10)")), .setComment(column: nil, text: "People")],
                                                       for: details)
            try await Self.apply(add, in: name, session: session)
            _ = try await session.execute("ALTER TABLE [dbo].[Customers] DROP COLUMN [Notes];", in: name)
            // In place, read from the server: the score becomes a bigint and NOT NULL, filled from its default, its index,
            // check, default and statistics made again around it.
            let widen = try await SQLServerScripting.changePlan([.alterColumn(name: "Score", draft: RelationalColumnDraft(name: "Score", type: "bigint", isNullable: false,
                                                                                                                       defaultExpression: "((0))",
                                                                                                                       defaultConstraintName: "DF_Customers_Score"))],
                                                                for: details, server: try Self.scripting(session).server, session: session)
            #expect(!widen.requiresRebuild)
            try await Self.apply(widen, in: name, session: session)
            let columns = try await Self.values("SELECT c.name, TYPE_NAME(c.user_type_id), c.is_nullable FROM sys.columns AS c WHERE c.object_id = OBJECT_ID(N'dbo.Customers') ORDER BY c.column_id;", in: name, session: session)
            #expect(columns.map { $0[0] ?? "" } == ["ID", "Name", "Score"] && columns[2][1] == "bigint")
            #expect(try await Self.values("SELECT COUNT(*) FROM sys.indexes WHERE name = N'IX_Customers_Score';", in: name, session: session).first?.first == "1")
            // A rebuild read from the server: the name first.
            var rebuilt = details
            rebuilt.columns[2] = RelationalColumnInfo(name: "Score", position: 3, type: RelationalColumnType(name: "bigint"), isNullable: false, defaultExpression: "((0))",
                                                      defaultConstraintName: "DF_Customers_Score")
            let move = try await SQLServerScripting.changePlan([.moveColumn(name: "Name", to: 0)], for: rebuilt, server: try Self.scripting(session).server, session: session)
            #expect(move.requiresRebuild)
            try await Self.apply(move, in: name, session: session)
            let order = try await Self.values("SELECT c.name FROM sys.columns AS c WHERE c.object_id = OBJECT_ID(N'dbo.Customers') ORDER BY c.column_id;", in: name, session: session)
            #expect(order.map { $0[0] ?? "" } == ["Name", "ID", "Score"])
            let kept = try await Self.values("SELECT [ID], [Name], [Score] FROM [dbo].[Customers] ORDER BY [ID];", in: name, session: session)
            #expect(kept == [["1", "Ana", "5"], ["2", "Bo", "0"]])
            let key = try await Self.values("SELECT delete_referential_action FROM sys.foreign_keys WHERE name = N'FK_Orders_Customers';", in: name, session: session)
            #expect(key.first?.first == "1")
            let extras = try await Self.values("""
                SELECT (SELECT COUNT(*) FROM sys.database_permissions WHERE major_id = OBJECT_ID(N'dbo.Customers')),
                    (SELECT COUNT(*) FROM sys.triggers WHERE parent_id = OBJECT_ID(N'dbo.Customers')),
                    (SELECT COUNT(*) FROM sys.stats WHERE object_id = OBJECT_ID(N'dbo.Customers') AND name = N'ST_Customers_Score'),
                    IDENT_CURRENT(N'dbo.Customers');
                """, in: name, session: session)
            #expect(extras.first == ["1", "1", "1", "3"])
        }
    }

    // MARK: Renames, deletes and the rest

    @Test("Renames, deletes, dependencies, Select Top and Execute Procedure run on a real server and do what they say: catches statements SQL Server refuses")
    func actions() async throws {
        try await SQLServerLive.withScratchDatabase("scripting_actions") { session, name in
            try await Self.run(Self.richSchema, in: name, session: session)
            let server = try Self.scripting(session).server
            func ref(_ schema: String, _ object: String) -> RelationalObjectRef { RelationalObjectRef(database: name, schema: schema, name: object) }
            // A function made again under its new name: its text says so.
            let rename = try await SQLServerScripting.renamePlan(.routine(RelationalRoutine(database: name, schema: "sales", name: "fn_tax", kind: .function)),
                                                                 to: "fn_vat", server: server, session: session)
            try await Self.apply(rename, in: name, session: session)
            let text = try await Self.values("SELECT OBJECT_DEFINITION(OBJECT_ID(N'sales.fn_vat')), OBJECT_ID(N'sales.fn_tax');", in: name, session: session)
            #expect(text.first?[0]?.contains("[sales].[fn_vat]") == true && text.first?[1] == nil)
            // Dependencies.
            let found = try await SQLServerScripting.dependencies(of: .object(ref("sales", "Orders"), .table), session: session)
            #expect(found.uses.contains(.object(ref("sales", "Customers"), .table)))
            #expect(found.usedBy.contains(.object(ref("sales", "v_customer_totals"), .view)) && found.usedBy.contains(.trigger(ref("sales", "Orders"), "trg_Orders_Audit")))
            // Select Top and Execute Procedure.
            let top = try await SQLServerScripting.selectTopSQL(ref("sales", "Customers"), rows: 10, server: server, session: session)
            _ = try await session.query(top, in: name)
            let parameters = try await SQLServerScripting.procedureParameters(of: .routine(RelationalRoutine(database: name, schema: "sales", name: "usp_place", kind: .procedure)),
                                                                              session: session)
            #expect(parameters.map(\.name) == ["@customer", "@quantity", "@order"] && parameters[1].hasDefault && parameters[2].isOutput)
            _ = try await session.query("INSERT INTO [sales].[Customers] ([Name]) VALUES (N'Ana');", in: name)
            let call = SQLServerScripting.executeSQL(procedure: ref("sales", "usp_place"), parameters: parameters, arguments: ["@customer": .value("10")])
            let results = try await session.execute(call, in: name)
            #expect(results.last?.rows.first?.first == "0")
            // A delete that takes the foreign keys pointing at the table with it.
            let drop = try await SQLServerScripting.dropPlan([.object(ref("sales", "Customers"), .table), .object(ref("dbo", "Clients"), .synonym)],
                                                             options: SQLServerDropOptions(dropsReferencingForeignKeys: true), server: server, session: session)
            #expect(drop.referencingForeignKeys.map(\.constraint) == ["FK_Orders_Customers"])
            try await Self.apply(RelationalChangePlan(statements: drop.statements, runsInTransaction: drop.runsInTransaction), in: name, session: session)
            #expect(try await Self.values("SELECT OBJECT_ID(N'sales.Customers'), OBJECT_ID(N'dbo.Clients');", in: name, session: session).first == [nil, nil])
        }
    }

    @Test("A login scripts with its SID and options, and the script, its password filled in, makes it again with the same SID: catches users orphaned by a moved login")
    func login() async throws {
        let session = try await SQLServerLive.session(for: .sql2022, database: "master")
        let login = SQLServerLive.scratchName("scripting_login")
        let password = "Pug-Login-\(UUID().uuidString.prefix(8))-a1!"
        do {
            _ = try await session.execute("CREATE LOGIN [\(login)] WITH PASSWORD = N'\(password)', DEFAULT_DATABASE = [master], CHECK_POLICY = OFF; ALTER LOGIN [\(login)] DISABLE;", in: "master")
            let target = SQLServerScriptTargetKind.login.target(database: nil, name: login)
            let script = try await SQLServerScripting.script(.create, for: target, options: RelationalScriptOptions(), server: session.server, session: session)
            #expect(script.contains("CHECK_POLICY = OFF") && script.contains("SID = 0x") && script.contains("ALTER LOGIN [\(login)] DISABLE;"))
            let sid = try await Self.values("SELECT CONVERT(varchar(100), sid, 1) FROM sys.server_principals WHERE name = N'\(login)';", in: "master", session: session)
            _ = try await session.execute("DROP LOGIN [\(login)];", in: "master")
            try await Self.run(Self.batches(script.replacingOccurrences(of: "<password, sysname,>", with: password)), in: "master", session: session)
            #expect(try await Self.values("SELECT CONVERT(varchar(100), sid, 1) FROM sys.server_principals WHERE name = N'\(login)';", in: "master", session: session) == sid)
        } catch {
            _ = try? await session.execute("IF SUSER_ID(N'\(login)') IS NOT NULL DROP LOGIN [\(login)];", in: "master")
            await session.disconnect()
            throw error
        }
        _ = try? await session.execute("IF SUSER_ID(N'\(login)') IS NOT NULL DROP LOGIN [\(login)];", in: "master")
        await session.disconnect()
    }

    @Test("SQL Server 2025’s json and vector columns script, and their rows come back: catches the newest types scripted wrong",
          .enabled(if: SQLServerLive.is2025Available))
    func newestTypes() async throws {
        try await SQLServerLive.withScratchDatabase("scripting_2025", on: .sql2025) { source, sourceName in
            try await Self.run(["CREATE TABLE [dbo].[Docs] ([ID] int NOT NULL PRIMARY KEY, [Body] json NULL, [Embedding] vector(3) NULL);",
                                "INSERT INTO [dbo].[Docs] VALUES (1, N'{\"a\": [1, 2]}', CAST(N'[0.5, -1, 2.25]' AS vector(3)));"], in: sourceName, session: source)
            let target = RelationalDefinitionTarget.object(RelationalObjectRef(database: sourceName, schema: "dbo", name: "Docs"), .table)
            let script = try await SQLServerScripting.generateScript([target], options: RelationalScriptOptions(data: .schemaAndData), server: try Self.scripting(source).server,
                                                                     session: source)
            #expect(script.contains("[Body] json NULL") && script.contains("[Embedding] vector(3) NULL"))
            try await SQLServerLive.withScratchDatabase("scripting_2025_b", on: .sql2025) { copy, copyName in
                try await Self.run(Self.batches(script), in: copyName, session: copy)
                let fingerprint = "SELECT [ID], CONVERT(nvarchar(max), [Body]), CONVERT(nvarchar(max), [Embedding]) FROM [dbo].[Docs];"
                #expect(try await Self.values(fingerprint, in: copyName, session: copy) == (try await Self.values(fingerprint, in: sourceName, session: source)))
            }
        }
    }
}
