import Foundation

// MARK: Reports

/// What a report is about: the whole server, or one database.
public enum SQLServerReportScope: String, Hashable, Sendable, Codable, CaseIterable {
    case server
    case database
}

/// The standard reports PuggleDB offers: the most useful ones a SQL Server administrator reaches for, each made of
/// tables and charts read from SQL Server’s views.
public enum SQLServerReport: String, Hashable, Sendable, Codable, CaseIterable, Identifiable {
    case serverDashboard
    case memoryConsumption
    case blockingTransactions
    case topTransactionsByAge
    case topQueriesByAverageCPU
    case topQueriesByAverageIO
    case topQueriesByTotalCPU
    case topQueriesByTotalIO
    case objectExecutionStatistics
    case schemaChangesHistory
    case diskUsage
    case diskUsageByTopTables
    case indexUsageStatistics
    case indexPhysicalStatistics
    case backupAndRestoreEvents
    case databaseConsistencyHistory
    case missingIndexes

    public var id: String { rawValue }

    /// The report’s name in the Reports menu.
    public var title: String {
        switch self {
        case .serverDashboard: "Server Dashboard"
        case .memoryConsumption: "Memory Consumption"
        case .blockingTransactions: "Blocking Transactions"
        case .topTransactionsByAge: "Top Transactions by Age"
        case .topQueriesByAverageCPU: "Top Queries by Average CPU Time"
        case .topQueriesByAverageIO: "Top Queries by Average I/O"
        case .topQueriesByTotalCPU: "Top Queries by Total CPU Time"
        case .topQueriesByTotalIO: "Top Queries by Total I/O"
        case .objectExecutionStatistics: "Object Execution Statistics"
        case .schemaChangesHistory: "Schema Changes History"
        case .diskUsage: "Disk Usage"
        case .diskUsageByTopTables: "Disk Usage by Top Tables"
        case .indexUsageStatistics: "Index Usage Statistics"
        case .indexPhysicalStatistics: "Index Physical Statistics"
        case .backupAndRestoreEvents: "Backup and Restore Events"
        case .databaseConsistencyHistory: "Database Consistency History"
        case .missingIndexes: "Missing Indexes"
        }
    }

    /// What it shows, in a sentence.
    public var summary: String {
        switch self {
        case .serverDashboard: "The server’s facts, settings changed from their defaults, and processor time by database."
        case .memoryConsumption: "How SQL Server and the computer use memory, by memory clerk, with the buffer pool’s counters."
        case .blockingTransactions: "Sessions waiting on others’ locks, with the locks they wait for."
        case .topTransactionsByAge: "Open transactions, the oldest first, with the log space each uses."
        case .topQueriesByAverageCPU: "The queries in the plan cache that use the most processor time each run."
        case .topQueriesByAverageIO: "The queries in the plan cache that read and write the most each run."
        case .topQueriesByTotalCPU: "The queries in the plan cache that have used the most processor time in all."
        case .topQueriesByTotalIO: "The queries in the plan cache that have read and written the most in all."
        case .objectExecutionStatistics: "How often procedures, triggers and functions run, and what they cost."
        case .schemaChangesHistory: "Objects made, changed and dropped, from the default trace."
        case .diskUsage: "Space allocated and used by the database’s files, its data and indexes, and its log."
        case .diskUsageByTopTables: "The tables that take the most space, with their rows, data and indexes."
        case .indexUsageStatistics: "How each index has been read and written since SQL Server started, unused ones first."
        case .indexPhysicalStatistics: "Each index’s fragmentation and the maintenance it needs."
        case .backupAndRestoreEvents: "The database’s backups and restores, with their sizes and times."
        case .databaseConsistencyHistory: "When the database last passed DBCC CHECKDB, and its checks in the error log."
        case .missingIndexes: "Indexes the query optimizer wished it had, the most promising first."
        }
    }

    public var scope: SQLServerReportScope {
        switch self {
        case .serverDashboard, .memoryConsumption, .blockingTransactions, .topTransactionsByAge, .topQueriesByAverageCPU, .topQueriesByAverageIO,
             .topQueriesByTotalCPU, .topQueriesByTotalIO, .objectExecutionStatistics, .missingIndexes:
            .server
        case .schemaChangesHistory, .diskUsage, .diskUsageByTopTables, .indexUsageStatistics, .indexPhysicalStatistics, .backupAndRestoreEvents,
             .databaseConsistencyHistory:
            .database
        }
    }

    /// Why the report can’t be made on this server, or nil.
    public func unavailableReason(server: SQLServerServerInfo) -> String? {
        guard server.isAzureSQLDatabase else { return nil }
        switch self {
        case .serverDashboard: return "Azure SQL Database doesn’t show the server it runs on; its database’s resource use is under Server Status."
        case .memoryConsumption: return "Azure SQL Database doesn’t show the memory of the server it runs on."
        case .schemaChangesHistory: return "Azure SQL Database has no default trace, so schema changes aren’t recorded where T-SQL can read them."
        default: return nil
        }
    }
}

/// How a report section is best drawn, besides its table.
public struct SQLServerReportChart: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable, Codable {
        case bar
        case pie
    }

    public var kind: Kind
    /// The column that names each bar or slice, and the columns that give its values.
    public var labelColumn: String
    public var valueColumns: [String]

    public init(kind: Kind, labelColumn: String, valueColumns: [String]) {
        self.kind = kind
        self.labelColumn = labelColumn
        self.valueColumns = valueColumns
    }
}

/// One table of a report, with the chart that draws it, if one does.
public struct SQLServerReportSection: Hashable, Sendable, Identifiable {
    public var title: String
    /// The rows, with their columns named for people (“CPU (ms)”).
    public var table: RelationalResult
    public var chart: SQLServerReportChart?
    /// What to know about it: “Counts start again when SQL Server restarts.”
    public var note: String?

    public var id: String { title }

    public init(title: String, table: RelationalResult, chart: SQLServerReportChart? = nil, note: String? = nil) {
        self.title = title
        self.table = table
        self.chart = chart
        self.note = note
    }
}

/// A report as made: its sections, in order.
public struct SQLServerReportResult: Hashable, Sendable {
    public var report: SQLServerReport
    /// The database it’s about; nil for a server report.
    public var database: String?
    public var generated: Date
    public var sections: [SQLServerReportSection]
    public var notes: [String]

    public init(report: SQLServerReport, database: String? = nil, generated: Date = Date(), sections: [SQLServerReportSection] = [], notes: [String] = []) {
        self.report = report
        self.database = database
        self.generated = generated
        self.sections = sections
        self.notes = notes
    }
}

// MARK: Queries

/// The reports’ queries. Columns are named for people; times are the server’s own, written `2026-11-29 13:45:12`.
enum SQLServerReportQueries {
    typealias Admin = SQLServerServerAdmin

    static func time(_ expression: String) -> String {
        "CONVERT(varchar(19), \(expression), 120)"
    }

    static let dashboard = """
        SELECT CONVERT(nvarchar(128), SERVERPROPERTY('ServerName')) AS [Server], CONVERT(nvarchar(128), SERVERPROPERTY('ProductVersion')) AS [Version],
               CONVERT(nvarchar(128), SERVERPROPERTY('Edition')) AS [Edition], \(time("si.sqlserver_start_time")) AS [Started], si.cpu_count AS [Processors],
               si.physical_memory_kb / 1024 AS [Memory (MB)], si.committed_kb / 1024 AS [Committed (MB)],
               (SELECT COUNT(*) FROM sys.dm_exec_sessions WHERE is_user_process = 1) AS [User sessions],
               (SELECT COUNT(*) FROM sys.dm_exec_requests AS r JOIN sys.dm_exec_sessions AS s ON s.session_id = r.session_id
                 WHERE s.is_user_process = 1) AS [Running requests],
               (SELECT COUNT(*) FROM sys.dm_tran_active_transactions) AS [Open transactions]
        FROM sys.dm_os_sys_info AS si;
        SELECT TOP (20) ISNULL(DB_NAME(CONVERT(int, pa.value)), N'(none)') AS [Database], SUM(qs.total_worker_time) / 1000 AS [CPU (ms)],
               SUM(qs.total_logical_reads + qs.total_logical_writes) AS [Logical I/O], SUM(qs.execution_count) AS [Executions]
        FROM sys.dm_exec_query_stats AS qs
        CROSS APPLY (SELECT TOP (1) a.value FROM sys.dm_exec_plan_attributes(qs.plan_handle) AS a WHERE a.attribute = N'dbid') AS pa
        GROUP BY pa.value
        ORDER BY SUM(qs.total_worker_time) DESC;
        """

    static let memory = """
        SELECT physical_memory_in_use_kb / 1024 AS [Memory in use (MB)], memory_utilization_percentage AS [Memory utilization (%)],
               page_fault_count AS [Page faults], CONVERT(int, process_physical_memory_low) AS [Physical memory low],
               CONVERT(int, process_virtual_memory_low) AS [Virtual memory low]
        FROM sys.dm_os_process_memory;
        SELECT total_physical_memory_kb / 1024 AS [Total (MB)], available_physical_memory_kb / 1024 AS [Available (MB)], system_memory_state_desc AS [State]
        FROM sys.dm_os_sys_memory;
        SELECT TOP (20) type AS [Clerk], CONVERT(decimal(18, 1), SUM(pages_kb) / 1024.0) AS [Memory (MB)]
        FROM sys.dm_os_memory_clerks GROUP BY type ORDER BY SUM(pages_kb) DESC;
        SELECT RTRIM(counter_name) AS [Counter], cntr_value AS [Value] FROM sys.dm_os_performance_counters
        WHERE (object_name LIKE N'%Buffer Manager%' AND counter_name IN (N'Page life expectancy', N'Database pages', N'Target pages'))
           OR (object_name LIKE N'%Memory Manager%' AND counter_name IN (N'Total Server Memory (KB)', N'Target Server Memory (KB)',
               N'Memory Grants Outstanding', N'Memory Grants Pending'))
        ORDER BY [Counter];
        """

    static let blocking = """
        SELECT wt.session_id AS [Waiting session], wt.blocking_session_id AS [Blocking session], wt.wait_type AS [Wait type], wt.wait_duration_ms AS [Wait (ms)],
               wt.resource_description AS [Resource], l.resource_type AS [Lock type], DB_NAME(l.resource_database_id) AS [Database],
               l.resource_associated_entity_id AS [Entity], l.request_mode AS [Mode], l.request_status AS [Status]
        FROM sys.dm_os_waiting_tasks AS wt
        LEFT JOIN sys.dm_tran_locks AS l ON l.lock_owner_address = wt.resource_address
        WHERE wt.blocking_session_id IS NOT NULL AND wt.blocking_session_id <> wt.session_id
        ORDER BY wt.wait_duration_ms DESC
        """

    static let transactions = """
        SELECT TOP (50) st.session_id AS [Session], at.transaction_id AS [Transaction], at.name AS [Name], \(time("at.transaction_begin_time")) AS [Began],
               DATEDIFF(SECOND, at.transaction_begin_time, SYSDATETIME()) AS [Age (s)],
               CASE at.transaction_type WHEN 1 THEN N'Read/write' WHEN 2 THEN N'Read-only' WHEN 3 THEN N'System' WHEN 4 THEN N'Distributed'
                    ELSE CONVERT(nvarchar(10), at.transaction_type) END AS [Type],
               CASE at.transaction_state WHEN 0 THEN N'Initializing' WHEN 1 THEN N'Initialized' WHEN 2 THEN N'Active' WHEN 3 THEN N'Ended'
                    WHEN 4 THEN N'Committing' WHEN 5 THEN N'Prepared' WHEN 6 THEN N'Committed' WHEN 7 THEN N'Rolling back' WHEN 8 THEN N'Rolled back'
                    ELSE CONVERT(nvarchar(10), at.transaction_state) END AS [State],
               DB_NAME(dt.database_id) AS [Database], dt.database_transaction_log_bytes_used AS [Log bytes],
               dt.database_transaction_log_record_count AS [Log records], s.login_name AS [Login], s.program_name AS [Application]
        FROM sys.dm_tran_active_transactions AS at
        JOIN sys.dm_tran_session_transactions AS st ON st.transaction_id = at.transaction_id
        LEFT JOIN sys.dm_tran_database_transactions AS dt ON dt.transaction_id = at.transaction_id AND dt.database_id <> 32767
        LEFT JOIN sys.dm_exec_sessions AS s ON s.session_id = st.session_id
        ORDER BY at.transaction_begin_time
        """

    /// The 25 queries (by query hash) highest on `order`, each with its latest statement’s text.
    static func topQueries(orderedBy order: String) -> String {
        """
        WITH totals AS (
            SELECT qs.query_hash, SUM(qs.execution_count) AS executions, SUM(qs.total_worker_time) AS worker_us,
                   SUM(qs.total_logical_reads + qs.total_logical_writes) AS io, MAX(qs.last_execution_time) AS last_execution
            FROM sys.dm_exec_query_stats AS qs
            GROUP BY qs.query_hash
        ), ranked AS (
            SELECT TOP (25) query_hash, executions, worker_us, io, last_execution,
                   CONVERT(decimal(18, 2), worker_us / NULLIF(executions, 0) / 1000.0) AS avg_cpu_ms, io / NULLIF(executions, 0) AS avg_io
            FROM totals
            ORDER BY \(order) DESC
        )
        SELECT txt.statement_text AS [Query], r.executions AS [Executions], r.avg_cpu_ms AS [Average CPU (ms)], r.worker_us / 1000 AS [Total CPU (ms)],
               r.avg_io AS [Average I/O], r.io AS [Total I/O], \(time("r.last_execution")) AS [Last run], CONVERT(varchar(18), r.query_hash, 1) AS [Query hash]
        FROM ranked AS r
        OUTER APPLY (SELECT TOP (1) SUBSTRING(st.text, qs.statement_start_offset / 2 + 1,
                                              (CASE qs.statement_end_offset WHEN -1 THEN DATALENGTH(st.text) ELSE qs.statement_end_offset END
                                               - qs.statement_start_offset) / 2 + 1) AS statement_text
                     FROM sys.dm_exec_query_stats AS qs
                     CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) AS st
                     WHERE qs.query_hash = r.query_hash
                     ORDER BY qs.last_execution_time DESC) AS txt
        ORDER BY r.\(order) DESC
        """
    }

    static let objects = """
        SELECT TOP (100) DB_NAME(x.database_id) AS [Database], OBJECT_SCHEMA_NAME(x.object_id, x.database_id) AS [Schema],
               OBJECT_NAME(x.object_id, x.database_id) AS [Object], x.type_desc AS [Type], x.execution_count AS [Executions],
               x.total_worker_time / 1000 AS [Total CPU (ms)], x.total_elapsed_time / 1000 AS [Total time (ms)], x.total_logical_reads AS [Logical reads],
               x.total_logical_writes AS [Logical writes], \(time("x.cached_time")) AS [Cached], \(time("x.last_execution_time")) AS [Last run]
        FROM (SELECT database_id, object_id, type_desc, execution_count, total_worker_time, total_elapsed_time, total_logical_reads, total_logical_writes,
                     cached_time, last_execution_time FROM sys.dm_exec_procedure_stats
              UNION ALL
              SELECT database_id, object_id, type_desc, execution_count, total_worker_time, total_elapsed_time, total_logical_reads, total_logical_writes,
                     cached_time, last_execution_time FROM sys.dm_exec_trigger_stats
              UNION ALL
              SELECT database_id, object_id, type_desc, execution_count, total_worker_time, total_elapsed_time, total_logical_reads, total_logical_writes,
                     cached_time, last_execution_time FROM sys.dm_exec_function_stats) AS x
        ORDER BY x.total_worker_time DESC
        """

    /// The default trace’s object events (created 46, dropped 47, altered 164) for one database, read from every
    /// rollover file through the base name `log.trc` in the trace’s folder (either path separator). Nothing when the
    /// default trace is off.
    static func schemaChanges(database: String) -> String {
        """
        DECLARE @path nvarchar(260) = (SELECT path FROM sys.traces WHERE is_default = 1);
        IF @path IS NOT NULL
        BEGIN
            DECLARE @folder nvarchar(260) = LEFT(@path, LEN(@path) - CHARINDEX(N'\\', REVERSE(REPLACE(@path, N'/', N'\\'))) + 1);
            SELECT TOP (1000) \(time("t.StartTime")) AS [Time], te.name AS [Event], t.DatabaseName AS [Database], t.ObjectName AS [Object],
                   t.ObjectType AS [Object type], t.LoginName AS [Login], t.HostName AS [Host], t.ApplicationName AS [Application]
            FROM sys.fn_trace_gettable(@folder + N'log.trc', DEFAULT) AS t
            JOIN sys.trace_events AS te ON te.trace_event_id = t.EventClass
            WHERE t.EventClass IN (46, 47, 164) AND t.EventSubClass = 0 AND t.DatabaseName = \(Admin.literal(database))
            ORDER BY t.StartTime DESC;
        END
        """
    }

    static let diskUsage = """
        SELECT f.type_desc AS [File type], CONVERT(decimal(18, 2), SUM(CONVERT(bigint, f.size)) / 128.0) AS [Allocated (MB)],
               CONVERT(decimal(18, 2), SUM(CONVERT(bigint, ISNULL(FILEPROPERTY(f.name, 'SpaceUsed'), 0))) / 128.0) AS [Used (MB)]
        FROM sys.database_files AS f
        GROUP BY f.type_desc;
        WITH p AS (
            SELECT SUM(reserved_page_count) AS reserved, SUM(used_page_count) AS used,
                   SUM(CASE WHEN index_id < 2 THEN in_row_data_page_count + lob_used_page_count + row_overflow_used_page_count ELSE 0 END) AS data
            FROM sys.dm_db_partition_stats
        )
        SELECT N'Data' AS [Use], CONVERT(decimal(18, 2), data / 128.0) AS [MB] FROM p
        UNION ALL SELECT N'Indexes', CONVERT(decimal(18, 2), (used - data) / 128.0) FROM p
        UNION ALL SELECT N'Unused', CONVERT(decimal(18, 2), (reserved - used) / 128.0) FROM p;
        SELECT CONVERT(decimal(18, 2), total_log_size_in_bytes / 1048576.0) AS [Log size (MB)],
               CONVERT(decimal(18, 2), used_log_space_in_bytes / 1048576.0) AS [Log used (MB)],
               CONVERT(decimal(5, 2), used_log_space_in_percent) AS [Log used (%)]
        FROM sys.dm_db_log_space_usage;
        """

    static let topTables = """
        SELECT TOP (1000) s.name AS [Schema], t.name AS [Table], SUM(CASE WHEN ps.index_id < 2 THEN ps.row_count ELSE 0 END) AS [Rows],
               SUM(ps.reserved_page_count) * 8 AS [Reserved (KB)],
               SUM(CASE WHEN ps.index_id < 2 THEN ps.in_row_data_page_count + ps.lob_used_page_count + ps.row_overflow_used_page_count ELSE 0 END) * 8 AS [Data (KB)],
               (SUM(ps.used_page_count) - SUM(CASE WHEN ps.index_id < 2 THEN ps.in_row_data_page_count + ps.lob_used_page_count + ps.row_overflow_used_page_count
                                                    ELSE 0 END)) * 8 AS [Indexes (KB)],
               (SUM(ps.reserved_page_count) - SUM(ps.used_page_count)) * 8 AS [Unused (KB)]
        FROM sys.dm_db_partition_stats AS ps
        JOIN sys.tables AS t ON t.object_id = ps.object_id
        JOIN sys.schemas AS s ON s.schema_id = t.schema_id
        GROUP BY s.name, t.name
        ORDER BY [Reserved (KB)] DESC
        """

    static let indexUsage = """
        SELECT OBJECT_SCHEMA_NAME(i.object_id) AS [Schema], OBJECT_NAME(i.object_id) AS [Table], i.name AS [Index], i.type_desc AS [Kind],
               ISNULL(us.user_seeks, 0) AS [Seeks], ISNULL(us.user_scans, 0) AS [Scans], ISNULL(us.user_lookups, 0) AS [Lookups],
               ISNULL(us.user_updates, 0) AS [Updates], \(time("us.last_user_seek")) AS [Last seek], \(time("us.last_user_scan")) AS [Last scan],
               \(time("us.last_user_update")) AS [Last update]
        FROM sys.indexes AS i
        JOIN sys.objects AS o ON o.object_id = i.object_id AND o.type = 'U' AND o.is_ms_shipped = 0
        LEFT JOIN sys.dm_db_index_usage_stats AS us ON us.database_id = DB_ID() AND us.object_id = i.object_id AND us.index_id = i.index_id
        WHERE i.index_id > 0
        ORDER BY ISNULL(us.user_seeks, 0) + ISNULL(us.user_scans, 0) + ISNULL(us.user_lookups, 0), ISNULL(us.user_updates, 0) DESC
        """

    static let backupTypes = """
        CASE b.type WHEN 'D' THEN N'Full' WHEN 'I' THEN N'Differential' WHEN 'L' THEN N'Log' WHEN 'F' THEN N'File' WHEN 'G' THEN N'Differential file'
                    WHEN 'P' THEN N'Partial' WHEN 'Q' THEN N'Differential partial' ELSE b.type END
        """

    static func backups(database: String) -> String {
        let name = Admin.literal(database)
        return """
            SELECT TOP (500) \(backupTypes) AS [Type], \(time("b.backup_start_date")) AS [Started], \(time("b.backup_finish_date")) AS [Finished],
                   DATEDIFF(SECOND, b.backup_start_date, b.backup_finish_date) AS [Seconds], CONVERT(decimal(18, 2), b.backup_size / 1048576.0) AS [Size (MB)],
                   CONVERT(decimal(18, 2), b.compressed_backup_size / 1048576.0) AS [Compressed (MB)], CONVERT(int, b.is_copy_only) AS [Copy only],
                   mf.physical_device_name AS [Destination], b.user_name AS [By]
            FROM msdb.dbo.backupset AS b
            LEFT JOIN msdb.dbo.backupmediafamily AS mf ON mf.media_set_id = b.media_set_id AND mf.family_sequence_number = 1
            WHERE b.database_name = \(name)
            ORDER BY b.backup_start_date DESC;
            SELECT \(backupTypes) AS [Type], COUNT(*) AS [Backups], AVG(DATEDIFF(SECOND, b.backup_start_date, b.backup_finish_date)) AS [Average seconds],
                   CONVERT(decimal(18, 2), AVG(b.backup_size) / 1048576.0) AS [Average size (MB)]
            FROM msdb.dbo.backupset AS b
            WHERE b.database_name = \(name)
            GROUP BY b.type;
            SELECT TOP (100) \(time("r.restore_date")) AS [Restored], r.destination_database_name AS [Into], r.user_name AS [By],
                   CASE r.restore_type WHEN 'D' THEN N'Database' WHEN 'F' THEN N'File' WHEN 'G' THEN N'Filegroup' WHEN 'I' THEN N'Differential'
                        WHEN 'L' THEN N'Log' WHEN 'V' THEN N'Verify only' ELSE r.restore_type END AS [Type], CONVERT(int, r.replace) AS [Replaced]
            FROM msdb.dbo.restorehistory AS r
            WHERE r.destination_database_name = \(name)
            ORDER BY r.restore_date DESC;
            """
    }

    static let azureBackups = """
        SELECT TOP (500) CASE backup_type WHEN 'D' THEN N'Full' WHEN 'I' THEN N'Differential' WHEN 'L' THEN N'Log' ELSE backup_type END AS [Type],
               \(time("backup_start_date")) AS [Started], \(time("backup_finish_date")) AS [Finished], CONVERT(int, in_retention) AS [In retention]
        FROM sys.dm_database_backups
        ORDER BY backup_start_date DESC
        """
}

/// The standard reports: each run reads SQL Server’s views on the session’s pooled connections and comes back as tables
/// with the charts that draw them. Server reports read the whole server (on Azure SQL Database, the database’s own
/// views); database reports read one database.
public enum SQLServerReports {
    typealias Admin = SQLServerServerAdmin
    typealias Queries = SQLServerReportQueries

    /// The reports of a scope this server can make, in menu order.
    public static func reports(for scope: SQLServerReportScope, server: SQLServerServerInfo) -> [SQLServerReport] {
        SQLServerReport.allCases.filter { $0.scope == scope && $0.unavailableReason(server: server) == nil }
    }

    /// Makes a report: for a database report, `database` names the database (the session’s default when nil). Throws a
    /// sentence when the report isn’t available here or a permission is missing.
    public static func run(_ report: SQLServerReport, database: String? = nil, session: any SQLServerSession) async throws -> SQLServerReportResult {
        try Admin.require(report.unavailableReason(server: session.server))
        let server = session.server
        let refusal = Admin.stateRefusal("Making the \(report.title) report", server: server)
        let target = database ?? session.defaultDatabase
        let home = report.scope == .database ? target : session.defaultDatabase
        func sets(_ sql: String, in place: String? = nil) async throws -> [RelationalResult] {
            try await Admin.results(sql, in: place ?? home, session: session, refusal: refusal).filter(\.hasResultSet)
        }
        var result = SQLServerReportResult(report: report, database: report.scope == .database ? target : nil)
        let restartNote = "These numbers start again whenever SQL Server restarts, and a query leaves them when its plan is evicted."
        switch report {
        case .serverDashboard:
            let tables = try await sets(Queries.dashboard)
            result.sections.append(SQLServerReportSection(title: "Server", table: tables.first ?? RelationalResult()))
            result.sections.append(try await changedSettings(session: session))
            result.sections.append(SQLServerReportSection(title: "Processor time by database", table: tables.dropFirst().first ?? RelationalResult(),
                                                          chart: SQLServerReportChart(kind: .bar, labelColumn: "Database", valueColumns: ["CPU (ms)"]),
                                                          note: restartNote))
        case .memoryConsumption:
            let tables = try await sets(Queries.memory)
            let titles = ["SQL Server’s memory", "The computer’s memory", "Memory by clerk", "Buffer pool and memory counters"]
            for (index, title) in titles.enumerated() {
                let chart = index == 2 ? SQLServerReportChart(kind: .pie, labelColumn: "Clerk", valueColumns: ["Memory (MB)"]) : nil
                result.sections.append(SQLServerReportSection(title: title, table: index < tables.count ? tables[index] : RelationalResult(), chart: chart))
            }
        case .blockingTransactions:
            result.sections.append(SQLServerReportSection(title: "Waiting sessions", table: try await sets(Queries.blocking).first ?? RelationalResult()))
        case .topTransactionsByAge:
            result.sections.append(SQLServerReportSection(title: "Open transactions", table: try await sets(Queries.transactions).first ?? RelationalResult()))
        case .topQueriesByAverageCPU, .topQueriesByAverageIO, .topQueriesByTotalCPU, .topQueriesByTotalIO:
            let (order, column): (String, String)
            switch report {
            case .topQueriesByAverageCPU: (order, column) = ("avg_cpu_ms", "Average CPU (ms)")
            case .topQueriesByAverageIO: (order, column) = ("avg_io", "Average I/O")
            case .topQueriesByTotalCPU: (order, column) = ("worker_us", "Total CPU (ms)")
            default: (order, column) = ("io", "Total I/O")
            }
            result.sections.append(SQLServerReportSection(title: "Queries", table: try await sets(Queries.topQueries(orderedBy: order)).first ?? RelationalResult(),
                                                          chart: SQLServerReportChart(kind: .bar, labelColumn: "Query hash", valueColumns: [column]),
                                                          note: restartNote))
        case .objectExecutionStatistics:
            result.sections.append(SQLServerReportSection(title: "Procedures, triggers and functions", table: try await sets(Queries.objects).first ?? RelationalResult(),
                                                          chart: SQLServerReportChart(kind: .bar, labelColumn: "Object", valueColumns: ["Total CPU (ms)"]),
                                                          note: restartNote))
        case .schemaChangesHistory:
            let tables = try await Admin.results(Queries.schemaChanges(database: target), in: session.defaultDatabase, session: session,
                                                 refusal: Admin.refusal("Reading the default trace", needs: "ALTER TRACE")).filter(\.hasResultSet)
            let note = tables.isEmpty ? "The default trace is off on this server, so schema changes aren’t recorded." : "The default trace keeps only its last five files."
            result.sections.append(SQLServerReportSection(title: "Objects made, changed and dropped", table: tables.first ?? RelationalResult(), note: note))
        case .diskUsage:
            let tables = try await sets(Queries.diskUsage)
            result.sections.append(SQLServerReportSection(title: "Files", table: tables.first ?? RelationalResult(),
                                                          chart: SQLServerReportChart(kind: .bar, labelColumn: "File type", valueColumns: ["Allocated (MB)", "Used (MB)"])))
            result.sections.append(SQLServerReportSection(title: "Space by use", table: tables.count > 1 ? tables[1] : RelationalResult(),
                                                          chart: SQLServerReportChart(kind: .pie, labelColumn: "Use", valueColumns: ["MB"])))
            result.sections.append(SQLServerReportSection(title: "Log", table: tables.count > 2 ? tables[2] : RelationalResult()))
        case .diskUsageByTopTables:
            result.sections.append(SQLServerReportSection(title: "Tables", table: try await sets(Queries.topTables).first ?? RelationalResult(),
                                                          chart: SQLServerReportChart(kind: .bar, labelColumn: "Table", valueColumns: ["Data (KB)", "Indexes (KB)", "Unused (KB)"])))
        case .indexUsageStatistics:
            result.sections.append(SQLServerReportSection(title: "Indexes", table: try await sets(Queries.indexUsage).first ?? RelationalResult(),
                                                          note: "Counts start again whenever SQL Server restarts or the database goes offline."))
        case .indexPhysicalStatistics:
            let indexes = try await SQLServerHealth.indexFragmentation(in: target, session: session)
            result.sections.append(SQLServerReportSection(title: "Indexes", table: fragmentationTable(indexes),
                                                          note: "Read in LIMITED mode, which leaves page density out; Index Health reads more."))
        case .backupAndRestoreEvents:
            if server.isAzureSQLDatabase {
                result.sections.append(SQLServerReportSection(title: "Backups", table: try await sets(Queries.azureBackups).first ?? RelationalResult()))
                result.notes.append("Azure SQL Database backs itself up; its times are UTC.")
            } else {
                let tables = try await sets(Queries.backups(database: target), in: session.defaultDatabase)
                let titles = ["Backups", "By kind", "Restores"]
                for (index, title) in titles.enumerated() {
                    let chart = index == 1 ? SQLServerReportChart(kind: .bar, labelColumn: "Type", valueColumns: ["Average seconds"]) : nil
                    result.sections.append(SQLServerReportSection(title: title, table: index < tables.count ? tables[index] : RelationalResult(), chart: chart))
                }
                result.notes.append("Failed backups aren’t in msdb’s history; they’re in the error log.")
            }
        case .databaseConsistencyHistory:
            // The database as the server compares its name: “Shop” finds “shop” under the usual collations, and under a binary
            // one a database whose name differs only in how an accent is written is another.
            let records = try await SQLServerHealth.lastGoodIntegrityChecks(session: session).filter {
                RelationalDatabaseNames.areSame($0.database, target, kind: session.kind, dialect: session.dialect)
            }
            result.sections.append(SQLServerReportSection(title: "Last good check", table: textTable(["Database", "Last good check (UTC)"],
                                                                                                     records.map { [$0.database, $0.lastGoodCheck.map(Admin.isoText) ?? "Never"] })))
            if SQLServerErrorLog.unavailableReason(server: server) == nil {
                do {
                    let entries = try await SQLServerErrorLog.integrityCheckEntries(for: target, session: session)
                    result.sections.append(SQLServerReportSection(title: "Checks in the error log",
                                                                  table: textTable(["Time (UTC)", "Message"], entries.map { [Admin.isoText($0.date), $0.message] })))
                } catch {
                    result.notes.append(TaskFailure.reason(error))
                }
            }
        case .missingIndexes:
            let missing = try await SQLServerHealth.missingIndexes(in: server.isAzureSQLDatabase ? session.defaultDatabase : nil, session: session)
            result.sections.append(SQLServerReportSection(title: "Suggested indexes", table: missingIndexTable(missing),
                                                          note: "Suggestions with a score above 100,000 are worth a look; compare each with the table’s indexes first."))
        }
        return result
    }

    // MARK: Tables made here

    /// A table of text columns.
    static func textTable(_ columns: [String], _ rows: [RelationalRow]) -> RelationalResult {
        RelationalResult(columns: columns.map { RelationalColumn(name: $0, type: RelationalColumnType(name: "nvarchar(max)", category: .text)) }, rows: rows,
                         rowsAffected: rows.count)
    }

    /// Settings configured differently from SQL Server’s defaults, with their running values.
    static func changedSettings(session: any SQLServerSession) async throws -> SQLServerReportSection {
        let options = try await SQLServerServerProperties.configurationOptions(session: session)
        let rows: [RelationalRow] = options.filter { !$0.isDefault }.map { option in
            [option.name, String(option.value), String(option.valueInUse), option.defaultValue.map(String.init)]
        }
        return SQLServerReportSection(title: "Settings changed from their defaults", table: textTable(["Setting", "Configured", "Running", "Default"], rows))
    }

    static func fragmentationTable(_ indexes: [SQLServerIndexFragmentation]) -> RelationalResult {
        textTable(["Schema", "Table", "Index", "Kind", "Partition", "Fragmentation (%)", "Pages", "Recommendation", "Why"], indexes.map { item in
            [item.table.schema, item.table.name, item.index, item.kind, String(item.partition), SQLServerServerAdmin.decimal((item.fragmentationPercent * 10).rounded() / 10),
             String(item.pageCount), item.recommendation.rawValue.capitalized, item.reason]
        })
    }

    static func missingIndexTable(_ indexes: [SQLServerMissingIndex]) -> RelationalResult {
        textTable(["Database", "Table", "Equality", "Inequality", "Include", "Seeks", "Impact (%)", "Score", "Create statement"], indexes.map { item in
            [item.table.database, item.table.displayName, item.equalityColumns.joined(separator: ", "), item.inequalityColumns.joined(separator: ", "),
             item.includedColumns.joined(separator: ", "), String(item.userSeeks), SQLServerServerAdmin.decimal(item.averageImpact),
             SQLServerServerAdmin.decimal(item.score.rounded()), item.createStatement]
        })
    }
}
