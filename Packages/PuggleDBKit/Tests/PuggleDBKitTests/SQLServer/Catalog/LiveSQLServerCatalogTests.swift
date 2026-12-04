import Foundation
import Testing
@testable import PuggleDBKit

/// The catalog reader against a real SQL Server 2022, in a scratch database of its own holding every kind of object.
@Suite("Live: SQL Server catalog", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct LiveSQLServerCatalogTests {
    @Test("Objects, columns, details and routines read as the server has them, for every kind of table")
    func reader() async throws {
        try await SQLServerLive.withScratchDatabase("catalog_reader") { session, database in
            try await LiveCatalogFixture.make(in: database, session: session)
            let reader = SQLServerCatalogReader(server: session.server)
            func ref(_ name: String, _ schema: String = "dbo") -> RelationalObjectRef { RelationalObjectRef(database: database, schema: schema, name: name) }

            let schemas = try await reader.schemas(in: database, session: session)
            #expect(schemas.first { $0.name == "dbo" }?.isSystem == false && schemas.first { $0.name == "sys" }?.isSystem == true)
            #expect(schemas.contains { $0.name == "sales" })

            let objects = try await reader.objects(in: "dbo", database: database, session: session)
            func object(_ name: String) -> RelationalObject? { objects.first { $0.ref.name == name } }
            #expect(object("Orders")?.traits.contains(.temporal) == true && object("Orders")?.estimatedRows == 2)
            #expect(object("OrdersHistory")?.traits.contains(.historyTable) == true)
            #expect(object("Person")?.traits.contains(.graphNode) == true && object("Knows")?.traits.contains(.graphEdge) == true)
            #expect(object("Audit")?.traits.contains(.ledger) == true && object("Hot")?.traits.contains(.memoryOptimized) == true)
            #expect(object("Facts")?.traits.contains(.partitioned) == true)
            #expect(object("v_orders")?.kind == .view && object("v_secret")?.traits.contains(.encryptedModule) == true)
            #expect(object("syn_orders")?.kind == .synonym && object("seq_orders")?.kind == .sequence)
            #expect(try await reader.allObjects(in: database, session: session).contains { $0.ref.schema == "sys" && $0.traits.contains(.system) })

            let columns = try await reader.columnsWithFacts(of: ref("Orders"), session: session)
            func column(_ name: String) -> (column: RelationalColumnInfo, facts: SQLServerColumnFacts)? { columns.first { $0.column.name == name } }
            #expect(columns.map(\.column.name) == ["id", "customer_id", "code", "total", "status", "qty", "price", "amount", "version", "doc", "valid_from", "valid_to"])
            #expect(column("id")?.column.identity == .always && column("id")?.column.identitySeed == "1" && column("id")?.column.isPrimaryKey == true)
            #expect(column("code")?.column.type.name == "nvarchar(20)" && column("total")?.column.defaultConstraintName == "DF_Orders_total")
            #expect(column("amount")?.column.computedExpression == "([qty]*[price])" && column("amount")?.column.isPersisted == true)
            #expect(column("version")?.column.isRowVersion == true && column("doc")?.facts.xmlSchemaCollection == "dbo.InvoiceSchema")
            #expect(column("valid_from")?.facts.generatedAlways == .rowStart && column("valid_to")?.column.isHidden == true)
            #expect(column("customer_id")?.column.references?.table == ref("Customers"))
            let customers = try await reader.columnsWithFacts(of: ref("Customers"), session: session)
            #expect(customers.first { $0.column.name == "phone" }?.facts.userType == "dbo.Phone")
            #expect(customers.first { $0.column.name == "phone" }?.column.type == RelationalColumnType(name: "nvarchar(20)", category: .text))
            #expect(customers.first { $0.column.name == "email" }?.facts.maskingFunction == "email()")
            #expect(customers.first { $0.column.name == "legacy" }?.column.defaultExpression == "0")
            #expect(try await reader.columns(of: ref("syn_orders"), session: session).count == 12)
            await #expect(throws: RelationalStatementError.self) { _ = try await reader.columns(of: ref("nope"), session: session) }

            let orders = try await reader.sqlServerDetails(of: ref("Orders"), session: session)
            #expect(orders.details.constraints.map(\.name).starts(with: ["PK_Orders", "UQ_Orders_code", "FK_Orders_Customers", "CK_Orders_total"]))
            #expect(orders.details.constraints.first { $0.kind == .foreignKey }?.onDelete == .cascade)
            let open = try #require(orders.details.indexes.first { $0.name == "IX_Orders_open" })
            #expect(open.predicate == "([status]=(1))" && open.includedColumns == ["total"] && open.keys == [RelationalIndexKey(column: "customer_id", isDescending: true)])
            #expect(open.definition.contains("WHERE ([status]=(1)) WITH (FILLFACTOR = 90)"))
            #expect(orders.details.triggers.first?.events == ["INSERT", "UPDATE"] && orders.details.historyTable == ref("OrdersHistory"))
            #expect(orders.details.rowIdentity == ["id"] && orders.periodStart == "valid_from" && orders.periodEnd == "valid_to")
            #expect((orders.details.tableSize ?? 0) > 0 && orders.details.object.estimatedRows == 2)
            #expect(try await reader.details(of: ref("Customers"), session: session).referencedBy.map(\.constraint) == ["FK_Orders_Customers"])
            let hot = try await reader.sqlServerDetails(of: ref("Hot"), session: session)
            #expect(hot.durability == "SCHEMA_AND_DATA" && hot.details.indexes.first?.definition.contains("HASH ([id]) WITH (BUCKET_COUNT = 1024)") == true)
            let facts = try await reader.sqlServerDetails(of: ref("Facts"), session: session)
            #expect(facts.partitionScheme == "ps_years" && facts.partitionColumn == "d" && facts.partitionCount == 3)
            #expect(facts.details.indexes.first { $0.name == "CS_Facts" }?.method == "nonclustered columnstore")
            let knows = try await reader.sqlServerDetails(of: ref("Knows"), session: session)
            #expect(knows.edgeConstraints.first?.clauses == [SQLServerEdgeConstraint.Clause(from: ref("Person"), to: ref("Person"))])
            #expect(knows.details.columns.contains { $0.name.hasPrefix("$from_id") && $0.isWritable })

            let routines = try await reader.routines(in: "dbo", database: database, session: session)
            let procedure = try #require(routines.first { $0.name == "usp_orders" })
            #expect(procedure.arguments == "@customer int = 1, @total money OUTPUT, @lines dbo.OrderLines READONLY, @since date = NULL")
            #expect(routines.first { $0.name == "fn_tax" }?.result == "money")
            #expect(routines.first { $0.name == "tvf_open" }?.result == "TABLE([id] int, [total] money)")
            #expect(try await reader.exactRowCount(of: ref("Orders"), session: session, timeout: .seconds(30)) == 2)
        }
    }

    @Test("Definitions read back and run again: a renamed view gets its new name, and tables, types and sequences are recreated from what’s written")
    func definitions() async throws {
        try await SQLServerLive.withScratchDatabase("catalog_definitions") { session, database in
            try await LiveCatalogFixture.make(in: database, session: session)
            let reader = SQLServerCatalogReader(server: session.server)
            func ref(_ name: String, _ schema: String = "dbo") -> RelationalObjectRef { RelationalObjectRef(database: database, schema: schema, name: name) }

            _ = try await session.execute("EXEC sp_rename N'dbo.v_orders', N'v_orders_renamed'", in: database)
            let view = try await reader.definition(of: .object(ref("v_orders_renamed"), .view), session: session)
            #expect(view.hasPrefix("CREATE VIEW [dbo].[v_orders_renamed] WITH SCHEMABINDING") && view.hasSuffix("\n"))
            await #expect(throws: SQLServerCatalogError.self) { _ = try await reader.definition(of: .object(ref("v_secret"), .view), session: session) }

            let table = try await reader.definition(of: .object(ref("Orders"), .table), session: session)
            #expect(table.contains("PERIOD FOR SYSTEM_TIME ([valid_from], [valid_to])") && table.contains("SYSTEM_VERSIONING = ON (HISTORY_TABLE = [dbo].[OrdersHistory])"))
            let copy = try #require(LiveCatalogFixture.batches(of: table).first)
                .replacingOccurrences(of: "[dbo].[OrdersHistory]", with: "[sales].[OrdersCopyHistory]")
                .replacingOccurrences(of: "[dbo].[Orders]", with: "[sales].[OrdersCopy]")
            _ = try await session.execute(copy, in: database)
            #expect(try await reader.sqlServerDetails(of: ref("OrdersCopy", "sales"), session: session).details.indexes.count == 3)

            let type = try await reader.definition(of: .other(kind: "userDefinedTableType", database: database, schema: "dbo", name: "OrderLines", parent: nil),
                                                   session: session)
            _ = try await session.execute(type.replacingOccurrences(of: "[dbo].[OrderLines]", with: "[sales].[OrderLinesCopy]"), in: database)
            let alias = try await reader.definition(of: .other(kind: "userDefinedDataType", database: database, schema: "dbo", name: "Phone", parent: nil),
                                                    session: session)
            #expect(alias == "CREATE TYPE [dbo].[Phone] FROM nvarchar(20) NOT NULL;\n")
            let sequence = try await reader.definition(of: .object(ref("seq_orders"), .sequence), session: session)
            _ = try await session.execute(sequence.replacingOccurrences(of: "[dbo].[seq_orders]", with: "[sales].[seq_copy]"), in: database)
            let function = try await reader.definition(of: .other(kind: "partitionFunction", database: database, schema: nil, name: "pf_years", parent: nil),
                                                       session: session)
            #expect(function == "CREATE PARTITION FUNCTION [pf_years] (date)\nAS RANGE RIGHT FOR VALUES (N'2024-01-01', N'2025-01-01');\n")
            _ = try await session.execute(function.replacingOccurrences(of: "[pf_years]", with: "[pf_copy]"), in: database)
            let constraint = try await reader.definition(of: .other(kind: "checkConstraint", database: database, schema: "dbo", name: "CK_Orders_total",
                                                                    parent: ref("Orders")), session: session)
            #expect(constraint == "ALTER TABLE [dbo].[Orders] WITH CHECK ADD CONSTRAINT [CK_Orders_total] CHECK ([total]>=(0));\n")
            #expect(try await reader.definition(of: .schema(database: database, name: "sales"), session: session) == "CREATE SCHEMA [sales] AUTHORIZATION [dbo];\n")
            let user = try await reader.definition(of: .other(kind: "user", database: database, schema: nil, name: "app_user", parent: nil), session: session)
            #expect(user == "CREATE USER [app_user] WITHOUT LOGIN WITH DEFAULT_SCHEMA = [sales];\n")
            let role = try await reader.definition(of: .other(kind: "databaseRole", database: database, schema: nil, name: "readers", parent: nil), session: session)
            #expect(role == "CREATE ROLE [readers] AUTHORIZATION [dbo];\nALTER ROLE [readers] ADD MEMBER [app_user];\n")
            let guide = try await reader.definition(of: .other(kind: "planGuide", database: database, schema: nil, name: "pg_objects", parent: nil), session: session)
            #expect(guide.hasPrefix("EXEC sys.sp_create_plan_guide\n    @name = N'pg_objects'"))
        }
    }

    @Test("Statistics, extended properties, dependencies and ER diagrams read as the server has them")
    func reads() async throws {
        try await SQLServerLive.withScratchDatabase("catalog_reads") { session, database in
            try await LiveCatalogFixture.make(in: database, session: session)
            func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: database, schema: "dbo", name: name) }
            let orders = ref("Orders")

            let statistics = try await SQLServerStatistics.list(on: orders, session: session)
            #expect(statistics.first { $0.name == "PK_Orders" }?.origin == .index)
            let status = try #require(statistics.first { $0.name == "st_orders_status" })
            #expect(status.origin == .user && status.filter == "([status]=(1))" && status.noRecompute && status.columns == ["status", "customer_id"])
            let details = try await SQLServerStatistics.details(of: "st_orders_status", on: orders, session: session)
            #expect(!details.histogram.isEmpty && details.densityVector?.isEmpty == false && details.note == nil)

            let owner = SQLServerPropertyOwner.object(orders, type: "TABLE")
            try await SQLServerExtendedProperties.set(to: "Orders placed", on: owner, session: session)
            try await SQLServerExtendedProperties.set(to: "Orders placed online", on: owner, session: session)
            #expect(try await SQLServerExtendedProperties.description(of: owner, session: session) == "Orders placed online")
            let viewColumn = try await SQLServerExtendedProperties.owner(of: .other(kind: "column", database: database, schema: "dbo", name: "total",
                                                                                  parent: ref("v_orders")), session: session)
            try await SQLServerExtendedProperties.set(to: "Total", on: viewColumn, session: session)
            #expect(try await SQLServerExtendedProperties.description(of: viewColumn, session: session) == "Total")
            try await SQLServerExtendedProperties.set(to: nil, on: owner, session: session)
            #expect(try await SQLServerExtendedProperties.description(of: owner, session: session) == nil)
            #expect(try await SQLServerExtendedProperties.description(of: .object(ref("Customers"), type: "TABLE"), session: session) == "People")

            let uses = try await SQLServerDependencies.list(.uses, of: .object(ref("v_orders"), .view), session: session)
            #expect(uses.contains { $0.target == .object(orders, .table) && $0.kind == .schemaBound })
            let usedBy = try await SQLServerDependencies.list(.usedBy, of: .object(orders, .table), session: session)
            #expect(usedBy.contains { $0.target == .object(ref("v_orders"), .view) && $0.kind == .schemaBound })
            #expect(usedBy.contains { $0.target == .trigger(orders, "tr_orders_audit") } && usedBy.contains { $0.kind == .synonym })
            #expect(usedBy.contains { $0.name == "dbo.usp_orders" } && usedBy.contains { $0.name == "dbo.tvf_open" })
            let customers = try await SQLServerDependencies.list(.usedBy, of: .object(ref("Customers"), .table), session: session)
            #expect(customers.contains { $0.kind == .foreignKey && $0.name == "dbo.Orders" })
            let phone = try await SQLServerDependencies.list(.usedBy, of: .other(kind: "userDefinedDataType", database: database, schema: "dbo", name: "Phone",
                                                                                 parent: nil), session: session)
            #expect(phone.first { $0.name == "dbo.Customers" }?.columns == ["phone"])
            #expect(try await SQLServerDependencies.tree(.usedBy, of: .object(ref("Customers"), .table), session: session).contains { !$0.children.isEmpty })

            let diagram = try await SQLServerERDiagram.read(.schema("dbo"), in: database, session: session)
            let relationship = try #require(diagram.relationships.first { $0.name == "FK_Orders_Customers" })
            #expect(relationship.from == orders && relationship.to == ref("Customers") && relationship.toCardinality == .exactlyOne && relationship.fromCardinality == .many)
            #expect(!diagram.tables.contains { $0.ref.name == "OrdersHistory" })
            let neighbors = try await SQLServerERDiagram.read(.tables([orders], includingNeighbors: true), in: database, session: session)
            #expect(neighbors.tables.contains { $0.ref.name == "Customers" && $0.isNeighbor })
            #expect(try await SQLServerSavedDiagram.list(in: database, session: session).isEmpty)
        }
    }

    @Test("SQL Server 2025’s vector and json columns read with their types", .enabled(if: SQLServerLive.is2025Available))
    func sql2025() async throws {
        try await SQLServerLive.withScratchDatabase("catalog_2025", on: .sql2025) { session, database in
            _ = try await session.execute("CREATE TABLE dbo.Vectors (id int NOT NULL PRIMARY KEY, v vector(3) NULL, j json NULL)", in: database)
            let reader = SQLServerCatalogReader(server: session.server)
            let columns = try await reader.columns(of: RelationalObjectRef(database: database, schema: "dbo", name: "Vectors"), session: session)
            #expect(columns.map(\.type) == [RelationalColumnType(name: "int", category: .integer), RelationalColumnType(name: "vector(3)", category: .vector),
                                            RelationalColumnType(name: "json", category: .json)])
            #expect(await SQLServerCatalogFeatures.of(session, in: database).vectorColumns)
        }
    }
}

/// The explorer tree against a real SQL Server 2022: the server’s folders, a scratch database’s objects, search and
/// stamps.
@Suite("Live: SQL Server explorer", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct LiveSQLServerExplorerTests {
    @Test("The tree shows the server’s folders, the scratch database and its objects, and search finds them where the tree has them")
    func tree() async throws {
        try await SQLServerLive.withScratchDatabase("catalog_explorer") { session, database in
            try await LiveCatalogFixture.make(in: database, session: session)
            let tree = SQLServerExplorerTree(server: session.server, options: SQLServerExplorerOptions())
            let roots = try await tree.roots(session: session)
            #expect(roots.map(\.kind).starts(with: ["databases", "serverSecurity", "serverObjects", "alwaysOn", "management"]))
            for root in roots where root.isExpandable {
                _ = try await tree.children(of: root, session: session)
            }
            let databases = try await tree.children(of: roots[0], session: session)
            let scratch = try #require(databases.first { $0.title == database })
            #expect(scratch.isExpandable && scratch.badges.isEmpty)
            let folders = try await tree.children(of: scratch, session: session)
            #expect(folders.map(\.kind).starts(with: ["tables", "views", "externalResources", "synonyms", "programmability", "queryStore"]))
            let tables = try await tree.children(of: try #require(folders.first { $0.kind == "tables" }), session: session)
            #expect(tables.first?.kind == "graphTables" && tables.first?.detail == "2")
            let orders = try #require(tables.first { $0.title == "dbo.Orders" })
            let ordersFolders = try await tree.children(of: orders, session: session)
            #expect(ordersFolders.last?.title == "dbo.OrdersHistory")
            let columns = try await tree.children(of: ordersFolders[0], session: session)
            #expect(columns.first?.detail == "PK, int, not null")
            for folder in ordersFolders.dropFirst() where folder.isExpandable {
                #expect(try await !tree.children(of: folder, session: session).isEmpty || folder.kind == "triggers" || folder.kind == "keys")
            }

            let programmability = try await tree.children(of: try #require(folders.first { $0.kind == "programmability" }), session: session)
            let procedures = try await tree.children(of: try #require(programmability.first { $0.kind == "storedProcedures" }), session: session)
            let procedure = try #require(procedures.first { $0.title == "dbo.usp_orders" })
            let parameters = try await tree.children(of: try #require(try await tree.children(of: procedure, session: session).first), session: session)
            #expect(parameters.map(\.detail) == ["int, Input, Default 1", "money, Input/Output, No default", "dbo.OrderLines, Input/ReadOnly, No default",
                                                 "date, Input, Default NULL", "integer"])

            let one = SQLServerExplorerTree(server: session.server, options: SQLServerExplorerOptions(showsAllDatabases: false, database: database))
            let found = try await one.search("Orders", session: session, limit: 50)
            let tableIDs = try await one.children(of: SQLServerExplorerNodes.folder(.tables, under: SQLServerExplorerNodes.item(
                .database, [database], under: SQLServerExplorerNodes.folder(.databases, under: nil), title: database, database: database)), session: session).map(\.id)
            #expect(found.contains { tableIDs.contains($0.id) })
            let everywhere = try await tree.search("OrdersHistory", session: session, limit: 50)
            #expect(everywhere.contains { $0.database == database && $0.title == "dbo.OrdersHistory" })

            let before = try await tree.catalogStamps(of: [database], session: session)
            _ = try await session.execute("CREATE TABLE dbo.Later (id int)", in: database)
            let after = try await tree.catalogStamps(of: [database], session: session)
            #expect(before[ScalarName(database)] != nil && before[ScalarName(database)] != after[ScalarName(database)])
            #expect(try await tree.serverStamp(session: session).databases > 0)
        }
    }
}
