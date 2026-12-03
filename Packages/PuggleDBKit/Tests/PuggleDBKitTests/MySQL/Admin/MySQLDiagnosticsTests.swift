import Foundation
import Testing
@testable import PuggleDBKit

/// Top queries, logs, table maintenance, schema health and replication against scripted replies: what each reads,
/// how its rows read, which statements it writes on MySQL and on Amazon Aurora, and what it says when it can’t.
@Suite("MySQL diagnostics", .timeLimit(.minutes(1)))
struct MySQLDiagnosticsTests {
    // MARK: Top queries

    @Test("Top queries ask for the right order, limit and database, leave administration out unless asked, and gate CPU time by version: catches PuggleDB’s own polling topping the list")
    func digestsQuery() {
        let sql = MySQLTopQueries.digestsQuery(orderBy: .rowsExamined, limit: 25, database: "shop", includesAdministration: false, server: MySQLServerAdminTest.mysql80)
        #expect(sql.contains("ORDER BY SUM_ROWS_EXAMINED DESC LIMIT 25") && sql.contains("SCHEMA_NAME = 'shop'") && sql.contains("SUM_CPU_TIME / 1e12"))
        #expect(sql.contains("DIGEST_TEXT NOT LIKE 'SHOW %'"))
        let old = MySQLTopQueries.digestsQuery(orderBy: .totalLatency, limit: 0, database: nil, includesAdministration: true, server: MySQLServerAdminTest.mysql8019)
        #expect(old.contains("NULL AS cpu_seconds") && !old.contains("WHERE") && old.contains("LIMIT 1"))
        #expect(MySQLDigestOrder.allCases.allSatisfy { !$0.displayName.isEmpty })
    }

    @Test("A digest row reads its latencies in seconds, its counts and its times: catches picoseconds shown as seconds")
    func digestRows() async throws {
        let columns = ["db", "digest", "digest_text", "sample_text", "count", "total_seconds", "average_seconds", "minimum_seconds", "maximum_seconds", "p95_seconds",
                       "p99_seconds", "lock_seconds", "cpu_seconds", "errors", "warnings", "rows_affected", "rows_sent", "rows_examined", "tmp_tables",
                       "tmp_disk_tables", "full_joins", "full_scans", "sorted_rows", "no_index", "no_good_index", "first_seen", "last_seen"]
        let session = MySQLServerAdminTestSession(replies: [("events_statements_summary_by_digest", MySQLServerAdminTest.rows(columns, [
            ["shop", "ab12", "SELECT * FROM `t` WHERE `v` > ?", "SELECT * FROM t WHERE v > 3", "40", "2.5", "0.0625", "0.01", "0.4", "0.3", "0.39", "0.001",
             "1.5", "0", "2", "0", "400", "80000", "4", "1", "0", "40", "0", "40", "0", "1764590400", "1764594000"],
            [nil, nil, nil, nil, "7", "0.1", "0.01", "0", "0.05", nil, nil, "0", nil, "0", "0", "0", "0", "0", "0", "0", "0", "0", "0", "0", "0", nil, nil],
        ]))])
        let digests = try await MySQLTopQueries.digests(session: session)
        let first = digests[0]
        #expect(first.count == 40 && first.totalLatency == 2.5 && first.averageLatency == 0.0625 && first.p99Latency == 0.39 && first.cpuTime == 1.5)
        #expect(first.averageRowsExamined == 2000 && first.usesNoIndex && first.lastSeen == Date(timeIntervalSince1970: 1_764_594_000))
        #expect(digests[1].isOverflow && digests[1].id == "/other")
        let reset = MySQLTopQueries.reset(server: MySQLServerAdminTest.aurora3)
        #expect(reset.statements == ["TRUNCATE TABLE performance_schema.events_statements_summary_by_digest"] && reset.refusal == nil)
        #expect(MySQLTopQueries.reset(server: MySQLServerAdminTest.noPerformanceSchema).refusal != nil)
        let off = MySQLServerAdminTestSession(server: MySQLServerAdminTest.noPerformanceSchema, replies: [])
        await #expect(throws: DatabaseError.self) { _ = try await MySQLTopQueries.digests(session: off) }
    }

    // MARK: Logs

    @Test("Log settings read where logs go, and the reasons a log can’t be read say what to change: on MySQL the SET PERSIST statements that send it to a table, on Aurora the parameter group: catches a slow log written to a file read as empty")
    func logSettings() async throws {
        let session = MySQLServerAdminTestSession(replies: [("@@log_output", MySQLServerAdminTest.rows(
            ["log_output", "slow_log", "general_log", "long_query_time", "no_index", "min_rows", "slow_admin", "slow_file", "general_file", "error_file", "verbosity"],
            [["FILE,TABLE", "1", "0", "0.500000", "1", "100", "0", "/var/lib/mysql/slow.log", "/var/lib/mysql/general.log", "stderr", "2"]]))])
        let settings = try await MySQLLogs.settings(session: session)
        #expect(settings == MySQLLogSettings(output: ["FILE", "TABLE"], slowLogIsOn: true, generalLogIsOn: false, longQueryTime: 0.5, logsQueriesNotUsingIndexes: true,
                                             minimumExaminedRows: 100, slowLogFile: "/var/lib/mysql/slow.log", generalLogFile: "/var/lib/mysql/general.log",
                                             errorLogFile: "stderr", errorLogVerbosity: 2))
        #expect(MySQLLogs.slowLogUnavailableReason(settings: settings, server: MySQLServerAdminTest.mysql80) == nil)
        #expect(MySQLLogs.generalLogUnavailableReason(settings: settings, server: MySQLServerAdminTest.mysql80)
            == "The general query log is off. To read it here, an administrator can turn it on with SET PERSIST general_log = ON.")
        // A fresh install: both logs off, to a file. The reason gives the statements the change runs.
        let fresh = MySQLLogSettings(output: ["FILE"])
        #expect(MySQLLogs.slowLogUnavailableReason(settings: fresh, server: MySQLServerAdminTest.mysql84)
            == "The slow query log is off, and log_output is FILE. To read it here, an administrator can turn it on and send it to a table with SET PERSIST log_output = 'TABLE' and SET PERSIST slow_query_log = ON.")
        let toTables = MySQLLogs.tableLogging(slowLog: true, settings: fresh, server: MySQLServerAdminTest.mysql84)
        #expect(toTables.statements == ["SET PERSIST log_output = 'TABLE'", "SET PERSIST slow_query_log = ON"] && toTables.refusal == nil)
        #expect(toTables.privilegeAdvice?.contains("SYSTEM_VARIABLES_ADMIN") == true)
        // A slow log already written to a file keeps its file and gains the table.
        let onToFile = MySQLLogSettings(output: ["FILE"], slowLogIsOn: true)
        #expect(MySQLLogs.tableLogging(slowLog: true, settings: onToFile, server: MySQLServerAdminTest.mysql84).statements == ["SET PERSIST log_output = 'FILE,TABLE'"])
        #expect(MySQLLogs.slowLogUnavailableReason(settings: onToFile, server: MySQLServerAdminTest.mysql84)
            == "The slow query log is written to a file (log_output is FILE), so PuggleDB can’t read it. To read it here, an administrator can send it to a table with SET PERSIST log_output = 'FILE,TABLE'.")
        #expect(MySQLLogs.tableLogging(generalLog: true, settings: settings, server: MySQLServerAdminTest.mysql84).statements == ["SET PERSIST general_log = ON"])
        #expect(MySQLLogs.tableLogging(slowLog: true, settings: settings, server: MySQLServerAdminTest.mysql84).isEmpty)
        // A general log that’s on, and goes nowhere or to a file, starts writing every statement to its table with the slow log’s.
        let general = "The general query log keeps every statement the server runs; turn it off again once you’ve read what you need."
        for output in ["NONE", "FILE"] {
            let change = MySQLLogs.tableLogging(slowLog: true, settings: MySQLLogSettings(output: [output], generalLogIsOn: true), server: MySQLServerAdminTest.mysql84)
            #expect(change.notes.contains(general))
        }
        #expect(!toTables.notes.contains(general))
        // On Aurora the same change is refused before anything is sent, naming the parameter group.
        #expect(MySQLLogs.tableLogging(slowLog: true, settings: fresh, server: MySQLServerAdminTest.aurora3).refusal?.contains("parameter group") == true)
        let file = MySQLLogSettings(output: ["FILE"], slowLogIsOn: true)
        #expect(MySQLLogs.slowLogUnavailableReason(settings: file, server: MySQLServerAdminTest.aurora3)
            == "The slow query log is written to a file (log_output is FILE), so PuggleDB can’t read it. Set log_output to TABLE in the instance’s DB parameter group in Amazon RDS, or read the file through Amazon RDS’s log files.")
        #expect(MySQLLogs.slowLogUnavailableReason(settings: MySQLLogSettings(output: ["FILE"]), server: MySQLServerAdminTest.aurora3)
            == "The slow query log is off. Turn on slow_query_log and set log_output to TABLE in the instance’s DB parameter group in Amazon RDS to read it here.")
        #expect(MySQLLogs.errorLogUnavailableReason(server: MySQLServerAdminTest.mysql8019)?.contains("8.0.22") == true)
        #expect(MySQLLogs.errorLogUnavailableReason(server: MySQLServerAdminTest.mysql80) == nil)
    }

    @Test("A log that’s on is turned off with SET PERSIST of its own switch, log_output and its table’s rows left as they are; on Aurora the change carries the parameter group’s refusal: catches a log turned on for good that can’t be turned off")
    func loggingOff() {
        let bothOn = MySQLLogSettings(output: ["TABLE"], slowLogIsOn: true, generalLogIsOn: true)
        let general = MySQLLogs.loggingOff(generalLog: true, settings: bothOn, server: MySQLServerAdminTest.mysql84)
        #expect(general.statements == ["SET PERSIST general_log = OFF"] && general.refusal == nil)
        #expect(general.notes == ["The log stops now, and stays off after the server restarts.",
                                  "What it wrote stays in mysql.general_log until the table is emptied."])
        #expect(general.privilegeAdvice?.contains("SYSTEM_VARIABLES_ADMIN") == true)
        let both = MySQLLogs.loggingOff(slowLog: true, generalLog: true, settings: bothOn, server: MySQLServerAdminTest.mysql84)
        #expect(both.statements == ["SET PERSIST slow_query_log = OFF", "SET PERSIST general_log = OFF"])
        #expect(both.notes.last == "What they wrote stays in mysql.slow_log and mysql.general_log until the tables are emptied.")
        // A log written only to a file has no rows to speak of, and a log that’s off has nothing to turn off.
        let toFile = MySQLLogs.loggingOff(slowLog: true, settings: MySQLLogSettings(output: ["FILE"], slowLogIsOn: true), server: MySQLServerAdminTest.mysql84)
        #expect(toFile.statements == ["SET PERSIST slow_query_log = OFF"] && toFile.notes.count == 1)
        #expect(MySQLLogs.loggingOff(slowLog: true, settings: MySQLLogSettings(output: ["TABLE"]), server: MySQLServerAdminTest.mysql84).isEmpty)
        #expect(MySQLLogs.loggingOff(slowLog: true, settings: bothOn, server: MySQLServerAdminTest.aurora3).refusal?.contains("parameter group") == true)
    }

    @Test("Slow log rows read durations with their fractions and the statement as text, newest first since a time: catches 1.5-second queries shown as 1 second")
    func slowLog() async throws {
        let session = MySQLServerAdminTestSession(replies: [("FROM mysql.slow_log", MySQLServerAdminTest.rows(
            ["start_time", "user_host", "query_seconds", "lock_seconds", "rows_sent", "rows_examined", "db", "sql_text", "thread_id"],
            [["1764590400.123456", "admin[admin] @  [10.0.1.5]", "1.502000", "0.000100", "1", "2000000", "shop", "SELECT SLEEP(1.5)", "21"]]))])
        let since = Date(timeIntervalSince1970: 1_764_590_000)
        let entries = try await MySQLLogs.slowLog(limit: 10, since: since, session: session)
        #expect(entries == [MySQLSlowLogEntry(start: Date(timeIntervalSince1970: 1_764_590_400.123456), userHost: "admin[admin] @  [10.0.1.5]", queryTime: 1.502,
                                              lockTime: 0.0001, rowsSent: 1, rowsExamined: 2_000_000, database: "shop", sql: "SELECT SLEEP(1.5)", processID: 21)])
        let sql = session.sentSQL[0]
        #expect(sql.contains("start_time >= FROM_UNIXTIME(1764590000.000)") && sql.contains("LEFT(CONVERT(sql_text USING utf8mb4), 65535)") && sql.contains("LIMIT 10"))
        #expect(sql.contains("MICROSECOND(query_time) / 1000000"))
        await #expect(throws: DatabaseError.self) { _ = try await MySQLLogs.slowLog(fromBackup: true, session: session) }
        let aurora = MySQLServerAdminTestSession(server: MySQLServerAdminTest.aurora3, replies: [("mysql.slow_log_backup", MySQLServerAdminTest.rows(["sql_text"], []))])
        #expect(try await MySQLLogs.slowLog(fromBackup: true, session: aurora).isEmpty)
    }

    @Test("General and error log rows read with their times and priorities, the general log’s statements cut as the slow log’s, and only the priorities asked for: catches error log notes drowning its errors, or hundreds of large INSERTs read whole")
    func generalAndErrorLogs() async throws {
        let session = MySQLServerAdminTestSession(replies: [
            ("mysql.general_log", MySQLServerAdminTest.rows(["event_time", "user_host", "thread_id", "command_type", "argument"],
                                                      [["1764590400", "admin[admin] @ localhost []", "8", "Query", "SELECT 1"]])),
            ("performance_schema.error_log", MySQLServerAdminTest.rows(["logged", "thread_id", "priority", "error_code", "subsystem", "message"],
                                                                 [["1764590400.5", "0", "Error", "MY-010119", "Server", "Aborting"]])),
        ])
        #expect(try await MySQLLogs.generalLog(session: session) == [MySQLGeneralLogEntry(time: Date(timeIntervalSince1970: 1_764_590_400),
                                                                                         userHost: "admin[admin] @ localhost []", processID: 8, command: "Query",
                                                                                         argument: "SELECT 1")])
        #expect(session.sentSQL.last?.contains("LEFT(CONVERT(argument USING utf8mb4), 65535) AS argument") == true)
        let errors = try await MySQLLogs.errorLog(priorities: ["Error", "Warning"], session: session)
        #expect(errors.first?.isError == true && errors.first?.errorCode == "MY-010119" && errors.first?.subsystem == "Server")
        #expect(session.sentSQL.last?.contains("PRIO IN ('Error', 'Warning')") == true)
    }

    @Test("Rotating a log uses Aurora’s procedures on Aurora and empties the table elsewhere: catches TRUNCATE sent to Aurora, which doesn’t allow it")
    func rotation() {
        let aurora = MySQLLogs.rotateSlowLog(server: MySQLServerAdminTest.aurora3)
        #expect(aurora.statements == ["CALL mysql.rds_rotate_slow_log"] && aurora.notes.first?.contains("mysql.slow_log_backup") == true)
        #expect(MySQLLogs.rotateGeneralLog(server: MySQLServerAdminTest.aurora84).statements == ["CALL mysql.rds_rotate_general_log"])
        #expect(MySQLLogs.rotateSlowLog(server: MySQLServerAdminTest.mysql80).statements == ["TRUNCATE TABLE mysql.slow_log"])
        #expect(MySQLLogs.rotateGeneralLog(server: MySQLServerAdminTest.mysql84).statements == ["TRUNCATE TABLE mysql.general_log"])
    }

    // MARK: Maintenance

    static let orders = RelationalObjectRef(database: "shop", schema: "", name: "orders")
    static let items = RelationalObjectRef(database: "shop", schema: "", name: "order items")

    @Test("Maintenance statements name every table, with options and histograms written as MySQL takes them: catches a histogram on several tables or an option in the wrong place")
    func maintenanceStatements() {
        #expect(MySQLTableMaintenance.statement(.analyze, tables: [Self.orders, Self.items]) == "ANALYZE TABLE `shop`.`orders`, `shop`.`order items`")
        #expect(MySQLTableMaintenance.statement(.optimize, tables: [Self.orders], local: true) == "OPTIMIZE NO_WRITE_TO_BINLOG TABLE `shop`.`orders`")
        #expect(MySQLTableMaintenance.statement(.check(.extended), tables: [Self.orders]) == "CHECK TABLE `shop`.`orders` EXTENDED")
        #expect(MySQLTableMaintenance.statement(.check(.forUpgrade), tables: [Self.orders]) == "CHECK TABLE `shop`.`orders` FOR UPGRADE")
        #expect(MySQLTableMaintenance.statement(.check(.standard), tables: [Self.orders]) == "CHECK TABLE `shop`.`orders`")
        #expect(MySQLTableMaintenance.statement(.checksum(extended: true), tables: [Self.orders]) == "CHECKSUM TABLE `shop`.`orders` EXTENDED")
        #expect(MySQLTableMaintenance.statement(.updateHistogram(columns: ["total", "status"], buckets: 32), tables: [Self.orders])
            == "ANALYZE TABLE `shop`.`orders` UPDATE HISTOGRAM ON `total`, `status` WITH 32 BUCKETS")
        #expect(MySQLTableMaintenance.statement(.dropHistogram(columns: ["total"]), tables: [Self.orders]) == "ANALYZE TABLE `shop`.`orders` DROP HISTOGRAM ON `total`")
        #expect(MySQLTableMaintenance.problems(.updateHistogram(columns: [], buckets: 2000), tables: [Self.orders, Self.items], server: MySQLServerAdminTest.mysql80)
            == ["Histograms are made for one table at a time.", "Choose the columns to make histograms for.", "A histogram has from 1 to 1,024 buckets."])
        #expect(MySQLTableMaintenance.problems(.optimize, tables: [Self.orders], server: MySQLServerAdminTest.aurora3Reader).first?.contains("writer endpoint") == true)
        #expect(MySQLTableMaintenance.problems(.check(.quick), tables: [Self.orders], server: MySQLServerAdminTest.aurora3Reader).isEmpty)
        #expect(MySQLTableMaintenance.problems(.analyze, tables: [], server: MySQLServerAdminTest.mysql80) == ["Choose at least one table."])
    }

    @Test("Running maintenance returns each table’s messages and checksums, and refuses changes on a read-only connection or a reader before sending: catches OPTIMIZE sent to a reader")
    func runningMaintenance() async throws {
        let session = MySQLServerAdminTestSession { sql, _ in
            if sql.hasPrefix("CHECKSUM") {
                return MySQLServerAdminTest.rows(["Table", "Checksum"], [["shop.orders", "1234567"], ["shop.order items", nil]])
            }
            return MySQLServerAdminTest.rows(["Table", "Op", "Msg_type", "Msg_text"], [["shop.orders", "optimize", "note", "Table does not support optimize, doing recreate + analyze instead"],
                                                                                 ["shop.orders", "optimize", "status", "OK"]])
        }
        let messages = try await MySQLTableMaintenance.run(.optimize, tables: [Self.orders], session: session)
        #expect(messages.count == 2 && messages.allSatisfy { !$0.isError } && messages[1].text == "OK")
        #expect(session.calls.first?.options.timeout == MySQLServerAdminChange.timeout)
        let checksums = try await MySQLTableMaintenance.run(.checksum(extended: false), tables: [Self.orders, Self.items], session: session)
        #expect(checksums.map(\.checksum) == ["1234567", nil] && checksums[1].isError)
        let readOnly = MySQLServerAdminTestSession(isReadOnly: true) { _, _ in MySQLServerAdminTest.ok }
        await #expect(throws: DatabaseError.readOnly) { _ = try await MySQLTableMaintenance.run(.analyze, tables: [Self.orders], session: readOnly) }
        _ = try? await MySQLTableMaintenance.run(.check(.standard), tables: [Self.orders], session: readOnly)
        #expect(readOnly.sentSQL == ["CHECK TABLE `shop`.`orders`"])
        let reader = MySQLServerAdminTestSession(server: MySQLServerAdminTest.aurora3Reader) { _, _ in MySQLServerAdminTest.ok }
        await #expect(throws: DatabaseError.self) { _ = try await MySQLTableMaintenance.run(.optimize, tables: [Self.orders], session: reader) }
        #expect(reader.sentSQL.isEmpty)
    }

    // MARK: Schema health

    @Test("Health findings read from the sys schema and information_schema, in one database or all but the system ones: catches system databases listed as unhealthy")
    func healthFindings() async throws {
        let session = MySQLServerAdminTestSession(replies: [
            ("sys.schema_unused_indexes", MySQLServerAdminTest.rows(["db", "table_name", "index_name", "non_unique"], [["shop", "orders", "ix_note", "1"], ["shop", "orders", "uq_ref", "0"]])),
            ("sys.schema_redundant_indexes", MySQLServerAdminTest.rows(["table_schema", "table_name", "redundant_index_name", "redundant_index_columns",
                                                                   "redundant_index_non_unique", "dominant_index_name", "dominant_index_columns",
                                                                   "dominant_index_non_unique", "subpart_exists", "sql_drop_index"],
                                                                  [["shop", "orders", "ix_customer", "customer_id", "1", "ix_customer_date", "customer_id,created_at", "1", "0",
                                                                    "ALTER TABLE `shop`.`orders` DROP INDEX `ix_customer`"]])),
            ("CONSTRAINT_TYPE = 'PRIMARY KEY'", MySQLServerAdminTest.rows(["db", "table_name", "engine", "row_estimate", "has_unique_key"], [["shop", "events", "InnoDB", "5000", "1"]])),
            ("DATA_LENGTH + INDEX_LENGTH DESC", MySQLServerAdminTest.rows(["db", "table_name", "engine", "row_format", "row_estimate", "data_bytes", "index_bytes", "free_bytes",
                                                                     "auto_increment", "created", "updated"],
                                                                    [["shop", "orders", "InnoDB", "Dynamic", "100000", "16777216", "4194304", "7340032", "100001",
                                                                      "1764590400", nil]])),
            ("auto_increment%", MySQLServerAdminTest.rows(["db", "table_name", "column_name", "data_type", "column_type", "next_value"], [
                ["shop", "orders", "id", "int", "int", "1073741824"],
                ["shop", "huge", "id", "bigint", "bigint unsigned", "18446744073709551615"],
                ["shop", "odd", "id", "decimal", "decimal(10,0)", "5"],
            ])),
        ])
        let unused = try await MySQLSchemaHealth.unusedIndexes(in: "shop", session: session)
        #expect(unused.map(\.index) == ["ix_note", "uq_ref"] && unused.map(\.isUnique) == [false, true])
        #expect(session.sentSQL[0].contains("u.object_schema = 'shop'"))
        let redundant = try await MySQLSchemaHealth.redundantIndexes(session: session)
        #expect(redundant.first?.dominantIndex == "ix_customer_date" && redundant.first?.dropStatement?.contains("DROP INDEX") == true)
        #expect(session.sentSQL[1].contains("table_schema NOT IN ('mysql', 'sys', 'performance_schema', 'information_schema')"))
        let keyless = try await MySQLSchemaHealth.tablesWithoutPrimaryKey(session: session)
        #expect(keyless == [MySQLTableWithoutPrimaryKey(database: "shop", table: "events", engine: "InnoDB", estimatedRows: 5000, hasUniqueNotNullKey: true)])
        let size = try #require(try await MySQLSchemaHealth.tableSizes(session: session).first)
        #expect(size.totalBytes == 20_971_520 && size.freeBytes == 7_340_032 && abs(size.freePercent - 25.9259) < 0.001 && size.autoIncrement == 100_001)
        #expect(size.updated == nil && size.created == Date(timeIntervalSince1970: 1_764_590_400))
        let usage = try await MySQLSchemaHealth.autoIncrementUsage(session: session)
        #expect(usage.map(\.table) == ["huge", "orders"], "Decimal columns have no integer range, and the fullest comes first.")
        #expect(usage[0].maximum == UInt64.max && usage[0].remaining == 1 && usage[0].usedPercent > 99.99)
        #expect(usage[1].maximum == 2_147_483_647 && abs(usage[1].usedPercent - 50) < 0.001)
    }

    @Test("Fresh sizes are read on a connection of its own with the statistics cache off, and a server without the sys schema is told plainly: catches day-old sizes and a raw “Unknown database”")
    func freshSizesAndMissingSys() async throws {
        let session = MySQLServerAdminTestSession { sql, _ in
            if sql.contains("sys.") { return MySQLServerAdminTest.refused("Unknown database 'sys'", number: 1049, sqlState: "42000") }
            if sql.hasPrefix("SET SESSION") { return MySQLServerAdminTest.ok }
            return MySQLServerAdminTest.rows(["db", "table_name"], [])
        }
        _ = try await MySQLSchemaHealth.tableSizes(in: "shop", fresh: true, session: session)
        #expect(session.calls.map(\.isDedicated) == [true, true] && session.sentSQL[0] == "SET SESSION information_schema_stats_expiry = 0")
        #expect(session.connections.last?.isClosed == true)
        await #expect(throws: DatabaseError.configuration(message: "The sys schema isn’t on this server, so PuggleDB can’t look for unused and redundant indexes.")) {
            _ = try await MySQLSchemaHealth.redundantIndexes(session: session)
        }
        let drop = MySQLSchemaHealth.dropIndex("ix_customer", table: "orders", database: "shop", server: MySQLServerAdminTest.mysql80)
        #expect(drop.statements == ["ALTER TABLE `shop`.`orders` DROP INDEX `ix_customer`"])
    }

    // MARK: Replication

    @Test("Replica status reads the REPLICA words from 8.0.22 and the old ones before, into the same channel: catches 8.4’s syntax error for SHOW SLAVE STATUS")
    func replicaStatus() async throws {
        let session = MySQLServerAdminTestSession(replies: [("SHOW REPLICA STATUS", MySQLServerAdminTest.rows(
            ["Replica_IO_State", "Source_Host", "Source_User", "Source_Port", "Source_Log_File", "Read_Source_Log_Pos", "Relay_Log_File", "Relay_Log_Pos",
             "Relay_Source_Log_File", "Replica_IO_Running", "Replica_SQL_Running", "Exec_Source_Log_Pos", "Seconds_Behind_Source", "Last_IO_Errno", "Last_IO_Error",
             "Last_SQL_Errno", "Last_SQL_Error", "SQL_Delay", "SQL_Remaining_Delay", "Replica_SQL_Running_State", "Retrieved_Gtid_Set", "Executed_Gtid_Set",
             "Auto_Position", "Channel_Name", "Last_IO_Error_Timestamp"],
            [["Waiting for source to send event", "source.example.com", "repl", "3306", "binlog.000012", "1544", "relay.000003", "1760", "binlog.000012", "Yes",
              "Yes", "1544", "0", "0", "", "0", "", "0", nil, "Replica has read all relay log", "uuid:1-10", "uuid:1-10", "1", "", ""]]))])
        let channel = try #require(try await MySQLReplication.replicaChannels(session: session).first)
        #expect(channel.isRunning && !channel.hasError && channel.sourceHost == "source.example.com" && channel.sourcePort == 3306)
        #expect(channel.secondsBehindSource == 0 && channel.readSourceLogPosition == 1544 && channel.usesAutoPosition && channel.channel == "")
        #expect(channel.lastReceiverError == nil && channel.values["Channel_Name"] == "" && channel.values["Source_User"] == "repl")

        let old = MySQLServerAdminTestSession(server: MySQLServerAdminTest.mysql8019, replies: [("SHOW SLAVE STATUS", MySQLServerAdminTest.rows(
            ["Master_Host", "Master_Port", "Slave_IO_Running", "Slave_SQL_Running", "Seconds_Behind_Master", "Last_IO_Errno", "Last_IO_Error", "Channel_Name"],
            [["old.example.com", "3306", "Connecting", "No", nil, "2003", "error connecting to master", "east"]]))])
        let stopped = try #require(try await MySQLReplication.replicaChannels(session: old).first)
        #expect(stopped.sourceHost == "old.example.com" && stopped.receiverRunning == "Connecting" && stopped.secondsBehindSource == nil)
        #expect(stopped.hasError && stopped.lastReceiverErrorNumber == 2003 && stopped.channel == "east" && !stopped.isRunning)
    }

    @Test("The binary log’s position comes from SHOW BINARY LOG STATUS from 8.2 and SHOW MASTER STATUS before, and isn’t asked when the log is off: catches 8.4 refusing the old words")
    func binaryLogStatus() async throws {
        func session(_ server: MySQLServerInfo, logBin: String) -> MySQLServerAdminTestSession {
            MySQLServerAdminTestSession(server: server, replies: [
                ("@@log_bin", MySQLServerAdminTest.rows(["log_bin", "binlog_format", "gtid_mode", "enforce_gtid", "expire_seconds", "server_id", "server_uuid"],
                                                  [[logBin, "ROW", "OFF", "OFF", "2592000", "1", "uuid"]])),
                ("STATUS", MySQLServerAdminTest.rows(["File", "Position", "Binlog_Do_DB", "Binlog_Ignore_DB", "Executed_Gtid_Set"], [["binlog.000003", "157", "", "", ""]])),
            ])
        }
        let new = session(MySQLServerAdminTest.mysql84, logBin: "1")
        let status = try await MySQLReplication.binaryLogStatus(session: new)
        #expect(status.isOn && status.currentFile == "binlog.000003" && status.currentPosition == 157 && status.expireSeconds == 2_592_000 && status.executedGTIDSet == nil)
        #expect(new.sentSQL.last == "SHOW BINARY LOG STATUS")
        let old = session(MySQLServerAdminTest.mysql80, logBin: "1")
        _ = try await MySQLReplication.binaryLogStatus(session: old)
        #expect(old.sentSQL.last == "SHOW MASTER STATUS")
        let off = session(MySQLServerAdminTest.mysql80, logBin: "0")
        #expect(try await MySQLReplication.binaryLogStatus(session: off).currentFile == nil && off.sentSQL.count == 1)
    }

    @Test("Binary logs list their files, an empty list when logging is off, and a sentence on an Aurora reader: catches error 1381 shown raw")
    func binaryLogs() async throws {
        let session = MySQLServerAdminTestSession(replies: [("SHOW BINARY LOGS", MySQLServerAdminTest.rows(["Log_name", "File_size", "Encrypted"],
                                                                                            [["binlog.000001", "180", "No"], ["binlog.000002", "4096", "Yes"]]))])
        #expect(try await MySQLReplication.binaryLogs(session: session) == [MySQLBinaryLogFile(name: "binlog.000001", sizeBytes: 180, isEncrypted: false),
                                                                           MySQLBinaryLogFile(name: "binlog.000002", sizeBytes: 4096, isEncrypted: true)])
        let off = MySQLServerAdminTestSession(replies: [("SHOW BINARY LOGS", MySQLServerAdminTest.refused("You are not using binary logging", number: 1381))])
        #expect(try await MySQLReplication.binaryLogs(session: off).isEmpty)
        let reader = MySQLServerAdminTestSession(server: MySQLServerAdminTest.aurora3Reader, replies: [])
        await #expect(throws: DatabaseError.configuration(message: MySQLReplication.binaryLogsUnavailableReason(server: MySQLServerAdminTest.aurora3Reader) ?? "")) {
            _ = try await MySQLReplication.binaryLogs(session: reader)
        }
        #expect(reader.sentSQL.isEmpty)
    }

    @Test("Aurora’s binary log retention is set with mysql.rds_set_configuration within 1 to 2,160 hours, and only on Aurora’s writer: catches a retention Aurora refuses")
    func retention() async {
        #expect(MySQLReplication.setBinlogRetention(hours: 48, server: MySQLServerAdminTest.aurora3).statements
            == ["CALL mysql.rds_set_configuration('binlog retention hours', 48)"])
        let reset = MySQLReplication.setBinlogRetention(hours: nil, server: MySQLServerAdminTest.aurora84)
        #expect(reset.statements == ["CALL mysql.rds_set_configuration('binlog retention hours', NULL)"] && reset.refusal == nil)
        #expect(MySQLReplication.setBinlogRetention(hours: 3000, server: MySQLServerAdminTest.aurora3).refusal == "Amazon Aurora keeps binary logs for 1 to 2,160 hours (90 days).")
        #expect(MySQLReplication.setBinlogRetention(hours: 24, server: MySQLServerAdminTest.mysql80).refusal?.contains("binlog_expire_logs_seconds") == true)
        #expect(MySQLReplication.setBinlogRetention(hours: 24, server: MySQLServerAdminTest.aurora3Reader).refusal != nil)
        let plain = MySQLServerAdminTestSession(replies: [])
        await #expect(throws: DatabaseError.self) { _ = try await MySQLReplication.auroraConfiguration(session: plain) }
        let missing = MySQLServerAdminTestSession(server: MySQLServerAdminTest.aurora3, replies: [("rds_show_configuration",
                                                                                      MySQLServerAdminTest.refused("PROCEDURE mysql.rds_show_configuration does not exist", number: 1305, sqlState: "42000"))])
        await #expect(throws: DatabaseError.configuration(message: "This server doesn’t have mysql.rds_show_configuration, so Amazon Aurora’s binary log retention can’t be read.")) {
            _ = try await MySQLReplication.auroraConfiguration(session: missing)
        }
    }
}
