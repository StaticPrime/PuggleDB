import Foundation
import Testing
@testable import PuggleDBKit

/// Renaming and deleting through a scripted session: modules made again under their new names so their text stays
/// right, everything else renamed in SQL Server’s own way, and deletes ordered with what depends on them.
@Suite("SQL Server rename and delete", .timeLimit(.minutes(1)))
struct SQLServerObjectActionTests {
    typealias Catalog = ScriptingCatalog

    private static func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: "shop", schema: "dbo", name: name) }
    private let server = ScriptingServers.sql2022

    private static var graph: [ScriptingAnswer] {
        func object(_ id: Int, _ name: String, _ type: String) -> [String: String?] {
            ["object_id": String(id), "schema_name": "dbo", "name": name, "type": type]
        }
        return [ScriptingResponder.allFeatures,
                ScriptingAnswer(Catalog.dependencyObjects, [object(10, "Customers", "U "), object(11, "Orders", "U "), object(12, "v_orders", "V "),
                                                            object(13, "p", "P "), object(14, "v_bound", "V "), object(17, "OrderLines", "U ")]),
                ScriptingAnswer(Catalog.dependencyReferences, [["referencing_id": "12", "referenced_id": "11", "is_schema_bound_reference": "0"],
                                                               ["referencing_id": "12", "referenced_id": "10", "is_schema_bound_reference": "0"],
                                                               ["referencing_id": "13", "referenced_id": "12", "is_schema_bound_reference": "0"],
                                                               ["referencing_id": "14", "referenced_id": "10", "is_schema_bound_reference": "1"]]),
                ScriptingAnswer("WHERE fk.referenced_object_id IN (", [
                    ["object_id": "40", "name": "FK_Orders_Customers", "parent_schema": "dbo", "parent_name": "Orders", "column_name": "CustomerID", "referenced_column": "CustomerID"],
                    ["object_id": "41", "name": "FK_Lines_Orders", "parent_schema": "dbo", "parent_name": "OrderLines", "column_name": "OrderID", "referenced_column": "OrderID"],
                ])]
            + Catalog.table("Customers", id: 10, columns: [Catalog.column(1, "CustomerID", "int", nullable: false)])
            + Catalog.table("Orders", id: 11, columns: [Catalog.column(1, "OrderID", "int", nullable: false)])
    }

    // MARK: Rename

    @Test("A table is renamed with sp_rename, and the plan names what still uses the old name and what’s bound to it: catches a rename that silently breaks views")
    func renameTable() async throws {
        let answers = [ScriptingResponder.allFeatures,
                       ScriptingAnswer("WHERE d.referenced_id = OBJECT_ID(N'[dbo].[Orders]') AND d.referencing_id <> d.referenced_id",
                                       [["schema_name": "dbo", "name": "v_orders", "is_schema_bound_reference": "0"],
                                        ["schema_name": "dbo", "name": "v_bound", "is_schema_bound_reference": "1"]])]
        let session = ScriptingResponder.session(answers)
        let plan = try await SQLServerScripting.renamePlan(.object(Self.ref("Orders"), .table), to: "Sales", server: server, session: session)
        #expect(plan.statements == ["EXEC sys.sp_rename @objname = N'[dbo].[Orders]', @newname = N'Sales', @objtype = N'OBJECT';"])
        #expect(plan.notes == ["These still use the old name and stop working until they’re changed: “dbo.v_orders”.",
                               "These are bound to it with SCHEMABINDING and stop the change until they’re dropped or altered: “dbo.v_bound”."])
        #expect(plan.runsInTransaction && !plan.requiresRebuild)
    }

    @Test("A view is made again under its new name with its index, triggers, permissions and comments, and the old one dropped: catches sp_rename’s stale view text")
    func renameView() async throws {
        let scope = Catalog.scope("v_orders")
        let answers = [ScriptingResponder.allFeatures,
                       ScriptingAnswer(Catalog.module, scope: scope, [["object_id": "12", "type": "V ", "schema_name": "dbo", "name": "v_orders",
                                                                       "definition": "CREATE VIEW dbo.v_orders WITH SCHEMABINDING AS SELECT OrderID FROM dbo.Orders",
                                                                       "uses_ansi_nulls": "1", "uses_quoted_identifier": "1"]]),
                       ScriptingAnswer("WHERE ep.major_id = @id AND ep.class IN (1, 2)", scope: scope, [["class": "1", "minor_id": "0", "name": "MS_Description", "value": "Open orders"]]),
                       ScriptingAnswer("WHERE perm.class = 1 AND perm.major_id = @id AND perm.state", scope: scope, [["state": "G", "permission_name": "SELECT", "grantee": "reader"]]),
                       ScriptingAnswer(Catalog.columns, scope: scope, [Catalog.column(1, "OrderID", "int", nullable: false)]),
                       ScriptingAnswer(Catalog.indexes, scope: scope, [["index_id": "1", "name": "CIX_v_orders", "type": "1", "is_unique": "1", "is_primary_key": "0",
                                                                        "is_unique_constraint": "0", "data_space": "PRIMARY", "data_space_type": "FG"]]),
                       ScriptingAnswer(Catalog.indexColumns, scope: scope, [["index_id": "1", "name": "OrderID", "key_ordinal": "1"]]),
                       ScriptingAnswer(Catalog.triggers, scope: scope, [["object_id": "30", "name": "trg_v", "is_disabled": "0", "is_instead_of_trigger": "1",
                                                                         "definition": "CREATE TRIGGER dbo.trg_v ON dbo.v_orders INSTEAD OF DELETE AS RETURN;",
                                                                         "uses_ansi_nulls": "1", "uses_quoted_identifier": "1"]])]
        let session = ScriptingResponder.session(answers)
        let plan = try await SQLServerScripting.renamePlan(.object(Self.ref("v_orders"), .view), to: "v_open", server: server, session: session)
        #expect(plan.statements == [
            "CREATE VIEW [dbo].[v_open] WITH SCHEMABINDING AS SELECT OrderID FROM dbo.Orders",
            "CREATE UNIQUE CLUSTERED INDEX [CIX_v_orders] ON [dbo].[v_open] ([OrderID]);",
            "CREATE TRIGGER dbo.trg_v ON [dbo].[v_open] INSTEAD OF DELETE AS RETURN;",
            "DROP VIEW [dbo].[v_orders];",
            "GRANT SELECT ON [dbo].[v_open] TO [reader];",
            "EXEC sys.sp_addextendedproperty @name = N'MS_Description', @value = N'Open orders', @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'VIEW', @level1name = N'v_open';",
        ])
        #expect(plan.notes.first?.contains("made again under the new name") == true)
    }

    @Test("Columns, databases, logins and users are renamed in SQL Server’s own words; a schema can’t be, and says how instead: catches ALTER SCHEMA … RENAME sent")
    func renameOthers() async throws {
        let answers = [ScriptingResponder.allFeatures, ScriptingAnswer("SELECT dp.type FROM sys.database_principals AS dp WHERE dp.name = N'ana';", [["type": "R"]])]
        let session = ScriptingResponder.session(answers)
        let column = try await SQLServerScripting.renamePlan(.other(kind: "column", database: "shop", schema: "dbo", name: "Note", parent: Self.ref("Orders")),
                                                             to: "Comment", server: server, session: session)
        #expect(column.statements == ["EXEC sys.sp_rename @objname = N'[dbo].[Orders].[Note]', @newname = N'Comment', @objtype = N'COLUMN';"])
        #expect(column.notes.first == "Checks, defaults and computed columns follow the new name; views, procedures and functions don’t.")
        let database = try await SQLServerScripting.renamePlan(.other(kind: "database", database: "shop", schema: nil, name: "shop", parent: nil),
                                                               to: "store", server: server, session: session)
        #expect(database.statements == ["ALTER DATABASE [shop] MODIFY NAME = [store];"] && !database.runsInTransaction)
        let login = try await SQLServerScripting.renamePlan(SQLServerScriptTargetKind.login.target(database: nil, name: "pug"), to: "puggle", server: server, session: session)
        #expect(login.statements == ["ALTER LOGIN [pug] WITH NAME = [puggle];"])
        let role = try await SQLServerScripting.renamePlan(SQLServerScriptTargetKind.role.target(database: "shop", name: "ana"), to: "readers", server: server, session: session)
        #expect(role.statements == ["ALTER ROLE [ana] WITH NAME = [readers];"])
        let index = try await SQLServerScripting.renamePlan(.index(Self.ref("Orders"), "IX_a"), to: "IX_b", server: server, session: session)
        #expect(index.statements == ["EXEC sys.sp_rename @objname = N'[dbo].[Orders].[IX_a]', @newname = N'IX_b', @objtype = N'INDEX';"])
        let schema = await #expect(throws: SQLServerScriptingError.self) {
            try await SQLServerScripting.renamePlan(.schema(database: "shop", name: "sales"), to: "sales2", server: server, session: session)
        }
        #expect(schema?.message.contains("ALTER SCHEMA … TRANSFER") == true)
        await #expect(throws: SQLServerScriptingError.self) {
            try await SQLServerScripting.renamePlan(.object(Self.ref("Orders"), .table), to: "  ", server: server, session: session)
        }
    }

    // MARK: Delete

    @Test("Deleting drops foreign keys between the objects first, then what uses something before what it uses, and lists what else depends on them: catches a drop that fails on its order")
    func dropObjects() async throws {
        let session = ScriptingResponder.session(Self.graph)
        let targets: [RelationalDefinitionTarget] = [.object(Self.ref("Customers"), .table), .object(Self.ref("Orders"), .table), .object(Self.ref("v_orders"), .view)]
        let plan = try await SQLServerScripting.dropPlan(targets, server: server, session: session)
        #expect(plan.statements == ["ALTER TABLE [dbo].[Orders] DROP CONSTRAINT [FK_Orders_Customers];", "DROP VIEW [dbo].[v_orders];", "DROP TABLE [dbo].[Orders];",
                                    "DROP TABLE [dbo].[Customers];"])
        #expect(plan.referencingForeignKeys == [RelationalConstraintReference(table: Self.ref("OrderLines"), constraint: "FK_Lines_Orders", columns: ["OrderID"],
                                                                              referencedColumns: ["OrderID"])])
        #expect(plan.dependents == [.routine(RelationalRoutine(database: "shop", schema: "dbo", name: "p", routineID: "13", kind: .procedure, language: "SQL")),
                                    .object(Self.ref("v_bound"), .view)])
        #expect(plan.notes.contains("These foreign keys point at a table being deleted and stop the drop unless they’re dropped too: “FK_Lines_Orders” in “dbo.OrderLines”."))
        #expect(plan.notes.contains("These use what’s deleted and stop working: “dbo.p”."))
        #expect(plan.notes.contains("These are bound with SCHEMABINDING to what’s deleted and stop the drop unless they’re deleted too: “dbo.v_bound”."))
        #expect(plan.runsInTransaction)
        let forced = try await SQLServerScripting.dropPlan(targets, options: SQLServerDropOptions(dropsReferencingForeignKeys: true, checkExistence: true),
                                                           server: server, session: session)
        #expect(forced.statements.prefix(2) == ["ALTER TABLE [dbo].[Orders] DROP CONSTRAINT [FK_Orders_Customers];", "ALTER TABLE [dbo].[OrderLines] DROP CONSTRAINT [FK_Lines_Orders];"])
        #expect(forced.statements.contains("DROP TABLE IF EXISTS [dbo].[Customers];"))
    }

    @Test("Deleting a system-versioned table turns versioning off first and keeps its history table, saying so: catches DROP TABLE refused on a temporal table")
    func dropTemporal() async throws {
        let answers = [ScriptingResponder.allFeatures, ScriptingAnswer(Catalog.dependencyObjects, [["object_id": "14", "schema_name": "dbo", "name": "Accounts", "type": "U "]]),
                       ScriptingAnswer("FROM sys.tables AS t JOIN sys.tables AS h", [["schema_name": "dbo", "name": "AccountsHistory"]])]
            + Catalog.table("Accounts", id: 14, columns: [Catalog.column(1, "ID", "int", nullable: false)],
                            header: ["temporal_type": "2", "history_schema": "dbo", "history_name": "AccountsHistory"])
        let session = ScriptingResponder.session(answers)
        let plan = try await SQLServerScripting.dropPlan([.object(Self.ref("Accounts"), .table)], server: server, session: session)
        #expect(plan.statements == ["ALTER TABLE [dbo].[Accounts] SET (SYSTEM_VERSIONING = OFF);", "DROP TABLE [dbo].[Accounts];"])
        #expect(plan.notes.contains("The history table “dbo.AccountsHistory” of “dbo.Accounts” stays, as an ordinary table."))
    }

    @Test("Deleting a database closes its connections when asked and runs outside a transaction; one database at a time: catches DROP DATABASE inside a transaction")
    func dropDatabase() async throws {
        let session = ScriptingResponder.session([ScriptingResponder.allFeatures])
        let database = SQLServerScriptTargetKind.database.target(database: "old", name: "old")
        let plan = try await SQLServerScripting.dropPlan([database], options: SQLServerDropOptions(closesConnections: true), server: server, session: session)
        #expect(plan.statements == ["IF DB_ID(N'old') IS NOT NULL\n    ALTER DATABASE [old] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;", "DROP DATABASE [old];"])
        #expect(!plan.runsInTransaction && plan.notes.contains("Deleting a database can’t be undone and doesn’t run in a transaction."))
        let azure = ScriptingResponder.session(server: ScriptingServers.azure, [ScriptingResponder.allFeatures])
        #expect(try await SQLServerScripting.dropPlan([database], options: SQLServerDropOptions(closesConnections: true), server: ScriptingServers.azure,
                                                      session: azure).statements == ["DROP DATABASE [old];"])
        await #expect(throws: SQLServerScriptingError.self) {
            try await SQLServerScripting.dropPlan([.object(Self.ref("Orders"), .table), .object(RelationalObjectRef(database: "other", schema: "dbo", name: "T"), .table)],
                                                  server: server, session: session)
        }
    }
}
