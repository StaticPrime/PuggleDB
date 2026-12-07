import Foundation
import Testing
@testable import PuggleDBKit

/// Script As, Generate Scripts and dependencies from canned SHOW, DESCRIBE and GET_DDL replies.
@Suite("Snowflake scripting")
struct SnowflakeScriptingTests {
    let dialect = SnowflakeDialect()
    static let orders = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "ORDERS")
    static let customers = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "CUSTOMERS")

    static func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: name) }

    static func other(_ kind: String, _ name: String) -> RelationalDefinitionTarget {
        .other(kind: kind, database: "SHOP", schema: "PUBLIC", name: name, parent: nil)
    }

    static func ddl(_ text: String) -> [RelationalEvent] { Scripted.resultSet(["DDL"], [[text]]) }

    /// SHOW TABLES, OBJECTS and VIEWS of SHOP.PUBLIC: two tables, two views.
    static let listing: [String: [RelationalEvent]] = [
        "SHOW TABLES IN SCHEMA SHOP.PUBLIC LIMIT 10000": SnowflakeCanned.show(SnowflakeCanned.tableColumns, [
            SnowflakeCanned.table("ORDERS"), SnowflakeCanned.table("CUSTOMERS"), SnowflakeCanned.table("LINES"),
        ]),
        "SHOW OBJECTS IN SCHEMA SHOP.PUBLIC LIMIT 10000": SnowflakeCanned.show(SnowflakeCanned.objectColumns, [
            SnowflakeCanned.table("ORDERS"), SnowflakeCanned.table("CUSTOMERS"), SnowflakeCanned.table("LINES"),
            SnowflakeCanned.table("V1", kind: "VIEW"), SnowflakeCanned.table("V2", kind: "VIEW"),
        ]),
        "SHOW VIEWS IN SCHEMA SHOP.PUBLIC LIMIT 10000": SnowflakeCanned.show(SnowflakeCanned.viewColumns, [
            SnowflakeCanned.table("V1", ["text": "create view V1 as select * from ORDERS join SHOP.PUBLIC.CUSTOMERS using (CUSTOMER_ID)"]),
            SnowflakeCanned.table("V2", ["text": "create view V2 as select * from V1"]),
        ]),
    ]

    static let describeOrders = SnowflakeCanned.show(SnowflakeCanned.describeColumns, [
        ["name": "ID", "type": "NUMBER(38,0)", "kind": "COLUMN", "null?": "N", "default": "SHOP.PUBLIC.SEQ.NEXTVAL", "primary key": "Y"],
        ["name": "CUSTOMER_ID", "type": "NUMBER(38,0)", "kind": "COLUMN", "null?": "Y"],
    ])

    @Test("Script As offers what each kind of object takes")
    func kinds() {
        #expect(dialect.scriptKinds(for: .object(Self.orders, .table)) == [.create, .drop, .dropAndCreate, .select, .insert, .update, .delete])
        #expect(dialect.scriptKinds(for: .object(Self.ref("V"), .materializedView)) == [.create, .drop, .dropAndCreate, .select])
        #expect(dialect.scriptKinds(for: .object(Self.ref("SEQ"), .sequence)) == [.create, .drop, .dropAndCreate])
        #expect(dialect.scriptKinds(for: .object(RelationalObjectRef(database: "SHOP", schema: "INFORMATION_SCHEMA", name: "TABLES"), .view)) == [.select])
        #expect(dialect.scriptKinds(for: .routine(RelationalRoutine(database: "SHOP", schema: "PUBLIC", name: "P", kind: .procedure))).contains(.execute))
        #expect(dialect.scriptKinds(for: .routine(RelationalRoutine(database: "SHOP", schema: "PUBLIC", name: "F", kind: .function))).contains(.select))
        #expect(dialect.scriptKinds(for: .schema(database: "SHOP", name: "INFORMATION_SCHEMA")).isEmpty)
        #expect(dialect.scriptKinds(for: Self.other("file format", "CSV")) == [.create, .drop, .dropAndCreate])
        #expect(dialect.scriptKinds(for: .other(kind: "column", database: "SHOP", schema: "PUBLIC", name: "ID", parent: Self.orders)).isEmpty)
    }

    @Test("Script As: CREATE that never replaces, DROP in the object's own words, templates without identity or virtual columns, CALL")
    func scriptAs() async throws {
        let session = SnowflakeCanned.session([
            "SELECT GET_DDL('TABLE', 'SHOP.PUBLIC.ORDERS', TRUE)": Self.ddl("create or replace TABLE SHOP.PUBLIC.ORDERS (\n\tID NUMBER(38,0)\n);"),
            "SHOW OBJECTS LIKE 'ORDERS' IN SCHEMA SHOP.PUBLIC": SnowflakeCanned.show(SnowflakeCanned.objectColumns, [SnowflakeCanned.table("ORDERS")]),
            "SHOW TABLES LIKE 'ORDERS' IN SCHEMA SHOP.PUBLIC": SnowflakeCanned.show(SnowflakeCanned.tableColumns, [SnowflakeCanned.table("ORDERS")]),
            "SHOW OBJECTS LIKE 'DT' IN SCHEMA SHOP.PUBLIC": SnowflakeCanned.show(SnowflakeCanned.objectColumns, [SnowflakeCanned.table("DT", ["is_dynamic": "Y"])]),
            "SHOW TABLES LIKE 'DT' IN SCHEMA SHOP.PUBLIC": SnowflakeCanned.show(SnowflakeCanned.tableColumns, [SnowflakeCanned.table("DT")]),
            "DESCRIBE TABLE SHOP.PUBLIC.ORDERS": SnowflakeCanned.show(SnowflakeCanned.describeColumns, [
                ["name": "ID", "type": "NUMBER(38,0)", "kind": "COLUMN", "null?": "N", "default": "IDENTITY START 1 INCREMENT 1 ORDER"],
                ["name": "TOTAL", "type": "NUMBER(10,2)", "kind": "COLUMN", "null?": "Y"],
                ["name": "NOTE", "type": "VARCHAR(100)", "kind": "COLUMN", "null?": "Y"],
                ["name": "DOUBLED", "type": "NUMBER(11,2)", "kind": "VIRTUAL", "null?": "Y", "expression": "TOTAL * 2"],
            ]),
        ])
        let orders = RelationalDefinitionTarget.object(Self.orders, .table)
        let checked = RelationalScriptOptions(includeUse: true, checkExistence: true)
        #expect(try await dialect.script(.create, for: orders, options: checked, session: session)
            == "USE DATABASE SHOP;\n\ncreate TABLE IF NOT EXISTS SHOP.PUBLIC.ORDERS (\n\tID NUMBER(38,0)\n);\n")
        #expect(try await dialect.script(.dropAndCreate, for: orders, options: RelationalScriptOptions(), session: session)
            == "DROP TABLE IF EXISTS SHOP.PUBLIC.ORDERS;\n\ncreate TABLE SHOP.PUBLIC.ORDERS (\n\tID NUMBER(38,0)\n);\n")
        #expect(try await dialect.script(.drop, for: .object(Self.ref("DT"), .table), options: checked, session: session)
            == "USE DATABASE SHOP;\n\nDROP DYNAMIC TABLE IF EXISTS SHOP.PUBLIC.DT;\n")
        #expect(try await dialect.script(.drop, for: .other(kind: "warehouse", database: nil, schema: nil, name: "WH", parent: nil), options: checked, session: session)
            == "DROP WAREHOUSE IF EXISTS WH;\n")
        #expect(try await dialect.script(.drop, for: Self.other("file format", "CSV"), options: RelationalScriptOptions(), session: session)
            == "DROP FILE FORMAT SHOP.PUBLIC.CSV;\n")

        let plain = RelationalScriptOptions()
        #expect(try await dialect.script(.select, for: orders, options: plain, session: session) == "SELECT\n  ID,\n  TOTAL,\n  NOTE,\n  DOUBLED\nFROM SHOP.PUBLIC.ORDERS;\n")
        #expect(try await dialect.script(.insert, for: orders, options: plain, session: session)
            == "INSERT INTO SHOP.PUBLIC.ORDERS (\n  TOTAL,\n  NOTE\n)\nVALUES (\n  <TOTAL, NUMBER,>,\n  <NOTE, VARCHAR(100),>\n);\n")
        #expect(try await dialect.script(.update, for: orders, options: plain, session: session)
            == "UPDATE SHOP.PUBLIC.ORDERS\nSET\n  TOTAL = <TOTAL, NUMBER,>,\n  NOTE = <NOTE, VARCHAR(100),>\nWHERE <Search Conditions,,>;\n")
        #expect(try await dialect.script(.delete, for: orders, options: plain, session: session) == "DELETE FROM SHOP.PUBLIC.ORDERS\nWHERE <Search Conditions,,>;\n")

        let procedure = RelationalRoutine(database: "SHOP", schema: "PUBLIC", name: "CLEAN_UP", kind: .procedure, arguments: "VARCHAR, NUMBER")
        #expect(try await dialect.script(.execute, for: .routine(procedure), options: plain, session: session)
            == "CALL SHOP.PUBLIC.CLEAN_UP(<argument, VARCHAR,>, <argument 2, NUMBER,>);\n")
        let tableFunction = RelationalRoutine(database: "SHOP", schema: "PUBLIC", name: "SPLIT_ROWS", kind: .tableFunction, arguments: "VARCHAR")
        #expect(try await dialect.script(.select, for: .routine(tableFunction), options: plain, session: session)
            == "SELECT *\nFROM TABLE(SHOP.PUBLIC.SPLIT_ROWS(<argument, VARCHAR,>));\n")
        await #expect(throws: SnowflakeCatalogError.self) {
            _ = try await dialect.script(.insert, for: .object(Self.ref("V1"), .view), options: plain, session: session)
        }
    }

    @Test("Generate Scripts in dependency order: sequences, a foreign key's table first, the rows, views after what they read, streams")
    func generateScripts() async throws {
        var replies = Self.listing
        replies.merge([
            "SELECT GET_DDL('SEQUENCE', 'SHOP.PUBLIC.SEQ', TRUE)": Self.ddl("create or replace sequence SHOP.PUBLIC.SEQ start with 1 increment by 1 order;"),
            "SELECT GET_DDL('TABLE', 'SHOP.PUBLIC.ORDERS', TRUE)": Self.ddl(
                "create or replace TABLE SHOP.PUBLIC.ORDERS (\n\tID NUMBER(38,0) DEFAULT SHOP.PUBLIC.SEQ.NEXTVAL,\n\tCUSTOMER_ID NUMBER(38,0),\n"
                    + "\tforeign key (CUSTOMER_ID) references SHOP.PUBLIC.CUSTOMERS(ID)\n);"),
            "SELECT GET_DDL('TABLE', 'SHOP.PUBLIC.CUSTOMERS', TRUE)": Self.ddl("create or replace TABLE SHOP.PUBLIC.CUSTOMERS (\n\tID NUMBER(38,0) NOT NULL,\n\tprimary key (ID)\n);"),
            "SELECT GET_DDL('VIEW', 'SHOP.PUBLIC.V1', TRUE)": Self.ddl("create or replace view SHOP.PUBLIC.V1 as select * from SHOP.PUBLIC.ORDERS;"),
            "SELECT GET_DDL('VIEW', 'SHOP.PUBLIC.V2', TRUE)": Self.ddl("create or replace view SHOP.PUBLIC.V2 as select * from V1;"),
            "SELECT GET_DDL('DYNAMIC_TABLE', 'SHOP.PUBLIC.DT', TRUE)": Self.ddl(
                "create or replace dynamic table SHOP.PUBLIC.DT(\n\tID\n) target_lag = '1 minute' warehouse = WH as select ID from V2;"),
            "SELECT GET_DDL('STREAM', 'SHOP.PUBLIC.S', TRUE)": Self.ddl("create or replace stream SHOP.PUBLIC.S on table ORDERS;"),
            "DESCRIBE TABLE SHOP.PUBLIC.CUSTOMERS": SnowflakeCanned.show(SnowflakeCanned.describeColumns, [
                ["name": "ID", "type": "NUMBER(38,0)", "kind": "COLUMN", "null?": "N", "primary key": "Y"],
            ]),
            "DESCRIBE TABLE SHOP.PUBLIC.ORDERS": Self.describeOrders,
            "SELECT ID FROM SHOP.PUBLIC.CUSTOMERS": Scripted.resultSet(["ID"], [["1"], ["2"]]),
            "SELECT ID, CUSTOMER_ID FROM SHOP.PUBLIC.ORDERS": Scripted.resultSet(["ID", "CUSTOMER_ID"], [["10", "1"]]),
        ]) { _, new in new }
        let session = SnowflakeCanned.session(replies)
        let targets: [RelationalDefinitionTarget] = [
            .object(Self.ref("V2"), .view), Self.other("stream", "S"), .object(Self.ref("V1"), .view), .object(Self.orders, .table),
            Self.other("dynamic table", "DT"), .object(Self.customers, .table), .object(Self.ref("SEQ"), .sequence),
        ]
        let options = RelationalScriptOptions(includeUse: true, data: .schemaAndData)
        let script = try await dialect.scriptObjects(targets, options: options, session: session, progress: { _ in })
        let markers = [
            "USE DATABASE SHOP;\n\n", "create sequence SHOP.PUBLIC.SEQ", "create TABLE SHOP.PUBLIC.CUSTOMERS", "create TABLE SHOP.PUBLIC.ORDERS",
            "INSERT INTO SHOP.PUBLIC.CUSTOMERS (ID) VALUES\n  (1),\n  (2);\n", "INSERT INTO SHOP.PUBLIC.ORDERS (ID, CUSTOMER_ID) VALUES\n  (10, 1);\n",
            "create view SHOP.PUBLIC.V1", "create view SHOP.PUBLIC.V2", "create dynamic table SHOP.PUBLIC.DT", "create stream SHOP.PUBLIC.S",
        ]
        let places = markers.map { script.range(of: $0)?.lowerBound }
        #expect(places.allSatisfy { $0 != nil }, "\(script)")
        #expect(places.compactMap { $0 } == places.compactMap { $0 }.sorted(), "\(script)")
        #expect(script.hasPrefix("USE DATABASE SHOP;") && !script.lowercased().contains("or replace"))

        let rowsOnly = try await dialect.scriptObjects(targets, options: RelationalScriptOptions(data: .dataOnly), session: session, progress: { _ in })
        #expect(rowsOnly == "INSERT INTO SHOP.PUBLIC.CUSTOMERS (ID) VALUES\n  (1),\n  (2);\n\nINSERT INTO SHOP.PUBLIC.ORDERS (ID, CUSTOMER_ID) VALUES\n  (10, 1);\n\n")
    }

    @Test("Dependencies: a view's tables, a table's parent and sequence, what uses a table in its database, a task's predecessors and followers")
    func dependencies() async throws {
        let stream = ["name": "S", "database_name": "SHOP", "schema_name": "PUBLIC", "table_name": "SHOP.PUBLIC.ORDERS", "source_type": "Table"]
        let streamColumns = ["created_on", "name", "database_name", "schema_name", "table_name", "source_type", "mode", "stale"]
        let taskColumns = ["created_on", "name", "database_name", "schema_name", "definition", "predecessors", "state", "schedule"]
        let load = ["name": "LOAD", "database_name": "SHOP", "schema_name": "PUBLIC", "definition": "insert into ORDERS (ID) select 1",
                    "predecessors": #"["SHOP.PUBLIC.FIRST"]"#]
        let afterLoad = ["name": "AFTER_LOAD", "database_name": "SHOP", "schema_name": "PUBLIC", "definition": "select 1", "predecessors": #"["SHOP.PUBLIC.LOAD"]"#]
        var replies = Self.listing
        replies.merge([
            "SHOW VIEWS LIKE 'V1' IN SCHEMA SHOP.PUBLIC": Self.listing["SHOW VIEWS IN SCHEMA SHOP.PUBLIC LIMIT 10000"]!,
            "SHOW VIEWS IN DATABASE SHOP": Self.listing["SHOW VIEWS IN SCHEMA SHOP.PUBLIC LIMIT 10000"]!,
            "SHOW IMPORTED KEYS IN TABLE SHOP.PUBLIC.ORDERS": SnowflakeCanned.show(SnowflakeCanned.foreignKeyColumns, [
                ["pk_database_name": "SHOP", "pk_schema_name": "PUBLIC", "pk_table_name": "CUSTOMERS", "pk_column_name": "ID", "fk_database_name": "SHOP",
                 "fk_schema_name": "PUBLIC", "fk_table_name": "ORDERS", "fk_column_name": "CUSTOMER_ID", "key_sequence": "1", "fk_name": "FK_CUSTOMER"],
            ]),
            "SHOW EXPORTED KEYS IN TABLE SHOP.PUBLIC.ORDERS": SnowflakeCanned.show(SnowflakeCanned.foreignKeyColumns, [
                ["pk_database_name": "SHOP", "pk_schema_name": "PUBLIC", "pk_table_name": "ORDERS", "pk_column_name": "ID", "fk_database_name": "SHOP",
                 "fk_schema_name": "PUBLIC", "fk_table_name": "LINES", "fk_column_name": "ORDER_ID", "key_sequence": "1", "fk_name": "FK_ORDER"],
            ]),
            "DESCRIBE TABLE SHOP.PUBLIC.ORDERS": Self.describeOrders,
            "SHOW STREAMS IN DATABASE SHOP": SnowflakeCanned.show(streamColumns, [stream]),
            "SHOW STREAMS LIKE 'S' IN SCHEMA SHOP.PUBLIC": SnowflakeCanned.show(streamColumns, [stream]),
            "SHOW TASKS IN DATABASE SHOP": SnowflakeCanned.show(taskColumns, [load, afterLoad]),
            "SHOW TASKS LIKE 'LOAD' IN SCHEMA SHOP.PUBLIC": SnowflakeCanned.show(taskColumns, [load]),
        ]) { _, new in new }
        let session = SnowflakeCanned.session(replies)

        let view = try await dialect.dependencies(of: .object(Self.ref("V1"), .view), session: session)
        #expect(view.uses == [.object(Self.orders, .table), .object(Self.customers, .table)])
        #expect(view.usedBy == [.object(Self.ref("V2"), .view)] && view.note == SnowflakeDependencies.note)

        let table = try await dialect.dependencies(of: .object(Self.orders, .table), session: session)
        #expect(table.uses == [.object(Self.customers, .table), .object(Self.ref("SEQ"), .sequence)])
        #expect(table.usedBy == [.object(Self.ref("V1"), .view), .object(Self.ref("LINES"), .table), Self.other("stream", "S"), Self.other("task", "LOAD")])

        let task = try await dialect.dependencies(of: Self.other("task", "LOAD"), session: session)
        #expect(task.uses == [Self.other("task", "FIRST"), .object(Self.orders, .table)] && task.usedBy == [Self.other("task", "AFTER_LOAD")])
        let streamUses = try await dialect.dependencies(of: Self.other("stream", "S"), session: session)
        #expect(streamUses.uses == [.object(Self.orders, .table)] && streamUses.usedBy.isEmpty)
        #expect(session.sentSQL.allSatisfy { $0.hasPrefix("SHOW ") || $0.hasPrefix("DESCRIBE ") })
    }
}
