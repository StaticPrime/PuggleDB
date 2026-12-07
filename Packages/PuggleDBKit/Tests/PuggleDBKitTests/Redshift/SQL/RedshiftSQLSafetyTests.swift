import Foundation
import Testing
@testable import PuggleDBKit

/// What a read-only Redshift connection refuses, and which statements must run outside a transaction block.
@Suite("Redshift read-only checks")
struct RedshiftSQLSafetyTests {
    let dialect = RedshiftDialect()

    private func refusal(_ verb: String) -> String { "This connection is read-only, so it can’t run \(verb)." }

    @Test("Statements that change data, structure, the cluster or S3 are refused, each named: catches COPY, UNLOAD, VACUUM or ANALYZE run on a read-only connection")
    func refused() {
        let cases: [(sql: String, verb: String)] = [
            ("INSERT INTO t VALUES (1)", "INSERT"),
            ("update t set a = 1", "UPDATE"),
            ("DELETE FROM t", "DELETE"),
            ("MERGE INTO t USING s ON t.id = s.id WHEN MATCHED THEN DELETE", "MERGE"),
            ("TRUNCATE t", "TRUNCATE"),
            ("COPY t FROM 's3://bucket/key' IAM_ROLE default", "COPY"),
            ("UNLOAD ('SELECT 1') TO 's3://bucket/key' IAM_ROLE default", "UNLOAD"),
            ("VACUUM", "VACUUM"),
            ("vacuum delete only t to 75 percent", "VACUUM"),
            ("ANALYZE t", "ANALYZE"),
            ("ANALYZE COMPRESSION t", "ANALYZE COMPRESSION"),
            ("CREATE TEMP TABLE x (a int)", "CREATE TEMP TABLE"),
            ("CREATE TABLE x AS SELECT 1", "CREATE TABLE"),
            ("CREATE OR REPLACE PROCEDURE p() AS $$ BEGIN NULL; END; $$ LANGUAGE plpgsql", "CREATE OR REPLACE PROCEDURE"),
            ("SELECT * INTO x FROM t", "SELECT … INTO"),
            ("SELECT a, b INTO TEMP x FROM t", "SELECT … INTO"),
            ("ALTER TABLE t ADD COLUMN c int", "ALTER TABLE"),
            ("DROP VIEW v", "DROP VIEW"),
            ("GRANT SELECT ON t TO u", "GRANT"),
            ("REVOKE SELECT ON t FROM u", "REVOKE"),
            ("COMMENT ON TABLE t IS 'x'", "COMMENT"),
            ("REFRESH MATERIALIZED VIEW mv", "REFRESH MATERIALIZED VIEW"),
            ("ATTACH RLS POLICY p ON t TO ROLE r", "ATTACH RLS POLICY"),
            ("DETACH MASKING POLICY m ON t(c) FROM PUBLIC", "DETACH MASKING POLICY"),
            ("CALL sp_load(1)", "CALL"),
            ("EXECUTE p(1)", "EXECUTE"),
            ("CANCEL 1234", "CANCEL"),
            ("BEGIN READ WRITE", "BEGIN READ WRITE"),
            ("START TRANSACTION READ WRITE", "START TRANSACTION READ WRITE"),
            ("SET SESSION CHARACTERISTICS AS TRANSACTION READ WRITE", "SET … READ WRITE"),
            ("SET transaction_read_only = off", "SET transaction_read_only"),
            ("SET default_transaction_read_only TO false", "SET default_transaction_read_only"),
            ("RESET ALL", "RESET ALL"),
            ("RESET transaction_read_only", "RESET transaction_read_only"),
            ("SET standard_conforming_strings = on", "SET standard_conforming_strings"),
            ("SET standard_conforming_strings TO 'on'", "SET standard_conforming_strings"),
            ("SELECT pg_terminate_backend(1234)", "PG_TERMINATE_BACKEND"),
            ("SELECT \"PG_CANCEL_BACKEND\"(1234)", "PG_CANCEL_BACKEND"),
            ("SELECT set_config('search_path', 'x', false)", "SET_CONFIG"),
            ("SELECT change_session_priority(1234, 'high')", "CHANGE_SESSION_PRIORITY"),
            ("WITH x AS (SELECT 1) INSERT INTO t SELECT * FROM x", "INSERT"),
            ("WITH d AS (DELETE FROM t) SELECT 1", "DELETE"),
            ("EXPLAIN ANALYZE DELETE FROM t", "DELETE"),
            ("PREPARE p (int) AS DELETE FROM t WHERE id = $1", "DELETE"),
            ("PREPARE TRANSACTION 'x'", "PREPARE TRANSACTION"),
            ("DECLARE c CURSOR FOR SELECT * INTO x FROM t", "SELECT … INTO"),
            ("frobnicate the cluster", "FROBNICATE"),
            ("SELECT 1; DELETE FROM t", "DELETE"),
            ("/* first */ -- then\n DELETE FROM t", "DELETE"),
            ("((DELETE FROM t))", "DELETE"),
        ]
        for (sql, verb) in cases {
            #expect(dialect.readOnlyRefusal(sql) == refusal(verb), "\(sql)")
            #expect(dialect.changesData(sql), "\(sql)")
        }
    }

    @Test("Reading and the session's own statements run: SELECT, WITH, SHOW, DESC, EXPLAIN, transactions, settings, cursors")
    func allowed() {
        let statements = [
            "", "  ", "-- just a comment", "SELECT * FROM t", "select 1", "WITH x AS (SELECT 1) SELECT * FROM x", "(SELECT 1) UNION (SELECT 2)",
            "VALUES (1)", "SHOW search_path", "SHOW TABLES FROM SCHEMA dev.public", "SHOW DATABASES", "DESC DATASHARE d",
            "EXPLAIN SELECT * FROM t", "EXPLAIN VERBOSE SELECT 1", "BEGIN", "BEGIN READ ONLY", "START TRANSACTION ISOLATION LEVEL SERIALIZABLE",
            "COMMIT", "END", "ROLLBACK", "ABORT", "SET search_path TO sales, public", "SET transaction_read_only TO on",
            "SET default_transaction_read_only = true", "SET standard_conforming_strings = off", "SET SESSION TIMEZONE TO 'UTC'",
            "RESET search_path", "USE dev", "DECLARE c CURSOR FOR SELECT * FROM t", "FETCH NEXT FROM c", "CLOSE c",
            "PREPARE p (int) AS SELECT $1", "DEALLOCATE p", "SELECT pg_backend_pid(), current_user", "SELECT 'DELETE FROM t'",
            "SELECT $$; DELETE FROM t; $$", "SELECT 1 -- ; DELETE FROM t", "SELECT 'it\\'s'", "SELECT intotal, into_x FROM t",
            "SELECT a AS \"into\" FROM t", "SELECT 1; SELECT 2;", "SELECT 1 /* a /* b */ c */",
        ]
        for sql in statements {
            #expect(dialect.readOnlyRefusal(sql) == nil, "\(sql)")
            #expect(!dialect.changesData(sql), "\(sql)")
        }
    }

    @Test("A statement can't hide in a string or comment that a differently set session ends elsewhere: catches 'a\\'; DELETE …' and /* /* */ ; DELETE …")
    func hiding() {
        // Redshift reads each as one SELECT; read with backslashes as plain text, or with comments that don't nest, a
        // DELETE runs. Either way it's refused.
        #expect(dialect.readOnlyRefusal(#"SELECT 'a\'; DELETE FROM t; --'"#) == refusal("DELETE"))
        #expect(dialect.readOnlyRefusal("SELECT 1 /* /* */ ; DELETE FROM t; /* */") == refusal("DELETE"))
        // Redshift's own reading finds these.
        #expect(dialect.readOnlyRefusal(#"SELECT 'a\\'; DELETE FROM t; --'"#) == refusal("DELETE"))
        #expect(dialect.readOnlyRefusal(#"SELECT 'a\' /* '; DELETE FROM t; /* */ "#) == refusal("DELETE"))
        #expect(dialect.readOnlyRefusal("SELECT 1 /* */ ; DELETE FROM t") == refusal("DELETE"))
        // A body or a quoted name holds a semicolon in every reading.
        #expect(dialect.readOnlyRefusal(#"SELECT $$ \' /* ; $$, "a;b" FROM t"#) == nil)
    }

    @Test("Statements that must run outside a transaction block: those Redshift runs only on their own or that commit, and those that begin or end one")
    func outsideTransactionBlock() {
        let outside = [
            "VACUUM", "vacuum delete only t", "/* nightly */ VACUUM SORT ONLY t", "CREATE DATABASE reports", "DROP DATABASE reports",
            "CREATE EXTERNAL TABLE spectrum.events (id int) STORED AS PARQUET LOCATION 's3://bucket/events/'",
            "ALTER TABLE t APPEND FROM staging", "ALTER TABLE t ALTER COLUMN c TYPE varchar(300)", "CREATE LIBRARY l LANGUAGE plpythonu FROM 's3://b/l.zip'",
            "ALTER DATABASE d ISOLATION LEVEL SNAPSHOT", "COPY t FROM 's3://bucket/key/' IAM_ROLE 'arn:aws:iam::123456789012:role/r' JOB CREATE load_t AUTO ON",
            "COPY JOB DROP load_t", "GRANT SELECT ON EXTERNAL TABLE spectrum.events TO IAM_ROLE 'arn:aws:iam::123456789012:role/r'",
            "BEGIN", "START TRANSACTION", "COMMIT", "END", "ROLLBACK", "ABORT", "TRUNCATE t", "SELECT 1; VACUUM", "SELECT 1;\n-- then\nTRUNCATE t",
        ]
        for sql in outside {
            #expect(dialect.mustRunOutsideTransactionBlock(sql), "\(sql)")
        }
        let inside = [
            "SELECT 1", "CREATE TABLE t (a int)", "CREATE TABLE database (id int)", "CREATE SCHEMA s", "INSERT INTO t VALUES (1)",
            "ALTER TABLE t ADD COLUMN c int", "ALTER TABLE t ALTER DISTKEY type", "GRANT SELECT ON t TO u", "COPY t FROM 's3://bucket/key' IAM_ROLE default",
            "DROP TABLE t", "SELECT 'VACUUM'", "-- VACUUM", "SELECT $$ BEGIN; COMMIT; $$", "COPY t FROM 's3://bucket/key' IAM_ROLE default JOB_NAME_IS_NOT_A_JOB",
            "CREATE EXTERNAL SCHEMA s FROM DATA CATALOG DATABASE 'd' IAM_ROLE default",
        ]
        for sql in inside {
            #expect(!dialect.mustRunOutsideTransactionBlock(sql), "\(sql)")
        }
    }
}
