import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The stand-in's SQL for users, groups, roles and grants at the run's fronts, over its PostgreSQL server: what each
/// statement makes, as Redshift's catalog views show it, what it lets a user do, and what's refused, in Redshift's words.
/// Each test signs in as the run's superuser, puggle_admin, makes users, groups, roles and schemas of its own with a
/// random suffix, and drops them on every way out.
@Suite("Live: Redshift stand-in access", .enabled(if: RedshiftLive.isAvailable), .timeLimit(.minutes(3)))
struct RedshiftStandInAccessLiveTests {
    typealias Front = RedshiftStandInFrontLiveTests
    typealias Client = RedshiftStandInTestClient

    /// A suffix no other run's names have.
    static func suffix() -> String { String(UInt32.random(in: 1 ... .max), radix: 36) }

    /// The ErrorResponse a text ended with.
    static func error(_ messages: [RedshiftStandInWireMessage]) -> RedshiftStandInWireNotice? {
        messages.first { $0.kind == "E" }?.notice
    }

    /// Runs `sql`, which must succeed, and returns its command tags.
    @discardableResult
    static func run(_ client: Client, _ sql: String, sourceLocation: SourceLocation = #_sourceLocation) async throws -> [String] {
        let messages = try await client.query(sql)
        if let error = error(messages) {
            Issue.record("\(sql): \(error.value("C") ?? "") \(error.message)", sourceLocation: sourceLocation)
        }
        return messages.compactMap(\.tag)
    }

    /// The SQLSTATE and message `sql` fails with.
    static func refusal(_ client: Client, _ sql: String) async throws -> (code: String?, message: String?) {
        let error = error(try await client.query(sql))
        return (error?.value("C"), error?.message)
    }

    /// Runs `body` on a client signed in as puggle_admin, then each of `cleanup` (their errors ignored: what failed may
    /// never have been made), on every way out.
    static func asAdmin(cleanup: [String], _ body: (Client) async throws -> Void) async throws {
        let (client, _) = try await Front.signedIn(user: "puggle_admin")
        defer { client.close() }
        var failure: (any Error)?
        do {
            try await body(client)
        } catch {
            failure = error
        }
        for statement in cleanup {
            _ = try? await client.query(statement)
        }
        if let failure { throw failure }
    }

    @Test("CREATE GROUP, CREATE ROLE and CREATE USER … IN GROUP make what SVV_USER_INFO, PG_GROUP, SVV_ROLES and SVV_USER_GRANTS show, with Redshift's tags; the user signs in with its password; names taken and drops Redshift refuses are refused in its words")
    func usersGroupsAndRoles() async throws {
        let tag = Self.suffix()
        let user = "puggledb_a_user_" + tag, group = "puggledb_a_group_" + tag, role = "puggledb_a_role_" + tag, table = "puggledb_a_table_" + tag
        try await Self.asAdmin(cleanup: ["DROP TABLE IF EXISTS public.\(table)", "DROP USER IF EXISTS \(user)", "DROP GROUP \(group)", "DROP ROLE \(role) FORCE"]) { client in
            #expect(try await Self.run(client, "CREATE GROUP \(group)") == ["CREATE GROUP"])
            #expect(try await Self.run(client, "CREATE ROLE \(role)") == ["CREATE ROLE"])
            #expect(try await Self.run(client, "CREATE USER \(user) PASSWORD 'Access-Live-1' IN GROUP \(group) CONNECTION LIMIT 4 SESSION TIMEOUT 900")
                == ["CREATE USER"])
            #expect(try await Self.run(client, "GRANT ROLE \(role) TO \(user)") == ["GRANT"])

            #expect(try await Front.row(client, "SELECT connection_limit, session_timeout, superuser FROM svv_user_info WHERE user_name = '\(user)'")
                == ["4", "900", "f"])
            #expect(try await Front.row(client, "SELECT count(*) FROM pg_group g, pg_user u WHERE g.groname = '\(group)' AND u.usename = '\(user)' AND u.usesysid = ANY (g.grolist)")
                == ["1"])
            #expect(try await Front.row(client, "SELECT role_owner FROM svv_roles WHERE role_name = '\(role)'") == ["puggle_admin"])
            #expect(try await Front.row(client, "SELECT role_name, admin_option FROM svv_user_grants WHERE user_name = '\(user)'") == [role, "f"])

            let (signedIn, _) = try await Front.signedIn(user: user, password: "Access-Live-1")
            #expect(try await Front.row(signedIn, "SELECT current_user") == [user])
            signedIn.close()

            #expect(try await Self.refusal(client, "CREATE USER \(user) PASSWORD 'Access-Live-1'") == ("42710", "user \"\(user)\" already exists"))
            #expect(try await Self.refusal(client, "CREATE ROLE \(user)") == ("42710", "user \"\(user)\" already exists"))
            #expect(try await Self.refusal(client, "CREATE GROUP \(group)") == ("42710", "group \"\(group)\" already exists"))
            #expect(try await Self.refusal(client, "CREATE USER puggledb_a_short_\(tag) PASSWORD 'short'") == ("22023", "password must be 8 to 64 characters long"))
            #expect(try await Self.refusal(client, "DROP ROLE \(role)") == ("2BP01", "cannot drop this role since it has been granted on a user"))

            try await Self.run(client, "CREATE TABLE public.\(table) (a integer); ALTER TABLE public.\(table) OWNER TO \(user)")
            #expect(try await Self.refusal(client, "DROP USER \(user)") == ("55006", "user \"\(user)\" can't be dropped because the user owns some object"))
            try await Self.run(client, "DROP TABLE public.\(table)")

            #expect(try await Self.run(client, "ALTER USER \(user) CONNECTION LIMIT UNLIMITED, SESSION TIMEOUT 120") == ["ALTER USER"])
            #expect(try await Front.row(client, "SELECT connection_limit, session_timeout FROM svv_user_info WHERE user_name = '\(user)'") == ["UNLIMITED", "120"])
            #expect(try await Self.run(client, "ALTER GROUP \(group) DROP USER \(user)") == ["ALTER GROUP"])
            #expect(try await Self.run(client, "REVOKE ROLE \(role) FROM \(user)") == ["REVOKE"])
            #expect(try await Front.row(client, "SELECT count(*) FROM svv_user_grants WHERE user_name = '\(user)'") == ["0"])
            #expect(try await Self.run(client, "DROP USER \(user)") == ["DROP USER"])
            #expect(try await Self.run(client, "DROP USER IF EXISTS \(user)") == ["DROP USER"])
            #expect(try await Self.run(client, "DROP GROUP \(group)") == ["DROP GROUP"])
            #expect(try await Self.run(client, "DROP ROLE \(role)") == ["DROP ROLE"])
            #expect(try await Front.row(client, "SELECT count(*) FROM pg_user WHERE usename = '\(user)'") == ["0"])
        }
    }

    @Test("GRANT and REVOKE on a schema, a table and its columns show in the SVV views and decide what the user may read; system permissions, scoped permissions and default privileges show in theirs")
    func grants() async throws {
        let tag = Self.suffix()
        let user = "puggledb_a_reader_" + tag, group = "puggledb_a_readers_" + tag, role = "puggledb_a_admins_" + tag, schema = "puggledb_a_" + tag
        try await Self.asAdmin(cleanup: ["DROP TABLE IF EXISTS \(schema).items", "ALTER DEFAULT PRIVILEGES IN SCHEMA \(schema) REVOKE SELECT ON TABLES FROM \(user)",
                                         "REVOKE SELECT FOR TABLES IN SCHEMA \(schema) FROM \(user)", "DROP SCHEMA IF EXISTS \(schema)",
                                         "DROP USER IF EXISTS \(user)", "DROP GROUP \(group)", "DROP ROLE \(role) FORCE"]) { client in
            try await Self.run(client, "CREATE SCHEMA \(schema); CREATE TABLE \(schema).items (id integer, note varchar(20)); INSERT INTO \(schema).items VALUES (1, 'one')")
            try await Self.run(client, "CREATE GROUP \(group); CREATE USER \(user) PASSWORD 'Access-Live-2' IN GROUP \(group); CREATE ROLE \(role)")
            #expect(try await Self.run(client, "GRANT USAGE ON SCHEMA \(schema) TO \(user)") == ["GRANT"])
            #expect(try await Self.run(client, "BEGIN; GRANT SELECT ON TABLE \(schema).items TO \(user) WITH GRANT OPTION; GRANT INSERT ON \(schema).items TO GROUP \(group); GRANT UPDATE (note) ON \(schema).items TO \(user); COMMIT")
                == ["BEGIN", "GRANT", "GRANT", "GRANT", "COMMIT"])

            let relation = try await Front.rows(client, "SELECT identity_name, identity_type, privilege_type, admin_option FROM svv_relation_privileges WHERE namespace_name = '\(schema)' ORDER BY 2, 3")
            #expect(relation == [[group, "group", "INSERT", "f"], [user, "user", "SELECT", "t"]], "\(relation)")
            #expect(try await Front.rows(client, "SELECT identity_name, column_name, privilege_type FROM svv_column_privileges WHERE namespace_name = '\(schema)'")
                == [[user, "note", "UPDATE"]])

            let (reader, _) = try await Front.signedIn(user: user, password: "Access-Live-2")
            defer { reader.close() }
            #expect(try await Front.row(reader, "SELECT note FROM \(schema).items") == ["one"])
            #expect(try await Self.refusal(client, "GRANT SELECT ON \(schema).items TO GROUP \(group) WITH GRANT OPTION")
                == ("0LP01", "grant options can only be granted to individual users"))
            #expect(try await Self.refusal(client, "GRANT UPDATE ON \(schema).items TO \(user)")
                == ("0LP01", "the same privilege can't be held at both the table level and the column level"))
            #expect(try await Self.run(client, "REVOKE SELECT ON \(schema).items FROM \(user); REVOKE INSERT ON \(schema).items FROM GROUP \(group); REVOKE UPDATE (note) ON \(schema).items FROM \(user)")
                == ["REVOKE", "REVOKE", "REVOKE"])
            #expect(try await Self.refusal(reader, "SELECT note FROM \(schema).items").code == "42501")
            #expect(try await Front.row(client, "SELECT count(*) FROM svv_relation_privileges WHERE namespace_name = '\(schema)'") == ["0"])

            #expect(try await Self.run(client, "GRANT CREATE USER, ACCESS SYSTEM TABLE TO ROLE \(role)") == ["GRANT"])
            #expect(try await Front.rows(client, "SELECT system_privilege FROM svv_system_privileges WHERE identity_name = '\(role)' ORDER BY 1")
                == [["ACCESS SYSTEM TABLE"], ["CREATE USER"]])
            #expect(try await Self.run(client, "REVOKE ALL FROM ROLE \(role)") == ["REVOKE"])
            #expect(try await Front.row(client, "SELECT count(*) FROM svv_system_privileges WHERE identity_name = '\(role)'") == ["0"])

            #expect(try await Self.run(client, "GRANT SELECT FOR TABLES IN SCHEMA \(schema) TO \(user) WITH GRANT OPTION") == ["GRANT"])
            #expect(try await Front.row(client, "SELECT privilege_type, privilege_scope, admin_option FROM svv_schema_privileges WHERE namespace_name = '\(schema)' AND identity_name = '\(user)' AND privilege_scope = 'TABLES'")
                == ["SELECT", "TABLES", "t"])
            #expect(try await Self.run(client, "REVOKE SELECT FOR TABLES IN SCHEMA \(schema) FROM \(user)") == ["REVOKE"])
            #expect(try await Front.row(client, "SELECT count(*) FROM svv_schema_privileges WHERE namespace_name = '\(schema)' AND privilege_scope = 'TABLES'") == ["0"])

            #expect(try await Self.run(client, "ALTER DEFAULT PRIVILEGES IN SCHEMA \(schema) GRANT SELECT ON TABLES TO \(user)") == ["ALTER DEFAULT PRIVILEGES"])
            #expect(try await Front.row(client, "SELECT owner_name, object_type, privilege_type, grantee_type FROM svv_default_privileges WHERE schema_name = '\(schema)' AND grantee_name = '\(user)'")
                == ["puggle_admin", "RELATION", "SELECT", "user"])
            try await Self.run(client, "CREATE TABLE \(schema).later (a integer)")
            #expect(try await Front.row(reader, "SELECT count(*) FROM \(schema).later") == ["0"])
            try await Self.run(client, "DROP TABLE \(schema).later; ALTER DEFAULT PRIVILEGES IN SCHEMA \(schema) REVOKE SELECT ON TABLES FROM \(user)")
            #expect(try await Front.row(client, "SELECT count(*) FROM svv_default_privileges WHERE schema_name = '\(schema)'") == ["0"])
        }
    }

    @Test("Roles granted to roles: a cycle is refused in Redshift's words, DROP ROLE refuses a role granted or holding another, and FORCE takes it from everyone")
    func roleHierarchy() async throws {
        let tag = Self.suffix()
        let outer = "puggledb_a_outer_" + tag, inner = "puggledb_a_inner_" + tag
        try await Self.asAdmin(cleanup: ["DROP ROLE \(outer) FORCE", "DROP ROLE \(inner) FORCE"]) { client in
            try await Self.run(client, "CREATE ROLE \(outer); CREATE ROLE \(inner)")
            #expect(try await Self.run(client, "GRANT ROLE \(inner) TO ROLE \(outer)") == ["GRANT"])
            #expect(try await Front.row(client, "SELECT role_name, granted_role_name FROM svv_role_grants WHERE granted_role_name = '\(inner)'") == [outer, inner])
            #expect(try await Self.refusal(client, "GRANT ROLE \(outer) TO ROLE \(inner)")
                == ("0LP01", "cannot grant this role, a circular dependency was detected between these roles"))
            #expect(try await Self.refusal(client, "DROP ROLE \(inner)") == ("2BP01", "cannot drop this role since it has been granted on another role"))
            #expect(try await Self.refusal(client, "DROP ROLE \(outer)") == ("2BP01", "cannot drop this role since it depends on another role"))
            #expect(try await Self.run(client, "DROP ROLE \(inner) FORCE; DROP ROLE \(outer)") == ["DROP ROLE", "DROP ROLE"])
        }
    }
}
