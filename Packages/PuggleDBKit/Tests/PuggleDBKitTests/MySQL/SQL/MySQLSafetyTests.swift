import Foundation
import Testing
@testable import PuggleDBKit

/// What a read-only MySQL connection lets through and refuses, with the sentence and the refused statement’s range, and
/// how it agrees with “ask before changing data”.
@Suite("MySQL read-only statements", .timeLimit(.minutes(1)))
struct MySQLSafetyTests {
    /// Statements a read-only connection runs.
    static let allowed: [String] = [
        "SELECT * FROM t WHERE a = 1", "select a from t for update", "SELECT a FROM t FOR SHARE SKIP LOCKED", "SELECT COUNT(*) INTO @n FROM t",
        "SELECT 1 INTO @a, @b", "WITH c AS (SELECT 1) SELECT * FROM c", "WITH RECURSIVE c (n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 3) SELECT n FROM c",
        "(SELECT 1) UNION (SELECT 2)", "TABLE t", "VALUES ROW(1, 2)", "SHOW TABLES", "SHOW ENGINE INNODB STATUS", "DESCRIBE t", "DESC t", "EXPLAIN SELECT 1",
        "EXPLAIN UPDATE t SET a = 1", "EXPLAIN FORMAT=TREE SELECT 1", "EXPLAIN ANALYZE SELECT * FROM t", "EXPLAIN FORMAT=JSON INTO @plan SELECT 1",
        "EXPLAIN FOR CONNECTION 12", "USE shop", "HELP 'select'", "DO SLEEP(1)", "SET @a = 1", "SET @a := 1, @b = (SELECT 2)", "SET SESSION sql_mode = ''",
        "SET NAMES utf8mb4 COLLATE utf8mb4_0900_ai_ci", "SET CHARACTER SET utf8mb4", "SET @@session.time_zone = '+00:00'", "SET @@time_zone = 'UTC'",
        "SET autocommit = 0", "SET LOCAL sql_safe_updates = 1", "SET TRANSACTION ISOLATION LEVEL READ COMMITTED", "SET SESSION TRANSACTION READ ONLY",
        "SET transaction_read_only = ON", "SET ROLE ALL", "SET RESOURCE GROUP batch", "START TRANSACTION READ ONLY",
        "START TRANSACTION WITH CONSISTENT SNAPSHOT", "BEGIN", "BEGIN WORK", "COMMIT", "ROLLBACK", "ROLLBACK TO SAVEPOINT s", "SAVEPOINT s",
        "RELEASE SAVEPOINT s", "CALL sys.ps_setup_show_enabled(TRUE, TRUE)", "CALL mysql.rds_show_configuration", "CALL `sys`.`table_exists`('shop', 't', @e)",
        "CALL SYS.PS_SETUP_SHOW_DISABLED_CONSUMERS()", "PREPARE s FROM 'SELECT * FROM t WHERE id = ?'", "EXECUTE s USING @id", "DEALLOCATE PREPARE s",
        "CREATE TEMPORARY TABLE tmp AS SELECT * FROM t", "CREATE TEMPORARY TABLE IF NOT EXISTS tmp (id INT)", "DROP TEMPORARY TABLE IF EXISTS tmp",
        "CHECK TABLE t", "CHECKSUM TABLE t", "/*!40101 SET NAMES utf8mb4 */", "UNLOCK TABLES", "XA RECOVER", "HANDLER t OPEN", "HANDLER t READ FIRST",
        "GET DIAGNOSTICS @n = NUMBER", "SIGNAL SQLSTATE '45000'", "SELECT /*+ SET_VAR(sort_buffer_size = 16M) */ 1",
        "DELIMITER //\nSELECT 1//\nDELIMITER ;",
    ]

    /// Statements a read-only connection refuses, and what the sentence names.
    static let refused: [(sql: String, names: String)] = [
        ("INSERT INTO t VALUES (1)", "INSERT"), ("UPDATE t SET a = 1", "UPDATE"), ("DELETE FROM t", "DELETE"), ("REPLACE INTO t VALUES (1)", "REPLACE"),
        ("LOAD DATA LOCAL INFILE 'x.csv' INTO TABLE t", "LOAD DATA"), ("CREATE TABLE t (a INT)", "CREATE TABLE"),
        ("CREATE UNIQUE INDEX i ON t (a)", "CREATE UNIQUE INDEX"), ("CREATE DEFINER=`admin`@`%` PROCEDURE p() BEGIN END", "CREATE PROCEDURE"),
        ("CREATE OR REPLACE VIEW v AS SELECT 1", "CREATE OR REPLACE VIEW"), ("CREATE ALGORITHM=MERGE SQL SECURITY INVOKER VIEW v AS SELECT 1", "CREATE VIEW"),
        ("ALTER TABLE t ADD c INT", "ALTER TABLE"), ("DROP TABLE IF EXISTS t", "DROP TABLE"), ("DROP DATABASE shop", "DROP DATABASE"),
        ("TRUNCATE TABLE t", "TRUNCATE TABLE"), ("RENAME TABLE a TO b", "RENAME TABLE"), ("GRANT SELECT ON *.* TO u", "GRANT"),
        ("REVOKE SELECT ON *.* FROM u", "REVOKE"), ("KILL 5", "KILL"), ("KILL QUERY 5", "KILL"), ("ANALYZE TABLE t", "ANALYZE TABLE"),
        ("OPTIMIZE TABLE t", "OPTIMIZE TABLE"), ("LOCK TABLES t READ", "LOCK TABLES"), ("FLUSH TABLES", "FLUSH TABLES"), ("XA COMMIT 'x'", "XA COMMIT"),
        ("START REPLICA", "START REPLICA"), ("/*!40000 ALTER TABLE t DISABLE KEYS */", "ALTER TABLE"), ("INSTALL PLUGIN x SONAME 'y.so'", "INSTALL PLUGIN"),
        ("WITH c AS (SELECT 1) DELETE FROM t", "DELETE"), ("SET PASSWORD = 'x'", "SET PASSWORD"), ("SET DEFAULT ROLE ALL TO u", "SET DEFAULT ROLE"),
        ("RESET PERSIST", "RESET PERSIST"), ("PURGE BINARY LOGS BEFORE NOW()", "PURGE BINARY LOGS"),
    ]

    @Test("Reads pass: queries, SHOW, EXPLAIN, session settings, transactions, temporary tables and the procedures known to only read: catches a read refused", arguments: allowed)
    func allowedStatements(_ sql: String) {
        #expect(MySQLStatementSafety.refusal(forStatement: sql) == nil)
        #expect(!MySQLSyntaxTesting.dialect.changesData(sql))
    }

    @Test("Writes are refused with a sentence naming the statement: catches a write slipping through a read-only connection", arguments: refused)
    func refusedStatements(_ example: (sql: String, names: String)) {
        #expect(MySQLStatementSafety.refusal(forStatement: example.sql) == "This connection is read-only, so it can’t run \(example.names).")
        #expect(MySQLSyntaxTesting.dialect.changesData(example.sql))
        #expect(MySQLSyntaxTesting.dialect.readOnlyRefusal(example.sql) == MySQLStatementSafety.refusal(forStatement: example.sql))
    }

    @Test("Writes hidden in reads are refused: files from SELECT, EXPLAIN ANALYZE of a write, a variable’s statement, a prepared write, another procedure: catches a write behind a read’s first word")
    func hiddenWrites() {
        let refusal = MySQLStatementSafety.refusal(forStatement:)
        #expect(refusal("SELECT * FROM t INTO OUTFILE '/tmp/x'") == "This connection is read-only, so it can’t run SELECT … INTO OUTFILE, which writes a file on the server.")
        #expect(refusal("SELECT 1 INTO DUMPFILE '/tmp/x'")?.contains("INTO DUMPFILE") == true)
        #expect(refusal("TABLE t INTO OUTFILE '/tmp/x'") != nil)
        #expect(refusal("EXPLAIN ANALYZE UPDATE t SET a = 1")
                == "This connection is read-only, so it can’t run EXPLAIN ANALYZE of an UPDATE, which runs it: use EXPLAIN without ANALYZE to see its plan.")
        #expect(refusal("EXPLAIN ANALYZE DELETE FROM t")?.contains("of a DELETE") == true)
        #expect(refusal("PREPARE s FROM @sql") == "This connection is read-only, so it can’t prepare a statement from a variable: what it runs can’t be known.")
        #expect(refusal("PREPARE s FROM 'DELETE FROM t'") == "This connection is read-only, so it can’t run DELETE.")
        #expect(refusal("CALL p()") == "This connection is read-only, so it can’t run the procedure p: only the procedures known to only read, like sys.ps_setup_show_enabled, run on it.")
        #expect(refusal("CALL mysql.rds_kill(5)")?.contains("the procedure mysql.rds_kill") == true)
        #expect(refusal("CALL ps_setup_show_enabled()") != nil)
        #expect(refusal("CREATE TEMPORARY TABLE tmp AS SELECT * FROM t INTO OUTFILE '/tmp/x'") != nil)
    }

    @Test("Global and persisted settings, and making transactions read-write, are refused; the session’s own settings pass: catches SET GLOBAL slipping through")
    func settings() {
        let refusal = MySQLStatementSafety.refusal(forStatement:)
        let global = "This connection is read-only, so it can’t change the server’s settings with SET GLOBAL: change this session’s with SET SESSION instead."
        #expect(refusal("SET GLOBAL max_connections = 10") == global)
        #expect(refusal("SET @@global.max_connections = 10") == global)
        #expect(refusal("SET sql_mode = '', GLOBAL max_connections = 10") == global)
        #expect(refusal("SET PERSIST max_connections = 10")?.contains("SET PERSIST") == true)
        #expect(refusal("SET @@persist_only.x = 1")?.contains("SET PERSIST") == true)
        let readWrite = "This connection is read-only, so it can’t make its transactions read-write."
        #expect(refusal("SET SESSION TRANSACTION READ WRITE") == readWrite)
        #expect(refusal("SET transaction_read_only = OFF") == readWrite)
        #expect(refusal("SET @@session.transaction_read_only = 0") == readWrite)
        #expect(refusal("START TRANSACTION READ WRITE") == readWrite)
        #expect(refusal("SET RESOURCE GROUP batch FOR 12")?.contains("SET RESOURCE GROUP") == true)
        #expect(refusal("SET transaction_read_only = 1") == nil)
    }

    @Test("Statements PuggleDB doesn’t recognize are refused, and so is the first refused statement of several, with its range: catches an unknown statement sent")
    func unknownAndSeveral() {
        #expect(MySQLStatementSafety.refusal(forStatement: "frobnicate the table") == "This connection is read-only, so it can’t run “frobnicate”: PuggleDB can’t tell that it only reads.")
        let sql = "SELECT 1;\nDELETE FROM t;\nUPDATE t SET a = 1"
        let check = MySQLStatementSafety.check(sql)
        #expect(check?.message == "This connection is read-only, so it can’t run DELETE.")
        #expect(check.map { MySQLSyntaxTesting.text($0.range, in: sql) } == "DELETE FROM t")
        #expect(MySQLStatementSafety.check("SELECT 1; SELECT 2") == nil)
        #expect(MySQLStatementSafety.check("") == nil && MySQLStatementSafety.check("-- only a comment") == nil)
    }

    @Test("The allowed procedures are written with their schema, in lower case: catches a procedure that can never match")
    func procedureList() {
        #expect(MySQLStatementSafety.readOnlyProcedures.allSatisfy { $0 == $0.lowercased() && $0.split(separator: ".").count == 2 })
        #expect(MySQLStatementSafety.readOnlyProcedures.contains("mysql.rds_show_configuration"))
    }

    @Test("A session with NO_BACKSLASH_ESCAPES reads strings its way: catches a refusal fooled by a quote the server reads differently")
    func sqlModes() {
        // Without escapes, 'a\' ends at the second quote, so the DELETE is a statement of its own.
        let sql = "SELECT 'a\\'; DELETE FROM t; SELECT '"
        #expect(MySQLStatementSafety.refusal(forStatement: sql, sqlMode: "NO_BACKSLASH_ESCAPES") == "This connection is read-only, so it can’t run DELETE.")
        #expect(MySQLSyntaxTesting.dialect(sqlMode: "NO_BACKSLASH_ESCAPES").readOnlyRefusal(sql) != nil)
    }
}
