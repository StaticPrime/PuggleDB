import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift operations: query history")
struct RedshiftOpsHistoryTests {
    @Test("A filter becomes UTC time bounds, a status, the user's number from PG_USER, a database, a session, a kind and a contains pattern, every literal escaped: catches a database name ending its literal early")
    func sql() throws {
        let filter = RedshiftOpsHistoryFilter(range: .lastHour, status: .failed, user: "Bob", database: #"o'brien\db"#, sessionID: 42, queryType: "select",
                                              text: #"50%_\"#, limit: 100)
        let sql = try RedshiftOpsHistory.sql(filter, viewer: OpsScript.alice, now: OpsScript.now)
        #expect(sql.hasPrefix("SELECT query_id, session_id, transaction_id, user_id"))
        #expect(sql.contains("FROM sys_query_history WHERE start_time >= '2026-12-07 08:30:00'::timestamp AND status = 'failed' AND user_id = 101 AND "
            + #"TRIM(database_name) = 'o''brien\\db' AND session_id = 42 AND TRIM(query_type) = 'SELECT' AND query_text ILIKE '%50\\%\\_\\\\%'"#))
        #expect(sql.hasSuffix(" ORDER BY start_time DESC LIMIT 101"))

        let everyone = try RedshiftOpsHistory.sql(RedshiftOpsHistoryFilter(range: .between(OpsScript.now, OpsScript.now.addingTimeInterval(-7_200)),
                                                                           status: .running), columns: .basic, viewer: OpsScript.alice)
        #expect(everyone.contains("WHERE start_time >= '2026-12-07 07:30:00'::timestamp AND start_time < '2026-12-07 09:30:00'::timestamp AND "
            + "status IN ('planning', 'queued', 'running', 'returning') AND user_id > 1 ORDER BY"))
        #expect(!everyone.contains("compile_time"))
        let system = try RedshiftOpsHistory.sql(RedshiftOpsHistoryFilter(range: .last7Days, includesSystem: true), viewer: OpsScript.alice, now: OpsScript.now)
        #expect(system.contains("start_time >= '2026-11-30 09:30:00'::timestamp ORDER BY") && !system.contains("user_id >"))
        #expect(throws: RedshiftOpsHistory.FilterProblem.unknownUser("carol")) {
            try RedshiftOpsHistory.sql(RedshiftOpsHistoryFilter(user: "carol"), viewer: OpsScript.alice)
        }
    }

    @Test("A history row gives every timing, the rows returned, the result cache's use and its source, the error, and whether its text was cut")
    func records() throws {
        let names = RedshiftOpsQuery.columnNames(.full)
        let start = OpsScript.now.addingTimeInterval(-30)
        var values: [String: String] = [
            "query_id": "7001", "session_id": "1073840810", "transaction_id": "9001", "user_id": "101", "database_name": "dev   ", "query_type": "SELECT ",
            "status": "failed    ", "query_label": "nightly ", "start_epoch": OpsScript.epoch(start), "end_epoch": OpsScript.epoch(OpsScript.now),
            "elapsed_time": "30000000", "queue_time": "2000000", "execution_time": "27000000", "returned_rows": "0", "result_cache_hit": "true",
            "error_message": "Query (7001) cancelled on user's request   ", "compile_time": "500000", "planning_time": "100000", "lock_wait_time": "250000",
            "returned_bytes": "0", "result_cache_query_id": "6990", "service_class_id": "100", "service_class_name": "Default queue  ",
            "query_priority": "Normal", "short_query_accelerated": "false", "compute_type": "primary", "usage_limit": "",
        ]
        values["query_text"] = String(repeating: "x", count: 4_000)
        let query = try #require(RedshiftOpsQuery.records(from: Scripted.result(names, [names.map { values[$0] }]), viewer: OpsScript.alice).first)
        #expect(query.queryID == 7001 && query.user == "bob" && query.status == "failed" && query.statusTitle == "Failed" && query.label == "nightly")
        #expect(query.queueTime == 2_000_000 && query.compileTime == 500_000 && query.planningTime == 100_000 && query.lockWaitTime == 250_000)
        #expect(query.executionTime == 27_000_000 && query.elapsedSeconds() == 30 && query.queueSeconds == 2)
        #expect(query.usedResultCache == true && query.resultCacheSourceQueryID == 6990 && query.shortQueryAccelerated == false)
        #expect(query.serviceClassID == 100 && query.serviceClassName == "Default queue" && query.priority == "normal" && query.usageLimit.isEmpty)
        #expect(query.errorMessage == "Query (7001) cancelled on user's request" && query.textMayBeCut)
        values["query_text"] = "select 1   "
        values["result_cache_query_id"] = "0"
        let short = try #require(RedshiftOpsQuery.records(from: Scripted.result(names, [names.map { values[$0] }]), viewer: OpsScript.alice).first)
        #expect(!short.textMayBeCut && short.text == "select 1" && short.resultCacheSourceQueryID == nil)
    }

    @Test("A read stops at the filter's limit and says there are more, falls back to the basic columns, and names an unknown user instead of reading")
    func read() async throws {
        let basic = RedshiftOpsQuery.columnNames(.basic)
        func row(_ id: Int) -> RelationalRow {
            basic.map { name in
                switch name {
                case "query_id": String(id)
                case "user_id": "100"
                case "status": "success"
                case "query_text": "select \(id)"
                default: nil
                }
            }
        }
        let session = OpsScript.session([
            "FROM pg_user": OpsScript.users,
            "compile_time": OpsScript.error("42703", "column \"compile_time\" does not exist"),
            "FROM sys_query_history": Scripted.resultSet(basic, [row(3), row(2), row(1)]),
        ])
        let page = try await RedshiftOpsHistory.read(on: session, filter: RedshiftOpsHistoryFilter(limit: 2))
        #expect(page.queries.map(\.queryID) == [3, 2] && page.hasMore && page.columns == .basic && page.problem.isEmpty && page.mayBeOwnOnly)
        let unknown = try await RedshiftOpsHistory.read(on: session, filter: RedshiftOpsHistoryFilter(user: "zed"), viewer: page.viewer)
        #expect(unknown.queries.isEmpty && unknown.problem == "No user named “zed” is listed in PG_USER.")
        #expect(session.sentSQL.filter { $0.contains("pg_user") }.count == 1)
    }

    @Test("The whole text is read from SYS_QUERY_TEXT only when the history's may have been cut: catches a billed read for every short statement on Serverless")
    func fullText() async throws {
        let session = OpsScript.session([
            "FROM sys_query_text": Scripted.resultSet(["sequence", "text"], [["0", String(repeating: "y", count: 4_000)], ["1", "z  "]]),
        ])
        let short = RedshiftOpsQuery(queryID: 1, text: "select 1")
        #expect(try await RedshiftOpsHistory.fullText(of: short, on: session) == "select 1" && session.sentSQL.isEmpty)
        let cut = RedshiftOpsQuery(queryID: 2, text: String(repeating: "y", count: 4_000), textMayBeCut: true)
        #expect(try await RedshiftOpsHistory.fullText(of: cut, on: session) == String(repeating: "y", count: 4_000) + "z")
        #expect(session.sentSQL == [RedshiftOpsQueryText.piecesSQL(queryID: 2)])
    }

    @Test("A provisioned cluster's own queries for a statement are found by its transaction, session and times, with WLM's queue and times")
    func clusterQueries() throws {
        let start = OpsScript.now.addingTimeInterval(-30)
        let query = RedshiftOpsQuery(queryID: 7001, sessionID: 1073840810, transactionID: 9001, startTime: start, endTime: OpsScript.now)
        let sql = try #require(RedshiftOpsHistory.clusterQueriesSQL(for: query))
        #expect(sql.contains("FROM stl_query q LEFT JOIN stl_wlm_query w ON w.userid = q.userid AND w.query = q.query WHERE q.xid = 9001 AND "
            + "q.pid = 1073840810 AND q.starttime >= '2026-12-07 09:29:29'::timestamp AND q.starttime <= '2026-12-07 09:30:01'::timestamp"))
        var running = query
        running.status = "running"
        #expect(RedshiftOpsHistory.clusterQueriesSQL(for: running)?.contains("q.starttime <=") == false)
        #expect(RedshiftOpsHistory.clusterQueriesSQL(for: RedshiftOpsQuery(queryID: 1)) == nil)
        let columns = ["query", "pid", "xid", "label", "start_epoch", "end_epoch", "aborted", "concurrency_scaling_status", "service_class", "slot_count",
                       "total_queue_time", "total_exec_time", "query_priority", "querytxt"]
        let rows: [RelationalRow] = [
            ["88", "1073840810", "9001", "default ", OpsScript.epoch(start), OpsScript.epoch(OpsScript.now), "1", "1", "100", "1", "2000000", "27000000",
             "n/a   ", #"select *\nfrom sales  "#],
            ["88", "1073840810", "9001", "default", nil, nil, "0", "0", "100", "1", nil, nil, "n/a", "duplicate"],
        ]
        let children = RedshiftOpsHistory.clusterQueries(from: Scripted.result(columns, rows))
        #expect(children.count == 1 && children[0].wasAborted && children[0].onConcurrencyScaling && children[0].priority.isEmpty)
        #expect(children[0].text == "select *\nfrom sales" && children[0].queueTime == 2_000_000 && children[0].label == "default")
    }
}
