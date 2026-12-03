import Foundation
import Testing
@testable import PuggleDBKit

/// MySQL’s plans: every form EXPLAIN gives read into the shared plan, asking for estimated and actual plans safely, plan
/// files, and comparing two plans.
@Suite("MySQL plans", .timeLimit(.minutes(1)))
struct MySQLPlanTests {
    private static let join = "SELECT o.id, c.name FROM orders o JOIN customers c ON c.id = o.customer_id ORDER BY o.total DESC"

    // MARK: Version-1 JSON

    @Test("Version-1 JSON reads as a query block over a sort over a left-deep join, with costs, rows per execution and the scan’s warning: catches tables drawn side by side with no join")
    func versionOneJoin() throws {
        let plan = try MySQLExplain.plan(fromText: MySQLPlanFixtures.joinJSON, statement: Self.join)
        #expect(plan.sourceFormat == .json && !plan.isActual)
        let statement = try #require(plan.statements.first)
        #expect(statement.estimatedCost == 4.75 && statement.kind == "SELECT" && statement.text == Self.join)
        let root = try #require(plan.root)
        #expect(root.operation == "Select #1" && root.symbol == "select" && root.id == 1)
        let sort = try #require(root.children.first)
        #expect(sort.operation == "Sort" && sort.warnings.map(\.kind) == ["Filesort"] && sort.operatorCost == 10)
        let join = try #require(sort.children.first)
        #expect(join.operation == "Nested loop join" && join.estimatedCost == 4.75 && join.estimatedRows == 10)
        #expect(join.children.map(\.object) == ["o", "c"])
        let orders = join.children[0]
        #expect(orders.operation == "Table scan" && orders.estimatedRows == 10 && orders.estimatedCost == 1.25)
        #expect(orders.warnings.first?.kind == "FullTableScan" && orders.warnings.first?.message.contains("idx_customer") == true)
        #expect(orders.summary.contains { $0.name == "Condition" && $0.value.contains("customer_id") })
        let customers = join.children[1]
        #expect(customers.operation == "Single-row index lookup" && customers.index == "PRIMARY" && customers.estimatedExecutions == 10)
        #expect(customers.estimatedCost == 3.5 && customers.summary.first?.value == "id=shop.o.customer_id")
        #expect(plan.nodes.map(\.id) == [1, 2, 3, 4, 5])
    }

    @Test("Every field of version-1 JSON is kept in the step’s properties, nested as it nests them: catches a plan read with numbers lost")
    func versionOneKeepsEverything() throws {
        let plan = try MySQLExplain.plan(fromText: MySQLPlanFixtures.joinJSON)
        let customers = try #require(plan.nodes.first { $0.object == "c" })
        let names = Set(customers.properties.map(\.name))
        #expect(names.isSuperset(of: ["table_name", "access_type", "possible_keys", "key", "used_key_parts", "key_length", "ref", "rows_examined_per_scan",
                                      "rows_produced_per_join", "filtered", "cost_info", "used_columns"]))
        let cost = try #require(customers.properties.first { $0.name == "cost_info" })
        #expect(cost.children.map(\.name) == ["read_cost", "eval_cost", "prefix_cost", "data_read_per_join"])
        #expect(cost.children.first?.value == "2.50")
    }

    @Test("A UNION gathers its query blocks under a step with its temporary table, each saying how it runs: catches a UNION read as one block")
    func versionOneUnion() throws {
        let plan = try MySQLExplain.plan(fromText: MySQLPlanFixtures.unionJSON)
        let root = try #require(plan.root)
        let union = try #require(root.children.first)
        #expect(union.operation == "Union with deduplication" && union.warnings.map(\.kind) == ["TemporaryTable"])
        #expect(union.children.map(\.operation) == ["Select #1", "Select #2"])
        #expect(union.children[1].children.first?.operation == "Covering index scan")
        #expect(union.children[0].summary.first?.value == "independent, cacheable")
    }

    @Test("A derived table is materialized from its own block, and a subquery hangs from the table that uses it, without a scan warning for the derived table: catches warnings on MySQL’s own temporary tables")
    func versionOneDerived() throws {
        let plan = try MySQLExplain.plan(fromText: MySQLPlanFixtures.derivedJSON)
        let derived = try #require(plan.nodes.first { $0.object == "d" })
        #expect(derived.warnings.isEmpty)
        #expect(derived.children.map(\.operation) == ["Materialize", "Select #3"])
        #expect(derived.children[1].summary.first?.value == "subquery in a condition; independent, cacheable")
        let group = try #require(plan.nodes.first { $0.operation.hasPrefix("Group") })
        #expect(group.operation == "Group using temporary table" && group.warnings.map(\.kind) == ["TemporaryTable"])
        #expect(plan.nodes.filter { $0.object == "orders" }.count == 2)
    }

    @Test("A write explains as its Update step over how it finds rows, and a statement without tables as one step: catches an UPDATE drawn as a plain range scan")
    func versionOneWrites() throws {
        let update = try MySQLExplain.plan(fromText: MySQLPlanFixtures.updateJSON, statement: "UPDATE orders SET total = 0 WHERE id < 5")
        #expect(update.statements.first?.kind == "UPDATE")
        let step = try #require(update.root?.children.first)
        #expect(step.operation == "Update" && step.symbol == "update" && step.children.first?.operation == "Index range scan")
        let none = try MySQLExplain.plan(fromText: MySQLPlanFixtures.noTablesJSON)
        #expect(none.root?.children.first?.operation == "No tables used" && none.root?.children.first?.symbol == "constantRow")
    }

    // MARK: Trees

    @Test("A tree reads its steps by indentation, with each step’s table, index and details: catches a lookup read as a table named “c using PRIMARY”")
    func tree() throws {
        let plan = try MySQLExplain.plan(fromText: MySQLPlanFixtures.joinTree)
        #expect(plan.sourceFormat == .text && !plan.isActual)
        let root = try #require(plan.root)
        #expect(root.operation == "Sort" && root.summary.first?.value == "o.total DESC" && root.warnings.map(\.kind) == ["Filesort"])
        #expect(plan.nodes.map(\.operation) == ["Sort", "Stream results", "Nested loop inner join", "Filter", "Table scan", "Single-row index lookup"])
        let lookup = try #require(plan.nodes.last)
        #expect(lookup.object == "c" && lookup.index == "PRIMARY" && lookup.summary.first?.value == "id=o.customer_id" && lookup.estimatedRows == 1)
        #expect(plan.nodes[4].warnings.map(\.kind) == ["FullTableScan"] && plan.nodes[2].estimatedCost == 4.75)
    }

    @Test("EXPLAIN ANALYZE’s tree is an actual plan: rows and loops per step, and each step’s own time over every loop: catches a nested lookup’s time counted once")
    func analyze() throws {
        let plan = try MySQLExplain.plan(fromText: MySQLPlanFixtures.joinAnalyze)
        #expect(plan.isActual)
        let lookup = try #require(plan.nodes.last)
        #expect(lookup.actualRows == 1 && lookup.actualExecutions == 10)
        #expect(abs((lookup.actualTimeMs ?? 0) - 0.05) < 0.000_001)
        let join = plan.nodes[2]
        #expect(abs((join.actualTimeMs ?? 0) - 0.012) < 0.000_001)
        #expect(abs((plan.statements.first?.executionTime ?? 0) - 0.128) < 0.000_001)
    }

    @Test("A tree’s other shapes read too: index conditions, a hash join without a condition, a step that never ran, temporary tables: catches a cross join without its warning")
    func treeShapes() throws {
        let plan = try MySQLExplain.plan(fromText: MySQLPlanFixtures.analyzeShapes)
        let nodes = plan.nodes
        #expect(nodes.map(\.symbol) == ["temporaryTableScan", "temporaryAggregate", "hashJoin", "indexRangeScan", "hash", "indexScan", "subquery", "zeroRows"])
        #expect(nodes[1].warnings.map(\.kind) == ["TemporaryTable"] && nodes[0].warnings.isEmpty)
        #expect(nodes[2].warnings.map(\.kind) == ["NoJoinPredicate"])
        let range = nodes[3]
        #expect(range.object == "o" && range.index == "idx_total")
        #expect(range.summary.map(\.name) == ["Index condition", "Ranges"] && range.summary.last?.value == "5 < total")
        #expect(nodes[6].summary.first?.value == "subquery in condition; run only once")
        #expect(nodes[7].actualRows == 0 && nodes[7].actualExecutions == 0 && nodes[7].summary.first?.value == "Impossible WHERE")
    }

    @Test("EXPLAIN ANALYZE’s steps have estimates only where MySQL gives one to compare, each of one loop: catches a sort taken to have expected no rows, and a step that never ran compared with its estimate")
    func estimatesToCompare() throws {
        let plan = try MySQLExplain.plan(fromText: """
            -> Limit: 5 row(s)  (actual time=0.0635..0.0637 rows=5 loops=1)
                -> Nested loop inner join  (cost=29.3 rows=150) (actual time=0.0189..0.0493 rows=120 loops=1)
                    -> Table scan on c  (cost=4.25 rows=40) (actual time=0.00425..0.00854 rows=40 loops=1)
                    -> Index lookup on o using fk (customer_id=c.id)  (cost=0.26 rows=3.75) (actual time=393e-6..560e-6 rows=3 loops=40)
                    -> Index lookup on i using fk (order_id=o.id)  (cost=0.26 rows=25) (never executed)
            """)
        let nodes = plan.nodes
        #expect(nodes.map(\.estimatedRows) == [nil, 150, 40, 3.75, nil])
        #expect(nodes[3].actualRows == 3 && nodes[3].actualExecutions == 40 && nodes[3].estimatedExecutions == nil)
        #expect(nodes[4].actualRows == 0 && nodes[4].properties.contains { $0.name == "Estimated rows" && $0.value == "25" })
    }

    @Test("Steps’ words read into an operation, a table and an index, whatever the step: catches “Filter: (a on b)” read as a table")
    func stepWords() {
        let filter = MySQLPlanSteps.step("Filter: (t.name = 'on the road')")
        #expect(filter.operation == "Filter" && filter.object == nil && filter.details.first?.value == "(t.name = 'on the road')")
        let merge = MySQLPlanSteps.step("Index range scan on t using union(idx_a,idx_b)")
        #expect(merge.object == "t" && merge.index == "union(idx_a,idx_b)")
        let reverse = MySQLPlanSteps.step("Index scan on t using idx (reverse)")
        #expect(reverse.index == "idx" && reverse.details.first?.value == "Reverse")
        let cte = MySQLPlanSteps.step("Materialize CTE totals")
        #expect(cte.operation == "Materialize CTE" && cte.object == "totals")
        let update = MySQLPlanSteps.step("Update t (buffered)")
        #expect(update.operation == "Update" && update.object == "t")
        let limit = MySQLPlanSteps.step("Limit/Offset: 10/20 row(s)")
        #expect(limit.operation == "Limit/Offset" && limit.details.first?.value == "10/20 row(s)")
        #expect(MySQLPlanSteps.step("Remove duplicate t rows using temporary table (weedout)").operation == "Remove duplicate t rows using temporary table")
        #expect(MySQLPlanSteps.symbol("Remove duplicate t rows using temporary table") == "removeDuplicates")
    }

    // MARK: Version-2 JSON and the traditional table

    @Test("Version-2 JSON reads as the same steps as the tree, with the rewritten query and its fields as properties: catches 8.4’s plans read as empty")
    func versionTwo() throws {
        let plan = try MySQLExplain.plan(fromText: MySQLPlanFixtures.joinJSONV2)
        #expect(plan.sourceFormat == .json && !plan.isActual)
        #expect(plan.nodes.map(\.operation) == ["Sort", "Nested loop inner join", "Filter", "Table scan", "Single-row index lookup"])
        let scan = plan.nodes[3]
        #expect(scan.object == "o" && scan.warnings.map(\.kind) == ["FullTableScan"] && scan.properties.contains { $0.name == "schema_name" && $0.value == "shop" })
        let statement = try #require(plan.statements.first)
        #expect(statement.kind == "SELECT" && statement.text.hasPrefix("/* select#1 */") && statement.estimatedCost == 4.75)
        #expect(statement.properties.first?.name == "Rewritten query")
    }

    @Test("Version-2 JSON as MySQL 9.7 and 26.10 write it, the steps under query_plan, reads as the same steps with the rewritten query, kind and JSON version: catches 9.x plans refused as not being plans")
    func versionTwoNested() throws {
        #expect(MySQLExplain.isPlanText(MySQLPlanFixtures.joinJSONV2Nested))
        let plan = try MySQLExplain.plan(fromText: MySQLPlanFixtures.joinJSONV2Nested)
        #expect(plan.sourceFormat == .json && !plan.isActual)
        #expect(plan.nodes.map(\.operation) == ["Nested loop inner join", "Sort", "Filter", "Table scan", "Single-row index lookup"])
        #expect(Set(plan.nodes.compactMap(\.object)) == ["o", "c"])
        let statement = try #require(plan.statements.first)
        #expect(statement.kind == "SELECT" && statement.text.hasPrefix("/* select#1 */") && statement.estimatedCost == 1.9499499917030336)
        #expect(statement.properties.map(\.name) == ["Rewritten query", "JSON version"] && statement.properties.last?.value == "2.0")
        // EXPLAIN ANALYZE’s JSON on 9.x is nested the same way, with what happened.
        let actual = try MySQLExplain.plan(fromText: """
            {"query": "/* select#1 */ select 1 AS `1`", "query_plan": {"operation": "Rows fetched before execution", "access_type": "rows_fetched_before_execution",
             "actual_rows": 1.0, "actual_loops": 1, "estimated_rows": 1.0, "actual_last_row_ms": 0.000543, "actual_first_row_ms": 0.000501,
             "estimated_total_cost": 0.0}, "query_type": "select", "json_schema_version": "2.1"}
            """)
        #expect(actual.isActual && actual.root?.actualRows == 1 && actual.statements.first?.executionTime == 0.000543)
    }

    @Test("The traditional EXPLAIN reads as a block over a join of its tables, with warnings from type and Extra: catches a plain EXPLAIN that won’t open as a plan")
    func traditionalTable() throws {
        let columns = MySQLPlanFixtures.joinTableColumns.map { RelationalColumn(name: $0, type: RelationalTestTypes.nvarchar) }
        #expect(MySQLExplain.isPlanColumns(columns))
        let result = RelationalResult(columns: columns, rows: MySQLPlanFixtures.joinTableRows)
        let plan = try MySQLExplain.plan(fromResults: [result], isActual: false)
        #expect(plan.nodes.map(\.operation) == ["Select #1", "Nested loop join", "Table scan", "Single-row index lookup"])
        #expect(plan.nodes[2].warnings.map(\.kind) == ["FullTableScan", "Filesort"])
        // Saved and opened again, it reads the same.
        let reopened = try MySQLExplain.plan(fromFile: MySQLExplain.fileData(of: plan))
        #expect(reopened.nodes.map(\.operation) == plan.nodes.map(\.operation))
    }

    // MARK: Finding plans and files

    @Test("Plans are found by their text and their result’s columns: catches rows taken for a plan")
    func detection() {
        #expect(MySQLExplain.isPlanText(MySQLPlanFixtures.joinJSON) && MySQLExplain.isPlanText(MySQLPlanFixtures.joinTree))
        #expect(MySQLExplain.isPlanText(MySQLPlanFixtures.joinJSONV2) && !MySQLExplain.isPlanText("{\"a\": 1}") && !MySQLExplain.isPlanText("hello"))
        #expect(MySQLExplain.isPlanColumns([RelationalColumn(name: "EXPLAIN", type: RelationalTestTypes.nvarchar)]))
        #expect(!MySQLExplain.isPlanColumns([RelationalColumn(name: "name", type: RelationalTestTypes.nvarchar)]))
        // A version-2 plan of a long statement starts with that statement, rewritten.
        let long = MySQLPlanFixtures.joinJSONV2.replacingOccurrences(of: "\"query\": \"", with: "\"query\": \"" + String(repeating: "x", count: 20_000))
        #expect(MySQLExplain.isPlanText(long))
        #expect(throws: MySQLPlanError.self) { try MySQLExplain.plan(fromText: "{\"a\": 1}") }
        #expect(throws: MySQLPlanError.self) { try MySQLExplain.plan(fromText: "{ broken") }
    }

    @Test("Plans save as JSON files that open again, a tree under EXPLAIN, with or without a byte order mark: catches a saved actual plan that won’t open")
    func files() throws {
        let tree = try MySQLExplain.plan(fromText: MySQLPlanFixtures.joinAnalyze)
        let data = MySQLExplain.fileData(of: tree)
        #expect(String(decoding: data, as: UTF8.self).hasPrefix("{"))
        let reopened = try MySQLExplain.plan(fromFile: data)
        #expect(reopened.isActual && reopened.nodes.count == tree.nodes.count)
        let json = try MySQLExplain.plan(fromText: MySQLPlanFixtures.joinJSON)
        let withMark = Data([0xEF, 0xBB, 0xBF]) + MySQLExplain.fileData(of: json)
        #expect(try MySQLExplain.plan(fromFile: withMark).nodes.count == json.nodes.count)
        #expect(MySQLExplain.readableSource(of: json).contains("\n  \"query_block\""))
        #expect(MySQLExplain.fileExtension == "json")
    }

    @Test("SHOW WARNINGS’ note 1003 becomes the rewritten query and its warnings the statement’s: catches the optimizer’s warnings dropped")
    func showWarnings() throws {
        let plan = Scripted.result(["EXPLAIN"], [[MySQLPlanFixtures.joinJSON]])
        let warnings = Scripted.result(["Level", "Code", "Message"], [MySQLPlanFixtures.rewrittenNote,
                                                                      ["Warning", "1739", "Cannot use ref access on index 'idx_code' due to type or collation conversion on field 'code'"]])
        let read = try MySQLDialect(server: MySQLQueryServers.mysql80).plan(from: [plan, warnings], analyze: false)
        let statement = try #require(read.statements.first)
        #expect(statement.properties.contains { $0.name == "Rewritten query" && $0.value.hasPrefix("/* select#1 */") })
        #expect(statement.warnings.map(\.kind) == ["Warning 1739"])
        #expect(throws: MySQLPlanError.self) { try MySQLDialect(server: nil).plan(from: [warnings], analyze: false) }
    }

    // MARK: Asking for plans

    @Test("An estimated plan on MySQL 8.0 is EXPLAIN FORMAT=JSON then SHOW WARNINGS, and nothing else: catches EXPLAIN ANALYZE run for an estimate")
    func estimatedOn80() async throws {
        let connection = MySQLQueryTestConnection { sql in
            if sql.hasPrefix("EXPLAIN") { return MySQLQueryTestSupport.explainEvents(MySQLPlanFixtures.joinJSON) }
            if sql == "SHOW WARNINGS" { return MySQLQueryTestSupport.warningsEvents([MySQLPlanFixtures.rewrittenNote]) }
            return MySQLQueryTestSupport.ok
        }
        let explanation = try await MySQLExplain.explain(Self.join + ";", analyze: false, dialect: MySQLDialect(server: MySQLQueryServers.mysql80), on: connection)
        #expect(connection.sent == ["EXPLAIN FORMAT=JSON " + Self.join, "SHOW WARNINGS"])
        #expect(!explanation.wasRolledBack && !explanation.plan.isActual && explanation.plan.nodes.count == 5)
        #expect(explanation.plan.statements.first?.properties.contains { $0.name == "Rewritten query" } == true)
    }

    @Test("An estimated plan on MySQL 8.4 asks for version-2 JSON for the session and puts the session’s version back: catches a session left on version 2")
    func estimatedOn84() async throws {
        let connection = MySQLQueryTestConnection { sql in
            sql.hasPrefix("EXPLAIN") ? MySQLQueryTestSupport.explainEvents(MySQLPlanFixtures.joinJSONV2) : MySQLQueryTestSupport.ok
        }
        let explanation = try await MySQLExplain.explain(Self.join, analyze: false, dialect: MySQLDialect(server: MySQLQueryServers.mysql84), on: connection)
        #expect(connection.sent == [
            "SET @puggledb_explain_format = @@SESSION.explain_json_format_version, @@SESSION.explain_json_format_version = 2",
            "EXPLAIN FORMAT=JSON " + Self.join, "SHOW WARNINGS",
            "SET @@SESSION.explain_json_format_version = @puggledb_explain_format, @puggledb_explain_format = NULL",
        ])
        #expect(explanation.plan.nodes.first?.operation == "Sort")
        #expect(MySQLDialect(server: MySQLQueryServers.mysql84).explainScript(for: Self.join, analyze: false) == connection.sent)
    }

    @Test("An actual plan runs inside a transaction that’s rolled back, or after a savepoint when one is open: catches EXPLAIN ANALYZE of an UPDATE that changes rows")
    func actualIsRolledBack() async throws {
        let update = "UPDATE orders o JOIN customers c ON c.id = o.customer_id SET o.total = 0"
        let idle = MySQLQueryTestConnection { sql in
            sql.hasPrefix("EXPLAIN") ? MySQLQueryTestSupport.explainEvents(MySQLPlanFixtures.joinAnalyze) : MySQLQueryTestSupport.ok
        }
        let first = try await MySQLExplain.explain(update, analyze: true, dialect: MySQLDialect(server: MySQLQueryServers.mysql80), on: idle)
        #expect(idle.sent == ["START TRANSACTION", "EXPLAIN ANALYZE " + update, "SHOW WARNINGS", "ROLLBACK"])
        #expect(first.wasRolledBack && first.plan.isActual)
        let open = MySQLQueryTestConnection(status: .inTransaction) { sql in
            sql.hasPrefix("EXPLAIN") ? MySQLQueryTestSupport.explainEvents(MySQLPlanFixtures.joinAnalyze) : MySQLQueryTestSupport.ok
        }
        _ = try await MySQLExplain.explain("EXPLAIN ANALYZE " + update, analyze: false, on: open)
        #expect(open.sent == ["SAVEPOINT puggledb_explain", "EXPLAIN ANALYZE " + update, "SHOW WARNINGS", "ROLLBACK TO SAVEPOINT puggledb_explain",
                              "RELEASE SAVEPOINT puggledb_explain"])
    }

    @Test("What can’t be explained safely is refused before anything is sent: a CALL, an actual plan on 8.0.16 or in a failed transaction: catches a statement run to make a plan")
    func refusals() async throws {
        let connection = MySQLQueryTestConnection { _ in MySQLQueryTestSupport.ok }
        await #expect(throws: MySQLPlanError.self) { try await MySQLExplain.explain("CALL refresh()", analyze: false, on: connection) }
        await #expect(throws: MySQLPlanError.self) {
            try await MySQLExplain.explain(Self.join, analyze: true, dialect: MySQLDialect(server: MySQLQueryServers.old), on: connection)
        }
        let failed = MySQLQueryTestConnection(status: .failed) { _ in MySQLQueryTestSupport.ok }
        await #expect(throws: MySQLPlanError.self) { try await MySQLExplain.explain(Self.join, analyze: true, on: failed) }
        await #expect(throws: MySQLPlanError.self) { try await MySQLExplain.explain("  ;", analyze: false, on: connection) }
        #expect(connection.sent.isEmpty && failed.sent.isEmpty)
    }

    @Test("A statement that fails still puts the connection back, and EXPLAIN ANALYZE’s refusal is worded: catches a transaction left open after a failed plan")
    func failures() async throws {
        let connection = MySQLQueryTestConnection { sql in
            sql.hasPrefix("EXPLAIN")
                ? [.message(MySQLQueryTestSupport.error("This version of MySQL doesn't yet support 'EXPLAIN ANALYZE on this query'", number: 1235))]
                : MySQLQueryTestSupport.ok
        }
        do {
            _ = try await MySQLExplain.explain("INSERT INTO orders (total) VALUES (1)", analyze: true, on: connection)
            Issue.record("The plan of an INSERT was made.")
        } catch let error as MySQLPlanError {
            #expect(error.message.contains("can’t make an actual plan of this INSERT"))
        }
        #expect(connection.sent == ["START TRANSACTION", "EXPLAIN ANALYZE INSERT INTO orders (total) VALUES (1)", "ROLLBACK"])
        let syntax = MySQLQueryTestConnection { sql in
            sql.hasPrefix("EXPLAIN") ? [.message(MySQLQueryTestSupport.error("You have an error in your SQL syntax", number: 1064, sqlState: "42000"))]
                : MySQLQueryTestSupport.ok
        }
        await #expect(throws: RelationalStatementError.self) { try await MySQLExplain.explain("SELECT FROM", analyze: false, on: syntax) }
    }

    @Test("An UPDATE of one table that 8.0’s iterator executor can’t run says so: catches a plan of “<not executable by iterator executor>”")
    func notExecutable() {
        #expect(throws: MySQLPlanError.self) { try MySQLExplain.plan(fromText: "<not executable by iterator executor>\n") }
    }

    // MARK: Comparing

    @Test("Two plans of the same shape match region by region, the same table read two ways counting as the same work: catches a seek and a scan of one table left unmatched")
    func comparison() throws {
        let estimated = try MySQLExplain.plan(fromText: MySQLPlanFixtures.joinTree)
        let actual = try MySQLExplain.plan(fromText: MySQLPlanFixtures.joinAnalyze)
        let comparison = try MySQLPlanComparison.compare(#require(estimated.statements.first), #require(actual.statements.first))
        #expect(comparison.matches.count == 1 && comparison.matches[0].left.count == comparison.matches[0].right.count)
        let json = try MySQLExplain.plan(fromText: MySQLPlanFixtures.joinJSON)
        let across = try MySQLPlanComparison.compare(#require(json.statements.first), #require(estimated.statements.first))
        #expect(!across.matches.isEmpty)
        let differences = MySQLPlanComparison.differences(between: estimated.nodes[4], and: actual.nodes[4])
        #expect(differences.contains("Actual rows") && !differences.contains("Step"))
    }

    @Test("Each kind of step has a sentence that says what it does: catches a step the inspector can’t explain")
    func descriptions() throws {
        for fixture in [MySQLPlanFixtures.joinJSON, MySQLPlanFixtures.joinTree, MySQLPlanFixtures.analyzeShapes, MySQLPlanFixtures.unionJSON] {
            for node in try MySQLExplain.plan(fromText: fixture).nodes {
                #expect(MySQLExplain.description(ofSymbol: node.symbol) != nil, "\(node.operation) (\(node.symbol))")
            }
        }
    }
}
