import Foundation
import Testing
@testable import PuggleDBKit

/// The sample contents the app's demo, self-test and screenshots run on.
@Suite("Sample data")
struct SampleDataTests {
    private static func collection(_ databases: [SampleDatabase], _ database: String, _ name: String) throws -> SampleCollection {
        let found = databases.first { $0.name == database }?.collections.first { $0.name == name }
        return try #require(found, "\(database).\(name)")
    }

    @Test("Building the sample twice gives identical contents")
    func deterministic() {
        #expect(SampleData.makeDatabases() == SampleData.makeDatabases())
    }

    @Test("Every BSON type appears somewhere, deprecated ones included")
    func everyType() {
        var seen: Set<BSONType> = []
        var binarySubtypes: Set<UInt8> = []
        func visit(_ value: BSONValue) {
            seen.insert(value.type)
            switch value {
            case .document(let document): document.forEach { visit($0.value) }
            case .array(let elements): elements.forEach(visit)
            case .javascriptWithScope(_, let scope): scope.forEach { visit($0.value) }
            case .binary(let binary): binarySubtypes.insert(binary.subtype)
            default: break
            }
        }
        for database in SampleData.makeDatabases() {
            for collection in database.collections {
                collection.documents.forEach { visit(.document($0)) }
            }
        }
        #expect(seen == Set(BSONType.allCases))
        #expect(binarySubtypes.isSuperset(of: [0, BSONBinary.oldBinarySubtype, BSONBinary.uuidSubtype, 5, 0x80]))
    }

    @Test("The databases and collections the app's sample promises, with their sizes")
    func contents() throws {
        let databases = SampleData.makeDatabases()
        #expect(databases.map(\.name) == ["admin", "analytics", "config", "local", "petclinic", "shop"])
        let counts: [(String, String, Int)] = [
            ("shop", "customers", 40), ("shop", "products", 30), ("shop", "orders", 250), ("shop", "returns", 0), ("shop", "fs.files", 3),
            ("petclinic", "pets", 60), ("petclinic", "vets", 6), ("petclinic", "appointments", 90),
            ("analytics", "events", 600), ("analytics", "pageLoads", 288), ("analytics", "botFilters", 6), ("analytics", "reports", 4),
            ("analytics", "partitions", 5), ("analytics", "legacyImports", 5), ("analytics", "auditLog", 40),
        ]
        for (database, name, count) in counts {
            #expect(try Self.collection(databases, database, name).documents.count == count, "\(database).\(name)")
        }
        // Unique keys really are unique.
        let customers = try Self.collection(databases, "shop", "customers").documents
        #expect(Set(customers.compactMap { $0["email"]?.stringValue }).count == 40)
        let products = try Self.collection(databases, "shop", "products").documents
        #expect(Set(products.compactMap { $0["sku"]?.stringValue }).count == 30)
        let orders = try Self.collection(databases, "shop", "orders").documents
        #expect(Set(orders.compactMap { $0["orderNumber"] }).count == 250)
        #expect(orders.allSatisfy { $0["orderNumber"]?.type == .int64 && $0["total"]?.type == .decimal128 })
        // Orders are in time order, as inserted.
        let times = orders.compactMap { document -> Int64? in
            if case .date(let date)? = document["orderedAt"] { date.millisecondsSinceEpoch } else { nil }
        }
        #expect(times == times.sorted())
        // ObjectIds carry the time of the document they identify.
        for order in orders.prefix(10) {
            guard case .objectId(let id)? = order["_id"], case .date(let ordered)? = order["orderedAt"] else {
                Issue.record("Expected an ObjectId and a date")
                continue
            }
            #expect(Int64(id.creationDate.timeIntervalSince1970) == ordered.millisecondsSinceEpoch / 1000)
        }
        let chunks = try Self.collection(databases, "shop", "fs.chunks").documents
        #expect(chunks.count >= 5)
        let pets = try Self.collection(databases, "petclinic", "pets").documents
        #expect(pets.filter { $0["breed"] == .string("Pug") }.count >= 15)
    }

    @Test("The sample server serves it: databases, the view, the time-series collection and paging through events")
    func server() async throws {
        let server = SampleData.makeServer(configuration: SampleTest.configuration())
        let databases = try await SampleTest.run(server, "{ listDatabases: 1, nameOnly: true }", on: "admin")
        #expect(databases["databases"]?.arrayValue?.count == 6)
        let shop = SampleTest.batch(try await SampleTest.run(server, "{ listCollections: 1, nameOnly: true }", on: "shop"))
        #expect(shop.map { $0["name"] } == [
            .string("customers"), .string("fs.chunks"), .string("fs.files"), .string("orders"), .string("products"), .string("returns"),
            .string("system.views"), .string("bigSpenders"),
        ])
        let analytics = SampleTest.batch(try await SampleTest.run(server, #"{ listCollections: 1, filter: { name: "pageLoads" } }"#, on: "analytics"))
        #expect(analytics.first?["type"] == .string("timeseries"))

        let spenders = SampleTest.batch(try await SampleTest.run(server, #"{ find: "bigSpenders" }"#, on: "shop"))
        #expect(spenders.count >= 5)
        let totals = spenders.compactMap { $0["totalSpent"] }
        #expect(totals.allSatisfy { $0.type == .decimal128 })
        #expect(totals == totals.sorted { BSONValue.compare($0, $1) == .orderedDescending })
        #expect(totals.allSatisfy { BSONValue.compare($0, .int32(750)) != .orderedAscending })

        var reply = try await SampleTest.run(server, #"{ find: "events", sort: { occurredAt: -1 }, batchSize: 50 }"#, on: "analytics")
        var count = SampleTest.batch(reply).count
        var batches = 1
        while let cursor = SampleTest.cursorID(reply), cursor != 0 {
            reply = await SampleTest.run(server, ["getMore": .int64(cursor), "collection": .string("events"), "batchSize": .int32(50)], on: "analytics")
            count += SampleTest.batch(reply).count
            batches += 1
        }
        #expect(count == 600)
        #expect(batches == 12)

        let indexes = SampleTest.batch(try await SampleTest.run(server, #"{ listIndexes: "customers" }"#, on: "shop"))
        #expect(indexes.compactMap { $0["name"]?.stringValue } == ["_id_", "email_1", "address.city_1_name.last_1"])
        let existing = SampleTest.batch(try await SampleTest.run(server, #"{ find: "customers", filter: { email: "ava.thompson@example.com" } }"#, on: "shop"))
        #expect(existing.count == 1)
        let duplicate = try await SampleTest.run(server, #"{ insert: "customers", documents: [{ email: "ava.thompson@example.com" }] }"#, on: "shop")
        #expect(duplicate["writeErrors"]?.arrayValue?.first?.documentValue?["code"] == .int32(11000))
    }

    @Test("A server seeded with another's snapshot has the same contents")
    func snapshotRoundTrip() async {
        let server = SampleData.makeServer(configuration: SampleTest.configuration())
        _ = await server.handle(["insert": .string("added"), "documents": .array([.document(["_id": .int32(1)])]), "$db": .string("shop")])
        let snapshot = await server.snapshot()
        let copy = InMemoryMongoServer(databases: snapshot, configuration: SampleTest.configuration())
        #expect(await copy.snapshot() == snapshot)
        #expect(snapshot.first { $0.name == "shop" }?.collections.contains { $0.name == "added" } == true)
    }

    @Test("Building the sample is fast enough to do at launch")
    func buildTime() {
        let clock = ContinuousClock()
        let started = clock.now
        _ = SampleData.makeDatabases()
        let elapsed = clock.now - started
        // Release builds take well under 50 ms; debug builds, which tests run, are allowed more.
        #expect(elapsed < .seconds(2), "\(elapsed)")
    }
}
