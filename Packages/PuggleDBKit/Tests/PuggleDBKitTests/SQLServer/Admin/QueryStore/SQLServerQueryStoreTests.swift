import Foundation
import Testing
@testable import PuggleDBKit

/// Query Store: settings both ways with read-only reasons in words, every report’s SQL and rows in display units with
/// UTC times, buckets in the Mac’s calendar, plan forcing, hints and clean-up.
@Suite("SQL Server Query Store", .timeLimit(.minutes(1)))
struct SQLServerQueryStoreTests {
    private static let now = AdminDataTest.utc("2026-11-29T15:00:00Z")

    // MARK: Settings

    @Test("Settings read back with the capture policy only where the server has one, and a read-only reason in plain words: catches “readonly_reason 65536” shown raw")
    func status() async throws {
        let session = AdminDataTest.session([("sys.database_query_store_options", AdminDataTest.table([[
            "desired_state_desc": "READ_WRITE", "actual_state_desc": "READ_ONLY", "readonly_reason": "65536", "current_storage_size_mb": "1000",
            "max_storage_size_mb": "1000", "flush_interval_seconds": "900", "interval_length_minutes": "60", "stale_query_threshold_days": "30",
            "max_plans_per_query": "200", "query_capture_mode_desc": "CUSTOM", "size_based_cleanup_mode_desc": "AUTO", "wait_stats_capture_mode_desc": "ON",
            "capture_policy_execution_count": "30", "capture_policy_total_compile_cpu_time_ms": "1000", "capture_policy_total_execution_cpu_time_ms": "100",
            "capture_policy_stale_threshold_hours": "24", "actual_state_additional_info": "",
        ]]))])
        let status = try await SQLServerQueryStore.status(in: "shop", session: session)
        #expect(status.settings == SQLServerQueryStoreSettings(captureMode: .custom, capturePolicy: .init()) && !status.isCollecting)
        #expect(status.readOnlyReasons == ["Query Store reached its maximum size: raise Max Size, or purge its data."] && status.additionalInfo == nil)
        #expect(session.calls[0].database == "shop" && session.sentSQL[0].contains("capture_policy_execution_count"))
        let old = AdminDataTest.session(server: AdminDataTest.sql2017, [("sys.database_query_store_options", AdminDataTest.table([[
            "desired_state_desc": "OFF", "actual_state_desc": "OFF", "readonly_reason": "0", "current_storage_size_mb": "0", "max_storage_size_mb": "100",
            "flush_interval_seconds": "900", "interval_length_minutes": "60", "stale_query_threshold_days": "30", "max_plans_per_query": "200",
            "query_capture_mode_desc": "ALL", "size_based_cleanup_mode_desc": "OFF", "wait_stats_capture_mode_desc": "OFF", "actual_state_additional_info": nil,
        ]]))])
        let off = try await SQLServerQueryStore.status(in: "shop", session: old)
        #expect(off.settings.mode == .off && !off.settings.cleansUpBySize && !off.settings.capturesWaitStatistics && off.readOnlyReasons.isEmpty)
        #expect(!old.sentSQL[0].contains("capture_policy"))
    }

    @Test("Settings are written out whole, a custom policy with its thresholds, CURRENT on Azure, and off and purge each as one statement: catches a setting the sheet changed but never sent")
    func settingsSQL() {
        let custom = SQLServerQueryStoreSettings(mode: .readOnly, flushIntervalMinutes: 5, intervalLengthMinutes: 15, maxSizeMB: 2048, maxPlansPerQuery: 50,
                                                 captureMode: .custom, cleansUpBySize: false, staleQueryThresholdDays: 7, capturesWaitStatistics: false,
                                                 capturePolicy: .init(executionCount: 10, staleThresholdHours: 12, totalCompileCPUms: 500, totalExecutionCPUms: 50))
        #expect(SQLServerQueryStore.settingsSQL(custom, database: "shop", server: AdminDataTest.sql2022) == "ALTER DATABASE [shop] SET QUERY_STORE = ON (OPERATION_MODE = READ_ONLY, DATA_FLUSH_INTERVAL_SECONDS = 300, INTERVAL_LENGTH_MINUTES = 15, MAX_STORAGE_SIZE_MB = 2048, QUERY_CAPTURE_MODE = CUSTOM, SIZE_BASED_CLEANUP_MODE = OFF, CLEANUP_POLICY = (STALE_QUERY_THRESHOLD_DAYS = 7), MAX_PLANS_PER_QUERY = 50, WAIT_STATS_CAPTURE_MODE = OFF, QUERY_CAPTURE_POLICY = (EXECUTION_COUNT = 10, STALE_CAPTURE_POLICY_THRESHOLD = 12 HOURS, TOTAL_COMPILE_CPU_TIME_MS = 500, TOTAL_EXECUTION_CPU_TIME_MS = 50));")
        #expect(SQLServerQueryStore.settingsSQL(SQLServerQueryStoreSettings(), database: "shop", server: AdminDataTest.azure).hasPrefix("ALTER DATABASE CURRENT SET QUERY_STORE = ON (OPERATION_MODE = READ_WRITE"))
        #expect(SQLServerQueryStore.settingsSQL(SQLServerQueryStoreSettings(mode: .off), database: "sh]op", server: AdminDataTest.sql2022) == "ALTER DATABASE [sh]]op] SET QUERY_STORE = OFF;")
        #expect(SQLServerQueryStore.purgeSQL(database: "shop", server: AdminDataTest.sql2022) == "ALTER DATABASE [shop] SET QUERY_STORE CLEAR ALL;")
    }

    @Test("What the server wouldn’t take is said before sending: catches Query Store turned off in Azure SQL Database and a 20-minute interval")
    func problems() async {
        #expect(SQLServerQueryStore.problems(SQLServerQueryStoreSettings(), server: AdminDataTest.sql2022).isEmpty)
        #expect(SQLServerQueryStore.problems(SQLServerQueryStoreSettings(mode: .off), server: AdminDataTest.azure).first?.contains("read-only instead") == true)
        #expect(SQLServerQueryStore.problems(SQLServerQueryStoreSettings(intervalLengthMinutes: 20), server: AdminDataTest.sql2022).first?.hasPrefix("Statistics intervals") == true)
        #expect(SQLServerQueryStore.problems(SQLServerQueryStoreSettings(captureMode: .custom), server: AdminDataTest.sql2017) == ["A custom capture policy needs SQL Server 2019 or later."])
        #expect(SQLServerQueryStore.problems(SQLServerQueryStoreSettings(captureMode: .custom, capturePolicy: .init(staleThresholdHours: 200)), server: AdminDataTest.sql2022)
            == ["A capture policy watches a query for 1 hour to 7 days."])
        let session = AdminDataTest.session(server: AdminDataTest.azure)
        await #expect(throws: SQLServerToolsError.self) { try await SQLServerQueryStore.apply(SQLServerQueryStoreSettings(mode: .off), database: "shop", session: session) }
        #expect(session.sentSQL.isEmpty)
    }

    // MARK: Reports

    private static let statsColumns = ["query_id", "object_name", "query_sql_text", "executions", "plan_count", "total_value", "avg_value", "min_value", "max_value",
                                       "stdev_value", "last_run_ms"]

    @Test("Top queries sum a metric over the range’s intervals, ordered by the statistic chosen, with values in milliseconds and kilobytes: catches microseconds shown as milliseconds")
    func topQueries() async throws {
        let session = AdminDataTest.session([("TOP (10) q.query_id", AdminDataTest.rows(Self.statsColumns, [
            ["48", "dbo.usp_orders", "SELECT * FROM orders", "120", "2", "6000000", "50000", "1000", "900000", "2500", "1795964400000"],
        ]))])
        let rows = try await SQLServerQueryStore.topQueries(in: "shop", metric: .duration, statistic: .average, range: .lastDay, limit: 10, now: Self.now, session: session)
        let row = try #require(rows.first)
        #expect(row.queryID == 48 && row.objectName == "dbo.usp_orders" && row.executions == 120 && row.planCount == 2)
        #expect(row.value == 50 && row.total == 6000 && row.minimum == 1 && row.maximum == 900 && row.standardDeviation == 2.5)
        #expect(row.lastRun == AdminDataTest.utc("2026-11-29T15:00:00Z"))
        let sql = session.sentSQL[0]
        #expect(sql.contains("SUM(CONVERT(float, rs.avg_duration * rs.count_executions)) / NULLIF(SUM(CONVERT(float, rs.count_executions)), 0) AS avg_value"))
        #expect(sql.contains("SQRT(SUM(CONVERT(float, rs.stdev_duration * rs.stdev_duration) * rs.count_executions) / NULLIF(SUM(CONVERT(float, rs.count_executions)), 0)) AS stdev_value"))
        #expect(sql.contains("rsi.end_time > CONVERT(datetimeoffset(3), N'2026-11-28 15:00:00.000 +00:00') AND rsi.start_time < CONVERT(datetimeoffset(3), N'2026-11-29 15:00:00.000 +00:00')"))
        #expect(sql.hasSuffix("ORDER BY SUM(CONVERT(float, rs.avg_duration * rs.count_executions)) / NULLIF(SUM(CONVERT(float, rs.count_executions)), 0) DESC"))
        let reads = AdminDataTest.session([("TOP (25) q.query_id", AdminDataTest.rows(Self.statsColumns, [["1", nil, "x", "1", "1", "10", "10", "10", "10", "0", nil]]))])
        let pages = try await SQLServerQueryStore.topQueries(in: "shop", metric: .logicalReads, now: Self.now, session: reads)
        #expect(pages.first?.total == 80 && pages.first?.objectName == nil && reads.sentSQL[0].contains("rs.avg_logical_io_reads"))
    }

    @Test("High variation orders by pooled standard deviation among queries run more than once, and execution counts are counted: catches a single run topping the variation report")
    func highVariationAndCounts() async throws {
        let session = AdminDataTest.session([("TOP (25) q.query_id", AdminDataTest.rows(Self.statsColumns, []))])
        _ = try await SQLServerQueryStore.highVariationQueries(in: "shop", metric: .cpuTime, now: Self.now, session: session)
        #expect(session.sentSQL[0].contains("HAVING SUM(CONVERT(float, rs.count_executions)) > 1") && session.sentSQL[0].contains("ORDER BY SQRT("))
        let counts = AdminDataTest.session([("TOP (25) q.query_id", AdminDataTest.rows(Self.statsColumns, [["2", nil, "y", "40", "1", "40", "4", "1", "9", "2", nil]]))])
        let rows = try await SQLServerQueryStore.topQueries(in: "shop", metric: .executionCount, now: Self.now, session: counts)
        #expect(rows.first?.value == 40 && counts.sentSQL[0].contains("AVG(CONVERT(float, rs.count_executions)) AS avg_value"))
    }

    @Test("Regressed queries compare recent and history windows and rank by the regression’s extra cost: catches a query that improved shown as regressed")
    func regressed() async throws {
        let session = AdminDataTest.session([("WITH recent AS", AdminDataTest.rows(
            ["query_id", "object_name", "query_sql_text", "recent_value", "history_value", "recent_executions", "history_executions", "plan_count", "regression"],
            [["9", nil, "SELECT 9", "30000", "10000", "100", "1000", "3", "2000000"]]))])
        let rows = try await SQLServerQueryStore.regressedQueries(in: "shop", metric: .duration, recent: .lastHour, history: .lastWeek, minimumExecutions: 5,
                                                                  now: Self.now, session: session)
        #expect(rows == [SQLServerQueryStoreRegression(queryID: 9, text: "SELECT 9", recentValue: 30, historyValue: 10, regression: 2000, recentExecutions: 100,
                                                       historyExecutions: 1000, planCount: 3)])
        let sql = session.sentSQL[0]
        #expect(sql.contains("(recent.average - history.average) * recent.executions AS regression") && sql.contains("WHERE recent.executions >= 5 AND recent.value > history.value"))
        #expect(sql.contains("N'2026-11-22 15:00:00.000 +00:00'") && sql.contains("N'2026-11-29 14:00:00.000 +00:00'"))
        let peaks = AdminDataTest.session([("WITH recent AS", AdminDataTest.rows(["query_id"], []))])
        _ = try await SQLServerQueryStore.regressedQueries(in: "shop", metric: .duration, statistic: .maximum, now: Self.now, session: peaks)
        #expect(peaks.sentSQL[0].contains("recent.value - history.value AS regression"))
    }

    @Test("Overall resource use reads each interval’s totals in display units, and buckets add them up by day in the Mac’s calendar: catches a day bucketed in UTC")
    func intervalsAndBuckets() async throws {
        let session = AdminDataTest.session([("total_duration", AdminDataTest.table([
            ["start_ms": "1795960800000", "end_ms": "1795964400000", "executions": "10", "total_duration": "5000000", "total_cpuTime": "2000000", "total_clrTime": "0",
             "total_logicalReads": "100", "total_logicalWrites": "10", "total_physicalReads": "1", "total_rowCount": "50"],
            ["start_ms": "1795964400000", "end_ms": "1795968000000", "executions": "5", "total_duration": "1000000", "total_cpuTime": "0", "total_clrTime": "0",
             "total_logicalReads": "0", "total_logicalWrites": "0", "total_physicalReads": "0", "total_rowCount": "5"],
        ]))])
        let intervals = try await SQLServerQueryStore.intervals(in: "shop", range: .lastDay, now: Self.now, session: session)
        #expect(intervals.count == 2 && intervals[0].start == AdminDataTest.utc("2026-11-29T14:00:00Z") && intervals[0].totals[.duration] == 5000)
        #expect(intervals[0].totals[.logicalReads] == 800 && intervals[0].totals[.rowCount] == 50 && intervals[0].executions == 10)
        let days = SQLServerQueryStore.buckets(intervals, by: .day, calendar: TaskTest.newYork)
        #expect(days.count == 1 && days[0].executions == 15 && days[0].totals[.duration] == 6000 && days[0].start == AdminDataTest.utc("2026-11-29T05:00:00Z"))
        let tokyo = SQLServerQueryStore.buckets(intervals, by: .day, calendar: TaskTest.calendar("Asia/Tokyo"))
        #expect(tokyo.map(\.start) == [AdminDataTest.utc("2026-11-28T15:00:00Z"), AdminDataTest.utc("2026-11-29T15:00:00Z")])
        #expect(SQLServerQueryStore.buckets(intervals, by: .hour, calendar: TaskTest.newYork).count == 2)
    }

    @Test("Forced plans read how forcing went, failures included: catches a plan that silently stopped being forced")
    func forcedPlans() async throws {
        let session = AdminDataTest.session([("WHERE p.is_forced_plan = 1", AdminDataTest.table([[
            "plan_id": "49", "query_id": "48", "is_forced_plan": "1", "plan_forcing_type_desc": "MANUAL", "force_failure_count": "2",
            "last_force_failure_reason_desc": "NO_INDEX", "is_parallel_plan": "0", "compatibility_level": "160", "last_run_ms": "1795964400000",
            "query_sql_text": "SELECT * FROM orders WHERE id = @id", "object_name": nil,
        ]]))])
        let plan = try #require(try await SQLServerQueryStore.forcedPlans(in: "shop", session: session).first)
        #expect(plan.plan == SQLServerQueryStorePlan(planID: 49, queryID: 48, isForced: true, forcingType: "MANUAL", forceFailureCount: 2, lastForceFailureReason: "NO_INDEX",
                                                     compatibilityLevel: 160, lastRun: AdminDataTest.utc("2026-11-29T15:00:00Z")))
        #expect(plan.text == "SELECT * FROM orders WHERE id = @id")
    }

    @Test("Waits read by category with their average per execution, and a category’s queries come from its own waits: catches every category’s waits counted for one")
    func waits() async throws {
        let session = AdminDataTest.session([
            ("GROUP BY ws.wait_category, ws.wait_category_desc", AdminDataTest.table([["wait_category": "3", "wait_category_desc": "Lock", "total_ms": "9000",
                                                                                        "max_ms": "5000", "avg_ms": "90"]])),
            ("WHERE ws.wait_category = 3", AdminDataTest.rows(Self.statsColumns, [["7", nil, "UPDATE orders SET x = 1", "100", "1", "9000", "90", "1", "5000", "40", nil]])),
        ])
        let categories = try await SQLServerQueryStore.waitCategories(in: "shop", now: Self.now, session: session)
        #expect(categories == [SQLServerQueryStoreWaitCategory(category: 3, name: "Lock", totalMS: 9000, averageMS: 90, maximumMS: 5000)])
        let queries = try await SQLServerQueryStore.queries(waitingIn: 3, in: "shop", now: Self.now, session: session)
        #expect(queries.first?.total == 9000 && session.sentSQL[1].contains("SUM(ws.stdev_query_wait_time_ms * ws.stdev_query_wait_time_ms) AS variance_wait"))
    }

    @Test("A query’s plan summary reads each plan’s metric per interval, its plans their forcing, and plan XML and text whole: catches two plans’ points merged")
    func planSummaryAndPlans() async throws {
        let session = AdminDataTest.session([
            ("GROUP BY rs.plan_id, p.is_forced_plan", AdminDataTest.table([
                ["plan_id": "49", "is_forced": "1", "start_ms": "1795960800000", "end_ms": "1795964400000", "execution_type": "Regular", "executions": "3",
                 "avg_value": "2000", "min_value": "1000", "max_value": "3000", "stdev_value": "500"],
                ["plan_id": "50", "is_forced": "0", "start_ms": "1795960800000", "end_ms": "1795964400000", "execution_type": "Aborted", "executions": "1",
                 "avg_value": "9000", "min_value": "9000", "max_value": "9000", "stdev_value": "0"],
            ])),
            ("FROM sys.query_store_plan AS p WHERE p.query_id = 48", AdminDataTest.table([
                ["plan_id": "49", "query_id": "48", "is_forced_plan": "0", "plan_forcing_type_desc": "NONE", "force_failure_count": "0",
                 "last_force_failure_reason_desc": "NONE", "is_parallel_plan": "1", "compatibility_level": "160", "last_run_ms": nil],
            ])),
            ("SELECT query_plan", AdminDataTest.rows(["query_plan"], [["<ShowPlanXML/>"]])),
            ("SELECT qt.query_sql_text", AdminDataTest.rows(["query_sql_text"], [["SELECT 1"]])),
        ])
        let points = try await SQLServerQueryStore.planSummary(of: 48, in: "shop", metric: .duration, now: Self.now, session: session)
        #expect(points.map(\.planID) == [49, 50] && points[0].average == 2 && points[0].isForced && points[1].executionType == "Aborted" && points[0].id != points[1].id)
        let plans = try await SQLServerQueryStore.plans(of: 48, in: "shop", session: session)
        #expect(plans == [SQLServerQueryStorePlan(planID: 49, queryID: 48, isParallel: true, compatibilityLevel: 160)])
        #expect(try await SQLServerQueryStore.planXML(49, in: "shop", session: session) == "<ShowPlanXML/>")
        #expect(try await SQLServerQueryStore.queryText(48, in: "shop", session: session) == "SELECT 1")
    }

    @Test("Finding queries escapes LIKE’s wildcards in the text sought: catches a search for “50%” matching everything")
    func find() async throws {
        let session = AdminDataTest.session([("LIKE", AdminDataTest.table([["query_id": "5", "object_name": nil, "query_sql_text": "SELECT '50%'", "plan_count": "1",
                                                                            "last_run_ms": "1795964400000"]]))])
        let found = try await SQLServerQueryStore.findQueries(containing: "50%_[x]", in: "shop", session: session)
        #expect(found.first?.queryID == 5 && session.sentSQL[0].contains("LIKE N'%50[%][_][[]x]%'"))
    }

    // MARK: Actions

    @Test("Plan forcing, removal, hints and flushing write Query Store’s procedures, optimized forcing only where it exists: catches the 2022 parameter sent to SQL Server 2019")
    func actions() async throws {
        #expect(SQLServerQueryStore.forcePlanSQL(query: 48, plan: 49) == "EXEC sys.sp_query_store_force_plan @query_id = 48, @plan_id = 49;")
        #expect(SQLServerQueryStore.forcePlanSQL(query: 48, plan: 49, disablesOptimizedForcing: true, server: AdminDataTest.sql2022)
            == "EXEC sys.sp_query_store_force_plan @query_id = 48, @plan_id = 49, @disable_optimized_plan_forcing = 1;")
        #expect(SQLServerQueryStore.forcePlanSQL(query: 48, plan: 49, disablesOptimizedForcing: true, server: AdminDataTest.server(major: 15))
            == "EXEC sys.sp_query_store_force_plan @query_id = 48, @plan_id = 49;")
        #expect(SQLServerQueryStore.unforcePlanSQL(query: 48, plan: 49) == "EXEC sys.sp_query_store_unforce_plan @query_id = 48, @plan_id = 49;")
        #expect(SQLServerQueryStore.removeQuerySQL(48) == "EXEC sys.sp_query_store_remove_query @query_id = 48;")
        #expect(SQLServerQueryStore.removePlanSQL(49) == "EXEC sys.sp_query_store_remove_plan @plan_id = 49;")
        #expect(SQLServerQueryStore.resetStatisticsSQL(plan: 49) == "EXEC sys.sp_query_store_reset_exec_stats @plan_id = 49;")
        #expect(SQLServerQueryStore.flushSQL() == "EXEC sys.sp_query_store_flush_db;")
        #expect(SQLServerQueryStore.setHintsSQL(query: 39, hints: " OPTION(RECOMPILE, USE HINT('DISABLE_OPTIMIZER_ROWGOAL')) ")
            == "EXEC sys.sp_query_store_set_hints @query_id = 39, @query_hints = N'OPTION(RECOMPILE, USE HINT(''DISABLE_OPTIMIZER_ROWGOAL''))';")
        #expect(SQLServerQueryStore.clearHintsSQL(query: 39) == "EXEC sys.sp_query_store_clear_hints @query_id = 39;")
        #expect(SQLServerQueryStore.hintsProblem("OPTION (MAXDOP 1)") == nil && SQLServerQueryStore.hintsProblem("MAXDOP 1")?.contains("OPTION clause") == true)
        #expect(SQLServerQueryStore.hintsProblem("OPTION(USE HINT('x')") != nil && SQLServerQueryStore.hintsProblem("OPTION(USE HINT('(x'))") == nil)
        let session = AdminDataTest.session([("sp_query_store_force_plan", [AdminDataTest.error("Query plan with provided plan_id (49) is not found.", number: 12406)])])
        await #expect(throws: SQLServerToolsError.self) {
            try await SQLServerQueryStore.run(SQLServerQueryStore.forcePlanSQL(query: 48, plan: 49), in: "shop", action: "force the plan", session: session)
        }
        #expect(session.calls[0].database == "shop")
    }

    @Test("Hints read with their failures where the server has them, and say plainly where it doesn’t: catches the hints view queried on SQL Server 2019")
    func hints() async throws {
        let session = AdminDataTest.session([("sys.query_store_query_hints", AdminDataTest.table([[
            "query_hint_id": "1", "query_id": "39", "query_hint_text": "OPTION(RECOMPILE)", "last_query_hint_failure_reason_desc": "NONE",
            "query_hint_failure_count": "0", "source_desc": "User",
        ]]))])
        #expect(try await SQLServerQueryStore.hints(in: "shop", session: session) == [SQLServerQueryStoreHint(id: 1, queryID: 39, hints: "OPTION(RECOMPILE)", source: "User")])
        let old = AdminDataTest.session(server: AdminDataTest.server(major: 15))
        await #expect(throws: SQLServerToolsError.self) { try await SQLServerQueryStore.hints(in: "shop", session: old) }
        #expect(old.sentSQL.isEmpty && SQLServerQueryStore.hintsUnavailableReason(server: AdminDataTest.azure) == nil)
    }

    @Test("Time ranges count back from now, and a custom range is taken as it is: catches “last week” meaning the calendar week")
    func ranges() {
        #expect(SQLServerQueryStoreTimeRange.lastHour.interval(now: Self.now).start == AdminDataTest.utc("2026-11-29T14:00:00Z"))
        #expect(SQLServerQueryStoreTimeRange.lastMonth.interval(now: Self.now).duration == 30 * 86_400)
        let custom = DateInterval(start: AdminDataTest.utc("2026-11-01T00:00:00Z"), end: AdminDataTest.utc("2026-11-02T00:00:00Z"))
        #expect(SQLServerQueryStoreTimeRange.custom(custom).interval(now: Self.now) == custom)
        #expect(SQLServerQueryStoreMetric.allCases.allSatisfy { !$0.title.isEmpty } && SQLServerQueryStoreMetric.memory.unit == "KB")
    }

    @Test("A search’s wildcards match themselves whatever joins them, and hints are checked where the server reads their quotes: catches a search that matches every query")
    func joinedMarks() async throws {
        let (accent, sign) = (SQLServerJoinedMarks.accent, SQLServerJoinedMarks.sign)
        for mark in ["%", "_", "["] {
            for text in ["a" + mark + accent, "a" + sign + mark] {
                let session = AdminDataTest.session([("LIKE", AdminDataTest.table([]))])
                _ = try await SQLServerQueryStore.findQueries(containing: text, in: "shop", session: session)
                let escaped = text.unicodeScalars.map { String($0) == mark ? "[" + mark + "]" : String($0) }.joined()
                #expect(session.sentSQL[0].utf8.contains("LIKE N'%\(escaped)%'".utf8), "\(SQLServerJoinedMarks.scalars(text) ?? [])")
            }
        }
        #expect(SQLServerQueryStore.hintsProblem("OPTION(USE HINT('x" + sign + "'))") == nil && SQLServerQueryStore.hintsProblem("OPTION(" + accent + "RECOMPILE)") == nil)
        #expect(SQLServerQueryStore.hintsProblem("OPTION(USE HINT('x" + sign + "')") != nil)
    }
}
