import Foundation
import Testing
@testable import PuggleDBKit

/// Collection and database statistics: `collStats`, the `$collStats` stage when a server refuses it, views and
/// time-series collections, and `dbStats`.
@Suite("Statistics")
struct StatisticsTests {
    private static let namespace = CollectionNamespace(database: "test", collection: "c")

    // MARK: Reading replies

    @Test("collStats reads with its index sizes in the reply's order: catches indexes shown sorted or sizes dropped")
    func collStatsReply() throws {
        let statistics = CollectionStatistics(document: try MonitoringTest.document(MonitoringTest.collStats))
        #expect(statistics.namespace == "shop.big")
        #expect(statistics.count == 50)
        #expect(statistics.size == 1_050)
        #expect(statistics.averageObjectSize == 21)
        #expect(statistics.storageSize == 20_480)
        #expect(statistics.freeStorageSize == 0)
        #expect(statistics.totalIndexSize == 40_960)
        #expect(statistics.indexSizes == [.init(name: "_id_", bytes: 20_480), .init(name: "n_1", bytes: 20_480)])
        #expect(!statistics.isCapped)
        #expect(statistics.maxSize == nil && statistics.maxDocuments == nil)
        let capped = CollectionStatistics(document: try MonitoringTest.document(MonitoringTest.cappedCollStats))
        #expect(capped.isCapped)
        #expect(capped.maxSize == 100_000)
        #expect(capped.maxDocuments == 50)
    }

    @Test("$collStats' document reads the same as collStats' reply: catches figures looked for at the top only")
    func collStatsStageReply() throws {
        let stage = CollectionStatistics(document: try MonitoringTest.document(MonitoringTest.collStatsStage))
        let command = CollectionStatistics(document: try MonitoringTest.document(MonitoringTest.collStats))
        #expect(stage.namespace == command.namespace)
        #expect(stage.count == command.count)
        #expect(stage.size == command.size)
        #expect(stage.storageSize == command.storageSize)
        #expect(stage.totalIndexSize == command.totalIndexSize)
        #expect(stage.indexSizes == command.indexSizes)
        #expect(stage.averageObjectSize == command.averageObjectSize)
    }

    @Test("dbStats reads its Double sizes; a database that doesn't exist has no file system figures: catches 0 of 0 bytes shown")
    func dbStatsReply() throws {
        let statistics = DatabaseStatistics(document: try MonitoringTest.document(MonitoringTest.dbStats))
        #expect(statistics.database == "shop")
        #expect(statistics.collections == 5)
        #expect(statistics.views == 2)
        #expect(statistics.objects == 56)
        #expect(statistics.averageObjectSize == 28.303571428571427)
        #expect(statistics.dataSize == 1_585)
        #expect(statistics.storageSize == 102_400)
        #expect(statistics.indexes == 5)
        #expect(statistics.indexSize == 102_400)
        #expect(statistics.totalSize == 204_800)
        #expect(statistics.fsUsedSize == 115_347_722_240)
        #expect(statistics.fsTotalSize == 1_962_747_092_992)
        let missing = DatabaseStatistics(document: try MonitoringTest.document(MonitoringTest.missingDBStats))
        #expect(missing.objects == 0)
        #expect(missing.fsUsedSize == nil && missing.fsTotalSize == nil)
    }

    // MARK: Through a session

    @Test("A collection's, a capped collection's, a time-series collection's and a missing one's statistics from the sample server")
    func sampleServerStatistics() async throws {
        let server = InMemoryMongoServer(databases: [SampleDatabase(name: "test", collections: [
            SampleCollection(name: "c", documents: (1...4).map { ["_id": .int32(Int32($0)), "n": .int32(Int32($0))] }, indexes: [
                ["key": .document(["n": .int32(1)]), "name": .string("n_1")],
            ]),
            SampleCollection(name: "log", options: ["capped": .bool(true), "size": .int32(4_096), "max": .int32(10)], documents: [["_id": .int32(1)]]),
            SampleCollection(name: "readings", options: ["timeseries": .document(["timeField": .string("t")])], documents: [
                ["t": .date(BSONDate(SampleTest.fixedDate)), "v": .int32(1)], ["t": .date(BSONDate(SampleTest.fixedDate)), "v": .int32(2)],
            ]),
        ])], configuration: SampleTest.configuration())
        let session = try await MonitoringTest.session(server)
        let statistics = try await session.statistics(of: Self.namespace)
        #expect(statistics.namespace == "test.c")
        #expect(statistics.count == 4)
        #expect(statistics.size > 0)
        #expect(statistics.indexSizes.map(\.name) == ["_id_", "n_1"])
        #expect(statistics.storageSize != nil)
        let capped = try await session.statistics(of: CollectionNamespace(database: "test", collection: "log"))
        #expect(capped.isCapped)
        #expect(capped.maxSize == 4_096)
        #expect(capped.maxDocuments == 10)
        #expect(try await session.statistics(of: CollectionNamespace(database: "test", collection: "readings")).count == 2)
        let missing = try await session.statistics(of: CollectionNamespace(database: "test", collection: "none"))
        #expect(missing.count == 0 && missing.size == 0)
        #expect(missing.indexSizes.isEmpty)
        let database = try await session.statistics(ofDatabase: "test")
        #expect(database.database == "test")
        #expect(database.collections == 3)
        #expect(database.objects == 7)
        await session.disconnect()
    }

    @Test("A view's statistics are its count, without storage: catches the statistics failing on a view")
    func viewStatistics() async throws {
        let server = InMemoryMongoServer(databases: [SampleDatabase(name: "test", collections: [
            SampleCollection(name: "c", documents: (1...6).map { ["_id": .int32(Int32($0)), "even": .bool($0 % 2 == 0)] }),
            SampleCollection(name: "evens", options: ["viewOn": .string("c"), "pipeline": .array([.document(["$match": .document(["even": .bool(true)])])])]),
        ])], configuration: SampleTest.configuration())
        let session = try await MonitoringTest.session(server)
        let view = try await session.statistics(of: CollectionNamespace(database: "test", collection: "evens"))
        #expect(view.namespace == "test.evens")
        #expect(view.count == 3)
        #expect(view.size == 0)
        #expect(view.storageSize == nil && view.totalIndexSize == nil)
        #expect(view.indexSizes.isEmpty)
        #expect(view.document == ["ns": .string("test.evens"), "count": .int64(3)])
        await session.disconnect()
    }

    @Test("A server that refuses collStats as unknown or outside the Stable API gets $collStats instead: catches statistics lost when collStats goes")
    func collStatsFallback() async throws {
        for code in [59, 323, 324] {
            let server = ScriptedServer()
            await server.state.queue(ScriptedServerState.failure(code, "Refused", "no collStats here"), for: "collStats")
            await server.state.setDocuments([try MonitoringTest.document(MonitoringTest.collStatsStage)], in: "test.c")
            let session = try await MonitoringTest.session(server)
            let statistics = try await session.statistics(of: Self.namespace)
            #expect(statistics.count == 50, "\(code)")
            #expect(statistics.indexSizes.map(\.name) == ["_id_", "n_1"], "\(code)")
            let pipeline = await server.state.receivedCommands(named: "aggregate").first?["pipeline"]
            #expect(pipeline == .array([.document(["$collStats": .document(["storageStats": .document([:]), "count": .document([:])])])]), "\(code)")
            await session.disconnect()
        }
    }

    @Test("A sharded collection's $collStats documents are added up, shard by shard: catches only the first shard counted")
    func shardedFallback() async throws {
        let server = ScriptedServer()
        await server.state.queue(ScriptedServerState.failure(59, "CommandNotFound", "no such command: 'collStats'"), for: "collStats")
        let shard = { (name: String, count: Int32, size: Int32) -> BSONDocument in
            [
                "ns": .string("test.c"), "shard": .string(name),
                "storageStats": .document([
                    "size": .int32(size), "count": .int32(count), "storageSize": .int32(8_192), "freeStorageSize": .int32(0), "capped": .bool(false),
                    "totalIndexSize": .int32(4_096), "indexSizes": .document(["_id_": .int32(4_096)]),
                ]),
                "count": .int32(count),
            ]
        }
        await server.state.setDocuments([shard("shard01", 30, 600), shard("shard02", 10, 400)], in: "test.c")
        let session = try await MonitoringTest.session(server)
        let statistics = try await session.statistics(of: Self.namespace)
        #expect(statistics.count == 40)
        #expect(statistics.size == 1_000)
        #expect(statistics.averageObjectSize == 25)
        #expect(statistics.storageSize == 16_384)
        #expect(statistics.totalIndexSize == 8_192)
        #expect(statistics.indexSizes == [.init(name: "_id_", bytes: 8_192)])
        #expect(statistics.document["sharded"] == .bool(true))
        #expect(statistics.document["shards"]?.documentValue?.keys == ["shard01", "shard02"])
        await session.disconnect()
    }

    @Test("With $collStats instead, a view still gets its count and a missing collection empty statistics")
    func fallbackViewsAndMissing() async throws {
        let server = ScriptedServer()
        await server.state.setDocuments([["_id": .int32(1)], ["_id": .int32(2)]], in: "test.v")
        let session = try await MonitoringTest.session(server)
        await server.state.queue(ScriptedServerState.failure(59, "CommandNotFound", "no such command: 'collStats'"), for: "collStats")
        await server.state.queue(ScriptedServerState.failure(166, "CommandNotSupportedOnView", "Namespace test.v is a view, not a collection"), for: "aggregate")
        let view = try await session.statistics(of: CollectionNamespace(database: "test", collection: "v"))
        #expect(view.count == 2)
        #expect(view.storageSize == nil)
        await server.state.queue(ScriptedServerState.failure(59, "CommandNotFound", "no such command: 'collStats'"), for: "collStats")
        await server.state.queue(ScriptedServerState.failure(26, "NamespaceNotFound", "Collection [test.none] not found."), for: "aggregate")
        let missing = try await session.statistics(of: CollectionNamespace(database: "test", collection: "none"))
        #expect(missing.namespace == "test.none")
        #expect(missing.count == 0)
        await server.state.queue(ScriptedServerState.failure(13, "Unauthorized", "not authorized on test to execute command { collStats: \"c\" }"), for: "collStats")
        let refusal = await #expect(throws: DatabaseError.self) { _ = try await session.statistics(of: Self.namespace) }
        #expect(refusal?.serverCode == 13)
        await session.disconnect()
    }

    @Test("collStats and dbStats carry the app's comment and a time limit")
    func commands() async throws {
        let tap = CommandTap(inner: try SampleTest.server(collections: ["c": ["{ _id: 1 }"]]))
        let session = try await MonitoringTest.session(tap)
        _ = try await session.statistics(of: Self.namespace)
        _ = try await session.statistics(ofDatabase: "test")
        let collStats = try #require(tap.received("collStats").first)
        #expect(collStats.keys == ["collStats", "maxTimeMS", "comment", "$db"])
        let dbStats = try #require(tap.received("dbStats").first)
        #expect(dbStats.keys == ["dbStats", "maxTimeMS", "comment", "$db"])
        #expect(dbStats["$db"] == .string("test"))
        await session.disconnect()
    }
}
