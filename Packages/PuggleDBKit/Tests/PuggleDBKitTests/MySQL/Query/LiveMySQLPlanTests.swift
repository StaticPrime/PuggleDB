import Foundation
import Testing
@testable import PuggleDBKit

/// Plans from every live server the run started, each test in a scratch database of its own: every form EXPLAIN gives
/// read without losing a step or a table, actual plans that change nothing, and the session put back as it was.
@Suite("Live: MySQL plans", .enabled(if: MySQLLive.isAvailable), .inTurns, .timeLimit(.minutes(5)))
struct LiveMySQLPlanTests {
    static let schema = [
        "CREATE TABLE customers (id INT NOT NULL PRIMARY KEY, name VARCHAR(40) NOT NULL, KEY idx_name (name))",
        "CREATE TABLE orders (id INT NOT NULL AUTO_INCREMENT PRIMARY KEY, customer_id INT NOT NULL, total DECIMAL(10,2) NOT NULL, note VARCHAR(20) NULL, "
            + "KEY idx_customer (customer_id))",
        "INSERT INTO customers VALUES (1, 'Ada'), (2, 'Bea'), (3, 'Cy')",
        "INSERT INTO orders (customer_id, total, note) VALUES (1, 10, 'a'), (1, 20, 'b'), (2, 30, NULL), (3, 40, 'c'), (3, 50, 'd'), (2, 60, 'e')",
        "ANALYZE TABLE customers, orders",
    ]

    static let join = "SELECT o.id, c.name FROM orders o JOIN customers c ON c.id = o.customer_id WHERE o.total > 15 ORDER BY o.note"

    /// Queries of many shapes: a join, a GROUP BY into a temporary table, a derived table, a UNION, a subquery, a CTE, a
    /// window function and a statement without tables.
    static let shapes = [
        join,
        "SELECT customer_id, COUNT(*) FROM orders GROUP BY customer_id ORDER BY COUNT(*) DESC",
        "SELECT d.customer_id FROM (SELECT customer_id, SUM(total) AS s FROM orders GROUP BY customer_id) d WHERE d.s > (SELECT AVG(total) FROM orders)",
        "SELECT name FROM customers UNION SELECT note FROM orders",
        "SELECT name FROM customers WHERE id IN (SELECT customer_id FROM orders WHERE total > 25)",
        "WITH big AS (SELECT * FROM orders WHERE total > 20) SELECT c.name, big.total FROM big JOIN customers c ON c.id = big.customer_id",
        "SELECT id, total, SUM(total) OVER (PARTITION BY customer_id ORDER BY id) FROM orders",
        "SELECT 1",
    ]

    /// The servers to run on: every one the run started.
    static var servers: [MySQLLive.Server] { MySQLLive.servers }

    /// Runs the schema in a scratch database, then `body` with a connection of its own and the dialect.
    static func withPlans(_ suite: String, on server: MySQLLive.Server,
                          _ body: @Sendable (any MySQLSession, String, any RelationalConnection, MySQLDialect) async throws -> Void) async throws {
        try await MySQLLive.withScratchDatabase(suite, on: server) { session, database in
            for statement in schema { _ = try await session.execute(statement, in: database) }
            let connection = try await session.openConnection(to: database)
            do {
                try await body(session, database, connection, MySQLDialect(server: session.server))
            } catch {
                await connection.close()
                throw error
            }
            await connection.close()
        }
    }

    /// The table names a version-1 JSON plan names (`"table_name": "…"`), and the number of steps a version-2 one has.
    static func count(_ key: String, in source: String) -> Int {
        source.components(separatedBy: "\"\(key)\"").count - 1
    }

    static func tableNames(in source: String) -> Set<String> {
        var names: Set<String> = []
        var rest = Substring(source)
        while let range = rest.range(of: "\"table_name\": \"") {
            rest = rest[range.upperBound...]
            names.insert(String(rest.prefix { $0 != "\"" }))
        }
        return names
    }

    @Test("Estimated plans of every shape read without losing a table (8.0’s version-1 JSON) or a step (version-2 JSON, as 8.4 writes it and as 9.x nests it): catches a server’s plan read with parts missing")
    func estimated() async throws {
        for server in Self.servers {
            try await Self.withPlans("plan_estimated", on: server) { _, _, connection, dialect in
                // 8.3 and 8.4 start sessions on version 1 of the JSON, 9.x on version 2.
                let version = dialect.server?.supportsJSONExplainV2 == true
                    ? try await connection.query("SELECT @@SESSION.explain_json_format_version").rows.first?.first ?? nil : nil
                for sql in Self.shapes {
                    let explanation = try await MySQLExplain.explain(sql, analyze: false, dialect: dialect, on: connection)
                    let plan = explanation.plan
                    #expect(plan.sourceFormat == .json && !plan.isActual && !explanation.wasRolledBack, "\(server): \(sql)")
                    #expect(plan.statements.first?.properties.contains { $0.name == "Rewritten query" } == true, "\(server): \(sql)")
                    let objects = Set(plan.nodes.compactMap(\.object))
                    if dialect.server?.supportsJSONExplainV2 == true {
                        #expect(plan.nodes.count == Self.count("operation", in: plan.source), "\(server): \(sql)\n\(plan.source)")
                    } else {
                        #expect(Self.tableNames(in: plan.source).isSubset(of: objects), "\(server): \(sql)\n\(plan.source)")
                    }
                    #expect(plan.nodes.allSatisfy { !$0.operation.isEmpty && !$0.symbol.isEmpty }, "\(server): \(sql)")
                    #expect(plan.nodes.allSatisfy { MySQLExplain.description(ofSymbol: $0.symbol) != nil }, "\(server): \(sql)\n\(plan.nodes.map(\.symbol))")
                }
                // The session’s JSON version is put back as it was after a version-2 plan.
                if dialect.server?.supportsJSONExplainV2 == true {
                    #expect(try await connection.query("SELECT @@SESSION.explain_json_format_version, @puggledb_explain_format").rows.first == [version, nil])
                }
            }
        }
    }

    @Test("Actual plans read every step of EXPLAIN ANALYZE’s tree with rows and loops, and change nothing: catches EXPLAIN ANALYZE of an UPDATE that sticks")
    func actual() async throws {
        for server in Self.servers {
            try await Self.withPlans("plan_actual", on: server) { session, database, connection, dialect in
                for sql in Self.shapes {
                    let explanation = try await MySQLExplain.explain(sql, analyze: true, dialect: dialect, on: connection)
                    let plan = explanation.plan
                    #expect(plan.isActual && explanation.wasRolledBack, "\(server): \(sql)")
                    if plan.sourceFormat == .text {
                        let steps = plan.source.split(whereSeparator: \.isNewline).filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("->") }.count
                        #expect(plan.nodes.count == steps, "\(server): \(sql)\n\(plan.source)")
                    }
                    #expect(plan.root?.actualRows != nil, "\(server): \(sql)\n\(plan.source)")
                    #expect(await connection.transactionStatus == .idle)
                }
                let before = try await session.query("SELECT COUNT(*), SUM(total) FROM orders", in: database).rows.first
                let update = "UPDATE orders o JOIN customers c ON c.id = o.customer_id SET o.total = 0 WHERE c.name <> ''"
                let explanation = try await MySQLExplain.explain(update, analyze: true, dialect: dialect, on: connection)
                #expect(explanation.plan.nodes.contains { $0.symbol == "update" } || !explanation.plan.nodes.isEmpty)
                let delete = "DELETE o FROM orders o JOIN customers c ON c.id = o.customer_id"
                _ = try await MySQLExplain.explain(delete, analyze: true, dialect: dialect, on: connection)
                #expect(try await session.query("SELECT COUNT(*), SUM(total) FROM orders", in: database).rows.first == before, "\(server)")
            }
        }
    }

    @Test("An actual plan inside an open transaction rolls back to a savepoint, keeping the transaction’s own work: catches the person’s transaction committed or lost")
    func actualInsideTransaction() async throws {
        for server in Self.servers {
            try await Self.withPlans("plan_savepoint", on: server) { _, _, connection, dialect in
                _ = try await connection.execute("START TRANSACTION")
                _ = try await connection.execute("INSERT INTO orders (customer_id, total) VALUES (1, 99)")
                #expect(await connection.transactionStatus == .inTransaction)
                let explanation = try await MySQLExplain.explain("DELETE o FROM orders o JOIN customers c ON c.id = o.customer_id", analyze: true,
                                                                 dialect: dialect, on: connection)
                #expect(explanation.wasRolledBack)
                #expect(await connection.transactionStatus == .inTransaction)
                #expect(try await connection.query("SELECT COUNT(*) FROM orders").rows.first?.first == "7", "\(server)")
                _ = try await connection.execute("ROLLBACK")
                #expect(try await connection.query("SELECT COUNT(*) FROM orders").rows.first?.first == "6")
            }
        }
    }

    @Test("A statement EXPLAIN ANALYZE doesn’t take is refused in a sentence and leaves no transaction open; one-table writes either explain or say why: catches a connection left inside START TRANSACTION")
    func refusedStatements() async throws {
        for server in Self.servers {
            try await Self.withPlans("plan_refused", on: server) { session, database, connection, dialect in
                // MySQL 8.0 can’t run an INSERT under EXPLAIN ANALYZE, and says so; 8.4 runs it, and it’s rolled back.
                do {
                    let explanation = try await MySQLExplain.explain("INSERT INTO orders (customer_id, total) VALUES (1, 1)", analyze: true, dialect: dialect,
                                                                     on: connection)
                    #expect(explanation.plan.nodes.first?.symbol == "insert" && explanation.wasRolledBack, "\(server)")
                } catch let error as MySQLPlanError {
                    #expect(error.message.contains("INSERT"), "\(server): \(error.message)")
                }
                #expect(await connection.transactionStatus == .idle)
                #expect(try await session.query("SELECT COUNT(*) FROM orders", in: database).rows.first?.first == "6", "\(server)")
                // An UPDATE of one table: a plan, or a sentence that says why there’s none.
                do {
                    let explanation = try await MySQLExplain.explain("UPDATE orders SET total = total + 1 WHERE id < 3", analyze: true, dialect: dialect, on: connection)
                    #expect(explanation.plan.isActual)
                } catch let error as MySQLPlanError {
                    #expect(!error.message.isEmpty)
                }
                #expect(try await session.query("SELECT SUM(total) FROM orders", in: database).rows.first?.first == "210.00", "\(server)")
                // The estimated plan of an INSERT works.
                let insert = try await MySQLExplain.explain("INSERT INTO orders (customer_id, total) VALUES (1, 1)", analyze: false, dialect: dialect, on: connection)
                #expect(!insert.plan.nodes.isEmpty)
                await #expect(throws: MySQLPlanError.self) { try await MySQLExplain.explain("SHOW TABLES", analyze: false, dialect: dialect, on: connection) }
            }
        }
    }

    @Test("What a console runs itself reads as plans too: EXPLAIN FORMAT=TREE, the traditional EXPLAIN, and EXPLAIN ANALYZE, each step kept: catches a console’s EXPLAIN that won’t open as a plan")
    func consoleForms() async throws {
        for server in Self.servers {
            try await Self.withPlans("plan_console", on: server) { session, database, connection, dialect in
                let tree = try await connection.execute("EXPLAIN FORMAT=TREE " + Self.join)
                #expect(tree.first.map(MySQLExplain.isPlanResult) == true)
                let treePlan = try dialect.plan(from: tree, analyze: false)
                let steps = treePlan.source.split(whereSeparator: \.isNewline).filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("->") }.count
                #expect(treePlan.nodes.count == steps && Set(treePlan.nodes.compactMap(\.object)).isSuperset(of: ["o", "c"]), "\(server)\n\(treePlan.source)")
                let traditional = try await connection.execute("EXPLAIN " + Self.join)
                #expect(traditional.first.map(MySQLExplain.isPlanResult) == true)
                let table = try MySQLExplain.plan(fromResults: traditional, isActual: false)
                #expect(Set(table.nodes.compactMap(\.object)).isSuperset(of: ["o", "c"]), "\(server)")
                // The dialect’s own script, run statement by statement, gives the plan the dialect reads.
                var results: [RelationalResult] = []
                for statement in dialect.explainScript(for: Self.join, analyze: false) {
                    results += try await connection.execute(statement)
                }
                let scripted = try dialect.plan(from: results, analyze: false)
                #expect(scripted.nodes.count > 2)
                // Saved and opened again, a real plan reads the same.
                let reopened = try MySQLExplain.plan(fromFile: MySQLExplain.fileData(of: scripted))
                #expect(reopened.nodes.map(\.operation) == scripted.nodes.map(\.operation))
                _ = session
                _ = database
            }
        }
    }
}
