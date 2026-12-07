import Foundation
import Testing
@testable import PuggleDBKit

/// Reading users, groups and roles and what each holds; the Privileges sheet's statements; default privileges;
/// ASSUMEROLE; and what to do when Redshift won't drop a user, group or role.
@Suite("Redshift access reads and changes")
struct RedshiftAccessReadTests {
    typealias Canned = RedshiftAccessCanned

    let orders = RedshiftGrantObject.table(RelationalObjectRef(database: "shop", schema: "public", name: "orders"))

    @Test("Users from PG_USER with SVV_USER_INFO's details, groups' members by ID, roles and grants; refused lists noted")
    func principals() async throws {
        let session = Canned.session([
            RedshiftAccessCatalog.userNames: Canned.rows(["usename", "usesysid", "usecreatedb", "usesuper", "usecatupd", "valuntil"], [
                ["usename": "admin", "usesysid": "100", "usecreatedb": "t", "usesuper": "t", "usecatupd": "t", "valuntil": "infinity"],
                ["usename": "jane", "usesysid": "101", "usecreatedb": "f", "usesuper": "f", "usecatupd": "f", "valuntil": "2027-06-30 00:00:00"],
                ["usename": "bob", "usesysid": "102", "usecreatedb": "t", "usesuper": "f", "usecatupd": "f"],
            ]),
            RedshiftUserSQL.users: Canned.rows(["user_name", "user_id", "createdb", "superuser", "catalog_update", "connection_limit", "syslog_access",
                                                "last_ddl_timestamp", "session_timeout", "external_user_id"], [
                ["user_name": "admin", "user_id": "100", "createdb": "t", "superuser": "t", "catalog_update": "t", "connection_limit": "UNLIMITED",
                 "syslog_access": "UNRESTRICTED", "session_timeout": "0"],
                ["user_name": "jane", "user_id": "101", "createdb": "f", "superuser": "f", "catalog_update": "f", "connection_limit": "5",
                 "syslog_access": "RESTRICTED", "session_timeout": "1800"],
            ]),
            RedshiftGroupSQL.groups: Canned.rows(["groname", "grosysid", "grolist"], [
                ["groname": "analysts", "grosysid": "200", "grolist": "{101,102,999}"], ["groname": "empty", "grosysid": "201"],
            ]),
            RedshiftRoleSQL.roles: Canned.rows(["role_id", "role_name", "role_owner", "external_id"], [
                ["role_id": "300", "role_name": "sys:dba"], ["role_id": "301", "role_name": "reader", "role_owner": "admin"],
            ]),
            RedshiftRoleSQL.userGrants: Canned.rows(["user_id", "user_name", "role_id", "role_name", "admin_option"], [
                ["user_id": "101", "user_name": "jane", "role_id": "301", "role_name": "reader", "admin_option": "t"],
            ]),
            RedshiftRoleSQL.systemPrivileges: Canned.rows(["system_privilege", "identity_id", "identity_name", "identity_type"], [
                ["system_privilege": "VACUUM", "identity_id": "301", "identity_name": "reader", "identity_type": "role"],
                ["system_privilege": "ACCESS CATALOG", "identity_id": "301", "identity_name": "reader", "identity_type": "role"],
            ]),
        ])
        let principals = try await RedshiftAccessCatalog.principals(session: session)
        #expect(principals.users.map(\.name) == ["admin", "bob", "jane"])
        let jane = try #require(principals.user(named: "jane"))
        #expect(jane.connectionLimit == 5 && jane.sessionTimeout == 1_800 && jane.validUntil == "2027-06-30 00:00:00" && jane.detailsKnown)
        #expect(jane.groups == ["analysts"] && principals.user(named: "admin")?.validUntil == "")
        let bob = try #require(principals.user(named: "bob"))
        #expect(!bob.detailsKnown && bob.canCreateDatabases && bob.groups == ["analysts"])
        #expect(principals.groups.map(\.members) == [["jane", "bob"], []])
        #expect(principals.roles.map(\.name) == ["reader", "sys:dba"])
        #expect(principals.memberships(of: .user("jane")) == [RedshiftRoleMembership(role: "reader", adminOption: true)])
        #expect(principals.holders(of: "reader").map(\.grantee) == [.user("jane")])
        #expect(principals.systemPrivileges(of: "reader") == ["ACCESS CATALOG", "VACUUM"])
        #expect(principals.unread.map(\.list) == ["Roles granted to roles"])
        #expect(principals.unread.first?.message.hasPrefix("syntax error") == true)
        #expect(session.calls.allSatisfy { $0.database == "dev" })

        let refusing = Canned.session([:])
        await #expect { try await RedshiftAccessCatalog.principals(session: refusing) } throws: { error in
            RedshiftAccessQueries.message(of: error).hasPrefix("syntax error at or near \"SELECT usena")
        }
    }

    @Test("What a user holds, from SHOW GRANTS FOR; a group's, from each SVV view, a refused one noted; REVOKE for all of it")
    func heldGrants() async throws {
        let show = try #require(RedshiftGrantSQL.showGrants(for: .user("jane"), in: "shop"))
        #expect(show == "SHOW GRANTS FOR jane FROM DATABASE shop")
        let session = Canned.session([
            show: Canned.rows(Canned.showForColumns, [
                ["database_name": "shop", "object_type": "DATABASE", "privilege_type": "TEMP", "identity_name": "jane", "identity_type": "user",
                 "privilege_scope": "DATABASE"],
                ["database_name": "shop", "schema_name": "sales", "object_type": "SCHEMA", "privilege_type": "USAGE", "identity_name": "jane",
                 "identity_type": "user", "privilege_scope": "SCHEMA"],
                ["database_name": "shop", "schema_name": "sales", "object_type": "SCHEMA", "privilege_type": "SELECT", "identity_name": "jane",
                 "identity_type": "user", "privilege_scope": "TABLES"],
                ["database_name": "shop", "schema_name": "public", "object_name": "orders", "object_type": "TABLE", "privilege_type": "INSERT",
                 "identity_name": "jane", "identity_type": "user", "privilege_scope": "TABLE"],
                ["database_name": "shop", "schema_name": "public", "object_name": "add_one(integer)", "object_type": "FUNCTION",
                 "privilege_type": "EXECUTE", "identity_name": "jane", "identity_type": "user", "privilege_scope": "FUNCTION"],
                ["database_name": "shop", "schema_name": "public", "object_name": "orders", "object_type": "TABLE", "privilege_type": "SELECT",
                 "identity_name": "public", "identity_type": "public", "privilege_scope": "TABLE"],
                // A column's grant without its column isn't read as the table's.
                ["database_name": "shop", "schema_name": "public", "object_name": "orders", "object_type": "COLUMN", "privilege_type": "UPDATE",
                 "identity_name": "jane", "identity_type": "user", "privilege_scope": "COLUMN"],
            ]),
        ])
        let held = try await RedshiftGrantCatalog.grants(heldBy: .user("jane"), in: "shop", session: session)
        #expect(held.grants.count == 6 && held.own.count == 5 && held.unread.isEmpty)
        #expect(held.revokingAll == [
            "REVOKE TEMP ON DATABASE shop FROM jane",
            "REVOKE EXECUTE ON FUNCTION public.add_one(integer) FROM jane",
            "REVOKE INSERT ON TABLE public.orders FROM jane",
            "REVOKE USAGE ON SCHEMA sales FROM jane",
            "REVOKE SELECT FOR TABLES IN SCHEMA sales FROM jane",
        ])

        let queries = RedshiftGrantSQL.heldQueries(for: .group("o'brien"))
        #expect(queries.count == 8 && queries.allSatisfy { $0.sql.hasSuffix("WHERE identity_type = 'group' AND identity_name = 'o''brien'") })
        #expect(RedshiftGrantSQL.heldQueries(for: .everyone).allSatisfy { $0.sql.hasSuffix("WHERE identity_type = 'public'") })
        var replies: [String: [RelationalEvent]] = [:]
        let shown = ["privilege_type", "identity_id", "identity_name", "identity_type", "admin_option"]
        for query in queries {
            switch query.list {
            case "Tables and views":
                replies[query.sql] = Canned.rows(["namespace_name", "relation_name"] + shown, [
                    ["namespace_name": "public", "relation_name": "orders", "privilege_type": "SELECT", "identity_name": "o'brien", "identity_type": "group"],
                ])
            case "Columns":
                replies[query.sql] = Canned.rows(["namespace_name", "relation_name", "column_name"] + shown, [
                    ["namespace_name": "public", "relation_name": "orders", "column_name": "total", "privilege_type": "UPDATE", "identity_name": "o'brien",
                     "identity_type": "group"],
                ])
            case "Functions and procedures":
                replies[query.sql] = Canned.rows(["namespace_name", "function_name", "argument_types"] + shown, [
                    ["namespace_name": "public", "function_name": "add_one", "argument_types": "integer", "privilege_type": "EXECUTE",
                     "identity_name": "o'brien", "identity_type": "group"],
                ])
            case "Models":
                break
            default:
                replies[query.sql] = Canned.rows(shown, [])
            }
        }
        let groupHeld = try await RedshiftGrantCatalog.grants(heldBy: .group("o'brien"), in: "shop", session: Canned.session(replies))
        #expect(groupHeld.unread.map(\.list) == ["Models"])
        #expect(groupHeld.revokingAll == [
            "REVOKE EXECUTE ON FUNCTION public.add_one(integer) FROM GROUP \"o'brien\"",
            "REVOKE SELECT ON TABLE public.orders FROM GROUP \"o'brien\"",
            "REVOKE UPDATE (total) ON TABLE public.orders FROM GROUP \"o'brien\"",
        ])
        await #expect(throws: (any Error).self) { try await RedshiftGrantCatalog.grants(heldBy: .group("g"), in: "shop", session: Canned.session([:])) }
    }

    @Test("The Privileges sheet's statements: per grantee, REVOKE, the grant option taken, then GRANT; columns and scopes apart")
    func privilegeChanges() {
        func grant(_ privilege: String, _ grantee: RedshiftGrantee, option: Bool = false, column: String? = nil,
                   scope: RedshiftGrantScope? = nil, on object: RedshiftGrantObject? = nil) -> RedshiftGrant {
            RedshiftGrant(privilege: privilege, object: object ?? orders, column: column, scope: scope, grantee: grantee, grantOption: option)
        }
        let original = [
            grant("SELECT", .everyone),
            grant("SELECT", .user("jane"), option: true), grant("INSERT", .user("jane"), option: true), grant("UPDATE", .user("jane")),
            grant("SELECT", .user("bob"), column: "id"), grant("UPDATE", .user("bob"), column: "note"),
        ] + RedshiftGrantObjectType.table.privileges.map { grant($0, .group("analysts")) } + [grant("RULE", .group("analysts")), grant("TRIGGER", .group("analysts"))]
        let edited = [
            grant("SELECT", .user("jane"), option: true), grant("INSERT", .user("jane")), grant("UPDATE", .user("jane"), option: true),
            grant("DELETE", .user("jane")), grant("TRUNCATE", .user("jane"), option: true),
            grant("SELECT", .user("bob"), column: "id"), grant("SELECT", .user("bob"), column: "total"),
            grant("SELECT", .role("reader"), option: true),
        ]
        #expect(RedshiftGrantSQL.changes(from: original, to: edited, on: orders) == [
            "REVOKE SELECT ON TABLE public.orders FROM PUBLIC",
            "REVOKE UPDATE (note) ON TABLE public.orders FROM bob",
            "GRANT SELECT (total) ON TABLE public.orders TO bob",
            "REVOKE GRANT OPTION FOR INSERT ON TABLE public.orders FROM jane",
            "GRANT DELETE ON TABLE public.orders TO jane",
            "GRANT UPDATE, TRUNCATE ON TABLE public.orders TO jane WITH GRANT OPTION",
            "GRANT SELECT ON TABLE public.orders TO ROLE reader",
            "REVOKE ALL ON TABLE public.orders FROM GROUP analysts",
        ])
        #expect(RedshiftGrantSQL.changes(from: original, to: original, on: orders).isEmpty)
        #expect(RedshiftGrantSQL.changes(from: [], to: RedshiftGrantObjectType.table.privileges.map { grant($0, .user("amy")) }, on: orders)
            == ["GRANT ALL ON TABLE public.orders TO amy"])

        let sales = RedshiftGrantObject.schema(database: "shop", name: "sales")
        let before = [grant("USAGE", .role("reader"), on: sales), grant("SELECT", .role("reader"), scope: .tables, on: sales),
                      grant("SELECT", .user("jane"), scope: .tables, on: sales)]
        let after = [grant("USAGE", .role("reader"), on: sales), grant("CREATE", .role("reader"), on: sales),
                     grant("SELECT", .role("reader"), scope: .tables, on: sales), grant("EXECUTE", .role("reader"), scope: .functions, on: sales),
                     grant("SELECT", .user("jane"), option: true, scope: .tables, on: sales)]
        #expect(RedshiftGrantSQL.changes(from: before, to: after, on: sales) == [
            "GRANT SELECT FOR TABLES IN SCHEMA sales TO jane WITH GRANT OPTION",
            "GRANT CREATE ON SCHEMA sales TO ROLE reader",
            "GRANT EXECUTE FOR FUNCTIONS IN SCHEMA sales TO ROLE reader",
        ])
    }

    @Test("Default privileges: FOR USER and IN SCHEMA, the grant option only for users, DROP taken away by REVOKE ALL")
    func defaultPrivileges() async throws {
        #expect(RedshiftDefaultPrivilegeSQL.grant(["SELECT"], on: .tables, to: .role("reader"), owner: "jane", schema: "Sales")
            == "ALTER DEFAULT PRIVILEGES FOR USER jane IN SCHEMA \"Sales\" GRANT SELECT ON TABLES TO ROLE reader")
        #expect(RedshiftDefaultPrivilegeSQL.grant([], on: .functions, to: .group("g"), withGrantOption: true)
            == "ALTER DEFAULT PRIVILEGES GRANT ALL ON FUNCTIONS TO GROUP g")
        #expect(RedshiftDefaultPrivilegeSQL.revoke(["EXECUTE"], on: .procedures, from: .user("bob"), grantOptionOnly: true)
            == "ALTER DEFAULT PRIVILEGES REVOKE GRANT OPTION FOR EXECUTE ON PROCEDURES FROM bob")
        #expect(RedshiftDefaultPrivilegeSQL.revoke(["EXECUTE"], on: .procedures, from: .everyone, grantOptionOnly: true)
            == "ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON PROCEDURES FROM PUBLIC")

        let original = [
            RedshiftDefaultPrivilege(owner: "jane", kind: .tables, privilege: "SELECT", grantee: .everyone),
            RedshiftDefaultPrivilege(owner: "jane", schema: "sales", kind: .tables, privilege: "SELECT", grantee: .user("bob"), grantOption: true),
            RedshiftDefaultPrivilege(owner: "jane", schema: "sales", kind: .tables, privilege: "DROP", grantee: .user("bob")),
            RedshiftDefaultPrivilege(owner: "jane", schema: "sales", kind: .functions, privilege: "EXECUTE", grantee: .role("reader")),
        ]
        let edited = [
            RedshiftDefaultPrivilege(owner: "jane", kind: .tables, privilege: "SELECT", grantee: .everyone),
            RedshiftDefaultPrivilege(owner: "jane", kind: .tables, privilege: "INSERT", grantee: .everyone),
            RedshiftDefaultPrivilege(owner: "jane", schema: "sales", kind: .tables, privilege: "SELECT", grantee: .user("bob"), grantOption: true),
            RedshiftDefaultPrivilege(owner: "jane", schema: "sales", kind: .tables, privilege: "UPDATE", grantee: .user("bob")),
        ]
        #expect(RedshiftDefaultPrivilegeSQL.changes(from: original, to: edited) == [
            "ALTER DEFAULT PRIVILEGES FOR USER jane GRANT INSERT ON TABLES TO PUBLIC",
            "ALTER DEFAULT PRIVILEGES FOR USER jane IN SCHEMA sales REVOKE ALL ON TABLES FROM bob",
            "ALTER DEFAULT PRIVILEGES FOR USER jane IN SCHEMA sales GRANT UPDATE ON TABLES TO bob",
            "ALTER DEFAULT PRIVILEGES FOR USER jane IN SCHEMA sales GRANT SELECT ON TABLES TO bob WITH GRANT OPTION",
            "ALTER DEFAULT PRIVILEGES FOR USER jane IN SCHEMA sales REVOKE ALL ON FUNCTIONS FROM ROLE reader",
        ])

        let session = Canned.session([
            RedshiftDefaultPrivilegeSQL.defaults: Canned.rows(["schema_name", "object_type", "owner_id", "owner_name", "owner_type", "privilege_type",
                                                               "grantee_id", "grantee_name", "grantee_type", "admin_option"], [
                ["schema_name": "sales", "object_type": "RELATION", "owner_name": "jane", "privilege_type": "SELECT", "grantee_name": "bob",
                 "grantee_type": "user", "admin_option": "t"],
                ["object_type": "FUNCTION", "owner_name": "jane", "privilege_type": "EXECUTE", "grantee_name": "public", "grantee_type": "public",
                 "admin_option": "f"],
                ["object_type": "GALAXY", "owner_name": "jane", "privilege_type": "EXECUTE", "grantee_name": "bob", "grantee_type": "user"],
            ]),
        ])
        let read = try await RedshiftGrantCatalog.defaultPrivileges(in: "shop", session: session)
        #expect(read == [
            RedshiftDefaultPrivilege(owner: "jane", kind: .functions, privilege: "EXECUTE", grantee: .everyone),
            RedshiftDefaultPrivilege(owner: "jane", schema: "sales", kind: .tables, privilege: "SELECT", grantee: .user("bob"), grantOption: true),
        ])
        #expect(session.calls.map(\.database) == ["shop"])
    }

    @Test("ASSUMEROLE: ARNs as literals, default and ALL as keywords, one command per REVOKE; SVV_IAM_PRIVILEGES read")
    func assumeRole() async throws {
        #expect(RedshiftAssumeRoleSQL.grant(["arn:aws:iam::123456789012:role/Loader", "default"], to: .user("jane"), for: [.copy, .unload])
            == "GRANT ASSUMEROLE ON 'arn:aws:iam::123456789012:role/Loader', default TO jane FOR COPY, UNLOAD")
        #expect(RedshiftAssumeRoleSQL.revoke(["ALL"], from: .group("etl"), for: .externalFunction) == "REVOKE ASSUMEROLE ON ALL FROM GROUP etl FOR EXTERNAL FUNCTION")
        #expect(RedshiftAssumeRoleSQL.firstUse == "REVOKE ASSUMEROLE ON ALL FROM PUBLIC FOR ALL")
        let session = Canned.session([
            RedshiftAssumeRoleSQL.grants: Canned.rows(["iam_arn", "command_type", "identity_id", "identity_name", "identity_type"], [
                ["iam_arn": "default-aws-iam-role", "command_type": "EXFUNC", "identity_name": "reader", "identity_type": "role"],
                ["iam_arn": "arn:aws:iam::123456789012:role/Loader", "command_type": "COPY", "identity_name": "jane", "identity_type": "user"],
            ]),
        ])
        #expect(try await RedshiftGrantCatalog.assumeRoleGrants(session: session) == [
            RedshiftAssumeRoleGrant(role: "arn:aws:iam::123456789012:role/Loader", command: .copy, grantee: .user("jane")),
            RedshiftAssumeRoleGrant(role: "default", command: .externalFunction, grantee: .role("reader")),
        ])
    }

    @Test("A refused drop says what to do; what a user owns, and the statements that give it to another user")
    func drops() async throws {
        let owns = RelationalStatementError(Canned.refusal("user \"jane\" can't be dropped because the user owns some object", code: "55006"))
        #expect(RedshiftDropRefusal(owns) == .ownsObjects)
        #expect(RedshiftDropRefusal(owns)?.advice(dropping: .user("jane"), in: "shop")
            == "jane owns objects in shop. Give them to another user, or drop them, then drop jane.")
        let holds = RelationalStatementError(Canned.refusal("group \"guests\" can't be dropped because the group has a privilege on some object"))
        #expect(RedshiftDropRefusal(holds) == .holdsPrivileges)
        #expect(RedshiftDropRefusal(RelationalStatementError(Canned.refusal("cannot drop this role since it has been granted on a user"))) == .roleGranted)
        #expect(RedshiftDropRefusal(RelationalStatementError(Canned.refusal("cannot drop this role since it depends on another role"))) == .roleInHierarchy)
        #expect(RedshiftDropRefusal(RelationalStatementError(Canned.refusal("permission denied"))) == nil)
        #expect(RedshiftDropRefusal(CancellationError()) == nil)

        let id = "(SELECT usesysid FROM pg_catalog.pg_user WHERE usename = 'jane')"
        let session = Canned.session([
            RedshiftOwnedObjectSQL.databases(ownedBy: "jane"): Canned.rows(["datname"], [["datname": "scratch"]]),
            RedshiftOwnedObjectSQL.relations(ownedBy: "jane"): Canned.rows(["kind", "schema_name", "object_name"], [
                ["kind": "schema", "schema_name": "sales", "object_name": "sales"],
                ["kind": "table", "schema_name": "sales", "object_name": "Orders"],
                ["kind": "table", "schema_name": "sales", "object_name": "mv_tbl__daily__0"],
                ["kind": "view", "schema_name": "sales", "object_name": "daily"],
            ]),
            RedshiftOwnedObjectSQL.routineNames(ownedBy: "jane"): Canned.rows(["kind", "schema_name", "object_name"], [
                ["kind": "procedure", "schema_name": "sales", "object_name": "refresh"],
            ]),
        ])
        #expect(RedshiftOwnedObjectSQL.databases(ownedBy: "jane").contains(id))
        let owned = try await RedshiftGrantCatalog.objects(ownedBy: "jane", in: "shop", session: session)
        #expect(owned.map(\.displayName) == ["scratch", "shop.sales", "shop.sales.Orders", "shop.sales.daily", "shop.sales.refresh"])
        #expect(owned.map { $0.ownerChange(to: "joan") } == [
            "ALTER DATABASE scratch OWNER TO joan", "ALTER SCHEMA sales OWNER TO joan", "ALTER TABLE sales.\"Orders\" OWNER TO joan",
            "ALTER TABLE sales.daily OWNER TO joan", nil,
        ])
        #expect(RedshiftOwnedObject(kind: .function, database: "shop", schema: "public", name: "add_one", argumentTypes: "integer").ownerChange(to: "joan")
            == "ALTER FUNCTION public.add_one(integer) OWNER TO joan")
        #expect(session.calls.allSatisfy { $0.database == "shop" })
    }

    @Test("Explorer nodes stand for the objects whose privileges they show: a routine by its argument types, names and modes taken out")
    func explorerNodes() {
        typealias Tree = RedshiftExplorerTree
        let databases = Tree.folder(.databases, under: nil)
        let shop = Tree.databaseNode(RedshiftDatabaseInfo(name: "shop"), isCurrent: true, under: databases)
        let sales = Tree.schemaNode(RedshiftSchemaInfo(database: "shop", name: "sales"), under: shop)
        let lake = Tree.schemaNode(RedshiftSchemaInfo(database: "shop", name: "lake", type: "EXTERNAL", sourceDatabase: "events"), under: shop)
        let tables = Tree.folder(.tables, under: sales), views = Tree.folder(.views, under: sales)
        func object(_ kind: RedshiftExplorerKind, _ ref: RelationalObjectRef, _ relational: RelationalObjectKind, in folder: RelationalExplorerNode,
                    values: [String: String] = [:]) -> RelationalExplorerNode {
            Tree.item(kind, ref.name, under: folder, title: ref.name, object: ref, target: .object(ref, relational), values: values)
        }
        func column(_ name: String, of node: RelationalExplorerNode) -> RelationalExplorerNode {
            let ref = node.object ?? RelationalObjectRef(database: "", schema: "", name: "")
            return Tree.item(.column, name, under: Tree.folder(.columns, under: node), title: name,
                             target: .other(kind: "column", database: ref.database, schema: ref.schema, name: name, parent: ref))
        }
        let orders = RelationalObjectRef(database: "shop", schema: "sales", name: "orders")
        let table = object(.table, orders, .table, in: tables)
        let view = object(.view, RelationalObjectRef(database: "shop", schema: "sales", name: "daily"), .view, in: views)
        let materialized = object(.view, RelationalObjectRef(database: "shop", schema: "sales", name: "totals"), .materializedView, in: views)
        let external = object(.table, RelationalObjectRef(database: "shop", schema: "lake", name: "clicks"), .externalTable, in: Tree.folder(.tables, under: lake),
                              values: ["redshiftKind": "externalTable"])
        let routine = RelationalRoutine(database: "shop", schema: "sales", name: "close_old", kind: .procedure, arguments: "days IN integer, note OUT varchar(10)")
        let procedure = Tree.routineNode(routine, under: Tree.folder(.procedures, under: sales))
        #expect(RedshiftGrantObject(explorerNode: table) == .table(orders) && RedshiftGrantObject(explorerNode: column("total", of: table)) == .table(orders))
        #expect(RedshiftGrantObject(explorerNode: view)?.type == .view && RedshiftGrantObject(explorerNode: column("day", of: view))?.type == .view)
        #expect(RedshiftGrantObject(explorerNode: materialized)?.type == .materializedView)
        #expect(RedshiftGrantObject(explorerNode: external) == nil && RedshiftGrantObject(explorerNode: column("page", of: external)) == nil)
        #expect(RedshiftGrantObject(explorerNode: procedure)?.fullSQLName == "shop.sales.close_old(integer)")
        #expect(RedshiftGrantObject(explorerNode: sales) == .schema(database: "shop", name: "sales"))
        #expect(RedshiftGrantObject(explorerNode: lake) == .schema(database: "shop", name: "lake"))
        #expect(RedshiftGrantObject(explorerNode: shop) == .database("shop"))
        #expect(RedshiftGrantObject(explorerNode: tables) == nil && RedshiftGrantObject(explorerNode: databases) == nil)
        #expect(RedshiftGrantObject.argumentTypes("numeric(10,2), character varying(20), x double precision, \"When\" timestamp without time zone")
            == "numeric(10,2), character varying(20), double precision, timestamp without time zone")
        #expect(RedshiftGrantObject.argumentTypes("IN a integer, INOUT b date, c OUT text") == "integer, date")
        #expect(RedshiftGrantObject.argumentTypes("") == "")
    }
}
