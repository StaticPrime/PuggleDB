import Foundation

/// Server Status: the server’s counters as charts and its connections as a list. Each call reads once, on the session’s
/// pooled connections; the window calls them on its own timer and works out rates from two readings. Everything works
/// on MySQL 8.0 and 8.4 and on Amazon Aurora MySQL 3 and 8.4, where Aurora’s own counters (`AuroraDb_commits`,
/// `Aurora_external_connection_count`…) come with the rest.
///
/// Seeing other accounts’ connections needs PROCESS (without it, the list has only the account’s own). Stopping them
/// takes `KILL` on MySQL and `CALL mysql.rds_kill(…)` on Amazon Aurora and Amazon RDS for MySQL, which restrict KILL, on
/// the server that listed them.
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
    /// `information_schema.PROCESSLIST`, without threads and programs. An account that can’t read all of it gets what it
    /// can (`processList` says what’s missing).
    public static func processes(session: any MySQLSession) async throws -> [MySQLProcess] {
        try await processList(session: session).processes
    }

    /// The connections as `processes` reads them, and when the account couldn’t read everything, a sentence saying
    /// what’s missing and which privilege shows it. An ordinary account sees only its own connections, without InnoDB’s
    /// transactions (PROCESS) or their threads and programs (SELECT on performance_schema): it gets those rows rather
    /// than an error. Every connection the session has open is marked as PuggleDB’s own, whichever of them reads the list.
    public static func processList(session: any MySQLSession) async throws -> (processes: [MySQLProcess], limitation: String?) {
        try await processList(session: session) { sql in try await Admin.rows(sql, session: session) }
    }

    /// `processList`, each query read by `rows`: on a connection of one server, to have that server’s list.
    static func processList(session: any MySQLSession, rows: (String) async throws -> [Admin.Row]) async throws
        -> (processes: [MySQLProcess], limitation: String?) {
        let server = session.server
        let ownOnly = "This account sees only its own connections, without their transactions, threads or programs: PROCESS shows every connection and its "
            + "transaction, and SELECT on performance_schema their threads and programs."
        let attempts: [(sql: String, limitation: String?)] = [
            (processesQuery(server: server), nil),
            (processesQuery(server: server, details: false), "Reading the connections’ threads and programs needs SELECT on performance_schema, which this account doesn’t have."),
            (processesQuery(server: server, transactions: false), "This account sees only its own connections, without their transactions: PROCESS shows every connection and its transaction."),
            (processesQuery(server: server, details: false, transactions: false), ownOnly),
            (processesQuery(server: server, details: false, transactions: false, performanceSchema: false), ownOnly),
        ]
        for (index, attempt) in attempts.enumerated() {
            do {
                let processes = try await rows(attempt.sql).map(process(from:))
                return (markingOwn(processes, ids: await session.openConnectionIDs), attempt.limitation)
            } catch let error as any RelationalServerError where index < attempts.count - 1
                        && error.serverMessage.number.map(Admin.privilegeErrors.contains) == true {
                continue
            }
        }
        return ([], nil)
    }

    /// The processes with each connection the session has open (`ids`) marked as PuggleDB’s own, besides the one that read
    /// the list. A proxy in between numbers connections its own way, so when the one that read the list isn’t among
    /// `ids`, they aren’t the server’s, and it alone is marked.
    static func markingOwn(_ processes: [MySQLProcess], ids: Set<UInt32>) -> [MySQLProcess] {
        func isOwn(_ process: MySQLProcess) -> Bool { UInt32(exactly: process.id).map(ids.contains) ?? false }
        guard let reader = processes.first(where: \.isOwnConnection), isOwn(reader) else { return processes }
        return processes.map { process in
            var process = process
            process.isOwnConnection = process.isOwnConnection || isOwn(process)
            return process
        }
    }

    /// How much of each running statement the process list reads: enough to recognize it, without fetching a
    /// multi-megabyte INSERT on every refresh.
    public static let statementLength = 10_000

    /// The process list with everything `MySQLProcess` holds that the server has: with `details`, each connection’s
    /// thread, connection type and program (the Performance Schema’s `threads` and `session_connect_attrs`, which an
    /// ordinary account can’t read); with `transactions`, its InnoDB transaction (`INNODB_TRX`, which needs PROCESS).
    /// Without `performanceSchema` it reads `information_schema.PROCESSLIST`, which every account may read. Each row says
    /// which server read it (`identityColumns`) and when that server started (`serverStartedColumn`), which every account
    /// may read too.
    static func processesQuery(server: MySQLServerInfo, details: Bool = true, transactions: Bool = true, performanceSchema: Bool = true) -> String {
        if server.isMariaDB { return MariaDBActivity.processesQuery(server: server, details: details && performanceSchema, transactions: transactions) }
        let performanceSchema = performanceSchema && server.isAtLeast(8, 0, 22) && server.performanceSchema
        let threads = performanceSchema && details
        let program = threads
            ? "(SELECT a.ATTR_VALUE FROM performance_schema.session_connect_attrs a WHERE a.PROCESSLIST_ID = p.ID AND a.ATTR_NAME = 'program_name' LIMIT 1)"
            : "NULL"
        let transaction = transactions
            ? "x.trx_state AS trx_state, UNIX_TIMESTAMP(x.trx_started) AS trx_started, x.trx_rows_locked AS rows_locked, x.trx_rows_modified AS rows_modified"
            : "NULL AS trx_state, NULL AS trx_started, NULL AS rows_locked, NULL AS rows_modified"
        return """
            SELECT p.ID AS id, p.USER AS user, p.HOST AS host, p.DB AS db, p.COMMAND AS command, p.TIME AS seconds, p.STATE AS state, LEFT(p.INFO, \(statementLength)) AS info,
            \(threads ? "t.THREAD_ID AS thread_id, t.CONNECTION_TYPE AS connection_type" : "NULL AS thread_id, NULL AS connection_type"), \(program) AS program,
            \(transaction),
            p.ID = CONNECTION_ID() AS is_own, \(serverStartedColumn), \(identityColumns(server: server))
            FROM \(performanceSchema ? "performance_schema.processlist" : "information_schema.PROCESSLIST") p
            \(threads ? "LEFT JOIN performance_schema.threads t ON t.PROCESSLIST_ID = p.ID\n" : "")\
            \(transactions ? "LEFT JOIN information_schema.INNODB_TRX x ON x.trx_mysql_thread_id = p.ID\n" : "")\
            ORDER BY p.ID
            """
    }

    /// A process from a row of `processesQuery`.
    static func process(from row: Admin.Row) -> MySQLProcess {
        MySQLProcess(id: row.uint64("id") ?? 0, user: row.string("user"), host: row.string("host"), database: row.text("db"), command: row.string("command"),
                     seconds: row.int("seconds") ?? 0, state: row.trimmed("state"), statement: row.text("info"), threadID: row.uint64("thread_id"),
                     connectionType: row.text("connection_type"), program: row.text("program"), transactionState: row.text("trx_state"),
                     transactionStarted: row.date("trx_started"), rowsLocked: row.int("rows_locked"), rowsModified: row.int("rows_modified"),
                     isOwnConnection: row.flag("is_own"), server: listingServer(of: row), serverStarted: row.date("server_started"),
                     mariaDB: MariaDBActivity.facts(from: row))
    }

    /// The column saying when the server that read a row started, by its own clock, in seconds since 1970: its `Uptime`
    /// taken from the time the statement began. `performance_schema.global_status` is open to every account, and stays
    /// open with the Performance Schema off.
    static let serverStartedColumn = "CAST(UNIX_TIMESTAMP() AS SIGNED) - CAST((SELECT VARIABLE_VALUE FROM performance_schema.global_status "
        + "WHERE VARIABLE_NAME = 'Uptime') AS SIGNED) AS server_started"

    /// How far apart two readings of when a server started may be and still be the same start: the time and `Uptime` are
    /// whole seconds.
    static let serverStartTolerance: TimeInterval = 2

    /// Why `now`, the connection a list has under the number `before` had in an earlier one, is another connection, in a
    /// sentence; nil when it can be the same one. MySQL doesn’t say when a connection began, but none is older than its
    /// server, and a restarted server keeps its `@@server_uuid` but numbers its connections from the start again: a number
    /// names the same connection only on the same server, started at the same time (`serverStarted`, when both lists
    /// have it), for the same user and host. A reconnect to the same running server keeps all of them.
    public static func otherConnection(_ now: MySQLProcess, than before: MySQLProcess) -> String? {
        if let listed = before.server, let listing = now.server, listing != listed {
            return "Connection \(now.id) is listed by another of the servers the address leads to now, which numbers its connections its own way."
        }
        if let started = before.serverStarted, let starts = now.serverStarted, abs(starts.timeIntervalSince(started)) > serverStartTolerance {
            return "The server started again since connection \(now.id) was listed, and numbers its connections from the start, so connection \(now.id) is "
                + "another one now."
        }
        guard now.user == before.user, now.host == before.host else {
            func who(_ process: MySQLProcess) -> String { process.host.isEmpty ? process.user : process.user + "@" + process.host }
            return "Connection \(now.id) now belongs to \(who(now)) rather than \(who(before)), so it’s another connection with the same number."
        }
        return nil
    }

    /// The columns that end a row saying which server read it: its UUID, and on Aurora its instance too, since a name may
    /// lead to several servers, each numbering its connections its own way. Every account may read them.
    static func identityColumns(server: MySQLServerInfo) -> String {
        MySQLConnectionFactory.identityColumns(aurora: server.isAurora, mariaDB: server.isMariaDB)
    }

    /// The server that read a row ending with `identityColumns`, as text to compare; nil without them.
    static func listingServer(of row: Admin.Row) -> String? {
        row.text("server_uuid").map { [$0, row.text("aurora_server_id")].compactMap { $0 }.joined(separator: " ") }
    }

    /// The statement a connection says which server it reached with, as `identityColumns` has a row say it, and the number
    /// that server knows the connection by (`connection_id`): the one a statement’s stop checks with too.
    static func identityQuery(server: MySQLServerInfo) -> String {
        MySQLConnectionFactory.identityQuery(aurora: server.isAurora, mariaDB: server.isMariaDB)
    }

    /// One connection’s details: the attributes it connected with, its current statement, its last ten statements
    /// (newest first), its InnoDB transaction and its locks. The statements and locks need the Performance Schema; the
    /// rest is read whatever the server has. What the account may not read is left out, and `limitations` says so, with
    /// the privilege that shows it. They’re read by number on whichever server answers; given the connection as listed (a
    /// `MySQLProcess`), they’re read on the server that listed it.
    public static func details(of processID: UInt64, session: any MySQLSession) async throws -> MySQLProcessDetails {
        try await details(of: processID, server: session.server) { sql in try await Admin.rows(sql, session: session) }
    }

    /// A listed connection’s details, as its number’s are read, but on the server that listed it (`process.server`), as its
    /// kills are (`onListingServer`): a name may lead to several servers, each numbering its connections its own way, and
    /// the session’s connections may reach different ones. They’re read in a read-only transaction that began with the
    /// check of which server the connection reached, and every row says which server read it too, so a proxy that sends
    /// statements to different servers can’t slip another server’s connection in. When none of the connections reaches
    /// that server again, or a row comes from another, a sentence says so rather than show another server’s connection by
    /// that number. Without the server, as its number’s are read.
    public static func details(of process: MySQLProcess, session: any MySQLSession) async throws -> MySQLProcessDetails {
        guard let listing = process.server else { return try await details(of: process.id, session: session) }
        let id = process.id, server = session.server
        let read = try await onListingServer(listing, session: session, readOnly: true) { connection, _ in
            try await details(of: id, server: server, listing: listing) { sql in Admin.Rows(try await connection.query(sql)).all }
        }
        guard let read else {
            throw DatabaseError.configuration(message: "Connection \(id) is on another of the servers the address leads to, and PuggleDB didn’t reach that one "
                + "again to read its details (each server numbers its connections its own way). Refresh the list and try again.")
        }
        return read
    }

    /// A connection’s details by its number on a server like `server`, each query read by `rows`: on a connection of one
    /// server, to have that server’s connection. With `listing`, every row ends with `identityColumns` and must say that
    /// server read it, else a sentence says the details came from another.
    static func details(of processID: UInt64, server: MySQLServerInfo, listing: String? = nil, rows: @escaping (String) async throws -> [Admin.Row])
        async throws -> MySQLProcessDetails {
        var details = MySQLProcessDetails(processID: processID)
        let identity = listing == nil ? nil : identityColumns(server: server)
        let ending = identity.map { ", " + $0 } ?? ""
        /// The rows of `sql`, or nil (with the sentence noted once) when the account may not read them.
        func readable(_ sql: String, missing: String) async throws -> [Admin.Row]? {
            let read: [Admin.Row]
            do {
                read = try await rows(sql)
            } catch let error as any RelationalServerError where error.serverMessage.number.map(Admin.privilegeErrors.contains) == true {
                if !details.limitations.contains(missing) { details.limitations.append(missing) }
                return nil
            }
            if let listing, read.contains(where: { listingServer(of: $0) != listing }) {
                throw DatabaseError.configuration(message: "Some of connection \(processID)’s details came from another of the servers the address leads to, "
                    + "where that number may be another connection (each server numbers its connections its own way), so none are shown. Refresh the list "
                    + "and try again.")
            }
            return read
        }
        let transactions = try await readable(MySQLInnoDB.transactionsQuery(where: "trx_mysql_thread_id = \(processID)", adding: identity),
                                              missing: "Reading the connection’s transaction needs the PROCESS privilege, which this account doesn’t have.")
        details.transaction = transactions?.first.map(MySQLInnoDB.transaction(from:))
        if server.isMariaDB {
            details.locks = try await readable(MariaDBActivity.locksQuery(processID: processID, adding: identity),
                                               missing: "Reading the connection’s locks needs the PROCESS privilege, which this account doesn’t have.")?
                .map(MariaDBInnoDB.lock(from:)) ?? []
        }
        guard server.performanceSchema else { return details }
        let missing = "Reading the connection’s thread, attributes, statements and locks needs SELECT on performance_schema, which this account doesn’t have."
        let thread = try await readable("SELECT THREAD_ID\(ending) FROM performance_schema.threads WHERE PROCESSLIST_ID = \(processID)", missing: missing)?
            .first?.uint64("THREAD_ID")
        details.threadID = thread
        let attributes = try await readable("SELECT ATTR_NAME, ATTR_VALUE\(ending) FROM performance_schema.session_connect_attrs WHERE PROCESSLIST_ID = \(processID) "
                                                + "ORDER BY ORDINAL_POSITION", missing: missing)
        for row in attributes ?? [] { details.connectAttributes[row.string("ATTR_NAME")] = row.string("ATTR_VALUE") }
        guard let thread else { return details }
        details.currentStatement = try await readable(statementEventsQuery(table: "events_statements_current", thread: thread, limit: 1, adding: identity),
                                                      missing: missing)?.first.map(statementEvent(from:))
        details.recentStatements = try await readable(statementEventsQuery(table: "events_statements_history", thread: thread, limit: 10, adding: identity),
                                                      missing: missing)?.map(statementEvent(from:)) ?? []
        if server.isMariaDB { return details }
        let locks = """
            SELECT l.ENGINE_LOCK_ID AS lock_id, l.ENGINE_TRANSACTION_ID AS trx_id, \(processID) AS process_id, l.THREAD_ID AS thread_id,
            l.OBJECT_SCHEMA AS db, l.OBJECT_NAME AS table_name, l.PARTITION_NAME AS partition_name, l.INDEX_NAME AS index_name,
            l.LOCK_TYPE AS lock_type, l.LOCK_MODE AS lock_mode, l.LOCK_STATUS AS lock_status, l.LOCK_DATA AS lock_data\(ending)
            FROM performance_schema.data_locks l WHERE l.THREAD_ID = \(thread) ORDER BY l.LOCK_STATUS = 'GRANTED', l.OBJECT_NAME LIMIT 1000
            """
        details.locks = try await readable(locks, missing: missing)?.map(MySQLInnoDB.lock(from:)) ?? []
        return details
    }

    /// A thread’s statement events from one Performance Schema table, newest first, each row ending with `columns` when
    /// given.
    static func statementEventsQuery(table: String, thread: UInt64, limit: Int, adding columns: String? = nil) -> String {
        """
        SELECT SQL_TEXT AS sql_text, CURRENT_SCHEMA AS db, TIMER_WAIT / 1000000000000 AS seconds, LOCK_TIME / 1000000000000 AS lock_seconds,
        ROWS_EXAMINED AS rows_examined, ROWS_SENT AS rows_sent, ROWS_AFFECTED AS rows_affected, NO_INDEX_USED AS no_index, NO_GOOD_INDEX_USED AS no_good_index,
        CREATED_TMP_DISK_TABLES AS tmp_disk_tables, ERRORS AS errors, WARNINGS AS warnings, END_EVENT_ID IS NULL AS running\(columns.map { ", " + $0 } ?? "")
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

    /// Why a connection can’t be stopped from here (it’s one of the session’s own, or one of the server’s own threads), or
    /// nil when it can.
    public static func killRefusal(for process: MySQLProcess) -> String? {
        if process.isOwnConnection {
            return "Connection \(process.id) is one of PuggleDB’s own, which this window’s tabs and consoles use. Stop what a console runs in the console itself."
        }
        if process.isSystem { return "Connection \(process.id) is one of the server’s own threads, which can’t be stopped." }
        return nil
    }

    /// Why a connection’s statement can’t be stopped from here (as `killRefusal` says, or it isn’t running one), or nil
    /// when it can.
    public static func killQueryRefusal(for process: MySQLProcess) -> String? {
        killRefusal(for: process) ?? (process.isSleeping ? "Connection \(process.id) isn’t running a statement." : nil)
    }

    /// Why a connection can’t be stopped from here on this server: as `killRefusal(for:)` says, or the server can’t
    /// (`procedureRefusal`); nil when it can. Without the server, as `killRefusal(for:)`.
    public static func killRefusal(for process: MySQLProcess, server: MySQLServerInfo?) -> String? {
        killRefusal(for: process) ?? server.flatMap { procedureRefusal(for: process, query: false, server: $0) }
    }

    /// Why a connection’s statement can’t be stopped from here on this server: as `killQueryRefusal(for:)` says, or the
    /// server can’t (`procedureRefusal`); nil when it can.
    public static func killQueryRefusal(for process: MySQLProcess, server: MySQLServerInfo?) -> String? {
        killQueryRefusal(for: process) ?? server.flatMap { procedureRefusal(for: process, query: true, server: $0) }
    }

    /// Why Amazon RDS for MySQL can’t stop a connection (with `query`, its statement) with mysql.rds_kill
    /// (mysql.rds_kill_query), or nil: in 8.0.32 and earlier those procedures can’t stop the connections of a user whose
    /// name is longer than 16 characters. Only that user can then, with KILL, which any account may send for its own.
    static func procedureRefusal(for process: MySQLProcess, query: Bool, server: MySQLServerInfo) -> String? {
        let length = process.user.unicodeScalars.count
        guard server.isAmazonRDS, !server.isAurora, !server.isMariaDB, !server.isAtLeast(8, 0, 33), length > 16 else { return nil }
        let (procedure, statement) = query ? ("mysql.rds_kill_query", "KILL QUERY \(process.id)") : ("mysql.rds_kill", "KILL \(process.id)")
        return "Amazon RDS for MySQL 8.0.32 and earlier can’t stop \(query ? "a statement" : "a connection") of a user whose name is longer than 16 characters "
            + "with \(procedure), and connection \(process.id)’s user, \(process.user), has \(length). Only that user can stop it, with \(statement) in a "
            + "console signed in as \(process.user)."
    }

    /// Ends a connection, as a change to show before it runs: `KILL <id>` on MySQL, `CALL mysql.rds_kill(<id>)` on
    /// Amazon Aurora and Amazon RDS for MySQL. Its open transaction is rolled back, which can take as long as the work it
    /// undoes.
    public static func kill(_ processID: UInt64, server: MySQLServerInfo) -> MySQLServerAdminChange {
        let statement = usesProcedures(server) ? "CALL mysql.rds_kill(\(processID))" : "KILL \(processID)"
        var notes = ["Connection \(processID) closes, and any transaction it has open is rolled back, which can take as long as the work it undoes."]
        if server.isAurora { notes.append("Amazon Aurora ends connections with mysql.rds_kill, since it restricts KILL.") }
        if server.isAmazonRDS, server.isMariaDB {
            notes.append(MariaDBActivity.killNote(processID, query: false))
        } else if server.isAmazonRDS, !server.isAurora {
            notes.append("Amazon RDS ends connections with mysql.rds_kill, since its master user has no CONNECTION_ADMIN for KILL.")
        }
        return MySQLServerAdminChange(statements: [statement], notes: notes, privilegeAdvice: killAdvice(server))
    }

    /// Stops a connection’s statement but keeps the connection: `KILL QUERY <id>` on MySQL, `CALL
    /// mysql.rds_kill_query(<id>)` on Amazon Aurora and Amazon RDS for MySQL.
    public static func killQuery(_ processID: UInt64, server: MySQLServerInfo) -> MySQLServerAdminChange {
        let statement = usesProcedures(server) ? "CALL mysql.rds_kill_query(\(processID))" : "KILL QUERY \(processID)"
        var notes = ["Connection \(processID)’s statement stops, and what it changed is rolled back; the connection stays open."]
        if server.isAurora { notes.append("Amazon Aurora stops statements with mysql.rds_kill_query, since it restricts KILL.") }
        if server.isAmazonRDS, server.isMariaDB {
            notes.append(MariaDBActivity.killNote(processID, query: true))
        } else if server.isAmazonRDS, !server.isAurora {
            notes.append("Amazon RDS stops statements with mysql.rds_kill_query, since its master user has no CONNECTION_ADMIN for KILL.")
        }
        return MySQLServerAdminChange(statements: [statement], notes: notes, privilegeAdvice: killAdvice(server))
    }

    /// Whether connections end with `mysql.rds_kill` and `mysql.rds_kill_query`, as Amazon Aurora and Amazon RDS for MySQL
    /// have them: their master users have no CONNECTION_ADMIN (nor SUPER) to KILL another account’s connection.
    static func usesProcedures(_ server: MySQLServerInfo) -> Bool {
        server.isAurora || server.isAmazonRDS
    }

    /// Ends a connection (`kill`), after `killRefusal(for:server:)` and the read-only check, on the server that listed it.
    /// A connection that has already gone, or one of another account’s that this account may not stop, is said in a
    /// sentence.
    public static func stop(_ process: MySQLProcess, session: any MySQLSession) async throws {
        try Admin.require(killRefusal(for: process, server: session.server))
        try await run(kill(process.id, server: session.server), on: process, session: session)
    }

    /// Stops a connection’s statement (`killQuery`), after `killRefusal` (and `procedureRefusal`) and the read-only check,
    /// on the server that listed it.
    public static func stopQuery(_ process: MySQLProcess, session: any MySQLSession) async throws {
        try Admin.require(killRefusal(for: process) ?? procedureRefusal(for: process, query: true, server: session.server))
        try await run(killQuery(process.id, server: session.server), on: process, session: session)
    }

    /// How many connections of its own a kill opens when the pooled one reached another server than the one that listed
    /// the connection.
    static let killAttempts = 4

    /// The connection holding the lock a wait waits for, as the server that listed the wait lists it now: so PuggleDB’s
    /// own connections and the server’s threads are refused as in Processes, and stopping it (`stop`) goes to that server,
    /// since a name may lead to several, each numbering its connections its own way. When the pooled connection’s list came
    /// from another server, the list is read on one of the session’s own connections whose list comes from that one (up to
    /// `killAttempts`), as the list’s own rows say (`identityColumns`), since a proxy may send a separate check to another
    /// server than the list; when none does, a sentence says so. Nil when the connection has ended, or InnoDB didn’t say
    /// which holds the lock.
    public static func blockingProcess(of wait: MySQLLockWait, session: any MySQLSession) async throws -> MySQLProcess? {
        guard let id = wait.blockingProcessID else { return nil }
        let listed = try await processes(session: session)
        guard let listing = wait.server, let reader = listed.first?.server, reader != listing else { return listed.first { $0.id == id } }
        for _ in 0..<killAttempts {
            let connection = try await session.openConnection(database: nil)
            do {
                let found = try await processList(session: session) { sql in Admin.Rows(try await connection.query(sql)).all }.processes
                await connection.close()
                if !found.isEmpty, found.allSatisfy({ $0.server == listing }) { return found.first { $0.id == id } }
            } catch {
                await connection.close()
                throw error
            }
        }
        throw DatabaseError.configuration(message: "The lock wait was listed by another of the servers the address leads to, and PuggleDB didn’t reach that one "
            + "again, so nothing was stopped (each server numbers its connections its own way). Refresh the list and try again.")
    }

    /// How `pinned` kept a connection on the server it checked it reached, for what runs there next.
    struct Pin {
        /// The check and what follows are in one transaction, which proxies keep on one server, as they don’t keep single
        /// statements. False where the server refused the transaction, and each statement might reach another server.
        var isHeld: Bool
        /// The server knows the connection by the number it was given when it signed in (`CONNECTION_ID()`), so `KILL`
        /// with a number reaches the server’s connection by that number. False behind something that numbers connections
        /// its own way, such as a proxy, which may take the number for one of its own connections.
        var keepsNumbers: Bool
    }

    /// Runs `body` on `connection` once it has said, in the transaction it starts, that it reached `listing`, the server
    /// that listed a connection (as `identityColumns` has a row say it). A proxy may send each statement to another server,
    /// but keeps a transaction on one; some keep a session on one once it sets a user variable too, but their routing
    /// rules may still send its statements to another, so it’s a transaction that keeps them together. `readOnly` makes it
    /// a read-only one, which proxies that send reads to replicas send there. Nil, with the transaction rolled back, when
    /// the connection reached another server. The transaction ends after `body`; if that fails, the pool doesn’t lend a
    /// connection still in one. Where the server refuses the transaction, `body` runs after the check all the same, told
    /// so (`Pin.isHeld`).
    static func pinned<Value: Sendable>(_ connection: any RelationalConnection, to listing: String, server: MySQLServerInfo, readOnly: Bool,
                                        _ body: (any RelationalConnection, Pin) async throws -> Value) async throws -> Value? {
        var isHeld = true
        do {
            _ = try await connection.execute(readOnly ? "START TRANSACTION READ ONLY" : "START TRANSACTION")
        } catch is any RelationalServerError {
            isHeld = false
        }
        do {
            let row = Admin.Rows(try await connection.query(identityQuery(server: server))).first
            guard let row, listingServer(of: row) == listing else {
                if isHeld { _ = try? await connection.execute("ROLLBACK") }
                return nil
            }
            let told = (connection as? any MySQLConnection).map { UInt64($0.connectionID) }
            let value = try await body(connection, Pin(isHeld: isHeld, keepsNumbers: told != nil && told == row.uint64("connection_id")))
            if isHeld { _ = try? await connection.execute("COMMIT") }
            return value
        } catch {
            if isHeld { _ = try? await connection.execute("ROLLBACK") }
            throw error
        }
    }

    /// Runs `body` on a connection that reached `listing`, the server that listed a connection, kept there as `pinned`
    /// keeps it: the pooled one when it did, else the first of a few of the session’s own that does (up to
    /// `killAttempts`), closed after, since a name may lead to several servers, each numbering its connections its own
    /// way. Nil when none did, and `body` didn’t run.
    static func onListingServer<Value: Sendable>(_ listing: String, session: any MySQLSession, readOnly: Bool,
                                                 _ body: @Sendable (any RelationalConnection, Pin) async throws -> Value) async throws -> Value? {
        let server = session.server
        let pooled = try await session.withConnection(to: "") { connection -> Value? in
            try await pinned(connection, to: listing, server: server, readOnly: readOnly, body)
        }
        if let pooled { return pooled }
        for _ in 0..<killAttempts {
            let connection = try await session.openConnection(database: nil)
            do {
                let value = try await pinned(connection, to: listing, server: server, readOnly: readOnly, body)
                await connection.close()
                if let value { return value }
            } catch {
                await connection.close()
                throw error
            }
        }
        return nil
    }

    /// Why `statement`, stopping connection `processID`, can’t go out on a connection kept on its server as `pin` says, in
    /// a sentence; nil when it can. Without the transaction a proxy might send it to another server than the check; and
    /// behind something that numbers connections its own way, `KILL`’s number may name one of its own connections, another
    /// client’s, while Aurora’s and Amazon RDS’s procedures (`usesProcedures`) are run by the server itself.
    static func pinRefusal(_ pin: Pin, statement: String, processID: UInt64, server: MySQLServerInfo) -> String? {
        if !pin.isHeld {
            return "Nothing was stopped: the server refused the transaction that keeps PuggleDB’s check of which server it reached and \(statement) on one "
                + "server, and without it a proxy in between could send \(statement) to another server, where connection \(processID) may be another one."
        }
        if !pin.keepsNumbers, !usesProcedures(server) {
            return "Nothing was stopped: PuggleDB reaches this server through something that numbers connections its own way, such as a proxy, which may take "
                + "\(statement) to mean its own connection \(processID), another client’s, rather than the server’s. Connect straight to the server to stop it."
        }
        return nil
    }

    /// Applies a kill on a connection to the server that listed the process (`onListingServer`), in the transaction that
    /// began with the check that it reached that server; when no connection reaches it, or `pinRefusal` says why it can’t
    /// go out there, nothing is sent. Turns “unknown thread” (1094) and “not owner” (1095) into sentences.
    private static func run(_ change: MySQLServerAdminChange, on process: MySQLProcess, session: any MySQLSession) async throws {
        let processID = process.id, server = session.server
        do {
            guard let listing = process.server else {
                try await change.apply(session: session)
                return
            }
            if session.isReadOnly { throw DatabaseError.readOnly }
            let applied: Void? = try await onListingServer(listing, session: session, readOnly: false) { connection, pin in
                try Admin.require(pinRefusal(pin, statement: change.statements.first ?? "KILL \(processID)", processID: processID, server: server))
                _ = try await change.apply(on: connection)
            }
            if applied != nil { return }
            throw DatabaseError.configuration(message: "Connection \(processID) is on another of the servers the address leads to, and PuggleDB didn’t reach "
                + "that one again, so nothing was stopped (each server numbers its connections its own way). Refresh the list and try again.")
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
        if server.isMariaDB { return MariaDBActivity.killAdvice(server) }
        if server.isAurora {
            return "Stopping another account’s connection on Amazon Aurora needs CONNECTION_ADMIN, which Aurora’s master user has but this account doesn’t."
        }
        if server.isAmazonRDS {
            return "Stopping another account’s connection on Amazon RDS goes through mysql.rds_kill and mysql.rds_kill_query, which need EXECUTE on them: "
                + "the instance’s master user has it, but this account doesn’t."
        }
        return "Stopping another account’s connection needs CONNECTION_ADMIN (or SUPER), which this account doesn’t have."
    }
}
