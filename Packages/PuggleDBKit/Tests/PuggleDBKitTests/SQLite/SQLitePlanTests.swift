import Foundation
import Testing
@testable import PuggleDBKit

/// SQLite's plans on real database files: estimated and actual plans with SQLite's words and counts, each step's kind,
/// actual plans changing nothing, plans in a console's own EXPLAIN QUERY PLAN results, and plan files.
@Suite("SQLite plans")
struct SQLitePlanTests {
    private func withShop(_ body: (any SQLiteSession, any SQLiteConnection) async throws -> Void) async throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        let profile = try await SQLiteConnector().createDatabase(at: folder.file("plans.sqlite"))
        let session = try await SQLiteConnector().open(profile)
        let connection = try await session.openSQLiteConnection(to: "main")
        do {
            _ = try await connection.execute("""
                CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT, city TEXT);
                CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers(id), total REAL, placed TEXT);
                CREATE INDEX orders_customer ON orders(customer_id);
                CREATE TABLE tags (name TEXT PRIMARY KEY, uses INTEGER) WITHOUT ROWID;
                WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 200)
                INSERT INTO customers SELECT i, 'customer ' || i, CASE i % 3 WHEN 0 THEN 'Oslo' ELSE 'Lima' END FROM n;
                WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1000)
                INSERT INTO orders SELECT i, 1 + i % 200, i * 1.5, '2026-12-0' || (1 + i % 9) FROM n;
                INSERT INTO tags VALUES ('new', 3), ('sale', 5);
                """)
            try await body(session, connection)
        } catch {
            await connection.close()
            await session.disconnect()
            throw error
        }
        await connection.close()
        await session.disconnect()
    }

    private func nodes(_ plan: RelationalPlan) -> [RelationalPlanNode] { plan.nodes }

    @Test("An estimated plan keeps SQLite's words, classifies each step and names tables behind aliases, without running")
    func estimated() async throws {
        try await withShop { _, connection in
            let sql = "SELECT c.name, o.total FROM customers c CROSS JOIN orders o ON o.customer_id = c.id WHERE c.city = 'Oslo' ORDER BY o.total"
            let explanation = try await SQLiteExplain.explain(sql, analyze: false, on: connection)
            let plan = explanation.plan
            #expect(!plan.isActual)
            #expect(explanation.results.isEmpty)
            let statement = try #require(plan.statements.first)
            #expect(statement.kind == "SELECT")
            #expect(statement.root?.operation == "QUERY PLAN")
            let steps = nodes(plan).dropFirst()
            let scan = try #require(steps.first { $0.symbol == "tableScan" })
            #expect(scan.operation == "SCAN c")
            #expect(scan.object == "customers")
            #expect(scan.physicalOperation == "Table Scan")
            #expect(scan.properties.contains(RelationalPlanProperty(name: "Alias", value: "c")))
            #expect(scan.estimatedRows != nil)
            #expect(scan.actualRows == nil)
            let search = try #require(steps.first { $0.symbol == "indexSearch" })
            #expect(search.operation == "SEARCH o USING INDEX orders_customer (customer_id=?)")
            #expect(search.object == "orders")
            #expect(search.index == "orders_customer")
            #expect(search.summary.first == RelationalPlanProperty(name: "Condition", value: "(customer_id=?)"))
            let sort = try #require(steps.first { $0.symbol == "sort" })
            #expect(sort.operation == "USE TEMP B-TREE FOR ORDER BY")
            #expect(sort.warnings.first?.kind == "TempBTree")
            #expect(SQLiteExplain.description(ofSymbol: "coveringIndexSearch") != nil)
        }
    }

    @Test("An actual plan counts loops and rows, runs behind a savepoint and changes nothing, even inside a console's transaction")
    func actual() async throws {
        try await withShop { _, connection in
            let sql = "SELECT count(*) FROM customers c CROSS JOIN orders o ON o.customer_id = c.id WHERE c.city = 'Oslo'"
            let explanation = try await SQLiteExplain.explain(sql, analyze: true, on: connection)
            #expect(explanation.plan.isActual)
            #expect(explanation.wasRolledBack)
            #expect(explanation.results.first?.rows == [["330"]])
            let statement = try #require(explanation.plan.statements.first)
            #expect(statement.executionTime != nil)
            #expect(explanation.plan.nodes.contains { $0.actualTimeMs != nil })
            let scan = try #require(explanation.plan.nodes.first { $0.symbol == "tableScan" })
            #expect(scan.actualExecutions == 1)
            #expect(scan.actualRows == 200)
            let search = try #require(explanation.plan.nodes.first { $0.symbol == "indexSearch" || $0.symbol == "coveringIndexSearch" })
            #expect(search.actualExecutions == 66)
            #expect(search.actualRows.map { ($0 * 66).rounded() } == 330)

            // A change is measured and undone; the console's own transaction stays open with its own change.
            _ = try await connection.execute("BEGIN")
            _ = try await connection.execute("INSERT INTO tags VALUES ('kept', 1)")
            let deleting = try await SQLiteExplain.explain("DELETE FROM orders WHERE customer_id = 7", analyze: true, on: connection)
            #expect(deleting.wasRolledBack)
            #expect(deleting.results.first?.rowsAffected == 5)
            #expect(await connection.isAutocommit == false)
            #expect(try await connection.query("SELECT count(*) FROM orders").rows == [["1000"]])
            #expect(try await connection.query("SELECT count(*) FROM tags").rows == [["3"]])
            _ = try await connection.execute("ROLLBACK")

            await #expect(throws: RelationalStatementError.self) {
                _ = try await SQLiteExplain.explain("BEGIN; DELETE FROM orders", analyze: true, on: connection)
            }
            #expect(try await connection.query("SELECT count(*) FROM orders").rows == [["1000"]])
            #expect(await connection.isAutocommit)
        }
    }

    @Test("Several statements, an EXPLAIN typed before them, and a statement SQLite refuses")
    func statements() async throws {
        try await withShop { _, connection in
            let explanation = try await SQLiteExplain.explain("EXPLAIN QUERY PLAN SELECT * FROM tags WHERE name = 'new'; SELECT 1", analyze: false, on: connection)
            #expect(explanation.plan.statements.count == 2)
            let search = try #require(explanation.plan.statements[0].root?.children.first)
            #expect(search.symbol == "primaryKeySearch")
            #expect(search.operation == "SEARCH tags USING PRIMARY KEY (name=?)")
            #expect(explanation.plan.statements[1].root?.children.first?.symbol == "constantRow")
            do {
                _ = try await SQLiteExplain.explain("SELECT * FROM missing", analyze: false, on: connection)
                Issue.record("A missing table should fail")
            } catch let error as RelationalStatementError {
                #expect(error.serverMessage.message.contains("missing"))
            }
        }
    }

    @Test("Each kind of step SQLite names is classified")
    func kinds() {
        let cases: [(String, SQLitePlanStep.Kind)] = [
            ("SCAN t", .tableScan), ("SCAN t USING INDEX i", .indexScan), ("SCAN t USING COVERING INDEX i", .coveringIndexScan),
            ("SEARCH t USING INDEX i (a=? AND b>?)", .indexSearch), ("SEARCH t USING COVERING INDEX i (a=?)", .coveringIndexSearch),
            ("SEARCH t USING INTEGER PRIMARY KEY (rowid=?)", .rowidSearch), ("SEARCH t USING PRIMARY KEY (k=?)", .primaryKeySearch),
            ("SEARCH t USING AUTOMATIC COVERING INDEX (b=?)", .automaticIndex), ("SEARCH t USING AUTOMATIC PARTIAL COVERING INDEX (b=?)", .automaticIndex),
            ("SCAN f VIRTUAL TABLE INDEX 0:", .virtualTable), ("SCAN CONSTANT ROW", .constantRow), ("SCAN 3 CONSTANT ROWS", .constantRow),
            ("SCAN 2-ROW VALUES CLAUSE", .valuesScan), ("SCAN (subquery-1)", .subqueryScan), ("USE TEMP B-TREE FOR ORDER BY", .sort),
            ("USE TEMP B-TREE FOR LAST 2 TERMS OF ORDER BY", .sort), ("USE TEMP B-TREE FOR GROUP BY", .groupBy), ("USE TEMP B-TREE FOR DISTINCT", .distinct),
            ("USE TEMP B-TREE FOR count(DISTINCT)", .distinct), ("SCALAR SUBQUERY 1", .subquery), ("CORRELATED SCALAR SUBQUERY 2", .correlatedSubquery),
            ("LIST SUBQUERY 3", .subquery), ("CO-ROUTINE v", .coroutine), ("MATERIALIZE (subquery-1)", .materialize), ("COMPOUND QUERY", .compound),
            ("LEFT-MOST SUBQUERY", .compound), ("UNION ALL", .compound), ("UNION USING TEMP B-TREE", .compound), ("MERGE (UNION)", .compound),
            ("MULTI-INDEX OR", .multiIndexOr), ("INDEX 1", .multiIndexOr), ("BLOOM FILTER ON t (a=?)", .bloomFilter),
            ("USING INDEX i FOR IN-OPERATOR", .inOperator), ("SETUP", .recursive), ("RECURSIVE STEP", .recursive), ("RIGHT-JOIN t", .rightJoin),
            ("SOMETHING NEW", .step),
        ]
        for (detail, kind) in cases { #expect(SQLitePlanStep(detail).kind == kind, "\(detail)") }
        let left = SQLitePlanStep("SEARCH o EXISTS USING INDEX orders_customer (customer_id=?) LEFT-JOIN")
        #expect(left.kind == .indexSearch && left.object == "o" && left.index == "orders_customer" && left.isExists && left.isLeftJoin)
        #expect(left.condition == "(customer_id=?)")
    }

    @Test("A console's EXPLAIN QUERY PLAN results, plan files and SQLite's tree read back as the same plan; plans compare by shape")
    func files() async throws {
        try await withShop { session, connection in
            let dialect = try #require(session.dialect as? SQLiteDialect)
            let script = dialect.explainScript(for: "SELECT * FROM orders WHERE total > 10 ORDER BY placed", analyze: false)
            let results = try await connection.execute(script[0])
            let fromResults = try dialect.plan(from: results, analyze: false)
            #expect(fromResults.nodes.map(\.operation) == ["QUERY PLAN", "SCAN orders", "USE TEMP B-TREE FOR ORDER BY"])

            let actual = try await SQLiteExplain.explain("SELECT * FROM orders WHERE customer_id = 3", analyze: true, on: connection).plan
            let file = SQLiteExplain.fileData(of: actual)
            let reopened = try SQLiteExplain.plan(fromFile: file)
            #expect(reopened.isActual)
            #expect(reopened.nodes.map(\.operation) == actual.nodes.map(\.operation))
            #expect(reopened.nodes.map(\.actualRows) == actual.nodes.map(\.actualRows))
            #expect(reopened.nodes.map(\.object) == actual.nodes.map(\.object))
            #expect(SQLiteExplain.isPlanText(String(decoding: file, as: UTF8.self)))

            let tree = SQLiteExplain.readableSource(of: fromResults)
            #expect(tree == "QUERY PLAN\n|--SCAN orders\n`--USE TEMP B-TREE FOR ORDER BY\n")
            let fromTree = try SQLiteExplain.plan(fromText: tree)
            #expect(fromTree.nodes.map(\.operation) == fromResults.nodes.map(\.operation))
            #expect(throws: SQLitePlanError.self) { try SQLiteExplain.plan(fromText: "not a plan") }

            let other = try await SQLiteExplain.explain("SELECT * FROM orders WHERE customer_id = 4", analyze: false, on: connection).plan
            let comparison = SQLitePlanComparison.compare(try #require(actual.statements.first), try #require(other.statements.first))
            #expect(comparison.matches.count == 1)
        }
    }
}
