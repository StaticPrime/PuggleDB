import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The stand-in's SQL rules for users, groups and roles, GRANT and REVOKE, default privileges and the table settings for
/// row-level security and masking: what each statement runs as on the server, its tag, and what's refused, in whose
/// words.
@Suite("Redshift stand-in rewriter: users, groups, roles and grants")
struct RedshiftStandInRewriterAccessTests {
    typealias Check = RedshiftStandInRewriterCheck
    typealias Rules = RedshiftStandInRules

    /// A superuser's session, idle unless told otherwise.
    static func admin(status: Unicode.Scalar = "I") -> RedshiftStandInSQLSession {
        var session = Check.session(status: status)
        session.user = "puggle_admin"
        session.isSuperuser = true
        return session
    }

    /// The one statement a text runs as, its rules applied.
    static func statement(_ text: String, _ session: RedshiftStandInSQLSession = admin(),
                          sourceLocation: SourceLocation = #_sourceLocation) -> RedshiftStandInStatement? {
        let statements = Check.statements(text, session, sourceLocation: sourceLocation)
        guard statements.count == 1, let statement = statements.first, statement.refusal == nil else {
            Issue.record("\(text) didn't run as one statement: \(statements)", sourceLocation: sourceLocation)
            return nil
        }
        return statement
    }

    @Test("Every access rule is in the rule table, its sources AWS pages")
    func rules() {
        let ids = Set(Rules.table.map(\.id))
        for rule in Rules.accessRules {
            #expect(ids.contains(rule.id), "\(rule.id)")
            #expect(rule.id.hasPrefix("access."), "\(rule.id)")
        }
        #expect(Rules.systemPermissions.count == 34 && Set(Rules.systemPermissions).count == 34)
    }

    // MARK: Users

    @Test("CREATE USER runs as one DO block tagged CREATE USER: a role that signs in, its limits on the role, its settings and password form among the stand-in's, its groups checked and granted; the query log masks the password")
    func createUser() throws {
        let digest = String(repeating: "ab", count: 32)
        let text = "CREATE USER Jane PASSWORD 'sha256|\(digest)|0a1b' IN GROUP staff, ops CONNECTION LIMIT 5 SESSION TIMEOUT 600 CREATEDB SYSLOG ACCESS UNRESTRICTED VALID UNTIL '2030-01-01'"
        let statement = try #require(Self.statement(text))
        #expect(statement.commandTag == "CREATE USER" && statement.queryType == "UTILITY" && statement.dropsErrorContext)
        #expect(statement.sql.hasPrefix("DO $s1$") || statement.sql.hasPrefix("DO $s"), "\(statement.sql)")
        #expect(statement.sql.contains("CREATE ROLE \"jane\" LOGIN NOSUPERUSER CONNECTION LIMIT 5 CREATEDB VALID UNTIL $s$2030-01-01$s$;"), "\(statement.sql)")
        #expect(statement.sql.contains("GRANT \"staff\" TO \"jane\"") && statement.sql.contains("GRANT \"ops\" TO \"jane\""))
        #expect(statement.sql.contains("pg_standin.set_user_settings($s$jane$s$"), "\(statement.sql)")
        #expect(statement.sql.contains("\"session_timeout\":600") && statement.sql.contains("\"syslog_access\":\"unrestricted\""), "\(statement.sql)")
        #expect(statement.sql.contains("sha256|\(digest)|0a1b"))
        #expect(statement.sql.contains("group \"staff\" does not exist"))
        #expect(!statement.logText.contains(digest), "\(statement.logText)")
        #expect(statement.rules.contains("access.create-user"))

        // A quoted name keeps its case; a password in clear is kept as MD5 of it and the name.
        let quoted = try #require(Self.statement("CREATE USER \"Bob\" WITH PASSWORD 'Abcd1234'"))
        let md5 = RedshiftStandInPasswordVerifier.md5(password: "Abcd1234", user: "Bob").storedForm
        #expect(quoted.sql.contains("CREATE ROLE \"Bob\" LOGIN NOSUPERUSER;") && quoted.sql.contains(md5), "\(quoted.sql)")
        #expect(quoted.logText.contains("'***'") || !quoted.logText.contains("Abcd1234"), "\(quoted.logText)")

        let superuser = try #require(Self.statement("CREATE USER root PASSWORD 'md5153c434b4b77c89e6b94f12c5393af5b' CREATEUSER"))
        #expect(superuser.sql.contains("CREATE ROLE \"root\" LOGIN SUPERUSER;") && superuser.sql.contains("md5153c434b4b77c89e6b94f12c5393af5b"))
    }

    @Test("CREATE USER refuses passwords outside Redshift's rules, a missing PASSWORD, options given twice, PUBLIC, DISABLE with CREATEUSER and EXTERNALID without DISABLE")
    func createUserRefusals() throws {
        #expect(Check.refusal("CREATE USER u PASSWORD 'Ab1'", Self.admin())?.rule == "access.password-length")
        #expect(Check.refusal("CREATE USER u PASSWORD 'Abcd@1234'", Self.admin())?.rule == "access.password-characters")
        #expect(Check.refusal("CREATE USER u PASSWORD 'abcd12345'", Self.admin())?.rule == "access.password-classes")
        #expect(Check.refusal("CREATE USER u PASSWORD 'sha256|\(String(repeating: "0", count: 64))|zz'", Self.admin())?.rule == "access.password-hash")
        let missing = try #require(Check.textRefusal("CREATE USER u CREATEDB", Self.admin()))
        #expect(missing.code == "42601" && missing.message == "syntax error at end of input")
        #expect(Check.refusal("CREATE USER u PASSWORD 'Abcd1234' CREATEDB NOCREATEDB", Self.admin())?.message == "conflicting or redundant options")
        let reserved = try #require(Check.refusal("CREATE USER public PASSWORD 'Abcd1234'", Self.admin()))
        #expect(reserved.code == "42939" && reserved.message == "user name \"public\" is reserved")
        #expect(Check.refusal("CREATE USER u PASSWORD DISABLE CREATEUSER", Self.admin())?.rule == "access.password-disable")
        #expect(Check.refusal("CREATE USER u PASSWORD 'Abcd1234' EXTERNALID abc", Self.admin())?.rule == "access.externalid")
        let range = try #require(Check.refusal("CREATE USER u PASSWORD 'Abcd1234' SESSION TIMEOUT 30", Self.admin()))
        #expect(range.message == "30 is outside the valid range for SESSION TIMEOUT (60 .. 1728000)")
    }

    @Test("FEDERATION is refused inside a transaction block in Redshift's words and outside one as a gap; a user who isn't a superuser can't make users here")
    func createUserGaps() throws {
        let inBlock = try #require(Check.refusal("CREATE USER u PASSWORD DISABLE FEDERATION WITH GROUPS", Self.admin(status: "T")))
        #expect(inBlock.code == "25001" && inBlock.message == "CREATE USER cannot run inside a transaction block" && !inBlock.isGap)
        let alone = try #require(Check.refusal("CREATE USER u PASSWORD DISABLE FEDERATION WITH GROUPS", Self.admin()))
        #expect(alone.isGap && alone.message == Rules.gapSentence("FEDERATION"))
        let other = try #require(Check.refusal("CREATE USER u PASSWORD 'Abcd1234'"))
        #expect(other.isGap && other.rule == "access.not-superuser-gap")
    }

    @Test("ALTER USER changes the role and the stand-in's settings in one DO block tagged ALTER USER; RENAME marks the user renamed; SET of a native parameter goes on the role; rdsdb can't be altered")
    func alterUser() throws {
        let limits = try #require(Self.statement("ALTER USER jane CONNECTION LIMIT 7, SESSION TIMEOUT 300 NOCREATEDB"))
        #expect(limits.commandTag == "ALTER USER")
        #expect(limits.sql.contains("ALTER ROLE \"jane\" CONNECTION LIMIT 7;") && limits.sql.contains("ALTER ROLE \"jane\" NOCREATEDB;"))
        #expect(limits.sql.contains("\"session_timeout\":300") && limits.sql.contains("user \"jane\" does not exist"))

        let reset = try #require(Self.statement("ALTER USER jane RESET SESSION TIMEOUT"))
        #expect(reset.sql.contains("\"session_timeout\":null"), "\(reset.sql)")

        let renamed = try #require(Self.statement("ALTER USER jane RENAME TO janet"))
        #expect(renamed.sql.contains("ALTER ROLE \"jane\" RENAME TO \"janet\";") && renamed.sql.contains("\"renamed\":true"))
        #expect(renamed.sql.contains("set_user_settings($s$janet$s$"), "\(renamed.sql)")

        let path = try #require(Self.statement("ALTER USER jane SET search_path TO sales, public"))
        #expect(path.sql.contains("ALTER ROLE \"jane\" SET search_path TO sales, public;"), "\(path.sql)")

        #expect(Check.refusal("ALTER USER rdsdb CONNECTION LIMIT 3", Self.admin())?.message == "permission denied to alter user \"rdsdb\"")
        #expect(Check.refusal("ALTER USER jane CREATEUSER PASSWORD DISABLE", Self.admin())?.rule == "access.password-disable")
        let lock = try #require(Self.statement("ALTER USER jane NOLOGIN"))
        #expect(lock.sql.contains("ALTER ROLE \"jane\" NOLOGIN;"))
        let unlock = try #require(Self.statement("ALTER USER jane LOGIN PASSWORD 'Abcd1234'"))
        #expect(unlock.sql.contains("ALTER ROLE \"jane\" LOGIN;") && !unlock.logText.contains("Abcd1234"))
    }

    @Test("A user who isn't a superuser changes only their own password, never to DISABLE; other changes are gaps")
    func ownPassword() throws {
        var session = Check.session()
        session.user = "jane"
        let own = try #require(Self.statement("ALTER USER jane PASSWORD 'Newpass12'", session))
        #expect(own.commandTag == "ALTER USER" && own.sql.contains("set_user_settings($s$jane$s$") && !own.sql.contains("ALTER ROLE"))
        #expect(Check.refusal("ALTER USER jane PASSWORD DISABLE", session)?.message == "permission denied")
        #expect(Check.refusal("ALTER USER bob PASSWORD 'Newpass12'", session)?.isGap == true)
    }

    @Test("DROP USER [IF EXISTS] drops each user after Redshift's checks: rdsdb, the user signed in, an owner, a holder of privileges")
    func dropUser() throws {
        let drop = try #require(Self.statement("DROP USER IF EXISTS jane, bob"))
        #expect(drop.commandTag == "DROP USER")
        #expect(drop.sql.contains("RAISE INFO USING MESSAGE = $s$user \"jane\" does not exist, skipping$s$"), "\(drop.sql)")
        #expect(drop.sql.contains("DROP ROLE \"jane\";") && drop.sql.contains("DROP ROLE \"bob\";"))
        #expect(drop.sql.contains("user \"jane\" can't be dropped because the user owns some object"))
        #expect(drop.sql.contains("user \"bob\" can't be dropped because the user has a privilege on some object"))
        #expect(drop.sql.contains("current user cannot be dropped"))
        #expect(Check.refusal("DROP USER rdsdb", Self.admin())?.message == "permission denied to drop user \"rdsdb\"")
    }

    // MARK: Groups and roles

    @Test("CREATE, ALTER and DROP GROUP run as DO blocks with their tags; only a superuser creates a group")
    func groups() throws {
        let create = try #require(Self.statement("CREATE GROUP staff WITH USER jane, bob"))
        #expect(create.commandTag == "CREATE GROUP" && create.sql.contains("CREATE ROLE \"staff\" NOLOGIN;"))
        #expect(create.sql.contains("pg_standin.set_principal($s$staff$s$, $s${\"kind\":\"group\"}$s$)"), "\(create.sql)")
        #expect(create.sql.contains("GRANT \"staff\" TO \"bob\""))

        let add = try #require(Self.statement("ALTER GROUP staff ADD USER ann"))
        #expect(add.commandTag == "ALTER GROUP" && add.sql.contains("GRANT \"staff\" TO \"ann\""))
        let remove = try #require(Self.statement("ALTER GROUP staff DROP USER ann, bob"))
        #expect(remove.sql.contains("REVOKE \"staff\" FROM \"ann\"") && remove.sql.contains("REVOKE \"staff\" FROM \"bob\""))
        let rename = try #require(Self.statement("ALTER GROUP staff RENAME TO crew"))
        #expect(rename.sql.contains("ALTER ROLE \"staff\" RENAME TO \"crew\";"))

        let drop = try #require(Self.statement("DROP GROUP staff"))
        #expect(drop.commandTag == "DROP GROUP" && drop.sql.contains("group \"staff\" can't be dropped because the group has a privilege on some object"))

        let refused = try #require(Check.refusal("CREATE GROUP staff"))
        #expect(refused.code == "42501" && refused.message == "permission denied")
        #expect(Check.refusal("CREATE GROUP __mine", Self.admin())?.message == "group name \"__mine\" is reserved")
    }

    @Test("CREATE, ALTER and DROP ROLE run as DO blocks with their tags; sys: roles are Redshift's own; DROP ROLE without FORCE refuses a role that's granted or holds one")
    func roles() throws {
        let create = try #require(Self.statement("CREATE ROLE analyst EXTERNALID 'abc-123'"))
        #expect(create.commandTag == "CREATE ROLE" && create.sql.contains("CREATE ROLE \"analyst\" NOLOGIN;"))
        #expect(create.sql.contains("\"external_id\":\"abc-123\"") && create.sql.contains("\"owner\":\"puggle_admin\""), "\(create.sql)")

        let alter = try #require(Self.statement("ALTER ROLE analyst WITH OWNER TO jane, RENAME TO analysts"))
        #expect(alter.commandTag == "ALTER ROLE" && alter.sql.contains("\"owner\":\"jane\"") && alter.sql.contains("RENAME TO \"analysts\""))

        let drop = try #require(Self.statement("DROP ROLE analyst"))
        #expect(drop.commandTag == "DROP ROLE" && drop.sql.contains("cannot drop this role since it has been granted on a user"))
        #expect(drop.sql.contains("cannot drop this role since it depends on another role"))
        let force = try #require(Self.statement("DROP ROLE analyst FORCE"))
        #expect(!force.sql.contains("has been granted on a user") && force.sql.contains("DROP ROLE \"analyst\";"))

        #expect(Check.refusal("CREATE ROLE sys:mine", Self.admin())?.message == "role name \"sys:mine\" is reserved")
        #expect(Check.refusal("DROP ROLE sys:dba", Self.admin())?.message == "cannot drop system-defined role \"sys:dba\"")
    }

    // MARK: GRANT and REVOKE

    @Test("GRANT ROLE gives roles to users and roles as memberships, checking for a cycle; REVOKE ROLE takes them whoever granted them; PUBLIC is a gap and GROUP a syntax error")
    func roleGrants() throws {
        let grant = try #require(Self.statement("GRANT ROLE analyst, ROLE sys:dba TO jane WITH ADMIN OPTION, ROLE auditors"))
        #expect(grant.commandTag == "GRANT")
        #expect(grant.sql.contains("GRANT \"analyst\" TO \"jane\" WITH ADMIN OPTION;") && grant.sql.contains("GRANT \"sys:dba\" TO \"auditors\";"), "\(grant.sql)")
        #expect(grant.sql.contains("cannot grant this role, a circular dependency was detected between these roles"))
        #expect(grant.sql.contains("role \"analyst\" does not exist") && grant.sql.contains("user \"jane\" does not exist"))

        let revoke = try #require(Self.statement("REVOKE ADMIN OPTION FOR ROLE analyst FROM jane"))
        #expect(revoke.commandTag == "REVOKE" && revoke.sql.contains("REVOKE ADMIN OPTION FOR %I FROM %I GRANTED BY %I"), "\(revoke.sql)")

        #expect(Check.refusal("GRANT ROLE analyst TO PUBLIC", Self.admin())?.isGap == true)
        #expect(Check.textRefusal("GRANT ROLE analyst TO GROUP staff", Self.admin())?.message == "syntax error at or near \"GROUP\"")
    }

    @Test("System permissions go to roles only, each added to the role's list; ALL is every one of them")
    func systemPermissions() throws {
        let grant = try #require(Self.statement("GRANT CREATE USER, ACCESS SYSTEM TABLE TO ROLE monitors"))
        #expect(grant.commandTag == "GRANT")
        #expect(grant.sql.contains("pg_standin.set_system_privilege($s$monitors$s$, $s$CREATE USER$s$, true);"), "\(grant.sql)")
        #expect(grant.sql.contains("pg_standin.set_system_privilege($s$monitors$s$, $s$ACCESS SYSTEM TABLE$s$, true);"))
        let all = try #require(Self.statement("REVOKE ALL FROM ROLE monitors"))
        #expect(all.sql.components(separatedBy: "set_system_privilege").count == 35 && all.sql.contains(", false);"))
        #expect(Check.textRefusal("GRANT CREATE USER TO jane", Self.admin())?.message == "syntax error at or near \"jane\"")
    }

    @Test("GRANT and REVOKE on a table, its columns, a database, a schema and a function run as the server's, one grantee at a time")
    func objectGrants() throws {
        let select = try #require(Self.statement("GRANT SELECT ON TABLE Sales.Items TO jane WITH GRANT OPTION, GROUP staff, PUBLIC"))
        #expect(select.commandTag == "GRANT")
        #expect(select.sql.contains("GRANT SELECT ON TABLE \"sales\".\"items\" TO \"jane\" WITH GRANT OPTION;"), "\(select.sql)")
        #expect(select.sql.contains("GRANT SELECT ON TABLE \"sales\".\"items\" TO \"staff\";") && select.sql.contains("TO PUBLIC;"))
        #expect(select.sql.contains("group \"staff\" does not exist"))
        #expect(select.sql.contains("the same privilege can't be held at both the table level and the column level"))

        let all = try #require(Self.statement("GRANT select, insert, update, delete, drop, references, alter, truncate ON items TO jane"))
        #expect(all.sql.contains("GRANT ALL ON TABLE \"items\" TO \"jane\";"), "\(all.sql)")

        let columns = try #require(Self.statement("GRANT ALL (Note, id) ON items TO jane"))
        #expect(columns.sql.contains("GRANT SELECT (\"note\", \"id\") ON TABLE \"items\" TO \"jane\"") && columns.sql.contains("GRANT UPDATE (\"note\", \"id\")"))
        #expect(columns.sql.contains("column-level privileges can't be granted on a late-binding view"))

        let database = try #require(Self.statement("GRANT ALL ON DATABASE dev TO jane"))
        #expect(database.sql.contains("GRANT CREATE, TEMPORARY ON DATABASE \"dev\" TO \"jane\";"))
        let temp = try #require(Self.statement("REVOKE TEMP ON DATABASE dev FROM PUBLIC"))
        #expect(temp.commandTag == "REVOKE" && temp.sql.contains("REVOKE TEMPORARY ON DATABASE \"dev\" FROM PUBLIC;"))

        let schema = try #require(Self.statement("GRANT USAGE, CREATE ON SCHEMA sales TO ROLE analyst"))
        #expect(schema.sql.contains("GRANT USAGE, CREATE ON SCHEMA \"sales\" TO \"analyst\";") && schema.sql.contains("role \"analyst\" does not exist"))

        let function = try #require(Self.statement("GRANT EXECUTE ON FUNCTION f_add(integer, integer) TO jane"))
        #expect(function.sql.contains("GRANT EXECUTE ON FUNCTION \"f_add\"(integer, integer) TO \"jane\";"), "\(function.sql)")
        #expect(function.sql.contains("GRANT and REVOKE aren't supported for built-in functions"))
        let procedures = try #require(Self.statement("REVOKE GRANT OPTION FOR EXECUTE ON ALL PROCEDURES IN SCHEMA sales FROM jane RESTRICT"))
        #expect(procedures.sql.contains("REVOKE GRANT OPTION FOR EXECUTE ON ALL PROCEDURES IN SCHEMA \"sales\" FROM \"jane\";"))
        let language = try #require(Self.statement("REVOKE USAGE ON LANGUAGE sql FROM PUBLIC"))
        #expect(language.sql.contains("REVOKE USAGE ON LANGUAGE \"sql\" FROM PUBLIC;"))
    }

    @Test("Grants Redshift refuses are refused in its words, and what the server can't keep is a gap")
    func objectGrantRefusals() throws {
        #expect(Check.refusal("GRANT SELECT ON items TO GROUP staff WITH GRANT OPTION", Self.admin())?.message == "grant options can only be granted to individual users")
        #expect(Check.refusal("REVOKE GRANT OPTION FOR SELECT ON items FROM PUBLIC", Self.admin())?.rule == "access.grant-option")
        #expect(Check.refusal("GRANT SELECT (a) ON items TO jane WITH GRANT OPTION", Self.admin())?.rule == "access.column-grant-option")
        #expect(Check.refusal("GRANT INSERT (a) ON items TO jane", Self.admin())?.message == "invalid privilege type INSERT for column")
        #expect(Check.refusal("GRANT EXECUTE ON TABLE items TO jane", Self.admin())?.message == "invalid privilege type EXECUTE for table")
        #expect(Check.refusal("GRANT FROB ON items TO jane", Self.admin())?.message == "unrecognized privilege type \"frob\"")
        #expect(Check.refusal("GRANT DROP ON items TO jane", Self.admin())?.isGap == true)
        #expect(Check.refusal("GRANT USAGE ON DATABASE shared_db TO jane", Self.admin())?.isGap == true)
        #expect(Check.refusal("GRANT ALTER ON SCHEMA sales TO jane", Self.admin())?.isGap == true)
        #expect(Check.refusal("GRANT USAGE ON LANGUAGE plpythonu TO jane", Self.admin())?.isGap == true)
        #expect(Check.refusal("GRANT ASSUMEROLE ON 'arn:aws:iam::123456789012:role/R' TO jane FOR COPY", Self.admin())?.isGap == true)
        #expect(Check.refusal("GRANT SELECT ON items TO RLS POLICY p", Self.admin())?.isGap == true)
        let external = try #require(Check.refusal("GRANT SELECT ON EXTERNAL TABLE spectrum.t TO IAM_ROLE 'arn:aws:iam::123456789012:role/R'", Self.admin(status: "T")))
        #expect(external.message == "GRANT cannot run inside a transaction block")
        #expect(Check.textRefusal("REVOKE SELECT ON items FROM jane CASCADE", Self.admin())?.message == "syntax error at or near \"CASCADE\"")
    }

    @Test("A GRANT or REVOKE that names a datashare after ON, TO or FROM isn't the access area's")
    func datashares() throws {
        for text in ["GRANT USAGE ON DATASHARE sales TO NAMESPACE 'abc'", "GRANT EXECUTE ON PROCEDURE p() TO DATASHARE sales",
                     "REVOKE ALTER ON DATASHARE sales FROM jane"] {
            let statements = Check.rewrite(text, Self.admin())
            if case .forward(let forward) = statements {
                #expect(!forward.statements.contains { $0.rules.contains { $0.hasPrefix("access.") } }, "\(text)")
            }
        }
        let create = try #require(Self.statement("GRANT CREATE DATASHARE TO ROLE sharers"))
        #expect(create.sql.contains("$s$CREATE DATASHARE$s$"))
    }

    @Test("Scoped permissions are kept for the SVV views, users and roles only; a user who isn't a superuser can't keep them here")
    func scopedPermissions() throws {
        let grant = try #require(Self.statement("GRANT SELECT, INSERT FOR TABLES IN SCHEMA sales TO jane WITH GRANT OPTION, ROLE analyst"))
        #expect(grant.commandTag == "GRANT" && grant.rules.contains("access.scoped"))
        #expect(grant.sql.contains("INSERT INTO pg_standin.scoped_privileges AS p"), "\(grant.sql)")
        #expect(grant.sql.contains("'SCHEMA', $s$sales$s$, 'TABLES', 'SELECT'") && grant.sql.contains("schema \"sales\" does not exist"))
        let database = try #require(Self.statement("REVOKE ALL FOR SCHEMAS IN DATABASE dev FROM jane"))
        #expect(database.sql.contains("DELETE FROM pg_standin.scoped_privileges p WHERE p.scope = 'DATABASE'"), "\(database.sql)")
        #expect(database.sql.contains("'CREATE', 'USAGE', 'ALTER', 'DROP'") && database.sql.contains("current_database()"))
        #expect(Check.textRefusal("GRANT USAGE FOR SCHEMAS IN DATABASE dev TO GROUP staff", Self.admin())?.message == "syntax error at or near \"GROUP\"")
        #expect(Check.refusal("GRANT SELECT FOR TABLES IN SCHEMA sales TO jane")?.isGap == true)
    }

    @Test("ALTER DEFAULT PRIVILEGES runs as the server's, FOR USER as FOR ROLE, PROCEDURES with FUNCTIONS, one grantee at a time")
    func defaultPrivileges() throws {
        let grant = try #require(Self.statement("ALTER DEFAULT PRIVILEGES FOR USER puggle_admin IN SCHEMA sales GRANT SELECT ON TABLES TO GROUP staff, jane WITH GRANT OPTION"))
        #expect(grant.commandTag == "ALTER DEFAULT PRIVILEGES")
        #expect(grant.sql.contains("ALTER DEFAULT PRIVILEGES FOR ROLE \"puggle_admin\" IN SCHEMA \"sales\" GRANT SELECT ON TABLES TO \"staff\";"), "\(grant.sql)")
        #expect(grant.sql.contains("GRANT SELECT ON TABLES TO \"jane\" WITH GRANT OPTION;"))
        let revoke = try #require(Self.statement("ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON PROCEDURES FROM PUBLIC"))
        #expect(revoke.sql.contains("ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;"), "\(revoke.sql)")
        #expect(Check.textRefusal("ALTER DEFAULT PRIVILEGES FOR ROLE jane GRANT SELECT ON TABLES TO bob", Self.admin())?.message == "syntax error at or near \"ROLE\"")
        #expect(Check.refusal("ALTER DEFAULT PRIVILEGES GRANT SELECT ON TABLES TO GROUP staff WITH GRANT OPTION", Self.admin())?.rule == "access.grant-option")
        #expect(Check.refusal("ALTER DEFAULT PRIVILEGES FOR USER bob GRANT SELECT ON TABLES TO jane")?.isGap == true)
    }

    @Test("ALTER TABLE … ROW LEVEL SECURITY and … MASKING are gaps; other ALTER TABLEs aren't the access area's")
    func tableSecurity() throws {
        #expect(Check.refusal("ALTER TABLE sales.items ROW LEVEL SECURITY ON", Self.admin())?.rule == "access.security-gap")
        #expect(Check.refusal("ALTER TABLE items MASKING ON FOR DATASHARES", Self.admin())?.isGap == true)
        let column = try #require(Self.statement("ALTER TABLE items ADD COLUMN note VARCHAR(20)"))
        #expect(!column.rules.contains { $0.hasPrefix("access.") })
    }
}
