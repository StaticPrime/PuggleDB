import Foundation
import Testing
@testable import PuggleDBKit

/// `MongoSession.openCursor(_:on:)`: cursors that stay open on their server between calls, as the shell's do.
@Suite("Open cursors", .timeLimit(.minutes(1)))
struct MongoCursorTests {
    private static func request(readOnly: Bool = false, readPreference: ReadPreference = .primary) throws -> ConnectionRequest {
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()))
        profile.apply(try ConnectionString.parse("mongodb://localhost:27017"))
        profile.isReadOnly = readOnly
        profile.readPreference = readPreference
        return ConnectionRequest(profile: profile, secrets: ConnectionSecrets())
    }

    private static func connect(_ server: some MongoCommandHandler, readOnly: Bool = false, readPreference: ReadPreference = .primary)
        async throws -> MongoClientSession {
        let connector = MongoClientConnector(transportFactory: InMemoryTransportFactory(handler: server), dnsResolver: StaticDNSResolver(), appVersion: "9.9.9")
        let session = try await connector.connect(try request(readOnly: readOnly, readPreference: readPreference))
        return try #require(session as? MongoClientSession)
    }

    private static func numbered(_ count: Int) throws -> InMemoryMongoServer {
        try SampleTest.server("shop", collections: ["orders": (0..<count).map { "{ _id: \($0) }" }])
    }

    private static func ids(_ documents: [BSONDocument]) -> [Int] {
        documents.compactMap { $0["_id"]?.exactInteger }
    }

    @Test("A cursor reads batch after batch from its server, then is exhausted and needs no kill: catches a shell cursor losing its place")
    func readsEveryBatch() async throws {
        let server = try Self.numbered(250)
        let session = try await Self.connect(server)
        let cursor = try await session.openCursor(["find": .string("orders"), "batchSize": .int32(100)], on: "shop")
        #expect(cursor.namespace == CollectionNamespace(database: "shop", collection: "orders"))
        #expect(Self.ids(cursor.firstBatch) == Array(0..<100))
        #expect(!cursor.isExhausted)
        #expect(session.cursors.heldCount == 1)
        #expect(Self.ids(try await cursor.nextBatch(size: 30)) == Array(100..<130))
        #expect(Self.ids(try await cursor.nextBatch(size: nil)) == Array(130..<250))
        #expect(cursor.isExhausted)
        #expect(cursor.id == 0)
        #expect(try await cursor.nextBatch(size: 10).isEmpty)
        #expect(session.cursors.heldCount == 0)
        #expect(await server.cursors.isEmpty)
        await cursor.close()
        await session.disconnect()
    }

    @Test("A first batch that holds everything comes back exhausted, with nothing held open")
    func exhaustedAtOnce() async throws {
        let server = try Self.numbered(5)
        let session = try await Self.connect(server)
        let cursor = try await session.openCursor(["find": .string("orders")], on: "shop")
        #expect(Self.ids(cursor.firstBatch) == Array(0..<5))
        #expect(cursor.isExhausted)
        #expect(session.cursors.heldCount == 0)
        await session.disconnect()
    }

    @Test("Closing a cursor kills it on the server; closing again does nothing: catches cursors left open for 10 minutes")
    func closeKills() async throws {
        let server = try Self.numbered(50)
        let session = try await Self.connect(server)
        let cursor = try await session.openCursor(["find": .string("orders"), "batchSize": .int32(10)], on: "shop")
        #expect(await server.cursors.count == 1)
        await cursor.close()
        #expect(cursor.isExhausted)
        #expect(await server.cursors.isEmpty)
        #expect(session.cursors.heldCount == 0)
        await cursor.close()
        #expect(try await cursor.nextBatch(size: 10).isEmpty)
        await session.disconnect()
    }

    @Test("Disconnecting kills the cursors still open: catches a closed shell leaving its cursors on the server")
    func disconnectKills() async throws {
        let server = try Self.numbered(50)
        let session = try await Self.connect(server)
        _ = try await session.openCursor(["find": .string("orders"), "batchSize": .int32(10)], on: "shop")
        _ = try await session.openCursor(["aggregate": .string("orders"), "pipeline": .array([]), "cursor": .document(["batchSize": .int32(5)])], on: "shop")
        #expect(await server.cursors.count == 2)
        await session.disconnect()
        #expect(await server.cursors.isEmpty)
    }

    @Test("Listing cursors read on through their $cmd namespace")
    func listingCursor() async throws {
        let server = try SampleTest.server("shop", collections: ["a": ["{ _id: 1 }"], "b": ["{ _id: 1 }"], "c": ["{ _id: 1 }"]])
        let session = try await Self.connect(server)
        let cursor = try await session.openCursor(["listCollections": .int32(1), "nameOnly": .bool(true), "cursor": .document(["batchSize": .int32(1)])], on: "shop")
        #expect(cursor.namespace.collection == "$cmd.listCollections")
        var names = cursor.firstBatch.compactMap { $0["name"]?.stringValue }
        while !cursor.isExhausted { names += try await cursor.nextBatch(size: 1).compactMap { $0["name"]?.stringValue } }
        #expect(names == ["a", "b", "c"])
        await session.disconnect()
    }

    @Test("Batches asked for at the same time are fetched one after another: catches two getMores racing on one cursor")
    func concurrentBatches() async throws {
        let server = try Self.numbered(100)
        let session = try await Self.connect(server)
        let cursor = try await session.openCursor(["find": .string("orders"), "batchSize": .int32(10)], on: "shop")
        let batches = try await withThrowingTaskGroup(of: [BSONDocument].self) { group in
            for _ in 0..<5 { group.addTask { try await cursor.nextBatch(size: 10) } }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(batches.allSatisfy { $0.count == 10 })
        #expect(Set(batches.flatMap(Self.ids)) == Set(10..<60))
        await cursor.close()
        await session.disconnect()
    }

    /// A primary at a:27017 and a secondary at b:27017, both holding shop.orders.
    private static func replicaSet(documents: Int) async -> (primary: ScriptedServer, secondary: ScriptedServer, factory: RoutingTransportFactory) {
        let hosts = ["a:27017", "b:27017"]
        let primary = ScriptedServer {
            $0.setName = "rs0"
            $0.me = "a:27017"
            $0.hosts = hosts
            $0.maxBatchSize = 15
        }
        let secondary = ScriptedServer {
            $0.setName = "rs0"
            $0.me = "b:27017"
            $0.hosts = hosts
            $0.isWritablePrimary = false
            $0.isSecondary = true
            $0.primary = "a:27017"
            $0.maxBatchSize = 15
        }
        let documents: [BSONDocument] = (0..<documents).map { ["_id": .int32(Int32($0))] }
        await primary.state.setDocuments(documents, in: "shop.orders")
        await secondary.state.setDocuments(documents, in: "shop.orders")
        return (primary, secondary, RoutingTransportFactory(["a:27017": primary, "b:27017": secondary]))
    }

    private static func connect(_ factory: RoutingTransportFactory, readOnly: Bool = false) async throws -> any MongoSession {
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()))
        profile.apply(try ConnectionString.parse("mongodb://b:27017/?replicaSet=rs0&readPreference=secondary"))
        profile.isReadOnly = readOnly
        return try await factory.connector().connect(ConnectionRequest(profile: profile, secrets: ConnectionSecrets()))
    }

    @Test("Every getMore goes to the server that opened the cursor, with its read preference and comment, and without maxTimeMS")
    func getMoreShape() async throws {
        let (primary, secondary, factory) = await Self.replicaSet(documents: 50)
        let session = try await Self.connect(factory)
        let command: BSONDocument = [
            "find": .string("orders"), "batchSize": .int32(10), "maxTimeMS": .int32(5_000), "comment": .document(["by": .string("shell")]),
        ]
        let cursor = try await session.openCursor(command, on: "shop")
        #expect(Self.ids(try await cursor.nextBatch(size: nil)) == Array(10..<25))
        #expect(Self.ids(try await cursor.nextBatch(size: 7)) == Array(25..<32))
        let find = try #require(await secondary.state.receivedCommands(named: "find").first)
        #expect(find["$readPreference"] == .document(["mode": .string("secondary")]))
        let getMores = await secondary.state.receivedCommands(named: "getMore")
        #expect(getMores.count == 2)
        #expect(getMores.allSatisfy { $0["maxTimeMS"] == nil })
        #expect(getMores.allSatisfy { $0["collection"] == .string("orders") && $0["$db"] == .string("shop") })
        #expect(getMores.allSatisfy { $0["comment"] == .document(["by": .string("shell")]) })
        #expect(getMores.allSatisfy { $0["$readPreference"] == .document(["mode": .string("secondary")]) })
        #expect(getMores.map { $0["batchSize"] } == [nil, .int32(7)])
        #expect(await primary.state.receivedCommands(named: "getMore").isEmpty)
        await cursor.close()
        #expect(await secondary.state.receivedCommands(named: "killCursors").count == 1)
        await session.disconnect()
    }

    @Test("An aggregation that writes goes to the primary without a read preference, and a read-only connection refuses it unsent")
    func writingAggregation() async throws {
        let (primary, secondary, factory) = await Self.replicaSet(documents: 1)
        let pipeline: BSONValue = .array([.document(["$out": .string("archive")])])
        let session = try await Self.connect(factory)
        _ = try await session.openCursor(["aggregate": .string("orders"), "pipeline": pipeline, "cursor": .document([:])], on: "shop")
        let sent = try #require(await primary.state.receivedCommands(named: "aggregate").first)
        #expect(sent["$readPreference"] == nil)
        #expect(await secondary.state.receivedCommands(named: "aggregate").isEmpty)
        await session.disconnect()

        let readOnly = try await Self.connect(factory, readOnly: true)
        await #expect(throws: DatabaseError.readOnly) {
            _ = try await readOnly.openCursor(["aggregate": .string("orders"), "pipeline": pipeline, "cursor": .document([:])], on: "shop")
        }
        #expect(await primary.state.receivedCommands(named: "aggregate").count == 1)
        // Reads are fine on a read-only connection.
        let read = try await readOnly.openCursor(["find": .string("orders")], on: "shop")
        #expect(read.firstBatch.count == 1)
        await readOnly.disconnect()
    }

    @Test("A batch cancelled in flight ends the cursor and kills it in the background: catches an interrupted shell leaking cursors")
    func cancelledBatch() async throws {
        let server = ScriptedServer()
        await server.state.setDocuments((0..<30).map { ["_id": .int32(Int32($0))] }, in: "shop.orders")
        await server.state.delay("getMore", by: .seconds(30))
        let session = try await Self.connect(server)
        let cursor = try await session.openCursor(["find": .string("orders"), "batchSize": .int32(10)], on: "shop")
        let task = Task { try await cursor.nextBatch(size: 10) }
        #expect(try await Live.eventually(within: .seconds(5)) { await !server.state.receivedCommands(named: "getMore").isEmpty })
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(cursor.isExhausted)
        #expect(try await Live.eventually(within: .seconds(5)) { await !server.state.receivedCommands(named: "killCursors").isEmpty })
        await session.disconnect()
    }

    @Test("A batch the server refuses ends the cursor with the server's error, and nothing stays held")
    func refusedBatch() async throws {
        let server = try Self.numbered(50)
        let session = try await Self.connect(server)
        let cursor = try await session.openCursor(["find": .string("orders"), "batchSize": .int32(10)], on: "shop")
        // The server forgets the cursor, as it does after its idle timeout.
        _ = await server.handle(["killCursors": .string("orders"), "cursors": .array([.int64(cursor.id)]), "$db": .string("shop")])
        let error = await #expect(throws: DatabaseError.self) { _ = try await cursor.nextBatch(size: 10) }
        #expect(error?.serverCode == 43)
        #expect(cursor.isExhausted)
        #expect(session.cursors.heldCount == 0)
        await session.disconnect()
    }
}
