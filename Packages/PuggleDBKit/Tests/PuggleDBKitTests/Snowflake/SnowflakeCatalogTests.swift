import Foundation
import Testing
@testable import PuggleDBKit

/// A Snowflake session answered from canned replies, exactly as sent; anything else is refused as Snowflake refuses a
/// statement it doesn't have.
enum SnowflakeCanned {
    static func session(_ replies: [String: [RelationalEvent]]) -> ScriptedRelationalSession {
        ScriptedRelationalSession(kind: .snowflake, dialect: SnowflakeDialect(), serverDescription: "Snowflake 9.2.1", serverVersion: "9.2.1",
                                  user: "PUGGLE", defaultDatabase: "", databases: []) { sql, _, _ in
            replies[sql] ?? [.message(Scripted.error("SQL compilation error: unknown statement: \(sql)"))]
        }
    }

    /// A SHOW or DESCRIBE result: its columns, and rows of values by column (missing ones NULL).
    static func show(_ columns: [String], _ rows: [[String: String]]) -> [RelationalEvent] {
        Scripted.resultSet(columns, rows.map { row in columns.map { row[$0] } })
    }

    static let tableColumns = ["created_on", "name", "database_name", "schema_name", "kind", "comment", "cluster_by", "rows", "bytes", "owner",
                               "retention_time", "change_tracking", "is_external", "is_event", "is_hybrid", "is_iceberg"]
    static let objectColumns = ["created_on", "name", "database_name", "schema_name", "kind", "comment", "rows", "bytes", "owner", "is_hybrid", "is_dynamic",
                                "is_iceberg"]
    static let viewColumns = ["created_on", "name", "database_name", "schema_name", "owner", "comment", "text", "is_secure", "is_materialized"]
    static let describeColumns = ["name", "type", "kind", "null?", "default", "primary key", "unique key", "check", "expression", "comment"]
    static let keyColumns = ["created_on", "database_name", "schema_name", "table_name", "column_name", "key_sequence", "constraint_name", "comment"]
    static let foreignKeyColumns = ["pk_database_name", "pk_schema_name", "pk_table_name", "pk_column_name", "fk_database_name", "fk_schema_name",
                                    "fk_table_name", "fk_column_name", "key_sequence", "update_rule", "delete_rule", "fk_name", "pk_name"]
    static let routineColumns = ["created_on", "name", "schema_name", "is_builtin", "is_aggregate", "arguments", "description", "catalog_name",
                                 "is_table_function", "is_secure", "language"]

    static func table(_ name: String, kind: String = "TABLE", _ extra: [String: String] = [:]) -> [String: String] {
        ["name": name, "database_name": "SHOP", "schema_name": "PUBLIC", "kind": kind, "owner": "SYSADMIN"].merging(extra) { _, new in new }
    }
}

/// The catalog from SHOW and DESCRIBE: tables of every kind, views, columns, keys, routines, paging past 10,000 rows.
@Suite("Snowflake catalog")
struct SnowflakeCatalogTests {
    let reader = SnowflakeCatalogReader()

    @Test("A schema's objects: each table's kind from SHOW TABLES and SHOW OBJECTS, views from SHOW VIEWS, in name order")
    func objects() async throws {
        let session = SnowflakeCanned.session([
            "SHOW TABLES IN SCHEMA SHOP.PUBLIC LIMIT 10000": SnowflakeCanned.show(SnowflakeCanned.tableColumns, [
                SnowflakeCanned.table("ORDERS", ["rows": "3", "bytes": "1024", "comment": "Orders"]),
                SnowflakeCanned.table("STAGING", kind: "TRANSIENT"),
                SnowflakeCanned.table("EXT", ["is_external": "Y"]),
                SnowflakeCanned.table("DT"),
            ]),
            "SHOW OBJECTS IN SCHEMA SHOP.PUBLIC LIMIT 10000": SnowflakeCanned.show(SnowflakeCanned.objectColumns, [
                SnowflakeCanned.table("ORDERS", ["is_dynamic": "N"]), SnowflakeCanned.table("DT", ["is_dynamic": "Y"]),
                SnowflakeCanned.table("LATE", ["is_dynamic": "Y"]), SnowflakeCanned.table("V", kind: "VIEW"),
            ]),
            "SHOW VIEWS IN SCHEMA SHOP.PUBLIC LIMIT 10000": SnowflakeCanned.show(SnowflakeCanned.viewColumns, [
                SnowflakeCanned.table("V", ["is_materialized": "false"]), SnowflakeCanned.table("MV", ["is_materialized": "true"]),
            ]),
        ])
        let objects = try await reader.objects(in: "PUBLIC", database: "SHOP", session: session)
        #expect(objects.map(\.ref.name) == ["DT", "EXT", "LATE", "MV", "ORDERS", "STAGING", "V"])
        #expect(objects.map(\.kind) == [.table, .externalTable, .table, .materializedView, .table, .table, .view])
        let orders = try #require(objects.first { $0.ref.name == "ORDERS" })
        #expect(orders.ref == RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "ORDERS") && orders.estimatedRows == 3 && orders.totalSize == 1024
            && orders.comment == "Orders" && orders.owner == "SYSADMIN")
        #expect(objects.first { $0.ref.name == "EXT" }?.traits.contains(.external) == true)
        let connection = try await session.openConnection(to: "")
        let kinds = try await SnowflakeCatalogReader.objects(in: "PUBLIC", database: "SHOP", on: connection)
        #expect(kinds.compactMap { $0.kind?.rawValue } == ["Dynamic", "External", "Dynamic", "Permanent", "Transient"])
        #expect(session.sentSQL.allSatisfy { $0.hasPrefix("SHOW ") })
    }

    @Test("A table's details: columns with identity, collation and comments, keys, foreign keys and the table's facts")
    func details() async throws {
        let session = SnowflakeCanned.session([
            "SHOW OBJECTS LIKE 'ORDERS' IN SCHEMA SHOP.PUBLIC": SnowflakeCanned.show(SnowflakeCanned.objectColumns, [
                SnowflakeCanned.table("ORDERS_OLD"), SnowflakeCanned.table("ORDERS", ["is_dynamic": "N"]),
            ]),
            "SHOW TABLES LIKE 'ORDERS' IN SCHEMA SHOP.PUBLIC": SnowflakeCanned.show(SnowflakeCanned.tableColumns, [
                SnowflakeCanned.table("ORDERS", ["rows": "2", "bytes": "2048", "cluster_by": "LINEAR(REGION)", "retention_time": "7", "change_tracking": "ON"]),
            ]),
            "DESCRIBE TABLE SHOP.PUBLIC.ORDERS": SnowflakeCanned.show(SnowflakeCanned.describeColumns, [
                ["name": "ID", "type": "NUMBER(38,0)", "kind": "COLUMN", "null?": "N", "default": "IDENTITY START 100 INCREMENT 10 ORDER", "primary key": "Y",
                 "unique key": "N"],
                ["name": "CUSTOMER_ID", "type": "NUMBER(38,0)", "kind": "COLUMN", "null?": "Y", "primary key": "N", "unique key": "N"],
                ["name": "CODE", "type": "VARCHAR(10) COLLATE 'en-ci'", "kind": "COLUMN", "null?": "N", "primary key": "N", "unique key": "Y",
                 "comment": "Short code"],
                ["name": "TOTAL", "type": "NUMBER(10,2)", "kind": "COLUMN", "null?": "Y", "default": "0", "primary key": "N", "unique key": "N"],
            ]),
            "SHOW PRIMARY KEYS IN TABLE SHOP.PUBLIC.ORDERS": SnowflakeCanned.show(SnowflakeCanned.keyColumns, [
                ["column_name": "ID", "key_sequence": "1", "constraint_name": "SYS_CONSTRAINT_1"],
            ]),
            "SHOW UNIQUE KEYS IN TABLE SHOP.PUBLIC.ORDERS": SnowflakeCanned.show(SnowflakeCanned.keyColumns, [
                ["column_name": "CODE", "key_sequence": "1", "constraint_name": "UQ_CODE"],
            ]),
            "SHOW IMPORTED KEYS IN TABLE SHOP.PUBLIC.ORDERS": SnowflakeCanned.show(SnowflakeCanned.foreignKeyColumns, [
                ["pk_database_name": "SHOP", "pk_schema_name": "PUBLIC", "pk_table_name": "CUSTOMERS", "pk_column_name": "ID", "fk_database_name": "SHOP",
                 "fk_schema_name": "PUBLIC", "fk_table_name": "ORDERS", "fk_column_name": "CUSTOMER_ID", "key_sequence": "1", "update_rule": "NO ACTION",
                 "delete_rule": "CASCADE", "fk_name": "FK_CUSTOMER"],
            ]),
        ])
        let details = try await reader.details(of: RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "ORDERS"), session: session)
        #expect(details.object.kind == .table && details.object.estimatedRows == 2 && details.tableSize == 2048)
        #expect(details.properties == ["Kind": "Permanent", "Clustering Key": "LINEAR(REGION)", "Data Retention (Days)": "7", "Change Tracking": "ON"])
        #expect(details.columns.map(\.type.name) == ["NUMBER(38,0)", "NUMBER(38,0)", "VARCHAR(10)", "NUMBER(10,2)"])
        let id = details.columns[0]
        #expect(id.identity == .byDefault && id.identitySeed == "100" && id.identityIncrement == "10" && id.defaultExpression == nil && id.isPrimaryKey && !id.isNullable)
        #expect(details.columns[2].collation == "en-ci" && details.columns[2].comment == "Short code" && details.columns[3].defaultExpression == "0")
        #expect(details.columns[1].references == RelationalForeignKeyTarget(table: RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "CUSTOMERS"), columns: ["ID"]))
        #expect(details.constraints.map(\.name) == ["SYS_CONSTRAINT_1", "UQ_CODE", "FK_CUSTOMER"])
        #expect(details.constraints.map(\.definition) == ["PRIMARY KEY (ID)", "UNIQUE (CODE)",
                                                          "FOREIGN KEY (CUSTOMER_ID) REFERENCES SHOP.PUBLIC.CUSTOMERS (ID) ON DELETE CASCADE"])
        #expect(details.constraints.allSatisfy { !$0.isTrusted } && details.constraints[2].onDelete == .cascade && details.constraints[2].onUpdate == .noAction)
        #expect(details.rowIdentity == ["ID"] && details.referencedBy.isEmpty && details.indexes.isEmpty)
        // SHOW EXPORTED KEYS isn't scripted: a stand-in without it still gives the rest.
        #expect(session.sentSQL.last == "SHOW EXPORTED KEYS IN TABLE SHOP.PUBLIC.ORDERS")
    }

    @Test("A view's details: its SHOW VIEWS row and text; a missing object throws Snowflake's own error")
    func viewDetails() async throws {
        let missing = "SQL compilation error: Table 'SHOP.PUBLIC.GONE' does not exist or not authorized."
        let session = SnowflakeCanned.session([
            "SHOW OBJECTS LIKE 'V' IN SCHEMA SHOP.PUBLIC": SnowflakeCanned.show(SnowflakeCanned.objectColumns, [SnowflakeCanned.table("V", kind: "VIEW")]),
            "SHOW VIEWS LIKE 'V' IN SCHEMA SHOP.PUBLIC": SnowflakeCanned.show(SnowflakeCanned.viewColumns, [
                SnowflakeCanned.table("V", ["text": "create secure view V as select 1 as A", "is_secure": "true", "is_materialized": "false"]),
            ]),
            "DESCRIBE TABLE SHOP.PUBLIC.V": SnowflakeCanned.show(SnowflakeCanned.describeColumns, [["name": "A", "type": "NUMBER(1,0)", "null?": "Y"]]),
            "SHOW OBJECTS LIKE 'GONE' IN SCHEMA SHOP.PUBLIC": SnowflakeCanned.show(SnowflakeCanned.objectColumns, []),
            "SHOW TABLES LIKE 'GONE' IN SCHEMA SHOP.PUBLIC": SnowflakeCanned.show(SnowflakeCanned.tableColumns, []),
            "SHOW VIEWS LIKE 'GONE' IN SCHEMA SHOP.PUBLIC": SnowflakeCanned.show(SnowflakeCanned.viewColumns, []),
            "DESCRIBE TABLE SHOP.PUBLIC.GONE": [.message(Scripted.error(missing))],
        ])
        let details = try await reader.details(of: RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "V"), session: session)
        #expect(details.object.kind == .view && details.viewDefinition == "create secure view V as select 1 as A" && details.properties["Secure"] == "Yes")
        #expect(details.columns.map(\.name) == ["A"] && details.constraints.isEmpty)
        await #expect(throws: RelationalStatementError.self) {
            _ = try await reader.details(of: RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "GONE"), session: session)
        }
    }

    @Test("Columns of a whole schema from SHOW COLUMNS, whose types are JSON; routines with their argument types, built-ins left out")
    func columnsAndRoutines() async throws {
        let session = SnowflakeCanned.session([
            "SHOW COLUMNS IN SCHEMA SHOP.PUBLIC": SnowflakeCanned.show(["table_name", "schema_name", "column_name", "data_type", "null?", "default", "kind",
                                                                        "expression", "comment", "database_name", "autoincrement"], [
                ["table_name": "ORDERS", "schema_name": "PUBLIC", "column_name": "ID", "data_type": #"{"type":"FIXED","precision":38,"scale":0,"nullable":false}"#,
                 "null?": "false", "database_name": "SHOP", "autoincrement": "IDENTITY START 1 INCREMENT 1 ORDER"],
                ["table_name": "ORDERS", "schema_name": "PUBLIC", "column_name": "NOTE", "data_type": #"{"type":"TEXT","length":100,"byteLength":400,"nullable":true}"#,
                 "null?": "true", "database_name": "SHOP"],
                ["table_name": "V", "schema_name": "PUBLIC", "column_name": "AT", "data_type": #"{"type":"TIMESTAMP_NTZ","precision":0,"scale":9,"nullable":true}"#,
                 "null?": "true", "database_name": "SHOP"],
            ]),
            "SHOW FUNCTIONS IN SCHEMA SHOP.PUBLIC": SnowflakeCanned.show(SnowflakeCanned.routineColumns, [
                ["name": "ABS", "is_builtin": "Y", "arguments": "ABS(NUMBER) RETURN NUMBER"],
                ["name": "ADD_TAX", "is_builtin": "N", "arguments": "ADD_TAX(NUMBER, FLOAT) RETURN FLOAT", "description": "user-defined function",
                 "catalog_name": "SHOP", "schema_name": "PUBLIC", "language": "SQL"],
                ["name": "ADD_TAX", "is_builtin": "N", "arguments": "ADD_TAX(NUMBER) RETURN NUMBER", "description": "Tax at the default rate",
                 "catalog_name": "SHOP", "schema_name": "PUBLIC", "language": "SQL"],
                ["name": "SPLIT_ROWS", "is_builtin": "N", "is_table_function": "Y", "arguments": "SPLIT_ROWS(VARCHAR [, VARCHAR]) RETURN TABLE (PART VARCHAR)",
                 "catalog_name": "SHOP", "schema_name": "PUBLIC", "language": "PYTHON"],
            ]),
            "SHOW PROCEDURES IN SCHEMA SHOP.PUBLIC": SnowflakeCanned.show(SnowflakeCanned.routineColumns, [
                ["name": "CLEAN_UP", "is_builtin": "N", "arguments": "CLEAN_UP(VARCHAR, DEFAULT NUMBER) RETURN VARCHAR", "description": "user-defined procedure",
                 "catalog_name": "SHOP", "schema_name": "PUBLIC"],
            ]),
        ])
        let columns = try await reader.columnsByObject(in: "PUBLIC", database: "SHOP", session: session)
        let orders = try #require(columns[RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "ORDERS")])
        #expect(orders.map(\.type.name) == ["NUMBER(38,0)", "VARCHAR(100)"] && orders.map(\.position) == [1, 2])
        #expect(orders[0].identity == .byDefault && !orders[0].isNullable && orders[1].isNullable && orders[0].type.category == .integer)
        #expect(columns[RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "V")]?.first?.type.name == "TIMESTAMP_NTZ(9)")

        let routines = try await reader.routines(in: "PUBLIC", database: "SHOP", session: session)
        #expect(routines.map(\.signature) == ["ADD_TAX(NUMBER)", "ADD_TAX(NUMBER, FLOAT)", "CLEAN_UP(VARCHAR, NUMBER)", "SPLIT_ROWS(VARCHAR, VARCHAR)"])
        #expect(routines.map(\.kind) == [.function, .function, .procedure, .tableFunction])
        #expect(routines.map(\.result) == ["NUMBER", "FLOAT", "VARCHAR", "TABLE (PART VARCHAR)"])
        #expect(routines.map(\.comment) == ["Tax at the default rate", nil, nil, nil] && Set(routines.map(\.id)).count == 4)
        #expect(SnowflakeDDL.routineName(routines[2]) == "SHOP.PUBLIC.CLEAN_UP(VARCHAR, NUMBER)")
    }

    @Test("SHOW pages past 10,000 rows from the last name, keeping a repeated row once")
    func paging() async throws {
        let first = (1...10_000).map { ["name": String(format: "S%05d", $0)] }
        let session = SnowflakeCanned.session([
            "SHOW SCHEMAS IN DATABASE BIG LIMIT 10000": SnowflakeCanned.show(["name", "owner"], first),
            "SHOW SCHEMAS IN DATABASE BIG LIMIT 10000 FROM 'S10000'": SnowflakeCanned.show(["name", "owner"], [
                ["name": "S10000"], ["name": "S10001"], ["name": "S10002"],
            ]),
        ])
        let schemas = try await reader.schemas(in: "BIG", session: session)
        #expect(schemas.count == 10_002 && schemas.last?.name == "S10002" && session.sentSQL.count == 2)
        #expect(SnowflakeShowCommands.like("MY_T\\X") == #"LIKE 'MY_T_X'"# && SnowflakeShowCommands.likeContaining("ord*it's") == "LIKE '%ord%it''s%'")
    }

    @Test("Definitions from GET_DDL with whole names, a dynamic table's under its own word; CREATE that never replaces")
    func definitions() async throws {
        let session = SnowflakeCanned.session([
            "SELECT GET_DDL('TABLE', 'SHOP.PUBLIC.ORDERS', TRUE)": Scripted.resultSet(["DDL"], [["create or replace TABLE SHOP.PUBLIC.ORDERS (\n\tID NUMBER(38,0)\n);"]]),
            "SHOW OBJECTS LIKE 'DT' IN SCHEMA SHOP.PUBLIC": SnowflakeCanned.show(SnowflakeCanned.objectColumns, [SnowflakeCanned.table("DT", ["is_dynamic": "Y"])]),
            "SHOW TABLES LIKE 'DT' IN SCHEMA SHOP.PUBLIC": SnowflakeCanned.show(SnowflakeCanned.tableColumns, [SnowflakeCanned.table("DT")]),
            "SELECT GET_DDL('DYNAMIC_TABLE', 'SHOP.PUBLIC.DT', TRUE)": Scripted.resultSet(["DDL"], [[
                "create or replace dynamic table SHOP.PUBLIC.DT(\n\tID\n) target_lag = '1 minute' warehouse = WH as select ID from ORDERS",
            ]]),
            "SELECT GET_DDL('FUNCTION', 'SHOP.PUBLIC.ADD_TAX(NUMBER, FLOAT)', TRUE)": Scripted.resultSet(["DDL"], [["CREATE OR REPLACE FUNCTION SHOP.PUBLIC.ADD_TAX(…)"]]),
            "SHOW SCHEMAS LIKE 'SALES' IN DATABASE SHOP": SnowflakeCanned.show(["name", "options", "retention_time", "comment"], [
                ["name": "SALES", "options": "TRANSIENT, MANAGED ACCESS", "retention_time": "0", "comment": "Team's"],
            ]),
            "SHOW DATABASES LIKE 'SAMPLE'": SnowflakeCanned.show(["name", "kind", "origin"], [["name": "SAMPLE", "kind": "IMPORTED DATABASE", "origin": "SFC.SAMPLES"]]),
        ])
        let orders = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "ORDERS")
        #expect(try await reader.definition(of: .object(orders, .table), session: session) == "create or replace TABLE SHOP.PUBLIC.ORDERS (\n\tID NUMBER(38,0)\n);\n")
        let dynamic = try await reader.definition(of: .object(RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "DT"), .table), session: session)
        #expect(dynamic.hasPrefix("create or replace dynamic table SHOP.PUBLIC.DT(") && dynamic.hasSuffix("from ORDERS;\n"))
        let routine = RelationalRoutine(database: "SHOP", schema: "PUBLIC", name: "ADD_TAX", kind: .function, arguments: "NUMBER, FLOAT")
        #expect(try await reader.definition(of: .routine(routine), session: session) == "CREATE OR REPLACE FUNCTION SHOP.PUBLIC.ADD_TAX(…);\n")
        #expect(try await reader.definition(of: .schema(database: "SHOP", name: "SALES"), session: session)
            == "CREATE TRANSIENT SCHEMA SHOP.SALES WITH MANAGED ACCESS DATA_RETENTION_TIME_IN_DAYS = 0 COMMENT = 'Team''s';\n")
        let shared = try await reader.definition(of: .other(kind: "database", database: "SAMPLE", schema: nil, name: "SAMPLE", parent: nil), session: session)
        // SAMPLE is a reserved word, so it's quoted.
        #expect(shared == "CREATE DATABASE \"SAMPLE\" FROM SHARE SFC.SAMPLES;\n")

        #expect(SnowflakeDefinitions.creating("create or replace TABLE SHOP.PUBLIC.T (\n\tID NUMBER\n);\n", ifNotExists: false) == "create TABLE SHOP.PUBLIC.T (\n\tID NUMBER\n);\n")
        #expect(SnowflakeDefinitions.creating("create or replace secure materialized view X as select 1;", ifNotExists: true)
            == "create secure materialized view IF NOT EXISTS X as select 1;")
        #expect(SnowflakeDefinitions.creating("-- note\nCREATE STAGE S.P.X URL = 'x';", ifNotExists: true) == "-- note\nCREATE STAGE IF NOT EXISTS S.P.X URL = 'x';")
        #expect(SnowflakeDefinitions.creating("CREATE TABLE IF NOT EXISTS T (A INT);", ifNotExists: true) == "CREATE TABLE IF NOT EXISTS T (A INT);")
    }
}
