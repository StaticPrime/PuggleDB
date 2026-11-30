import Foundation

/// Query Store in a database: its settings and state, the seven reports (top resource consuming, regressed, high
/// variation, overall resource consumption, forced plans, wait statistics, and a tracked query’s plans over time) with
/// a metric, a statistic and a time range, and plan forcing, hints and clean-up. Intervals combine as Query Store’s own
/// reports combine them: totals are averages times executions, averages are totals over executions, standard
/// deviations pool each interval’s. Times are UTC instants, which the app shows in the Mac’s zone.
public enum SQLServerQueryStore {
    /// Why Query Store hints aren’t available here, as a sentence; nil when they are (SQL Server 2022 and later, Azure).
    public static func hintsUnavailableReason(server: SQLServerServerInfo) -> String? {
        server.engineEdition.isCloud || server.majorVersion >= 16 ? nil : "Query Store hints need SQL Server 2022 or later."
    }

    // MARK: Settings

    /// Query Store’s settings and state in `database`.
    public static func status(in database: String, session: any SQLServerSession) async throws -> SQLServerQueryStoreStatus {
        let policy = session.server.majorVersion >= 15 || session.server.engineEdition.isCloud
        let policyColumns = policy ? """
            capture_policy_execution_count, capture_policy_total_compile_cpu_time_ms, capture_policy_total_execution_cpu_time_ms,
                   capture_policy_stale_threshold_hours,
            """ : ""
        let result = try await read("read Query Store’s settings", database: database, session: session) {
            """
            SELECT desired_state_desc, actual_state_desc, readonly_reason, current_storage_size_mb, max_storage_size_mb, flush_interval_seconds,
                   interval_length_minutes, stale_query_threshold_days, max_plans_per_query, query_capture_mode_desc, size_based_cleanup_mode_desc,
                   wait_stats_capture_mode_desc, \(policyColumns) actual_state_additional_info
            FROM sys.database_query_store_options
            """
        }
        guard let row = AdminDataRows(result).all.first else { throw SQLServerToolsError(.failed, "\(database) didn’t say how its Query Store is set.") }
        let capture = SQLServerQueryStoreSettings.CaptureMode(rawValue: row.string("query_capture_mode_desc")) ?? .auto
        let capturePolicy = policy && row.int("capture_policy_execution_count") != nil
            ? SQLServerQueryStoreSettings.CapturePolicy(executionCount: row.int("capture_policy_execution_count") ?? 30,
                                                        staleThresholdHours: row.int("capture_policy_stale_threshold_hours") ?? 24,
                                                        totalCompileCPUms: row.int("capture_policy_total_compile_cpu_time_ms") ?? 1000,
                                                        totalExecutionCPUms: row.int("capture_policy_total_execution_cpu_time_ms") ?? 100) : nil
        let settings = SQLServerQueryStoreSettings(
            mode: SQLServerQueryStoreSettings.Mode(rawValue: row.string("desired_state_desc")) ?? .off,
            flushIntervalMinutes: max((row.int("flush_interval_seconds") ?? 900) / 60, 1), intervalLengthMinutes: row.int("interval_length_minutes") ?? 60,
            maxSizeMB: row.int("max_storage_size_mb") ?? 1000, maxPlansPerQuery: row.int("max_plans_per_query") ?? 200, captureMode: capture,
            cleansUpBySize: row.string("size_based_cleanup_mode_desc").uppercased() != "OFF", staleQueryThresholdDays: row.int("stale_query_threshold_days") ?? 30,
            capturesWaitStatistics: row.string("wait_stats_capture_mode_desc").uppercased() != "OFF", capturePolicy: capture == .custom ? capturePolicy : nil)
        return SQLServerQueryStoreStatus(settings: settings, actualState: row.string("actual_state_desc"), readOnlyReason: row.int("readonly_reason") ?? 0,
                                         currentSizeMB: row.int("current_storage_size_mb") ?? 0, additionalInfo: row.nonEmpty("actual_state_additional_info"))
    }

    /// Why the server wouldn’t take `settings`, as sentences; empty when it would.
    public static func problems(_ settings: SQLServerQueryStoreSettings, server: SQLServerServerInfo) -> [String] {
        var problems: [String] = []
        if settings.mode == .off, server.isAzureSQLDatabase { problems.append("Query Store can’t be turned off in Azure SQL Database: make it read-only instead.") }
        guard settings.mode != .off else { return problems }
        if !SQLServerQueryStoreSettings.intervalLengths.contains(settings.intervalLengthMinutes) {
            problems.append("Statistics intervals can be 1, 5, 10, 15, 30 or 60 minutes, or a day.")
        }
        if settings.flushIntervalMinutes < 1 { problems.append("Write Query Store’s data to disk at least every minute.") }
        if settings.maxSizeMB < 1 { problems.append("Give Query Store at least 1 MB.") }
        if settings.maxPlansPerQuery < 1 { problems.append("Keep at least one plan per query.") }
        if settings.staleQueryThresholdDays < 1 { problems.append("Keep queries at least a day.") }
        if settings.captureMode == .custom {
            if !server.engineEdition.isCloud, server.majorVersion < 15 { problems.append("A custom capture policy needs SQL Server 2019 or later.") }
            if let policy = settings.capturePolicy, !(1...168).contains(policy.staleThresholdHours) {
                problems.append("A capture policy watches a query for 1 hour to 7 days.")
            }
        }
        return problems
    }

    /// `ALTER DATABASE [shop] SET QUERY_STORE = ON (…)` with every setting written out, or `= OFF`; `ALTER DATABASE
    /// CURRENT` on Azure SQL Database.
    public static func settingsSQL(_ settings: SQLServerQueryStoreSettings, database: String, server: SQLServerServerInfo) -> String {
        let target = "ALTER DATABASE " + (server.isAzureSQLDatabase ? "CURRENT" : AdminDataSQL.name(database))
        guard settings.mode != .off else { return target + " SET QUERY_STORE = OFF;" }
        var items = ["OPERATION_MODE = \(settings.mode.rawValue)", "DATA_FLUSH_INTERVAL_SECONDS = \(max(settings.flushIntervalMinutes, 1) * 60)",
                     "INTERVAL_LENGTH_MINUTES = \(settings.intervalLengthMinutes)", "MAX_STORAGE_SIZE_MB = \(max(settings.maxSizeMB, 1))",
                     "QUERY_CAPTURE_MODE = \(settings.captureMode.rawValue)", "SIZE_BASED_CLEANUP_MODE = \(settings.cleansUpBySize ? "AUTO" : "OFF")",
                     "CLEANUP_POLICY = (STALE_QUERY_THRESHOLD_DAYS = \(max(settings.staleQueryThresholdDays, 1)))", "MAX_PLANS_PER_QUERY = \(max(settings.maxPlansPerQuery, 1))",
                     "WAIT_STATS_CAPTURE_MODE = \(settings.capturesWaitStatistics ? "ON" : "OFF")"]
        if settings.captureMode == .custom {
            let policy = settings.capturePolicy ?? SQLServerQueryStoreSettings.CapturePolicy()
            items.append("QUERY_CAPTURE_POLICY = (EXECUTION_COUNT = \(policy.executionCount), STALE_CAPTURE_POLICY_THRESHOLD = \(policy.staleThresholdHours) HOURS, "
                         + "TOTAL_COMPILE_CPU_TIME_MS = \(policy.totalCompileCPUms), TOTAL_EXECUTION_CPU_TIME_MS = \(policy.totalExecutionCPUms))")
        }
        return target + " SET QUERY_STORE = ON (" + items.joined(separator: ", ") + ");"
    }

    /// `ALTER DATABASE [shop] SET QUERY_STORE CLEAR ALL;`: deletes everything Query Store collected.
    public static func purgeSQL(database: String, server: SQLServerServerInfo) -> String {
        "ALTER DATABASE " + (server.isAzureSQLDatabase ? "CURRENT" : AdminDataSQL.name(database)) + " SET QUERY_STORE CLEAR ALL;"
    }

    /// Applies `settings` (`settingsSQL`) after checking them.
    public static func apply(_ settings: SQLServerQueryStoreSettings, database: String, session: any SQLServerSession) async throws {
        if let problem = problems(settings, server: session.server).first { throw SQLServerToolsError(.invalid, problem) }
        try await run(settingsSQL(settings, database: database, server: session.server), in: database, action: "change Query Store’s settings", session: session)
    }

    /// Deletes everything Query Store collected in `database` (`purgeSQL`).
    public static func purge(database: String, session: any SQLServerSession) async throws {
        try await run(purgeSQL(database: database, server: session.server), in: database, action: "purge Query Store", session: session)
    }

    // MARK: Reports

    /// The queries that used the most of `metric` in `range` by `statistic`, most first.
    public static func topQueries(in database: String, metric: SQLServerQueryStoreMetric, statistic: SQLServerQueryStoreStatistic = .total,
                                  range: SQLServerQueryStoreTimeRange = .lastHour, limit: Int = 25, now: Date = Date(),
                                  session: any SQLServerSession) async throws -> [SQLServerQueryStoreQueryStats] {
        let source = Source(metric)
        let sql = queryStatsSQL(source, metric: metric, window: range.interval(now: now), order: source.expression(statistic, metric: metric), limit: limit)
        let result = try await read("read Query Store’s top queries", database: database, session: session) { sql }
        return queryStats(AdminDataRows(result), metric: metric, statistic: statistic)
    }

    /// The queries whose `metric` varied most in `range` (by pooled standard deviation), among those that ran more
    /// than once.
    public static func highVariationQueries(in database: String, metric: SQLServerQueryStoreMetric, range: SQLServerQueryStoreTimeRange = .lastHour,
                                            limit: Int = 25, now: Date = Date(), session: any SQLServerSession) async throws -> [SQLServerQueryStoreQueryStats] {
        let source = Source(metric)
        let sql = queryStatsSQL(source, metric: metric, window: range.interval(now: now), order: source.expression(.standardDeviation, metric: metric), limit: limit,
                                having: "SUM(CONVERT(float, \(source.count))) > 1")
        let result = try await read("read Query Store’s queries with high variation", database: database, session: session) { sql }
        return queryStats(AdminDataRows(result), metric: metric, statistic: .standardDeviation)
    }

    /// The queries whose `metric` got worse in `recent` against `history` by `statistic`, worst first: by the extra
    /// cost of the regression ((recent average − history average) × recent executions) for totals and averages, else by
    /// the difference. History may overlap the recent range, as Query Store’s report does by default.
    public static func regressedQueries(in database: String, metric: SQLServerQueryStoreMetric, statistic: SQLServerQueryStoreStatistic = .average,
                                        recent: SQLServerQueryStoreTimeRange = .lastHour, history: SQLServerQueryStoreTimeRange = .lastWeek,
                                        minimumExecutions: Int = 1, limit: Int = 25, now: Date = Date(),
                                        session: any SQLServerSession) async throws -> [SQLServerQueryStoreRegression] {
        let source = Source(metric)
        let value = source.expression(statistic, metric: metric)
        let average = source.expression(.average, metric: metric)
        func window(_ name: String, _ interval: DateInterval) -> String {
            """
            \(name) AS (
                SELECT p.query_id, SUM(CONVERT(float, \(source.count))) AS executions, \(value) AS value, \(average) AS average
                FROM \(source.from)
                JOIN sys.query_store_runtime_stats_interval AS rsi ON rsi.runtime_stats_interval_id = rs.runtime_stats_interval_id
                JOIN sys.query_store_plan AS p ON p.plan_id = rs.plan_id
                WHERE \(windowFilter(interval))
                GROUP BY p.query_id)
            """
        }
        let regression = metric != .executionCount && (statistic == .total || statistic == .average)
            ? "(recent.average - history.average) * recent.executions" : "recent.value - history.value"
        let sql = """
            WITH \(window("recent", recent.interval(now: now))),
            \(window("history", history.interval(now: now)))
            SELECT TOP (\(max(limit, 1))) q.query_id, \(objectName("q")) AS object_name, qt.query_sql_text, recent.value AS recent_value,
                   history.value AS history_value, recent.executions AS recent_executions, history.executions AS history_executions,
                   (SELECT COUNT(*) FROM sys.query_store_plan AS p2 WHERE p2.query_id = q.query_id) AS plan_count, \(regression) AS regression
            FROM recent
            JOIN history ON history.query_id = recent.query_id
            JOIN sys.query_store_query AS q ON q.query_id = recent.query_id
            JOIN sys.query_store_query_text AS qt ON qt.query_text_id = q.query_text_id
            WHERE recent.executions >= \(max(minimumExecutions, 0)) AND recent.value > history.value
            ORDER BY regression DESC
            """
        let result = try await read("read Query Store’s regressed queries", database: database, session: session) { sql }
        let scale = metric == .executionCount ? 1 : metric.scale
        return AdminDataRows(result).all.compactMap { row in
            guard let id = row.int64("query_id") else { return nil }
            return SQLServerQueryStoreRegression(queryID: id, objectName: row.nonEmpty("object_name"), text: row.string("query_sql_text"),
                                                 recentValue: (row.double("recent_value") ?? 0) * scale, historyValue: (row.double("history_value") ?? 0) * scale,
                                                 regression: (row.double("regression") ?? 0) * scale, recentExecutions: row.double("recent_executions") ?? 0,
                                                 historyExecutions: row.double("history_executions") ?? 0, planCount: row.int("plan_count") ?? 0)
        }
    }

    /// The database’s totals in each statistics interval of `range`, oldest first: executions, and the totals of
    /// duration, CPU time, CLR time, logical reads and writes, physical reads and rows. `buckets` groups them by hour,
    /// day or week in the Mac’s calendar.
    public static func intervals(in database: String, range: SQLServerQueryStoreTimeRange = .lastMonth, now: Date = Date(),
                                 session: any SQLServerSession) async throws -> [SQLServerQueryStoreInterval] {
        let metrics: [SQLServerQueryStoreMetric] = [.duration, .cpuTime, .clrTime, .logicalReads, .logicalWrites, .physicalReads, .rowCount]
        let totals = metrics.map { "SUM(CONVERT(float, rs.avg_\($0.column!)) * rs.count_executions) AS total_\($0.rawValue)" }.joined(separator: ",\n       ")
        let sql = """
            SELECT \(AdminDataSQL.utcMilliseconds("rsi.start_time")) AS start_ms, \(AdminDataSQL.utcMilliseconds("rsi.end_time")) AS end_ms,
                   SUM(CONVERT(float, rs.count_executions)) AS executions,
                   \(totals)
            FROM sys.query_store_runtime_stats AS rs
            JOIN sys.query_store_runtime_stats_interval AS rsi ON rsi.runtime_stats_interval_id = rs.runtime_stats_interval_id
            WHERE \(windowFilter(range.interval(now: now)))
            GROUP BY rsi.runtime_stats_interval_id, rsi.start_time, rsi.end_time
            ORDER BY rsi.start_time
            """
        let result = try await read("read Query Store’s resource use", database: database, session: session) { sql }
        return AdminDataRows(result).all.compactMap { row in
            guard let start = row.int64("start_ms"), let end = row.int64("end_ms") else { return nil }
            var values: [SQLServerQueryStoreMetric: Double] = [:]
            for metric in metrics { values[metric] = (row.double("total_" + metric.rawValue) ?? 0) * metric.scale }
            return SQLServerQueryStoreInterval(start: Date(timeIntervalSince1970: Double(start) / 1000), end: Date(timeIntervalSince1970: Double(end) / 1000),
                                               executions: row.double("executions") ?? 0, totals: values)
        }
    }

    /// Intervals added up into buckets of `component` (.hour, .day, .weekOfYear, .month) in `calendar`, oldest first.
    public static func buckets(_ intervals: [SQLServerQueryStoreInterval], by component: Calendar.Component, calendar: Calendar = .current) -> [SQLServerQueryStoreInterval] {
        var buckets: [Date: SQLServerQueryStoreInterval] = [:]
        for interval in intervals {
            guard let span = calendar.dateInterval(of: component, for: interval.start) else { continue }
            var bucket = buckets[span.start] ?? SQLServerQueryStoreInterval(start: span.start, end: span.end)
            bucket.executions += interval.executions
            for (metric, value) in interval.totals { bucket.totals[metric, default: 0] += value }
            buckets[span.start] = bucket
        }
        return buckets.values.sorted { $0.start < $1.start }
    }

    /// Every forced plan with its query and how forcing it has gone.
    public static func forcedPlans(in database: String, session: any SQLServerSession) async throws -> [SQLServerQueryStoreForcedPlan] {
        let result = try await read("read Query Store’s forced plans", database: database, session: session) {
            """
            SELECT \(planColumns), qt.query_sql_text, \(objectName("q")) AS object_name
            FROM sys.query_store_plan AS p
            JOIN sys.query_store_query AS q ON q.query_id = p.query_id
            JOIN sys.query_store_query_text AS qt ON qt.query_text_id = q.query_text_id
            WHERE p.is_forced_plan = 1
            ORDER BY p.query_id, p.plan_id
            """
        }
        return AdminDataRows(result).all.compactMap { row in
            plan(row).map { SQLServerQueryStoreForcedPlan(plan: $0, text: row.string("query_sql_text"), objectName: row.nonEmpty("object_name")) }
        }
    }

    /// Time spent waiting in `range`, by wait category, most first.
    public static func waitCategories(in database: String, range: SQLServerQueryStoreTimeRange = .lastHour, now: Date = Date(),
                                      session: any SQLServerSession) async throws -> [SQLServerQueryStoreWaitCategory] {
        let sql = """
            SELECT ws.wait_category, ws.wait_category_desc, SUM(CONVERT(float, ws.total_query_wait_time_ms)) AS total_ms,
                   MAX(CONVERT(float, ws.max_query_wait_time_ms)) AS max_ms,
                   SUM(CONVERT(float, ws.total_query_wait_time_ms)) / NULLIF(SUM(CONVERT(float, r.count_executions)), 0) AS avg_ms
            FROM sys.query_store_wait_stats AS ws
            JOIN sys.query_store_runtime_stats_interval AS rsi ON rsi.runtime_stats_interval_id = ws.runtime_stats_interval_id
            LEFT JOIN (SELECT plan_id, runtime_stats_interval_id, execution_type, SUM(count_executions) AS count_executions
                       FROM sys.query_store_runtime_stats GROUP BY plan_id, runtime_stats_interval_id, execution_type) AS r
                   ON r.plan_id = ws.plan_id AND r.runtime_stats_interval_id = ws.runtime_stats_interval_id AND r.execution_type = ws.execution_type
            WHERE \(windowFilter(range.interval(now: now)))
            GROUP BY ws.wait_category, ws.wait_category_desc
            ORDER BY total_ms DESC
            """
        let result = try await read("read Query Store’s wait statistics", database: database, session: session) { sql }
        return AdminDataRows(result).all.compactMap { row in
            guard let category = row.int("wait_category") else { return nil }
            return SQLServerQueryStoreWaitCategory(category: category, name: row.string("wait_category_desc"), totalMS: row.double("total_ms") ?? 0,
                                                   averageMS: row.double("avg_ms") ?? 0, maximumMS: row.double("max_ms") ?? 0)
        }
    }

    /// The queries that waited most in one category in `range`, by total wait.
    public static func queries(waitingIn category: Int, in database: String, range: SQLServerQueryStoreTimeRange = .lastHour, limit: Int = 25,
                               now: Date = Date(), session: any SQLServerSession) async throws -> [SQLServerQueryStoreQueryStats] {
        let source = Source(.waitTime, category: category)
        let sql = queryStatsSQL(source, metric: .waitTime, window: range.interval(now: now), order: source.expression(.total, metric: .waitTime), limit: limit)
        let result = try await read("read the queries that waited", database: database, session: session) { sql }
        return queryStats(AdminDataRows(result), metric: .waitTime, statistic: .total)
    }

    /// A query’s plans over `range`: each plan’s `metric` in each statistics interval, oldest first, for the plan
    /// summary chart and the tracked query report.
    public static func planSummary(of queryID: Int64, in database: String, metric: SQLServerQueryStoreMetric = .duration,
                                   range: SQLServerQueryStoreTimeRange = .lastDay, now: Date = Date(),
                                   session: any SQLServerSession) async throws -> [SQLServerQueryStorePlanPoint] {
        let source = Source(metric)
        let sql = """
            SELECT rs.plan_id, \(AdminDataSQL.flag("p.is_forced_plan")) AS is_forced, \(AdminDataSQL.utcMilliseconds("rsi.start_time")) AS start_ms,
                   \(AdminDataSQL.utcMilliseconds("rsi.end_time")) AS end_ms,
                   CASE rs.execution_type WHEN 3 THEN N'Aborted' WHEN 4 THEN N'Exception' ELSE N'Regular' END AS execution_type,
                   SUM(CONVERT(float, \(source.count))) AS executions, \(source.expression(.average, metric: metric)) AS avg_value,
                   \(source.expression(.minimum, metric: metric)) AS min_value, \(source.expression(.maximum, metric: metric)) AS max_value,
                   \(source.expression(.standardDeviation, metric: metric)) AS stdev_value
            FROM \(source.from)
            JOIN sys.query_store_runtime_stats_interval AS rsi ON rsi.runtime_stats_interval_id = rs.runtime_stats_interval_id
            JOIN sys.query_store_plan AS p ON p.plan_id = rs.plan_id
            WHERE p.query_id = \(queryID) AND \(windowFilter(range.interval(now: now)))
            GROUP BY rs.plan_id, p.is_forced_plan, rsi.start_time, rsi.end_time, rs.execution_type
            ORDER BY rsi.start_time, rs.plan_id
            """
        let result = try await read("read the query’s plans over time", database: database, session: session) { sql }
        let scale = metric == .executionCount ? 1 : metric.scale
        return AdminDataRows(result).all.compactMap { row in
            guard let plan = row.int64("plan_id"), let start = row.int64("start_ms"), let end = row.int64("end_ms") else { return nil }
            return SQLServerQueryStorePlanPoint(planID: plan, isForced: row.flag("is_forced"), start: Date(timeIntervalSince1970: Double(start) / 1000),
                                                end: Date(timeIntervalSince1970: Double(end) / 1000), executionType: row.string("execution_type"),
                                                executions: row.double("executions") ?? 0, average: (row.double("avg_value") ?? 0) * scale,
                                                minimum: (row.double("min_value") ?? 0) * scale, maximum: (row.double("max_value") ?? 0) * scale,
                                                standardDeviation: (row.double("stdev_value") ?? 0) * scale)
        }
    }

    /// The plans Query Store keeps for a query, in plan order.
    public static func plans(of queryID: Int64, in database: String, session: any SQLServerSession) async throws -> [SQLServerQueryStorePlan] {
        let result = try await read("read the query’s plans", database: database, session: session) {
            "SELECT \(planColumns) FROM sys.query_store_plan AS p WHERE p.query_id = \(queryID) ORDER BY p.plan_id"
        }
        return AdminDataRows(result).all.compactMap(plan)
    }

    /// A plan’s showplan XML, as text (it can nest deeper than the xml type allows); nil when Query Store no longer has
    /// it.
    public static func planXML(_ planID: Int64, in database: String, session: any SQLServerSession) async throws -> String? {
        let result = try await read("read the plan", database: database, session: session) {
            "SELECT query_plan FROM sys.query_store_plan WHERE plan_id = \(planID)"
        }
        return AdminDataRows(result).all.first?.text("query_plan")
    }

    /// A query’s text; nil when Query Store no longer has it.
    public static func queryText(_ queryID: Int64, in database: String, session: any SQLServerSession) async throws -> String? {
        let result = try await read("read the query", database: database, session: session) {
            """
            SELECT qt.query_sql_text FROM sys.query_store_query AS q
            JOIN sys.query_store_query_text AS qt ON qt.query_text_id = q.query_text_id
            WHERE q.query_id = \(queryID)
            """
        }
        return AdminDataRows(result).all.first?.text("query_sql_text")
    }

    /// Queries whose text holds `text` (without regard to case, as the database compares), newest first: to find a
    /// query to track.
    public static func findQueries(containing text: String, in database: String, limit: Int = 50,
                                   session: any SQLServerSession) async throws -> [SQLServerQueryStoreQueryStats] {
        let pattern = "%" + text.replacingOccurrences(of: "[", with: "[[]").replacingOccurrences(of: "%", with: "[%]").replacingOccurrences(of: "_", with: "[_]") + "%"
        let result = try await read("search Query Store’s queries", database: database, session: session) {
            """
            SELECT TOP (\(max(limit, 1))) q.query_id, \(objectName("q")) AS object_name, qt.query_sql_text,
                   (SELECT COUNT(*) FROM sys.query_store_plan AS p WHERE p.query_id = q.query_id) AS plan_count,
                   \(AdminDataSQL.utcMilliseconds("q.last_execution_time")) AS last_run_ms
            FROM sys.query_store_query AS q
            JOIN sys.query_store_query_text AS qt ON qt.query_text_id = q.query_text_id
            WHERE qt.query_sql_text LIKE \(AdminDataSQL.literal(pattern))
            ORDER BY q.last_execution_time DESC
            """
        }
        return AdminDataRows(result).all.compactMap { row in
            guard let id = row.int64("query_id") else { return nil }
            return SQLServerQueryStoreQueryStats(queryID: id, objectName: row.nonEmpty("object_name"), text: row.string("query_sql_text"),
                                                 planCount: row.int("plan_count") ?? 0, lastRun: row.int64("last_run_ms").map { Date(timeIntervalSince1970: Double($0) / 1000) })
        }
    }

    // MARK: Actions

    /// `EXEC sys.sp_query_store_force_plan …`; on SQL Server 2022 and later (and Azure), optimized plan forcing can be
    /// turned off for the plan.
    public static func forcePlanSQL(query queryID: Int64, plan planID: Int64, disablesOptimizedForcing: Bool = false, server: SQLServerServerInfo? = nil) -> String {
        var arguments: [(String, AdminDataSQL.Argument)] = [("query_id", .raw(String(queryID))), ("plan_id", .raw(String(planID)))]
        let optimized = server.map { $0.engineEdition.isCloud || $0.majorVersion >= 16 } ?? true
        if disablesOptimizedForcing, optimized { arguments.append(("disable_optimized_plan_forcing", .flag(true))) }
        return AdminDataSQL.exec("sys.sp_query_store_force_plan", arguments)
    }

    /// `EXEC sys.sp_query_store_unforce_plan …`.
    public static func unforcePlanSQL(query queryID: Int64, plan planID: Int64) -> String {
        AdminDataSQL.exec("sys.sp_query_store_unforce_plan", [("query_id", .raw(String(queryID))), ("plan_id", .raw(String(planID)))])
    }

    /// `EXEC sys.sp_query_store_remove_query …`: forgets a query with its plans and statistics.
    public static func removeQuerySQL(_ queryID: Int64) -> String {
        AdminDataSQL.exec("sys.sp_query_store_remove_query", [("query_id", .raw(String(queryID)))])
    }

    /// `EXEC sys.sp_query_store_remove_plan …`.
    public static func removePlanSQL(_ planID: Int64) -> String {
        AdminDataSQL.exec("sys.sp_query_store_remove_plan", [("plan_id", .raw(String(planID)))])
    }

    /// `EXEC sys.sp_query_store_reset_exec_stats …`: clears one plan’s statistics.
    public static func resetStatisticsSQL(plan planID: Int64) -> String {
        AdminDataSQL.exec("sys.sp_query_store_reset_exec_stats", [("plan_id", .raw(String(planID)))])
    }

    /// `EXEC sys.sp_query_store_flush_db;`: writes what’s in memory to disk, before reading fresh numbers.
    public static func flushSQL() -> String {
        AdminDataSQL.exec("sys.sp_query_store_flush_db", [])
    }

    /// `EXEC sys.sp_query_store_set_hints …`: replaces a query’s hints with `hints` ("OPTION(RECOMPILE, MAXDOP 1)").
    public static func setHintsSQL(query queryID: Int64, hints: String) -> String {
        AdminDataSQL.exec("sys.sp_query_store_set_hints", [("query_id", .raw(String(queryID))), ("query_hints", .text(hints.trimmingCharacters(in: .whitespacesAndNewlines)))])
    }

    /// `EXEC sys.sp_query_store_clear_hints …`.
    public static func clearHintsSQL(query queryID: Int64) -> String {
        AdminDataSQL.exec("sys.sp_query_store_clear_hints", [("query_id", .raw(String(queryID)))])
    }

    /// Why hints text can’t be set, as a sentence; nil when it can be sent. It must be an OPTION clause with balanced
    /// parentheses; the server checks which hints it allows.
    public static func hintsProblem(_ hints: String) -> String? {
        let text = hints.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.uppercased().hasPrefix("OPTION"), text.dropFirst(6).trimmingCharacters(in: .whitespaces).hasPrefix("("), text.hasSuffix(")") else {
            return "Write the hints as an OPTION clause, such as OPTION(RECOMPILE, MAXDOP 1)."
        }
        var depth = 0
        var quoted = false
        for character in text {
            if character == "'" { quoted.toggle() }
            guard !quoted else { continue }
            if character == "(" { depth += 1 }
            if character == ")" { depth -= 1 }
            if depth < 0 { break }
        }
        return depth == 0 && !quoted ? nil : "The hints’ parentheses or quotes don’t match."
    }

    /// The hints set on queries, by query (SQL Server 2022 and later, Azure).
    public static func hints(in database: String, session: any SQLServerSession) async throws -> [SQLServerQueryStoreHint] {
        if let reason = hintsUnavailableReason(server: session.server) { throw SQLServerToolsError(.unavailable, reason) }
        let result = try await read("read Query Store’s hints", database: database, session: session) {
            """
            SELECT query_hint_id, query_id, query_hint_text, last_query_hint_failure_reason_desc, query_hint_failure_count, source_desc
            FROM sys.query_store_query_hints
            ORDER BY query_id, query_hint_id
            """
        }
        return AdminDataRows(result).all.compactMap { row in
            guard let id = row.int64("query_hint_id"), let query = row.int64("query_id") else { return nil }
            let reason = row.nonEmpty("last_query_hint_failure_reason_desc").flatMap { $0.uppercased() == "NONE" ? nil : $0 }
            return SQLServerQueryStoreHint(id: id, queryID: query, hints: row.string("query_hint_text"), failureCount: row.int("query_hint_failure_count") ?? 0,
                                           lastFailureReason: reason, source: row.nonEmpty("source_desc"))
        }
    }

    /// Runs one of the actions’ statements in `database`, turning the server’s refusal into a sentence about `action`.
    public static func run(_ sql: String, in database: String, action: String, session: any SQLServerSession) async throws {
        do {
            _ = try await session.execute(sql, parameters: [], in: database, options: RelationalExecuteOptions(timeout: .seconds(300)))
        } catch let error as any RelationalServerError where !error.isTimeout {
            throw AdminDataFailure.sentence(for: error.serverMessage, action: action, permission: "allowed to ALTER the database")
        }
    }

    // MARK: Pieces

    /// Where a metric’s numbers come from, and the expressions that sum them up.
    struct Source {
        let from: String
        let count: String
        let total: String
        let minimum: String
        let maximum: String
        let variance: String

        init(_ metric: SQLServerQueryStoreMetric, category: Int? = nil) {
            count = "rs.count_executions"
            if metric == .waitTime {
                let filter = category.map { "WHERE ws.wait_category = \($0)\n    " } ?? ""
                from = """
                    (SELECT ws.plan_id, ws.runtime_stats_interval_id, ws.execution_type, SUM(ws.total_query_wait_time_ms) AS total_wait,
                            MIN(ws.min_query_wait_time_ms) AS min_wait, MAX(ws.max_query_wait_time_ms) AS max_wait,
                            SUM(ws.stdev_query_wait_time_ms * ws.stdev_query_wait_time_ms) AS variance_wait, MAX(r.count_executions) AS count_executions
                     FROM sys.query_store_wait_stats AS ws
                     JOIN (SELECT plan_id, runtime_stats_interval_id, execution_type, SUM(count_executions) AS count_executions
                           FROM sys.query_store_runtime_stats GROUP BY plan_id, runtime_stats_interval_id, execution_type) AS r
                       ON r.plan_id = ws.plan_id AND r.runtime_stats_interval_id = ws.runtime_stats_interval_id AND r.execution_type = ws.execution_type
                     \(filter)GROUP BY ws.plan_id, ws.runtime_stats_interval_id, ws.execution_type) AS rs
                    """
                total = "rs.total_wait"
                minimum = "rs.min_wait"
                maximum = "rs.max_wait"
                variance = "rs.variance_wait"
            } else {
                let column = metric.column ?? "duration"
                from = "sys.query_store_runtime_stats AS rs"
                total = "rs.avg_\(column) * rs.count_executions"
                minimum = "rs.min_\(column)"
                maximum = "rs.max_\(column)"
                variance = "rs.stdev_\(column) * rs.stdev_\(column)"
            }
        }

        /// The statistic over the rows grouped: totals add averages times executions up, averages divide that by the
        /// executions, standard deviations pool each row’s. The execution count is counted.
        func expression(_ statistic: SQLServerQueryStoreStatistic, metric: SQLServerQueryStoreMetric) -> String {
            if metric == .executionCount {
                return switch statistic {
                case .total: "SUM(CONVERT(float, \(count)))"
                case .average: "AVG(CONVERT(float, \(count)))"
                case .minimum: "MIN(CONVERT(float, \(count)))"
                case .maximum: "MAX(CONVERT(float, \(count)))"
                case .standardDeviation: "ISNULL(STDEVP(CONVERT(float, \(count))), 0)"
                }
            }
            return switch statistic {
            case .total: "SUM(CONVERT(float, \(total)))"
            case .average: "SUM(CONVERT(float, \(total))) / NULLIF(SUM(CONVERT(float, \(count))), 0)"
            case .minimum: "MIN(CONVERT(float, \(minimum)))"
            case .maximum: "MAX(CONVERT(float, \(maximum)))"
            case .standardDeviation: "SQRT(SUM(CONVERT(float, \(variance)) * \(count)) / NULLIF(SUM(CONVERT(float, \(count))), 0))"
            }
        }
    }

    /// Intervals that overlap `window`.
    static func windowFilter(_ window: DateInterval) -> String {
        "rsi.end_time > \(AdminDataSQL.utcLiteral(window.start)) AND rsi.start_time < \(AdminDataSQL.utcLiteral(window.end))"
    }

    static func objectName(_ query: String) -> String {
        "OBJECT_SCHEMA_NAME(\(query).object_id) + N'.' + OBJECT_NAME(\(query).object_id)"
    }

    static let planColumns = """
        p.plan_id, p.query_id, \(AdminDataSQL.flag("p.is_forced_plan")) AS is_forced_plan, p.plan_forcing_type_desc, p.force_failure_count,
               p.last_force_failure_reason_desc, \(AdminDataSQL.flag("p.is_parallel_plan")) AS is_parallel_plan, p.compatibility_level,
               \(AdminDataSQL.utcMilliseconds("p.last_execution_time")) AS last_run_ms
        """

    static func queryStatsSQL(_ source: Source, metric: SQLServerQueryStoreMetric, window: DateInterval, order: String, limit: Int, having: String? = nil) -> String {
        """
        SELECT TOP (\(max(limit, 1))) q.query_id, \(objectName("q")) AS object_name, qt.query_sql_text,
               SUM(CONVERT(float, \(source.count))) AS executions, COUNT(DISTINCT rs.plan_id) AS plan_count,
               \(source.expression(.total, metric: metric)) AS total_value, \(source.expression(.average, metric: metric)) AS avg_value,
               \(source.expression(.minimum, metric: metric)) AS min_value, \(source.expression(.maximum, metric: metric)) AS max_value,
               \(source.expression(.standardDeviation, metric: metric)) AS stdev_value, \(AdminDataSQL.utcMilliseconds("MAX(rsi.end_time)")) AS last_run_ms
        FROM \(source.from)
        JOIN sys.query_store_runtime_stats_interval AS rsi ON rsi.runtime_stats_interval_id = rs.runtime_stats_interval_id
        JOIN sys.query_store_plan AS p ON p.plan_id = rs.plan_id
        JOIN sys.query_store_query AS q ON q.query_id = p.query_id
        JOIN sys.query_store_query_text AS qt ON qt.query_text_id = q.query_text_id
        WHERE \(windowFilter(window))
        GROUP BY q.query_id, q.object_id, qt.query_sql_text\(having.map { "\nHAVING " + $0 } ?? "")
        ORDER BY \(order) DESC
        """
    }

    static func queryStats(_ rows: AdminDataRows, metric: SQLServerQueryStoreMetric, statistic: SQLServerQueryStoreStatistic) -> [SQLServerQueryStoreQueryStats] {
        let scale = metric == .executionCount ? 1 : metric.scale
        return rows.all.compactMap { row in
            guard let id = row.int64("query_id") else { return nil }
            let values: [SQLServerQueryStoreStatistic: Double] = [
                .total: (row.double("total_value") ?? 0) * scale, .average: (row.double("avg_value") ?? 0) * scale, .minimum: (row.double("min_value") ?? 0) * scale,
                .maximum: (row.double("max_value") ?? 0) * scale, .standardDeviation: (row.double("stdev_value") ?? 0) * scale,
            ]
            return SQLServerQueryStoreQueryStats(queryID: id, objectName: row.nonEmpty("object_name"), text: row.string("query_sql_text"),
                                                 executions: row.double("executions") ?? 0, planCount: row.int("plan_count") ?? 1, value: values[statistic] ?? 0,
                                                 total: values[.total] ?? 0, average: values[.average] ?? 0, minimum: values[.minimum] ?? 0,
                                                 maximum: values[.maximum] ?? 0, standardDeviation: values[.standardDeviation] ?? 0,
                                                 lastRun: row.int64("last_run_ms").map { Date(timeIntervalSince1970: Double($0) / 1000) })
        }
    }

    static func plan(_ row: AdminDataRow) -> SQLServerQueryStorePlan? {
        guard let id = row.int64("plan_id"), let query = row.int64("query_id") else { return nil }
        let forced = row.flag("is_forced_plan")
        let reason = row.nonEmpty("last_force_failure_reason_desc").flatMap { $0.uppercased() == "NONE" ? nil : $0 }
        return SQLServerQueryStorePlan(planID: id, queryID: query, isForced: forced,
                                       forcingType: forced ? row.nonEmpty("plan_forcing_type_desc").flatMap { $0.uppercased() == "NONE" ? nil : $0 } : nil,
                                       forceFailureCount: row.int("force_failure_count") ?? 0, lastForceFailureReason: reason, isParallel: row.flag("is_parallel_plan"),
                                       compatibilityLevel: row.int("compatibility_level"),
                                       lastRun: row.int64("last_run_ms").map { Date(timeIntervalSince1970: Double($0) / 1000) })
    }

    /// Reads in `database`, with Query Store’s refusals in a sentence; Query Store being off reads as empty.
    static func read(_ action: String, database: String, session: any SQLServerSession, _ sql: () -> String) async throws -> RelationalResult {
        let text = sql()
        return try await AdminDataFailure.explaining(action, permission: "allowed VIEW DATABASE STATE in the database") {
            try await session.query(text, in: database)
        }
    }
}
