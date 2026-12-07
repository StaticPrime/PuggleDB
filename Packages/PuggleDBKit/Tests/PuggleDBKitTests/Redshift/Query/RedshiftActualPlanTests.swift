import Foundation
import Testing
@testable import PuggleDBKit

/// Redshift's actual plans on a scripted session: the statement runs with the result cache off (a change inside a
/// transaction that's rolled back), its query ID comes from `last_user_query_id()`, and its plan and steps are read from
/// the SYS views as often as the waits allow, with a provisioned cluster's step summaries and alerts.
@Suite("Redshift actual plans")
struct RedshiftActualPlanTests {
    /// What the scripted session answers.
    struct Answers: Sendable {
        var cache = "on"
        var queryIDs = ["41", "42"]
        var statement: [RelationalEvent] = Scripted.resultSet(["eventname", "catname"], [["a", "b"], ["c", "d"], ["e", "f"]])
        /// The SYS views' answers, read after read (the last one again once they run out).
        var reads: [[RelationalEvent]] = []
        var childTexts: [RelationalEvent] = []
        var provisioned: [RelationalEvent]?
        var explain = RedshiftPlanTests.hashJoin.components(separatedBy: "\n")
    }

    /// A connection answering as `answers` says, and the SQL it was sent.
    static func connection(_ answers: Answers) -> (ScriptedRelationalConnection, LockedValue<[String]>) {
        let ids = LockedValue(answers.queryIDs)
        let readCount = LockedValue(0)
        let log = LockedValue<[String]>([])
        let connection = ScriptedRelationalConnection(database: "dev") { sql, _, _ in
            log.withLock { $0.append(sql) }
            switch sql {
            case RedshiftExplain.showResultCache: return Scripted.resultSet(["enable_result_cache_for_session"], [[answers.cache]])
            case RedshiftExplain.resultCacheOff, RedshiftExplain.resultCacheOn: return []
            case RedshiftExplain.lastQueryIDSQL: return Scripted.resultSet(["last_user_query_id"], [[ids.withLock { $0.isEmpty ? "-1" : $0.removeFirst() }]])
            case "BEGIN": return [.transactionStatus(.inTransaction)]
            case "ROLLBACK": return [.transactionStatus(.idle)]
            default: break
            }
            if sql.hasPrefix("EXPLAIN ") { return Scripted.resultSet(["QUERY PLAN"], answers.explain.map { [$0] }) }
            if sql.contains("FROM sys_query_history") {
                let index = readCount.withLock { count in
                    defer { count += 1 }
                    return count
                }
                return answers.reads.isEmpty ? [] : answers.reads[min(index, answers.reads.count - 1)]
            }
            if sql.contains("FROM sys_child_query_text") { return answers.childTexts }
            if sql.contains("FROM stl_explain") { return answers.provisioned ?? [.message(Scripted.error("permission denied for relation stl_explain"))] }
            return answers.statement
        }
        return (connection, log)
    }

    // MARK: SYS rows

    static let historyColumns = ["query_id", "status", "result_cache_hit", "result_cache_query_id", "elapsed_time", "queue_time", "planning_time",
                                 "compile_time", "lock_wait_time", "execution_time", "returned_rows", "returned_bytes", "error_message"]
    static let nodeColumns = ["child_query_sequence", "plan_node_id", "plan_parent_id", "plan_node", "plan_info"]
    static let stepColumns = ["child_query_sequence", "plan_node_id", "plan_parent_id", "stream_id", "segment_id", "step_id", "step_name", "table_name",
                              "duration", "input_rows", "output_rows", "input_bytes", "output_bytes", "blocks_read", "blocks_write",
                              "spilled_block_local_disk", "spilled_block_remote_disk", "data_skewness", "time_skewness", "is_active", "is_rrscan", "alert"]

    static func history(status: String = "success", cacheHit: String = "f") -> [RelationalEvent] {
        Scripted.resultSet(historyColumns, [["42", status, cacheHit, cacheHit == "t" ? "17" : nil, "125000", "1000", "2000", "3000", "0", "119000", "3",
                                             "120", nil]])
    }

    /// SYS_QUERY_EXPLAIN's rows of the hash join, child query `child`.
    static func nodes(child: String = "1") -> [RelationalRow] {
        [[child, "1", "0", "XN Hash Join DS_BCAST_INNER  (cost=0.14..6600286.07 rows=8798 width=84)", "Hash Cond: (\"outer\".catid = \"inner\".catid)"],
         [child, "2", "1", "  ->  XN Seq Scan on event  (cost=0.00..87.98 rows=8798 width=35)", nil],
         [child, "3", "1", "  ->  XN Hash  (cost=0.11..0.11 rows=11 width=49)", nil],
         [child, "4", "3", "        ->  XN Seq Scan on category  (cost=0.00..0.11 rows=11 width=49)", nil]]
    }

    /// SYS_QUERY_DETAIL's rows: the child query's, each segment's, and each step's.
    static func steps(child: String = "1", active: String = "f") -> [RelationalRow] {
        func row(_ node: String?, _ parent: String?, _ segment: String, _ step: String, _ name: String?, _ table: String?, _ duration: String,
                 _ input: String?, _ output: String?, spilled: String? = nil, skew: String? = nil, rrscan: String = "f", alert: String? = nil) -> RelationalRow {
            [child, node, parent, segment, segment, step, name, table, duration, input, output, input.map { String((Int($0) ?? 0) * 40) },
             output.map { String((Int($0) ?? 0) * 40) }, input == nil ? nil : "2", input == nil ? nil : "0", spilled, spilled == nil ? nil : "0", skew,
             skew == nil ? nil : "5", active, rrscan, alert]
        }
        return [
            [child, nil, nil, "-1", "-1", "-1", nil, nil, "118000", nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, active, "f", nil],
            row(nil, nil, "0", "-1", nil, nil, "40000", nil, nil),
            row("4", "3", "0", "0", "scan", "category", "40000", "11", "11"),
            row("3", "1", "0", "1", "hash", nil, "40000", "11", "11"),
            row(nil, nil, "1", "-1", nil, nil, "70000", nil, nil),
            row("2", "1", "1", "0", "scan", "event", "70000", "8798", "8798", spilled: "3", skew: "60", rrscan: "t", alert: "Very selective query filter"),
            row("1", "0", "1", "1", "hjoin", nil, "70000", "8798", "8798"),
            row("1", "0", "1", "2", "return", nil, "70000", "8798", "3"),
        ]
    }

    static func read(history: [RelationalEvent] = history(), nodes: [RelationalRow] = nodes(), steps: [RelationalRow] = steps()) -> [RelationalEvent] {
        history + Scripted.resultSet(nodeColumns, nodes) + Scripted.resultSet(stepColumns, steps)
    }

    static let twice = RedshiftPlanWaits(delays: [.zero, .zero])
    static let query = "SELECT eventname, catname FROM event JOIN category USING (catid)"

    // MARK: Runs

    @Test("A query runs with the result cache off, then its plan and steps are read by its query ID, with the run's figures")
    func query() async throws {
        let (connection, log) = Self.connection(Answers(reads: [Self.read()]))
        let explanation = try await RedshiftExplain.explain(Self.query + ";", analyze: true, deployment: .serverless, on: connection, waits: Self.twice)
        #expect(log.value == [RedshiftExplain.showResultCache, RedshiftExplain.resultCacheOff, RedshiftExplain.lastQueryIDSQL, Self.query,
                              RedshiftExplain.lastQueryIDSQL, RedshiftExplain.resultCacheOn, RedshiftActualPlan.readSQL(queryID: 42)])
        #expect(!explanation.wasRolledBack && explanation.results.map(\.rows.count) == [3])
        let plan = explanation.plan
        #expect(plan.isActual && plan.statements.count == 1)
        let statement = try #require(plan.statements.first)
        #expect(statement.kind == "Actual" && statement.text == Self.query && statement.warnings.isEmpty)
        #expect(statement.executionTime == 119 && statement.planningTime == 2 && statement.compileTime == 3)
        let properties = Dictionary(statement.properties.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        #expect(properties["Query ID"] == "42" && properties["Status"] == "success" && properties["Elapsed"] == "125.0 ms" && properties["Queued"] == "1.00 ms")
        #expect(properties["Running"] == "119.0 ms" && properties["Rows returned"] == "3" && properties["Time measured by PuggleDB"] != nil)
        #expect(properties["Result cache"] == nil)

        let root = try #require(plan.root)
        #expect(root.operation == "Hash Join" && root.actualRows == 3 && root.actualRowsRead == 8798 && root.estimatedRows == 8798)
        #expect(root.properties.contains { $0.name == "Hash Cond" } && root.properties.first { $0.name == "Steps" }?.children.count == 2)
        #expect(plan.nodes.map(\.id) == [1, 2, 3, 4] && plan.nodes.map(\.actualRows) == [3, 8798, 11, 11])
        let scan = try #require(root.children.first)
        #expect(scan.object == "event" && Set(scan.warnings.map(\.kind)) == ["spill", "skew", "alert"])
        #expect(scan.warnings.contains { $0.message == "Very selective query filter. Review the choice of sort key to enable range restricted scans." })
        #expect(scan.summary.contains { $0.name == "Range-restricted scan" } && scan.summary.first { $0.name == "Segment time" }?.value == "Segment 1: 70.0 ms")
    }

    @Test("A change runs inside a transaction that's rolled back; on a provisioned cluster its steps' summaries and alerts are read too")
    func change() async throws {
        let summary = Scripted.resultSet(["child_query_sequence", "nodeid", "seg", "step", "label", "rows", "bytes", "maxtime", "avgtime", "is_diskbased",
                                          "workmem", "rows_pre_filter"],
                                         [["1", "2", "1", "0", "scan   tbl=100 name=event", "8798", "350000", "70000", "65000", "t", "1048576", "100000"]])
        let alerts = Scripted.resultSet(["child_query_sequence", "event", "solution"], [["1", "Missing query planner statistics", "Run the ANALYZE command"]])
        let (connection, log) = Self.connection(Answers(statement: [Scripted.affected(9)], reads: [Self.read()], provisioned: summary + alerts))
        let sql = "DELETE FROM event WHERE eventid < 10"
        let explanation = try await RedshiftExplain.explain(sql, analyze: true, deployment: .provisioned, on: connection, waits: Self.twice)
        #expect(log.value == [RedshiftExplain.showResultCache, RedshiftExplain.resultCacheOff, RedshiftExplain.lastQueryIDSQL, "BEGIN", sql,
                              RedshiftExplain.lastQueryIDSQL, "ROLLBACK", RedshiftExplain.resultCacheOn, RedshiftActualPlan.readSQL(queryID: 42),
                              RedshiftActualPlan.provisionedSQL(queryID: 42)])
        #expect(explanation.wasRolledBack && explanation.results.map(\.rowsAffected) == [9])
        #expect(await connection.transactionStatus == .idle)
        let statement = try #require(explanation.plan.statements.first)
        #expect(statement.warnings.contains(RelationalPlanWarning(kind: "alert", message: "Missing query planner statistics. Run the ANALYZE command.")))
        let scan = try #require(explanation.plan.root?.children.first)
        #expect(scan.properties.contains { $0.name == "Working memory" } && scan.properties.first { $0.name == "Rows before filtering" }?.value == "100000")
        #expect(scan.warnings.contains { $0.kind == "diskBased" } && scan.properties.first { $0.name == "Step labels" }?.value == "scan   tbl=100 name=event")
        // Without the provisioned views (a Serverless workgroup has none), the SYS views' plan stands alone.
        let (serverless, serverlessLog) = Self.connection(Answers(statement: [Scripted.affected(9)], reads: [Self.read()]))
        _ = try await RedshiftExplain.explain(sql, analyze: true, deployment: .serverless, on: serverless, waits: Self.twice)
        #expect(!serverlessLog.value.contains { $0.contains("stl_explain") })
        // And where they refuse, the plan goes on without them.
        let (refusing, _) = Self.connection(Answers(statement: [Scripted.affected(9)], reads: [Self.read()]))
        #expect(try await RedshiftExplain.explain(sql, analyze: true, deployment: .provisioned, on: refusing, waits: Self.twice).plan.nodes.count == 4)
    }

    @Test("Inside an open transaction a change is refused, since Redshift has no savepoints; a query runs there, without the provisioned views")
    func openTransactions() async throws {
        let (connection, log) = Self.connection(Answers(reads: [Self.read()]))
        _ = try await connection.execute("BEGIN")
        await #expect(throws: RedshiftPlanError.self) {
            try await RedshiftExplain.explain("UPDATE event SET eventname = 'x'", analyze: true, on: connection, waits: Self.twice)
        }
        #expect(log.value == ["BEGIN"])
        let explanation = try await RedshiftExplain.explain(Self.query, analyze: true, deployment: .provisioned, on: connection, waits: Self.twice)
        #expect(!explanation.wasRolledBack && explanation.plan.isActual && !log.value.contains { $0.contains("stl_explain") })
        let stillOpen = await connection.transactionStatus
        #expect(!log.value.dropFirst().contains("BEGIN") && !log.value.contains("ROLLBACK") && stillOpen == .inTransaction)

        let failed = ScriptedRelationalConnection(database: "dev") { _, _, _ in [.transactionStatus(.failed)] }
        _ = try await failed.execute("SELECT 1/0")
        do {
            _ = try await RedshiftExplain.explain(Self.query, analyze: true, on: failed, waits: Self.twice)
            Issue.record("A failed transaction ran an actual plan")
        } catch let error as RedshiftPlanError {
            #expect(error.message == "The open transaction failed, so Redshift runs nothing more in it: roll it back first.")
        }
    }

    @Test("CREATE TABLE AS changes data, so its actual plan runs inside a transaction that's rolled back, as a change's does")
    func createTableAs() async throws {
        let (connection, log) = Self.connection(Answers(statement: [], reads: [Self.read()]))
        let sql = "CREATE TEMP TABLE recent AS SELECT * FROM event WHERE eventid > 10"
        let explanation = try await RedshiftExplain.explain(sql, analyze: true, deployment: .serverless, on: connection, waits: Self.twice)
        #expect(log.value == [RedshiftExplain.showResultCache, RedshiftExplain.resultCacheOff, RedshiftExplain.lastQueryIDSQL, "BEGIN", sql,
                              RedshiftExplain.lastQueryIDSQL, "ROLLBACK", RedshiftExplain.resultCacheOn, RedshiftActualPlan.readSQL(queryID: 42)])
        #expect(explanation.wasRolledBack && explanation.plan.isActual)
        #expect(await connection.transactionStatus == .idle)
        #expect(["CREATE TABLE t AS SELECT 1", "create local temporary table t as select 1", "CREATE TEMP TABLE t (id) AS SELECT 1"]
            .allSatisfy { RedshiftExplain.isExplainable($0) && RedshiftExplain.changesData($0) })
        #expect(!RedshiftExplain.isExplainable("CREATE TABLE t (id int)") && !RedshiftExplain.isExplainable("CREATE TABLE t (LIKE s)"))
    }

    @Test("Steps Redshift recorded under no node of the plan are kept with the statement, and their alerts become its warnings")
    func stepsWithoutNodes() async throws {
        // A step of plan node 9, which the plan doesn't have.
        let stray: RelationalRow = ["1", "9", "0", "2", "2", "0", "aggr", nil, "5000", "3", "1", "120", "40", "0", "0", nil, nil, nil, nil, "f", "f",
                                    "Nested Loop Join in the query plan"]
        let (connection, _) = Self.connection(Answers(reads: [Self.read(steps: Self.steps() + [stray])]))
        let plan = try await RedshiftExplain.explain(Self.query, analyze: true, on: connection, waits: Self.twice).plan
        let statement = try #require(plan.statements.first)
        let unmatched = try #require(statement.properties.first { $0.name == "Steps without a plan node" })
        #expect(unmatched.children.map(\.name) == ["Segment 2, step 0: aggr"] && unmatched.children.first?.value == "1 row")
        #expect(unmatched.children.first?.children.contains(RelationalPlanProperty(name: "Rows in", value: "3")) == true)
        #expect(statement.warnings.contains(RelationalPlanWarning(kind: "alert",
                                                                  message: "Nested Loop Join in the query plan. Review the join predicates to avoid Cartesian products.")))
        #expect(plan.nodes.map(\.id) == [1, 2, 3, 4] && plan.root?.properties.first { $0.name == "Steps" }?.children.map(\.value) == ["8798 rows", "3 rows"])
    }

    @Test("A statement the leader node runs alone gets no query ID of its own: its estimated plan, with a note")
    func leaderOnly() async throws {
        for ids in [["41", "41"], ["-1", "-1"]] {
            let (connection, log) = Self.connection(Answers(queryIDs: ids, explain: ["LD Seq Scan on pg_class  (cost=0.00..12.89 rows=489 width=68)"]))
            let explanation = try await RedshiftExplain.explain("SELECT * FROM pg_class", analyze: true, on: connection, waits: Self.twice)
            #expect(!explanation.plan.isActual && explanation.plan.statements.first?.kind == "Estimated")
            #expect(explanation.plan.statements.first?.warnings.first == RelationalPlanWarning(kind: "note", message: RedshiftExplain.leaderOnlyNote))
            #expect(log.value.last == "EXPLAIN SELECT * FROM pg_class" && !log.value.contains { $0.contains("sys_query_history") })
            #expect(explanation.plan.statements.first?.properties.contains { $0.name == "Query ID" } == false)
        }
    }

    @Test("The views are read until they hold the whole run, and no more often than the waits allow")
    func waits() async throws {
        let running = Self.read(history: Self.history(status: "running"), nodes: [], steps: [])
        let active = Self.read(steps: Self.steps(active: "t"))
        let (connection, log) = Self.connection(Answers(reads: [running, active, Self.read()]))
        let three = RedshiftPlanWaits(delays: [.zero, .zero, .zero, .zero])
        let explanation = try await RedshiftExplain.explain(Self.query, analyze: true, on: connection, waits: three)
        #expect(log.value.filter { $0.contains("sys_query_history") }.count == 3 && explanation.plan.statements[0].warnings.isEmpty)

        // Still running when the waits run out: EXPLAIN's plan with what had been recorded.
        let (slow, slowLog) = Self.connection(Answers(reads: [running]))
        let estimated = try await RedshiftExplain.explain(Self.query, analyze: true, on: slow, waits: Self.twice)
        #expect(slowLog.value.filter { $0.contains("sys_query_history") }.count == 2 && slowLog.value.last == "EXPLAIN " + Self.query)
        #expect(!estimated.plan.isActual && estimated.plan.statements[0].warnings.first?.message == RedshiftExplain.unrecordedNote(seconds: 1))
        #expect(estimated.plan.statements[0].properties.first { $0.name == "Status" }?.value == "running")
        // Recorded in part: the plan, with a note that some figures may be missing.
        let (partial, _) = Self.connection(Answers(reads: [active]))
        let partly = try await RedshiftExplain.explain(Self.query, analyze: true, on: partial, waits: Self.twice)
        #expect(partly.plan.isActual && partly.plan.statements[0].warnings.first?.message == RedshiftExplain.partialNote(seconds: 1))

        #expect(RedshiftPlanWaits.standard(for: .serverless).delays.count == 2 && RedshiftPlanWaits.standard(for: .provisioned).delays.count == 6)
        #expect(RedshiftPlanWaits.provisioned.totalSeconds == 11 && RedshiftPlanWaits.serverless.totalSeconds == 3)
    }

    @Test("A statement Redshift ran as several child queries has a plan for each, with its own text and time")
    func childQueries() async throws {
        let texts = Scripted.resultSet(["child_query_sequence", "sequence", "text"],
                                       [["1", "0", "CREATE TEMP TABLE volt_tt_1 AS SELECT "], ["1", "1", "catid FROM category" + String(repeating: " ", count: 181)],
                                        ["2", "0", "SELECT * FROM volt_tt_1"]])
        let read = Self.read(nodes: Self.nodes(child: "1") + Self.nodes(child: "2"), steps: Self.steps(child: "1") + Self.steps(child: "2"))
        let (connection, log) = Self.connection(Answers(reads: [read], childTexts: texts))
        let plan = try await RedshiftExplain.explain(Self.query, analyze: true, on: connection, waits: Self.twice).plan
        #expect(log.value.contains(RedshiftActualPlan.childTextSQL(queryID: 42)))
        #expect(plan.statements.map(\.kind) == ["Child query 1", "Child query 2"] && plan.statements.map(\.id) == [1, 2])
        #expect(plan.statements.map(\.text) == ["CREATE TEMP TABLE volt_tt_1 AS SELECT catid FROM category", "SELECT * FROM volt_tt_1"])
        #expect(plan.statements.map(\.executionTime) == [118, 118])
        #expect(plan.statements[0].properties.first?.name == "Child queries" && plan.statements[0].properties.contains { $0.name == "Query ID" })
        #expect(plan.statements[1].properties.contains { $0.name == "Child query time" } && !plan.statements[1].properties.contains { $0.name == "Query ID" })
        #expect(plan.nodes.count == 8)
        // Read back from its file, and shown as Redshift wrote it.
        let reopened = try RedshiftExplain.plan(fromFile: RedshiftExplain.fileData(of: plan))
        #expect(reopened.statements == plan.statements && reopened.isActual)
        let source = RedshiftExplain.readableSource(of: plan)
        #expect(source.hasPrefix("-- Child query 1\nXN Hash Join DS_BCAST_INNER") && source.contains("-- Child query 2\n"))
        #expect(source.contains("\n  Hash Cond: (\"outer\".catid = \"inner\".catid)\n"))
    }

    @Test("A result the cache answered keeps no plan: EXPLAIN's, with a note; a cache that's off stays off")
    func resultCache() async throws {
        let (connection, log) = Self.connection(Answers(cache: "off", reads: [Self.read(history: Self.history(cacheHit: "t"), nodes: [], steps: [])]))
        let plan = try await RedshiftExplain.explain(Self.query, analyze: true, on: connection, waits: Self.twice).plan
        #expect(!log.value.contains(RedshiftExplain.resultCacheOff) && !log.value.contains(RedshiftExplain.resultCacheOn))
        #expect(log.value.filter { $0.contains("sys_query_history") }.count == 1)
        #expect(plan.statements[0].warnings.first?.message == RedshiftExplain.cachedNote && !plan.isActual)
        #expect(plan.statements[0].properties.first { $0.name == "Result cache" }?.value == "Used: the result of query 17 was reused, so the statement didn’t run.")
    }

    @Test("A statement that fails or is cancelled still has its transaction rolled back and the result cache turned back on")
    func cleanUp() async throws {
        let (failing, failingLog) = Self.connection(Answers(statement: [.message(Scripted.error("division by zero"))]))
        await #expect(throws: RelationalStatementError.self) {
            try await RedshiftExplain.explain("INSERT INTO t SELECT 1/0", analyze: true, on: failing, waits: Self.twice)
        }
        let failingStatus = await failing.transactionStatus
        #expect(Array(failingLog.value.suffix(2)) == ["ROLLBACK", RedshiftExplain.resultCacheOn] && failingStatus == .idle)

        var answers = Answers()
        answers.statement = []
        let log = LockedValue<[String]>([])
        let ids = LockedValue(["41", "42"])
        let cancelling = ScriptedRelationalConnection(database: "dev") { sql, _, _ in
            log.withLock { $0.append(sql) }
            switch sql {
            case RedshiftExplain.showResultCache: return Scripted.resultSet(["enable_result_cache_for_session"], [["on"]])
            case RedshiftExplain.lastQueryIDSQL: return Scripted.resultSet(["last_user_query_id"], [[ids.withLock { $0.removeFirst() }]])
            case "BEGIN": return [.transactionStatus(.inTransaction)]
            case "ROLLBACK": return [.transactionStatus(.idle)]
            case "DELETE FROM t":
                withUnsafeCurrentTask { $0?.cancel() }
                return [Scripted.affected(1)]
            default: return []
            }
        }
        let task = Task { try await RedshiftExplain.explain("DELETE FROM t", analyze: true, on: cancelling, waits: Self.twice) }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(Array(log.value.suffix(3)) == ["DELETE FROM t", "ROLLBACK", RedshiftExplain.resultCacheOn])
        #expect(await cancelling.transactionStatus == .idle)
    }

    @Test("What can't be explained is refused in a sentence before anything runs; an estimated plan is EXPLAIN's")
    func refusals() async throws {
        let (connection, log) = Self.connection(Answers())
        let plans = "Redshift shows the plans of queries and of INSERT, UPDATE, DELETE, MERGE and CREATE TABLE AS statements, not of "
        let refused = [("  ;", "There’s no statement to explain."), ("VACUUM event", plans + "VACUUM."),
                       ("CREATE VIEW v AS SELECT 1", plans + "other CREATE statements."), ("CREATE TABLE t (id int)", plans + "other CREATE statements."),
                       ("SELECT 1; SELECT 2", "Redshift explains one statement at a time: select the one to explain.")]
        for (sql, sentence) in refused {
            do {
                _ = try await RedshiftExplain.explain(sql, analyze: true, on: connection)
                Issue.record("“\(sql)” was explained")
            } catch let error as RedshiftPlanError {
                #expect(error.message == sentence, "\(sql)")
            }
        }
        #expect(log.value.isEmpty)
        do {
            _ = try await RedshiftExplain.explain("GRANT SELECT ON t TO u", analyze: false, on: connection)
        } catch let error as RedshiftPlanError {
            #expect(error.message == "Redshift shows the plans of queries and of INSERT, UPDATE, DELETE, MERGE and CREATE TABLE AS statements, not of GRANT.")
        }
        let estimated = try await RedshiftExplain.explain("explain " + Self.query, analyze: false, on: connection)
        #expect(log.value == ["EXPLAIN " + Self.query] && !estimated.plan.isActual && estimated.plan.nodes.count == 4 && estimated.results.isEmpty)
    }
}
