import Foundation
import Testing
@testable import PuggleDBKit

/// MariaDB’s plans as MariaDB 10.11 and 12.3 write them: EXPLAIN FORMAT=JSON and ANALYZE FORMAT=JSON read into steps,
/// and the statements PuggleDB sends for them.
@Suite("MariaDB plans")
struct MariaDBPlanTests {
    static let sortedJoin = #"""
        {"query_block":{"select_id":1,"filesort":{"sort_key":"sum(o.total) desc","temporary_table":{"nested_loop":[{"table":{"table_name":"c","access_type":"ref","possible_keys":["PRIMARY","region"],"key":"region","key_length":"5","used_key_parts":["region"],"ref":["const"],"rows":29,"filtered":100,"attached_condition":"c.region <=> 3"}},{"table":{"table_name":"o","access_type":"ref","possible_keys":["c_id"],"key":"c_id","key_length":"5","used_key_parts":["c_id"],"ref":["puggledb_t_research.c.id"],"rows":5,"filtered":100,"attached_condition":"o.`status` = 'open'"}}]}}}}
        """#

    static let analyzed = #"""
        {"query_optimization":{"r_total_time_ms":0.025543053},"query_block":{"select_id":1,"r_loops":1,"r_total_time_ms":0.199996672,"filesort":{"sort_key":"sum(o.total) desc","r_loops":1,"r_total_time_ms":0.003804285,"r_limit":5,"r_used_priority_queue":true,"r_output_rows":6,"r_sort_mode":"sort_key,rowid","temporary_table":{"nested_loop":[{"table":{"table_name":"c","access_type":"ref","possible_keys":["PRIMARY","region"],"key":"region","key_length":"5","used_key_parts":["region"],"ref":["const"],"r_loops":1,"rows":29,"r_rows":29,"r_table_time_ms":0.014464642,"r_other_time_ms":0.004389559,"r_engine_stats":{"pages_accessed":30},"filtered":100,"r_filtered":100,"attached_condition":"c.region <=> 3"}},{"table":{"table_name":"o","access_type":"ref","possible_keys":["c_id"],"key":"c_id","key_length":"5","used_key_parts":["c_id"],"ref":["puggledb_t_research.c.id"],"r_loops":29,"rows":5,"r_rows":10,"r_table_time_ms":0.121026414,"r_other_time_ms":0.050124584,"r_engine_stats":{"pages_accessed":639},"filtered":100,"r_filtered":66.55172414,"attached_condition":"o.`status` = 'open'"}}]}}}}
        """#

    static let costed = #"""
        {"query_block":{"select_id":1,"cost":0.35072016,"filesort":{"sort_key":"sum(o.total) desc","temporary_table":{"nested_loop":[{"table":{"table_name":"c","access_type":"ref","possible_keys":["PRIMARY","region"],"key":"region","key_length":"5","used_key_parts":["region"],"ref":["const"],"loops":1,"rows":29,"cost":0.03127488,"filtered":100,"attached_condition":"c.region <=> 3"}},{"table":{"table_name":"o","access_type":"ref","possible_keys":["c_id"],"key":"c_id","key_length":"5","used_key_parts":["c_id"],"ref":["puggledb_t_research.c.id"],"loops":29,"rows":10,"cost":0.31944528,"filtered":100,"attached_condition":"o.`status` = 'open'"}}]}}}}
        """#

    static let unionAnalyzed = #"""
        {"query_optimization":{"r_total_time_ms":0.078635815},"query_block":{"union_result":{"table_name":"<union1,3>","access_type":"ALL","r_loops":1,"r_rows":124,"query_specifications":[{"query_block":{"select_id":1,"r_loops":1,"r_total_time_ms":0.311282446,"nested_loop":[{"table":{"table_name":"c","access_type":"ALL","possible_keys":["PRIMARY"],"r_loops":1,"rows":200,"r_rows":200,"r_table_time_ms":0.015300749,"r_other_time_ms":0.009949667,"filtered":56.25,"r_filtered":55.5,"attached_condition":"c.`name` like 'c1%'"}},{"table":{"table_name":"<subquery2>","access_type":"eq_ref","possible_keys":["distinct_key"],"key":"distinct_key","key_length":"4","used_key_parts":["c_id"],"ref":["func"],"r_loops":111,"rows":1,"r_rows":1,"r_table_time_ms":0.066846714,"r_other_time_ms":0.03674688,"filtered":100,"r_filtered":100,"materialized":{"unique":1,"query_block":{"select_id":2,"nested_loop":[{"table":{"table_name":"o","access_type":"ALL","possible_keys":["c_id"],"r_loops":1,"rows":2000,"r_rows":2000,"r_table_time_ms":0.094396423,"r_other_time_ms":0.086955075,"filtered":100,"r_filtered":96.7,"attached_condition":"o.total > 100"}}]}}}}]}},{"query_block":{"select_id":3,"operation":"UNION","r_loops":1,"r_total_time_ms":0.016554908,"nested_loop":[{"table":{"table_name":"c","access_type":"ref","possible_keys":["region"],"key":"region","key_length":"5","used_key_parts":["region"],"ref":["const"],"r_loops":1,"rows":28,"r_rows":28,"r_table_time_ms":0.010200499,"r_other_time_ms":0.005643719,"filtered":100,"r_filtered":100,"attached_condition":"c.region = (subquery#4)"}}],"subqueries":[{"query_block":{"select_id":4,"table":{"message":"Select tables optimized away"}}}]}}]}}}
        """#

    static func near(_ value: Double?, _ expected: Double) -> Bool {
        guard let value else { return false }
        return abs(value - expected) < 1e-6
    }

    @Test("EXPLAIN FORMAT=JSON reads as a sort over a temporary table over a join, with each table’s rows per read and how often it’s read: catches MariaDB’s plan read as MySQL’s, which loses its rows")
    func estimated() throws {
        let plan = try MySQLExplain.plan(fromText: Self.sortedJoin, statement: "SELECT …")
        #expect(!plan.isActual && plan.sourceFormat == .json)
        let block = try #require(plan.root)
        #expect(block.operation == "Select #1" && block.children.count == 1)
        let sort = block.children[0]
        #expect(sort.operation == "Sort" && sort.summary.contains { $0.name == "Sort key" && $0.value == "sum(o.total) desc" })
        #expect(sort.warnings.map(\.kind) == [MySQLPlanSteps.WarningKind.filesort])
        let temporary = try #require(sort.children.first)
        #expect(temporary.operation == "Temporary table" && temporary.warnings.map(\.kind) == [MySQLPlanSteps.WarningKind.temporaryTable])
        let join = try #require(temporary.children.first)
        #expect(join.operation == "Nested loop join" && join.estimatedRows == 145 && join.children.count == 2)
        let (first, second) = (join.children[0], join.children[1])
        #expect(first.operation == "Index lookup" && first.object == "c" && first.index == "region" && first.estimatedRows == 29)
        #expect(second.object == "o" && second.estimatedRows == 5 && second.estimatedExecutions == 29)
        #expect(second.summary.contains { $0.name == "Lookup" && $0.value == "c_id=puggledb_t_research.c.id" })
        #expect(Set(plan.nodes.map(\.id)).count == plan.nodes.count)
    }

    @Test("ANALYZE FORMAT=JSON is an actual plan: each table’s runs, rows read and kept, and own time; the sort’s rows and time; the block’s time beyond them; planning and running time: catches measurements left out")
    func analyzed() throws {
        let plan = try MySQLExplain.plan(fromText: Self.analyzed)
        #expect(plan.isActual)
        let statement = try #require(plan.statements.first)
        #expect(Self.near(statement.planningTime, 0.025543053) && Self.near(statement.executionTime, 0.199996672))
        let block = try #require(plan.root)
        let sort = block.children[0]
        #expect(sort.actualRows == 6 && Self.near(sort.actualTimeMs, 0.003804285) && sort.actualExecutions == 1)
        let join = sort.children[0].children[0]
        let orders = join.children[1]
        #expect(orders.actualExecutions == 29 && orders.actualRowsRead == 10 && Self.near(orders.actualRows, 6.655172414))
        #expect(Self.near(orders.actualTimeMs, 0.171150998))
        #expect(Self.near(join.actualRows, 6.655172414 * 29) && join.actualExecutions == 1)
        #expect(Self.near(block.actualTimeMs, 0.199996672 - 0.003804285 - 0.018854201 - 0.171150998))
    }

    @Test("MariaDB 11’s costs and loops: the statement’s, each table’s, the join’s sum: catches costs dropped")
    func costs() throws {
        let plan = try MySQLExplain.plan(fromText: Self.costed)
        #expect(Self.near(plan.statements.first?.estimatedCost, 0.35072016))
        let join = try #require(plan.root?.children.first?.children.first?.children.first)
        #expect(Self.near(join.estimatedCost, 0.35072016) && Self.near(join.children[1].estimatedCost, 0.31944528))
        #expect(join.children[1].estimatedExecutions == 29 && join.estimatedRows == 290)
    }

    @Test("A join buffer, a changed table, a derived table and a plan without tables: catches MariaDB’s block-nl-join, update: 1 and materialized read wrongly")
    func shapes() throws {
        let buffered = try MySQLExplain.plan(fromText: #"""
            {"query_block":{"select_id":1,"nested_loop":[{"table":{"table_name":"a","access_type":"ALL","rows":200,"filtered":100}},{"block-nl-join":{"table":{"table_name":"b","access_type":"ALL","rows":200,"filtered":100},"buffer_type":"flat","buffer_size":"33KiB","join_type":"BNL","attached_condition":"b.`name` = a.`name`"}}]}}
            """#)
        let join = try #require(buffered.root?.children.first)
        #expect(join.operation == "Block nested loop join" && join.estimatedRows == 40_000)
        let inner = join.children[1]
        #expect(inner.warnings.map(\.kind).contains(MySQLPlanSteps.WarningKind.joinBuffer) && inner.estimatedExecutions == 1)
        #expect(inner.summary.contains { $0.name == "Condition" && $0.value == "b.`name` = a.`name`" })
        #expect(inner.warnings.first { $0.kind == MySQLPlanSteps.WarningKind.fullTableScan }?.message.contains("MariaDB") == true)

        let update = try MySQLExplain.plan(fromText: #"""
            {"query_block":{"select_id":1,"table":{"update":1,"table_name":"o","access_type":"range","possible_keys":["c_id"],"key":"c_id","key_length":"5","used_key_parts":["c_id"],"rows":10,"attached_condition":"o.c_id = 5"}}}
            """#, statement: "UPDATE o SET total = total + 1 WHERE c_id = 5")
        let change = try #require(update.root?.children.first)
        #expect(change.operation == "Update" && change.object == "o" && change.children.first?.operation == "Index range scan")
        #expect(update.statements.first?.kind == "UPDATE")

        let derived = try MySQLExplain.plan(fromText: #"""
            {"query_block":{"select_id":1,"nested_loop":[{"table":{"table_name":"<derived2>","access_type":"ALL","rows":2000,"filtered":100,"attached_condition":"d.n > 5","materialized":{"query_block":{"select_id":2,"having_condition":"n > 5","nested_loop":[{"table":{"table_name":"o","access_type":"index","key":"c_id","key_length":"5","used_key_parts":["c_id"],"rows":2000,"filtered":100,"using_index":true}}]}}}}]}}
            """#)
        let scan = try #require(derived.root?.children.first)
        #expect(scan.object == "<derived2>" && !scan.warnings.contains { $0.kind == MySQLPlanSteps.WarningKind.fullTableScan })
        let materialize = try #require(scan.children.first)
        #expect(materialize.operation == "Materialize" && materialize.children.first?.operation == "Select #2")
        #expect(materialize.children.first?.summary.contains { $0.name == "Having" } == true)
        #expect(materialize.children.first?.children.first?.operation == "Covering index scan")

        let constant = try MySQLExplain.plan(fromText: #"{"query_block":{"select_id":1,"table":{"message":"No tables used"}}}"#)
        #expect(constant.root?.children.first?.operation == "No tables used")
    }

    @Test("A measured UNION with a semi-join materialized and a subquery optimized away: catches blocks lost under MariaDB’s union and subqueries")
    func union() throws {
        let plan = try MySQLExplain.plan(fromText: Self.unionAnalyzed)
        #expect(plan.isActual)
        let union = try #require(plan.root?.children.first)
        #expect(union.operation == "Union" && union.object == "<union1,3>" && union.actualRows == 124)
        #expect(union.children.map(\.operation) == ["Select #1", "Select #3"])
        let semiJoin = union.children[0].children[0].children[1]
        #expect(semiJoin.object == "<subquery2>" && semiJoin.children.first?.operation == "Materialize")
        #expect(semiJoin.children.first?.children.first?.summary.contains { $0.value == "subquery, materialized without duplicates" } == true)
        let subquery = try #require(union.children[1].children.last)
        #expect(subquery.operation == "Select #4" && subquery.children.first?.operation == "Select tables optimized away")
    }

    @Test("MySQL’s first JSON version still reads as MySQL’s: catches MariaDB’s reader taking MySQL’s plans")
    func mySQLStaysMySQL() throws {
        let text = #"""
            {"query_block":{"select_id":1,"cost_info":{"query_cost":"1.25"},"table":{"table_name":"t","access_type":"ALL","rows_examined_per_scan":10,"rows_produced_per_join":10,"filtered":"100.00","cost_info":{"read_cost":"0.25","eval_cost":"1.00","prefix_cost":"1.25","data_read_per_join":"80"},"used_columns":["id"]}}}
            """#
        let value = try RelationalJSONParser.parse(text)
        #expect(!MariaDBPlanJSON.isMariaDB(value))
        let plan = try MySQLExplain.plan(fromText: text)
        #expect(plan.statements.first?.estimatedCost == 1.25 && plan.root?.children.first?.estimatedRowsRead == 10)
    }

    @Test("PuggleDB asks MariaDB with EXPLAIN FORMAT=JSON, and ANALYZE FORMAT=JSON inside a transaction or savepoint it rolls back; a typed ANALYZE asks for an actual plan, ANALYZE TABLE doesn’t: catches EXPLAIN ANALYZE, which MariaDB doesn’t have")
    func statements() throws {
        let server = MariaDBAdminTest.maria1011
        #expect(MySQLExplain.script(for: "SELECT 1;", analyze: false, server: server, inTransaction: false) == ["EXPLAIN FORMAT=JSON SELECT 1", "SHOW WARNINGS"])
        #expect(MySQLExplain.script(for: "SELECT 1", analyze: true, server: server, inTransaction: false)
            == ["START TRANSACTION", "ANALYZE FORMAT=JSON SELECT 1", "SHOW WARNINGS", "ROLLBACK"])
        #expect(MySQLExplain.script(for: "DELETE FROM t", analyze: true, server: server, inTransaction: true)
            == ["SAVEPOINT puggledb_explain", "ANALYZE FORMAT=JSON DELETE FROM t", "SHOW WARNINGS", "ROLLBACK TO SAVEPOINT puggledb_explain",
                "RELEASE SAVEPOINT puggledb_explain"])
        #expect(MySQLExplain.script(for: "analyze format=json select 2", analyze: false, server: server, inTransaction: false)
            == ["START TRANSACTION", "ANALYZE FORMAT=JSON select 2", "SHOW WARNINGS", "ROLLBACK"])
        let request = try MariaDBExplain.request("ANALYZE UPDATE t SET a = 1")
        #expect(request.analyze && request.kind == "UPDATE" && request.statement == "UPDATE t SET a = 1")
        #expect(throws: MySQLPlanError.self) { try MariaDBExplain.request("ANALYZE TABLE t") }
        do {
            _ = try MariaDBExplain.request("SHOW TABLES")
        } catch let error as MySQLPlanError {
            #expect(error.message.hasPrefix("MariaDB explains"))
        }
        let column = RelationalColumn(name: "ANALYZE", type: RelationalColumnType(name: "longtext", category: .text))
        let result = RelationalResult(columns: [column], rows: [[Self.analyzed]])
        #expect(MySQLExplain.isPlanResult(result))
        let plan = try MySQLExplain.plan(fromResults: [result], isActual: true, statement: "SELECT …")
        #expect(plan.isActual && plan.root?.operation == "Select #1")
    }

    @Test("On a MariaDB connection, plans without tables and an INSERT’s read as MariaDB’s, a MySQL plan still as MySQL’s, and what a step does and what isn’t a plan say MariaDB; MySQL’s words stay: catches MySQL in a MariaDB window’s plans")
    func connectionWords() throws {
        let server = MariaDBAdminTest.maria1011
        let mySQLServer = MySQLServerInfo(versionString: "8.4.3", version: MySQLVersion(major: 8, minor: 4, patch: 3))
        let impossible = #"{"query_block":{"select_id":1,"table":{"message":"Impossible WHERE noticed after reading const tables"}}}"#
        let step = try #require(try MySQLExplain.plan(fromText: impossible, server: server).root?.children.first)
        #expect(step.operation == "Impossible WHERE noticed after reading const tables" && step.symbol == "zeroRows")
        #expect(MySQLExplain.description(ofSymbol: "zeroRows", server: server) == "Returns no rows: MariaDB found before running the query that nothing can match.")
        #expect(MySQLExplain.description(ofSymbol: "constantRow", server: server) == "Returns a row that MariaDB read while planning, such as one found by its primary key.")
        #expect(MySQLExplain.description(ofSymbol: "zeroRows") == "Returns no rows: MySQL found before running the query that nothing can match.")
        #expect(MySQLExplain.description(ofSymbol: "constantRow", server: mySQLServer) == MySQLExplain.description(ofSymbol: "constantRow"))

        let column = RelationalColumn(name: "EXPLAIN", type: RelationalColumnType(name: "longtext", category: .text))
        let console = try MySQLExplain.plan(fromResults: [RelationalResult(columns: [column], rows: [[impossible]])], isActual: false, server: server)
        #expect(console.root?.children.first?.symbol == "zeroRows")
        let insert = try MySQLExplain.plan(fromText: #"{"query_block":{"select_id":1,"table":{"table_name":"t"}}}"#, statement: "INSERT INTO t VALUES (1, 1)", server: server)
        #expect(insert.statements.first?.kind == "INSERT" && insert.root?.children.first?.object == "t" && insert.root?.children.first?.warnings.isEmpty == true)

        let mySQLPlan = #"""
            {"query_block":{"select_id":1,"cost_info":{"query_cost":"1.25"},"table":{"table_name":"t","access_type":"ALL","rows_examined_per_scan":10,"rows_produced_per_join":10,"filtered":"100.00","cost_info":{"read_cost":"0.25","eval_cost":"1.00","prefix_cost":"1.25","data_read_per_join":"80"}}}}
            """#
        let mySQL = try MySQLExplain.plan(fromText: mySQLPlan, server: server)
        #expect(mySQL.statements.first?.estimatedCost == 1.25 && mySQL.root?.children.first?.estimatedRowsRead == 10)

        #expect(throws: MySQLPlanError("This isn’t a MariaDB plan: it isn’t the JSON that EXPLAIN FORMAT=JSON and ANALYZE FORMAT=JSON print, or EXPLAIN’s table.")) {
            try MySQLExplain.plan(fromText: "id select_type", server: server)
        }
        #expect(throws: MySQLPlanError("This JSON isn’t a MariaDB plan: it has no query block.")) { try MySQLExplain.plan(fromFile: Data(#"{"rows":1}"#.utf8), server: server) }
        #expect(throws: MySQLPlanError("This isn’t a MySQL plan: it isn’t EXPLAIN’s JSON or the tree EXPLAIN ANALYZE prints.")) {
            try MySQLExplain.plan(fromText: "id select_type", server: mySQLServer)
        }
        #expect(throws: MySQLPlanError("This JSON isn’t a MySQL plan: it has no query block or operation.")) { try MySQLExplain.plan(fromFile: Data(#"{"rows":1}"#.utf8)) }
    }
}
