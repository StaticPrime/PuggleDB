import Foundation
import Testing
@testable import PuggleDBKit

/// Grants: who holds them and what they're on, as GRANT and REVOKE name them; the statements, without CASCADE ever;
/// reading an object's grants with SHOW GRANTS and the SVV views when SHOW GRANTS is refused; and the statements that
/// give a rebuilt table its grants back.
@Suite("Redshift grants")
struct RedshiftGrantTests {
    typealias Canned = RedshiftAccessCanned

    let orders = RedshiftGrantObject.table(RelationalObjectRef(database: "shop", schema: "public", name: "orders"))

    @Test("Grantees as GRANT names them: users by name (quoted when they keep capitals), GROUP, ROLE, PUBLIC")
    func grantees() {
        #expect(RedshiftGrantee.user("jane").sql == "jane")
        #expect(RedshiftGrantee.user("IAM:Jane").sql == "\"IAM:Jane\"")
        #expect(RedshiftGrantee.user("o\"brien").sql == "\"o\"\"brien\"")
        #expect(RedshiftGrantee.group("analysts").sql == "GROUP analysts")
        #expect(RedshiftGrantee.role("sys:dba").sql == "ROLE \"sys:dba\"")
        #expect(RedshiftGrantee.everyone.sql == "PUBLIC" && RedshiftGrantee.everyone.displayName == "PUBLIC")
        #expect(RedshiftGrantee(shownType: "admins_of_account", name: "123456789012")?.sql == "ADMINS OF ACCOUNT '123456789012'")
        #expect(RedshiftGrantee(shownType: "global_group", name: "myidc:audit_team")?.sql == "ROLE \"myidc:audit_team\"")
        #expect(RedshiftGrantee(shownType: "public", name: "public") == .everyone)
        #expect(RedshiftGrantee(shownType: "GROUP", name: "analysts") == .group("analysts"))
        #expect(RedshiftGrantee(shownType: "galaxy", name: "m31") == nil && RedshiftGrantee(shownType: "user", name: " ") == nil)
        #expect(RedshiftGrantee.user("jane").takesGrantOption && !RedshiftGrantee.group("g").takesGrantOption)
        #expect(!RedshiftGrantee.role("r").takesGrantOption && !RedshiftGrantee.everyone.takesGrantOption)
        #expect(RedshiftGrantee.role("r").takesScopedGrants && !RedshiftGrantee.group("g").takesScopedGrants && !RedshiftGrantee.everyone.takesScopedGrants)
        #expect(RedshiftGrantee.role("sys:monitor").isSystemRole && RedshiftGrantee.role("ds:salesshare").isSystemRole)
        #expect(!RedshiftGrantee.role("reader").isSystemRole && !RedshiftGrantee.user("sys:jane").isSystemRole)
        let sorted = [RedshiftGrantee.group("b"), .role("a"), .user("zed"), .everyone, .user("Amy")].sorted { $0.precedes($1) }
        #expect(sorted == [.everyone, .user("Amy"), .user("zed"), .role("a"), .group("b")])
    }

    @Test("Names typed for new users, groups and roles fold as Redshift folds a bare name: ASCII letters only")
    func folding() {
        #expect(RedshiftAccessNames.folded("Jane_Doe2") == "jane_doe2")
        #expect(RedshiftAccessNames.folded("ÜNAL") == "Ünal")
        #expect(RedshiftAccessNames.newName("  Report Readers ") == "report readers")
        #expect(RedshiftAccessNames.quoted("report readers") == "\"report readers\"")
    }

    @Test("Objects as GRANT names them in their own database, and in three parts from another")
    func objects() {
        #expect(orders.onClause == "TABLE public.orders" && orders.fullSQLName == "shop.public.orders" && orders.displayName == "shop.public.orders")
        #expect(orders.statementDatabase(default: "dev") == "shop")
        let view = RedshiftGrantObject.relation(.view, RelationalObjectRef(database: "shop", schema: "Sales Data", name: "daily"))
        #expect(view.onClause == "TABLE \"Sales Data\".daily" && view.type.title == "View" && view.type.takesColumnGrants)
        #expect(!RedshiftGrantObjectType.lateBindingView.takesColumnGrants)
        let function = RedshiftGrantObject.routine(.function, RelationalObjectRef(database: "shop", schema: "public", name: "add_one"),
                                                   argumentTypes: "integer, character varying")
        #expect(function.onClause == "FUNCTION public.add_one(integer, character varying)")
        #expect(function.displayName == "shop.public.add_one(integer, character varying)")
        let procedure = RedshiftGrantObject.routine(.procedure, RelationalObjectRef(database: "shop", schema: "public", name: "refresh_totals"), argumentTypes: "")
        #expect(procedure.onClause == "PROCEDURE public.refresh_totals()")
        let database = RedshiftGrantObject.database("shop")
        #expect(database.onClause == "DATABASE shop" && database.statementDatabase(default: "dev") == "dev")
        let schema = RedshiftGrantObject.schema(database: "shop", name: "public")
        #expect(schema.onClause == "SCHEMA public" && schema.fullSQLName == "shop.public" && schema.statementDatabase(default: "dev") == "shop")
        #expect(RedshiftGrantObject.language("plpythonu", database: "shop").onClause == "LANGUAGE plpythonu")
        #expect(RedshiftGrantObject.datashare("salesshare", database: "shop").onClause == "DATASHARE salesshare")
        #expect(RedshiftGrantObject.model(RelationalObjectRef(database: "shop", schema: "ml", name: "churn")).onClause == "MODEL ml.churn")
        let shared = RedshiftGrantObject.relation(.table, RelationalObjectRef(database: "shared_sales", schema: "public", name: "orders"),
                                                  isInSharedDatabase: true)
        #expect(shared.onClause == "TABLE shared_sales.public.orders" && shared.statementDatabase(default: "dev") == "dev")
        #expect(RedshiftGrantObject.schema(database: "shared_sales", name: "public", isInSharedDatabase: true).onClause == "SCHEMA shared_sales.public")
        #expect(RedshiftGrantObjectType.named("LATE BINDING VIEW") == .lateBindingView && RedshiftGrantObjectType.named("copy_job") == .copyJob)
        #expect(RedshiftGrantObjectType.named("REGULAR VIEW") == .view && !RedshiftGrantObjectType.named("GALAXY").isKnown)
        #expect(RedshiftGrantObjectType.database.privileges == ["CREATE", "USAGE", "TEMP", "ALTER"])
        #expect(RedshiftGrantObjectType.table.privileges == ["SELECT", "INSERT", "UPDATE", "DELETE", "DROP", "REFERENCES", "ALTER", "TRUNCATE"])
    }

    @Test("GRANT and REVOKE: the grant option only for users, GRANT OPTION FOR, ALL, columns and scoped grants; never CASCADE")
    func statements() {
        typealias SQL = RedshiftGrantSQL
        let jane = RedshiftGrantee.user("jane")
        let sales = RedshiftGrantObject.schema(database: "shop", name: "sales")
        var all: [String] = []
        func check(_ statement: String, _ expected: String) {
            #expect(statement == expected)
            all.append(statement)
        }
        check(SQL.grant(["SELECT", "INSERT"], on: orders, to: jane, withGrantOption: true), "GRANT SELECT, INSERT ON TABLE public.orders TO jane WITH GRANT OPTION")
        check(SQL.grant([], on: orders, to: .group("analysts"), withGrantOption: true), "GRANT ALL ON TABLE public.orders TO GROUP analysts")
        check(SQL.grant(["SELECT"], on: orders, to: .role("reader"), withGrantOption: true), "GRANT SELECT ON TABLE public.orders TO ROLE reader")
        check(SQL.revoke(["SELECT"], on: orders, from: .role("reader")), "REVOKE SELECT ON TABLE public.orders FROM ROLE reader")
        check(SQL.revoke(["SELECT"], on: orders, from: jane, grantOptionOnly: true), "REVOKE GRANT OPTION FOR SELECT ON TABLE public.orders FROM jane")
        check(SQL.grant(["TEMP"], on: .database("shop"), to: .everyone), "GRANT TEMP ON DATABASE shop TO PUBLIC")
        check(SQL.grant(["USAGE"], on: .database("shared_sales", isShared: true), to: .role("reader")), "GRANT USAGE ON DATABASE shared_sales TO ROLE reader")
        check(SQL.grant(["ALTER", "SHARE"], on: .datashare("salesshare", database: "shop"), to: jane), "GRANT ALTER, SHARE ON DATASHARE salesshare TO jane")
        check(SQL.grant(columns: [RedshiftColumnPrivilege("SELECT", columns: ["id", "Total"]), RedshiftColumnPrivilege("update", columns: ["note"])], on: orders,
                        to: .everyone),
              "GRANT SELECT (id, \"Total\"), UPDATE (note) ON TABLE public.orders TO PUBLIC")
        check(SQL.revoke(columns: [RedshiftColumnPrivilege("UPDATE", columns: ["note"])], on: orders, from: jane), "REVOKE UPDATE (note) ON TABLE public.orders FROM jane")
        check(SQL.grant(["SELECT"], for: .tables, in: sales, to: jane, withGrantOption: true), "GRANT SELECT FOR TABLES IN SCHEMA sales TO jane WITH GRANT OPTION")
        check(SQL.grant(["USAGE"], for: .schemas, in: .database("shop"), to: .role("reader")), "GRANT USAGE FOR SCHEMAS IN DATABASE shop TO ROLE reader")
        check(SQL.grant(["USAGE"], for: .schemas, in: .database("shop"), to: .role("reader"), withGrantOption: true),
              "GRANT USAGE FOR SCHEMAS IN DATABASE shop TO ROLE reader")
        check(SQL.revoke([], for: .functions, in: sales, from: .role("reader")), "REVOKE ALL FOR FUNCTIONS IN SCHEMA sales FROM ROLE reader")
        check(SQL.revoke(["EXECUTE"], for: .procedures, in: .database("shop"), from: jane, grantOptionOnly: true),
              "REVOKE GRANT OPTION FOR EXECUTE FOR PROCEDURES IN DATABASE shop FROM jane")
        check(SQL.grant(["SELECT"], for: .tables, in: .schema(database: "shared_sales", name: "public", isInSharedDatabase: true), to: jane),
              "GRANT SELECT FOR TABLES IN SCHEMA public DATABASE shared_sales TO jane")
        check(SQL.grant(["CREATE"], for: .copyJobs, in: .database("shop"), to: jane), "GRANT CREATE FOR COPY JOBS IN DATABASE shop TO jane")
        #expect(all.allSatisfy { !$0.uppercased().contains("CASCADE") })
        #expect(RedshiftGrantScope.scopes(in: .schema) == [.tables, .functions, .procedures, .templates])
        #expect(RedshiftGrantScope.scopes(in: .database) == RedshiftGrantScope.allCases && RedshiftGrantScope.scopes(in: .table).isEmpty)
    }

    @Test("A table's grants from SHOW GRANTS and SHOW COLUMN GRANTS, in the table's database, PUBLIC first")
    func readsTable() async throws {
        let session = Canned.session([
            "SHOW GRANTS ON TABLE shop.public.orders": Canned.rows(Canned.showObjectColumns, [
                Canned.objectRow("SELECT", "alice", option: true), Canned.objectRow("INSERT", "alice"), Canned.objectRow("RULE", "alice"),
                Canned.objectRow("SELECT", "reader", "role"), Canned.objectRow("SELECT", "analysts", "group"), Canned.objectRow("SELECT", "public", "public"),
                Canned.objectRow("DEBUG", "m31", "galaxy"),
            ]),
            "SHOW COLUMN GRANTS ON TABLE shop.public.orders": Canned.rows(Canned.showColumnColumns, [
                ["database_name": "shop", "schema_name": "public", "table_name": "orders", "column_name": "note", "object_type": "COLUMN",
                 "privilege_type": "UPDATE", "identity_name": "bob", "identity_type": "user", "admin_option": "f", "privilege_scope": "COLUMN"],
                ["database_name": "shop", "schema_name": "public", "table_name": "orders", "column_name": "id", "object_type": "COLUMN",
                 "privilege_type": "SELECT", "identity_name": "bob", "identity_type": "user", "admin_option": "f", "privilege_scope": "COLUMN"],
            ]),
        ])
        let grants = try await RedshiftGrantCatalog.grants(on: orders, session: session)
        #expect(grants.map { "\($0.grantee.name) \($0.privilege)\($0.column.map { " (\($0))" } ?? "")" } == [
            "PUBLIC SELECT", "alice SELECT", "alice INSERT", "alice RULE", "bob SELECT (id)", "bob UPDATE (note)", "reader SELECT", "analysts SELECT",
        ])
        #expect(grants[1].grantOption && !grants[2].grantOption && grants[1].grantor == "dbadmin" && grants[1].isOnObject)
        #expect(!grants[3].isGrantable && grants[4].isGrantable && grants.allSatisfy { $0.scope == nil && $0.object == orders })
        #expect(session.calls.map(\.database) == ["shop", "shop"])
    }

    @Test("Where SHOW GRANTS is refused, the SVV views of the object's database; where those are refused too, SHOW's error")
    func fallsBack() async throws {
        let relation = "SELECT privilege_type, identity_id, identity_name, identity_type, admin_option FROM svv_relation_privileges "
            + "WHERE namespace_name = 'public' AND relation_name = 'orders'"
        let columns = "SELECT column_name, privilege_type, identity_id, identity_name, identity_type FROM svv_column_privileges "
            + "WHERE namespace_name = 'public' AND relation_name = 'orders'"
        let session = Canned.session([
            relation: Canned.rows(Canned.viewColumns, [
                ["privilege_type": "SELECT", "identity_name": "reguser", "identity_type": "user", "admin_option": "True"],
                ["privilege_type": "SELECT", "identity_name": "role1", "identity_type": "role", "admin_option": "False"],
            ]),
            columns: Canned.rows(["column_name", "privilege_type", "identity_id", "identity_name", "identity_type"], [
                ["column_name": "total", "privilege_type": "SELECT", "identity_name": "reguser", "identity_type": "user"],
            ]),
        ])
        let grants = try await RedshiftGrantCatalog.grants(on: orders, session: session)
        #expect(grants.map(\.id).count == 3 && grants[0].grantee == .user("reguser") && grants[0].grantOption)
        #expect(grants[1].column == "total" && grants[2].grantee == .role("role1"))
        #expect(session.sentSQL == ["SHOW GRANTS ON TABLE shop.public.orders", relation, "SHOW COLUMN GRANTS ON TABLE shop.public.orders", columns])

        let refusing = Canned.session([:])
        await #expect {
            _ = try await RedshiftGrantCatalog.grants(on: orders, session: refusing)
        } throws: { error in
            (error as? RelationalStatementError)?.serverMessage.message.contains("SHOW GRANTS") == true
        }
    }

    @Test("A function's grants keep only its own overload; a procedure's come from SVV_FUNCTION_PRIVILEGES")
    func readsRoutines() async throws {
        let ref = RelationalObjectRef(database: "shop", schema: "public", name: "add_one")
        let function = RedshiftGrantObject.routine(.function, ref, argumentTypes: "integer,character varying")
        let view = "SELECT argument_types, privilege_type, identity_id, identity_name, identity_type, admin_option FROM svv_function_privileges "
            + "WHERE namespace_name = 'public' AND function_name = 'add_one'"
        let rows = Canned.rows(["argument_types"] + Canned.viewColumns, [
            ["argument_types": "integer", "privilege_type": "EXECUTE", "identity_name": "role1", "identity_type": "role", "admin_option": "f"],
            ["argument_types": "integer, character varying", "privilege_type": "EXECUTE", "identity_name": "reguser", "identity_type": "user",
             "admin_option": "f"],
        ])
        let session = Canned.session([view: rows])
        let grants = try await RedshiftGrantCatalog.grants(on: function, session: session)
        #expect(grants.map(\.grantee) == [.user("reguser")])
        #expect(session.sentSQL == ["SHOW GRANTS ON FUNCTION shop.public.add_one(integer,character varying)", view])

        let procedure = RedshiftGrantObject.routine(.procedure, ref, argumentTypes: "integer")
        let procedureSession = Canned.session([view: rows])
        #expect(try await RedshiftGrantCatalog.grants(on: procedure, session: procedureSession).map(\.grantee) == [.role("role1")])
        #expect(procedureSession.sentSQL == [view])
    }

    @Test("A database's and a schema's grants: their own, and the scoped grants they carry; rows about other objects left out")
    func readsContainers() async throws {
        let session = Canned.session([
            "SHOW GRANTS ON DATABASE shop": Canned.rows(Canned.showDatabaseColumns, [
                ["database_name": "shop", "privilege_type": "TEMP", "identity_name": "public", "identity_type": "public", "admin_option": "f",
                 "privilege_scope": "DATABASE"],
                ["database_name": "shop", "privilege_type": "SELECT", "identity_name": "alice", "identity_type": "user", "admin_option": "f",
                 "privilege_scope": "TABLES"],
                ["database_name": "shop", "privilege_type": "TEMPORARY", "identity_name": "bob", "identity_type": "user", "admin_option": "f",
                 "privilege_scope": "DATABASE"],
            ]),
            "SHOW GRANTS ON SCHEMA shop.public": Canned.rows(Canned.showObjectColumns, [
                Canned.objectRow("USAGE", "alice", scope: "SCHEMA", objectType: "SCHEMA", object: "public"),
                Canned.objectRow("EXECUTE", "reader", "role", scope: "FUNCTIONS", objectType: "SCHEMA", object: "public"),
                Canned.objectRow("SELECT", "alice", scope: "TABLE", objectType: "TABLE", object: "orders"),
            ]),
        ])
        let database = try await RedshiftGrantCatalog.grants(on: .database("shop"), session: session)
        #expect(database.map { "\($0.grantee.name) \($0.privilege) \($0.scope?.rawValue ?? "-")" } == ["PUBLIC TEMP -", "alice SELECT TABLES", "bob TEMP -"])
        let schema = try await RedshiftGrantCatalog.grants(on: .schema(database: "shop", name: "public"), session: session)
        #expect(schema.map { "\($0.grantee.name) \($0.privilege) \($0.scope?.rawValue ?? "-")" } == ["alice USAGE -", "reader EXECUTE FUNCTIONS"])
        #expect(session.calls.map(\.database) == ["dev", "shop"])
        #expect(RedshiftGrantSQL.revokes(of: database + schema) == [
            "REVOKE TEMP ON DATABASE shop FROM PUBLIC",
            "REVOKE SELECT FOR TABLES IN DATABASE shop FROM alice",
            "REVOKE TEMP ON DATABASE shop FROM bob",
            "REVOKE USAGE ON SCHEMA public FROM alice",
            "REVOKE EXECUTE FOR FUNCTIONS IN SCHEMA public FROM ROLE reader",
        ])
    }

    @Test("Giving a rebuilt table its grants back: per grantee, ALL for every privilege, grant options apart, columns renamed or dropped")
    func restoresGrants() {
        let grants: [RedshiftGrant] = RedshiftGrantObjectType.table.privileges.map { RedshiftGrant(privilege: $0, object: orders, grantee: .user("alice")) }
            + [RedshiftGrant(privilege: "RULE", object: orders, grantee: .user("alice")), RedshiftGrant(privilege: "TRIGGER", object: orders, grantee: .user("alice"))]
            + [
                RedshiftGrant(privilege: "SELECT", object: orders, grantee: .user("bob"), grantOption: true),
                RedshiftGrant(privilege: "UPDATE", object: orders, grantee: .user("bob")),
                RedshiftGrant(privilege: "SELECT", object: orders, column: "old_note", grantee: .user("bob")),
                RedshiftGrant(privilege: "UPDATE", object: orders, column: "gone", grantee: .user("bob")),
                RedshiftGrant(privilege: "UPDATE", object: orders, column: "id", grantee: .user("bob")),
                RedshiftGrant(privilege: "SELECT", object: orders, grantee: .group("analysts")),
                RedshiftGrant(privilege: "SELECT", object: orders, grantee: .everyone),
                RedshiftGrant(privilege: "SELECT", object: orders, scope: .tables, grantee: .role("reader")),
                RedshiftGrant(privilege: "SELECT", object: orders, grantee: .user("dbadmin")),
            ]
        let statements = RedshiftGrantSQL.restoring(grants, on: orders, owner: "dbadmin", column: { $0 == "old_note" ? "note" : $0 == "gone" ? nil : $0 })
        #expect(statements == [
            "GRANT SELECT ON TABLE public.orders TO PUBLIC",
            "GRANT ALL ON TABLE public.orders TO alice",
            "GRANT UPDATE ON TABLE public.orders TO bob",
            "GRANT SELECT ON TABLE public.orders TO bob WITH GRANT OPTION",
            "GRANT SELECT (note), UPDATE (id) ON TABLE public.orders TO bob",
            "GRANT SELECT ON TABLE public.orders TO GROUP analysts",
        ])
        #expect(RedshiftGrantSQL.revokes(of: grants.filter { $0.grantee == .user("alice") }) == ["REVOKE ALL ON TABLE public.orders FROM alice"])
        #expect(RedshiftGrantSQL.revokes(of: grants, grantOptionOnly: true) == ["REVOKE GRANT OPTION FOR SELECT ON TABLE public.orders FROM bob"])
    }

    @Test("Names in the views' filters are literals: quotes and backslashes doubled")
    func literalNames() {
        let odd = RedshiftGrantObject.relation(.table, RelationalObjectRef(database: "shop", schema: "o'brien\\", name: "t\\'x"))
        let query = RedshiftGrantSQL.privilegeQuery(for: odd) ?? ""
        #expect(query.hasSuffix("WHERE namespace_name = 'o''brien\\\\' AND relation_name = 't\\\\''x'"))
        #expect(RedshiftGrantSQL.privilegeQuery(for: .language("plpythonu", database: "shop"))?.hasSuffix("WHERE language_name = 'plpythonu'") == true)
        #expect(RedshiftGrantSQL.privilegeQuery(for: RedshiftGrantObject(type: .copyJob, database: "shop", name: "load_orders")) == nil)
        #expect(RedshiftGrantSQL.showGrants(for: .user("jane")) == "SHOW GRANTS FOR jane")
        #expect(RedshiftGrantSQL.showGrants(for: .role("sys:dba"), in: "shop") == "SHOW GRANTS FOR ROLE \"sys:dba\" FROM DATABASE shop")
        #expect(RedshiftGrantSQL.showGrants(for: .group("analysts")) == nil)
    }
}
