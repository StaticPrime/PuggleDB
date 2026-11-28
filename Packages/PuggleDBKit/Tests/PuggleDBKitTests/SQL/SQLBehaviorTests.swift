import Foundation
import Testing
@testable import PuggleDBKit

/// SQL statements run against the in-memory server, as the app runs them, checked by the documents they give: what
/// standard SQL gives, a missing field reading as NULL.
@Suite("SQL against the sample server")
struct SQLBehaviorTests {
    static let customers = [
        #"{ _id: 1, name: "Ava", city: "Portland", vip: true, email: "ava@example.com" }"#,
        #"{ _id: 2, name: "Liam", city: "Austin", vip: false, email: "liam50x@example.com", phone: "555-0100" }"#,
        #"{ _id: 3, name: "Sofia", city: "Portland", vip: true, email: null }"#,
        #"{ _id: 4, name: "Noah", city: null, vip: false }"#,
        #"{ _id: 5, name: "Mia", vip: false, email: "mia_50%@example.com" }"#,
    ]

    static let orders = [
        #"{ _id: 101, customerId: 1, total: 120.5, status: "paid", orderedAt: ISODate("2024-03-05T10:00:00Z"), price: 60.25, qty: 2 }"#,
        #"{ _id: 102, customerId: 1, total: 15, status: "shipped", orderedAt: ISODate("2024-02-01T00:00:00Z"), price: 15, qty: 1 }"#,
        #"{ _id: 103, customerId: 2, total: 80, status: "paid", orderedAt: ISODate("2024-03-31T23:59:59Z") }"#,
        #"{ _id: 104, customerId: 99, total: 42, status: "cancelled", orderedAt: ISODate("2024-04-01T00:00:00Z") }"#,
        #"{ _id: 105, total: 7, status: "pending" }"#,
        #"{ _id: 106, customerId: 3, total: NumberDecimal("19.99"), status: "paid", coupon: "PUG10" }"#,
    ]

    static let levels = [
        #"{ _id: "bronze", from: 0, to: 50 }"#,
        #"{ _id: "silver", from: 50, to: 100 }"#,
        #"{ _id: "gold", from: 100, to: 1000 }"#,
    ]

    /// A session on a server holding the customers, orders and levels above in `shop`.
    private static func session() async throws -> any MongoSession {
        let server = try SampleTest.server("shop", collections: ["customers": customers, "orders": orders, "levels": levels])
        return try await connect(server)
    }

    private static func connect(_ server: InMemoryMongoServer) async throws -> any MongoSession {
        let connector = MongoClientConnector(transportFactory: InMemoryTransportFactory(handler: server), dnsResolver: SystemDNSResolver(),
                                             appVersion: "1")
        return try await connector.connect(ConnectionRequest(profile: ConnectionProfile(id: ConnectionProfile.ID(UUID()), name: "SQL"),
                                                             secrets: ConnectionSecrets()))
    }

    /// The statement's results, run as its translation says, a page as big as they are.
    static func run(_ sql: String, on session: any MongoSession, database: String = "shop") async throws -> [BSONDocument] {
        let translation = try SQLQuery.translate(sql)
        let namespace = CollectionNamespace(database: database, collection: translation.collection)
        switch translation.query {
        case .find(let spec):
            return try await session.page(of: namespace, spec: spec, window: Pagination(pageSize: 1000).window(for: spec)).documents
        case .aggregate(let pipeline, let options):
            return try await session.aggregatePage(namespace, pipeline: pipeline, options: options, window: PageWindow(skip: 0, limit: 1000)).documents
        }
    }

    private static func documents(_ text: String) throws -> [BSONDocument] {
        try SampleTest.value(text).arrayValue?.compactMap(\.documentValue) ?? []
    }

    @Test("A find: WHERE, ORDER BY, OFFSET and LIMIT, with the fields selected")
    func find() async throws {
        let session = try await Self.session()
        let rows = try await Self.run("SELECT name, city FROM customers WHERE vip = FALSE ORDER BY name DESC LIMIT 2 OFFSET 1", on: session)
        #expect(rows == (try Self.documents(#"[{ name: "Mia" }, { name: "Liam", city: "Austin" }]"#)))
    }

    @Test("<>, NOT IN and NOT LIKE leave out NULL and missing values, and IS NULL finds both: catches SQL's NULL rules lost in translation")
    func nullRules() async throws {
        let session = try await Self.session()
        func names(_ sql: String) async throws -> [String] {
            try await Self.run(sql, on: session).compactMap { $0["name"]?.stringValue }
        }
        #expect(try await names("SELECT name FROM customers WHERE city <> 'Portland' ORDER BY name") == ["Liam"])
        #expect(try await names("SELECT name FROM customers WHERE NOT city = 'Portland' ORDER BY name") == ["Liam"])
        #expect(try await names("SELECT name FROM customers WHERE city NOT IN ('Austin') ORDER BY name") == ["Ava", "Sofia"])
        #expect(try await names("SELECT name FROM customers WHERE email NOT LIKE '%@example.com' ORDER BY name").isEmpty)
        #expect(try await names("SELECT name FROM customers WHERE city IS NULL ORDER BY name") == ["Mia", "Noah"])
        #expect(try await names("SELECT name FROM customers WHERE email IS NOT NULL ORDER BY name") == ["Ava", "Liam", "Mia"])
        // A field compared with a field: two missing values aren't equal.
        #expect(try await names("SELECT name FROM customers WHERE phone = email").isEmpty)
        #expect(try await names("SELECT name FROM customers WHERE phone <> city").isEmpty == false)
    }

    @Test("LIKE escapes: a backslash or ESCAPE's character makes % and _ literal, and matching is case-sensitive")
    func like() async throws {
        let session = try await Self.session()
        func names(_ sql: String) async throws -> [String] {
            try await Self.run(sql, on: session).compactMap { $0["name"]?.stringValue }
        }
        #expect(try await names("SELECT name FROM customers WHERE email LIKE '%50%' ORDER BY name") == ["Liam", "Mia"])
        #expect(try await names(#"SELECT name FROM customers WHERE email LIKE '%50\%%' ORDER BY name"#) == ["Mia"])
        #expect(try await names("SELECT name FROM customers WHERE email LIKE '%50!%%' ESCAPE '!'") == ["Mia"])
        #expect(try await names(#"SELECT name FROM customers WHERE email LIKE 'mia\_%'"#) == ["Mia"])
        #expect(try await names("SELECT name FROM customers WHERE name LIKE 'A_a'") == ["Ava"])
        #expect(try await names("SELECT name FROM customers WHERE name LIKE 'a%'").isEmpty)
        #expect(try await names("SELECT name FROM customers WHERE LOWER(name) LIKE 'a%'") == ["Ava"])
    }

    @Test("BETWEEN on dates includes both ends")
    func betweenDates() async throws {
        let session = try await Self.session()
        let rows = try await Self.run("SELECT _id FROM orders WHERE orderedAt BETWEEN date('2024-03-01') AND date('2024-03-31 23:59:59') ORDER BY _id", on: session)
        #expect(rows == (try Self.documents("[{ _id: 101 }, { _id: 103 }]")))
    }

    @Test("LEFT JOIN keeps orders whose customer is missing, without the customer; INNER JOIN drops them")
    func leftJoin() async throws {
        let session = try await Self.session()
        let left = try await Self.run("SELECT o._id, o.total, c.name FROM orders o LEFT JOIN customers c ON o.customerId = c._id ORDER BY o._id", on: session)
        #expect(left == (try Self.documents(#"""
            [{ _id: 101, total: 120.5, c: { name: "Ava" } }, { _id: 102, total: 15, c: { name: "Ava" } }, { _id: 103, total: 80, c: { name: "Liam" } },
             { _id: 104, total: 42 }, { _id: 105, total: 7 }, { _id: 106, total: NumberDecimal("19.99"), c: { name: "Sofia" } }]
            """#)))
        let inner = try await Self.run("SELECT o._id FROM orders o JOIN customers c ON o.customerId = c._id WHERE c.vip ORDER BY o._id", on: session)
        #expect(inner == (try Self.documents("[{ _id: 101 }, { _id: 102 }, { _id: 106 }]")))
        // Customers without orders, the other way round.
        let without = try await Self.run("SELECT c.name FROM customers c LEFT JOIN orders o ON o.customerId = c._id WHERE o._id IS NULL ORDER BY c.name", on: session)
        #expect(without == (try Self.documents(#"[{ name: "Mia" }, { name: "Noah" }]"#)))
    }

    @Test("Joins on other conditions, comma joins and CROSS JOIN pair the documents SQL would")
    func otherJoins() async throws {
        let session = try await Self.session()
        let banded = try await Self.run("SELECT o._id, l._id AS level FROM orders o JOIN levels l ON o.total >= l.from AND o.total < l.to ORDER BY o._id", on: session)
        #expect(banded == (try Self.documents(#"""
            [{ _id: 101, level: "gold" }, { _id: 102, level: "bronze" }, { _id: 103, level: "silver" }, { _id: 104, level: "bronze" },
             { _id: 105, level: "bronze" }, { _id: 106, level: "bronze" }]
            """#)))
        let comma = try await Self.run("SELECT o._id, c.name FROM orders o, customers c WHERE o.customerId = c._id AND c.city = 'Portland' ORDER BY o._id", on: session)
        #expect(comma == (try Self.documents(#"[{ _id: 101, c: { name: "Ava" } }, { _id: 102, c: { name: "Ava" } }, { _id: 106, c: { name: "Sofia" } }]"#)))
        let cross = try await Self.run("SELECT COUNT(*) AS pairs FROM customers c CROSS JOIN levels l", on: session)
        #expect(cross == [["pairs": .int32(15)]])
        let selfJoin = try await Self.run("SELECT a.name, b.name AS other FROM customers a JOIN customers b ON a.city = b.city AND a._id < b._id", on: session)
        #expect(selfJoin == (try Self.documents(#"[{ name: "Ava", other: "Sofia" }]"#)))
    }

    @Test("GROUP BY with HAVING, and aggregates of each kind")
    func grouping() async throws {
        let session = try await Self.session()
        let rows = try await Self.run("SELECT customerId, COUNT(*) AS n, SUM(total) AS spent, MAX(orderedAt) AS latest FROM orders GROUP BY customerId HAVING COUNT(*) > 1", on: session)
        #expect(rows == (try Self.documents(#"[{ customerId: 1, n: 2, spent: 135.5, latest: ISODate("2024-03-05T10:00:00Z") }]"#)))
        let statuses = try await Self.run("""
            SELECT status, COUNT(*) AS n, COUNT(customerId) AS withCustomer, COUNT(DISTINCT customerId) AS customers, MIN(total) AS lo
            FROM orders GROUP BY status ORDER BY n DESC, status
            """, on: session)
        #expect(statuses == (try Self.documents(#"""
            [{ status: "paid", n: 3, withCustomer: 3, customers: 3, lo: NumberDecimal("19.99") },
             { status: "cancelled", n: 1, withCustomer: 1, customers: 1, lo: 42 },
             { status: "pending", n: 1, withCustomer: 0, customers: 0, lo: 7 },
             { status: "shipped", n: 1, withCustomer: 1, customers: 1, lo: 15 }]
            """#)))
        // NULL and missing group together, as SQL's NULLs do.
        let cities = try await Self.run("SELECT city, vip, COUNT(*) AS n FROM customers GROUP BY city, vip ORDER BY city, vip", on: session)
        #expect(cities == (try Self.documents(#"""
            [{ city: null, vip: false, n: 2 }, { city: "Austin", vip: false, n: 1 }, { city: "Portland", vip: true, n: 2 }]
            """#)))
    }

    @Test("Aggregates without GROUP BY give one row, even of no documents")
    func oneRow() async throws {
        let session = try await Self.session()
        #expect(try await Self.run("SELECT COUNT(*) AS n, SUM(total) AS s, AVG(qty) AS a FROM orders WHERE status = 'paid'", on: session)
            == (try Self.documents(#"[{ n: 3, s: NumberDecimal("220.49"), a: 2.0 }]"#)))
        #expect(try await Self.run("SELECT COUNT(*) AS n, SUM(total) AS s, AVG(total) AS a, MAX(total) AS m FROM orders WHERE status = 'lost'", on: session)
            == (try Self.documents("[{ n: 0, s: 0, a: null, m: null }]")))
        #expect(try await Self.run("SELECT COUNT(*) AS n FROM orders HAVING COUNT(*) > 100", on: session).isEmpty)
    }

    @Test("DISTINCT gives each set of values once, NULL and missing as one")
    func distinct() async throws {
        let session = try await Self.session()
        #expect(try await Self.run("SELECT DISTINCT status FROM orders ORDER BY status", on: session)
            == (try Self.documents(#"[{ status: "cancelled" }, { status: "paid" }, { status: "pending" }, { status: "shipped" }]"#)))
        #expect(try await Self.run("SELECT DISTINCT city FROM customers ORDER BY city", on: session)
            == (try Self.documents(#"[{ city: null }, { city: "Austin" }, { city: "Portland" }]"#)))
        #expect(try await Self.run("SELECT DISTINCT vip, city FROM customers ORDER BY vip DESC, city LIMIT 2", on: session)
            == (try Self.documents(#"[{ vip: true, city: "Portland" }, { vip: false, city: null }]"#)))
    }

    @Test("Expressions with aliases, CASE and CAST")
    func expressions() async throws {
        let session = try await Self.session()
        #expect(try await Self.run("SELECT _id, price * qty AS amount, UPPER(status) AS s, CONCAT(status, '!') AS loud FROM orders WHERE price * qty > 100", on: session)
            == (try Self.documents(#"[{ _id: 101, amount: 120.5, s: "PAID", loud: "paid!" }]"#)))
        #expect(try await Self.run("""
            SELECT _id, CASE WHEN total >= 100 THEN 'big' WHEN total >= 20 THEN 'medium' ELSE 'small' END AS size FROM orders ORDER BY _id
            """, on: session) == (try Self.documents(#"""
            [{ _id: 101, size: "big" }, { _id: 102, size: "small" }, { _id: 103, size: "medium" }, { _id: 104, size: "medium" },
             { _id: 105, size: "small" }, { _id: 106, size: "small" }]
            """#)))
        #expect(try await Self.run("SELECT _id, CAST(total AS INT) AS t, CAST(_id AS VARCHAR) AS id, CAST(qty AS DOUBLE) AS q FROM orders WHERE _id IN (101, 106) ORDER BY _id", on: session)
            == (try Self.documents(#"[{ _id: 101, t: 120, id: "101", q: 2.0 }, { _id: 106, t: 19, id: "106", q: null }]"#)))
        // Text functions keep NULL rather than making it "" or failing.
        #expect(try await Self.run("SELECT name, UPPER(city) AS c, LENGTH(email) AS l, SUBSTRING(name, 2, 2) AS s FROM customers WHERE _id IN (2, 4) ORDER BY _id", on: session)
            == (try Self.documents(#"[{ name: "Liam", c: "AUSTIN", l: 19, s: "ia" }, { name: "Noah", c: null, l: null, s: "oa" }]"#)))
        #expect(try await Self.run("SELECT name FROM customers WHERE UPPER(city) <> 'AUSTIN' ORDER BY name", on: session)
            == (try Self.documents(#"[{ name: "Ava" }, { name: "Sofia" }]"#)))
    }

    @Test("ORDER BY a computed column or an aggregate, then LIMIT")
    func ordering() async throws {
        let session = try await Self.session()
        #expect(try await Self.run("SELECT _id, total * 2 AS doubled FROM orders WHERE customerId IS NOT NULL ORDER BY doubled DESC LIMIT 2", on: session)
            == (try Self.documents("[{ _id: 101, doubled: 241.0 }, { _id: 103, doubled: 160 }]")))
        #expect(try await Self.run("SELECT status FROM orders GROUP BY status ORDER BY COUNT(*) DESC, status LIMIT 1", on: session)
            == (try Self.documents(#"[{ status: "paid" }]"#)))
        #expect(try await Self.run("SELECT name FROM customers ORDER BY LENGTH(name) DESC, name LIMIT 2", on: session)
            == (try Self.documents(#"[{ name: "Sofia" }, { name: "Liam" }]"#)))
    }

    @Test("Customers by city with counts, on the sample shop, agree with counting the documents")
    func customersByCity() async throws {
        let session = try await Self.connect(SampleData.makeServer())
        let rows = try await Self.run("SELECT address.city, COUNT(*) AS customers FROM customers GROUP BY address.city ORDER BY customers DESC, address.city", on: session)
        let all = try await session.page(of: CollectionNamespace(database: "shop", collection: "customers"), spec: QuerySpec(),
                                         window: PageWindow(skip: 0, limit: 1000)).documents
        var counts: [String: Int] = [:]
        for customer in all {
            if let city = customer["address"]?.documentValue?["city"]?.stringValue { counts[city, default: 0] += 1 }
        }
        let expected = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        #expect(rows == expected.map { ["address": .document(["city": .string($0.key)]), "customers": .int32(Int32($0.value))] })
        #expect(!rows.isEmpty)
    }

    @Test("Appointments joined to pets, on the sample clinic, agree with joining the documents by hand")
    func appointmentsBySpecies() async throws {
        let session = try await Self.connect(SampleData.makeServer())
        let rows = try await Self.run("""
            SELECT p.species, COUNT(*) AS visits FROM appointments a JOIN pets p ON a.petId = p._id
            WHERE a.status = 'completed' GROUP BY p.species ORDER BY visits DESC, p.species
            """, on: session, database: "petclinic")
        func all(_ collection: String) async throws -> [BSONDocument] {
            try await session.page(of: CollectionNamespace(database: "petclinic", collection: collection), spec: QuerySpec(),
                                   window: PageWindow(skip: 0, limit: 1000)).documents
        }
        let pets = try await all("pets")
        var species: [BSONValue: String] = [:]
        for pet in pets { if let id = pet["_id"], let kind = pet["species"]?.stringValue { species[id] = kind } }
        var counts: [String: Int] = [:]
        for appointment in try await all("appointments") where appointment["status"] == .string("completed") {
            if let petId = appointment["petId"], let kind = species[petId] { counts[kind, default: 0] += 1 }
        }
        let expected = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        #expect(rows == expected.map { ["p": .document(["species": .string($0.key)]), "visits": .int32(Int32($0.value))] })
        #expect(!rows.isEmpty)
    }

    @Test("Query documents and constructors in WHERE match as MongoDB's own filters do")
    func documentsAndConstructors() async throws {
        let session = try await Self.session()
        #expect(try await Self.run(#"SELECT _id FROM orders WHERE { status: "paid", total: { $gt: 50 } } ORDER BY _id"#, on: session)
            == (try Self.documents("[{ _id: 101 }, { _id: 103 }]")))
        #expect(try await Self.run(#"SELECT _id FROM orders WHERE total = NumberDecimal('19.99') OR orderedAt = ISODate('2024-02-01T00:00:00Z') ORDER BY _id"#, on: session)
            == (try Self.documents("[{ _id: 102 }, { _id: 106 }]")))
        #expect(try await Self.run(#"SELECT name FROM customers WHERE name = { $regex: "^s", $options: "i" }"#, on: session)
            == (try Self.documents(#"[{ name: "Sofia" }]"#)))
    }
}
