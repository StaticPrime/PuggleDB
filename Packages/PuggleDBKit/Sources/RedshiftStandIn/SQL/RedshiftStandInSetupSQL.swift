import CryptoKit
import Foundation

/// The SQL that makes the PostgreSQL 17 server behind a local Redshift stand-in look like Amazon Redshift from inside:
/// Redshift's types (SUPER, VARBYTE, GEOMETRY, GEOGRAPHY, HLLSKETCH), its functions (GETDATE, DATEADD, LISTAGG…),
/// its system views (SVV_*, SYS_*, STV_*, STL_*, SVL_*, PG_TABLE_DEF…) in `pg_catalog`, the functions behind its SHOW
/// commands, and the hidden `pg_standin` schema that keeps what PostgreSQL has no place for: distribution styles, sort
/// keys, encodings, groups and roles, datashares, external schemas and the query log.
///
/// Everything installs into `template1` first, so every database made later has it, then into each database that
/// already exists. Installing again is harmless: a database whose objects came from the same SQL is left as it is,
/// and one set up by other SQL has its views and functions replaced (its tables and their attributes stay).
///
/// Who sees what follows Redshift's three classes (https://docs.aws.amazon.com/redshift/latest/dg/cm_chap_system-tables.html):
/// superuser-visible views show no rows to a regular user, user-visible views show a regular user their own rows
/// (all rows with SYSLOG ACCESS UNRESTRICTED), and the metadata views show what the user's privileges reach.
public enum RedshiftStandInSetupSQL {
    /// One step of the setup: SQL sent as one simple Query to each database.
    struct Part: Sendable {
        var name: String
        var sql: String
    }

    /// The parts, in the order they install.
    static let parts: [Part] = [core, types, functions, spatial, procedures, catalogViews, showFunctions, systemViews, sharing]

    /// What every part runs after: system-table changes allowed (the views live in `pg_catalog`, the schema's `pg_`
    /// prefix is reserved), notices off, and `pg_catalog` first on the path.
    static let preamble = "SET allow_system_table_mods = on;\nSET client_min_messages = warning;\nSET search_path = pg_catalog, public;\n"

    /// A digest of every part, kept as the comment of the `pg_standin` schema: a database whose comment matches has
    /// this setup already.
    static let fingerprint: String = {
        let text = parts.map { $0.name + "\n" + $0.sql }.joined(separator: "\n")
        return SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }()

    /// Sets the server up, after the users' roles and before any database is made from `template1`: the cluster-wide
    /// roles and settings, every object in `template1` (so each database made later has them), the configuration's
    /// groups (with their members), roles and identity providers, then every object in each of `databases`.
    ///
    /// - Parameters:
    ///   - configuration: What the stand-in plays: its release number (`version()`), groups, roles and identity
    ///     providers.
    ///   - databases: Databases that already exist (a server set up before), which don't get `template1`'s objects
    ///     by being made from it.
    ///   - run: Sends `sql` as one simple Query on a connection to `database`, as the server's superuser, and returns
    ///     once the server answers; it throws when the server reports an error. A database can only be made from a
    ///     template nobody is connected to, so its connection to `template1` must be closed before a database is made.
    public static func install(configuration: RedshiftStandInConfiguration, databases: [String] = [],
                               run: (_ database: String, _ sql: String) async throws -> Void) async throws {
        try await run("template1", clusterSQL(build: configuration.build))
        try await installObjects(into: "template1", run: run)
        try await run("template1", preamble + seedSQL(configuration))
        for database in databases {
            try await installObjects(into: database, run: run)
        }
    }

    /// Every part, then the fingerprint, into one database. Views and functions from a different setup go first, so
    /// a changed view can be made again. A database that has this setup already is left as it is.
    static func installObjects(into database: String, run: (_ database: String, _ sql: String) async throws -> Void) async throws {
        try await run(database, preamble + refreshSQL)
        for part in parts {
            try await run(database, preamble + unlessInstalled(part.sql))
        }
        try await run(database, preamble + unlessInstalled("COMMENT ON SCHEMA pg_standin IS '" + fingerprint + "';"))
    }

    /// Runs `sql` (statements of a part) only in a database that hasn't this setup yet, as one DO block that executes
    /// them. Installing the same setup again then rewrites nothing and takes no lock: a SHOW running meanwhile keeps
    /// its function and row type, a query keeps its views, and DDL keeps its event triggers. A part sent as itself
    /// would drop and make again what it can't replace in place, and replace every view under an exclusive lock.
    static func unlessInstalled(_ sql: String) -> String {
        let body = """
            BEGIN
                IF to_regnamespace('pg_standin') IS NOT NULL
                   AND coalesce(obj_description(to_regnamespace('pg_standin'), 'pg_namespace'), '') = '\(fingerprint)' THEN
                    RETURN;
                END IF;
                EXECUTE \(RedshiftStandInSQLText.dollarQuoted(sql));
            END
            """
        return "DO " + RedshiftStandInSQLText.dollarQuoted(body) + ";"
    }

    /// Drops what an earlier, different setup made in `pg_catalog` (every view and routine there with an OID past the
    /// server's own, other than extensions' and types' own), so the parts can make them again. Types, tables and
    /// attributes stay.
    static var refreshSQL: String {
        """
        DO $refresh$
        DECLARE
            object record;
        BEGIN
            IF to_regnamespace('pg_standin') IS NOT NULL
               AND coalesce(obj_description(to_regnamespace('pg_standin'), 'pg_namespace'), '') = '\(fingerprint)' THEN
                RETURN;
            END IF;
            -- A view or routine an earlier CASCADE took with it is skipped: its OID no longer names anything.
            FOR object IN SELECT c.oid AS id FROM pg_class c
                           WHERE c.relnamespace = 'pg_catalog'::regnamespace AND c.relkind = 'v' AND c.oid >= 16384 LOOP
                IF EXISTS (SELECT FROM pg_class WHERE oid = object.id) THEN
                    EXECUTE 'DROP VIEW ' || object.id::regclass || ' CASCADE';
                END IF;
            END LOOP;
            FOR object IN SELECT p.oid AS id, p.prokind FROM pg_proc p
                           WHERE p.pronamespace IN ('pg_catalog'::regnamespace, coalesce(to_regnamespace('pg_standin'), 0))
                             AND p.oid >= 16384
                             AND NOT EXISTS (SELECT FROM pg_type t WHERE p.oid IN (t.typinput, t.typoutput, t.typreceive,
                                                                                     t.typsend, t.typmodin, t.typmodout))
                             AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.objid = p.oid AND d.deptype IN ('i', 'e')) LOOP
                IF NOT EXISTS (SELECT FROM pg_proc WHERE oid = object.id) THEN
                    CONTINUE;
                ELSIF object.prokind = 'a' THEN
                    EXECUTE 'DROP AGGREGATE ' || object.id::regprocedure || ' CASCADE';
                ELSIF object.prokind = 'p' THEN
                    EXECUTE 'DROP PROCEDURE ' || object.id::regprocedure || ' CASCADE';
                ELSE
                    EXECUTE 'DROP FUNCTION ' || object.id::regprocedure || ' CASCADE';
                END IF;
            END LOOP;
        END
        $refresh$;
        """
    }

    /// The cluster-wide part, run once: Redshift's internal superuser `rdsdb` (whose role
    /// settings hold the cluster's own registries), Redshift's system roles, and the session settings Redshift's
    /// string and date rules need, for a server not started with them.
    static func clusterSQL(build: String) -> String {
        """
        SET client_min_messages = warning;
        DO $cluster$
        DECLARE
            system_role record;
        BEGIN
            IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = 'rdsdb') THEN
                CREATE ROLE rdsdb NOLOGIN SUPERUSER;
            END IF;
            EXECUTE format('ALTER ROLE rdsdb SET pg_standin.backend_superuser = %L', current_user);
            EXECUTE format('ALTER ROLE rdsdb SET pg_standin.build = %L', \(RedshiftStandInSQLText.dollarQuoted(build)));
            FOR system_role IN SELECT * FROM (VALUES
                ('sys:superuser', 'ACCESS CATALOG,ACCESS SYSTEM TABLE,ALTER DEFAULT PRIVILEGES,ALTER TABLE,ALTER USER,ANALYZE,CANCEL,CREATE MODEL,CREATE OR REPLACE EXTERNAL FUNCTION,CREATE OR REPLACE FUNCTION,CREATE OR REPLACE PROCEDURE,CREATE OR REPLACE VIEW,CREATE ROLE,CREATE SCHEMA,CREATE TABLE,CREATE USER,DROP FUNCTION,DROP PROCEDURE,DROP ROLE,DROP SCHEMA,DROP TABLE,DROP USER,DROP VIEW,EXPLAIN MODEL,GRANT,IGNORE RLS,REFRESH MATERIALIZED VIEW,REVOKE,TRUNCATE TABLE,VACUUM'),
                ('sys:secadmin', 'ACCESS SYSTEM TABLE,ALTER USER,CREATE ROLE,CREATE USER,DROP ROLE,DROP USER,GRANT,REVOKE'),
                ('sys:dba', 'ALTER DEFAULT PRIVILEGES,ALTER TABLE,CREATE OR REPLACE FUNCTION,CREATE OR REPLACE PROCEDURE,CREATE OR REPLACE VIEW,CREATE SCHEMA,CREATE TABLE,DROP FUNCTION,DROP PROCEDURE,DROP SCHEMA,DROP TABLE,DROP VIEW,REFRESH MATERIALIZED VIEW,TRUNCATE TABLE'),
                ('sys:operator', 'ACCESS CATALOG,ACCESS SYSTEM TABLE,ANALYZE,CANCEL,VACUUM'),
                ('sys:monitor', 'ACCESS CATALOG,ACCESS SYSTEM TABLE')) AS r(name, privileges) LOOP
                IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = system_role.name) THEN
                    EXECUTE format('CREATE ROLE %I NOLOGIN', system_role.name);
                END IF;
                EXECUTE format('ALTER ROLE %I SET pg_standin.principal = %L', system_role.name, 'role');
                EXECUTE format('ALTER ROLE %I SET pg_standin.system_role = %L', system_role.name, 'true');
                EXECUTE format('ALTER ROLE %I SET pg_standin.system_privileges = %L', system_role.name, system_role.privileges);
            END LOOP;
        END
        $cluster$;
        ALTER ROLE ALL SET standard_conforming_strings = off;
        ALTER ROLE ALL SET escape_string_warning = off;
        ALTER ROLE ALL SET datestyle = 'ISO, MDY';
        ALTER ROLE ALL SET timezone = 'UTC';
        ALTER ROLE ALL SET extra_float_digits = 0;
        """
    }

    /// Creates the PostgreSQL role a Redshift user's sessions run as, or brings an existing one up to date: it signs
    /// in with `backendPassword` (never the user's own password) and is a superuser exactly when `superuser` is set
    /// (Redshift's CREATEUSER).
    public static func createUserSQL(name: String, backendPassword: String, superuser: Bool) -> String {
        let body = """
        BEGIN
            IF EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = \(RedshiftStandInSQLText.dollarQuoted(name))) THEN
                EXECUTE format('ALTER ROLE %I WITH LOGIN \(superuser ? "SUPERUSER" : "NOSUPERUSER") PASSWORD %L', \(RedshiftStandInSQLText.dollarQuoted(name)), \(RedshiftStandInSQLText.dollarQuoted(backendPassword)));
            ELSE
                EXECUTE format('CREATE ROLE %I WITH LOGIN \(superuser ? "SUPERUSER" : "NOSUPERUSER") PASSWORD %L', \(RedshiftStandInSQLText.dollarQuoted(name)), \(RedshiftStandInSQLText.dollarQuoted(backendPassword)));
            END IF;
        END
        """
        return "DO " + RedshiftStandInSQLText.dollarQuoted(body)
    }

    /// The account's ID (a cluster setting), and the configuration's groups (with their members), roles and identity
    /// providers, made or brought up to date once the users' roles exist.
    static func seedSQL(_ configuration: RedshiftStandInConfiguration) -> String {
        // The account's ID, which SVV_DATASHARES gives as a share's producer_account.
        var statements = ["SELECT pg_standin.set_role_setting('rdsdb', 'account_id', \(RedshiftStandInSQLText.dollarQuoted(configuration.account)))"]
        for group in configuration.groups {
            let members = configuration.users.filter { $0.groups.contains(group) }.map(\.name)
            statements.append("SELECT pg_standin.seed_principal(\(RedshiftStandInSQLText.dollarQuoted(group)), 'group', ARRAY[\(members.map(RedshiftStandInSQLText.dollarQuoted).joined(separator: ", "))]::text[])")
        }
        for role in configuration.roles {
            statements.append("SELECT pg_standin.seed_principal(\(RedshiftStandInSQLText.dollarQuoted(role)), 'role', ARRAY[]::text[])")
        }
        for provider in configuration.identityProviders {
            let attributes = RedshiftStandInSQLText.json(["name": provider.name, "type": provider.type, "namespace": provider.namespace,
                                                          "params": nil, "enabled": true])
            statements.append("SELECT pg_standin.seed_identity_provider(\(RedshiftStandInSQLText.dollarQuoted(attributes)))")
        }
        return statements.map { $0 + ";" }.joined(separator: "\n")
    }

    /// One statement that brings a database's copy of the query log up to date: `records` are written over the rows
    /// with their IDs, and with `replace` every other row goes (a first push into a database, so rows from an earlier
    /// run don't show). Each record's query group and, when the front knows it, its kind go with it. Run it as the
    /// superuser in the database a statement that reads the log runs in.
    public static func queryLogSQL(_ records: [RedshiftStandInQueryRecord], replace: Bool) -> String {
        let rows = records.map { record -> String in
            let members: [(String, String)] = [
                ("id", String(record.id)),
                ("session", String(record.session)),
                ("user", RedshiftStandInSQLText.jsonString(record.user)),
                ("database", RedshiftStandInSQLText.jsonString(record.database)),
                ("text", RedshiftStandInSQLText.jsonString(record.text)),
                ("deployment", RedshiftStandInSQLText.jsonString(record.deployment.rawValue)),
                ("started", epochText(record.startedAt)),
                ("ended", record.endedAt.map(epochText) ?? "null"),
                ("status", RedshiftStandInSQLText.jsonString(record.status.rawValue)),
                ("rows", record.rows.map { String($0) } ?? "null"),
                ("error", record.error.map(RedshiftStandInSQLText.jsonString) ?? "null"),
                ("label", record.label.map(RedshiftStandInSQLText.jsonString) ?? "null"),
                ("type", record.queryType.map(RedshiftStandInSQLText.jsonString) ?? "null"),
            ]
            return "{" + members.map { RedshiftStandInSQLText.jsonString($0.0) + ":" + $0.1 }.joined(separator: ",") + "}"
        }
        return "SELECT pg_standin.put_queries(" + RedshiftStandInSQLText.dollarQuoted("[" + rows.joined(separator: ",") + "]")
            + ", " + (replace ? "true" : "false") + ")"
    }

    /// Seconds since 1970 with microseconds, as JSON.
    private static func epochText(_ date: Date) -> String {
        let microseconds = (date.timeIntervalSince1970 * 1_000_000).rounded()
        let whole = Int64(microseconds)
        let seconds = whole / 1_000_000
        let fraction = abs(whole % 1_000_000)
        return String(seconds) + "." + String(format: "%06d", fraction)
    }
}
