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
        "exec master.sys.xp_instance_regwrite", "alter schema", "exec sys.sp_testlinkedserver", "create schema", "drop schema",
        "alter database scoped configuration", "exec sys.sp_setapprole",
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

    static var rules: [Rule] { statusRules + securityRules + propertyRules + healthRules + logRules + reportRules + topologyRules + azureRules }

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
        Rule(fragments: ["select convert(int, actual_state) as actual_state from sys.database_query_store_options"]) { request in
            table(["actual_state"], [[request.database == "pugshop" ? "2" : "0"]])
        },
        Rule(fragments: ["as first_start from sys.query_store_runtime_stats as rs"]) { _ in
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

    /// A list of names as the area's queries send them: `[{"n":"a"},{"n":"b"}]`.
    static func names(_ list: [String]) -> String? {
        list.isEmpty ? nil : "[" + list.map { "{\"n\":\"\($0)\"}" }.joined(separator: ",") + "]"
    }

    /// The name in `function(N'…')` in a query, as the canned runs keep it (lower case).
    static func argument(of function: String, in key: String) -> String? {
        guard let start = key.range(of: function + "(n'") else { return nil }
        let rest = key[start.upperBound...]
        guard let end = rest.range(of: "')") else { return nil }
        return String(rest[..<end.lowerBound])
    }

    // MARK: Security

    static let loginRows: [(name: String, type: String, roles: [String], disabled: Bool, locked: Bool, database: String)] = [
        ("##MS_PolicyEventProcessingLogin##", "S", [], true, false, "master"), ("pug", "S", ["sysadmin"], false, false, "master"),
        ("reporting", "S", ["monitoring"], false, false, "pugshop"), ("sa", "S", ["sysadmin"], false, false, "master"),
        ("shop_admin", "S", [], false, true, "pugshop"), ("shop_app", "S", [], false, false, "pugshop"),
    ]

    static let securityRules: [Rule] = [
        Rule(fragments: ["from sys.server_principals as sp", "left join sys.sql_logins as sl"]) { _ in
            table(["principal_id", "name", "type", "sid", "is_disabled", "create_date", "modify_date", "default_database_name", "default_language_name",
                   "is_policy_checked", "is_expiration_checked", "is_locked", "is_expired", "is_must_change", "days_until_expiration", "password_last_set",
                   "bad_password_count", "credential_name", "certificate_name", "asymmetric_key_name", "connect_state", "server_roles"],
                  loginRows.enumerated().map { index, login in
                [String(256 + index), login.name, login.type, "0x\(String(format: "%032X", 0xA1B2 + index))", login.disabled ? "1" : "0", before(90 * 86_400),
                 before(5 * 86_400), login.database, "us_english", "1", login.name == "shop_admin" ? "1" : "0", login.locked ? "1" : "0", "0", "0",
                 login.name == "shop_admin" ? "12" : nil, before(30 * 86_400), login.locked ? "5" : "0", nil, nil, nil, "G", names(login.roles)]
            })
        },
        Rule(fragments: ["from sys.server_principals as r", "where r.type = 'r'"]) { _ in
            let fixed = ["sysadmin", "securityadmin", "serveradmin", "setupadmin", "processadmin", "diskadmin", "dbcreator", "bulkadmin", "##MS_ServerStateReader##"]
            return table(["principal_id", "name", "is_fixed_role", "owner_name", "members"],
                         fixed.enumerated().map { index, name in
                [String(3 + index), name, "1", "sa", names(name == "sysadmin" ? ["pug", "sa"] : [])]
            } + [["2", "public", "0", "sa", nil], ["300", "monitoring", "0", "sa", names(["reporting"])]])
        },
        Rule(fragments: ["from sys.credentials as c"]) { _ in
            table(["credential_id", "name", "credential_identity", "create_date", "modify_date", "provider_name"],
                  [["65536", "https://pugbackups.blob.core.windows.net/sql", "SHARED ACCESS SIGNATURE", before(40 * 86_400), before(10 * 86_400), nil]])
        },
        Rule(fragments: ["from sys.server_audits as a"]) { _ in
            table(["audit_id", "name", "audit_guid", "type", "on_failure", "queue_delay", "is_enabled", "predicate", "log_file_path", "max_file_size",
                   "max_rollover_files", "max_files", "reserve_disk_space", "status_desc", "status_time", "audit_file_path", "create_date", "modify_date"],
                  [["65536", "pug_audit", "4A3C2B1D-0E0F-4A1B-9C2D-3E4F5A6B7C8D", "FL", "0", "1000", "1", nil, "/var/opt/mssql/audit/", "256", "10", "0", "0",
                    "STARTED", before(2 * 86_400), "/var/opt/mssql/audit/pug_audit_0.sqlaudit", before(60 * 86_400), before(2 * 86_400)]])
        },
        Rule(fragments: ["from sys.server_audit_specifications as s"]) { _ in
            table(["specification_id", "name", "audit_name", "is_enabled", "create_date", "modify_date"], [["65536", "pug_logins", "pug_audit", "1", before(60 * 86_400), nil]])
                + table(["specification_id", "audit_action_name"], [["65536", "FAILED_LOGIN_GROUP"], ["65536", "SUCCESSFUL_LOGIN_GROUP"]])
        },
        Rule(fragments: ["has_dbaccess(name) = 1"]) { request in
            // The twins host's server has its two databases whose names differ only in how an accent is written too.
            let twins: [[String?]] = request.server.collation == SampleSQLServer.twinsCollation ? SampleSQLServer.twinDatabases.map { [$0.name] } : []
            return table(["name"], [["master"], ["model"], ["msdb"], ["tempdb"], ["analytics"], ["pugshop"]] + twins)
        },
        Rule(fragments: ["from (select 1 as one) as o", "guest_enabled"]) { request in
            request.database == "pugshop" && request.key.contains("dp.sid = 0x")
                ? table(["user_name", "default_schema_name", "roles", "guest_enabled"], [["shop_app", "dbo", names(["db_datareader", "db_datawriter"]), "0"]])
                : table(["user_name", "default_schema_name", "roles", "guest_enabled"], [[nil, nil, nil, request.database == "msdb" ? "1" : "0"]])
        },
        Rule(fragments: ["from sys.database_principals as dp", "owned_schemas"]) { _ in
            table(["principal_id", "name", "type", "authentication_type", "default_schema_name", "default_language_name", "create_date", "modify_date", "sid",
                   "login_name", "is_orphaned", "connect_state", "owned_schemas", "roles"], [
                ["1", "dbo", "S", "1", "dbo", nil, before(400 * 86_400), nil, "0x01", "sa", "0", "G", names(["dbo"]), names(["db_owner"])],
                ["2", "guest", "S", "0", "guest", nil, before(400 * 86_400), nil, "0x00", nil, "0", nil, names(["guest"]), nil],
                ["3", "INFORMATION_SCHEMA", "S", "0", nil, nil, before(400 * 86_400), nil, nil, nil, "0", nil, names(["INFORMATION_SCHEMA"]), nil],
                ["4", "sys", "S", "0", nil, nil, before(400 * 86_400), nil, nil, nil, "0", nil, names(["sys"]), nil],
                ["5", "shop_app", "S", "1", "dbo", nil, before(200 * 86_400), nil, "0xA1B7", "shop_app", "0", "G", nil, names(["db_datareader", "db_datawriter", "order_clerks"])],
                ["6", "reporting", "S", "1", "dbo", nil, before(150 * 86_400), nil, "0xA1B4", "reporting", "0", "G", nil, names(["db_datareader"])],
                ["7", "old_etl", "S", "1", "dbo", nil, before(500 * 86_400), nil, "0xBEEF", nil, "1", "G", nil, nil],
                ["8", "audit_reader", "S", "0", "audit", nil, before(80 * 86_400), nil, nil, nil, "0", "G", names(["audit"]), names(["db_datareader"])],
            ])
        },
        Rule(fragments: ["from sys.database_principals as r", "where r.type = 'r'"]) { _ in
            let fixed = ["db_owner", "db_accessadmin", "db_securityadmin", "db_ddladmin", "db_backupoperator", "db_datareader", "db_datawriter",
                         "db_denydatareader", "db_denydatawriter"]
            let members: [String: [String]] = ["db_owner": ["dbo"], "db_datareader": ["shop_app", "reporting", "audit_reader"], "db_datawriter": ["shop_app"]]
            return table(["principal_id", "name", "is_fixed_role", "owner_name", "create_date", "modify_date", "members", "owned_schemas"],
                         [["0", "public", "0", "dbo", nil, nil, nil, nil]] + fixed.enumerated().map { index, name in
                [String(16_384 + index), name, "1", "dbo", nil, nil, names(members[name] ?? []), names([name])]
            } + [["9", "order_clerks", "0", "dbo", before(30 * 86_400), nil, names(["shop_app"]), nil]])
        },
        Rule(fragments: ["from sys.database_principals as a", "where a.type = 'a'"]) { _ in
            table(["principal_id", "name", "default_schema_name", "create_date", "modify_date", "owned_schemas"], [["10", "pug_kiosk", "dbo", before(20 * 86_400), nil, nil]])
        },
        Rule(fragments: ["from sys.schemas as s", "object_count"]) { _ in
            table(["schema_id", "name", "owner_name", "object_count"], [
                ["6", "audit", "audit_reader", "1"], ["16384", "db_owner", "db_owner", "0"], ["1", "dbo", "dbo", "9"], ["2", "guest", "guest", "0"],
                ["3", "INFORMATION_SCHEMA", "INFORMATION_SCHEMA", "0"], ["5", "sales", "dbo", "2"], ["4", "sys", "sys", "0"],
            ])
        },
        Rule(fragments: [", user_name(p.grantee_principal_id) as grantee"]) { request in
            let columns = ["class", "major_id", "minor_id", "permission_name", "state", "grantee", "grantee_type", "grantor", "database_name", "securable_schema",
                           "securable_name", "column_name"]
            var rows: [[String?]] = [
                ["1", "901578250", "0", "SELECT", "G", "shop_app", "SQL_USER", "dbo", request.database, "dbo", "Orders", nil],
                ["1", "901578250", "0", "INSERT", "G", "shop_app", "SQL_USER", "dbo", request.database, "dbo", "Orders", nil],
                ["1", "901578250", "0", "UPDATE", "G", "shop_app", "SQL_USER", "dbo", request.database, "dbo", "Orders", nil],
                ["1", "901578250", "0", "SELECT", "G", "reporting", "SQL_USER", "dbo", request.database, "dbo", "Orders", nil],
                ["1", "901578250", "0", "SELECT", "W", "order_clerks", "DATABASE_ROLE", "dbo", request.database, "dbo", "Orders", nil],
                ["1", "901578250", "0", "DELETE", "D", "old_etl", "SQL_USER", "dbo", request.database, "dbo", "Orders", nil],
                ["1", "901578250", "2", "SELECT", "G", "audit_reader", "SQL_USER", "dbo", request.database, "dbo", "Orders", "total"],
            ]
            if request.key.contains("p.grantee_principal_id = database_principal_id("), let grantee = argument(of: "database_principal_id", in: request.key) {
                rows = rows.filter { $0[5]?.lowercased() == grantee }
            }
            return table(columns, rows)
        },
        Rule(fragments: ["sys.server_permissions as p"]) { request in
            let columns = ["class", "major_id", "minor_id", "permission_name", "state", "grantee", "grantee_type", "grantor", "securable_name", "column_name"]
            var rows: [[String?]] = [
                ["100", "0", "0", "CONNECT SQL", "G", "shop_app", "SQL_LOGIN", "sa", nil, nil],
                ["100", "0", "0", "CONNECT SQL", "G", "reporting", "SQL_LOGIN", "sa", nil, nil],
                ["100", "0", "0", "VIEW SERVER STATE", "G", "reporting", "SQL_LOGIN", "sa", nil, nil],
                ["100", "0", "0", "VIEW ANY DEFINITION", "W", "monitoring", "SERVER_ROLE", "sa", nil, nil],
            ]
            if request.key.contains("p.grantee_principal_id = suser_id("), let grantee = argument(of: "suser_id", in: request.key) {
                rows = rows.filter { $0[5]?.lowercased() == grantee }
            }
            return table(columns, rows)
        },
        Rule(fragments: ["from sys.fn_builtin_permissions("]) { request in
            let lists: [String: (parent: String?, names: [String])] = [
                "object": ("SCHEMA", ["ALTER", "CONTROL", "DELETE", "EXECUTE", "INSERT", "RECEIVE", "REFERENCES", "SELECT", "TAKE OWNERSHIP", "UPDATE",
                                      "VIEW CHANGE TRACKING", "VIEW DEFINITION"]),
                "server": (nil, ["ADMINISTER BULK OPERATIONS", "ALTER ANY CONNECTION", "ALTER ANY DATABASE", "ALTER ANY LOGIN", "ALTER SETTINGS", "CONNECT SQL",
                                 "CONTROL SERVER", "CREATE ANY DATABASE", "SHUTDOWN", "VIEW ANY DATABASE", "VIEW ANY DEFINITION", "VIEW SERVER PERFORMANCE STATE",
                                 "VIEW SERVER STATE"]),
                "database": ("SERVER", ["ALTER", "BACKUP DATABASE", "CONNECT", "CONTROL", "CREATE PROCEDURE", "CREATE TABLE", "CREATE VIEW", "DELETE", "EXECUTE",
                                        "INSERT", "SELECT", "SHOWPLAN", "UPDATE", "VIEW DATABASE STATE", "VIEW DEFINITION"]),
                "schema": ("DATABASE", ["ALTER", "CONTROL", "DELETE", "EXECUTE", "INSERT", "REFERENCES", "SELECT", "TAKE OWNERSHIP", "UPDATE", "VIEW DEFINITION"]),
            ]
            let className = argument(of: "sys.fn_builtin_permissions", in: request.key) ?? ""
            let list = lists[className] ?? ("DATABASE", ["ALTER", "CONTROL", "TAKE OWNERSHIP", "VIEW DEFINITION"])
            return table(["permission_name", "covering_permission_name", "parent_class_desc", "parent_covering_permission_name"], list.names.map { name in
                [name, name == "CONTROL" || name == "CONTROL SERVER" ? nil : (list.parent == nil ? "CONTROL SERVER" : "CONTROL"), list.parent,
                 list.parent == nil ? nil : (name == "CONTROL" ? "CONTROL" : name)]
            })
        },
        Rule(fragments: ["sys.fn_my_permissions("]) { request in
            let names = request.key.contains("n'reporting'") ? ["SELECT", "VIEW DEFINITION"] : request.key.contains("n'old_etl'") ? ["SELECT"]
                : ["SELECT", "INSERT", "UPDATE", "VIEW DEFINITION", "CONNECT SQL"]
            return table(["permission_name", "subentity_name"], names.map { [$0, ""] })
        },
    ]

    // MARK: Properties

    static let configurationRows: [(name: String, value: Int64, inUse: Int64, minimum: Int64, maximum: Int64, dynamic: Bool, advanced: Bool, text: String)] = [
        ("Agent XPs", 1, 1, 0, 1, true, true, "Enable or disable Agent XPs"),
        ("backup compression default", 1, 1, 0, 1, true, false, "Enable compression of backups by default"),
        ("blocked process threshold (s)", 0, 0, 0, 86_400, true, true, "Blocked process reporting threshold"),
        ("clr enabled", 0, 0, 0, 1, true, false, "CLR user code execution enabled in the server"),
        ("contained database authentication", 0, 0, 0, 1, true, false, "Enables contained databases and contained authentication"),
        ("cost threshold for parallelism", 50, 50, 0, 32_767, true, true, "cost threshold for parallelism"),
        ("Database Mail XPs", 0, 0, 0, 1, true, true, "Enable or disable Database Mail XPs"),
        ("default language", 0, 0, 0, 9_999, true, false, "default language"),
        ("fill factor (%)", 90, 0, 0, 100, false, true, "Default fill factor percentage"),
        ("max degree of parallelism", 4, 0, 0, 32_767, true, true, "maximum degree of parallelism"),
        ("max server memory (MB)", 6_144, 6_144, 128, 2_147_483_647, true, true, "Maximum size of server memory (MB)"),
        ("min server memory (MB)", 0, 0, 0, 2_147_483_647, true, true, "Minimum size of server memory (MB)"),
        ("nested triggers", 1, 1, 0, 1, true, false, "Allow triggers to be invoked within triggers"),
        ("network packet size (B)", 4_096, 4_096, 512, 32_767, true, true, "Network packet size"),
        ("optimize for ad hoc workloads", 1, 1, 0, 1, true, true, "When this option is set, plan cache size is further reduced for single-use adhoc OLTP workload."),
        ("remote access", 0, 1, 0, 1, false, false, "Allow remote access"),
        ("remote query timeout (s)", 600, 600, 0, 2_147_483_647, true, false, "remote query timeout"),
        ("show advanced options", 1, 1, 0, 1, true, false, "show advanced options"),
        ("user connections", 0, 0, 0, 32_767, false, true, "Number of user connections allowed"),
        ("xp_cmdshell", 0, 0, 0, 1, true, true, "Enable or disable command shell"),
    ]

    static let propertyRules: [Rule] = [
        Rule(fragments: ["serverproperty('servername')) as server_name"]) { request in
            table(["server_name", "instance_name", "edition", "product_version", "product_level", "update_level", "collation", "is_clustered", "is_hadr_enabled",
                   "is_xtp_supported", "is_polybase_installed", "is_integrated_security_only", "language_name", "host_platform", "host_distribution",
                   "host_release", "memory_mb", "cpu_count", "default_data_path", "default_log_path", "default_backup_path", "error_log_path", "start_time"],
                  [[request.server.serverName, nil, request.server.edition, request.server.productVersion, "RTM", "CU28", "SQL_Latin1_General_CP1_CI_AS", "0",
                    "0", "1", "0", "0", "us_english", "Linux", "Ubuntu", "22.04", "8192", "8", "/var/opt/mssql/data/", "/var/opt/mssql/data/",
                    "/var/opt/mssql/backup/", "/var/opt/mssql/log/errorlog", before(3 * 86_400 + 4 * 3600)]])
        },
        Rule(fragments: ["from sys.configurations order by name"]) { _ in
            table(["configuration_id", "name", "value", "value_in_use", "minimum", "maximum", "is_dynamic", "is_advanced", "description"],
                  configurationRows.enumerated().map { index, option in
                [String(100 + index), option.name, String(option.value), String(option.inUse), String(option.minimum), String(option.maximum),
                 option.dynamic ? "1" : "0", option.advanced ? "1" : "0", option.text]
            })
        },
        Rule(fragments: ["serverproperty('isintegratedsecurityonly')) as windows_only"]) { _ in
            table(["windows_only"], [["0"]])
        },
        Rule(fragments: ["suser_sname(d.owner_sid) as owner_name", "from sys.databases as d where d.name = "]) { request in
            let name = argument(of: "where d.name = ", in: request.key.replacingOccurrences(of: "d.name = n'", with: "where d.name = (n'")) ?? "pugshop"
            var values: [String: String] = Dictionary(uniqueKeysWithValues: SQLServerDatabaseOption.allCases.map { ($0.rawValue, "OFF") })
            values["collation"] = "SQL_Latin1_General_CP1_CI_AS"
            values["recoveryModel"] = "FULL"
            values["compatibilityLevel"] = request.server.isAzureSQLDatabase ? "170" : "160"
            values["containment"] = "NONE"
            values["autoCreateStatistics"] = "ON"
            values["autoUpdateStatistics"] = "ON"
            values["defaultFullTextLanguage"] = "1033"
            values["defaultLanguage"] = "us_english"
            values["nestedTriggers"] = "ON"
            values["twoDigitYearCutoff"] = "2049"
            values["defaultCursor"] = "GLOBAL"
            values["delayedDurability"] = "DISABLED"
            values["parameterization"] = "SIMPLE"
            values["pageVerify"] = "CHECKSUM"
            values["targetRecoveryTime"] = "60"
            values["restrictAccess"] = "MULTI_USER"
            values["readCommittedSnapshot"] = request.server.isAzureSQLDatabase ? "ON" : "OFF"
            let options = SQLServerDatabaseOption.allCases.map(\.rawValue)
            return table(["database_id", "name", "state_desc", "owner_name", "create_date", "last_full_backup", "last_log_backup"] + options,
                         [["5", name, name == "archive" ? "OFFLINE" : "ONLINE", "sa", before(200 * 86_400), before(20 * 3600), before(900)]
                            + options.map { values[$0] }])
        },
        Rule(fragments: ["from sys.database_files as f where f.type in (0, 1)"]) { _ in
            table(["size_mb", "free_mb", "user_count"], [["612.0", "143.5", "4"]])
        },
        Rule(fragments: ["as size_pages", "from sys.database_files as f left join sys.filegroups as fg"]) { request in
            table(["file_id", "name", "type_desc", "filegroup_name", "physical_name", "size_pages", "used_pages", "growth", "is_percent_growth", "max_size",
                   "state_desc", "is_read_only"], [
                ["1", request.database, "ROWS", "PRIMARY", "/var/opt/mssql/data/\(request.database).mdf", "49152", "33120", "8192", "0", "-1", "ONLINE", "0"],
                ["3", request.database + "_archive", "ROWS", "ARCHIVE", "/var/opt/mssql/data/\(request.database)_archive.ndf", "12800", "9100", "8192", "0",
                 "1310720", "ONLINE", "1"],
                ["2", request.database + "_log", "LOG", nil, "/var/opt/mssql/data/\(request.database)_log.ldf", "16384", "2048", "10", "1", "268435456",
                 "ONLINE", "0"],
            ])
                + table(["data_space_id", "name", "type_desc", "is_default", "is_read_only", "is_autogrow_all_files", "file_count"], [
                    ["1", "PRIMARY", "ROWS_FILEGROUP", "1", "0", "0", "1"], ["2", "ARCHIVE", "ROWS_FILEGROUP", "0", "1", "0", "1"],
                ])
        },
        Rule(fragments: ["from sys.change_tracking_databases as ct"]) { _ in
            table(["retention_period", "retention_period_units_desc", "is_auto_cleanup_on"], [["2", "DAYS", "1"]])
        },
        Rule(fragments: ["from sys.database_scoped_configurations"]) { _ in
            table(["configuration_id", "name", "value", "value_for_secondary", "is_value_default"], [
                ["1", "MAXDOP", "0", nil, "1"], ["2", "LEGACY_CARDINALITY_ESTIMATION", "0", nil, "1"], ["3", "PARAMETER_SNIFFING", "1", nil, "1"],
                ["4", "QUERY_OPTIMIZER_HOTFIXES", "0", nil, "1"], ["16", "OPTIMIZE_FOR_AD_HOC_WORKLOADS", "1", nil, "0"], ["19", "LAST_QUERY_PLAN_STATS", "0", nil, "1"],
            ])
        },
    ]

    // MARK: Health

    static let healthRules: [Rule] = [
        Rule(fragments: ["sys.dm_db_index_physical_stats(", ") as ips"]) { _ in
            table(["schema_name", "table_name", "index_name", "index_id", "type_desc", "partition_number", "partition_count", "avg_fragmentation_in_percent",
                   "avg_page_space_used_in_percent", "page_count", "record_count"], [
                ["sales", "Invoices", "IX_Invoices_Date", "3", "NONCLUSTERED", "1", "1", "33.4", nil, "12000", nil],
                ["dbo", "Orders", "PK_Orders", "1", "CLUSTERED", "1", "1", "42.5", nil, "5400", nil],
                ["dbo", "Orders", "IX_Orders_Customer", "2", "NONCLUSTERED", "1", "1", "18.2", nil, "2100", nil],
                ["dbo", "Customers", "PK_Customers", "1", "CLUSTERED", "1", "1", "3.1", nil, "1800", nil],
                ["dbo", "OrderLines", "PK_OrderLines", "1", "CLUSTERED", "1", "1", "61.0", nil, "380", nil],
            ])
        },
        Rule(fragments: ["sys.dm_db_column_store_row_group_physical_stats"]) { _ in
            table(["schema_name", "table_name", "index_name", "index_id", "type_desc", "partition_number", "partition_count", "deleted_rows", "total_rows",
                   "size_bytes"], [])
        },
        Rule(fragments: ["sys.dm_db_index_usage_stats as us"]) { _ in
            table(["since"], [[before(3 * 86_400 + 4 * 3600)]])
                + table(["schema_name", "table_name", "index_name", "index_id", "type_desc", "is_primary_key", "is_unique", "is_unique_constraint", "user_seeks",
                         "user_scans", "user_lookups", "user_updates", "last_user_seek", "last_user_scan", "last_user_lookup", "last_user_update", "size_kb"], [
                    ["dbo", "Orders", "IX_Orders_Status", "4", "NONCLUSTERED", "0", "0", "0", "0", "0", "0", "18240", nil, nil, nil, ago(30), "2048"],
                    ["sales", "Invoices", "IX_Invoices_Legacy", "5", "NONCLUSTERED", "0", "0", "0", "0", "0", "0", "920", nil, nil, nil, ago(600), "8800"],
                    ["dbo", "Customers", "IX_Customers_Email", "2", "NONCLUSTERED", "0", "1", "0", "1200", "3", "0", "88", ago(20), ago(4000), nil, ago(900), "512"],
                    ["dbo", "Orders", "PK_Orders", "1", "CLUSTERED", "1", "1", "0", "52000", "120", "1840", "18240", ago(2), ago(60), ago(2), ago(30), "43200"],
                ])
        },
        Rule(fragments: ["sys.dm_db_missing_index_details"]) { _ in
            table(["database_name", "schema_name", "table_name", "equality_columns", "inequality_columns", "included_columns", "user_seeks", "user_scans",
                   "avg_total_user_cost", "avg_user_impact", "last_user_seek", "score"], [
                ["pugshop", "dbo", "Orders", "[status]", "[placed_at]", "[customer_id], [total]", "1840", "12", "12.4", "87.5", ago(40), "200950"],
                ["pugshop", "sales", "Invoices", "[customer_id]", nil, "[amount]", "210", "0", "3.1", "61.2", ago(7200), "39850"],
            ])
        },
        Rule(fragments: ["sys.dm_db_stats_properties(s.object_id, s.stats_id)"]) { _ in
            table(["schema_name", "table_name", "stats_name", "stats_id", "auto_created", "user_created", "no_recompute", "filter_definition", "is_incremental",
                   "last_updated", "rows", "rows_sampled", "steps", "modification_counter", "persisted_sample_percent", "columns"], [
                ["dbo", "Orders", "PK_Orders", "1", "0", "0", "0", nil, "0", before(3 * 86_400), "52000", "52000", "200", "18400", nil, names(["id"])],
                ["dbo", "Orders", "_WA_Sys_00000004_35BCFE0A", "2", "1", "0", "0", nil, "0", before(86_400), "52000", "15400", "180", "900", nil, names(["status"])],
                ["dbo", "Customers", "IX_Customers_Email", "2", "0", "0", "0", nil, "0", before(10 * 86_400), "8100", "8100", "190", "40", nil, names(["email"])],
                ["sales", "Invoices", "IX_Invoices_Date", "3", "0", "0", "0", nil, "0", before(40 * 86_400), "130000", "26000", "200", "41000", nil, names(["issued_at"])],
            ])
        },
        Rule(fragments: ["'lastgoodcheckdbtime'"]) { request in
            // The twins host's two databases whose names differ only in how an accent is written were checked days apart.
            let twins: [[String?]] = request.server.collation == SampleSQLServer.twinsCollation
                ? [[SampleSQLServer.twinDatabases[0].name, before(5 * 86_400)], [SampleSQLServer.twinDatabases[1].name, before(86_400)]] : []
            return table(["name", "last_good"], [["analytics", "1900-01-01T00:00:00.000"], ["master", before(6 * 86_400)], ["msdb", before(6 * 86_400)],
                                                 ["pugshop", before(2 * 86_400)]] + twins)
        },
        Rule(fragments: ["dbcc checkdb ("], excluded: ["xp_readerrorlog"]) { request in
            let name = request.key.components(separatedBy: "(n'").dropFirst().first?.prefix { $0 != "'" } ?? "pugshop"
            return info("CHECKDB found 0 allocation errors and 0 consistency errors in database '\(name)'.", request)
        },
    ]

    // MARK: Logs

    /// The made-up error log, newest first: seconds before the sample started, the source and the line.
    static let logLines: [(seconds: Double, source: String, text: String)] = [
        (60, "Logon", "Login failed for user 'shop_admin'. Reason: The account is locked out. [CLIENT: 10.0.4.30]"),
        (240, "spid61", "BACKUP DATABASE successfully processed 49152 pages in 4.120 seconds (93.204 MB/sec)."),
        (300, "Logon", "Login failed for user 'shop_admin'. Reason: Password did not match that for the login provided. [CLIENT: 10.0.4.30]"),
        (900, "spid54", "Configuration option 'max degree of parallelism' changed from 0 to 4. Run the RECONFIGURE statement to install."),
        (2 * 86_400, "spid63", "DBCC CHECKDB (pugshop) executed by sa found 0 errors and repaired 0 errors. Elapsed time: 0 hours 0 minutes 4 seconds."),
        (3 * 86_400, "spid52", "Recovery is complete. This is an informational message only. No user action is required."),
        (3 * 86_400 + 4 * 3600, "Server", "SQL Server is now ready for client connections. This is an informational message; no user action is required."),
        (3 * 86_400 + 4 * 3600 + 5, "Server", "Server is listening on [ 'any' <ipv4> 1433]."),
        (3 * 86_400 + 4 * 3600 + 9, "Server", "Microsoft SQL Server 2022 (RTM-CU28) (KB5046059) - 16.0.4135.4 (X64) Developer Edition (64-bit) on Linux (Ubuntu 22.04)"),
        (9 * 86_400, "spid66", "DBCC CHECKDB (pugshop) executed by sa found 0 errors and repaired 0 errors. Elapsed time: 0 hours 0 minutes 5 seconds."),
    ]

    /// `SampleSQLServer.twinsHost`'s log adds a check of each of its two databases whose names differ only in how an
    /// accent is written, at their last good checks, one of the second run with an option, and more than a page of the
    /// first's failing checks every 20 minutes since: a search for the second's name finds them all, as SQL Server's may.
    static let twinLogLines: [(seconds: Double, source: String, text: String)] = {
        let twins = SampleSQLServer.twinDatabases.map(\.name)
        let failing = (1...55).map { index -> (seconds: Double, source: String, text: String) in
            (Double(index) * 1200, "spid7\(index % 10)",
             "DBCC CHECKDB (\(twins[0])) WITH no_infomsgs executed by sa found 3 errors and repaired 0 errors. Elapsed time: 0 hours 0 minutes 2 seconds.")
        }
        return failing + [
            (86_400, "spid64", "DBCC CHECKDB (\(twins[1])) executed by sa found 0 errors and repaired 0 errors. Elapsed time: 0 hours 0 minutes 2 seconds."),
            (4 * 86_400, "spid62", "DBCC CHECKDB (\(twins[1]), noindex) executed by sa found 0 errors and repaired 0 errors. Elapsed time: 0 hours 0 minutes 1 seconds."),
            (5 * 86_400, "spid65", "DBCC CHECKDB (\(twins[0])) executed by sa found 0 errors and repaired 0 errors. Elapsed time: 0 hours 0 minutes 2 seconds."),
        ]
    }()

    static let logRules: [Rule] = [
        Rule(fragments: ["exec sys.xp_enumerrorlogs"]) { _ in
            table(["utc_offset_seconds"], [["0"]])
                + table(["Archive #", "Date", "Log File Size (Byte)"], [
                    ["0", iso(launched).replacingOccurrences(of: "T", with: " "), "48120"], ["1", before(3 * 86_400 + 4 * 3600).replacingOccurrences(of: "T", with: " "), "102400"],
                    ["2", before(9 * 86_400).replacingOccurrences(of: "T", with: " "), "88000"],
                ])
        },
        Rule(fragments: ["exec sys.xp_readerrorlog"]) { request in
            // The arguments: archive, log, then the two search texts (N'…' or NULL), the range and the order.
            let arguments = (request.key.components(separatedBy: "exec sys.xp_readerrorlog").last ?? "").split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            let terms = arguments.dropFirst(2).prefix(2).compactMap { argument -> String? in
                argument.hasPrefix("n'") ? String(argument.dropFirst(2).dropLast()) : nil
            }
            let log = request.server.collation == SampleSQLServer.twinsCollation ? (logLines + twinLogLines).sorted { $0.seconds < $1.seconds } : logLines
            // From the second page on, the lines at or before the time the last page ended (`@end`, in UTC here).
            let end = request.key.components(separatedBy: "@end datetime = dateadd(second, @offset, convert(datetime2, '").dropFirst().first
                .map { String($0.prefix(23)).uppercased() }
            let lines = log.filter { line in
                terms.allSatisfy { line.text.lowercased().contains($0) } && (end.map { before(line.seconds) <= $0 } ?? true)
            }
            return table(["utc_offset_seconds"], [["0"]])
                + table(["LogDate", "ProcessInfo", "Text"], lines.map { [before($0.seconds).replacingOccurrences(of: "T", with: " "), $0.source, $0.text] })
        },
    ]

    // MARK: Reports

    static let reportRules: [Rule] = [
        Rule(fragments: ["as [running requests]", "as [open transactions]"]) { request in
            table(["Server", "Version", "Edition", "Started", "Processors", "Memory (MB)", "Committed (MB)", "User sessions", "Running requests", "Open transactions"],
                  [[request.server.serverName, request.server.productVersion, request.server.edition, before(3 * 86_400 + 4 * 3600), "8", "8192", "5120", "14",
                    "4", "3"]])
                + table(["Database", "CPU (ms)", "Logical I/O", "Executions"], [
                    ["pugshop", "184220", "9120400", "52010"], ["analytics", "61880", "4410200", "3120"], ["msdb", "1220", "88010", "940"], ["master", "410", "12010", "220"],
                ])
        },
        Rule(fragments: ["from sys.dm_os_memory_clerks"]) { _ in
            table(["Memory in use (MB)", "Memory utilization (%)", "Page faults", "Physical memory low", "Virtual memory low"], [["4180", "100", "118220", "0", "0"]])
                + table(["Total (MB)", "Available (MB)", "State"], [["8192", "1740", "Available physical memory is high"]])
                + table(["Clerk", "Memory (MB)"], [["MEMORYCLERK_SQLBUFFERPOOL", "3120.4"], ["CACHESTORE_SQLCP", "410.2"], ["CACHESTORE_OBJCP", "120.8"],
                                                   ["MEMORYCLERK_SOSNODE", "88.1"], ["USERSTORE_DBMETADATA", "40.6"], ["MEMORYCLERK_SQLGENERAL", "22.0"]])
                + table(["Counter", "Value"], [["Database pages", "399411"], ["Memory Grants Outstanding", "1"], ["Memory Grants Pending", "0"],
                                               ["Page life expectancy", "41022"], ["Target pages", "786432"], ["Target Server Memory (KB)", "6291456"],
                                               ["Total Server Memory (KB)", "4280320"]])
        },
        Rule(fragments: ["as [reserved (kb)]"]) { _ in
            table(["Schema", "Table", "Rows", "Reserved (KB)", "Data (KB)", "Indexes (KB)", "Unused (KB)"], [
                ["sales", "Invoices", "130000", "96000", "71200", "22400", "2400"], ["dbo", "Orders", "52000", "61200", "43200", "16800", "1200"],
                ["dbo", "OrderLines", "180400", "30400", "27600", "2400", "400"], ["dbo", "Customers", "8100", "6400", "4800", "1400", "200"],
                ["audit", "Changes", "22000", "4200", "3900", "200", "100"],
            ])
        },
        // Azure SQL Database's automatic backups of the last week, newest first.
        Rule(fragments: ["as [in retention] from sys.dm_database_backups"]) { _ in
            func time(_ seconds: Double) -> String { String(ago(seconds).replacingOccurrences(of: "T", with: " ").prefix(19)) }
            return table(["Type", "Started", "Finished", "In retention"], (0..<7).map { day in
                let finished = Double(day) * 86_400 + 1800
                return [day == 6 ? "Full" : (day % 2 == 0 ? "Differential" : "Log"), time(finished + 300), time(finished), "1"]
            })
        },
    ]

    // MARK: Topology

    static let topologyRules: [Rule] = [
        Rule(fragments: ["from sys.resource_governor_configuration as c"]) { _ in
            table(["is_enabled", "max_outstanding_io_per_volume", "classifier", "classifier_definition"],
                  [["1", "0", "dbo.rg_classifier",
                    "CREATE FUNCTION dbo.rg_classifier() RETURNS sysname WITH SCHEMABINDING AS\nBEGIN\n    RETURN CASE WHEN APP_NAME() LIKE N'Pug Reports%' THEN N'reports' ELSE N'default' END;\nEND"]])
                + table(["pool_id", "name", "min_cpu_percent", "max_cpu_percent", "cap_cpu_percent", "min_memory_percent", "max_memory_percent",
                         "min_iops_per_volume", "max_iops_per_volume", "total_cpu_usage_ms", "used_memory_kb", "active_memgrant_count"], [
                    ["1", "internal", "0", "100", "100", "0", "100", "0", "0", "88120", "402112", "0"],
                    ["2", "default", "0", "100", "100", "0", "100", "0", "0", "4412880", "3580112", "2"],
                    ["256", "reporting", "0", "40", "50", "0", "30", "0", "500", "912440", "880112", "1"],
                ])
                + table(["group_id", "name", "pool_id", "pool_name", "importance", "request_max_memory_grant_percent", "request_max_cpu_time_sec",
                         "request_memory_grant_timeout_sec", "max_dop", "group_max_requests", "total_request_count", "active_request_count",
                         "queued_request_count", "total_cpu_usage_ms", "blocked_task_count"], [
                    ["1", "internal", "1", "internal", "Medium", "25", "0", "0", "0", "0", "1220", "0", "0", "88120", "0"],
                    ["2", "default", "2", "default", "Medium", "25", "0", "0", "0", "0", "1840220", "3", "0", "4412880", "2"],
                    ["256", "reports", "256", "reporting", "Low", "15", "0", "0", "2", "0", "41220", "1", "0", "912440", "0"],
                ])
        },
        Rule(fragments: ["select convert(int, serverproperty('ishadrenabled')) as is_hadr_enabled"]) { _ in
            table(["is_hadr_enabled"], [["0"]])
        },
        Rule(fragments: ["from sys.servers as s where s.is_linked = 1"]) { _ in
            table(["server_id", "name", "product", "provider", "data_source", "location", "provider_string", "catalog", "rpc_out", "data_access",
                   "connect_timeout", "query_timeout", "modify_date"],
                  [["1", "ARCHIVE01", "SQL Server", "MSOLEDBSQL", "archive01.internal,1433", nil, nil, "archive", "1", "1", "0", "0", before(120 * 86_400)]])
                + table(["server_id", "local_login", "uses_self_credential", "remote_name"], [["1", nil, "0", "linked_reader"], ["1", "reporting", "1", nil]])
        },
    ]

    // MARK: Azure SQL Database

    static let azureRules: [Rule] = [
        Rule(fragments: ["from sys.database_firewall_rules"]) { _ in
            table(["id", "name", "start_ip_address", "end_ip_address", "create_date", "modify_date"],
                  [["1", "build_agents", "198.51.100.0", "198.51.100.255", before(30 * 86_400), before(30 * 86_400)]])
        },
        Rule(fragments: ["from sys.firewall_rules"]) { _ in
            table(["id", "name", "start_ip_address", "end_ip_address", "create_date", "modify_date"], [
                ["1", "AllowAllWindowsAzureIps", "0.0.0.0", "0.0.0.0", before(300 * 86_400), before(300 * 86_400)],
                ["2", "office", "203.0.113.10", "203.0.113.10", before(60 * 86_400), before(8 * 86_400)],
            ])
        },
        Rule(fragments: ["from sys.resource_stats"]) { request in
            let now = (Date().timeIntervalSince1970 / 300).rounded(.down) * 300
            return table(["start_time", "end_time", "database_name", "sku", "storage_in_megabytes", "allocated_storage_in_megabytes", "avg_cpu_percent",
                          "avg_data_io_percent", "avg_log_write_percent", "max_worker_percent", "max_session_percent", "dtu_limit", "cpu_limit"],
                         (0..<96).map { step in
                let start = now - Double(step + 1) * 300
                return [iso(Date(timeIntervalSince1970: start)), iso(Date(timeIntervalSince1970: start + 300)), request.database, "GeneralPurpose", "612.0", "1024.0",
                        String(format: "%.2f", 30 + 20 * sin(start / 3000)), String(format: "%.2f", 10 + 7 * cos(start / 2400)),
                        String(format: "%.2f", 5 + 3 * sin(start / 1800)), String(format: "%.2f", 6 + 2 * sin(start / 5000)), "3.0", nil, "2"]
            })
        },
        Rule(fragments: ["databasepropertyex(db_name(), 'serviceobjective')"]) { request in
            table(["database_name", "edition", "service_objective", "max_size_bytes", "elastic_pool_name"],
                  [[request.database, "GeneralPurpose", "GP_S_Gen5_2", "34359738368", nil]])
        },
        Rule(fragments: ["from sys.dm_operation_status"]) { request in
            table(["major_resource_id", "operation", "state_desc", "percent_complete", "start_time", "last_modify_time", "error_code", "error_desc"],
                  [[request.database, "ALTER DATABASE", "COMPLETED", "100", before(12 * 86_400), before(12 * 86_400 - 300), nil, nil]])
        },
        Rule(fragments: ["from sys.database_automatic_tuning_options"]) { _ in
            table(["desired_state_desc", "actual_state_desc"], [["INHERIT", "AUTO"]])
                + table(["name", "desired_state_desc", "actual_state_desc", "reason_desc"], [
                    ["CREATE_INDEX", "DEFAULT", "OFF", "INHERITED_FROM_SERVER"], ["DROP_INDEX", "DEFAULT", "OFF", "INHERITED_FROM_SERVER"],
                    ["FORCE_LAST_GOOD_PLAN", "DEFAULT", "ON", "INHERITED_FROM_SERVER"], ["MAINTAIN_INDEX", "DEFAULT", "OFF", "INHERITED_FROM_SERVER"],
                ])
                + table(["name", "type", "reason", "valid_since", "last_refresh", "state", "is_executable_action", "is_revertable_action",
                         "execute_action_start_time", "execute_action_initiated_by", "details"],
                        [["PR_1", "FORCE_LAST_GOOD_PLAN", "Average query CPU time changed from 4.1 ms to 39.8 ms", before(2 * 86_400), before(3600),
                          "{\"currentValue\":\"Verifying\"}", "1", "1", before(2 * 86_400), "System", nil]])
        },
        Rule(fragments: ["from sys.dm_geo_replication_link_status"]) { _ in
            table(["link_guid", "partner_server", "partner_database", "replication_state_desc", "role_desc", "secondary_allow_connections_desc",
                   "last_replication", "replication_lag_sec"],
                  [["7C2E1B44-2F0A-4C9B-8B11-5A4D2E7F9C01", "pugshop-dr", "pugshop", "CATCH_UP", "PRIMARY", "ALL", ago(4), "0"]])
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
        // A made-up session never has the reading connection's own ID.
        return table(columns, rows.filter { $0[0] != String(request.processID) || $0[26] == "1" })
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
