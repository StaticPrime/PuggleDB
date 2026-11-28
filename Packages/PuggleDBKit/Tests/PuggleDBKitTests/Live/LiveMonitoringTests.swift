import Foundation
import Testing
@testable import PuggleDBKit

/// Server Status, Current Operations and statistics against a real standalone (`PUGGLEDB_LIVE_URI`), with the replies
/// a real server gives.
@Suite("Live: monitoring", .enabled(if: Live.plainURI != nil), .timeLimit(.minutes(2)))
struct LiveMonitoringTests {
    private var uri: String { Live.plainURI ?? "" }

    @Test("A real server's status gives every chart's number, and two readings give rates")
    func serverStatus() async throws {
        let session = try await Live.connect(uri)
        let first = try await session.serverStatusSample()
        #expect(first.process == "mongod")
        #expect(first.version.hasPrefix("8."))
        #expect(first.storageEngine == "wiredTiger")
        #expect(first.uptime > 0)
        #expect((first.cacheBytes ?? 0) > 0)
        #expect((first.cacheMaximumBytes ?? 0) > 0)
        #expect(first.residentMemoryMB != nil && first.virtualMemoryMB != nil)
        #expect(first.queuedReaders != nil && first.activeWriters != nil)
        #expect(first.activeConnections != nil)
        #expect(first.currentConnections >= 1)
        #expect(first.operations.command > 0)
        #expect(first.replicaSetName == nil && first.isWritablePrimary == nil)
        try await Task.sleep(for: .milliseconds(300))
        _ = try await session.databases()
        let second = try await session.serverStatusSample()
        let rates = try #require(ServerStatusRates(from: first, to: second))
        #expect(rates.interval > 0.2)
        #expect(rates.command > 0)
        #expect(rates.requestsPerSecond > 0)
        #expect(rates.bytesInPerSecond > 0)
        await session.disconnect()
    }

    @Test("buildInfo, hostInfo and getCmdLineOpts come back whole; a standalone has no replica set status")
    func descriptions() async throws {
        let session = try await Live.connect(uri)
        #expect(try await session.buildInfo()["version"]?.stringValue?.hasPrefix("8.") == true)
        #expect(try await session.hostInfo()["system"]?.documentValue?["numCores"] != nil)
        #expect(try await session.commandLineOptions()["argv"]?.arrayValue?.isEmpty == false)
        #expect(try await session.replicaSetStatus() == nil)
        await session.disconnect()
    }

    @Test("A slow query shows in Current Operations with its running time and plan, and killing it stops it")
    func slowQuery() async throws {
        let session = try await Live.connect(uri)
        let namespace = CollectionNamespace(database: Live.uniqueDatabase(), collection: "slow")
        _ = try await session.insert(try RawDocumentBatch([["_id": .int32(1)]]), into: namespace, options: WriteOptions())
        let query = Task {
            try await session.page(of: namespace, spec: QuerySpec(filter: ["$where": .string("sleep(20000); return true")]), window: PageWindow(skip: 0, limit: 1))
        }
        var found: CurrentOperation?
        let filter = CurrentOperationFilter(includesSystem: false, minimumSeconds: 1, operations: ["query"], namespace: namespace.description)
        #expect(try await Live.eventually(within: .seconds(10)) {
            found = try await session.currentOperations(filter).first
            return found != nil
        })
        let operation = try #require(found)
        #expect(operation.isActive)
        #expect(operation.namespace == namespace.description)
        #expect((operation.secondsRunning ?? 0) >= 1)
        #expect(operation.command?["find"] == .string("slow"))
        #expect(operation.planSummary == "COLLSCAN")
        #expect(operation.appName == ConnectionProfile.defaultAppName)
        #expect(operation.client != nil && operation.connectionID != nil)
        #expect(!operation.isSystem)
        try await session.killOperation(try #require(operation.opid))
        let error = await #expect(throws: DatabaseError.self) { _ = try await query.value }
        #expect(error?.serverCode == 11_601)
        try await session.dropDatabase(namespace.database)
        await session.disconnect()
    }

    @Test("The listing leaves itself out; idle entries bring the server's threads, which the system switch hides")
    func listing() async throws {
        let session = try await Live.connect(uri)
        let running = try await session.currentOperations(CurrentOperationFilter())
        #expect(!running.contains { $0.command?["comment"] == .string("PuggleDB current operations") })
        let idle = try await session.currentOperations(CurrentOperationFilter(includesIdle: true))
        #expect(idle.contains { $0.isSystem })
        #expect(idle.contains { $0.description == "TTLMonitor" })
        #expect(Set(idle.map(\.id)).count == idle.count)
        let clients = try await session.currentOperations(CurrentOperationFilter(includesIdle: true, includesSystem: false))
        #expect(!clients.isEmpty)
        #expect(!clients.contains { $0.isSystem })
        await session.disconnect()
    }

    @Test("Statistics of a collection, a capped collection, a view, a time-series collection and the database")
    func statistics() async throws {
        let session = try await Live.connect(uri)
        let database = Live.uniqueDatabase()
        let orders = CollectionNamespace(database: database, collection: "orders")
        _ = try await session.insert(try RawDocumentBatch((1...20).map { ["_id": .int32(Int32($0)), "total": .int32(Int32($0) * 3)] }), into: orders, options: WriteOptions())
        try await session.createIndexes([["key": .document(["total": .int32(1)]), "name": .string("total_1")]], on: orders)
        try await session.createCollection(CollectionNamespace(database: database, collection: "log"), options: ["capped": .bool(true), "size": .int32(65_536), "max": .int32(100)])
        try await session.createCollection(CollectionNamespace(database: database, collection: "big"), options: [
            "viewOn": .string("orders"), "pipeline": .array([.document(["$match": .document(["total": .document(["$gt": .int32(30)])])])]),
        ])
        let readings = CollectionNamespace(database: database, collection: "readings")
        try await session.createCollection(readings, options: ["timeseries": .document(["timeField": .string("t")])])
        _ = try await session.insert(try RawDocumentBatch([["t": .date(BSONDate(Date())), "v": .int32(1)], ["t": .date(BSONDate(Date())), "v": .int32(2)]]),
                                     into: readings, options: WriteOptions())

        let statistics = try await session.statistics(of: orders)
        #expect(statistics.count == 20)
        #expect(statistics.size > 0)
        #expect(statistics.indexSizes.map(\.name) == ["_id_", "total_1"])
        #expect((statistics.storageSize ?? 0) > 0)
        let capped = try await session.statistics(of: CollectionNamespace(database: database, collection: "log"))
        #expect(capped.isCapped && capped.maxDocuments == 100 && capped.maxSize == 65_536)
        let view = try await session.statistics(of: CollectionNamespace(database: database, collection: "big"))
        #expect(view.count == 10)
        #expect(view.storageSize == nil)
        #expect(try await session.statistics(of: readings).count == 2)
        #expect(try await session.statistics(of: CollectionNamespace(database: database, collection: "none")).count == 0)
        let databaseStatistics = try await session.statistics(ofDatabase: database)
        #expect(databaseStatistics.database == database)
        #expect(databaseStatistics.views >= 1)
        #expect(databaseStatistics.objects >= 21)
        #expect(databaseStatistics.fsTotalSize != nil)
        try await session.dropDatabase(database)
        await session.disconnect()
    }
}

/// Replica set status against a real one-member set (`PUGGLEDB_LIVE_RS_URI`).
@Suite("Live: replica set monitoring", .enabled(if: Live.replicaSetURI != nil), .timeLimit(.minutes(2)))
struct LiveReplicaSetMonitoringTests {
    @Test("A member's status names its set and says it's the primary; replicaSetStatus is the set's")
    func replicaSet() async throws {
        let session = try await Live.connect(Live.replicaSetURI ?? "")
        let sample = try await session.serverStatusSample()
        #expect(sample.replicaSetName == "rs0")
        #expect(sample.isWritablePrimary == true)
        let status = try #require(try await session.replicaSetStatus())
        #expect(status["set"] == .string("rs0"))
        #expect(status["members"]?.arrayValue?.count == 1)
        await session.disconnect()
    }
}
