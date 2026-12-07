import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift operations: running queries and sessions")
struct RedshiftOpsRunningTests {
    /// A history row with the full column set.
    static func historyRow(id: String, session: String, xid: String, user: String, status: String, start: Date, text: String,
                           elapsed: String = "0", queue: String = "0") -> RelationalRow {
        let names = RedshiftOpsQuery.columnNames(.full)
        var values = [String: String?]()
        values["query_id"] = id
        values["session_id"] = session
        values["transaction_id"] = xid
        values["user_id"] = user
        values["database_name"] = "dev" + String(repeating: " ", count: 10)
        values["query_type"] = "SELECT    "
        values["status"] = status + "     "
        values["query_label"] = "default"
        values["start_epoch"] = OpsScript.epoch(start)
        values["end_epoch"] = OpsScript.epoch(start.addingTimeInterval(-60))
        values["elapsed_time"] = elapsed
        values["queue_time"] = queue
        values["execution_time"] = "0"
        values["returned_rows"] = "0"
        values["result_cache_hit"] = "f"
        values["error_message"] = String(repeating: " ", count: 20)
        values["query_text"] = text + "   "
        return names.map { values[$0] ?? nil }
    }

    static let historyColumns = RedshiftOpsQuery.columnNames(.full)

    static func history(_ rows: [RelationalRow]) -> [RelationalEvent] {
        Scripted.resultSet(historyColumns, rows)
    }

    static let clusterColumns = ["pid", "userid", "user_name", "db_name", "start_epoch", "duration", "query_text", "query", "xid", "label", "suspended",
                                 "concurrency_scaling_status"]
    static let wlmColumns = ["xid", "task", "query", "service_class", "slot_count", "start_epoch", "state", "queue_time", "exec_time", "query_priority"]

    @Test("The running list asks SYS_QUERY_HISTORY for statements not done yet, times as epoch seconds, with a basic column set for clusters without the newer columns")
    func sql() {
        let full = RedshiftOpsRunning.queriesSQL(.full)
        #expect(full.hasPrefix("SELECT query_id, session_id, transaction_id, user_id, database_name"))
        #expect(full.contains("DATE_PART('epoch', start_time) AS start_epoch") && full.contains("compile_time") && full.contains("usage_limit"))
        #expect(full.hasSuffix("FROM sys_query_history WHERE status IN ('planning', 'queued', 'running', 'returning') ORDER BY start_time"))
        let basic = RedshiftOpsRunning.queriesSQL(.basic)
        #expect(!basic.contains("compile_time") && !basic.contains("usage_limit") && basic.contains("result_cache_hit"))
        #expect(RedshiftOpsQuery.columnNames(.basic).last == "query_text" && RedshiftOpsQuery.columnNames().contains("start_epoch"))
        #expect(RedshiftOpsRunning.clusterStatementsSQL.contains("LEFT JOIN (SELECT DISTINCT pid, query, xid"))
        #expect(RedshiftOpsRunning.clusterStatementsSQL.contains("WHERE r.status = 'Running'"))
        #expect(RedshiftOpsRunning.historySessionsSQL.contains("FROM sys_session_history WHERE status = 'active'"))
        #expect(RedshiftOpsRunning.clusterSessionsSQL.contains("SELECT process, user_name, db_name, timeout_sec"))
    }

    @Test("On a provisioned cluster each running statement gets STV_RECENTS' process, STV_INFLIGHT's query and WLM's state, and a statement only STV_RECENTS lists is added: catches CANCEL sent the wrong number")
    func provisioned() async throws {
        let start = OpsScript.now.addingTimeInterval(-300)
        let session = OpsScript.session([
            "FROM pg_user": OpsScript.users,
            "FROM sys_query_history": Self.history([
                Self.historyRow(id: "501", session: "1073840810", xid: "9001", user: "100", status: "running", start: start, text: #"select *\nfrom sales"#),
                Self.historyRow(id: "502", session: "1073840811", xid: "9002", user: "101", status: "queued", start: start.addingTimeInterval(60),
                                text: "copy t from 's3://b/k'"),
            ]),
            "FROM stv_recents": Scripted.resultSet(Self.clusterColumns, [
                ["1073840810", "100", "alice   ", "dev   ", OpsScript.epoch(start), "300000000", "select *", "88", "9001", "default", "0", "1"],
                ["1073840810", "100", "alice   ", "dev   ", OpsScript.epoch(start), "300000000", "select *", "87", "9001", "default", "0", "1"],
                ["1073840811", "101", "bob", "dev", OpsScript.epoch(start), "1", "copy t", nil, nil, nil, nil, nil],
                ["1073840900", "101", "bob", "dev", OpsScript.epoch(start.addingTimeInterval(-30)), "1", "vacuum sales", nil, nil, nil, nil, nil],
            ]),
            "FROM stv_wlm_query_state": Scripted.resultSet(Self.wlmColumns, [
                ["9001", "70", "88", "100", "1", OpsScript.epoch(start), "Running         ", "0", "295000000", "normal"],
                ["9002", "71", "89", "100", "1", OpsScript.epoch(start), "QueuedWaiting   ", "240000000", "0", "n/a"],
            ]),
            "FROM stv_sessions": Scripted.resultSet(["process", "user_name", "db_name", "timeout_sec", "start_epoch"], [
                ["1073840810", "alice", "dev", "0", OpsScript.epoch(start)], ["1073840811", "bob", "dev", "3600", OpsScript.epoch(start)],
            ]),
        ])
        let snapshot = try await RedshiftOpsRunning.read(on: session, deployment: .provisioned, in: "dev")
        #expect(snapshot.problems.isEmpty && !snapshot.sessionsFailed)
        #expect(snapshot.queries.map(\.id) == ["p1073840900", "q501", "q502"])
        let running = try #require(snapshot.queries.first { $0.queryID == 501 })
        #expect(running.text == "select *\nfrom sales" && running.database == "dev" && running.user == "alice" && running.queryType == "SELECT")
        #expect(running.endTime == nil, "an end before the start is no end")
        #expect(running.live?.processID == 1073840810 && running.live?.clusterQueryID == 88 && running.live?.wlmState == "Running")
        #expect(running.live?.onConcurrencyScaling == true && running.statusTitle == "Running")
        let queued = try #require(snapshot.queries.first { $0.queryID == 502 })
        #expect(queued.live?.wlmState == "QueuedWaiting" && queued.statusTitle == "Queued" && queued.queueSeconds == 240 && queued.live?.priority == "")
        let stvOnly = try #require(snapshot.queries.first { $0.queryID == nil })
        #expect(stvOnly.sessionID == 1073840900 && stvOnly.user == "bob" && stvOnly.userID == 101 && stvOnly.text == "vacuum sales" && stvOnly.isRunning)
        #expect(RedshiftOpsStop.processID(of: running, deployment: .provisioned) == 1073840810)
        #expect(snapshot.sessions.map(\.sessionID) == [1073840810, 1073840811] && snapshot.sessions[1].userID == 101 && snapshot.sessions[1].idleTimeout == 3600)
        #expect(snapshot.queries(inSession: 1073840810).map(\.queryID) == [501])
        #expect(!snapshot.queriesMayBeOwnOnly, "bob's rows show alice sees others'")
        #expect(!session.sentSQL.contains { $0.contains("sys_session_history") })
    }

    @Test("On Serverless only the SYS views are read, sessions from SYS_SESSION_HISTORY: catches a provisioned-only view failing every refresh")
    func serverless() async throws {
        let start = OpsScript.now.addingTimeInterval(-10)
        let session = OpsScript.session([
            "FROM pg_user": OpsScript.users,
            "FROM sys_query_history": Self.history([
                Self.historyRow(id: "7", session: "42", xid: "5", user: "100", status: "running", start: start, text: "select 1"),
            ]),
            "FROM sys_session_history": Scripted.resultSet(["session_id", "user_id", "database_name", "status", "session_timeout", "start_epoch"], [
                ["42", "100                                               ", "dev", "active", "0", OpsScript.epoch(start)],
            ]),
        ])
        let snapshot = try await RedshiftOpsRunning.read(on: session, deployment: .serverless)
        #expect(snapshot.problems.isEmpty)
        #expect(!session.sentSQL.contains { $0.lowercased().contains("stv_") })
        #expect(snapshot.queries.count == 1 && snapshot.queries[0].live == nil)
        #expect(RedshiftOpsStop.processID(of: snapshot.queries[0], deployment: .serverless) == 42)
        #expect(snapshot.sessions == [RedshiftOpsSession(sessionID: 42, userID: 100, user: "alice", database: "dev", status: "active", startTime: start,
                                                         idleTimeout: 0)])
        #expect(snapshot.queriesMayBeOwnOnly && snapshot.sessionsMayBeOwnOnly)
        #expect(RedshiftOpsRefresh.intervals(for: .serverless).isEmpty && RedshiftOpsRefresh.intervals(for: .provisioned) == [10, 30, 60])
    }

    @Test("A cluster without the newer history columns is read with the basic ones; an STV view that fails is named, and sessions come from SYS_SESSION_HISTORY instead")
    func fallbacks() async throws {
        let basic = RedshiftOpsQuery.columnNames(.basic)
        var row = [String?](repeating: nil, count: basic.count)
        row[basic.firstIndex(of: "query_id")!] = "3"
        row[basic.firstIndex(of: "session_id")!] = "77"
        row[basic.firstIndex(of: "status")!] = "running"
        row[basic.firstIndex(of: "query_text")!] = "select 2"
        let session = OpsScript.session([
            "FROM pg_user": OpsScript.users,
            "compile_time": OpsScript.error("42703", "column \"compile_time\" does not exist"),
            "FROM sys_query_history": Scripted.resultSet(basic, [row]),
            "FROM stv_recents": OpsScript.error("XX000", "stv_recents is broken"),
            "FROM stv_wlm_query_state": Scripted.resultSet(Self.wlmColumns, []),
            "FROM stv_sessions": OpsScript.error("42501", "permission denied for relation stv_sessions"),
            "FROM sys_session_history": Scripted.resultSet(["session_id", "user_id", "database_name", "status", "session_timeout", "start_epoch"], [
                ["77", "100", "dev", "active", "0", nil],
            ]),
        ])
        let snapshot = try await RedshiftOpsRunning.read(on: session, deployment: .provisioned)
        #expect(snapshot.queries.map(\.queryID) == [3] && snapshot.queries[0].compileTime == nil)
        #expect(snapshot.problems.count == 2 && snapshot.problems[0].hasPrefix("STV_RECENTS couldn’t be read: stv_recents is broken"))
        #expect(snapshot.problems[1].contains("so the sessions come from SYS_SESSION_HISTORY"))
        #expect(snapshot.sessions.map(\.sessionID) == [77] && !snapshot.sessionsFailed)
    }

    @Test("The read's own session is left out of the queries and named, and a user the viewer doesn't name has PG_USER read again: catches the monitor listing itself")
    func ownSessionAndNewUsers() async throws {
        let start = OpsScript.now
        let connection = OpsRedshiftConnection(processID: 55, replies: [
            "FROM pg_user": Scripted.resultSet(RedshiftOpsViewer.columns, [["100", "alice", "f", "1"], ["102", "carol", "f", "0"]]),
            "FROM sys_query_history": Self.history([
                Self.historyRow(id: "1", session: "55", xid: "1", user: "100", status: "running", start: start, text: "select … from sys_query_history"),
                Self.historyRow(id: "2", session: "56", xid: "2", user: "102", status: "running", start: start, text: "select 2"),
            ]),
            "FROM sys_session_history": Scripted.resultSet(["session_id", "user_id", "database_name", "status", "session_timeout", "start_epoch"], [
                ["55", "100", "dev", "active", "0", nil], ["56", "102", "dev", "active", "0", nil],
            ]),
        ])
        let viewer = RedshiftOpsViewer(userID: 100, userName: "alice", userNames: [100: "alice"])
        let snapshot = try await RedshiftOpsRunning.read(on: connection, deployment: .serverless, viewer: viewer)
        #expect(snapshot.readerSessionID == 55 && snapshot.queries.map(\.queryID) == [2])
        #expect(snapshot.queries[0].user == "carol" && snapshot.sessions.map(\.user) == ["alice", "carol"])
        #expect(connection.sentSQL.filter { $0.contains("pg_user") }.count == 1, "the known viewer is read again once, for carol")
    }

    @Test("Elapsed time counts from the start while a statement runs, and is the recorded time once it's done")
    func elapsed() {
        let start = OpsScript.now.addingTimeInterval(-90)
        let running = RedshiftOpsQuery(queryID: 1, status: "running", startTime: start, elapsed: 5_000_000)
        #expect(running.elapsedSeconds(now: OpsScript.now) == 90)
        let done = RedshiftOpsQuery(queryID: 2, status: "success", startTime: start, endTime: OpsScript.now, elapsed: 2_500_000)
        #expect(done.elapsedSeconds(now: OpsScript.now) == 2.5)
        let unrecorded = RedshiftOpsQuery(queryID: 3, status: "failed", startTime: start, endTime: OpsScript.now, elapsed: 0)
        #expect(unrecorded.elapsedSeconds() == 90 && unrecorded.statusTitle == "Failed" && unrecorded.hasFailed)
        #expect(RedshiftOpsQuery(text: "select\n  1,\t2").oneLineText == "select 1, 2")
    }
}
