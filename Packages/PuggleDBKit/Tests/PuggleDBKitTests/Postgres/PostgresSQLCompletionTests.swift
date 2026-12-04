import Foundation
import Testing
@testable import PuggleDBKit

/// What the PostgreSQL editor offers at the cursor.
@Suite("PostgreSQL completions")
struct PostgresSQLCompletionTests {
    private static func ref(_ schema: String, _ name: String) -> PGRelationRef { PGRelationRef(database: "shop", schema: schema, name: name) }

    private static func column(_ name: String, _ position: Int, _ type: PGType = PGTestTypes.text) -> PGColumnInfo {
        PGColumnInfo(name: name, position: position, type: type)
    }

    static let catalog = PostgresSQL.CompletionCatalog(
        schemas: ["public", "sales"],
        searchPath: ["$user", "public"],
        relations: [
            PGRelation(ref: ref("public", "orders"), kind: .table), PGRelation(ref: ref("public", "customers"), kind: .table),
            PGRelation(ref: ref("public", "Order Lines"), kind: .view), PGRelation(ref: ref("public", "order_seq"), kind: .sequence),
            PGRelation(ref: ref("sales", "orders"), kind: .table), PGRelation(ref: ref("sales", "targets"), kind: .materializedView),
            PGRelation(ref: ref("public", "audit"), kind: .table),
        ],
        columns: [
            ref("public", "orders"): [column("id", 1, PGTestTypes.integer), column("customer_id", 2, PGTestTypes.integer), column("status", 3),
                                      column("Total", 4, PGTestTypes.numeric)],
            ref("public", "customers"): [column("id", 1, PGTestTypes.integer), column("name", 2), column("email", 3)],
            ref("sales", "targets"): [column("region", 1), column("goal", 2, PGTestTypes.numeric)],
        ],
        functions: [PGFunction(schema: "public", name: "order_total", oid: 1, kind: .function, arguments: "order_id integer", result: "numeric",
                               language: "sql"),
                    PGFunction(schema: "sales", name: "forecast", oid: 2, kind: .function, arguments: "", result: "numeric", language: "sql"),
                    PGFunction(schema: "public", name: "archive", oid: 3, kind: .procedure, arguments: "", result: "", language: "plpgsql")]
    )

    /// Completions with the cursor at `|`.
    private static func complete(_ marked: String, catalog: PostgresSQL.CompletionCatalog = catalog) -> (texts: [String], range: NSRange, missing: [PGRelationRef], items: [ShellCompletion]) {
        let cursor = (marked as NSString).range(of: "|").location
        let script = marked.replacingOccurrences(of: "|", with: "")
        let result = PostgresSQL.completions(in: script, cursor: cursor, catalog: catalog)
        return (result.completions.items.map(\.text), result.completions.range, result.missingColumns, result.completions.items)
    }

    @Test("A statement's start offers the statements; a lower case word gets lower case keywords")
    func statementStart() {
        let start = Self.complete("|")
        #expect(start.texts.prefix(4) == ["SELECT", "INSERT INTO", "UPDATE", "DELETE FROM"])
        #expect(Self.complete("sel|").texts == ["select"])
        #expect(Self.complete("SEL|").texts == ["SELECT"])
        #expect(Self.complete("SELECT 1; up|").texts == ["update"])
        #expect(Self.complete("CREATE |").texts.contains("MATERIALIZED VIEW"))
        #expect(Self.complete("drop ta|").texts == ["table"])
        #expect(Self.complete("EXPLAIN |").texts.prefix(3) == ["ANALYZE", "VERBOSE", "SELECT"])
        #expect(Self.complete("EXPLAIN (ANALYZE, BU|").texts == ["BUFFERS"])
        #expect(Self.complete("explain (format |").texts.isEmpty)
        #expect(Self.complete("COPY orders TO STDOUT WITH (FORMAT csv, hea|").texts == ["header"])
        #expect(Self.complete("VACUUM (|").texts.first == "FULL")
    }

    @Test("After SELECT: the columns of the statement's tables, functions and keywords")
    func selectList() {
        let result = Self.complete("SELECT | FROM orders")
        #expect(Array(result.texts.prefix(4)) == ["id", "customer_id", "status", #""Total""#])
        #expect(result.texts.contains("count") && result.texts.contains("order_total") && result.texts.contains("DISTINCT") && result.texts.contains("*"))
        #expect(!result.texts.contains("archive"))
        #expect(result.items.first { $0.text == "order_total" }?.detail == "order_total(order_id integer) → numeric")
        #expect(result.items.first { $0.text == "count" }?.kind == .method)
        #expect(result.items.first?.detail == "integer")
        let partial = Self.complete("SELECT st| FROM orders").texts
        #expect(partial.first == "status" && partial.contains("starts_with") && partial.allSatisfy { $0.hasPrefix("st") })
        #expect(Self.complete("SELECT id |FROM orders").texts.first == "FROM")
        // Columns two tables share are written after their aliases.
        let joined = Self.complete("SELECT | FROM orders o JOIN customers c ON c.id = o.customer_id").texts
        #expect(joined.prefix(7) == ["o.id", "customer_id", "status", #""Total""#, "c.id", "name", "email"])
    }

    @Test("After FROM, JOIN, INTO, UPDATE and TABLE: the search path's tables and views bare, schemas, and the others after their schema")
    func relations() {
        let result = Self.complete("SELECT * FROM |")
        #expect(result.texts == ["orders", "customers", #""Order Lines""#, "audit", "public", "sales", "sales.orders", "sales.targets", "ONLY", "LATERAL"])
        #expect(result.items.first { $0.text == #""Order Lines""# }?.detail == "View")
        #expect(result.items.first { $0.text == "sales" }?.kind == .database)
        #expect(Self.complete("SELECT * FROM orders o JOIN cu|").texts == ["customers"])
        #expect(Self.complete("INSERT INTO a|").texts == ["audit"])
        #expect(Self.complete("UPDATE |").texts.prefix(2) == ["orders", "customers"])
        #expect(Self.complete("TRUNCATE TABLE au|").texts == ["audit"])
        #expect(Self.complete("SELECT * FROM orders, |").texts.first == "orders")
        #expect(Self.complete("SELECT * FROM orders |").texts.prefix(3) == ["AS", "WHERE", "JOIN"])
        #expect(Self.complete("SELECT * FROM orders o JOIN customers c |").texts.prefix(3) == ["AS", "ON", "USING"])
    }

    @Test("After schema. its tables and functions; after alias. or table. that table's columns")
    func members() {
        #expect(Self.complete("SELECT * FROM sales.|").texts == ["orders", "targets", "forecast"])
        #expect(Self.complete("SELECT o.| FROM orders o").texts == ["id", "customer_id", "status", #""Total""#])
        #expect(Self.complete("SELECT orders.st| FROM orders").texts == ["status"])
        #expect(Self.complete("SELECT t.| FROM sales.targets AS t").texts == ["region", "goal"])
        #expect(Self.complete("SELECT sales.targets.| FROM x").texts == ["region", "goal"])
        #expect(Self.complete("SELECT x.| FROM orders o").texts.isEmpty)
        // A table not in FROM yet, found on the search path.
        #expect(Self.complete("SELECT customers.|").texts == ["id", "name", "email"])
    }

    @Test("An INSERT's column list, UPDATE's SET, WHERE and ON offer columns")
    func clauses() {
        #expect(Self.complete("INSERT INTO orders (|").texts == ["id", "customer_id", "status", #""Total""#])
        #expect(Self.complete("INSERT INTO orders (id, st|").texts == ["status"])
        #expect(Self.complete("UPDATE orders SET |").texts == ["id", "customer_id", "status", #""Total""#])
        #expect(Self.complete("UPDATE orders SET status = 'x', cu|").texts == ["customer_id"])
        #expect(Self.complete("UPDATE orders SET status = |").texts.contains("now"))
        #expect(Self.complete("UPDATE orders SET status = 'x' |").texts == ["WHERE", "FROM", "RETURNING"])
        #expect(Self.complete("SELECT * FROM orders WHERE |").texts.prefix(4) == ["id", "customer_id", "status", #""Total""#])
        #expect(Self.complete("SELECT * FROM orders WHERE status |").texts.prefix(2) == ["AND", "OR"])
        #expect(Self.complete("SELECT * FROM orders WHERE status IS |").texts.first == "NULL")
        #expect(Self.complete("select * from orders where status = 'a' a|").texts.first == "and")
        #expect(Self.complete("SELECT * FROM orders o JOIN customers c ON c.|").texts == ["id", "name", "email"])
        #expect(Self.complete("SELECT * FROM orders ORDER BY |").texts.first == "id")
        #expect(Self.complete("SELECT * FROM orders ORDER BY id |").texts.prefix(2) == ["ASC", "DESC"])
        #expect(Self.complete("SELECT * FROM orders GROUP BY status |").texts.first == "HAVING")
        #expect(Self.complete("DELETE FROM orders WHERE id = 1 RETURNING |").texts.first == "id")
        #expect(Self.complete("SELECT * FROM orders WHERE a IS DISTINCT FROM |").texts.first == "id")
        #expect(Self.complete("SELECT count(|) FROM orders").texts.first == "id")
        #expect(Self.complete("SELECT * FROM orders WHERE id IN (|").texts.contains("SELECT"))
    }

    @Test("Types after :: and in CAST, and for a new table's columns")
    func types() {
        let result = Self.complete("SELECT x::|")
        #expect(result.texts.contains("integer") && result.texts.contains("timestamp with time zone"))
        #expect(result.items.first?.kind == .keyword)
        #expect(Self.complete("SELECT x::int|").texts.prefix(4) == ["int2", "int4", "int8", "int4range"])
        #expect(Self.complete("SELECT CAST(x AS ti|").texts.prefix(3) == ["time", "time with time zone", "time without time zone"])
        #expect(Self.complete("SELECT x::TIMESTAMPTZ|").texts.isEmpty)
        #expect(Self.complete("SELECT x::TIMES|").texts.first == "TIMESTAMP")
        #expect(Self.complete("CREATE TABLE t (id |").texts.contains("bigint"))
        #expect(Self.complete("CREATE TABLE t (|").texts.isEmpty)
    }

    @Test("Columns not loaded yet are asked for: the relations the statement uses, once each")
    func missingColumns() {
        let result = Self.complete("SELECT | FROM orders o JOIN audit a ON a.id = o.id JOIN sales.orders s ON true JOIN audit ON true")
        #expect(result.missing == [Self.ref("public", "audit"), Self.ref("sales", "orders")])
        #expect(Self.complete("SELECT * FROM unknown_table WHERE |").missing.isEmpty)
        #expect(Self.complete("SELECT 1; SELECT * FROM audit WHERE |").missing == [Self.ref("public", "audit")])
        #expect(Self.complete("SELECT * FROM audit; SELECT |").missing.isEmpty)
    }

    @Test("A name typed in quotes gets names without quotes of their own")
    func quotedNames() {
        let result = Self.complete(#"SELECT * FROM "Ord|"#)
        #expect(result.texts == ["Order Lines", "orders"])
        #expect(result.range == NSRange(location: 15, length: 3))
        #expect(Self.complete(#"SELECT "T|" FROM orders"#).texts == ["Total"])
    }

    @Test("A WITH query's columns, from its column list or its SELECT")
    func commonTableExpressions() {
        #expect(Self.complete("WITH recent AS (SELECT id, status AS state, count(*) n, o.customer_id FROM orders o) SELECT r.| FROM recent r").texts
                    == ["id", "state", "n", "customer_id"])
        #expect(Self.complete("WITH x(a, b) AS (SELECT 1, 2) SELECT x.| FROM x").texts == ["a", "b"])
        #expect(Self.complete("WITH all_orders AS (SELECT * FROM orders) SELECT | FROM all_orders").texts.prefix(4) == ["id", "customer_id", "status", #""Total""#])
        // Inside the WITH query, its own tables count.
        #expect(Self.complete("WITH x AS (SELECT | FROM customers) SELECT * FROM x").texts.prefix(3) == ["id", "name", "email"])
        #expect(Self.complete("WITH recent AS (SELECT 1) SELECT * FROM rec|").texts == ["recent"])
        #expect(Self.complete("WITH recent AS (|").texts.prefix(2) == ["SELECT", "VALUES"])
    }

    @Test("Nothing inside strings, comments, numbers and parameters; the range covers the partial word")
    func nothingInside() {
        #expect(Self.complete("SELECT 'or|' FROM orders").texts.isEmpty)
        #expect(Self.complete("SELECT 1 -- or|").texts.isEmpty)
        #expect(Self.complete("SELECT 1 /* or| */").texts.isEmpty)
        #expect(Self.complete("SELECT 12|").texts.isEmpty)
        #expect(Self.complete("SELECT :na|").texts.isEmpty)
        let middle = Self.complete("SELECT st|atus FROM orders")
        #expect(middle.range == NSRange(location: 7, length: 2))
        #expect(middle.texts.first == "status")
    }

    @Test("Tables, schemas, aliases and WITH queries whose names differ only in how an accent is written are each their own, as PostgreSQL keeps them: catches one of two tables left out of the list, or the other’s columns offered for it")
    func equivalentNames() {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        let schema = "\u{E9}t\u{E9}", otherSchema = "e\u{301}te\u{301}"
        let catalog = PostgresSQL.CompletionCatalog(
            schemas: ["public", schema, otherSchema], searchPath: ["public"],
            relations: [PGRelation(ref: Self.ref("public", composed), kind: .table), PGRelation(ref: Self.ref("public", decomposed), kind: .table),
                        PGRelation(ref: Self.ref(schema, "menus"), kind: .table), PGRelation(ref: Self.ref(otherSchema, "drinks"), kind: .table)],
            columns: [Self.ref("public", composed): [Self.column("tables", 1)], Self.ref("public", decomposed): [Self.column("chairs", 1)]])
        func quoted(_ name: String) -> String { "\"" + name + "\"" }
        let listed = Self.complete("SELECT * FROM |", catalog: catalog).texts
        #expect([composed, decomposed].allSatisfy { name in listed.filter { ScalarName.same($0, quoted(name)) }.count == 1 }, "\(listed)")
        #expect(Self.complete("SELECT | FROM \(quoted(composed))", catalog: catalog).texts.first == "tables")
        #expect(Self.complete("SELECT | FROM \(quoted(decomposed))", catalog: catalog).texts.first == "chairs")
        #expect(Self.complete("SELECT \(quoted(decomposed)).| FROM \(quoted(composed)), \(quoted(decomposed))", catalog: catalog).texts == ["chairs"])
        #expect(Self.complete("SELECT * FROM \(quoted(otherSchema)).|", catalog: catalog).texts == ["drinks"])
        let with = "WITH \(quoted(composed)) AS (SELECT 1 AS one), \(quoted(decomposed)) AS (SELECT 2 AS two) SELECT | FROM \(quoted(composed))"
        #expect(Self.complete(with, catalog: catalog).texts.first == "one")
    }
}
