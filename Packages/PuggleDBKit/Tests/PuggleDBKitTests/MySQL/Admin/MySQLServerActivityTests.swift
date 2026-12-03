import Foundation
import Testing
@testable import PuggleDBKit

/// Server Status: status readings and the rates between them, Aurora’s counters, the process list by version, a
/// connection’s details, and stopping connections with KILL or Aurora’s `mysql.rds_kill`.
@Suite("MySQL server activity", .timeLimit(.minutes(1)))
struct MySQLServerActivityTests {
    static let start = Date(timeIntervalSince1970: 1_764_590_400)

    static func sample(at seconds: Double, uptime: Int, _ values: [String: Double], maxConnections: Int? = 151) -> MySQLStatusSample {
        var text = values.mapValues { value in value == value.rounded() ? String(Int64(value)) : String(value) }
        text["Uptime"] = String(uptime)
        return MySQLStatusSample(time: start.addingTimeInterval(seconds), values: text, maxConnections: maxConnections)
    }

    // MARK: Readings

    @Test("A reading keeps every counter by its name and the settings rates need: catches Aurora’s counters dropped or names looked up in the wrong case")
    func reading() async throws {
        let session = MySQLServerAdminTestSession(server: MySQLServerAdminTest.aurora3, replies: [
            ("SHOW GLOBAL STATUS", MySQLServerAdminTest.rows(["Variable_name", "Value"], [["Uptime", "3600"], ["Threads_connected", "12"], ["Threads_running", "3"],
                                                                                    ["AuroraDb_commits", "500"], ["aurora_oom_status", "NORMAL"],
                                                                                    ["Aurora_external_connection_count", "4"]])),
            ("@@max_connections", MySQLServerAdminTest.rows(["max_connections", "buffer_pool"], [["1000", "134217728"]])),
        ])
        let sample = try await MySQLServerActivity.sample(session: session)
        #expect(sample.uptime == 3600 && sample.threadsConnected == 12 && sample.threadsRunning == 3)
        #expect(sample.maxConnections == 1000 && sample.bufferPoolBytes == 134_217_728)
        #expect(sample.value("THREADS_CONNECTED") == "12" && sample.number("aurora_oom_status") == nil)
        #expect(sample.auroraValues.map(\.name) == ["Aurora_external_connection_count", "aurora_oom_status", "AuroraDb_commits"])
    }

    @Test("Rates divide each counter’s growth by the seconds between readings, with the buffer pool’s hit rate over the interval: catches rates since the server started")
    func rates() throws {
        let earlier = Self.sample(at: 0, uptime: 100, ["Questions": 1_000, "Connections": 10, "Slow_queries": 1, "Com_select": 500, "Com_insert": 10,
                                                      "Com_insert_select": 0, "Com_update": 20, "Com_delete": 5, "Innodb_rows_read": 10_000,
                                                      "Innodb_buffer_pool_read_requests": 1_000_000, "Innodb_buffer_pool_reads": 1_000,
                                                      "Bytes_received": 50_000, "Bytes_sent": 100_000, "Threads_connected": 5, "AuroraDb_commits": 100])
        let later = Self.sample(at: 2, uptime: 102, ["Questions": 1_400, "Connections": 14, "Slow_queries": 3, "Com_select": 700, "Com_insert": 30,
                                                    "Com_insert_select": 2, "Com_update": 24, "Com_delete": 5, "Innodb_rows_read": 30_000,
                                                    "Innodb_buffer_pool_read_requests": 1_010_000, "Innodb_buffer_pool_reads": 1_100,
                                                    "Bytes_received": 60_000, "Bytes_sent": 140_000, "Threads_connected": 6, "Threads_running": 2,
                                                    "AuroraDb_commits": 160])
        let rates = try #require(MySQLServerActivity.rates(from: earlier, to: later))
        #expect(rates.interval == 2 && rates.queriesPerSecond == 200 && rates.connectionsPerSecond == 2 && rates.slowQueriesPerSecond == 1)
        #expect(rates.selectsPerSecond == 100 && rates.insertsPerSecond == 11 && rates.updatesPerSecond == 2 && rates.deletesPerSecond == 0)
        #expect(rates.rowsReadPerSecond == 10_000 && rates.bytesReceivedPerSecond == 5_000 && rates.bytesSentPerSecond == 20_000)
        #expect(rates.bufferPoolHitRate == 99 && rates.threadsConnected == 6 && rates.threadsRunning == 2)
        #expect(abs((rates.connectionsUsedPercent ?? 0) - 100 * 6 / 151) < 0.0001)
        #expect(rates.auroraCommitsPerSecond == 30)
        #expect(MySQLServerActivity.rate(of: "Com_select", from: earlier, to: later) == 100)
        #expect(MySQLServerActivity.rate(of: "Nope", from: earlier, to: later) == nil)
    }

    @Test("A restart, a counter that went back, or no time passing gives no rates: catches a spike drawn after FLUSH STATUS")
    func gaps() {
        let earlier = Self.sample(at: 0, uptime: 100, ["Questions": 1_000])
        #expect(MySQLServerActivity.rates(from: earlier, to: Self.sample(at: 2, uptime: 5, ["Questions": 10])) == nil)
        #expect(MySQLServerActivity.rates(from: earlier, to: Self.sample(at: 2, uptime: 102, ["Questions": 10])) == nil)
        #expect(MySQLServerActivity.rates(from: earlier, to: earlier) == nil)
        let quiet = MySQLServerActivity.rates(from: earlier, to: Self.sample(at: 1, uptime: 101, ["Questions": 1_000]))
        #expect(quiet?.bufferPoolHitRate == nil && quiet?.auroraCommitsPerSecond == nil && quiet?.queriesPerSecond == 0)
    }

    // MARK: Processes

    static let processColumns = ["id", "user", "host", "db", "command", "seconds", "state", "info", "thread_id", "connection_type", "program", "trx_state",
                                 "trx_started", "rows_locked", "rows_modified", "is_own"]

    @Test("The process list comes from performance_schema.processlist from 8.0.22, and information_schema before: catches 8.0.19 failing on a table it doesn’t have")
    func processListByVersion() async throws {
        #expect(MySQLServerActivity.processesQuery(server: MySQLServerAdminTest.mysql80).contains("FROM performance_schema.processlist"))
        #expect(MySQLServerActivity.processesQuery(server: MySQLServerAdminTest.mysql8019).contains("FROM information_schema.PROCESSLIST"))
        #expect(MySQLServerActivity.processesQuery(server: MySQLServerAdminTest.noPerformanceSchema).contains("FROM information_schema.PROCESSLIST"))
        #expect(MySQLServerActivity.processesQuery(server: MySQLServerAdminTest.mysql80).contains("LEFT(p.INFO, 10000) AS info"))
        let session = MySQLServerAdminTestSession(replies: [("processlist", MySQLServerAdminTest.rows(Self.processColumns, [
            ["5", "event_scheduler", "localhost", nil, "Daemon", "3600", "Waiting on empty queue", nil, "43", nil, nil, nil, nil, nil, nil, "0"],
            ["8", "admin", "10.0.1.5:51234", "shop", "Query", "12", "updating", "UPDATE t SET v = 1", "48", "SSL/TLS", "PuggleDB", "LOCK WAIT", "1764590400",
             "2", "0", "0"],
            ["9", "admin", "10.0.1.5:51235", nil, "Query", "0", "executing", "SELECT …", "49", "SSL/TLS", "PuggleDB", nil, nil, nil, nil, "1"],
        ]))])
        let processes = try await MySQLServerActivity.processes(session: session)
        #expect(processes.map(\.id) == [5, 8, 9])
        #expect(processes[0].isSystem && MySQLServerActivity.killRefusal(for: processes[0])?.contains("server’s own threads") == true)
        let waiting = processes[1]
        #expect(waiting.isWaitingForLock && waiting.rowsLocked == 2 && waiting.program == "PuggleDB" && waiting.threadID == 48)
        #expect(waiting.transactionStarted == Self.start && waiting.database == "shop" && waiting.state == "updating")
        #expect(MySQLServerActivity.killRefusal(for: waiting) == nil)
        #expect(processes[2].isOwnConnection && MySQLServerActivity.killRefusal(for: processes[2])
            == "Connection 9 is one of PuggleDB’s own, which this window’s tabs and consoles use. Stop what a console runs in the console itself.")
    }

    @Test("Every connection the session has open is marked as PuggleDB’s own and can’t be stopped, whichever of them read the list: catches a mark that moves with the pooled connection, and a Kill offered on a console’s")
    func ownConnections() async throws {
        let readByNine = MySQLServerAdminTest.rows(Self.processColumns, ["7", "8", "9", "4294967303"].map { id in
            [id, "admin", "10.0.1.5:5123\(id.suffix(1))", nil, "Sleep", "3", nil, nil, nil, nil, "PuggleDB", nil, nil, nil, nil, id == "9" ? "1" : "0"]
        })
        let session = MySQLServerAdminTestSession(openConnectionIDs: [7, 9]) { _, _ in readByNine }
        let list = try await MySQLServerActivity.processes(session: session)
        // 4294967303 is 7 past 32 bits: another connection’s.
        #expect(list.filter(\.isOwnConnection).map(\.id) == [7, 9])
        #expect(list.filter { MySQLServerActivity.killRefusal(for: $0) == nil }.map(\.id) == [8, 4_294_967_303])
        // Behind a proxy that numbers connections its own way, only the one that read the list is known.
        let proxied = MySQLServerAdminTestSession(openConnectionIDs: [8, 107]) { _, _ in readByNine }
        #expect(try await MySQLServerActivity.processes(session: proxied).filter(\.isOwnConnection).map(\.id) == [9])
    }

    @Test("An ordinary account’s process list falls back to what it may read (its own connections, without threads or transactions) and says what’s missing; its details leave out what it can’t read: catches the raw “SELECT command denied” such an account got in Processes")
    func processListForOrdinaryAccounts() async throws {
        let denied: [RelationalEvent] = [.message(MySQLServerAdminTest.error("SELECT command denied to user 'app'@'%' for table 'threads'", number: 1142,
                                                                           sqlState: "42000"))]
        let noProcess: [RelationalEvent] = [.message(MySQLServerAdminTest.error("Access denied; you need (at least one of) the PROCESS privilege(s) for this operation",
                                                                              number: 1227, sqlState: "42000"))]
        let session = MySQLServerAdminTestSession { sql, _ in
            if sql.contains("performance_schema.threads") || sql.contains("session_connect_attrs") || sql.contains("performance_schema.processlist") { return denied }
            if sql.contains("INNODB_TRX") { return noProcess }
            if sql.contains("information_schema.PROCESSLIST") {
                return MySQLServerAdminTest.rows(Self.processColumns, [["9", "app", "10.0.1.5:51235", nil, "Query", "0", "executing", "SELECT …", nil, nil, nil, nil,
                                                                        nil, nil, nil, "1"]])
            }
            return denied
        }
        let (processes, limitation) = try await MySQLServerActivity.processList(session: session)
        #expect(processes.map(\.id) == [9] && processes[0].threadID == nil && processes[0].transactionState == nil && processes[0].isOwnConnection)
        #expect(limitation == "This account sees only its own connections, without their transactions, threads or programs: PROCESS shows every connection and its transaction, and SELECT on performance_schema their threads and programs.")
        #expect(session.sentSQL.count == 5 && session.sentSQL.last?.contains("FROM information_schema.PROCESSLIST p") == true)
        #expect(!MySQLServerActivity.processesQuery(server: MySQLServerAdminTest.mysql80, details: false).contains("performance_schema.threads"))
        #expect(!MySQLServerActivity.processesQuery(server: MySQLServerAdminTest.mysql80, details: false, transactions: false).contains("INNODB_TRX"))
        let details = try await MySQLServerActivity.details(of: 9, session: session)
        #expect(details.transaction == nil && details.threadID == nil && details.connectAttributes.isEmpty)
        #expect(details.limitations == ["Reading the connection’s transaction needs the PROCESS privilege, which this account doesn’t have.",
                                        "Reading the connection’s thread, attributes, statements and locks needs SELECT on performance_schema, which this account doesn’t have."])
    }

    @Test("An account with SELECT on performance_schema but without PROCESS keeps its connections’ threads and programs, and is told that PROCESS shows the rest: catches advice to get SELECT on performance_schema, which it has")
    func processListWithoutProcess() async throws {
        let session = MySQLServerAdminTestSession { sql, _ in
            if sql.contains("INNODB_TRX") {
                return MySQLServerAdminTest.refused("Access denied; you need (at least one of) the PROCESS privilege(s) for this operation", number: 1227, sqlState: "42000")
            }
            return MySQLServerAdminTest.rows(Self.processColumns, [["9", "app", "10.0.1.5:51235", nil, "Query", "0", "executing", "SELECT …", "49", "SSL/TLS", "PuggleDB",
                                                                    nil, nil, nil, nil, "1"]])
        }
        let (processes, limitation) = try await MySQLServerActivity.processList(session: session)
        #expect(processes.map(\.threadID) == [49] && processes[0].program == "PuggleDB")
        #expect(limitation == "This account sees only its own connections, without their transactions: PROCESS shows every connection and its transaction.")
        #expect(session.sentSQL.last?.contains("performance_schema.threads") == true && session.sentSQL.last?.contains("INNODB_TRX") == false)
    }

    @Test("A connection’s details read its attributes, statements, transaction and locks by its thread: catches statements read for the wrong thread")
    func details() async throws {
        let statementColumns = ["sql_text", "db", "seconds", "lock_seconds", "rows_examined", "rows_sent", "rows_affected", "no_index", "no_good_index",
                                "tmp_disk_tables", "errors", "warnings", "running"]
        let session = MySQLServerAdminTestSession(replies: [
            ("INNODB_TRX", MySQLServerAdminTest.rows(["trx_id", "trx_mysql_thread_id", "trx_state", "started", "wait_started", "trx_isolation_level", "trx_rows_locked",
                                                 "trx_rows_modified", "trx_tables_locked", "trx_query"],
                                                [["4321", "8", "LOCK WAIT", "1764590400", "1764590410", "REPEATABLE READ", "2", "1", "1", "UPDATE t SET v = 1"]])),
            ("FROM performance_schema.threads WHERE PROCESSLIST_ID = 8", MySQLServerAdminTest.rows(["THREAD_ID"], [["48"]])),
            ("session_connect_attrs", MySQLServerAdminTest.rows(["ATTR_NAME", "ATTR_VALUE"], [["program_name", "PuggleDB"], ["_os", "macOS"]])),
            ("events_statements_current WHERE THREAD_ID = 48", MySQLServerAdminTest.rows(statementColumns,
                                                                                   [["UPDATE t SET v = 1", "shop", "12.5", "0", "1", "0", "0", "0", "0", "0", "0", "0", "1"]])),
            ("events_statements_history WHERE THREAD_ID = 48", MySQLServerAdminTest.rows(statementColumns, [
                ["SELECT * FROM t", "shop", "0.002", "0.0001", "2000", "2", "0", "1", "0", "0", "0", "1", "0"],
                ["START TRANSACTION", "shop", "0.0001", "0", "0", "0", "0", "0", "0", "0", "0", "0", "0"],
            ])),
            ("data_locks l WHERE l.THREAD_ID = 48", MySQLServerAdminTest.rows(["lock_id", "trx_id", "process_id", "thread_id", "db", "table_name", "partition_name",
                                                                         "index_name", "lock_type", "lock_mode", "lock_status", "lock_data"],
                                                                        [["1:2:4:3", "4321", "8", "48", "shop", "t", nil, "PRIMARY", "RECORD", "X,REC_NOT_GAP",
                                                                          "WAITING", "2"]])),
        ])
        let details = try await MySQLServerActivity.details(of: 8, session: session)
        #expect(details.threadID == 48 && details.connectAttributes == ["program_name": "PuggleDB", "_os": "macOS"])
        #expect(details.transaction == MySQLTransactionInfo(id: "4321", processID: 8, state: "LOCK WAIT", started: Self.start,
                                                            waitStarted: Self.start.addingTimeInterval(10), isolationLevel: "REPEATABLE READ", rowsLocked: 2,
                                                            rowsModified: 1, tablesLocked: 1, query: "UPDATE t SET v = 1"))
        #expect(details.currentStatement?.isRunning == true && details.currentStatement?.duration == 12.5)
        #expect(details.recentStatements.count == 2 && details.recentStatements[0].usedNoIndex && details.recentStatements[0].rowsExamined == 2000)
        #expect(details.locks.first?.lockMode == "X,REC_NOT_GAP" && details.locks.first?.isGranted == false && details.locks.first?.lockData == "2")
    }

    // MARK: Stopping

    @Test("Stopping a connection writes KILL on MySQL and mysql.rds_kill on Aurora, and the same for a statement: catches Aurora’s restricted KILL used")
    func killStatements() {
        #expect(MySQLServerActivity.kill(42, server: MySQLServerAdminTest.mysql80).statements == ["KILL 42"])
        #expect(MySQLServerActivity.killQuery(42, server: MySQLServerAdminTest.mysql84).statements == ["KILL QUERY 42"])
        let aurora = MySQLServerActivity.kill(42, server: MySQLServerAdminTest.aurora3)
        #expect(aurora.statements == ["CALL mysql.rds_kill(42)"] && aurora.notes.contains { $0.contains("mysql.rds_kill") })
        #expect(MySQLServerActivity.killQuery(42, server: MySQLServerAdminTest.aurora84).statements == ["CALL mysql.rds_kill_query(42)"])
        #expect(aurora.privilegeAdvice?.contains("CONNECTION_ADMIN") == true)
    }

    @Test("A sleeping connection can be closed but has no statement to stop: catches Kill Query offered where there’s nothing to stop")
    func sleepingConnections() {
        let sleeping = MySQLProcess(id: 7, user: "app", host: "h:1", command: "Sleep")
        #expect(MySQLServerActivity.killRefusal(for: sleeping) == nil && MySQLServerActivity.killQueryRefusal(for: sleeping) == "Connection 7 isn’t running a statement.")
        #expect(MySQLServerActivity.killQueryRefusal(for: MySQLProcess(id: 7, user: "app", host: "h:1", command: "Query")) == nil)
        let own = MySQLProcess(id: 8, user: "app", host: "h:1", command: "Query", isOwnConnection: true)
        #expect(MySQLServerActivity.killQueryRefusal(for: own) == MySQLServerActivity.killRefusal(for: own))
    }

    @Test("Stopping refuses PuggleDB’s own connection, and says when the connection has gone or isn’t this account’s to stop: catches “Unknown thread id” shown raw")
    func stopping() async throws {
        let session = MySQLServerAdminTestSession { sql, _ in
            switch sql {
            case "KILL 7": MySQLServerAdminTest.refused("Unknown thread id: 7", number: 1094)
            case "KILL 8": MySQLServerAdminTest.refused("You are not owner of thread 8", number: 1095)
            default: MySQLServerAdminTest.ok
            }
        }
        await #expect(throws: DatabaseError.configuration(message: "Connection 7 has already ended.")) {
            try await MySQLServerActivity.stop(MySQLProcess(id: 7, user: "app", host: "h:1"), session: session)
        }
        await #expect(throws: DatabaseError.configuration(message: MySQLServerActivity.killAdvice(MySQLServerAdminTest.mysql80))) {
            try await MySQLServerActivity.stop(MySQLProcess(id: 8, user: "app", host: "h:1"), session: session)
        }
        try await MySQLServerActivity.stopQuery(MySQLProcess(id: 9, user: "app", host: "h:1"), session: session)
        await #expect(throws: DatabaseError.self) {
            try await MySQLServerActivity.stop(MySQLProcess(id: 10, user: "admin", host: "h:1", isOwnConnection: true), session: session)
        }
        #expect(session.sentSQL == ["KILL 7", "KILL 8", "KILL QUERY 9"])
    }
}

/// InnoDB’s status read into sections, numbers and the latest deadlock (in MySQL 8.0.18’s layout and the older one),
/// and its locks and waits.
@Suite("MySQL InnoDB status", .timeLimit(.minutes(1)))
struct MySQLInnoDBStatusTests {
    /// A status report as MySQL 8 writes one, with a deadlock in the 8.0.18 layout (holds before waits).
    static let report = """

        =====================================
        2026-12-01 12:00:05 0x7f3c2a1b6700 INNODB MONITOR OUTPUT
        =====================================
        Per second averages calculated from the last 12 seconds
        -----------------
        BACKGROUND THREAD
        -----------------
        srv_master_thread loops: 10 srv_active, 0 srv_shutdown, 300 srv_idle
        ----------
        SEMAPHORES
        ----------
        OS WAIT ARRAY INFO: reservation count 20
        ------------------------
        LATEST DETECTED DEADLOCK
        ------------------------
        2026-12-01 11:59:58 140720925869824
        *** (1) TRANSACTION:
        TRANSACTION 1849, ACTIVE 5 sec starting index read
        mysql tables in use 1, locked 1
        LOCK WAIT 3 lock struct(s), heap size 1128, 2 row lock(s), undo log entries 1
        MySQL thread id 21, OS thread handle 140720930461440, query id 310 172.17.0.1 admin updating
        UPDATE t SET v = 1 WHERE id = 2

        *** (1) HOLDS THE LOCK(S):
        RECORD LOCKS space id 7 page no 4 n bits 72 index PRIMARY of table `shop`.`t` trx id 1849 lock_mode X locks rec but not gap
        Record lock, heap no 2 PHYSICAL RECORD: n_fields 4; compact format; info bits 0
         0: len 4; hex 80000001; asc     ;;

        *** (1) WAITING FOR THIS LOCK TO BE GRANTED:
        RECORD LOCKS space id 7 page no 4 n bits 72 index PRIMARY of table `shop`.`t` trx id 1849 lock_mode X locks rec but not gap waiting
        Record lock, heap no 3 PHYSICAL RECORD: n_fields 4; compact format; info bits 0

        *** (2) TRANSACTION:
        TRANSACTION 1850, ACTIVE 3 sec starting index read
        mysql tables in use 1, locked 1
        LOCK WAIT 3 lock struct(s), heap size 1128, 2 row lock(s), undo log entries 1
        MySQL thread id 22, OS thread handle 140720929404672, query id 311 172.17.0.1 admin updating
        UPDATE t
        SET v = 2 WHERE id = 1

        *** (2) HOLDS THE LOCK(S):
        RECORD LOCKS space id 7 page no 4 n bits 72 index PRIMARY of table `shop`.`t` trx id 1850 lock_mode X locks rec but not gap

        *** (2) WAITING FOR THIS LOCK TO BE GRANTED:
        TABLE LOCK table `shop`.`t` trx id 1850 lock mode IX waiting

        *** WE ROLL BACK TRANSACTION (2)
        ------------
        TRANSACTIONS
        ------------
        Trx id counter 1852
        Purge done for trx's n:o < 1851 undo n:o < 0 state: running but idle
        History list length 17
        LIST OF TRANSACTIONS FOR EACH SESSION:
        ---TRANSACTION 421196065640664, not started
        0 lock struct(s), heap size 1128, 0 row lock(s)
        ---TRANSACTION 1851, ACTIVE 2 sec
        2 lock struct(s), heap size 1128, 1 row lock(s), undo log entries 1
        --------
        FILE I/O
        --------
        I/O thread 0 state: waiting for completed aio requests (insert buffer thread)
        ---
        LOG
        ---
        Log sequence number          23185093
        Log buffer assigned up to    23185093
        Last checkpoint at           23185000
        ----------------------
        BUFFER POOL AND MEMORY
        ----------------------
        Total large memory allocated 0
        Buffer pool size   8192
        Free buffers       6955
        Database pages     1228
        Modified db pages  3
        Buffer pool hit rate 998 / 1000, young-making rate 0 / 1000 not 0 / 1000
        --------------
        ROW OPERATIONS
        --------------
        1 queries inside InnoDB, 2 queries in queue
        0 read views open inside InnoDB
        Number of rows inserted 120, updated 30, deleted 4, read 9000
        0.50 inserts/s, 0.25 updates/s, 0.00 deletes/s, 12.75 reads/s
        ----------------------------
        END OF INNODB MONITOR OUTPUT
        ============================
        """

    @Test("The report reads into its sections and numbers: catches the buffer pool’s hit rate read per thousand, or sections cut at --- lines inside them")
    func sectionsAndNumbers() {
        let status = MySQLInnoDB.parse(Self.report)
        #expect(status.header == "2026-12-01 12:00:05 0x7f3c2a1b6700 INNODB MONITOR OUTPUT")
        #expect(status.averagingSeconds == 12)
        #expect(status.sections.map(\.title) == ["BACKGROUND THREAD", "SEMAPHORES", "LATEST DETECTED DEADLOCK", "TRANSACTIONS", "FILE I/O", "LOG",
                                                 "BUFFER POOL AND MEMORY", "ROW OPERATIONS"])
        #expect(status.section("transactions")?.body.contains("---TRANSACTION 1851, ACTIVE 2 sec") == true)
        #expect(status.historyListLength == 17 && status.activeTransactions == 1)
        #expect(status.bufferPoolPages == 8192 && status.freeBuffers == 6955 && status.databasePages == 1228 && status.modifiedPages == 3)
        #expect(status.bufferPoolHitRate == 99.8)
        #expect(status.queriesInsideInnoDB == 1 && status.queriesInQueue == 2 && status.readViewsOpen == 0)
        #expect(status.logSequenceNumber == 23_185_093 && status.lastCheckpoint == 23_185_000)
        #expect(status.insertsPerSecond == 0.5 && status.updatesPerSecond == 0.25 && status.deletesPerSecond == 0 && status.readsPerSecond == 12.75)
        #expect(status.latestForeignKeyError == nil)
    }

    @Test("The latest deadlock reads each transaction’s facts, statement over several lines, held and awaited locks, and the one rolled back: catches a victim shown as the winner")
    func deadlock() throws {
        let deadlock = try #require(MySQLInnoDB.parse(Self.report).latestDeadlock)
        #expect(deadlock.timeText == "2026-12-01 11:59:58 140720925869824" && deadlock.rolledBackTransaction == 2)
        #expect(deadlock.transactions.map(\.number) == [1, 2] && deadlock.victim?.transactionID == "1850")
        let first = deadlock.transactions[0]
        #expect(first.transactionID == "1849" && first.activeSeconds == 5 && first.state == "starting index read")
        #expect(first.tablesInUse == 1 && first.tablesLocked == 1 && first.lockStructs == 3 && first.rowLocks == 2 && first.undoLogEntries == 1)
        #expect(first.processID == 21 && first.host == "172.17.0.1" && first.user == "admin" && first.query == "UPDATE t SET v = 1 WHERE id = 2")
        #expect(first.holds.map(\.mode) == ["X locks rec but not gap"] && first.holds.first?.table == "shop.t" && first.holds.first?.index == "PRIMARY")
        #expect(first.waitsFor.first?.mode == "X locks rec but not gap waiting" && first.waitsFor.first?.isRecordLock == true)
        let second = deadlock.transactions[1]
        #expect(second.query == "UPDATE t\nSET v = 2 WHERE id = 1" && second.processID == 22)
        #expect(second.waitsFor == [MySQLDeadlockLock(description: "TABLE LOCK table `shop`.`t` trx id 1850 lock mode IX waiting", isRecordLock: false,
                                                       table: "shop.t", mode: "IX waiting")])
    }

    @Test("A deadlock in the older layout (waits without holds for the first transaction) reads the same way: catches Aurora MySQL 3’s older reports read as empty")
    func olderDeadlockLayout() throws {
        let body = """
            2026-12-01 11:59:58 0x7f00
            *** (1) TRANSACTION:
            TRANSACTION 900, ACTIVE 2 sec starting index read
            mysql tables in use 1, locked 1
            LOCK WAIT 2 lock struct(s), heap size 1136, 1 row lock(s)
            MySQL thread id 5, OS thread handle 1, query id 10 localhost app statistics
            SELECT * FROM `shop`.`t` WHERE id = 1 FOR UPDATE
            *** (1) WAITING FOR THIS LOCK TO BE GRANTED:
            RECORD LOCKS space id 3 page no 3 n bits 72 index `PRIMARY` of table `shop`.`t` trx id 900 lock_mode X locks rec but not gap waiting
            *** (2) TRANSACTION:
            TRANSACTION 901, ACTIVE 3 sec starting index read
            MySQL thread id 6, OS thread handle 2, query id 11 localhost app statistics
            SELECT * FROM `shop`.`t` WHERE id = 2 FOR UPDATE
            *** (2) HOLDS THE LOCK(S):
            RECORD LOCKS space id 3 page no 3 n bits 72 index `PRIMARY` of table `shop`.`t` trx id 901 lock_mode X locks rec but not gap
            *** (2) WAITING FOR THIS LOCK TO BE GRANTED:
            RECORD LOCKS space id 3 page no 3 n bits 72 index `PRIMARY` of table `shop`.`t` trx id 901 lock_mode X locks rec but not gap waiting
            *** WE ROLL BACK TRANSACTION (1)
            """
        let deadlock = try #require(MySQLInnoDB.parseDeadlock(body))
        #expect(deadlock.transactions.count == 2 && deadlock.rolledBackTransaction == 1 && deadlock.victim?.processID == 5)
        #expect(deadlock.transactions[0].holds.isEmpty && deadlock.transactions[0].waitsFor.first?.index == "PRIMARY")
        #expect(deadlock.transactions[0].query == "SELECT * FROM `shop`.`t` WHERE id = 1 FOR UPDATE")
        #expect(deadlock.transactions[1].holds.count == 1 && deadlock.transactions[1].user == "app")
        #expect(MySQLInnoDB.parseDeadlock("No deadlocks here") == nil)
    }

    @Test("A status without deadlocks or a LOG section (as Aurora writes it) leaves those nil: catches a crash on Aurora’s shorter report")
    func shortReport() async throws {
        let session = MySQLServerAdminTestSession(server: MySQLServerAdminTest.aurora3, replies: [("SHOW ENGINE INNODB STATUS", MySQLServerAdminTest.rows(["Type", "Name", "Status"], [[
            "InnoDB", "", "\n=====\n2026-12-01 INNODB MONITOR OUTPUT\n=====\n------------\nTRANSACTIONS\n------------\nHistory list length 0\n",
        ]]))])
        let status = try await MySQLInnoDB.status(session: session)
        #expect(status.sections.map(\.title) == ["TRANSACTIONS"] && status.historyListLength == 0)
        #expect(status.latestDeadlock == nil && status.logSequenceNumber == nil && status.bufferPoolHitRate == nil)
        let refused = MySQLServerAdminTestSession(replies: [("SHOW ENGINE", MySQLServerAdminTest.refused("Access denied; you need (at least one of) the PROCESS privilege(s)",
                                                                                            number: 1227, sqlState: "42000"))])
        await #expect(throws: DatabaseError.configuration(message: "Reading InnoDB’s status needs the PROCESS privilege, which this account doesn’t have.")) {
            _ = try await MySQLInnoDB.status(session: refused)
        }
    }

    @Test("Locks, lock waits and metadata locks read their rows, and need the Performance Schema: catches a lock wait’s two sides swapped")
    func locksAndWaits() async throws {
        let session = MySQLServerAdminTestSession(replies: [
            ("data_lock_waits", MySQLServerAdminTest.rows(["waiting_trx", "blocking_trx", "waiting_pid", "blocking_pid", "db", "table_name", "index_name", "lock_type",
                                                      "waiting_mode", "blocking_mode", "lock_data", "waiting_query", "blocking_query", "wait_started"],
                                                     [["1849", "1850", "21", "22", "shop", "t", "PRIMARY", "RECORD", "X,REC_NOT_GAP", "X,REC_NOT_GAP", "2",
                                                       "UPDATE t SET v = 1 WHERE id = 2", nil, "1764590400"]])),
            ("metadata_locks", MySQLServerAdminTest.rows(["object_type", "db", "name", "lock_type", "duration", "lock_status", "process_id", "thread_id"],
                                                    [["TABLE", "shop", "t", "EXCLUSIVE", "TRANSACTION", "PENDING", "23", "50"]])),
        ])
        let wait = try #require(try await MySQLInnoDB.lockWaits(session: session).first)
        #expect(wait.waitingProcessID == 21 && wait.blockingProcessID == 22 && wait.blockingQuery == nil && wait.lockData == "2")
        #expect(wait.waitStarted == Date(timeIntervalSince1970: 1_764_590_400) && wait.table == "t")
        #expect(MySQLInnoDB.lockWaitsQuery.contains("COALESCE(rt.PROCESSLIST_INFO, rx.trx_query)"))
        let metadata = try await MySQLInnoDB.metadataLocks(session: session)
        #expect(metadata == [MySQLMetadataLock(objectType: "TABLE", database: "shop", name: "t", lockType: "EXCLUSIVE", duration: "TRANSACTION", isGranted: false,
                                               processID: 23, threadID: 50)])
        #expect(session.sentSQL.last?.contains("PS_CURRENT_THREAD_ID()") == true)
        let off = MySQLServerAdminTestSession(server: MySQLServerAdminTest.noPerformanceSchema, replies: [])
        await #expect(throws: DatabaseError.self) { _ = try await MySQLInnoDB.locks(session: off) }
        #expect(off.sentSQL.isEmpty)
    }
}
