import Foundation
import Testing
@testable import PuggleDBKit

/// The explorer's tree from canned SHOW and DESCRIBE replies: its folders, ids, badges and targets, and search.
@Suite("Snowflake explorer")
struct SnowflakeExplorerTests {
    let tree = SnowflakeExplorerTree()

    static let databaseColumns = ["created_on", "name", "is_default", "is_current", "origin", "owner", "comment", "options", "retention_time", "kind"]
    static let databases = SnowflakeCanned.show(databaseColumns, [
        ["name": "SAMPLE", "kind": "IMPORTED DATABASE", "origin": "SFC.SAMPLES"],
        ["name": "SHOP", "kind": "STANDARD", "is_current": "Y", "retention_time": "1"],
        ["name": "SNOWFLAKE", "kind": "APPLICATION", "origin": "SNOWFLAKE.ACCOUNT_USAGE"],
        ["name": "TMP", "kind": "STANDARD", "options": "TRANSIENT"],
    ])
    static let schemaColumns = ["created_on", "name", "is_default", "is_current", "database_name", "owner", "comment", "options", "retention_time"]

    static func child(_ nodes: [RelationalExplorerNode], _ title: String) throws -> RelationalExplorerNode {
        try #require(nodes.first { $0.title == title })
    }

    static func session(_ replies: [String: [RelationalEvent]] = [:]) -> ScriptedRelationalSession {
        SnowflakeCanned.session(replies.merging([
            "SHOW DATABASES LIMIT 10000": databases,
            "SHOW SCHEMAS IN DATABASE SHOP LIMIT 10000": SnowflakeCanned.show(schemaColumns, [
                ["name": "INFORMATION_SCHEMA", "database_name": "SHOP"], ["name": "PUBLIC", "database_name": "SHOP"],
                ["name": "SALES", "database_name": "SHOP", "options": "MANAGED ACCESS"],
            ]),
        ]) { own, _ in own })
    }

    /// The PUBLIC schema's node in SHOP, reached as the explorer reaches it.
    func publicSchema(_ session: ScriptedRelationalSession) async throws -> RelationalExplorerNode {
        let databases = try Self.child(try await tree.roots(session: session), "Databases")
        let shop = try Self.child(try await tree.children(of: databases, session: session), "SHOP")
        return try Self.child(try await tree.children(of: shop, session: session), "PUBLIC")
    }

    @Test("Databases, with SNOWFLAKE and shared and app databases in their own folder; schemas with INFORMATION_SCHEMA last")
    func databasesAndSchemas() async throws {
        let session = Self.session()
        let roots = try await tree.roots(session: session)
        #expect(roots.map(\.id) == ["databases", "warehouses", "roles", "users"] && roots.map(\.title) == ["Databases", "Warehouses", "Roles", "Users"])
        let databases = try await tree.children(of: roots[0], session: session)
        #expect(databases.map(\.id) == ["databases/database:SHOP", "databases/database:TMP", "databases/systemDatabases"])
        #expect(databases[0].badges.map(\.text) == ["Current"] && databases[1].badges.map(\.text) == ["Transient"])
        #expect(databases[0].target == .other(kind: "database", database: "SHOP", schema: nil, name: "SHOP", parent: nil) && databases[0].database == "SHOP")
        #expect(databases[2].title == "System and Shared Databases" && databases[2].isExpandable)
        let system = try await tree.children(of: databases[2], session: session)
        #expect(system.map(\.id) == ["databases/systemDatabases/database:SAMPLE", "databases/systemDatabases/database:SNOWFLAKE"])
        #expect(system[0].badges.map(\.text) == ["Shared"] && system[1].badges.map(\.text) == ["App"] && system.allSatisfy { $0.values["system"] == "true" })

        let schemas = try await tree.children(of: databases[0], session: session)
        #expect(schemas.map(\.title) == ["PUBLIC", "SALES", "INFORMATION_SCHEMA"])
        #expect(schemas[0].id == "databases/database:SHOP/schema:PUBLIC" && schemas[0].target == .schema(database: "SHOP", name: "PUBLIC"))
        #expect(schemas[1].badges.map(\.text) == ["Managed Access"] && schemas[2].badges.map(\.text) == ["System"])
        let folders = try await tree.children(of: schemas[0], session: session)
        #expect(folders.map(\.title) == ["Tables", "Views", "Stages", "File Formats", "Sequences", "Streams", "Tasks", "Pipes", "Functions", "Procedures", "Alerts"])
        #expect(folders[0].id == "databases/database:SHOP/schema:PUBLIC/tables" && folders.allSatisfy { $0.database == "SHOP" && $0.values["schema"] == "PUBLIC" })
        #expect(try await tree.children(of: schemas[2], session: session).map(\.title) == ["Views"])
        #expect(session.sentSQL.allSatisfy { $0.hasPrefix("SHOW ") })
    }

    @Test("Tables of every kind, badged; a table's Columns and Keys (and a hybrid table's Indexes); DROP of a dynamic table as one")
    func tables() async throws {
        let session = Self.session([
            "SHOW TABLES IN SCHEMA SHOP.PUBLIC LIMIT 10000": SnowflakeCanned.show(SnowflakeCanned.tableColumns, [
                SnowflakeCanned.table("DT"), SnowflakeCanned.table("EXT", ["is_external": "Y"]), SnowflakeCanned.table("HY", ["is_hybrid": "Y"]),
                SnowflakeCanned.table("ORDERS", ["rows": "3"]), SnowflakeCanned.table("STAGING", kind: "TRANSIENT", ["rows": "1"]),
            ]),
            "SHOW OBJECTS IN SCHEMA SHOP.PUBLIC LIMIT 10000": SnowflakeCanned.show(SnowflakeCanned.objectColumns, [
                SnowflakeCanned.table("DT", ["is_dynamic": "Y"]), SnowflakeCanned.table("ORDERS"),
            ]),
            "DESCRIBE TABLE SHOP.PUBLIC.ORDERS": SnowflakeCanned.show(SnowflakeCanned.describeColumns, [
                ["name": "ID", "type": "NUMBER(38,0)", "kind": "COLUMN", "null?": "N", "default": "IDENTITY START 1 INCREMENT 1 ORDER", "primary key": "Y"],
                ["name": "NOTE", "type": "VARCHAR(100)", "kind": "COLUMN", "null?": "Y", "comment": "Free text"],
            ]),
            "SHOW PRIMARY KEYS IN TABLE SHOP.PUBLIC.ORDERS": SnowflakeCanned.show(SnowflakeCanned.keyColumns, [
                ["column_name": "ID", "key_sequence": "1", "constraint_name": "PK_ORDERS"],
            ]),
            "SHOW IMPORTED KEYS IN TABLE SHOP.PUBLIC.ORDERS": SnowflakeCanned.show(SnowflakeCanned.foreignKeyColumns, [
                ["pk_database_name": "SHOP", "pk_schema_name": "PUBLIC", "pk_table_name": "CUSTOMERS", "pk_column_name": "ID", "fk_database_name": "SHOP",
                 "fk_schema_name": "PUBLIC", "fk_table_name": "ORDERS", "fk_column_name": "CUSTOMER_ID", "key_sequence": "1", "fk_name": "FK_CUSTOMER"],
            ]),
        ])
        let schema = try await publicSchema(session)
        let folder = try Self.child(try await tree.children(of: schema, session: session), "Tables")
        let tables = try await tree.children(of: folder, session: session)
        #expect(tables.map(\.title) == ["DT", "EXT", "HY", "ORDERS", "STAGING"])
        #expect(tables.map { $0.badges.map(\.text) } == [["Dynamic"], ["External"], ["Hybrid"], [], ["Transient"]])
        #expect(tables.map { $0.values["tableKind"] } == ["Dynamic", "External", "Hybrid", "Permanent", "Transient"])
        #expect(tables.map(\.detail) == [nil, nil, nil, "3 rows", "1 row"])
        let orders = tables[3]
        let ref = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "ORDERS")
        #expect(orders.id == "databases/database:SHOP/schema:PUBLIC/tables/table:ORDERS" && orders.object == ref && orders.target == .object(ref, .table))
        #expect(tables[1].target == .object(RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "EXT"), .externalTable))
        #expect(SnowflakeExplorerTree.ddlTarget(of: tables[0]) == .other(kind: "dynamic table", database: "SHOP", schema: "PUBLIC", name: "DT", parent: nil))
        #expect(SnowflakeExplorerTree.ddlTarget(of: orders) == .object(ref, .table))

        #expect(try await tree.children(of: tables[2], session: session).map(\.title) == ["Columns", "Keys", "Indexes"])
        let parts = try await tree.children(of: orders, session: session)
        #expect(parts.map(\.title) == ["Columns", "Keys"])
        let columns = try await tree.children(of: parts[0], session: session)
        #expect(columns.map(\.id) == ["databases/database:SHOP/schema:PUBLIC/tables/table:ORDERS/columns/column:ID",
                                      "databases/database:SHOP/schema:PUBLIC/tables/table:ORDERS/columns/column:NOTE"])
        #expect(columns[0].detail == "NUMBER(38,0), not null" && columns[0].badges.map(\.text) == ["Primary Key", "Identity"])
        #expect(columns[1].values["comment"] == "Free text"
            && columns[1].target == .other(kind: "column", database: "SHOP", schema: "PUBLIC", name: "NOTE", parent: ref))
        let keys = try await tree.children(of: parts[1], session: session)
        #expect(keys.map(\.kind) == ["primaryKey", "foreignKey"] && keys.map(\.title) == ["PK_ORDERS", "FK_CUSTOMER"])
        #expect(keys[1].values["definition"] == "FOREIGN KEY (CUSTOMER_ID) REFERENCES SHOP.PUBLIC.CUSTOMERS (ID)")
    }

    @Test("Views, stages, tasks and overloaded functions, each with its own id, badges and target")
    func schemaObjects() async throws {
        let session = Self.session([
            "SHOW VIEWS IN SCHEMA SHOP.PUBLIC LIMIT 10000": SnowflakeCanned.show(SnowflakeCanned.viewColumns, [
                SnowflakeCanned.table("MV", ["is_materialized": "true", "is_secure": "false"]), SnowflakeCanned.table("V", ["is_secure": "true"]),
            ]),
            "SHOW STAGES IN SCHEMA SHOP.PUBLIC": SnowflakeCanned.show(["created_on", "name", "database_name", "schema_name", "url", "type", "owner"], [
                ["name": "LANDING", "database_name": "SHOP", "schema_name": "PUBLIC", "type": "INTERNAL"],
                ["name": "SCRATCH", "database_name": "SHOP", "schema_name": "PUBLIC", "type": "INTERNAL TEMPORARY"],
            ]),
            "SHOW TASKS IN SCHEMA SHOP.PUBLIC LIMIT 10000": SnowflakeCanned.show(["created_on", "name", "database_name", "schema_name", "schedule", "state"], [
                ["name": "LOAD", "database_name": "SHOP", "schema_name": "PUBLIC", "schedule": "USING CRON 0 * * * * UTC", "state": "started"],
            ]),
            "SHOW FUNCTIONS IN SCHEMA SHOP.PUBLIC": SnowflakeCanned.show(SnowflakeCanned.routineColumns, [
                ["name": "ADD_TAX", "is_builtin": "N", "arguments": "ADD_TAX(NUMBER) RETURN NUMBER", "catalog_name": "SHOP", "schema_name": "PUBLIC"],
                ["name": "ADD_TAX", "is_builtin": "N", "arguments": "ADD_TAX(NUMBER, FLOAT) RETURN FLOAT", "catalog_name": "SHOP", "schema_name": "PUBLIC",
                 "is_secure": "Y"],
            ]),
        ])
        let folders = try await tree.children(of: try await publicSchema(session), session: session)
        let views = try await tree.children(of: try Self.child(folders, "Views"), session: session)
        #expect(views.map(\.title) == ["MV", "V"] && views.map { $0.badges.map(\.text) } == [["Materialized"], ["Secure"]])
        #expect(views[0].target == .object(RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "MV"), .materializedView))
        #expect(try await tree.children(of: views[1], session: session).map(\.title) == ["Columns"])

        let stages = try await tree.children(of: try Self.child(folders, "Stages"), session: session)
        #expect(stages.map { $0.badges.map(\.text) } == [["Internal"], ["Internal", "Temporary"]])
        #expect(stages[0].target == .other(kind: "stage", database: "SHOP", schema: "PUBLIC", name: "LANDING", parent: nil) && !stages[0].isExpandable)

        let tasks = try await tree.children(of: try Self.child(folders, "Tasks"), session: session)
        #expect(tasks.first?.badges.map(\.text) == ["Started"] && tasks.first?.detail == "USING CRON 0 * * * * UTC")

        let functions = try await tree.children(of: try Self.child(folders, "Functions"), session: session)
        #expect(functions.map(\.id) == ["databases/database:SHOP/schema:PUBLIC/functions/function:ADD_TAX(NUMBER)",
                                        "databases/database:SHOP/schema:PUBLIC/functions/function:ADD_TAX(NUMBER, FLOAT)"])
        #expect(functions.map(\.detail) == ["NUMBER", "FLOAT"] && functions[1].badges.map(\.text) == ["Secure"])
        guard case .routine(let routine)? = functions[1].target else {
            Issue.record("A function's target is its routine")
            return
        }
        #expect(routine.name == "ADD_TAX" && routine.arguments == "NUMBER, FLOAT" && routine.kind == .function)
    }

    @Test("The account's warehouses, roles and users")
    func accountObjects() async throws {
        let session = Self.session([
            "SHOW WAREHOUSES": SnowflakeCanned.show(["name", "state", "type", "size", "is_current", "owner"], [
                ["name": "WH", "state": "SUSPENDED", "type": "STANDARD", "size": "X-Small", "is_current": "Y"],
            ]),
            "SHOW ROLES": SnowflakeCanned.show(["created_on", "name", "is_default", "is_current", "comment"], [
                ["name": "SYSADMIN", "is_current": "Y", "is_default": "Y", "comment": "System administrator"],
            ]),
            "SHOW USERS LIMIT 10000": SnowflakeCanned.show(["name", "login_name", "display_name", "disabled", "type", "snowflake_lock"], [
                ["name": "ANN", "display_name": "Ann", "disabled": "true"], ["name": "LOADER", "display_name": "LOADER", "disabled": "false", "type": "SERVICE"],
            ]),
        ])
        let roots = try await tree.roots(session: session)
        let warehouses = try await tree.children(of: roots[1], session: session)
        #expect(warehouses.map(\.id) == ["warehouses/warehouse:WH"] && warehouses[0].badges.map(\.text) == ["Suspended", "Current"])
        #expect(warehouses[0].detail == "X-Small" && warehouses[0].database == nil
            && warehouses[0].target == .other(kind: "warehouse", database: nil, schema: nil, name: "WH", parent: nil))
        let roles = try await tree.children(of: roots[2], session: session)
        #expect(roles.first?.badges.map(\.text) == ["Current", "Default"] && roles.first?.detail == "System administrator")
        let users = try await tree.children(of: roots[3], session: session)
        #expect(users.map(\.detail) == ["Ann", nil] && users.map(\.isDimmed) == [true, false])
        #expect(users.map { $0.badges.map(\.text) } == [["Disabled"], ["Service"]])
    }

    @Test("Search across the account with the ids the tree gives, each id's ancestors, and names made safe for an id")
    func search() async throws {
        let session = Self.session([
            "SHOW DATABASES LIKE '%ord%'": SnowflakeCanned.show(Self.databaseColumns, []),
            "SHOW SCHEMAS LIKE '%ord%' IN ACCOUNT LIMIT 10000": SnowflakeCanned.show(Self.schemaColumns, [
                ["name": "RECORDS", "database_name": "TMP"],
            ]),
            "SHOW OBJECTS LIKE '%ord%' IN ACCOUNT LIMIT 10000": SnowflakeCanned.show(SnowflakeCanned.objectColumns, [
                SnowflakeCanned.table("ORDERS"), SnowflakeCanned.table("ORDERS_V", kind: "VIEW"),
                ["name": "ORDERS", "database_name": "SAMPLE", "schema_name": "TPCH", "kind": "TABLE"],
            ]),
            "SHOW WAREHOUSES LIKE '%ord%'": SnowflakeCanned.show(["name", "state"], []),
        ])
        let found = try await tree.search(" ord ", session: session, limit: 10)
        #expect(found.map(\.id) == [
            "databases/database:TMP/schema:RECORDS", "databases/database:SHOP/schema:PUBLIC/tables/table:ORDERS",
            "databases/database:SHOP/schema:PUBLIC/views/view:ORDERS_V", "databases/systemDatabases/database:SAMPLE/schema:TPCH/tables/table:ORDERS",
        ])
        #expect(found[1].target == .object(RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "ORDERS"), .table))
        #expect(try await tree.search("ord", session: session, limit: 2).count == 2)
        #expect(try await tree.search("  ", session: session, limit: 10).isEmpty)
        #expect(SnowflakeExplorerTree.ancestorIDs(of: found[1].id) == ["databases", "databases/database:SHOP", "databases/database:SHOP/schema:PUBLIC",
                                                                      "databases/database:SHOP/schema:PUBLIC/tables"])
        #expect(SnowflakeExplorerTree.escape("a/b.c:d%\u{E9}") == "a%2Fb%2Ec%3Ad%25%C3%A9")
    }
}
