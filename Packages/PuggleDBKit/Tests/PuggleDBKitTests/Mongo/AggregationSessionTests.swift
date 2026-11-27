import Foundation
import Testing
@testable import PuggleDBKit

/// Aggregations through the client, against the in-memory server: pages of a pipeline's results, counting them,
/// explaining them, and pipelines that write.
@Suite("Aggregation pages")
struct AggregationSessionTests {
    private static let numbers = CollectionNamespace(database: "test", collection: "numbers")

    /// A session on a server holding `test.numbers`: `{ _id: 1…n, n, even }`.
    private func session(count: Int = 120, readOnly: Bool = false) async throws -> any MongoSession {
        let documents: [BSONDocument] = (1...count).map { ["_id": .int32(Int32($0)), "n": .int32(Int32($0)), "even": .bool($0 % 2 == 0)] }
        let server = InMemoryMongoServer(databases: [SampleDatabase(name: "test", collections: [SampleCollection(name: "numbers", documents: documents)])])
        let connector = MongoClientConnector(transportFactory: InMemoryTransportFactory(handler: server), dnsResolver: SystemDNSResolver(), appVersion: "1")
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()), name: "Aggregations")
        profile.isReadOnly = readOnly
        return try await connector.connect(ConnectionRequest(profile: profile, secrets: ConnectionSecrets()))
    }

    private let evens: [BSONDocument] = [["$match": .document(["even": .bool(true)])], ["$sort": .document(["n": .int32(1)])]]

    @Test("A page of a pipeline's results is its window, after the pipeline's own stages: catches pages that skip before the $match")
    func pages() async throws {
        let session = try await session()
        let first = try await session.aggregatePage(Self.numbers, pipeline: evens, options: AggregateOptions(), window: PageWindow(skip: 0, limit: 25))
        #expect(first.documents.map { $0["n"] } == (1...25).map { .int32(Int32($0 * 2)) })
        let third = try await session.aggregatePage(Self.numbers, pipeline: evens, options: AggregateOptions(), window: PageWindow(skip: 50, limit: 25))
        #expect(third.documents.map { $0["n"] } == (51...60).map { .int32(Int32($0 * 2)) })
        let empty = try await session.aggregatePage(Self.numbers, pipeline: evens, options: AggregateOptions(), window: PageWindow(skip: 0, limit: 0))
        #expect(empty.documents.isEmpty)
    }

    @Test("A page bigger than one batch comes whole: catches a page cut at the first batch")
    func pageAcrossBatches() async throws {
        let session = try await session(count: 300)
        let page = try await session.aggregatePage(Self.numbers, pipeline: [], options: AggregateOptions(), window: PageWindow(skip: 0, limit: 250))
        #expect(page.documents.count == 250)
        #expect(page.documents.last?["n"] == .int32(250))
    }

    @Test("Counting a pipeline counts what it gives, and nothing for none: catches a count of the whole collection")
    func counting() async throws {
        let session = try await session()
        #expect(try await session.aggregateCount(Self.numbers, pipeline: evens, options: AggregateOptions()) == 60)
        #expect(try await session.aggregateCount(Self.numbers, pipeline: [["$match": .document(["n": .int32(-1)])]], options: AggregateOptions()) == 0)
        #expect(try await session.aggregateCount(Self.numbers, pipeline: [], options: AggregateOptions()) == 120)
    }

    @Test("A pipeline that writes runs once and gives an empty page; a read-only connection refuses it: catches $out sent from a read-only connection")
    func writingPipelines() async throws {
        let out: [BSONDocument] = evens + [["$out": .string("evens")]]
        let session = try await session()
        let page = try await session.aggregatePage(Self.numbers, pipeline: out, options: AggregateOptions(), window: PageWindow(skip: 0, limit: 50))
        #expect(page.documents.isEmpty)
        let written = try await session.page(of: CollectionNamespace(database: "test", collection: "evens"), spec: QuerySpec(), window: PageWindow(skip: 0, limit: 100))
        #expect(written.documents.count == 60)
        #expect(try await session.aggregateCount(Self.numbers, pipeline: out, options: AggregateOptions()) == 0)

        let readOnly = try await self.session(readOnly: true)
        await #expect(throws: DatabaseError.readOnly) {
            _ = try await readOnly.aggregatePage(Self.numbers, pipeline: out, options: AggregateOptions(), window: PageWindow(skip: 0, limit: 50))
        }
    }

    @Test("Explaining a pipeline returns the server's plan")
    func explaining() async throws {
        let session = try await session()
        let plan = try await session.explainAggregate(Self.numbers, pipeline: evens, options: AggregateOptions(), verbosity: .queryPlanner)
        #expect(plan["ok"] != nil)
    }

    @Test("The aggregate command carries only the options set, with the paging stages last: catches allowDiskUse or a hint dropped")
    func commands() {
        let options = AggregateOptions(allowDiskUse: true, collation: ["locale": .string("fr")], hint: .indexName("n_1"), maxTimeMS: 0, comment: "pug")
        let paged = CommandBuilder.pagedPipeline(evens, window: PageWindow(skip: 50, limit: 25))
        let command = CommandBuilder.aggregate("numbers", pipeline: paged, options: options, batchSize: 26)
        #expect(command.keys == ["aggregate", "pipeline", "cursor", "allowDiskUse", "collation", "hint", "maxTimeMS", "comment"])
        #expect(command["cursor"] == .document(["batchSize": .int32(26)]))
        #expect(command["maxTimeMS"] == .int32(0))
        #expect(command["hint"] == .string("n_1"))
        #expect(paged.suffix(2) == [["$skip": .int32(50)], ["$limit": .int32(25)]])
        #expect(CommandBuilder.pagedPipeline(evens, window: PageWindow(skip: 0, limit: 10)).last == ["$limit": .int32(10)])
        let plain = CommandBuilder.aggregate("numbers", pipeline: [], options: AggregateOptions())
        #expect(plain.keys == ["aggregate", "pipeline", "cursor", "maxTimeMS", "comment"])
        let explain = CommandBuilder.explainAggregate("numbers", pipeline: evens, options: options, verbosity: .executionStats)
        #expect(explain.keys == ["explain", "verbosity", "comment"])
        #expect(explain["explain"]?.documentValue?["comment"] == nil)
    }
}
