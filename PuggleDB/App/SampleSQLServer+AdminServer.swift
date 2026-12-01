#if DEBUG
import Foundation
import PuggleDBKit

/// The AdminServer area's canned data for the sample SQL Server (see `SampleSQLServerCanned`): answers to the queries
/// Server Status, security, properties, health, logs, reports, the topology views and Azure Settings run, matched by
/// the fragments of SQL that tell them apart (`SampleSQLServerAdmin.rules`), and success for the changes they apply.
/// Server Status's counters grow with the clock, so two readings make believable rates.
nonisolated extension SampleSQLServerData {
    static var adminServer: SampleSQLServerCanned {
        var canned = SampleSQLServerCanned()
        canned.respond = { request in SampleSQLServerAdmin.answer(request) }
        return canned
    }
}

/// The AdminServer area's answers, rule by rule.
nonisolated enum SampleSQLServerAdmin {
    /// One kind of query: the fragments its SQL (as the canned runs keep it: lower case, single spaces) holds, and
    /// what it gets back.
    struct Rule: Sendable {
        let fragments: [String]
        var excluded: [String] = []
        let answer: @Sendable (SampleSQLServerRequest) -> [RelationalEvent]

        func matches(_ key: String) -> Bool {
            fragments.allSatisfy { key.contains($0) } && !excluded.contains { key.contains($0) }
        }
    }

    static func answer(_ request: SampleSQLServerRequest) -> [RelationalEvent]? {
        guard request.procedure == nil else { return nil }
        let key = request.key
        for rule in rules where rule.matches(key) { return rule.answer(request) }
        if changePrefixes.contains(where: { key.hasPrefix($0) }) { return [] }
        return nil
    }

    /// The statements the area's sheets apply, which the sample accepts without doing anything.
    static let changePrefixes = [
        "kill ", "create login", "alter login", "drop login", "alter server role", "create server role", "drop server role", "create credential",
        "alter credential", "drop credential", "create database scoped credential", "create user", "alter user", "drop user", "create role",
        "alter role", "drop role", "create application role", "alter application role", "drop application role", "alter authorization",
        "grant ", "deny ", "revoke ", "exec sys.sp_configure", "exec sp_configure", "reconfigure", "alter database", "alter index",
        "update statistics", "exec sys.sp_updatestats", "create index", "create nonclustered index", "drop index", "exec sys.sp_cycle_errorlog",
        "exec msdb.dbo.sp_cycle_agent_errorlog", "create server audit", "alter server audit", "drop server audit", "exec sp_set_firewall_rule",
        "exec sp_delete_firewall_rule", "exec sp_set_database_firewall_rule", "exec sp_delete_database_firewall_rule", "exec sys.sp_set_firewall_rule",
        "exec sys.sp_delete_firewall_rule", "exec sys.sp_set_database_firewall_rule", "exec sys.sp_delete_database_firewall_rule",
        "exec master.sys.xp_instance_regwrite", "alter schema",
    ]

    // MARK: Building results

    static let text = RelationalColumnType(name: "nvarchar(4000)", category: .text)

    /// A result set of text columns.
    static func table(_ columns: [String], _ rows: [[String?]]) -> [RelationalEvent] {
        SampleSQLServerData.result(columns.map { RelationalColumn(name: $0, type: text) }, rows)
    }

    /// An informational message, as PRINT and DBCC send them.
    static func info(_ message: String, _ request: SampleSQLServerRequest) -> [RelationalEvent] {
        [.message(RelationalMessage(severity: .info, code: "0", number: 0, state: 1, level: 0, message: message, line: 1, server: request.server.serverName))]
    }

    /// A time as the area's queries write it: ISO 8601 in UTC.
    static func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withFullTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return String(formatter.string(from: date).dropLast())
    }

    static func ago(_ seconds: Double) -> String { iso(Date().addingTimeInterval(-seconds)) }

    /// When the sample first answered: sessions signed in a fixed time before it, so a session stays the same row
    /// from one refresh to the next.
    static let launched = Date()

    static func before(_ seconds: Double) -> String { iso(launched.addingTimeInterval(-seconds)) }

    /// Seconds on the sample's clock: counters grow with it, faster and slower in turn.
    static var clock: Double { Date().timeIntervalSince1970 - 1_764_000_000 }

    /// A counter that grows by `rate` a second on average, `swing` more or less over a `period` of seconds.
    static func counter(rate: Double, swing: Double, period: Double, base: Double = 0) -> String {
        let t = clock
        return String(Int64(base + rate * t + swing * period * sin(t / period)))
    }

    // MARK: The rules

    static var rules: [Rule] { statusRules }

    /// Server Status: the charts' counters, processes, details, waits, file I/O, the plan cache, Query Store, running
    /// queries, locks and Azure SQL Database's resource use.
    static let statusRules: [Rule] = [
        Rule(fragments: ["sys.dm_exec_input_buffer("]) { request in
            let session = Int(request.key.components(separatedBy: "sys.dm_exec_input_buffer(").last?.prefix { $0.isNumber } ?? "") ?? 0
            let batch = processBatches[session] ?? "SELECT 1"
            return table(["event_type", "event_info"], [["Language Event", batch]])
                + table(["statement_text", "batch_text", "object_database", "object_schema", "object_name"],
                        session == 60 ? [["SELECT o.id, o.total FROM dbo.Orders AS o WHERE o.status = @status", batch, nil, nil, nil]]
                            : session == 54 ? [["UPDATE dbo.Orders SET status = N'shipped' WHERE id = @id", batch, "pugshop", "dbo", "usp_ShipOrder"]] : [])
                + lockTable(session == 53 ? [53] : session == 54 ? [54] : [])
        },
        Rule(fragments: ["from sys.dm_os_sys_info as si", "batch requests/sec"]) { request in
            sample(request, azure: false)
        },
        Rule(fragments: ["sys.dm_io_virtual_file_stats(db_id(), null) as v) as io_bytes", "batch requests/sec"]) { request in
            sample(request, azure: true)
        },
        Rule(fragments: ["from sys.dm_exec_sessions as s", "outer apply (select top (1) er.*"]) { request in
            processes(request)
        },
        Rule(fragments: ["wait_time_ms, signal_wait_time_ms from sys.dm_"]) { request in
            let t = clock
            return table(["sampled_at", "ms_ticks"], [[iso(Date()), String(Int64(t * 1000))]])
                + table(["wait_type", "waiting_tasks_count", "wait_time_ms", "signal_wait_time_ms"], [
                    ["LCK_M_X", counter(rate: 0.4, swing: 0.2, period: 9), counter(rate: 420, swing: 200, period: 9), counter(rate: 10, swing: 4, period: 9)],
                    ["PAGEIOLATCH_SH", counter(rate: 30, swing: 10, period: 7), counter(rate: 160, swing: 60, period: 7), counter(rate: 8, swing: 3, period: 7)],
                    ["CXPACKET", counter(rate: 12, swing: 6, period: 11), counter(rate: 240, swing: 120, period: 11), counter(rate: 30, swing: 10, period: 11)],
                    ["SOS_SCHEDULER_YIELD", counter(rate: 90, swing: 30, period: 5), counter(rate: 70, swing: 30, period: 5), counter(rate: 70, swing: 30, period: 5)],
                    ["WRITELOG", counter(rate: 40, swing: 15, period: 13), counter(rate: 55, swing: 20, period: 13), counter(rate: 2, swing: 1, period: 13)],
                    ["ASYNC_NETWORK_IO", counter(rate: 6, swing: 3, period: 17), counter(rate: 35, swing: 15, period: 17), counter(rate: 1, swing: 0.5, period: 17)],
                    ["LAZYWRITER_SLEEP", counter(rate: 1, swing: 0, period: 10), counter(rate: 1000, swing: 0, period: 10), "0"],
                ])
                + table(["wait_type", "tasks", "wait_ms"], [["LCK_M_X", "2", "18450"], ["PAGEIOLATCH_SH", "1", "12"]])
        },
        Rule(fragments: ["sys.dm_io_virtual_file_stats(", "num_of_reads"]) { request in
            fileIO(request)
        },
        Rule(fragments: ["from sys.dm_exec_query_stats as qs group by qs.query_hash"]) { _ in
            table(["query_hash", "executions", "worker_time_us", "physical_reads", "logical_writes", "logical_reads", "elapsed_time_us", "plan_count",
                   "last_execution"], queryTotals.map { query in
                [query.hash, counter(rate: query.perSecond, swing: query.perSecond / 3, period: 13), counter(rate: query.perSecond * query.cpuUS, swing: query.perSecond * query.cpuUS / 4, period: 11),
                 counter(rate: query.perSecond * 3, swing: 1, period: 9), counter(rate: query.perSecond * 2, swing: 1, period: 9),
                 counter(rate: query.perSecond * query.reads, swing: query.perSecond * query.reads / 4, period: 7),
                 counter(rate: query.perSecond * query.cpuUS * 1.6, swing: query.perSecond * query.cpuUS / 3, period: 11), String(query.plans), ago(2)]
            })
                + table(["query_hash", "cpu_time", "reads", "writes", "logical_reads", "total_elapsed_time"], [])
                + table(["sampled_at"], [[iso(Date())]])
        },
        Rule(fragments: ["sys.dm_exec_plan_attributes(l.plan_handle)"]) { _ in
            table(["query_hash", "plan_handle", "statement_start_offset", "statement_end_offset", "statement_text", "database_name"],
                  queryTotals.map { [$0.hash, "0x0600050042A1B2C3D4E5F60718293A4B5C6D7E8F", "0", "-1", $0.text, "pugshop"] })
        },
        Rule(fragments: ["from sys.database_query_store_options"], excluded: ["desired_state"]) { request in
            table(["actual_state"], [[request.database == "pugshop" ? "2" : "0"]])
        },
        Rule(fragments: ["from sys.query_store_runtime_stats as rs"]) { _ in
            table(["query_id", "sampled_at", "first_start", "executions", "query_hash", "query_sql_text", "cpu_us", "physical_reads", "logical_writes",
                   "logical_reads", "duration_us", "plan_count", "last_execution"], [
                ["41", iso(Date()), ago(3600), "18240", "0x8D3A11F0C2B4E507", "SELECT TOP (20) * FROM dbo.Orders WHERE customer_id = @p ORDER BY placed_at DESC",
                 "9120000000", "1200", "0", "912000", "11400000000", "1", ago(4)],
                ["57", iso(Date()), ago(3600), "960", "0x19FF0A2D77C3E1B4", "UPDATE dbo.Products SET stock = stock - @n WHERE id = @id",
                 "1440000000", "80", "960", "3840", "2100000000", "2", ago(30)],
            ])
        },
        Rule(fragments: ["from sys.dm_exec_requests as r", "requested_memory_kb"]) { _ in
            table(["session_id", "request_id", "start_time", "database_name", "statement_text", "command", "elapsed_ms", "cpu_ms", "physical_reads",
                   "logical_writes", "logical_reads", "row_count", "requested_memory_kb", "granted_memory_kb", "used_memory_kb", "required_memory_kb",
                   "ideal_memory_kb", "wait_type", "wait_time", "blocked_by", "percent_complete", "plan_handle", "query_hash"], [
                ["60", "0", ago(14), "pugshop", "SELECT o.id, o.total FROM dbo.Orders AS o WHERE o.status = @status", "SELECT", "14210", "9800", "12", "0",
                 "184220", "5120", "8192", "8192", "2048", "1024", "16384", "CXPACKET", "3", nil, "0", "0x0600050042A1B2C3D4E5F60718293A4B5C6D7E8F",
                 "0x8D3A11F0C2B4E507"],
                ["54", "0", ago(18), "pugshop", "UPDATE dbo.Orders SET status = N'shipped' WHERE id = @id", "UPDATE", "18450", "2", "0", "0", "6", "0",
                 nil, nil, nil, nil, nil, "LCK_M_X", "18450", "53", "0", nil, "0x19FF0A2D77C3E1B4"],
            ])
        },
        Rule(fragments: ["from sys.dm_tran_locks as l"]) { request in
            lockTable([53, 54, 55, 60])
        },
        Rule(fragments: ["from sys.dm_db_resource_stats"]) { _ in
            let now = Date().timeIntervalSince1970
            let last = (now / 15).rounded(.down) * 15
            return table(["end_time", "avg_cpu_percent", "avg_data_io_percent", "avg_log_write_percent", "avg_memory_usage_percent", "xtp_storage_percent",
                          "max_worker_percent", "max_session_percent", "avg_instance_cpu_percent", "avg_instance_memory_percent", "dtu_limit", "cpu_limit"],
                         (0..<40).map { step in
                let t = last - Double(step) * 15
                return [iso(Date(timeIntervalSince1970: t)), String(format: "%.2f", 34 + 18 * sin(t / 120)), String(format: "%.2f", 12 + 8 * sin(t / 90)),
                        String(format: "%.2f", 6 + 4 * cos(t / 75)), "41.5", nil, "8.0", "3.5", "22.0", "48.0", nil, "2"]
            })
        },
        Rule(fragments: [" with statusonly"]) { request in
            info("SPID \(request.key.dropFirst(5).prefix { $0.isNumber }): transaction rollback in progress. Estimated rollback completion: 100%. Estimated time remaining: 0 seconds.", request)
        },
    ]

    /// The made-up sessions' last batches.
    static let processBatches: [Int: String] = [
        53: "BEGIN TRANSACTION;\nUPDATE dbo.Orders SET status = N'packing' WHERE id = 1001;\n-- …and then nothing: the transaction stays open",
        54: "EXEC dbo.usp_ShipOrder @id = 1001;",
        55: "SELECT * FROM dbo.Orders WHERE id = 1001;",
        60: "SELECT o.id, o.total FROM dbo.Orders AS o WHERE o.status = @status;",
        61: "BACKUP DATABASE [pugshop] TO DISK = N'/var/opt/mssql/backup/pugshop.bak' WITH COMPRESSION, CHECKSUM;",
    ]

    private static func sample(_ request: SampleSQLServerRequest, azure: Bool) -> [RelationalEvent] {
        let waits = table(["wait_type", "tasks"], [["LCK_M_X", "2"], ["PAGEIOLATCH_SH", "1"], ["CXPACKET", "1"], ["LAZYWRITER_SLEEP", "1"]])
        let io = counter(rate: 3_200_000, swing: 2_000_000, period: 11, base: 9_000_000_000)
        let batches = counter(rate: 150, swing: 80, period: 13, base: 4_000_000)
        if azure {
            return table(["sampled_at", "io_bytes", "batch_requests", "user_sessions", "active_requests"], [[iso(Date()), io, batches, "9", "2"]]) + waits
        }
        return table(["sampled_at", "ms_ticks", "cpu_count", "sql_cpu_ms", "io_bytes", "batch_requests", "user_sessions", "active_requests", "server_start"],
                     [[iso(Date()), String(Int64(clock * 1000)), "8", counter(rate: 2400, swing: 1200, period: 9, base: 50_000_000), io, batches, "14", "4",
                       before(3 * 86_400 + 4 * 3600)]]) + waits
    }

    private static func processes(_ request: SampleSQLServerRequest) -> [RelationalEvent] {
        let columns = ["session_id", "login_time", "is_user_process", "login_name", "database_name", "task_state", "command", "program_name", "host_name",
                       "client_net_address", "wait_duration_ms", "wait_type", "wait_resource", "blocked_by", "memory_kb", "workload_group", "status",
                       "open_transaction_count", "percent_complete", "cpu_ms", "reads", "writes", "logical_reads", "request_start", "last_request_start",
                       "last_request_end", "is_own"]
        let started = before(3 * 86_400)
        func row(_ id: Int, user: Bool = true, login: String = "pug", database: String? = "pugshop", task: String? = nil, command: String? = nil,
                 app: String = "Pug Shop Web", host: String? = "web-01", address: String? = "10.0.4.21", waitMS: Int? = nil, waitType: String? = nil,
                 resource: String? = nil, blockedBy: Int? = nil, memory: Int = 48, status: String = "sleeping", transactions: Int = 0,
                 percent: Double? = nil, cpu: Int = 120, own: Bool = false, since: Double = 600) -> [String?] {
            [String(id), user ? before(since + 400) : started, user ? "1" : "0", login, database, task, command, app, host, address, waitMS.map(String.init),
             waitType, resource, blockedBy.map(String.init), String(memory), "default", status, String(transactions), percent.map { String($0) },
             String(cpu), "40", "2", "1200", task == nil ? nil : ago(since), ago(since + 2), task == nil ? ago(since) : ago(since + 3), own ? "1" : "0"]
        }
        let rows: [[String?]] = [
            row(1, user: false, login: "sa", database: "master", task: "SUSPENDED", command: "XE TIMER", app: "", host: nil, address: nil, status: "background"),
            row(2, user: false, login: "sa", database: "master", task: "SUSPENDED", command: "LAZY WRITER", app: "", host: nil, address: nil, status: "background"),
            row(3, user: false, login: "sa", database: "master", task: "SUSPENDED", command: "LOG WRITER", app: "", host: nil, address: nil, status: "background"),
            row(request.processID, login: request.server.login, database: request.database, task: "RUNNING", command: "SELECT", app: "PuggleDB",
                host: "my-mac", address: "127.0.0.1", status: "running", own: true, since: 0),
            row(53, login: "shop_app", app: "Pug Shop Web", status: "sleeping", transactions: 1, cpu: 31, since: 92),
            row(54, login: "shop_app", task: "SUSPENDED", command: "UPDATE", waitMS: 18_450, waitType: "LCK_M_X",
                resource: "KEY: 5:72057594043039744 (8194443284a0)", blockedBy: 53, status: "suspended", transactions: 1, cpu: 2, since: 18),
            row(55, login: "reporting", app: "Pug Reports", host: "bi-02", address: "10.0.7.9", waitMS: 9_120, waitType: "LCK_M_S",
                resource: "KEY: 5:72057594043039744 (8194443284a0)", blockedBy: 54, status: "suspended", cpu: 1, since: 9),
            row(60, login: "reporting", task: "RUNNING", command: "SELECT", app: "Pug Reports", host: "bi-02", address: "10.0.7.9", waitMS: 3,
                waitType: "CXPACKET", memory: 8192, status: "running", cpu: 9800, since: 14),
            row(61, login: "sa", database: "pugshop", task: "SUSPENDED", command: "BACKUP DATABASE", app: "PuggleDB backup task", host: "my-mac",
                address: "127.0.0.1", waitMS: 40, waitType: "BACKUPIO", status: "suspended", percent: 42.5, cpu: 3100, since: 240),
            row(64, login: "shop_app", app: "Pug Shop Web", host: "web-02", address: "10.0.4.22", status: "sleeping", since: 4),
        ]
        return table(columns, rows)
    }

    private static func fileIO(_ request: SampleSQLServerRequest) -> [RelationalEvent] {
        let files: [(db: Int, file: Int, name: String, logical: String, path: String, kind: String, read: Double, write: Double)] = [
            (1, 1, "master", "master", "/var/opt/mssql/data/master.mdf", "ROWS", 2_000, 500),
            (2, 1, "tempdb", "tempdev", "/var/opt/mssql/data/tempdb.mdf", "ROWS", 400_000, 900_000),
            (2, 2, "tempdb", "templog", "/var/opt/mssql/data/templog.ldf", "LOG", 1_000, 300_000),
            (5, 1, "pugshop", "pugshop", "/var/opt/mssql/data/pugshop.mdf", "ROWS", 2_600_000, 700_000),
            (5, 2, "pugshop", "pugshop_log", "/var/opt/mssql/data/pugshop_log.ldf", "LOG", 4_000, 450_000),
            (6, 1, "analytics", "analytics", "/var/opt/mssql/data/analytics.mdf", "ROWS", 1_100_000, 40_000),
        ]
        let rows = files.map { file -> [String?] in
            [String(file.db), String(file.file), file.name, file.logical, file.path, file.kind,
             counter(rate: file.read / 65_536 + 1, swing: file.read / 200_000, period: 9), counter(rate: file.read, swing: file.read / 2, period: 9),
             counter(rate: file.read / 65_536 * 4, swing: file.read / 100_000, period: 9),
             counter(rate: file.write / 65_536 + 1, swing: file.write / 200_000, period: 7), counter(rate: file.write, swing: file.write / 2, period: 7),
             counter(rate: file.write / 65_536 * 2, swing: file.write / 150_000, period: 7), String(Int64(file.read * 400 + 8_388_608)), String(Int64(clock * 1000))]
        }
        return table(["database_id", "file_id", "database_name", "logical_name", "physical_name", "type_desc", "num_of_reads", "num_of_bytes_read",
                      "io_stall_read_ms", "num_of_writes", "num_of_bytes_written", "io_stall_write_ms", "size_on_disk_bytes", "sample_ms"], rows)
    }

    /// The plan cache's made-up queries: hash, text, executions a second, processor microseconds and logical reads per run, plans.
    static let queryTotals: [(hash: String, text: String, perSecond: Double, cpuUS: Double, reads: Double, plans: Int)] = [
        ("0x8D3A11F0C2B4E507", "SELECT TOP (20) * FROM dbo.Orders WHERE customer_id = @p ORDER BY placed_at DESC", 5, 9_000, 50, 1),
        ("0x19FF0A2D77C3E1B4", "UPDATE dbo.Products SET stock = stock - @n WHERE id = @id", 1.5, 1_500, 4, 2),
        ("0x5C70D1E2A3B4F607", "SELECT c.name, SUM(o.total) FROM dbo.Customers AS c JOIN dbo.Orders AS o ON o.customer_id = c.id GROUP BY c.name", 0.2, 120_000, 18_000, 9),
    ]

    static func lockTable(_ sessions: [Int]) -> [RelationalEvent] {
        let all: [Int: [[String?]]] = [
            53: [["53", "KEY", nil, "pugshop", "72057594043039744", "(8194443284a0)", "X", "GRANT", "TRANSACTION", "1", "dbo", "Orders"],
                 ["53", "OBJECT", nil, "pugshop", "901578250", nil, "IX", "GRANT", "TRANSACTION", "1", "dbo", "Orders"],
                 ["53", "PAGE", nil, "pugshop", "72057594043039744", "1:312", "IX", "GRANT", "TRANSACTION", "1", "dbo", "Orders"]],
            54: [["54", "KEY", nil, "pugshop", "72057594043039744", "(8194443284a0)", "X", "WAIT", "TRANSACTION", "1", "dbo", "Orders"],
                 ["54", "OBJECT", nil, "pugshop", "901578250", nil, "IX", "GRANT", "TRANSACTION", "1", "dbo", "Orders"]],
            55: [["55", "KEY", nil, "pugshop", "72057594043039744", "(8194443284a0)", "S", "WAIT", "TRANSACTION", "1", "dbo", "Orders"]],
            60: [["60", "OBJECT", nil, "pugshop", "901578250", nil, "IS", "GRANT", "TRANSACTION", "1", "dbo", "Orders"],
                 ["60", "PAGE", nil, "pugshop", "72057594043039744", "1:300", "S", "GRANT", "TRANSACTION", "12", "dbo", "Orders"]],
        ]
        let rows = sessions.flatMap { all[$0] ?? [] }.sorted { ($0[7] == "GRANT" ? 1 : 0) < ($1[7] == "GRANT" ? 1 : 0) }
        return table(["request_session_id", "resource_type", "resource_subtype", "database_name", "resource_associated_entity_id", "resource_description",
                      "request_mode", "request_status", "request_owner_type", "lock_count", "schema_name", "object_name"], rows)
    }
}
#endif
