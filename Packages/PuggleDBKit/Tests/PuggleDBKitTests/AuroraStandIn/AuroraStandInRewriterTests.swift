import Foundation
import Testing
@testable import AuroraStandIn

/// How the stand-in rewrites statements so a MySQL server answers as an Aurora instance.
@Suite("Aurora stand-in statement rewriting", .timeLimit(.minutes(1)))
struct AuroraStandInRewriterTests {
    static let schema = "aurora_standin_6553f100_0c0ffe_0"
    static let writer = AuroraQueryRewriter(.init(auroraVersion: "3.10.2", serverID: "puggledb-test-instance-1", isReader: false, schema: schema))
    static let reader = AuroraQueryRewriter(.init(auroraVersion: "3.10.2", serverID: "puggledb-test-instance-2", isReader: true, schema: schema))

    @Test("The topology reader’s two statements answer as Aurora’s, keeping their column names: catches the pinned statements passing through to MySQL")
    func topologyStatements() {
        #expect(Self.writer.rewrite("SELECT @@aurora_version, @@aurora_server_id, @@innodb_read_only")
            == "SELECT '3.10.2' AS `@@aurora_version`, 'puggledb-test-instance-1' AS `@@aurora_server_id`, 0 AS `@@innodb_read_only`")
        #expect(Self.reader.rewrite("SELECT @@aurora_version, @@aurora_server_id, @@innodb_read_only")
            == "SELECT '3.10.2' AS `@@aurora_version`, 'puggledb-test-instance-2' AS `@@aurora_server_id`, 1 AS `@@innodb_read_only`")
        let topology = "SELECT SERVER_ID, SESSION_ID, CPU, REPLICA_LAG_IN_MILLISECONDS, LAST_UPDATE_TIMESTAMP FROM information_schema.replica_host_status"
        #expect(Self.writer.rewrite(topology)
            == "SELECT SERVER_ID, SESSION_ID, CPU, REPLICA_LAG_IN_MILLISECONDS, LAST_UPDATE_TIMESTAMP FROM `\(Self.schema)`.`replica_host_status`")
        #expect(Self.writer.rewrite("SELECT @@aurora_version") == "SELECT '3.10.2' AS `@@aurora_version`")
    }

    @Test("Values inside expressions, after aliases, with global scope and in the function form are answered: catches a syntax error from a misplaced alias")
    func valuesInContext() {
        #expect(Self.writer.rewrite("SELECT @@aurora_version AS v") == "SELECT '3.10.2' AS v")
        #expect(Self.writer.rewrite("SELECT @@aurora_version v, 1") == "SELECT '3.10.2' v, 1")
        #expect(Self.writer.rewrite("SELECT CONCAT('v', @@aurora_version)") == "SELECT CONCAT('v', '3.10.2')")
        #expect(Self.writer.rewrite("SELECT CONCAT(@@aurora_version, 'v') x") == "SELECT CONCAT('3.10.2', 'v') x")
        #expect(Self.writer.rewrite("select @@GLOBAL.aurora_version from dual") == "select '3.10.2' AS `@@GLOBAL.aurora_version` from dual")
        #expect(Self.writer.rewrite("SELECT aurora_version()") == "SELECT '3.10.2' AS `aurora_version()`")
        #expect(Self.writer.rewrite("SELECT * FROM t WHERE id = @@aurora_server_id") == "SELECT * FROM t WHERE id = 'puggledb-test-instance-1'")
        #expect(Self.writer.rewrite("SELECT (SELECT @@innodb_read_only)") == "SELECT (SELECT 0 AS `@@innodb_read_only`)")
        #expect(Self.writer.rewrite("SELECT 1; SELECT DISTINCT @@aurora_version;") == "SELECT 1; SELECT DISTINCT '3.10.2' AS `@@aurora_version`;")
        #expect(Self.writer.rewrite("SELECT @@`aurora_server_id`") == "SELECT 'puggledb-test-instance-1' AS `@@``aurora_server_id```")
        // Other variables, and the session scope Aurora refuses, pass through.
        #expect(Self.writer.rewrite("SELECT @@innodb_read_only_compressed, @@version") == "SELECT @@innodb_read_only_compressed, @@version")
        #expect(Self.writer.rewrite("SELECT @@session.innodb_read_only") == "SELECT @@session.innodb_read_only")
        #expect(Self.writer.rewrite("SELECT x.aurora_version()") == "SELECT x.aurora_version()")
    }

    @Test("Strings, quoted names and comments are left as they are: catches text in a string or comment changed under the client")
    func leavesTextAlone() {
        for sql in ["SELECT '@@aurora_version', \"information_schema.replica_host_status\" -- @@aurora_version",
                    "SELECT `@@aurora_version` FROM t", "/* CALL mysql.rds_kill(1) */ SELECT 1", "SELECT 'it''s @@aurora_version'",
                    "SELECT 'a\\'@@aurora_version'", "# mysql.rds_kill(\nSELECT 2"] {
            #expect(Self.writer.rewrite(sql) == sql, "\(sql)")
        }
        #expect(Self.writer.rewrite(bytes: Array("SELECT 1".utf8)) == nil)
    }

    @Test("Aurora’s procedures and topology table go to the stand-in’s schema however they’re written: catches CALL mysql.rds_kill failing as unknown")
    func proceduresAndTable() {
        #expect(Self.writer.rewrite("CALL mysql.rds_kill(42)") == "CALL `\(Self.schema)`.`rds_kill`(42)")
        #expect(Self.writer.rewrite("call MYSQL.RDS_KILL_QUERY (42)") == "call `\(Self.schema)`.`rds_kill_query` (42)")
        #expect(Self.writer.rewrite("CALL `mysql`.`rds_show_configuration`") == "CALL `\(Self.schema)`.`rds_show_configuration`")
        #expect(Self.writer.rewrite("CALL mysql . rds_set_configuration('binlog retention hours', 24)")
            == "CALL `\(Self.schema)`.`rds_set_configuration`('binlog retention hours', 24)")
        #expect(Self.writer.rewrite("SELECT * FROM INFORMATION_SCHEMA.REPLICA_HOST_STATUS r WHERE r.IS_CURRENT = 1")
            == "SELECT * FROM `\(Self.schema)`.`replica_host_status` r WHERE r.IS_CURRENT = 1")
        #expect(Self.writer.rewrite("SELECT 1 FROM `information_schema`.`replica_host_status`") == "SELECT 1 FROM `\(Self.schema)`.`replica_host_status`")
        #expect(Self.writer.rewrite("CALL mysql.rds_rotate_slow_log") == "CALL mysql.rds_rotate_slow_log")
        #expect(Self.writer.rewrite("SELECT * FROM information_schema.TABLES") == "SELECT * FROM information_schema.TABLES")
    }

    @Test("SHOW VARIABLES that could list Aurora’s variables adds them, and others pass through: catches Aurora’s detection by SHOW VARIABLES missing it")
    func showVariables() {
        let like = Self.writer.rewrite("SHOW VARIABLES LIKE 'aurora_version'")
        #expect(like.hasPrefix("SELECT Variable_name, Value FROM (SELECT VARIABLE_NAME AS Variable_name, VARIABLE_VALUE AS Value FROM performance_schema.session_variables"))
        #expect(like.contains("UNION ALL SELECT 'aurora_version', '3.10.2'") && like.contains("UNION ALL SELECT 'innodb_read_only', 'OFF'"))
        #expect(like.hasSuffix("WHERE Variable_name LIKE 'aurora_version' ORDER BY Variable_name"))
        let global = Self.reader.rewrite("show global variables like 'innodb\\_read%';")
        #expect(global.contains("performance_schema.global_variables") && global.contains("'innodb_read_only', 'ON'") && global.hasSuffix(" ORDER BY Variable_name;"))
        #expect(Self.writer.rewrite("SHOW VARIABLES WHERE Variable_name = 'aurora_server_id'").hasSuffix("WHERE Variable_name = 'aurora_server_id' ORDER BY Variable_name"))
        #expect(Self.writer.rewrite("SHOW VARIABLES").hasSuffix("AS aurora_standin_variables ORDER BY Variable_name"))
        #expect(Self.writer.rewrite("SHOW VARIABLES LIKE 'max_connections'") == "SHOW VARIABLES LIKE 'max_connections'")
        #expect(Self.writer.rewrite("SHOW STATUS LIKE 'aurora%'") == "SHOW STATUS LIKE 'aurora%'")
    }

    @Test("A reader keeps its sessions and transactions read-only, and a writer passes them through: catches a reader made writable by SET")
    func readerStaysReadOnly() {
        #expect(Self.reader.rewrite("SET SESSION transaction_read_only = 0") == "SET SESSION transaction_read_only = ON")
        #expect(Self.reader.rewrite("SET @@transaction_read_only = OFF") == "SET @@transaction_read_only = ON")
        #expect(Self.reader.rewrite("SET @@session.tx_read_only := 'false'") == "SET @@session.tx_read_only := ON")
        #expect(Self.reader.rewrite("SET autocommit = 1, transaction_read_only = FALSE") == "SET autocommit = 1, transaction_read_only = ON")
        #expect(Self.reader.rewrite("SET SESSION TRANSACTION READ WRITE") == "SET SESSION TRANSACTION READ ONLY")
        #expect(Self.reader.rewrite("START TRANSACTION READ WRITE, WITH CONSISTENT SNAPSHOT") == "START TRANSACTION READ ONLY, WITH CONSISTENT SNAPSHOT")
        #expect(Self.reader.rewrite("SELECT 'READ WRITE'") == "SELECT 'READ WRITE'")
        #expect(Self.reader.rewrite("SET autocommit = 0") == "SET autocommit = 0")
        #expect(Self.writer.rewrite("SET SESSION transaction_read_only = 0") == "SET SESSION transaction_read_only = 0")
        #expect(Self.writer.rewrite("START TRANSACTION READ WRITE") == "START TRANSACTION READ WRITE")
    }

    @Test("LIKE patterns match as MySQL’s do, ignoring case: catches SHOW VARIABLES patterns misjudged")
    func likePatterns() {
        #expect(AuroraQueryRewriter.like("aurora_version", pattern: "aurora%"))
        #expect(AuroraQueryRewriter.like("aurora_version", pattern: "%VERSION"))
        #expect(AuroraQueryRewriter.like("innodb_read_only", pattern: "innodb\\_read\\_only"))
        #expect(!AuroraQueryRewriter.like("innodbxread_only", pattern: "innodb\\_read\\_only"))
        #expect(AuroraQueryRewriter.like("aurora_server_id", pattern: "aurora_server__d"))
        #expect(!AuroraQueryRewriter.like("aurora_version", pattern: "aurora"))
    }
}
