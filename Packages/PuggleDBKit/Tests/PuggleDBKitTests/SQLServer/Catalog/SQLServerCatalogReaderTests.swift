import Foundation
import Testing
@testable import PuggleDBKit

/// The catalog reader against a scripted server: schemas, objects and their traits, columns, table details, routines,
/// definitions, counts, and the catalog columns each version gets asked for.
@Suite("SQL Server catalog reader", .timeLimit(.minutes(1)))
struct SQLServerCatalogReaderTests {
    let reader = SQLServerCatalogReader(server: .sql2022)
    let orders = RelationalObjectRef(database: "shop", schema: "dbo", name: "Orders")

    // MARK: Schemas and objects

    @Test("Schemas are the system’s by their ids, dbo is the user’s, and descriptions come along: catches dbo hidden with the system schemas")
    func schemas() async throws {
        let session = CatalogFake.session(rules: [.init("FROM sys.schemas AS s", CatalogFake.rows(["schema_id", "name", "owner", "comment"], [
            ["1", "dbo", "dbo", "Everything"], ["4", "sys", "sys", nil], ["16384", "db_owner", "db_owner", nil], ["5", "sales", "dbo", nil],
        ]))])
        let schemas = try await reader.schemas(in: "shop", session: session)
        #expect(schemas.map(\.name) == ["dbo", "sys", "db_owner", "sales"])
        #expect(schemas.map(\.isSystem) == [false, true, true, false])
        #expect(schemas[0].comment == "Everything" && schemas[3].owner == "dbo")
        #expect(SQLServerCatalogReader.isSystemSchema("INFORMATION_SCHEMA") && !SQLServerCatalogReader.isSystemSchema("dbo"))
    }

    @Test("Objects get their kind and every trait from the catalog’s flags, and only tables and views have row estimates: catches a history table listed as a plain table")
    func objectsAndTraits() async throws {
        let session = CatalogFake.session(rules: [.init("o.type IN ('U', 'ET', 'V', 'SN', 'SO')", CatalogRows.objects([
            CatalogRows.object(1, "dbo", "Orders", ["temporal_type": "2", "history_schema": "dbo", "history_name": "OrdersHistory", "row_count": "42",
                                                    "total_size": "16384", "comment": "Orders placed"]),
            CatalogRows.object(2, "dbo", "OrdersHistory", ["temporal_type": "1"]),
            CatalogRows.object(3, "dbo", "Ledger", ["ledger_type": "3"]),
            CatalogRows.object(4, "dbo", "Person", ["is_node": "1"]),
            CatalogRows.object(5, "dbo", "Knows", ["is_edge": "1"]),
            CatalogRows.object(6, "dbo", "Hot", ["is_memory_optimized": "1"]),
            CatalogRows.object(7, "dbo", "Remote", type: "ET"),
            CatalogRows.object(8, "dbo", "Secret", type: "V", ["is_encrypted": "1"]),
            CatalogRows.object(9, "dbo", "Syn", type: "SN", ["base_object_name": "[dbo].[Orders]", "row_count": "5"]),
            CatalogRows.object(10, "dbo", "Seq", type: "SO", ["sequence_type": "bigint"]),
            CatalogRows.object(11, "dbo", "Big", ["is_partitioned": "1", "is_filetable": "1"]),
            CatalogRows.object(12, "dbo", "sysdiagrams", ["is_tools_object": "1"]),
        ]))])
        let objects = try await reader.objects(in: "dbo", database: "shop", session: session)
        #expect(objects.map(\.kind) == [.table, .table, .table, .table, .table, .table, .externalTable, .view, .synonym, .sequence, .table, .table])
        #expect(objects[0].traits == .temporal && objects[0].estimatedRows == 42 && objects[0].totalSize == 16384 && objects[0].comment == "Orders placed")
        #expect(objects[1].traits == .historyTable)
        #expect(objects[2].traits == .ledger)
        #expect(objects[3].traits == .graphNode && objects[4].traits == .graphEdge && objects[5].traits == .memoryOptimized)
        #expect(objects[6].traits == .external && objects[7].traits == .encryptedModule)
        #expect(objects[8].estimatedRows == -1 && objects[9].estimatedRows == -1)
        #expect(objects[10].traits == [.partitioned, .fileTable] && objects[11].traits == .system)
        #expect(objects[0].objectID == "1" && objects[0].owner == "dbo" && objects[0].ref == orders)
        let call = try #require(session.calls.last)
        #expect(call.database == "shop" && call.parameters.first?.name == "@schema" && call.parameters.first?.value == "dbo")
        #expect(call.sql.contains("z.total_pages") && call.sql.contains("sys.all_objects"))
    }

    @Test("Every object at once leaves sizes out and takes no parameters: catches completions waiting on space figures")
    func allObjects() async throws {
        let session = CatalogFake.session(rules: [.init("o.type IN ('U', 'ET', 'V', 'SN', 'SO')", CatalogRows.objects([
            CatalogRows.object(1, "dbo", "Orders"), CatalogRows.object(2, "sys", "tables", type: "V", ["is_ms_shipped": "1"]),
        ]))])
        let objects = try await reader.allObjects(in: "shop", session: session)
        #expect(objects.map(\.ref.displayName) == ["dbo.Orders", "sys.tables"] && objects[1].traits.contains(.system))
        let call = try #require(session.calls.last)
        #expect(call.parameters.isEmpty && call.sql.contains("CAST(NULL AS bigint) AS total_size"))
    }

    // MARK: Columns

    @Test("Columns carry identity, computation, row versions, periods, graph roles, aliases, bound defaults, masking and encryption: catches a $from_id column that can’t be written")
    func columns() async throws {
        let session = CatalogFake.session(rules: [.init("DECLARE @columns_of int", CatalogFake.rows(["object_id", "column_object_id"], [["10", "10"]])
            + CatalogRows.columns([
                CatalogRows.column(1, "id", ["is_identity": "1", "identity_seed": "1", "identity_increment": "10", "identity_last_value": "52",
                                             "is_nullable": "0", "in_primary_key": "1"]),
                CatalogRows.column(2, "customer_id", ["referenced_schema": "dbo", "referenced_table": "Customers", "referenced_column": "id",
                                                      "in_foreign_key": "1", "is_nullable": "0"]),
                CatalogRows.column(3, "name", type: "nvarchar", maxLength: 80, ["collation_name": "Latin1_General_CI_AS", "default_name": "DF_Orders_name",
                                                                                 "default_definition": "(N'')", "comment": "Who ordered"]),
                CatalogRows.column(4, "total", type: "decimal", maxLength: 9, precision: 10, scale: 2,
                                   ["is_computed": "1", "computed_definition": "([qty]*[price])", "is_persisted": "1"]),
                CatalogRows.column(5, "version", type: "timestamp", maxLength: 8, ["is_nullable": "0"]),
                CatalogRows.column(6, "valid_from", type: "datetime2", maxLength: 8, precision: 27, scale: 7,
                                   ["generated_always_type": "1", "is_hidden": "1", "is_nullable": "0"]),
                CatalogRows.column(7, "$from_id_7A", type: "nvarchar", maxLength: 2000, ["graph_type": "5", "is_computed": "1", "computed_definition": "(x)"]),
                CatalogRows.column(8, "$node_id_8B", type: "nvarchar", maxLength: 2000, ["graph_type": "2", "is_computed": "1", "computed_definition": "(y)"]),
                CatalogRows.column(9, "phone", type: "Phone", maxLength: 40, ["system_type_name": "nvarchar", "type_is_user_defined": "1", "type_schema": "dbo"]),
                CatalogRows.column(10, "legacy", ["bound_default": "dbo.zero", "bound_default_definition": "CREATE DEFAULT dbo.zero AS 0"]),
                CatalogRows.column(11, "email", type: "nvarchar", maxLength: 200, ["is_masked": "1", "masking_function": "email()",
                                                                                    "encryption_type_desc": "DETERMINISTIC", "encryption_key": "CEK1",
                                                                                    "encryption_algorithm_name": "AEAD_AES_256_CBC_HMAC_SHA_256"]),
            ]))])
        let pairs = try await reader.columnsWithFacts(of: orders, session: session)
        let columns = pairs.map(\.column)
        #expect(columns.map(\.name) == ["id", "customer_id", "name", "total", "version", "valid_from", "$from_id_7A", "$node_id_8B", "phone", "legacy", "email"])
        #expect(columns[0].identity == .always && columns[0].identitySeed == "1" && columns[0].identityIncrement == "10" && columns[0].isPrimaryKey)
        #expect(pairs[0].facts.identityLastValue == "52")
        #expect(columns[1].references == RelationalForeignKeyTarget(table: RelationalObjectRef(database: "shop", schema: "dbo", name: "Customers"), columns: ["id"]))
        #expect(columns[2].type.name == "nvarchar(40)" && columns[2].defaultExpression == "(N'')" && columns[2].defaultConstraintName == "DF_Orders_name")
        #expect(columns[2].collation == "Latin1_General_CI_AS" && columns[2].comment == "Who ordered")
        #expect(columns[3].computedExpression == "([qty]*[price])" && columns[3].isPersisted && columns[3].type.name == "decimal(10,2)")
        #expect(columns[4].isRowVersion && columns[4].type.name == "rowversion")
        #expect(columns[5].isGeneratedAlways && columns[5].isHidden && pairs[5].facts.generatedAlways == .rowStart)
        #expect(columns[6].isWritable && columns[6].computedExpression == nil && pairs[6].facts.graphColumn == .fromID)
        #expect(!columns[7].isWritable && columns[7].isGeneratedAlways && pairs[7].facts.graphColumn == .id)
        #expect(columns[8].type == RelationalColumnType(name: "nvarchar(20)", category: .text) && pairs[8].facts.userType == "dbo.Phone")
        #expect(columns[9].defaultExpression == "0" && pairs[9].facts.boundDefault == "dbo.zero")
        #expect(pairs[10].facts.maskingFunction == "email()" && pairs[10].facts.encryptionType == "DETERMINISTIC" && pairs[10].facts.encryptionKey == "CEK1")
        #expect(columns.map(\.isWritable) == [false, true, true, false, false, false, true, false, true, true, true])
        let call = try #require(session.calls.last)
        #expect(call.parameters == [SQLServerCatalogText.text("@name", "[dbo].[Orders]")])
    }

    @Test("Columns of something that isn’t there fail like the server’s “Invalid object name”, and a synonym of something elsewhere has none: catches an empty list for a dropped table")
    func missingColumns() async throws {
        let missing = CatalogFake.session(rules: [.init("DECLARE @columns_of int", CatalogFake.rows(["object_id", "column_object_id"], [[nil, nil]])
            + CatalogRows.columns([]))])
        await #expect {
            _ = try await reader.columns(of: orders, session: missing)
        } throws: { error in
            (error as? RelationalStatementError)?.serverMessage.number == 208 && error.localizedDescription.contains("“dbo.Orders” doesn’t exist")
        }
        let synonym = CatalogFake.session(rules: [.init("DECLARE @columns_of int", CatalogFake.rows(["object_id", "column_object_id"], [["9", nil]])
            + CatalogRows.columns([]))])
        #expect(try await reader.columns(of: orders, session: synonym).isEmpty)
    }

    @Test("Columns by object group a schema’s tables’ and views’ columns: catches completions missing a view’s columns")
    func columnsByObject() async throws {
        let session = CatalogFake.session(rules: [.init("o.schema_id = SCHEMA_ID(@schema)", CatalogRows.columns([
            CatalogRows.column(1, "id", object: "Orders"), CatalogRows.column(2, "total", type: "money", maxLength: 8, object: "Orders"),
            CatalogRows.column(1, "id", object: "v_orders"),
        ]))])
        let columns = try await reader.columnsByObject(in: "dbo", database: "shop", session: session)
        func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: "shop", schema: "dbo", name: name) }
        #expect(columns[ref("Orders")]?.map(\.name) == ["id", "total"] && columns[ref("v_orders")]?.map(\.name) == ["id"])
        #expect(columns[ref("Orders")]?[1].type == RelationalColumnType(name: "money", category: .money))
    }

    @Test("Columns by object keep apart two tables whose names differ only in how an accent is written, as a binary collation does: catches completions offering both tables’ columns for each")
    func equivalentNamesColumns() async throws {
        let (composed, decomposed) = ("caf\u{E9}", "cafe\u{301}")
        let session = CatalogFake.session(rules: [.init("o.schema_id = SCHEMA_ID(@schema)", CatalogRows.columns([
            CatalogRows.column(1, "a", object: composed), CatalogRows.column(1, "b", object: decomposed),
        ]))])
        let columns = try await reader.columnsByObject(in: "dbo", database: "shop", session: session)
        func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: "shop", schema: "dbo", name: name) }
        #expect(columns.count == 2 && columns[ref(composed)]?.map(\.name) == ["a"] && columns[ref(decomposed)]?.map(\.name) == ["b"], "\(columns)")
    }

    // MARK: Details

    /// The 21 result sets of a details batch for dbo.Orders: a temporal table with a clustered primary key, a unique
    /// key, a filtered index, a columnstore index, a foreign key, a check, a default, a trigger and a table pointing at
    /// it.
    static func ordersDetails(objectExtras: [String: String?] = [:]) -> [RelationalEvent] {
        var object: [String: String?] = ["object_id": "10", "schema_name": "dbo", "name": "Orders", "type": "U", "owner": "dbo", "is_ms_shipped": "0",
                                         "is_tools_object": "0", "is_memory_optimized": "0", "temporal_type": "2", "history_schema": "dbo",
                                         "history_name": "OrdersHistory", "lock_escalation_desc": "TABLE", "data_space": "PRIMARY", "data_space_type": "FG",
                                         "partition_count": "1", "data_compression": "NONE", "compression_kinds": "1", "row_count": "42",
                                         "database_collation": "Latin1_General_CI_AS", "create_date": "2026-11-29 10:00:00.000", "comment": "Orders placed"]
        object.merge(objectExtras) { _, new in new }
        let indexColumns = ["index_id", "index_column_id", "key_ordinal", "partition_ordinal", "is_descending_key", "is_included_column",
                            "column_store_order_ordinal", "column_name"]
        return CatalogFake.table([object])
            + CatalogRows.columns([
                CatalogRows.column(1, "id", ["is_identity": "1", "identity_seed": "1", "identity_increment": "1", "is_nullable": "0", "in_primary_key": "1"]),
                CatalogRows.column(2, "customer_id", ["is_nullable": "0", "in_foreign_key": "1", "referenced_schema": "dbo", "referenced_table": "Customers",
                                                      "referenced_column": "id"]),
                CatalogRows.column(3, "code", type: "nvarchar", maxLength: 40, ["is_nullable": "0", "collation_name": "Latin1_General_CI_AS"]),
                CatalogRows.column(4, "total", type: "money", maxLength: 8, ["default_name": "DF_Orders_total", "default_definition": "((0))"]),
                CatalogRows.column(5, "status", type: "tinyint", maxLength: 1),
                CatalogRows.column(6, "valid_from", type: "datetime2", maxLength: 8, precision: 27, scale: 7,
                                   ["generated_always_type": "1", "is_hidden": "1", "is_nullable": "0"]),
                CatalogRows.column(7, "valid_to", type: "datetime2", maxLength: 8, precision: 27, scale: 7,
                                   ["generated_always_type": "2", "is_hidden": "1", "is_nullable": "0"]),
            ])
            + CatalogFake.table([
                ["index_id": "1", "name": "PK_Orders", "type": "1", "is_unique": "1", "is_primary_key": "1", "is_unique_constraint": "0", "is_disabled": "0",
                 "has_filter": "0", "fill_factor": "0", "allow_row_locks": "1", "allow_page_locks": "1", "data_space": "PRIMARY", "data_space_type": "FG",
                 "data_compression": "NONE", "compression_kinds": "1", "size": "16384"],
                ["index_id": "2", "name": "UQ_Orders_code", "type": "2", "is_unique": "1", "is_primary_key": "0", "is_unique_constraint": "1",
                 "is_disabled": "0", "has_filter": "0", "allow_row_locks": "1", "allow_page_locks": "1", "data_space": "PRIMARY", "data_space_type": "FG"],
                ["index_id": "3", "name": "IX_Orders_open", "type": "2", "is_unique": "0", "is_primary_key": "0", "is_unique_constraint": "0",
                 "is_disabled": "0", "has_filter": "1", "filter_definition": "([status]=(1))", "fill_factor": "90", "allow_row_locks": "1",
                 "allow_page_locks": "0", "data_space": "PRIMARY", "data_space_type": "FG", "data_compression": "PAGE", "compression_kinds": "1"],
                ["index_id": "4", "name": "CS_Orders", "type": "6", "is_unique": "0", "is_primary_key": "0", "is_unique_constraint": "0", "is_disabled": "1",
                 "has_filter": "0", "data_space": "PRIMARY", "data_space_type": "FG", "compression_delay": "0"],
            ], columns: ["index_id", "name"])
            + CatalogFake.table([
                ["index_id": "1", "index_column_id": "1", "key_ordinal": "1", "is_descending_key": "0", "is_included_column": "0", "column_name": "id"],
                ["index_id": "2", "index_column_id": "1", "key_ordinal": "1", "is_descending_key": "0", "is_included_column": "0", "column_name": "code"],
                ["index_id": "3", "index_column_id": "1", "key_ordinal": "1", "is_descending_key": "1", "is_included_column": "0", "column_name": "customer_id"],
                ["index_id": "3", "index_column_id": "2", "key_ordinal": "0", "is_descending_key": "0", "is_included_column": "1", "column_name": "total"],
                ["index_id": "4", "index_column_id": "1", "key_ordinal": "0", "is_descending_key": "0", "is_included_column": "1", "column_name": "total"],
                ["index_id": "4", "index_column_id": "2", "key_ordinal": "0", "is_descending_key": "0", "is_included_column": "1", "column_name": "status"],
            ], columns: indexColumns)
            + CatalogFake.table([
                ["object_id": "21", "name": "PK_Orders", "type": "PK", "unique_index_id": "1", "is_system_named": "0"],
                ["object_id": "22", "name": "UQ_Orders_code", "type": "UQ", "unique_index_id": "2", "is_system_named": "0", "comment": "One per code"],
            ], columns: ["object_id", "name", "type", "unique_index_id"])
            + CatalogFake.table([
                ["object_id": "23", "name": "FK_Orders_Customers", "referenced_schema": "dbo", "referenced_table": "Customers",
                 "delete_referential_action_desc": "CASCADE", "update_referential_action_desc": "NO_ACTION", "is_disabled": "0", "is_not_trusted": "1",
                 "is_not_for_replication": "0"],
            ], columns: ["object_id", "name"])
            + CatalogFake.table([["constraint_object_id": "23", "constraint_column_id": "1", "column_name": "customer_id", "referenced_column": "id"]],
                                columns: ["constraint_object_id"])
            + CatalogFake.table([["object_id": "24", "name": "CK_Orders_total", "definition": "([total]>=(0))", "is_disabled": "0", "is_not_trusted": "0",
                                  "column_name": "total"]], columns: ["object_id", "name"])
            + CatalogFake.table([["object_id": "25", "name": "DF_Orders_total", "definition": "((0))", "column_name": "total"]], columns: ["object_id", "name"])
            + CatalogFake.empty(["object_id", "name"]) + CatalogFake.empty(["object_id", "clause_number"])
            + CatalogFake.table([["object_id": "26", "name": "tr_Orders_audit", "type": "TR", "is_disabled": "0", "is_instead_of_trigger": "0",
                                  "definition": "CREATE TRIGGER dbo.tr_Orders_audit ON dbo.Orders AFTER INSERT, UPDATE AS SET NOCOUNT ON;"]],
                                columns: ["object_id", "name"])
            + CatalogFake.table([["object_id": "26", "type_desc": "INSERT"], ["object_id": "26", "type_desc": "UPDATE"]], columns: ["object_id", "type_desc"])
            + CatalogFake.table([["object_id": "27", "name": "FK_Lines_Orders", "referencing_schema": "dbo", "referencing_table": "Lines"]], columns: ["object_id"])
            + CatalogFake.table([["constraint_object_id": "27", "constraint_column_id": "1", "column_name": "order_id", "referenced_column": "id"]],
                                columns: ["constraint_object_id"])
            + CatalogFake.table([["index_id": "1", "reads": "10"]], columns: ["index_id", "reads"])
            + CatalogFake.table([["data_pages": "3", "used_pages": "5", "total_pages": "8"]], columns: ["data_pages"])
            + CatalogFake.empty(["memory_used_by_table_kb", "memory_used_by_indexes_kb"])
            + CatalogFake.table([["start_column": "valid_from", "end_column": "valid_to"]], columns: ["start_column"])
            + CatalogFake.empty(["location", "data_source", "file_format"])
            + CatalogFake.empty(["is_track_columns_updated_on"])
    }

    @Test("Details read keys, foreign keys, checks, defaults, indexes with their statements, triggers, referencing keys, sizes and the period in one batch: catches a filtered index written without its WHERE")
    func details() async throws {
        let session = CatalogFake.session(rules: [.init("DECLARE @id int = OBJECT_ID(@name);", Self.ordersDetails())])
        let facts = try await reader.sqlServerDetails(of: orders, session: session)
        let details = facts.details
        #expect(details.object.traits == .temporal && details.object.estimatedRows == 42 && details.object.totalSize == 8 * 8192)
        #expect(details.constraints.map(\.name) == ["PK_Orders", "UQ_Orders_code", "FK_Orders_Customers", "CK_Orders_total", "DF_Orders_total"])
        #expect(details.constraints.map(\.definition) == ["PRIMARY KEY CLUSTERED ([id] ASC)", "UNIQUE NONCLUSTERED ([code] ASC)",
                                                          "FOREIGN KEY ([customer_id]) REFERENCES [dbo].[Customers] ([id]) ON DELETE CASCADE",
                                                          "([total]>=(0))", "((0))"])
        let foreignKey = details.constraints[2]
        #expect(foreignKey.onDelete == .cascade && foreignKey.onUpdate == .noAction && !foreignKey.isTrusted && foreignKey.isEnabled)
        #expect(details.constraints[1].comment == "One per code" && details.constraints[4].columns == ["total"])
        #expect(details.indexes.map(\.name) == ["PK_Orders", "UQ_Orders_code", "IX_Orders_open", "CS_Orders"])
        #expect(details.indexes.map(\.definition) == [
            "ALTER TABLE [dbo].[Orders] ADD CONSTRAINT [PK_Orders] PRIMARY KEY CLUSTERED ([id] ASC)",
            "ALTER TABLE [dbo].[Orders] ADD CONSTRAINT [UQ_Orders_code] UNIQUE NONCLUSTERED ([code] ASC)",
            "CREATE NONCLUSTERED INDEX [IX_Orders_open] ON [dbo].[Orders] ([customer_id] DESC) INCLUDE ([total]) WHERE ([status]=(1)) WITH (FILLFACTOR = 90, ALLOW_PAGE_LOCKS = OFF, DATA_COMPRESSION = PAGE)",
            "CREATE NONCLUSTERED COLUMNSTORE INDEX [CS_Orders] ON [dbo].[Orders] ([total], [status])",
        ])
        #expect(details.indexes[0].isClustered && details.indexes[0].isPrimary && details.indexes[0].constraint == "PK_Orders" && details.indexes[0].scans == 10)
        #expect(details.indexes[2].predicate == "([status]=(1))" && details.indexes[2].includedColumns == ["total"] && details.indexes[2].keys[0].isDescending)
        #expect(details.indexes[3].method == "nonclustered columnstore" && !details.indexes[3].isValid && details.indexes[3].includedColumns == ["total", "status"])
        #expect(facts.indexes[2].fillFactor == 90 && !facts.indexes[2].allowsPageLocks && facts.indexes[2].compression == "PAGE")
        #expect(details.triggers.map(\.name) == ["tr_Orders_audit"] && details.triggers[0].timing == "AFTER" && details.triggers[0].events == ["INSERT", "UPDATE"])
        #expect(details.referencedBy == [RelationalConstraintReference(table: RelationalObjectRef(database: "shop", schema: "dbo", name: "Lines"),
                                                                       constraint: "FK_Lines_Orders", columns: ["order_id"], referencedColumns: ["id"])])
        #expect(details.tableSize == 3 * 8192 && details.indexesSize == 2 * 8192)
        #expect(details.historyTable == RelationalObjectRef(database: "shop", schema: "dbo", name: "OrdersHistory"))
        #expect(details.rowIdentity == ["id"])
        #expect(facts.periodStart == "valid_from" && facts.periodEnd == "valid_to" && facts.filegroup == "PRIMARY" && facts.partitionScheme == nil)
        #expect(details.properties["Period"] == "valid_from – valid_to" && details.properties["History table"] == "dbo.OrdersHistory")
        #expect(details.properties["History retention"] == "Infinite" && details.properties["Filegroup"] == "PRIMARY")
        #expect(details.properties["Lock escalation"] == nil && details.properties["Compression"] == nil)
    }

    @Test("Details of a table that isn’t there fail like the server’s own error: catches an empty structure tab for a dropped table")
    func missingDetails() async throws {
        var events = CatalogFake.empty(["object_id", "schema_name", "name"])
        for _ in 1..<SQLServerCatalogSQL.DetailsResult.allCases.count { events += CatalogFake.empty() }
        let session = CatalogFake.session(rules: [.init("DECLARE @id int = OBJECT_ID(@name);", events)])
        await #expect(throws: RelationalStatementError.self) { _ = try await reader.details(of: orders, session: session) }
    }

    @Test("Each server is asked only for the catalog columns it has: catches a 2017 server failing the whole batch over a ledger column")
    func versionedColumns() {
        let old = SQLServerCatalogSQL.details(features: .sql2017, isAzureSQLDatabase: false)
        #expect(!old.contains("t.ledger_type") && !old.contains("sys.edge_constraints") && !old.contains("i.optimize_for_sequential_key"))
        #expect(old.contains("CAST(0 AS bit) AS optimize_for_sequential_key") && old.contains("HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER STATE')"))
        let new = SQLServerCatalogSQL.details(features: .sql2025, isAzureSQLDatabase: false)
        #expect(new.contains("t.ledger_type") && new.contains("sys.edge_constraints") && new.contains("sys.vector_indexes") && new.contains("sys.json_indexes"))
        let azure = SQLServerCatalogSQL.details(features: .azure, isAzureSQLDatabase: true)
        #expect(azure.contains("N'VIEW DATABASE STATE'") && !azure.contains("sys.external_file_formats") && !azure.contains("N'VIEW SERVER STATE'"))
        let objects = SQLServerCatalogSQL.objects(SQLServerCatalogSQL.ObjectOptions(), features: .sql2017)
        #expect(objects.contains("CAST(NULL AS tinyint) AS ledger_type") && !objects.contains("t.ledger_type"))
        #expect(!SQLServerCatalogSQL.columns(filter: "1 = 1", features: .sql2017).contains("c.vector_dimensions"))
        #expect(SQLServerCatalogSQL.columns(filter: "1 = 1", features: .sql2025).contains("c.vector_dimensions"))
    }

    @Test("Azure SQL Database is never asked for what it doesn’t have: the distribution database flag, CLR modules or server state: catches every definition failing there")
    func azureQueries() async {
        #expect(!SQLServerCatalogSQL.module(isAzureSQLDatabase: true).contains("sys.assembly_modules"))
        #expect(SQLServerCatalogSQL.module(isAzureSQLDatabase: false).contains("sys.assembly_modules"))
        let azure = await SQLServerExplorerTree(server: .azure).context(CatalogFake.session(features: .azure, rules: []))
        #expect(!SQLServerExplorerTree.databasesSQL(azure, conditions: []).contains("is_distributor"))
        #expect(!SQLServerExplorerTree.databasesSQL(azure, conditions: []).contains("HAS_DBACCESS"))
        let local = await SQLServerExplorerTree(server: .sql2022).context(CatalogFake.session(rules: []))
        #expect(SQLServerExplorerTree.databasesSQL(local, conditions: []).contains("d.is_distributor = 1"))
    }

    @Test("Features are probed once per session and read back as the server said, and a probe the server refuses gives the baseline instead of failing: catches a probe on every expansion")
    func featureProbe() async throws {
        let session = CatalogFake.session(features: .sql2025, rules: [])
        let first = await SQLServerCatalogFeatures.of(session, in: "shop")
        let second = await SQLServerCatalogFeatures.of(session, in: "master")
        #expect(first == .sql2025 && second == .sql2025)
        #expect(session.sentSQL.filter { $0 == SQLServerCatalogFeatures.probeSQL }.count == 1)
        let refusing = ScriptedRelationalSession { _, _, _ in [.message(Scripted.error("No."))] }
        #expect(await SQLServerCatalogFeatures.of(refusing, in: "shop") == .baseline)
        SQLServerCatalogFeatures.forget(session)
        _ = await SQLServerCatalogFeatures.of(session, in: "shop")
        #expect(session.sentSQL.filter { $0 == SQLServerCatalogFeatures.probeSQL }.count == 2)
        #expect(await SQLServerCatalogFeatures.of(CatalogFake.session(features: .azure, rules: []), in: "shop").engineEdition == .sqlDatabase)
    }

    // MARK: Routines

    @Test("Routines list their arguments with defaults from their headers, OUTPUT and READONLY, and what they return: catches “@since date” shown without its default")
    func routines() async throws {
        let routineColumns = ["object_id", "schema_name", "name", "type", "is_ms_shipped", "is_encrypted", "uses_native_compilation", "comment", "header"]
        let parameterColumns = ["object_id", "parameter_id", "name", "type_name", "system_type_name", "type_is_user_defined", "type_is_assembly",
                                "type_is_table", "type_schema", "max_length", "precision", "scale", "is_output", "is_readonly", "has_default_value",
                                "default_value"]
        func parameter(_ object: String, _ id: Int, _ name: String, _ type: String, _ length: Int, precision: Int = 0, scale: Int = 0,
                       _ extras: [String: String?] = [:]) -> [String?] {
            var row: [String: String?] = ["object_id": object, "parameter_id": String(id), "name": name, "type_name": type, "system_type_name": type,
                                          "type_is_user_defined": "0", "type_is_assembly": "0", "type_is_table": "0", "type_schema": "sys",
                                          "max_length": String(length), "precision": String(precision), "scale": String(scale), "is_output": "0",
                                          "is_readonly": "0", "has_default_value": "0"]
            row.merge(extras) { _, new in new }
            return parameterColumns.map { row[$0] ?? nil }
        }
        let header = "CREATE PROCEDURE dbo.usp_orders @customer int = 1, @total money OUTPUT, @lines dbo.OrderLines READONLY, @since date = NULL AS SELECT 1"
        let session = CatalogFake.session(rules: [.init("o.type IN ('P', 'PC', 'RF', 'X', 'FN', 'FS', 'IF', 'TF', 'FT', 'AF')",
            CatalogFake.rows(routineColumns, [
                ["1", "dbo", "usp_orders", "P", "0", "0", "0", "Lists orders", header],
                ["2", "dbo", "fn_tax", "FN", "0", "0", "0", nil, nil],
                ["3", "dbo", "tvf_open", "IF", "0", "0", "0", nil, nil],
                ["4", "dbo", "clr_greet", "FS", "0", "0", "0", nil, nil],
            ])
            + CatalogFake.rows(parameterColumns, [
                parameter("1", 1, "@customer", "int", 4),
                parameter("1", 2, "@total", "money", 8, ["is_output": "1"]),
                parameter("1", 3, "@lines", "OrderLines", -1, ["system_type_name": "table", "type_is_user_defined": "1", "type_is_table": "1",
                                                              "type_schema": "dbo", "is_readonly": "1"]),
                parameter("1", 4, "@since", "date", 3),
                parameter("2", 0, "", "decimal", 9, precision: 10, scale: 2, ["is_output": "1"]),
                parameter("2", 1, "@amount", "money", 8),
                parameter("4", 0, "", "nvarchar", 200, ["is_output": "1"]),
                parameter("4", 1, "@name", "nvarchar", 200, ["has_default_value": "1", "default_value": "it's"]),
            ])
            + CatalogFake.rows(["object_id", "column_id", "name", "type_name", "system_type_name", "type_is_user_defined", "type_is_assembly", "type_is_table",
                                "type_schema", "max_length", "precision", "scale"], [
                ["3", "1", "id", "int", "int", "0", "0", "0", "sys", "4", "10", "0"],
                ["3", "2", "total", "money", "money", "0", "0", "0", "sys", "8", "19", "4"],
            ]))])
        let routines = try await reader.routines(in: "dbo", database: "shop", session: session)
        #expect(routines.map(\.kind) == [.procedure, .function, .tableFunction, .function])
        #expect(routines[0].arguments == "@customer int = 1, @total money OUTPUT, @lines dbo.OrderLines READONLY, @since date = NULL")
        #expect(routines[0].result == "" && routines[0].language == "SQL" && routines[0].comment == "Lists orders" && routines[0].routineID == "1")
        #expect(routines[1].arguments == "@amount money" && routines[1].result == "decimal(10,2)")
        #expect(routines[2].result == "TABLE([id] int, [total] money)" && routines[2].arguments == "")
        #expect(routines[3].language == "CLR" && routines[3].arguments == "@name nvarchar(100) = N'it''s'" && routines[3].result == "nvarchar(100)")
    }

    // MARK: Definitions

    @Test("A module’s definition is its own text with its current name, ending in a newline; an encrypted one says it can’t be shown: catches a renamed view scripted under its old name")
    func moduleDefinitions() async throws {
        let moduleColumns = ["object_id", "type", "schema_name", "name", "definition", "is_encrypted", "assembly_name", "assembly_class", "assembly_method",
                             "parent_schema", "parent_name"]
        let session = CatalogFake.session(rules: [.init("LEFT JOIN sys.assembly_modules AS am ON am.object_id = o.object_id", respond: { _, parameters, _ in
            if parameters.first?.value == "[dbo].[v_secret]" {
                return CatalogFake.rows(moduleColumns, [["2", "V", "dbo", "v_secret", nil, "1", nil, nil, nil, nil, nil]])
            }
            return CatalogFake.rows(moduleColumns, [["1", "V", "dbo", "v_new", "CREATE VIEW dbo.v_old AS SELECT 1 AS x", "0", nil, nil, nil, nil, nil]])
        })])
        let view = RelationalObjectRef(database: "shop", schema: "dbo", name: "v_new")
        #expect(try await reader.definition(of: .object(view, .view), session: session) == "CREATE VIEW [dbo].[v_new] AS SELECT 1 AS x\n")
        let secret = RelationalObjectRef(database: "shop", schema: "dbo", name: "v_secret")
        await #expect {
            _ = try await reader.definition(of: .object(secret, .view), session: session)
        } throws: { error in
            error.localizedDescription == "“dbo.v_secret” is encrypted (WITH ENCRYPTION), so its definition can’t be shown or scripted."
        }
    }

    @Test("Sequences, synonyms, schemas, alias types and logins are written from the catalog, a login’s password left for the person: catches a script that creates a login with no password check")
    func writtenDefinitions() async throws {
        let session = CatalogFake.session(rules: [
            .init("FROM sys.sequences AS sq", CatalogFake.rows(["schema_name", "name", "type_name", "system_type_name", "precision", "scale", "start_value",
                                                                "increment", "minimum_value", "maximum_value", "is_cycling", "is_cached", "cache_size"],
                                                               [["dbo", "s", "bigint", "bigint", "19", "0", "1", "1", "-9223372036854775808",
                                                                 "9223372036854775807", "0", "1", "50"]])),
            .init("FROM sys.synonyms AS sn", CatalogFake.rows(["schema_name", "name", "base_object_name"], [["dbo", "syn", "[archive].[dbo].[Orders]"]])),
            .init("FROM sys.schemas AS s WHERE s.name = @schema", CatalogFake.rows(["name", "owner"], [["sales", "dbo"]])),
            .init("FROM sys.types AS t", CatalogFake.rows(["user_type_id", "schema_name", "name", "is_table_type", "is_assembly_type", "is_nullable",
                                                           "system_type_name", "max_length", "precision", "scale", "assembly_name", "assembly_class",
                                                           "is_memory_optimized", "table_schema", "table_name"],
                                                          [["257", "dbo", "Phone", "0", "0", "0", "nvarchar", "40", "0", "0", nil, nil, nil, nil, nil]])),
            .init("FROM sys.server_principals AS p", CatalogFake.rows(["principal_id", "name", "type", "default_database_name", "default_language_name",
                                                                       "is_disabled", "is_policy_checked", "is_expiration_checked"],
                                                                      [["300", "app", "S", "shop", "us_english", "1", "1", "0"]])),
        ])
        let sequence = RelationalObjectRef(database: "shop", schema: "dbo", name: "s")
        #expect(try await reader.definition(of: .object(sequence, .sequence), session: session) == """
            CREATE SEQUENCE [dbo].[s] AS bigint
                START WITH 1
                INCREMENT BY 1
                MINVALUE -9223372036854775808
                MAXVALUE 9223372036854775807
                NO CYCLE
                CACHE 50;

            """)
        let synonym = RelationalObjectRef(database: "shop", schema: "dbo", name: "syn")
        #expect(try await reader.definition(of: .object(synonym, .synonym), session: session) == "CREATE SYNONYM [dbo].[syn] FOR [archive].[dbo].[Orders];\n")
        #expect(try await reader.definition(of: .schema(database: "shop", name: "sales"), session: session) == "CREATE SCHEMA [sales] AUTHORIZATION [dbo];\n")
        let type = RelationalDefinitionTarget.other(kind: "userDefinedDataType", database: "shop", schema: "dbo", name: "Phone", parent: nil)
        #expect(try await reader.definition(of: type, session: session) == "CREATE TYPE [dbo].[Phone] FROM nvarchar(20) NOT NULL;\n")
        let login = RelationalDefinitionTarget.other(kind: "login", database: nil, schema: nil, name: "app", parent: nil)
        #expect(try await reader.definition(of: login, session: session) == """
            CREATE LOGIN [app] WITH PASSWORD = N'' /* Enter a password: the server doesn’t give it back. */, DEFAULT_DATABASE = [shop], \
            DEFAULT_LANGUAGE = [us_english], CHECK_POLICY = ON, CHECK_EXPIRATION = OFF;
            ALTER LOGIN [app] DISABLE;

            """)
        let certificate = RelationalDefinitionTarget.other(kind: "certificate", database: "shop", schema: nil, name: "cert", parent: nil)
        await #expect(throws: SQLServerCatalogError.self) { _ = try await reader.definition(of: certificate, session: session) }
    }

    @Test("A sequence of an alias type names the type as T-SQL reads it back: catches a type’s name that runs as SQL in the sequence’s script")
    func craftedSequenceType() async throws {
        for (name, written) in [("Quantity", "Quantity"), ("x; DROP TABLE prod --", "[x; DROP TABLE prod --]")] {
            let session = CatalogFake.session(rules: [
                .init("FROM sys.sequences AS sq", CatalogFake.rows(["schema_name", "name", "type_name", "system_type_name", "precision", "scale", "start_value",
                                                                    "increment", "minimum_value", "maximum_value", "is_cycling", "is_cached", "cache_size"],
                                                                   [["dbo", "s", name, "int", "10", "0", "1", "1", nil, nil, "0", "1", nil]])),
            ])
            let sequence = RelationalObjectRef(database: "shop", schema: "dbo", name: "s")
            let definition = try await reader.definition(of: .object(sequence, .sequence), session: session)
            #expect(definition.hasPrefix("CREATE SEQUENCE [dbo].[s] AS \(written)\n    START WITH 1"), "\(definition)")
        }
    }

    @Test("A table’s definition writes its columns, period, constraints, system versioning, other indexes and triggers in order: catches a temporal table recreated without its history")
    func tableDefinition() async throws {
        let session = CatalogFake.session(rules: [.init("DECLARE @id int = OBJECT_ID(@name);", Self.ordersDetails())])
        let sql = try await reader.definition(of: .object(orders, .table), session: session)
        #expect(sql.hasPrefix("""
            CREATE TABLE [dbo].[Orders] (
                [id] int IDENTITY(1,1) NOT NULL,
                [customer_id] int NOT NULL,
                [code] nvarchar(20) NOT NULL,
                [total] money NULL CONSTRAINT [DF_Orders_total] DEFAULT ((0)),
                [status] tinyint NULL,
                [valid_from] datetime2(7) GENERATED ALWAYS AS ROW START HIDDEN NOT NULL,
                [valid_to] datetime2(7) GENERATED ALWAYS AS ROW END HIDDEN NOT NULL,
                PERIOD FOR SYSTEM_TIME ([valid_from], [valid_to]),
                CONSTRAINT [PK_Orders] PRIMARY KEY CLUSTERED ([id] ASC),
                CONSTRAINT [UQ_Orders_code] UNIQUE NONCLUSTERED ([code] ASC),
                CONSTRAINT [FK_Orders_Customers] FOREIGN KEY ([customer_id]) REFERENCES [dbo].[Customers] ([id]) ON DELETE CASCADE,
                CONSTRAINT [CK_Orders_total] CHECK ([total]>=(0))
            )
            WITH (SYSTEM_VERSIONING = ON (HISTORY_TABLE = [dbo].[OrdersHistory]));
            CREATE NONCLUSTERED INDEX [IX_Orders_open]
            """))
        #expect(sql.contains("CREATE NONCLUSTERED COLUMNSTORE INDEX [CS_Orders] ON [dbo].[Orders] ([total], [status]);"))
        #expect(sql.hasSuffix("GO\nCREATE TRIGGER dbo.tr_Orders_audit ON dbo.Orders AFTER INSERT, UPDATE AS SET NOCOUNT ON;\nGO\n"))
    }

    @Test("A partition function’s boundaries are constant expressions: numbers as they are, text quoted, and text one literal can’t hold joined from pieces: catches a boundary that loses a backslash at a line’s end, and the line break after it")
    func partitionFunctionBoundaries() async throws {
        let functionColumns = ["function_id", "name", "boundary_value_on_right", "type_name", "system_type_name", "max_length", "precision", "scale"]
        let session = CatalogFake.session(rules: [.init("FROM sys.partition_functions AS pf", in: "shop", respond: { _, parameters, _ in
            if parameters.first?.value == "pf_ids" {
                return CatalogFake.rows(functionColumns, [["65537", "pf_ids", "1", "int", "int", "4", "10", "0"]])
                    + CatalogFake.rows(["boundary_id", "value"], [["1", "100"], ["2", "200"]])
            }
            return CatalogFake.rows(functionColumns, [["65536", "pf_codes", "0", "nvarchar", "nvarchar", "40", "0", "0"]])
                + CatalogFake.rows(["boundary_id", "value"], [["1", "a\\\nb"], ["2", "it's"]])
        })])
        func definition(_ name: String) async throws -> String {
            try await reader.definition(of: .other(kind: "partitionFunction", database: "shop", schema: nil, name: name, parent: nil), session: session)
        }
        #expect(try await definition("pf_codes") == "CREATE PARTITION FUNCTION [pf_codes] (nvarchar(20))\nAS RANGE LEFT FOR VALUES (N'a\\' + NCHAR(10) + N'b', N'it''s');\n")
        #expect(try await definition("pf_ids") == "CREATE PARTITION FUNCTION [pf_ids] (int)\nAS RANGE RIGHT FOR VALUES (100, 200);\n")
    }

    @Test("An external table’s location is one literal, as SQL Server takes it only as quoted text, and one that ends a line with a backslash comes after a comment saying SQL Server drops that backslash with the line break: catches a location written as an expression, which the server refuses")
    func externalTableLocation() {
        let object = RelationalObject(ref: RelationalObjectRef(database: "shop", schema: "dbo", name: "Remote"), kind: .externalTable)
        let column = RelationalColumnInfo(name: "id", position: 1, type: RelationalColumnType(name: "int", category: .integer), isNullable: false)
        func definition(_ location: String) -> String {
            SQLServerCatalogReader.createTable(SQLServerTableDetails(details: RelationalTableDetails(object: object, columns: [column]),
                                                                     columns: [SQLServerColumnFacts(name: "id")], externalLocation: location,
                                                                     externalDataSource: "Lake", externalFileFormat: "Parquet"))
        }
        #expect(definition("/sales/it's/")
            == "CREATE EXTERNAL TABLE [dbo].[Remote] (\n    [id] int NOT NULL\n)\nWITH (LOCATION = N'/sales/it''s/', DATA_SOURCE = [Lake], FILE_FORMAT = [Parquet]);")
        #expect(definition("/sales\\\n2024/") == """
            -- The location of “dbo.Remote” can’t end a line with a backslash: SQL Server takes an external table’s location only as quoted text, where \
            it drops a backslash at the end of a line along with the line break.
            CREATE EXTERNAL TABLE [dbo].[Remote] (
                [id] int NOT NULL
            )
            WITH (LOCATION = N'/sales\\
            2024/', DATA_SOURCE = [Lake], FILE_FORMAT = [Parquet]);
            """)
    }

    @Test("A plan guide is written as sp_create_plan_guide with its scope, text one literal can’t hold going in a variable declared first, as a procedure’s argument takes no expression, and a disabled one is disabled after: catches a guide’s statement that loses a backslash at a line’s end, or an EXEC the server refuses for a joined literal")
    func planGuideDefinitions() async throws {
        let guideColumns = ["name", "scope_type_desc", "scope_schema", "scope_name", "scope_batch", "query_text", "parameters", "hints", "is_disabled"]
        let session = CatalogFake.session(rules: [.init("FROM sys.plan_guides AS pg", in: "shop", respond: { _, parameters, _ in
            switch parameters.first?.value ?? "" {
            case "pg_object":
                return CatalogFake.rows(guideColumns, [["pg_object", "OBJECT", "dbo", "usp_orders", nil, "SELECT * FROM dbo.Orders WHERE id = @id", nil,
                                                        "OPTION (OPTIMIZE FOR (@id = 1))", "0"]])
            case "pg_template":
                return CatalogFake.rows(guideColumns, [["pg_template", "TEMPLATE", nil, nil, nil, "SELECT * FROM dbo.Orders WHERE id = @0", "@0 int",
                                                        "OPTION (PARAMETERIZATION FORCED)", "0"]])
            default:
                return CatalogFake.rows(guideColumns, [["pg_batch", "SQL", nil, nil, nil, "SELECT 1 -- a\\\nb", nil, "OPTION (MAXDOP 1)", "1"]])
            }
        })])
        func definition(_ name: String) async throws -> String {
            try await reader.definition(of: .other(kind: "planGuide", database: "shop", schema: nil, name: name, parent: nil), session: session)
        }
        #expect(try await definition("pg_object") == """
            EXEC sys.sp_create_plan_guide
                @name = N'pg_object',
                @stmt = N'SELECT * FROM dbo.Orders WHERE id = @id',
                @type = N'OBJECT',
                @module_or_batch = N'[dbo].[usp_orders]',
                @params = NULL,
                @hints = N'OPTION (OPTIMIZE FOR (@id = 1))';

            """)
        #expect(try await definition("pg_template") == """
            EXEC sys.sp_create_plan_guide
                @name = N'pg_template',
                @stmt = N'SELECT * FROM dbo.Orders WHERE id = @0',
                @type = N'TEMPLATE',
                @module_or_batch = NULL,
                @params = N'@0 int',
                @hints = N'OPTION (PARAMETERIZATION FORCED)';

            """)
        #expect(try await definition("pg_batch") == """
            DECLARE @text1 nvarchar(4000) = N'SELECT 1 -- a\\' + NCHAR(10) + N'b';
            EXEC sys.sp_create_plan_guide
                @name = N'pg_batch',
                @stmt = @text1,
                @type = N'SQL',
                @module_or_batch = NULL,
                @params = NULL,
                @hints = N'OPTION (MAXDOP 1)';
            EXEC sys.sp_control_plan_guide @operation = N'DISABLE', @name = N'pg_batch';

            """)
    }

    // MARK: Counting

    @Test("An exact count names the object with its brackets escaped and passes the time limit on: catches a count that never times out")
    func exactCount() async throws {
        let session = CatalogFake.session(rules: [.init("SELECT COUNT_BIG(*) AS row_count FROM", CatalogFake.rows(["row_count"], [["1234567890123"]]))])
        let odd = RelationalObjectRef(database: "shop", schema: "dbo", name: "Order]s")
        #expect(try await reader.exactRowCount(of: odd, session: session, timeout: .seconds(5)) == 1_234_567_890_123)
        let call = try #require(session.calls.last)
        #expect(call.sql == "SELECT COUNT_BIG(*) AS row_count FROM [dbo].[Order]]s]" && call.options.timeout == .seconds(5) && call.database == "shop")
    }

    @Test("The folders a schema shows are tables, views, synonyms, sequences and the routines: catches a schema-by-schema explorer without its routines")
    func folders() {
        let folders = reader.folders
        #expect(folders.map(\.id) == ["tables", "views", "synonyms", "sequences", "programmability"])
        #expect(folders[0].kinds == [.table, .externalTable] && folders[4].holdsRoutines)
    }
}
