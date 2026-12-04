import Foundation
import Testing
@testable import PuggleDBKit

/// The explorer tree against a scripted server: the folders each platform has, database badges, objects and their
/// folders, labels, filters, search results that land where the tree puts them, and stamps.
@Suite("SQL Server explorer tree", .timeLimit(.minutes(1)))
struct SQLServerExplorerTreeTests {
    static let showAll = SQLServerExplorerOptions(hidesSystemObjects: false)

    func tree(_ server: SQLServerServerInfo = .sql2022, options: SQLServerExplorerOptions = SQLServerExplorerOptions()) -> SQLServerExplorerTree {
        SQLServerExplorerTree(server: server, options: options)
    }

    /// The node of database `name` as the Databases folder lists it.
    func databaseNode(_ name: String = "shop") -> RelationalExplorerNode {
        SQLServerExplorerNodes.item(.database, [name], under: SQLServerExplorerNodes.folder(.databases, under: nil), title: name, isExpandable: true,
                                    database: name, values: ["name": name])
    }

    func kinds(_ nodes: [RelationalExplorerNode]) -> [String] {
        nodes.map(\.kind)
    }

    // MARK: Roots

    @Test("SQL Server’s top folders include Always On, dimmed while it isn’t enabled, and SQL Server Agent with its state: catches a dead Always On folder that errors when opened")
    func sqlServerRoots() async throws {
        let session = CatalogFake.session(rules: [.init("N'Agent XPs'", in: "master", CatalogFake.rows(["agent_xps"], [["0"]])
            + CatalogFake.rows(["status_desc"], [["Stopped"]]))])
        let roots = try await tree().roots(session: session)
        #expect(kinds(roots) == ["databases", "serverSecurity", "serverObjects", "alwaysOn", "management", "agent"])
        let alwaysOn = try #require(roots.first { $0.kind == "alwaysOn" })
        #expect(!alwaysOn.isExpandable && alwaysOn.isDimmed && alwaysOn.badges == [RelationalExplorerBadge("Not enabled")])
        #expect(roots.last?.badges == [RelationalExplorerBadge("Agent XPs off", style: .warning), RelationalExplorerBadge("Stopped", style: .warning)])
        #expect(roots.map(\.id) == ["databases", "serverSecurity", "serverObjects", "alwaysOn", "management", "agent"])
        let enabled = CatalogFake.session(features: SQLServerCatalogFeatures.sql2022.withHadr, rules: [.init("N'Agent XPs'", CatalogFake.rows(["agent_xps"], [["1"]])
            + CatalogFake.rows(["status_desc"], [["Running"]]))])
        let hadr = try await tree().roots(session: enabled)
        #expect(hadr.first { $0.kind == "alwaysOn" }?.isExpandable == true && hadr.last?.badges == [])
    }

    @Test("Azure SQL Database shows only Databases and Security, Managed Instance has no Always On, and Express has no Agent: catches server folders that fail on Azure")
    func platformRoots() async throws {
        let azure = try await tree(.azure).roots(session: CatalogFake.session(features: .azure, rules: []))
        #expect(kinds(azure) == ["databases", "serverSecurity"])
        let instance = try await tree(.managedInstance).roots(session: CatalogFake.session(rules: [.init("N'Agent XPs'", CatalogFake.rows(["agent_xps"], [["0"]])
            + CatalogFake.empty(["status_desc"]))]))
        #expect(kinds(instance) == ["databases", "serverSecurity", "serverObjects", "management", "agent"] && instance.last?.badges == [])
        let express = try await tree(.express).roots(session: CatalogFake.session(rules: []))
        #expect(kinds(express) == ["databases", "serverSecurity", "serverObjects", "alwaysOn", "management"])
        let security = try await tree(.azure).children(of: azure[1], session: CatalogFake.session(features: .azure, rules: []))
        #expect(kinds(security) == ["logins"])
    }

    // MARK: Databases

    static let databaseColumns = ["database_id", "name", "state", "state_desc", "user_access", "user_access_desc", "is_read_only", "is_in_standby",
                                  "collation_name", "compatibility_level", "recovery_model_desc", "create_date", "owner", "source_database_id", "is_ledger_on",
                                  "has_access", "is_system"]

    static func database(_ id: Int, _ name: String, state: Int = 0, system: Bool = false, _ values: [String: String?] = [:]) -> [String?] {
        var row: [String: String?] = ["database_id": String(id), "name": name, "state": String(state), "user_access": "0", "is_read_only": "0",
                                      "is_in_standby": "0", "compatibility_level": "160", "has_access": "1", "is_system": system ? "1" : "0",
                                      "owner": "sa", "is_ledger_on": "0"]
        row.merge(values) { _, new in new }
        return databaseColumns.map { row[$0] ?? nil }
    }

    static func databasesSession(_ features: SQLServerCatalogFeatures = .sql2022) -> ScriptedRelationalSession {
        CatalogFake.session(features: features, rules: [.init("FROM sys.databases AS d", in: "master", CatalogFake.rows(databaseColumns, [
            database(9, "agdb"), database(6, "archive", state: 6), database(7, "locked", ["has_access": "0"]), database(1, "master", system: true),
            database(3, "model", system: true), database(4, "msdb", system: true), database(8, "restoring", state: 1),
            database(10, "ro", ["is_read_only": "1", "user_access": "1"]), database(5, "shop"), database(11, "snap", ["source_database_id": "5"]),
            database(2, "tempdb", system: true),
        ]) + CatalogFake.rows(["name", "synchronization_state_desc", "role_desc"], [["agdb", "SYNCHRONIZED", "PRIMARY"]])
            + CatalogFake.rows(["name", "mirroring_role_desc", "mirroring_state_desc"], []))])
    }

    @Test("Databases show their state as badges, and those that can’t be read are dimmed and closed; system databases and snapshots get folders: catches an offline database that errors when expanded")
    func databases() async throws {
        let session = Self.databasesSession()
        let tree = tree(options: Self.showAll)
        let folder = SQLServerExplorerNodes.folder(.databases, under: nil)
        let children = try await tree.children(of: folder, session: session)
        #expect(children.map(\.title) == ["System Databases", "Database Snapshots", "agdb", "archive", "locked", "restoring", "ro", "shop"])
        #expect(children[0].detail == "4" && children[1].detail == "1")
        func named(_ title: String) throws -> RelationalExplorerNode { try #require(children.first { $0.title == title }) }
        let archive = try named("archive")
        #expect(archive.badges == [RelationalExplorerBadge("Offline")] && archive.isDimmed && !archive.isExpandable)
        #expect(try named("restoring").badges == [RelationalExplorerBadge("Restoring", style: .warning)] && !(try named("restoring")).isExpandable)
        #expect(try named("locked").badges == [RelationalExplorerBadge("No access")] && !(try named("locked")).isExpandable)
        #expect(try named("ro").badges == [RelationalExplorerBadge("Read-only", style: .info), RelationalExplorerBadge("Single user", style: .warning)])
        #expect(try named("agdb").badges == [RelationalExplorerBadge("Primary", style: .accent), RelationalExplorerBadge("Synchronized", style: .info)])
        let shop = try named("shop")
        #expect(shop.id == "databases/database:shop" && shop.isExpandable && shop.badges.isEmpty && shop.database == "shop")
        #expect(shop.target == .other(kind: "database", database: "shop", schema: nil, name: "shop", parent: nil) && shop.values["compatibility_level"] == "160")
        let system = try await tree.children(of: children[0], session: session)
        #expect(system.map(\.id) == ["databases/systemDatabases/database:master", "databases/systemDatabases/database:model",
                                     "databases/systemDatabases/database:msdb", "databases/systemDatabases/database:tempdb"])
        #expect(try await tree.children(of: children[1], session: session).map(\.title) == ["snap"])
        let hidden = try await self.tree().children(of: folder, session: session)
        #expect(!hidden.contains { $0.kind == "systemDatabases" } && hidden.first?.kind == "databaseSnapshots")
    }

    @Test("A tree that shows one database asks only for it, and Azure SQL Database falls back to the signed-in database when master won’t answer: catches a contained user seeing nothing")
    func oneDatabase() async throws {
        let session = CatalogFake.session(rules: [.init("FROM sys.databases AS d", in: "master", respond: { sql, parameters, _ in
            guard sql.contains("d.name = @only"), parameters.contains(SQLServerCatalogText.name("@only", "shop")) else {
                return [.message(Scripted.error("Expected only shop to be asked for."))]
            }
            return CatalogFake.rows(Self.databaseColumns, [Self.database(5, "shop")]) + CatalogFake.empty() + CatalogFake.empty()
        })])
        let one = tree(options: SQLServerExplorerOptions(showsAllDatabases: false, database: "shop", hidesSystemObjects: false))
        let children = try await one.children(of: SQLServerExplorerNodes.folder(.databases, under: nil), session: session)
        #expect(children.map(\.title) == ["shop"] && children[0].id == "databases/database:shop")
        let azure = CatalogFake.session(features: .azure, defaultDatabase: "sales", rules: [])
        let fallback = try await tree(.azure).children(of: SQLServerExplorerNodes.folder(.databases, under: nil), session: azure)
        #expect(fallback.map(\.title) == ["sales"] && fallback[0].isExpandable)
    }

    @Test("A database’s folders are SQL Server’s, with Query Store badged by its state; Azure SQL Database trades Service Broker for its own Extended Events: catches a Service Broker folder on Azure")
    func databaseFolders() async throws {
        let rules: [CatalogFake.Rule] = [.init("AS has_diagrams", CatalogFake.rows(["has_diagrams"], [["1"]])
            + CatalogFake.rows(["actual_state_desc", "readonly_reason"], [["READ_ONLY", "65536"]]))]
        let folders = try await tree().children(of: databaseNode(), session: CatalogFake.session(rules: rules))
        #expect(kinds(folders) == ["databaseDiagrams", "tables", "views", "externalResources", "synonyms", "programmability", "queryStore", "serviceBroker",
                                   "storage", "databaseSecurity"])
        #expect(folders.first { $0.kind == "queryStore" }?.badges == [RelationalExplorerBadge("Read-only", style: .warning)])
        #expect(folders[1].id == "databases/database:shop/tables" && folders[1].database == "shop")
        let azure = try await tree(.azure).children(of: databaseNode(), session: CatalogFake.session(features: .azure, rules: [
            .init("AS has_diagrams", CatalogFake.rows(["has_diagrams"], [["0"]]) + CatalogFake.empty(["actual_state_desc", "readonly_reason"])),
        ]))
        #expect(kinds(azure) == ["tables", "views", "externalResources", "synonyms", "programmability", "queryStore", "extendedEvents", "storage", "databaseSecurity"])
    }

    @Test("Grouped by schema, a database lists its schemas, the built-in ones in a folder, and each schema holds its objects’ folders limited to it: catches every schema showing every table")
    func groupedBySchema() async throws {
        let session = CatalogFake.session(rules: [
            .init("AS has_diagrams", CatalogFake.rows(["has_diagrams"], [["0"]]) + CatalogFake.empty(["actual_state_desc", "readonly_reason"])),
            .init("FROM sys.schemas AS s ORDER BY s.name", CatalogFake.rows(["schema_id", "name", "owner"], [
                ["16384", "db_owner", "db_owner"], ["1", "dbo", "dbo"], ["5", "sales", "dbo"], ["4", "sys", "sys"],
            ])),
            .init("AS filetable_count", respond: { sql, parameters, _ in
                #expect(sql.contains("s.name = @schema_group") && parameters.contains(SQLServerCatalogText.name("@schema_group", "sales")))
                return CatalogFake.rows(["system_count", "filetable_count", "external_count", "graph_count", "dropped_count"], [["0", "0", "0", "0", "0"]])
                    + CatalogRows.objects([CatalogRows.object(1, "sales", "Orders")])
            }),
        ])
        let grouped = tree(options: SQLServerExplorerOptions(hidesSystemObjects: false, groupsBySchema: true))
        let children = try await grouped.children(of: databaseNode(), session: session)
        #expect(children.map(\.title) == ["dbo", "sales", "Built-in Schemas", "External Resources", "Programmability", "Query Store", "Service Broker",
                                          "Storage", "Security"])
        let sales = children[1]
        #expect(sales.kind == "schema" && sales.isExpandable && sales.id == "databases/database:shop/schema:sales" && sales.values["schema_group"] == "sales")
        let folders = try await grouped.children(of: sales, session: session)
        #expect(kinds(folders) == ["tables", "views", "synonyms", "programmability"] && folders[0].values["schema_group"] == "sales")
        let tables = try await grouped.children(of: folders[0], session: session)
        #expect(tables.map(\.id) == ["databases/database:shop/schema:sales/tables/table:sales.Orders"])
        let builtIn = try await grouped.children(of: children[2], session: session)
        #expect(builtIn.map(\.title) == ["db_owner", "sys"])
    }

    // MARK: Tables and their folders

    static func tablesSession(counts: [String?] = ["0", "0", "1", "2", "0"]) -> ScriptedRelationalSession {
        CatalogFake.session(rules: [
            .init("AS filetable_count", CatalogFake.rows(["system_count", "filetable_count", "external_count", "graph_count", "dropped_count"], [counts])
                + CatalogRows.objects([
                    CatalogRows.object(1, "dbo", "Orders", ["temporal_type": "2", "history_schema": "dbo", "history_name": "OrdersHistory", "row_count": "1234"]),
                    CatalogRows.object(2, "dbo", "Hot", ["is_memory_optimized": "1", "row_count": "1"]),
                    CatalogRows.object(3, "x:y", "a/b.c", ["ledger_type": "2"]),
                ])),
            .init("DECLARE @columns_of int", CatalogFake.rows(["object_id", "column_object_id"], [["1", "1"]]) + CatalogRows.columns([
                CatalogRows.column(1, "id", ["is_nullable": "0", "in_primary_key": "1"]),
                CatalogRows.column(2, "customer_id", ["is_nullable": "0", "in_foreign_key": "1"]),
                CatalogRows.column(3, "total", type: "decimal", maxLength: 9, precision: 10, scale: 2, ["is_computed": "1", "computed_definition": "(1)"]),
                CatalogRows.column(4, "phone", type: "Phone", maxLength: 40, ["system_type_name": "nvarchar", "type_is_user_defined": "1", "type_schema": "dbo"]),
                CatalogRows.column(5, "valid_from", type: "datetime2", maxLength: 8, precision: 27, scale: 7,
                                   ["is_hidden": "1", "generated_always_type": "1", "is_nullable": "0"]),
            ])),
        ])
    }

    @Test("The Tables folder starts with its non-empty subfolders and their counts, then tables with their rows, disk-based first; names with path characters get escaped ids: catches two tables sharing one id")
    func tables() async throws {
        let session = Self.tablesSession()
        let tables = SQLServerExplorerNodes.folder(.tables, under: databaseNode())
        let children = try await tree().children(of: tables, session: session)
        #expect(children.map(\.title) == ["External Tables", "Graph Tables", "dbo.Orders", "dbo.Hot", "x:y.a/b.c"])
        #expect(children[0].detail == "1" && children[1].detail == "2")
        let orders = children[2]
        #expect(orders.id == "databases/database:shop/tables/table:dbo.Orders" && orders.kind == "table" && orders.detail == 1234.formatted() + " rows")
        #expect(orders.badges == [RelationalExplorerBadge("System-versioned", style: .info)] && orders.isExpandable)
        #expect(orders.object == RelationalObjectRef(database: "shop", schema: "dbo", name: "Orders") && SQLServerExplorerTree.traits(of: orders) == .temporal)
        #expect(children[3].badges == [RelationalExplorerBadge("Memory-optimized", style: .info)] && children[3].detail == "1 row")
        #expect(children[4].id == "databases/database:shop/tables/table:x%3Ay.a%2Fb%2Ec")
        #expect(children[4].badges == [RelationalExplorerBadge("Updatable ledger", style: .info)])
        let sql = try #require(session.calls.last?.sql)
        #expect(sql.contains("ISNULL(t.is_memory_optimized, 0), s.name, o.name") && sql.contains("AS filetable_count"))
        let folders = try await tree().children(of: orders, session: session)
        #expect(kinds(folders) == ["columns", "keys", "constraints", "triggers", "indexes", "statistics", "table"])
        #expect(folders.last?.id == "databases/database:shop/tables/table:dbo.Orders/table:dbo.OrdersHistory")
        #expect(folders.last.map(SQLServerExplorerTree.traits(of:)) == .historyTable && folders[0].values["parent_type"] == "U")
        let history = try await tree().children(of: try #require(folders.last), session: session)
        #expect(kinds(history) == ["columns", "constraints", "indexes", "statistics"])
    }

    @Test("The Tables folder’s counts are summed over each table’s flags worked out first, since the server won’t aggregate a subquery: catches a Tables folder that fails on every server")
    func tableCounts() async throws {
        let session = Self.tablesSession()
        _ = try await tree().children(of: SQLServerExplorerNodes.folder(.tables, under: databaseNode()), session: session)
        let sql = try #require(session.calls.last?.sql)
        #expect(sql.contains("SELECT SUM(x.system_count) AS system_count, SUM(x.filetable_count) AS filetable_count"))
        #expect(sql.contains("FROM (SELECT CASE WHEN (o.is_ms_shipped = 1 OR CAST(CASE WHEN EXISTS"))
        #expect(!sql.contains("SUM(CASE WHEN"))
    }

    @Test("Folders for what a server doesn’t have list nothing rather than ask: catches SQL Server 2022 asked for external models or a database’s own event sessions")
    func missingFeatures() async throws {
        let session = CatalogFake.session(rules: [])
        let resources = SQLServerExplorerNodes.folder(.externalResources, under: databaseNode())
        for kind in [SQLServerExplorerKind.externalModels, .externalLanguages] {
            let old = CatalogFake.session(features: .sql2017, rules: [])
            #expect(try await tree().children(of: SQLServerExplorerNodes.folder(kind, under: resources), session: old).isEmpty)
            #expect(old.calls.allSatisfy { $0.sql == SQLServerCatalogFeatures.probeSQL })
        }
        #expect(try await tree().children(of: SQLServerExplorerNodes.folder(.externalModels, under: resources), session: session).isEmpty)
        let sessions = SQLServerExplorerNodes.folder(.eventSessions, under: SQLServerExplorerNodes.folder(.extendedEvents, under: databaseNode()))
        #expect(try await tree().children(of: sessions, session: session).isEmpty)
        #expect(session.calls.allSatisfy { $0.sql == SQLServerCatalogFeatures.probeSQL })
        let resourcesOnOld = try await tree(.sql2017Windows).children(of: resources, session: CatalogFake.session(features: .sql2017, rules: []))
        #expect(kinds(resourcesOnOld) == ["externalDataSources", "externalFileFormats", "externalLibraries"])
    }

    @Test("Columns read like “PK, int, not null” with key symbols, computed and alias types said, and hidden ones badged: catches an alias column shown as its base type alone")
    func columns() async throws {
        let session = Self.tablesSession()
        let table = SQLServerExplorerNodes.item(.table, ["dbo", "Orders"], under: SQLServerExplorerNodes.folder(.tables, under: databaseNode()), title: "dbo.Orders",
                                                isExpandable: true, object: RelationalObjectRef(database: "shop", schema: "dbo", name: "Orders"),
                                                values: ["type": "U", "parent_type": "U"])
        let folder = try #require(try await tree().children(of: table, session: session).first)
        let columns = try await tree().children(of: folder, session: session)
        #expect(columns.map(\.detail) == ["PK, int, not null", "FK, int, not null", "Computed, decimal(10,2), null", "dbo.Phone(nvarchar(20)), null",
                                          "datetime2(7), not null"])
        #expect(columns.map(\.symbol) == ["key.fill", "key", "number", "textformat", "calendar.badge.clock"])
        #expect(columns[4].badges == [RelationalExplorerBadge("Hidden")])
        #expect(columns[0].id == "databases/database:shop/tables/table:dbo.Orders/columns/column:id")
        #expect(columns[0].target == .other(kind: "column", database: "shop", schema: "dbo", name: "id",
                                            parent: RelationalObjectRef(database: "shop", schema: "dbo", name: "Orders")))
        let filtered = try await tree().children(of: folder, filter: SQLServerExplorerFilter(name: "_ID", inPrimaryKey: false), session: session)
        #expect(filtered.map(\.title) == ["customer_id"])
    }

    @Test("Keys say clustered or not and where a foreign key points; constraints and indexes say what they are, dimmed when disabled: catches a disabled foreign key looking enforced")
    func keysConstraintsAndIndexes() async throws {
        let session = CatalogFake.session(rules: [
            .init("FROM sys.key_constraints AS kc", CatalogFake.rows(["name", "type", "index_type", "is_disabled", "referenced_schema", "referenced_table",
                                                                       "is_not_trusted", "sort_order"], [
                ["PK_Orders", "PK", "1", "0", nil, nil, "0", "0"], ["UQ_Orders_code", "UQ", "2", "0", nil, nil, "0", "1"],
                ["FK_Orders_Customers", "F", nil, "1", "dbo", "Customers", "1", "2"],
            ])),
            .init("FROM sys.check_constraints AS cc", CatalogFake.rows(["name", "type", "definition", "is_disabled", "is_not_trusted", "column_name"], [
                ["CK_total", "C", "([total]>=(0))", "0", "1", "total"], ["DF_total", "D", "((0))", "0", "0", "total"],
                ["EC_knows", "EC", nil, "0", "0", nil],
            ])),
            .init("FROM sys.indexes AS i", CatalogFake.rows(["index_id", "name", "type", "is_unique", "is_primary_key", "is_unique_constraint", "is_disabled",
                                                             "has_filter", "xml_index_type"], [
                ["2", "CS", "6", "0", "0", "0", "1", "0", nil], ["3", "IX_open", "2", "0", "0", "0", "0", "1", nil], ["1", "PK_Orders", "1", "1", "1", "0", "0", "0", nil],
                ["4", "UX_hash", "7", "1", "0", "0", "0", "0", nil], ["5", "PXML", "3", "0", "0", "0", "0", "0", "0"],
            ])),
        ])
        let table = SQLServerExplorerNodes.item(.table, ["dbo", "Orders"], under: databaseNode(), title: "dbo.Orders",
                                                object: RelationalObjectRef(database: "shop", schema: "dbo", name: "Orders"), values: ["parent_type": "U"])
        let tree = tree()
        let keys = try await tree.children(of: SQLServerExplorerNodes.folder(.keys, under: table, values: ["parent_type": "U"]), session: session)
        #expect(kinds(keys) == ["primaryKey", "uniqueKey", "foreignKey"] && keys.map(\.detail) == ["Clustered", "Non-Clustered", "→ dbo.Customers"])
        #expect(keys[2].isDimmed && keys[2].badges == [RelationalExplorerBadge("Disabled"), RelationalExplorerBadge("Not trusted", style: .warning)])
        #expect(keys[0].values["parent_type"] == "U" && keys[0].target == .other(kind: "primaryKey", database: "shop", schema: "dbo", name: "PK_Orders",
                                                                                 parent: table.object))
        let constraints = try await tree.children(of: SQLServerExplorerNodes.folder(.constraints, under: table), session: session)
        #expect(kinds(constraints) == ["checkConstraint", "defaultConstraint", "edgeConstraint"])
        #expect(constraints.map(\.detail) == ["([total]>=(0))", "total = ((0))", nil] && constraints[0].badges == [RelationalExplorerBadge("Not trusted", style: .warning)])
        let indexes = try await tree.children(of: SQLServerExplorerNodes.folder(.indexes, under: table), session: session)
        #expect(indexes.map(\.detail) == ["Non-Clustered Columnstore", "Non-Unique, Non-Clustered", "Unique, Clustered", "Unique, Hash", "Primary XML"])
        #expect(indexes[0].isDimmed && indexes[1].badges == [RelationalExplorerBadge("Filtered", style: .info)])
        #expect(indexes[2].target == .index(RelationalObjectRef(database: "shop", schema: "dbo", name: "Orders"), "PK_Orders"))
    }

    @Test("A procedure’s parameters say their type, direction and default, and end with what it returns: catches an OUTPUT parameter shown as an input")
    func parameters() async throws {
        let routineColumns = ["object_id", "schema_name", "name", "type", "is_ms_shipped", "is_encrypted", "uses_native_compilation", "comment", "header"]
        let parameterColumns = ["object_id", "parameter_id", "name", "type_name", "system_type_name", "type_is_user_defined", "type_is_assembly", "type_is_table",
                                "type_schema", "max_length", "precision", "scale", "is_output", "is_readonly", "has_default_value", "default_value"]
        let session = CatalogFake.session(rules: [.init("o.object_id = OBJECT_ID(@name)",
            CatalogFake.rows(routineColumns, [["1", "dbo", "usp", "P", "0", "0", "0", nil, "CREATE PROCEDURE dbo.usp @a int = 1, @b money OUTPUT AS SELECT 1"]])
            + CatalogFake.rows(parameterColumns, [
                ["1", "1", "@a", "int", "int", "0", "0", "0", "sys", "4", "10", "0", "0", "0", "0", nil],
                ["1", "2", "@b", "money", "money", "0", "0", "0", "sys", "8", "19", "4", "1", "0", "0", nil],
            ])
            + CatalogFake.empty(["object_id", "column_id", "name"]))])
        let procedure = SQLServerExplorerNodes.item(.storedProcedure, ["dbo", "usp"], under: databaseNode(), title: "dbo.usp", isExpandable: true,
                                                    object: RelationalObjectRef(database: "shop", schema: "dbo", name: "usp"), values: ["type": "P", "parent_type": "P"])
        let folders = try await tree().children(of: procedure, session: session)
        #expect(kinds(folders) == ["parameters"])
        let parameters = try await tree().children(of: folders[0], session: session)
        #expect(parameters.map(\.title) == ["@a", "@b", "Returns"])
        #expect(parameters.map(\.detail) == ["int, Input, Default 1", "money, Input/Output, No default", "integer"])
        #expect(parameters[1].symbol == "arrow.left.arrow.right.circle" && parameters[0].values["parent_type"] == "P")
    }

    // MARK: Lists, logs and Agent

    @Test("Plain lists run where their objects live (master, msdb or the database), dim what’s disabled, and start with their System folder when system objects show: catches the Agent’s alerts read from the user’s database")
    func lists() async throws {
        let session = CatalogFake.session(rules: [
            .init("FROM sys.credentials AS c", in: "master", CatalogFake.rows(["id", "name", "detail"], [["1", "backup", "AzureStorage"]])),
            .init("FROM msdb.dbo.sysalerts AS a", in: "msdb", CatalogFake.rows(["id", "name", "disabled", "detail"], [["1", "Severity 17", "1", "Severity 17"]])),
            .init("FROM sys.service_message_types AS x", in: "shop", CatalogFake.rows(["id", "name", "detail"], [["65536", "//pug/request", "WELL_FORMED_XML"]])),
        ])
        let security = SQLServerExplorerNodes.folder(.serverSecurity, under: nil)
        let credentials = try await tree().children(of: SQLServerExplorerNodes.folder(.credentials, under: security), session: session)
        #expect(credentials.map(\.title) == ["backup"] && credentials[0].detail == "AzureStorage" && credentials[0].database == nil)
        #expect(credentials[0].target == .other(kind: "credential", database: nil, schema: nil, name: "backup", parent: nil))
        let alerts = try await tree().children(of: SQLServerExplorerNodes.folder(.alerts, under: SQLServerExplorerNodes.folder(.agent, under: nil)), session: session)
        #expect(alerts[0].isDimmed && alerts[0].badges == [RelationalExplorerBadge("Disabled")])
        let broker = SQLServerExplorerNodes.folder(.serviceBroker, under: databaseNode())
        let shown = try await tree(options: Self.showAll).children(of: SQLServerExplorerNodes.folder(.messageTypes, under: broker), session: session)
        #expect(kinds(shown) == ["systemMessageTypes", "messageType"] && shown[1].database == "shop")
        let hidden = try await tree().children(of: SQLServerExplorerNodes.folder(.messageTypes, under: broker), session: session)
        #expect(kinds(hidden) == ["messageType"])
    }

    @Test("Error logs list the current log and archives, and when the server won’t list them the current log is still there to open: catches a read-only connection with no logs at all")
    func logs() async throws {
        let logs = SQLServerExplorerNodes.folder(.serverLogs, under: SQLServerExplorerNodes.folder(.management, under: nil))
        let listing = CatalogFake.session(rules: [.init("EXEC sys.sp_enumerrorlogs", CatalogFake.rows(["Archive #", "Date", "Log File Size (Byte)"], [
            ["0", "11/29/2026 10:00", "1024"], ["1", "11/28/2026 09:00", "2048"],
        ]))])
        #expect(try await tree().children(of: logs, session: listing).map(\.title) == ["Current", "Archive #1"])
        let refusing = CatalogFake.session(rules: [])
        let fallback = try await tree().children(of: logs, session: refusing)
        #expect(fallback.map(\.title) == ["Current"] && fallback[0].values["archive"] == "0")
    }

    @Test("Jobs show their category, dimmed when disabled and badged while running: catches a running job that looks idle")
    func jobs() async throws {
        let session = CatalogFake.session(rules: [
            .init("FROM msdb.dbo.sysjobs_view AS j", in: "msdb", CatalogFake.rows(["job_id", "name", "enabled", "category", "owner"], [
                ["0A1B2C3D-0000-0000-0000-000000000001", "Backup", "1", "Database Maintenance", "sa"],
                ["0a1b2c3d-0000-0000-0000-000000000002", "Old", "0", "[Uncategorized (Local)]", "sa"],
            ])),
            .init("FROM msdb.dbo.sysjobactivity AS ja", in: "msdb", CatalogFake.rows(["job_id"], [["0a1b2c3d-0000-0000-0000-000000000001"]])),
        ])
        let jobs = try await tree().children(of: SQLServerExplorerNodes.folder(.jobs, under: SQLServerExplorerNodes.folder(.agent, under: nil)), session: session)
        #expect(jobs.map(\.title) == ["Backup", "Old"] && jobs[0].detail == "Database Maintenance")
        #expect(jobs[0].badges == [RelationalExplorerBadge("Running", style: .accent)] && !jobs[0].isDimmed)
        #expect(jobs[1].badges == [RelationalExplorerBadge("Disabled")] && jobs[1].isDimmed)
        let agent = tree().agent(SQLServerExplorerNodes.folder(.agent, under: nil), await tree().context(CatalogFake.session(rules: [])))
        #expect(kinds(agent) == ["jobs", "jobActivity", "operators", "proxies", "agentLogs"])
    }

    @Test("Users say what kind they are and are dimmed when they may not connect: catches guest looking usable")
    func users() async throws {
        let session = CatalogFake.session(rules: [.init("FROM sys.database_principals AS u", CatalogFake.rows(
            ["id", "name", "type", "default_schema_name", "authentication_type_desc", "login_name", "can_connect"], [
                ["1", "dbo", "S", "dbo", "INSTANCE", "sa", "1"], ["2", "guest", "S", "guest", "NONE", nil, "0"],
                ["5", "app", "S", "dbo", "DATABASE", nil, "1"], ["6", "pug@example.com", "E", "dbo", "EXTERNAL", nil, "1"],
            ]))])
        let users = try await tree(options: Self.showAll).children(of: SQLServerExplorerNodes.folder(.users, under: databaseNode()), session: session)
        #expect(users.map(\.detail) == ["SQL user", "Without login", "Contained user", "Microsoft Entra user"])
        #expect(users[1].isDimmed && users[1].badges == [RelationalExplorerBadge("No connect")])
        let sql = try #require(session.calls.last?.sql)
        #expect(!sql.contains("NOT IN (2, 3, 4)"))
        _ = try await tree().children(of: SQLServerExplorerNodes.folder(.users, under: databaseNode()), session: session)
        #expect(session.calls.last?.sql.contains("u.principal_id NOT IN (2, 3, 4)") == true)
    }

    @Test("Programmability shows deprecated rules and defaults, and plan guides, only when there are some, and no assemblies on Azure SQL Database: catches empty legacy folders on every database")
    func programmability() async throws {
        let rules: [CatalogFake.Rule] = [.init("AS plan_guides", CatalogFake.rows(["rules", "defaults", "plan_guides"], [["1", "0", "0"]]))]
        let folder = SQLServerExplorerNodes.folder(.programmability, under: databaseNode())
        let local = try await tree().children(of: folder, session: CatalogFake.session(rules: rules))
        #expect(kinds(local) == ["storedProcedures", "functions", "databaseTriggers", "assemblies", "types", "rules", "sequences"])
        let azure = try await tree(.azure).children(of: folder, session: CatalogFake.session(features: .azure, rules: rules))
        #expect(!kinds(azure).contains("assemblies"))
        let functions = try await tree(options: Self.showAll).children(of: SQLServerExplorerNodes.folder(.functions, under: folder),
                                                                     session: CatalogFake.session(rules: []))
        #expect(kinds(functions) == ["tableValuedFunctions", "scalarValuedFunctions", "aggregateFunctions", "systemFunctions"])
    }

    // MARK: Filters

    @Test("A folder’s filter goes to the server as parameters, LIKE’s wildcards in the text escaped: catches “a_b” matching every table named like a?b")
    func filters() async throws {
        let session = Self.tablesSession()
        let tables = SQLServerExplorerNodes.folder(.tables, under: databaseNode())
        let after = Date(timeIntervalSince1970: 1_796_000_000)
        let filter = SQLServerExplorerFilter(name: "a_b", nameMatch: .startsWith, owner: "dbo", createdAfter: after, isMemoryOptimized: true)
        _ = try await tree().children(of: tables, filter: filter, session: session)
        let call = try #require(session.calls.last)
        #expect(call.sql.contains("o.name LIKE @filter_name ESCAPE N'\\'") && call.sql.contains("ISNULL(t.is_memory_optimized, 0) = 1"))
        #expect(call.sql.contains("CONVERT(datetime2, @filter_after, 126)") && call.sql.contains("= @filter_owner"))
        #expect(call.parameters.contains(SQLServerCatalogText.text("@filter_name", "a\\_b%")))
        #expect(call.parameters.contains(SQLServerCatalogText.text("@filter_after", SQLServerExplorerTree.isoText(after))))
        #expect(SQLServerExplorerTree.isoText(Date(timeIntervalSince1970: 0)) == "1970-01-01T00:00:00")
        #expect(SQLServerExplorerFilter().isEmpty && !SQLServerExplorerFilter(schema: "dbo").isEmpty)
        _ = try await tree().children(of: tables, filter: SQLServerExplorerFilter(), session: session)
        #expect(session.calls.last?.parameters.isEmpty == true)
    }

    // MARK: Search

    static let searchColumns = ["database_name", "database_collation", "hit", "object_id", "schema_name", "name", "type", "is_ms_shipped", "is_tools_object", "is_memory_optimized",
                                "temporal_type", "is_external", "is_node", "is_edge", "is_filetable", "ledger_type", "is_dropped_ledger_table",
                                "ledger_view_type", "is_dropped_ledger_view", "history_parent_schema", "history_parent_name", "is_encrypted",
                                "uses_native_compilation", "column_name", "column_id", "match_rank"]

    static func hit(_ database: String, _ kind: String, _ schema: String?, _ name: String, type: String?, rank: Int = 2, _ values: [String: String?] = [:]) -> [String?] {
        var row: [String: String?] = ["database_name": database, "hit": kind, "object_id": "1", "schema_name": schema, "name": name, "type": type,
                                      "is_ms_shipped": "0", "is_tools_object": "0", "match_rank": String(rank)]
        row.merge(values) { _, new in new }
        return searchColumns.map { row[$0] ?? nil }
    }

    @Test("Search results have the ids the tree gives the same objects, so they can be revealed, best matches first: catches a result that can’t be found in the sidebar")
    func searchMatchesTree() async throws {
        let session = CatalogFake.session(rules: [
            .init("hits.*", in: "shop", CatalogFake.rows(Self.searchColumns, [
                Self.hit("shop", "column", "dbo", "Orders", type: "U", rank: 2, ["column_name": "order_id", "column_id": "1", "temporal_type": "2"]),
                Self.hit("shop", "object", "dbo", "Orders", type: "U", rank: 0, ["temporal_type": "2"]),
                Self.hit("shop", "object", "dbo", "OrdersHistory", type: "U", rank: 1, ["temporal_type": "1", "history_parent_schema": "dbo",
                                                                                       "history_parent_name": "Orders"]),
                Self.hit("shop", "object", "dbo", "usp_orders", type: "P", rank: 2),
                Self.hit("shop", "schema", "orders", "orders", type: nil, rank: 0, ["object_id": "5"]),
                Self.hit("shop", "principal", nil, "orders_reader", type: "R", rank: 1),
            ])),
            .init("FROM sys.server_principals AS p", in: "master", CatalogFake.rows(["name", "type", "is_disabled", "match_rank"], [["orders_app", "S", "1", "1"]])),
        ])
        let one = tree(options: SQLServerExplorerOptions(showsAllDatabases: false, database: "shop"))
        let results = try await one.search("orders", session: session, limit: 20)
        #expect(results.map(\.id) == [
            "databases/database:shop/tables/table:dbo.Orders",
            "databases/database:shop/databaseSecurity/schemas/schema:orders",
            "databases/database:shop/tables/table:dbo.Orders/table:dbo.OrdersHistory",
            "databases/database:shop/databaseSecurity/roles/databaseRoles/databaseRole:orders_reader",
            "serverSecurity/logins/login:orders_app",
            "databases/database:shop/programmability/storedProcedures/storedProcedure:dbo.usp_orders",
            "databases/database:shop/tables/table:dbo.Orders/columns/column:order_id",
        ])
        #expect(results[0].detail == "shop" && results[6].detail == "shop · dbo.Orders" && results[4].isDimmed)
        let tables = try await one.children(of: SQLServerExplorerNodes.folder(.tables, under: databaseNode()), session: Self.tablesSession())
        #expect(tables.first { $0.title == "dbo.Orders" }?.id == results[0].id)
        #expect(SQLServerExplorerTree.ancestorIDs(of: results[6].id) == ["databases", "databases/database:shop", "databases/database:shop/tables",
                                                                         "databases/database:shop/tables/table:dbo.Orders",
                                                                         "databases/database:shop/tables/table:dbo.Orders/columns"])
        let call = try #require(session.calls.first { $0.sql.contains("hits.*") })
        #expect(call.parameters.contains(SQLServerCatalogText.text("@pattern", "%orders%")) && call.parameters.contains(SQLServerCatalogText.int("@limit", 20)))
        #expect(try await one.search("  ", session: session, limit: 20).isEmpty)
    }

    @Test("Searching every database is one batch through three-part names, and a database that fails is skipped rather than failing the search: catches one offline database hiding every result")
    func searchAcrossDatabases() async throws {
        let crm = CatalogFake.rows(Self.searchColumns, [Self.hit("crm", "object", "dbo", "Customers", type: "U", rank: 0)])
        let refused: [RelationalEvent] = [.message(Scripted.error("The server principal is not able to access the database “shop”.", number: 916))]
        let session = CatalogFake.session(rules: [
            .init("FROM sys.databases AS d", in: "master", CatalogFake.rows(Self.databaseColumns, [
                Self.database(5, "crm"), Self.database(6, "gone", state: 6), Self.database(1, "master", system: true), Self.database(7, "shop"),
            ]) + CatalogFake.empty(["name"]) + CatalogFake.empty(["name"])),
            // The batch reads both; each database read alone answers for itself.
            .init("hits.*", in: "master") { sql, _, _ in
                switch (sql.contains("FROM [crm].sys.objects"), sql.contains("FROM [shop].sys.objects")) {
                case (true, true): crm + refused
                case (true, false): crm
                default: refused
                }
            },
            .init("FROM sys.server_principals AS p", in: "master", CatalogFake.empty(["name", "type", "is_disabled", "match_rank"])),
        ])
        let results = try await tree().search("customers", session: session, limit: 10)
        #expect(results.map(\.id) == ["databases/database:crm/tables/table:dbo.Customers"])
        let batch = try #require(session.calls.first { $0.sql.contains("FROM [crm].sys.objects") })
        #expect(batch.sql.contains("FROM [shop].sys.objects") && !batch.sql.contains("[gone].") && !batch.sql.contains("[master]."))
    }

    @Test("A batch a database cut short (dropped or closed while it ran) is read again a database at a time, so the others’ matches stay: catches results lost after a failing database")
    func searchAfterABatchIsCutShort() async throws {
        let session = CatalogFake.session(rules: [
            .init("FROM sys.databases AS d", in: "master", CatalogFake.rows(Self.databaseColumns, [Self.database(5, "crm"), Self.database(7, "shop")])
                + CatalogFake.empty(["name"]) + CatalogFake.empty(["name"])),
            .init("hits.*", in: "master") { sql, _, _ in
                switch (sql.contains("FROM [crm].sys.objects"), sql.contains("FROM [shop].sys.objects")) {
                case (true, true): [.message(Scripted.error("Database 'crm' cannot be opened. It is in the middle of a restore.", number: 927))]
                case (false, true): CatalogFake.rows(Self.searchColumns, [Self.hit("shop", "object", "dbo", "OrdersHistory", type: "U", rank: 0)])
                default: [.message(Scripted.error("Database 'crm' cannot be opened. It is in the middle of a restore.", number: 927))]
                }
            },
            .init("FROM sys.server_principals AS p", in: "master", CatalogFake.empty(["name", "type", "is_disabled", "match_rank"])),
        ])
        let results = try await tree().search("OrdersHistory", session: session, limit: 10)
        #expect(results.map(\.title) == ["dbo.OrdersHistory"] && results.first?.database == "shop")
        #expect(session.calls.filter { $0.sql.contains("hits.*") }.count == 3)
    }

    // MARK: Stamps and owners

    @Test("Catalog stamps read every database in one batch where the server allows it, and on Azure SQL Database each on its own: catches a refresh that misses dropped objects")
    func stamps() async throws {
        let stampColumns = ["database_name", "objects", "last_modified", "schemas", "principals", "principals_modified", "types"]
        let session = CatalogFake.session(rules: [
            .init("[shop].sys.objects", in: "master", CatalogFake.rows(stampColumns, [["shop", "40", "2026-11-29 10:00:00.000", "12", "15", nil, "1"]])
                + CatalogFake.rows(stampColumns, [["crm", "7", nil, "11", "14", nil, "0"]])),
            .init("CHECKSUM_AGG", in: "master", CatalogFake.rows(["databases", "last_created", "database_states"], [["6", "2026-11-29 09:00:00.000", "-123"]])
                + CatalogFake.rows(["logins", "logins_modified"], [["30", "2026-11-28 08:00:00.000"]])),
        ])
        let stamps = try await tree().catalogStamps(of: ["shop", "crm"], session: session)
        #expect(stamps[ScalarName("shop")] == SQLServerCatalogStamp(database: "shop", objects: 40, lastModified: "2026-11-29 10:00:00.000", schemas: 12,
                                                                   principals: 15, types: 1))
        #expect(stamps[ScalarName("crm")]?.objects == 7 && session.calls.last?.sql.contains("FROM [crm].sys.objects") == true)
        let server = try await tree().serverStamp(session: session)
        #expect(server == SQLServerServerStamp(databases: 6, databaseStates: -123, lastCreated: "2026-11-29 09:00:00.000", logins: 30,
                                               loginsModified: "2026-11-28 08:00:00.000"))
        let azure = CatalogFake.session(features: .azure, rules: [.init("FROM sys.objects", in: "sales", CatalogFake.rows(stampColumns, [["sales", "3", nil, "10", "12", nil, "0"]]))])
        let azureStamps = try await tree(.azure).catalogStamps(of: ["sales", "gone"], session: azure)
        #expect(azureStamps.keys.map(\.text).sorted() == ["sales"] && azure.calls.allSatisfy { !$0.sql.contains("[sales].") })
    }

    @Test("Catalog stamps keep apart two databases whose names differ only in how an accent is written, which a binary collation keeps apart, each read once through its own name: catches one database’s stamp taken for the other’s, so a change to it goes unseen")
    func twinStamps() async throws {
        let names = ["caf\u{E9}", "cafe\u{301}"]
        let stampColumns = ["database_name", "objects", "last_modified", "schemas", "principals", "principals_modified", "types"]
        let session = CatalogFake.session(rules: [
            .init("sys.objects", in: "master", CatalogFake.rows(stampColumns, [[names[0], "40", nil, "12", "15", nil, "1"]])
                + CatalogFake.rows(stampColumns, [[names[1], "7", nil, "11", "14", nil, "0"]])),
        ])
        let stamps = try await tree(Self.binaryServer).catalogStamps(of: [names[0], names[1], names[0]], session: session)
        #expect(stamps.count == 2 && stamps[ScalarName(names[0])]?.objects == 40 && stamps[ScalarName(names[1])]?.objects == 7, "\(stamps.keys)")
        #expect(stamps[ScalarName(names[1])].map { ScalarName.same($0.database, names[1]) } == true)
        // Byte by byte: `contains` would take either way of writing the accent for the other.
        let batch = Array((session.calls.last?.sql ?? "").utf8)
        func reads(_ name: String) -> Int {
            let part = Array("N'\(name)' AS database_name".utf8)
            return batch.indices.filter { batch[$0...].starts(with: part) }.count
        }
        #expect(reads(names[0]) == 1 && reads(names[1]) == 1, "\(reads(names[0])), \(reads(names[1]))")
    }

    @Test("Extended properties’ owners come from nodes: a view’s column is a VIEW’s, a table type’s column its TYPE’s: catches a description written to the hidden table of a table type")
    func propertyOwners() {
        let view = RelationalObjectRef(database: "shop", schema: "dbo", name: "v_orders")
        let column = RelationalExplorerNode(id: "c", kind: "column", title: "id", symbol: "", database: "shop", object: view,
                                            values: ["name": "id", "parent_type": "V"])
        #expect(SQLServerPropertyOwner(node: column) == .child("COLUMN", "id", of: view, objectType: "VIEW"))
        let hidden = RelationalObjectRef(database: "shop", schema: "dbo", name: "TT_OrderLines_1234")
        let typeColumn = RelationalExplorerNode(id: "t", kind: "column", title: "qty", symbol: "", database: "shop", object: hidden,
                                                values: ["name": "qty", "parent_type": "TT", "owner_name": "OrderLines"])
        #expect(SQLServerPropertyOwner(node: typeColumn) == .child("COLUMN", "qty", of: RelationalObjectRef(database: "shop", schema: "dbo", name: "OrderLines"),
                                                                    objectType: "TYPE"))
        let schema = RelationalExplorerNode(id: "s", kind: "schema", title: "sales", symbol: "", database: "shop", target: .schema(database: "shop", name: "sales"))
        #expect(SQLServerPropertyOwner(node: schema) == .schema("sales", in: "shop"))
        let folder = RelationalExplorerNode(id: "f", kind: "tables", title: "Tables", symbol: "", database: "shop")
        #expect(SQLServerPropertyOwner(node: folder) == nil)
    }

    // MARK: Names a binary collation keeps apart

    /// SQL Server 2022 whose server collation is binary.
    static let binaryServer = SQLServerServerInfo(serverName: "PUG", productVersion: "16.0.4135.4", majorVersion: 16, productLevel: "RTM",
                                                  edition: "Developer Edition (64-bit)", engineEdition: .enterprise, collation: "Latin1_General_100_BIN2",
                                                  login: "sa", hostPlatform: "Linux")

    @Test("Under a binary collation two databases, tables and columns whose names differ only in how an accent is written get an id each, and a search finds each where the tree puts it; under the usual collations ids keep names as written: catches two nodes sharing one id, or a search revealing the other twin")
    func binaryCollationIDs() async throws {
        let names = ["\u{E9}", "e\u{301}"]
        #expect(SQLServerExplorerNodes.escape(names[0], binary: true) == "%C3%A9" && SQLServerExplorerNodes.escape(names[1], binary: true) == "e%CC%81")
        #expect(SQLServerExplorerNodes.escape("a.b/%", binary: true) == "a%2Eb%2F%25" && ScalarName.same(SQLServerExplorerNodes.escape(names[1]), names[1]))
        // Databases’ names compare by the server’s collation; the names in each, by the database’s own.
        let session = CatalogFake.session(rules: [
            .init("FROM sys.databases AS d", in: "master", CatalogFake.rows(Self.databaseColumns, [
                Self.database(5, names[0], ["collation_name": "Latin1_General_100_BIN2"]), Self.database(6, names[1], ["collation_name": "SQL_Latin1_General_CP1_CI_AS"]),
            ]) + CatalogFake.empty(["name"]) + CatalogFake.empty(["name"])),
            // One result set a database, as the batch through three-part names returns them.
            .init("hits.*", in: "master", CatalogFake.rows(Self.searchColumns, [
                Self.hit(names[0], "object", "dbo", names[0], type: "U", rank: 0, ["database_collation": "Latin1_General_100_BIN2"]),
                Self.hit(names[0], "object", "dbo", names[1], type: "U", rank: 0, ["database_collation": "Latin1_General_100_BIN2"]),
            ]) + CatalogFake.rows(Self.searchColumns, [
                Self.hit(names[1], "object", "dbo", names[0], type: "U", rank: 0, ["database_collation": "SQL_Latin1_General_CP1_CI_AS"]),
            ])),
            .init("FROM sys.server_principals AS p", in: "master", CatalogFake.empty(["name", "type", "is_disabled", "match_rank"])),
        ])
        let tree = tree(Self.binaryServer)
        let roots = try await tree.roots(session: session)
        #expect(roots.allSatisfy { $0.values[SQLServerExplorerNodes.nameCollation] == "Latin1_General_100_BIN2" })
        let databases = try await tree.children(of: try #require(roots.first { $0.kind == "databases" }), session: session)
        #expect(databases.map(\.id) == ["databases/database:%C3%A9", "databases/database:e%CC%81"], "\(databases.map(\.id))")
        #expect(databases.map { $0.values[SQLServerExplorerNodes.nameCollation] } == ["Latin1_General_100_BIN2", "SQL_Latin1_General_CP1_CI_AS"])
        let twins = names.map { SQLServerExplorerNodes.item(.table, ["dbo", $0], under: SQLServerExplorerNodes.folder(.tables, under: databases[0]), title: $0) }
        #expect(twins.map(\.id) == ["databases/database:%C3%A9/tables/table:dbo.%C3%A9", "databases/database:%C3%A9/tables/table:dbo.e%CC%81"])
        let columns = SQLServerExplorerNodes.folder(.columns, under: twins[1])
        #expect(SQLServerExplorerNodes.item(.column, [names[1]], under: columns, title: names[1]).id.hasSuffix("/columns/column:e%CC%81"))
        let usual = SQLServerExplorerNodes.item(.table, ["dbo", names[0]], under: SQLServerExplorerNodes.folder(.tables, under: databases[1]), title: names[0])
        #expect(ScalarName.same(usual.id, "databases/database:e%CC%81/tables/table:dbo.\u{E9}"), "\(usual.id)")
        // Search results carry their database’s collation, so they land on the tree’s nodes.
        let found = try await tree.search("\u{E9}", session: session, limit: 10)
        #expect(Set(found.map(\.id)) == Set(twins.map(\.id) + [usual.id]), "\(found.map(\.id))")
        #expect(found.count == 3 && session.calls.first { $0.sql.contains("hits.*") }?.sql.contains("'Collation')) AS database_collation") == true)
        // Under the usual collations nothing past ASCII is escaped.
        let plain = SQLServerExplorerNodes.item(.database, [names[1]], under: SQLServerExplorerNodes.folder(.databases, under: nil,
                                                values: SQLServerExplorerNodes.rootValues(collation: "SQL_Latin1_General_CP1_CI_AS")), title: names[1])
        #expect(ScalarName.same(plain.id, "databases/database:e\u{301}"))
    }

    @Test("Ancestors are every prefix of an id at a slash: catches a reveal that opens the wrong folder")
    func ancestors() {
        #expect(SQLServerExplorerTree.ancestorIDs(of: "databases") == [])
        #expect(SQLServerExplorerTree.ancestorIDs(of: "databases/database:a%2Fb/tables") == ["databases", "databases/database:a%2Fb"])
        #expect(SQLServerExplorerNodes.escape("a/b.c:d%e") == "a%2Fb%2Ec%3Ad%25e")
    }

    @Test("A node’s id escapes its name’s slashes, colons, dots and percent signs whatever joins them: catches a name read as another level of the tree")
    func joinedNames() {
        let (accent, sign) = (SQLServerJoinedMarks.accent, SQLServerJoinedMarks.sign)
        for (mark, escaped) in [("/", "%2F"), (":", "%3A"), (".", "%2E"), ("%", "%25")] {
            #expect(SQLServerJoinedMarks.scalars(SQLServerExplorerNodes.escape("a" + mark + accent)) == SQLServerJoinedMarks.scalars("a" + escaped + accent))
            #expect(SQLServerJoinedMarks.scalars(SQLServerExplorerNodes.escape("a" + sign + mark)) == SQLServerJoinedMarks.scalars("a" + sign + escaped))
        }
        let id = SQLServerExplorerNodes.id("databases", SQLServerExplorerNodes.component(.database, "x" + sign)) + "/tables"
        #expect(SQLServerExplorerTree.ancestorIDs(of: id).map { SQLServerJoinedMarks.scalars($0) }
            == ["databases", "databases/database:x" + sign].map { SQLServerJoinedMarks.scalars($0) })
    }
}
