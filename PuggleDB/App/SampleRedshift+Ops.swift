#if DEBUG
import Foundation
import PuggleDBKit

/// What the made-up account answers for the Ops area: running queries, sessions, locks, query history and WLM queues (the SYS_ views, and the STV_ and STL_ views on a
/// provisioned cluster), with CANCEL and PG_TERMINATE_BACKEND, from the activity in `SampleRedshiftOps`.
nonisolated extension SampleRedshiftData {
    /// The answer to one of the area's statements; nil for any other.
    static func opsAnswer(to text: String, upper: String, parameters: [RelationalParameter], state: inout SampleRedshiftSessionState)
        -> [RelationalEvent]? {
        SampleRedshiftOps.answer(to: text, upper: upper, state: state)
    }
}

/// The made-up account's activity, as the operations tools read it: who's signed in, what's running and what ran this
/// week, the open transactions and their locks, and WLM's queues. Times count back from now, so the lists look live.
///
/// - Redshift's own session (`rdsdb`) fetches a sample for its statistics.
/// - `analyst` runs a report (`reportSession`), and has a second session (`idleSession`) whose DELETE left its
///   transaction open, holding the write lock on `public.events`.
/// - `loader`'s INSERT into `public.events` waits for that lock (`loadSession`).
/// - `IAM:jane`'s SELECT waits in WLM's queue (`queuedSession`).
/// - The history has a statement that used the result cache, a failed COPY, a canceled query, a statement too long for
///   SYS_QUERY_HISTORY's 4,000 characters (`longStatementID`), one of Redshift's own, and one from two days ago in
///   `analytics`.
///
/// The statements are taken apart by a small reader: the select list (a column, `alias.column`, or anything `AS name`),
/// the view after the outer FROM, WHERE's conditions joined by AND (`=`, `<>`, `<`, `<=`, `>`, `>=`, `IN (…)`, `LIKE` and
/// `ILIKE`, on a column or `TRIM(column)`, with `'…'::timestamp` times), ORDER BY and LIMIT. A statement it can't read,
/// or one naming a column the view doesn't have, isn't the area's, so another area may answer it.
///
/// As on Redshift, a regular user sees only their own rows of the views that show others' work, and no rows of
/// STV_LOCKS; a Serverless workgroup has no STV_ or STL_ views ("relation … does not exist").
nonisolated enum SampleRedshiftOps {
    // MARK: Sessions

    /// A made-up session signed in beside the ones the made-up connections open (`SampleRedshiftSession`).
    struct Session: Sendable {
        let id: Int
        let user: String
        var database = "dev"
        /// Seconds since it signed in.
        let signedInAgo: Double
        /// Its idle timeout in seconds; 0 for none.
        var timeout = 0
    }

    /// Redshift's own, fetching a sample for its statistics.
    static let systemSession = 1_073_840_801
    /// `analyst`, running a report.
    static let reportSession = 1_073_840_810
    /// `analyst` again: a DELETE left its transaction open, holding the write lock on `public.events`.
    static let idleSession = 1_073_840_815
    /// `loader`, whose INSERT into `public.events` waits for that lock.
    static let loadSession = 1_073_840_822
    /// `IAM:jane`, whose SELECT waits in WLM's queue.
    static let queuedSession = 1_073_840_830
    /// A process ID no session has.
    static let missingSession = 1_073_899_999

    static let sessions: [Session] = [
        Session(id: systemSession, user: "rdsdb", signedInAgo: 86_400),
        Session(id: reportSession, user: "analyst", signedInAgo: 600),
        Session(id: idleSession, user: "analyst", signedInAgo: 1_800),
        Session(id: loadSession, user: "loader", signedInAgo: 300, timeout: 3_600),
        Session(id: queuedSession, user: "IAM:jane", signedInAgo: 60),
    ]

    /// Sessions that have ended, as SYS_SESSION_HISTORY still lists them.
    static let endedSessions: [Session] = [
        Session(id: 1_073_830_001, user: "puggle", signedInAgo: 7_500),
        Session(id: 1_073_830_003, user: "loader", signedInAgo: 3_700, timeout: 3_600),
    ]

    // MARK: Statements

    /// A running statement's numbers on a provisioned cluster: its query in STV_INFLIGHT and WLM's task for it.
    struct Live: Sendable {
        let query: Int64
        let task: Int64
        /// Whether it's running on the compute nodes (in STV_INFLIGHT); a statement waiting in WLM's queue isn't yet.
        var inflight = true
        /// Whether WLM lists it (STV_WLM_QUERY_STATE); Redshift's own statements aren't.
        var inWLM = true
        var slots = 1
        /// STV_WLM_QUERY_STATE's state: "Running", "QueuedWaiting"…
        var wlmState = "Running"
    }

    /// A made-up statement in SYS_QUERY_HISTORY.
    struct Statement: Sendable {
        let id: Int64
        let session: Int
        let transaction: Int64
        let user: String
        var database = "dev"
        /// SELECT, INSERT, COPY, DDL, UTILITY…
        let type: String
        /// planning, queued, running, returning, success, failed or canceled.
        let status: String
        var label = "default"
        /// Seconds since it started.
        let startedAgo: Double
        /// Seconds it took, for one that's done.
        var seconds = 0.0
        /// Seconds in WLM's queue, compiling, planning and waiting for locks.
        var queued = 0.0
        var compile = 0.0
        var planning = 0.0
        var lockWait = 0.0
        var rows: Int64 = 0
        var bytes: Int64 = 0
        /// The statement whose cached result it returned.
        var cacheSource: Int64?
        var error = ""
        var serviceClass = 100
        var priority = "normal"
        /// As it was written, newlines and all.
        let text: String
        /// Running on a provisioned cluster: its live numbers.
        var live: Live?
        /// Done on a provisioned cluster: the queries STL_QUERY lists for it.
        var clusterQueries: [Int64] = []

        var isRunning: Bool { ["planning", "queued", "running", "returning"].contains(status) }
    }

    /// The statement too long for SYS_QUERY_HISTORY: SYS_QUERY_TEXT has it in two pieces.
    static let longStatementID: Int64 = 9_005

    /// A SELECT of more than 5,000 characters over many lines, with a backslash in it, so the logs escape both.
    static let longStatement: String = {
        var lines = ["SELECT o.customer_id,"]
        for amount in stride(from: 5, through: 300, by: 5) {
            lines.append("  SUM(CASE WHEN o.status = 'open' AND o.total > \(amount) THEN o.total ELSE 0 END) AS open_over_\(amount),")
        }
        lines += ["  COUNT(*) AS orders", "FROM public.orders o", "WHERE o.status <> 'back\\slash'", "GROUP BY o.customer_id"]
        return lines.joined(separator: "\n")
    }()

    static let statements: [Statement] = [
        // Running now.
        Statement(id: 9_101, session: reportSession, transaction: 70_001, user: "analyst", type: "SELECT", status: "running", label: "reports",
                  startedAgo: 95, compile: 0.4, planning: 0.1,
                  text: "SELECT c.city, SUM(o.total) AS total\nFROM public.orders o\nJOIN public.customers c ON c.id = o.customer_id\nGROUP BY c.city",
                  live: Live(query: 41_101, task: 51_101)),
        Statement(id: 9_102, session: loadSession, transaction: 70_002, user: "loader", type: "INSERT", status: "running", startedAgo: 40,
                  serviceClass: 101, priority: "high",
                  text: "INSERT INTO public.events (at, kind, payload)\nSELECT at, 'visit', NULL FROM spectrum.clicks",
                  live: Live(query: 41_102, task: 51_102, slots: 2)),
        Statement(id: 9_103, session: queuedSession, transaction: 70_003, user: "IAM:jane", type: "SELECT", status: "queued", startedAgo: 12,
                  text: "SELECT * FROM public.open_orders",
                  live: Live(query: 41_103, task: 51_103, inflight: false, wlmState: "QueuedWaiting")),
        Statement(id: 9_104, session: systemSession, transaction: 70_004, user: "rdsdb", type: "SELECT", status: "running", label: "metrics",
                  startedAgo: 3, serviceClass: 15, text: "padb_fetch_sample: select count(*) from public.orders",
                  live: Live(query: 41_104, task: 51_104, inWLM: false)),
        // Done: the idle session's DELETE, whose transaction is still open.
        Statement(id: 9_010, session: idleSession, transaction: 70_010, user: "analyst", type: "DELETE", status: "success", startedAgo: 1_500,
                  seconds: 0.2, text: "DELETE FROM public.events WHERE kind = 'test'", clusterQueries: [88_010]),
        // Done this week.
        Statement(id: 9_001, session: 1_073_830_001, transaction: 60_001, user: "puggle", type: "SELECT", status: "success", startedAgo: 7_200,
                  seconds: 1.85, compile: 0.12, planning: 0.03, rows: 3, bytes: 96,
                  text: "SELECT city, COUNT(*) AS customers FROM public.customers GROUP BY city", clusterQueries: [88_001, 88_002]),
        Statement(id: 9_002, session: 1_073_830_002, transaction: 60_002, user: "analyst", type: "SELECT", status: "success", startedAgo: 6_600,
                  seconds: 0.012, rows: 3, bytes: 96, cacheSource: 9_001,
                  text: "SELECT city, COUNT(*) AS customers FROM public.customers GROUP BY city"),
        Statement(id: 9_003, session: 1_073_830_003, transaction: 60_003, user: "loader", type: "COPY", status: "failed", startedAgo: 3_600,
                  seconds: 4.2, error: "Load into table 'events' failed. Check 'sys_load_error_detail' system table for details.",
                  serviceClass: 101, priority: "high",
                  text: "COPY public.events FROM 's3://pugshop-lake/events/2026-12-06/' IAM_ROLE 'arn:aws:iam::123456789012:role/pugshop-copy' "
                      + "FORMAT AS JSON 'auto'",
                  clusterQueries: [88_003]),
        Statement(id: 9_004, session: 1_073_830_004, transaction: 60_004, user: "IAM:jane", type: "SELECT", status: "canceled", startedAgo: 2_400,
                  seconds: 30, error: "Query (9004) cancelled on user's request.", text: "SELECT * FROM spectrum.clicks ORDER BY at",
                  clusterQueries: [88_004]),
        Statement(id: longStatementID, session: 1_073_830_005, transaction: 60_005, user: "puggle", type: "SELECT", status: "success",
                  startedAgo: 1_200, seconds: 2.5, compile: 0.8, planning: 0.2, rows: 2, bytes: 1_024, text: longStatement,
                  clusterQueries: [88_005]),
        Statement(id: 9_006, session: 1_073_830_006, transaction: 60_006, user: "rdsdb", type: "UTILITY", status: "success", label: "maintenance",
                  startedAgo: 1_800, seconds: 0.4, serviceClass: 15, text: "analyze public.orders"),
        Statement(id: 9_007, session: 1_073_830_007, transaction: 60_007, user: "analyst", database: "analytics", type: "SELECT", status: "success",
                  startedAgo: 2 * 86_400 + 300, seconds: 0.9, rows: 2, bytes: 64, text: "SELECT page, COUNT(*) FROM public.visits GROUP BY page"),
    ]

    /// The statements that are running.
    static var running: [Statement] { statements.filter(\.isRunning) }

    // MARK: Transactions and locks

    /// The made-up tables' numbers (`pg_class.oid`, in `dev`), as SVV_TRANSACTIONS and STV_LOCKS name them.
    static let tableIDs: [(id: Int64, schema: String, name: String)] = [
        (108_101, "public", "customers"),
        (108_102, "public", "orders"),
        (108_103, "public", "events"),
    ]

    static let customersID: Int64 = 108_101
    static let ordersID: Int64 = 108_102
    static let eventsID: Int64 = 108_103

    /// A lock in SVV_TRANSACTIONS: on a table, or the transaction's own (`transactionid`).
    struct Lock: Sendable {
        let mode: String
        var table: Int64?
        var granted = true
    }

    /// An open transaction and its locks.
    struct Transaction: Sendable {
        let id: Int64
        let session: Int
        let user: String
        var database = "dev"
        let startedAgo: Double
        let locks: [Lock]
    }

    static let transactions: [Transaction] = [
        Transaction(id: 70_010, session: idleSession, user: "analyst", startedAgo: 1_500,
                    locks: [Lock(mode: "AccessShareLock", table: eventsID), Lock(mode: "ShareRowExclusiveLock", table: eventsID),
                            Lock(mode: "ExclusiveLock")]),
        Transaction(id: 70_001, session: reportSession, user: "analyst", startedAgo: 95,
                    locks: [Lock(mode: "AccessShareLock", table: customersID), Lock(mode: "AccessShareLock", table: ordersID),
                            Lock(mode: "ExclusiveLock")]),
        Transaction(id: 70_002, session: loadSession, user: "loader", startedAgo: 40,
                    locks: [Lock(mode: "ShareRowExclusiveLock", table: eventsID, granted: false), Lock(mode: "ExclusiveLock")]),
        Transaction(id: 70_003, session: queuedSession, user: "IAM:jane", startedAgo: 12, locks: [Lock(mode: "ExclusiveLock")]),
        Transaction(id: 70_004, session: systemSession, user: "rdsdb", startedAgo: 3, locks: [Lock(mode: "AccessShareLock", table: ordersID)]),
    ]

    // MARK: WLM

    /// A WLM queue (service class) of the made-up cluster, which uses automatic WLM.
    struct Queue: Sendable {
        let serviceClass: Int
        let name: String
        /// Slots and memory per slot; -1 when automatic WLM sets them.
        var slots = -1
        var memory = -1
        /// Milliseconds a query may run; 0 for no limit.
        var timeout = 0
        var queryGroupWildcard = false
        var concurrencyScaling = "off"
        var priority = "normal"
        var queued = 0
        var executing = 0
        var serviced = 0
        var executed = 0
        var evicted = 0
    }

    static let queues: [Queue] = [
        Queue(serviceClass: 5, name: "Superuser queue", slots: 1, memory: 0, serviced: 12, executed: 12),
        Queue(serviceClass: 14, name: "Short query queue", slots: 6, memory: 0, serviced: 340, executed: 340),
        Queue(serviceClass: 15, name: "Maintenance", slots: 1, memory: 0, executing: 1, serviced: 40, executed: 39),
        Queue(serviceClass: 100, name: "Default queue", concurrencyScaling: "auto", queued: 1, executing: 1, serviced: 1_204, executed: 1_190,
              evicted: 2),
        Queue(serviceClass: 101, name: "Loads", timeout: 7_200_000, queryGroupWildcard: true, priority: "high", executing: 1, serviced: 88,
              executed: 87),
    ]

    /// WLM's routing: a condition, and the service class it sends queries to.
    static let classification: [(id: Int, condition: String, serviceClass: Int)] = [
        (1, "(super user) and (query group: superuser)", 5),
        (2, "(user group: etl)", 101),
        (3, "(query group: load*)", 101),
        (4, "(querytype: any)", 100),
    ]

    /// WLM's query monitoring rules.
    static let rules: [(serviceClass: Int, name: String, action: String, metric: String, comparison: String, value: Int, actionValue: String)] = [
        (100, "long_scans", "log", "scan_row_count", ">", 1_000_000_000, ""),
        (101, "stuck_loads", "abort", "query_execution_time", ">", 7_200, ""),
    ]

    static func queueName(_ serviceClass: Int) -> String {
        queues.first { $0.serviceClass == serviceClass }?.name ?? ""
    }

    // MARK: Answers

    /// The views answered here; a Serverless workgroup has none of those that start with `stv_` or `stl_`.
    static let views: Set<String> = [
        "pg_user", "pg_class", "sys_query_history", "sys_query_text", "sys_session_history", "svv_transactions", "stv_recents", "stv_sessions",
        "stv_locks", "stv_wlm_service_class_config", "stv_wlm_service_class_state", "stv_wlm_classification_config", "stv_wlm_qmr_config",
        "stv_wlm_query_state", "stl_query",
    ]

    /// The answer to a statement about the activity; nil for any other.
    static func answer(to text: String, upper: String, state: SampleRedshiftSessionState) -> [RelationalEvent]? {
        let words = upper.split(whereSeparator: { $0.isWhitespace || $0 == "(" || $0 == ")" }).map(String.init)
        switch words.first {
        case "CANCEL":
            guard words.count >= 2, let processID = Int(words[1]) else { return nil }
            if let refusal = refusal(stopping: processID, terminating: false, state: state) { return [.message(refusal)] }
            return [SampleRedshiftData.done("CANCEL")]
        case "SELECT":
            if words.count == 3, ["PG_CANCEL_BACKEND", "PG_TERMINATE_BACKEND"].contains(words[1]), let processID = Int(words[2]) {
                let terminating = words[1] == "PG_TERMINATE_BACKEND"
                if let refusal = refusal(stopping: processID, terminating: terminating, state: state) { return [.message(refusal)] }
                return SampleRedshiftData.rows([(words[1].lowercased(), "integer")], [["1"]])
            }
            return select(text, state: state)
        default:
            return nil
        }
    }

    /// Why a session can't be stopped: there's no such session, or it's another user's and the signed-in user isn't a
    /// superuser. Nil when it can.
    static func refusal(stopping processID: Int, terminating: Bool, state: SampleRedshiftSessionState) -> RelationalMessage? {
        let owner = processID == Int(state.processID) ? state.user : sessions.first { $0.id == processID }?.user
        guard let owner else {
            return SampleRedshiftData.error("XX000", "Session \(processID) does not exist. The session PID might have changed. "
                + "Check the stl_restarted_sessions system table for details.")
        }
        guard owner == state.user || isSuperuser(state.user) else {
            return SampleRedshiftData.error("42501", terminating ? "must be superuser to terminate other users' sessions"
                : "must be superuser to cancel other users' queries")
        }
        return nil
    }

    static func isSuperuser(_ user: String) -> Bool {
        SampleRedshiftData.users.first { $0.name == user }?.isSuperuser ?? false
    }

    static func userID(_ user: String) -> String {
        String(SampleRedshiftData.users.first { $0.name == user }?.id ?? 100)
    }

    /// A SELECT of one of the views: its rows the signed-in user may see that meet WHERE, in ORDER BY's order, up to
    /// LIMIT, with the columns the select list names.
    static func select(_ text: String, state: SampleRedshiftSessionState) -> [RelationalEvent]? {
        guard let parsed = Parsed(text), views.contains(parsed.view) else { return nil }
        if state.deployment == .serverless, parsed.view.hasPrefix("stv_") || parsed.view.hasPrefix("stl_") {
            return [.message(SampleRedshiftData.error("42P01", "relation \"\(parsed.view)\" does not exist"))]
        }
        guard let view = view(parsed.view, parsed: parsed, statement: text, state: state, now: Date()) else { return nil }
        let names = parsed.items
        guard names.allSatisfy(view.columns.contains) else { return nil }

        var rows = view.rows
        if !isSuperuser(state.user) {
            switch view.visibility {
            case .everyone: break
            case .own: rows = rows.filter { $0.user == nil || $0.user == state.user }
            case .superusers: rows = []
            }
        }
        for condition in parsed.conditions {
            var kept: [Row] = []
            for row in rows {
                guard let meets = Condition.meets(row, condition, columns: view.columns) else { return nil }
                if meets { kept.append(row) }
            }
            rows = kept
        }
        guard parsed.order.allSatisfy({ view.columns.contains($0.column) }) else { return nil }
        rows.sort { lhs, rhs in Row.precedes(lhs, rhs, by: parsed.order) }
        if let limit = parsed.limit { rows = Array(rows.prefix(limit)) }
        let columns = names.map { name in (name: name, type: Row.type(of: name, in: view.rows)) }
        return SampleRedshiftData.rows(columns, rows.map { row in names.map { row[$0] } })
    }

    // MARK: The views

    /// A view's rows, the columns a statement may name, and who sees which rows.
    struct View {
        enum Visibility {
            /// Everyone sees every row.
            case everyone
            /// A regular user sees their own rows (`Row.user`), and those that are no one's.
            case own
            /// A regular user sees none.
            case superusers
        }

        let columns: Set<String>
        let rows: [Row]
        var visibility = Visibility.own
    }

    /// A view's made-up rows; nil for a statement the area doesn't answer (PG_USER without `is_current`, PG_CLASS
    /// other than by number).
    static func view(_ name: String, parsed: Parsed, statement text: String, state: SampleRedshiftSessionState, now: Date) -> View? {
        let reader = Statement(id: 9_199, session: Int(state.processID), transaction: 70_099, user: state.user, database: state.database,
                               type: "SELECT", status: "running", startedAgo: 0.05, text: text)
        let provisioned = state.deployment == .provisioned
        switch name {
        case "pg_user":
            guard parsed.items.contains("is_current") else { return nil }
            let rows = SampleRedshiftData.users.map { user in
                Row(["usesysid": String(user.id), "usename": user.name, "usesuper": user.isSuperuser ? "t" : "f",
                     "is_current": user.name == state.user ? "1" : "0"])
            }
            return View(columns: ["usesysid", "usename", "usesuper", "is_current"], rows: rows, visibility: .everyone)
        case "pg_class":
            guard parsed.items == ["oid", "nspname", "relname"] else { return nil }
            let rows = state.database == "dev" ? tableIDs.map { Row(["oid": String($0.id), "nspname": $0.schema, "relname": $0.name]) } : []
            return View(columns: ["oid", "nspname", "relname"], rows: rows, visibility: .everyone)
        case "sys_query_history":
            return historyView(statements + [reader], provisioned: provisioned, now: now)
        case "sys_query_text":
            return textView(statements + [reader])
        case "sys_session_history":
            return sessionHistoryView(state: state, now: now)
        case "svv_transactions":
            return transactionsView(state: state, now: now)
        case "stv_recents":
            return recentsView(running + [reader], now: now)
        case "stv_sessions":
            return clusterSessionsView(state: state, now: now)
        case "stv_locks":
            return locksView(now: now)
        case "stv_wlm_query_state":
            return wlmQueriesView(now: now)
        case "stl_query":
            return clusterQueriesView(now: now)
        default:
            return wlmView(name)
        }
    }

    /// SYS_QUERY_HISTORY: every statement, the reader's own among them. Its text is the logs' (newlines and backslashes
    /// escaped), cut at 4,000 characters, in a CHAR(4000) column; elapsed and queue times count to now for one running,
    /// whose end is SYS's "none" (2000-01-01).
    static func historyView(_ list: [Statement], provisioned: Bool, now: Date) -> View {
        let rows = list.map { statement -> Row in
            let start = now.addingTimeInterval(-statement.startedAgo)
            let running = statement.isRunning
            let elapsed = running ? statement.startedAgo : statement.seconds
            let queued = statement.status == "queued" ? statement.startedAgo : statement.queued
            let lockWait = statement.type == "INSERT" && running ? max(0, statement.startedAgo - 0.05) : statement.lockWait
            let execution = max(0, elapsed - queued - statement.compile - statement.planning - lockWait)
            var row = Row(user: statement.user)
            row["query_id"] = String(statement.id)
            row["session_id"] = String(statement.session)
            row["transaction_id"] = String(statement.transaction)
            row["user_id"] = userID(statement.user)
            row["database_name"] = Row.padded(statement.database, to: 128)
            row["query_type"] = Row.padded(statement.type, to: 32)
            row["status"] = statement.status
            row["query_label"] = Row.padded(statement.label, to: 64)
            row["start_time"] = Row.epoch(start)
            row["start_epoch"] = Row.epoch(start)
            row["end_time"] = running ? Row.noEnd : Row.epoch(start.addingTimeInterval(statement.seconds))
            row["end_epoch"] = row["end_time"]
            row["elapsed_time"] = Row.micros(elapsed)
            row["queue_time"] = Row.micros(queued)
            row["execution_time"] = Row.micros(execution)
            row["returned_rows"] = String(statement.rows)
            row["result_cache_hit"] = statement.cacheSource == nil ? "f" : "t"
            row["error_message"] = Row.padded(statement.error, to: 512)
            row["compile_time"] = Row.micros(statement.compile)
            row["planning_time"] = Row.micros(statement.planning)
            row["lock_wait_time"] = Row.micros(lockWait)
            row["returned_bytes"] = String(statement.bytes)
            row["result_cache_query_id"] = String(statement.cacheSource ?? 0)
            row["service_class_id"] = provisioned ? String(statement.serviceClass) : "-1"
            row["service_class_name"] = provisioned ? queueName(statement.serviceClass) : ""
            row["query_priority"] = provisioned ? statement.priority : ""
            row["short_query_accelerated"] = statement.serviceClass == 14 ? "t" : "f"
            row["compute_type"] = "primary"
            row["usage_limit"] = ""
            row["query_text"] = Row.padded(String(Row.logged(statement.text).prefix(4_000)), to: 4_000)
            return row
        }
        return View(columns: Set(rows.first?.columns ?? []), rows: rows)
    }

    /// SYS_QUERY_TEXT: each statement's logged text in pieces of 4,000 characters, the last padded with blanks.
    static func textView(_ list: [Statement]) -> View {
        var rows: [Row] = []
        for statement in list {
            let logged = Array(Row.logged(statement.text))
            for (sequence, start) in stride(from: 0, to: max(logged.count, 1), by: 4_000).enumerated() {
                let piece = String(logged[start..<min(start + 4_000, logged.count)])
                var row = Row(user: statement.user)
                row["query_id"] = String(statement.id)
                row["user_id"] = userID(statement.user)
                row["sequence"] = String(sequence)
                row["text"] = Row.padded(piece, to: 4_000)
                rows.append(row)
            }
        }
        return View(columns: ["query_id", "user_id", "sequence", "text"], rows: rows)
    }

    /// SYS_SESSION_HISTORY: the sessions signed in (the reader's among them) and two that have ended.
    static func sessionHistoryView(state: SampleRedshiftSessionState, now: Date) -> View {
        let reader = Session(id: Int(state.processID), user: state.user, database: state.database, signedInAgo: 1)
        let listed = (sessions + [reader]).map { ($0, "active") } + endedSessions.map { ($0, "closed") }
        let rows = listed.map { entry -> Row in
            let (session, status) = entry
            var row = Row(user: session.user)
            row["session_id"] = String(session.id)
            row["user_id"] = userID(session.user)
            row["database_name"] = Row.padded(session.database, to: 128)
            row["status"] = Row.padded(status, to: 10)
            row["session_timeout"] = String(session.timeout)
            row["start_time"] = Row.epoch(now.addingTimeInterval(-session.signedInAgo))
            row["start_epoch"] = row["start_time"]
            return row
        }
        return View(columns: ["session_id", "user_id", "database_name", "status", "session_timeout", "start_time", "start_epoch"], rows: rows)
    }

    /// SVV_TRANSACTIONS: one row a lock, the reader's own transaction among them.
    static func transactionsView(state: SampleRedshiftSessionState, now: Date) -> View {
        let reader = Transaction(id: 70_099, session: Int(state.processID), user: state.user, database: state.database, startedAgo: 0.05,
                                 locks: [Lock(mode: "ExclusiveLock")])
        var rows: [Row] = []
        for transaction in transactions + [reader] {
            for lock in transaction.locks {
                var row = Row(user: transaction.user)
                row["txn_owner"] = Row.padded(transaction.user, to: 128)
                row["txn_db"] = Row.padded(transaction.database, to: 128)
                row["xid"] = String(transaction.id)
                row["pid"] = String(transaction.session)
                row["txn_start"] = Row.epoch(now.addingTimeInterval(-transaction.startedAgo))
                row["start_epoch"] = row["txn_start"]
                row["lock_mode"] = Row.padded(lock.mode, to: 24)
                row["lockable_object_type"] = Row.padded(lock.table == nil ? "transactionid" : "relation", to: 14)
                row["relation"] = lock.table.map(String.init)
                row["granted"] = lock.granted ? "t" : "f"
                rows.append(row)
            }
        }
        return View(columns: ["txn_owner", "txn_db", "xid", "pid", "txn_start", "start_epoch", "lock_mode", "lockable_object_type", "relation",
                              "granted"],
                    rows: rows)
    }

    /// STV_RECENTS with STV_INFLIGHT's numbers beside it (as the running-queries statement joins them): the running
    /// statements, and the idle session's last one, done.
    static func recentsView(_ list: [Statement], now: Date) -> View {
        let done = statements.filter { $0.session == idleSession }.map { ($0, "Done") }
        let rows = (list.map { ($0, "Running") } + done).map { entry -> Row in
            let (statement, status) = entry
            let start = now.addingTimeInterval(-statement.startedAgo)
            var row = Row(user: statement.user)
            row["pid"] = String(statement.session)
            row["userid"] = userID(statement.user)
            row["user_name"] = Row.padded(statement.user, to: 50)
            row["db_name"] = Row.padded(statement.database, to: 50)
            row["starttime"] = Row.epoch(start)
            row["start_epoch"] = row["starttime"]
            row["duration"] = Row.micros(status == "Done" ? statement.seconds : statement.startedAgo)
            row["query_text"] = Row.padded(String(statement.text.prefix(600)), to: 600)
            row["status"] = status
            let live = status == "Running" ? statement.live.flatMap { $0.inflight ? $0 : nil } : nil
            row["query"] = live.map { String($0.query) }
            row["xid"] = live.map { _ in String(statement.transaction) }
            row["label"] = live.map { _ in Row.padded(statement.label, to: 30) }
            row["suspended"] = live.map { _ in "0" }
            row["concurrency_scaling_status"] = live.map { _ in "0" }
            return row
        }
        return View(columns: ["pid", "userid", "user_name", "db_name", "starttime", "start_epoch", "duration", "query_text", "status", "query",
                              "xid", "label", "suspended", "concurrency_scaling_status"],
                    rows: rows)
    }

    /// STV_SESSIONS: the sessions signed in, the reader's among them.
    static func clusterSessionsView(state: SampleRedshiftSessionState, now: Date) -> View {
        let reader = Session(id: Int(state.processID), user: state.user, database: state.database, signedInAgo: 1)
        let rows = (sessions + [reader]).map { session -> Row in
            var row = Row(user: session.user)
            row["process"] = String(session.id)
            row["user_name"] = Row.padded(session.user, to: 50)
            row["db_name"] = Row.padded(session.database, to: 50)
            row["timeout_sec"] = String(session.timeout)
            row["starttime"] = Row.epoch(now.addingTimeInterval(-session.signedInAgo))
            row["start_epoch"] = row["starttime"]
            return row
        }
        return View(columns: ["process", "user_name", "db_name", "timeout_sec", "starttime", "start_epoch"], rows: rows)
    }

    /// STV_LOCKS, superusers only: the idle session's write lock on `public.events`.
    static func locksView(now: Date) -> View {
        var row = Row()
        row["table_id"] = String(eventsID)
        row["last_commit"] = Row.epoch(now.addingTimeInterval(-10_800))
        row["last_commit_epoch"] = row["last_commit"]
        row["last_update"] = Row.epoch(now.addingTimeInterval(-1_500))
        row["last_update_epoch"] = row["last_update"]
        row["lock_owner"] = "70010"
        row["lock_owner_pid"] = String(idleSession)
        row["lock_owner_start_ts"] = Row.epoch(now.addingTimeInterval(-1_500))
        row["owner_start_epoch"] = row["lock_owner_start_ts"]
        row["lock_owner_end_ts"] = nil
        row["owner_end_epoch"] = nil
        row["lock_status"] = Row.padded("Holding write lock", to: 22)
        return View(columns: Set(row.columns), rows: [row], visibility: .superusers)
    }

    /// STV_WLM_QUERY_STATE: the running statements WLM lists.
    static func wlmQueriesView(now: Date) -> View {
        let rows = running.compactMap { statement -> Row? in
            guard let live = statement.live, live.inWLM else { return nil }
            let waiting = live.wlmState != "Running"
            var row = Row(user: statement.user)
            row["xid"] = String(statement.transaction)
            row["task"] = String(live.task)
            row["query"] = String(live.query)
            row["service_class"] = String(statement.serviceClass)
            row["slot_count"] = String(live.slots)
            row["wlm_start_time"] = Row.epoch(now.addingTimeInterval(-statement.startedAgo))
            row["start_epoch"] = row["wlm_start_time"]
            row["state"] = Row.padded(live.wlmState, to: 16)
            row["queue_time"] = Row.micros(waiting ? statement.startedAgo : statement.queued)
            row["exec_time"] = Row.micros(waiting ? 0 : statement.startedAgo)
            row["query_priority"] = Row.padded(statement.priority.capitalized, to: 20)
            return row
        }
        return View(columns: ["xid", "task", "query", "service_class", "slot_count", "wlm_start_time", "start_epoch", "state", "queue_time",
                              "exec_time", "query_priority"],
                    rows: rows)
    }

    /// STL_QUERY with STL_WLM_QUERY's queue and times beside it: the queries finished statements ran as, a tenth of a
    /// second apart.
    static func clusterQueriesView(now: Date) -> View {
        var rows: [Row] = []
        for statement in statements {
            let start = now.addingTimeInterval(-statement.startedAgo)
            for (index, query) in statement.clusterQueries.enumerated() {
                let begun = start.addingTimeInterval(0.1 * Double(index))
                var row = Row(user: statement.user)
                row["query"] = String(query)
                row["pid"] = String(statement.session)
                row["xid"] = String(statement.transaction)
                row["label"] = Row.padded(statement.label, to: 320)
                row["starttime"] = Row.epoch(begun)
                row["start_epoch"] = row["starttime"]
                row["end_epoch"] = Row.epoch(start.addingTimeInterval(statement.seconds))
                row["aborted"] = statement.status == "success" ? "0" : "1"
                row["concurrency_scaling_status"] = "0"
                row["service_class"] = String(statement.serviceClass)
                row["slot_count"] = "1"
                row["total_queue_time"] = Row.micros(statement.queued)
                row["total_exec_time"] = Row.micros(max(0, statement.seconds - 0.1 * Double(index)))
                row["query_priority"] = Row.padded(statement.priority.capitalized, to: 20)
                row["querytxt"] = Row.padded(String(Row.logged(statement.text).prefix(4_000)), to: 4_000)
                rows.append(row)
            }
        }
        return View(columns: ["query", "pid", "xid", "label", "starttime", "start_epoch", "end_epoch", "aborted", "concurrency_scaling_status",
                              "service_class", "slot_count", "total_queue_time", "total_exec_time", "query_priority", "querytxt"],
                    rows: rows)
    }

    /// WLM's configuration and state views, which everyone sees whole.
    static func wlmView(_ name: String) -> View? {
        var rows: [Row] = []
        switch name {
        case "stv_wlm_service_class_config":
            rows = queues.map { queue in
                var row = Row()
                row["service_class"] = String(queue.serviceClass)
                row["name"] = Row.padded(queue.name, to: 64)
                row["num_query_tasks"] = String(queue.slots)
                row["target_num_query_tasks"] = String(queue.slots)
                row["query_working_mem"] = String(queue.memory)
                row["target_query_working_mem"] = String(queue.memory)
                row["max_execution_time"] = String(queue.timeout)
                row["user_group_wild_card"] = "f"
                row["query_group_wild_card"] = queue.queryGroupWildcard ? "t" : "f"
                row["concurrency_scaling"] = Row.padded(queue.concurrencyScaling, to: 20)
                row["query_priority"] = Row.padded(queue.priority, to: 20)
                return row
            }
        case "stv_wlm_service_class_state":
            rows = queues.map { queue in
                var row = Row()
                row["service_class"] = String(queue.serviceClass)
                row["num_queued_queries"] = String(queue.queued)
                row["num_executing_queries"] = String(queue.executing)
                row["num_serviced_queries"] = String(queue.serviced)
                row["num_executed_queries"] = String(queue.executed)
                row["num_evicted_queries"] = String(queue.evicted)
                return row
            }
        case "stv_wlm_classification_config":
            rows = classification.map { entry in
                var row = Row()
                row["id"] = String(entry.id)
                row["condition"] = Row.padded(entry.condition, to: 128)
                row["action_service_class"] = String(entry.serviceClass)
                return row
            }
        case "stv_wlm_qmr_config":
            rows = rules.map { rule in
                var row = Row()
                row["service_class"] = String(rule.serviceClass)
                row["rule_name"] = Row.padded(rule.name, to: 32)
                row["action"] = Row.padded(rule.action, to: 16)
                row["metric_name"] = Row.padded(rule.metric, to: 64)
                row["metric_operator"] = Row.padded(rule.comparison, to: 1)
                row["metric_value"] = String(rule.value)
                row["action_value"] = Row.padded(rule.actionValue, to: 256)
                return row
            }
        default:
            return nil
        }
        return View(columns: Set(rows.first?.columns ?? []), rows: rows, visibility: .everyone)
    }

    // MARK: Rows

    /// A row of a made-up view: its values by column name (nil for NULL), and the user whose work it is.
    struct Row {
        private(set) var values: [String: String?] = [:]
        /// Whose it is, for a regular user's view of it; nil for a row that's no one's.
        var user: String?

        init(user: String? = nil) {
            self.user = user
        }

        init(_ values: [String: String?]) {
            self.values = values
        }

        var columns: [String] { Array(values.keys) }

        subscript(_ column: String) -> String? {
            get { values[column] ?? nil }
            set { values.updateValue(newValue, forKey: column) }
        }

        /// SYS's end time for a statement that hasn't ended.
        static let noEnd = "946684800"

        /// A time as `DATE_PART('epoch', …)` gives it: seconds since 1970, to the microsecond.
        static func epoch(_ date: Date) -> String {
            String(format: "%.6f", date.timeIntervalSince1970)
        }

        /// Seconds as microseconds, the system views' unit.
        static func micros(_ seconds: Double) -> String {
            String(Int64((seconds * 1_000_000).rounded()))
        }

        /// A value in a CHAR column, padded with blanks to its length.
        static func padded(_ text: String, to length: Int) -> String {
            text.count >= length ? text : text + String(repeating: " ", count: length - text.count)
        }

        /// A statement as the query logs write it: a newline as `\n`, a backslash as `\\`.
        static func logged(_ text: String) -> String {
            text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\n", with: "\\n")
        }

        /// A column's type, from its values: bigint for whole numbers, double precision for others, boolean for t and f,
        /// character varying for the rest.
        static func type(of column: String, in rows: [Row]) -> String {
            let values = rows.compactMap { $0[column] }
            guard !values.isEmpty else { return "character varying" }
            if values.allSatisfy({ Int64($0) != nil }) { return "bigint" }
            if values.allSatisfy({ Double($0) != nil }) { return "double precision" }
            if values.allSatisfy({ $0 == "t" || $0 == "f" }) { return "boolean" }
            return "character varying"
        }

        /// Whether `lhs` comes before `rhs` in ORDER BY's order: numbers as numbers, words without their padding, NULLs
        /// last going up and first going down, as Redshift sorts them.
        static func precedes(_ lhs: Row, _ rhs: Row, by order: [(column: String, descending: Bool)]) -> Bool {
            for key in order {
                let left = lhs[key.column].map(Condition.unpadded), right = rhs[key.column].map(Condition.unpadded)
                if left == right { continue }
                guard let left else { return key.descending }
                guard let right else { return !key.descending }
                let ascending: Bool
                if let leftNumber = Double(left), let rightNumber = Double(right) {
                    if leftNumber == rightNumber { continue }
                    ascending = leftNumber < rightNumber
                } else {
                    ascending = left < right
                }
                return key.descending ? !ascending : ascending
            }
            return false
        }
    }
}

// MARK: Reading the statements

nonisolated extension SampleRedshiftOps {
    /// A SELECT taken apart: the names its select list gives, the view after its outer FROM, WHERE's conditions, ORDER
    /// BY's columns and LIMIT.
    struct Parsed {
        let items: [String]
        let view: String
        let conditions: [String]
        let order: [(column: String, descending: Bool)]
        let limit: Int?

        /// Nil for a statement this can't read.
        init?(_ text: String) {
            let characters = Array(text)
            let upper = Array(SampleRedshiftData.upperCase(text))
            guard upper.count == characters.count, upper.starts(with: Array("SELECT ")),
                  let from = Self.find(" FROM ", in: upper, after: 0) else { return nil }
            let whereAt = Self.find(" WHERE ", in: upper, after: from)
            let orderAt = Self.find(" ORDER BY ", in: upper, after: whereAt ?? from)
            let limitAt = Self.find(" LIMIT ", in: upper, after: orderAt ?? whereAt ?? from)
            func part(_ start: Int, before ends: [Int?]) -> String {
                let end = ends.compactMap { $0 }.filter { $0 >= start }.min() ?? characters.count
                return start < end ? String(characters[start..<end]).trimmingCharacters(in: .whitespaces) : ""
            }
            var list = part(7, before: [from])
            if SampleRedshiftData.upperCase(list).hasPrefix("DISTINCT ") { list = String(list.dropFirst(9)) }
            var items: [String] = []
            for item in Self.split(list, on: ",") {
                guard let name = Self.name(of: item) else { return nil }
                items.append(name)
            }
            let source = part(from + 6, before: [whereAt, orderAt, limitAt])
            guard let relation = source.split(whereSeparator: \.isWhitespace).first else { return nil }
            var view = SampleRedshiftData.nameParts(String(relation))
            if view.count == 2, view[0] == "pg_catalog" { view.removeFirst() }
            guard view.count == 1, !items.isEmpty else { return nil }
            self.items = items
            self.view = view[0]
            conditions = whereAt.map { Self.split(part($0 + 7, before: [orderAt, limitAt]), on: " AND ") } ?? []
            order = orderAt.map { at in
                Self.split(part(at + 10, before: [limitAt]), on: ",").map { key in
                    let words = key.split(whereSeparator: \.isWhitespace).map(String.init)
                    return (column: Self.column(words.first ?? ""), descending: words.dropFirst().contains { $0.uppercased() == "DESC" })
                }
            } ?? []
            limit = limitAt.flatMap { at in part(at + 7, before: []).split(whereSeparator: \.isWhitespace).first.flatMap { Int($0) } }
        }

        /// Where a keyword first is at or after `start`, outside quotes and parentheses.
        static func find(_ keyword: String, in upper: [Character], after start: Int) -> Int? {
            let wanted = Array(keyword)
            var depth = 0
            var quoted = false
            var index = 0
            while index < upper.count {
                let character = upper[index]
                if character == "'" {
                    quoted.toggle()
                } else if !quoted, character == "(" {
                    depth += 1
                } else if !quoted, character == ")" {
                    depth -= 1
                } else if !quoted, depth == 0, index >= start, index + wanted.count <= upper.count,
                          Array(upper[index..<(index + wanted.count)]) == wanted {
                    return index
                }
                index += 1
            }
            return nil
        }

        /// The parts of a list between separators outside quotes and parentheses, trimmed.
        static func split(_ text: String, on separator: String) -> [String] {
            let characters = Array(text)
            let upper = Array(SampleRedshiftData.upperCase(text))
            guard upper.count == characters.count else { return [text] }
            var parts: [String] = []
            var start = 0
            while let at = find(separator, in: upper, after: start) {
                parts.append(String(characters[start..<at]))
                start = at + separator.count
            }
            parts.append(String(characters[start...]))
            return parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }

        /// The name a select list's item gives its column: what follows AS, else a column's own name; nil for an
        /// expression without AS.
        static func name(of item: String) -> String? {
            let parts = split(item, on: " AS ")
            if parts.count >= 2, let alias = parts.last { return SampleRedshiftData.unquote(alias).lowercased() }
            let name = column(item)
            return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" } ? name : nil
        }

        /// A column's name without the alias before it (`r.pid` is `pid`), in lower case.
        static func column(_ written: String) -> String {
            let parts = SampleRedshiftData.nameParts(written.trimmingCharacters(in: .whitespaces))
            return parts.last ?? ""
        }
    }
}

nonisolated extension SampleRedshiftOps {
    /// WHERE's conditions on a made-up row.
    enum Condition {
        /// A literal: a number, a string, or a time (`'…'::timestamp`, read as UTC).
        enum Literal {
            case number(Double)
            case text(String)
            case time(Date)
        }

        /// Whether a row meets a condition; nil for a condition this can't read, or one on a column the view doesn't have.
        static func meets(_ row: SampleRedshiftOps.Row, _ condition: String, columns: Set<String>) -> Bool? {
            let characters = Array(condition)
            let upper = Array(SampleRedshiftData.upperCase(condition))
            if let at = Parsed.find(" IN (", in: upper, after: 0), condition.hasSuffix(")") {
                guard let column = subject(String(characters[..<at]), columns: columns) else { return nil }
                let values = Parsed.split(String(characters[(at + 5)..<(characters.count - 1)]), on: ",").map(literal)
                guard !values.contains(where: { $0 == nil }) else { return nil }
                return values.compactMap { $0 }.contains { compare(row[column], $0) == .orderedSame }
            }
            for keyword in [" ILIKE ", " LIKE "] {
                guard let at = Parsed.find(keyword, in: upper, after: 0) else { continue }
                guard let column = subject(String(characters[..<at]), columns: columns),
                      case .text(let pattern)? = literal(String(characters[(at + keyword.count)...])) else { return nil }
                guard let value = row[column] else { return false }
                return like(unpadded(value), pattern, ignoringCase: keyword == " ILIKE ")
            }
            guard let found = comparison(in: upper) else { return nil }
            let (at, sign) = found
            guard let column = subject(String(characters[..<at]), columns: columns),
                  let value = literal(String(characters[(at + sign.count)...])) else { return nil }
            guard let order = compare(row[column], value) else { return false }
            switch sign {
            case "=": return order == .orderedSame
            case "<>", "!=": return order != .orderedSame
            case "<": return order == .orderedAscending
            case "<=": return order != .orderedDescending
            case ">": return order == .orderedDescending
            case ">=": return order != .orderedAscending
            default: return nil
            }
        }

        /// The first comparison outside quotes and parentheses, and where it is.
        static func comparison(in upper: [Character]) -> (Int, String)? {
            var depth = 0
            var quoted = false
            for (index, character) in upper.enumerated() {
                if character == "'" {
                    quoted.toggle()
                } else if !quoted, character == "(" {
                    depth += 1
                } else if !quoted, character == ")" {
                    depth -= 1
                } else if !quoted, depth == 0 {
                    for comparison in [">=", "<=", "<>", "!=", "=", ">", "<"] {
                        let wanted = Array(comparison)
                        if index + wanted.count <= upper.count, Array(upper[index..<(index + wanted.count)]) == wanted { return (index, comparison) }
                    }
                }
            }
            return nil
        }

        /// The column a condition is on: `column`, `alias.column` or `TRIM(column)`; nil for one the view doesn't have.
        static func subject(_ written: String, columns: Set<String>) -> String? {
            var text = written.trimmingCharacters(in: .whitespaces)
            if SampleRedshiftData.upperCase(text).hasPrefix("TRIM("), text.hasSuffix(")") { text = String(text.dropFirst(5).dropLast()) }
            let column = Parsed.column(text)
            return columns.contains(column) ? column : nil
        }

        /// A literal as SQL writes it: a number, `'…'` (its quotes and backslashes doubled), or `'…'::timestamp`.
        static func literal(_ written: String) -> Literal? {
            var text = written.trimmingCharacters(in: .whitespaces)
            let isTime = text.lowercased().hasSuffix("::timestamp")
            if isTime { text = String(text.dropLast(11)) }
            guard text.count >= 2, text.hasPrefix("'"), text.hasSuffix("'") else {
                return isTime ? nil : Double(text).map(Literal.number)
            }
            let inner = unescaped(String(text.dropFirst().dropLast()))
            return isTime ? time(inner).map(Literal.time) : .text(inner)
        }

        /// A string literal's text: doubled quotes and backslashes made single.
        static func unescaped(_ text: String) -> String {
            var result = String.UnicodeScalarView()
            var previous: Unicode.Scalar?
            for scalar in text.unicodeScalars {
                if (scalar == "'" || scalar == "\\"), previous == scalar {
                    previous = nil
                    continue
                }
                result.append(scalar)
                previous = scalar
            }
            return String(result)
        }

        /// A `timestamp` literal's time, read as UTC: `2026-12-07 09:30:00.250000`.
        static func time(_ text: String) -> Date? {
            let parts = text.split(separator: " ")
            guard parts.count == 2 else { return nil }
            let day = parts[0].split(separator: "-").compactMap { Int($0) }
            let clock = parts[1].split(separator: ":")
            guard day.count == 3, clock.count == 3, let hour = Int(clock[0]), let minute = Int(clock[1]), let second = Double(clock[2]) else { return nil }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
            guard let midnight = calendar.date(from: DateComponents(year: day[0], month: day[1], day: day[2])) else { return nil }
            return midnight.addingTimeInterval(Double(hour * 3_600 + minute * 60) + second)
        }

        /// How a row's value compares with a literal; nil for NULL, or a value that isn't a number when the literal is.
        static func compare(_ value: String?, _ literal: Literal) -> ComparisonResult? {
            guard let value = value.map(unpadded) else { return nil }
            func order<T: Comparable>(_ left: T, _ right: T) -> ComparisonResult {
                left < right ? .orderedAscending : left > right ? .orderedDescending : .orderedSame
            }
            switch literal {
            case .number(let number):
                return Double(value).map { order($0, number) }
            case .time(let date):
                return Double(value).map { order($0, date.timeIntervalSince1970) }
            case .text(let text):
                return order(value, unpadded(text))
            }
        }

        /// A value without the blanks a CHAR column pads it with, which comparisons ignore.
        static func unpadded(_ text: String) -> String {
            guard let last = text.lastIndex(where: { $0 != " " }) else { return "" }
            return String(text[...last])
        }

        /// LIKE's match: `%` any run of characters, `_` any one, and a backslash before either (or itself) for the
        /// character itself.
        static func like(_ value: String, _ pattern: String, ignoringCase: Bool) -> Bool {
            enum Token {
                case anyRun
                case any
                case character(Character)
            }
            var tokens: [Token] = []
            var escaping = false
            for character in ignoringCase ? pattern.lowercased() : pattern {
                if escaping {
                    tokens.append(.character(character))
                    escaping = false
                } else if character == "\\" {
                    escaping = true
                } else {
                    tokens.append(character == "%" ? .anyRun : character == "_" ? .any : .character(character))
                }
            }
            let subject = Array(ignoringCase ? value.lowercased() : value)
            // reachable[n]: the tokens so far match the subject's first n characters.
            var reachable = [true] + Array(repeating: false, count: subject.count)
            for token in tokens {
                var next = Array(repeating: false, count: subject.count + 1)
                switch token {
                case .anyRun:
                    var seen = false
                    for index in 0...subject.count {
                        seen = seen || reachable[index]
                        next[index] = seen
                    }
                case .any:
                    for index in 0..<subject.count where reachable[index] { next[index + 1] = true }
                case .character(let wanted):
                    for index in 0..<subject.count where reachable[index] && subject[index] == wanted { next[index + 1] = true }
                }
                reachable = next
            }
            return reachable[subject.count]
        }
    }
}
#endif
