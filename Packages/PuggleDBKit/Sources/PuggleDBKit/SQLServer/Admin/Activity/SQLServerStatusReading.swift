import Foundation

/// Server Status’s queries, how their rows read, and the arithmetic that turns two readings into rates.
enum SQLServerStatusReading {
    typealias Admin = SQLServerServerAdmin

    /// Wait types a waiting task can have without waiting for anything a person would call a resource: SQL Server’s
    /// background sleeps and waits a session asked for.
    static func isIdle(_ waitType: String) -> Bool {
        SQLServerWaitCategory.category(of: waitType).isHiddenByDefault
    }

    // MARK: Overview

    /// One round trip on SQL Server and Managed Instance: the process’s processor time, I/O bytes on every file (and by
    /// database, as `id:bytes` pairs), the batch counter, session counts and the start time; then waiting tasks by wait
    /// type, which are counted here without the idle ones.
    static func sampleQuery(server: SQLServerServerInfo) -> String {
        if server.isAzureSQLDatabase {
            return """
                SELECT \(Admin.utcText(utc: "SYSUTCDATETIME()")) AS sampled_at,
                       (SELECT SUM(v.num_of_bytes_read + v.num_of_bytes_written) FROM sys.dm_io_virtual_file_stats(DB_ID(), NULL) AS v) AS io_bytes,
                       (SELECT TOP (1) pc.cntr_value FROM sys.dm_os_performance_counters AS pc
                         WHERE pc.counter_name = N'Batch Requests/sec' AND pc.object_name LIKE N'%SQL Statistics%') AS batch_requests,
                       (SELECT COUNT(*) FROM sys.dm_exec_sessions WHERE is_user_process = 1) AS user_sessions,
                       (SELECT COUNT(*) FROM sys.dm_exec_requests AS r JOIN sys.dm_exec_sessions AS s ON s.session_id = r.session_id
                         WHERE s.is_user_process = 1) AS active_requests;
                SELECT wt.wait_type, COUNT(*) AS tasks
                FROM sys.dm_os_waiting_tasks AS wt
                JOIN sys.dm_exec_sessions AS s ON s.session_id = wt.session_id
                WHERE s.is_user_process = 1 AND s.database_id = DB_ID()
                GROUP BY wt.wait_type;
                """
        }
        return """
            SELECT \(Admin.utcText(utc: "SYSUTCDATETIME()")) AS sampled_at, si.ms_ticks, si.cpu_count,
                   si.process_kernel_time_ms + si.process_user_time_ms AS sql_cpu_ms,
                   (SELECT SUM(v.num_of_bytes_read + v.num_of_bytes_written) FROM sys.dm_io_virtual_file_stats(NULL, NULL) AS v) AS io_bytes,
                   (SELECT STRING_AGG(CONVERT(varchar(max), CONCAT(d.database_id, ':', d.bytes)), ',')
                    FROM (SELECT v.database_id, SUM(v.num_of_bytes_read + v.num_of_bytes_written) AS bytes
                          FROM sys.dm_io_virtual_file_stats(NULL, NULL) AS v GROUP BY v.database_id) AS d) AS io_by_database,
                   (SELECT TOP (1) pc.cntr_value FROM sys.dm_os_performance_counters AS pc
                     WHERE pc.counter_name = N'Batch Requests/sec' AND pc.object_name LIKE N'%SQL Statistics%') AS batch_requests,
                   (SELECT COUNT(*) FROM sys.dm_exec_sessions WHERE is_user_process = 1) AS user_sessions,
                   (SELECT COUNT(*) FROM sys.dm_exec_requests AS r JOIN sys.dm_exec_sessions AS s ON s.session_id = r.session_id
                     WHERE s.is_user_process = 1) AS active_requests,
                   \(Admin.utcText(local: "si.sqlserver_start_time")) AS server_start
            FROM sys.dm_os_sys_info AS si;
            SELECT wt.wait_type, COUNT(*) AS tasks
            FROM sys.dm_os_waiting_tasks AS wt
            JOIN sys.dm_exec_sessions AS s ON s.session_id = wt.session_id
            WHERE s.is_user_process = 1
            GROUP BY wt.wait_type;
            """
    }

    static func sample(session: any SQLServerSession) async throws -> SQLServerActivitySample {
        let sets = try await Admin.resultSets(sampleQuery(server: session.server), in: session.defaultDatabase, session: session,
                                              refusal: Admin.stateRefusal("Reading the server’s activity", server: session.server))
        guard let row = sets.first?.first else { throw DatabaseError.invalidReply(InvalidReplyError(field: "sys.dm_os_sys_info")) }
        var waiting = 0
        for wait in sets.dropFirst().first ?? [] {
            guard let type = wait.text("wait_type"), !isIdle(type) else { continue }
            waiting += wait.int("tasks") ?? 0
        }
        return SQLServerActivitySample(
            time: row.date("sampled_at") ?? Date(),
            ticks: row.int64("ms_ticks"),
            processorCount: row.int("cpu_count"),
            processorMilliseconds: row.int64("sql_cpu_ms"),
            waitingTasks: waiting,
            ioBytes: row.int64("io_bytes") ?? 0,
            ioBytesByDatabase: ioBytesByDatabase(row.text("io_by_database")),
            batchRequests: row.int64("batch_requests"),
            userSessions: row.int("user_sessions") ?? 0,
            activeRequests: row.int("active_requests") ?? 0,
            serverStart: row.date("server_start")
        )
    }

    /// `5:1024,6:2048` (database ID and bytes) as a dictionary; pairs that don’t read are left out.
    static func ioBytesByDatabase(_ text: String?) -> [Int: Int64] {
        var bytes: [Int: Int64] = [:]
        for pair in (text ?? "").split(separator: ",") {
            let parts = pair.split(separator: ":")
            guard parts.count == 2, let id = Int(parts[0]), let value = Int64(parts[1]) else { continue }
            bytes[id] = value
        }
        return bytes
    }

    /// Rates between two readings; nil when SQL Server restarted between them, a counter went backwards, or no time
    /// passed. The interval is the server’s ticks when both have them, else its clock. I/O is added up database by
    /// database when both readings have them, so a database dropped, detached or taken offline in between (whose
    /// bytes leave the total) doesn’t void the reading; one that came in between counts all its bytes, and one whose
    /// counters started again (made again under its ID) counts none.
    static func rates(from earlier: SQLServerActivitySample, to later: SQLServerActivitySample) -> SQLServerActivityRates? {
        if let start = earlier.serverStart, let laterStart = later.serverStart, abs(start.timeIntervalSince(laterStart)) > 1 { return nil }
        let milliseconds: Double
        if let first = earlier.ticks, let second = later.ticks {
            milliseconds = Double(second - first)
        } else {
            milliseconds = later.time.timeIntervalSince(earlier.time) * 1000
        }
        let ioBytes: Int64
        if !earlier.ioBytesByDatabase.isEmpty, !later.ioBytesByDatabase.isEmpty {
            ioBytes = later.ioBytesByDatabase.reduce(0) { sum, database in sum + max(database.value - (earlier.ioBytesByDatabase[database.key] ?? 0), 0) }
        } else {
            ioBytes = later.ioBytes - earlier.ioBytes
        }
        guard milliseconds > 0, milliseconds.isFinite, ioBytes >= 0 else { return nil }
        if let first = earlier.batchRequests, let second = later.batchRequests, second < first { return nil }
        if let first = earlier.processorMilliseconds, let second = later.processorMilliseconds, second < first { return nil }
        let seconds = milliseconds / 1000
        var processor: Double?
        if let first = earlier.processorMilliseconds, let second = later.processorMilliseconds, let count = later.processorCount, count > 0 {
            processor = min(max(Double(second - first) / (milliseconds * Double(count)) * 100, 0), 100)
        }
        var batches: Double?
        if let first = earlier.batchRequests, let second = later.batchRequests { batches = Double(second - first) / seconds }
        return SQLServerActivityRates(processorTime: processor, waitingTasks: later.waitingTasks,
                                      databaseIO: Double(ioBytes) / seconds / 1_048_576, batchRequests: batches, interval: seconds)
    }

    /// The last `limit` 15-second rows of `sys.dm_db_resource_stats`, the newest first.
    static func resourceStatisticsQuery(limit: Int) -> String {
        """
        SELECT TOP (\(max(limit, 1))) \(Admin.utcText(utc: "end_time")) AS end_time, avg_cpu_percent, avg_data_io_percent, avg_log_write_percent,
               avg_memory_usage_percent, xtp_storage_percent, max_worker_percent, max_session_percent, avg_instance_cpu_percent,
               avg_instance_memory_percent, dtu_limit, cpu_limit
        FROM sys.dm_db_resource_stats
        ORDER BY end_time DESC
        """
    }

    static func resourceStatistic(from row: Admin.Row) throws -> SQLServerResourceStatistic {
        guard let end = row.date("end_time") else { throw DatabaseError.invalidReply(InvalidReplyError(field: "end_time")) }
        return SQLServerResourceStatistic(
            end: end, cpuPercent: row.double("avg_cpu_percent") ?? 0, dataIOPercent: row.double("avg_data_io_percent") ?? 0,
            logWritePercent: row.double("avg_log_write_percent") ?? 0, memoryPercent: row.double("avg_memory_usage_percent") ?? 0,
            inMemoryStoragePercent: row.double("xtp_storage_percent"), workersPercent: row.double("max_worker_percent") ?? 0,
            sessionsPercent: row.double("max_session_percent") ?? 0, instanceCPUPercent: row.double("avg_instance_cpu_percent"),
            instanceMemoryPercent: row.double("avg_instance_memory_percent"), dtuLimit: row.int("dtu_limit"), cpuLimit: row.double("cpu_limit"))
    }

    // MARK: Processes

    /// Every session with its request (the first, for a session with several), task state, current wait and
    /// connection. A parallel query’s threads that wait on their own session aren’t blocked; negative blocker IDs are
    /// kept for `SpecialBlocker`. On Azure SQL Database only the database’s sessions are listed, and Resource Governor
    /// isn’t joined.
    static func processesQuery(server: SQLServerServerInfo) -> String {
        let azure = server.isAzureSQLDatabase
        return """
            SELECT s.session_id, \(Admin.utcText(local: "s.login_time")) AS login_time, CONVERT(int, s.is_user_process) AS is_user_process,
                   s.login_name, DB_NAME(COALESCE(r.database_id, s.database_id)) AS database_name, t.task_state, r.command, s.program_name, s.host_name,
                   c.client_net_address, w.wait_duration_ms, COALESCE(w.wait_type, r.wait_type) AS wait_type,
                   COALESCE(w.resource_description, r.wait_resource) AS wait_resource,
                   CASE WHEN r.blocking_session_id IS NOT NULL AND r.blocking_session_id <> 0 AND r.blocking_session_id <> s.session_id
                             THEN r.blocking_session_id
                        WHEN w.blocking_session_id IS NOT NULL AND w.blocking_session_id <> 0 AND w.blocking_session_id <> s.session_id
                             THEN w.blocking_session_id END AS blocked_by,
                   CONVERT(bigint, s.memory_usage) * 8 AS memory_kb, \(azure ? "CONVERT(sysname, NULL)" : "g.name") AS workload_group, s.status,
                   s.open_transaction_count, r.percent_complete, COALESCE(r.cpu_time, s.cpu_time) AS cpu_ms, COALESCE(r.reads, s.reads) AS reads,
                   COALESCE(r.writes, s.writes) AS writes, COALESCE(r.logical_reads, s.logical_reads) AS logical_reads,
                   \(Admin.utcText(local: "r.start_time")) AS request_start, \(Admin.utcText(local: "s.last_request_start_time")) AS last_request_start,
                   \(Admin.utcText(local: "s.last_request_end_time")) AS last_request_end,
                   CASE WHEN s.session_id = @@SPID THEN 1 ELSE 0 END AS is_own
            FROM sys.dm_exec_sessions AS s
            OUTER APPLY (SELECT TOP (1) er.* FROM sys.dm_exec_requests AS er WHERE er.session_id = s.session_id ORDER BY er.request_id) AS r
            LEFT JOIN sys.dm_os_tasks AS t ON t.task_address = r.task_address
            OUTER APPLY (SELECT TOP (1) ec.client_net_address FROM sys.dm_exec_connections AS ec
                         WHERE ec.session_id = s.session_id ORDER BY CASE WHEN ec.parent_connection_id IS NULL THEN 0 ELSE 1 END) AS c
            OUTER APPLY (SELECT TOP (1) wt.wait_duration_ms, wt.wait_type, wt.resource_description, wt.blocking_session_id
                         FROM sys.dm_os_waiting_tasks AS wt
                         WHERE wt.session_id = s.session_id
                         ORDER BY CASE WHEN wt.blocking_session_id IS NULL OR wt.blocking_session_id = s.session_id THEN 1 ELSE 0 END,
                                  wt.wait_duration_ms DESC) AS w
            \(azure ? "" : "LEFT JOIN sys.dm_resource_governor_workload_groups AS g ON g.group_id = s.group_id")
            \(azure ? "WHERE s.database_id = DB_ID() OR s.session_id = @@SPID" : "")
            ORDER BY s.session_id
            """
    }

    static func process(from row: Admin.Row) throws -> SQLServerProcess {
        guard let sessionID = row.int("session_id") else { throw DatabaseError.invalidReply(InvalidReplyError(field: "session_id")) }
        var blockedBy = row.int("blocked_by")
        var special: SQLServerProcess.SpecialBlocker?
        if let blocker = blockedBy, blocker < 0 {
            special = SQLServerProcess.SpecialBlocker(rawValue: blocker) ?? .unknownLatchOwner
            blockedBy = nil
        }
        let loginText = row.string("login_time")
        return SQLServerProcess(
            sessionID: sessionID, loginTimeText: loginText, loginTime: Admin.date(loginText), isUserProcess: row.flag("is_user_process", otherwise: true),
            login: row.string("login_name"), database: row.text("database_name"), taskState: row.trimmed("task_state"), command: row.trimmed("command"),
            application: row.string("program_name"), hostName: row.trimmed("host_name"), clientAddress: row.trimmed("client_net_address"),
            waitTimeMilliseconds: row.int64("wait_duration_ms") ?? 0, waitType: row.trimmed("wait_type"), waitResource: row.trimmed("wait_resource"),
            blockedBy: blockedBy, specialBlocker: special, memoryKB: row.int64("memory_kb") ?? 0, workloadGroup: row.text("workload_group"),
            status: row.trimmed("status") ?? "", openTransactionCount: row.int("open_transaction_count") ?? 0, percentComplete: row.double("percent_complete"),
            cpuMilliseconds: row.int64("cpu_ms") ?? 0, reads: row.int64("reads") ?? 0, writes: row.int64("writes") ?? 0,
            logicalReads: row.int64("logical_reads") ?? 0, requestStart: row.date("request_start"), lastRequestStart: row.date("last_request_start"),
            lastRequestEnd: row.date("last_request_end"), isOwnSession: row.flag("is_own"))
    }

    /// The processes with `isHeadBlocker` and `blockedSessionCount` worked out from who blocks whom. A session counts
    /// as blocking only when it’s in the list, so a blocker that ended between the server’s views isn’t a head.
    static func markingBlockers(_ processes: [SQLServerProcess]) -> [SQLServerProcess] {
        let ids = Set(processes.map(\.sessionID))
        var waiters: [Int: [Int]] = [:]
        for process in processes {
            if let blocker = process.blockedBy, ids.contains(blocker) { waiters[blocker, default: []].append(process.sessionID) }
        }
        func below(_ id: Int) -> Int {
            var seen: Set<Int> = [id]
            var stack = waiters[id] ?? []
            var count = 0
            while let next = stack.popLast() {
                guard seen.insert(next).inserted else { continue }
                count += 1
                stack += waiters[next] ?? []
            }
            return count
        }
        return processes.map { process in
            var process = process
            let blocksOthers = !(waiters[process.sessionID] ?? []).isEmpty
            let isBlocked = process.blockedBy.map(ids.contains) ?? false
            process.isHeadBlocker = blocksOthers && !isBlocked
            process.blockedSessionCount = blocksOthers ? below(process.sessionID) : 0
            return process
        }
    }

    /// The blocking chains in a list of processes, from each head blocker down. Sessions blocking one another in a
    /// circle have no head and aren’t in any chain (a deadlock, which SQL Server ends within seconds). Heads are
    /// ordered by how many they block, then by session ID; waiters by how long they’ve waited.
    static func blockingChains(_ processes: [SQLServerProcess]) -> [SQLServerBlockingChain] {
        let marked = markingBlockers(processes)
        var waiters: [Int: [SQLServerProcess]] = [:]
        for process in marked {
            if let blocker = process.blockedBy { waiters[blocker, default: []].append(process) }
        }
        func chain(_ process: SQLServerProcess, seen: Set<Int>) -> SQLServerBlockingChain {
            let next = (waiters[process.sessionID] ?? [])
                .filter { !seen.contains($0.sessionID) }
                .sorted { ($0.waitTimeMilliseconds, $1.sessionID) > ($1.waitTimeMilliseconds, $0.sessionID) }
            var seen = seen
            for waiter in next { seen.insert(waiter.sessionID) }
            return SQLServerBlockingChain(process: process, waiters: next.map { chain($0, seen: seen) })
        }
        return marked.filter(\.isHeadBlocker)
            .sorted { ($0.blockedSessionCount, -$0.sessionID) > ($1.blockedSessionCount, -$1.sessionID) }
            .map { chain($0, seen: [$0.sessionID]) }
    }

    // MARK: Details and stopping

    static func detailsQuery(sessionID: Int) -> String {
        """
        SELECT ib.event_type, ib.event_info FROM sys.dm_exec_input_buffer(\(sessionID), NULL) AS ib;
        SELECT TOP (1) SUBSTRING(st.text, r.statement_start_offset / 2 + 1,
                                 (CASE r.statement_end_offset WHEN -1 THEN DATALENGTH(st.text) ELSE r.statement_end_offset END
                                  - r.statement_start_offset) / 2 + 1) AS statement_text,
               st.text AS batch_text, DB_NAME(st.dbid) AS object_database, OBJECT_SCHEMA_NAME(st.objectid, st.dbid) AS object_schema,
               OBJECT_NAME(st.objectid, st.dbid) AS object_name
        FROM sys.dm_exec_requests AS r
        CROSS APPLY sys.dm_exec_sql_text(r.sql_handle) AS st
        WHERE r.session_id = \(sessionID)
        ORDER BY r.request_id;
        \(locksQuery(sessionID: sessionID, includeDatabaseLocks: true))
        """
    }

    static func details(of sessionID: Int, session: any SQLServerSession) async throws -> SQLServerProcessDetails {
        let sets = try await Admin.resultSets(detailsQuery(sessionID: sessionID), in: session.defaultDatabase, session: session,
                                              refusal: Admin.stateRefusal("Reading another session’s statements", server: session.server))
        var details = SQLServerProcessDetails(sessionID: sessionID)
        if let buffer = sets.first?.first {
            details.lastBatch = buffer.text("event_info")
            details.lastBatchKind = buffer.trimmed("event_type")
        }
        if sets.count > 1, let running = sets[1].first {
            details.runningStatement = running.text("statement_text")
            details.runningBatch = running.text("batch_text")
            if let name = running.text("object_name") {
                details.runningObject = [running.text("object_database"), running.text("object_schema"), name].compactMap { $0 }.joined(separator: ".")
            }
        }
        if sets.count > 2 { details.locks = try sets[2].map(lock(from:)) }
        return details
    }

    /// Why a process can’t be stopped from here, or nil when it can.
    static func killRefusal(_ process: SQLServerProcess) -> String? {
        if process.isOwnSession { return "Session \(process.sessionID) is PuggleDB’s own connection, so it can’t be stopped from here." }
        if !process.isUserProcess { return "Session \(process.sessionID) is one of SQL Server’s own, which can’t be stopped." }
        return nil
    }

    // MARK: Waits

    static func waitsQuery(server: SQLServerServerInfo) -> String {
        if server.isAzureSQLDatabase {
            return """
                SELECT \(Admin.utcText(utc: "SYSUTCDATETIME()")) AS sampled_at;
                SELECT wait_type, waiting_tasks_count, wait_time_ms, signal_wait_time_ms FROM sys.dm_db_wait_stats
                WHERE wait_time_ms > 0 OR waiting_tasks_count > 0;
                SELECT wt.wait_type, COUNT(*) AS tasks, SUM(CONVERT(bigint, wt.wait_duration_ms)) AS wait_ms
                FROM sys.dm_os_waiting_tasks AS wt
                JOIN sys.dm_exec_sessions AS s ON s.session_id = wt.session_id
                WHERE s.database_id = DB_ID()
                GROUP BY wt.wait_type;
                """
        }
        return """
            SELECT \(Admin.utcText(utc: "SYSUTCDATETIME()")) AS sampled_at, (SELECT ms_ticks FROM sys.dm_os_sys_info) AS ms_ticks;
            SELECT wait_type, waiting_tasks_count, wait_time_ms, signal_wait_time_ms FROM sys.dm_os_wait_stats
            WHERE wait_time_ms > 0 OR waiting_tasks_count > 0;
            SELECT wt.wait_type, COUNT(*) AS tasks, SUM(CONVERT(bigint, wt.wait_duration_ms)) AS wait_ms
            FROM sys.dm_os_waiting_tasks AS wt
            GROUP BY wt.wait_type;
            """
    }

    static func waits(session: any SQLServerSession) async throws -> SQLServerWaitSample {
        let sets = try await Admin.resultSets(waitsQuery(server: session.server), in: session.defaultDatabase, session: session,
                                              refusal: Admin.stateRefusal("Reading the server’s waits", server: session.server))
        guard sets.count >= 3, let clock = sets[0].first else { throw DatabaseError.invalidReply(InvalidReplyError(field: "sys.dm_os_wait_stats")) }
        var finished: [String: SQLServerWaitCounter] = [:]
        for row in sets[1] {
            guard let type = row.trimmed("wait_type") else { continue }
            finished[type] = SQLServerWaitCounter(waitingTasks: row.int64("waiting_tasks_count") ?? 0, waitTimeMilliseconds: row.int64("wait_time_ms") ?? 0,
                                                  signalWaitMilliseconds: row.int64("signal_wait_time_ms") ?? 0)
        }
        var current: [String: SQLServerCurrentWaits] = [:]
        for row in sets[2] {
            guard let type = row.trimmed("wait_type") else { continue }
            current[type] = SQLServerCurrentWaits(tasks: row.int("tasks") ?? 0, waitMilliseconds: row.int64("wait_ms") ?? 0)
        }
        return SQLServerWaitSample(time: clock.date("sampled_at") ?? Date(), ticks: clock.int64("ms_ticks"), finished: finished, current: current)
    }

    /// The smoothing weight of each new reading in `recentWaitTimePerSecond`.
    static let recentWeight = 0.3

    /// Each category’s waits between two readings, the busiest first. The time a category waited is what its finished
    /// waits grew by plus what the waits going on grew by, so a long wait counts while it lasts, and once, when it
    /// ends. Nil when a wait type’s total went backwards (SQL Server restarted, or the counters were cleared) or no
    /// time passed.
    static func waitRates(from earlier: SQLServerWaitSample, to later: SQLServerWaitSample, previous: [SQLServerWaitRate]) -> [SQLServerWaitRate]? {
        let milliseconds: Double
        if let first = earlier.ticks, let second = later.ticks {
            milliseconds = Double(second - first)
        } else {
            milliseconds = later.time.timeIntervalSince(earlier.time) * 1000
        }
        guard milliseconds > 0, milliseconds.isFinite else { return nil }
        for (type, counter) in later.finished {
            if let before = earlier.finished[type], counter.waitTimeMilliseconds < before.waitTimeMilliseconds { return nil }
        }
        if earlier.finished.keys.contains(where: { later.finished[$0] == nil }) { return nil }
        struct Totals {
            var waited = 0.0
            var cumulative = 0.0
            var waiters = 0
            var types: [(String, Double)] = []
        }
        var totals: [SQLServerWaitCategory: Totals] = [:]
        for type in Set(later.finished.keys).union(later.current.keys).union(earlier.current.keys) {
            let category = SQLServerWaitCategory.category(of: type)
            let finished = Double((later.finished[type]?.waitTimeMilliseconds ?? 0) - (earlier.finished[type]?.waitTimeMilliseconds ?? 0))
            let ongoing = Double((later.current[type]?.waitMilliseconds ?? 0) - (earlier.current[type]?.waitMilliseconds ?? 0))
            let waited = max(finished + ongoing, 0)
            var entry = totals[category] ?? Totals()
            entry.waited += waited
            entry.cumulative += Double(later.finished[type]?.waitTimeMilliseconds ?? 0) / 1000
            entry.waiters += later.current[type]?.tasks ?? 0
            if waited > 0 { entry.types.append((type, waited)) }
            totals[category] = entry
        }
        let recent = Dictionary(previous.map { ($0.category, $0.recentWaitTimePerSecond) }, uniquingKeysWith: { first, _ in first })
        return totals.map { category, entry in
            let perSecond = entry.waited / (milliseconds / 1000)
            let smoothed = recent[category].map { recentWeight * perSecond + (1 - recentWeight) * $0 } ?? perSecond
            return SQLServerWaitRate(category: category, waitTimePerSecond: perSecond, recentWaitTimePerSecond: smoothed,
                                     averageWaiters: entry.waited / milliseconds, currentWaiters: entry.waiters, cumulativeSeconds: entry.cumulative,
                                     waitTypes: entry.types.sorted { ($0.1, $1.0) > ($1.1, $0.0) }.map(\.0))
        }
        .sorted { ($0.waitTimePerSecond, $0.cumulativeSeconds, -$0.category.rawValue) > ($1.waitTimePerSecond, $1.cumulativeSeconds, -$1.category.rawValue) }
    }

    // MARK: File I/O

    static func fileIOQuery(server: SQLServerServerInfo) -> String {
        if server.isAzureSQLDatabase {
            return """
                SELECT v.database_id, v.file_id, DB_NAME() AS database_name, df.name AS logical_name, df.physical_name, df.type_desc,
                       v.num_of_reads, v.num_of_bytes_read, v.io_stall_read_ms, v.num_of_writes, v.num_of_bytes_written, v.io_stall_write_ms,
                       v.size_on_disk_bytes, v.sample_ms
                FROM sys.dm_io_virtual_file_stats(DB_ID(), NULL) AS v
                LEFT JOIN sys.database_files AS df ON df.file_id = v.file_id
                ORDER BY v.file_id
                """
        }
        return """
            SELECT v.database_id, v.file_id, DB_NAME(v.database_id) AS database_name, mf.name AS logical_name, mf.physical_name, mf.type_desc,
                   v.num_of_reads, v.num_of_bytes_read, v.io_stall_read_ms, v.num_of_writes, v.num_of_bytes_written, v.io_stall_write_ms,
                   v.size_on_disk_bytes, v.sample_ms
            FROM sys.dm_io_virtual_file_stats(NULL, NULL) AS v
            LEFT JOIN sys.master_files AS mf ON mf.database_id = v.database_id AND mf.file_id = v.file_id
            ORDER BY v.database_id, v.file_id
            """
    }

    static func fileCounter(from row: Admin.Row) throws -> SQLServerFileIOCounter {
        guard let database = row.int("database_id"), let file = row.int("file_id") else { throw DatabaseError.invalidReply(InvalidReplyError(field: "file_id")) }
        return SQLServerFileIOCounter(
            databaseID: database, fileID: file, database: row.text("database_name"), logicalName: row.text("logical_name"), path: row.text("physical_name"),
            kind: row.trimmed("type_desc"), reads: row.int64("num_of_reads") ?? 0, bytesRead: row.int64("num_of_bytes_read") ?? 0,
            readStallMilliseconds: row.int64("io_stall_read_ms") ?? 0, writes: row.int64("num_of_writes") ?? 0,
            bytesWritten: row.int64("num_of_bytes_written") ?? 0, writeStallMilliseconds: row.int64("io_stall_write_ms") ?? 0,
            sizeOnDiskBytes: row.int64("size_on_disk_bytes") ?? 0, sampleMilliseconds: row.int64("sample_ms") ?? 0)
    }

    /// Each file’s rates between two readings, in the later reading’s order. A file new in the later reading, or one
    /// whose counters went backwards (its database restarted), is left out; nil when no time passed.
    static func fileRates(from earlier: [SQLServerFileIOCounter], to later: [SQLServerFileIOCounter]) -> [SQLServerFileIORate]? {
        let before = Dictionary(earlier.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var rates: [SQLServerFileIORate] = []
        var anyTime = false
        for file in later {
            guard let old = before[file.id] else { continue }
            let milliseconds = Double(file.sampleMilliseconds - old.sampleMilliseconds)
            guard milliseconds > 0 else { continue }
            anyTime = true
            guard file.reads >= old.reads, file.writes >= old.writes, file.bytesRead >= old.bytesRead, file.bytesWritten >= old.bytesWritten,
                  file.readStallMilliseconds >= old.readStallMilliseconds, file.writeStallMilliseconds >= old.writeStallMilliseconds else { continue }
            let seconds = milliseconds / 1000
            let operations = Double(file.reads - old.reads + file.writes - old.writes)
            let stall = Double(file.readStallMilliseconds - old.readStallMilliseconds + file.writeStallMilliseconds - old.writeStallMilliseconds)
            rates.append(SQLServerFileIORate(file: file, readMegabytesPerSecond: Double(file.bytesRead - old.bytesRead) / seconds / 1_048_576,
                                             writtenMegabytesPerSecond: Double(file.bytesWritten - old.bytesWritten) / seconds / 1_048_576,
                                             responseTimeMilliseconds: operations > 0 ? stall / operations : 0))
        }
        return anyTime || later.isEmpty ? rates : nil
    }

    // MARK: Expensive queries

    /// The plan cache’s totals by query hash, then what the user requests running now have done so far (their
    /// processor time and elapsed time in milliseconds), then the server’s clock.
    static let planCacheQuery = """
        SELECT CONVERT(varchar(18), qs.query_hash, 1) AS query_hash, SUM(qs.execution_count) AS executions,
               SUM(qs.total_worker_time) AS worker_time_us, SUM(qs.total_physical_reads) AS physical_reads,
               SUM(qs.total_logical_writes) AS logical_writes, SUM(qs.total_logical_reads) AS logical_reads,
               SUM(qs.total_elapsed_time) AS elapsed_time_us, COUNT(DISTINCT qs.plan_handle) AS plan_count,
               \(SQLServerServerAdmin.utcText(local: "MAX(qs.last_execution_time)")) AS last_execution
        FROM sys.dm_exec_query_stats AS qs
        GROUP BY qs.query_hash;
        SELECT CONVERT(varchar(18), r.query_hash, 1) AS query_hash, r.cpu_time, r.reads, r.writes, r.logical_reads, r.total_elapsed_time
        FROM sys.dm_exec_requests AS r
        JOIN sys.dm_exec_sessions AS s ON s.session_id = r.session_id AND s.is_user_process = 1
        WHERE r.query_hash IS NOT NULL AND r.session_id <> @@SPID;
        SELECT \(SQLServerServerAdmin.utcText(utc: "SYSUTCDATETIME()")) AS sampled_at;
        """

    static func planCacheSnapshot(session: any SQLServerSession) async throws -> SQLServerPlanCacheSnapshot {
        let sets = try await Admin.resultSets(planCacheQuery, in: session.defaultDatabase, session: session,
                                              refusal: Admin.stateRefusal("Reading the plan cache", server: session.server))
        guard sets.count >= 3 else { throw DatabaseError.invalidReply(InvalidReplyError(field: "sys.dm_exec_query_stats")) }
        var queries: [String: SQLServerQueryTotals] = [:]
        for row in sets[0] {
            guard let hash = Admin.hex(row.text("query_hash")) else { continue }
            queries[hash] = SQLServerQueryTotals(
                executions: row.int64("executions") ?? 0, workerTimeMicroseconds: row.int64("worker_time_us") ?? 0,
                physicalReads: row.int64("physical_reads") ?? 0, logicalWrites: row.int64("logical_writes") ?? 0,
                logicalReads: row.int64("logical_reads") ?? 0, elapsedMicroseconds: row.int64("elapsed_time_us") ?? 0,
                planCount: row.int("plan_count") ?? 0, lastExecution: row.date("last_execution"))
        }
        for row in sets[1] {
            guard let hash = Admin.hex(row.text("query_hash")) else { continue }
            var totals = queries[hash] ?? SQLServerQueryTotals()
            totals.workerTimeMicroseconds += (row.int64("cpu_time") ?? 0) * 1000
            totals.physicalReads += row.int64("reads") ?? 0
            totals.logicalWrites += row.int64("writes") ?? 0
            totals.logicalReads += row.int64("logical_reads") ?? 0
            totals.elapsedMicroseconds += (row.int64("total_elapsed_time") ?? 0) * 1000
            queries[hash] = totals
        }
        return SQLServerPlanCacheSnapshot(time: sets[2].first?.date("sampled_at") ?? Date(), queries: queries)
    }

    /// The queries that did work between two readings, the most processor time first. A query whose totals went down
    /// had its plan evicted and compiled again, so its later totals are what it did. Nil when no time passed.
    static func recentExpensiveQueries(from earlier: SQLServerPlanCacheSnapshot, to later: SQLServerPlanCacheSnapshot, limit: Int) -> [SQLServerExpensiveQuery]? {
        let seconds = later.time.timeIntervalSince(earlier.time)
        guard seconds > 0, seconds.isFinite else { return nil }
        var rows: [SQLServerExpensiveQuery] = []
        for (hash, now) in later.queries {
            let then = earlier.queries[hash] ?? SQLServerQueryTotals()
            let restarted = now.executions < then.executions || now.workerTimeMicroseconds < then.workerTimeMicroseconds
                || now.logicalReads < then.logicalReads || now.elapsedMicroseconds < then.elapsedMicroseconds
            let base = restarted ? SQLServerQueryTotals() : then
            let executions = now.executions - base.executions
            let worker = now.workerTimeMicroseconds - base.workerTimeMicroseconds
            guard executions > 0 || worker > 0 else { continue }
            let elapsed = Double(now.elapsedMicroseconds - base.elapsedMicroseconds)
            rows.append(SQLServerExpensiveQuery(
                id: hash, source: .planCache, queryHash: hash, executionsPerMinute: Double(executions) / (seconds / 60),
                cpuPerSecond: Double(worker) / 1000 / seconds, physicalReadsPerSecond: Double(max(now.physicalReads - base.physicalReads, 0)) / seconds,
                logicalWritesPerSecond: Double(max(now.logicalWrites - base.logicalWrites, 0)) / seconds,
                logicalReadsPerSecond: Double(max(now.logicalReads - base.logicalReads, 0)) / seconds,
                averageDurationMilliseconds: executions > 0 ? elapsed / Double(executions) / 1000 : nil, planCount: now.planCount,
                lastExecution: now.lastExecution))
        }
        return Array(rows.sorted { ($0.cpuPerSecond, $0.logicalReadsPerSecond, $1.id) > ($1.cpuPerSecond, $1.logicalReadsPerSecond, $0.id) }.prefix(max(limit, 0)))
    }

    /// For each query hash, the most recently run statement’s text, database, plan handle and place in the plan.
    static func queryTextsQuery(hashes: [String]) -> String {
        let list = hashes.joined(separator: ", ")
        return """
            WITH latest AS (
                SELECT qs.query_hash, qs.sql_handle, qs.plan_handle, qs.statement_start_offset, qs.statement_end_offset,
                       ROW_NUMBER() OVER (PARTITION BY qs.query_hash ORDER BY qs.last_execution_time DESC) AS n
                FROM sys.dm_exec_query_stats AS qs
                WHERE qs.query_hash IN (\(list))
            )
            SELECT CONVERT(varchar(18), l.query_hash, 1) AS query_hash, CONVERT(varchar(130), l.plan_handle, 1) AS plan_handle,
                   l.statement_start_offset, l.statement_end_offset,
                   SUBSTRING(st.text, l.statement_start_offset / 2 + 1,
                             (CASE l.statement_end_offset WHEN -1 THEN DATALENGTH(st.text) ELSE l.statement_end_offset END
                              - l.statement_start_offset) / 2 + 1) AS statement_text,
                   DB_NAME(CONVERT(int, pa.value)) AS database_name
            FROM latest AS l
            CROSS APPLY sys.dm_exec_sql_text(l.sql_handle) AS st
            OUTER APPLY (SELECT TOP (1) a.value FROM sys.dm_exec_plan_attributes(l.plan_handle) AS a WHERE a.attribute = N'dbid') AS pa
            WHERE l.n = 1
            """
    }

    /// Query Store’s state in the database it runs in: 1 read-only, 2 read-write (both readable).
    static let queryStoreStateQuery = "SELECT CONVERT(int, actual_state) AS actual_state FROM sys.database_query_store_options"

    /// The queries with the most processor time in the Query Store intervals that ended in the last `minutes`, with
    /// their text and when the first of those intervals started (the span the rates are over).
    static func queryStoreQuery(minutes: Int, limit: Int) -> String {
        """
        WITH recent AS (
            SELECT p.query_id, SUM(rs.count_executions) AS executions,
                   SUM(rs.avg_cpu_time * rs.count_executions) AS cpu_us, SUM(rs.avg_duration * rs.count_executions) AS duration_us,
                   SUM(rs.avg_logical_io_reads * rs.count_executions) AS logical_reads,
                   SUM(rs.avg_physical_io_reads * rs.count_executions) AS physical_reads,
                   SUM(rs.avg_logical_io_writes * rs.count_executions) AS logical_writes,
                   COUNT(DISTINCT rs.plan_id) AS plan_count, MAX(rs.last_execution_time) AS last_execution, MIN(i.start_time) AS first_start
            FROM sys.query_store_runtime_stats AS rs
            JOIN sys.query_store_runtime_stats_interval AS i ON i.runtime_stats_interval_id = rs.runtime_stats_interval_id
            JOIN sys.query_store_plan AS p ON p.plan_id = rs.plan_id
            WHERE i.end_time > DATEADD(minute, -\(max(minutes, 1)), SYSDATETIMEOFFSET())
            GROUP BY p.query_id
        )
        SELECT TOP (\(max(limit, 1))) r.query_id, CONVERT(varchar(18), q.query_hash, 1) AS query_hash, qt.query_sql_text, r.executions, r.cpu_us,
               r.duration_us, r.logical_reads, r.physical_reads, r.logical_writes, r.plan_count,
               \(Admin.utcText(offset: "r.last_execution")) AS last_execution, \(Admin.utcText(offset: "r.first_start")) AS first_start,
               \(Admin.utcText(utc: "SYSUTCDATETIME()")) AS sampled_at
        FROM recent AS r
        JOIN sys.query_store_query AS q ON q.query_id = r.query_id
        JOIN sys.query_store_query_text AS qt ON qt.query_text_id = q.query_text_id
        ORDER BY r.cpu_us DESC, r.query_id
        """
    }

    static func queryStoreQuery(from row: Admin.Row, database: String, minutes: Int) -> SQLServerExpensiveQuery? {
        guard let queryID = row.int64("query_id") else { return nil }
        let now = row.date("sampled_at") ?? Date()
        let start = row.date("first_start") ?? now.addingTimeInterval(-Double(minutes) * 60)
        let seconds = max(now.timeIntervalSince(start), 1)
        let executions = row.double("executions") ?? 0
        return SQLServerExpensiveQuery(
            id: "query \(queryID)", source: .queryStore(database: database), queryHash: Admin.hex(row.text("query_hash")), queryID: queryID,
            statement: row.text("query_sql_text"), database: database, executionsPerMinute: executions / (seconds / 60),
            cpuPerSecond: (row.double("cpu_us") ?? 0) / 1000 / seconds, physicalReadsPerSecond: (row.double("physical_reads") ?? 0) / seconds,
            logicalWritesPerSecond: (row.double("logical_writes") ?? 0) / seconds, logicalReadsPerSecond: (row.double("logical_reads") ?? 0) / seconds,
            averageDurationMilliseconds: executions > 0 ? (row.double("duration_us") ?? 0) / executions / 1000 : nil, planCount: row.int("plan_count") ?? 0,
            lastExecution: row.date("last_execution"))
    }

    // MARK: Active queries

    static let activeQueriesQuery = """
        SELECT r.session_id, r.request_id, \(SQLServerServerAdmin.utcText(local: "r.start_time")) AS start_time, DB_NAME(r.database_id) AS database_name,
               SUBSTRING(st.text, r.statement_start_offset / 2 + 1,
                         (CASE r.statement_end_offset WHEN -1 THEN DATALENGTH(st.text) ELSE r.statement_end_offset END
                          - r.statement_start_offset) / 2 + 1) AS statement_text,
               r.command, r.total_elapsed_time AS elapsed_ms, r.cpu_time AS cpu_ms, r.reads AS physical_reads, r.writes AS logical_writes,
               r.logical_reads, r.row_count, mg.requested_memory_kb, mg.granted_memory_kb, mg.used_memory_kb, mg.required_memory_kb, mg.ideal_memory_kb,
               r.wait_type, r.wait_time, NULLIF(r.blocking_session_id, 0) AS blocked_by, r.percent_complete,
               CONVERT(varchar(130), r.plan_handle, 1) AS plan_handle, CONVERT(varchar(18), r.query_hash, 1) AS query_hash
        FROM sys.dm_exec_requests AS r
        JOIN sys.dm_exec_sessions AS s ON s.session_id = r.session_id AND s.is_user_process = 1
        LEFT JOIN sys.dm_exec_query_memory_grants AS mg ON mg.session_id = r.session_id AND mg.request_id = r.request_id
        OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS st
        WHERE r.session_id <> @@SPID
        ORDER BY r.cpu_time DESC, r.session_id
        """

    static func activeQuery(from row: Admin.Row) throws -> SQLServerActiveQuery {
        guard let sessionID = row.int("session_id") else { throw DatabaseError.invalidReply(InvalidReplyError(field: "session_id")) }
        return SQLServerActiveQuery(
            sessionID: sessionID, requestID: row.int("request_id") ?? 0, start: row.date("start_time"), database: row.text("database_name"),
            statement: row.text("statement_text"), command: row.trimmed("command"), elapsedMilliseconds: row.int64("elapsed_ms") ?? 0,
            cpuMilliseconds: row.int64("cpu_ms") ?? 0, physicalReads: row.int64("physical_reads") ?? 0, logicalWrites: row.int64("logical_writes") ?? 0,
            logicalReads: row.int64("logical_reads") ?? 0, rowCount: row.int64("row_count") ?? 0, requestedMemoryKB: row.int64("requested_memory_kb"),
            grantedMemoryKB: row.int64("granted_memory_kb"), usedMemoryKB: row.int64("used_memory_kb"), requiredMemoryKB: row.int64("required_memory_kb"),
            idealMemoryKB: row.int64("ideal_memory_kb"), waitType: row.trimmed("wait_type"), waitTimeMilliseconds: row.int64("wait_time") ?? 0,
            blockedBy: row.int("blocked_by").flatMap { $0 > 0 && $0 != sessionID ? $0 : nil }, percentComplete: row.double("percent_complete"),
            planHandle: Admin.hex(row.text("plan_handle")), queryHash: Admin.hex(row.text("query_hash")))
    }

    // MARK: Locks

    /// Locks, identical requests of one session counted together, the awaited ones first. Objects are named wherever
    /// they are; pages, keys, rows and HoBTs only in the database the query runs in. Without `includeDatabaseLocks`, the
    /// shared lock every session holds on its database is left out. At most 5,000 rows.
    static func locksQuery(sessionID: Int? = nil, includeDatabaseLocks: Bool) -> String {
        var conditions = [sessionID.map { "l.request_session_id = \($0)" } ?? "l.request_session_id <> @@SPID"]
        if !includeDatabaseLocks {
            conditions.append("NOT (l.resource_type = N'DATABASE' AND l.request_mode = N'S' AND l.request_status = N'GRANT')")
        }
        return """
            SELECT TOP (5000) l.request_session_id, l.resource_type, l.resource_subtype, DB_NAME(l.resource_database_id) AS database_name,
                   l.resource_associated_entity_id, l.resource_description, l.request_mode, l.request_status, l.request_owner_type, COUNT(*) AS lock_count,
                   CASE WHEN l.resource_type = N'OBJECT'
                        THEN OBJECT_SCHEMA_NAME(CONVERT(int, l.resource_associated_entity_id), l.resource_database_id)
                        ELSE OBJECT_SCHEMA_NAME(p.object_id) END AS schema_name,
                   CASE WHEN l.resource_type = N'OBJECT'
                        THEN OBJECT_NAME(CONVERT(int, l.resource_associated_entity_id), l.resource_database_id)
                        ELSE OBJECT_NAME(p.object_id) END AS object_name
            FROM sys.dm_tran_locks AS l
            LEFT JOIN sys.partitions AS p ON l.resource_type IN (N'PAGE', N'KEY', N'RID', N'HOBT') AND l.resource_database_id = DB_ID()
                 AND p.hobt_id = l.resource_associated_entity_id
            WHERE \(conditions.joined(separator: " AND "))
            GROUP BY l.request_session_id, l.resource_type, l.resource_subtype, l.resource_database_id, l.resource_associated_entity_id,
                     l.resource_description, l.request_mode, l.request_status, l.request_owner_type, p.object_id
            ORDER BY CASE l.request_status WHEN N'WAIT' THEN 0 WHEN N'CONVERT' THEN 1 ELSE 2 END, l.request_session_id, l.resource_type, l.request_mode;
            """
    }

    static func lock(from row: Admin.Row) throws -> SQLServerLock {
        guard let sessionID = row.int("request_session_id") else { throw DatabaseError.invalidReply(InvalidReplyError(field: "request_session_id")) }
        var object: String?
        if let name = row.text("object_name") {
            object = row.text("schema_name").map { $0 + "." + name } ?? name
        }
        return SQLServerLock(
            sessionID: sessionID, resourceType: row.trimmed("resource_type") ?? "", resourceSubtype: row.trimmed("resource_subtype"),
            database: row.text("database_name"), object: object, resourceDescription: row.trimmed("resource_description"),
            entityID: row.int64("resource_associated_entity_id").flatMap { $0 == 0 ? nil : $0 }, mode: row.trimmed("request_mode") ?? "",
            status: row.trimmed("request_status") ?? "GRANT", ownerType: row.trimmed("request_owner_type"), count: row.int("lock_count") ?? 1)
    }
}
