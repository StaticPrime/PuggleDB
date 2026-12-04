import Foundation

// MARK: Status readings

/// One reading of the server’s status counters (`SHOW GLOBAL STATUS`), with the settings that turn them into
/// percentages: what Server Status draws its charts from. Two readings make `MySQLStatusRates`.
public struct MySQLStatusSample: Hashable, Sendable {
    /// When it was read, by this Mac’s clock.
    public var time: Date
    /// Every status variable by the name the server writes (`Threads_connected`, `Innodb_buffer_pool_reads`,
    /// `AuroraDb_commits`), as text.
    public var values: [String: String]
    /// `max_connections`, for how full the server is.
    public var maxConnections: Int?
    /// `innodb_buffer_pool_size` in bytes.
    public var bufferPoolBytes: Int64?

    public init(time: Date = Date(), values: [String: String] = [:], maxConnections: Int? = nil, bufferPoolBytes: Int64? = nil) {
        self.time = time
        self.values = values
        self.maxConnections = maxConnections
        self.bufferPoolBytes = bufferPoolBytes
    }

    /// A status variable’s text, by name in any case; nil when the server doesn’t have it.
    public func value(_ name: String) -> String? {
        if let value = values[name] { return value }
        let folded = name.lowercased()
        return values.first { $0.key.lowercased() == folded }?.value
    }

    /// A status variable as a number; nil when it’s missing or not a number (`ON`, a version string).
    public func number(_ name: String) -> Double? {
        value(name).flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// Seconds since the server started (`Uptime`).
    public var uptime: Int? { number("Uptime").map { Int($0) } }
    /// Connections open now (`Threads_connected`).
    public var threadsConnected: Int? { number("Threads_connected").map { Int($0) } }
    /// Threads running a statement now (`Threads_running`).
    public var threadsRunning: Int? { number("Threads_running").map { Int($0) } }

    /// Amazon Aurora’s own status variables (names starting with `Aurora` or `aurora`, as `AuroraDb_commits`,
    /// `Aurora_external_connection_count` and `aurora_oom_status` do), by name; empty on other servers.
    public var auroraValues: [(name: String, value: String)] {
        values.filter { $0.key.lowercased().hasPrefix("aurora") }.map { (name: $0.key, value: $0.value) }.sorted { $0.name.lowercased() < $1.name.lowercased() }
    }
}

/// What the server did between two status readings, per second, with the gauges as the later reading had them: Server
/// Status’s charts.
public struct MySQLStatusRates: Hashable, Sendable {
    /// Seconds between the readings.
    public var interval: Double
    /// New connections (`Connections`).
    public var connectionsPerSecond: Double
    /// Failed connection attempts (`Aborted_connects`), and connections dropped without closing properly
    /// (`Aborted_clients`).
    public var abortedConnectsPerSecond: Double
    public var abortedClientsPerSecond: Double
    /// Statements clients sent (`Questions`).
    public var queriesPerSecond: Double
    /// Statements slower than `long_query_time` (`Slow_queries`).
    public var slowQueriesPerSecond: Double
    /// SELECT, INSERT (with INSERT … SELECT and REPLACE), UPDATE (single and multiple-table) and DELETE statements.
    public var selectsPerSecond: Double
    public var insertsPerSecond: Double
    public var updatesPerSecond: Double
    public var deletesPerSecond: Double
    /// COMMIT and ROLLBACK statements.
    public var commitsPerSecond: Double
    public var rollbacksPerSecond: Double
    /// InnoDB rows read, inserted, updated and deleted.
    public var rowsReadPerSecond: Double
    public var rowsInsertedPerSecond: Double
    public var rowsUpdatedPerSecond: Double
    public var rowsDeletedPerSecond: Double
    /// Internal temporary tables made, and those that went to disk.
    public var temporaryTablesPerSecond: Double
    public var temporaryDiskTablesPerSecond: Double
    /// Bytes from clients and to them.
    public var bytesReceivedPerSecond: Double
    public var bytesSentPerSecond: Double
    /// Row lock waits (`Innodb_row_lock_waits`).
    public var rowLockWaitsPerSecond: Double
    /// The share of InnoDB page reads the buffer pool answered, in percent; nil when nothing was read.
    public var bufferPoolHitRate: Double?
    /// Connections and running threads as the later reading had them.
    public var threadsConnected: Int
    public var threadsRunning: Int
    /// How full the server is: connections as a percentage of `max_connections`; nil when unknown.
    public var connectionsUsedPercent: Double?
    /// Amazon Aurora’s commits (`AuroraDb_commits`); nil on other servers.
    public var auroraCommitsPerSecond: Double?

    public init(interval: Double, connectionsPerSecond: Double = 0, abortedConnectsPerSecond: Double = 0, abortedClientsPerSecond: Double = 0,
                queriesPerSecond: Double = 0, slowQueriesPerSecond: Double = 0, selectsPerSecond: Double = 0, insertsPerSecond: Double = 0,
                updatesPerSecond: Double = 0, deletesPerSecond: Double = 0, commitsPerSecond: Double = 0, rollbacksPerSecond: Double = 0,
                rowsReadPerSecond: Double = 0, rowsInsertedPerSecond: Double = 0, rowsUpdatedPerSecond: Double = 0, rowsDeletedPerSecond: Double = 0,
                temporaryTablesPerSecond: Double = 0, temporaryDiskTablesPerSecond: Double = 0, bytesReceivedPerSecond: Double = 0,
                bytesSentPerSecond: Double = 0, rowLockWaitsPerSecond: Double = 0, bufferPoolHitRate: Double? = nil, threadsConnected: Int = 0,
                threadsRunning: Int = 0, connectionsUsedPercent: Double? = nil, auroraCommitsPerSecond: Double? = nil) {
        self.interval = interval
        self.connectionsPerSecond = connectionsPerSecond
        self.abortedConnectsPerSecond = abortedConnectsPerSecond
        self.abortedClientsPerSecond = abortedClientsPerSecond
        self.queriesPerSecond = queriesPerSecond
        self.slowQueriesPerSecond = slowQueriesPerSecond
        self.selectsPerSecond = selectsPerSecond
        self.insertsPerSecond = insertsPerSecond
        self.updatesPerSecond = updatesPerSecond
        self.deletesPerSecond = deletesPerSecond
        self.commitsPerSecond = commitsPerSecond
        self.rollbacksPerSecond = rollbacksPerSecond
        self.rowsReadPerSecond = rowsReadPerSecond
        self.rowsInsertedPerSecond = rowsInsertedPerSecond
        self.rowsUpdatedPerSecond = rowsUpdatedPerSecond
        self.rowsDeletedPerSecond = rowsDeletedPerSecond
        self.temporaryTablesPerSecond = temporaryTablesPerSecond
        self.temporaryDiskTablesPerSecond = temporaryDiskTablesPerSecond
        self.bytesReceivedPerSecond = bytesReceivedPerSecond
        self.bytesSentPerSecond = bytesSentPerSecond
        self.rowLockWaitsPerSecond = rowLockWaitsPerSecond
        self.bufferPoolHitRate = bufferPoolHitRate
        self.threadsConnected = threadsConnected
        self.threadsRunning = threadsRunning
        self.connectionsUsedPercent = connectionsUsedPercent
        self.auroraCommitsPerSecond = auroraCommitsPerSecond
    }
}

// MARK: Processes

/// A connection (or one of the server’s own threads) as the process list shows it, with its thread, connection type,
/// program and open InnoDB transaction when the server says.
public struct MySQLProcess: Hashable, Sendable, Identifiable {
    /// The process list ID: what KILL and `mysql.rds_kill` take, and `CONNECTION_ID()` on that connection.
    public var id: UInt64
    public var user: String
    /// The client’s host and port (`10.0.1.5:51234`), empty for the server’s own threads.
    public var host: String
    /// The database it works in; nil for none.
    public var database: String?
    /// What it’s doing, in MySQL’s words: “Query”, “Sleep”, “Daemon”, “Binlog Dump GTID”, “Connect”.
    public var command: String
    /// Seconds in its current state.
    public var seconds: Int
    /// What the statement is doing (“executing”, “Waiting for table metadata lock”); nil when idle.
    public var state: String?
    /// The statement it’s running (its first `MySQLServerActivity.statementLength` characters); nil when idle.
    public var statement: String?
    /// The Performance Schema’s thread ID (MySQL 8.0.22 and later, or with the Performance Schema), for its
    /// statements and locks.
    public var threadID: UInt64?
    /// How it connected: “TCP/IP”, “SSL/TLS”, “Socket”; nil when unknown.
    public var connectionType: String?
    /// The program it named when connecting (`program_name`): “PuggleDB”, an application’s name; nil when none.
    public var program: String?
    /// Its open InnoDB transaction’s state (“RUNNING”, “LOCK WAIT”, “ROLLING BACK”); nil without one.
    public var transactionState: String?
    public var transactionStarted: Date?
    /// Rows its transaction has locked and changed.
    public var rowsLocked: Int?
    public var rowsModified: Int?
    /// One of PuggleDB’s own: a connection of the session that read the list (the one that read it, a pooled one, or a
    /// console’s).
    public var isOwnConnection: Bool
    /// The server that listed it, as text to compare (its `@@server_uuid`, and on Aurora its instance too): a name may
    /// lead to several servers, each numbering its connections its own way, so it’s stopped only on that one. Nil when
    /// not known.
    public var server: String?
    /// When the server that listed it started, by that server’s clock (`UNIX_TIMESTAMP()` less its `Uptime`): a restarted
    /// server keeps its `@@server_uuid` but numbers its connections from the start again, so a number names the same
    /// connection only while this stays the same (`MySQLServerActivity.otherConnection`). Nil when not known.
    public var serverStarted: Date?
    /// What MariaDB’s process list adds; nil on MySQL.
    public var mariaDB: MariaDBProcessFacts?

    public init(id: UInt64, user: String, host: String = "", database: String? = nil, command: String = "Sleep", seconds: Int = 0, state: String? = nil,
                statement: String? = nil, threadID: UInt64? = nil, connectionType: String? = nil, program: String? = nil, transactionState: String? = nil,
                transactionStarted: Date? = nil, rowsLocked: Int? = nil, rowsModified: Int? = nil, isOwnConnection: Bool = false, server: String? = nil,
                serverStarted: Date? = nil, mariaDB: MariaDBProcessFacts? = nil) {
        self.id = id
        self.user = user
        self.host = host
        self.database = database
        self.command = command
        self.seconds = seconds
        self.state = state
        self.statement = statement
        self.threadID = threadID
        self.connectionType = connectionType
        self.program = program
        self.transactionState = transactionState
        self.transactionStarted = transactionStarted
        self.rowsLocked = rowsLocked
        self.rowsModified = rowsModified
        self.isOwnConnection = isOwnConnection
        self.server = server
        self.serverStarted = serverStarted
        self.mariaDB = mariaDB
    }

    /// One of the server’s own threads (the event scheduler, replication, InnoDB’s background threads), which can’t be
    /// stopped from here.
    public var isSystem: Bool {
        command == "Daemon" || user == "system user" || user == "event_scheduler" || (user.isEmpty && host.isEmpty)
    }

    /// Idle: connected, but not running anything.
    public var isSleeping: Bool { command == "Sleep" }

    /// Waiting for a row lock (its transaction is in LOCK WAIT).
    public var isWaitingForLock: Bool { transactionState == "LOCK WAIT" }
}

/// A statement event from the Performance Schema: a connection’s current statement or one it ran recently.
public struct MySQLStatementEvent: Hashable, Sendable {
    public var sql: String?
    /// The database it ran in.
    public var database: String?
    /// How long it took, or has taken so far, in seconds.
    public var duration: Double?
    /// Seconds spent waiting for table locks.
    public var lockTime: Double?
    public var rowsExamined: Int64?
    public var rowsSent: Int64?
    public var rowsAffected: Int64?
    /// It read a table without an index, or with a poor one.
    public var usedNoIndex: Bool
    public var usedNoGoodIndex: Bool
    public var temporaryDiskTables: Int64?
    public var errors: Int64?
    public var warnings: Int64?
    /// Still running.
    public var isRunning: Bool

    public init(sql: String? = nil, database: String? = nil, duration: Double? = nil, lockTime: Double? = nil, rowsExamined: Int64? = nil, rowsSent: Int64? = nil,
                rowsAffected: Int64? = nil, usedNoIndex: Bool = false, usedNoGoodIndex: Bool = false, temporaryDiskTables: Int64? = nil, errors: Int64? = nil,
                warnings: Int64? = nil, isRunning: Bool = false) {
        self.sql = sql
        self.database = database
        self.duration = duration
        self.lockTime = lockTime
        self.rowsExamined = rowsExamined
        self.rowsSent = rowsSent
        self.rowsAffected = rowsAffected
        self.usedNoIndex = usedNoIndex
        self.usedNoGoodIndex = usedNoGoodIndex
        self.temporaryDiskTables = temporaryDiskTables
        self.errors = errors
        self.warnings = warnings
        self.isRunning = isRunning
    }
}

/// A connection’s InnoDB transaction (`information_schema.INNODB_TRX`).
public struct MySQLTransactionInfo: Hashable, Sendable, Identifiable {
    /// InnoDB’s transaction ID (text: it can be larger than 64-bit signed numbers in some versions).
    public var id: String
    /// The connection running it (`trx_mysql_thread_id`).
    public var processID: UInt64?
    /// “RUNNING”, “LOCK WAIT”, “ROLLING BACK”, “COMMITTING”.
    public var state: String
    public var started: Date?
    /// When it started waiting for a lock, while it waits.
    public var waitStarted: Date?
    public var isolationLevel: String?
    public var rowsLocked: Int?
    public var rowsModified: Int?
    public var tablesLocked: Int?
    /// What it runs now, if anything.
    public var query: String?

    public init(id: String, processID: UInt64? = nil, state: String, started: Date? = nil, waitStarted: Date? = nil, isolationLevel: String? = nil,
                rowsLocked: Int? = nil, rowsModified: Int? = nil, tablesLocked: Int? = nil, query: String? = nil) {
        self.id = id
        self.processID = processID
        self.state = state
        self.started = started
        self.waitStarted = waitStarted
        self.isolationLevel = isolationLevel
        self.rowsLocked = rowsLocked
        self.rowsModified = rowsModified
        self.tablesLocked = tablesLocked
        self.query = query
    }
}

/// Everything about one connection: what it said when connecting, its current statement, the statements it ran
/// recently (newest first), its transaction, and the locks it holds or waits for.
public struct MySQLProcessDetails: Hashable, Sendable {
    public var processID: UInt64
    public var threadID: UInt64?
    /// The attributes it sent when connecting (`program_name`, `_client_name`, `_os`…), by name.
    public var connectAttributes: [String: String]
    public var currentStatement: MySQLStatementEvent?
    public var recentStatements: [MySQLStatementEvent]
    public var transaction: MySQLTransactionInfo?
    public var locks: [MySQLDataLock]
    /// What the account couldn’t read, each in a sentence naming the privilege that shows it (an ordinary account
    /// reads neither InnoDB’s transactions nor most of the Performance Schema); empty when everything was read.
    public var limitations: [String]

    public init(processID: UInt64, threadID: UInt64? = nil, connectAttributes: [String: String] = [:], currentStatement: MySQLStatementEvent? = nil,
                recentStatements: [MySQLStatementEvent] = [], transaction: MySQLTransactionInfo? = nil, locks: [MySQLDataLock] = [],
                limitations: [String] = []) {
        self.processID = processID
        self.threadID = threadID
        self.connectAttributes = connectAttributes
        self.currentStatement = currentStatement
        self.recentStatements = recentStatements
        self.transaction = transaction
        self.locks = locks
        self.limitations = limitations
    }
}
