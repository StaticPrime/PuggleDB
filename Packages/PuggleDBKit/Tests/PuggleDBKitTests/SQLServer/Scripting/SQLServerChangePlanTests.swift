import Foundation
import Testing
@testable import PuggleDBKit

/// The structure tab’s T-SQL: each create, alter, drop and comment statement, and change plans that ALTER in place
/// (dropping and making again only what a change touches) and rebuild a table, keeping its rows, only when they must.
@Suite("SQL Server change plans", .timeLimit(.minutes(1)))
struct SQLServerChangePlanTests {
    typealias Tables = ScriptingTables
    private let dialect = SQLServerDialect(server: ScriptingServers.sql2022)
    private let orders = RelationalObjectRef(database: "shop", schema: "dbo", name: "Orders")

    // MARK: Single statements

    @Test("The forms offer SQL Server’s types and index kinds, online builds only on editions that have them: catches ONLINE = ON offered on Standard")
    func ddlOptions() {
        let options = dialect.ddlOptions
        #expect(options.columnTypes.contains("nvarchar(50)") && options.columnTypes.contains("datetime2(7)") && !options.columnTypes.contains("json"))
        #expect(options.indexMethods.first == "nonclustered" && !options.dropsCascade && options.maxIdentifierLength == 128 && options.buildsIndexesOnline)
        #expect(!SQLServerDialect(server: ScriptingServers.standard2019).ddlOptions.buildsIndexesOnline)
        #expect(SQLServerDialect(server: ScriptingServers.sql2025).ddlOptions.columnTypes.contains("json"))
    }

    @Test("CREATE TABLE writes each column’s default, identity and computed expression, and comments as MS_Description: catches a comment lost on create")
    func createTable() {
        let statements = dialect.createTable(orders, columns: [
            RelationalColumnDraft(name: "ID", type: "int", isNullable: false, identity: .init(seed: "100", increment: "5")),
            RelationalColumnDraft(name: "Placed", type: "datetime2(0)", isNullable: false, defaultExpression: "sysdatetime()", defaultConstraintName: "DF_Placed",
                                  comment: "When it came in"),
            RelationalColumnDraft(name: "Code", type: "varchar(10)", collation: "Latin1_General_BIN2"),
            RelationalColumnDraft(name: "Twice", type: "int", computedExpression: "[ID] * 2", isPersisted: true),
        ], comment: "Orders")
        #expect(statements[0] == """
            CREATE TABLE [dbo].[Orders] (
                [ID] int IDENTITY(100, 5) NOT NULL,
                [Placed] datetime2(0) CONSTRAINT [DF_Placed] DEFAULT (sysdatetime()) NOT NULL,
                [Code] varchar(10) COLLATE Latin1_General_BIN2 NULL,
                [Twice] AS ([ID] * 2) PERSISTED
            );
            """)
        #expect(statements.count == 3 && statements[1].contains("@value = N'Orders'") && statements[2].contains("@level2type = N'COLUMN', @level2name = N'Placed'"))
    }

    @Test("A column’s name with white space at its ends is written as it is, in its definition, its rebuild and its copy alike: catches a change to a column that renames it, or fails on the one named without the space")
    func spacedNames() {
        let columns = [RelationalColumnInfo(name: "a", position: 1, type: RelationalColumnType(name: "int", category: .integer)),
                       RelationalColumnInfo(name: " a", position: 2, type: RelationalColumnType(name: "int", category: .integer), computedExpression: "([a]*(2))")]
        let details = RelationalTableDetails(object: RelationalObject(ref: orders, kind: .table), columns: columns)
        var doubled = RelationalColumnDraft(name: " a", type: "int", computedExpression: "([a]*(3))")
        doubled.isPersisted = true
        let plan = SQLServerTableChangePlanner.plan([.alterColumn(name: " a", draft: doubled)], for: details)
        #expect(plan.statements.contains("ALTER TABLE [dbo].[Orders] ADD [ a] AS ([a]*(3)) PERSISTED;"), "\(plan.statements)")
        let copied = RelationalTableDefinition(details: details, targetName: "Orders", maxLength: 128).columns
        #expect(dialect.createTable(orders, columns: copied, comment: "") == ["CREATE TABLE [dbo].[Orders] (\n    [a] int NULL,\n    [ a] AS ([a]*(2))\n);"])
        #expect(dialect.addColumn(RelationalColumnDraft(name: "n\u{A0}", type: "int", isNullable: false, defaultExpression: "0", defaultConstraintName: " d"), to: orders)
            == ["ALTER TABLE [dbo].[Orders] ADD [n\u{A0}] int CONSTRAINT [ d] DEFAULT (0) NOT NULL;"])
    }

    @Test("A nullable column added with a default gets it in existing rows too: catches existing rows left NULL where PostgreSQL would fill them")
    func addColumn() {
        #expect(dialect.addColumn(RelationalColumnDraft(name: "Status", type: "tinyint", defaultExpression: "0"), to: orders)
            == ["ALTER TABLE [dbo].[Orders] ADD [Status] tinyint DEFAULT (0) NULL WITH VALUES;"])
        #expect(dialect.addColumn(RelationalColumnDraft(name: "Flag", type: "bit", isNullable: false, defaultExpression: "((1))"), to: orders)
            == ["ALTER TABLE [dbo].[Orders] ADD [Flag] bit DEFAULT ((1)) NOT NULL;"])
    }

    @Test("Dropping a column drops its default constraint first, found by the server; cascade drops what uses it too: catches DROP COLUMN failing on a default")
    func dropColumn() {
        let plain = dialect.dropColumn("Note", from: orders, cascade: false)
        #expect(plain.count == 2 && plain[1] == "ALTER TABLE [dbo].[Orders] DROP COLUMN [Note];")
        #expect(plain[0].contains("FROM sys.default_constraints AS dc WHERE dc.parent_object_id = @table AND dc.parent_column_id = @column;")
            && plain[0].hasSuffix("EXEC sys.sp_executesql @sql;") && !plain[0].contains("sys.foreign_keys"))
        let cascade = dialect.dropColumn("Note", from: orders, cascade: true)[0]
        #expect(cascade.contains("sys.foreign_keys") && cascade.contains("sys.check_constraints") && cascade.contains("DROP STATISTICS") && cascade.contains("DROP INDEX"))
    }

    @Test("Indexes of every kind the forms offer are created as asked, options in name order: catches a columnstore index created as rowstore")
    func createIndex() {
        let index = RelationalIndexDraft(name: "IX_Orders_Placed", keys: [RelationalIndexKey(column: "Placed", isDescending: true)], includedColumns: ["Note"],
                                         isUnique: true, predicate: "[Placed] > '2024-01-01'", isOnline: true, options: ["FILLFACTOR": "90", "DATA_COMPRESSION": "PAGE"])
        #expect(dialect.createIndex(index, on: orders) == ["""
            CREATE UNIQUE NONCLUSTERED INDEX [IX_Orders_Placed] ON [dbo].[Orders] ([Placed] DESC)
            INCLUDE ([Note])
            WHERE [Placed] > '2024-01-01'
            WITH (ONLINE = ON, DATA_COMPRESSION = PAGE, FILLFACTOR = 90);
            """])
        #expect(dialect.createIndex(RelationalIndexDraft(name: "CCI", keys: [], method: "clustered columnstore"), on: orders) == ["CREATE CLUSTERED COLUMNSTORE INDEX [CCI] ON [dbo].[Orders];"])
        #expect(dialect.createIndex(RelationalIndexDraft(name: "NCCI", keys: [RelationalIndexKey(column: "A"), RelationalIndexKey(column: "B")],
                                                         method: "nonclustered columnstore"), on: orders)
            == ["CREATE NONCLUSTERED COLUMNSTORE INDEX [NCCI] ON [dbo].[Orders] ([A], [B]);"])
        let commented = dialect.createIndex(RelationalIndexDraft(name: "IX", keys: [RelationalIndexKey(column: "A")], isClustered: true, comment: "Hot path"), on: orders)
        #expect(commented[0] == "CREATE CLUSTERED INDEX [IX] ON [dbo].[Orders] ([A]);" && commented[1].hasPrefix("DECLARE @parent varchar(10) = CASE WHEN OBJECTPROPERTY"))
        #expect(commented[1].contains("@level1type = @parent, @level1name = N'Orders', @level2type = N'INDEX', @level2name = N'IX'"))
    }

    @Test("Constraints are added with their names, clustering, actions and trust; what T-SQL lacks fails with a sentence: catches RESTRICT sent to SQL Server")
    func addConstraint() {
        let customers = RelationalObjectRef(database: "shop", schema: "dbo", name: "Customers")
        #expect(dialect.addConstraint(RelationalConstraintDraft(name: "PK_Orders", kind: .primaryKey, columns: ["ID"], isClustered: false), to: orders)
            == ["ALTER TABLE [dbo].[Orders] ADD CONSTRAINT [PK_Orders] PRIMARY KEY NONCLUSTERED ([ID]);"])
        #expect(dialect.addConstraint(RelationalConstraintDraft(kind: .unique, columns: ["Code"]), to: orders) == ["ALTER TABLE [dbo].[Orders] ADD UNIQUE ([Code]);"])
        #expect(dialect.addConstraint(RelationalConstraintDraft(name: "FK_Orders_Customers", kind: .foreignKey, columns: ["CustomerID"],
                                                                foreignKey: RelationalForeignKeyTarget(table: customers, columns: ["ID"]), onUpdate: .restrict,
                                                                onDelete: .setNull, checksExistingRows: false), to: orders)
            == ["ALTER TABLE [dbo].[Orders] WITH NOCHECK ADD CONSTRAINT [FK_Orders_Customers] FOREIGN KEY ([CustomerID])\n    REFERENCES [dbo].[Customers] ([ID])\n    ON DELETE SET NULL;"])
        #expect(dialect.addConstraint(RelationalConstraintDraft(name: "CK_Amount", kind: .check, expression: "Amount >= 0"), to: orders)
            == ["ALTER TABLE [dbo].[Orders] ADD CONSTRAINT [CK_Amount] CHECK (Amount >= 0);"])
        #expect(dialect.addConstraint(RelationalConstraintDraft(name: "DF_Amount", kind: .default, columns: ["Amount"], expression: "0"), to: orders)
            == ["ALTER TABLE [dbo].[Orders] ADD CONSTRAINT [DF_Amount] DEFAULT (0) FOR [Amount];"])
        #expect(dialect.addConstraint(RelationalConstraintDraft(kind: .exclusion), to: orders) == ["THROW 50000, N'SQL Server has no exclusion constraints.', 1;"])
    }

    @Test("Drops fit each kind: versioning off before a table, a key’s index through its constraint, connections closed before a database: catches DROP TABLE failing on a temporal table")
    func drops() {
        let table = dialect.drop(.object(orders, .table), cascade: false)
        #expect(table.count == 2 && table[1] == "DROP TABLE [dbo].[Orders];")
        #expect(table[0].contains("temporal_type = 2 AND ledger_type = 0") && table[0].hasSuffix("ALTER TABLE [dbo].[Orders] SET (SYSTEM_VERSIONING = OFF);"))
        #expect(SQLServerDialect(server: ScriptingServers.sql2017).drop(.object(orders, .table), cascade: false)[0].contains("N'TableTemporalType') = 2"))
        #expect(dialect.drop(.index(orders, "IX"), cascade: false)[0].contains("ALTER TABLE [dbo].[Orders] DROP CONSTRAINT [IX];\nELSE\n    DROP INDEX [IX] ON [dbo].[Orders];"))
        #expect(dialect.drop(.database("shop"), cascade: true) == ["ALTER DATABASE [shop] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;", "DROP DATABASE [shop];"])
        #expect(SQLServerDialect(server: ScriptingServers.azure).drop(.database("shop"), cascade: true) == ["DROP DATABASE [shop];"])
        #expect(dialect.drop(.routine(RelationalRoutine(database: "shop", schema: "dbo", name: "p", kind: .procedure)), cascade: false) == ["DROP PROCEDURE [dbo].[p];"])
        #expect(dialect.drop(.other(kind: "login", database: nil, schema: nil, name: "pug", parent: nil), cascade: false) == ["DROP LOGIN [pug];"])
        #expect(dialect.drop(.other(kind: "statistics", database: "shop", schema: nil, name: "st", parent: orders), cascade: false) == ["DROP STATISTICS [dbo].[Orders].[st];"])
        #expect(dialect.drop(.trigger(orders, "trg"), cascade: false) == ["DROP TRIGGER [dbo].[trg];"])
        #expect(dialect.drop(.other(kind: "index", database: "shop", schema: "dbo", name: "IX", parent: orders), cascade: false)
            == dialect.drop(.index(orders, "IX"), cascade: false))
        #expect(dialect.drop(.other(kind: "schema", database: "shop", schema: nil, name: "sales", parent: nil), cascade: false) == ["DROP SCHEMA [sales];"])
    }

    @Test("Renames, truncates, schemas and databases write what SQL Server takes: catches sp_rename given a bracketed new name")
    func otherStatements() {
        #expect(dialect.rename(orders, kind: .table, to: "Sales") == ["EXEC sys.sp_rename @objname = N'[dbo].[Orders]', @newname = N'Sales', @objtype = N'OBJECT';"])
        #expect(dialect.truncate([orders], options: []) == ["TRUNCATE TABLE [dbo].[Orders];"])
        #expect(dialect.createSchema("sales", owner: "pug") == ["CREATE SCHEMA [sales] AUTHORIZATION [pug];"])
        #expect(dialect.createSchema("sales", owner: "") == ["CREATE SCHEMA [sales];"])
        #expect(dialect.createDatabase("shop", options: ["COLLATE": "Latin1_General_100_CI_AS_SC_UTF8", "RECOVERY": "SIMPLE", "COMPATIBILITY_LEVEL": "160"])
            == ["CREATE DATABASE [shop]\n    COLLATE Latin1_General_100_CI_AS_SC_UTF8;", "ALTER DATABASE [shop] SET COMPATIBILITY_LEVEL = 160;", "ALTER DATABASE [shop] SET RECOVERY SIMPLE;"])
        #expect(dialect.createDatabase("cloud", options: ["EDITION": "GeneralPurpose", "SERVICE_OBJECTIVE": "GP_S_Gen5_2"])
            == ["CREATE DATABASE [cloud]\n    (EDITION = 'GeneralPurpose', SERVICE_OBJECTIVE = 'GP_S_Gen5_2');"])
    }

    @Test("Comments add, update or remove MS_Description on every kind of target, a table’s parts finding TABLE or VIEW when they run: catches a view’s column comment added to a table")
    func comments() {
        let table = dialect.setComment("Orders placed", on: .object(orders, .table))[0]
        #expect(table == """
            IF EXISTS (SELECT 1 FROM sys.fn_listextendedproperty(N'MS_Description', N'SCHEMA', N'dbo', N'TABLE', N'Orders', NULL, NULL))
                EXEC sys.sp_updateextendedproperty @name = N'MS_Description', @value = N'Orders placed', @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'Orders';
            ELSE
                EXEC sys.sp_addextendedproperty @name = N'MS_Description', @value = N'Orders placed', @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'Orders';
            """)
        let removed = dialect.setComment("  ", on: .schema(database: "shop", name: "sales"))[0]
        #expect(removed == "IF EXISTS (SELECT 1 FROM sys.fn_listextendedproperty(N'MS_Description', N'SCHEMA', N'sales', NULL, NULL, NULL, NULL))\n    EXEC sys.sp_dropextendedproperty @name = N'MS_Description', @level0type = N'SCHEMA', @level0name = N'sales';")
        let column = dialect.setComment("Hi", on: .other(kind: "column", database: "shop", schema: "dbo", name: "Note", parent: orders))[0]
        #expect(column.hasPrefix("DECLARE @parent varchar(10)") && column.contains("fn_listextendedproperty(N'MS_Description', N'SCHEMA', N'dbo', @parent, N'Orders', N'COLUMN', N'Note')"))
        #expect(dialect.setComment("x", on: .routine(RelationalRoutine(database: "shop", schema: "dbo", name: "f", kind: .tableFunction)))[0].contains("N'FUNCTION'"))
        #expect(dialect.setComment("x", on: .other(kind: "index", database: "shop", schema: "dbo", name: "IX", parent: orders))
            == dialect.setComment("x", on: .index(orders, "IX")))
        #expect(dialect.setComment("x", on: .other(kind: "database", database: "shop", schema: nil, name: "shop", parent: nil))[0]
            .contains("fn_listextendedproperty(N'MS_Description', NULL, NULL, NULL, NULL, NULL, NULL)"))
    }

    // MARK: Plans in place

    @Test("A nullable column added at the end is one ALTER TABLE, no rebuild: catches a plain addition rebuilding the table")
    func planAddColumn() {
        let plan = dialect.plan([.addColumn(RelationalColumnDraft(name: "Shipped", type: "date"))], for: Tables.orderDetails)
        #expect(plan.statements == ["ALTER TABLE [dbo].[Orders] ADD [Shipped] date NULL;"] && !plan.requiresRebuild && plan.runsInTransaction && plan.notes.isEmpty)
    }

    @Test("Lengthening a varchar keeps its collation and its indexes: catches ALTER COLUMN resetting a collation, or indexes dropped needlessly")
    func planLengthen() {
        let draft = RelationalColumnDraft(name: "Note", type: "nvarchar(400)", collation: "SQL_Latin1_General_CP1_CI_AS")
        let plan = dialect.plan([.alterColumn(name: "Note", draft: draft)], for: Tables.orderDetails)
        #expect(plan.statements == ["ALTER TABLE [dbo].[Orders] ALTER COLUMN [Note] nvarchar(400) COLLATE SQL_Latin1_General_CP1_CI_AS NULL;"])
    }

    @Test("Changing a column’s type drops and makes again the index and check that use it, and its statistics, around ALTER COLUMN: catches the change failing on a dependent")
    func planChangeType() {
        let draft = RelationalColumnDraft(name: "Amount", type: "decimal(12,2)", isNullable: false, defaultExpression: "((0))", defaultConstraintName: "DF_Orders_Amount")
        let plan = dialect.plan([.alterColumn(name: "Amount", draft: draft)], for: Tables.orderDetails)
        #expect(plan.statements.count == 6)
        #expect(plan.statements[0] == "DROP INDEX [IX_Orders_Customer] ON [dbo].[Orders];")
        #expect(plan.statements[1] == "ALTER TABLE [dbo].[Orders] DROP CONSTRAINT [CK_Orders_Amount];")
        #expect(plan.statements[2].contains("DROP STATISTICS") && plan.statements[2].contains("c.name IN (N'Amount')"))
        #expect(plan.statements[3] == "ALTER TABLE [dbo].[Orders] ALTER COLUMN [Amount] decimal(12,2) NOT NULL;")
        #expect(plan.statements[4] == "ALTER TABLE [dbo].[Orders] ADD CONSTRAINT [CK_Orders_Amount] CHECK ([Amount]>=(0));")
        #expect(plan.statements[5] == "CREATE NONCLUSTERED INDEX [IX_Orders_Customer] ON [dbo].[Orders] ([CustomerID])\nINCLUDE ([Amount]);")
        #expect(!plan.requiresRebuild && plan.notes.contains { $0.contains("Statistics on the changed columns") })
    }

    @Test("A key column’s new type takes the key and other tables’ foreign keys down and back, saved exactly by the server: catches ON DELETE actions lost")
    func planKeyColumn() {
        let draft = RelationalColumnDraft(name: "OrderID", type: "bigint", isNullable: false, identity: .init())
        let plan = dialect.plan([.alterColumn(name: "OrderID", draft: draft)], for: Tables.orderDetails)
        #expect(plan.statements[0].contains("INTO #puggledb_foreign_keys") && plan.statements[0].contains("fk.name IN (N'FK_OrderLines_Orders')"))
        #expect(plan.statements[1] == "ALTER TABLE [dbo].[OrderLines] DROP CONSTRAINT [FK_OrderLines_Orders];")
        #expect(plan.statements[2] == "ALTER TABLE [dbo].[Orders] DROP CONSTRAINT [PK_Orders];")
        #expect(plan.statements.contains("ALTER TABLE [dbo].[Orders] ALTER COLUMN [OrderID] bigint NOT NULL;"))
        #expect(plan.statements.contains("ALTER TABLE [dbo].[Orders] ADD CONSTRAINT [PK_Orders] PRIMARY KEY CLUSTERED ([OrderID]);"))
        #expect(plan.statements.last?.contains("SELECT @keys += statement + NCHAR(10) FROM #puggledb_foreign_keys;") == true)
        #expect(plan.notes.contains { $0.contains("“FK_OrderLines_Orders”") && $0.contains("made again as they were") })
        #expect(plan.notes.contains { $0.contains("same type") })
    }

    @Test("Renames use sp_rename, swaps going through temporary names: catches a swap failing on a name that’s taken")
    func planRenames() {
        let one = dialect.plan([.renameColumn(name: "Note", to: "Comment")], for: Tables.orderDetails)
        #expect(one.statements == ["EXEC sys.sp_rename @objname = N'[dbo].[Orders].[Note]', @newname = N'Comment', @objtype = N'COLUMN';"])
        #expect(one.notes.contains { $0.contains("views, procedures and functions") })
        let swap = dialect.plan([.renameColumn(name: "Note", to: "Spare"), .renameColumn(name: "Amount", to: "Note"), .renameColumn(name: "Spare", to: "Amount")],
                                for: Tables.orderDetails)
        #expect(swap.statements.count == 4)
        #expect(swap.statements[0].contains("@objname = N'[dbo].[Orders].[Note]', @newname = N'puggledb_rename_"))
        #expect(swap.statements.suffix(2).allSatisfy { $0.contains("@objname = N'[dbo].[Orders].[puggledb_rename_") })
    }

    @Test("Dropping a column drops its default, the check and index that use it, and its statistics first, and says so: catches DROP COLUMN failing")
    func planDropColumn() {
        let plan = dialect.plan([.dropColumn(name: "Amount")], for: Tables.orderDetails)
        #expect(plan.statements.first == "DROP INDEX [IX_Orders_Customer] ON [dbo].[Orders];")
        #expect(plan.statements.containsInOrder(["ALTER TABLE [dbo].[Orders] DROP CONSTRAINT [CK_Orders_Amount];", "ALTER TABLE [dbo].[Orders] DROP CONSTRAINT [DF_Orders_Amount];"]))
        #expect(plan.statements.last == "ALTER TABLE [dbo].[Orders] DROP COLUMN [Amount];")
        #expect(plan.notes.contains("The index “IX_Orders_Customer” is dropped with the column it uses."))
        #expect(plan.notes.contains("The constraint “CK_Orders_Amount” is dropped with the column it uses."))
    }

    @Test("A computed column’s new expression drops and adds it at the end, and says so: catches ALTER COLUMN tried on a computed column")
    func planComputed() {
        var details = Tables.orderDetails
        details.columns.append(Tables.info(5, "Twice", "decimal(11,2)", computed: "([Amount]*(2))"))
        let draft = RelationalColumnDraft(name: "Twice", type: "decimal(11,2)", computedExpression: "([Amount]*(3))")
        let plan = dialect.plan([.alterColumn(name: "Twice", draft: draft)], for: details)
        #expect(plan.statements == ["ALTER TABLE [dbo].[Orders] DROP COLUMN [Twice];", "ALTER TABLE [dbo].[Orders] ADD [Twice] AS ([Amount]*(3));"])
        #expect(plan.notes.contains { $0.contains("“Twice” is made again at the end") } && !plan.requiresRebuild)
    }

    @Test("A primary key on nullable columns makes them NOT NULL first, and dropping a key drops the foreign keys that point at it: catches both failing")
    func planKeys() {
        let details = Tables.details("Codes", columns: [Tables.info(1, "Code", "nvarchar(10)", collation: "SQL_Latin1_General_CP1_CI_AS")])
        let add = dialect.plan([.addConstraint(RelationalConstraintDraft(name: "PK_Codes", kind: .primaryKey, columns: ["Code"]))], for: details)
        #expect(add.statements.containsInOrder(["ALTER TABLE [dbo].[Codes] ALTER COLUMN [Code] nvarchar(10) COLLATE SQL_Latin1_General_CP1_CI_AS NOT NULL;",
                                                "ALTER TABLE [dbo].[Codes] ADD CONSTRAINT [PK_Codes] PRIMARY KEY ([Code]);"]))
        #expect(add.notes.contains("“Code” becomes NOT NULL, as a primary key’s columns must be."))
        let drop = dialect.plan([.dropConstraint(name: "PK_Orders")], for: Tables.orderDetails)
        #expect(drop.statements == ["ALTER TABLE [dbo].[OrderLines] DROP CONSTRAINT [FK_OrderLines_Orders];", "ALTER TABLE [dbo].[Orders] DROP CONSTRAINT [PK_Orders];"])
        #expect(drop.notes.contains { $0.contains("points at a key that goes") })
    }

    @Test("Comments alone are extended properties that add or update, with no other statement: catches a comment edit rebuilding anything")
    func planComments() {
        let plan = dialect.plan([.setComment(column: nil, text: "Orders placed"), .setComment(column: "Note", text: "Free text")], for: Tables.orderDetails)
        #expect(plan.statements.count == 2 && plan.statements.allSatisfy { $0.hasPrefix("IF EXISTS (SELECT 1 FROM sys.fn_listextendedproperty(N'MS_Description'") })
        #expect(plan.statements[1].contains("N'COLUMN', N'Note'"))
    }

    @Test("A memory-optimized table changes in place outside a transaction, and says so: catches DDL SQL Server refuses inside a transaction")
    func planMemoryOptimized() {
        let details = Tables.details("Sessions", columns: [Tables.info(1, "ID", "int", nullable: false)], traits: .memoryOptimized)
        let plan = dialect.plan([.addColumn(RelationalColumnDraft(name: "Note", type: "nvarchar(50)"))], for: details)
        #expect(!plan.runsInTransaction && plan.notes.contains { $0.contains("memory-optimized") })
    }

    // MARK: Rebuilds

    @Test("A new column order rebuilds the table in one transaction: rows copied with identity values, defaults, keys, indexes, triggers and foreign keys made again: catches lost rows")
    func rebuildForOrder() {
        let plan = dialect.plan([.moveColumn(name: "Note", to: 0)], for: Tables.orderDetails)
        #expect(plan.requiresRebuild && plan.runsInTransaction)
        #expect(plan.notes.first == "SQL Server can’t change the order of a table’s columns, so the table is rebuilt.")
        let statements = plan.statements
        #expect(statements.containsInOrder([
            "ALTER TABLE [dbo].[OrderLines] DROP CONSTRAINT [FK_OrderLines_Orders];",
            "ALTER TABLE [dbo].[Orders] DROP CONSTRAINT [DF_Orders_Amount];",
            "CREATE TABLE [dbo].[Tmp_Orders] (\n    [Note] nvarchar(200) COLLATE SQL_Latin1_General_CP1_CI_AS NULL,\n    [OrderID] int IDENTITY(1, 1) NOT NULL,\n    [CustomerID] int NOT NULL,\n    [Amount] decimal(10,2) NOT NULL\n);",
            "ALTER TABLE [dbo].[Tmp_Orders] ADD CONSTRAINT [DF_Orders_Amount] DEFAULT ((0)) FOR [Amount];",
            "SET IDENTITY_INSERT [dbo].[Tmp_Orders] ON;",
            "INSERT INTO [dbo].[Tmp_Orders] ([Note], [OrderID], [CustomerID], [Amount])\nSELECT [Note], [OrderID], [CustomerID], [Amount]\nFROM [dbo].[Orders] WITH (HOLDLOCK TABLOCKX);",
            "SET IDENTITY_INSERT [dbo].[Tmp_Orders] OFF;",
            "DROP TABLE [dbo].[Orders];",
            "EXEC sys.sp_rename @objname = N'[dbo].[Tmp_Orders]', @newname = N'Orders', @objtype = N'OBJECT';",
            "ALTER TABLE [dbo].[Orders] ADD CONSTRAINT [PK_Orders] PRIMARY KEY CLUSTERED ([OrderID]);",
            "ALTER TABLE [dbo].[Orders] ADD CONSTRAINT [CK_Orders_Amount] CHECK ([Amount]>=(0));",
            "CREATE NONCLUSTERED INDEX [IX_Orders_Customer] ON [dbo].[Orders] ([CustomerID])\nINCLUDE ([Amount]);",
            "ALTER TABLE [dbo].[Orders] ADD CONSTRAINT [FK_Orders_Customers] FOREIGN KEY ([CustomerID])\n    REFERENCES [dbo].[Customers] ([CustomerID])\n    ON DELETE CASCADE;",
            "CREATE TRIGGER [dbo].[trg_Orders_Audit] ON [dbo].[Orders] AFTER INSERT AS SET NOCOUNT ON;",
        ]))
        #expect(statements.contains { $0.contains("DBCC CHECKIDENT (' + N'N''[dbo].[Tmp_Orders]''' + N', RESEED, '") })
        // EXEC (…) takes literals and variables only, never a function call such as CONVERT.
        #expect(statements.contains { $0.hasSuffix("IF @next IS NOT NULL\n    EXEC (@reseed);") } && !statements.contains { $0.contains("EXEC (N'") })
        #expect(statements.contains { $0.contains("FROM #puggledb_foreign_keys") })
        #expect(statements.last?.contains("@value = N'Customer orders'") == true)
        #expect(plan.notes.contains { $0.contains("aren’t carried over") })
    }

    @Test("Removing IDENTITY rebuilds, and a type or nullability change in the copy converts and fills from the default: catches identity values renumbered or NULLs refused")
    func rebuildForIdentity() {
        let id = RelationalColumnDraft(name: "OrderID", type: "int", isNullable: false)
        let note = RelationalColumnDraft(name: "Note", type: "nvarchar(300)", isNullable: false, defaultExpression: "N''", collation: "SQL_Latin1_General_CP1_CI_AS")
        let plan = dialect.plan([.alterColumn(name: "OrderID", draft: id), .alterColumn(name: "Note", draft: note)], for: Tables.orderDetails)
        #expect(plan.requiresRebuild && plan.notes.first?.contains("IDENTITY") == true)
        #expect(!plan.statements.contains { $0.contains("IDENTITY_INSERT") })
        #expect(plan.statements.contains("INSERT INTO [dbo].[Tmp_Orders] ([OrderID], [CustomerID], [Note], [Amount])\nSELECT [OrderID], [CustomerID], ISNULL(CONVERT(nvarchar(300), [Note]), (N'')), [Amount]\nFROM [dbo].[Orders] WITH (HOLDLOCK TABLOCKX);"))
    }

    @Test("Tables PuggleDB can’t rebuild get no statements and a sentence why: catches a temporal or graph table rebuilt and broken",
          arguments: [RelationalObjectTraits.temporal, .ledger, .graphNode, .memoryOptimized, .fileTable])
    func rebuildRefused(_ traits: RelationalObjectTraits) {
        var details = Tables.orderDetails
        details.object.traits = traits
        let plan = dialect.plan([.moveColumn(name: "Note", to: 0)], for: details)
        #expect(plan.statements.isEmpty && plan.requiresRebuild && plan.notes.last?.contains("which PuggleDB doesn’t rebuild") == true)
    }

    @Test("Read with the server’s facts, a rebuild makes indexes with every option, other tables’ keys explicitly, and permissions again: catches FILLFACTOR or grants lost")
    func rebuildWithFacts() {
        var table = Tables.table("dbo", "Orders", columns: [Tables.identity(1, "OrderID"), Tables.column(2, "CustomerID", "int", nullable: false),
                                                            Tables.column(3, "Note", "nvarchar", length: 400, collation: "SQL_Latin1_General_CP1_CI_AS"),
                                                            Tables.column(4, "Amount", "decimal", precision: 10, scale: 2, nullable: false)])
        var index = Tables.index(2, "IX_Orders_Customer", keys: ["CustomerID"], included: ["Amount"])
        index.fillFactor = 90
        table.indexes = [Tables.index(1, "PK_Orders", type: 1, keys: ["OrderID"], primaryKey: true), index]
        table.permissions = [SQLServerTableDefinition.Permission(state: "G", permission: "SELECT", column: nil, grantee: "reader")]
        let key = SQLServerTableDefinition.ForeignKey(objectID: 9, name: "FK_OrderLines_Orders", isSystemNamed: false, isDisabled: false, isNotTrusted: false,
                                                     isNotForReplication: false, deleteAction: 1, updateAction: 0,
                                                     referenced: SQLServerQualifiedName(schema: "dbo", name: "Orders"), columns: ["OrderID"], referencedColumns: ["OrderID"])
        let facts = SQLServerTableFacts(table: table, referencingKeys: [.init(table: SQLServerQualifiedName(schema: "dbo", name: "OrderLines"), key: key)],
                                        schemaBoundDependents: ["dbo.v_orders"], context: Tables.context())
        let plan = SQLServerTableChangePlanner.plan([.moveColumn(name: "Note", to: 0)], for: Tables.orderDetails, facts: facts)
        #expect(plan.statements.contains("CREATE NONCLUSTERED INDEX [IX_Orders_Customer] ON [dbo].[Orders] ([CustomerID])\nINCLUDE ([Amount])\nWITH (FILLFACTOR = 90);"))
        #expect(plan.statements.contains("ALTER TABLE [dbo].[OrderLines] ADD CONSTRAINT [FK_OrderLines_Orders] FOREIGN KEY ([OrderID])\n    REFERENCES [dbo].[Orders] ([OrderID])\n    ON DELETE CASCADE;"))
        #expect(plan.statements.contains("GRANT SELECT ON [dbo].[Orders] TO [reader];"))
        #expect(!plan.statements.contains { $0.contains("#puggledb_foreign_keys") })
        #expect(plan.notes.contains { $0.contains("“dbo.v_orders”") })
    }

    @Test("A plan reads as one script: notes as comments, XACT_ABORT and one transaction, each later batch refusing to run after a rollback: catches half a rebuild run")
    func changeScript() {
        let plan = RelationalChangePlan(statements: ["ALTER TABLE [dbo].[a] ADD [b] int NULL;", "DROP INDEX [ix] ON [dbo].[a];"], notes: ["It’s quick."])
        let text = SQLServerScripting.changeScript(plan)
        #expect(text.hasPrefix("-- It’s quick.\nSET XACT_ABORT ON;\nBEGIN TRANSACTION;\nGO\n\nIF @@TRANCOUNT = 0 THROW 50000"))
        #expect(text.contains("so this one doesn’t run.', 1;\nALTER TABLE [dbo].[a] ADD [b] int NULL;\nGO\n") && text.hasSuffix("COMMIT TRANSACTION;\nGO\n"))
        let outside = SQLServerScripting.changeScript(RelationalChangePlan(statements: ["DROP DATABASE [x];"], runsInTransaction: false))
        #expect(outside == "DROP DATABASE [x];\nGO\n")
    }

    @Test("A trigger, view or other module in a plan’s script starts its own batch, its rollback check a batch just before it: catches a CREATE TRIGGER the server refuses after the check")
    func modulesStartTheirBatches() throws {
        let trigger = "-- Audit\nCREATE TRIGGER [dbo].[trg_a] ON [dbo].[a] AFTER INSERT AS SET NOCOUNT ON;"
        let plan = RelationalChangePlan(statements: ["DROP TABLE [dbo].[a_old];", trigger, "CREATE OR ALTER VIEW [dbo].[v] AS SELECT 1 AS x;",
                                                     "ALTER PROCEDURE [dbo].[p] AS SELECT 1;"])
        let batches = try SQLServerScript(SQLServerScripting.changeScript(plan)).batches.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
        let check = "IF @@TRANCOUNT = 0 THROW 50000, N'An earlier batch failed and the transaction was rolled back, so this one doesn’t run.', 1;"
        #expect(batches == ["SET XACT_ABORT ON;\nBEGIN TRANSACTION;", check + "\nDROP TABLE [dbo].[a_old];", check, trigger, check,
                            "CREATE OR ALTER VIEW [dbo].[v] AS SELECT 1 AS x;", check, "ALTER PROCEDURE [dbo].[p] AS SELECT 1;", "COMMIT TRANSACTION;"])
        #expect(["CREATE SCHEMA s", "create default d as 0", "Create Function f() returns int as begin return 1 end"].allSatisfy(SQLServerScriptText.startsItsBatch))
        #expect(!["ALTER SCHEMA s TRANSFER dbo.t", "CREATE TABLE t (a int)", "ALTER TABLE t ADD b int", "SELECT 1"].contains(where: SQLServerScriptText.startsItsBatch))
    }
}

private extension Array where Element == String {
    /// Whether the statements hold each of these, in order (not necessarily next to each other).
    func containsInOrder(_ statements: [String]) -> Bool {
        var position = startIndex
        for statement in statements {
            guard let found = self[position...].firstIndex(of: statement) else { return false }
            position = index(after: found)
        }
        return true
    }
}
