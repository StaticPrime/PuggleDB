import Foundation
import Testing
@testable import PuggleDBKit

/// The whole client against a real standalone mongod (`PUGGLEDB_LIVE_URI`).
@Suite("Live: standalone", .enabled(if: Live.plainURI != nil), .timeLimit(.minutes(2)))
struct LiveStandaloneTests {
    private var uri: String { Live.plainURI ?? "" }

    @Test("Test Connection reports every step in order and finds the server's version and databases")
    func testConnection() async throws {
        let steps = StepLog()
        let result = try await Live.connector.test(try Live.request(uri)) { steps.append($0) }
        let reported = steps.entries
        #expect(reported.map(\.kind) == [
            .tunneling, .resolving, .connecting, .connecting, .authenticating, .discovering, .discovering,
            .serverVersion, .serverVersion, .listingDatabases, .listingDatabases,
        ])
        #expect(reported.map(\.outcome) == [
            .skipped, .skipped, .running, .succeeded, .skipped, .running, .succeeded, .running, .succeeded, .running, .succeeded,
        ])
        #expect(reported[3].detail.hasPrefix("Connected to 127.0.0.1:"))
        #expect(reported[6].detail == "A standalone server.")
        #expect(result.server.topology == .standalone)
        #expect(result.server.version.hasPrefix("8."))
        #expect(result.server.maxWireVersion >= 21)
        #expect(result.databases?.contains("admin") == true)
    }

    @Test("Browse, write, page through more than 1,000 documents, count, explain and clean up")
    func browseAndPage() async throws {
        let session = try await Live.connect(uri)
        let database = Live.uniqueDatabase()
        let namespace = CollectionNamespace(database: database, collection: "orders")
        do {
            var batch = RawDocumentBatch()
            for index in 0..<1_234 {
                try batch.append(["_id": .int32(Int32(index)), "n": .int64(Int64(index)), "even": .bool(index % 2 == 0)])
            }
            let inserted = try await session.insert(batch, into: namespace, options: WriteOptions())
            #expect(inserted.inserted == 1_234)
            #expect(inserted.writeErrors.isEmpty)

            let databases = try await session.databases()
            #expect(databases.contains { $0.name == database })
            let collections = try await session.collections(in: database)
            #expect(collections.map(\.name) == ["orders"])
            #expect(collections.first?.kind == .collection)

            var seen: [Int] = []
            var pagination = Pagination(pageSize: 200)
            let spec = QuerySpec(sort: ["_id": .int32(1)])
            while true {
                let window = pagination.window(for: spec)
                let page = try await session.page(of: namespace, spec: spec, window: window)
                seen += page.documents.compactMap { $0["_id"]?.exactInteger }
                if page.documents.count < pagination.pageSize { break }
                pagination.pageIndex += 1
            }
            #expect(seen == Array(0..<1_234))

            #expect(try await session.count(of: namespace, spec: QuerySpec()) == 1_234)
            #expect(try await session.count(of: namespace, spec: QuerySpec(filter: ["even": .bool(true)])) == 617)
            #expect(try await session.count(of: namespace, spec: QuerySpec(skip: 1_200, limit: 100)) == 34)

            let plan = try await session.explain(namespace, spec: QuerySpec(filter: ["n": .document(["$gt": .int32(10)])]), verbosity: .executionStats)
            #expect(plan["queryPlanner"] != nil)
            #expect(plan["executionStats"]?.documentValue?["nReturned"]?.exactInteger == 1_223)

            let grouped = try await session.aggregate(namespace, pipeline: [
                ["$group": .document(["_id": .string("$even"), "total": .document(["$sum": .int32(1)])])],
                ["$sort": .document(["_id": .int32(1)])],
            ], limit: 10)
            #expect(grouped.map { $0["total"]?.exactInteger } == [617, 617])
            let limited = try await session.aggregate(namespace, pipeline: [["$sort": .document(["_id": .int32(1)])]], limit: 250)
            #expect(limited.count == 250)
        } catch {
            try? await session.dropDatabase(database)
            await session.disconnect()
            throw error
        }
        try await session.dropDatabase(database)
        await session.disconnect()
    }
}

/// Collects Test Connection's steps as they're reported.
final class StepLog: Sendable {
    private let steps = LockedValue<[ConnectionTestStep]>([])

    func append(_ step: ConnectionTestStep) {
        steps.withLock { $0.append(step) }
    }

    var entries: [ConnectionTestStep] { steps.value }
}
