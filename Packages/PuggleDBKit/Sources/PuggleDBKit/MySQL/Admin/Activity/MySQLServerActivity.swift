import Foundation

/// Server Status: the server’s counters as charts and its connections as a list. Each call reads once, on the session’s
/// pooled connections; the window calls them on its own timer and works out rates from two readings. Everything works
/// on MySQL 8.0 and 8.4 and on Amazon Aurora MySQL 3 and 8.4, where Aurora’s own counters (`AuroraDb_commits`,
/// `Aurora_external_connection_count`…) come with the rest.
///
/// Seeing other accounts’ connections needs PROCESS (without it, the list has only the account’s own). Stopping them
/// takes `KILL` on MySQL and `CALL mysql.rds_kill(…)` on Amazon Aurora, which restricts KILL.
public enum MySQLServerActivity {
    typealias Admin = MySQLServerAdmin

    // MARK: Status

    /// One reading of every status counter, with `max_connections` and the buffer pool’s size.
    public static func sample(session: any MySQLSession) async throws -> MySQLStatusSample {
        let rows = try await Admin.rows("SHOW GLOBAL STATUS", session: session)
        let time = Date()
        var values: [String: String] = [:]
        for row in rows {
            values[row.string("Variable_name")] = row.string("Value")
        }
        let settings = try await Admin.rows("SELECT @@max_connections AS max_connections, @@innodb_buffer_pool_size AS buffer_pool", session: session).first
        return MySQLStatusSample(time: time, values: values, maxConnections: settings?.int("max_connections"), bufferPoolBytes: settings?.int64("buffer_pool"))
    }

    /// The charts’ values between two readings; nil when the server restarted in between (`Uptime` went back), a
    /// counter went backwards (FLUSH STATUS cleared it), or no time passed, so a chart draws a gap rather than a spike.
    public static func rates(from earlier: MySQLStatusSample, to later: MySQLStatusSample) -> MySQLStatusRates? {
        let interval = later.time.timeIntervalSince(earlier.time)
        guard interval > 0 else { return nil }
        if let before = earlier.uptime, let after = later.uptime, after < before { return nil }
        var wentBack = false
        func rate(_ names: String...) -> Double {
            var total = 0.0
            for name in names {
                guard let before = earlier.number(name), let after = later.number(name) else { continue }
                if after < before {
                    wentBack = true
                    continue
                }
                total += after - before
            }
            return total / interval
        }
        var rates = MySQLStatusRates(interval: interval)
        rates.connectionsPerSecond = rate("Connections")
        rates.abortedConnectsPerSecond = rate("Aborted_connects")
        rates.abortedClientsPerSecond = rate("Aborted_clients")
        rates.queriesPerSecond = rate("Questions")
        rates.slowQueriesPerSecond = rate("Slow_queries")
        rates.selectsPerSecond = rate("Com_select")
        rates.insertsPerSecond = rate("Com_insert", "Com_insert_select", "Com_replace", "Com_replace_select")
        rates.updatesPerSecond = rate("Com_update", "Com_update_multi")
        rates.deletesPerSecond = rate("Com_delete", "Com_delete_multi")
        rates.commitsPerSecond = rate("Com_commit")
        rates.rollbacksPerSecond = rate("Com_rollback")
        rates.rowsReadPerSecond = rate("Innodb_rows_read")
        rates.rowsInsertedPerSecond = rate("Innodb_rows_inserted")
        rates.rowsUpdatedPerSecond = rate("Innodb_rows_updated")
        rates.rowsDeletedPerSecond = rate("Innodb_rows_deleted")
        rates.temporaryTablesPerSecond = rate("Created_tmp_tables")
        rates.temporaryDiskTablesPerSecond = rate("Created_tmp_disk_tables")
        rates.bytesReceivedPerSecond = rate("Bytes_received")
        rates.bytesSentPerSecond = rate("Bytes_sent")
        rates.rowLockWaitsPerSecond = rate("Innodb_row_lock_waits")
        let requests = rate("Innodb_buffer_pool_read_requests") * interval
        let reads = rate("Innodb_buffer_pool_reads") * interval
        rates.bufferPoolHitRate = requests > 0 ? min(max(100 * (1 - reads / requests), 0), 100) : nil
        if earlier.number("AuroraDb_commits") != nil, later.number("AuroraDb_commits") != nil {
            rates.auroraCommitsPerSecond = rate("AuroraDb_commits")
        }
        guard !wentBack else { return nil }
        rates.threadsConnected = later.threadsConnected ?? 0
        rates.threadsRunning = later.threadsRunning ?? 0
        if let maxConnections = later.maxConnections, maxConnections > 0, let connected = later.threadsConnected {
            rates.connectionsUsedPercent = 100 * Double(connected) / Double(maxConnections)
        }
        return rates
    }

    /// Any counter’s rate per second between two readings (`Handler_read_rnd_next`, `Aurora_fwd_writer_dml_stmt_count`…);
    /// nil when either reading lacks it, it went backwards, or no time passed.
    public static func rate(of name: String, from earlier: MySQLStatusSample, to later: MySQLStatusSample) -> Double? {
        let interval = later.time.timeIntervalSince(earlier.time)
        guard interval > 0, let before = earlier.number(name), let after = later.number(name), after >= before else { return nil }
        return (after - before) / interval
    }

    // MARK: Processes

    /// Every connection and server thread, in ID order, with its thread, connection type, program and InnoDB
    /// transaction. From MySQL 8.0.22 (with the Performance Schema on) the list comes from
    /// `performance_schema.processlist`, which doesn’t hold a lock while it’s read; before that, from
    /// `information_schema.PROCESSLIST`, without threads and programs.
    public static func processes(session: any MySQLSession) async throws -> [MySQLProcess] {
        let rows = try await Admin.rows(processesQuery(server: session.server), session: session)
        return rows.map(process(from:))
    }

    /// How much of each running statement the process list reads: enough to recognize it, without fetching a
    /// multi-megabyte INSERT on every refresh.
    public static let statementLength = 10_000

    /// The process list with everything `MySQLProcess` holds that the server has.
    static func processesQuery(server: MySQLServerInfo) -> String {
        if server.isAtLeast(8, 0, 22), server.performanceSchema {
            return """
                SELECT p.ID AS id, p.USER AS user, p.HOST AS host, p.DB AS db, p.COMMAND AS command, p.TIME AS seconds, p.STATE AS state, LEFT(p.INFO, \(statementLength)) AS info,
                t.THREAD_ID AS thread_id, t.CONNECTION_TYPE AS connection_type,
                (SELECT a.ATTR_VALUE FROM performance_schema.session_connect_attrs a WHERE a.PROCESSLIST_ID = p.ID AND a.ATTR_NAME = 'program_name' LIMIT 1) AS program,
                x.trx_state AS trx_state, UNIX_TIMESTAMP(x.trx_started) AS trx_started, x.trx_rows_locked AS rows_locked, x.trx_rows_modified AS rows_modified,
                p.ID = CONNECTION_ID() AS is_own
                FROM performance_schema.processlist p
                LEFT JOIN performance_schema.threads t ON t.PROCESSLIST_ID = p.ID
                LEFT JOIN information_schema.INNODB_TRX x ON x.trx_mysql_thread_id = p.ID
                ORDER BY p.ID
                """
        }
        return """
            SELECT p.ID AS id, p.USER AS user, p.HOST AS host, p.DB AS db, p.COMMAND AS command, p.TIME AS seconds, p.STATE AS state, LEFT(p.INFO, \(statementLength)) AS info,
            NULL AS thread_id, NULL AS connection_type, NULL AS program,
            x.trx_state AS trx_state, UNIX_TIMESTAMP(x.trx_started) AS trx_started, x.trx_rows_locked AS rows_locked, x.trx_rows_modified AS rows_modified,
            p.ID = CONNECTION_ID() AS is_own
            FROM information_schema.PROCESSLIST p
            LEFT JOIN information_schema.INNODB_TRX x ON x.trx_mysql_thread_id = p.ID
            ORDER BY p.ID
            """
    }

    /// A process from a row of `processesQuery`.
    static func process(from row: Admin.Row) -> MySQLProcess {
        MySQLProcess(id: row.uint64("id") ?? 0, user: row.string("user"), host: row.string("host"), database: row.text("db"), command: row.string("command"),
                     seconds: row.int("seconds") ?? 0, state: row.trimmed("state"), statement: row.text("info"), threadID: row.uint64("thread_id"),
                     connectionType: row.text("connection_type"), program: row.text("program"), transactionState: row.text("trx_state"),
                     transactionStarted: row.date("trx_started"), rowsLocked: row.int("rows_locked"), rowsModified: row.int("rows_modified"),
                     isOwnConnection: row.flag("is_own"))
    }

    /// One connection’s details: the attributes it connected with, its current statement, its last ten statements
    /// (newest first), its InnoDB transaction and its locks. The statements and locks need the Performance Schema; the
    /// rest is read whatever the server has.
    public static func details(of processID: UInt64, session: any MySQLSession) async throws -> MySQLProcessDetails {
        var details = MySQLProcessDetails(processID: processID)
        let transactions = try await Admin.rows(MySQLInnoDB.transactionsQuery(where: "trx_mysql_thread_id = \(processID)"), session: session,
                                                refusal: Admin.refusal("Reading the connection’s transaction", needs: "the PROCESS privilege"))
        details.transaction = transactions.first.map(MySQLInnoDB.transaction(from:))
        guard session.server.performanceSchema else { return details }
        let refusal = Admin.refusal("Reading the connection’s statements", needs: "SELECT on performance_schema")
        let thread = try await Admin.rows("SELECT THREAD_ID FROM performance_schema.threads WHERE PROCESSLIST_ID = \(processID)", session: session,
                                          refusal: refusal).first?.uint64("THREAD_ID")
        details.threadID = thread
        let attributes = try await Admin.rows("SELECT ATTR_NAME, ATTR_VALUE FROM performance_schema.session_connect_attrs WHERE PROCESSLIST_ID = \(processID) ORDER BY ORDINAL_POSITION",
                                              session: session, refusal: refusal)
        for row in attributes { details.connectAttributes[row.string("ATTR_NAME")] = row.string("ATTR_VALUE") }
        guard let thread else { return details }
        details.currentStatement = try await Admin.rows(statementEventsQuery(table: "events_statements_current", thread: thread, limit: 1), session: session,
                                                        refusal: refusal).first.map(statementEvent(from:))
        details.recentStatements = try await Admin.rows(statementEventsQuery(table: "events_statements_history", thread: thread, limit: 10), session: session,
                                                        refusal: refusal).map(statementEvent(from:))
        let locks = """
            SELECT l.ENGINE_LOCK_ID AS lock_id, l.ENGINE_TRANSACTION_ID AS trx_id, \(processID) AS process_id, l.THREAD_ID AS thread_id,
            l.OBJECT_SCHEMA AS db, l.OBJECT_NAME AS table_name, l.PARTITION_NAME AS partition_name, l.INDEX_NAME AS index_name,
            l.LOCK_TYPE AS lock_type, l.LOCK_MODE AS lock_mode, l.LOCK_STATUS AS lock_status, l.LOCK_DATA AS lock_data
            FROM performance_schema.data_locks l WHERE l.THREAD_ID = \(thread) ORDER BY l.LOCK_STATUS = 'GRANTED', l.OBJECT_NAME LIMIT 1000
            """
        details.locks = try await Admin.rows(locks, session: session, refusal: refusal).map(MySQLInnoDB.lock(from:))
        return details
    }

    /// A thread’s statement events from one Performance Schema table, newest first.
    static func statementEventsQuery(table: String, thread: UInt64, limit: Int) -> String {
        """
        SELECT SQL_TEXT AS sql_text, CURRENT_SCHEMA AS db, TIMER_WAIT / 1000000000000 AS seconds, LOCK_TIME / 1000000000000 AS lock_seconds,
        ROWS_EXAMINED AS rows_examined, ROWS_SENT AS rows_sent, ROWS_AFFECTED AS rows_affected, NO_INDEX_USED AS no_index, NO_GOOD_INDEX_USED AS no_good_index,
        CREATED_TMP_DISK_TABLES AS tmp_disk_tables, ERRORS AS errors, WARNINGS AS warnings, END_EVENT_ID IS NULL AS running
        FROM performance_schema.\(table) WHERE THREAD_ID = \(thread) ORDER BY EVENT_ID DESC LIMIT \(limit)
        """
    }

    /// A statement event from a row of `statementEventsQuery`.
    static func statementEvent(from row: Admin.Row) -> MySQLStatementEvent {
        MySQLStatementEvent(sql: row.text("sql_text"), database: row.text("db"), duration: row.double("seconds"), lockTime: row.double("lock_seconds"),
                            rowsExamined: row.int64("rows_examined"), rowsSent: row.int64("rows_sent"), rowsAffected: row.int64("rows_affected"),
                            usedNoIndex: row.flag("no_index"), usedNoGoodIndex: row.flag("no_good_index"), temporaryDiskTables: row.int64("tmp_disk_tables"),
                            errors: row.int64("errors"), warnings: row.int64("warnings"), isRunning: row.flag("running"))
    }

    // MARK: Stopping

    /// Why a connection can’t be stopped from here (it’s the one that read the list, or one of the server’s own
    /// threads), or nil when it can.
    public static func killRefusal(for process: MySQLProcess) -> String? {
        if process.isOwnConnection { return "Connection \(process.id) is PuggleDB’s own, which reads this list." }
        if process.isSystem { return "Connection \(process.id) is one of the server’s own threads, which can’t be stopped." }
        return nil
    }

    /// Ends a connection, as a change to show before it runs: `KILL <id>` on MySQL, `CALL mysql.rds_kill(<id>)` on
    /// Amazon Aurora. Its open transaction is rolled back, which can take as long as the work it undoes.
    public static func kill(_ processID: UInt64, server: MySQLServerInfo) -> MySQLServerAdminChange {
        let statement = server.isAurora ? "CALL mysql.rds_kill(\(processID))" : "KILL \(processID)"
        var notes = ["Connection \(processID) closes, and any transaction it has open is rolled back, which can take as long as the work it undoes."]
        if server.isAurora { notes.append("Amazon Aurora ends connections with mysql.rds_kill, since it restricts KILL.") }
        return MySQLServerAdminChange(statements: [statement], notes: notes, privilegeAdvice: killAdvice(server))
    }

    /// Stops a connection’s statement but keeps the connection: `KILL QUERY <id>` on MySQL, `CALL
    /// mysql.rds_kill_query(<id>)` on Amazon Aurora.
    public static func killQuery(_ processID: UInt64, server: MySQLServerInfo) -> MySQLServerAdminChange {
        let statement = server.isAurora ? "CALL mysql.rds_kill_query(\(processID))" : "KILL QUERY \(processID)"
        var notes = ["Connection \(processID)’s statement stops, and what it changed is rolled back; the connection stays open."]
        if server.isAurora { notes.append("Amazon Aurora stops statements with mysql.rds_kill_query, since it restricts KILL.") }
        return MySQLServerAdminChange(statements: [statement], notes: notes, privilegeAdvice: killAdvice(server))
    }

    /// Ends a connection (`kill`), after `killRefusal` and the read-only check. A connection that has already gone, or
    /// one of another account’s that this account may not stop, is said in a sentence.
    public static func stop(_ process: MySQLProcess, session: any MySQLSession) async throws {
        try Admin.require(killRefusal(for: process))
        try await run(kill(process.id, server: session.server), processID: process.id, session: session)
    }

    /// Stops a connection’s statement (`killQuery`), after `killRefusal` and the read-only check.
    public static func stopQuery(_ process: MySQLProcess, session: any MySQLSession) async throws {
        try Admin.require(killRefusal(for: process))
        try await run(killQuery(process.id, server: session.server), processID: process.id, session: session)
    }

    /// Applies a kill, turning “unknown thread” (1094) and “not owner” (1095) into sentences.
    private static func run(_ change: MySQLServerAdminChange, processID: UInt64, session: any MySQLSession) async throws {
        do {
            try await change.apply(session: session)
        } catch let error as MySQLServerAdminChangeError {
            switch error.serverMessage.number {
            case 1094?: throw DatabaseError.configuration(message: "Connection \(processID) has already ended.")
            case 1095?: throw DatabaseError.configuration(message: change.privilegeAdvice ?? error.serverMessage.message)
            default: throw error
            }
        }
    }

    /// The sentence for a kill the server refuses.
    static func killAdvice(_ server: MySQLServerInfo) -> String {
        server.isAurora
            ? "Stopping another account’s connection on Amazon Aurora needs CONNECTION_ADMIN, which Aurora’s master user has but this account doesn’t."
            : "Stopping another account’s connection needs CONNECTION_ADMIN (or SUPER), which this account doesn’t have."
    }
}
