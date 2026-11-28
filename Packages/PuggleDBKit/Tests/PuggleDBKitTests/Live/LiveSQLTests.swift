import Foundation
import Testing
@testable import PuggleDBKit

/// SQL against a real standalone (`PUGGLEDB_LIVE_URI`): each statement's translation runs on MongoDB 8.0 and on the
/// in-memory server, and both must give the rows standard SQL gives for the same data, a missing field reading as
/// NULL. Each test works in its own database and drops it.
@Suite("Live: SQL", .enabled(if: Live.plainURI != nil), .timeLimit(.minutes(3)))
struct LiveSQLTests {
    private var uri: String { Live.plainURI ?? "" }

    struct Case: CustomTestStringConvertible, Sendable {
        var sql: String
        /// The rows, in shell syntax.
        var rows: String

        init(_ sql: String, _ rows: String) {
            self.sql = sql
            self.rows = rows
        }

        var testDescription: String { sql }
    }

    /// Fields named with a dot or a `$`, and arrays read by position.
    static let odd = [
        #"{ _id: 1, "a.b": 1, "$price": 5, items: [{ sku: "A", qty: 2 }, { sku: "B" }] }"#,
        #"{ _id: 2, "a.b": 2, "$price": 7, items: [{ sku: "C" }] }"#,
    ]

    static let collections: [String: [String]] = [
        "customers": SQLBehaviorTests.customers, "orders": SQLBehaviorTests.orders, "levels": SQLBehaviorTests.levels, "odd": odd,
    ]

    static let filterCases: [Case] = [
        Case("SELECT name, city FROM customers WHERE vip = FALSE ORDER BY name DESC LIMIT 2 OFFSET 1", #"[{ name: "Mia" }, { name: "Liam", city: "Austin" }]"#),
        Case("SELECT name FROM customers WHERE city <> 'Portland'", #"[{ name: "Liam" }]"#),
        Case("SELECT name FROM customers WHERE NOT (city = 'Portland' OR vip) ORDER BY name", #"[{ name: "Liam" }]"#),
        Case("SELECT name FROM customers WHERE city NOT IN ('Austin') ORDER BY name", #"[{ name: "Ava" }, { name: "Sofia" }]"#),
        Case("SELECT name FROM customers WHERE email NOT LIKE '%@example.com'", "[]"),
        Case("SELECT name FROM customers WHERE city IS NULL ORDER BY name", #"[{ name: "Mia" }, { name: "Noah" }]"#),
        Case("SELECT name FROM customers WHERE phone = email", "[]"),
        Case("SELECT name FROM customers WHERE phone <> city", #"[{ name: "Liam" }]"#),
        Case(#"SELECT name FROM customers WHERE email LIKE '%50\%%'"#, #"[{ name: "Mia" }]"#),
        Case("SELECT name FROM customers WHERE email LIKE '%50!%%' ESCAPE '!'", #"[{ name: "Mia" }]"#),
        Case(#"SELECT name FROM customers WHERE email LIKE 'mia\_%' OR name LIKE 'A_a'"#, #"[{ name: "Ava" }, { name: "Mia" }]"#),
        Case("SELECT name FROM customers WHERE name LIKE 'a%'", "[]"),
        Case("SELECT name FROM customers WHERE LOWER(name) LIKE 'a%'", #"[{ name: "Ava" }]"#),
        Case("SELECT _id FROM orders WHERE orderedAt BETWEEN date('2024-03-01') AND date('2024-03-31 23:59:59') ORDER BY _id", "[{ _id: 101 }, { _id: 103 }]"),
        Case("SELECT _id FROM orders WHERE total NOT BETWEEN 15 AND 80 ORDER BY _id", "[{ _id: 101 }, { _id: 105 }]"),
        Case("SELECT _id FROM orders WHERE price * qty > 100", "[{ _id: 101 }]"),
        Case("SELECT _id FROM orders WHERE price * qty < 100", "[{ _id: 102 }]"),
        Case("SELECT _id FROM orders WHERE total > price ORDER BY _id", "[{ _id: 101 }]"),
        Case("SELECT _id FROM orders WHERE orderedAt < NOW() AND customerId IN (2, 3)", "[{ _id: 103 }]"),
        Case(#"SELECT _id FROM orders WHERE { status: "paid", total: { $gt: 50 } } ORDER BY _id"#, "[{ _id: 101 }, { _id: 103 }]"),
        Case("SELECT _id FROM orders WHERE total = NumberDecimal('19.99') OR orderedAt = ISODate('2024-02-01T00:00:00Z') ORDER BY _id", "[{ _id: 102 }, { _id: 106 }]"),
        Case(#"SELECT name FROM customers WHERE name = { $regex: "^s", $options: "i" }"#, #"[{ name: "Sofia" }]"#),
        Case(#"SELECT _id FROM odd WHERE "a.b" = 1 AND items.0.sku = 'A'"#, "[{ _id: 1 }]"),
        Case(#"SELECT _id, "a.b", `$price`, items.0.sku, items.1.qty FROM odd ORDER BY _id"#,
             #"[{ _id: 1, a_b: 1, _price: 5, items_0_sku: "A" }, { _id: 2, a_b: 2, _price: 7, items_0_sku: "C" }]"#),
    ]

    static let joinCases: [Case] = [
        Case("SELECT o._id, o.total, c.name FROM orders o LEFT JOIN customers c ON o.customerId = c._id ORDER BY o._id", #"""
            [{ _id: 101, total: 120.5, c: { name: "Ava" } }, { _id: 102, total: 15, c: { name: "Ava" } }, { _id: 103, total: 80, c: { name: "Liam" } },
             { _id: 104, total: 42 }, { _id: 105, total: 7 }, { _id: 106, total: NumberDecimal("19.99"), c: { name: "Sofia" } }]
            """#),
        Case("SELECT o._id FROM orders o JOIN customers c ON o.customerId = c._id WHERE c.vip ORDER BY o._id", "[{ _id: 101 }, { _id: 102 }, { _id: 106 }]"),
        Case("SELECT c.name FROM customers c LEFT JOIN orders o ON o.customerId = c._id WHERE o._id IS NULL ORDER BY c.name", #"[{ name: "Mia" }, { name: "Noah" }]"#),
        Case("SELECT c.name, o._id AS orderId FROM customers c JOIN orders o ON c.email = o.email ORDER BY c.name", "[]"),
        Case("SELECT o._id, l._id AS level FROM orders o JOIN levels l ON o.total >= l.from AND o.total < l.to ORDER BY o._id", #"""
            [{ _id: 101, level: "gold" }, { _id: 102, level: "bronze" }, { _id: 103, level: "silver" }, { _id: 104, level: "bronze" },
             { _id: 105, level: "bronze" }, { _id: 106, level: "bronze" }]
            """#),
        Case("SELECT o._id, c.name FROM orders o, customers c WHERE o.customerId = c._id AND c.city = 'Portland' ORDER BY o._id",
             #"[{ _id: 101, c: { name: "Ava" } }, { _id: 102, c: { name: "Ava" } }, { _id: 106, c: { name: "Sofia" } }]"#),
        Case("SELECT COUNT(*) AS pairs FROM customers c CROSS JOIN levels l", "[{ pairs: 15 }]"),
        Case("SELECT a.name, b.name AS other FROM customers a JOIN customers b ON a.city = b.city AND a._id < b._id", #"[{ name: "Ava", other: "Sofia" }]"#),
        Case("SELECT o.*, c.name FROM orders o JOIN customers c ON o.customerId = c._id WHERE o._id = 103", #"""
            [{ _id: 103, customerId: 2, total: 80, status: "paid", orderedAt: ISODate("2024-03-31T23:59:59Z"), c: { name: "Liam" } }]
            """#),
        Case("SELECT c.name, COUNT(o._id) AS orders FROM customers c LEFT JOIN orders o ON o.customerId = c._id GROUP BY c.name ORDER BY c.name", #"""
            [{ name: "Ava", orders: 2 }, { name: "Liam", orders: 1 }, { name: "Mia", orders: 0 }, { name: "Noah", orders: 0 }, { name: "Sofia", orders: 1 }]
            """#),
        Case("SELECT c.name, COUNT(*) AS orders, SUM(o.total) AS spent FROM orders o JOIN customers c ON o.customerId = c._id GROUP BY c.name ORDER BY c.name", #"""
            [{ c: { name: "Ava" }, orders: 2, spent: 135.5 }, { c: { name: "Liam" }, orders: 1, spent: 80 }, { c: { name: "Sofia" }, orders: 1, spent: NumberDecimal("19.99") }]
            """#),
    ]

    static let groupingCases: [Case] = [
        Case("SELECT customerId, COUNT(*) AS n, SUM(total) AS spent, MAX(orderedAt) AS latest FROM orders GROUP BY customerId HAVING COUNT(*) > 1",
             #"[{ customerId: 1, n: 2, spent: 135.5, latest: ISODate("2024-03-05T10:00:00Z") }]"#),
        Case("""
            SELECT status, COUNT(*) AS n, COUNT(customerId) AS withCustomer, COUNT(DISTINCT customerId) AS customers, MIN(total) AS lo
            FROM orders GROUP BY status ORDER BY n DESC, status
            """, #"""
            [{ status: "paid", n: 3, withCustomer: 3, customers: 3, lo: NumberDecimal("19.99") },
             { status: "cancelled", n: 1, withCustomer: 1, customers: 1, lo: 42 },
             { status: "pending", n: 1, withCustomer: 0, customers: 0, lo: 7 },
             { status: "shipped", n: 1, withCustomer: 1, customers: 1, lo: 15 }]
            """#),
        Case("SELECT city, vip, COUNT(*) AS n FROM customers GROUP BY city, vip ORDER BY city, vip",
             #"[{ city: null, vip: false, n: 2 }, { city: "Austin", vip: false, n: 1 }, { city: "Portland", vip: true, n: 2 }]"#),
        Case("SELECT COUNT(*) AS n, SUM(total) AS s, AVG(qty) AS a FROM orders WHERE status = 'paid'", #"[{ n: 3, s: NumberDecimal("220.49"), a: 2.0 }]"#),
        Case("SELECT COUNT(*) AS n, SUM(total) AS s, AVG(total) AS a, MAX(total) AS m FROM orders WHERE status = 'lost'", "[{ n: 0, s: 0, a: null, m: null }]"),
        Case("SELECT COUNT(*) AS n FROM orders HAVING COUNT(*) > 100", "[]"),
        Case("SELECT UPPER(status) AS s, SUM(total) / COUNT(*) AS average FROM orders WHERE customerId = 1 GROUP BY status ORDER BY s",
             #"[{ s: "PAID", average: 120.5 }, { s: "SHIPPED", average: 15.0 }]"#),
        Case("SELECT YEAR(orderedAt) AS y, MONTH(orderedAt) AS m, COUNT(*) AS n FROM orders WHERE orderedAt IS NOT NULL GROUP BY y, m ORDER BY 1, 2",
             "[{ y: 2024, m: 2, n: 1 }, { y: 2024, m: 3, n: 2 }, { y: 2024, m: 4, n: 1 }]"),
        Case("SELECT status FROM orders GROUP BY status ORDER BY COUNT(*) DESC, status LIMIT 1", #"[{ status: "paid" }]"#),
        Case("SELECT DISTINCT status FROM orders ORDER BY status",
             #"[{ status: "cancelled" }, { status: "paid" }, { status: "pending" }, { status: "shipped" }]"#),
        Case("SELECT DISTINCT city FROM customers ORDER BY city", #"[{ city: null }, { city: "Austin" }, { city: "Portland" }]"#),
        Case("SELECT DISTINCT vip, city FROM customers ORDER BY vip DESC, city LIMIT 2", #"[{ vip: true, city: "Portland" }, { vip: false, city: null }]"#),
        Case("SELECT DISTINCT COUNT(*) AS n FROM orders GROUP BY status ORDER BY n", "[{ n: 1 }, { n: 3 }]"),
    ]

    static let expressionCases: [Case] = [
        Case("SELECT _id, price * qty AS amount, UPPER(status) AS s, CONCAT(status, '!') AS loud FROM orders WHERE price * qty > 100",
             #"[{ _id: 101, amount: 120.5, s: "PAID", loud: "paid!" }]"#),
        Case("SELECT _id, CASE WHEN total >= 100 THEN 'big' WHEN total >= 20 THEN 'medium' ELSE 'small' END AS size FROM orders ORDER BY _id", #"""
            [{ _id: 101, size: "big" }, { _id: 102, size: "small" }, { _id: 103, size: "medium" }, { _id: 104, size: "medium" },
             { _id: 105, size: "small" }, { _id: 106, size: "small" }]
            """#),
        Case("SELECT _id, CASE status WHEN 'paid' THEN 1 END AS paid FROM orders WHERE _id IN (101, 102) ORDER BY _id", "[{ _id: 101, paid: 1 }, { _id: 102, paid: null }]"),
        Case("SELECT _id, CAST(total AS INT) AS t, CAST(_id AS VARCHAR) AS id, CAST(qty AS DOUBLE) AS q FROM orders WHERE _id IN (101, 106) ORDER BY _id",
             #"[{ _id: 101, t: 120, id: "101", q: 2.0 }, { _id: 106, t: 19, id: "106", q: null }]"#),
        Case("SELECT _id, CAST('2024-03-01' AS DATE) AS d, CAST(total AS BIGINT) AS b, CAST(total AS DECIMAL) AS m FROM orders WHERE _id = 102",
             #"[{ _id: 102, d: ISODate("2024-03-01T00:00:00Z"), b: NumberLong(15), m: NumberDecimal("15") }]"#),
        Case("SELECT name, UPPER(city) AS c, LENGTH(email) AS l, SUBSTRING(name, 2, 2) AS s, TRIM(' x ') AS t FROM customers WHERE _id IN (2, 4) ORDER BY _id",
             #"[{ name: "Liam", c: "AUSTIN", l: 19, s: "ia", t: "x" }, { name: "Noah", c: null, l: null, s: "oa", t: "x" }]"#),
        Case("SELECT name FROM customers WHERE UPPER(city) <> 'AUSTIN' ORDER BY name", #"[{ name: "Ava" }, { name: "Sofia" }]"#),
        Case("SELECT _id, COALESCE(customerId, 0) AS c, NULLIF(status, 'paid') AS s, ABS(-total) AS a, ROUND(total, 0) AS r FROM orders WHERE _id IN (101, 105) ORDER BY _id",
             #"[{ _id: 101, c: 1, s: null, a: 120.5, r: 120.0 }, { _id: 105, c: 0, s: "pending", a: 7, r: 7 }]"#),
        Case("SELECT _id, total * 2 AS doubled FROM orders WHERE customerId IS NOT NULL ORDER BY doubled DESC LIMIT 2", "[{ _id: 101, doubled: 241.0 }, { _id: 103, doubled: 160 }]"),
        Case("SELECT name FROM customers ORDER BY LENGTH(name) DESC, name LIMIT 2", #"[{ name: "Sofia" }, { name: "Liam" }]"#),
        Case("SELECT 1 AS one, 'x' AS text, NULL AS nothing, '$y' AS dollar FROM levels WHERE _id = 'gold'", #"[{ one: 1, text: "x", nothing: null, dollar: "$y" }]"#),
    ]

    @Test("WHERE: SQL's NULL rules, LIKE, BETWEEN, expressions, query documents and unusual names", arguments: filterCases)
    func filters(_ testCase: Case) async throws { try await check(testCase) }

    @Test("Joins of each kind", arguments: joinCases)
    func joins(_ testCase: Case) async throws { try await check(testCase) }

    @Test("Grouping, aggregates, HAVING and DISTINCT", arguments: groupingCases)
    func grouping(_ testCase: Case) async throws { try await check(testCase) }

    @Test("Expressions, functions, CASE and CAST", arguments: expressionCases)
    func expressions(_ testCase: Case) async throws { try await check(testCase) }

    /// Runs the case on a fresh database of the real server and on the in-memory server, comparing both with its rows.
    private func check(_ testCase: Case, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let expected = try SampleTest.value(testCase.rows).arrayValue?.compactMap(\.documentValue) ?? []
        let session = try await Live.connect(uri)
        let database = Live.uniqueDatabase()
        do {
            for (name, documents) in Self.collections {
                let batch = try RawDocumentBatch(try documents.map(SampleTest.document))
                _ = try await session.insert(batch, into: CollectionNamespace(database: database, collection: name), options: WriteOptions())
            }
            let live = try await SQLBehaviorTests.run(testCase.sql, on: session, database: database)
            #expect(live == expected, "MongoDB 8.0 gave \(live.map { ShellSyntax.format(.document($0)) })", sourceLocation: sourceLocation)
        } catch {
            try? await session.dropDatabase(database)
            await session.disconnect()
            throw error
        }
        try await session.dropDatabase(database)
        await session.disconnect()

        let server = try SampleTest.server("shop", collections: Self.collections)
        let connector = MongoClientConnector(transportFactory: InMemoryTransportFactory(handler: server), dnsResolver: SystemDNSResolver(), appVersion: "1")
        let sample = try await connector.connect(ConnectionRequest(profile: ConnectionProfile(id: ConnectionProfile.ID(UUID()), name: "SQL"),
                                                                   secrets: ConnectionSecrets()))
        let rows = try await SQLBehaviorTests.run(testCase.sql, on: sample)
        #expect(rows == expected, "The sample server gave \(rows.map { ShellSyntax.format(.document($0)) })", sourceLocation: sourceLocation)
    }
}
