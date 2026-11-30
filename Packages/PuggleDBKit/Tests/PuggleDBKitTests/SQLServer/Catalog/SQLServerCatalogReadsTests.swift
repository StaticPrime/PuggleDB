import Foundation
import Testing
@testable import PuggleDBKit

/// The catalog’s other reads against a scripted server: statistics and their histograms, extended properties,
/// dependencies, and ER diagrams.
@Suite("SQL Server catalog reads", .timeLimit(.minutes(1)))
struct SQLServerCatalogReadsTests {
    let orders = RelationalObjectRef(database: "shop", schema: "dbo", name: "Orders")

    // MARK: Statistics

    static let statisticColumns = ["stats_id", "name", "auto_created", "user_created", "no_recompute", "has_filter", "filter_definition", "is_temporary",
                                   "is_incremental", "auto_drop", "is_index", "last_updated", "rows", "rows_sampled", "steps", "unfiltered_rows",
                                   "modification_counter", "persisted_sample_percent"]

    static func statistics(_ features: SQLServerCatalogFeatures = .sql2022, histogram: Bool = true, density: Bool = true) -> ScriptedRelationalSession {
        var rules: [CatalogFake.Rule] = [.init("OUTER APPLY sys.dm_db_stats_properties", CatalogFake.rows(statisticColumns, [
            ["1", "PK_Orders", "0", "0", "0", "0", nil, "0", "0", "0", "1", "2026-11-29 10:00:00.000", "1000", "1000", "3", "1000", "5", "0"],
            ["2", "_WA_Sys_00000002_1", "1", "0", "0", "0", nil, "0", "0", "0", "0", nil, nil, nil, nil, nil, nil, nil],
            ["3", "st_open", "0", "1", "1", "1", "([status]=(1))", "0", "1", "1", "0", "2026-11-28 09:00:00.000", "800", "200", "2", "1000", "0", "25.5"],
        ]) + CatalogFake.rows(["stats_id", "stats_column_id", "column_name"], [
            ["1", "1", "id"], ["2", "1", "customer_id"], ["3", "1", "customer_id"], ["3", "2", "status"],
        ]))]
        if histogram {
            rules.append(.init("CROSS APPLY sys.dm_db_stats_histogram", CatalogFake.rows(
                ["step_number", "range_high_key", "range_rows", "equal_rows", "distinct_range_rows", "average_range_rows"], [
                    ["1", "1", "0", "1", "0", "1"], ["2", "500", "498", "1", "498", "1"], ["3", "1000", "499", "1", "499", "1"],
                ])))
        }
        rules.append(.init("WITH HISTOGRAM", CatalogFake.rows(["RANGE_HI_KEY", "RANGE_ROWS", "EQ_ROWS", "DISTINCT_RANGE_ROWS", "AVG_RANGE_ROWS"],
                                                              [["2026-01-01", "0", "4", "0", "1"]])))
        if density {
            rules.append(.init("WITH DENSITY_VECTOR", CatalogFake.rows(["All density", "Average Length", "Columns"], [
                ["0.001", "4", "customer_id"], ["0.0005", "5", "customer_id, status"],
            ])))
        }
        return CatalogFake.session(features: features, rules: rules)
    }

    @Test("Statistics say who made them, their columns, filter, options and how fresh they are: catches an index’s statistic offered for dropping")
    func statisticsList() async throws {
        let session = Self.statistics()
        let statistics = try await SQLServerStatistics.list(on: orders, session: session)
        #expect(statistics.map(\.origin) == [.index, .automatic, .user])
        #expect(statistics.map(\.columns) == [["id"], ["customer_id"], ["customer_id", "status"]])
        let open = statistics[2]
        #expect(open.filter == "([status]=(1))" && open.noRecompute && open.isIncremental && open.autoDrop && open.rowsSampled == 200 && open.steps == 2)
        #expect(open.persistedSamplePercent == 25.5 && statistics[0].persistedSamplePercent == nil && statistics[0].modifications == 5)
        #expect(statistics[1].lastUpdated == nil && statistics[0].lastUpdated == "2026-11-29 10:00:00.000")
        #expect(session.calls.last?.sql.contains("st.auto_drop") == true)
        #expect(SQLServerStatistics.listSQL(features: .sql2017).contains("CAST(0 AS bit) AS auto_drop"))
    }

    @Test("A statistic’s details carry its histogram and density vector, and a density vector the connection can’t read leaves a note instead of failing: catches the histogram lost with the density vector")
    func statisticDetails() async throws {
        let details = try await SQLServerStatistics.details(of: "st_open", on: orders, session: Self.statistics())
        #expect(details.histogram.map(\.rangeHighKey) == ["1", "500", "1000"] && details.histogram[1].rangeRows == 498)
        #expect(details.densityVector == [SQLServerDensity(columns: "customer_id", allDensity: 0.001, averageLength: 4),
                                          SQLServerDensity(columns: "customer_id, status", allDensity: 0.0005, averageLength: 5)])
        #expect(details.note == nil)
        let session = Self.statistics(density: false)
        let partial = try await SQLServerStatistics.details(of: "st_open", on: orders, session: session)
        #expect(partial.histogram.count == 3 && partial.densityVector == nil && partial.note?.hasPrefix("The density vector couldn’t be read:") == true)
        #expect(session.sentSQL.contains("DBCC SHOW_STATISTICS (N'[dbo].[Orders]', [st_open]) WITH DENSITY_VECTOR, NO_INFOMSGS"))
        let old = try await SQLServerStatistics.details(of: "st_open", on: orders, session: Self.statistics(.baseline.withoutHistogram, histogram: false))
        #expect(old.histogram == [SQLServerHistogramStep(rangeHighKey: "2026-01-01", rangeRows: 0, equalRows: 4, distinctRangeRows: 0, averageRangeRows: 1)])
        await #expect(throws: RelationalStatementError.self) { _ = try await SQLServerStatistics.details(of: "nope", on: orders, session: Self.statistics()) }
    }

    @Test("Statistics are written out with their columns, filter and options, but an index’s own aren’t, and updates say how they sample: catches CREATE STATISTICS for an index’s statistic")
    func statisticStatements() async throws {
        let session = Self.statistics()
        #expect(try await SQLServerStatistics.createStatement("st_open", on: orders, session: session)
            == "CREATE STATISTICS [st_open] ON [dbo].[Orders] ([customer_id], [status]) WHERE ([status]=(1)) WITH NORECOMPUTE, INCREMENTAL = ON, AUTO_DROP = ON")
        await #expect(throws: SQLServerCatalogError.self) { _ = try await SQLServerStatistics.createStatement("PK_Orders", on: orders, session: session) }
        #expect(SQLServerStatistics.updateStatement(nil, on: orders, sampling: .fullScan) == "UPDATE STATISTICS [dbo].[Orders] WITH FULLSCAN")
        #expect(SQLServerStatistics.updateStatement("st", on: orders, sampling: .percent(12.5)) == "UPDATE STATISTICS [dbo].[Orders] [st] WITH SAMPLE 12.5 PERCENT")
        #expect(SQLServerStatistics.updateStatement("st", on: orders, sampling: .rows(1000)) == "UPDATE STATISTICS [dbo].[Orders] [st] WITH SAMPLE 1000 ROWS")
        #expect(SQLServerStatistics.updateStatement("st", on: orders) == "UPDATE STATISTICS [dbo].[Orders] [st]")
    }

    // MARK: Extended properties

    @Test("Property owners follow sp_addextendedproperty’s levels for every kind of target, and leave a column’s to the server: catches a view’s description written as a table’s")
    func propertyOwners() {
        let routine = RelationalRoutine(database: "shop", schema: "dbo", name: "usp", kind: .procedure)
        let function = RelationalRoutine(database: "shop", schema: "dbo", name: "tvf", kind: .tableFunction)
        #expect(SQLServerPropertyOwner(.object(orders, .table))?.levels == [.init("SCHEMA", "dbo"), .init("TABLE", "Orders")])
        #expect(SQLServerPropertyOwner(.object(orders, .view))?.levels.last == .init("VIEW", "Orders"))
        #expect(SQLServerPropertyOwner(.object(orders, .sequence))?.levels.last == .init("SEQUENCE", "Orders"))
        #expect(SQLServerPropertyOwner(.routine(routine))?.levels.last == .init("PROCEDURE", "usp"))
        #expect(SQLServerPropertyOwner(.routine(function))?.levels.last == .init("FUNCTION", "tvf"))
        #expect(SQLServerPropertyOwner(.schema(database: "shop", name: "sales")) == .schema("sales", in: "shop"))
        #expect(SQLServerPropertyOwner(.other(kind: "database", database: "shop", schema: nil, name: "shop", parent: nil)) == .database("shop"))
        #expect(SQLServerPropertyOwner(.other(kind: "user", database: "shop", schema: nil, name: "app", parent: nil)) == .securable("USER", "app", in: "shop"))
        #expect(SQLServerPropertyOwner(.other(kind: "userDefinedTableType", database: "shop", schema: "dbo", name: "Lines", parent: nil))?.levels.last
            == .init("TYPE", "Lines"))
        #expect(SQLServerPropertyOwner(.other(kind: "checkConstraint", database: "shop", schema: "dbo", name: "CK", parent: orders))
            == .child("CONSTRAINT", "CK", of: orders, objectType: "TABLE"))
        #expect(SQLServerPropertyOwner(.other(kind: "column", database: "shop", schema: "dbo", name: "id", parent: orders)) == nil)
        #expect(SQLServerPropertyOwner(.index(orders, "IX")) == nil)
    }

    @Test("A column’s owner asks the server whether its parent is a table, a view or a table type: catches a description on a view’s column that the server refuses")
    func propertyOwnerFromServer() async throws {
        let session = CatalogFake.session(rules: [.init("SELECT 'TT' FROM sys.types AS t", CatalogFake.rows(["type"], [["V"]]))])
        let owner = try await SQLServerExtendedProperties.owner(of: .other(kind: "column", database: "shop", schema: "dbo", name: "id", parent: orders),
                                                                session: session)
        #expect(owner == .child("COLUMN", "id", of: orders, objectType: "VIEW"))
        let index = try await SQLServerExtendedProperties.owner(of: .index(orders, "IX"), session: session)
        #expect(index == .child("INDEX", "IX", of: orders, objectType: "VIEW"))
        let missing = CatalogFake.session(rules: [.init("SELECT 'TT' FROM sys.types AS t", CatalogFake.empty(["type"]))])
        await #expect(throws: RelationalStatementError.self) { _ = try await SQLServerExtendedProperties.owner(of: .index(orders, "IX"), session: missing) }
    }

    @Test("Setting a property adds or replaces it in one statement that checks first, an empty value drops it, and a value too long is refused: catches a second save failing because the property exists")
    func propertyStatements() throws {
        let owner = SQLServerPropertyOwner.object(orders, type: "TABLE")
        #expect(try SQLServerExtendedProperties.statement(to: "Customer's orders", on: owner) == """
            IF EXISTS (SELECT 1 FROM sys.fn_listextendedproperty(N'MS_Description', N'SCHEMA', N'dbo', N'TABLE', N'Orders', NULL, NULL))
                EXEC sys.sp_updateextendedproperty @name = N'MS_Description', @value = N'Customer''s orders', @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'Orders';
            ELSE
                EXEC sys.sp_addextendedproperty @name = N'MS_Description', @value = N'Customer''s orders', @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'Orders';
            """)
        #expect(try SQLServerExtendedProperties.statement(to: "", on: .child("COLUMN", "id", of: orders, objectType: "TABLE")) == """
            IF EXISTS (SELECT 1 FROM sys.fn_listextendedproperty(N'MS_Description', N'SCHEMA', N'dbo', N'TABLE', N'Orders', N'COLUMN', N'id'))
                EXEC sys.sp_dropextendedproperty @name = N'MS_Description', @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'Orders', @level2type = N'COLUMN', @level2name = N'id';
            """)
        #expect(try SQLServerExtendedProperties.statement(setting: "Owner", to: "Ops", on: .database("shop")).contains(
            "EXEC sys.sp_addextendedproperty @name = N'Owner', @value = N'Ops';"))
        #expect(throws: SQLServerCatalogError.self) {
            _ = try SQLServerExtendedProperties.statement(to: String(repeating: "x", count: 3_751), on: owner)
        }
        #expect((try? SQLServerExtendedProperties.statement(to: String(repeating: "x", count: 3_750), on: owner)) != nil)
    }

    @Test("Properties are read at the owner’s levels, tools’ own left out, and set in the owner’s database: catches the designer’s marker shown as a property")
    func propertiesReadAndSet() async throws {
        let session = CatalogFake.session(rules: [
            .init("sys.fn_listextendedproperty(NULL, @level0type", CatalogFake.rows(["name", "value"], [
                ["MS_Description", "Orders placed"], ["microsoft_database_tools_support", "1"], ["Owner", "Ops"],
            ])),
            .init("EXEC sys.sp_addextendedproperty", [Scripted.affected(0)]),
        ])
        let owner = SQLServerPropertyOwner.object(orders, type: "TABLE")
        let properties = try await SQLServerExtendedProperties.properties(of: owner, session: session)
        #expect(properties == [SQLServerExtendedProperty(name: "MS_Description", value: "Orders placed"), SQLServerExtendedProperty(name: "Owner", value: "Ops")])
        let call = try #require(session.calls.last)
        #expect(call.database == "shop" && call.parameters.map(\.name) == ["@level0type", "@level0name", "@level1type", "@level1name", "@level2type", "@level2name"])
        #expect(call.parameters.map(\.value) == ["SCHEMA", "dbo", "TABLE", "Orders", nil, nil])
        #expect(try await SQLServerExtendedProperties.description(of: owner, session: session) == "Orders placed")
        try await SQLServerExtendedProperties.set(to: "New", on: owner, session: session)
        #expect(session.calls.last?.sql.contains("@value = N'New'") == true && session.calls.last?.database == "shop")
    }

    // MARK: Dependencies

    static let usesColumns = ["source_id", "via", "referenced_server_name", "referenced_database_name", "referenced_class", "referenced_schema",
                              "referenced_entity_name", "resolved_id", "referenced_type", "parent_schema", "parent_name", "column_name",
                              "is_schema_bound_reference", "is_caller_dependent", "is_ambiguous", "is_table_type", "is_assembly_type"]

    static func use(_ source: Int, _ schema: String?, _ name: String, type: String?, id: Int?, _ values: [String: String?] = [:]) -> [String?] {
        var row: [String: String?] = ["source_id": String(source), "referenced_class": "1", "referenced_schema": schema, "referenced_entity_name": name,
                                      "resolved_id": id.map(String.init), "referenced_type": type, "is_schema_bound_reference": "0", "is_caller_dependent": "0",
                                      "is_ambiguous": "0"]
        row.merge(values) { _, new in new }
        return usesColumns.map { row[$0] ?? nil }
    }

    static func uses(_ rows: [[String?]], foreignKeys: [[String?]] = [], types: [[String?]] = [], synonyms: [[String?]] = []) -> [RelationalEvent] {
        CatalogFake.rows(usesColumns, rows)
            + CatalogFake.rows(["source_id", "constraint_name", "referenced_schema", "referenced_name", "referenced_object_id"], foreignKeys)
            + CatalogFake.rows(["source_id", "type_schema", "type_name", "is_table_type", "is_assembly_type"], types)
            + CatalogFake.rows(["source_id", "base_object_name", "base_server", "base_database", "base_schema", "base_name", "base_id", "base_type"], synonyms)
    }

    @Test("What an object uses says how: bound to it, named in its text, by a foreign key, through a type, or unresolved, in another database or on another server: catches a missing table listed as if it existed")
    func uses() async throws {
        let session = CatalogFake.session(rules: [
            .init("SELECT OBJECT_ID(@name) AS object_id", CatalogFake.rows(["object_id"], [["100"]])),
            .init("CROSS APPLY (SELECT CASE WHEN d.referenced_class <> 1", Self.uses([
                Self.use(100, "dbo", "Orders", type: "U", id: 10, ["is_schema_bound_reference": "1", "column_name": "total"]),
                Self.use(100, "dbo", "fn_tax", type: "FN", id: 20),
                Self.use(100, "dbo", "missing", type: nil, id: nil),
                Self.use(100, "dbo", "Old", type: nil, id: nil, ["referenced_database_name": "archive"]),
                Self.use(100, "dbo", "T", type: nil, id: nil, ["referenced_server_name": "LINK", "referenced_database_name": "db"]),
                Self.use(100, "dbo", "Phone", type: nil, id: 257, ["referenced_class": "6", "is_table_type": "0"]),
                Self.use(100, "dbo", "Audit", type: "U", id: 11, ["via": "tr_orders"]),
            ], foreignKeys: [["100", "FK_x", "dbo", "Customers", "30"]], types: [["100", "dbo", "Lines", "1", "0"]])),
        ])
        let view = RelationalObjectRef(database: "shop", schema: "dbo", name: "v_orders")
        let uses = try await SQLServerDependencies.list(.uses, of: .object(view, .view), session: session)
        #expect(uses.map(\.name) == ["archive.dbo.Old", "dbo.Audit", "dbo.Customers", "dbo.fn_tax", "dbo.Lines", "dbo.missing", "dbo.Orders", "dbo.Phone",
                                     "LINK.db.dbo.T"])
        #expect(uses.map(\.kind) == [.crossDatabase, .reference, .foreignKey, .reference, .type, .unresolved, .schemaBound, .type, .crossServer])
        #expect(uses[6].target == .object(orders, .table) && uses[6].columns == ["total"] && uses[6].objectType == "Table")
        #expect(uses[3].target == .routine(RelationalRoutine(database: "shop", schema: "dbo", name: "fn_tax", kind: .function)))
        #expect(uses[0].target == .other(kind: "object", database: "archive", schema: "dbo", name: "Old", parent: nil) && uses[8].target == nil)
        #expect(uses[1].via == "tr_orders" && uses[2].via == "FK_x" && uses[5].target == nil)
        #expect(uses[4].target == .other(kind: "userDefinedTableType", database: "shop", schema: "dbo", name: "Lines", parent: nil))
        #expect(uses[7].target == .other(kind: "userDefinedDataType", database: "shop", schema: "dbo", name: "Phone", parent: nil))
    }

    @Test("What uses an object: modules and constraints (folded into their tables), foreign keys, triggers and synonyms, with the note that dynamic SQL isn’t seen: catches a dependency list that looks complete")
    func usedBy() async throws {
        let session = CatalogFake.session(rules: [
            .init("SELECT OBJECT_ID(@name) AS object_id", CatalogFake.rows(["object_id"], [["10"]])),
            .init("JOIN sys.objects AS u ON u.object_id", CatalogFake.rows(
                ["source_id", "user_id", "via", "user_type", "user_schema", "user_name", "parent_schema", "parent_name", "is_schema_bound_reference",
                 "is_caller_dependent"], [
                    ["10", "40", nil, "P", "dbo", "usp_orders", nil, nil, "0", "1"],
                    ["10", "50", "CK_total", "U", "dbo", "Lines", nil, nil, "1", "0"],
                ])
                + CatalogFake.rows(["source_id", "constraint_name", "user_id", "user_schema", "user_name"], [["10", "FK_Lines_Orders", "50", "dbo", "Lines"]])
                + CatalogFake.rows(["source_id", "user_id", "user_name", "parent_schema", "parent_name"], [["10", "60", "tr_audit", "dbo", "Orders"]])
                + CatalogFake.rows(["source_id", "user_id", "user_schema", "user_name"], [["10", "70", "dbo", "syn_orders"]])),
            .init("CROSS APPLY (SELECT CASE WHEN d.referenced_class <> 1", Self.uses([])),
        ])
        let usedBy = try await SQLServerDependencies.list(.usedBy, of: .object(orders, .table), session: session)
        #expect(usedBy.map(\.name) == ["dbo.Lines", "dbo.Lines", "dbo.Orders › tr_audit", "dbo.syn_orders", "dbo.usp_orders"])
        #expect(usedBy.map(\.kind) == [.foreignKey, .schemaBound, .trigger, .synonym, .callerDependent])
        #expect(usedBy[1].via == "CK_total" && usedBy[2].target == .trigger(orders, "tr_audit"))
        let dependencies = try await SQLServerDependencies.dependencies(of: .object(orders, .table), session: session)
        #expect(dependencies.note == SQLServerDependencies.note && dependencies.usedBy.count == 5)
        #expect(SQLServerDependencies.note.contains("dynamic SQL"))
    }

    @Test("The transitive tree follows dependencies level by level and marks an object met again instead of repeating it: catches a cycle that never ends")
    func dependencyTree() async throws {
        let session = CatalogFake.session(rules: [
            .init("SELECT OBJECT_ID(@name) AS object_id", CatalogFake.rows(["object_id"], [["100"]])),
            .init("CROSS APPLY (SELECT CASE WHEN d.referenced_class <> 1", respond: { sql, _, _ in
                if sql.contains("d.referencing_id IN (100)") {
                    return Self.uses([Self.use(100, "dbo", "Orders", type: "U", id: 10), Self.use(100, "dbo", "fn_tax", type: "FN", id: 20)])
                }
                return Self.uses([Self.use(10, "dbo", "fn_tax", type: "FN", id: 20), Self.use(20, "dbo", "v_orders", type: "V", id: 100)])
            }),
        ])
        let view = RelationalObjectRef(database: "shop", schema: "dbo", name: "v_orders")
        let tree = try await SQLServerDependencies.tree(.uses, of: .object(view, .view), session: session)
        #expect(tree.map(\.dependency.name) == ["dbo.fn_tax", "dbo.Orders"])
        #expect(tree[0].children.map(\.dependency.name) == ["dbo.v_orders"] && tree[0].children[0].isRepeated)
        #expect(tree[1].children.map(\.dependency.name) == ["dbo.fn_tax"] && tree[1].children[0].isRepeated)
        #expect(session.sentSQL.filter { $0.contains("CROSS APPLY (SELECT CASE WHEN d.referenced_class <> 1") }.count == 2)
    }

    @Test("A type is used by the columns and parameters declared with it, each object once with its columns: catches a type dropped while a table still uses it")
    func typeUsers() async throws {
        let session = CatalogFake.session(rules: [.init("DECLARE @type_id int = TYPE_ID(@name)", CatalogFake.rows(["user_type", "user_schema", "user_name", "column_name"], [
            ["U", "dbo", "Customers", "phone"], ["U", "dbo", "Customers", "fax"], ["P", "dbo", "usp_call", "@phone"],
        ]))])
        let type = RelationalDefinitionTarget.other(kind: "userDefinedDataType", database: "shop", schema: "dbo", name: "Phone", parent: nil)
        let users = try await SQLServerDependencies.list(.usedBy, of: type, session: session)
        #expect(users.map(\.name) == ["dbo.Customers", "dbo.usp_call"] && users[0].columns == ["phone", "fax"] && users.allSatisfy { $0.kind == .type })
        #expect(try await SQLServerDependencies.list(.uses, of: type, session: session).isEmpty)
        let missing = CatalogFake.session(rules: [.init("SELECT OBJECT_ID(@name) AS object_id", CatalogFake.rows(["object_id"], [[nil]]))])
        await #expect(throws: RelationalStatementError.self) { _ = try await SQLServerDependencies.list(.uses, of: .object(orders, .table), session: missing) }
    }

    // MARK: ER diagrams

    @Test("A diagram draws each foreign key with the rows at its ends: exactly one for NOT NULL keys, zero or one for nullable or unique ones, many otherwise: catches a one-to-one drawn as one-to-many")
    func diagram() async throws {
        let session = CatalogFake.session(rules: [.init("AS is_neighbor", respond: { sql, parameters, _ in
            #expect(sql.contains("st.schema_id = SCHEMA_ID(@schema)") && parameters == [SQLServerCatalogText.name("@schema", "dbo")])
            return CatalogFake.rows(["object_id", "schema_name", "name", "is_memory_optimized", "temporal_type", "is_node", "is_edge", "is_filetable",
                                     "ledger_type", "comment", "row_count", "is_neighbor"], [
                ["1", "dbo", "Customers", "0", "0", "0", "0", "0", nil, "People", "12", "0"],
                ["2", "dbo", "Orders", "0", "2", "0", "0", "0", nil, nil, "40", "0"],
                ["3", "dbo", "Profiles", "0", "0", "0", "0", "0", nil, nil, nil, "0"],
            ])
            + CatalogFake.rows(["object_id", "column_id", "name", "type_name", "system_type_name", "type_is_user_defined", "type_is_assembly", "type_is_table",
                                "type_schema", "max_length", "precision", "scale", "is_nullable", "is_identity", "is_computed", "in_primary_key", "in_foreign_key"], [
                ["1", "1", "id", "int", "int", "0", "0", "0", "sys", "4", "10", "0", "0", "1", "0", "1", "0"],
                ["2", "1", "id", "int", "int", "0", "0", "0", "sys", "4", "10", "0", "0", "1", "0", "1", "0"],
                ["2", "2", "customer_id", "int", "int", "0", "0", "0", "sys", "4", "10", "0", "0", "0", "0", "0", "1"],
                ["2", "3", "parent_id", "int", "int", "0", "0", "0", "sys", "4", "10", "0", "1", "0", "0", "0", "1"],
                ["3", "1", "customer_id", "int", "int", "0", "0", "0", "sys", "4", "10", "0", "0", "0", "0", "1", "1"],
            ])
            + CatalogFake.rows(["object_id", "name", "from_schema", "from_table", "to_schema", "to_table", "parent_object_id", "is_disabled", "is_not_trusted",
                                "delete_referential_action_desc", "update_referential_action_desc"], [
                ["11", "FK_Orders_Customers", "dbo", "Orders", "dbo", "Customers", "2", "0", "0", "CASCADE", "NO_ACTION"],
                ["12", "FK_Orders_parent", "dbo", "Orders", "dbo", "Orders", "2", "1", "1", "NO_ACTION", "NO_ACTION"],
                ["13", "FK_Profiles_Customers", "dbo", "Profiles", "dbo", "Customers", "3", "0", "0", "NO_ACTION", "NO_ACTION"],
            ])
            + CatalogFake.rows(["constraint_object_id", "constraint_column_id", "from_column", "from_nullable", "to_column"], [
                ["11", "1", "customer_id", "0", "id"], ["12", "1", "parent_id", "1", "id"], ["13", "1", "customer_id", "0", "id"],
            ])
            + CatalogFake.rows(["object_id", "index_id", "column_name"], [["1", "1", "id"], ["2", "1", "id"], ["3", "1", "customer_id"]])
        })])
        let diagram = try await SQLServerERDiagram.read(.schema("dbo"), in: "shop", session: session)
        #expect(diagram.tables.map(\.ref.name) == ["Customers", "Orders", "Profiles"] && diagram.tables[1].traits == .temporal)
        #expect(diagram.tables[0].columns.map(\.name) == ["id"] && diagram.tables[0].columns[0].isPrimaryKey && diagram.tables[0].comment == "People")
        #expect(diagram.tables[1].columns[2] == SQLServerERDiagram.Column(name: "parent_id", typeName: "int", isNullable: true, isForeignKey: true))
        let orders = diagram.relationships[0]
        #expect(orders.fromCardinality == .many && orders.toCardinality == .exactlyOne && orders.onDelete == .cascade && orders.isEnforced)
        let parent = diagram.relationships[1]
        #expect(parent.isSelfReference && parent.toCardinality == .zeroOrOne && !parent.isEnforced && !parent.isTrusted)
        let profile = diagram.relationships[2]
        #expect(profile.fromCardinality == .zeroOrOne && profile.toCardinality == .exactlyOne && profile.fromColumns == ["customer_id"])
    }

    @Test("A diagram of chosen tables can bring in their neighbors, and lists other tools’ saved diagrams by name only: catches a diagram that loses the tables a key points to")
    func diagramScopes() async throws {
        let refs = [orders, RelationalObjectRef(database: "shop", schema: "sales", name: "Lines")]
        let (sql, parameters) = SQLServerERDiagram.sql(.tables(refs, includingNeighbors: true), features: .sql2022)
        #expect(sql.contains("UNION SELECT fk.referenced_object_id FROM sys.foreign_keys") && sql.contains("OBJECT_ID(@t0), OBJECT_ID(@t1)"))
        #expect(parameters == [SQLServerCatalogText.text("@t0", "[dbo].[Orders]"), SQLServerCatalogText.text("@t1", "[sales].[Lines]")])
        #expect(sql.contains("ISNULL(st.ledger_type, 0) <> 1"))
        #expect(!SQLServerERDiagram.sql(.database, features: .sql2017).sql.contains("ledger_type, 0"))
        let session = CatalogFake.session(rules: [.init("FROM dbo.sysdiagrams AS d", CatalogFake.rows(["diagram_id", "name", "owner", "version"], [
            ["1", "Overview", "dbo", "1"],
        ]))])
        #expect(try await SQLServerSavedDiagram.list(in: "shop", session: session) == [SQLServerSavedDiagram(id: 1, name: "Overview", owner: "dbo", version: 1)])
    }
}

extension SQLServerCatalogFeatures {
    /// The baseline without the histogram view, as a server before SQL Server 2016 SP1 CU2 would be.
    var withoutHistogram: SQLServerCatalogFeatures {
        var copy = self
        copy.statsHistogram = false
        return copy
    }
}
