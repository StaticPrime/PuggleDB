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
        "CALL sys.PS_SETUP_SHOW_DISABLED_CONSUMERS()", "PREPARE s FROM 'SELECT * FROM t WHERE id = ?'", "EXECUTE s USING @id", "DEALLOCATE PREPARE s",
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

    // MARK: Statements the server reads another way

    /// Whether a read-only connection refuses each of these, as a session that connected with `sqlMode` checks them.
    private func expectRefused(_ statements: [String], sqlMode: String = "", sourceLocation: SourceLocation = #_sourceLocation) {
        for sql in statements {
            #expect(MySQLStatementSafety.refusal(forStatement: sql, sqlMode: sqlMode) != nil, "\(sql.debugDescription)", sourceLocation: sourceLocation)
            #expect(MySQLSyntaxTesting.dialect(sqlMode: sqlMode).changesData(sql), "\(sql.debugDescription)", sourceLocation: sourceLocation)
        }
    }

    private func expectAllowed(_ statements: [String], sqlMode: String = "", sourceLocation: SourceLocation = #_sourceLocation) {
        for sql in statements {
            let refusal = MySQLStatementSafety.refusal(forStatement: sql, sqlMode: sqlMode)
            #expect(refusal == nil, "\(sql.debugDescription): \(refusal ?? "")", sourceLocation: sourceLocation)
        }
    }

    @Test("Everything after SET NAMES and SET CHARACTER SET is checked: catches SET NAMES utf8mb4, GLOBAL max_connections = 10")
    func assignmentsAfterNames() {
        expectRefused(["SET NAMES utf8mb4, GLOBAL max_connections = 10", "SET NAMES DEFAULT, PERSIST max_connections = 10",
                       "SET NAMES 'utf8mb4' COLLATE utf8mb4_bin, @@global.max_connections = 10", "SET CHARACTER SET utf8mb4, GLOBAL max_connections = 10",
                       "SET CHARSET utf8mb4, GLOBAL max_connections = 10", "SET CHAR SET utf8mb4, PERSIST_ONLY max_connections = 10",
                       "SET NAMES utf8mb4, SESSION transaction_read_only = OFF", "SET @a = 1, NAMES utf8mb4, GLOBAL max_connections = 10",
                       "SET NAMES utf8mb4, @a = (SELECT 1, 2), LOCAL transaction_read_only = 0"])
        expectAllowed(["SET NAMES utf8mb4, @a = 1", "SET CHARACTER SET utf8mb4, SESSION sql_safe_updates = 1", "SET CHAR SET 'utf8mb4'", "SET NAMES `utf8mb4`",
                       "SET @a = 1, NAMES utf8mb4 COLLATE utf8mb4_bin, time_zone = '+00:00'"])
    }

    @Test("READ WRITE is looked for in the whole of SET TRANSACTION: catches ISOLATION LEVEL READ COMMITTED, READ WRITE")
    func readWriteTransactions() {
        expectRefused(["SET TRANSACTION ISOLATION LEVEL READ COMMITTED, READ WRITE", "SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ WRITE",
                       "set local transaction isolation level serializable, read /* now */ write", "SET SESSION TRANSACTION READ WRITE, ISOLATION LEVEL READ COMMITTED",
                       "START TRANSACTION WITH CONSISTENT SNAPSHOT, READ WRITE"])
        expectAllowed(["SET TRANSACTION ISOLATION LEVEL READ COMMITTED, READ ONLY", "SET SESSION TRANSACTION READ ONLY, ISOLATION LEVEL READ UNCOMMITTED",
                       "START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY"])
    }

    @Test("A variable’s scope, its dot and its name are read apart, quoted or spaced: catches SET @@global.`max_connections`, and the session’s reads turned to writes the same way")
    func quotedAndSpacedScopes() {
        expectRefused(["SET @@global.`max_connections` = 10", "SET @@global .max_connections = 10", "SET @@global . `max_connections` = 10",
                       "SET @@GLOBAL/**/./**/max_connections = 10", "SET @@persist.`max_connections` = 10", "SET @@persist_only .max_connections = 10",
                       "SET @@`global`.max_connections = 10", "SET `global`.max_connections = 10", "SET @@session.`transaction_read_only` = 0",
                       "SET @@session .transaction_read_only = 0", "SET @@local . `transaction_read_only` = OFF", "SET @@`transaction_read_only` = 0",
                       "SET SESSION `transaction_read_only` = 0", "SET `transaction_read_only` := 'OFF'", "SET @@session.transaction_read_only = DEFAULT"])
        // The server compares variables’ names without accents, so this is transaction_read_only’s too.
        expectRefused(["SET SESSION tránsaction_read_only = 0", "SET @@tránsaction_read_only = OFF"])
        expectAllowed(["SET @@session.`time_zone` = '+00:00'", "SET @@session . sql_mode = ''", "SET @@session.`transaction_read_only` = 1",
                       "SET `transaction_read_only` = 'ON'", "SET @`global` = 1, @'persist' = 2"])
    }

    @Test("Settings of the session that reach the server’s logs are refused however they’re written: catches SET gtid_next, which puts the next transaction in the binary log under a number of its own")
    func serverLogSettings() {
        expectRefused(["SET gtid_next = '3E11FA47-71CA-11E1-9E33-C80AA9429562:23'", "SET SESSION GTID_NEXT := 'ANONYMOUS'", "SET LOCAL `gtid_next` = 'AUTOMATIC'",
                       "SET @@gtid_next = 'AUTOMATIC'", "SET @@SESSION.gtid_next = 'AUTOMATIC'", "SET @@local . `gtid_next` = 'AUTOMATIC'", "SET @@`gtid_next` = 'AUTOMATIC'",
                       "SET @a = 1, gtid_next = 'AUTOMATIC'", "SET NAMES utf8mb4, SESSION sql_log_bin = 0", "/*!80000 SET sql_log_bin = 0 */",
                       "SET /*!50503 sql_log_bin = 0, */ @a = 1", "SET sql_log_bin = 0", "SET @@session.sql_log_bin = DEFAULT", "SET SESSION binlog_format = 'STATEMENT'",
                       "SET binlog_row_image = MINIMAL", "SET binlog_rows_query_log_events = 1", "SET original_commit_timestamp = 1", "SET original_server_version = 1",
                       "SET immediate_server_version = 1", "SET pseudo_thread_id = 5", "SET pseudo_replica_mode = ON", "SET pseudo_slave_mode = ON",
                       "SET rbr_exec_mode = 'IDEMPOTENT'", "SET sql_log_off = ON", "SET SESSION debug = 'd:t:o,/tmp/trace'", "SET debug_sync = 'RESET'"])
        expectAllowed(["SET @gtid_next = 'AUTOMATIC'", "SET SESSION session_track_gtids = 'OWN_GTID'", "SET long_query_time = 0.1", "SET profiling = 1",
                       "SET SESSION sql_quote_show_create = 1, sql_safe_updates = 0", "SELECT @@gtid_next, @@sql_log_bin"])
        #expect(MySQLStatementSafety.refusal(forStatement: "SET @@SESSION.GTID_NEXT = 'AUTOMATIC'")
                == "This connection is read-only, so it can’t set gtid_next: it changes what the server writes to its logs, not only this session.")
    }

    @Test("A statement with a version comment is checked with its text and without it, whatever its version: catches a write behind a comment the server skips, or runs")
    func versionComments() {
        for version in ["50001", "80000", "80046", "80413", "90704", "99999", "261000", "999999"] {
            expectRefused(["/*!\(version) SELECT */ DROP TABLE t", "/*!\(version) SELECT 1 */ SET SESSION transaction_read_only = OFF",
                           "/*!\(version) SELECT '*/ DROP TABLE t -- '", "SELECT /*!\(version) '*/ 1 INTO OUTFILE '/tmp/x' -- '", "/*!\(version) DROP TABLE t */",
                           "SELECT 1 /*!\(version) INTO OUTFILE '/tmp/x' */", "SELECT /*!\(version) /* */ 1 */ INTO OUTFILE '/tmp/x'",
                           "EXPLAIN /*!\(version) FORMAT=TREE */ ANALYZE DELETE FROM t", "EXPLAIN /*!\(version) ANALYZE */ UPDATE t SET a = 1",
                           "SET /*!\(version) SESSION */ /*!50000 GLOBAL */ max_connections = 10", "CALL sys./*!\(version) table_exists('a', 'b', @c) */ p()"])
            expectAllowed(["SELECT /*!\(version) SQL_NO_CACHE */ * FROM t", "/*!\(version) SET NAMES utf8mb4 */", "SELECT 1 /*!\(version) + 1 */", "/*!\(version) */ SELECT 1"])
        }
        // Run or skipped each on its own: the first one’s text makes the second’s a write.
        expectRefused(["/*!80000 SELECT 1 */ /*!90000 INTO OUTFILE '/tmp/x' */", "SELECT /*!90000 1 */ /*!80000 , 2 INTO OUTFILE '/tmp/x' */"])
        // A comment in a running version comment is a version comment too, and its end ends both.
        expectRefused(["/*!50001 SELECT 1 /*!50001 INTO OUTFILE '/tmp/x' */", "/*!SELECT 1 /*! INTO OUTFILE '/tmp/x' */"])
        // MySQL 8.0 takes five digits of six, and the sixth as text; later versions all six, with white space after them.
        expectRefused(["/*!5000010 SELECT */ DROP TABLE t", "SELECT /*!500001 '*/ 1 INTO OUTFILE '/tmp/x' -- '", "SELECT /*!080000 1 */ INTO OUTFILE '/tmp/x'",
                       "/*!500001 */ SELECT 1 INTO OUTFILE '/tmp/x'", "SELECT 1 /*!999999 INTO OUTFILE '/tmp/x' */"])
        let message = MySQLStatementSafety.refusal(forStatement: "/*!99999 SELECT */ DROP TABLE t")
        #expect(message?.hasPrefix("This connection is read-only, so it can’t run DROP TABLE.") == true && message?.contains("/*!99999") == true)
    }

    @Test("-- starts a comment only before ASCII white space or a control character, and one ends only at a line feed: catches code the server runs after --, or after a carriage return")
    func lineComments() {
        for space in ["\u{A0}", "\u{85}", "\u{2003}", "\u{2028}", "\u{3000}", "\u{FEFF}"] {
            expectRefused(["SELECT 1 --\(space)x FROM (SELECT 1 AS \(space)x) t INTO OUTFILE '/tmp/x'", "SELECT 1 --\(space)\n INTO OUTFILE '/tmp/x'"])
        }
        expectRefused(["SELECT 1 -- \r '\nINTO OUTFILE '/tmp/x' -- '", "SELECT 1 # \r '\nINTO OUTFILE '/tmp/x' # '", "-- \r SELECT 1;\nDROP TABLE t"])
        expectAllowed(["SELECT 1 -- INTO OUTFILE '/tmp/x'", "SELECT 1 --\tINTO OUTFILE '/tmp/x'", "SELECT 1 --\u{1}INTO OUTFILE '/tmp/x'", "SELECT 1 # INTO OUTFILE '/tmp/x'\n, 2",
                       "SELECT 1 -- note\r\n, 2"])
    }

    @Test("A backslash is read both as an escape and as itself, and \"…\" both as a string and as a name: catches a string ended where the session’s new sql_mode ends it")
    func backslashes() {
        let write = "INTO OUTFILE '/tmp/x'"
        for mode in ["", "NO_BACKSLASH_ESCAPES", "ANSI_QUOTES", "ANSI_QUOTES,NO_BACKSLASH_ESCAPES", "STRICT_TRANS_TABLES"] {
            expectRefused(["SELECT '\\' \(write) -- '", "SELECT \"\\\" \(write) -- \"", "SELECT @\"\\\" \(write) -- \"", "SELECT @'\\' \(write) -- '", "SELECT N'\\' \(write) -- '",
                           "SELECT _utf8mb4'\\' \(write) -- '", "SELECT '\\'', \"\\\" \(write) -- \"", "SELECT '\\\\' \(write) -- '", "SELECT '\\'' \(write) -- '",
                           "SET @a = '\\', GLOBAL max_connections = 10 -- '", "PREPARE s FROM \"DELETE FROM t\"", "PREPARE s FROM 'SELECT \\'\\\\\\' INTO OUTFILE \\\\\\'x\\'\\''"], sqlMode: mode)
        }
        expectAllowed(["SELECT 'it\\'s; ok'", "SELECT * FROM t WHERE a LIKE 'x\\_y' AND b = 'C:\\\\new'", "SELECT 'a\\'b' AS c, \"d\\\"e\"", "SET @a = 'it\\'s 4, 5', @b = 2",
                       "WITH c AS (SELECT 'it\\'s)') SELECT * FROM c", "PREPARE s FROM \"SELECT 'a\\\\n'\"", "SHOW VARIABLES LIKE 'tx\\_%'"])
        let message = MySQLStatementSafety.refusal(forStatement: "SELECT '\\' \(write) -- '")
        #expect(message?.hasPrefix("This connection is read-only, so it can’t run SELECT … INTO OUTFILE") == true && message?.contains("NO_BACKSLASH_ESCAPES") == true)
    }

    @Test("An optimizer hint ends at its first */, whatever quotes or comments it holds, and only follows its keyword: catches a write in what only looks like a hint’s text")
    func hints() {
        let write = "1 INTO OUTFILE '/tmp/x'"
        expectRefused(["SELECT /**/ /*+ ' */ \(write) /* ' */", "SELECT /*+ # */ \(write)", "SELECT /*+ -- */ \(write)", "SELECT /*+ /* */ \(write)",
                       "SELECT /*+ ' */ \(write)", "SELECT /*+ QB_NAME(`*/ \(write) -- `) */ 1", "SELECT /*+ SET_VAR(sql_mode='a*/ \(write)",
                       "SELECT /*+ SET_VAR(sql_mode='\\') */ \(write) /* ' */", "SELECT\u{A0}/*+ ' */ \(write) /* ' */", "SELECT t.select /*+ ' */ INTO OUTFILE '/tmp/x' FROM t /* ' */",
                       "/*!50000 SELECT*/ /*+ ' */ \(write) /* ' */", "/*!50000 SELECT /*+ x */ \(write) */"])
        expectAllowed(["SELECT /*+ BKA(t) SET_VAR(sort_buffer_size = 16M) */ 1", "SELECT /*+ QB_NAME(`a b`) */ 1", "/*!50000 SELECT /*+ BKA(t) */ 1 */",
                       "SELECT /* not a hint */ 1", "SELECT (SELECT /*+ NO_ICP(t) */ 1)"])
    }

    @Test("Names, numbers and literals end where the server ends them: catches a string that opens inside what the server reads as a name or a number")
    func tokensAsTheServerReadsThem() {
        expectRefused(["SELECT t.x'\\'' INTO OUTFILE '/tmp/x' FROM t -- '", "SELECT {\u{A0}x'\\''} INTO OUTFILE '/tmp/x' -- '", "SELECT t.b'\\'' INTO OUTFILE '/tmp/x' FROM t -- '",
                       "SELECT 1.INTO OUTFILE '/tmp/x'", "SELECT 1 :into OUTFILE '/tmp/x'"])
        expectAllowed(["SELECT t.x'alias', x'1F', b'01', 1.5, 1.e5, t.5col FROM t", "SELECT t.select, t.into FROM t"])
    }

    @Test("Statements’ text stays in a character set PuggleDB reads as the server does: catches SET NAMES gbk, which swallows a closing quote")
    func characterSets() {
        expectRefused(["SET NAMES gbk", "SET NAMES sjis COLLATE sjis_bin", "SET NAMES latin1", "SET NAMES DEFAULT", "SET CHARACTER SET big5", "SET CHARSET gb18030",
                       "SET character_set_client = gbk", "SET SESSION character_set_client = 'latin1'", "SET @@character_set_client = 28", "SET @@session.`character_set_client` = DEFAULT",
                       "SET NAMES utf8mb4, character_set_client = @cs", "SET @a = 1, NAMES cp932"])
        expectAllowed(["SET NAMES utf8mb3", "SET NAMES 'utf8'", "SET character_set_client = utf8mb4", "SET @@character_set_client = 'utf8mb4'", "SET character_set_results = latin1",
                       "SET character_set_connection = gbk"])
        #expect(MySQLStatementSafety.refusal(forStatement: "SET NAMES gbk")
                == "This connection is read-only, so it can’t have its statements read in the character set gbk: PuggleDB couldn’t tell what they run.")
    }

    @Test("CALL passes for an allowed procedure only by its schema and its name, the schema in lower case: catches `sys.table_exists` in another database, or a database called SYS")
    func callsByName() {
        expectRefused(["CALL `sys.table_exists`('shop', 't', @e)", "CALL SYS.table_exists('shop', 't', @e)", "CALL shop.`sys.table_exists`()", "CALL x.sys.table_exists()"])
        expectAllowed(["CALL sys.TABLE_EXISTS('shop', 't', @e)", "CALL `sys` . `table_exists`('shop', 't', @e)"])
    }

    @Test("A session with NO_BACKSLASH_ESCAPES reads strings its way: catches a refusal fooled by a quote the server reads differently")
    func sqlModes() {
        // Without escapes, 'a\' ends at the second quote, so the DELETE is a statement of its own.
        let sql = "SELECT 'a\\'; DELETE FROM t; SELECT '"
        #expect(MySQLStatementSafety.refusal(forStatement: sql, sqlMode: "NO_BACKSLASH_ESCAPES") == "This connection is read-only, so it can’t run DELETE.")
        #expect(MySQLSyntaxTesting.dialect(sqlMode: "NO_BACKSLASH_ESCAPES").readOnlyRefusal(sql) != nil)
    }
}
