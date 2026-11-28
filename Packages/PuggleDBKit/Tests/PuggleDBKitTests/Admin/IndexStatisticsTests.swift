import Foundation
import Testing
@testable import PuggleDBKit

/// Index sizes and usage for the Index Manager, and hiding indexes or changing their TTL, through a session.
@Suite("Index statistics and changes", .timeLimit(.minutes(1)))
struct IndexStatisticsTests {
    private static let orders = CollectionNamespace(database: "shop", collection: "orders")

    private static func server() async throws -> InMemoryMongoServer {
        let server = try SampleTest.server("shop", collections: ["orders": (1...20).map { "{ _id: \($0), sku: \"S\($0)\", at: ISODate(\"2026-01-01\") }" }])
        let created = try await SampleTest.run(server, #"""
            { createIndexes: "orders", indexes: [{ key: { sku: 1 }, name: "sku_1" }, { key: { at: 1 }, name: "at_1", expireAfterSeconds: 3600 }] }
            """#, on: "shop")
        #expect(SampleTest.isOK(created))
        return server
    }

    @Test("Statistics give each index's size from collStats and its uses since a date from $indexStats")
    func statistics() async throws {
        let server = try await Self.server()
        try await AdminTest.withSession(server) { session async throws in
            _ = try await session.count(of: Self.orders, spec: QuerySpec(filter: ["sku": .string("S1")]))
            _ = try await session.page(of: Self.orders, spec: QuerySpec(filter: ["sku": .string("S2")]), window: PageWindow(skip: 0, limit: 10))
            let statistics = try await session.indexStatistics(of: Self.orders)
            #expect(Set(statistics.keys) == ["_id_", "sku_1", "at_1"])
            let sku = try #require(statistics["sku_1"])
            #expect(sku.operations == 2)
            #expect(sku.size.map { $0 > 0 } == true)
            #expect(sku.since == SampleTest.fixedDate)
            #expect(!sku.isBuilding)
            #expect(statistics["at_1"]?.operations == 0)
            #expect(try await session.indexStatistics(of: CollectionNamespace(database: "shop", collection: "nope")).isEmpty)
        }
    }

    @Test("What the user may not read is nil, not a failure: catches an Index Manager that fails for users without clusterMonitor")
    func withoutPermission() async throws {
        let server = try await Self.server()
        let refused = RefusingServer(server, refusals: [
            "collStats": RefusingServer.unauthorized(), "$collStats": RefusingServer.unauthorized(), "$indexStats": RefusingServer.unauthorized(),
        ])
        try await AdminTest.withSession(refused) { session async throws in
            #expect(try await session.indexStatistics(of: Self.orders).isEmpty)
        }
        // Sizes come from $collStats when collStats is refused; usage stays nil.
        let log = CommandLog()
        let partly = RefusingServer(server, refusals: ["collStats": RefusingServer.unauthorized(), "$indexStats": RefusingServer.unauthorized()], log: log)
        try await AdminTest.withSession(partly) { session async throws in
            let statistics = try await session.indexStatistics(of: Self.orders)
            #expect(Set(statistics.keys) == ["_id_", "sku_1", "at_1"])
            #expect(statistics.values.allSatisfy { $0.size != nil && $0.operations == nil && $0.since == nil })
            #expect(log.named("aggregate").first?["pipeline"] == .array([.document(["$collStats": .document(["storageStats": .document([:])])])]))
        }
        // A server without the command counts as refusing it.
        let missing: BSONDocument = ["ok": .double(0), "errmsg": .string("no such command: 'collStats'"), "code": .int32(59), "codeName": .string("CommandNotFound")]
        try await AdminTest.withSession(RefusingServer(server, refusals: ["collStats": missing, "$collStats": missing])) { session async throws in
            let statistics = try await session.indexStatistics(of: Self.orders)
            #expect(statistics["sku_1"]?.size == nil)
            #expect(statistics["sku_1"]?.operations == 0)
        }
        // Other refusals are failures.
        let broken: BSONDocument = ["ok": .double(0), "errmsg": .string("something broke"), "code": .int32(8), "codeName": .string("UnknownError")]
        try await AdminTest.withSession(RefusingServer(server, refusals: ["$indexStats": broken])) { session async throws in
            do {
                _ = try await session.indexStatistics(of: Self.orders)
                Issue.record("A broken $indexStats went unnoticed")
            } catch {
                #expect(AdminTest.refusal(error) == "8 UnknownError something broke")
            }
        }
    }

    @Test("Shards' usage adds up, and an index still being built says so")
    func shardedUsage() async throws {
        let stats: BSONDocument = try SampleTest.document(#"""
            { cursor: { firstBatch: [
                { name: "sku_1", key: { sku: 1 }, shard: "a", accesses: { ops: NumberLong(3), since: ISODate("2026-01-02T00:00:00Z") } },
                { name: "sku_1", key: { sku: 1 }, shard: "b", accesses: { ops: NumberLong(4), since: ISODate("2026-01-01T00:00:00Z") } },
                { name: "new_1", key: { new: 1 }, shard: "a", accesses: { ops: NumberLong(0), since: ISODate("2026-01-03T00:00:00Z") }, building: true }
              ], id: NumberLong(0), ns: "shop.orders" }, ok: 1 }
            """#)
        let server = try await Self.server()
        try await AdminTest.withSession(RefusingServer(server, refusals: ["$indexStats": stats])) { session async throws in
            let statistics = try await session.indexStatistics(of: Self.orders)
            #expect(statistics["sku_1"]?.operations == 7)
            #expect(statistics["sku_1"]?.since == BSONDate(iso8601: "2026-01-01T00:00:00Z")?.date)
            #expect(statistics["new_1"]?.isBuilding == true)
            #expect(statistics["new_1"]?.size == nil)
        }
    }

    @Test("Hiding an index and changing its TTL are collMod changes the listing shows; a read-only connection refuses them")
    func changes() async throws {
        let server = try await Self.server()
        try await AdminTest.withSession(server) { session async throws in
            try await session.setIndexHidden("sku_1", hidden: true, on: Self.orders)
            try await session.setIndexExpiry("at_1", seconds: 60, on: Self.orders)
            let indexes = try await session.indexes(of: Self.orders)
            let sku = IndexDefinition(document: try #require(indexes.first { $0.name == "sku_1" }).document)
            #expect(sku.isHidden)
            #expect(sku.properties == ["hidden"])
            let at = IndexDefinition(document: try #require(indexes.first { $0.name == "at_1" }).document)
            #expect(at.expireAfterSeconds == 60)
            try await session.setIndexHidden("sku_1", hidden: false, on: Self.orders)
            #expect(try await session.indexes(of: Self.orders).first { $0.name == "sku_1" }?.document["hidden"] == nil)
            do {
                try await session.setIndexHidden("nope", hidden: true, on: Self.orders)
                Issue.record("A missing index was hidden")
            } catch {
                #expect(AdminTest.refusal(error) == "27 IndexNotFound cannot find index nope for ns shop.orders")
            }
        }
        try await AdminTest.withSession(server, readOnly: true) { session async throws in
            await #expect(throws: DatabaseError.readOnly) { try await session.setIndexHidden("sku_1", hidden: true, on: Self.orders) }
            await #expect(throws: DatabaseError.readOnly) { try await session.setIndexExpiry("at_1", seconds: 5, on: Self.orders) }
            // Reading statistics is fine.
            #expect(!(try await session.indexStatistics(of: Self.orders)).isEmpty)
        }
    }

    @Test("An edited index's change is made as the definition says: collMod for hidden and TTL, a rebuild for the rest")
    func editing() async throws {
        let server = try await Self.server()
        try await AdminTest.withSession(server) { session async throws in
            let listed = try #require(try await session.indexes(of: Self.orders).first { $0.name == "at_1" })
            let original = IndexDefinition(document: listed.document)
            var edited = original
            edited.expireAfterSeconds = 7_200
            #expect(IndexDefinition.change(from: original, to: edited) == .expireAfterSeconds(7_200))
            edited.fields.append(.init(path: "sku"))
            #expect(IndexDefinition.change(from: original, to: edited) == .rebuild)
            #expect(edited.problems == ["A TTL index has exactly one field."])
            edited.expireAfterSeconds = nil
            #expect(edited.problems.isEmpty)
            // The rebuild: drop, then create what the definition writes.
            try await session.dropIndexes([original.effectiveName], on: Self.orders)
            try await session.createIndexes([edited.document], on: Self.orders)
            let rebuilt = try #require(try await session.indexes(of: Self.orders).first { $0.name == "at_1_sku_1" })
            #expect(IndexDefinition(document: rebuilt.document).document == edited.document)
        }
    }
}
