import Foundation
import Testing
@testable import PuggleDBKit

/// Writes, collections and indexes against a real standalone (`PUGGLEDB_LIVE_URI`). Each test
/// works in its own database and drops it.
@Suite("Live: writes", .enabled(if: Live.plainURI != nil), .timeLimit(.minutes(3)))
struct LiveWriteTests {
    private var uri: String { Live.plainURI ?? "" }

    /// Runs `body` with a session and a fresh database, then drops the database.
    private func withDatabase(readOnly: Bool = false, _ body: (any MongoSession, String) async throws -> Void) async throws {
        let session = try await Live.connect(uri) { $0.appName = "PuggleDB Live" }
        let database = Live.uniqueDatabase()
        do {
            try await body(session, database)
        } catch {
            try? await session.dropDatabase(database)
            await session.disconnect()
            throw error
        }
        try await session.dropDatabase(database)
        await session.disconnect()
    }

    @Test("Updates (operators, replacement, pipeline, upsert) and deletes report what they did")
    func updatesAndDeletes() async throws {
        try await withDatabase { session, database in
            let namespace = CollectionNamespace(database: database, collection: "people")
            _ = try await session.insert(try RawDocumentBatch((1...5).map { ["_id": .int32(Int32($0)), "age": .int32(Int32(20 + $0))] }), into: namespace, options: WriteOptions())
            let replacement = try EncodedDocument(["_id": .int32(1), "name": .string("Ada")])
            let result = try await session.update([
                UpdateStatement(filter: ["age": .document(["$gt": .int32(23)])], update: .operators(["$inc": .document(["age": .int32(1)])]), multi: true),
                UpdateStatement(filter: ["_id": .int32(1)], update: .replacement(replacement)),
                UpdateStatement(filter: ["_id": .int32(2)], update: .pipeline([["$set": .document(["double": .document(["$multiply": .array([.string("$age"), .int32(2)])])])]])),
                UpdateStatement(filter: ["_id": .int32(99)], update: .operators(["$set": .document(["new": .bool(true)])]), upsert: true),
            ], in: namespace, options: WriteOptions())
            #expect(result.matched == 4)
            #expect(result.modified == 4)
            #expect(result.upserted == [WriteResult.Upsert(index: 3, id: .int32(99))])
            let ada = try await session.page(of: namespace, spec: QuerySpec(filter: ["_id": .int32(1)]), window: PageWindow(skip: 0, limit: 1))
            #expect(ada.documents == [["_id": .int32(1), "name": .string("Ada")]])

            let deleted = try await session.delete([
                DeleteStatement(filter: ["age": .document(["$gte": .int32(25)])], limit: .all),
                DeleteStatement(filter: ["new": .bool(true)], limit: .one),
            ], in: namespace, options: WriteOptions())
            #expect(deleted.deleted == 3)
            #expect(try await session.count(of: namespace, spec: QuerySpec()) == 3)
        }
    }

    @Test("Duplicate keys are write errors at the caller's indexes; ordered stops at the first, unordered goes on")
    func writeErrors() async throws {
        try await withDatabase { session, database in
            let namespace = CollectionNamespace(database: database, collection: "keys")
            let documents: [BSONDocument] = [["_id": .int32(1)], ["_id": .int32(1)], ["_id": .int32(2)], ["_id": .int32(2)], ["_id": .int32(3)]]
            let ordered = try await session.insert(try RawDocumentBatch(documents), into: namespace, options: WriteOptions(ordered: true))
            #expect(ordered.inserted == 1)
            #expect(ordered.writeErrors.map(\.index) == [1])
            #expect(ordered.writeErrors.first?.isDuplicateID == true)
            try await session.dropCollection(namespace)
            let unordered = try await session.insert(try RawDocumentBatch(documents), into: namespace, options: WriteOptions(ordered: false))
            #expect(unordered.inserted == 3)
            #expect(unordered.writeErrors.map(\.index) == [1, 3])
        }
    }

    @Test("A 20 MB insert travels as document sequences, split by the server's limits; a document over 16 MiB is refused before sending")
    func largeInserts() async throws {
        try await withDatabase { session, database in
            let namespace = CollectionNamespace(database: database, collection: "large")
            let filler = String(repeating: "x", count: 1_000_000)
            var batch = RawDocumentBatch()
            for index in 0..<20 { try batch.append(["_id": .int32(Int32(index)), "filler": .string(filler)]) }
            let result = try await session.insert(batch, into: namespace, options: WriteOptions())
            #expect(result.inserted == 20)
            #expect(try await session.count(of: namespace, spec: QuerySpec()) == 20)

            // Just under the limit is accepted; just over is refused locally.
            let almost = try EncodedDocument(["_id": .int32(100), "filler": .string(String(repeating: "y", count: 16 * 1024 * 1024 - 1_024))])
            var near = RawDocumentBatch()
            near.append(almost)
            #expect(try await session.insert(near, into: namespace, options: WriteOptions()).inserted == 1)
            var over = RawDocumentBatch()
            over.append(try EncodedDocument(["_id": .int32(101), "filler": .string(String(repeating: "z", count: 16 * 1024 * 1024))]))
            let error = await #expect(throws: DatabaseError.self) { _ = try await session.insert(over, into: namespace, options: WriteOptions()) }
            #expect(error?.errorDescription?.contains("Document 1 of 1") == true)
            #expect(try await session.count(of: namespace, spec: QuerySpec()) == 21)

            // A page of large documents takes more than one batch.
            let page = try await session.page(of: namespace, spec: QuerySpec(sort: ["_id": .int32(1)]), window: PageWindow(skip: 0, limit: 21))
            #expect(page.documents.count == 21)
        }
    }

    @Test("More than maxWriteBatchSize statements are split into several commands that read as one write")
    func manyStatements() async throws {
        try await withDatabase { session, database in
            let namespace = CollectionNamespace(database: database, collection: "many")
            var batch = RawDocumentBatch()
            for index in 0..<100_001 { try batch.append(["n": .int32(Int32(index))]) }
            let result = try await session.insert(batch, into: namespace, options: WriteOptions(ordered: false))
            #expect(result.inserted == 100_001)
            #expect(try await session.count(of: namespace, spec: QuerySpec()) == 100_001)
        }
    }

    @Test("Collections and views are created with options, listed sorted with system.* included, renamed and dropped")
    func collections() async throws {
        try await withDatabase { session, database in
            let orders = CollectionNamespace(database: database, collection: "orders")
            try await session.createCollection(orders, options: ["validator": .document(["n": .document(["$type": .string("int")])])])
            try await session.createCollection(CollectionNamespace(database: database, collection: "Archive"), options: ["capped": .bool(true), "size": .int32(4096)])
            try await session.createCollection(CollectionNamespace(database: database, collection: "recent"), options: [
                "viewOn": .string("orders"), "pipeline": .array([.document(["$limit": .int32(10)])]),
            ])
            let listed = try await session.collections(in: database)
            #expect(listed.map(\.name) == ["Archive", "orders", "recent", "system.views"])
            let view = try #require(listed.first { $0.name == "recent" })
            #expect(view.kind == .view)
            #expect(view.isReadOnly)
            #expect(view.options["viewOn"] == .string("orders"))
            #expect(listed.first { $0.name == "orders" }?.options["validator"] != nil)
            #expect(listed.first { $0.name == "system.views" }?.isSystem == true)

            // A document the validator refuses is a write error (121).
            let refused = try await session.insert(try RawDocumentBatch([["n": .string("text")]]), into: orders, options: WriteOptions())
            #expect(refused.writeErrors.first?.error.code == 121)
            let bypassed = try await session.insert(try RawDocumentBatch([["n": .string("text")]]), into: orders, options: WriteOptions(bypassDocumentValidation: true))
            #expect(bypassed.inserted == 1)

            try await session.renameCollection(orders, to: "orders_old", dropTarget: false)
            #expect(try await session.collections(in: database).contains { $0.name == "orders_old" })
            let clash = await #expect(throws: DatabaseError.self) {
                try await session.renameCollection(CollectionNamespace(database: database, collection: "Archive"), to: "orders_old", dropTarget: false)
            }
            #expect(clash?.serverCode == 48)
            try await session.renameCollection(CollectionNamespace(database: database, collection: "Archive"), to: "orders_old", dropTarget: true)

            try await session.dropCollection(CollectionNamespace(database: database, collection: "orders_old"))
            // A collection that's already gone counts as dropped.
            try await session.dropCollection(CollectionNamespace(database: database, collection: "orders_old"))
            try await session.dropCollection(CollectionNamespace(database: database, collection: "never_there"))
        }
    }

    @Test("Indexes are created, listed with their options, and dropped; a missing one counts as dropped")
    func indexes() async throws {
        try await withDatabase { session, database in
            let namespace = CollectionNamespace(database: database, collection: "indexed")
            _ = try await session.insert(try RawDocumentBatch([["a": .int32(1), "b": .int32(2)]]), into: namespace, options: WriteOptions())
            try await session.createIndexes([
                ["key": .document(["a": .int32(1), "b": .int32(-1)]), "name": .string("a_1_b_-1"), "unique": .bool(true)],
                ["key": .document(["b": .int32(1)]), "name": .string("b_1"), "sparse": .bool(true)],
            ], on: namespace)
            let listed = try await session.indexes(of: namespace)
            #expect(listed.map(\.name) == ["_id_", "a_1_b_-1", "b_1"])
            #expect(listed[1].keys == ["a": .int32(1), "b": .int32(-1)])
            #expect(listed[1].keys.keys == ["a", "b"])
            #expect(listed[1].document["unique"] == .bool(true))
            try await session.dropIndexes(["b_1", "missing_1", "a_1_b_-1"], on: namespace)
            #expect(try await session.indexes(of: namespace).map(\.name) == ["_id_"])
            try await session.dropIndexes(["b_1"], on: namespace)
            #expect(try await session.indexes(of: CollectionNamespace(database: database, collection: "none")) == [])
        }
    }

    @Test("A read-only connection refuses every write before sending it, but still reads")
    func readOnly() async throws {
        let writer = try await Live.connect(uri)
        let database = Live.uniqueDatabase()
        let namespace = CollectionNamespace(database: database, collection: "kept")
        _ = try await writer.insert(try RawDocumentBatch([["n": .int32(1)]]), into: namespace, options: WriteOptions())
        let reader = try await Live.connect(uri) { $0.isReadOnly = true }
        do {
            let documents = try RawDocumentBatch([["n": .int32(2)]])
            await #expect(throws: DatabaseError.readOnly) { _ = try await reader.insert(documents, into: namespace, options: WriteOptions()) }
            await #expect(throws: DatabaseError.readOnly) {
                _ = try await reader.update([UpdateStatement(filter: [:], update: .operators(["$set": .document(["n": .int32(3)])]))], in: namespace, options: WriteOptions())
            }
            await #expect(throws: DatabaseError.readOnly) { _ = try await reader.delete([DeleteStatement(filter: [:], limit: .all)], in: namespace, options: WriteOptions()) }
            await #expect(throws: DatabaseError.readOnly) { try await reader.createCollection(CollectionNamespace(database: database, collection: "new"), options: [:]) }
            await #expect(throws: DatabaseError.readOnly) { try await reader.dropCollection(namespace) }
            await #expect(throws: DatabaseError.readOnly) { try await reader.renameCollection(namespace, to: "moved", dropTarget: false) }
            await #expect(throws: DatabaseError.readOnly) { try await reader.dropDatabase(database) }
            await #expect(throws: DatabaseError.readOnly) { try await reader.createIndexes([["key": .document(["n": .int32(1)]), "name": .string("n_1")]], on: namespace) }
            await #expect(throws: DatabaseError.readOnly) { try await reader.dropIndexes(["_id_"], on: namespace) }
            await #expect(throws: DatabaseError.readOnly) { _ = try await reader.runCommand(["drop": .string("kept")], on: database) }
            await #expect(throws: DatabaseError.readOnly) {
                _ = try await reader.aggregate(namespace, pipeline: [["$out": .string("copy")]], limit: 10)
            }
            let found = try await reader.runCommand(["find": .string("kept"), "filter": .document([:])], on: database)
            #expect(found["cursor"]?.documentValue?["firstBatch"]?.arrayValue?.count == 1)
            #expect(try await reader.count(of: namespace, spec: QuerySpec()) == 1)
        } catch {
            await reader.disconnect()
            try? await writer.dropDatabase(database)
            await writer.disconnect()
            throw error
        }
        await reader.disconnect()
        #expect(try await writer.count(of: namespace, spec: QuerySpec()) == 1)
        try await writer.dropDatabase(database)
        await writer.disconnect()
    }

    @Test("A $out aggregation writes on a writable connection")
    func aggregationThatWrites() async throws {
        try await withDatabase { session, database in
            let namespace = CollectionNamespace(database: database, collection: "source")
            _ = try await session.insert(try RawDocumentBatch([["n": .int32(1)], ["n": .int32(2)]]), into: namespace, options: WriteOptions())
            let output = try await session.aggregate(namespace, pipeline: [["$match": .document(["n": .int32(2)])], ["$out": .string("copy")]], limit: 0)
            #expect(output.isEmpty)
            #expect(try await session.count(of: CollectionNamespace(database: database, collection: "copy"), spec: QuerySpec()) == 1)
        }
    }

    @Test("A refused command is a server error with its code, and the session goes on working")
    func serverErrors() async throws {
        try await withDatabase { session, database in
            let namespace = CollectionNamespace(database: database, collection: "items")
            _ = try await session.insert(try RawDocumentBatch([["n": .int32(1)]]), into: namespace, options: WriteOptions())
            let error = await #expect(throws: DatabaseError.self) {
                _ = try await session.page(of: namespace, spec: QuerySpec(filter: ["n": .document(["$regx": .string("a")])]), window: PageWindow(skip: 0, limit: 10))
            }
            #expect(error?.serverCode == 2)
            #expect(error?.errorDescription?.contains("unknown operator: $regx") == true)
            let unknown = await #expect(throws: DatabaseError.self) { _ = try await session.runCommand(["noSuchCommand": .int32(1)], on: database) }
            #expect(unknown?.serverCode == 59)
            #expect(try await session.count(of: namespace, spec: QuerySpec()) == 1)
        }
    }

    @Test("A full page leaves no cursor open on the server, and the app's name reaches $currentOp")
    func cursorHygiene() async throws {
        try await withDatabase { session, database in
            let namespace = CollectionNamespace(database: database, collection: "hygiene")
            var batch = RawDocumentBatch()
            for index in 0..<300 { try batch.append(["n": .int32(Int32(index))]) }
            _ = try await session.insert(batch, into: namespace, options: WriteOptions())
            let comment = "hygiene-" + String(UInt32.random(in: 0 ... .max), radix: 16)
            for window in [PageWindow(skip: 0, limit: 50), PageWindow(skip: 250, limit: 50), PageWindow(skip: 100, limit: 120)] {
                let page = try await session.page(of: namespace, spec: QuerySpec(sort: ["n": .int32(-1)], comment: comment), window: window)
                #expect(page.documents.count == window.limit)
            }
            #expect(try await Live.runningOperations(comment: comment, on: session).isEmpty, "A page left a cursor open")

            // The client's name, from a slow operation that's still running.
            let slow = "slow-" + comment
            let task = Task {
                try await session.page(of: namespace, spec: QuerySpec(filter: ["$where": .javascript("sleep(20) || true")], comment: slow), window: PageWindow(skip: 0, limit: 100))
            }
            var operation: BSONDocument?
            _ = try await Live.eventually {
                operation = try await Live.runningOperations(comment: slow, on: session).first
                return operation != nil
            }
            task.cancel()
            _ = try? await task.value
            let client = operation?["clientMetadata"]?.documentValue
            #expect(client?["application"]?.documentValue?["name"] == .string("PuggleDB Live"))
            #expect(client?["driver"]?.documentValue?["name"] == .string("PuggleDB"))
        }
    }

    @Test("Thirty reads at once on a three-connection session all finish, and the server never sees more than three of its connections")
    func poolLimit() async throws {
        try await withDatabase { writer, database in
            let namespace = CollectionNamespace(database: database, collection: "pool")
            _ = try await writer.insert(try RawDocumentBatch((0..<50).map { ["n": .int32(Int32($0))] }), into: namespace, options: WriteOptions())
            let appName = "PuggleDB Pool " + database.suffix(8)
            let session = try await Live.connect(uri) {
                $0.maxConnections = 3
                $0.appName = appName
            }
            let counts = try await withThrowingTaskGroup(of: Int.self) { group in
                for index in 0..<30 {
                    group.addTask {
                        let page = try await session.page(of: namespace, spec: QuerySpec(skip: index), window: PageWindow(skip: index, limit: 10))
                        return page.documents.count
                    }
                }
                return try await group.reduce(into: [Int]()) { $0.append($1) }
            }
            #expect(counts.count == 30)
            #expect(counts.allSatisfy { $0 == 10 })
            let connections = try await writer.runCommand([
                "aggregate": .int32(1),
                "pipeline": .array([
                    .document(["$currentOp": .document(["allUsers": .bool(true), "idleConnections": .bool(true)])]),
                    .document(["$match": .document(["clientMetadata.application.name": .string(appName)])]),
                ]),
                "cursor": .document([:]),
            ], on: "admin")
            let open = connections["cursor"]?.documentValue?["firstBatch"]?.arrayValue?.count ?? 0
            #expect(open >= 1 && open <= 3, "The session had \(open) connections open")
            await session.disconnect()
        }
    }

    @Test("Cancelling a long query stops it on the server, and a disconnect ends a running one with CancellationError")
    func cancellation() async throws {
        let session = try await Live.connect(uri)
        try await LiveCancellation.cancelLongQuery(on: session)

        let namespace = CollectionNamespace(database: Live.uniqueDatabase(), collection: "slow")
        var batch = RawDocumentBatch()
        for index in 0..<100 { try batch.append(["n": .int32(Int32(index))]) }
        _ = try await session.insert(batch, into: namespace, options: WriteOptions())
        let observer = try await Live.connect(uri)
        let comment = "disconnect-" + String(UInt32.random(in: 0 ... .max), radix: 16)
        let task = Task {
            try await session.page(of: namespace, spec: QuerySpec(filter: ["$where": .javascript("sleep(50) || true")], comment: comment), window: PageWindow(skip: 0, limit: 50))
        }
        _ = try await Live.eventually { try await !Live.runningOperations(comment: comment, on: observer).isEmpty }
        await session.disconnect()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        await #expect(throws: CancellationError.self) { _ = try await session.databases() }
        #expect(try await Live.eventually { try await Live.runningOperations(comment: comment, on: observer).isEmpty })
        // Calling it again does nothing.
        await session.disconnect()
        try await observer.dropDatabase(namespace.database)
        await observer.disconnect()
    }
}
