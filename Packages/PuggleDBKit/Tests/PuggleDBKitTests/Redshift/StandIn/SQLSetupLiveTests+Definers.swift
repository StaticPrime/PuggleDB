import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The definer functions the rewriter calls right after the statement they complete, for what Redshift keeps beyond
/// PostgreSQL (§6.6a's table), on the live run's server: what each keeps, who may call it and what it refuses. The
/// datashare and external schema ones are rs-rw-sharing's, and set_table_layout has its own tests (+Layout).
extension RedshiftStandInSetupSQLLiveTests {
    // MARK: Definer functions

    @Test("set_view_attributes keeps a view's late binding, AUTO REFRESH, BACKUP, distribution, sort key and refresh time, for its owner or a superuser")
    func viewAttributes() async throws {
        let cleanup = "DROP MATERIALIZED VIEW IF EXISTS sql_def_mv; DROP VIEW IF EXISTS sql_def_view; DROP TABLE IF EXISTS sql_def_base"
        func attributes(_ view: String) async throws -> [String?] {
            try await Self.rows("""
                SELECT late_binding, auto_refresh, backup, diststyle, distkey, sortkey::text, refreshed_at IS NOT NULL
                  FROM pg_standin.view_attributes WHERE reloid = '\(view)'::regclass
                """).first ?? []
        }
        do {
            _ = try await Self.rows("""
                CREATE TABLE sql_def_base (id integer, note varchar(10));
                CREATE VIEW sql_def_view AS SELECT id FROM sql_def_base;
                CREATE MATERIALIZED VIEW sql_def_mv AS SELECT id, note FROM sql_def_base
                """)
            #expect(try await attributes("sql_def_view") == ["f", "f", "t", nil, nil, nil, "f"])
            _ = try await Self.rows(#"SELECT pg_standin.set_view_attributes('sql_def_view', '{"late_binding":true}')"#)
            _ = try await Self.rows(#"""
                SELECT pg_standin.set_view_attributes('sql_def_mv', '{"auto_refresh":true,"backup":false,"diststyle":"key","distkey":"id","sortkey":["note","id"],"refreshed":true}')
                """#)
            #expect(try await attributes("sql_def_view") == ["t", "f", "t", nil, nil, nil, "f"])
            #expect(try await attributes("sql_def_mv") == ["f", "t", "f", "KEY", "id", "{note,id}", "t"])
            // A late-binding view lists its columns in PG_GET_LATE_BINDING_VIEW_COLS.
            #expect(try await Self.rows("""
                SELECT view_name, col_name, col_num
                  FROM pg_get_late_binding_view_cols() cols(view_schema name, view_name name, col_name name, col_type varchar, col_num int)
                 WHERE view_name = 'sql_def_view'
                """) == [["sql_def_view", "id", "1"]])
            // JSON null resets a member; a member left out stays as it is.
            _ = try await Self.rows(#"SELECT pg_standin.set_view_attributes('sql_def_mv', '{"auto_refresh":null,"backup":null,"sortkey":null}')"#)
            #expect(try await attributes("sql_def_mv") == ["f", "f", "t", "KEY", "id", nil, "t"])
            // Another user may not; a superuser may; a table isn't a view.
            let other = try #require(try await Self.refusal(#"SELECT pg_standin.set_view_attributes('public.sql_def_view', '{"late_binding":false}')"#,
                                                            as: .other))
            #expect(other.value("C") == "42501")
            #expect(other.value("M") == "must be owner of relation sql_def_view")
            _ = try await Self.rows(#"SELECT pg_standin.set_view_attributes('public.sql_def_view', '{"late_binding":false}')"#, as: .admin)
            #expect(try await attributes("sql_def_view") == ["f", "f", "t", nil, nil, nil, "f"])
            let table = try #require(try await Self.refusal(#"SELECT pg_standin.set_view_attributes('sql_def_base', '{}')"#))
            #expect(table.value("C") == "42809")
            #expect(table.value("M") == #""sql_def_base" is not a view"#)
            #expect(try await Self.refusal("SELECT pg_standin.set_table_layout('sql_def_view', '{}', false)")?.value("M") == #""sql_def_view" is not a table"#)
            _ = try await Self.rows(cleanup)
        } catch {
            _ = try? await Self.rows(cleanup)
            throw error
        }
    }

    @Test("set_user_settings keeps a user's SYSLOG ACCESS, SESSION TIMEOUT, external ID and stored password; a user may set only their own password")
    func userSettings() async throws {
        let fixture = try Self.fixture()
        let user = fixture.other, group = "rs_sql_def_group_" + fixture.suffix
        func settings() async throws -> [String?] {
            try await Self.rows("SELECT session_timeout, syslog_access, external_id FROM pg_standin.user_settings('\(user)')").first ?? []
        }
        func stored(_ name: String) async throws -> String? {
            try await Self.value("SELECT pg_standin.role_setting('\(user)'::regrole, '\(name)')", as: .superuser)
        }
        func set(_ settings: String, as role: Role = .admin) async throws {
            _ = try await Self.rows("SELECT pg_standin.set_user_settings('\(user)', '\(settings)')", as: role)
        }
        func refusal(_ settings: String, as role: Role = .admin) async throws -> RedshiftStandInWireNotice? {
            try await Self.refusal("SELECT pg_standin.set_user_settings('\(user)', '\(settings)')", as: role)
        }
        let cleanup = """
            SELECT pg_standin.set_role_setting('\(user)', name, NULL) FROM unnest(ARRAY['syslog_access', 'session_timeout', 'external_id', 'password']) AS name;
            DROP ROLE IF EXISTS \(group)
            """
        do {
            try await set(#"{"syslog_access":"UNRESTRICTED","session_timeout":"600","external_id":"ext-42"}"#)
            #expect(try await settings() == ["600", "unrestricted", "ext-42"])
            #expect(try await stored("principal") == "user")
            // RESTRICTED and a timeout of 0 are the defaults, kept as none; JSON null resets.
            try await set(#"{"syslog_access":"restricted","session_timeout":"0","external_id":null}"#)
            #expect(try await settings() == [nil, "restricted", nil])
            #expect(try await stored("syslog_access") == nil)
            for (settings, message) in [(#"{"syslog_access":"sometimes"}"#, #"invalid SYSLOG ACCESS "sometimes""#),
                                        (#"{"session_timeout":"-5"}"#, #"invalid SESSION TIMEOUT "-5""#),
                                        (#"{"password":"plain"}"#, "invalid stored password form")] {
                let refused = try await refusal(settings)
                #expect(refused?.value("C") == "22023", "\(settings)")
                #expect(refused?.value("M") == message, "\(settings)")
            }
            // The stored password forms; renaming a user disables an MD5 one, which the name salts.
            let md5 = "md5" + String(repeating: "0123456789abcdef", count: 2)
            try await set(#"{"password":"\#(md5)"}"#)
            #expect(try await stored("password") == md5)
            try await set(#"{"renamed":true}"#)
            #expect(try await stored("password") == "disabled")
            let sha256 = "sha256|" + String(repeating: "ab", count: 32) + "|0a1b2c"
            try await set(#"{"password":"\#(sha256)"}"#)
            try await set(#"{"renamed":true}"#)
            #expect(try await stored("password") == sha256)
            // The user alone may set their own password, and nothing else; another user may set nothing.
            try await set(#"{"password":"disabled"}"#, as: .other)
            #expect(try await stored("password") == "disabled")
            let own = try #require(try await refusal(#"{"syslog_access":"unrestricted"}"#, as: .other))
            #expect(own.value("C") == "42501")
            #expect(own.value("M") == "permission denied")
            #expect(try await refusal(#"{"password":"disabled"}"#, as: .user)?.value("C") == "42501")
            // A group isn't a user, and neither is a name that isn't there.
            _ = try await Self.rows("SELECT pg_standin.seed_principal('\(group)', 'group', ARRAY[]::text[])", as: .superuser)
            let notUser = try #require(try await Self.refusal("SELECT pg_standin.set_user_settings('\(group)', '{}')", as: .admin))
            #expect(notUser.value("C") == "42704")
            #expect(notUser.value("M") == #"user "\#(group)" does not exist"#)
            #expect(try await Self.refusal("SELECT pg_standin.set_user_settings('nobody_\(fixture.suffix)', '{}')", as: .admin)?.value("C") == "42704")
            _ = try await Self.rows(cleanup, as: .superuser)
        } catch {
            _ = try? await Self.rows(cleanup, as: .superuser)
            throw error
        }
    }

    @Test("set_principal makes a role a group or a role with an owner and external ID: a superuser anything, CREATE ROLE a role, the owner its owner and ID")
    func principals() async throws {
        let fixture = try Self.fixture()
        let target = "rs_sql_def_target_" + fixture.suffix, maker = "rs_sql_def_maker_" + fixture.suffix
        func set(_ attributes: String, as role: Role = .admin) async throws -> RedshiftStandInWireNotice? {
            try await Self.refusal("SELECT pg_standin.set_principal('\(target)', '\(attributes)')", as: role)
        }
        func principal() async throws -> [String?] {
            try await Self.rows("""
                SELECT pg_standin.principal_kind('\(target)'::regrole), pg_standin.role_setting('\(target)'::regrole, 'owner'),
                       pg_standin.role_setting('\(target)'::regrole, 'external_id')
                """).first ?? []
        }
        // Dropping a role takes its memberships and settings with it.
        let cleanup = "DROP ROLE IF EXISTS \(target); DROP ROLE IF EXISTS \(maker)"
        do {
            _ = try await Self.rows("CREATE ROLE \(target); CREATE ROLE \(maker)", as: .superuser)
            #expect(try await set(#"{"kind":"group"}"#) == nil)
            #expect(try await principal() == ["group", nil, nil])
            #expect(try await set(#"{"kind":"ROLE","owner":"\#(fixture.user)","external_id":"ext-7"}"#) == nil)
            #expect(try await principal() == ["role", fixture.user, "ext-7"])
            let kind = try #require(try await set(#"{"kind":"team"}"#))
            #expect(kind.value("C") == "22023")
            #expect(kind.value("M") == #"invalid principal kind "team""#)
            let owner = try #require(try await set(#"{"owner":"nobody_\#(fixture.suffix)"}"#))
            #expect(owner.value("C") == "42704")
            #expect(owner.value("M") == #"user "nobody_\#(fixture.suffix)" does not exist"#)
            #expect(try await Self.refusal("SELECT pg_standin.set_principal('nobody_\(fixture.suffix)', '{}')", as: .admin)?.value("C") == "42704")
            // The owner may change the external ID, not the kind; another user may change nothing.
            #expect(try await set(#"{"external_id":"ext-8"}"#, as: .user) == nil)
            #expect(try await set(#"{"kind":"group"}"#, as: .user)?.value("C") == "42501")
            #expect(try await set(#"{"external_id":"ext-9"}"#, as: .other)?.value("C") == "42501")
            #expect(try await principal() == ["role", fixture.user, "ext-8"])
            // A holder of CREATE ROLE may make a role, not a group.
            _ = try await Self.rows("""
                SELECT pg_standin.set_principal('\(maker)', '{"kind":"role"}'), pg_standin.set_system_privilege('\(maker)', 'CREATE ROLE', true)
                """, as: .admin)
            _ = try await Self.rows("GRANT \(maker) TO \(fixture.other)", as: .superuser)
            #expect(try await set(#"{"kind":"role","external_id":"ext-10"}"#, as: .other) == nil)
            #expect(try await set(#"{"kind":"group"}"#, as: .other)?.value("C") == "42501")
            #expect(try await principal() == ["role", fixture.user, "ext-10"])
            _ = try await Self.rows(cleanup, as: .superuser)
        } catch {
            _ = try? await Self.rows(cleanup, as: .superuser)
            throw error
        }
    }

    @Test("set_system_privilege adds a system privilege to a role's list once and takes it away; it refuses a user, a bad name and the system-defined roles")
    func systemPrivileges() async throws {
        let fixture = try Self.fixture()
        let holder = "rs_sql_def_holder_" + fixture.suffix
        func set(_ privilege: String, _ granted: Bool, on role: String? = nil, as caller: Role = .admin) async throws -> RedshiftStandInWireNotice? {
            try await Self.refusal("SELECT pg_standin.set_system_privilege('\(role ?? holder)', '\(privilege)', \(granted))", as: caller)
        }
        func privileges() async throws -> String? {
            try await Self.value("SELECT pg_standin.role_setting('\(holder)'::regrole, 'system_privileges')")
        }
        let cleanup = "DROP ROLE IF EXISTS \(holder)"
        do {
            _ = try await Self.rows("SELECT pg_standin.seed_principal('\(holder)', 'role', ARRAY[]::text[])", as: .superuser)
            #expect(try await set(" access  system   table ", true) == nil)
            #expect(try await set("ACCESS SYSTEM TABLE", true) == nil)
            #expect(try await set("Create User", true) == nil)
            #expect(try await privileges() == "ACCESS SYSTEM TABLE,CREATE USER")
            // A member holds them: ACCESS SYSTEM TABLE lets it see every row of the system views.
            _ = try await Self.rows("GRANT \(holder) TO \(fixture.other)", as: .superuser)
            #expect(try await Self.rows("""
                SELECT pg_standin.has_system_privilege('\(fixture.other)', 'access system table'),
                       pg_standin.sees_all_rows('\(fixture.other)', 'superuser'), pg_standin.has_system_privilege('\(fixture.other)', 'ALTER USER')
                """) == [["t", "t", "f"]])
            #expect(try await set("access system table", false) == nil)
            #expect(try await privileges() == "CREATE USER")
            #expect(try await set("CREATE USER", false) == nil)
            #expect(try await privileges() == nil)
            let name = try #require(try await set("DROP;TABLE", true))
            #expect(name.value("C") == "22023")
            #expect(name.value("M") == #"invalid system privilege "DROP;TABLE""#)
            let user = try #require(try await set("CREATE USER", true, on: fixture.other))
            #expect(user.value("C") == "42704")
            #expect(user.value("M") == #"role "\#(fixture.other)" does not exist"#)
            let system = try #require(try await set("CREATE USER", true, on: "sys:monitor"))
            #expect(system.value("C") == "42501")
            #expect(system.value("M") == #"cannot alter system-defined role "sys:monitor""#)
            // Only a superuser or a holder of GRANT (REVOKE to take one away) may.
            let denied = try #require(try await set("CREATE USER", true, as: .user))
            #expect(denied.value("C") == "42501")
            #expect(denied.value("M") == "permission denied")
            _ = try await Self.rows(cleanup, as: .superuser)
        } catch {
            _ = try? await Self.rows(cleanup, as: .superuser)
            throw error
        }
    }

    @Test("set_database_attributes keeps a database's isolation, collation and type, for its owner or a superuser")
    func databaseAttributes() async throws {
        let fixture = try Self.fixture()
        let database = fixture.database
        func set(_ attributes: String, on name: String? = nil, as role: Role = .admin) async throws -> RedshiftStandInWireNotice? {
            try await Self.refusal("SELECT pg_standin.set_database_attributes('\(name ?? database)', '\(attributes)')", as: role)
        }
        func attributes() async throws -> [String?] {
            try await Self.rows("""
                SELECT pg_standin.database_setting(d.oid, 'isolation'), pg_standin.database_setting(d.oid, 'collation'),
                       pg_standin.database_setting(d.oid, 'database_type')
                  FROM pg_database d WHERE d.datname = '\(database)'
                """).first ?? []
        }
        let cleanup = #"SELECT pg_standin.set_database_attributes('\#(database)', '{"isolation":null,"collation":null,"database_type":null}')"#
        do {
            #expect(try await set(#"{"isolation":"SNAPSHOT","collation":"Case_Insensitive","database_type":"local"}"#) == nil)
            #expect(try await attributes() == ["snapshot", "case_insensitive", "local"])
            #expect(try await Self.rows("""
                SELECT database_type, database_isolation_level FROM svv_redshift_databases WHERE database_name = '\(database)'
                """) == [["local", "Snapshot Isolation"]])
            // CASE_SENSITIVE is the default, kept as none; JSON null resets.
            #expect(try await set(#"{"isolation":"serializable","collation":"case_sensitive","database_type":null}"#) == nil)
            #expect(try await attributes() == ["serializable", nil, nil])
            #expect(try await Self.value("SELECT database_isolation_level FROM svv_redshift_databases WHERE database_name = '\(database)'")
                    == "Serializable")
            for (attributes, message) in [(#"{"isolation":"dirty"}"#, #"invalid isolation level "dirty""#),
                                          (#"{"collation":"accent"}"#, #"invalid collation "accent""#)] {
                let refused = try await set(attributes)
                #expect(refused?.value("C") == "22023", "\(attributes)")
                #expect(refused?.value("M") == message, "\(attributes)")
            }
            let missing = try #require(try await set("{}", on: "nobody_\(fixture.suffix)"))
            #expect(missing.value("C") == "3D000")
            #expect(missing.value("M") == #"database "nobody_\#(fixture.suffix)" does not exist"#)
            let denied = try #require(try await set(#"{"isolation":"snapshot"}"#, as: .user))
            #expect(denied.value("C") == "42501")
            #expect(denied.value("M") == "must be owner of database \(database)")
            _ = try await Self.rows(cleanup, as: .admin)
        } catch {
            _ = try? await Self.rows(cleanup, as: .admin)
            throw error
        }
    }

    @Test("set_identity_provider adds a provider to the cluster's registry, merges a change into it and drops it, for superusers only")
    func identityProvider() async throws {
        let fixture = try Self.fixture()
        let provider = "rs_sql_def_idp_" + fixture.suffix
        func shown() async throws -> [[String?]] {
            try await Self.rows("SELECT name, type, namespc, enabled FROM svv_identity_providers WHERE name = '\(provider)'", as: .admin)
        }
        let cleanup = """
            SELECT pg_standin.set_identity_provider('\(provider)', NULL)
             WHERE coalesce(pg_standin.cluster_setting('identity_providers'), '[]')::jsonb @> '[{"name":"\(provider)"}]'::jsonb
            """
        // The registry is the cluster's: changes wait for the stand-ins' set-ups, which seed it too.
        try await Self.fixture().betweenSetUps {
            do {
                _ = try await Self.rows(#"SELECT pg_standin.set_identity_provider('\#(provider)', '{"type":"azure","namespace":"aad"}')"#, as: .admin)
                #expect(try await shown() == [[provider, "azure", "aad", "t"]])
                _ = try await Self.rows(#"SELECT pg_standin.set_identity_provider('\#(provider)', '{"enabled":false}')"#, as: .admin)
                #expect(try await shown() == [[provider, "azure", "aad", "f"]])
                let denied = try #require(try await Self.refusal(#"SELECT pg_standin.set_identity_provider('\#(provider)', '{"enabled":true}')"#))
                #expect(denied.value("C") == "42501")
                _ = try await Self.rows("SELECT pg_standin.set_identity_provider('\(provider)', NULL)", as: .admin)
                #expect(try await shown().isEmpty)
                let gone = try #require(try await Self.refusal("SELECT pg_standin.set_identity_provider('\(provider)', NULL)", as: .admin))
                #expect(gone.value("C") == "42704")
                #expect(gone.value("M") == #"identity provider "\#(provider)" does not exist"#)
            } catch {
                _ = try? await Self.rows(cleanup, as: .superuser)
                throw error
            }
        }
    }
}
