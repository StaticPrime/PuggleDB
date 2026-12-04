import Foundation
import Testing
@testable import PuggleDBKit

/// MariaDB’s connections, locks, settings, top queries, logs and replication: the statements PuggleDB writes for it and
/// the rows it reads back, without a server.
@Suite("MariaDB server tools")
struct MariaDBServerToolTests {
    typealias Test = MariaDBAdminTest

    // MARK: Connections

    @Test("The process list reads information_schema.PROCESSLIST with MariaDB’s columns, and threads only while the Performance Schema is on: catches MySQL-only tables in MariaDB’s list")
    func processesQuery() {
        let on = MySQLServerActivity.processesQuery(server: Test.maria1011)
        #expect(on.contains("FROM information_schema.PROCESSLIST p") && on.contains("p.TIME_MS AS time_ms") && on.contains("p.PROGRESS AS progress"))
        #expect(on.contains("LEFT JOIN performance_schema.threads t") && on.contains("information_schema.GLOBAL_STATUS"))
        #expect(!on.contains("performance_schema.processlist") && !on.contains("performance_schema.global_status") && !on.contains("SENT_ROWS"))
        let off = MySQLServerActivity.processesQuery(server: Test.maria123)
        #expect(!off.contains("performance_schema") && off.contains("LEFT JOIN information_schema.INNODB_TRX x"))
        let plain = MySQLServerActivity.processesQuery(server: Test.maria1011, details: false, transactions: false)
        #expect(!plain.contains("performance_schema") && !plain.contains("INNODB_TRX"))
    }

    @Test("The process list, lock waits and Kill’s check of which server a connection reached say the server as MariaDB’s sign-in does: catches @@server_uuid, which MariaDB doesn’t have")
    func serverIdentity() {
        let identity = MySQLServerActivity.identityQuery(server: Test.maria1011)
        #expect(identity.hasPrefix("SELECT CONCAT_WS(' ', @@server_id, @@hostname, @@port) AS server_uuid,") && identity.hasSuffix("CONNECTION_ID() AS connection_id"))
        for sql in [identity, MySQLServerActivity.processesQuery(server: Test.maria123), MariaDBInnoDB.lockWaitsQuery(server: Test.maria1011)] {
            #expect(!sql.contains("@@server_uuid") && !sql.contains("aurora_server_id") && sql.contains("mariadb_server_started"))
        }
        let row = Test.row(["server_uuid": "1 db.example.com 3306", "mariadb_server_started": "1764800000", "connection_id": "7"])
        #expect(MySQLServerActivity.listingServer(of: row) == "1 db.example.com 3306")
        #expect(MySQLServerActivity.identityQuery(server: MySQLServerInfo(versionString: "8.4.3", version: MySQLVersion(major: 8, minor: 4, patch: 3))).contains("@@server_uuid"))
    }

    @Test("A process list row carries MariaDB’s time, stage, progress, memory and query number; a MySQL row has none: catches facts lost or made up")
    func processFacts() throws {
        let row = Test.row(["id": "12", "user": "app", "host": "10.0.0.5:5120", "db": "shop", "command": "Query", "seconds": "3", "state": "copy to tmp table",
                            "info": "ALTER TABLE t ADD c INT", "time_ms": "3251.375", "stage": "1", "max_stage": "2", "progress": "47.25",
                            "memory_used": "81920", "max_memory_used": "122880", "query_id": "901", "examined_rows": "5000", "is_own": "0",
                            "server_started": "1764800000"])
        let process = MySQLServerActivity.process(from: row)
        let facts = try #require(process.mariaDB)
        #expect(process.id == 12 && process.seconds == 3 && process.statement == "ALTER TABLE t ADD c INT")
        #expect(facts == MariaDBProcessFacts(milliseconds: 3251.375, stage: 1, stageCount: 2, progress: 47.25, memoryBytes: 81920, maxMemoryBytes: 122880,
                                             queryID: 901, rowsExamined: 5000))
        #expect(facts.reportsProgress)
        #expect(MySQLServerActivity.process(from: Test.row(["id": "3", "user": "u", "seconds": "1"])).mariaDB == nil)
    }

    @Test("Kill and Kill Query: KILL on MariaDB, mysql.rds_kill and rds_kill_query on Amazon RDS for MariaDB, with sentences that name SUPER and the procedures: catches a KILL the master user can’t send")
    func kills() {
        #expect(MySQLServerActivity.kill(42, server: Test.maria1011).statements == ["KILL 42"])
        #expect(MySQLServerActivity.killQuery(42, server: Test.maria123).statements == ["KILL QUERY 42"])
        #expect(MySQLServerActivity.kill(42, server: Test.maria1011).privilegeAdvice?.contains("CONNECTION ADMIN (or SUPER)") == true)
        let kill = MySQLServerActivity.kill(42, server: Test.rds)
        #expect(kill.statements == ["CALL mysql.rds_kill(42)"] && kill.notes.contains { $0.contains("no SUPER") })
        #expect(kill.privilegeAdvice?.contains("mysql.rds_kill and mysql.rds_kill_query") == true)
        let stop = MySQLServerActivity.killQuery(42, server: Test.rds)
        #expect(stop.statements == ["CALL mysql.rds_kill_query(42)"] && stop.notes.contains { $0.contains("mysql.rds_kill_query") })
        // MySQL 8.0.32’s limit on long user names isn’t MariaDB’s.
        let process = MySQLProcess(id: 42, user: "an_account_with_a_long_name")
        #expect(MySQLServerActivity.procedureRefusal(for: process, query: false, server: Test.rds) == nil)
    }

    // MARK: Locks

    @Test("INNODB_LOCKS’ table names read as database, table and partition, with doubled backquotes: catches names cut at a quote")
    func lockTableNames() {
        #expect(MariaDBInnoDB.tableName("`shop`.`orders`") == ("shop", "orders", nil))
        #expect(MariaDBInnoDB.tableName("`a``b`.`t.x`") == ("a`b", "t.x", nil))
        #expect(MariaDBInnoDB.tableName("`shop`.`log` /* Partition `p2024` */") == ("shop", "log", "p2024"))
        #expect(MariaDBInnoDB.tableName("odd") == (nil, "odd", nil))
    }

    @Test("Locks, waits and metadata locks read from MariaDB’s rows in MySQL’s words: catches a waiting lock shown as granted, or MDL_ names left in")
    func lockRows() {
        let lock = MariaDBInnoDB.lock(from: Test.row(["lock_id": "1288:5:3:2", "trx_id": "1288", "process_id": "9", "lock_table": "`shop`.`orders`",
                                                      "index_name": "PRIMARY", "lock_type": "RECORD", "lock_mode": "X", "lock_data": "7", "waiting": "1"]))
        #expect(lock == MySQLDataLock(lockID: "1288:5:3:2", transactionID: "1288", processID: 9, database: "shop", table: "orders", index: "PRIMARY",
                                      lockType: "RECORD", lockMode: "X", isGranted: false, lockData: "7"))
        let wait = MariaDBInnoDB.lockWait(from: Test.row(["waiting_trx": "1290", "blocking_trx": "1288", "waiting_pid": "10", "blocking_pid": "9",
                                                          "lock_table": "`shop`.`orders`", "index_name": "PRIMARY", "lock_type": "RECORD",
                                                          "waiting_mode": "X", "blocking_mode": "X", "lock_data": "7", "waiting_query": "UPDATE orders SET a = 1",
                                                          "blocking_query": nil, "wait_started": "1764800000"]))
        #expect(wait.waitingProcessID == 10 && wait.blockingProcessID == 9 && wait.database == "shop" && wait.table == "orders")
        #expect(wait.waitingQuery == "UPDATE orders SET a = 1" && wait.blockingQuery == nil && wait.waitStarted == Date(timeIntervalSince1970: 1_764_800_000))
        let metadata = MariaDBInnoDB.metadataLock(from: Test.row(["process_id": "9", "lock_mode": "MDL_SHARED_WRITE", "duration": "MDL_TRANSACTION",
                                                                  "object_type": "Table metadata lock", "db": "shop", "name": "orders"]))
        #expect(metadata.objectType == "TABLE" && metadata.lockType == "SHARED_WRITE" && metadata.duration == "TRANSACTION" && metadata.isGranted)
        #expect(metadata.processID == 9 && metadata.database == "shop" && metadata.name == "orders")
        let global = MariaDBInnoDB.metadataLock(from: Test.row(["process_id": "4", "lock_mode": "MDL_BACKUP_DDL", "duration": "MDL_EXPLICIT",
                                                                "object_type": "Backup lock", "db": "", "name": ""]))
        #expect(global.objectType == "BACKUP LOCK" && global.database == nil && global.name == nil)
    }

    @Test("MariaDB’s latest deadlock reads with each connection, its statement, the lock it waited for and the one it held: catches “MariaDB thread id” and CONFLICTING WITH read as the statement")
    func deadlock() throws {
        let status = MySQLInnoDB.parse("""
            =====================================
            2026-12-04 07:20:47 0xffff8c3ff000 INNODB MONITOR OUTPUT
            =====================================
            Per second averages calculated from the last 5 seconds
            ------------------------
            LATEST DETECTED DEADLOCK
            ------------------------
            2026-12-04 07:20:45 0xffff8c3ff000
            *** (1) TRANSACTION:
            TRANSACTION 1443, ACTIVE 2 sec starting index read
            mysql tables in use 1, locked 1
            LOCK WAIT 3 lock struct(s), heap size 1128, 2 row lock(s), undo log entries 1
            MariaDB thread id 8, OS thread handle 281473034743808, query id 59 172.17.0.1 admin Updating
            UPDATE t SET v=20 WHERE id=1
            *** WAITING FOR THIS LOCK TO BE GRANTED:
            RECORD LOCKS space id 205 page no 3 n bits 320 index PRIMARY of table `shop`.`t` trx id 1443 lock_mode X locks rec but not gap waiting
            Record lock, heap no 2 PHYSICAL RECORD: n_fields 4; compact format; info bits 0
             0: len 4; hex 80000001; asc     ;;

            *** CONFLICTING WITH:
            RECORD LOCKS space id 205 page no 3 n bits 320 index PRIMARY of table `shop`.`t` trx id 1442 lock_mode X locks rec but not gap
            Record lock, heap no 2 PHYSICAL RECORD: n_fields 4; compact format; info bits 0
             0: len 4; hex 80000001; asc     ;;


            *** (2) TRANSACTION:
            TRANSACTION 1442, ACTIVE 3 sec starting index read
            mysql tables in use 1, locked 1
            LOCK WAIT 3 lock struct(s), heap size 1128, 2 row lock(s), undo log entries 1
            MariaDB thread id 7, OS thread handle 281473037832192, query id 58 172.17.0.1 admin Updating
            UPDATE t SET v=10 WHERE id=2
            *** WAITING FOR THIS LOCK TO BE GRANTED:
            RECORD LOCKS space id 205 page no 3 n bits 320 index PRIMARY of table `shop`.`t` trx id 1442 lock_mode X locks rec but not gap waiting

            *** CONFLICTING WITH:
            RECORD LOCKS space id 205 page no 3 n bits 320 index PRIMARY of table `shop`.`t` trx id 1443 lock_mode X locks rec but not gap

            *** WE ROLL BACK TRANSACTION (1)
            ------------
            TRANSACTIONS
            ------------
            Trx id counter 1450
            History list length 3
            """)
        let deadlock = try #require(status.latestDeadlock)
        #expect(deadlock.rolledBackTransaction == 1 && deadlock.transactions.map(\.number) == [1, 2])
        let first = deadlock.transactions[0], second = deadlock.transactions[1]
        #expect(first.processID == 8 && first.host == "172.17.0.1" && first.user == "admin" && first.query == "UPDATE t SET v=20 WHERE id=1", "\(first)")
        #expect(second.processID == 7 && second.query == "UPDATE t SET v=10 WHERE id=2", "\(second)")
        #expect(first.waitsFor.map(\.mode) == ["X locks rec but not gap waiting"] && first.waitsFor.first?.table == "shop.t")
        #expect(second.holds.map(\.mode) == ["X locks rec but not gap"] && first.holds.count == 1 && second.waitsFor.count == 1)
    }

    @Test("Without the METADATA_LOCK_INFO plug-in, metadata locks are a sentence that says how to add it, and on Amazon RDS that it isn’t there: catches a query of a missing table")
    func metadataLockRefusal() {
        #expect(MariaDBInnoDB.metadataLockRefusal(Test.maria123).contains("INSTALL SONAME 'metadata_lock_info'"))
        #expect(!MariaDBInnoDB.metadataLockRefusal(Test.rds).contains("INSTALL"))
    }

    // MARK: Settings

    @Test("SYSTEM_VARIABLES rows read with scope, origin, limits and whether they can change: catches a session-only setting shown with a global value")
    func variableRows() {
        let global = MariaDBVariables.variable(from: Test.row(["name": "MAX_CONNECTIONS", "global_value": "151", "session_value": nil, "origin": "CONFIG",
                                                               "path": "/etc/mysql/my.cnf", "min_value": "10", "max_value": "100000", "scope": "GLOBAL",
                                                               "data_type": "BIGINT UNSIGNED", "documentation": "The number of connections", "read_only": "NO"]))
        #expect(global.name == "max_connections" && global.globalValue == "151" && global.sessionValue == nil && global.source == .global)
        #expect(global.path == "/etc/mysql/my.cnf" && global.scope == "GLOBAL" && global.isReadOnly == false && global.minimum == "10")
        let session = MariaDBVariables.variable(from: Test.row(["name": "TIMESTAMP", "global_value": nil, "session_value": "1764800000.5", "origin": "COMPILE-TIME",
                                                                "scope": "SESSION ONLY", "read_only": "NO"]))
        #expect(session.scope == "SESSION_ONLY" && session.globalValue == nil && session.sessionValue == "1764800000.5" && session.source == .compiled)
        let fixed = MariaDBVariables.variable(from: Test.row(["name": "DATADIR", "global_value": "/var/lib/mysql/", "origin": "COMMAND-LINE",
                                                              "scope": "GLOBAL", "read_only": "YES"]))
        #expect(fixed.isReadOnly == true && fixed.source == .commandLine)
    }

    @Test("SET GLOBAL lasts until a restart and says so; SET PERSIST, PERSIST_ONLY and RESET PERSIST are refused before sending; Amazon RDS points to the parameter group: catches statements MariaDB doesn’t have")
    func settingChanges() {
        let set = MySQLVariables.setGlobal("max_connections", to: "300", server: Test.maria1011)
        #expect(set.statements == ["SET GLOBAL max_connections = 300"] && set.refusal == nil && set.notes == [MariaDBAdmin.setGlobalNote])
        #expect(set.privilegeAdvice?.contains("SUPER") == true && set.errorAdvice[1238]?.contains("option file") == true)
        let persist = MySQLVariables.setPersist("max_connections", to: "300", server: Test.maria123)
        #expect(persist.refusal?.contains("MariaDB has no SET PERSIST") == true)
        #expect(MySQLVariables.setPersistOnly("innodb_log_file_size", to: "1G", server: Test.maria123).refusal != nil)
        #expect(MySQLVariables.resetPersist(nil, server: Test.maria1011).refusal != nil)
        let rds = MySQLVariables.setGlobal("max_connections", to: "300", server: Test.rds)
        #expect(rds.privilegeAdvice?.contains("parameter group") == true && rds.errorAdvice[1238]?.contains("parameter group") == true)
        #expect(MySQLVariables.setPersist("max_connections", to: "300", server: Test.rds).refusal?.contains("parameter group") == true)
    }

    // MARK: Top queries

    @Test("Top queries read MariaDB’s digest table without the columns it lacks, and say how to turn the Performance Schema on when it’s off: catches unknown columns")
    func topQueries() {
        let sql = MySQLTopQueries.digestsQuery(orderBy: .totalLatency, limit: 50, database: nil, includesAdministration: false, server: Test.maria1011)
        #expect(!sql.contains("QUERY_SAMPLE_TEXT") && !sql.contains("QUANTILE") && !sql.contains("SUM_CPU_TIME") && sql.contains("SUM_TIMER_WAIT"))
        #expect(MySQLTopQueries.unavailableReason(server: Test.maria1011) == nil)
        #expect(MySQLTopQueries.unavailableReason(server: Test.maria123)?.contains("performance_schema=ON") == true)
    }

    // MARK: Logs

    @Test("Logs: SET GLOBAL to send them to tables and stop them, with the option file for after a restart; TRUNCATE to empty them, or Amazon RDS’s procedures; the error log a sentence: catches SET PERSIST and performance_schema.error_log on MariaDB")
    func logs() {
        let off = MySQLLogSettings(output: ["FILE"])
        let on = MySQLLogs.tableLogging(slowLog: true, settings: off, server: Test.maria1011)
        #expect(on.statements == ["SET GLOBAL log_output = 'TABLE'", "SET GLOBAL slow_query_log = ON"] && on.refusal == nil)
        #expect(on.notes.first?.contains("log_output and slow_query_log in the server’s option file") == true)
        let reason = MySQLLogs.slowLogUnavailableReason(settings: off, server: Test.maria123)
        #expect(reason?.contains("SET GLOBAL slow_query_log = ON") == true && reason?.contains("PERSIST") == false)
        let stop = MySQLLogs.loggingOff(slowLog: true, generalLog: true, settings: MySQLLogSettings(output: ["TABLE"], slowLogIsOn: true, generalLogIsOn: true),
                                        server: Test.maria123)
        #expect(stop.statements == ["SET GLOBAL slow_query_log = OFF", "SET GLOBAL general_log = OFF"] && stop.notes.count == 2)
        #expect(MySQLLogs.rotateSlowLog(server: Test.maria1011).statements == ["TRUNCATE TABLE mysql.slow_log"])
        #expect(MySQLLogs.rotateGeneralLog(server: Test.rds).statements == ["CALL mysql.rds_rotate_general_log"])
        #expect(MySQLLogs.slowLogUnavailableReason(settings: off, server: Test.rds)?.contains("parameter group") == true)
        #expect(MySQLLogs.errorLogUnavailableReason(server: Test.maria1011)?.contains("only to a file") == true)
        #expect(MySQLLogs.errorLogUnavailableReason(server: Test.rds)?.contains("Amazon RDS") == true)
    }

    // MARK: Replication

    // MARK: Maintenance

    @Test("Histograms are collected and dropped through MariaDB’s own statistics, sized by histogram_size from 1 to 255; MySQL’s statements and limits stay: catches UPDATE HISTOGRAM on MariaDB")
    func histograms() {
        let table = [RelationalObjectRef(database: "shop", schema: "", name: "orders")]
        let update = MySQLMaintenanceOperation.updateHistogram(columns: ["total", "status"], buckets: 64)
        #expect(MySQLTableMaintenance.statement(update, tables: table, local: true, server: Test.maria1011)
            == "SET STATEMENT histogram_size = 64 FOR ANALYZE NO_WRITE_TO_BINLOG TABLE `shop`.`orders` PERSISTENT FOR COLUMNS (`total`, `status`) INDEXES ()")
        #expect(MySQLTableMaintenance.statement(.updateHistogram(columns: ["total"], buckets: nil), tables: table, server: Test.maria123)
            == "ANALYZE TABLE `shop`.`orders` PERSISTENT FOR COLUMNS (`total`) INDEXES ()")
        #expect(MySQLTableMaintenance.statement(.dropHistogram(columns: ["total"]), tables: table, server: Test.maria123)
            == "SET STATEMENT histogram_size = 0 FOR ANALYZE TABLE `shop`.`orders` PERSISTENT FOR COLUMNS (`total`) INDEXES ()")
        #expect(MySQLTableMaintenance.statement(.optimize, tables: table, server: Test.maria1011) == "OPTIMIZE TABLE `shop`.`orders`")
        #expect(MySQLTableMaintenance.statement(update, tables: table) == "ANALYZE TABLE `shop`.`orders` UPDATE HISTOGRAM ON `total`, `status` WITH 64 BUCKETS")
        #expect(MySQLTableMaintenance.problems(.updateHistogram(columns: ["total"], buckets: 255), tables: table, server: Test.maria1011).isEmpty)
        #expect(MySQLTableMaintenance.problems(.updateHistogram(columns: ["total"], buckets: 256), tables: table, server: Test.maria1011) == [MariaDBMaintenance.sizeProblem])
        let mySQL = MySQLServerInfo(versionString: "8.4.3", version: MySQLVersion(major: 8, minor: 4, patch: 3))
        #expect(MySQLTableMaintenance.problems(.updateHistogram(columns: ["total"], buckets: 1025), tables: table, server: mySQL) == ["A histogram has from 1 to 1,024 buckets."])
        #expect(MariaDBMaintenance.baseTables("t.TABLE_TYPE") == "t.TABLE_TYPE IN ('BASE TABLE', 'SYSTEM VERSIONED')")
    }

    @Test("A MariaDB replica connection reads with its name, threads, lag, positions and GTIDs: catches MySQL’s channel and GTID columns, which MariaDB doesn’t have")
    func replicaConnection() {
        let channel = MariaDBReplication.channel(from: Test.row(["Connection_name": "east", "Slave_IO_State": "Waiting for master to send event",
                                                                 "Master_Host": "10.0.0.9", "Master_User": "repl", "Master_Port": "3306",
                                                                 "Master_Log_File": "mariadb-bin.000007", "Read_Master_Log_Pos": "4521",
                                                                 "Relay_Log_File": "relay.000002", "Relay_Log_Pos": "700", "Relay_Master_Log_File": "mariadb-bin.000007",
                                                                 "Slave_IO_Running": "Yes", "Slave_SQL_Running": "Yes", "Exec_Master_Log_Pos": "4521",
                                                                 "Seconds_Behind_Master": "0", "Last_IO_Errno": "0", "Last_IO_Error": "", "Last_SQL_Errno": "0",
                                                                 "Last_SQL_Error": "", "Using_Gtid": "Slave_Pos", "Gtid_IO_Pos": "0-1-90", "SQL_Delay": "0",
                                                                 "SQL_Remaining_Delay": nil, "Slave_SQL_Running_State": "Slave has read all relay log",
                                                                 "Gtid_Slave_Pos": "0-1-90"]))
        #expect(channel.channel == "east" && channel.sourceHost == "10.0.0.9" && channel.sourcePort == 3306 && channel.isRunning && !channel.hasError)
        #expect(channel.secondsBehindSource == 0 && channel.readSourceLogPosition == 4521 && channel.appliedSourceLogFile == "mariadb-bin.000007")
        #expect(channel.usesAutoPosition && channel.retrievedGTIDSet == "0-1-90" && channel.executedGTIDSet == "0-1-90")
        #expect(channel.receiverState == "Waiting for master to send event" && channel.applierState == "Slave has read all relay log")
        let plain = MariaDBReplication.channel(from: Test.row(["Connection_name": "", "Using_Gtid": "No", "Slave_IO_Running": "No", "Slave_SQL_Running": "No"]))
        #expect(plain.channel == "" && !plain.usesAutoPosition && !plain.isRunning)
        #expect(MySQLReplication.setBinlogRetention(hours: 24, server: Test.maria1011).refusal?.contains("binlog_expire_logs_seconds") == true)
    }
}
