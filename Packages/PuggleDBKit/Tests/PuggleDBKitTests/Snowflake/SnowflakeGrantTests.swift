import Foundation
import Testing
@testable import PuggleDBKit

/// Grants: SHOW GRANTS ON, TO and SHOW FUTURE GRANTS from canned replies; the objects grants are on, as SHOW names them;
/// the privileges each kind of object takes; GRANT, REVOKE, future grants and ownership transfers as SQL.
@Suite("Snowflake grants")
struct SnowflakeGrantTests {
    static let grantColumns = ["created_on", "privilege", "granted_on", "name", "granted_to", "grantee_name", "grant_option", "granted_by"]
    static let futureColumns = ["created_on", "privilege", "grant_on", "name", "grant_to", "grantee_name", "grant_option"]

    @Test("SHOW GRANTS ON a table: each privilege with its grantee and grant option; OWNERSHIP among them")
    func grantsOnObject() async throws {
        let orders = SnowflakeGrantObject.schemaObject(.table, RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "ORDERS"))
        let session = SnowflakeCanned.session([
            "SHOW GRANTS ON TABLE SHOP.PUBLIC.ORDERS": SnowflakeCanned.show(Self.grantColumns + ["granted_by_role_type"], [
                ["privilege": "OWNERSHIP", "granted_on": "TABLE", "name": "SHOP.PUBLIC.ORDERS", "granted_to": "ROLE", "grantee_name": "SYSADMIN",
                 "grant_option": "true", "granted_by": "SYSADMIN"],
                ["privilege": "SELECT", "granted_on": "TABLE", "name": "SHOP.PUBLIC.ORDERS", "granted_to": "ROLE", "grantee_name": "ANALYST",
                 "grant_option": "false", "granted_by": "SYSADMIN"],
                ["privilege": "INSERT", "granted_on": "TABLE", "name": "SHOP.PUBLIC.ORDERS", "granted_to": "DATABASE_ROLE", "grantee_name": "SHOP.WRITER",
                 "grant_option": "true", "granted_by": "SYSADMIN"],
            ]),
        ])
        let grants = try await SnowflakeGrantCatalog.grants(on: orders, session: session)
        #expect(grants.map(\.privilege) == ["OWNERSHIP", "SELECT", "INSERT"] && grants[0].isOwnership && !grants[1].isOwnership)
        #expect(grants[1].grantee == .role("ANALYST") && !grants[1].grantOption && grants[2].grantee == .databaseRole("SHOP", "WRITER") && grants[2].grantOption)
        #expect(grants[1].object == orders && grants[1].objectKindTitle == "Table" && grants[1].grantedRole == nil)
        #expect(session.sentSQL == ["SHOW GRANTS ON TABLE SHOP.PUBLIC.ORDERS"])
    }

    @Test("SHOW GRANTS TO ROLE: privileges on every kind of object, and the roles granted to it")
    func grantsToRole() async throws {
        let session = SnowflakeCanned.session([
            "SHOW GRANTS TO ROLE ANALYST": SnowflakeCanned.show(Self.grantColumns, [
                ["privilege": "USAGE", "granted_on": "WAREHOUSE", "name": "COMPUTE_WH", "granted_to": "ROLE", "grantee_name": "ANALYST"],
                ["privilege": "USAGE", "granted_on": "ROLE", "name": "READER", "granted_to": "ROLE", "grantee_name": "ANALYST"],
                ["privilege": "USAGE", "granted_on": "DATABASE_ROLE", "name": "SHOP.READER", "granted_to": "ROLE", "grantee_name": "ANALYST"],
                ["privilege": "SELECT", "granted_on": "MATERIALIZED_VIEW", "name": "SHOP.PUBLIC.\"Daily Totals\"", "granted_to": "ROLE", "grantee_name": "ANALYST"],
                ["privilege": "USAGE", "granted_on": "FUNCTION", "name": "SHOP.PUBLIC.\"ADD_ONE(N NUMBER):NUMBER(38,0)\"", "granted_to": "ROLE",
                 "grantee_name": "ANALYST"],
                ["privilege": "CREATE DATABASE", "granted_on": "ACCOUNT", "name": "PUGGLE_SHOP", "granted_to": "ROLE", "grantee_name": "ANALYST"],
                ["privilege": "MONITOR", "granted_on": "GALAXY", "name": "M31", "granted_to": "ROLE", "grantee_name": "ANALYST"],
            ]),
        ])
        let grants = try await SnowflakeGrantCatalog.grants(to: .role("ANALYST"), session: session)
        #expect(grants.count == 7)
        #expect(grants[0].object == .accountObject(.warehouse, "COMPUTE_WH") && grants[0].object?.onClause == "WAREHOUSE COMPUTE_WH")
        #expect(grants[1].grantedRole == .role("READER") && grants[2].grantedRole == .databaseRole("SHOP", "READER") && grants[0].grantedRole == nil)
        #expect(grants[3].object?.onClause == "MATERIALIZED VIEW SHOP.PUBLIC.\"Daily Totals\"" && grants[3].objectKindTitle == "Materialized view")
        #expect(grants[4].object?.onClause == "FUNCTION SHOP.PUBLIC.ADD_ONE(NUMBER)" && grants[4].object?.displayName == "SHOP.PUBLIC.ADD_ONE(NUMBER)")
        #expect(grants[5].object == .account && grants[5].object?.onClause == "ACCOUNT")
        #expect(grants[6].object == nil && grants[6].objectKindTitle == "Galaxy")
        #expect(SnowflakeGrantSQL.revokes(of: grants) == [
            "REVOKE USAGE ON WAREHOUSE COMPUTE_WH FROM ROLE ANALYST",
            "REVOKE ROLE READER FROM ROLE ANALYST",
            "REVOKE DATABASE ROLE SHOP.READER FROM ROLE ANALYST",
            "REVOKE SELECT ON MATERIALIZED VIEW SHOP.PUBLIC.\"Daily Totals\" FROM ROLE ANALYST",
            "REVOKE USAGE ON FUNCTION SHOP.PUBLIC.ADD_ONE(NUMBER) FROM ROLE ANALYST",
            "REVOKE CREATE DATABASE ON ACCOUNT FROM ROLE ANALYST",
        ])
    }

    @Test("SHOW FUTURE GRANTS IN SCHEMA and IN DATABASE: each with the kind it reaches and where; revoked a kind, scope and grantee at a time")
    func futureGrants() async throws {
        let session = SnowflakeCanned.session([
            "SHOW FUTURE GRANTS IN SCHEMA SHOP.PUBLIC": SnowflakeCanned.show(Self.futureColumns, [
                ["privilege": "SELECT", "grant_on": "TABLE", "name": "SHOP.PUBLIC.<TABLE>", "grant_to": "ROLE", "grantee_name": "ANALYST", "grant_option": "false"],
                ["privilege": "INSERT", "grant_on": "TABLE", "name": "SHOP.PUBLIC.<TABLE>", "grant_to": "ROLE", "grantee_name": "ANALYST", "grant_option": "false"],
                ["privilege": "SELECT", "grant_on": "VIEW", "name": "SHOP.PUBLIC.<VIEW>", "grant_to": "DATABASE_ROLE", "grantee_name": "SHOP.READER",
                 "grant_option": "true"],
            ]),
            "SHOW FUTURE GRANTS IN DATABASE SHOP": SnowflakeCanned.show(Self.futureColumns, [
                ["privilege": "USAGE", "grant_on": "SCHEMA", "name": "SHOP.<SCHEMA>", "grant_to": "ROLE", "grantee_name": "ANALYST"],
                ["privilege": "SELECT", "grant_on": "TABLE", "name": "SHOP.<TABLE>", "grant_to": "ROLE", "grantee_name": "ANALYST"],
            ]),
        ])
        let inSchema = try await SnowflakeGrantCatalog.futureGrants(in: .schema(database: "SHOP", name: "PUBLIC"), session: session)
        #expect(inSchema.count == 3 && inSchema.allSatisfy { $0.scope == .schema(database: "SHOP", name: "PUBLIC") })
        #expect(inSchema[0].type == .table && inSchema[0].objectKindTitle == "Tables" && inSchema[2].grantee == .databaseRole("SHOP", "READER") && inSchema[2].grantOption)
        #expect(SnowflakeGrantSQL.revokesFuture(inSchema) == [
            "REVOKE SELECT, INSERT ON FUTURE TABLES IN SCHEMA SHOP.PUBLIC FROM ROLE ANALYST",
            "REVOKE SELECT ON FUTURE VIEWS IN SCHEMA SHOP.PUBLIC FROM DATABASE ROLE SHOP.READER",
        ])
        let inDatabase = try await SnowflakeGrantCatalog.futureGrants(in: .database("SHOP"), session: session)
        #expect(inDatabase.map(\.scope) == [.database("SHOP"), .database("SHOP")] && inDatabase[0].type == .schema)
        #expect(SnowflakeGrantSQL.revokesFuture(inDatabase) == [
            "REVOKE USAGE ON FUTURE SCHEMAS IN DATABASE SHOP FROM ROLE ANALYST",
            "REVOKE SELECT ON FUTURE TABLES IN DATABASE SHOP FROM ROLE ANALYST",
        ])
    }

    @Test("GRANT and REVOKE: privileges listed, ALL PRIVILEGES for none, WITH GRANT OPTION, GRANT OPTION FOR, CASCADE; OWNERSHIP never revoked")
    func grantAndRevoke() {
        let orders = SnowflakeGrantObject.schemaObject(.table, RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "Orders"))
        #expect(SnowflakeGrantSQL.grant(["SELECT", "INSERT"], on: orders, to: .role("ANALYST"))
            == "GRANT SELECT, INSERT ON TABLE SHOP.PUBLIC.\"Orders\" TO ROLE ANALYST")
        #expect(SnowflakeGrantSQL.grant([], on: .database("SHOP"), to: .databaseRole("SHOP", "WRITER"), withGrantOption: true)
            == "GRANT ALL PRIVILEGES ON DATABASE SHOP TO DATABASE ROLE SHOP.WRITER WITH GRANT OPTION")
        #expect(SnowflakeGrantSQL.grant(["CREATE DATABASE", "EXECUTE TASK"], on: .account, to: .role("LOADER"))
            == "GRANT CREATE DATABASE, EXECUTE TASK ON ACCOUNT TO ROLE LOADER")
        #expect(SnowflakeGrantSQL.revoke(["SELECT"], on: orders, from: .role("ANALYST"), grantOptionOnly: true, cascade: true)
            == "REVOKE GRANT OPTION FOR SELECT ON TABLE SHOP.PUBLIC.\"Orders\" FROM ROLE ANALYST CASCADE")
        let grants = [
            SnowflakeGrant(privilege: "OWNERSHIP", objectKind: "TABLE", objectName: "SHOP.PUBLIC.\"Orders\"", grantee: .role("SYSADMIN"), grantOption: true),
            SnowflakeGrant(privilege: "SELECT", objectKind: "TABLE", objectName: "SHOP.PUBLIC.\"Orders\"", grantee: .role("ANALYST"), grantOption: true),
            SnowflakeGrant(privilege: "UPDATE", objectKind: "TABLE", objectName: "SHOP.PUBLIC.\"Orders\"", grantee: .role("ANALYST")),
        ]
        #expect(SnowflakeGrantSQL.revokes(of: grants) == ["REVOKE SELECT, UPDATE ON TABLE SHOP.PUBLIC.\"Orders\" FROM ROLE ANALYST"])
        #expect(SnowflakeGrantSQL.revokes(of: grants, grantOptionOnly: true, cascade: true)
            == ["REVOKE GRANT OPTION FOR SELECT ON TABLE SHOP.PUBLIC.\"Orders\" FROM ROLE ANALYST CASCADE"])
    }

    @Test("Future grants and ownership transfers: GRANT … ON FUTURE … IN, and GRANT OWNERSHIP with COPY or REVOKE CURRENT GRANTS")
    func futureAndOwnership() {
        let scope = SnowflakeGrantScope.schema(database: "SHOP", name: "PUBLIC")
        #expect(SnowflakeGrantSQL.grantFuture(["SELECT"], on: .table, in: scope, to: .role("ANALYST"), withGrantOption: true)
            == "GRANT SELECT ON FUTURE TABLES IN SCHEMA SHOP.PUBLIC TO ROLE ANALYST WITH GRANT OPTION")
        #expect(SnowflakeGrantSQL.grantFuture(["USAGE"], on: .schema, in: .database("SHOP"), to: .databaseRole("SHOP", "READER"))
            == "GRANT USAGE ON FUTURE SCHEMAS IN DATABASE SHOP TO DATABASE ROLE SHOP.READER")
        let orders = SnowflakeGrantObject.schemaObject(.table, RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "ORDERS"))
        #expect(SnowflakeGrantSQL.transferOwnership(of: orders, to: .role("ANALYST"), currentGrants: .copy)
            == "GRANT OWNERSHIP ON TABLE SHOP.PUBLIC.ORDERS TO ROLE ANALYST COPY CURRENT GRANTS")
        #expect(SnowflakeGrantSQL.transferOwnership(of: .accountObject(.warehouse, "COMPUTE_WH"), to: .role("SYSADMIN"), currentGrants: .revoke)
            == "GRANT OWNERSHIP ON WAREHOUSE COMPUTE_WH TO ROLE SYSADMIN REVOKE CURRENT GRANTS")
        #expect(SnowflakeGrantSQL.transferOwnership(of: .accountObject(.role, "ANALYST"), to: .role("USERADMIN"), currentGrants: nil)
            == "GRANT OWNERSHIP ON ROLE ANALYST TO ROLE USERADMIN")
        #expect(SnowflakeGrantSQL.transferFutureOwnership(on: .view, in: scope, to: .role("ANALYST"))
            == "GRANT OWNERSHIP ON FUTURE VIEWS IN SCHEMA SHOP.PUBLIC TO ROLE ANALYST")
        #expect(SnowflakeGrantSQL.showFutureGrants(in: .database("Shop Data")) == "SHOW FUTURE GRANTS IN DATABASE \"Shop Data\"")
        #expect(SnowflakeGrantSQL.showGrants(on: .account) == "SHOW GRANTS ON ACCOUNT")
    }

    @Test("Each kind of object takes the privileges Snowflake documents for it; stages differ inside and out; kinds found by SHOW's words")
    func privileges() {
        #expect(SnowflakeGrantObjectType.table.privileges.starts(with: ["SELECT", "INSERT", "UPDATE", "DELETE", "TRUNCATE", "REFERENCES"]))
        #expect(SnowflakeGrantObjectType.view.privileges == ["SELECT", "REFERENCES"])
        #expect(SnowflakeGrantObjectType.warehouse.privileges.contains("OPERATE") && SnowflakeGrantObjectType.warehouse.privileges.contains("USAGE"))
        #expect(SnowflakeGrantObjectType.database.privileges.contains("CREATE SCHEMA") && SnowflakeGrantObjectType.schema.privileges.contains("CREATE TABLE"))
        #expect(SnowflakeGrantObjectType.stage.privileges == ["READ", "WRITE"] && SnowflakeGrantObjectType.externalStage.privileges.first == "USAGE")
        #expect(SnowflakeGrantObjectType.stage.futurePrivileges == ["USAGE", "READ", "WRITE"])
        #expect(SnowflakeGrantObjectType.account.privileges.contains("MANAGE GRANTS") && SnowflakeGrantObjectType.account.privileges.contains("CREATE USER"))
        #expect(SnowflakeGrantObjectType.all.allSatisfy { !$0.privileges.contains("OWNERSHIP") && !$0.privileges.contains("ALL") })
        #expect(SnowflakeGrantObjectType.role.privileges.isEmpty && !SnowflakeGrantObjectType.account.hasOwner && SnowflakeGrantObjectType.role.hasOwner)
        #expect(SnowflakeGrantObjectType.named("MATERIALIZED_VIEW") == .materializedView && SnowflakeGrantObjectType.named("table") == .table)
        #expect(SnowflakeGrantObjectType.named("STAGE") == .stage && SnowflakeGrantObjectType.named("DATABASE_ROLE") == .databaseRole)
        #expect(SnowflakeGrantObjectType.futureKinds.allSatisfy(\.takesFutureGrants) && !SnowflakeGrantObjectType.warehouse.takesFutureGrants)
        #expect(Set(SnowflakeGrantObjectType.all.map(\.id)).count == SnowflakeGrantObjectType.all.count)
    }

    @Test("Objects named as GRANT takes them: schema objects fully, routines with their arguments, quoted parts kept")
    func objects() {
        let ref = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "ADD_ONE")
        #expect(SnowflakeGrantObject.routine(.function, ref, argumentTypes: "NUMBER").onClause == "FUNCTION SHOP.PUBLIC.ADD_ONE(NUMBER)")
        #expect(SnowflakeGrantObject.schema(database: "SHOP", name: "Sales").onClause == "SCHEMA SHOP.\"Sales\"")
        #expect(SnowflakeGrantObject.databaseRole(database: "SHOP", name: "READER").onClause == "DATABASE ROLE SHOP.READER")
        #expect(SnowflakeGrantObject.accountObject(.user, "jane").onClause == "USER \"jane\"")
        #expect(SnowflakeGrantObject.shown(kind: "TABLE", name: "SHOP.PUBLIC.\"order lines\"")?.onClause == "TABLE SHOP.PUBLIC.\"order lines\"")
        #expect(SnowflakeGrantObject.shown(kind: "SCHEMA", name: "SHOP.PUBLIC") == .schema(database: "SHOP", name: "PUBLIC"))
        #expect(SnowflakeGrantObject.shown(kind: "PROCEDURE", name: "SHOP.PUBLIC.\"LOAD(FROM VARCHAR, N NUMBER):VARCHAR\"")?.onClause
            == "PROCEDURE SHOP.PUBLIC.LOAD(VARCHAR, NUMBER)")
        #expect(SnowflakeShownName.parts("\"a\"\"b\".C") == ["a\"b", "C"])
        #expect(SnowflakeShownName.routine("SHOP.PUBLIC.F(V VECTOR(FLOAT, 3), DOUBLE PRECISION)")?.sql == "SHOP.PUBLIC.F(VECTOR(FLOAT, 3), DOUBLE PRECISION)")
        #expect(SnowflakeShownName.routine("SHOP.PUBLIC.NOW()")?.sql == "SHOP.PUBLIC.NOW()")
    }

    @Test("The object an explorer node stands for: tables of each kind, views, stages inside and out, routines with their types; none for folders")
    func explorerNodes() {
        func node(_ kind: String, _ title: String, database: String? = "SHOP", object: RelationalObjectRef? = nil, target: RelationalDefinitionTarget? = nil,
                  values: [String: String] = [:]) -> RelationalExplorerNode {
            RelationalExplorerNode(id: kind + ":" + title, kind: kind, title: title, symbol: "", database: database, object: object, target: target, values: values)
        }
        let orders = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "ORDERS")
        #expect(SnowflakeGrantObject(explorerNode: node("database", "SHOP")) == .database("SHOP"))
        #expect(SnowflakeGrantObject(explorerNode: node("schema", "PUBLIC", values: ["schema": "PUBLIC"])) == .schema(database: "SHOP", name: "PUBLIC"))
        #expect(SnowflakeGrantObject(explorerNode: node("table", "ORDERS", object: orders, values: ["tableKind": "Permanent"]))?.onClause == "TABLE SHOP.PUBLIC.ORDERS")
        #expect(SnowflakeGrantObject(explorerNode: node("table", "ORDERS", object: orders, values: ["tableKind": "Dynamic"]))?.type == .dynamicTable)
        #expect(SnowflakeGrantObject(explorerNode: node("table", "ORDERS", object: orders, values: ["tableKind": "Hybrid"]))?.onClause == "TABLE SHOP.PUBLIC.ORDERS")
        #expect(SnowflakeGrantObject(explorerNode: node("view", "ORDERS", object: orders, target: .object(orders, .materializedView)))?.type == .materializedView)
        #expect(SnowflakeGrantObject(explorerNode: node("stage", "LANDING", target: .other(kind: "stage", database: "SHOP", schema: "PUBLIC", name: "LANDING",
                                                                                          parent: nil), values: ["type": "EXTERNAL"]))?.type == .externalStage)
        #expect(SnowflakeGrantObject(explorerNode: node("sequence", "IDS", object: orders, target: .object(orders, .sequence)))?.type == .sequence)
        let routine = RelationalRoutine(database: "SHOP", schema: "PUBLIC", name: "ADD_ONE", routineID: "NUMBER", kind: .function, arguments: "NUMBER")
        #expect(SnowflakeGrantObject(explorerNode: node("function", "ADD_ONE(NUMBER)", target: .routine(routine)))?.onClause == "FUNCTION SHOP.PUBLIC.ADD_ONE(NUMBER)")
        #expect(SnowflakeGrantObject(explorerNode: node("warehouse", "COMPUTE_WH", database: nil))?.onClause == "WAREHOUSE COMPUTE_WH")
        #expect(SnowflakeGrantObject(explorerNode: node("tables", "Tables")) == nil && SnowflakeGrantObject(explorerNode: node("column", "ID", object: orders)) == nil)
    }
}
