import Foundation

/// What MariaDB’s process list says of a connection beyond MySQL’s (`information_schema.PROCESSLIST`): the statement’s
/// time to the millisecond, its stage and progress for statements that report one (ALTER TABLE, LOAD DATA…), the memory
/// it uses, the number of the query and the rows it has examined.
public struct MariaDBProcessFacts: Hashable, Sendable {
    /// How long the connection has been in its state, in milliseconds.
    public var milliseconds: Double
    /// The stage a statement that reports progress is at, and how many it has; 0 for others.
    public var stage: Int
    public var stageCount: Int
    /// How far the stage is, in percent; 0 for statements that don’t report it.
    public var progress: Double
    public var memoryBytes: Int64
    public var maxMemoryBytes: Int64
    /// MariaDB’s number for the running query (what `KILL QUERY ID` takes).
    public var queryID: UInt64
    public var rowsExamined: Int64

    public init(milliseconds: Double = 0, stage: Int = 0, stageCount: Int = 0, progress: Double = 0, memoryBytes: Int64 = 0, maxMemoryBytes: Int64 = 0,
                queryID: UInt64 = 0, rowsExamined: Int64 = 0) {
        self.milliseconds = milliseconds
        self.stage = stage
        self.stageCount = stageCount
        self.progress = progress
        self.memoryBytes = memoryBytes
        self.maxMemoryBytes = maxMemoryBytes
        self.queryID = queryID
        self.rowsExamined = rowsExamined
    }

    /// Whether the statement reports progress.
    public var reportsProgress: Bool { stageCount > 0 }
}

/// MariaDB’s connections: its process list (`information_schema.PROCESSLIST`, with its own columns, as MariaDB has no
/// `performance_schema.processlist`), and a connection’s locks from `INNODB_LOCKS`, since it has no
/// `performance_schema.data_locks`. Threads, programs and statements come from the Performance Schema when it’s on, as on
/// MySQL.
enum MariaDBActivity {
    typealias Admin = MySQLServerAdmin

    /// The process list with MariaDB’s columns: with `details` (and the Performance Schema on), each connection’s thread,
    /// connection type and program; with `transactions`, its InnoDB transaction (`INNODB_TRX`, which needs PROCESS).
    static func processesQuery(server: MySQLServerInfo, details: Bool, transactions: Bool) -> String {
        let threads = details && server.performanceSchema
        let program = threads
            ? "(SELECT a.ATTR_VALUE FROM performance_schema.session_connect_attrs a WHERE a.PROCESSLIST_ID = p.ID AND a.ATTR_NAME = 'program_name' LIMIT 1)"
            : "NULL"
        let transaction = transactions
            ? "x.trx_state AS trx_state, UNIX_TIMESTAMP(x.trx_started) AS trx_started, x.trx_rows_locked AS rows_locked, x.trx_rows_modified AS rows_modified"
            : "NULL AS trx_state, NULL AS trx_started, NULL AS rows_locked, NULL AS rows_modified"
        return """
            SELECT p.ID AS id, p.USER AS user, p.HOST AS host, p.DB AS db, p.COMMAND AS command, p.TIME AS seconds, p.STATE AS state, \
            LEFT(p.INFO, \(MySQLServerActivity.statementLength)) AS info,
            p.TIME_MS AS time_ms, p.STAGE AS stage, p.MAX_STAGE AS max_stage, p.PROGRESS AS progress, p.MEMORY_USED AS memory_used,
            p.MAX_MEMORY_USED AS max_memory_used, p.QUERY_ID AS query_id, p.EXAMINED_ROWS AS examined_rows,
            \(threads ? "t.THREAD_ID AS thread_id, t.CONNECTION_TYPE AS connection_type" : "NULL AS thread_id, NULL AS connection_type"), \(program) AS program,
            \(transaction),
            p.ID = CONNECTION_ID() AS is_own, \(serverStartedColumn), \(MySQLServerActivity.identityColumns(server: server))
            FROM information_schema.PROCESSLIST p
            \(threads ? "LEFT JOIN performance_schema.threads t ON t.PROCESSLIST_ID = p.ID\n" : "")\
            \(transactions ? "LEFT JOIN information_schema.INNODB_TRX x ON x.trx_mysql_thread_id = p.ID\n" : "")\
            ORDER BY p.ID
            """
    }

    /// When the server started, by its own clock: `information_schema.GLOBAL_STATUS` is open to every account whether or
    /// not the Performance Schema is on (MariaDB’s `performance_schema.global_status` is empty while it’s off).
    static let serverStartedColumn = "CAST(UNIX_TIMESTAMP() AS SIGNED) - CAST((SELECT VARIABLE_VALUE FROM information_schema.GLOBAL_STATUS "
        + "WHERE VARIABLE_NAME = 'UPTIME') AS SIGNED) AS server_started"

    /// MariaDB’s facts from a row of `processesQuery`; nil for a row without them (MySQL’s).
    static func facts(from row: Admin.Row) -> MariaDBProcessFacts? {
        guard let milliseconds = row.double("time_ms") else { return nil }
        return MariaDBProcessFacts(milliseconds: milliseconds, stage: row.int("stage") ?? 0, stageCount: row.int("max_stage") ?? 0,
                                   progress: row.double("progress") ?? 0, memoryBytes: row.int64("memory_used") ?? 0,
                                   maxMemoryBytes: row.int64("max_memory_used") ?? 0, queryID: row.uint64("query_id") ?? 0,
                                   rowsExamined: row.int64("examined_rows") ?? 0)
    }

    /// The locks a connection’s transaction holds or waits for, from `INNODB_LOCKS`: MariaDB lists only the locks in a
    /// wait, the one waited for and those in its way.
    static func locksQuery(processID: UInt64, adding columns: String?) -> String {
        """
        SELECT l.lock_id AS lock_id, l.lock_trx_id AS trx_id, x.trx_mysql_thread_id AS process_id, l.lock_table AS lock_table, l.lock_index AS index_name,
        l.lock_type AS lock_type, l.lock_mode AS lock_mode, l.lock_data AS lock_data, x.trx_requested_lock_id = l.lock_id AS waiting\(columns.map { ", " + $0 } ?? "")
        FROM information_schema.INNODB_LOCKS l JOIN information_schema.INNODB_TRX x ON x.trx_id = l.lock_trx_id
        WHERE x.trx_mysql_thread_id = \(processID) ORDER BY waiting DESC, l.lock_table LIMIT 1000
        """
    }
}

// MARK: Kills

extension MariaDBActivity {
    static func killNote(_ processID: UInt64, query: Bool) -> String {
        query ? "Amazon RDS stops statements with mysql.rds_kill_query, since its master user has no SUPER to KILL other accounts’ statements."
            : "Amazon RDS ends connections with mysql.rds_kill, since its master user has no SUPER to KILL other accounts’ connections."
    }

    static func killAdvice(_ server: MySQLServerInfo) -> String {
        if server.isAmazonRDS {
            return "Stopping another account’s connection on Amazon RDS goes through mysql.rds_kill and mysql.rds_kill_query, which need EXECUTE on them: "
                + "the instance’s master user has it, but this account doesn’t."
        }
        return "Stopping another account’s connection needs CONNECTION ADMIN (or SUPER), which this account doesn’t have."
    }
}
