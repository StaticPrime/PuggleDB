import Foundation

// MARK: Log entries

/// How the server logs: where its logs go and what the slow query log catches.
public struct MySQLLogSettings: Hashable, Sendable {
    /// `log_output`: “FILE”, “TABLE”, “NONE”, or both of the first two.
    public var output: [String]
    public var slowLogIsOn: Bool
    public var generalLogIsOn: Bool
    /// `long_query_time` in seconds: statements slower than this go to the slow query log.
    public var longQueryTime: Double
    /// `log_queries_not_using_indexes`: statements that read a table without an index go there too.
    public var logsQueriesNotUsingIndexes: Bool
    /// `min_examined_row_limit`: statements that examine fewer rows are left out.
    public var minimumExaminedRows: Int
    /// `log_slow_admin_statements`: slow ALTER TABLE, ANALYZE TABLE and the like go there too.
    public var logsSlowAdministration: Bool
    /// The files, when the logs go to files (Amazon Aurora names its own).
    public var slowLogFile: String?
    public var generalLogFile: String?
    public var errorLogFile: String?
    /// `log_error_verbosity`: 1 errors, 2 and warnings, 3 and notes.
    public var errorLogVerbosity: Int?

    public init(output: [String] = ["FILE"], slowLogIsOn: Bool = false, generalLogIsOn: Bool = false, longQueryTime: Double = 10,
                logsQueriesNotUsingIndexes: Bool = false, minimumExaminedRows: Int = 0, logsSlowAdministration: Bool = false, slowLogFile: String? = nil,
                generalLogFile: String? = nil, errorLogFile: String? = nil, errorLogVerbosity: Int? = nil) {
        self.output = output
        self.slowLogIsOn = slowLogIsOn
        self.generalLogIsOn = generalLogIsOn
        self.longQueryTime = longQueryTime
        self.logsQueriesNotUsingIndexes = logsQueriesNotUsingIndexes
        self.minimumExaminedRows = minimumExaminedRows
        self.logsSlowAdministration = logsSlowAdministration
        self.slowLogFile = slowLogFile
        self.generalLogFile = generalLogFile
        self.errorLogFile = errorLogFile
        self.errorLogVerbosity = errorLogVerbosity
    }

    /// The slow and general logs go to `mysql.slow_log` and `mysql.general_log`, where PuggleDB can read them.
    public var writesToTables: Bool { output.contains("TABLE") }
}

/// A statement in the slow query log (`mysql.slow_log`).
public struct MySQLSlowLogEntry: Hashable, Sendable, Identifiable {
    public var start: Date?
    /// Who ran it, as MySQL writes it: “admin[admin] @  [10.0.1.5]”.
    public var userHost: String
    /// Seconds it took, and seconds waiting for locks.
    public var queryTime: Double
    public var lockTime: Double
    public var rowsSent: Int64
    public var rowsExamined: Int64
    public var database: String?
    public var sql: String
    /// The connection that ran it.
    public var processID: UInt64?

    public init(start: Date? = nil, userHost: String = "", queryTime: Double = 0, lockTime: Double = 0, rowsSent: Int64 = 0, rowsExamined: Int64 = 0,
                database: String? = nil, sql: String = "", processID: UInt64? = nil) {
        self.start = start
        self.userHost = userHost
        self.queryTime = queryTime
        self.lockTime = lockTime
        self.rowsSent = rowsSent
        self.rowsExamined = rowsExamined
        self.database = database
        self.sql = sql
        self.processID = processID
    }

    public var id: String { "\(start?.timeIntervalSince1970 ?? 0)/\(processID ?? 0)/\(sql.hashValue)" }
}

/// A line of the general query log (`mysql.general_log`): every statement and connection, when it’s on.
public struct MySQLGeneralLogEntry: Hashable, Sendable, Identifiable {
    public var time: Date?
    public var userHost: String
    public var processID: UInt64?
    /// “Query”, “Connect”, “Quit”, “Init DB”, “Execute”…
    public var command: String
    public var argument: String

    public init(time: Date? = nil, userHost: String = "", processID: UInt64? = nil, command: String = "", argument: String = "") {
        self.time = time
        self.userHost = userHost
        self.processID = processID
        self.command = command
        self.argument = argument
    }

    public var id: String { "\(time?.timeIntervalSince1970 ?? 0)/\(processID ?? 0)/\(command)/\(argument.hashValue)" }
}

/// A line of the server’s error log (`performance_schema.error_log`, MySQL 8.0.22 and later).
public struct MySQLErrorLogEntry: Hashable, Sendable, Identifiable {
    public var time: Date?
    public var threadID: UInt64?
    /// “System”, “Error”, “Warning” or “Note”.
    public var priority: String
    /// MySQL’s code for the message: “MY-010116”.
    public var errorCode: String?
    /// The part of the server that wrote it: “Server”, “InnoDB”, “Repl”.
    public var subsystem: String?
    public var message: String

    public init(time: Date? = nil, threadID: UInt64? = nil, priority: String = "Note", errorCode: String? = nil, subsystem: String? = nil, message: String = "") {
        self.time = time
        self.threadID = threadID
        self.priority = priority
        self.errorCode = errorCode
        self.subsystem = subsystem
        self.message = message
    }

    public var id: String { "\(time?.timeIntervalSince1970 ?? 0)/\(threadID ?? 0)/\(errorCode ?? "")/\(message.hashValue)" }

    /// An error, rather than a warning, note or system message.
    public var isError: Bool { priority.caseInsensitiveCompare("Error") == .orderedSame }
}

// MARK: Logs

/// The server’s logs: the slow and general query logs when `log_output` includes TABLE, and the error log from the
/// Performance Schema (MySQL 8.0.22 and later). On Amazon Aurora, and on Amazon RDS for MySQL (`isAmazonRDS`, as
/// `MySQLAmazonRDS.manages` finds), the logs are switched on and pointed at tables in the instance’s DB parameter group
/// (`slow_query_log`, `general_log`, `log_output`), and rotated with `mysql.rds_rotate_slow_log` and
/// `mysql.rds_rotate_general_log`; log files are read through Amazon RDS instead.
public enum MySQLLogs {
    typealias Admin = MySQLServerAdmin

    /// Where the logs go and what the slow query log catches.
    public static func settings(session: any MySQLSession) async throws -> MySQLLogSettings {
        let sql = session.server.isMariaDB ? MariaDBLogs.settingsQuery : """
            SELECT @@log_output AS log_output, @@slow_query_log AS slow_log, @@general_log AS general_log, @@long_query_time AS long_query_time,
            @@log_queries_not_using_indexes AS no_index, @@min_examined_row_limit AS min_rows, @@log_slow_admin_statements AS slow_admin,
            @@slow_query_log_file AS slow_file, @@general_log_file AS general_file, @@log_error AS error_file, @@log_error_verbosity AS verbosity
            """
        let row = try await Admin.rows(sql, session: session).first
        return MySQLLogSettings(output: (row?.string("log_output") ?? "FILE").uppercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) },
                                slowLogIsOn: row?.flag("slow_log") ?? false, generalLogIsOn: row?.flag("general_log") ?? false,
                                longQueryTime: row?.double("long_query_time") ?? 10, logsQueriesNotUsingIndexes: row?.flag("no_index") ?? false,
                                minimumExaminedRows: row?.int("min_rows") ?? 0, logsSlowAdministration: row?.flag("slow_admin") ?? false,
                                slowLogFile: row?.trimmed("slow_file"), generalLogFile: row?.trimmed("general_file"), errorLogFile: row?.trimmed("error_file"),
                                errorLogVerbosity: row?.int("verbosity"))
    }

    /// Why the slow query log can’t be read here (it’s off, or written to a file), or nil when it can. On MySQL it names
    /// the statements that send it to a table (`tableLogging(slowLog:)`); on Amazon Aurora and Amazon RDS, the parameter
    /// group.
    public static func slowLogUnavailableReason(settings: MySQLLogSettings, server: MySQLServerInfo, isAmazonRDS: Bool = false) -> String? {
        tableLogReason("slow query log", variable: "slow_query_log", isOn: settings.slowLogIsOn, settings: settings, server: server, isAmazonRDS: isAmazonRDS)
    }

    /// Why the general query log can’t be read here (it’s off, or written to a file), or nil when it can, as
    /// `slowLogUnavailableReason` says it.
    public static func generalLogUnavailableReason(settings: MySQLLogSettings, server: MySQLServerInfo, isAmazonRDS: Bool = false) -> String? {
        tableLogReason("general query log", variable: "general_log", isOn: settings.generalLogIsOn, settings: settings, server: server, isAmazonRDS: isAmazonRDS)
    }

    /// Why the error log can’t be read here (MySQL before 8.0.22, or the Performance Schema is off), or nil when it can.
    public static func errorLogUnavailableReason(server: MySQLServerInfo) -> String? {
        if server.isMariaDB { return MariaDBLogs.errorLogReason(server) }
        if !server.supportsErrorLogTable { return "Reading the error log needs MySQL 8.0.22 or later, which keeps it in performance_schema.error_log." }
        return Admin.performanceSchemaRefusal("the error log", server: server)
    }

    private static func tableLogReason(_ log: String, variable: String, isOn: Bool, settings: MySQLLogSettings, server: MySQLServerInfo,
                                       isAmazonRDS: Bool) -> String? {
        if settings.writesToTables, isOn { return nil }
        if server.isAurora || isAmazonRDS || (server.isMariaDB && server.isAmazonRDS) {
            let place = "in the instance’s DB parameter group in Amazon RDS"
            if !isOn {
                return "The \(log) is off. Turn on \(variable)\(settings.writesToTables ? "" : " and set log_output to TABLE") \(place) to read it here."
            }
            return "The \(log) is written to a file (log_output is \(settings.output.joined(separator: ","))), so PuggleDB can’t read it. Set log_output to TABLE \(place), or read the file through Amazon RDS’s log files."
        }
        let change = tableLogging(slowLog: variable == "slow_query_log", generalLog: variable == "general_log", settings: settings, server: server)
        let statements = Admin.list(change.statements)
        let output = settings.output.joined(separator: ",")
        if !isOn {
            return settings.writesToTables
                ? "The \(log) is off. To read it here, an administrator can turn it on with \(statements)."
                : "The \(log) is off, and log_output is \(output). To read it here, an administrator can turn it on and send it to a table with \(statements)."
        }
        let written = settings.output.contains("FILE") ? "written to a file" : "on, but log_output sends it nowhere"
        return "The \(log) is \(written) (log_output is \(output)), so PuggleDB can’t read it. To read it here, an administrator can send it to a table "
            + "with \(statements)."
    }

    /// The change that has the slow query log, the general query log or both written to tables PuggleDB reads, now and
    /// after a restart: `SET PERSIST log_output = 'TABLE'` when the logs don’t go to a table yet (`'FILE,TABLE'` when a
    /// log that’s on writes to the file, which goes on), then `SET PERSIST slow_query_log = ON` and `general_log = ON` for
    /// the logs asked for that are off. Empty when there’s nothing to change. On Amazon Aurora it carries the refusal that
    /// names the parameter group, as every global setting does there.
    public static func tableLogging(slowLog: Bool = false, generalLog: Bool = false, settings: MySQLLogSettings, server: MySQLServerInfo,
                                    isAmazonRDS: Bool = false) -> MySQLServerAdminChange {
        if server.isMariaDB {
            return MariaDBLogs.tableLogging(slowLog: slowLog, generalLog: generalLog, settings: settings, server: server, isAmazonRDS: isAmazonRDS)
        }
        var change = MySQLServerAdminChange()
        if !settings.writesToTables {
            let keepsFile = settings.output.contains("FILE") && (settings.slowLogIsOn || settings.generalLogIsOn)
            change = change.appending(MySQLVariables.setPersist("log_output", to: keepsFile ? "FILE,TABLE" : "TABLE", server: server, isAmazonRDS: isAmazonRDS))
        }
        if slowLog, !settings.slowLogIsOn {
            change = change.appending(MySQLVariables.setPersist("slow_query_log", to: "ON", server: server, isAmazonRDS: isAmazonRDS))
        }
        if generalLog, !settings.generalLogIsOn {
            change = change.appending(MySQLVariables.setPersist("general_log", to: "ON", server: server, isAmazonRDS: isAmazonRDS))
        }
        guard !change.isEmpty else { return change }
        var notes = ["The logs go to mysql.slow_log and mysql.general_log from now on, and after the server restarts."]
        // A general log that’s on starts writing to the table too.
        if generalLog || (settings.generalLogIsOn && !settings.writesToTables) {
            notes.append("The general query log keeps every statement the server runs; turn it off again once you’ve read what you need.")
        }
        change.notes = notes
        return change
    }

    /// The change that turns the slow query log, the general query log or both off, now and after a restart:
    /// `SET PERSIST slow_query_log = OFF` and `general_log = OFF` for the logs asked for that are on. `log_output` stays
    /// as it is, and what a log wrote to its table stays there until the table is emptied. Empty when there’s nothing to
    /// change. On Amazon Aurora it carries the refusal that names the parameter group, as every global setting does there.
    public static func loggingOff(slowLog: Bool = false, generalLog: Bool = false, settings: MySQLLogSettings, server: MySQLServerInfo,
                                  isAmazonRDS: Bool = false) -> MySQLServerAdminChange {
        if server.isMariaDB {
            return MariaDBLogs.loggingOff(slowLog: slowLog, generalLog: generalLog, settings: settings, server: server, isAmazonRDS: isAmazonRDS)
        }
        var change = MySQLServerAdminChange()
        var tables: [String] = []
        if slowLog, settings.slowLogIsOn {
            change = change.appending(MySQLVariables.setPersist("slow_query_log", to: "OFF", server: server, isAmazonRDS: isAmazonRDS))
            tables.append("mysql.slow_log")
        }
        if generalLog, settings.generalLogIsOn {
            change = change.appending(MySQLVariables.setPersist("general_log", to: "OFF", server: server, isAmazonRDS: isAmazonRDS))
            tables.append("mysql.general_log")
        }
        guard !change.isEmpty else { return change }
        let one = tables.count == 1
        var notes = [one ? "The log stops now, and stays off after the server restarts." : "The logs stop now, and stay off after the server restarts."]
        if settings.writesToTables {
            notes.append("What \(one ? "it" : "they") wrote stays in \(tables.joined(separator: " and ")) until \(one ? "the table is" : "the tables are") emptied.")
        }
        change.notes = notes
        return change
    }

    /// The slow query log’s newest statements first, at most `limit`, since `since` when given. On Amazon Aurora and Amazon
    /// RDS, `fromBackup` reads `mysql.slow_log_backup`, where rotating moved the earlier rows.
    public static func slowLog(limit: Int = 500, since: Date? = nil, fromBackup: Bool = false, isAmazonRDS: Bool = false,
                               session: any MySQLSession) async throws -> [MySQLSlowLogEntry] {
        let server = session.server
        try Admin.require(fromBackup && !server.isAurora && !isAmazonRDS && !(server.isMariaDB && server.isAmazonRDS)
            ? "Only Amazon Aurora and Amazon RDS keep rotated slow log rows in mysql.slow_log_backup." : nil)
        let rows = try await Admin.rows(slowLogQuery(limit: limit, since: since, table: fromBackup ? "mysql.slow_log_backup" : "mysql.slow_log"), session: session,
                                        refusal: Admin.refusal("Reading the slow query log", needs: "SELECT on mysql.slow_log"))
        return rows.map { row in
            MySQLSlowLogEntry(start: row.date("start_time"), userHost: row.string("user_host"), queryTime: row.double("query_seconds") ?? 0,
                              lockTime: row.double("lock_seconds") ?? 0, rowsSent: row.int64("rows_sent") ?? 0, rowsExamined: row.int64("rows_examined") ?? 0,
                              database: row.trimmed("db"), sql: row.string("sql_text"), processID: row.uint64("thread_id"))
        }
    }

    /// The slow log’s columns: times as seconds since 1970, durations as seconds with their fractions, the statement as
    /// text (its first 65,535 characters).
    static func slowLogQuery(limit: Int, since: Date?, table: String) -> String {
        """
        SELECT UNIX_TIMESTAMP(start_time) AS start_time, user_host, \(duration("query_time")) AS query_seconds, \(duration("lock_time")) AS lock_seconds,
        rows_sent, rows_examined, db,
        LEFT(CONVERT(sql_text USING utf8mb4), 65535) AS sql_text, thread_id
        FROM \(table)\(since.map { " WHERE start_time >= FROM_UNIXTIME(\(seconds($0)))" } ?? "") ORDER BY start_time DESC LIMIT \(max(limit, 1))
        """
    }

    /// A TIME(6) column as seconds with their fraction, from its parts (so nothing depends on how TIME_TO_SEC treats
    /// fractions).
    static func duration(_ column: String) -> String {
        "(HOUR(\(column)) * 3600 + MINUTE(\(column)) * 60 + SECOND(\(column)) + MICROSECOND(\(column)) / 1000000)"
    }

    /// The general query log’s newest lines first, at most `limit`, since `since` when given: a statement’s first 65,535
    /// characters, as the slow log’s (a multi-megabyte INSERT would come whole, hundreds of times over).
    public static func generalLog(limit: Int = 500, since: Date? = nil, session: any MySQLSession) async throws -> [MySQLGeneralLogEntry] {
        let sql = """
            SELECT UNIX_TIMESTAMP(event_time) AS event_time, user_host, thread_id, command_type,
            LEFT(CONVERT(argument USING utf8mb4), 65535) AS argument
            FROM mysql.general_log\(since.map { " WHERE event_time >= FROM_UNIXTIME(\(seconds($0)))" } ?? "") ORDER BY event_time DESC LIMIT \(max(limit, 1))
            """
        let rows = try await Admin.rows(sql, session: session, refusal: Admin.refusal("Reading the general query log", needs: "SELECT on mysql.general_log"))
        return rows.map { row in
            MySQLGeneralLogEntry(time: row.date("event_time"), userHost: row.string("user_host"), processID: row.uint64("thread_id"),
                                 command: row.string("command_type"), argument: row.string("argument"))
        }
    }

    /// The error log’s newest lines first, at most `limit`, since `since` when given, and only these priorities when
    /// given (“Error”, “Warning”, “Note”, “System”).
    public static func errorLog(limit: Int = 500, since: Date? = nil, priorities: [String]? = nil, session: any MySQLSession) async throws -> [MySQLErrorLogEntry] {
        let server = session.server
        try Admin.require(errorLogUnavailableReason(server: server))
        var conditions: [String] = []
        if let since { conditions.append("LOGGED >= FROM_UNIXTIME(\(seconds(since)))") }
        if let priorities, !priorities.isEmpty {
            conditions.append("PRIO IN (" + priorities.map { Admin.literal($0, server: server) }.joined(separator: ", ") + ")")
        }
        let sql = """
            SELECT UNIX_TIMESTAMP(LOGGED) AS logged, THREAD_ID AS thread_id, PRIO AS priority, ERROR_CODE AS error_code, SUBSYSTEM AS subsystem, DATA AS message
            FROM performance_schema.error_log\(conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")) ORDER BY LOGGED DESC LIMIT \(max(limit, 1))
            """
        let rows = try await Admin.rows(sql, session: session, refusal: Admin.refusal("Reading the error log", needs: "SELECT on performance_schema.error_log"))
        return rows.map { row in
            MySQLErrorLogEntry(time: row.date("logged"), threadID: row.uint64("thread_id"), priority: row.string("priority"), errorCode: row.trimmed("error_code"),
                               subsystem: row.trimmed("subsystem"), message: row.string("message"))
        }
    }

    /// Starts the slow query log afresh: on Amazon Aurora and Amazon RDS `CALL mysql.rds_rotate_slow_log` (the rows move to
    /// `mysql.slow_log_backup`, replacing what it held), elsewhere `TRUNCATE TABLE mysql.slow_log` (the rows are
    /// gone).
    public static func rotateSlowLog(server: MySQLServerInfo, isAmazonRDS: Bool = false) -> MySQLServerAdminChange {
        rotate("slow", server: server, isAmazonRDS: isAmazonRDS)
    }

    /// Starts the general query log afresh: on Amazon Aurora and Amazon RDS `CALL mysql.rds_rotate_general_log`, elsewhere
    /// `TRUNCATE TABLE mysql.general_log`.
    public static func rotateGeneralLog(server: MySQLServerInfo, isAmazonRDS: Bool = false) -> MySQLServerAdminChange {
        rotate("general", server: server, isAmazonRDS: isAmazonRDS)
    }

    private static func rotate(_ log: String, server: MySQLServerInfo, isAmazonRDS: Bool) -> MySQLServerAdminChange {
        if server.isAurora || isAmazonRDS || (server.isMariaDB && server.isAmazonRDS) {
            let service = server.isAurora ? "Amazon Aurora" : "Amazon RDS"
            return MySQLServerAdminChange(statements: ["CALL mysql.rds_rotate_\(log)_log"],
                                    notes: ["\(service) moves the log’s rows to mysql.\(log)_log_backup, replacing what it held; rotating twice frees their space."],
                                    privilegeAdvice: "Rotating the log needs EXECUTE on \(service)’s mysql.rds_rotate_\(log)_log, which this account doesn’t have.",
                                    errorAdvice: [Admin.missingProcedureError: "The server has no mysql.rds_rotate_\(log)_log, \(service)’s procedure for it."])
        }
        return MySQLServerAdminChange(statements: ["TRUNCATE TABLE mysql.\(log)_log"],
                                notes: ["Every row of mysql.\(log)_log is deleted; a log that’s on goes on being written."],
                                privilegeAdvice: "Emptying the log needs DROP on mysql.\(log)_log, which this account doesn’t have.")
    }

    /// Seconds since 1970 with milliseconds, for FROM_UNIXTIME.
    private static func seconds(_ date: Date) -> String {
        String(format: "%.3f", max(date.timeIntervalSince1970, 0))
    }
}
