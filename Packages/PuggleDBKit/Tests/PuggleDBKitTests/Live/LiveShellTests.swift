import Foundation
import Testing
@testable import PuggleDBKit

/// The shell against a real standalone (`PUGGLEDB_LIVE_URI`), to check what it sends and shows against MongoDB itself.
/// Each test works in its own database and drops it.
@Suite("Live: shell", .enabled(if: Live.plainURI != nil), .timeLimit(.minutes(3)))
struct LiveShellTests {
    private var uri: String { Live.plainURI ?? "" }

    /// Runs `body` with a shell on a fresh database, then drops the database.
    private func withShell(_ body: (MongoShell, any MongoSession, String) async throws -> Void) async throws {
        let session = try await Live.connect(uri) { $0.appName = "PuggleDB Live" }
        let database = Live.uniqueDatabase()
        let shell = MongoShell(session: session, database: database)
        do {
            try await body(shell, session, database)
        } catch {
            await shell.close()
            try? await session.dropDatabase(database)
            await session.disconnect()
            throw error
        }
        await shell.close()
        try await session.dropDatabase(database)
        await session.disconnect()
    }

    @Test("A document holding every BSON type survives a trip through JavaScript and a real server, byte for byte")
    func everyTypeRoundTrips() async throws {
        try await withShell { shell, session, database in
            let original = try ShellTest.document(ShellValueTests.everyType)
            _ = try await session.insert(try RawDocumentBatch([original]), into: CollectionNamespace(database: database, collection: "every"), options: WriteOptions())
            let run = await ShellTest.run(shell, "db.every.find().forEach(document => db.copies.insertOne(document))")
            #expect(run.failure == nil, "\(run.failure?.message ?? "")")
            let copies = try await session.page(of: CollectionNamespace(database: database, collection: "copies"), spec: QuerySpec(), window: PageWindow(skip: 0, limit: 10))
            #expect(copies.documents == [original])
        }
    }

    @Test("Write results, counts and index names look as they do against MongoDB 8.0")
    func writeResults() async throws {
        try await withShell { shell, _, database in
            #expect(try await ShellTest.run(shell, "db.people.insertOne({ _id: 1, name: \"Ada\" })").value() == "{ acknowledged: true, insertedId: 1 }")
            #expect(try await ShellTest.run(shell, "db.people.insertMany([{ _id: 2 }, { _id: 3 }])").value() == "{ acknowledged: true, insertedIds: { \"0\": 2, \"1\": 3 } }")
            #expect(try await ShellTest.run(shell, "var r = db.people.updateOne({ _id: 9 }, { $set: { a: 1 } }, { upsert: true }); [r.insertedId, r.matchedCount, r.upsertedCount]").value()
                == "[9, 0, 1]")
            #expect(try await ShellTest.run(shell, "db.people.deleteMany({ _id: { $gt: 2 } })").value() == "{ acknowledged: true, deletedCount: 2 }")
            #expect(try await ShellTest.run(shell, "db.people.countDocuments()").value() == "2")
            #expect(try await ShellTest.run(shell, "db.people.createIndex({ name: 1, _id: -1 })").value() == "name_1__id_-1")
            let dropped = try await ShellTest.run(shell, "db.people.dropIndex(\"name_1__id_-1\")").documents()
            #expect(dropped.first?["nIndexesWas"] == .int32(2))
            let bulk = await ShellTest.run(shell, "db.people.bulkWrite([{ insertOne: { document: { _id: 4 } } }, { deleteOne: { filter: { _id: 1 } } }])")
            #expect(bulk.failure == nil)
            #expect(try await ShellTest.run(shell, "db.people.findOneAndUpdate({ _id: 2 }, { $set: { b: 1 } }, { returnDocument: \"after\" })").documents()
                == [["_id": .int32(2), "b": .int32(1)]])
            _ = database
        }
    }

    @Test("Server errors carry MongoDB 8.0's codes and messages")
    func serverErrors() async throws {
        try await withShell { shell, _, database in
            _ = await ShellTest.run(shell, "db.people.insertOne({ _id: 1 })")
            let duplicate = await ShellTest.run(shell, "db.people.insertOne({ _id: 1 })")
            #expect(duplicate.failure?.kind == .server)
            #expect(duplicate.failure?.message == "E11000 duplicate key error collection: \(database).people index: _id_ dup key: { _id: 1 }")
            let unknown = await ShellTest.run(shell, "db.runCommand({ frobnicate: 1 })")
            #expect(unknown.failure?.message == "(59) no such command: 'frobnicate'")
            let replicaSet = await ShellTest.run(shell, "rs.status()")
            #expect(replicaSet.failure?.kind == .server)
            #expect(replicaSet.failure?.message.hasPrefix("(76) ") == true)
            let badOperator = await ShellTest.run(shell, "db.people.find({ a: { $bad: 1 } }).toArray()")
            #expect(badOperator.failure?.message == "(2) unknown operator: $bad")
        }
    }

    @Test("A cursor reads every batch across statements, and closing it leaves nothing open on the server")
    func cursors() async throws {
        try await withShell { shell, session, database in
            let documents: [BSONDocument] = (0..<300).map { ["_id": .int32(Int32($0))] }
            _ = try await session.insert(try RawDocumentBatch(documents), into: CollectionNamespace(database: database, collection: "many"), options: WriteOptions())
            #expect(try await ShellTest.run(shell, "var c = db.many.find().sort({ _id: 1 }).batchSize(40); c.next()._id").value() == "0")
            #expect(try await ShellTest.run(shell, "c.toArray().length").value() == "299")
            #expect(try await ShellTest.run(shell, "var d = db.many.find().batchSize(10).comment(\"live-shell-cursor\"); d.next(); d.close(); d.hasNext()").value() == "false")
            let open = try await Live.runningOperations(comment: "live-shell-cursor", on: session)
            #expect(open.isEmpty)
            let page = await ShellTest.run(shell, "db.many.find({ _id: { $gte: 100 } }).sort({ _id: -1 }).limit(5)")
            guard case .find(let namespace, let spec)? = page.results.first else { Issue.record("\(page.events)"); return }
            #expect(namespace == CollectionNamespace(database: database, collection: "many"))
            #expect(spec == QuerySpec(filter: ["_id": .document(["$gte": .int32(100)])], sort: ["_id": .int32(-1)], limit: 5))
            #expect(try await ShellTest.run(shell, "db.many.aggregate([{ $count: \"n\" }]).toArray()").documents() == [["n": .int32(300)]])
        }
    }

    @Test("show dbs, show collections, show users and show roles against a real server")
    func showCommands() async throws {
        try await withShell { shell, _, database in
            _ = await ShellTest.run(shell, "db.orders.insertOne({ _id: 1 }); db.createView(\"big\", \"orders\", [])")
            let databases = await ShellTest.run(shell, "show dbs")
            #expect(databases.outputs.first?.contains(database) == true)
            #expect(await ShellTest.run(shell, "show collections").outputs == ["big           [view]\norders\nsystem.views"])
            #expect(try await ShellTest.run(shell, "show users").documents().isEmpty)
            let roles = try await ShellTest.run(shell, "show roles").documents().compactMap { $0["role"]?.stringValue }
            #expect(roles.contains("readWrite"))
            #expect(try await ShellTest.run(shell, "db.version()").value().hasPrefix("8."))
        }
    }
}
